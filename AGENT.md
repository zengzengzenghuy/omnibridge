# Notes for agents and developers

What you need to work on this repo without looking things up on-chain. On-chain values were read on
**2026-11-06** (gas limits re-checked **2026-11-11**; mediator implementations, versions and token factories
**2026-12-17**); they change through governance, so re-check them before relying on them for anything that ships.

**This branch is ahead of production.** It adds CREATE2 bridged-token deployment
(`docs/deterministic-create2-token-deployment.md`) and the WETH router / L1Unwrapper callback fix (`docs/GLAMSTERDAM_UPGRADE.md`).
The contracts are **deployed but not active** (as of 2026-12-17): the owner Safes have not run the upgrade batches yet.

| New contract | Ethereum | Gnosis |
| --- | --- | --- |
| Mediator implementation | `0xb2343e1d34250e0b241d8f84894f00147e258584` | `0x0bE3b7483F728791eb0C6b2370F63b1455b58937` |
| `TokenFactory` (bound to the proxy, owned by the Safe) | `0x35b3d71119b8413a85DcB3680e22E7508dB89495` | same address |

Until then the proxies still run the implementations installed on 2021-10-15 (Ethereum
`0x8eB3b7D8498a6716904577b2579e1c313d48E347`, Gnosis `0x2dbdCC6CAd1a5a11FD6337244407bC06162aAf92`), which ignore a
failed callback, with the old token factories. An older fix with a 63/64 gas check is also deployed (`0x00e7097e…`,
`0x992685a4…`) but was never activated; this upgrade replaces it.

## Repo layout

| Path | What it is |
| --- | --- |
| `contracts/` | Solidity 0.7.5 sources. Mediators: `upgradeable_contracts/HomeOmnibridge.sol` (Gnosis Chain), `ForeignOmnibridge.sol` (Ethereum), both on `BasicOmnibridge.sol`. Modules (token factory, fee manager, gas limit manager, forwarding rules) in `upgradeable_contracts/modules/`. Mocks in `mocks/`. |
| `precompiled/` | `ERC677BridgeToken.json`, `PermittableToken.json`: solc 0.4.24 artifacts. `PermittableToken` is the token image every bridged token proxies to. Deploy them from the `bytecode` field (see `test-foundry/utils/TestHelpers.sol`). |
| `test/` | Truffle JS tests (`yarn test`, needs Docker). Kept alongside Foundry. |
| `test-foundry/` | Foundry unit tests. `omnibridge/` is a port of `test/omnibridge/common.test.js`; `factory/TokenFactory.t.sol` covers CREATE2 prediction, deploy and access control. |
| `test-e2e/` | Foundry fork tests against Ethereum + Gnosis Chain with the production AMBs. Profile `e2e`. `*To*.t.sol` bridge through a fresh mediator pair; `Upgrade.t.sol` upgrades the production proxies; `UpgradeProcedure.t.sol` runs the upgrade procedure of `docs/GLAMSTERDAM_UPGRADE.md` (factories, implementations, then one Safe batch per chain with the upgrade and the gas parameters) end to end; `BasicOmnibridgeReceiverCallback.t.sol` covers the WETH router and L1Unwrapper callback fix (no `createFork`: run it with `--fork-url <eth rpc>`). |
| `script/` | Foundry deploy/upgrade scripts: `DeployOmnibridge.s.sol` (mirrors `deploy/deploy.js`), `DeployTokenFactory.s.sol` (CREATE2 factory through EIP-7997), `UpgradeOmnibridge.s.sol` (new implementation + `upgradeTo`, optional `NEW_TOKEN_FACTORY`). Shared helpers in `base/OmnibridgeScript.sol`. |
| `foundry-scripts/` | Minimal per-side scripts used for the production WETH router fix: `Deploy{Home,Foreign}Omnibridge.s.sol` deploy an implementation only, `Upgrade{Home,Foreign}Omnibridge.s.sol` print/simulate `upgradeTo` from the owner Safe. |
| `docs/` | `deterministic-create2-token-deployment.md` (CREATE2 design, gas limit rationale; its upgrade procedure moved to `GLAMSTERDAM_UPGRADE.md`), `GLAMSTERDAM_UPGRADE.md` (Glamsterdam upgrade: CREATE2 deployment, WETH router / L1Unwrapper fix, gas limits, procedure, bytecode verification), audit PDF. |
| `verify.sh` | Rebuilds `HomeOmnibridge`, `ForeignOmnibridge` and `TokenFactory` with a pinned toolchain and pinned remappings, and compares them to the new contracts listed above (fills in the immutables first: `SUFFIX`, `SUFFIX_SIZE`, and on Ethereum `WETH_OMNIBRIDGE_ROUTER`, `L1_UNWRAPPER`). Builds into `.toolchain/`, not `out/`. Any edit to these contracts' sources, even a comment, makes it report `MISMATCH`. Reads `ETH_RPC_URL`/`GNOSIS_RPC_URL`. |
| `deploy/` | Original JS deployment (`deploy/.env.example` lists every variable; the Foundry script reads the same ones). |
| `ci/` | `tenderly-vnets.sh` (create/delete Tenderly VNets), `mediators-changed.sh` (decides if the upgrade test runs). |
| `e2e-tests/` | Old docker-compose e2e (Ganache + oracle). Not used by CI any more. |

## Commands

```bash
git submodule update --init --recursive   # forge-std (lib/forge-std, v1.7.6)
yarn                                      # @openzeppelin/contracts 3.2.2-solc-0.7, read from node_modules
forge build
forge test -vvv                           # test-foundry/, no RPC needed
# test-e2e/, all files but one
FOREIGN_RPC_URL=<eth rpc> HOME_RPC_URL=<gnosis rpc> FOUNDRY_PROFILE=e2e \
  forge test --no-match-path test-e2e/BasicOmnibridgeReceiverCallback.t.sol
# this file creates no fork itself, so without --fork-url it fails in setUp()
FOUNDRY_PROFILE=e2e forge test --match-path test-e2e/BasicOmnibridgeReceiverCallback.t.sol --fork-url <eth rpc>
```

Any archive RPC works for the e2e tests (public ones such as `https://ethereum-rpc.publicnode.com` and
`https://rpc.gnosischain.com` are enough). Do not name the variable `ETH_RPC_URL`: Foundry treats it as a global
fork URL and every test would run forked.

## Compiler and Foundry gotchas

- solc **0.7.5**, optimizer 200 runs, `evm_version = "istanbul"`. Must match `truffle-config.js` and the deployed
  bytecode. No `block.chainid` (use `assembly { id := chainid() }`), no `bytes.concat`, no custom errors, and
  `fixed` is a reserved word (do not use it as a variable name).
- Profile `e2e` sets `evm_version = "cancun"`. Foundry still compiles for istanbul (solc 0.7.5 cannot target
  newer), but the forks then execute with a recent EVM, which the production contracts behind the AMBs need.
- `contracts/helpers/WETHOmnibridgeRouter.sol` is still skipped in `foundry.toml`. The reason given there
  (`IOmnibridge` lacking `relayTokensAndCall`) no longer holds: the interface now declares it and the router
  compiles with solc 0.7.5, so the skip can be removed.
- `fs_permissions` allows reading `./precompiled` only.
- `contracts/mocks/TokenReaderTest.sol` has `test*` functions, so Forge runs it under every profile.
- `vm.getRecordedLogs()` drains the buffer. The test bases keep their own copy of the logs; reuse their helpers.
- Use `assertEq` overloads with explicit casts for `uint8`/`bytes4` (`uint256(x)`, `bytes4(...)`).

## Contract behaviour worth knowing

- **Per-token `minPerTx` always reads 1 wei** once a token is registered (`TokensBridgeLimits.minPerTx`, a
  governance decision). `minPerTx(address(0))` still returns the stored default. The JS tests still expect the old
  scaled values; the Foundry port asserts the current behaviour.
- New tokens get limits copied from the `address(0)` defaults, scaled by decimals (`_initializeTokenBridgeLimits`).
  If scaling down makes `minPerTx` 0, it becomes 1, and `maxPerTx` / `dailyLimit` are raised to 100 / 10000 when
  they would otherwise not exceed it.
- Mediators run behind `EternalStorageProxy`: `initialize` is `onlyRelevantSender` (proxy upgradeability owner,
  or anyone when called on a bare implementation). `claimTokens` and `fixMediatorBalance` are
  `onlyIfUpgradeabilityOwner`, so they only work through a proxy.
- `HomeOmnibridge` sends through `requireToPassMessage` (oracle lane, dataType 0) unless a forwarding rules manager
  is set and returns lane <= 0, then `requireToConfirmMessage` (manual lane, dataType 0x80).
- Request gas: Home uses its `SelectorTokenGasLimitManager` (or the AMB `maxGasPerTx` if none is set).
  Foreign uses `requestGasLimit()`, which must not exceed the foreign AMB `maxGasPerTx`.
- Fees exist only on the home side (`OmnibridgeFeeManager`): home->foreign fee taken on send, foreign->home fee
  taken on receive. Reward addresses are exempt when sending. An odd remainder goes to a random reward address
  (`blockhash(block.number - 1)`).
- Precompiled ERC677 tokens: `transferAndCall` to a contract requires the receiver to implement
  `onTokenTransfer` and return true; plain `transfer` only calls back the token's own bridge contract.

### CREATE2 token deployment (this branch, deployed but not active)

- `TokenFactory.deploy(name, symbol, decimals, chainId, token)` takes a 5th argument, the source-chain token, used
  as the CREATE2 salt (`bytes32(uint256(uint160(token)))`). The old implementation calls the 4-argument `deploy`, so
  it cannot use the new factory: switch implementation and factory in the same Safe batch.
- Only `deployer` may call `deploy`; the caller becomes the token owner. The owner sets it once with
  `setDeployer(mediator)` and can never change or revoke it. Any new factory in a test or script needs `setDeployer`
  for its mediator; a test that moves to a new mediator (e.g. `_useProxy`) needs a new factory.
- `TokenProxy` has no constructor arguments (stores the deploying factory as an immutable) and is set up through
  `initialize(...)`, callable once and only by that factory. Token address = f(factory address, source token).
- `factory.predictTokenProxyAddress(token)` and `mediator.bridgedTokenAddressOrPredicted(nativeToken)` (stored
  address if already bridged, else the prediction). Predictions change if `setTokenFactory` is called.
- One factory per mediator is enforced by the set-once `deployer` (use a different `TOKEN_FACTORY_SALT` per mediator):
  two mediators sharing one would collide on the same source token.
- Gas: the CREATE2 deploy path costs ~751k on Ethereum, above the 600k Gnosis -> Ethereum default, and 4.34M under
  Glamsterdam. The Gnosis upgrade batch raises `requestGasLimit` for `0x2ae87cdd` and `0xd522cfd7` to 4,800,000 on the
  home gas limit manager, after raising the Home AMB `maxGasPerTx` to 5,000,000. Run it before the Ethereum batch.

### Receiver callback (this branch, deployed but not active)

- `BasicOmnibridge._receiverCallback` no longer ignores a failed `onTokenBridged` call silently: tokens stay with
  the recipient and `ReceiverCallbackFailed(recipient, token, value, messageId)` is emitted.
- The callback `value` is what `_handleTokens` returns: the amount the recipient actually received, net of the Home
  bridge fee and of any fee-on-transfer (`_releaseTokens` measures the recipient's balance on unlock). Limits,
  `mediatorBalance` and `TokensBridged` stay on the gross amount (`docs/GLAMSTERDAM_UPGRADE.md`).
- `ForeignOmnibridge` overrides it: when the recipient is the WETH router or the L1Unwrapper, a failed callback
  reverts the whole message (`"callback failed"`), recoverable with `requestFailedMessageFix`. This replaces the
  63/64 gas check fix, which was deployed but never activated and can be bypassed even before Glamsterdam.
- Both are constructor arguments, `ForeignOmnibridge(suffix, wethOmnibridgeRouter, l1Unwrapper)`, stored as the
  immutables `WETH_OMNIBRIDGE_ROUTER` and `L1_UNWRAPPER` (public getters). Mainnet: router
  `0xa6439Ca0FCbA1d0F80df0bE6A17220feD9c9038a`, L1Unwrapper `0x3F615bA21Bc6Cc5D4a6D798c5950cc5c42937fbd`.
  `address(0)` disables that strict check (none on the chain, or a fresh mediator whose router/unwrapper isn't
  deployed yet). A redeployed router or unwrapper needs a new implementation. `UpgradeOmnibridge.s.sol` requires
  `WETH_OMNIBRIDGE_ROUTER` and `L1_UNWRAPPER` on the foreign side and checks that each non-zero one has a `bridge()`
  equal to the proxy. `DeployOmnibridge.s.sol` / `deploy.js` read `FOREIGN_WETH_OMNIBRIDGE_ROUTER` and
  `FOREIGN_L1_UNWRAPPER`, defaulting to zero.

### Interface versions (this branch, deployed but not active)

- `getBridgeInterfacesVersion` 3.3.1 → **4.0.0**, `TokenFactory.getModuleInterfacesVersion` 1.0.0 → **2.0.0**,
  `TokenProxy.getTokenProxyInterfacesVersion` 1.0.0 → **2.0.0**. Tests assert the exact values
  (`test_getBridgeMode`, `TokenFactoryTest.test_interfaceVersions`): bump both when the ABI changes again.

### Message selectors (other-side calls)

| Function | Selector |
| --- | --- |
| `deployAndHandleBridgedTokens` | `0x2ae87cdd` |
| `deployAndHandleBridgedTokensAndCall` | `0xd522cfd7` |
| `handleBridgedTokens` | `0x125e4cfb` |
| `handleBridgedTokensAndCall` | `0xc5345761` |
| `handleNativeTokens` | `0x272255bb` |
| `handleNativeTokensAndCall` | `0x867f7a4d` |
| `fixFailedMessage` | `0x0950d515` |

Bridge mode `getBridgeMode()` = `0xb1516c26` (`multi-erc-to-erc-amb`).

## Production deployment (read 2026-11-06, mediators re-checked 2026-11-11)

Home = Gnosis Chain (chain id 100), Foreign = Ethereum (chain id 1).

### Ethereum (chain id 1)

| Contract | Address | Notes |
| --- | --- | --- |
| AMB (foreign) proxy | `0x4C36d2919e407f0Cc2Ee3c993ccF8ac26d9CE64e` | implementation `0x098f51bdfb5D6d319DD4FDf06b64773d25bD1316`, `maxGasPerTx` 4,000,000 |
| AMB validator contract | `0xed84a648b3c51432ad0fD1C2cD2C45677E9d4064` | `requiredSignatures` 4 of 7 |
| Foreign Omnibridge proxy | `0x88ad09518695c6c3712AC10a214bE5109a655671` | implementation `0x8eB3b7D8498a6716904577b2579e1c313d48E347`, proxy version 6, `requestGasLimit` 2,000,000 |
| Foreign token factory | `0x71d5ba4e37de72415F685490B684538Aae8f0424` | |
| Owner of all of the above | `0x42F38ec5A75acCEc50054671233dfAC9C0E7A3F6` | AMB owner, validator contract owner, Omnibridge owner and proxy upgradeability owner |
| WETH | `0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2` | bridged to Gnosis as `0x6A023CCd1ff6F2045C3309768eAd9E68F978f6e1` |

### Gnosis Chain (chain id 100)

| Contract | Address | Notes |
| --- | --- | --- |
| AMB (home) proxy | `0x75Df5AF045d91108662D8080fD1FEFAd6aA0bb59` | implementation `0xA033535983d1aBcc2648af730EDCb198909903D7`, `maxGasPerTx` 2,000,000 |
| AMB validator contract | `0xA280feD8D7CaD9a76C8b50cA5c33c2534fFa5008` | `requiredSignatures` 4 of 7 |
| Home Omnibridge proxy | `0xf6A78083ca3e2a662D6dd1703c939c8aCE2e268d` | implementation `0x2dbdCC6CAd1a5a11FD6337244407bC06162aAf92`, proxy version 8 |
| Home token factory | `0xEAAE83ac10f975a6456f4C4E48c45Ea2d8e1b5d2` | |
| Home gas limit manager | `0x68A3674028a785A8BCE19bA81B9ab7c9942BA3ED` | default `requestGasLimit()` 600,000; no per-selector overrides for the deploy/handle selectors |
| Owner of all of the above | `0x7a48Dac683DA91e4faa5aB13D91AB5fd170875bd` | AMB owner, validator contract owner, Omnibridge owner and proxy upgradeability owner |
| WETH (bridged from Ethereum) | `0x6A023CCd1ff6F2045C3309768eAd9E68F978f6e1` | `homeMediator.bridgedTokenAddress(WETH on Ethereum)` |

Both Omnibridges point at each other (`mediatorContractOnOtherSide`).

### `DeployTokenFactory.s.sol` inputs (reference only)

`TOKEN_IMAGE` is the chain's existing `PermittableToken` image, `tokenImage()` of the current token factory
(read 2026-12-17).

| Chain | `MEDIATOR` | `TOKEN_IMAGE` | `FACTORY_OWNER` |
| --- | --- | --- | --- |
| Gnosis | HomeOmnibridge | `0x199084efbd7fe14d217BBF22FDC6E2eD7266dDD4` | Gnosis Safe |
| Ethereum | ForeignOmnibridge | `0x7c24d0061b484B267F286aa2DCe891220Db254b3` | Ethereum Safe |

### Validators (same 7 on both AMBs)

`0x59D3C2829900Ae20D02Ca547082b09FD27380eA6`, `0x5524b7a3e2Dc024f4C9c2Ecd7FE003ee316ac624`,
`0xE9fc29AE64c2923FeBb615cB016b77aF9492EBcE`, `0xAD93BffBC65002cC75AD2d5770d3AAfFdefd8D55`,
`0x4A07b8AE561CC558eDD3f1836365AB8e02C52dE2`, `0xb54B5572F3C4f70fF3cc8F67C19C8cddb838FBaA`,
`0x258667E543C913264388B33328337257aF208a8f`

### Hashi

Both AMBs: `HASHI_IS_ENABLED() == true`, `HASHI_IS_MANDATORY() == false`. Messages execute on validator
signatures alone; Hashi approval is not required.

## Glamsterdam gas measurements (reference only)

Detail behind "What happens if the gas limits are not raised" in `docs/GLAMSTERDAM_UPGRADE.md`. Source: the
Glamsterdam review of the Gnosis bridges (findings as of 2026-12-15). Fork tests against the deployed contracts and
the PR #6 mediators, forge 1.8.5, under `osaka` (today's rules) and `amsterdam` (Glamsterdam). The deploy figures for
`d60ee9f` and the claim-route results were replayed on a live Glamsterdam node (Sepolia, `eth_simulateV1` with the
full pre-state): 4,907 simulations, 0 mismatches. Everything else is forge only. Assumes Ethereum and Gnosis activate
the same Glamsterdam parameters, and no transaction above 2^24 gas (EIP-8037 moves the excess into a state-gas
reservoir, not measured for these messages).

### Minimum header gas for a new-token deploy (`deployAndHandleBridgedTokens`)

| Direction | Osaka, live mediator | Amsterdam, live mediator | Amsterdam, CREATE2 (`d60ee9f`) | Limit today | Limit after upgrade | Margin |
| --- | --- | --- | --- | --- | --- | --- |
| Ethereum -> Gnosis | 607,201 | 2,921,898 | 4,581,496 | 2,000,000 | 5,000,000 | 418,504 |
| Gnosis -> Ethereum | 548,724 | 2,681,901 | 4,341,745 | 600,000 | 4,800,000 | 458,255 |

Glamsterdam makes a deploy 4.8-4.9x more expensive (new accounts, code deposit and new storage are repriced). The
CREATE2 deploy costs more again because `TokenProxy` initialization moved into runtime code.
`deployAndHandleBridgedTokensAndCall` was not measured separately (same deploy plus the receiver callback).

### Minimum mediator gas for a WETH-to-ETH claim (`handleNativeTokensAndCall`, Gnosis -> Ethereum)

| Receiver | Osaka | Amsterdam | Limit today | Limit after upgrade | Margin |
| --- | --- | --- | --- | --- | --- |
| WETH router, EOA recipient | 131,213 | 311,873 | 600,000 | 1,000,000 | 688,127 |
| WETH router, contract recipient | 143,968 | 329,789 | 600,000 | 1,000,000 | 670,211 |
| L1Unwrapper, EIP-7702 claimer (worst case measured) | not measured | 635,666 | 600,000 | 1,000,000 | 364,334 |

Why the L1Unwrapper costs more: when a message carries a fee, it pays the fee to `tx.origin` (the claimer) unless
its owner set `l1FeeReceiver`. It pays recipient and fee with `send` (2,300 gas stipend). If the claimer is an
EIP-7702 account whose delegate rejects that, it forces the ETH through by creating a `Sacrifice` contract, about
210k under Glamsterdam. A contract recipient that rejects the send adds a second `Sacrifice`.

Ordinary transfers need 2.2-2.9x more gas and still fit today's limits, e.g. on the live mediator
`handleBridgedTokens` of WETH to Gnosis needs 301,417 (limit 2,000,000) and `handleNativeTokens` of WETH to Ethereum
needs 190,556 (limit 600,000).

### If a parameter is left unchanged (full detail)

- **Home AMB `maxGasPerTx` (2M):** the gas limit manager rejects any limit above it (`validGasLimit`), so the
  4.8M deploy limits cannot be set.
- **`deployAndHandleBridgedTokens` / `...AndCall` (600k):** Gnosis -> Ethereum deploys fail as soon as the new
  mediator is live, even before the fork (the CREATE2 deploy needs ~751k under today's rules). Through
  `executeSignatures` the message is recorded as failed. `safeExecuteSignaturesWithAutoGasLimit` with enough
  transaction gas can still deliver it (verified on the live mediator), but anyone can call `executeSignatures`
  first with the public signatures to force the failure. Every later transfer of the token sends another deploy
  message, because the mediator switches to plain transfers only after tokens come back from Ethereum
  (`ackDeploy`), which cannot happen while the bridged token does not exist. Refund on Gnosis with
  `requestFailedMessageFix`.
- **`handleNativeTokensAndCall` (600k):** WETH router claims fit, and a starved router callback fails the claim
  instead of stranding the WETH. An L1Unwrapper claim by an EIP-7702 claimer needs 635,666: on this branch, through
  `executeSignatures` at 600k it is recorded as failed (the failed L1Unwrapper callback reverts the mediator call);
  through the other two routes it reverts or pays. The `requestFailedMessageFix` refund goes to the address that
  sent the WETH into the bridge on Gnosis (`HomeOmnibridge.sol:155`), not the end user; for Tornado Nova
  withdrawals that is the TornadoPool contract. Without the L1Unwrapper check (live mediator, or PR #6 before the
  check), the claim is recorded as delivered and the WETH stays in the L1Unwrapper.
- **Foreign AMB `maxGasPerTx` (4M):** ForeignOmnibridge rejects a `requestGasLimit` above it, so the limit tops out
  at 4M, below the 4.58M an Ethereum -> Gnosis deploy needs.
- **ForeignOmnibridge `requestGasLimit` (2M):** enough today. After the fork every first bridge of an Ethereum token
  to Gnosis fails: validators execute with exactly the header gas and nobody can add more. Every later transfer is
  again a deploy message and fails the same way. Refund on Ethereum with `requestFailedMessageFix`.

### Claim routes where the claimer picks the gas

`safeExecuteSignaturesWithGasLimit` and `safeExecuteSignaturesWithAutoGasLimit`. L1Unwrapper results at the 1M
limit over four cases (EOA claimer, EIP-7702 claimer whose delegate rejects the stipend, contract recipient, both):

| Setup (1M limit) | `executeSignatures` | Auto gas or chosen `_gas` |
| --- | --- | --- |
| PR #6 without the L1Unwrapper check, live Foreign AMB | paid | **Stranded** for a 7702 claimer, a contract recipient, or both; never for an EOA claimer. 7702 claimer: `_gas` 483,205-638,083, or auto gas when the AMB call gets 1,021,295-1,186,244 |
| PR #6 without the L1Unwrapper check, with a Foreign AMB code change | paid | 0 stranded. `_gas` below 1,000,000 reverts; auto gas reverts unless the mediator can get its 1M |
| This branch (router and L1Unwrapper checks), live Foreign AMB (what ships) | paid | 0 stranded: the claim reverts or pays |

- WETH router claims: 0 stranded on every route in all three setups.
- The last row was measured on the review's build of PR #6 `d60ee9f` with an equivalent L1Unwrapper check, not on
  this exact build.
- The Foreign AMB code does not change, so other callback receivers and AMB apps on Ethereum still get whatever gas
  the claimer chooses on those routes, as today.
- Seven verified L1Unwrapper contracts on Ethereum point at the Foreign mediator; only the configured one gets the
  required callback, the others get the best-effort callback. Only `0x3F615bA21Bc6Cc5D4a6D798c5950cc5c42937fbd`
  received messages in the last year. The next most used, `0xd537fc296844aDB41359038E7DC6C2E940A3feBa`, has 24
  messages, none in the last year; its 11 unexecuted ones cannot be claimed with the signatures on record. A new
  required-callback receiver needs a new implementation.

### Messages signed with the old limits

A Gnosis -> Ethereum message keeps the header gas it was signed with, so one signed with 600,000 stays under-gassed
after the fork. On-chain scan: 248 AndCall messages to Ethereum not yet executed (230 to the WETH router, 11 to the
second L1Unwrapper copy, 3 to the L1Unwrapper, 4 to others). None can be claimed with the signatures on record (4
signatures required, at most 1 of each message's 4 signers is still a validator). The exposure is messages signed
shortly before the new limits apply.

### Outside the mediators

- **Validator oracle `EXTRA_GAS_ABSOLUTE` 250,000 -> 500,000.** Fixed margin the oracle adds when sizing
  `executeAffirmation` on Gnosis. A validator sizes its affirmation from an estimate taken when it saw the message;
  if that was before the third affirmation landed, the final affirmation needs up to ~118k more under Glamsterdam,
  because executing the message first writes three storage slots that are empty between messages. 7-day replay:
  ~50% of final affirmations reverted, ~12% of messages would stay at 3 of 4 affirmations until resent by hand. No
  funds lost.
- **Information requests.** The Home AMB gives every `confirmInformation` callback `maxGasPerTx`; with the 5M cap
  each needs ~5.5M transaction gas, which fits a 17M Gnosis block. The oracle already sizes it from `maxGasPerTx`.

## Relaying AMB messages in tests (no oracle)

`test-e2e/base/E2EBase.sol` does this; reuse it.

1. On each fork, act as the validator contract `owner()` (see tables): `addValidator(mock)` and
   `setRequiredSignatures(1)`.
2. Ethereum -> Gnosis: the foreign AMB emits `UserRequestForAffirmation(bytes32 indexed messageId, bytes encodedData)`.
   On the Gnosis fork, call `executeAffirmation(encodedData)` on the home AMB from the mock validator.
3. Gnosis -> Ethereum: the home AMB emits `UserRequestForSignature(bytes32 indexed messageId, bytes encodedData)`.
   Sign `keccak256("\x19Ethereum Signed Message:\n" + decimal length of encodedData + encodedData)` with the mock
   validator key, pack as `[uint8 count][v...][r...][s...]` (here `abi.encodePacked(uint8(1), v, r, s)`), and call
   `executeSignatures(encodedData, signatures)` on the foreign AMB.
4. Result: `messageCallStatus(messageId)` on the receiving AMB. A failed message can be fixed with
   `requestFailedMessageFix(messageId)` on the receiving mediator, then relaying that message back.

Both AMBs also expose `requireToPassMessage(address,bytes,uint256)`, `messageSender()`, `messageId()`,
`messageSourceChainId()`, `failedMessageSender/Receiver/DataHash(bytes32)`. The foreign AMB has the
`safeExecuteSignatures*` variants of `executeSignatures`; the home AMB has `submitSignature` for the normal oracle flow.

## Unit test conventions (test-foundry/omnibridge)

- `OmnibridgeTestBase` mirrors the JS fixtures: fresh mediator, `AMBMock`, ERC677 token and `TokenReceiver` per
  test; `owner`, `user`, `user2` are `makeAddr` EOAs and calls are made with `vm.prank`.
- `AMBMock.executeMessageCall(executor, sender, data, messageId, gas)` delivers a message;
  `messageCallStatus(messageId)` tells whether it succeeded. Sent messages are `MockedEvent`s with ids starting
  with `0x11223344`.
- JS tests that loop over send functions or decimals become one Foundry test with a loop that calls `setUp()`
  again on each iteration.
- `OmnibridgeCommonTest` holds the shared tests; `HomeOmnibridge.t.sol` / `ForeignOmnibridge.t.sol` add the
  side-specific ones. Use `_isHome()` for small branches inside shared tests.

## CI

All third-party actions are pinned to commit SHAs (version in a trailing comment); keep it that way when editing.

- `.github/workflows/main.yml` (on push and pull_request): `lint` (the Truffle `test` job was dropped),
  Foundry `forge build --sizes` + `forge test -vvv`, `forge coverage --report lcov` to Coveralls on
  master/develop/tags (or a commit message containing `coverage`), Docker publish after `lint` and `foundry` pass.
- `.github/workflows/e2e.yml`: creates Tenderly VNets (secrets `TENDERLY_API_TOKEN`, `TENDERLY_ACCOUNT_ID`,
  `TENDERLY_PROJECT`), runs `test-e2e/*To*.t.sol`, and runs `test-e2e/Upgrade.t.sol` only when
  `ci/mediators-changed.sh` reports a bytecode change in `HomeOmnibridge`/`ForeignOmnibridge` against the base
  commit (or on a manual run with `upgrade` ticked). VNets are deleted even when a step fails. Pull requests from
  forks skip it (no secrets). `UpgradeProcedure.t.sol` and `BasicOmnibridgeReceiverCallback.t.sol` are not run by
  CI; run them locally with the `e2e` profile.
- Locally: `eval "$(ci/tenderly-vnets.sh create)"`, run the tests, then `ci/tenderly-vnets.sh delete`.
