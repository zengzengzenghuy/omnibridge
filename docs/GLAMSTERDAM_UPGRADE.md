# Glamsterdam upgrade: CREATE2 token deployment and WETH router fix for the Omnibridge

Before Ethereum's Glamsterdam hard fork, both Omnibridge mediators must be upgraded and six gas limits raised. Glamsterdam makes creating state much more expensive, and the gas limits signed into bridge messages today become too small. Without this upgrade, the first transfer of any new token fails in both directions, and some WETH-to-ETH claims can be recorded as delivered while the ETH never reaches the user. The upgrade deploys new bridged tokens with CREATE2 through a new `TokenFactory`, makes a failed WETH router or L1Unwrapper callback revert the whole claim, and raises the gas limits so that both paths fit under the new gas costs.

|                      |                                                                                                                                                                                                                         |
| -------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Contracts to upgrade | HomeOmnibridge proxy [`0xf6A78083ca3e2a662D6dd1703c939c8aCE2e268d`](https://gnosisscan.io/address/0xf6A78083ca3e2a662D6dd1703c939c8aCE2e268d) (Gnosis)                                                                  |
|                      | ForeignOmnibridge proxy [`0x88ad09518695c6c3712AC10a214bE5109a655671`](https://etherscan.io/address/0x88ad09518695c6c3712AC10a214bE5109a655671) (Ethereum)                                                              |
| New contracts        | One `TokenFactory` per chain, deployed through the EIP-7997 factory `0x4e59b44847b379578588920cA78FbF26c0B4956C`                                                                                                        |
| New implementations  | `HomeOmnibridge` and `ForeignOmnibridge` from branch `feat/create2-tokendeploy`                                                                                                                                         |
| Owners               | Gnosis Safe `0x7a48Dac683DA91e4faa5aB13D91AB5fd170875bd`; Ethereum Safe `0x42F38ec5A75acCEc50054671233dfAC9C0E7A3F6`                                                                                                    |
| Code changed         | `BasicOmnibridge.sol`, `ForeignOmnibridge.sol`, `HomeOmnibridge.sol`, `OmnibridgeInfo.sol`, `TokenFactory.sol`, `TokenProxy.sol`                                                                                        |
| Shipped alongside    | Foreign AMB proxy `0x4C36d2919e407f0Cc2Ee3c993ccF8ac26d9CE64e` (Ethereum) gets a new implementation that enforces the signed gas limit on every claim. See [Foreign AMB change](#foreign-amb-change-shipped-alongside). |

## Why the upgrade is needed

Glamsterdam (EIP-8037 and EIP-8038) makes creating state much more expensive: new storage slots, new accounts and deployed contract code. Every bridge message carries a fixed **header gas limit**, signed by the validators and chosen by the sending side:

- Gnosis → Ethereum: from the gas limit manager `0x68A3674028a785A8BCE19bA81B9ab7c9942BA3ED`, 600,000 by default, capped by the Home AMB's `maxGasPerTx` (2,000,000).
- Ethereum → Gnosis: the ForeignOmnibridge's `requestGasLimit` (2,000,000), capped by the Foreign AMB's `maxGasPerTx` (4,000,000).

Several of today's limits become too small, which causes two problems in the Omnibridge.

**1. The first transfer of any new token fails.** The first bridge of a token deploys its bridged copy (`deployAndHandleBridgedTokens`). With CREATE2 deployment, measured under Glamsterdam rules, that call needs 4,342,392 gas on Ethereum (Gnosis → Ethereum) and 4,581,780 gas on Gnosis (Ethereum → Gnosis). Today's limits are 600,000 and 2,000,000, and the AMB caps (2M and 4M) do not allow a high enough value. The caps and the limits must both go up.

**2. WETH-to-ETH claims can get stuck.** A user bridging WETH back to Ethereum as native ETH sends `handleNativeTokensAndCall` to the `WETHOmnibridgeRouter`. On Ethereum the mediator first transfers the WETH to the router, then calls `router.onTokenBridged`, which unwraps it and sends ETH to the user. The live mediator ignores a failed callback, and claims are permissionless, so whoever sends the claim chooses the gas. If the mediator has enough gas to finish but the callback runs out:

1. the callback fails and the mediator ignores it;
2. the mediator call succeeds, so the AMB marks the message as relayed with status `true`;
3. the WETH stays in the router. The message cannot be claimed again or refunded (`requestFailedMessageFix` requires a failed status), and the router holds no per-user accounting.

The `L1Unwrapper` (`0x3F615bA21Bc6Cc5D4a6D798c5950cc5c42937fbd`) unwraps bridged WETH in its `onTokenBridged` callback the same way, so its claims have the same problem.

The currently deployed mediator guards this with a 63/64 gas check: after a failed callback it reverts if the leftover gas looks like an out-of-gas. Glamsterdam breaks that check. State-creation gas is refunded immediately when a slot set in the same transaction is cleared, and is credited back to the caller when an inner frame reverts. The WETH path does both (`WETH.balanceOf[router]` is set by the transfer and cleared by `withdraw`, and the router reverts when the send fails), so a starved callback can return far more than 1/64 and the check lets the claim settle with the WETH stranded. Mainnet fork tests also show the unwrap callback needing up to 635,666 gas when the user is an EIP-7702 account, above the 600,000 carried by WETH-to-ETH messages.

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

| Claim function               | Before                                               | After                                                                        |
| ---------------------------- | ---------------------------------------------------- | ---------------------------------------------------------------------------- |
| `executeSignatures`          | Recorded as delivered, WETH stranded in the receiver | Recorded as **failed**; `requestFailedMessageFix` refunds the WETH on Gnosis |
| `safeExecuteSignaturesWith*` | Recorded as delivered, WETH stranded in the receiver | Whole transaction reverts; the message stays claimable                       |

### Foreign AMB change shipped alongside

The AMB contracts are not part of this repository, but the WETH router fix depends on one change to the Foreign AMB on Ethereum, upgraded in the same window.

A Gnosis → Ethereum message is claimed on the Foreign AMB by anyone holding the validator signatures, through one of three functions. They differ in how much gas the AMB forwards to the mediator:

| Claim function                                              | Gas forwarded to the mediator today                                | After the AMB upgrade                                          |
| ----------------------------------------------------------- | ------------------------------------------------------------------ | -------------------------------------------------------------- |
| `executeSignatures(data, signatures)`                       | Exactly the header gas limit                                       | Unchanged                                                      |
| `safeExecuteSignaturesWithGasLimit(data, signatures, _gas)` | The caller's `_gas`, even below the header gas limit               | Reverts if `_gas` is below the header gas limit                |
| `safeExecuteSignaturesWithAutoGasLimit(data, signatures)`   | Whatever gas is left in the transaction (63/64 of it, per EIP-150) | Reverts unless the gas it forwards covers the header gas limit |

Today only `executeSignatures` respects the signed header gas limit. On the other two routes the caller decides how much gas the mediator, and so the WETH router callback, gets, so raising the header gas limit alone does not protect them. After the AMB upgrade the header gas limit is a minimum on every route: a caller can add gas but never take it away. A reverted claim records nothing, so the message stays claimable and anyone can send it again with more gas.

The AMB change guarantees the signed amount, nothing more. A message signed with a limit that is itself too small (the old 600,000 for WETH-to-ETH unwraps) is not protected, which is why old messages must be claimed before the fork (step 2 of the [upgrade procedure](#upgrade-procedure)).

The Home AMB on Gnosis needs no such change: there, only validators execute messages, and they always forward exactly the header gas limit.

### Other changes in the same implementations

Not related to the fork, but shipped in the same upgrade:

- `_handleTokens` returns the amount actually delivered, so fee accounting on Ethereum uses the net amount for fee-on-transfer tokens.
- `migrateTo_3_3_0` is removed.
- Low-severity audit findings are fixed.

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

The 4.8M deploy limits leave about 458k (Gnosis → Ethereum) and 418k (Ethereum → Gnosis) of margin over the measured need. Token names or symbols longer than 31 bytes cost about 100k extra per storage slot; such a deploy fails and is refunded through `requestFailedMessageFix`.

The 1,000,000 unwrap limit only protects claims together with the [Foreign AMB change](#foreign-amb-change-shipped-alongside): without it, `safeExecuteSignaturesWithGasLimit` and `safeExecuteSignaturesWithAutoGasLimit` can still pass the mediator less than the header gas. With both, mainnet fork tests under Glamsterdam rules found no strandable WETH-to-ETH claim, for regular accounts, EIP-7702 accounts and contract recipients.

## Upgrade procedure

All steps happen before the Glamsterdam fork.

1. **Raise the gas limits** in the table above. Steps on Gnosis (`setMaxGasPerTx(5000000)`, then the three `setRequestGasLimit` calls) can be one Safe batch; steps on Ethereum (`setMaxGasPerTx(5000000)`, then `setRequestGasLimit(5000000)`) another. This must come first: even before the fork, a CREATE2 deploy needs more than 600,000.
2. **Clear old messages.** Every Gnosis → Ethereum message signed with the old 600,000 limit must be claimed on Ethereum before the fork. Claiming is permissionless, so the bridge operator claims whatever users have not.
3. **Deploy the TokenFactory** on each chain with [`script/DeployTokenFactory.s.sol`](../script/DeployTokenFactory.s.sol). It deploys through EIP-7997 and calls `setTokenImage`, `setDeployer(mediator)` and `transferOwnership(owner Safe)`.

   | Chain    | `MEDIATOR`        | `TOKEN_IMAGE`                                | `FACTORY_OWNER` |
   | -------- | ----------------- | -------------------------------------------- | --------------- |
   | Gnosis   | HomeOmnibridge    | `0x199084efbd7fe14d217BBF22FDC6E2eD7266dDD4` | Gnosis Safe     |
   | Ethereum | ForeignOmnibridge | `0x7c24d0061b484B267F286aa2DCe891220Db254b3` | Ethereum Safe   |

   The factory address depends only on the deployer key and `TOKEN_FACTORY_SALT`; use a different salt for each mediator.

4. **Deploy the mediator implementation** on each chain with [`script/UpgradeOmnibridge.s.sol`](../script/UpgradeOmnibridge.s.sol): `MEDIATOR_SIDE` = `home` / `foreign`, `TOKEN_NAME_SUFFIX` = `" from Mainnet"` / `" from xDai"`, `NEW_TOKEN_FACTORY` = the step 3 factory, and on Ethereum `WETH_OMNIBRIDGE_ROUTER` = `0xa6439Ca0FCbA1d0F80df0bE6A17220feD9c9038a` and `L1_UNWRAPPER` = `0x3F615bA21Bc6Cc5D4a6D798c5950cc5c42937fbd` (both required on the foreign side; pass the zero address on a chain without one). It prints the upgrade batch and the rollback batch.
5. **Upgrade** from each chain's Safe, in one `MultiSendCallOnly` transaction: `upgradeTo(version + 1, newImplementation)`, then `setTokenFactory(newTokenFactory)`. The two calls must never run separately: the new implementation only works with the new factory, and the old one calls `deploy` with four arguments.

- Step 1 & 5 may be executed in one batch Safe tx per chain.
- Keep the rollback batch printed in step 4: it restores the old implementation and the old factory together.

The upgrade changes no storage layout and keeps all configuration (owner, limits, token pairs, fee settings).

Around the fork, briefly pause onboarding of new tokens from Ethereum. Validators execute Ethereum → Gnosis messages after about 35 minutes, so a deploy message sent in that window with the old 2M limit can execute after the fork and fail. It can be refunded through `requestFailedMessageFix`.

Check after the upgrade, on each chain:

- `mediator.tokenFactory() == newFactory`, `mediator.getBridgeInterfacesVersion() == (4, 0, 0)`
- `factory.deployer() == mediator`, `factory.owner() == owner Safe`, `factory.tokenImage() == image`, `factory.getModuleInterfacesVersion() == (2, 0, 0)`
- Ethereum: `mediator.WETH_OMNIBRIDGE_ROUTER() == 0xa6439Ca0FCbA1d0F80df0bE6A17220feD9c9038a`
- Ethereum: `mediator.L1_UNWRAPPER() == 0x3F615bA21Bc6Cc5D4a6D798c5950cc5c42937fbd`
- Bridge a token that was never bridged and check it lands at `mediator.bridgedTokenAddressOrPredicted(token)`.

## Impact on users and integrators

| If you…                                                     | What changes                                                                                                                               | What to do                                                                                                                              |
| ----------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------- |
| Have pending Gnosis → Ethereum withdrawals                  | Messages signed with the old 600,000 limit are not safe after the fork                                                                     | Claim them before the cutoff; the bridge operator claims the rest                                                                       |
| Claim Gnosis → Ethereum messages with `executeSignatures`   | Messages reserve more gas: 1M for WETH-to-ETH unwraps, 4.8M for new-token deploys, 600k for the rest                                       | Set the transaction gas limit to about 1.05M+ for unwraps and about 4.9–5M+ for deploys                                                 |
| Claim with `safeExecuteSignaturesWith*`                     | A failed WETH router or L1Unwrapper callback reverts the claim, and the AMB reverts claims that give the mediator less than the header gas | Pass `_gas` ≥ the header gas limit; for auto gas send about 1.6M+ transaction gas for a 1M message. On revert, send again with more gas |
| Estimate gas for claims                                     | Estimates made before the fork are too low after it                                                                                        | Estimate under Glamsterdam rules and keep a margin                                                                                      |
| Receive tokens with a callback (`*AndCall`) on either chain | Failed callbacks of receivers other than the WETH router and L1Unwrapper emit `ReceiverCallbackFailed`; tokens are still delivered         | Watch `ReceiverCallbackFailed`. Your receiver gets its header gas, not more                                                             |
| Look up bridged token addresses                             | New bridged tokens are deployed with CREATE2                                                                                               | Use `mediator.bridgedTokenAddressOrPredicted(token)`. Existing token addresses do not change                                            |
| Deploy the mediator on another network                      | The WETH router and the L1Unwrapper are `ForeignOmnibridge` constructor arguments                                                          | Pass your network's addresses, or `address(0)` for any that does not exist                                                              |

Ethereum → Gnosis messages now all carry 5M gas. Validators pay for executing them on Gnosis, so senders on Ethereum see no change. Bridge fees do not change.

## Tests

| File                                               | What it checks                                                                                                                                             |
| -------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `test-foundry/factory/TokenFactory.t.sol`          | CREATE2 deploy, address prediction, single set-once deployer, access control                                                                               |
| `test-foundry/omnibridge/ForeignOmnibridge.t.sol`  | WETH router and L1Unwrapper callbacks must succeed; other receivers keep the lenient callback; `address(0)` disables each strict check                     |
| `test-foundry/omnibridge/OmnibridgeCommonTest.sol` | `_handleTokens` reports the delivered amount for fee-on-transfer tokens                                                                                    |
| `test-foundry/script/UpgradeOmnibridge.t.sol`      | The upgrade script builds the correct upgrade and rollback batches; checks the WETH router and L1Unwrapper addresses                                       |
| `test-e2e/BasicOmnibridgeReceiverCallback.t.sol`   | Mainnet fork: a starved WETH router claim reverts or fails recoverably instead of stranding WETH                                                           |
| `test-e2e/UpgradeProcedure.t.sol`                  | Ethereum and Gnosis forks: runs the upgrade procedure against the production mediators, then bridges a new token each way and checks the predicted address |

```sh
forge test -vvv
FOREIGN_RPC_URL=<Ethereum RPC> HOME_RPC_URL=<Gnosis RPC> FOUNDRY_PROFILE=e2e forge test
```

The fork tests run under the EVM rules Foundry currently ships, not Glamsterdam's, so their gas figures differ from the Glamsterdam figures above.

## Verifying deployed implementations

[`verify.sh`](../verify.sh) rebuilds `HomeOmnibridge` and `ForeignOmnibridge` from the working tree and compares them with the implementations deployed on Ethereum and Gnosis. The new implementations are not deployed yet: once they are, set their addresses in `verify.sh` and run it from this branch:

```
./verify.sh
```

Expect `MATCH` on both and exit code 0. The output below is from the current (pre-upgrade) implementations; the offsets, sizes and hashes will differ for the new ones:

```
=== ForeignOmnibridge (Ethereum)
  patching SUFFIX      @19913  " from xDai"
  patching SUFFIX_SIZE @20046  10
  local  : 23586 bytes  sha256(hex) f78beadad268c5747f5f25bac6f3e99b7857c20037b0586d91486897e5890529
  onchain: 23586 bytes  sha256(hex) f78beadad268c5747f5f25bac6f3e99b7857c20037b0586d91486897e5890529
  MATCH

=== HomeOmnibridge (Gnosis)
  patching SUFFIX      @19722  " from Mainnet"
  patching SUFFIX_SIZE @19855  13
  local  : 24289 bytes  sha256(hex) 1a4fd4f2d1b16add488dcfaec3b86d829e80ec19de8fdea201f6730daeb66b90
  onchain: 24289 bytes  sha256(hex) 1a4fd4f2d1b16add488dcfaec3b86d829e80ec19de8fdea201f6730daeb66b90
  MATCH

OK: both implementations match the local build.
```

### Why deployed bytecode differs from the local build

The runtime bytecode on the explorer never matches `deployedBytecode.object` in `out/*.json` byte for byte, because `BasicOmnibridge` stores the bridged-token name suffix in two **immutables**:

```solidity
uint256 private immutable SUFFIX_SIZE;
bytes32 private immutable SUFFIX;
```

Immutable values are not known at compile time. solc emits 32 zero bytes at each use site and records the offsets under `deployedBytecode.immutableReferences`; the constructor writes the real values, derived from its `_suffix` argument, into the runtime code at deployment. The local artifact is therefore a template, and the explorer shows the filled-in copy. Every differing byte falls inside those two slots:

|                            | ForeignOmnibridge (Ethereum) | HomeOmnibridge (Gnosis)   |
| -------------------------- | ---------------------------- | ------------------------- |
| runtime size               | 23,586 bytes, equal          | 24,289 bytes, equal       |
| differing bytes            | 11                           | 14                        |
| all inside immutable slots | yes                          | yes                       |
| `SUFFIX` slot              | `" from xDai"` @ 19913       | `" from Mainnet"` @ 19722 |
| `SUFFIX_SIZE` slot         | `10` @ 20046                 | `13` @ 19855              |
| trailing metadata hash     | identical                    | identical                 |

Writing the two values into the artifact's placeholder slots reproduces the on-chain bytecode exactly, on both chains. The matching trailing CBOR metadata hash (the IPFS hash of the compiler metadata, which commits to the source files and settings) separately confirms both implementations were built from these sources with the settings in `foundry.toml`: solc 0.7.5, optimizer enabled, 200 runs, `istanbul`.

This is the entire difference between the local `forge build` output and the bytecode on the explorer:

```
ForeignOmnibridge  @19913  SUFFIX
  local build : 0x0000000000000000000000000000000000000000000000000000000000000000
  explorer    : 0x2066726f6d207844616900000000000000000000000000000000000000000000   " from xDai"
ForeignOmnibridge  @20046  SUFFIX_SIZE
  local build : 0x0000000000000000000000000000000000000000000000000000000000000000
  explorer    : 0x000000000000000000000000000000000000000000000000000000000000000a   10

HomeOmnibridge     @19722  SUFFIX
  local build : 0x0000000000000000000000000000000000000000000000000000000000000000
  explorer    : 0x2066726f6d204d61696e6e657400000000000000000000000000000000000000   " from Mainnet"
HomeOmnibridge     @19855  SUFFIX_SIZE
  local build : 0x0000000000000000000000000000000000000000000000000000000000000000
  explorer    : 0x000000000000000000000000000000000000000000000000000000000000000d   13
```

The new implementations from this upgrade use the same immutables, so the same patching applies to them once deployed. `ForeignOmnibridge` also has the `WETH_OMNIBRIDGE_ROUTER` and `L1_UNWRAPPER` immutables, which `verify.sh` does not patch yet.
