// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/types/Currency.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {Actions} from "v4-periphery/src/libraries/Actions.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {IPositionManager} from "v4-periphery/src/interfaces/IPositionManager.sol";
import {IPoolInitializer_v4} from "v4-periphery/src/interfaces/IPoolInitializer_v4.sol";
import {IMulticall_v4} from "v4-periphery/src/interfaces/IMulticall_v4.sol";
import {VolatilityGuardHookV8} from "../src/dynamic-fee(slv-V8).sol";
import {DynamicFeeLFConfig, IAggregatorV3, IERC20Common} from "./DynamicFeeLFConfig.sol";

/// @notice Multi-chain pool initialization + first LP position scripts for Dynamic Fee-LF.
abstract contract InitPoolDynamicFeeLFBase is DynamicFeeLFConfig {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    struct PositionPlan {
        int24 tickLower;
        int24 tickUpper;
        uint160 startSqrtPrice;
        uint128 liquidity;
        uint256 ethMax;
        uint256 tokenMax;
    }

    function _initAndMint(ChainConfig memory cfg, address hook, address token, PositionPlan memory plan)
        internal
        returns (PoolKey memory key, uint256 tokenId)
    {
        (address deployer, uint256 pk) = _resolveBroadcaster(cfg.isTestnet);
        require(hook.code.length != 0, "Hook has no code");
        require(address(VolatilityGuardHookV8(hook).poolManager()) == cfg.poolManager, "Hook PoolManager mismatch");
        require(token.code.length != 0, "Token has no code");

        key = PoolKey(
            CurrencyLibrary.ADDRESS_ZERO, Currency.wrap(token), LPFeeLibrary.DYNAMIC_FEE_FLAG, TICK_SPACING, IHooks(hook)
        );
        {
            (uint160 existingPrice,,,) = IPoolManager(cfg.poolManager).getSlot0(key.toId());
            require(existingPrice == 0, "Pool already initialized");
        }
        require(deployer.balance >= plan.ethMax, "Not enough native ETH");
        require(IERC20Common(token).balanceOf(deployer) >= plan.tokenMax, "Not enough token balance");

        bytes[] memory calls = _buildInitAndMintCalls(key, plan, deployer);
        tokenId = IPositionManager(cfg.positionManager).nextTokenId();

        _startBroadcastWith(deployer, pk);
        _approvePermit2(token, deployer, cfg.positionManager, type(uint160).max, type(uint48).max);
        IMulticall_v4(cfg.positionManager).multicall{value: plan.ethMax}(calls);
        vm.stopBroadcast();

        console.log("=== Pool Initialized (", PROJECT_NAME, ") ===");
        console.log("Network:   ", cfg.name);
        console.log("Token:     ", IERC20Common(token).symbol(), token);
        console.log("PoolId:    ", vm.toString(PoolId.unwrap(key.toId())));
        console.log("PositionId:", tokenId);
    }

    function _buildInitAndMintCalls(PoolKey memory key, PositionPlan memory plan, address recipient)
        internal
        view
        returns (bytes[] memory calls)
    {
        bytes memory actions =
            abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR), uint8(Actions.SWEEP));
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            key,
            plan.tickLower,
            plan.tickUpper,
            uint256(plan.liquidity),
            uint128(plan.ethMax),
            uint128(plan.tokenMax),
            recipient,
            bytes("")
        );
        params[1] = abi.encode(key.currency0, key.currency1);
        params[2] = abi.encode(key.currency0, recipient);

        calls = new bytes[](2);
        calls[0] = abi.encodeCall(IPoolInitializer_v4.initializePool, (key, plan.startSqrtPrice));
        calls[1] =
            abi.encodeCall(IPositionManager.modifyLiquidities, (abi.encode(actions, params), block.timestamp + 300));
    }

    function _sqrtPriceFromTokenPriceE18(uint256 priceE18, uint8 decimals) internal pure returns (uint160 sqrtPrice) {
        sqrtPrice = uint160(_sqrt(FullMath.mulDiv(10 ** decimals, 1 << 192, priceE18)));
        require(sqrtPrice > TickMath.MIN_SQRT_PRICE && sqrtPrice < TickMath.MAX_SQRT_PRICE, "Price out of range");
    }

    function _floorToSpacing(int24 tick) internal pure returns (int24) {
        int24 q = tick / TICK_SPACING;
        if (tick < 0 && tick % TICK_SPACING != 0) q -= 1;
        return q * TICK_SPACING;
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

/// @notice Creates native ETH / USD-stablecoin pool (USDC on Base/Arbitrum, USDG on Robinhood) priced via hook's ETH/USD feed.
contract InitPoolStableDynamicFeeLF is InitPoolDynamicFeeLFBase {
    function run() external returns (PoolKey memory key, uint256 tokenId) {
        ChainConfig memory cfg = getChainConfig(block.chainid);
        address hook = _resolveHookAddress(cfg.slug);
        address stable = vm.envOr("STABLE_TOKEN", cfg.defaultStable);
        require(stable != address(0), "STABLE_TOKEN not configured for chain");

        PositionPlan memory plan = _planStablePosition(cfg, hook, stable);
        return _initAndMint(cfg, hook, stable, plan);
    }

    function _planStablePosition(ChainConfig memory cfg, address hook, address stable)
        internal
        view
        returns (PositionPlan memory plan)
    {
        uint8 decimals = IERC20Common(stable).decimals();
        uint256 stablePerSide = vm.envOr("LP_USDC_PER_SIDE", uint256(20 * (10 ** decimals)));
        uint256 ethUsd8 = _readEthUsd8(cfg, hook);

        {
            uint256 rangeBelow = vm.envOr("LP_RANGE_BELOW_PCT", uint256(50));
            uint256 rangeAbove = vm.envOr("LP_RANGE_ABOVE_PCT", uint256(100));
            require(stablePerSide > 0 && rangeBelow > 0 && rangeBelow < 100 && rangeAbove > 0, "Bad LP params");
            plan.startSqrtPrice = _sqrtFromUsd8(ethUsd8, decimals);
            plan.tickLower =
                _floorToSpacing(TickMath.getTickAtSqrtPrice(_sqrtFromUsd8(ethUsd8 * (100 - rangeBelow) / 100, decimals)));
            plan.tickUpper =
                _floorToSpacing(TickMath.getTickAtSqrtPrice(_sqrtFromUsd8(ethUsd8 * (100 + rangeAbove) / 100, decimals)))
                    + TICK_SPACING;
        }

        uint256 ethAmount = FullMath.mulDiv(stablePerSide, 1e26, ethUsd8 * (10 ** decimals));
        plan.liquidity = LiquidityAmounts.getLiquidityForAmounts(
            plan.startSqrtPrice,
            TickMath.getSqrtPriceAtTick(plan.tickLower),
            TickMath.getSqrtPriceAtTick(plan.tickUpper),
            ethAmount,
            stablePerSide
        );
        require(plan.liquidity > 0, "Zero liquidity");
        plan.ethMax = (ethAmount * 101) / 100 + 1;
        plan.tokenMax = (stablePerSide * 101) / 100 + 1;
    }

    function _readEthUsd8(ChainConfig memory cfg, address hook) internal view returns (uint256) {
        address feed = address(VolatilityGuardHookV8(hook).ethUsdFeed());
        (, int256 answer,, uint256 updatedAt,) = IAggregatorV3(feed).latestRoundData();
        require(answer > 0, "Feed invalid answer");
        if (!cfg.isTestnet) {
            require(block.timestamp <= updatedAt + cfg.feedMaxStaleness, "Feed stale answer");
        }
        return uint256(answer);
    }

    function _sqrtFromUsd8(uint256 usd8, uint8 decimals) internal pure returns (uint160) {
        return uint160(_sqrt(FullMath.mulDiv(usd8 * (10 ** decimals), 1 << 192, 1e26)));
    }
}

/// @notice Creates native ETH / arbitrary ERC-20 pool at TOKEN_PRICE_ETH (wei per 1 whole token).
contract InitPoolTokenDynamicFeeLF is InitPoolDynamicFeeLFBase {
    function run() external returns (PoolKey memory key, uint256 tokenId) {
        ChainConfig memory cfg = getChainConfig(block.chainid);
        address hook = _resolveHookAddress(cfg.slug);
        address token = vm.envAddress("TOKEN_ADDRESS");
        PositionPlan memory plan = _planTokenPosition(IERC20Common(token).decimals());
        return _initAndMint(cfg, hook, token, plan);
    }

    function _planTokenPosition(uint8 decimals) internal view returns (PositionPlan memory plan) {
        uint256 priceE18 = vm.envUint("TOKEN_PRICE_ETH");
        uint256 ethAmount = vm.envUint("TOKEN_LP_ETH");
        require(priceE18 > 0 && ethAmount > 0, "Bad TOKEN_PRICE_ETH or TOKEN_LP_ETH");

        plan.startSqrtPrice = _sqrtPriceFromTokenPriceE18(priceE18, decimals);
        if (vm.envOr("TOKEN_FULL_RANGE", true)) {
            plan.tickLower = TickMath.minUsableTick(TICK_SPACING);
            plan.tickUpper = TickMath.maxUsableTick(TICK_SPACING);
        } else {
            uint256 below = vm.envOr("TOKEN_RANGE_BELOW_PCT", uint256(50));
            uint256 above = vm.envOr("TOKEN_RANGE_ABOVE_PCT", uint256(50));
            require(below > 0 && below < 100 && above > 0, "Bad range");
            plan.tickLower =
                _floorToSpacing(TickMath.getTickAtSqrtPrice(_sqrtPriceFromTokenPriceE18(priceE18 * (100 + above) / 100, decimals)));
            plan.tickUpper =
                _floorToSpacing(TickMath.getTickAtSqrtPrice(_sqrtPriceFromTokenPriceE18(priceE18 * (100 - below) / 100, decimals)))
                    + TICK_SPACING;
        }

        uint256 tokenAmount = FullMath.mulDiv(ethAmount, 10 ** decimals, priceE18);
        plan.liquidity = LiquidityAmounts.getLiquidityForAmounts(
            plan.startSqrtPrice,
            TickMath.getSqrtPriceAtTick(plan.tickLower),
            TickMath.getSqrtPriceAtTick(plan.tickUpper),
            ethAmount,
            tokenAmount
        );
        require(plan.liquidity > 0, "Zero liquidity");
        plan.ethMax = (ethAmount * 101) / 100 + 1;
        plan.tokenMax = (tokenAmount * 101) / 100 + 1;
    }
}
