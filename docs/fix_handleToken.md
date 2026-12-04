# Fix: callback amount must equal net delivery

## Problem

On Home, `HomeOmnibridge._handleTokens` deducts the `FOREIGN_TO_HOME_FEE` and releases only `valueToBridge = _value - fee` to the recipient. The three `*AndCall` handlers in `BasicOmnibridge` then called:

```solidity
_handleTokens(token, isNative, _recipient, _value);
_receiverCallback(_recipient, token, _value, _data); // gross amount
```

So `onTokenBridged` and the `ReceiverCallbackFailed` event reported the **gross** `_value`, but the recipient received the **net** amount. When the fee is nonzero, a receiver that acts on the reported amount (for example, forwarding or depositing `_value`) either reverts or pays the difference out of its existing balance.

Affected entry points: `deployAndHandleBridgedTokensAndCall`, `handleBridgedTokensAndCall` and `handleNativeTokensAndCall`. Foreign isn't affected in practice because it charges no fee, but it uses the same code path.

## Fix

`_handleTokens` now returns the amount it actually delivered, and the callback uses that return value.

```solidity
// BasicOmnibridge
function _handleTokens(address _token, bool _isNative, address _recipient, uint256 _value)
    internal
    virtual
    returns (uint256);

uint256 delivered = _handleTokens(_token, true, _recipient, _value);
_receiverCallback(_recipient, _token, delivered, _data);
```

- **`HomeOmnibridge`** releases `valueToBridge` (net of the bridge fee) and returns what the recipient actually received.
- **`ForeignOmnibridge`** charges no bridge fee. It releases `_value` and returns what the recipient actually received.

### Fee-on-transfer native tokens

A native token that charges its own fee on transfer delivers less than the amount the mediator sends. The deposit side already supports these tokens (`TokensRelayer._relayTokens` measures `balanceDiff`). So `_releaseTokens` returns the measured delivery:

```solidity
// BasicOmnibridge, unlock (native) branch of _releaseTokens; ForeignOmnibridge uses the same helper.
function _transferAndMeasure(
  address _token,
  address _recipient,
  uint256 _value
) internal returns (uint256) {
  uint256 balanceBefore = IERC677(_token).balanceOf(_recipient);
  IERC677(_token).safeTransfer(_recipient, _value);
  uint256 balanceAfter = IERC677(_token).balanceOf(_recipient);
  return balanceAfter > balanceBefore ? balanceAfter - balanceBefore : 0;
}

```

- **Mint branch:** returns `_value`. Bridged tokens (`TokenProxy` → `PermittableToken`) charge no transfer fee.
- **Balance goes down:** a token that lowers the recipient's balance on transfer is reported as 0 delivered instead of reverting the message.
- **Recipient is the mediator itself:** a self-transfer doesn't change the balance, so the callback reports 0.
- **Cost:** two extra `balanceOf` calls on the unlock path, and about 305 bytes of bytecode per mediator.

What doesn't change:

- **Fee calculation:** the fee is still computed once, inside `_handleTokens`.
- **Limits and accounting:** daily limits and collateral accounting still use the gross amount (`addTotalExecutedPerDay(_token, ..., _value)` and `_releaseTokens(..., valueToBridge, _value)`). `mediatorBalance` goes down by what left the mediator, which is correct for fee-on-transfer tokens too.
- **`TokensBridged` event:** it still reports the amount the mediator sent (`valueToBridge` on Home, `_value` on Foreign), not the measured delivery, so off-chain monitors keep matching it against the message value.
- **Handlers without a callback:** `deployAndHandleBridgedTokens`, `handleBridgedTokens` and `handleNativeTokens` ignore the return value.

## Notes for integrators

- **Receivers:** `onTokenBridged(token, value, data)` now gets the amount the recipient actually received: net of the Home bridge fee and of any fee the token charges on transfer. With no fees, the value is the same as before.
- **Indexers:** `ReceiverCallbackFailed.value` is also the delivered amount. It equals `TokensBridged.value` unless the token charges a fee on transfer; then it's lower.
