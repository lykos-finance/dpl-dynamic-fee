// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/types/Currency.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {VolatilityGuardHookV8, IPriceFeed} from "../src/dynamic-fee(slv-V8).sol";
import {DynamicFeeLens, IDynamicFeeHook} from "../src/DynamicFeeLens.sol";

contract LensMockFeed is IPriceFeed {
    int256 public answer;
    bool public broken;

    constructor(int256 _answer) {
        answer = _answer;
    }

    function setBroken(bool _broken) external {
        broken = _broken;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!broken, "feed down");
        return (1, answer, block.timestamp, block.timestamp, 1);
    }
}

contract DynamicFeeLensTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    uint160 constant FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG
        | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;

    address treasury = 0xE31CaA17A5cc711E2f800c536B52bcd789b46717;
    LensMockFeed feed;
    VolatilityGuardHookV8 hook;
    DynamicFeeLens lens;
    PoolKey hookKey;

    IPoolManager.ModifyLiquidityParams wide = IPoolManager.ModifyLiquidityParams(-60000, 60000, 1000e18, 0);

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        feed = new LensMockFeed(2500e8);
        address hookAddr = address(uint160(0x4400 << 144) | FLAGS);
        deployCodeTo("dynamic-fee(slv-V8).sol:VolatilityGuardHookV8", abi.encode(manager, treasury, feed), hookAddr);
        hook = VolatilityGuardHookV8(hookAddr);
        lens = new DynamicFeeLens();

        (hookKey,) = initPool(
            CurrencyLibrary.ADDRESS_ZERO,
            currency1,
            IHooks(hookAddr),
            LPFeeLibrary.DYNAMIC_FEE_FLAG,
            60,
            SQRT_PRICE_1_1
        );
        modifyLiquidityRouter.modifyLiquidity{value: 2000 ether}(hookKey, wide, ZERO_BYTES);
    }

    function test_selectorMatchesStatsIndexer() public pure {
        // Must match SELECTOR.poolSummary (0x0c9b9747) in lykos.finance/stats
        assertEq(DynamicFeeLens.poolSummary.selector, bytes4(0x0c9b9747));
    }

    function test_calmAndTimeDecayedEffectiveFee() public {
        IDynamicFeeHook h = IDynamicFeeHook(address(hook));
        DynamicFeeLens.PoolSummary memory s0 = lens.poolSummary(h, hookKey);
        assertEq(s0.effectiveFeePips, 100);
        assertEq(s0.lpFeePips, 90);
        assertEq(s0.treasuryFeePips, 10);
        assertEq(s0.ethUsdE8, 2500e8);
        assertGt(s0.activeLiquidity, 0);

        // Large swap pushes tick > 200 ticks away from anchor -> 20,000 pips (2.00%)
        swapNativeInput(hookKey, true, -50e18, ZERO_BYTES, 50e18);
        DynamicFeeLens.PoolSummary memory s1 = lens.poolSummary(h, hookKey);
        assertEq(s1.storedFeePips, 20000);
        assertEq(s1.effectiveFeePips, 20000);
        assertEq(s1.lpFeePips, 18000);
        assertEq(s1.treasuryFeePips, 2000);
        assertGt(s1.accruedTreasuryWei, 0);

        // After 5 minutes (300s) with zero swaps, hook.currentFee() is still stale (20000),
        // while lens.poolSummary().effectiveFeePips accurately reflects the decayed 100 pips!
        vm.warp(block.timestamp + 300);
        DynamicFeeLens.PoolSummary memory s2 = lens.poolSummary(h, hookKey);
        assertEq(s2.storedFeePips, 20000, "raw stored anchor before swap");
        assertEq(s2.effectiveFeePips, 100, "true live fee after 300s decay");
        (uint24 effFee, int24 effAnchor) = lens.effectiveFee(h, hookKey.toId());
        assertEq(effFee, 100);
        assertEq(effAnchor, s2.currentTick);
    }

    function test_positionFeesAndBrokenFeedResilience() public {
        IDynamicFeeHook h = IDynamicFeeHook(address(hook));
        swapNativeInput(hookKey, true, -50e18, ZERO_BYTES, 50e18);
        swap(hookKey, false, -10e18, ZERO_BYTES);

        (uint128 liq, uint256 owed0, uint256 owed1) =
            lens.positionFees(h, hookKey, address(modifyLiquidityRouter), wide.tickLower, wide.tickUpper, wide.salt);
        assertEq(liq, uint128(uint256(wide.liquidityDelta)));
        assertGt(owed0, 0, "ETH LP fee accrued");
        assertGt(owed1, 0, "Token LP fee + donate top-up accrued");

        feed.setBroken(true);
        (address tr, uint256 acc, uint256 thr, uint256 price, bool ready) = lens.treasurySummary(h);
        assertEq(tr, treasury);
        assertGt(acc, 0);
        assertGt(thr, 0);
        assertEq(price, 0, "broken feed returns 0 without reverting");
        assertFalse(ready);
    }
}
