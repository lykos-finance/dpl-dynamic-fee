// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {DynamicFeeLens} from "../src/DynamicFeeLens.sol";
import {DynamicFeeLFConfig} from "./DynamicFeeLFConfig.sol";

/// @notice Standalone deployment script for DynamicFeeLens on any supported chain
///         (e.g. deploying DynamicFeeLens on Ethereum Mainnet for the existing live hook
///         0xC971D348357BDD36FC444045bA96e9494A3970Cc).
contract DeployDynamicFeeLens is DynamicFeeLFConfig {
    address internal constant ETHEREUM_LIVE_HOOK = 0xC971D348357BDD36FC444045bA96e9494A3970Cc;

    function run() external returns (address lens) {
        ChainConfig memory cfg = getChainConfig(block.chainid);
        (address deployer, uint256 pk) = _resolveBroadcaster(cfg.isTestnet);

        console.log("==============================================");
        console.log("  Deploying DynamicFeeLens (", PROJECT_NAME, ")");
        console.log("  Network:  ", cfg.name);
        console.log("  Chain ID: ", block.chainid);
        console.log("  Deployer: ", deployer);
        console.log("==============================================");

        _startBroadcastWith(deployer, pk);
        lens = address(new DynamicFeeLens());
        vm.stopBroadcast();

        require(lens.code.length > 0, "DynamicFeeLens has no code");
        console.log("  Lens (LIVE):", lens);

        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) {
            _recordLens(cfg, deployer, lens);
        }
    }

    function _recordLens(ChainConfig memory cfg, address deployer, address lens) internal {
        string memory outPath = string.concat(vm.projectRoot(), "/deployments/", cfg.slug, ".json");
        if (vm.exists(outPath)) {
            vm.writeJson(vm.toString(lens), outPath, ".lens");
            console.log("  Updated .lens in:", outPath);
            return;
        }

        address hook = block.chainid == 1 ? ETHEREUM_LIVE_HOOK : vm.envOr("HOOK_ADDRESS", address(0));
        string memory obj = "lensDep";
        vm.serializeString(obj, "project", PROJECT_NAME);
        vm.serializeString(obj, "network", cfg.name);
        vm.serializeUint(obj, "chainId", cfg.chainId);
        vm.serializeBool(obj, "isTestnet", cfg.isTestnet);
        vm.serializeAddress(obj, "deployer", deployer);
        vm.serializeAddress(obj, "treasury", DEFAULT_TREASURY);
        vm.serializeAddress(obj, "poolManager", cfg.poolManager);
        vm.serializeAddress(obj, "ethUsdFeed", cfg.ethUsdFeed);
        vm.serializeAddress(obj, "hook", hook);
        vm.serializeUint(obj, "startBlock", block.chainid == 1 ? 26390706 : _currentChainBlockNumber(cfg.chainId));
        string memory finalJson = vm.serializeAddress(obj, "lens", lens);
        vm.writeJson(finalJson, outPath);
        console.log("  Saved lens deployment record:", outPath);
    }
}
