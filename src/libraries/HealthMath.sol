// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {CollateralInput} from "../types/CollateralInput.sol";
import {DebtInput, DebtTie} from "../types/DebtInput.sol";
import {HealthResult} from "../types/HealthResult.sol";
import {Holdings} from "../types/Holdings.sol";
import {PRICE_SCALE, PricePoints} from "../types/Price.sol";
import {WAD} from "./Constants.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

/// @notice The four-corner stress test of a position from what its adapter says it holds at each price. Rounding:
///         collateral rounds down, debt rounds up
library HealthMath {
    using SafeCastLib for uint256;

    uint8 internal constant CORNERS = 4;

    /// @notice How many prices a health check values a position at: the oracle's, then each corner's
    uint256 internal constant PRICES = 1 + CORNERS;

    error InvalidSigma();

    error InvalidPrice();

    /// @notice The prices a health check values a position of `collateral`'s pair at: the oracle's, then each
    ///         corner's, where a token's price is divided or multiplied by its σ. The position's adapter reports what
    ///         it holds at each (`amountsAt`)
    function pricePoints(CollateralInput memory collateral) internal pure returns (PricePoints memory points) {
        if (collateral.sigma0Wad < WAD || collateral.sigma1Wad < WAD) revert InvalidSigma();
        if (collateral.price0 == 0 || collateral.price1 == 0) revert InvalidPrice();

        uint256 down0 = FixedPointMathLib.fullMulDiv(collateral.price0, WAD, collateral.sigma0Wad);
        uint256 up0 = FixedPointMathLib.fullMulDiv(collateral.price0, collateral.sigma0Wad, WAD);
        uint256 down1 = FixedPointMathLib.fullMulDiv(collateral.price1, WAD, collateral.sigma1Wad);
        uint256 up1 = FixedPointMathLib.fullMulDiv(collateral.price1, collateral.sigma1Wad, WAD);

        points.prices0 = [collateral.price0, down0, up0, down0, up0];
        points.prices1 = [collateral.price1, down1, down1, up1, up1];
    }

    /// @notice The stress test: `holdings` at `points`, each corner's valued at that corner's prices
    function evaluate(
        CollateralInput memory collateral,
        PricePoints memory points,
        Holdings memory holdings,
        DebtInput[] memory debts,
        uint256 penaltyWad
    ) internal pure returns (HealthResult memory result) {
        result.collateralUsdWad = _valueAt(points, holdings, 0);

        uint256 d0Down;
        uint256 d0Up;
        uint256 d1Down;
        uint256 d1Up;
        uint256 dFixed;
        for (uint256 i; i < debts.length; ++i) {
            DebtInput memory debt = debts[i];
            result.debtUsdWad += debt.valueUsdWad;
            if (debt.tie == DebtTie.Token0) {
                d0Down += FixedPointMathLib.fullMulDivUp(debt.valueUsdWad, WAD, collateral.sigma0Wad);
                d0Up += FixedPointMathLib.fullMulDivUp(debt.valueUsdWad, collateral.sigma0Wad, WAD);
            } else if (debt.tie == DebtTie.Token1) {
                d1Down += FixedPointMathLib.fullMulDivUp(debt.valueUsdWad, WAD, collateral.sigma1Wad);
                d1Up += FixedPointMathLib.fullMulDivUp(debt.valueUsdWad, collateral.sigma1Wad, WAD);
            } else {
                if (debt.sigmaWad < WAD) revert InvalidSigma();
                dFixed += FixedPointMathLib.fullMulDivUp(debt.valueUsdWad, debt.sigmaWad, WAD);
            }
        }

        result.minSurplusUsdWad = type(int256).max;
        result.healthWad = type(uint256).max;

        _applyCorner(result, _valueAt(points, holdings, 1), d0Down + d1Down + dFixed, penaltyWad);
        _applyCorner(result, _valueAt(points, holdings, 2), d0Up + d1Down + dFixed, penaltyWad);
        _applyCorner(result, _valueAt(points, holdings, 3), d0Down + d1Up + dFixed, penaltyWad);
        _applyCorner(result, _valueAt(points, holdings, 4), d0Up + d1Up + dFixed, penaltyWad);
    }

    /// @notice USD value (18 decimals) of `amount0` and `amount1` of a pair at the given prices, rounded down
    function valueUsd(uint256 amount0, uint256 amount1, uint256 price0, uint256 price1)
        internal
        pure
        returns (uint256)
    {
        return FixedPointMathLib.fullMulDiv(amount0, price0, PRICE_SCALE)
            + FixedPointMathLib.fullMulDiv(amount1, price1, PRICE_SCALE);
    }

    /// @dev What the position holds at price point `i`, valued at that point's prices
    function _valueAt(PricePoints memory points, Holdings memory holdings, uint256 i) private pure returns (uint256) {
        return valueUsd(holdings.amounts0[i], holdings.amounts1[i], points.prices0[i], points.prices1[i]);
    }

    function _applyCorner(HealthResult memory result, uint256 collateralUsd, uint256 stressedDebt, uint256 penaltyWad)
        private
        pure
    {
        uint256 required = FixedPointMathLib.fullMulDivUp(stressedDebt, penaltyWad, WAD);

        int256 surplus = collateralUsd.toInt256() - required.toInt256();
        if (surplus < result.minSurplusUsdWad) result.minSurplusUsdWad = surplus;

        if (required > 0) {
            uint256 health = FixedPointMathLib.fullMulDiv(collateralUsd, WAD, required);
            if (health < result.healthWad) result.healthWad = health;
        }
    }
}
