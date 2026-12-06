// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ITriptychAdapter} from "./ITriptychAdapter.sol";

/// @notice A range position: liquidity L between two prices. Full-range (v2) positions use the min/max sqrt prices
struct Shape {
    address token0;
    address token1;
    uint160 sqrtPaX96;
    uint160 sqrtPbX96;
    uint128 liquidity;
}

/**
 *  @title  ITriptychRangeAdapter
 *  @author Triptych
 *  @notice An adapter whose positions are liquidity L between two prices on x·y = k (Uniswap v2, v3, v4, Aero
 *          Slipstream, Ekubo): its `amountsAt` is that range's amounts (`RangeAmounts`). For views, never read by
 *          the core. An account's units of a position hold units · shape.liquidity / totalUnits of it: for
 *          concentrated liquidity units are the liquidity; for Uniswap v2 units are the LP tokens and
 *          shape.liquidity grows with fees while units stay fixed
 */
interface ITriptychRangeAdapter is ITriptychAdapter {
    /// @notice Tokens, range and total liquidity L of a position (L as in the concentrated-liquidity formula)
    function shape(uint256 lpId) external view returns (Shape memory);
}
