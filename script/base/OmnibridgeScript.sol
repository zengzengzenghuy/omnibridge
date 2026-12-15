pragma solidity 0.7.5;
pragma abicoder v2;

import "forge-std/Script.sol";
import "../../contracts/upgradeable_contracts/modules/factory/TokenFactory.sol";

/**
 * @dev Shared helpers for Omnibridge deployment scripts.
 */
// bridge() getter of the WETHOmnibridgeRouter and the L1Unwrapper.
interface IWETHOmnibridgeRouterBridge {
    function bridge() external view returns (address);
}

abstract contract OmnibridgeScript is Script {
    /**
     * @dev Checks the WETHOmnibridgeRouter passed to the ForeignOmnibridge constructor: address(0) (no router on this
     * chain), or a contract whose bridge() is the mediator proxy. Any other address would give the strict callback to
     * an unrelated contract.
     */
    function _checkWethRouter(address _router, address _mediator) internal view {
        _checkStrictReceiver("WETH_OMNIBRIDGE_ROUTER", _router, _mediator);
    }

    /**
     * @dev Same as _checkWethRouter, for the L1Unwrapper passed to the ForeignOmnibridge constructor.
     */
    function _checkL1Unwrapper(address _unwrapper, address _mediator) internal view {
        _checkStrictReceiver("L1_UNWRAPPER", _unwrapper, _mediator);
    }

    function _checkStrictReceiver(string memory _name, address _receiver, address _mediator) internal view {
        if (_receiver == address(0)) {
            console2.log(string(abi.encodePacked(_name, " is zero: no strict callback for it on this chain")));
            return;
        }
        require(_isContract(_receiver), string(abi.encodePacked(_name, " has no code")));
        require(
            IWETHOmnibridgeRouterBridge(_receiver).bridge() == _mediator,
            string(abi.encodePacked(_name, ".bridge() is not the mediator"))
        );
    }

    /**
     * @dev Address that signs the broadcast transactions (--private-key, --account, --ledger, ...).
     * Must be called after vm.startBroadcast().
     */
    function _broadcaster() internal returns (address sender) {
        (, sender, ) = vm.readCallers();
    }

    /**
     * @dev Binds the factory to the mediator, its only deployer. Sends the call if the broadcaster owns the
     * factory, otherwise prints it for the factory owner (e.g. a Safe). Must be called after vm.startBroadcast().
     * Reverts if the factory is already bound to another deployer: use one factory per mediator.
     */
    function _setFactoryDeployer(TokenFactory _factory, address _mediator) internal {
        address deployer = _factory.deployer();
        if (deployer == _mediator) {
            return;
        }
        require(deployer == address(0), "token factory is bound to another deployer: use one factory per mediator");
        if (_factory.owner() == _broadcaster()) {
            _factory.setDeployer(_mediator);
            console2.log("Token factory: mediator set as deployer");
        } else {
            console2.log("Token factory owner must call setDeployer(mediator):");
            console2.log("  to:", address(_factory));
            console2.log("  data:");
            console2.logBytes(abi.encodeWithSelector(_factory.setDeployer.selector, _mediator));
        }
    }

    function _isContract(address _addr) internal view returns (bool) {
        uint256 size;
        assembly {
            size := extcodesize(_addr)
        }
        return size > 0;
    }

    function _chainId() internal pure returns (uint256 id) {
        assembly {
            id := chainid() // block.chainid needs solc >= 0.8
        }
    }

    /**
     * @dev Deploys the precompiled PermittableToken (solc 0.4.24) used as the token image.
     */
    function _deployTokenImage() internal returns (address image) {
        string memory json = vm.readFile("precompiled/PermittableToken.json");
        bytes memory code =
            abi.encodePacked(vm.parseJsonBytes(json, ".bytecode"), abi.encode("", "", uint8(0), _chainId()));
        assembly {
            image := create(0, add(code, 0x20), mload(code))
        }
        require(image != address(0), "token image deployment failed");
        console2.log("Token image deployed:", image);
    }

    /**
     * @dev Parses a decimal string such as "0.001" into wei (18 decimals), like web3's toWei.
     */
    function _parseEther(string memory _value) internal pure returns (uint256 result) {
        bytes memory b = bytes(_value);
        bool dot;
        uint256 decimals;
        for (uint256 i = 0; i < b.length; i++) {
            if (b[i] == ".") {
                require(!dot, "invalid number");
                dot = true;
                continue;
            }
            require(b[i] >= "0" && b[i] <= "9", "invalid number");
            if (dot) {
                decimals++;
                require(decimals <= 18, "too many decimals");
            }
            result = result * 10 + (uint8(b[i]) - 48);
        }
        result = result * 10**(18 - decimals);
    }

    function _equal(string memory _a, string memory _b) internal pure returns (bool) {
        return keccak256(bytes(_a)) == keccak256(bytes(_b));
    }
}
