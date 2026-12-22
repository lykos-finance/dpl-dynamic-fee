// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {HookMiner} from "../test/libraries/HookMiner.sol";
import {HookFactoryV8} from "./DeployV8(slv).s.sol";
import {VolatilityGuardHookV8} from "../src/dynamic-fee(slv-V8).sol";
import {DynamicFeeLens} from "../src/DynamicFeeLens.sol";
import {DynamicFeeLFConfig, IAggregatorV3, TestnetEthUsdFeed} from "./DynamicFeeLFConfig.sol";

/// @notice Multi-chain deployment script for Dynamic Fee-LF + DynamicFeeLens.
///         Supports Robinhood Chain (4663), Base (8453), Arbitrum One (42161),
///         Robinhood Chain Testnet (46630), Base Sepolia (84532), and Ethereum (1).
///
/// Works directly with Foundry keystore (`--account lf-dplr`) or `PRIVATE_KEY` env var.
/// Default immutable treasury: 0xE31CaA17A5cc711E2f800c536B52bcd789b46717
contract DeployDynamicFeeLF is DynamicFeeLFConfig {
    struct DeployOutput {
        address hook;
        address lens;
        address factory;
        address feed;
        bytes32 salt;
        uint256 threshold;
        uint256 startBlock;
        bytes constructorArgs;
    }

    function run() public returns (address hook, address lens, address factoryAddr, address feedAddr, bytes32 salt) {
        ChainConfig memory cfg = getChainConfig(block.chainid);
        (address deployer, uint256 pk) = _resolveBroadcaster(cfg.isTestnet);
        address treasury = _resolveAndValidateTreasury(cfg.isTestnet);
        require(cfg.poolManager.code.length > 0, "PoolManager has no code on this chain");

        _logHeader(cfg, deployer, treasury);

        DeployOutput memory out;
        out.feed = _resolveAndValidateFeed(cfg, deployer, pk);
        out = _deployAll(cfg, deployer, pk, treasury, out.feed);

        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) {
            _writeDeploymentJson(cfg, deployer, treasury, out);
        }
        return (out.hook, out.lens, out.factory, out.feed, out.salt);
    }

    function _resolveAndValidateTreasury(bool isTestnet) internal view returns (address treasury) {
        treasury = vm.envOr("TREASURY", DEFAULT_TREASURY);
        require(treasury != address(0), "zero treasury");
        if (!isTestnet && !vm.envOr("ALLOW_CUSTOM_TREASURY", false)) {
            require(treasury == DEFAULT_TREASURY, "Mainnet treasury must match 0xE31CaA17...b46717");
        }
    }

    function _logHeader(ChainConfig memory cfg, address deployer, address treasury) internal view {
        console.log("==============================================");
        console.log("  Deploying:", PROJECT_NAME);
        console.log("  Network:  ", cfg.name);
        console.log("  Chain ID: ", block.chainid);
        console.log("  Deployer: ", deployer);
        console.log("  Treasury: ", treasury);
        console.log("  PoolMgr:  ", cfg.poolManager);
        console.log("==============================================");
    }

    function _resolveAndValidateFeed(ChainConfig memory cfg, address deployer, uint256 pk)
        internal
        returns (address feedAddr)
    {
        feedAddr = vm.envOr("ETH_USD_FEED", cfg.ethUsdFeed);
        if (feedAddr == address(0)) {
            require(cfg.isTestnet, "Mainnet requires official Chainlink ETH/USD feed");
            int256 mockPrice = int256(vm.envOr("TESTNET_ETH_USD_E8", uint256(1500e8)));
            _startBroadcastWith(deployer, pk);
            feedAddr = address(new TestnetEthUsdFeed(mockPrice));
            vm.stopBroadcast();
            console.log("  Deployed TestnetEthUsdFeed:", feedAddr);
        }

        require(feedAddr.code.length > 0, "ETH/USD feed has no code");
        require(IAggregatorV3(feedAddr).decimals() == 8, "ETH/USD feed must have 8 decimals");
        (, int256 answer,, uint256 updatedAt,) = IAggregatorV3(feedAddr).latestRoundData();
        require(answer > 0, "ETH/USD feed returned non-positive price");
        if (!cfg.isTestnet) {
            require(block.timestamp <= updatedAt + cfg.feedMaxStaleness, "ETH/USD feed is stale");
        }
        console.log("  ETH/USD Feed:", feedAddr);
        console.log("  ETH/USD (1e8):", uint256(answer));
    }

    function _deployAll(
        ChainConfig memory cfg,
        address deployer,
        uint256 pk,
        address treasury,
        address feedAddr
    ) internal returns (DeployOutput memory out) {
        out.feed = feedAddr;
        out.startBlock = _currentChainBlockNumber(cfg.chainId);

        _startBroadcastWith(deployer, pk);
        HookFactoryV8 factory = new HookFactoryV8();
        vm.stopBroadcast();
        out.factory = address(factory);
        console.log("  Factory:     ", out.factory);

        out.constructorArgs = abi.encode(cfg.poolManager, treasury, feedAddr);
        address predicted;
        (predicted, out.salt) =
            HookMiner.find(out.factory, HOOK_FLAGS, type(VolatilityGuardHookV8).creationCode, out.constructorArgs);
        require(uint160(predicted) & uint160(0x3FFF) == HOOK_FLAGS, "Mined address has wrong hook flags");
        console.log("  Predicted:   ", predicted);
        console.log("  Salt:        ", vm.toString(out.salt));

        _startBroadcastWith(deployer, pk);
        out.hook = factory.deploy(abi.encodePacked(type(VolatilityGuardHookV8).creationCode, out.constructorArgs), out.salt);
        out.lens = address(new DynamicFeeLens());
        vm.stopBroadcast();

        require(out.hook == predicted, "Hook address mismatch");
        require(out.hook.code.length > 0, "Hook has no deployed code");
        require(out.lens.code.length > 0, "DynamicFeeLens has no deployed code");
        require(address(VolatilityGuardHookV8(out.hook).poolManager()) == cfg.poolManager, "PoolManager mismatch");
        require(VolatilityGuardHookV8(out.hook).treasury() == treasury, "Treasury mismatch");
        require(address(VolatilityGuardHookV8(out.hook).ethUsdFeed()) == feedAddr, "Feed mismatch");
        out.threshold = VolatilityGuardHookV8(out.hook).payoutThreshold();
        require(out.threshold > 0, "Invalid payoutThreshold");

        console.log("  Hook (LIVE): ", out.hook);
        console.log("  Lens (LIVE): ", out.lens);
        console.log("  Start Block: ", out.startBlock);
        console.log("  Threshold:   ", out.threshold, "wei");
        console.log("  Constructor args (ABI-encoded):");
        console.logBytes(out.constructorArgs);
    }

    function _writeDeploymentJson(
        ChainConfig memory cfg,
        address deployer,
        address treasury,
        DeployOutput memory out
    ) internal {
        string memory obj = "dep";
        vm.serializeString(obj, "project", PROJECT_NAME);
        vm.serializeString(obj, "network", cfg.name);
        vm.serializeUint(obj, "chainId", cfg.chainId);
        vm.serializeBool(obj, "isTestnet", cfg.isTestnet);
        vm.serializeAddress(obj, "deployer", deployer);
        vm.serializeAddress(obj, "treasury", treasury);
        vm.serializeAddress(obj, "poolManager", cfg.poolManager);
        vm.serializeAddress(obj, "ethUsdFeed", out.feed);
        vm.serializeAddress(obj, "factory", out.factory);
        vm.serializeAddress(obj, "hook", out.hook);
        vm.serializeAddress(obj, "lens", out.lens);
        vm.serializeUint(obj, "startBlock", out.startBlock);
        vm.serializeBytes32(obj, "salt", out.salt);
        vm.serializeUint(obj, "payoutThresholdWei", out.threshold);
        string memory finalJson = vm.serializeBytes(obj, "constructorArgs", out.constructorArgs);

        string memory defaultPath = string.concat(vm.projectRoot(), "/deployments/", cfg.slug, ".json");
        string memory outPath = vm.envOr("DEPLOYMENT_OUT_PATH", defaultPath);
        vm.writeJson(finalJson, outPath);
        console.log("  Saved deployment record:", outPath);
    }
}
