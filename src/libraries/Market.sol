// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {RAY, WAD} from "./Constants.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

enum Rounding {
    Down,
    Up
}

/**
 *  @notice A lending market's state, its lender share math and its interest. A debt is a principal: what it owes is
 *          the principal times the market's borrow index, which only grows. Borrow rates follow an adaptive curve
 *          (Morpho's AdaptiveCurveIrm design): the rate at the target utilization moves exponentially toward whatever
 *          keeps utilization at the target, from the utilization at the start of each period, and the curve sets the
 *          rate around it (rateAtTarget / 4 at 0%, 4 · rateAtTarget at 100%). Same constants for every market; nobody
 *          sets rates. A period charges the exact integral of that rate, compounded continuously, so what borrowers
 *          owe does not depend on how often anyone accrues.
 */
library Market {
    /**
     *  @custom:member pendingReserveShares The protocol's lender shares (reserve factor, borrow fees and liquidation
     *                 fees) not minted yet: every share price counts them, `mintReserves` mints them to
     *                 `protocolReserves`
     *  @custom:member totalBorrowPrincipal The sum of every debt's principal: the market is owed it times
     *                 `borrowIndex`
     *  @custom:member borrowIndex What one unit of principal owes, RAY: 1e27 at creation, e^∫rate times that since
     *  @custom:member rateAtTarget Borrow rate at the target utilization as of `lastAccrual`, per second (1e18 =
     *                 100%)
     */
    struct State {
        bool exists;
        uint8 index;
        uint128 totalSupplyAssets;
        uint112 pendingReserveShares;
        uint128 totalBorrowPrincipal;
        uint128 borrowIndex;
        uint64 lastAccrual;
        uint64 reserveFactorWad;
        uint64 rateAtTarget;
    }

    using SafeCastLib for uint256;
    using SafeCastLib for int256;

    uint256 internal constant SECONDS_PER_YEAR = 365 days;

    uint256 internal constant TARGET_UTILIZATION = 0.9e18;
    int256 private constant TARGET_UTILIZATION_INT = 0.9e18;
    int256 private constant WAD_INT = 1e18;
    int256 internal constant CURVE_STEEPNESS = 4e18;
    /// @notice Per second: at 100% utilization the rate at target grows e^(100 · years)
    // forge-lint: disable-next-line(unsafe-typecast)
    int256 internal constant ADJUSTMENT_SPEED = int256(100e18 / SECONDS_PER_YEAR);
    uint256 internal constant INITIAL_RATE_AT_TARGET = 0.08e18 / SECONDS_PER_YEAR;
    uint256 internal constant MIN_RATE_AT_TARGET = 0.01e18 / SECONDS_PER_YEAR;
    /// @notice Caps every borrow rate at 4 · 37.5% = 150% a year
    uint256 internal constant MAX_RATE_AT_TARGET = 0.375e18 / SECONDS_PER_YEAR;
    /// @dev e^4 > MAX / MIN, so a larger exponent hits a bound anyway; the clamp keeps expWad far from its revert
    int256 internal constant MAX_EXPONENT = 4e18;
    /// @notice Most one accrual compounds: e^15 ≈ 3.3 million times the debt, ten years at 150%. It keeps an
    ///         accrual after any idle time from reverting; past it, the excess interest is not charged
    uint256 internal constant MAX_GROWTH_EXPONENT = 15e18;
    /// @dev Within ±0.05, e^x − 1 sums its Taylor series at 1e36 (per-block accruals, exact); past it, expWad's unit
    ///      in 1e18 is under 2e-17 of the result
    int256 internal constant SERIES_LIMIT = 0.05e18;

    /// @notice A new market's borrow index: a principal of 1 owes 1
    uint128 internal constant INITIAL_BORROW_INDEX = 1e27;
    /// @notice 3.4e11 times the first one: 17 years at the 150% cap
    uint128 internal constant MAX_BORROW_INDEX = type(uint128).max;

    uint256 internal constant VIRTUAL_SHARES = 1e6;
    uint256 internal constant VIRTUAL_ASSETS = 1;

    /// @notice Lender shares for `assets`, rounded down
    function toShares(uint256 assets, uint256 totalAssets, uint256 totalShares) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDiv(assets, totalShares + VIRTUAL_SHARES, totalAssets + VIRTUAL_ASSETS);
    }

    /// @notice What lender `shares` are worth, rounded down
    function toAssets(uint256 shares, uint256 totalAssets, uint256 totalShares) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDiv(shares, totalAssets + VIRTUAL_ASSETS, totalShares + VIRTUAL_SHARES);
    }

    /// @notice What `principal` owes at `borrowIndex`
    function toDebt(uint256 principal, uint256 borrowIndex, Rounding rounding) internal pure returns (uint256) {
        return rounding == Rounding.Up
            ? FixedPointMathLib.fullMulDivUp(principal, borrowIndex, RAY)
            : FixedPointMathLib.fullMulDiv(principal, borrowIndex, RAY);
    }

    /// @notice The principal that owes `assets` at `borrowIndex`
    function toPrincipal(uint256 assets, uint256 borrowIndex, Rounding rounding) internal pure returns (uint256) {
        return rounding == Rounding.Up
            ? FixedPointMathLib.fullMulDivUp(assets, RAY, borrowIndex)
            : FixedPointMathLib.fullMulDiv(assets, RAY, borrowIndex);
    }

    /// @notice What the market is owed; rounded down, so never more than its debts sum to
    function totalBorrowAssets(State memory market) internal pure returns (uint256) {
        return toDebt(market.totalBorrowPrincipal, market.borrowIndex, Rounding.Down);
    }

    function cash(State memory market) internal pure returns (uint256) {
        return market.totalSupplyAssets - totalBorrowAssets(market);
    }

    /// @notice 1e18 = 100%
    function utilization(State memory market) internal pure returns (uint256) {
        if (market.totalSupplyAssets == 0) return 0;
        return FixedPointMathLib.fullMulDiv(totalBorrowAssets(market), WAD, market.totalSupplyAssets);
    }

    /// @notice Borrow rate now, per second (1e18 = 100%), for a market accrued to now
    function borrowRate(State memory market) internal pure returns (uint256) {
        return curve(market.rateAtTarget, utilizationError(utilization(market)));
    }

    /// @notice Distance from the target, signed WAD: −1e18 at 0% utilization, 0 at the target, 1e18 at 100%
    function utilizationError(uint256 util) internal pure returns (int256) {
        int256 norm = util > TARGET_UTILIZATION ? WAD_INT - TARGET_UTILIZATION_INT : TARGET_UTILIZATION_INT;
        return (util.toInt256() - TARGET_UTILIZATION_INT) * WAD_INT / norm;
    }

    /// @notice The rate the curve gives at `err` around `rateAtTarget`
    function curve(uint256 rateAtTarget, int256 err) internal pure returns (uint256) {
        int256 coefficient = err < 0 ? WAD_INT - WAD_INT * WAD_INT / CURVE_STEEPNESS : CURVE_STEEPNESS - WAD_INT;
        return ((coefficient * err / WAD_INT + WAD_INT) * rateAtTarget.toInt256() / WAD_INT).toUint256();
    }

    /**
     *  @notice The borrow rate integrated over a period of `elapsed` seconds that starts at `util` and `rateAtTarget`
     *  @dev The rate at target follows r(t) = clamp(r₀ · e^(speed · t), MIN, MAX), and the curve is linear in it, so
     *       the period's integral is the curve applied to ∫ r dt, taken exactly (`rateAtTargetArea`)
     *  @return integral ∫ borrow rate dt over the period, WAD (0.04e18 = a year at 4%), rounded down
     *  @return endRateAtTarget The rate at target at the end of the period
     */
    function adaptiveRate(uint256 rateAtTarget, uint256 util, uint256 elapsed)
        internal
        pure
        returns (uint256 integral, uint256 endRateAtTarget)
    {
        int256 err = utilizationError(util);
        int256 speed = ADJUSTMENT_SPEED * err / WAD_INT;
        // forge-lint: disable-next-line(divide-before-multiply)
        int256 linearAdaptation = speed * elapsed.toInt256();
        if (linearAdaptation == 0) return (curve(rateAtTarget * elapsed, err), rateAtTarget);

        endRateAtTarget = adaptedRateAtTarget(rateAtTarget, linearAdaptation);
        integral = curve(rateAtTargetArea(rateAtTarget, speed, linearAdaptation, endRateAtTarget, elapsed), err);
    }

    /// @notice `rateAtTarget · e^linearAdaptation`, within [MIN_RATE_AT_TARGET, MAX_RATE_AT_TARGET]
    function adaptedRateAtTarget(uint256 rateAtTarget, int256 linearAdaptation) internal pure returns (uint256) {
        int256 x = linearAdaptation > MAX_EXPONENT
            ? MAX_EXPONENT
            : linearAdaptation < -MAX_EXPONENT ? -MAX_EXPONENT : linearAdaptation;
        return _clampRateAtTarget(rateAtTarget * FixedPointMathLib.expWad(x).toUint256() / WAD);
    }

    function _clampRateAtTarget(uint256 rate) private pure returns (uint256) {
        if (rate < MIN_RATE_AT_TARGET) return MIN_RATE_AT_TARGET;
        if (rate > MAX_RATE_AT_TARGET) return MAX_RATE_AT_TARGET;
        return rate;
    }

    /**
     *  @notice ∫ r dt over the period, r(t) = clamp(r₀ · e^(speed · t)), in rate · seconds (WAD): rounded down, or
     *          within a wei (lnWad's) when it reaches a bound
     *  @dev Unclamped through the period, r₀ (e^(speed · T) − 1) / speed. Reaching the bound B at
     *       τ = ln(B / r₀) / speed < T, B (T − τ) + (B − r₀) / speed. It reaches B when the end rate at target is at
     *       B or the exponent passes MAX_EXPONENT (> ln(MAX / MIN)). A start outside the bounds (never stored)
     *       integrates from the bound it is past
     */
    function rateAtTargetArea(
        uint256 rateAtTarget,
        int256 speed,
        int256 linearAdaptation,
        uint256 endRateAtTarget,
        uint256 elapsed
    ) internal pure returns (uint256) {
        uint256 start = _clampRateAtTarget(rateAtTarget);
        uint256 bound = speed > 0 ? MAX_RATE_AT_TARGET : MIN_RATE_AT_TARGET;
        if (start == bound) return bound * elapsed;
        if (endRateAtTarget != bound && linearAdaptation <= MAX_EXPONENT && linearAdaptation >= -MAX_EXPONENT) {
            int256 growth = expMinusOne(linearAdaptation);
            return FixedPointMathLib.fullMulDiv(
                start, (growth > 0 ? growth : -growth).toUint256(), (speed > 0 ? speed : -speed).toUint256() * WAD
            );
        }
        // B · T − [B · ln(B / r₀) − (B − r₀)] / speed, the bracket ≥ 0 on either side
        int256 ramp = bound.toInt256() * FixedPointMathLib.lnWad((bound * WAD / start).toInt256())
            - (bound.toInt256() - start.toInt256()) * WAD_INT;
        return ((bound * elapsed).toInt256() - ramp / speed).toUint256();
    }

    /// @notice e^x − 1 in 1e36: a Taylor series within ±SERIES_LIMIT (each term rounded toward zero), expWad past it
    function expMinusOne(int256 x) internal pure returns (int256 sum) {
        if (x > SERIES_LIMIT || x < -SERIES_LIMIT) return (FixedPointMathLib.expWad(x) - WAD_INT) * WAD_INT;
        // |x| ≤ 0.05e18 keeps every term under 5e34 and the sum under 5.2e34: nothing overflows
        unchecked {
            int256 term = x * WAD_INT;
            for (int256 n = 2; term != 0; ++n) {
                sum += term;
                term = term * x / (n * WAD_INT);
            }
        }
    }

    /// @notice Per second
    function supplyRate(State memory market, uint256 borrowRatePerSecond) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDiv(
            FixedPointMathLib.fullMulDiv(borrowRatePerSecond, utilization(market), WAD),
            WAD - market.reserveFactorWad,
            WAD
        );
    }

    /**
     *  @notice Grows the borrow index by e^∫rate since the last accrual, rounded down: the interest is what the
     *          market is owed after, less before. An empty market's rate at target doesn't move (no demand to read).
     *          `reserveAssets` is the reserve's cut of `interest`, minted as shares by `reserveShares`
     */
    /// @dev Writes the accrued state into `market`, a memory copy: callers store it or read from it
    function accrue(State memory market) internal view returns (uint256 interest, uint256 reserveAssets) {
        uint256 elapsed = block.timestamp - market.lastAccrual;
        if (elapsed == 0) return (0, 0);
        market.lastAccrual = block.timestamp.toUint64();
        if (market.totalSupplyAssets == 0) return (0, 0);
        (uint256 integral, uint256 endRateAtTarget) = adaptiveRate(market.rateAtTarget, utilization(market), elapsed);
        market.rateAtTarget = endRateAtTarget.toUint64();
        if (market.totalBorrowPrincipal == 0) return (0, 0);

        uint256 owed = totalBorrowAssets(market);
        uint256 exponent = integral < MAX_GROWTH_EXPONENT ? integral : MAX_GROWTH_EXPONENT;
        uint256 grown = market.borrowIndex
            + FixedPointMathLib.fullMulDiv(market.borrowIndex, expMinusOne(exponent.toInt256()).toUint256(), WAD * WAD);
        // At its ceiling the index stops and no more interest is charged: an accrual never reverts on it
        market.borrowIndex = FixedPointMathLib.min(grown, MAX_BORROW_INDEX).toUint128();

        interest = totalBorrowAssets(market) - owed;
        if (interest == 0) return (0, 0);
        market.totalSupplyAssets = (interest + market.totalSupplyAssets).toUint128();

        reserveAssets = FixedPointMathLib.fullMulDiv(interest, market.reserveFactorWad, WAD);
    }

    /// @notice Lender shares for `reserveAssets` of the interest `accrue` just booked into `market`, priced before
    ///         them; rounded down
    function reserveShares(State memory market, uint256 reserveAssets, uint256 totalSupplyShares)
        internal
        pure
        returns (uint256)
    {
        if (reserveAssets == 0) return 0;
        return toShares(reserveAssets, market.totalSupplyAssets - reserveAssets, totalSupplyShares);
    }
}
