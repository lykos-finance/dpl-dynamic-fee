// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/types/Currency.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {PoolPriceAligner} from "../src/PoolPriceAligner.sol";
import {VolatilityGuardHookV8} from "../src/dynamic-fee(slv-V8).sol";
import {DynamicFeeLFConfig, IAggregatorV3, IERC20Common} from "./DynamicFeeLFConfig.sol";

/// @notice Multi-chain price alignment script for empty Dynamic Fee-LF pools.
contract AlignPriceDynamicFeeLF is DynamicFeeLFConfig {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 internal constant MAX_IN = 1e12;

    function run() external returns (address aligner) {
        ChainConfig memory cfg = getChainConfig(block.chainid);
        (address deployer, uint256 pk) = _resolveBroadcaster(cfg.isTestnet);
        address hook = _resolveHookAddress(cfg.slug);
        address token = vm.envOr("ALIGN_TOKEN", cfg.defaultStable);
        require(token != address(0), "ALIGN_TOKEN not set");

        PoolKey memory key = PoolKey(
            CurrencyLibrary.ADDRESS_ZERO, Currency.wrap(token), LPFeeLibrary.DYNAMIC_FEE_FLAG, TICK_SPACING, IHooks(hook)
        );
        IPoolManager pm = IPoolManager(cfg.poolManager);
        (uint160 current,,,) = pm.getSlot0(key.toId());
        require(current != 0, "Pool not initialized");
        require(pm.getLiquidity(key.toId()) == 0, "Pool has active liquidity - refusing to move");

        uint160 target = _targetSqrtPrice(cfg, hook, token);
        console.log("=== AlignPriceDynamicFeeLF ===");
        console.log("Network:     ", cfg.name);
        console.log("Current raw: ", _rawPrice(current));
        console.log("Target raw:  ", _rawPrice(target));

        _startBroadcastWith(deployer, pk);
        aligner = vm.envOr("ALIGNER", address(0));
        if (aligner == address(0)) aligner = address(new PoolPriceAligner(pm));
        PoolPriceAligner(payable(aligner)).align{value: MAX_IN}(key, target, MAX_IN);
        vm.stopBroadcast();

        (uint160 afterPrice,,,) = pm.getSlot0(key.toId());
        require(afterPrice == target, "Target price not reached");
        console.log("Aligned raw: ", _rawPrice(afterPrice));
        console.log("ALIGNER:     ", aligner);
    }

    function _targetSqrtPrice(ChainConfig memory cfg, address hook, address token) internal view returns (uint160) {
        uint8 decimals = IERC20Common(token).decimals();
        if (token == cfg.defaultStable && vm.envOr("ALIGN_PRICE_ETH", uint256(0)) == 0) {
            address feed = address(VolatilityGuardHookV8(hook).ethUsdFeed());
            (, int256 answer,, uint256 updatedAt,) = IAggregatorV3(feed).latestRoundData();
            require(answer > 0, "Feed invalid answer");
            if (!cfg.isTestnet) {
                require(block.timestamp <= updatedAt + cfg.feedMaxStaleness, "Feed stale answer");
            }
            return uint160(_sqrt(FullMath.mulDiv(uint256(answer) * (10 ** decimals), 1 << 192, 1e26)));
        }
        uint256 priceE18 = vm.envUint("ALIGN_PRICE_ETH");
        return uint160(_sqrt(FullMath.mulDiv(10 ** decimals, 1 << 192, priceE18)));
    }

    function _rawPrice(uint160 sqrtP) internal pure returns (uint256) {
        return FullMath.mulDiv(uint256(sqrtP) * uint256(sqrtP), 1e18, 1 << 192);
    }

    function _sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        uint256 z = (x + 1) / 2;
        y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }
}
