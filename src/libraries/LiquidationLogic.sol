// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Currency} from "../types/Currency.sol";
import {HealthResult} from "../types/HealthResult.sol";
import {PRICE_SCALE} from "../types/Price.sol";
import {MIN_INCENTIVE, WAD} from "./Constants.sol";
import {HealthLogic} from "./HealthLogic.sol";
import {Market, Rounding} from "./Market.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

import {ITriptychMarketManager} from "../interfaces/ITriptychMarketManager.sol";
import {ITriptychPositionManager} from "../interfaces/ITriptychPositionManager.sol";
import {ITriptychRiskConfig} from "../interfaces/ITriptychRiskConfig.sol";

library LiquidationLogic {
    /// @param liquidatedInLock Whether the position was already liquidated in this lock: its other debt can then be
    ///        repaid too, even if the first liquidation left it healthy
    function liquidate(
        HealthLogic.Modules memory modules,
        address borrower,
        uint256 id,
        Currency asset,
        uint256 maxRepayAssets,
        uint256 units,
        uint256 totalUnits,
        bool liquidatedInLock
    ) internal view returns (uint256 seizedUnits, uint256 repayAssets, uint256 feeAssets) {
        HealthLogic.Position memory p = HealthLogic.position(modules, borrower, id, units, totalUnits);
        HealthResult memory health = HealthLogic.evaluate(p);
        if (health.minSurplusUsdWad >= 0 && !liquidatedInLock) revert ITriptychPositionManager.NotLiquidatable();
        (HealthLogic.Debt memory debt, bool hasOtherDebt) = _find(p.debts, asset);
        // Price a partial offer at the whole principal it buys, rounded down. The market charges
        // that principal's debt rounded up, so the payment stays within the offer.
        if (maxRepayAssets < debt.amount) {
            uint256 index = ITriptychMarketManager(modules.marketManager).borrowIndex(asset);
            uint256 principal = Market.toPrincipal(maxRepayAssets, index, Rounding.Down);
            maxRepayAssets = Market.toDebt(principal, index, Rounding.Down);
        }
        uint256 feeWad = ITriptychRiskConfig(modules.riskConfig).liquidationFeeWad(modules.adapter);
        return seizeFor(health, debt, maxRepayAssets, units, feeWad, hasOtherDebt);
    }

    /// @notice What a liquidation of a liquidatable position takes for repaying `debt`, up to `maxRepayAssets`
    function seizeFor(
        HealthResult memory health,
        HealthLogic.Debt memory debt,
        uint256 maxRepayAssets,
        uint256 units,
        uint256 feeWad,
        bool hasOtherDebt
    ) internal pure returns (uint256 seizedUnits, uint256 repayAssets, uint256 feeAssets) {
        if (health.collateralUsdWad == 0) revert ITriptychPositionManager.ZeroAmount();
        if (debt.amount == 0) revert ITriptychPositionManager.NoDebt();

        repayAssets = maxRepayAssets < debt.amount ? maxRepayAssets : debt.amount;
        if (repayAssets == 0) revert ITriptychPositionManager.ZeroAmount();

        // Repay assets in USD + liquidator incentive
        uint256 penalty = _bearable(health, debt.penaltyWad);
        uint256 repayUsd = FixedPointMathLib.fullMulDiv(repayAssets, debt.price, PRICE_SCALE);
        uint256 seizeUsd = FixedPointMathLib.fullMulDiv(repayUsd, penalty, WAD);

        if (seizeUsd >= health.collateralUsdWad) {
            // Take every unit, and repay only what the collateral covers, rounded up
            seizedUnits = units;

            uint256 coverableUsd = FixedPointMathLib.fullMulDivUp(health.collateralUsdWad, WAD, MIN_INCENTIVE);
            uint256 coverable = FixedPointMathLib.fullMulDivUp(coverableUsd, PRICE_SCALE, debt.price);
            if (coverable < repayAssets) repayAssets = coverable;
        } else {
            // Take the units worth `seizeUsd`, rounded down
            seizedUnits = FixedPointMathLib.fullMulDiv(units, seizeUsd, health.collateralUsdWad);
        }

        // The protocol's fee is a share of the liquidator's gain
        if (feeWad == 0 || seizedUnits == 0) return (seizedUnits, repayAssets, 0);

        // No fee on bad debt
        bool underwater = FixedPointMathLib.fullMulDiv(health.collateralUsdWad, WAD, MIN_INCENTIVE) < health.debtUsdWad;
        bool leavesDebt = seizedUnits == units && (repayAssets < debt.amount || hasOtherDebt);
        if (underwater || leavesDebt) return (seizedUnits, repayAssets, 0);

        // What was taken minus what was repaid
        uint256 seizedUsd = FixedPointMathLib.fullMulDiv(health.collateralUsdWad, seizedUnits, units);
        uint256 seizedAssets = FixedPointMathLib.fullMulDiv(seizedUsd, PRICE_SCALE, debt.price);

        if (seizedAssets > repayAssets) {
            feeAssets = FixedPointMathLib.fullMulDiv(seizedAssets - repayAssets, feeWad, WAD);
        }
    }

    /// @dev An empty debt when the position doesn't owe `asset`
    function _find(HealthLogic.Debt[] memory debts, Currency asset)
        private
        pure
        returns (HealthLogic.Debt memory debt, bool hasOtherDebt)
    {
        for (uint256 i; i < debts.length; ++i) {
            if (debts[i].asset == asset) debt = debts[i];
            else if (debts[i].amount > 0) hasOtherDebt = true;
        }
    }

    /// @dev The penalty shrinks to the position's collateral / debt, down to MIN_INCENTIVE
    function _bearable(HealthResult memory health, uint256 penaltyWad) private pure returns (uint256) {
        if (health.debtUsdWad == 0) return penaltyWad;
        uint256 ratio = FixedPointMathLib.fullMulDiv(health.collateralUsdWad, WAD, health.debtUsdWad);
        if (ratio >= penaltyWad) return penaltyWad;
        return ratio < MIN_INCENTIVE ? MIN_INCENTIVE : ratio;
    }
}
