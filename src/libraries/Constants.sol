// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

uint256 constant WAD = 1e18;
/// @dev The borrow index's scale: nine more digits than WAD, which keep a market's interest exact to the unit
uint256 constant RAY = 1e27;

/// @dev A debt lane holds its market's index in 8 bits
uint256 constant MAX_MARKETS = 256;

uint256 constant MIN_INCENTIVE = 1.02e18;

bytes32 constant ACTION_SUPPLY = keccak256("TRIPTYCH_SUPPLY");
bytes32 constant ACTION_BORROW = keccak256("TRIPTYCH_BORROW");
bytes32 constant ACTION_OPEN = keccak256("TRIPTYCH_OPEN");
