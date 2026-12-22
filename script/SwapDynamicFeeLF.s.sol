// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/types/Currency.sol";
import {LPFeeLibrary} from "v4-core/libraries/LPFeeLibrary.sol";
import {VolatilityGuardHookV8} from "../src/dynamic-fee(slv-V8).sol";
import {DynamicFeeLFConfig, IERC20Common} from "./DynamicFeeLFConfig.sol";

interface IUniversalRouterLF {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

interface IV4QuoterLF {
    struct QuoteExactSingleParams {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 exactAmount;
        bytes hookData;
    }

    function quoteExactInputSingle(QuoteExactSingleParams memory params)
        external
        returns (uint256 amountOut, uint256 gasEstimate);
}

/// @notice Multi-chain Buy/Sell scripts for Dynamic Fee-LF pools via Uniswap Universal Router + V4 Quoter.
abstract contract SwapDynamicFeeLFBase is DynamicFeeLFConfig {
    using PoolIdLibrary for PoolKey;

    uint8 internal constant V4_SWAP              = 0x10;
    uint8 internal constant SWAP_EXACT_IN_SINGLE = 0x06;
    uint8 internal constant SETTLE_ALL           = 0x0c;
    uint8 internal constant TAKE_ALL             = 0x0f;

    struct ExactInputSingleParamsV20 {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 amountIn;
        uint128 amountOutMinimum;
        bytes hookData;
    }

    struct ExactInputSingleParamsV21 {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 amountIn;
        uint128 amountOutMinimum;
        uint256 minHopPriceX36;
        bytes hookData;
    }

    function _swap(bool buy) internal {
        ChainConfig memory cfg = getChainConfig(block.chainid);
        (address trader, uint256 pk) = _resolveBroadcaster(cfg.isTestnet);
        address hook = _resolveHookAddress(cfg.slug);
        address token = vm.envOr("SWAP_TOKEN", cfg.defaultStable);
        uint256 amountIn = vm.envUint("SWAP_AMOUNT");

        _validateSwapSetup(cfg, trader, hook, token, amountIn, buy);

        PoolKey memory key = PoolKey(
            CurrencyLibrary.ADDRESS_ZERO, Currency.wrap(token), LPFeeLibrary.DYNAMIC_FEE_FLAG, TICK_SPACING, IHooks(hook)
        );
        uint128 minOut = _quoteMinOut(cfg, hook, key, buy, uint128(amountIn));

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _encodeV4SwapInput(key, buy, uint128(amountIn), minOut, cfg.urHasMinHopPrice);

        _startBroadcastWith(trader, pk);
        if (!buy) {
            _approvePermit2(token, trader, cfg.universalRouter, uint160(amountIn), uint48(block.timestamp + 300));
        }
        IUniversalRouterLF(cfg.universalRouter).execute{value: buy ? amountIn : 0}(
            abi.encodePacked(V4_SWAP), inputs, block.timestamp + 300
        );
        vm.stopBroadcast();
    }

    function _validateSwapSetup(
        ChainConfig memory cfg,
        address trader,
        address hook,
        address token,
        uint256 amountIn,
        bool buy
    ) internal view {
        require(hook.code.length != 0, "Hook has no code");
        require(address(VolatilityGuardHookV8(hook).poolManager()) == cfg.poolManager, "Hook PoolManager mismatch");
        require(token != address(0) && token.code.length != 0, "Bad SWAP_TOKEN");
        require(amountIn > 0 && amountIn <= type(uint128).max, "Bad SWAP_AMOUNT");
        console.log(buy ? "=== BuyDynamicFeeLF: ETH ->" : "=== SellDynamicFeeLF: -> ETH", IERC20Common(token).symbol());
        console.log("Network:  ", cfg.name);
        console.log("Trader:   ", trader);
        console.log("Amount in:", amountIn);
        if (buy) {
            require(trader.balance >= amountIn, "Not enough ETH");
        } else {
            require(IERC20Common(token).balanceOf(trader) >= amountIn, "Not enough token");
        }
    }

    function _quoteMinOut(ChainConfig memory cfg, address hook, PoolKey memory key, bool zeroForOne, uint128 amountIn)
        internal
        returns (uint128)
    {
        uint256 slippage = vm.envOr("SWAP_SLIPPAGE_BPS", uint256(100));
        require(slippage < 10_000, "Bad SWAP_SLIPPAGE_BPS");
        (uint256 quoted,) = IV4QuoterLF(cfg.quoter).quoteExactInputSingle(
            IV4QuoterLF.QuoteExactSingleParams(key, zeroForOne, amountIn, bytes(""))
        );
        uint256 minOut = quoted * (10_000 - slippage) / 10_000;
        require(minOut > 0, "Quote is zero - no liquidity?");
        console.log("Quoted out:", quoted);
        console.log("Min out:   ", minOut);
        console.log("Fee (pips):", VolatilityGuardHookV8(hook).currentFee(key.toId()));
        return uint128(minOut);
    }

    function _encodeV4SwapInput(
        PoolKey memory key,
        bool zeroForOne,
        uint128 amountIn,
        uint128 minOut,
        bool hasMinHopPrice
    ) internal pure returns (bytes memory) {
        (Currency tokenIn, Currency tokenOut) =
            zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        bytes memory actions = abi.encodePacked(SWAP_EXACT_IN_SINGLE, SETTLE_ALL, TAKE_ALL);
        bytes[] memory params = new bytes[](3);
        params[0] = hasMinHopPrice
            ? abi.encode(ExactInputSingleParamsV21(key, zeroForOne, amountIn, minOut, 0, bytes("")))
            : abi.encode(ExactInputSingleParamsV20(key, zeroForOne, amountIn, minOut, bytes("")));
        params[1] = abi.encode(tokenIn, uint256(amountIn));
        params[2] = abi.encode(tokenOut, uint256(minOut));
        return abi.encode(actions, params);
    }
}

contract BuyDynamicFeeLF is SwapDynamicFeeLFBase {
    function run() external {
        _swap(true);
    }
}

contract SellDynamicFeeLF is SwapDynamicFeeLFBase {
    function run() external {
        _swap(false);
    }
}
