// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 *  @custom:member minSurplusUsdWad Worst corner of (collateral − debt · penalty). Below 0 = liquidatable: the field
 *                 the core checks
 *  @custom:member healthWad min over corners of collateral / (debt · penalty). Below 1e18 = liquidatable
 *  @custom:member collateralUsdWad Collateral value at current (unstressed) prices
 *  @custom:member debtUsdWad Debt value at current (unstressed) prices
 */
struct HealthResult {
    int256 minSurplusUsdWad;
    uint256 healthWad;
    uint256 collateralUsdWad;
    uint256 debtUsdWad;
}
