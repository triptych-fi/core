// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {CollateralInput} from "../types/CollateralInput.sol";
import {Currency} from "../types/Currency.sol";
import {DebtInput, DebtTie} from "../types/DebtInput.sol";
import {HealthResult} from "../types/HealthResult.sol";
import {Holdings} from "../types/Holdings.sol";
import {PRICE_SCALE, PricePoints} from "../types/Price.sol";
import {TokenRisk} from "../types/TokenRisk.sol";
import {HealthMath} from "./HealthMath.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

import {ITriptychAdapter} from "../interfaces/ITriptychAdapter.sol";
import {ITriptychMarketManager} from "../interfaces/ITriptychMarketManager.sol";
import {ITriptychOracle} from "../interfaces/ITriptychOracle.sol";
import {ITriptychPositionManager} from "../interfaces/ITriptychPositionManager.sol";
import {ITriptychRiskConfig} from "../interfaces/ITriptychRiskConfig.sol";

library HealthLogic {
    struct Modules {
        address oracle;
        address riskConfig;
        address marketManager;
        address adapter;
    }

    /// @param penaltyWad Its liquidation's penalty: the pair's, or the asset's own when higher (repaying a debt outside
    ///        the pair, a liquidator sells the pair's tokens and buys the asset)
    struct Debt {
        Currency asset;
        uint256 amount;
        uint256 price;
        uint256 penaltyWad;
    }

    struct Position {
        CollateralInput collateral;
        /// @dev The prices the check values the position at: `HealthMath.pricePoints(collateral)`
        PricePoints points;
        /// @dev What the account's units hold at each of `points`, from the adapter
        Holdings holdings;
        Debt[] debts;
        /// @dev The same debts as HealthMath reads them
        DebtInput[] debtInputs;
        /// @dev The highest of the debts' penalties, the pair's with no debt: the health check's
        uint256 penaltyWad;
        /// @dev A debt outside the pair whose token isn't `liquid` (zero if none)
        Currency illiquidDebt;
    }

    /// @dev Debts as the market manager's `debts(account, id)` returns them now
    function requireHealthy(
        Modules memory modules,
        uint256 id,
        uint256 units,
        uint256 totalUnits,
        Currency asset0,
        uint256 amount0,
        Currency asset1,
        uint256 amount1
    ) internal view {
        Position memory p = _position(modules, id, units, totalUnits, asset0, amount0, asset1, amount1);
        if (!p.illiquidDebt.isAddressZero()) {
            revert ITriptychPositionManager.IlliquidDebtOutsideItsPair(p.illiquidDebt);
        }
        if (evaluate(p).minSurplusUsdWad < 0) revert ITriptychPositionManager.InsufficientCollateral();
    }

    function evaluate(Position memory p) internal pure returns (HealthResult memory) {
        return HealthMath.evaluate(p.collateral, p.points, p.holdings, p.debtInputs, p.penaltyWad);
    }

    /// @notice Position `id` as `account`'s `units` back it, at oracle prices. The position must exist; the lens and
    ///         previews read positions through this same function
    function position(Modules memory modules, address account, uint256 id, uint256 units, uint256 totalUnits)
        internal
        view
        returns (Position memory)
    {
        (Currency asset0, uint256 amount0, Currency asset1, uint256 amount1) =
            ITriptychMarketManager(modules.marketManager).debts(account, id);
        return _position(modules, id, units, totalUnits, asset0, amount0, asset1, amount1);
    }

    /// @notice What `units` of position `id` hold at each of a health check's `points`, from the adapter (none for
    ///         no units)
    function holdings(address adapter, uint256 id, uint256 units, uint256 totalUnits, PricePoints memory points)
        internal
        view
        returns (Holdings memory h)
    {
        if (units == 0) return h;
        return ITriptychAdapter(adapter).amountsAt(id, units, totalUnits, points);
    }

    /// @notice What `units` of position `id` are worth at oracle prices, in USD rounded down: a health check's
    ///         `collateralUsdWad`, read without the position's debts
    function collateralValue(Modules memory modules, uint256 id, uint256 units, uint256 totalUnits)
        internal
        view
        returns (uint256)
    {
        (address token0, address token1) = ITriptychAdapter(modules.adapter).tokens(id);
        (CollateralInput memory collateral,) = pairInput(modules, Currency.wrap(token0), Currency.wrap(token1));
        PricePoints memory points = HealthMath.pricePoints(collateral);
        Holdings memory held = holdings(modules.adapter, id, units, totalUnits, points);
        return HealthMath.valueUsd(held.amounts0[0], held.amounts1[0], points.prices0[0], points.prices1[0]);
    }

    function _position(
        Modules memory modules,
        uint256 id,
        uint256 units,
        uint256 totalUnits,
        Currency asset0,
        uint256 amount0,
        Currency asset1,
        uint256 amount1
    ) private view returns (Position memory p) {
        (address token0, address token1) = ITriptychAdapter(modules.adapter).tokens(id);
        uint256 pairPenaltyWad;
        (p.collateral, pairPenaltyWad) = pairInput(modules, Currency.wrap(token0), Currency.wrap(token1));
        p.points = HealthMath.pricePoints(p.collateral);
        p.holdings = holdings(modules.adapter, id, units, totalUnits, p.points);
        p.penaltyWad = pairPenaltyWad;

        if (asset0.isAddressZero()) return p;
        uint256 n = asset1.isAddressZero() ? 1 : 2;
        p.debts = new Debt[](n);
        p.debtInputs = new DebtInput[](n);
        _addDebt(modules, p, 0, asset0, amount0, pairPenaltyWad);
        if (n == 2) _addDebt(modules, p, 1, asset1, amount1, pairPenaltyWad);
    }

    function _addDebt(
        Modules memory modules,
        Position memory p,
        uint256 i,
        Currency asset,
        uint256 amount,
        uint256 pairPenaltyWad
    ) private view {
        bool liquid;
        (p.debts[i], p.debtInputs[i], liquid) = debtInput(modules, asset, amount, p.collateral, pairPenaltyWad);
        if (p.debts[i].penaltyWad > p.penaltyWad) p.penaltyWad = p.debts[i].penaltyWad;
        if (!liquid && p.illiquidDebt.isAddressZero()) p.illiquidDebt = asset;
    }

    /// @notice The pair at oracle prices, and its penalty (the higher of its two tokens')
    function pairInput(Modules memory modules, Currency token0, Currency token1)
        internal
        view
        returns (CollateralInput memory collateral, uint256 pairPenaltyWad)
    {
        collateral.token0 = token0;
        collateral.token1 = token1;
        (collateral.price0, collateral.price1) = ITriptychOracle(modules.oracle).pricesOf(token0, token1);
        (collateral.sigma0Wad, collateral.sigma1Wad, pairPenaltyWad) =
            ITriptychRiskConfig(modules.riskConfig).pairRisk(token0, token1);
    }

    /// @notice `amount` of `asset` owed against `collateral`: the debt at the asset's price and as HealthMath reads
    ///         it, in USD rounded up. `debt.penaltyWad` is `pairPenaltyWad`, or the
    ///         asset's own when higher (a debt outside the pair); `liquid` is true for a pair token, the asset's flag
    ///         otherwise
    function debtInput(
        Modules memory modules,
        Currency asset,
        uint256 amount,
        CollateralInput memory collateral,
        uint256 pairPenaltyWad
    ) internal view returns (Debt memory debt, DebtInput memory input, bool liquid) {
        (debt.asset, debt.amount, debt.penaltyWad, liquid) = (asset, amount, pairPenaltyWad, true);
        if (asset == collateral.token0) {
            (input.tie, debt.price, input.sigmaWad) = (DebtTie.Token0, collateral.price0, collateral.sigma0Wad);
        } else if (asset == collateral.token1) {
            (input.tie, debt.price, input.sigmaWad) = (DebtTie.Token1, collateral.price1, collateral.sigma1Wad);
        } else {
            debt.price = ITriptychOracle(modules.oracle).priceOf(asset);
            TokenRisk memory risk = ITriptychRiskConfig(modules.riskConfig).tokenRisk(asset);
            (input.sigmaWad, liquid) = (risk.sigmaWad, risk.liquid);
            if (risk.penaltyWad > pairPenaltyWad) debt.penaltyWad = risk.penaltyWad;
        }
        input.valueUsdWad = FixedPointMathLib.fullMulDivUp(amount, debt.price, PRICE_SCALE);
    }
}
