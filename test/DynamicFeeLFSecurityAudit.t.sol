// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {Currency, CurrencyLibrary} from "v4-core/types/Currency.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {VolatilityGuardHookV8, IPriceFeed} from "../src/dynamic-fee(slv-V8).sol";
import {DynamicFeeLens, IDynamicFeeHook} from "../src/DynamicFeeLens.sol";
import {PoolPriceAligner} from "../src/PoolPriceAligner.sol";
import {DynamicFeeLFConfig} from "../script/DynamicFeeLFConfig.sol";

contract AuditFeed is IPriceFeed {
    int256 public answer;

    constructor(int256 _answer) {
        answer = _answer;
    }

    function set(int256 _answer) external {
        answer = _answer;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, block.timestamp, block.timestamp, 1);
    }
}

/// @dev Malicious treasury that attempts reentrancy into the hook when receiving native ETH payouts
contract ReentrantTreasury {
    address public hook;
    PoolKey public targetKey;
    uint256 public receivedCount;

    function configure(address _hook, PoolKey calldata _key) external {
        hook = _hook;
        targetKey = _key;
    }

    receive() external payable {
        receivedCount++;
        // Attempt unauthorized callback reentrancy; must fail with NotPoolManager
        (bool ok,) = hook.call(
            abi.encodeWithSelector(
                VolatilityGuardHookV8.beforeSwap.selector,
                address(this),
                targetKey,
                IPoolManager.SwapParams(true, -1, 0),
                bytes("")
            )
        );
        require(!ok, "hook allowed unauthorized callback");
    }
}

/// @dev Executes two sequential swaps across two distinct Dynamic Fee-LF pools inside one PoolManager unlock
contract MultiHopUnlockRouter is IUnlockCallback {
    IPoolManager public immutable pm;

    constructor(IPoolManager _pm) {
        pm = _pm;
    }

    struct HopData {
        address payer;
        PoolKey poolA;
        int256 amountA;
        PoolKey poolB;
        int256 amountB;
    }

    function swapTwoPools(PoolKey calldata poolA, int256 amountA, PoolKey calldata poolB, int256 amountB)
        external
        payable
    {
        pm.unlock(abi.encode(HopData(msg.sender, poolA, amountA, poolB, amountB)));
        if (address(this).balance > 0) {
            (bool ok,) = msg.sender.call{value: address(this).balance}("");
            require(ok);
        }
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        require(msg.sender == address(pm));
        HopData memory d = abi.decode(raw, (HopData));

        BalanceDelta dA = pm.swap(
            d.poolA, IPoolManager.SwapParams(true, d.amountA, TickMath.MIN_SQRT_PRICE + 1), ""
        );
        BalanceDelta dB = pm.swap(
            d.poolB, IPoolManager.SwapParams(true, d.amountB, TickMath.MIN_SQRT_PRICE + 1), ""
        );

        _settle(d.poolA.currency0, dA.amount0(), d.payer);
        _settle(d.poolA.currency1, dA.amount1(), d.payer);
        _settle(d.poolB.currency0, dB.amount0(), d.payer);
        _settle(d.poolB.currency1, dB.amount1(), d.payer);
        return "";
    }

    function _settle(Currency c, int128 delta, address payer) internal {
        if (delta < 0) {
            uint256 owe = uint256(uint128(-delta));
            if (c.isAddressZero()) {
                pm.settle{value: owe}();
            } else {
                pm.sync(c);
                MockERC20(Currency.unwrap(c)).transferFrom(payer, address(pm), owe);
                pm.settle();
            }
        } else if (delta > 0) {
            pm.take(c, payer, uint256(uint128(delta)));
        }
    }

    receive() external payable {}
}

contract MockArbSys {
    uint256 public l2Block;

    constructor(uint256 _l2Block) {
        l2Block = _l2Block;
    }

    function arbBlockNumber() external view returns (uint256) {
        return l2Block;
    }
}

contract ConfigHarness is DynamicFeeLFConfig {
    function chainBlock(uint256 cid) external view returns (uint256) {
        return _currentChainBlockNumber(cid);
    }
}

/// @notice Architectural, invariant, L2-compatibility, and adversarial security audit test suite for Dynamic Fee-LF.
contract DynamicFeeLFSecurityAuditTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;

    uint160 constant FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG
        | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;

    uint256 constant EIP170_MAX_CODE_SIZE = 24_576;

    AuditFeed feed;
    VolatilityGuardHookV8 hook;
    DynamicFeeLens lens;
    PoolPriceAligner aligner;

    MockERC20 tokenA;
    MockERC20 tokenB;
    PoolKey keyA;
    PoolKey keyB;

    address treasury = 0xE31CaA17A5cc711E2f800c536B52bcd789b46717;
    IPoolManager.ModifyLiquidityParams wide = IPoolManager.ModifyLiquidityParams(-60000, 60000, 1000e18, 0);

    function setUp() public {
        deployFreshManagerAndRouters();
        feed = new AuditFeed(2000e8);

        address hookAddr = address(uint160(0x4800 << 144) | FLAGS);
        deployCodeTo("dynamic-fee(slv-V8).sol:VolatilityGuardHookV8", abi.encode(manager, treasury, feed), hookAddr);
        hook = VolatilityGuardHookV8(hookAddr);
        lens = new DynamicFeeLens();
        aligner = new PoolPriceAligner(manager);

        tokenA = new MockERC20("Token A", "TKNA", 18);
        tokenB = new MockERC20("Token B", "TKNB", 18);
        tokenA.mint(address(this), 1_000_000 ether);
        tokenB.mint(address(this), 1_000_000 ether);
        tokenA.approve(address(modifyLiquidityRouter), type(uint256).max);
        tokenB.approve(address(modifyLiquidityRouter), type(uint256).max);
        tokenA.approve(address(swapRouter), type(uint256).max);
        tokenB.approve(address(swapRouter), type(uint256).max);

        (keyA,) = initPool(
            CurrencyLibrary.ADDRESS_ZERO,
            Currency.wrap(address(tokenA)),
            IHooks(hookAddr),
            LPFeeLibrary.DYNAMIC_FEE_FLAG,
            60,
            SQRT_PRICE_1_1
        );
        (keyB,) = initPool(
            CurrencyLibrary.ADDRESS_ZERO,
            Currency.wrap(address(tokenB)),
            IHooks(hookAddr),
            LPFeeLibrary.DYNAMIC_FEE_FLAG,
            60,
            SQRT_PRICE_1_1
        );

        modifyLiquidityRouter.modifyLiquidity{value: 2000 ether}(keyA, wide, ZERO_BYTES);
        modifyLiquidityRouter.modifyLiquidity{value: 2000 ether}(keyB, wide, ZERO_BYTES);
    }

    function test_bytecodeSizesWellBelowEip170Limit() public view {
        assertLt(address(hook).code.length, EIP170_MAX_CODE_SIZE, "hook under EIP-170");
        assertLt(address(lens).code.length, EIP170_MAX_CODE_SIZE, "lens under EIP-170");
        assertLt(address(aligner).code.length, EIP170_MAX_CODE_SIZE, "aligner under EIP-170");
        assertGt(EIP170_MAX_CODE_SIZE - address(hook).code.length, 10_000, ">10 KB headroom on hook");
    }

    function test_constructorValidationGuards() public {
        address validMask = address(uint160(0x4900 << 144) | FLAGS);
        vm.expectRevert(VolatilityGuardHookV8.BadConfig.selector);
        deployCodeTo("dynamic-fee(slv-V8).sol:VolatilityGuardHookV8", abi.encode(manager, address(0), feed), validMask);

        AuditFeed zeroFeed = new AuditFeed(0);
        vm.expectRevert(VolatilityGuardHookV8.BadConfig.selector);
        deployCodeTo(
            "dynamic-fee(slv-V8).sol:VolatilityGuardHookV8", abi.encode(manager, treasury, zeroFeed), validMask
        );

        address badMask = address(uint160(0x4900 << 144) | (FLAGS ^ Hooks.BEFORE_SWAP_FLAG));
        vm.expectRevert();
        deployCodeTo("dynamic-fee(slv-V8).sol:VolatilityGuardHookV8", abi.encode(manager, treasury, feed), badMask);
    }

    function test_multiHopTransientSlotIsolationInSingleUnlock() public {
        // Push Pool A into maximum 2.00% volatility (20,000 pips), leaving Pool B calm (0.01% = 100 pips)
        swapNativeInput(keyA, true, -60 ether, ZERO_BYTES, 60 ether);
        assertEq(hook.currentFee(keyA.toId()), 20000, "Pool A at max fee");
        assertEq(hook.currentFee(keyB.toId()), 100, "Pool B still calm");

        uint256 accruedBefore = hook.accruedTreasury();
        MultiHopUnlockRouter hopRouter = new MultiHopUnlockRouter(manager);

        // Execute 1 ETH swap in Pool A (20,000 pips -> 2,000 pips treasury = 0.002 ETH)
        // AND 1 ETH swap in Pool B (100 pips -> 10 pips treasury = 0.00001 ETH) in ONE unlock!
        hopRouter.swapTwoPools{value: 2 ether}(keyA, -1 ether, keyB, -1 ether);

        uint256 expectedTreasuryA = (1 ether * 2000) / 1_000_000;
        uint256 expectedTreasuryB = (1 ether * 10) / 1_000_000;
        assertEq(
            hook.accruedTreasury() - accruedBefore,
            expectedTreasuryA + expectedTreasuryB,
            "PRE_FEE_SLOT isolated cleanly across multi-pool unlock"
        );
    }

    function test_l2RapidSubSecondAndOneSecondDustSwapsCannotFreezeAnchor() public {
        // Simulate Arbitrum Orbit / Robinhood Chain rapid sub-second blocks (multiple txs per Unix second + 1s steps)
        // with ZERO idle pause: continuous exponential decay must still bring ~1,165 ticks down to <= 20 ticks.
        swapNativeInput(keyA, true, -60 ether, ZERO_BYTES, 60 ether);
        assertEq(hook.currentFee(keyA.toId()), 20000);

        uint256 startTs = block.timestamp;
        for (uint256 s = 1; s <= 1600; s++) {
            vm.warp(startTs + s);
            // 2 dust swaps inside every single Unix second (simulating sub-second L2 blocks)
            swapNativeInput(keyA, true, -1000, ZERO_BYTES, 1000);
            swapNativeInput(keyA, true, -1000, ZERO_BYTES, 1000);
            if (s == 800) {
                assertLt(hook.currentFee(keyA.toId()), 20000, "anchor actively decaying mid-attack");
            }
        }

        (uint24 effFee,) = lens.effectiveFee(IDynamicFeeHook(address(hook)), keyA.toId());
        assertEq(effFee, 100, "anchor decayed to 0.01% minimum despite non-stop sub-second dust swaps");
        assertEq(hook.currentFee(keyA.toId()), 100);
    }

    function test_reentrantTreasuryCannotReenterHookAndPayoutSucceeds() public {
        ReentrantTreasury rt = new ReentrantTreasury();
        address rtHookAddr = address(uint160(0x4A00 << 144) | FLAGS);
        deployCodeTo("dynamic-fee(slv-V8).sol:VolatilityGuardHookV8", abi.encode(manager, address(rt), feed), rtHookAddr);
        VolatilityGuardHookV8 rtHook = VolatilityGuardHookV8(rtHookAddr);

        MockERC20 tok = new MockERC20("Token C", "TKNC", 18);
        tok.mint(address(this), 1_000_000 ether);
        tok.approve(address(modifyLiquidityRouter), type(uint256).max);
        tok.approve(address(swapRouter), type(uint256).max);

        (PoolKey memory k,) = initPool(
            CurrencyLibrary.ADDRESS_ZERO,
            Currency.wrap(address(tok)),
            IHooks(rtHookAddr),
            LPFeeLibrary.DYNAMIC_FEE_FLAG,
            60,
            SQRT_PRICE_1_1
        );
        modifyLiquidityRouter.modifyLiquidity{value: 2000 ether}(k, wide, ZERO_BYTES);
        rt.configure(rtHookAddr, k);

        // Large token -> ETH swap crosses $100 threshold (~0.05 ETH at $2000/ETH)
        swap(k, false, -60 ether, ZERO_BYTES);
        assertEq(rt.receivedCount(), 1, "treasury received payout and failed unauthorized reentrancy");
        assertGt(address(rt).balance, 0.05 ether);
        assertEq(rtHook.accruedTreasury(), 1, "1 wei kept warm, claims 100% solvent");
    }

    function test_lensHookMismatchReverts() public {
        PoolKey memory wrongKey = PoolKey(
            CurrencyLibrary.ADDRESS_ZERO,
            Currency.wrap(address(tokenA)),
            3000,
            60,
            IHooks(address(0))
        );
        vm.expectRevert(DynamicFeeLens.HookMismatch.selector);
        lens.poolSummary(IDynamicFeeHook(address(hook)), wrongKey);

        vm.expectRevert(DynamicFeeLens.HookMismatch.selector);
        lens.positionFees(IDynamicFeeHook(address(hook)), wrongKey, address(this), -60, 60, bytes32(0));
    }

    function testFuzz_lensEffectiveFeeMatchesActualNextSwapPreFee(uint16 moveEther, uint16 waitSeconds) public {
        uint256 amount = uint256(bound(moveEther, 1, 80)) * 1 ether;
        uint256 delay = bound(waitSeconds, 0, 600);

        swapNativeInput(keyA, true, -int256(amount), ZERO_BYTES, amount);
        vm.warp(block.timestamp + delay);

        (uint24 predictedFee,) = lens.effectiveFee(IDynamicFeeHook(address(hook)), keyA.toId());
        DynamicFeeLens.PoolSummary memory sum = lens.poolSummary(IDynamicFeeHook(address(hook)), keyA);
        assertEq(sum.effectiveFeePips, predictedFee);

        // Execute tiny 1e12 wei exact-in ETH swap so own price move is 0 ticks -> charged fee == preFee!
        uint256 accBefore = hook.accruedTreasury();
        uint256 probeIn = 1e12;
        swapNativeInput(keyA, true, -int256(probeIn), ZERO_BYTES, probeIn);
        uint256 treasuryDelta = hook.accruedTreasury() - accBefore;

        uint256 expectedTreasuryDelta = (probeIn * sum.treasuryFeePips) / 1_000_000;
        assertEq(treasuryDelta, expectedTreasuryDelta, "DynamicFeeLens 1:1 parity with real swap charge");
    }

    function test_arbitrumAndRobinhoodL2BlockNumberResolution() public {
        ConfigHarness harness = new ConfigHarness();
        vm.roll(26_686_935); // Simulated L1 block

        MockArbSys arb = new MockArbSys(144_250_777);
        vm.etch(address(0x64), address(arb).code);
        vm.store(address(0x64), bytes32(uint256(0)), bytes32(uint256(144_250_777)));

        assertEq(harness.chainBlock(4663), 144_250_777, "Robinhood Mainnet reads ArbSys L2 block");
        assertEq(harness.chainBlock(46630), 144_250_777, "Robinhood Testnet reads ArbSys L2 block");
        assertEq(harness.chainBlock(42161), 144_250_777, "Arbitrum One reads ArbSys L2 block");
        assertEq(harness.chainBlock(8453), 26_686_935, "Base reads standard block.number");
        assertEq(harness.chainBlock(1), 26_686_935, "Ethereum reads standard block.number");
    }
}
