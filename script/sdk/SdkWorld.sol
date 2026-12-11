// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Shape} from "../../src/interfaces/ITriptychRangeAdapter.sol";
import {BorrowLogic, MarketManagerState} from "../../src/libraries/BorrowLogic.sol";
import {DebtLanes} from "../../src/libraries/DebtLanes.sol";
import {FeeCheckpoint, FeeLogic} from "../../src/libraries/FeeLogic.sol";
import {HealthLogic} from "../../src/libraries/HealthLogic.sol";
import {HealthMath} from "../../src/libraries/HealthMath.sol";
import {LiquidationLogic} from "../../src/libraries/LiquidationLogic.sol";
import {Market, Rounding} from "../../src/libraries/Market.sol";
import {RangeAmounts} from "../../src/libraries/RangeAmounts.sol";
import {LiquidityAmounts} from "../../src/libraries/uniswap/LiquidityAmounts.sol";
import {CollateralInput} from "../../src/types/CollateralInput.sol";
import {Currency} from "../../src/types/Currency.sol";
import {DebtInput} from "../../src/types/DebtInput.sol";
import {DebtLane} from "../../src/types/DebtLane.sol";
import {HealthResult} from "../../src/types/HealthResult.sol";
import {Holdings} from "../../src/types/Holdings.sol";
import {PricePoints, priceFromUsd} from "../../src/types/Price.sol";
import {TokenRisk} from "../../src/types/TokenRisk.sol";
import {UsdPrices} from "../../test/utils/UsdPrices.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

/// @notice A range position's health inputs, as the vectors draw them: the SDK's `CollateralInput`
struct RangeCollateral {
    Shape shape;
    uint128 accountLiquidity;
    uint256 price0Wad;
    uint256 price1Wad;
    uint8 decimals0;
    uint8 decimals1;
    uint256 sigma0Wad;
    uint256 sigma1Wad;
}

/**
 *  @title  SdkWorld
 *  @notice A whole deployment in one contract for the SDK vectors: it answers the calls TriptychLens and the logic
 *          libraries make to the position manager, market manager, oracle, risk config and adapter, from state the vector
 *          script sets. It also exposes the internal library functions externally so the script can try/catch
 *          their reverts. Never deployed; only run by `script/SdkVectors.s.sol`.
 */
contract SdkWorld {
    address public constant TOKEN0 = address(0x10);
    address public constant TOKEN1 = address(0x11);
    address public constant OTHER = address(0x12);
    uint256 public constant POSITION = 1;

    struct Token {
        uint256 priceWad;
        uint8 decimals;
        uint64 sigmaWad;
        uint64 penaltyWad;
    }

    mapping(address => Token) internal _tokens;
    Shape internal _shape;
    uint256 internal _units;
    address[] internal _debtAssets;
    uint256[] internal _debtAmounts;
    uint64 internal _borrowFeeWad;
    uint64 internal _liquidationFeeWad;
    uint256 internal _supplyAssets;
    uint256 internal _totalPrincipal;
    uint256 internal _borrowIndex;
    uint256 internal _accountPrincipal;

    MarketManagerState internal _marketManager;
    uint256 internal _nextId;
    FeeCheckpoint internal _checkpoint;

    /*  ================================================
                             Setup
        ================================================  */

    function setToken(address token, uint256 priceWad, uint8 decimals, uint64 sigmaWad) external {
        Token storage t = _tokens[token];
        (t.priceWad, t.decimals, t.sigmaWad) = (priceWad, decimals, sigmaWad);
    }

    function setPrice(address token, uint256 priceWad, uint8 decimals) external {
        (_tokens[token].priceWad, _tokens[token].decimals) = (priceWad, decimals);
    }

    function setPenalty(address token, uint64 penaltyWad) external {
        _tokens[token].penaltyWad = penaltyWad;
    }

    function setPosition(uint160 sqrtPa, uint160 sqrtPb, uint128 liquidity, uint256 units) external {
        _shape = Shape(TOKEN0, TOKEN1, sqrtPa, sqrtPb, liquidity);
        _units = units;
    }

    function setDebts(address[] calldata assets, uint256[] calldata amounts) external {
        _debtAssets = assets;
        _debtAmounts = amounts;
    }

    function setBorrowFee(uint64 borrowFeeWad_) external {
        _borrowFeeWad = borrowFeeWad_;
    }

    function setLiquidationFee(uint64 liquidationFeeWad_) external {
        _liquidationFeeWad = liquidationFeeWad_;
    }

    function setMarket(uint256 supplyAssets, uint256 totalPrincipal, uint256 borrowIndex, uint256 accountPrincipal)
        external
    {
        (_supplyAssets, _totalPrincipal, _borrowIndex, _accountPrincipal) =
        (supplyAssets, totalPrincipal, borrowIndex, accountPrincipal);
    }

    /*  ================================================
                         Deployment API
        ================================================  */

    // PositionManager
    function marketManager() external view returns (address) {
        return address(this);
    }

    function oracle() external view returns (address) {
        return address(this);
    }

    function riskConfig() external view returns (address) {
        return address(this);
    }

    function adapter() external view returns (address) {
        return address(this);
    }

    /// @dev The lens refuses ids that were never opened; the world's one position is the last one
    function nextPositionId(address) external pure returns (uint256) {
        return POSITION + 1;
    }

    function totalSupply(uint256) external view returns (uint256) {
        return _units;
    }

    function balanceOf(address, uint256) external view returns (uint256) {
        return _units;
    }

    // Adapter
    function positionManager() external view returns (address) {
        return address(this);
    }

    function shape(uint256) external view returns (Shape memory) {
        return _shape;
    }

    function tokens(uint256) external view returns (address, address) {
        return (_shape.token0, _shape.token1);
    }

    function amountsAt(uint256, uint256 accountUnits, uint256 totalUnits, PricePoints calldata points)
        external
        view
        returns (Holdings memory)
    {
        return RangeAmounts.holdingsAt(
            _shape.sqrtPaX96, _shape.sqrtPbX96, RangeAmounts.liquidityOf(_shape, accountUnits, totalUnits), points
        );
    }

    // Oracle
    function priceOf(address token) public view returns (uint256) {
        return priceFromUsd(_tokens[token].priceWad, _tokens[token].decimals);
    }

    function pricesOf(address token0, address token1) external view returns (uint256, uint256) {
        return (priceOf(token0), priceOf(token1));
    }

    function priceUsd(address token) external view returns (uint256) {
        return _tokens[token].priceWad;
    }

    function feedOf(address token) external view returns (address, uint32, uint8) {
        return (address(0), 0, _tokens[token].decimals);
    }

    /// @dev The inputs a vector line records for a token
    function priceWithDecimals(address token) external view returns (uint256, uint8) {
        return (_tokens[token].priceWad, _tokens[token].decimals);
    }

    // Risk config
    function tokenRisk(address token) external view returns (TokenRisk memory) {
        return TokenRisk(_tokens[token].sigmaWad, _tokens[token].penaltyWad, true, true);
    }

    function pairRisk(address token0, address token1) external view returns (uint256, uint256, uint256) {
        Token memory t0 = _tokens[token0];
        Token memory t1 = _tokens[token1];
        return (t0.sigmaWad, t1.sigmaWad, t0.penaltyWad > t1.penaltyWad ? t0.penaltyWad : t1.penaltyWad);
    }

    function borrowFeeWad(address) external view returns (uint64) {
        return _borrowFeeWad;
    }

    function liquidationFeeWad(address) external view returns (uint64) {
        return _liquidationFeeWad;
    }

    // MarketManager
    function debts(address, uint256) external view returns (address a0, uint256 d0, address a1, uint256 d1) {
        if (_debtAssets.length > 0) (a0, d0) = (_debtAssets[0], _debtAmounts[0]);
        if (_debtAssets.length > 1) (a1, d1) = (_debtAssets[1], _debtAmounts[1]);
    }

    function debtOf(address, uint256, address asset) external view returns (uint256) {
        for (uint256 i; i < _debtAssets.length; ++i) {
            if (_debtAssets[i] == asset) return _debtAmounts[i];
        }
        return 0;
    }

    function marketState(address)
        external
        view
        returns (uint256, uint256, uint256, uint256, uint256, uint256, uint256)
    {
        return (_supplyAssets, Market.toDebt(_totalPrincipal, _borrowIndex, Rounding.Down), 0, 0, 0, 0, _borrowIndex);
    }

    /// @dev One market for every asset, accrued to now: the lens books borrows at its borrow index
    function getMarket(address) external view returns (Market.State memory market) {
        market.exists = true;
        market.totalSupplyAssets = uint128(_supplyAssets);
        market.totalBorrowPrincipal = uint128(_totalPrincipal);
        market.borrowIndex = uint128(_borrowIndex);
        market.lastAccrual = uint64(block.timestamp);
    }

    function principalOf(address, uint256, address) external view returns (uint256) {
        return _accountPrincipal;
    }

    /*  ================================================
                        Library wrappers
        ================================================  */

    function mulDiv(uint256 a, uint256 b, uint256 d) external pure returns (uint256) {
        return FullMath.mulDiv(a, b, d);
    }

    function mulDivRoundingUp(uint256 a, uint256 b, uint256 d) external pure returns (uint256) {
        return FullMath.mulDivRoundingUp(a, b, d);
    }

    function sqrt(uint256 x) external pure returns (uint256) {
        return FixedPointMathLib.sqrt(x);
    }

    function sqrtPriceAtTick(int24 tick) external pure returns (uint160) {
        return TickMath.getSqrtPriceAtTick(tick);
    }

    function tickAtSqrtPrice(uint160 sqrtPrice) external pure returns (int24) {
        return TickMath.getTickAtSqrtPrice(sqrtPrice);
    }

    function amount0Delta(uint160 a, uint160 b, uint128 liquidity, bool roundUp) external pure returns (uint256) {
        return SqrtPriceMath.getAmount0Delta(a, b, liquidity, roundUp);
    }

    function amount1Delta(uint160 a, uint160 b, uint128 liquidity, bool roundUp) external pure returns (uint256) {
        return SqrtPriceMath.getAmount1Delta(a, b, liquidity, roundUp);
    }

    function nextSqrtPrice(uint160 sqrtPrice, uint128 liquidity, uint256 amount, bool zeroForOne, bool input)
        external
        pure
        returns (uint160)
    {
        return input
            ? SqrtPriceMath.getNextSqrtPriceFromInput(sqrtPrice, liquidity, amount, zeroForOne)
            : SqrtPriceMath.getNextSqrtPriceFromOutput(sqrtPrice, liquidity, amount, zeroForOne);
    }

    function amountsForLiquidity(uint160 sqrtPrice, uint160 a, uint160 b, uint128 liquidity)
        external
        pure
        returns (uint256, uint256)
    {
        return LiquidityAmounts.getAmountsForLiquidity(sqrtPrice, a, b, liquidity);
    }

    function liquidityForAmounts(uint160 sqrtPrice, uint160 a, uint160 b, uint256 amount0, uint256 amount1)
        external
        pure
        returns (uint128)
    {
        return LiquidityAmounts.getLiquidityForAmounts(sqrtPrice, a, b, amount0, amount1);
    }

    function sqrtPriceFromUsd(uint256 p0, uint256 p1, uint8 d0, uint8 d1) external pure returns (uint160) {
        return UsdPrices.sqrtPriceX96(p0, p1, d0, d1);
    }

    /// @dev As the core runs it: the range's holdings at the check's prices, then the stress test
    function evaluate(RangeCollateral memory c, DebtInput[] memory debtInputs, uint256 penaltyWad)
        external
        pure
        returns (HealthResult memory)
    {
        CollateralInput memory pair = _pair(c);
        PricePoints memory points = HealthMath.pricePoints(pair);
        Holdings memory holdings =
            RangeAmounts.holdingsAt(c.shape.sqrtPaX96, c.shape.sqrtPbX96, c.accountLiquidity, points);
        return HealthMath.evaluate(pair, points, holdings, debtInputs, penaltyWad);
    }

    /// @dev A pair's prices from USD prices and decimals, as the oracle hands them to the core
    function pairOf(
        uint256 price0Wad,
        uint8 decimals0,
        uint256 sigma0Wad,
        uint256 price1Wad,
        uint8 decimals1,
        uint256 sigma1Wad
    ) external pure returns (CollateralInput memory pair) {
        (pair.price0, pair.price1) = (priceFromUsd(price0Wad, decimals0), priceFromUsd(price1Wad, decimals1));
        (pair.sigma0Wad, pair.sigma1Wad) = (sigma0Wad, sigma1Wad);
    }

    function sqrtPrices(CollateralInput memory pair) external pure returns (uint160[5] memory) {
        return RangeAmounts.sqrtPricesX96(HealthMath.pricePoints(pair));
    }

    /// @dev The core's check on what any adapter reports, not only a range's
    function evaluateHoldings(
        CollateralInput memory pair,
        Holdings memory holdings,
        DebtInput[] memory debtInputs,
        uint256 penaltyWad
    ) external pure returns (HealthResult memory) {
        return HealthMath.evaluate(pair, HealthMath.pricePoints(pair), holdings, debtInputs, penaltyWad);
    }

    /// @dev The range's USD value at prices `p0` and `p1`, as the previews value it
    function collateralUsdAt(RangeCollateral memory c, uint256 p0, uint256 p1) external pure returns (uint256) {
        if (c.accountLiquidity == 0) return 0;
        uint160 sqrtPriceX96 = UsdPrices.sqrtPriceX96(p0, p1, c.decimals0, c.decimals1);
        (uint256 amount0, uint256 amount1) = LiquidityAmounts.getAmountsForLiquidity(
            sqrtPriceX96, c.shape.sqrtPaX96, c.shape.sqrtPbX96, c.accountLiquidity
        );
        return HealthMath.valueUsd(amount0, amount1, priceFromUsd(p0, c.decimals0), priceFromUsd(p1, c.decimals1));
    }

    function _pair(RangeCollateral memory c) internal pure returns (CollateralInput memory pair) {
        (pair.token0, pair.token1) = (Currency.wrap(c.shape.token0), Currency.wrap(c.shape.token1));
        (pair.price0, pair.price1) = (priceFromUsd(c.price0Wad, c.decimals0), priceFromUsd(c.price1Wad, c.decimals1));
        (pair.sigma0Wad, pair.sigma1Wad) = (c.sigma0Wad, c.sigma1Wad);
    }

    function toShares(uint256 assets, uint256 totalAssets, uint256 totalShares) external pure returns (uint256) {
        return Market.toShares(assets, totalAssets, totalShares);
    }

    function toAssets(uint256 shares, uint256 totalAssets, uint256 totalShares) external pure returns (uint256) {
        return Market.toAssets(shares, totalAssets, totalShares);
    }

    function toPrincipal(uint256 assets, uint256 borrowIndex, bool up) external pure returns (uint256) {
        return Market.toPrincipal(assets, borrowIndex, up ? Rounding.Up : Rounding.Down);
    }

    function toDebt(uint256 principal, uint256 borrowIndex, bool up) external pure returns (uint256) {
        return Market.toDebt(principal, borrowIndex, up ? Rounding.Up : Rounding.Down);
    }

    function expWad(int256 x) external pure returns (int256) {
        return FixedPointMathLib.expWad(x);
    }

    function lnWad(int256 x) external pure returns (int256) {
        return FixedPointMathLib.lnWad(x);
    }

    /// @notice The period's integral, the rate at target it ends at, and the growth an accrual compounds from it
    function adaptiveRate(uint256 rateAtTarget, uint256 util, uint256 elapsed)
        external
        pure
        returns (uint256 integral, uint256 endRateAtTarget, int256 growth)
    {
        (integral, endRateAtTarget) = Market.adaptiveRate(rateAtTarget, util, elapsed);
        uint256 exponent = integral < Market.MAX_GROWTH_EXPONENT ? integral : Market.MAX_GROWTH_EXPONENT;
        growth = Market.expMinusOne(int256(exponent));
    }

    /// @notice A market's utilization and its borrow and supply rates now
    function marketRates(Market.State memory market) external pure returns (uint256, uint256, uint256) {
        uint256 borrowRate = Market.borrowRate(market);
        return (Market.utilization(market), borrowRate, Market.supplyRate(market, borrowRate));
    }

    function accrue(Market.State memory market, uint256 totalSupplyShares)
        external
        view
        returns (uint256 interest, uint256 reserveShares, Market.State memory)
    {
        uint256 reserveAssets;
        (interest, reserveAssets) = Market.accrue(market);
        reserveShares = Market.reserveShares(market, reserveAssets, totalSupplyShares);
        return (interest, reserveShares, market);
    }

    function addDebt(Market.State memory market, uint256 assets, uint256 fee, uint256 totalSupplyShares)
        external
        returns (uint256 principal, uint256 feeShares, Market.State memory)
    {
        market.exists = true;
        _marketManager.markets[Currency.wrap(OTHER)] = market;
        (principal, feeShares) = BorrowLogic.addDebt(
            _marketManager,
            _marketManager.markets[Currency.wrap(OTHER)],
            Currency.wrap(OTHER),
            address(this),
            ++_nextId,
            assets,
            fee,
            totalSupplyShares
        );
        return (principal, feeShares, _marketManager.markets[Currency.wrap(OTHER)]);
    }

    function repayAmounts(Market.State memory market, uint256 principal, uint256 assets)
        external
        returns (uint256, uint256)
    {
        market.exists = true;
        _marketManager.markets[Currency.wrap(OTHER)] = market;
        uint256 id = ++_nextId;
        _marketManager.debts[address(this)][id] = DebtLane.unwrap(DebtLanes.lane(market.index, principal));
        return BorrowLogic.repayAmounts(
            _marketManager, _marketManager.markets[Currency.wrap(OTHER)], address(this), id, assets
        );
    }

    function liquidationRepayAmounts(Market.State memory market, uint256 principal, uint256 assets)
        external
        returns (uint256, uint256)
    {
        market.exists = true;
        _marketManager.markets[Currency.wrap(OTHER)] = market;
        uint256 id = ++_nextId;
        _marketManager.debts[address(this)][id] = DebtLane.unwrap(DebtLanes.lane(market.index, principal));
        return BorrowLogic.liquidationRepayAmounts(
            _marketManager, _marketManager.markets[Currency.wrap(OTHER)], address(this), id, assets
        );
    }

    function feeCut(uint256 amount, uint256 cutWad) external pure returns (uint256) {
        return FeeLogic.cut(amount, cutWad);
    }

    function mergeMark(uint256 heldMark, uint256 movedMark, uint256 held, uint256 units, uint256 growthX128)
        external
        pure
        returns (uint256)
    {
        return FeeLogic.mergeMark(heldMark, movedMark, held, units, growthX128);
    }

    function feesPending(FeeCheckpoint memory cp, uint256 balance, uint256 fg0, uint256 fg1)
        external
        pure
        returns (uint256, uint256)
    {
        return FeeLogic.pending(cp, balance, fg0, fg1);
    }

    function feesCheckpoint(FeeCheckpoint memory cp, uint256 balance, uint256 fg0, uint256 fg1)
        external
        returns (FeeCheckpoint memory)
    {
        _checkpoint = cp;
        FeeLogic.checkpoint(_checkpoint, balance, fg0, fg1);
        return _checkpoint;
    }

    function liquidate(address asset, uint256 maxRepayAssets)
        external
        view
        returns (uint256 seizedUnits, uint256 repayAssets, uint256 feeAssets)
    {
        HealthLogic.Modules memory modules =
            HealthLogic.Modules(address(this), address(this), address(this), address(this));
        return LiquidationLogic.liquidate(
            modules, address(this), POSITION, Currency.wrap(asset), maxRepayAssets, _units, _units, false
        );
    }

    /// @dev A liquidation from the health check's numbers on: collateral and debt in USD, then the debt repaid
    function seizeFor(
        uint256 collateralUsd,
        uint256 debtUsd,
        uint256 debt,
        uint256 priceWad,
        uint8 decimals,
        uint256 penaltyWad,
        uint256 maxRepayAssets,
        uint256 units
    ) external pure returns (uint256 seizedUnits, uint256 repayAssets) {
        HealthResult memory health;
        (health.collateralUsdWad, health.debtUsdWad) = (collateralUsd, debtUsd);
        HealthLogic.Debt memory d =
            HealthLogic.Debt(Currency.wrap(address(0)), debt, priceFromUsd(priceWad, decimals), penaltyWad);
        (seizedUnits, repayAssets,) = LiquidationLogic.seizeFor(health, d, maxRepayAssets, units, 0, false);
    }

    /// @dev `seizeFor` with the protocol fee: the DEX's `feeWad` and whether another debt remains
    function seizeForWithFee(uint256[8] calldata v, uint256 feeWad, bool hasOtherDebt)
        external
        pure
        returns (uint256 seizedUnits, uint256 repayAssets, uint256 feeAssets)
    {
        HealthResult memory health;
        (health.collateralUsdWad, health.debtUsdWad) = (v[0], v[1]);
        HealthLogic.Debt memory d =
            HealthLogic.Debt(Currency.wrap(address(0)), v[2], priceFromUsd(v[3], uint8(v[4])), v[5]);
        return LiquidationLogic.seizeFor(health, d, v[6], v[7], feeWad, hasOtherDebt);
    }

    /// @dev What `seizeFor` weighs against the collateral with no other debt: the repayment's worth times the penalty
    function seizeUsd(uint256[8] calldata v) external pure returns (uint256) {
        uint256 repay = v[6] < v[2] ? v[6] : v[2];
        return FixedPointMathLib.fullMulDiv(FixedPointMathLib.fullMulDiv(repay, v[3], 10 ** v[4]), v[5], 1e18);
    }
}
