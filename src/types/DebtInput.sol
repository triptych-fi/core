// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Which of the pair's tokens a debt is in, if either: its value moves with that token's price in a stress
///         corner
enum DebtTie {
    None,
    Token0,
    Token1
}

/// @notice One debt of a health check, at the oracle's price: a debt outside the pair is stressed by its own σ
struct DebtInput {
    uint256 valueUsdWad;
    uint256 sigmaWad;
    DebtTie tie;
}
