// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Currency} from "../types/Currency.sol";
import {TokenRisk} from "../types/TokenRisk.sol";

/**
 *  @title  ITriptychRiskConfig
 *  @notice Every risk parameter Triptych reads, for every DEX, in one contract created by TriptychFactory. A token's risk
 *          (σ, penalty, collateral, liquid) is one setting for every DEX, as its price and its market are; fees
 *          and the borrow and open pauses are per DEX, keyed by the DEX's adapter (`dex`); the supply pause
 *          is per set, keyed by its position manager. Admin (timelock) sets parameters; the guardian can only pause. Pauses
 *          never block repay, withdraw or liquidate.
 */
interface ITriptychRiskConfig {
    error NotAdmin();
    error NotGuardian();
    error NotFactory();
    error UnknownDex(address dex);
    error UnknownSet(address positionManager);
    error DexAlreadyAdded(address dex);
    error InvalidSigma();
    error InvalidPenalty();
    error InvalidBorrowFee();
    error InvalidFeeCut();
    error InvalidLiquidationFee();
    error InvalidAction();
    error OnlyInBorrowersFavor();
    error CannotBeLiquid(Currency token);
    error CollateralNotEnabled(Currency token);

    event DexAdded(address indexed dex);
    event TokenRiskSet(Currency indexed token, uint64 sigmaWad, uint64 penaltyWad, bool collateralEnabled);
    event LiquidSet(Currency indexed token);
    event BorrowFeeSet(address indexed dex, uint64 borrowFeeWad);
    event FeeCutSet(address indexed dex, uint64 feeCutWad);
    event LiquidationFeeSet(address indexed dex, uint64 liquidationFeeWad);
    event PauseSet(address indexed target, bytes32 indexed action, bool paused);

    function factory() external view returns (address);

    /// @notice Whether `dex` (an adapter) was added by the factory, with the default parameters
    function isDex(address dex) external view returns (bool);

    /// @notice σ, the liquidation penalty and whether `token` can be collateral, on every DEX (σ and the penalty also
    ///         apply to `token` as a debt)
    function tokenRisk(Currency token) external view returns (TokenRisk memory);

    /// @notice What every health check reads of a pair, in one call: its two tokens' σ and the pair's liquidation
    ///         penalty (the higher of the two tokens')
    function pairRisk(Currency token0, Currency token1)
        external
        view
        returns (uint256 sigma0Wad, uint256 sigma1Wad, uint256 penaltyWad);

    /// @notice Reverts unless a position of these two tokens can be opened or borrowed against: both enabled as
    ///         collateral. No list of pairs: any pool of two such tokens that the adapter takes
    function requireListed(Currency token0, Currency token1) external view;

    /// @notice Opening fee on every borrow on `dex` (1e18 = 100%), added to the debt and minted to the DAO as lender
    ///         shares
    function borrowFeeWad(address dex) external view returns (uint64);

    /// @notice `isPaused(dex, ACTION_BORROW)` and `borrowFeeWad(dex)`, in one call and one storage read
    function borrowTerms(address dex) external view returns (bool paused, uint64 feeWad);

    /**
     *  @notice The protocol's share of the LP fees and rewards `dex` pays holders (1e18 = 100%), and where it goes:
     *          the factory's `protocolReserves`. Taken by the adapter at
     *          payout, so a change applies to fees not yet collected
     */
    function feeCut(address dex) external view returns (uint64 cutWad, address to);

    /// @notice The protocol's share of the liquidation bonus on `dex` (1e18 = 100%), paid in the repaid asset and
    ///         booked to reserves as lender shares; zero when collateral is under 1.02x the debt or when the
    ///         liquidation writes debt off
    function liquidationFeeWad(address dex) external view returns (uint64);

    /// @notice Whether `action` is paused: BORROW and OPEN on a DEX (`target` its adapter), SUPPLY on a set (`target`
    ///         its position manager)
    function isPaused(address target, bytes32 action) external view returns (bool);

    /// @notice Factory only, as it deploys a set or adds an adapter to one. The DEX starts with a 10% liquidation fee
    function addDex(address dex) external;

    /// @notice Admin only, for every DEX. σ and the penalty, once set, can only go down; the penalty stays between
    ///         MIN_INCENTIVE (1.02) and 1.25
    function setTokenRisk(Currency token, uint64 sigmaWad, uint64 penaltyWad, bool collateralEnabled) external;

    /**
     *  @notice Admin only, set-only: `token` may be owed by a position outside its pair, on every DEX. Clearing it
     *          would fail every health check of a position owing it, so it can't be cleared. Never a token whose
     *          price can pause (a stock), and only once `token` has its risk set and its feed in the oracle
     */
    function setLiquid(Currency token) external;

    /// @notice Admin only. 0 (the default) to 0.20%
    function setBorrowFee(address dex, uint64 borrowFeeWad) external;

    /// @notice Admin only. 0 (the default) to 5%
    function setFeeCut(address dex, uint64 feeCutWad) external;

    /// @notice Admin only. 0 to 20% (10% when the DEX is added)
    function setLiquidationFee(address dex, uint64 liquidationFeeWad) external;

    /// @notice Guardian or admin. `target` as in `isPaused`
    function setPaused(address target, bytes32 action, bool paused) external;
}
