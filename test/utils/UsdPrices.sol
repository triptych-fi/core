// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {ITriptychOracle} from "../../src/interfaces/ITriptychOracle.sol";
import {RangeAmounts} from "../../src/libraries/RangeAmounts.sol";
import {Currency} from "../../src/types/Currency.sol";
import {priceFromUsd} from "../../src/types/Price.sol";

/// @notice For tests and vectors that start from USD per whole token and the token's decimals
library UsdPrices {
    /// @notice The pool price (sqrt(token1 per token0) * 2^96) at which the two tokens trade at their USD prices
    function sqrtPriceX96(uint256 price0Wad, uint256 price1Wad, uint8 decimals0, uint8 decimals1)
        internal
        pure
        returns (uint160)
    {
        return
            RangeAmounts.sqrtPriceX96FromRatio(priceFromUsd(price0Wad, decimals0), priceFromUsd(price1Wad, decimals1));
    }

    /// @notice A token's USD price per whole token (18 decimals) and its decimals, from the oracle
    function priceWithDecimals(ITriptychOracle oracle, address token)
        internal
        view
        returns (uint256 priceWad, uint8 decimals)
    {
        priceWad = oracle.priceUsd(Currency.wrap(token));
        (,, decimals) = oracle.feedOf(Currency.wrap(token));
    }
}
