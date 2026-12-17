pragma solidity 0.7.5;
pragma abicoder v2;

import "./base/E2EBase.sol";

// AMB owner setter for the gas cap (BasicAMB in gnosischain/tokenbridge-contracts).
interface IAMBGasCap {
    function owner() external view returns (address);

    function maxGasPerTx() external view returns (uint256);

    function setMaxGasPerTx(uint256 _maxGasPerTx) external;
}

/**
 * @dev Runs the upgrade procedure of docs/GLAMSTERDAM_UPGRADE.md against the production Omnibridge pair on Ethereum
 * and Gnosis Chain: the token factories (step 1), the implementations (step 2), then one Safe batch per chain that
 * upgrades the mediator and raises the gas parameters (step 3). Then runs the post-upgrade checks and bridges a new
 * token from each side, checking it lands at the predicted CREATE2 address and that each message carries the new
 * header gas limit.
 * The forks run under `cancun` rules, so this checks the procedure and the limits, not the Glamsterdam gas figures.
 */
contract UpgradeProcedureE2ETest is E2EBase {
    // EIP-7997 deterministic deployment factory, same address on both chains.
    address internal constant EIP7997_FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    bytes32 internal constant TOKEN_FACTORY_SALT = bytes32(0);

    // Tokens already bridged before the upgrade, used to check the stored address still wins after it.
    address internal constant WETH_ETHEREUM = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2; // native on Ethereum
    address internal constant WXDAI_GNOSIS = 0xe91D153E0b41518A2Ce8Dd3D7944Fa863463a97d; // WXDAI, native on Gnosis

    // Step 3: the gas parameters of docs/GLAMSTERDAM_UPGRADE.md, "Gas limits raised with the upgrade".
    uint256 internal constant MAX_GAS_PER_TX = 5000000; // Home AMB and Foreign AMB caps
    bytes4 internal constant DEPLOY_AND_HANDLE = 0x2ae87cdd;
    bytes4 internal constant DEPLOY_AND_HANDLE_AND_CALL = 0xd522cfd7;
    uint256 internal constant DEPLOY_GAS_LIMIT = 4800000; // Gnosis -> Ethereum deploy messages
    bytes4 internal constant HANDLE_NATIVE_AND_CALL = 0x867f7a4d;
    uint256 internal constant UNWRAP_GAS_LIMIT = 1000000; // Gnosis -> Ethereum WETH-to-ETH unwraps
    uint256 internal constant NEW_FOREIGN_REQUEST_GAS_LIMIT = 5000000; // every Ethereum -> Gnosis message

    uint256 internal constant SUPPLY = 1000 ether;
    uint256 internal constant VALUE = 1 ether;

    address internal factoryDeployer = makeAddr("factoryDeployer");

    TokenFactory internal foreignFactory;
    TokenFactory internal homeFactory;

    function setUp() public override {
        super.setUp();
        foreignMediator = ForeignOmnibridge(FOREIGN_OMNIBRIDGE);
        homeMediator = HomeOmnibridge(HOME_OMNIBRIDGE);
    }

    // ---------------------------------------------------------------------
    // Upgrade procedure
    // ---------------------------------------------------------------------

    /**
     * @dev Step 1, as script/DeployTokenFactory.s.sol: EIP-7997 deploy with (owner = deployer, image = 0),
     * then setTokenImage(existing image), setDeployer(mediator), transferOwnership(bridge owner).
     */
    function _step1_deployTokenFactory(uint256 _fork, BasicOmnibridge _mediator) internal returns (TokenFactory) {
        vm.selectFork(_fork);
        address image = _mediator.tokenFactory().tokenImage(); // reuse the chain's existing token image
        address bridgeOwner_ = _mediator.owner();

        bytes memory initCode =
            abi.encodePacked(type(TokenFactory).creationCode, abi.encode(factoryDeployer, address(0)));
        vm.prank(factoryDeployer);
        (bool ok, bytes memory ret) = EIP7997_FACTORY.call(abi.encodePacked(TOKEN_FACTORY_SALT, initCode));
        assertTrue(ok && ret.length == 20, "EIP-7997 deployment failed");
        address deployed;
        assembly {
            deployed := shr(96, mload(add(ret, 0x20)))
        }
        TokenFactory factory = TokenFactory(deployed);

        vm.startPrank(factoryDeployer);
        factory.setTokenImage(image);
        factory.setDeployer(address(_mediator));
        factory.transferOwnership(bridgeOwner_);
        vm.stopPrank();
        return factory;
    }

    // Step 2: new mediator implementation with the live name suffix.
    function _step2_deployImplementation(uint256 _fork, bool _isHome) internal returns (address) {
        vm.selectFork(_fork);
        return _isHome ? address(new HomeOmnibridge(HOME_SUFFIX)) : address(new ForeignOmnibridge(FOREIGN_SUFFIX, WETH_OMNIBRIDGE_ROUTER, L1_UNWRAPPER));
    }

    /**
     * @dev Step 3: one Safe batch per chain, executed by the bridge owner: upgradeTo, setTokenFactory, then the gas
     * parameters (each AMB cap before the limits below it). Every call runs as the same account, so the batch fails
     * if any target has another owner. `_withGasLimits` = false leaves the gas parameter calls out.
     */
    function _step3_safeBatch(
        uint256 _fork,
        BasicOmnibridge _mediator,
        address _implementation,
        TokenFactory _factory,
        bool _withGasLimits
    ) internal {
        vm.selectFork(_fork);
        EternalStorageProxy proxy = EternalStorageProxy(payable(address(_mediator)));
        address safe = _mediator.owner();
        uint256 newVersion = proxy.version() + 1;

        vm.startPrank(safe);
        proxy.upgradeTo(newVersion, _implementation);
        _mediator.setTokenFactory(address(_factory));
        if (_withGasLimits) {
            if (address(_mediator) == HOME_OMNIBRIDGE) {
                _homeGasLimitCalls();
            } else {
                _foreignGasLimitCalls();
            }
        }
        vm.stopPrank();

        assertEq(proxy.implementation(), _implementation);
        assertEq(proxy.version(), newVersion);
        assertEq(address(_mediator.tokenFactory()), address(_factory));
    }

    // Gnosis part of the step 3 batch: Home AMB cap, then the gas limit manager's selector limits.
    function _homeGasLimitCalls() internal {
        IAMBGasCap(HOME_AMB).setMaxGasPerTx(MAX_GAS_PER_TX);
        SelectorTokenGasLimitManager manager = SelectorTokenGasLimitManager(address(homeMediator.gasLimitManager()));
        manager.setRequestGasLimit(DEPLOY_AND_HANDLE, DEPLOY_GAS_LIMIT);
        manager.setRequestGasLimit(DEPLOY_AND_HANDLE_AND_CALL, DEPLOY_GAS_LIMIT);
        manager.setRequestGasLimit(HANDLE_NATIVE_AND_CALL, UNWRAP_GAS_LIMIT);

        assertEq(IAMBGasCap(HOME_AMB).maxGasPerTx(), MAX_GAS_PER_TX);
        assertEq(manager.requestGasLimit(DEPLOY_AND_HANDLE), DEPLOY_GAS_LIMIT);
        assertEq(manager.requestGasLimit(DEPLOY_AND_HANDLE_AND_CALL), DEPLOY_GAS_LIMIT);
        assertEq(manager.requestGasLimit(HANDLE_NATIVE_AND_CALL), UNWRAP_GAS_LIMIT);
    }

    // Ethereum part of the step 3 batch: Foreign AMB cap, then the mediator's request gas limit.
    function _foreignGasLimitCalls() internal {
        IAMBGasCap(FOREIGN_AMB).setMaxGasPerTx(MAX_GAS_PER_TX);
        foreignMediator.setRequestGasLimit(NEW_FOREIGN_REQUEST_GAS_LIMIT);

        assertEq(IAMBGasCap(FOREIGN_AMB).maxGasPerTx(), MAX_GAS_PER_TX);
        assertEq(foreignMediator.requestGasLimit(), NEW_FOREIGN_REQUEST_GAS_LIMIT);
    }

    function _runProcedure(bool _withGasLimits) internal {
        foreignFactory = _step1_deployTokenFactory(foreignFork, foreignMediator);
        homeFactory = _step1_deployTokenFactory(homeFork, homeMediator);

        address foreignImpl = _step2_deployImplementation(foreignFork, false);
        address homeImpl = _step2_deployImplementation(homeFork, true);

        // Gnosis batch first, so Gnosis -> Ethereum deploy messages carry the new limit before Ethereum is upgraded.
        _step3_safeBatch(homeFork, homeMediator, homeImpl, homeFactory, _withGasLimits);
        _step3_safeBatch(foreignFork, foreignMediator, foreignImpl, foreignFactory, _withGasLimits);

        _clearMessages();
    }

    // "Check after the upgrade" of the procedure.
    function _checkAfterUpgrade(
        uint256 _fork,
        BasicOmnibridge _mediator,
        TokenFactory _factory,
        address _alreadyBridgedNative,
        address _storedBridged
    ) internal {
        vm.selectFork(_fork);
        assertEq(address(_mediator.tokenFactory()), address(_factory));
        assertTrue(_factory.isDeployer(address(_mediator)));
        assertEq(_factory.owner(), _mediator.owner());
        assertTrue(_hasCode(_factory.tokenImage()));

        assertEq(_mediator.bridgedTokenAddressOrPredicted(_alreadyBridgedNative), _storedBridged);
        address neverBridged = makeAddr("neverBridged");
        assertEq(_mediator.bridgedTokenAddressOrPredicted(neverBridged), _factory.predictTokenProxyAddress(neverBridged));
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    // Fee the production fee manager on Gnosis takes for `_value` of `_token` (0 without a fee manager).
    function _homeFee(bool _homeToForeign, address _token, uint256 _value) internal returns (uint256) {
        vm.selectFork(homeFork);
        OmnibridgeFeeManager manager = homeMediator.feeManager();
        if (address(manager) == address(0)) return 0;
        bytes32 feeType = _homeToForeign ? manager.HOME_TO_FOREIGN_FEE() : manager.FOREIGN_TO_HOME_FEE();
        return manager.calculateFee(feeType, _token, _value);
    }

    // Gas limit field of an AMB message: messageId (32) ++ sender (20) ++ executor (20) ++ gasLimit (4) ++ ...
    function _messageGasLimit(bytes memory _message) internal pure returns (uint256 gasLimit) {
        assembly {
            gasLimit := shr(224, mload(add(_message, 104))) // 32 (length) + 32 + 20 + 20
        }
    }

    // Like _relayToHome, also returning the gas limit the message carries.
    function _relayToHomeWithGas() internal returns (bool status, uint256 gasLimit) {
        (bytes32 messageId, bytes memory message) = _takeMessage(FOREIGN_AMB, USER_REQUEST_FOR_AFFIRMATION);
        gasLimit = _messageGasLimit(message);

        vm.selectFork(homeFork);
        vm.prank(validator);
        IHomeAMB(HOME_AMB).executeAffirmation(message);
        status = IHomeAMB(HOME_AMB).messageCallStatus(messageId);
    }

    // Like _relayToForeign, also returning the gas limit the message carries.
    function _relayToForeignWithGas() internal returns (bool status, uint256 gasLimit) {
        (bytes32 messageId, bytes memory message) = _takeMessage(HOME_AMB, USER_REQUEST_FOR_SIGNATURE);
        gasLimit = _messageGasLimit(message);

        vm.selectFork(foreignFork);
        vm.prank(validator);
        IForeignAMB(FOREIGN_AMB).executeSignatures(message, _sign(message));
        status = IForeignAMB(FOREIGN_AMB).messageCallStatus(messageId);
    }

    // ---------------------------------------------------------------------
    // Tests
    // ---------------------------------------------------------------------

    function test_procedure_upgradesBothSides() public {
        vm.selectFork(foreignFork);
        address storedOnForeign = foreignMediator.bridgedTokenAddress(WXDAI_GNOSIS);
        vm.selectFork(homeFork);
        address storedOnHome = homeMediator.bridgedTokenAddress(WETH_ETHEREUM);
        assertTrue(storedOnForeign != address(0) && storedOnHome != address(0), "expected already bridged tokens");

        _runProcedure(true);

        // Same deployer + salt give the same factory address on both chains.
        assertEq(address(foreignFactory), address(homeFactory));

        _checkAfterUpgrade(foreignFork, foreignMediator, foreignFactory, WXDAI_GNOSIS, storedOnForeign);
        _checkAfterUpgrade(homeFork, homeMediator, homeFactory, WETH_ETHEREUM, storedOnHome);
    }

    function test_procedure_bridgeNewTokenFromEthereum() public {
        _runProcedure(true);

        vm.selectFork(foreignFork);
        E2EToken token = _deployToken(SUPPLY);
        vm.selectFork(homeFork);
        address predicted = homeMediator.bridgedTokenAddressOrPredicted(address(token));
        assertTrue(!_hasCode(predicted));

        // Ethereum -> Gnosis: first bridge deploys the token at the predicted address, with the step 3 gas limit
        vm.selectFork(foreignFork);
        _relayTokens(foreignMediator, address(token), user, VALUE);
        (bool status, uint256 gasLimit) = _relayToHomeWithGas();
        assertEq(gasLimit, NEW_FOREIGN_REQUEST_GAS_LIMIT);
        assertTrue(status, "message failed on Gnosis");

        ERC20 bridged = ERC20(homeMediator.bridgedTokenAddress(address(token)));
        assertEq(address(bridged), predicted);
        assertEq(homeFactory.predictTokenProxyAddress(address(token)), predicted);
        assertEq(bridged.name(), "E2E Token from Mainnet");
        assertEq(bridged.symbol(), "E2E");
        assertEq(uint256(bridged.decimals()), 18);
        assertEq(homeMediator.nativeTokenAddress(address(bridged)), address(token));
        assertEq(IBridgedToken(address(bridged)).owner(), address(homeMediator));
        uint256 received = VALUE - _homeFee(false, address(bridged), VALUE);
        vm.selectFork(homeFork);
        assertEq(bridged.balanceOf(user), received);

        // Gnosis -> Ethereum: bridge everything back
        _relayTokens(homeMediator, address(bridged), user, received);
        uint256 returned = received - _homeFee(true, address(bridged), received);
        (, bool backStatus) = _relayToForeign();
        assertTrue(backStatus, "message failed on Ethereum");

        assertEq(token.balanceOf(user), SUPPLY - VALUE + returned);
        assertEq(foreignMediator.mediatorBalance(address(token)), VALUE - returned);
    }

    function test_procedure_bridgeNewTokenFromGnosis() public {
        _runProcedure(true);

        vm.selectFork(homeFork);
        E2EToken token = _deployToken(SUPPLY);
        vm.selectFork(foreignFork);
        address predicted = foreignMediator.bridgedTokenAddressOrPredicted(address(token));
        assertTrue(!_hasCode(predicted));

        // Gnosis -> Ethereum: first bridge deploys the token at the predicted address, with the step 3 gas limit
        vm.selectFork(homeFork);
        _relayTokens(homeMediator, address(token), user, VALUE);
        uint256 sent = VALUE - _homeFee(true, address(token), VALUE);
        (bool status, uint256 gasLimit) = _relayToForeignWithGas();
        assertEq(gasLimit, DEPLOY_GAS_LIMIT);
        assertTrue(status, "message failed on Ethereum");

        ERC20 bridged = ERC20(foreignMediator.bridgedTokenAddress(address(token)));
        assertEq(address(bridged), predicted);
        assertEq(foreignFactory.predictTokenProxyAddress(address(token)), predicted);
        assertEq(bridged.name(), "E2E Token from xDai");
        assertEq(bridged.symbol(), "E2E");
        assertEq(uint256(bridged.decimals()), 18);
        assertEq(foreignMediator.nativeTokenAddress(address(bridged)), address(token));
        assertEq(IBridgedToken(address(bridged)).owner(), address(foreignMediator));
        assertEq(bridged.balanceOf(user), sent);

        // Ethereum -> Gnosis: bridge everything back
        _relayTokens(foreignMediator, address(bridged), user, sent);
        (, bool backStatus) = _relayToHome();
        assertTrue(backStatus, "message failed on Gnosis");

        uint256 returned = sent - _homeFee(false, address(token), sent);
        assertEq(token.balanceOf(user), SUPPLY - VALUE + returned);
    }

    // Without the gas parameter calls in the step 3 batch, Gnosis -> Ethereum deploy messages keep the old 600,000
    // limit: the CREATE2 deploy needs more even under today's rules, so the message fails on Ethereum.
    function test_procedure_withoutGasLimits_gnosisToEthereumDeployFails() public {
        _runProcedure(false);

        vm.selectFork(homeFork);
        E2EToken token = _deployToken(SUPPLY);
        _relayTokens(homeMediator, address(token), user, VALUE);
        (bool status, uint256 gasLimit) = _relayToForeignWithGas();

        assertLt(gasLimit, DEPLOY_GAS_LIMIT);
        assertTrue(!status, "expected the deploy message to fail");
        assertEq(foreignMediator.bridgedTokenAddress(address(token)), address(0));
    }
}
