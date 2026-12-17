# What

New bridged tokens are deployed with CREATE2, so their address is known before the first bridge transfer.

- Address = `keccak256(0xff ++ TokenFactory ++ salt ++ keccak256(TokenProxy init code))[12:]`
- `salt` = source chain token address (`bytes32(uint256(uint160(token)))`).
- The TokenProxy init code has no constructor arguments, so it is the same for every token. The address therefore
  depends only on the **TokenFactory address** and the **source token address**.
- The TokenFactory is deployed through the EIP-7997 factory (`0x4e59b44847b379578588920cA78FbF26c0B4956C`), so the
  same deployer and salt give the same factory address on every chain.

Not changed:

- Tokens already bridged keep their current address. The mediator still stores the pair, and the stored address wins.
- Token logic (PermittableToken image), ownership (the mediator owns the token and is its bridge contract) and the
  mint/burn flow are unchanged.

# How

| Contract          | Change                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `TokenProxy`      | No constructor arguments. Constructor stores the factory as an immutable. New `initialize(...)`, callable once and only by that factory, sets the image, name, symbol, decimals, owner, bridge and `DOMAIN_SEPARATOR`.                                                                                                                                                                                                                                                                                                                                             |
| `TokenFactory`    | `deploy(name, symbol, decimals, chainId, token)` calls `_deployTokenProxy(token)`, which runs the `create2` opcode in inline assembly on `type(TokenProxy).creationCode` with the token as salt, and reverts (bubbling up the reason) if `create2` returns 0, e.g. the address is already taken. Then it calls `initialize`. Only the single `deployer` can deploy (set once by the owner with `setDeployer`, never changed afterwards), so only the Omnibridge mediator bound to the factory can take a predicted address. New `predictTokenProxyAddress(token)`. |
| `BasicOmnibridge` | Passes the source token to `deploy`. New view `bridgedTokenAddressOrPredicted(nativeToken)`. Inherited by `HomeOmnibridge` and `ForeignOmnibridge`.                                                                                                                                                                                                                                                                                                                                                                                                                |

Access control:

1. `TokenFactory`: Only permissioned deployer can deploy new token proxy contract. This rational is that only Omnibridge contract can deploy the bridged token proxy and be the owner of the token contract, instead of arbitrary address pre-deploy a bridged token proxy and become the owner.
1. `TokenFactory`: Each factory has exactly one deployer, set once with `setDeployer(mediator)`. The salt depends only on the source token address, so two mediators sharing a factory would collide on the same source token and the second `deploy` would revert for good. The set-once deployer makes sharing impossible. The owner cannot revoke or replace the deployer; a new mediator proxy needs a new factory.

Rollout per chain:

1. Deploy the new `TokenFactory` through EIP-7997, configure it (token image, `setDeployer(mediator)`), and hand
   ownership to the bridge owner.
1. Upgrade the mediator to the new implementation and point it to the new factory (see
   [Upgrade procedure in GLAMSTERDAM_UPGRADE.md](GLAMSTERDAM_UPGRADE.md#upgrade-procedure)).

# For Developer

Call on the mediator of the **destination** chain:

```solidity
address bridged = mediator.bridgedTokenAddressOrPredicted(nativeTokenOnSourceChain);
```

- Already bridged: returns the stored address.
- Not bridged yet: returns `tokenFactory().predictTokenProxyAddress(nativeToken)`, where the token will be deployed
  on the first transfer.

```bash
cast call $MEDIATOR "bridgedTokenAddressOrPredicted(address)(address)" $NATIVE_TOKEN --rpc-url $RPC
```

Caveats:

- The prediction is tied to the current factory. If the bridge owner later calls `setTokenFactory`, predictions for
  tokens not yet bridged change.
- One factory per mediator is enforced: `setDeployer` can be called only once, so a factory cannot be shared by two
  mediators (they would collide on the same source token address). The deploy and upgrade scripts revert if the
  factory is already bound to another deployer.

# Technical details

Before (CREATE, address depends on the factory nonce):

```mermaid
sequenceDiagram
    participant AMB
    participant M as Mediator
    participant F as TokenFactory
    participant T as TokenProxy
    AMB->>M: deployAndHandleBridgedTokens(token, name, symbol, decimals, recipient, value)
    M->>F: deploy(name, symbol, decimals, chainId)
    F->>T: new TokenProxy(image, name, symbol, decimals, chainId, owner = mediator)
    F-->>M: tokenProxy (unpredictable)
    M->>M: _setTokenAddressPair(token, tokenProxy), init limits
    M->>T: mint(recipient, value)
```

After (CREATE2, address = f(factory, token)):

```mermaid
sequenceDiagram
    participant AMB
    participant M as Mediator
    participant F as TokenFactory
    participant T as TokenProxy
    AMB->>M: deployAndHandleBridgedTokens(token, name, symbol, decimals, recipient, value)
    M->>F: deploy(name, symbol, decimals, chainId, token)
    F->>F: require(msg.sender == deployer)
    F->>T: create2(TokenProxy init code, salt = token) via assembly (factory stored as immutable)
    F->>T: initialize(image, name, symbol, decimals, chainId, owner = mediator)
    F-->>M: tokenProxy (== predictTokenProxyAddress(token))
    M->>M: _setTokenAddressPair(token, tokenProxy), init limits
    M->>T: mint(recipient, value)
```

Gas: the first transfer of a new token costs more (~751k for `deployAndHandleBridgedTokens` before Glamsterdam),
because initialization code now sits in the TokenProxy runtime (1,394 B vs 328 B). This is above the current 600k
default for Gnosis -> Ethereum messages. Under Glamsterdam it needs 4.34M–4.58M. See
[Gas limit update rationale](#gas-limit-update-rationale).

# Bridge upgrade procedure

See [Upgrade procedure in GLAMSTERDAM_UPGRADE.md](GLAMSTERDAM_UPGRADE.md#upgrade-procedure).

# Gas limit update rationale

Gnosis -> Ethereum messages get their gas limit from the Gnosis gas limit manager
(`0x68A3674028a785A8BCE19bA81B9ab7c9942BA3ED`), which gives `deployAndHandleBridgedTokens` 600,000 until the upgrade.
The CREATE2 deploy path needs more than that on Ethereum, so the upgrade raises it. The new values are in
[GLAMSTERDAM_UPGRADE.md](GLAMSTERDAM_UPGRADE.md#gas-limits-raised-with-the-upgrade), which also covers the Glamsterdam repricing.

The figures below date from commit `9b5c526` (2026-11-10) and were measured under pre-Glamsterdam rules (`cancun`, the
EVM of the `e2e` profile). They show the cost of CREATE2 alone; Glamsterdam figures are in
[AGENT.md](../AGENT.md#glamsterdam-gas-measurements-reference-only).

Measured gas for the first bridge of a new token (`test_firstBridge_deploysToken` in `test-e2e/`), on forks of
Ethereum (block 26383762) and Gnosis Chain (block 49205495), with `forge test --isolate` so each AMB call is metered as
its own transaction (excludes the 21k base transaction cost, which is the same before and after):

| Chain (entry call)                  | Frame                          | Before (CREATE) | After (CREATE2) |     Diff |
| ----------------------------------- | ------------------------------ | --------------: | --------------: | -------: |
| Ethereum (`executeSignatures`)      | `executeSignatures`            |         665,350 |         881,419 | +216,069 |
|                                     | `deployAndHandleBridgedTokens` |         534,526 |         750,595 | +216,069 |
|                                     | `TokenFactory.deploy`          |         262,906 |         478,897 | +215,991 |
| Gnosis Chain (`executeAffirmation`) | `executeAffirmation`           |         683,650 |         899,719 | +216,069 |
|                                     | `deployAndHandleBridgedTokens` |         537,186 |         753,255 | +216,069 |
|                                     | `TokenFactory.deploy`          |         262,906 |         478,897 | +215,991 |

Inside the new `deploy`: CREATE2 of the proxy costs 279,149 and `initialize` 161,025, against 227,182 for the old
`new TokenProxy(...)`. Nearly all of the +216k is code deposit (200 gas per byte): the initialization code moved
from the constructor into the TokenProxy runtime, which grows from 328 to 1,394 bytes.

Production problem: the AMB calls the mediator with the gas limit carried in the message.

| Direction                                 | Message gas limit (today)                 | Needed before | Needed after | Result after the mediator upgrade, with today's limit     |
| ----------------------------------------- | ----------------------------------------- | ------------: | -----------: | --------------------------------------------------------- |
| Gnosis -> Ethereum (`executeSignatures`)  | 600,000 (Gnosis gas limit manager)        |       534,526 |      750,595 | Out of gas                                                |
| Ethereum -> Gnosis (`executeAffirmation`) | 2,000,000 (`requestGasLimit` on Ethereum) |       537,186 |      753,255 | OK before Glamsterdam; out of gas after it (needs ~4.58M) |

`test_procedure_withoutGasLimits_gnosisToEthereumDeployFails` (`test-e2e/UpgradeProcedure.t.sol`) upgrades the
production mediators without raising the limits: the Gnosis -> Ethereum deploy message keeps 600,000 and fails on
Ethereum (out of gas inside `TokenFactory.deploy`). The message is marked failed and the user has to get the tokens
back with `requestFailedMessageFix`.

The 850,000 limit proposed earlier for the deploy selectors is replaced. Under Glamsterdam a CREATE2 deploy needs
about 4.34M (Gnosis -> Ethereum) and 4.58M (Ethereum -> Gnosis), so neither 850,000 nor the current Ethereum -> Gnosis 2,000,000 is
enough. The new limits, the `maxGasPerTx` raises they depend on, and their margins are in
[GLAMSTERDAM_UPGRADE.md](GLAMSTERDAM_UPGRADE.md#gas-limits-raised-with-the-upgrade).

# Glossary

1. Mediator: used interchangeably with the Omnibridge contract, either Foreign or Home.
2. Permittable token: Token implementation contract.

# For bridge governors & verification purpose

# Audit

# Dev

1. Testing
1. Virtual Testnet
1. UI
