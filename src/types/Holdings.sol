// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice What a position holds at each of a check's `PricePoints`, as its adapter's `amountsAt` reports it
struct Holdings {
    uint256[5] amounts0;
    uint256[5] amounts1;
}
