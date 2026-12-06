// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {FeeLogic} from "../../src/libraries/FeeLogic.sol";
import {HealthMath} from "../../src/libraries/HealthMath.sol";
import {CollateralInput} from "../../src/types/CollateralInput.sol";
import {Currency} from "../../src/types/Currency.sol";
import {DebtInput, DebtTie} from "../../src/types/DebtInput.sol";
import {HealthResult} from "../../src/types/HealthResult.sol";
import {Holdings} from "../../src/types/Holdings.sol";
import {PRICE_SCALE, PricePoints} from "../../src/types/Price.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Test} from "forge-std/Test.sol";

/// @notice Fuzz tests mirroring Lean 4 universal proofs for FeeLogic.mergeMark wraparound conservation
///         and HealthMath 4-corner order independence & monotonicity
contract FeeLogicAndHealthFuzzTest is Test {
    uint256 internal constant WAD = 1e18;

    /// @dev `movedOwed` is what the fee and reward ledgers each computed inline at a seize, before they shared it
    function testFuzz_feeLogic_movedOwed_isTheLedgersOldSplit(uint256 owed, uint256 balance, uint256 units)
        public
        pure
    {
        uint256 old;
        if (balance > 0 && owed > 0) {
            uint256 share = units < balance ? units : balance;
            old = share == balance ? owed : FullMath.mulDiv(owed, share, balance);
        }
        uint256 moved = FeeLogic.movedOwed(owed, balance, units);
        assertEq(moved, old);
        assertLe(moved, owed);
        if (balance > 0 && units >= balance) assertEq(moved, owed);
    }

    /// @notice FeeLogic.mergeMark conserves fee entitlement across FULL uint256 wraparound
    /// @dev mirrors: TriptychVerity.Proof.PositionManager.fee_mergeMark_conservation
    function testFuzz_feeLogic_mergeMark_wraparoundConservation(
        uint256 growthX128,
        uint128 heldGap,
        uint128 movedGap,
        uint64 held,
        uint64 units
    ) public pure {
        units = uint64(bound(units, 1, type(uint64).max));
        uint256 heldMark;
        uint256 movedMark;
        unchecked {
            heldMark = growthX128 - uint256(heldGap);
            movedMark = growthX128 - uint256(movedGap);
        }

        uint256 merged = FeeLogic.mergeMark(heldMark, movedMark, held, units, growthX128);
        uint256 mergedGap;
        unchecked {
            mergedGap = growthX128 - merged;
        }

        uint256 minGap = heldGap < movedGap ? uint256(heldGap) : uint256(movedGap);
        uint256 maxGap = heldGap > movedGap ? uint256(heldGap) : uint256(movedGap);

        assertGe(mergedGap, minGap, "no wraparound underflow");
        assertLe(mergedGap, maxGap, "no wraparound overflow");

        uint256 total = uint256(held) + uint256(units);
        uint256 lhs = total * mergedGap;
        uint256 rhs = uint256(held) * uint256(heldGap) + uint256(units) * uint256(movedGap);
        assertLe(lhs, rhs, "merging never over-credits fee entitlement");
        assertLt(rhs - lhs, total, "rounding loss strictly < 1 Q128 unit per unit");
    }

    /// @notice HealthMath.evaluate two-lane order independence and surplus/healthWad alignment
    /// @dev mirrors: TriptychVerity.Proof.PositionManager.health_four_corner_soundness,
    ///      TriptychVerity.Proof.PositionManager.health_order_independence
    function testFuzz_healthMath_fourCornerAndOrderIndependence(uint64 amt0, uint64 amt1, uint64 d0Usd, uint64 d1Usd)
        public
        pure
    {
        CollateralInput memory col = CollateralInput({
            token0: Currency.wrap(address(1)),
            token1: Currency.wrap(address(2)),
            price0: PRICE_SCALE,
            price1: PRICE_SCALE,
            sigma0Wad: 1.2e18,
            sigma1Wad: 1.1e18
        });
        PricePoints memory pts = HealthMath.pricePoints(col);
        Holdings memory h = Holdings({
            amounts0: [uint256(amt0), amt0, amt0, amt0, amt0], amounts1: [uint256(amt1), amt1, amt1, amt1, amt1]
        });

        DebtInput[] memory debtsAB = new DebtInput[](2);
        debtsAB[0] = DebtInput({valueUsdWad: d0Usd, tie: DebtTie.Token0, sigmaWad: 1.2e18});
        debtsAB[1] = DebtInput({valueUsdWad: d1Usd, tie: DebtTie.None, sigmaWad: 1.15e18});

        DebtInput[] memory debtsBA = new DebtInput[](2);
        debtsBA[0] = debtsAB[1];
        debtsBA[1] = debtsAB[0];

        HealthResult memory rAB = HealthMath.evaluate(col, pts, h, debtsAB, 1.05e18);
        HealthResult memory rBA = HealthMath.evaluate(col, pts, h, debtsBA, 1.05e18);

        assertEq(rAB.collateralUsdWad, rBA.collateralUsdWad);
        assertEq(rAB.debtUsdWad, rBA.debtUsdWad);
        assertEq(rAB.minSurplusUsdWad, rBA.minSurplusUsdWad);
        assertEq(rAB.healthWad, rBA.healthWad);

        if (rAB.minSurplusUsdWad >= 0) {
            assertGe(rAB.healthWad, WAD);
        } else {
            assertLt(rAB.healthWad, WAD);
        }
    }

    /// @notice HealthMath.evaluate is monotone non-increasing when adding debt or raising penalty
    /// @dev mirrors: TriptychVerity.Proof.PositionManager.health_monotonicity
    function testFuzz_healthMath_monotonicity(uint64 amt0, uint64 amt1, uint64 baseDebt, uint64 extraDebt) public pure {
        CollateralInput memory col = CollateralInput({
            token0: Currency.wrap(address(1)),
            token1: Currency.wrap(address(2)),
            price0: PRICE_SCALE,
            price1: PRICE_SCALE,
            sigma0Wad: 1.1e18,
            sigma1Wad: 1.1e18
        });
        PricePoints memory pts = HealthMath.pricePoints(col);
        Holdings memory h = Holdings({
            amounts0: [uint256(amt0), amt0, amt0, amt0, amt0], amounts1: [uint256(amt1), amt1, amt1, amt1, amt1]
        });

        DebtInput[] memory d1 = new DebtInput[](1);
        d1[0] = DebtInput({valueUsdWad: baseDebt, tie: DebtTie.Token0, sigmaWad: 1.1e18});

        DebtInput[] memory d2 = new DebtInput[](2);
        d2[0] = d1[0];
        d2[1] = DebtInput({valueUsdWad: extraDebt, tie: DebtTie.Token1, sigmaWad: 1.1e18});

        HealthResult memory rBase = HealthMath.evaluate(col, pts, h, d1, 1.05e18);
        HealthResult memory rMoreDebt = HealthMath.evaluate(col, pts, h, d2, 1.05e18);
        HealthResult memory rHigherPen = HealthMath.evaluate(col, pts, h, d1, 1.2e18);

        assertLe(rMoreDebt.minSurplusUsdWad, rBase.minSurplusUsdWad);
        assertLe(rHigherPen.minSurplusUsdWad, rBase.minSurplusUsdWad);
    }
}
