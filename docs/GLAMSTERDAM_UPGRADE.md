# Glamsterdam upgrade: CREATE2 token deployment and WETH router fix for the Omnibridge

Before Ethereum's Glamsterdam hard fork, both Omnibridge mediators must be upgraded and six gas limits raised. Glamsterdam makes creating state much more expensive, and the gas limits signed into bridge messages today become too small. Without this upgrade, the first transfer of any new token fails in both directions, and some WETH-to-ETH claims can be recorded as delivered while the ETH never reaches the user. The upgrade deploys new bridged tokens with CREATE2 through a new `TokenFactory`, makes a failed WETH router or L1Unwrapper callback revert the whole claim, and raises the gas limits so that both paths fit under the new gas costs.

|                      |                                                                                                                                                                                                  |
| -------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Contracts to upgrade | HomeOmnibridge proxy [`0xf6A78083ca3e2a662D6dd1703c939c8aCE2e268d`](https://gnosisscan.io/address/0xf6A78083ca3e2a662D6dd1703c939c8aCE2e268d) (Gnosis)                                           |
|                      | ForeignOmnibridge proxy [`0x88ad09518695c6c3712AC10a214bE5109a655671`](https://etherscan.io/address/0x88ad09518695c6c3712AC10a214bE5109a655671) (Ethereum)                                       |
| New contracts        | One `TokenFactory` per chain, deployed through the EIP-7997 factory `0x4e59b44847b379578588920cA78FbF26c0B4956C`                                                                                 |
| New implementations  | `HomeOmnibridge` and `ForeignOmnibridge` from branch `feat/create2-tokendeploy`                                                                                                                  |
| Owners               | Gnosis Safe `0x7a48Dac683DA91e4faa5aB13D91AB5fd170875bd`; Ethereum Safe `0x42F38ec5A75acCEc50054671233dfAC9C0E7A3F6`                                                                             |
| Code changed         | `BasicOmnibridge.sol`, `ForeignOmnibridge.sol`, `HomeOmnibridge.sol`, `OmnibridgeInfo.sol`, `TokenFactory.sol`, `TokenProxy.sol`                                                                 |
| AMB changes          | Parameters only: `maxGasPerTx` is raised on the Home AMB (Gnosis) and the Foreign AMB (Ethereum); the AMB contracts are not upgraded. See [Claim routes on Ethereum](#claim-routes-on-ethereum). |

## Why the upgrade is needed

Glamsterdam (EIP-8037 and EIP-8038) makes creating state much more expensive: new storage slots, new accounts and deployed contract code. Every bridge message carries a fixed **header gas limit**, signed by the validators and chosen by the sending side:

- Gnosis → Ethereum: from the gas limit manager `0x68A3674028a785A8BCE19bA81B9ab7c9942BA3ED`, 600,000 by default, capped by the Home AMB's `maxGasPerTx` (2,000,000).
- Ethereum → Gnosis: the ForeignOmnibridge's `requestGasLimit` (2,000,000), capped by the Foreign AMB's `maxGasPerTx` (4,000,000).

Several of today's limits become too small, which causes two problems in the Omnibridge.

**1. The first transfer of any new token fails.** The first bridge of a token deploys its bridged copy (`deployAndHandleBridgedTokens`). With CREATE2 deployment, measured under Glamsterdam rules, that call needs 4,341,745 gas on Ethereum (Gnosis → Ethereum) and 4,581,496 gas on Gnosis (Ethereum → Gnosis). Today's limits are 600,000 and 2,000,000, and the AMB caps (2M and 4M) do not allow a high enough value. The caps and the limits must both go up.

**2. WETH-to-ETH claims can get stuck.** A user bridging WETH back to Ethereum as native ETH sends `handleNativeTokensAndCall` to the `WETHOmnibridgeRouter`. On Ethereum the mediator first transfers the WETH to the router, then calls `router.onTokenBridged`, which unwraps it and sends ETH to the user. The live mediator ignores a failed callback, and claims are permissionless, so whoever sends the claim chooses the gas. If the mediator has enough gas to finish but the callback runs out:

1. the callback fails and the mediator ignores it;
2. the mediator call succeeds, so the AMB marks the message as relayed with status `true`;
3. the WETH stays in the router. The message cannot be claimed again or refunded (`requestFailedMessageFix` requires a failed status), and the router holds no per-user accounting.

The `L1Unwrapper` (`0x3F615bA21Bc6Cc5D4a6D798c5950cc5c42937fbd`) unwraps bridged WETH in its `onTokenBridged` callback the same way, so its claims have the same problem.

An earlier fix for this, a mediator version with a 63/64 gas check that reverts after a failed callback if the leftover gas looks like an out-of-gas, is deployed (`0x00e7097e9c1ce7121fc466ff31a7c742d5a26ea2` on Ethereum, `0x992685a4117a5c217f3a0e33f735565ad132b12a` on Gnosis) but was never activated: both proxies still point to the implementations installed on 2021-10-15 (`0x8eB3b7D8498a6716904577b2579e1c313d48E347` and `0x2dbdCC6CAd1a5a11FD6337244407bC06162aAf92`). That check would not hold anyway. It can already be bypassed today when the out-of-gas happens one call deeper, for example in `WETH.withdraw`: the callback then reverts cleanly and returns enough gas to pass the check. Glamsterdam widens that window about 4×. It also lets a starved callback return far more than 1/64: state-creation gas is refunded immediately when a slot set in the same transaction is cleared, and is credited back to the caller when an inner frame reverts. The WETH path does both (`WETH.balanceOf[router]` is set by the transfer and cleared by `withdraw`, and the router reverts when the send fails). Mainnet fork tests also show the L1Unwrapper's callback needing up to 635,666 gas when the claimer is an EIP-7702 account whose delegate rejects the 2,300-gas fee transfer, above the 600,000 carried by WETH-to-ETH messages.

## What the upgrade includes

### CREATE2 token deployment

New bridged tokens are deployed with CREATE2, so their address is known before the first transfer:

- Address = `keccak256(0xff ++ TokenFactory ++ salt ++ keccak256(TokenProxy init code))[12:]`
- `salt` = the source chain token address. `TokenProxy` has no constructor arguments, so its init code is the same for every token and the address depends only on the **TokenFactory** and the **source token**.

| Contract          | Change                                                                                                                                                                                                                                                        |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `TokenProxy`      | No constructor arguments. The constructor stores the factory as an immutable. New `initialize(...)`, callable once and only by that factory, sets the image, name, symbol, decimals, owner, bridge and `DOMAIN_SEPARATOR`.                                    |
| `TokenFactory`    | `deploy(name, symbol, decimals, chainId, token)` runs `create2` with the token as salt, then calls `initialize`. Only the single `deployer` can deploy; it is set once with `setDeployer(mediator)` and never changed. New `predictTokenProxyAddress(token)`. |
| `BasicOmnibridge` | Passes the source token to `deploy`. New view `bridgedTokenAddressOrPredicted(nativeToken)`.                                                                                                                                                                  |

Unchanged: tokens already bridged keep their address (the stored pair wins), and the token logic (`PermittableToken` image), ownership and mint/burn flow stay the same.

Deploying a token now costs more, because the initialization code moved from the `TokenProxy` constructor into its runtime code (328 → 1,394 bytes). Before Glamsterdam the first transfer needs about 751k gas, already above the 600,000 default. Under Glamsterdam it needs the 4.3M–4.6M above. Design details: [`docs/deterministic-create2-token-deployment.md`](deterministic-create2-token-deployment.md).

### WETH router and L1Unwrapper fix

`ForeignOmnibridge` overrides `_receiverCallback` and requires the callback to succeed when the recipient is the WETH router or the L1Unwrapper:

```solidity
address public immutable WETH_OMNIBRIDGE_ROUTER;
address public immutable L1_UNWRAPPER;

constructor(
    string memory _suffix,
    address _wethOmnibridgeRouter,
    address _l1Unwrapper
) BasicOmnibridge(_suffix) {
    WETH_OMNIBRIDGE_ROUTER = _wethOmnibridgeRouter;
    L1_UNWRAPPER = _l1Unwrapper;
}

function _receiverCallback(address _recipient, address _token, uint256 _value, bytes memory _data)
    internal
    override
{
    address router = WETH_OMNIBRIDGE_ROUTER;
    address unwrapper = L1_UNWRAPPER;
    if ((router != address(0) && _recipient == router) || (unwrapper != address(0) && _recipient == unwrapper)) {
        (bool success, ) = _recipient.call(
            abi.encodeWithSelector(IERC20Receiver.onTokenBridged.selector, _token, _value, _data)
        );
        require(success, "callback failed");
    } else {
        super._receiverCallback(_recipient, _token, _value, _data);
    }
}
```

If `onTokenBridged` fails for any reason, out of gas included, the whole `handleNativeTokensAndCall` reverts, undoing the WETH transfer before it. The claim either completes in full or does not happen. The check does not read `gasleft()`, so it holds under any gas schedule.

Both addresses are constructor arguments, not hard-coded: on Ethereum mainnet the router is `0xa6439Ca0FCbA1d0F80df0bE6A17220feD9c9038a` and the L1Unwrapper is `0x3F615bA21Bc6Cc5D4a6D798c5950cc5c42937fbd`. `address(0)` means the chain has no such contract and turns its check off. The deploy and upgrade scripts check that a non-zero address has code and that its `bridge()` is the mediator.

`BasicOmnibridge._receiverCallback` keeps the old tolerant behaviour for every other recipient and now emits an event when the callback fails:

```solidity
event ReceiverCallbackFailed(address indexed recipient, address indexed token, uint256 value, bytes32 indexed messageId);
```

After the fix, a starved WETH router or L1Unwrapper claim ends as:

| Claim function               | Before                                               | After                                                                                    |
| ---------------------------- | ---------------------------------------------------- | ---------------------------------------------------------------------------------------- |
| `executeSignatures`          | Recorded as delivered, WETH stranded in the receiver | Recorded as **failed**; `requestFailedMessageFix` refunds the WETH on Gnosis (see below) |
| `safeExecuteSignaturesWith*` | Recorded as delivered, WETH stranded in the receiver | Whole transaction reverts; the message stays claimable                                   |

The refund goes to whoever sent the WETH into the bridge on Gnosis: usually the user for a router withdrawal, but the TornadoPool contract for Tornado Nova withdrawals through the L1Unwrapper.

### Claim routes on Ethereum

The AMB contracts do not change in this upgrade; only their `maxGasPerTx` parameters are raised (see [Gas limits raised with the upgrade](#gas-limits-raised-with-the-upgrade)).

A Gnosis → Ethereum message is claimed on the Foreign AMB by anyone holding the validator signatures, through one of three functions. They differ in how much gas the AMB forwards to the mediator:

| Claim function                                              | Gas forwarded to the mediator                                      |
| ----------------------------------------------------------- | ------------------------------------------------------------------ |
| `executeSignatures(data, signatures)`                       | Exactly the header gas limit                                       |
| `safeExecuteSignaturesWithGasLimit(data, signatures, _gas)` | The caller's `_gas`, even below the header gas limit               |
| `safeExecuteSignaturesWithAutoGasLimit(data, signatures)`   | Whatever gas is left in the transaction (63/64 of it, per EIP-150) |

Only `executeSignatures` respects the signed header gas limit. On the other two routes the caller decides how much gas the mediator, and so the receiver's callback, gets. For the WETH router and the L1Unwrapper, the mediator's check makes this harmless: a callback starved of gas reverts the claim, nothing is recorded, and anyone can send it again with more gas. Through `executeSignatures`, the 1,000,000 limit gives the worst L1Unwrapper case measured (635,666) enough gas to pay out. Together, the review found no WETH-to-ETH claim that can be stranded on any route, for regular accounts, EIP-7702 claimers and contract recipients; the L1Unwrapper results come from an equivalent build (see [What happens if the gas limits are not raised](#what-happens-if-the-gas-limits-are-not-raised)).

Other callback receivers on Ethereum keep today's exposure: through the two `safeExecuteSignatures*` functions a claimer can give them less than their header gas, and a failed callback only emits `ReceiverCallbackFailed` (the tokens are still delivered). A Foreign AMB code change that makes the header gas a minimum on every route would close this for every receiver, but it is not part of this upgrade.

A message signed with a limit that is itself too small keeps that limit after the fork. For example, an old 600,000 L1Unwrapper message claimed by an EIP-7702 claimer through `executeSignatures` fails, and the WETH is refunded on Gnosis instead of paid out as ETH. This is why old messages should be claimed before the Safe batches of the [upgrade procedure](#upgrade-procedure).

The Home AMB on Gnosis has no such routes: there, only validators execute messages, and they always forward exactly the header gas limit.

### Other changes in the same implementations

Not related to the fork, but shipped in the same upgrade:

- `_handleTokens` returns the amount actually delivered, so fee accounting on Ethereum uses the net amount for fee-on-transfer tokens.
- `migrateTo_3_3_0` is removed.

## Gas limits raised with the upgrade

Gas used does not change, only the gas reserved for each message.

| Chain    | Contract                                                                  | Parameter                                                                         | Now               | New       |
| -------- | ------------------------------------------------------------------------- | --------------------------------------------------------------------------------- | ----------------- | --------- |
| Gnosis   | Home AMB `0x75Df5AF045d91108662D8080fD1FEFAd6aA0bb59`                     | `maxGasPerTx` (cap for Gnosis → Ethereum messages)                                | 2,000,000         | 5,000,000 |
| Gnosis   | Omnibridge gas limit manager `0x68A3674028a785A8BCE19bA81B9ab7c9942BA3ED` | limit for `handleNativeTokensAndCall` (`0x867f7a4d`), used by WETH-to-ETH unwraps | 600,000 (default) | 1,000,000 |
| Gnosis   | same                                                                      | limit for `deployAndHandleBridgedTokens` (`0x2ae87cdd`)                           | 600,000 (default) | 4,800,000 |
| Gnosis   | same                                                                      | limit for `deployAndHandleBridgedTokensAndCall` (`0xd522cfd7`)                    | 600,000 (default) | 4,800,000 |
| Ethereum | Foreign AMB `0x4C36d2919e407f0Cc2Ee3c993ccF8ac26d9CE64e`                  | `maxGasPerTx` (cap for Ethereum → Gnosis messages)                                | 4,000,000         | 5,000,000 |
| Ethereum | ForeignOmnibridge `0x88ad09518695c6c3712AC10a214bE5109a655671`            | `requestGasLimit` (every Ethereum → Gnosis message)                               | 2,000,000         | 5,000,000 |

Each `maxGasPerTx` must be raised before the limits below it, because the setters refuse values above the cap. All other Gnosis → Ethereum messages keep the 600,000 default. The 850,000 deploy limit proposed earlier in `docs/deterministic-create2-token-deployment.md` is replaced by the values above.

The new limits leave about 458k of margin over the measured need for Gnosis → Ethereum deploys (4.8M) and 418k for Ethereum → Gnosis deploys (5M). A token name or symbol longer than 31 bytes costs about 100k extra per additional storage slot. The margins cover about four extra slots; a deploy that needs more fails and is refunded through `requestFailedMessageFix`.

The 1,000,000 unwrap limit covers the worst L1Unwrapper case measured (635,666 gas, an EIP-7702 claimer) when the claim goes through `executeSignatures`. On the routes where the claimer picks the gas, the mediator's check protects the WETH router and the L1Unwrapper whatever gas is chosen (see [Claim routes on Ethereum](#claim-routes-on-ethereum)).

## What happens if the gas limits are not raised

Glamsterdam makes deploying a new bridged token about 5× more expensive. Ordinary transfers cost 2–3× more but still fit today's limits. Figures are from the Glamsterdam review of the Gnosis bridges (2026-12-15).

| Parameter                                                          | Today → new | Needed after the fork | If left unchanged                                                                                                                                                                                              |
| ------------------------------------------------------------------ | ----------- | --------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Home AMB `maxGasPerTx`                                             | 2M → 5M     | at least 4.8M         | The deploy limits below cannot be set above 2M.                                                                                                                                                                |
| Gas limit manager, `deployAndHandleBridgedTokens` (and `…AndCall`) | 600k → 4.8M | 4.34M                 | Every Gnosis → Ethereum new-token bridge fails as soon as the new mediator is live (the CREATE2 deploy needs about 751k even before the fork), and so does every later transfer of that token.                 |
| Gas limit manager, `handleNativeTokensAndCall`                     | 600k → 1M   | 636k (L1Unwrapper)    | WETH router claims still succeed. An L1Unwrapper claim by an EIP-7702 claimer fails, and its refund goes to the address that sent the WETH on Gnosis (for Tornado Nova, the TornadoPool), not to the end user. |
| Foreign AMB `maxGasPerTx`                                          | 4M → 5M     | at least 4.58M        | `requestGasLimit` cannot be set above 4M.                                                                                                                                                                      |
| ForeignOmnibridge `requestGasLimit`                                | 2M → 5M     | 4.58M                 | After the fork, every Ethereum → Gnosis new-token bridge fails, and so does every later transfer of that token.                                                                                                |

No funds are lost: a failed message is refunded with `requestFailedMessageFix` on the sending chain.

A Gnosis → Ethereum message keeps the gas limit it was signed with, so a message signed before the batch still carries 600,000 after the fork. This is why the step 3 batches run well before the fork.

With the new limits, the review found no WETH-to-ETH claim that can be stranded on any claim route. The L1Unwrapper results were measured on an equivalent build (PR #6 `d60ee9f` with the same check).

### Related settings outside the mediators

- **Validator oracle `EXTRA_GAS_ABSOLUTE`: 250,000 → 500,000.** Without it, about half of the final affirmations on Gnosis revert after the fork, and about 12% of messages wait at 3 of 4 affirmations until someone resends them. No funds are lost. Every validator must run the updated oracle before the fork.
- **Information requests.** With the 5M cap, each `confirmInformation` callback needs about 5.5M of transaction gas, which still fits a 17M Gnosis block.

## Upgrade procedure

All steps happen before the Glamsterdam fork.

1. **Deploy the TokenFactory** on each chain with [`script/DeployTokenFactory.s.sol`](../script/DeployTokenFactory.s.sol), run by the Gnosis bridge deployer. It deploys through EIP-7997 and calls `setTokenImage`, `setDeployer(mediator)` and `transferOwnership(owner Safe)`. `TOKEN_IMAGE` is the chain's existing `PermittableToken` image.

   The factory address depends only on the deployer key and `TOKEN_FACTORY_SALT`, so the same key and salt give the same address on Gnosis and Ethereum. A factory stays bound to its mediator for good: any other mediator on the same chain needs a different salt, and the script reverts if the factory is already bound to another mediator.

2. **Deploy the mediator implementation** on each chain with [`script/UpgradeOmnibridge.s.sol`](../script/UpgradeOmnibridge.s.sol), run by the Gnosis bridge deployer: `MEDIATOR_SIDE` = `home` / `foreign`, `TOKEN_NAME_SUFFIX` = `" from Mainnet"` / `" from xDai"` (the suffixes of the live implementations; check the name of an existing bridged token), `NEW_TOKEN_FACTORY` = the step 1 factory, and on Ethereum `WETH_OMNIBRIDGE_ROUTER` = `0xa6439Ca0FCbA1d0F80df0bE6A17220feD9c9038a` and `L1_UNWRAPPER` = `0x3F615bA21Bc6Cc5D4a6D798c5950cc5c42937fbd` (both required on the foreign side; pass the zero address on a chain without one). The script reverts unless the proxy's upgradeability owner, the bridge owner and the factory owner are the same account. The signer is not the owner Safe, so the script only deploys the implementation and prints the upgrade batch (`setDeployer(proxy)` comes first only if the factory has no deployer yet) and the rollback batch.
3. **Upgrade and raise the gas limits** in one batched transaction from each chain's owner Safe. Start from the upgrade batch printed in step 2 and add the gas limit calls of [Gas limits raised with the upgrade](#gas-limits-raised-with-the-upgrade):

   **Gnosis**, from the owner Safe `0x7a48Dac683DA91e4faa5aB13D91AB5fd170875bd`:

   | #   | To                                                                | Function (selector)                                 | Parameters                                                                                        |
   | --- | ----------------------------------------------------------------- | --------------------------------------------------- | ------------------------------------------------------------------------------------------------- |
   | 1   | HomeOmnibridge proxy `0xf6A78083ca3e2a662D6dd1703c939c8aCE2e268d` | `upgradeTo(uint256,address)` (`0x3ad06d16`)         | `version` = current `version()` + 1 (9 today), `implementation` = Home implementation from step 2 |
   | 2   | HomeOmnibridge proxy `0xf6A78083ca3e2a662D6dd1703c939c8aCE2e268d` | `setTokenFactory(address)` (`0x2f73a9f8`)           | `_tokenFactory` = Gnosis TokenFactory from step 1                                                 |
   | 3   | Home AMB `0x75Df5AF045d91108662D8080fD1FEFAd6aA0bb59`             | `setMaxGasPerTx(uint256)` (`0x7bac29c7`)            | `_maxGasPerTx` = `5000000`                                                                        |
   | 4   | Gas limit manager `0x68A3674028a785A8BCE19bA81B9ab7c9942BA3ED`    | `setRequestGasLimit(bytes4,uint256)` (`0xd3131073`) | `_selector` = `0x2ae87cdd` (`deployAndHandleBridgedTokens`), `_gasLimit` = `4800000`              |
   | 5   | Gas limit manager `0x68A3674028a785A8BCE19bA81B9ab7c9942BA3ED`    | `setRequestGasLimit(bytes4,uint256)` (`0xd3131073`) | `_selector` = `0xd522cfd7` (`deployAndHandleBridgedTokensAndCall`), `_gasLimit` = `4800000`       |
   | 6   | Gas limit manager `0x68A3674028a785A8BCE19bA81B9ab7c9942BA3ED`    | `setRequestGasLimit(bytes4,uint256)` (`0xd3131073`) | `_selector` = `0x867f7a4d` (`handleNativeTokensAndCall`), `_gasLimit` = `1000000`                 |

   **Ethereum**, from the owner Safe `0x42F38ec5A75acCEc50054671233dfAC9C0E7A3F6`:

   | #   | To                                                                   | Function (selector)                          | Parameters                                                                                           |
   | --- | -------------------------------------------------------------------- | -------------------------------------------- | ---------------------------------------------------------------------------------------------------- |
   | 1   | ForeignOmnibridge proxy `0x88ad09518695c6c3712AC10a214bE5109a655671` | `upgradeTo(uint256,address)` (`0x3ad06d16`)  | `version` = current `version()` + 1 (7 today), `implementation` = Foreign implementation from step 2 |
   | 2   | ForeignOmnibridge proxy `0x88ad09518695c6c3712AC10a214bE5109a655671` | `setTokenFactory(address)` (`0x2f73a9f8`)    | `_tokenFactory` = Ethereum TokenFactory from step 1                                                  |
   | 3   | Foreign AMB `0x4C36d2919e407f0Cc2Ee3c993ccF8ac26d9CE64e`             | `setMaxGasPerTx(uint256)` (`0x7bac29c7`)     | `_maxGasPerTx` = `5000000`                                                                           |
   | 4   | ForeignOmnibridge proxy `0x88ad09518695c6c3712AC10a214bE5109a655671` | `setRequestGasLimit(uint256)` (`0xf3b83791`) | `_gasLimit` = `5000000`                                                                              |

   Every call is a plain call with value 0. Calls 1 and 2 are the upgrade batch printed in step 2; the rest are the gas limit calls.

   `upgradeTo` and `setTokenFactory` must never run separately: the new implementation only works with the new factory, and the old one calls `deploy` with four arguments. `setTokenFactory` is `onlyOwner`, so it cannot go through `upgradeToAndCall`, whose call comes from the proxy itself. Each `setMaxGasPerTx` must come before the limits below it, because the setters refuse values above the cap.

Note: claim all old Gnosis → Ethereum messages (signed with the 600,000 limit) before executing the step 3 batches.

- Execute the Gnosis batch before the Ethereum batch. Otherwise every Gnosis → Ethereum deploy message signed in between carries 600,000 and fails on the new Ethereum mediator (see [What happens if the gas limits are not raised](#what-happens-if-the-gas-limits-are-not-raised)).
- The new limits only apply to messages signed after the batch, so execute it well before the fork.
- Keep the rollback batch printed in step 2: it restores the old implementation and the old factory together.

The upgrade changes no storage layout and keeps all configuration (owner, limits, token pairs, fee settings).

Check after the upgrade, on each chain:

- `mediator.tokenFactory() == newFactory`, `mediator.getBridgeInterfacesVersion() == (4, 0, 0)`
- `factory.deployer() == mediator`, `factory.owner() == owner Safe`, `factory.tokenImage() == image`, `factory.getModuleInterfacesVersion() == (2, 0, 0)`
- Ethereum: `mediator.WETH_OMNIBRIDGE_ROUTER() == 0xa6439Ca0FCbA1d0F80df0bE6A17220feD9c9038a`
- Ethereum: `mediator.L1_UNWRAPPER() == 0x3F615bA21Bc6Cc5D4a6D798c5950cc5c42937fbd`
- `mediator.bridgedTokenAddressOrPredicted(token)` returns the stored address for a token already bridged, and `factory.predictTokenProxyAddress(token)` for one never bridged.
- Bridge a token that was never bridged and check it lands at `mediator.bridgedTokenAddressOrPredicted(token)`.

## Impact on users and integrators

| If you…                                                     | What changes                                                                                                                       | What to do                                                                                                                                                                                              |
| ----------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Have pending Gnosis → Ethereum withdrawals                  | Messages signed with the old 600,000 limit are not safe after the fork                                                             | Claim them before the cutoff; the bridge operator claims the rest                                                                                                                                       |
| Claim Gnosis → Ethereum messages with `executeSignatures`   | Messages reserve more gas: 1M for WETH-to-ETH unwraps, 4.8M for new-token deploys, 600k for the rest                               | Set the transaction gas limit to about 1.05M+ for unwraps and about 4.9–5M+ for deploys                                                                                                                 |
| Claim with `safeExecuteSignaturesWith*`                     | A WETH router or L1Unwrapper claim with too little gas reverts instead of stranding the WETH                                       | Pass `_gas` ≥ the header gas limit (1M for unwraps); for auto gas send about 1.6M+ transaction gas. On revert, send again with more gas                                                                 |
| Estimate gas for claims                                     | Estimates made before the fork are too low after it                                                                                | Estimate under Glamsterdam rules and keep a margin                                                                                                                                                      |
| Receive tokens with a callback (`*AndCall`) on either chain | Failed callbacks of receivers other than the WETH router and L1Unwrapper emit `ReceiverCallbackFailed`; tokens are still delivered | Watch `ReceiverCallbackFailed`. Through `executeSignatures` and on Gnosis your receiver gets exactly its header gas; through `safeExecuteSignatures*` on Ethereum the claimer chooses the gas, as today |
| Look up bridged token addresses                             | New bridged tokens are deployed with CREATE2                                                                                       | Use `mediator.bridgedTokenAddressOrPredicted(token)`. Existing token addresses do not change                                                                                                            |
| Deploy the mediator on another network                      | The WETH router and the L1Unwrapper are `ForeignOmnibridge` constructor arguments                                                  | Pass your network's addresses, or `address(0)` for any that does not exist                                                                                                                              |

Ethereum → Gnosis messages now all carry 5M gas. Validators pay for executing them on Gnosis, so senders on Ethereum see no change. Bridge fees do not change.

## Tests

| File                                               | What it checks                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| -------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `test-foundry/factory/TokenFactory.t.sol`          | CREATE2 deploy, address prediction, single set-once deployer, access control                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| `test-foundry/omnibridge/ForeignOmnibridge.t.sol`  | WETH router and L1Unwrapper callbacks must succeed; other receivers keep the best-effort callback; `address(0)` disables each required-callback check                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| `test-foundry/omnibridge/OmnibridgeCommonTest.sol` | `_handleTokens` reports the delivered amount for fee-on-transfer tokens                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| `test-foundry/script/UpgradeOmnibridge.t.sol`      | The upgrade script builds the correct upgrade and rollback batches; checks the WETH router and L1Unwrapper addresses                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| `test-e2e/BasicOmnibridgeReceiverCallback.t.sol`   | Mainnet fork: a starved WETH router claim reverts or fails recoverably instead of stranding WETH. For the real L1Unwrapper (fee to `tx.origin`, a claimer and a recipient that reject the 2,300-gas send): every case pays at a 1M header, a starved header fails recoverably, sweeps over `_gas` and auto-gas budgets find no stranded claim, and a malformed payload fails and is refundable instead of stranding. Under today's gas rules only the malformed-payload test fails without the L1Unwrapper check: running out of gas strands an L1Unwrapper claim only under Glamsterdam's costs |
| `test-e2e/UpgradeProcedure.t.sol`                  | Ethereum and Gnosis forks: runs steps 1 to 3 against the production mediators (the factories, the implementations, then each chain's Safe batch: upgrade and the six gas parameters, executed by the bridge owner), bridges a new token each way, and checks the predicted address and the new header gas of each message                                                                                                                                                                                                                                                                        |

```sh
forge test -vvv
FOREIGN_RPC_URL=<Ethereum RPC> HOME_RPC_URL=<Gnosis RPC> FOUNDRY_PROFILE=e2e forge test
```

The fork tests run under `cancun` rules (set in the `e2e` profile), not Glamsterdam's, so their gas figures differ from the Glamsterdam figures above. Running them under Glamsterdam rules needs a Foundry version that accepts `evm_version = "amsterdam"`: the review used forge 1.8.5, and 1.6.0 rejects it.

## Verifying deployed implementations

| Chain    | Contract                         | Address                                                                                                                  |
| -------- | -------------------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| Ethereum | TokenFactory                     | [`0x35b3d71119b8413a85DcB3680e22E7508dB89495`](https://etherscan.io/address/0x35b3d71119b8413a85DcB3680e22E7508dB89495)  |
| Ethereum | ForeignOmnibridge implementation | [`0xb2343e1D34250E0B241d8f84894F00147e258584`](https://etherscan.io/address/0xb2343e1D34250E0B241d8f84894F00147e258584)  |
| Gnosis   | TokenFactory                     | [`0x35b3d71119b8413a85DcB3680e22E7508dB89495`](https://gnosisscan.io/address/0x35b3d71119b8413a85DcB3680e22E7508dB89495) |
| Gnosis   | HomeOmnibridge implementation    | [`0x0bE3b7483F728791eb0C6b2370F63b1455b58937`](https://gnosisscan.io/address/0x0bE3b7483F728791eb0C6b2370F63b1455b58937) |

[`verify.sh`](../verify.sh) rebuilds `HomeOmnibridge`, `ForeignOmnibridge` and `TokenFactory` from the working tree with a pinned toolchain and compares them with the contracts of this upgrade deployed on Ethereum and Gnosis. Run it from this branch:

```
./verify.sh
```

Expect `MATCH` on all four and exit code 0. The new implementations are deployed but not active until step 3: on 2026-12-17 the proxies still pointed to `0x8eB3b7D8…` (Ethereum) and `0x2dbdCC6C…` (Gnosis).

```
=== ForeignOmnibridge (Ethereum)  (0xb2343e1d34250e0b241d8f84894f00147e258584)
  patching SUFFIX @19795  0x2066726f6d207844616900000000000000000000000000000000000000000000
  patching SUFFIX_SIZE @19928  0x000000000000000000000000000000000000000000000000000000000000000a
  patching WETH_OMNIBRIDGE_ROUTER @6974  0x000000000000000000000000a6439ca0fcba1d0f80df0be6a17220fed9c9038a
  patching WETH_OMNIBRIDGE_ROUTER @15026  0x000000000000000000000000a6439ca0fcba1d0f80df0be6a17220fed9c9038a
  patching L1_UNWRAPPER @10694  0x0000000000000000000000003f615ba21bc6cc5d4a6d798c5950cc5c42937fbd
  patching L1_UNWRAPPER @15059  0x0000000000000000000000003f615ba21bc6cc5d4a6d798c5950cc5c42937fbd
  local  : 24233 bytes  sha256(hex) cbc513b05decac7aab3e9d8245c507d3dbbb11c25d7738028eaa044d14229f7f
  onchain: 24233 bytes  sha256(hex) cbc513b05decac7aab3e9d8245c507d3dbbb11c25d7738028eaa044d14229f7f
  MATCH

=== HomeOmnibridge (Gnosis)  (0x0bE3b7483F728791eb0C6b2370F63b1455b58937)
  patching SUFFIX @19624  0x2066726f6d204d61696e6e657400000000000000000000000000000000000000
  patching SUFFIX_SIZE @19757  0x000000000000000000000000000000000000000000000000000000000000000d
  local  : 24485 bytes  sha256(hex) f9be27b4a74287f16efb857024dfa2e16dace88db72b592b48c12983bd2f6aaa
  onchain: 24485 bytes  sha256(hex) f9be27b4a74287f16efb857024dfa2e16dace88db72b592b48c12983bd2f6aaa
  MATCH

=== TokenFactory (Ethereum)  (0x35b3d71119b8413a85DcB3680e22E7508dB89495)
  local  : 3387 bytes  sha256(hex) e20d673ca9dce6ecd5a2cf3bd246da7c38092892879e39e56e7634c9399b462b
  onchain: 3387 bytes  sha256(hex) e20d673ca9dce6ecd5a2cf3bd246da7c38092892879e39e56e7634c9399b462b
  MATCH

=== TokenFactory (Gnosis)  (0x35b3d71119b8413a85DcB3680e22E7508dB89495)
  local  : 3387 bytes  sha256(hex) e20d673ca9dce6ecd5a2cf3bd246da7c38092892879e39e56e7634c9399b462b
  onchain: 3387 bytes  sha256(hex) e20d673ca9dce6ecd5a2cf3bd246da7c38092892879e39e56e7634c9399b462b
  MATCH

OK: all deployed contracts match the local build.
```

### Why deployed bytecode differs from the local build

The runtime bytecode on the explorer does not match `deployedBytecode.object` in `out/*.json` byte for byte, for two reasons. `verify.sh` handles both.

**1. Immutables (mediators only).** `BasicOmnibridge` stores the bridged-token name suffix in two immutables, and `ForeignOmnibridge` adds the two contracts whose callbacks must not fail:

```solidity
// BasicOmnibridge
uint256 private immutable SUFFIX_SIZE;
bytes32 private immutable SUFFIX;

// ForeignOmnibridge
address public immutable WETH_OMNIBRIDGE_ROUTER;
address public immutable L1_UNWRAPPER;
```

Immutable values are not known at compile time. solc emits 32 zero bytes at each use site and records the offsets under `deployedBytecode.immutableReferences`; the constructor writes the real values, taken from its arguments, into the runtime code at deployment. The local artifact is therefore a template, and the explorer shows the filled-in copy. `verify.sh` finds each immutable by name in the compiler AST, because the ids in `immutableReferences` change whenever the sources do, and writes the expected value into its slots.

**2. Remappings (all three contracts).** The bytecode ends with the IPFS hash of the compiler metadata, which commits to the source files and the compiler settings, including the import remappings. forge adds remappings it detects in `node_modules`, and the result varies between setups. The deployed contracts were compiled with one that a plain `forge build` of this repo does not always pick up:

```
node_modules/prettier-plugin-solidity/:@solidity-parser/parser/=node_modules/prettier-plugin-solidity/node_modules/@solidity-parser/parser/
```

No contract imports through it, so it changes only the metadata hash, never the executable code. `verify.sh` turns the detection off and pins the full list. `TokenFactory` contains the hash twice: its own, and the one in the `TokenProxy` creation code it embeds.

With the remappings pinned, every remaining difference falls inside the immutable slots:

|                                | ForeignOmnibridge (Ethereum)    | HomeOmnibridge (Gnosis)   | TokenFactory (both chains) |
| ------------------------------ | ------------------------------- | ------------------------- | -------------------------- |
| runtime size                   | 24,233 bytes, equal             | 24,485 bytes, equal       | 3,387 bytes, equal         |
| differing bytes                | 91                              | 14                        | 0                          |
| all inside immutable slots     | yes                             | yes                       | no immutables              |
| `SUFFIX` slot                  | `" from xDai"` @ 19795          | `" from Mainnet"` @ 19624 | -                          |
| `SUFFIX_SIZE` slot             | `10` @ 19928                    | `13` @ 19757              | -                          |
| `WETH_OMNIBRIDGE_ROUTER` slots | `0xa6439Ca0…` @ 6974 and 15026  | -                         | -                          |
| `L1_UNWRAPPER` slots           | `0x3F615bA2…` @ 10694 and 15059 | -                         | -                          |
| trailing metadata hash         | identical                       | identical                 | identical                  |

Writing the values into the slots reproduces the on-chain bytecode exactly, on both chains. The matching metadata hash separately confirms that the contracts were built from these sources with the settings in `foundry.toml`: solc 0.7.5, optimizer enabled, 200 runs, `istanbul`.
