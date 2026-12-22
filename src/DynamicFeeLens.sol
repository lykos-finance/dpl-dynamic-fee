// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

// =============================================================================
// DynamicFee-LF — Hook for Uniswap v4 with a dynamic fee; formula: https://lykos.finance/docs/part-ii-the-protocol/05-dynamic-fee-hook-hk-01/
// Built by lykos.finance — Licensed under Business Source License 1.1 (BUSL-1.1)
//   Website  : https://lykos.finance/
//   Telegram : https://t.me/LykosFinance
//   X        : https://x.com/LykosFinance
// =============================================================================

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";

interface IDynamicFeeFeed {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

interface IDynamicFeeHook {
    struct PoolState {
        int24 anchorTick;
        uint40 lastAnchorUpdate;
    }

    function ANCHOR_PERIOD() external view returns (uint256);
    function BPS_DENOMINATOR() external view returns (uint256);
    function LP_BPS() external view returns (uint256);
    function TREASURY_BPS() external view returns (uint256);

    function poolManager() external view returns (IPoolManager);
    function treasury() external view returns (address);
    function ethUsdFeed() external view returns (IDynamicFeeFeed);
    function payoutThreshold() external view returns (uint256);
    function accruedTreasury() external view returns (uint256);

    function feeForDeviation(uint256 deviation) external pure returns (uint24);
    function currentFee(PoolId id) external view returns (uint24);
    function getPoolState(PoolId id) external view returns (PoolState memory);
}

/// @title DynamicFeeLens (Dynamic Fee-LF)
/// @author lykos.finance (https://lykos.finance/ | https://t.me/LykosFinance | https://x.com/LykosFinance)
/// @notice Stateless read-only helper for https://lykos.finance/stats, indexers, and LP interfaces:
///         returns a pool's live time-decayed dynamic fee, anchor telemetry, global fee growth,
///         treasury accrual status, and any LP position's unclaimed fees in a single call.
///         Holds no state, no owner, and no funds; one deployment per network serves any
///         Dynamic Fee-LF hook (including Ethereum Mainnet 0xC971D348357BDD36FC444045bA96e9494A3970Cc).
contract DynamicFeeLens {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 internal constant Q128 = 1 << 128;

    error HookMismatch();

    /// @notice Aggregated public telemetry for a Dynamic Fee-LF pool (15 static 32-byte words)
    struct PoolSummary {
        uint160 sqrtPriceX96;
        int24 currentTick;
        int24 storedAnchorTick;
        int24 effectiveAnchorTick;
        uint40 lastAnchorUpdate;
        uint24 storedFeePips;
        uint24 effectiveFeePips;
        uint24 lpFeePips;
        uint24 treasuryFeePips;
        uint128 activeLiquidity;
        uint256 feeGrowthGlobal0X128;
        uint256 feeGrowthGlobal1X128;
        uint256 accruedTreasuryWei;
        uint256 payoutThresholdWei;
        uint256 ethUsdE8;
    }

    /// @notice Full pool + treasury snapshot in a single static-struct view call.
    ///         Shares the `poolSummary(address,(address,address,uint24,int24,address))` selector (0x0c9b9747)
    ///         with `FairFlowLens` for uniform indexing on https://lykos.finance/stats.
    function poolSummary(IDynamicFeeHook hook, PoolKey calldata key)
        external
        view
        returns (PoolSummary memory s)
    {
        if (address(key.hooks) != address(hook)) revert HookMismatch();
        IPoolManager pm = hook.poolManager();
        PoolId id = key.toId();

        (s.sqrtPriceX96, s.currentTick,,) = pm.getSlot0(id);
        IDynamicFeeHook.PoolState memory st = hook.getPoolState(id);
        s.storedAnchorTick = st.anchorTick;
        s.lastAnchorUpdate = st.lastAnchorUpdate;

        if (s.sqrtPriceX96 != 0) {
            s.storedFeePips = hook.feeForDeviation(_deviation(s.currentTick, st.anchorTick));
            s.effectiveAnchorTick = _effectiveAnchor(st.anchorTick, st.lastAnchorUpdate, s.currentTick, hook.ANCHOR_PERIOD());
            s.effectiveFeePips = hook.feeForDeviation(_deviation(s.currentTick, s.effectiveAnchorTick));
            uint256 denom = hook.BPS_DENOMINATOR();
            s.lpFeePips = uint24((uint256(s.effectiveFeePips) * hook.LP_BPS()) / denom);
            s.treasuryFeePips = uint24((uint256(s.effectiveFeePips) * hook.TREASURY_BPS()) / denom);
            s.activeLiquidity = pm.getLiquidity(id);
            (s.feeGrowthGlobal0X128, s.feeGrowthGlobal1X128) = pm.getFeeGrowthGlobals(id);
        }

        s.accruedTreasuryWei = hook.accruedTreasury();
        s.payoutThresholdWei = hook.payoutThreshold();
        s.ethUsdE8 = _readEthUsd(hook.ethUsdFeed());
    }

    /// @notice True swap fee in pips [100..20000] that a trade at `block.timestamp` starts at,
    ///         accounting for the time-weighted anchor catch-up since the previous swap.
    function effectiveFee(IDynamicFeeHook hook, PoolId id)
        external
        view
        returns (uint24 feePips, int24 effectiveAnchorTick)
    {
        (uint160 sqrtPriceX96, int24 currentTick,,) = hook.poolManager().getSlot0(id);
        if (sqrtPriceX96 == 0) return (0, 0);
        IDynamicFeeHook.PoolState memory st = hook.getPoolState(id);
        effectiveAnchorTick = _effectiveAnchor(st.anchorTick, st.lastAnchorUpdate, currentTick, hook.ANCHOR_PERIOD());
        feePips = hook.feeForDeviation(_deviation(currentTick, effectiveAnchorTick));
    }

    /// @notice Hook-level treasury accrual and $100 payout readiness snapshot.
    function treasurySummary(IDynamicFeeHook hook)
        external
        view
        returns (
            address treasury,
            uint256 accruedWei,
            uint256 payoutThresholdWei,
            uint256 ethUsdE8,
            bool payoutReady
        )
    {
        treasury = hook.treasury();
        accruedWei = hook.accruedTreasury();
        payoutThresholdWei = hook.payoutThreshold();
        ethUsdE8 = _readEthUsd(hook.ethUsdFeed());
        payoutReady = accruedWei > payoutThresholdWei;
    }

    /// @notice Unclaimed LP fees (90% swap fee + hook top-up donations) for any position.
    ///         For `PositionManager` NFT positions, `owner` is `PositionManager` and `salt` is `bytes32(tokenId)`.
    function positionFees(
        IDynamicFeeHook hook,
        PoolKey calldata key,
        address owner,
        int24 tickLower,
        int24 tickUpper,
        bytes32 salt
    ) external view returns (uint128 liquidity, uint256 feesOwed0, uint256 feesOwed1) {
        if (address(key.hooks) != address(hook)) revert HookMismatch();
        IPoolManager pm = hook.poolManager();
        PoolId id = key.toId();
        uint256 last0;
        uint256 last1;
        (liquidity, last0, last1) = pm.getPositionInfo(id, owner, tickLower, tickUpper, salt);
        if (liquidity == 0) return (0, 0, 0);

        (uint256 inside0, uint256 inside1) = pm.getFeeGrowthInside(id, tickLower, tickUpper);
        uint256 d0;
        uint256 d1;
        unchecked {
            d0 = inside0 - last0;
            d1 = inside1 - last1;
        }
        feesOwed0 = FullMath.mulDiv(d0, liquidity, Q128);
        feesOwed1 = FullMath.mulDiv(d1, liquidity, Q128);
    }

    function _effectiveAnchor(int24 anchorTick, uint40 lastUpdate, int24 currentTick, uint256 period)
        internal
        view
        returns (int24)
    {
        if (block.timestamp <= lastUpdate) return anchorTick;
        uint256 elapsed = block.timestamp - lastUpdate;
        int256 gap = int256(currentTick) - int256(anchorTick);
        int256 step = elapsed >= period ? gap : (gap * int256(elapsed)) / int256(period);
        if (step == 0 && gap != 0) return anchorTick;
        return anchorTick + int24(step);
    }

    function _deviation(int24 tick, int24 anchor) internal pure returns (uint256) {
        int256 gap = int256(tick) - int256(anchor);
        return uint256(gap < 0 ? -gap : gap);
    }

    function _readEthUsd(IDynamicFeeFeed feed) internal view returns (uint256) {
        try feed.latestRoundData() returns (uint80, int256 answer, uint256, uint256, uint80) {
            if (answer > 0) return uint256(answer);
        } catch {}
        return 0;
    }
}
