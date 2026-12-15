pragma solidity 0.7.5;
pragma abicoder v2;

import "../omnibridge/OmnibridgeTestBase.sol";
import "../../script/UpgradeOmnibridge.s.sol";

contract MockWethRouter {
    address public bridge;

    constructor(address _bridge) {
        bridge = _bridge;
    }
}

// Takes the parameters directly: vm.setEnv is process-wide and would race between parallel tests.
contract UpgradeOmnibridgeHarness is UpgradeOmnibridge {
    function runWith(
        address _mediator,
        string memory _side,
        string memory _suffix,
        address _newFactory
    ) external returns (address) {
        return _run(_mediator, _side, _suffix, _newFactory, address(0), address(0));
    }

    function runWithRouter(
        address _mediator,
        string memory _side,
        string memory _suffix,
        address _newFactory,
        address _wethRouter,
        address _l1Unwrapper
    ) external returns (address) {
        return _run(_mediator, _side, _suffix, _newFactory, _wethRouter, _l1Unwrapper);
    }

    function checkWethRouter(address _router, address _mediator) external view {
        _checkWethRouter(_router, _mediator);
    }

    function checkL1Unwrapper(address _unwrapper, address _mediator) external view {
        _checkL1Unwrapper(_unwrapper, _mediator);
    }

    // The upgrade and rollback batches the script prints for a Safe, for a given new implementation.
    function batches(
        address _mediator,
        address _newFactory,
        address _implementation
    ) external view returns (Call[] memory upgrade, Call[] memory rollback) {
        Context memory c = _loadAndCheck(_mediator, _newFactory);
        c.implementation = _implementation;
        return (_upgradeBatch(c), _rollbackBatch(c));
    }
}

/**
 * @dev Runs script/UpgradeOmnibridge.s.sol against a local HomeOmnibridge proxy (audit PR6-2): the upgrade batch must
 * switch the token factory together with the implementation, and never leave a partial upgrade behind.
 */
contract UpgradeOmnibridgeScriptTest is OmnibridgeTestBase {
    UpgradeOmnibridgeHarness internal script;
    address internal factoryArg;
    EternalStorageProxy internal proxy;
    TokenFactory internal newFactory;
    // vm.startBroadcast() without arguments signs as the default sender.
    address internal broadcaster = DEFAULT_SENDER;

    function _isHome() internal pure override returns (bool) {
        return true;
    }

    function _deployMediator() internal override returns (address) {
        return address(new HomeOmnibridge(SUFFIX));
    }

    function setUp() public override {
        super.setUp();
        _useProxy();
        _initialize();
        proxy = EternalStorageProxy(payable(address(mediator)));

        newFactory = new TokenFactory(owner, tokenImage);
        script = new UpgradeOmnibridgeHarness();
        factoryArg = address(newFactory);
    }

    function _runScript() internal returns (address) {
        return script.runWith(address(proxy), "home", SUFFIX, factoryArg);
    }

    // Hands the upgradeability, bridge and new factory ownership to `_to`.
    function _transferAllOwnership(address _to) internal {
        vm.startPrank(owner);
        proxy.transferProxyOwnership(_to);
        mediator.transferOwnership(_to);
        newFactory.transferOwnership(_to);
        vm.stopPrank();
    }

    function test_ownerSigner_upgradesAndSwitchesFactory() public {
        _transferAllOwnership(broadcaster);
        uint256 version = proxy.version();

        address implementation = _runScript();

        assertEq(proxy.implementation(), implementation);
        assertEq(proxy.version(), version + 1);
        assertEq(address(mediator.tokenFactory()), address(newFactory));
        assertTrue(newFactory.isDeployer(address(proxy)));

        // A new token is deployed through the new factory at its predicted address.
        address source = makeAddr("sourceToken");
        address predicted = mediator.bridgedTokenAddressOrPredicted(source);
        assertEq(predicted, newFactory.predictTokenProxyAddress(source));
        _executeDeployAndHandle(source);
        assertEq(mediator.bridgedTokenAddress(source), predicted);
    }

    function test_safeOwner_sendsNothingButTheImplementation() public {
        address safe = makeAddr("safe");
        _transferAllOwnership(safe);
        address oldImplementation = proxy.implementation();
        uint256 version = proxy.version();

        _runScript();

        // Only printed: nothing changed on the proxy, so no partial upgrade.
        assertEq(proxy.implementation(), oldImplementation);
        assertEq(proxy.version(), version);
        assertEq(address(mediator.tokenFactory()), address(tokenFactory));
        assertTrue(!newFactory.isDeployer(address(proxy)));
    }

    function test_safeOwner_printedBatchUpgradesAndRollbackRestores() public {
        address safe = makeAddr("safe");
        _transferAllOwnership(safe);
        address oldImplementation = proxy.implementation();
        address implementation = address(new HomeOmnibridge(SUFFIX));
        (UpgradeOmnibridge.Call[] memory upgrade, UpgradeOmnibridge.Call[] memory rollback) =
            script.batches(address(proxy), address(newFactory), implementation);
        assertEq(upgrade.length, 3); // setDeployer, upgradeTo, setTokenFactory

        _executeAs(safe, upgrade);
        assertEq(proxy.implementation(), implementation);
        assertEq(address(mediator.tokenFactory()), address(newFactory));
        assertTrue(newFactory.isDeployer(address(proxy)));
        address source = makeAddr("sourceToken");
        _executeDeployAndHandle(source);
        assertEq(mediator.bridgedTokenAddress(source), newFactory.predictTokenProxyAddress(source));

        _executeAs(safe, rollback);
        assertEq(proxy.implementation(), oldImplementation);
        assertEq(address(mediator.tokenFactory()), address(tokenFactory));
    }

    function _executeAs(address _sender, UpgradeOmnibridge.Call[] memory _batch) internal {
        for (uint256 i = 0; i < _batch.length; i++) {
            vm.prank(_sender);
            (bool ok, ) = _batch[i].to.call(_batch[i].data);
            assertTrue(ok, _batch[i].label);
        }
    }

    function test_revertsWhenOwnersDiffer() public {
        _transferAllOwnership(broadcaster);
        vm.prank(broadcaster);
        proxy.transferProxyOwnership(makeAddr("otherUpgradeOwner"));

        vm.expectRevert(
            bytes("upgradeability owner and bridge owner differ: upgradeTo and setTokenFactory cannot run in one batch")
        );
        _runScript();
    }

    function test_revertsWhenFactoryOwnerIsNotBridgeOwner() public {
        _transferAllOwnership(broadcaster);
        vm.prank(broadcaster);
        newFactory.transferOwnership(makeAddr("otherFactoryOwner"));

        vm.expectRevert(bytes("NEW_TOKEN_FACTORY owner must be the bridge owner"));
        _runScript();
    }

    function test_checkWethRouter() public {
        // Zero: no router on this chain.
        script.checkWethRouter(address(0), address(proxy));
        // A router built on top of this mediator.
        script.checkWethRouter(address(new MockWethRouter(address(proxy))), address(proxy));

        address eoa = makeAddr("eoa");
        vm.expectRevert(bytes("WETH_OMNIBRIDGE_ROUTER has no code"));
        script.checkWethRouter(eoa, address(proxy));

        address otherRouter = address(new MockWethRouter(makeAddr("otherMediator")));
        vm.expectRevert(bytes("WETH_OMNIBRIDGE_ROUTER.bridge() is not the mediator"));
        script.checkWethRouter(otherRouter, address(proxy));
    }

    function test_revertsWhenWethRouterGivenOnHomeSide() public {
        _transferAllOwnership(broadcaster);
        address router = address(new MockWethRouter(address(proxy)));

        vm.expectRevert(bytes("WETH_OMNIBRIDGE_ROUTER is only used on the foreign side"));
        script.runWithRouter(address(proxy), "home", SUFFIX, factoryArg, router, address(0));
    }

    function test_checkL1Unwrapper() public {
        script.checkL1Unwrapper(address(0), address(proxy));
        script.checkL1Unwrapper(address(new MockWethRouter(address(proxy))), address(proxy));

        address eoa = makeAddr("eoa");
        vm.expectRevert(bytes("L1_UNWRAPPER has no code"));
        script.checkL1Unwrapper(eoa, address(proxy));

        address otherUnwrapper = address(new MockWethRouter(makeAddr("otherMediator")));
        vm.expectRevert(bytes("L1_UNWRAPPER.bridge() is not the mediator"));
        script.checkL1Unwrapper(otherUnwrapper, address(proxy));
    }

    function test_revertsWhenL1UnwrapperGivenOnHomeSide() public {
        _transferAllOwnership(broadcaster);
        address unwrapper = address(new MockWethRouter(address(proxy)));

        vm.expectRevert(bytes("L1_UNWRAPPER is only used on the foreign side"));
        script.runWithRouter(address(proxy), "home", SUFFIX, factoryArg, address(0), unwrapper);
    }

    function test_revertsWhenNewFactoryIsBoundToAnotherDeployer() public {
        _transferAllOwnership(broadcaster);
        vm.prank(broadcaster);
        newFactory.setDeployer(makeAddr("otherMediator"));

        vm.expectRevert(bytes("NEW_TOKEN_FACTORY is bound to another deployer"));
        _runScript();
    }

    function test_revertsWithoutNewFactoryWhenCurrentFactoryIsOld() public {
        _transferAllOwnership(broadcaster);
        // A contract without isDeployer stands in for the pre-CREATE2 factory.
        vm.prank(broadcaster);
        mediator.setTokenFactory(address(amb));
        factoryArg = address(0);

        vm.expectRevert(bytes("NEW_TOKEN_FACTORY required: the current factory does not support the new deploy call"));
        _runScript();
    }

    function test_withoutNewFactory_keepsCompatibleCurrentFactory() public {
        _transferAllOwnership(broadcaster);
        vm.prank(owner);
        tokenFactory.transferOwnership(broadcaster);
        factoryArg = address(0);

        address implementation = _runScript();

        assertEq(proxy.implementation(), implementation);
        assertEq(address(mediator.tokenFactory()), address(tokenFactory));
    }

    // Delivers a deployAndHandleBridgedTokens message from the other side mediator through the AMB mock.
    function _executeDeployAndHandle(address _source) internal {
        bytes memory data =
            abi.encodeWithSelector(
                mediator.deployAndHandleBridgedTokens.selector,
                _source,
                "Source",
                "SRC",
                uint8(18),
                user,
                1 ether
            );
        amb.executeMessageCall(address(mediator), otherSideMediator, data, bytes32(uint256(1)), 2000000);
        assertTrue(amb.messageCallStatus(bytes32(uint256(1))), "deploy message failed");
    }
}
