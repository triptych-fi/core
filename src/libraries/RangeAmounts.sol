// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Shape} from "../interfaces/ITriptychRangeAdapter.sol";
import {Holdings} from "../types/Holdings.sol";
import {PricePoints} from "../types/Price.sol";
import {LiquidityAmounts} from "./uniswap/LiquidityAmounts.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

/// @notice What a range position (liquidity L between two prices) holds at given prices: the `amountsAt` of every
///         range adapter, and the previews of positions not opened yet. Rounded down
library RangeAmounts {
    using SafeCastLib for uint256;

    /// @notice The liquidity `units` of a position's `totalUnits` own: `units · shape.liquidity / totalUnits`
    function liquidityOf(Shape memory shape, uint256 units, uint256 totalUnits) internal pure returns (uint128) {
        return totalUnits == 0 ? 0 : FullMath.mulDiv(units, shape.liquidity, totalUnits).toUint128();
    }

    /// @notice What `liquidity` between `sqrtPaX96` and `sqrtPbX96` holds at each of `points`
    function holdingsAt(uint160 sqrtPaX96, uint160 sqrtPbX96, uint128 liquidity, PricePoints memory points)
        internal
        pure
        returns (Holdings memory holdings)
    {
        if (liquidity == 0) return holdings;
        uint160[5] memory sqrtPrices = sqrtPricesX96(points);
        for (uint256 i; i < 5; ++i) {
            (holdings.amounts0[i], holdings.amounts1[i]) =
                LiquidityAmounts.getAmountsForLiquidity(sqrtPrices[i], sqrtPaX96, sqrtPbX96, liquidity);
        }
    }

    /// @notice The pool price (√(token1 per token0) · 2^96) at each of `points`
    function sqrtPricesX96(PricePoints memory points) internal pure returns (uint160[5] memory sqrtPrices) {
        for (uint256 i; i < 5; ++i) {
            sqrtPrices[i] = sqrtPriceX96FromRatio(points.prices0[i], points.prices1[i]);
        }
    }

    /// @notice sqrt(numerator / denominator) · 2^96, clamped to TickMath's range: token1 per token0 in raw units
    ///         (token0's price over token1's, or a v2 pair's reserve1 / reserve0)
    function sqrtPriceX96FromRatio(uint256 numerator, uint256 denominator) internal pure returns (uint160) {
        // ratio >= 2^128 is above the highest Uniswap price anyway (a stressed price of a wei or two rounds to 0)
        uint256 ratio = denominator == 0 ? type(uint256).max : numerator / denominator;
        if (ratio >= 1 << 128) return TickMath.MAX_SQRT_PRICE;

        // Below 2^64 the root keeps all 96 fractional bits; above, 64 do (2^192 · ratio would overflow)
        uint256 sqrtPrice = ratio < 1 << 64
            ? FixedPointMathLib.sqrt(FullMath.mulDiv(numerator, 1 << 192, denominator))
            : FixedPointMathLib.sqrt(FullMath.mulDiv(numerator, 1 << 128, denominator)) << 32;

        if (sqrtPrice < TickMath.MIN_SQRT_PRICE) return TickMath.MIN_SQRT_PRICE;
        if (sqrtPrice > TickMath.MAX_SQRT_PRICE) return TickMath.MAX_SQRT_PRICE;
        return sqrtPrice.toUint160();
    }
}
