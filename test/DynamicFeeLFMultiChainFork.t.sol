// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import "forge-std/Test.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/types/Currency.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {Actions} from "v4-periphery/src/libraries/Actions.sol";
import {IPositionManager} from "v4-periphery/src/interfaces/IPositionManager.sol";
import {VolatilityGuardHookV8} from "../src/dynamic-fee(slv-V8).sol";
import {DynamicFeeLens, IDynamicFeeHook} from "../src/DynamicFeeLens.sol";
import {DynamicFeeLFConfig, IAggregatorV3, IERC20Common} from "../script/DynamicFeeLFConfig.sol";
import {DeployDynamicFeeLF} from "../script/DeployDynamicFeeLF.s.sol";
import {InitPoolStableDynamicFeeLF} from "../script/InitPoolDynamicFeeLF.s.sol";
import {BuyDynamicFeeLF, SellDynamicFeeLF} from "../script/SwapDynamicFeeLF.s.sol";
import {TestnetE2EDynamicFeeLF} from "../script/TestnetE2EDynamicFeeLF.s.sol";

interface INFT721 {
    function ownerOf(uint256) external view returns (address);
}

/// @notice Full live-fork validation of Dynamic Fee-LF + DynamicFeeLens across:
///         - Ethereum Mainnet (1) — against live hook 0xC971D348357BDD36FC444045bA96e9494A3970Cc
///         - Robinhood Chain Mainnet (4663)
///         - Base Mainnet (8453)
///         - Arbitrum One Mainnet (42161)
///         - Robinhood Chain Testnet (46630)
///         - Base Sepolia Testnet (84532)
contract DynamicFeeLFMultiChainForkTest is Test, DynamicFeeLFConfig {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 constant TEST_PK = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
    address tester = vm.addr(TEST_PK);

    address constant ETH_LIVE_HOOK = 0xC971D348357BDD36FC444045bA96e9494A3970Cc;
    bytes32 constant ETH_LIVE_POOL_ID = 0x95c7db212f8f1ff83671a1c8bd4a931abf419184cd9591c196c4e9d217b8259b;

    function test_ethereumMainnet_liveHookWithLens() public {
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", vm.rpcUrl("ethereum")));
        assertEq(block.chainid, 1);

        ChainConfig memory cfg = getChainConfig(1);
        DynamicFeeLens lens = new DynamicFeeLens();

        PoolKey memory liveKey = PoolKey(
            CurrencyLibrary.ADDRESS_ZERO,
            Currency.wrap(cfg.defaultStable),
            LPFeeLibrary.DYNAMIC_FEE_FLAG,
            60,
            IHooks(ETH_LIVE_HOOK)
        );
        assertEq(PoolId.unwrap(liveKey.toId()), ETH_LIVE_POOL_ID, "live Ethereum ETH/USDC poolId match");

        DynamicFeeLens.PoolSummary memory s = lens.poolSummary(IDynamicFeeHook(ETH_LIVE_HOOK), liveKey);
        assertGt(s.sqrtPriceX96, 0, "live Ethereum pool initialized");
        assertGe(s.effectiveFeePips, 100);
        assertLe(s.effectiveFeePips, 20000);
        assertGt(s.payoutThresholdWei, 0);
        assertGt(s.ethUsdE8, 0);
    }

    function test_robinhoodMainnet_fullLifecycle() public {
        _runMainnetForkTest(vm.envOr("ROBINHOOD_RPC_URL", vm.rpcUrl("robinhood")), 4663);
    }

    function test_baseMainnet_fullLifecycle() public {
        _runMainnetForkTest(vm.envOr("BASE_RPC_URL", vm.rpcUrl("base")), 8453);
    }

    function test_arbitrumMainnet_fullLifecycle() public {
        _runMainnetForkTest(vm.envOr("ARBITRUM_RPC_URL", vm.rpcUrl("arbitrum")), 42161);
    }

    function test_baseSepolia_e2eScript() public {
        _runTestnetE2EForkTest(vm.envOr("BASE_SEPOLIA_RPC_URL", vm.rpcUrl("base_sepolia")), 84532);
    }

    function test_robinhoodTestnet_e2eScript() public {
        _runTestnetE2EForkTest(vm.envOr("ROBINHOOD_TESTNET_RPC_URL", vm.rpcUrl("robinhood_testnet")), 46630);
    }

    function _runTestnetE2EForkTest(string memory rpcUrl, uint256 expectedChainId) internal {
        vm.createSelectFork(rpcUrl);
        assertEq(block.chainid, expectedChainId, "wrong fork chainId");

        vm.setEnv("PRIVATE_KEY", vm.toString(bytes32(TEST_PK)));
        vm.setEnv("HOOK_ADDRESS", "0x0000000000000000000000000000000000000000");
        vm.setEnv("HOOK_ADDRESS_V8", "0x0000000000000000000000000000000000000000");
        vm.deal(tester, 1 ether);

        (address hook, address testToken, uint256 tokenId) = new TestnetE2EDynamicFeeLF().run();
        assertTrue(hook != address(0) && hook.code.length > 0, "hook deployed");
        assertTrue(testToken != address(0), "test token deployed");
        assertGt(tokenId, 0, "LP position minted & burned");
        assertEq(VolatilityGuardHookV8(hook).treasury(), DEFAULT_TREASURY, "production treasury set");
        assertGt(VolatilityGuardHookV8(hook).accruedTreasury(), 0, "treasury accrued ETH");
    }

    function _runMainnetForkTest(string memory rpcUrl, uint256 expectedChainId) internal {
        vm.createSelectFork(rpcUrl);
        assertEq(block.chainid, expectedChainId, "wrong fork chainId");

        ChainConfig memory cfg = getChainConfig(expectedChainId);
        vm.setEnv("PRIVATE_KEY", vm.toString(bytes32(TEST_PK)));
        vm.setEnv("ALLOW_TEST_DEPLOYER", "true");
        vm.setEnv("TREASURY", vm.toString(DEFAULT_TREASURY));
        vm.deal(tester, 500 ether);

        // 1. Deploy Dynamic Fee-LF hook + DynamicFeeLens
        (address hook, address lens,,,) = new DeployDynamicFeeLF().run();
        assertTrue(lens != address(0) && lens.code.length > 0, "lens deployed");
        assertEq(VolatilityGuardHookV8(hook).treasury(), DEFAULT_TREASURY);
        assertEq(address(VolatilityGuardHookV8(hook).poolManager()), cfg.poolManager);
        assertEq(address(VolatilityGuardHookV8(hook).ethUsdFeed()), cfg.ethUsdFeed);
        assertEq(uint160(hook) & uint160(0x3FFF), HOOK_FLAGS);

        // 2. Initialize native ETH / defaultStable pool & mint $100k/side LP position via PositionManager
        vm.setEnv("HOOK_ADDRESS", vm.toString(hook));
        vm.setEnv("LP_USDC_PER_SIDE", "100000000000");
        vm.setEnv("LP_RANGE_BELOW_PCT", "50");
        vm.setEnv("LP_RANGE_ABOVE_PCT", "50");
        deal(cfg.defaultStable, tester, 250_000e6);

        (PoolKey memory key, uint256 tokenId) = new InitPoolStableDynamicFeeLF().run();
        assertEq(INFT721(cfg.positionManager).ownerOf(tokenId), tester);

        // Verify pool price matches live Chainlink ETH/USD within 0.1%
        (uint160 sqrtPrice,,,) = IPoolManager(cfg.poolManager).getSlot0(key.toId());
        (, int256 answer,,,) = IAggregatorV3(cfg.ethUsdFeed).latestRoundData();
        uint256 poolUsd8 = FullMath.mulDiv(uint256(sqrtPrice) * sqrtPrice, 1e20, 1 << 192);
        assertApproxEqRel(poolUsd8, uint256(answer), 1e15);

        // 3. Test real Quoter + UniversalRouter Buy and Sell scripts + verify DynamicFeeLens telemetry
        vm.setEnv("SWAP_TOKEN", vm.toString(cfg.defaultStable));
        vm.setEnv("SWAP_AMOUNT", "100000000000000000"); // 0.1 ETH
        new BuyDynamicFeeLF().run();

        vm.setEnv("SWAP_AMOUNT", "100000000"); // $100 stablecoin
        new SellDynamicFeeLF().run();

        _verifyLensTelemetry(lens, hook, key);

        // 4. Test large volatile swap crossing $100 payout threshold -> real DEFAULT_TREASURY receives ETH!
        _verifyPayoutToTreasury(cfg, key, hook, uint256(answer));

        // 5. Withdraw LP position via PositionManager
        _verifyWithdrawLP(cfg, key, tokenId);
    }

    function _verifyLensTelemetry(address lens, address hook, PoolKey memory key) internal view {
        DynamicFeeLens.PoolSummary memory s = DynamicFeeLens(lens).poolSummary(IDynamicFeeHook(hook), key);
        assertGt(s.sqrtPriceX96, 0);
        assertGe(s.effectiveFeePips, 100);
        assertLe(s.effectiveFeePips, 20000);
        assertGt(s.activeLiquidity, 0);
        assertGt(s.accruedTreasuryWei, 0);
        assertGt(s.payoutThresholdWei, 0);
        assertGt(s.ethUsdE8, 0);
    }

    function _verifyPayoutToTreasury(ChainConfig memory cfg, PoolKey memory key, address hook, uint256 ethUsd8)
        internal
    {
        uint256 treasuryBalBefore = DEFAULT_TREASURY.balance;
        PoolSwapTest swapRouter = new PoolSwapTest(IPoolManager(cfg.poolManager));
        address whale = makeAddr("whale");
        deal(cfg.defaultStable, whale, 100_000e6);
        vm.startPrank(whale, whale);
        (bool ok,) = cfg.defaultStable.call(abi.encodeWithSelector(0x095ea7b3, address(swapRouter), type(uint256).max));
        require(ok, "approve failed");
        swapRouter.swap(
            key,
            IPoolManager.SwapParams(false, -60_000e6, TickMath.MAX_SQRT_PRICE - 1),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        vm.stopPrank();

        uint256 paidWei = DEFAULT_TREASURY.balance - treasuryBalBefore;
        uint256 paidUsd8 = (paidWei * ethUsd8) / 1e18;
        console.log(cfg.name, "paid to treasury (USD):", paidUsd8 / 1e8);
        assertGe(paidUsd8, 100e8, "treasury received >= $100 in native ETH");
        assertEq(VolatilityGuardHookV8(hook).accruedTreasury(), 1, "1 wei warm slot left");
    }

    function _verifyWithdrawLP(ChainConfig memory cfg, PoolKey memory key, uint256 tokenId) internal {
        address recipient = address(uint160(uint256(keccak256("LP recipient"))));
        bytes memory actions = abi.encodePacked(uint8(Actions.BURN_POSITION), uint8(Actions.TAKE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(tokenId, uint128(0), uint128(0), bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1, recipient);

        vm.prank(tester);
        IPositionManager(cfg.positionManager).modifyLiquidities(abi.encode(actions, params), block.timestamp + 60);
        assertGt(recipient.balance, 0, "LP ETH returned");
        assertGt(IERC20Common(cfg.defaultStable).balanceOf(recipient), 0, "LP stablecoin returned");
    }
}
