// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 *  @custom:member sigmaWad Stress factor (1.10e18 = ±10% multiplicative: p/σ and p·σ)
 *  @custom:member penaltyWad Liquidation penalty, all of it the liquidator's (1.08e18 = 8%). A position pays the
 *                 highest of its pair's two tokens and its debts outside the pair
 */
struct TokenRisk {
    uint64 sigmaWad;
    uint64 penaltyWad;
    bool collateralEnabled;
    /// @dev May be owed by a position outside its pair (a liquidator can buy it on any DEX). Set-only
    bool liquid;
}
