// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @dev A token's price is USD (18 decimals) per 1e36 of its smallest unit: `amount * price / PRICE_SCALE` is the
///      amount's USD value, whatever the token's decimals. Exact for any token of up to 36 decimals
uint256 constant PRICE_SCALE = 1e36;

/// @notice The price of a token of `decimals` whose whole token is worth `priceWad` USD (18 decimals)
function priceFromUsd(uint256 priceWad, uint8 decimals) pure returns (uint256) {
    return priceWad * 10 ** (36 - decimals);
}

/// @notice The prices a health check values a position at (`HealthMath.pricePoints`): [0] the oracle's, [1 + c]
///         stress corner c's, token0 up when c & 1 and token1 up when c & 2 (1: both down, 2: token0 up, 3: token1 up,
///         4: both up)
struct PricePoints {
    uint256[5] prices0;
    uint256[5] prices1;
}
