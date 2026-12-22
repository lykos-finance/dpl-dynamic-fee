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
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {FullMath} from "v4-core/libraries/FullMath.sol";
import {Actions} from "v4-periphery/src/libraries/Actions.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {IPositionManager} from "v4-periphery/src/interfaces/IPositionManager.sol";
import {IPoolInitializer_v4} from "v4-periphery/src/interfaces/IPoolInitializer_v4.sol";
import {IMulticall_v4} from "v4-periphery/src/interfaces/IMulticall_v4.sol";
import {VolatilityGuardHookV8} from "../src/dynamic-fee(slv-V8).sol";
import {DeployDynamicFeeLF} from "./DeployDynamicFeeLF.s.sol";
import {SwapDynamicFeeLFBase, IUniversalRouterLF, IV4QuoterLF} from "./SwapDynamicFeeLF.s.sol";

/// @notice Minimal ERC-20 minted during testnet E2E validation so zero external token faucets are needed.
contract DynamicFeeLFTestUSD {
    string public constant name = "Dynamic Fee-LF Test USD";
    string public constant symbol = "DFUSD";
    uint8 public constant decimals = 6;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 amount);
    event Approval(address indexed owner, address indexed spender, uint256 amount);

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        return true;
    }
}

/// @notice Full end-to-end testnet validation script (Base Sepolia & Robinhood Chain Testnet).
contract TestnetE2EDynamicFeeLF is SwapDynamicFeeLFBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    function run() external returns (address hook, address testToken, uint256 tokenId) {
        ChainConfig memory cfg = getChainConfig(block.chainid);
        require(cfg.isTestnet, "TestnetE2EDynamicFeeLF: strictly for testnets");
        (address deployer, uint256 pk) = _resolveBroadcaster(true);

        hook = _ensureTestnetHook(cfg);
        testToken = _deployTestToken(cfg, deployer, pk, hook);

        PoolKey memory key = PoolKey(
            CurrencyLibrary.ADDRESS_ZERO,
            Currency.wrap(testToken),
            LPFeeLibrary.DYNAMIC_FEE_FLAG,
            TICK_SPACING,
            IHooks(hook)
        );

        uint256 lpEth = vm.envOr("TEST_LP_ETH", uint256(0.0002 ether));
        uint256 swapEth = vm.envOr("TEST_SWAP_ETH", lpEth / 5);
        require(deployer.balance >= (lpEth * 105) / 100 + swapEth, "Insufficient testnet ETH for E2E cycle");

        tokenId = _initTestPoolAndMint(cfg, deployer, pk, key, testToken, lpEth);
        console.log("  Minted LP tokenId: ", tokenId);

        _runTestSwaps(cfg, deployer, pk, hook, key, testToken, swapEth);
        _burnPosition(cfg, deployer, pk, key, tokenId);
        console.log("  LP position withdrawn cleanly! E2E PASSED on", cfg.name);
    }

    function _ensureTestnetHook(ChainConfig memory cfg) internal returns (address hook) {
        hook = vm.envOr("HOOK_ADDRESS", vm.envOr("HOOK_ADDRESS_V8", address(0)));
        if (hook == address(0)) {
            string memory path = string.concat(vm.projectRoot(), "/deployments/", cfg.slug, ".json");
            if (vm.exists(path)) {
                hook = vm.parseJsonAddress(vm.readFile(path), ".hook");
            }
        }
        if (hook == address(0) || hook.code.length == 0) {
            (hook,,,,) = new DeployDynamicFeeLF().run();
        }
    }

    function _deployTestToken(ChainConfig memory cfg, address deployer, uint256 pk, address hook)
        internal
        returns (address testToken)
    {
        console.log("==============================================");
        console.log("  Testnet E2E:", PROJECT_NAME);
        console.log("  Network:    ", cfg.name);
        console.log("  Tester:     ", deployer);
        console.log("  Hook:       ", hook);
        console.log("==============================================");

        _startBroadcastWith(deployer, pk);
        DynamicFeeLFTestUSD dfusd = new DynamicFeeLFTestUSD();
        dfusd.mint(deployer, 1_000_000e6);
        vm.stopBroadcast();
        testToken = address(dfusd);
        console.log("  Test Token (DFUSD):", testToken);
    }

    function _runTestSwaps(
        ChainConfig memory cfg,
        address deployer,
        uint256 pk,
        address hook,
        PoolKey memory key,
        address testToken,
        uint256 swapEth
    ) internal {
        uint256 accruedBefore = VolatilityGuardHookV8(hook).accruedTreasury();
        uint256 gotToken = _buyViaRouter(cfg, deployer, pk, key, testToken, swapEth);
        console.log("  Buy swap output (DFUSD units):", gotToken);

        uint256 accruedAfterBuy = VolatilityGuardHookV8(hook).accruedTreasury();
        console.log("  Current fee after Buy (pips): ", VolatilityGuardHookV8(hook).currentFee(key.toId()));
        console.log("  Treasury accrued after Buy:   ", accruedAfterBuy);
        require(accruedAfterBuy > accruedBefore, "Treasury did not accrue ETH on Buy");

        _sellViaRouter(cfg, deployer, pk, key, testToken, gotToken / 2);
        uint256 accruedAfterSell = VolatilityGuardHookV8(hook).accruedTreasury();
        console.log("  Treasury accrued after Sell:  ", accruedAfterSell);
        require(accruedAfterSell > accruedAfterBuy, "Treasury did not accrue ETH on Sell");
    }

    function _initTestPoolAndMint(
        ChainConfig memory cfg,
        address deployer,
        uint256 pk,
        PoolKey memory key,
        address testToken,
        uint256 lpEth
    ) internal returns (uint256 tokenId) {
        (bytes[] memory calls, uint256 ethMax) = _buildTestMintCalls(key, deployer, lpEth);
        tokenId = IPositionManager(cfg.positionManager).nextTokenId();

        _startBroadcastWith(deployer, pk);
        _approvePermit2(testToken, deployer, cfg.positionManager, type(uint160).max, uint48(block.timestamp + 3600));
        IMulticall_v4(cfg.positionManager).multicall{value: ethMax}(calls);
        vm.stopBroadcast();
    }

    struct TestMintPlan {
        uint160 startSqrtPrice;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint256 ethMax;
        uint256 tokenMax;
    }

    function _buildTestMintCalls(PoolKey memory key, address deployer, uint256 lpEth)
        internal
        view
        returns (bytes[] memory calls, uint256 ethMax)
    {
        TestMintPlan memory p = _planTestMint(lpEth);
        ethMax = p.ethMax;

        bytes memory actions =
            abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR), uint8(Actions.SWEEP));
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            key, p.tickLower, p.tickUpper, uint256(p.liquidity), uint128(p.ethMax), uint128(p.tokenMax), deployer, bytes("")
        );
        params[1] = abi.encode(key.currency0, key.currency1);
        params[2] = abi.encode(key.currency0, deployer);

        calls = new bytes[](2);
        calls[0] = abi.encodeCall(IPoolInitializer_v4.initializePool, (key, p.startSqrtPrice));
        calls[1] =
            abi.encodeCall(IPositionManager.modifyLiquidities, (abi.encode(actions, params), block.timestamp + 300));
    }

    function _planTestMint(uint256 lpEth) internal pure returns (TestMintPlan memory p) {
        uint256 priceE18 = 0.0005 ether;
        p.startSqrtPrice = uint160(_sqrt(FullMath.mulDiv(1e6, 1 << 192, priceE18)));
        p.tickLower = TickMath.minUsableTick(TICK_SPACING);
        p.tickUpper = TickMath.maxUsableTick(TICK_SPACING);
        uint256 tokenAmount = FullMath.mulDiv(lpEth, 1e6, priceE18);

        p.liquidity = LiquidityAmounts.getLiquidityForAmounts(
            p.startSqrtPrice,
            TickMath.getSqrtPriceAtTick(p.tickLower),
            TickMath.getSqrtPriceAtTick(p.tickUpper),
            lpEth,
            tokenAmount
        );
        require(p.liquidity > 0, "zero test liquidity");

        p.ethMax = (lpEth * 102) / 100 + 1;
        p.tokenMax = (tokenAmount * 102) / 100 + 1;
    }

    function _buyViaRouter(
        ChainConfig memory cfg,
        address deployer,
        uint256 pk,
        PoolKey memory key,
        address testToken,
        uint256 amountIn
    ) internal returns (uint256 got) {
        (uint256 quoted,) = IV4QuoterLF(cfg.quoter).quoteExactInputSingle(
            IV4QuoterLF.QuoteExactSingleParams(key, true, uint128(amountIn), bytes(""))
        );
        uint128 minOut = uint128((quoted * 95) / 100);
        require(minOut > 0, "Buy quote is zero");

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _encodeV4SwapInput(key, true, uint128(amountIn), minOut, cfg.urHasMinHopPrice);

        uint256 balBefore = DynamicFeeLFTestUSD(testToken).balanceOf(deployer);
        _startBroadcastWith(deployer, pk);
        IUniversalRouterLF(cfg.universalRouter).execute{value: amountIn}(
            abi.encodePacked(V4_SWAP), inputs, block.timestamp + 300
        );
        vm.stopBroadcast();
        got = DynamicFeeLFTestUSD(testToken).balanceOf(deployer) - balBefore;
    }

    function _sellViaRouter(
        ChainConfig memory cfg,
        address deployer,
        uint256 pk,
        PoolKey memory key,
        address testToken,
        uint256 amountIn
    ) internal {
        (uint256 quoted,) = IV4QuoterLF(cfg.quoter).quoteExactInputSingle(
            IV4QuoterLF.QuoteExactSingleParams(key, false, uint128(amountIn), bytes(""))
        );
        uint128 minOut = uint128((quoted * 95) / 100);
        require(minOut > 0, "Sell quote is zero");

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _encodeV4SwapInput(key, false, uint128(amountIn), minOut, cfg.urHasMinHopPrice);

        _startBroadcastWith(deployer, pk);
        _approvePermit2(testToken, deployer, cfg.universalRouter, uint160(amountIn), uint48(block.timestamp + 300));
        IUniversalRouterLF(cfg.universalRouter).execute(abi.encodePacked(V4_SWAP), inputs, block.timestamp + 300);
        vm.stopBroadcast();
    }

    function _burnPosition(ChainConfig memory cfg, address deployer, uint256 pk, PoolKey memory key, uint256 tokenId)
        internal
    {
        bytes memory actions = abi.encodePacked(uint8(Actions.BURN_POSITION), uint8(Actions.TAKE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(tokenId, uint128(0), uint128(0), bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1, deployer);

        _startBroadcastWith(deployer, pk);
        IPositionManager(cfg.positionManager).modifyLiquidities(abi.encode(actions, params), block.timestamp + 300);
        vm.stopBroadcast();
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
