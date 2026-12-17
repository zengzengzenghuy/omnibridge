// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.7.5;
pragma abicoder v2;

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";

import {ForeignOmnibridge} from "../contracts/upgradeable_contracts/ForeignOmnibridge.sol";

/**
 * @title DeployForeignOmnibridge
 * @dev Deploys a ForeignOmnibridge implementation. Nothing else: the proxy, its parameters and
 *      every module already exist on chain, and pointing the proxy at this implementation is a
 *      separate `upgradeTo` call from the proxy upgradeability owner.
 *
 *      The WETH router and the L1Unwrapper are constructor immutables. Both env vars are required, with no
 *      default, so a missing value cannot silently drop a strict callback; pass the zero address for one that
 *      does not exist on the chain. Ethereum mainnet:
 *        WETH_OMNIBRIDGE_ROUTER=0xa6439Ca0FCbA1d0F80df0bE6A17220feD9c9038a
 *        L1_UNWRAPPER=0x3F615bA21Bc6Cc5D4a6D798c5950cc5c42937fbd
 *      script/UpgradeOmnibridge.s.sol does the same and also checks both addresses against the proxy.
 *
 *      Usage:
 *        forge script foundry-scripts/DeployForeignOmnibridge.s.sol \
 *          --rpc-url $FOREIGN_RPC_URL --broadcast --private-key $DEPLOYMENT_ACCOUNT_PRIVATE_KEY
 */
contract DeployForeignOmnibridge is Script {
    function run() external returns (address implementation) {
        address wethRouter = vm.envAddress("WETH_OMNIBRIDGE_ROUTER");
        address l1Unwrapper = vm.envAddress("L1_UNWRAPPER");

        vm.startBroadcast();
        implementation = address(new ForeignOmnibridge(" from xDai", wethRouter, l1Unwrapper));
        vm.stopBroadcast();
        console.log("ForeignOmnibridge implementation:", implementation);
        console.log("  WETH_OMNIBRIDGE_ROUTER:", wethRouter);
        console.log("  L1_UNWRAPPER:", l1Unwrapper);
    }
}
