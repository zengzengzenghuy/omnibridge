pragma solidity 0.7.5;
pragma abicoder v2;

import "./OmnibridgeCommonTest.sol";

contract RevertingTokenReceiver {
    function onTokenBridged(address, uint256, bytes calldata) external pure {
        revert("callback reverted");
    }
}

/**
 * @dev Foundry port of contract('ForeignOmnibridge') in test/omnibridge/common.test.js:
 * the shared suite plus the foreign-only request gas limit tests.
 * The Compound and AAVE connector tests are not ported: they need the pre-deployed
 * Compound/AAVE contracts from the docker test chain (test/compound, test/aave).
 */
contract ForeignOmnibridgeTest is OmnibridgeCommonTest {
    function _isHome() internal pure override returns (bool) {
        return false;
    }

    function _deployMediator() internal override returns (address) {
        return address(new ForeignOmnibridge(SUFFIX, address(0), address(0)));
    }

    function _foreign() internal view returns (ForeignOmnibridge) {
        return ForeignOmnibridge(address(mediator));
    }

    // =====================================================================
    // WETH router (constructor immutable)
    // =====================================================================

    bytes32 internal constant RECEIVER_CALLBACK_FAILED_SIG =
        keccak256("ReceiverCallbackFailed(address,address,uint256,bytes32)");

    // Replaces the mediator with one built for `_router` and `_unwrapper`, on its own factory, initialized, with two
    // tokens locked.
    function _mediatorWith(address _router, address _unwrapper) internal {
        mediator = BasicOmnibridge(address(new ForeignOmnibridge(SUFFIX, _router, _unwrapper)));
        tokenFactory = new TokenFactory(owner, tokenImage);
        vm.prank(owner);
        tokenFactory.setDeployer(address(mediator));
        _afterInit();
        vm.prank(user);
        token.transferAndCall(address(mediator), ONE, "");
        vm.prank(user);
        token.transferAndCall(address(mediator), ONE, "");
    }

    function test_wethRouter_isConstructorArgument() public {
        assertEq(_foreign().WETH_OMNIBRIDGE_ROUTER(), address(0));

        address router = makeAddr("router");
        assertEq(new ForeignOmnibridge(SUFFIX, router, address(0)).WETH_OMNIBRIDGE_ROUTER(), router);
    }

    function test_wethRouter_failedCallbackRevertsMessage() public {
        address router = address(new RevertingTokenReceiver());
        _mediatorWith(router, address(0));

        assertTrue(!_exec(EXAMPLE_MESSAGE_ID, _handleNativeAndCallData(address(token), router, ONE, hex"11")));

        assertEq(token.balanceOf(router), 0);
        assertEq(mediator.mediatorBalance(address(token)), TWO);
        assertEq(mediator.totalExecutedPerDay(address(token), currentDay), 0);
    }

    function test_wethRouter_otherRecipientKeepsBestEffortCallback() public {
        _mediatorWith(address(new RevertingTokenReceiver()), address(new RevertingTokenReceiver()));
        address other = address(new RevertingTokenReceiver());

        assertTrue(_exec(EXAMPLE_MESSAGE_ID, _handleNativeAndCallData(address(token), other, ONE, hex"11")));

        assertEq(token.balanceOf(other), ONE);
        assertEq(_countEvents(address(mediator), RECEIVER_CALLBACK_FAILED_SIG), 1);
    }

    function test_wethRouter_zeroDisablesStrictCallback() public {
        // The old hard-coded mainnet router address gets no special treatment when no router is configured.
        address oldRouter = 0xa6439Ca0FCbA1d0F80df0bE6A17220feD9c9038a;
        vm.etch(oldRouter, type(RevertingTokenReceiver).runtimeCode);
        _mediatorWith(address(0), address(0));

        assertTrue(_exec(EXAMPLE_MESSAGE_ID, _handleNativeAndCallData(address(token), oldRouter, ONE, hex"11")));

        assertEq(token.balanceOf(oldRouter), ONE);
        assertEq(_countEvents(address(mediator), RECEIVER_CALLBACK_FAILED_SIG), 1);
    }

    // =====================================================================
    // L1Unwrapper (constructor immutable)
    // =====================================================================

    function test_l1Unwrapper_isConstructorArgument() public {
        assertEq(_foreign().L1_UNWRAPPER(), address(0));

        address unwrapper = makeAddr("unwrapper");
        assertEq(new ForeignOmnibridge(SUFFIX, address(0), unwrapper).L1_UNWRAPPER(), unwrapper);
    }

    function test_l1Unwrapper_failedCallbackRevertsMessage() public {
        address unwrapper = address(new RevertingTokenReceiver());
        _mediatorWith(address(0), unwrapper);

        assertTrue(!_exec(EXAMPLE_MESSAGE_ID, _handleNativeAndCallData(address(token), unwrapper, ONE, hex"11")));

        assertEq(token.balanceOf(unwrapper), 0);
        assertEq(mediator.mediatorBalance(address(token)), TWO);
        assertEq(mediator.totalExecutedPerDay(address(token), currentDay), 0);
    }

    function test_l1Unwrapper_strictAlongsideWethRouter() public {
        // Both receivers configured: each gets the strict callback.
        address router = address(new RevertingTokenReceiver());
        address unwrapper = address(new RevertingTokenReceiver());
        _mediatorWith(router, unwrapper);

        assertTrue(!_exec(EXAMPLE_MESSAGE_ID, _handleNativeAndCallData(address(token), router, ONE, hex"11")));
        bytes32 secondId = bytes32(uint256(EXAMPLE_MESSAGE_ID) + 1);
        assertTrue(!_exec(secondId, _handleNativeAndCallData(address(token), unwrapper, ONE, hex"11")));

        assertEq(mediator.mediatorBalance(address(token)), TWO);
        assertEq(_countEvents(address(mediator), RECEIVER_CALLBACK_FAILED_SIG), 0);
    }

    function test_l1Unwrapper_zeroDisablesStrictCallback() public {
        // The mainnet L1Unwrapper address gets no special treatment when no unwrapper is configured.
        address mainnetUnwrapper = 0x3F615bA21Bc6Cc5D4a6D798c5950cc5c42937fbd;
        vm.etch(mainnetUnwrapper, type(RevertingTokenReceiver).runtimeCode);
        _mediatorWith(address(0), address(0));

        assertTrue(
            _exec(EXAMPLE_MESSAGE_ID, _handleNativeAndCallData(address(token), mainnetUnwrapper, ONE, hex"11"))
        );

        assertEq(token.balanceOf(mainnetUnwrapper), ONE);
        assertEq(_countEvents(address(mediator), RECEIVER_CALLBACK_FAILED_SIG), 1);
    }

    // =====================================================================
    // update mediator parameters / request gas limit
    // =====================================================================

    function test_requestGasLimit_setDefault() public {
        _afterInit();

        vm.expectRevert();
        vm.prank(user);
        _foreign().setRequestGasLimit(200000);
        vm.prank(owner);
        _foreign().setRequestGasLimit(200000);

        assertEq(_foreign().requestGasLimit(), 200000);
    }

    function test_requestGasLimit_usedWhenBridgingTokens() public {
        _afterInit();

        _send(0, MIN_PER_TX);
        _send(0, MIN_PER_TX);

        vm.prank(owner);
        _foreign().setRequestGasLimit(200000);

        _send(0, MIN_PER_TX);

        AmbMessage[] memory msgs = _ambMessages();
        assertEq(msgs.length, 3);
        assertEq(msgs[0].gas, 1000000);
        assertEq(msgs[1].gas, 1000000);
        assertEq(msgs[2].gas, 200000);
    }
}
