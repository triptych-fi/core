// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {LiquidityAmounts} from "../../src/libraries/uniswap/LiquidityAmounts.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Test} from "forge-std/Test.sol";

contract LiquidityAmountsTest is Test {
    function test_onlyTheLimitingSideMustFitUint128() public pure {
        uint160 edge = TickMath.getSqrtPriceAtTick(0);
        // One price unit from the tick, the non-limiting side implies at least 2^128 liquidity.
        assertGt(_checkMint(edge + 1, 0, 60, 1e18, 1 << 32), 0);
        assertGt(_checkMint(edge - 1, -60, 0, 1 << 33, 1e18), 0);
    }

    function testFuzz_fullBudgetsCoverRoundedUpMint(int24 tick, uint80 amount0, uint80 amount1) public pure {
        tick = int24(bound(int256(tick), -240_000, 240_000));
        _checkMint(TickMath.getSqrtPriceAtTick(tick), -180_000, 180_000, amount0, amount1);
    }

    function _checkMint(uint160 price, int24 lower, int24 upper, uint256 budget0, uint256 budget1)
        private
        pure
        returns (uint128 liquidity)
    {
        liquidity = LiquidityAmounts.liquidityAtTicks(price, lower, upper, budget0, budget1);
        (uint256 used0, uint256 used1) = LiquidityAmounts.mintAmountsAtTicks(price, lower, upper, liquidity);
        assertLe(used0, budget0);
        assertLe(used1, budget1);
    }
}
