// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Currency} from "./Currency.sol";

/// @notice A position's pair at oracle prices, with the σ its health check stresses each token by
struct CollateralInput {
    Currency token0;
    Currency token1;
    uint256 price0;
    uint256 price1;
    uint256 sigma0Wad;
    uint256 sigma1Wad;
}
