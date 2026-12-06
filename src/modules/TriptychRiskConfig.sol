// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ITriptychFactory} from "../interfaces/ITriptychFactory.sol";
import {ITriptychOracle} from "../interfaces/ITriptychOracle.sol";
import {ITriptychRiskConfig} from "../interfaces/ITriptychRiskConfig.sol";
import {ACTION_BORROW, ACTION_OPEN, ACTION_SUPPLY, MIN_INCENTIVE, WAD} from "../libraries/Constants.sol";
import {Currency} from "../types/Currency.sol";
import {TokenRisk} from "../types/TokenRisk.sol";

/**
 *  @title  TriptychRiskConfig
 *  @author Triptych
 *  @notice Every risk parameter Triptych reads: a token's risk once for every DEX, the rest per DEX, keyed by its
 *          adapter (`dex`), but the supply pause, per set. The admin is the TriptychFactory admin; the guardian can
 *          only pause supply, borrow and open. A token's σ and liquidation penalty, once set, can only go down, and
 *          the penalty stays at least MIN_INCENTIVE. Everything else can move both ways.
 */
contract TriptychRiskConfig is ITriptychRiskConfig {
    uint256 internal constant MAX_SIGMA = 3e18;
    uint256 internal constant MAX_PENALTY = 1.25e18;
    uint256 internal constant MAX_BORROW_FEE = 0.002e18;
    uint256 internal constant MAX_FEE_CUT = 0.05e18;
    uint256 internal constant MAX_LIQUIDATION_FEE = 0.2e18;
    uint64 internal constant DEFAULT_LIQUIDATION_FEE = 0.1e18;

    /// @dev One slot: a borrow reads its fee and its pause together
    struct Dex {
        uint64 borrowFeeWad;
        uint64 feeCutWad;
        uint64 liquidationFeeWad;
        bool added;
        bool borrowPaused;
        bool openPaused;
    }

    mapping(address dex => Dex) internal _dex;
    mapping(address positionManager => bool) internal _supplyPaused;
    mapping(Currency token => TokenRisk) internal _tokenRisk;

    /// @inheritdoc ITriptychRiskConfig
    address public immutable override factory;

    constructor(address factory_) {
        factory = factory_;
    }

    modifier onlyAdmin() {
        if (msg.sender != ITriptychFactory(factory).admin()) revert NotAdmin();
        _;
    }

    modifier onlyDex(address dex) {
        if (!_dex[dex].added) revert UnknownDex(dex);
        _;
    }

    /// @inheritdoc ITriptychRiskConfig
    function isDex(address dex) external view override returns (bool) {
        return _dex[dex].added;
    }

    /// @inheritdoc ITriptychRiskConfig
    function tokenRisk(Currency token) external view override returns (TokenRisk memory) {
        return _tokenRisk[token];
    }

    /// @inheritdoc ITriptychRiskConfig
    function pairRisk(Currency token0, Currency token1)
        external
        view
        override
        returns (uint256 sigma0Wad, uint256 sigma1Wad, uint256 penaltyWad)
    {
        TokenRisk storage risk0 = _tokenRisk[token0];
        TokenRisk storage risk1 = _tokenRisk[token1];
        (sigma0Wad, sigma1Wad) = (risk0.sigmaWad, risk1.sigmaWad);
        (uint256 penalty0, uint256 penalty1) = (risk0.penaltyWad, risk1.penaltyWad);
        penaltyWad = penalty0 > penalty1 ? penalty0 : penalty1;
    }

    /// @inheritdoc ITriptychRiskConfig
    function requireListed(Currency token0, Currency token1) external view override {
        if (!_tokenRisk[token0].collateralEnabled) revert CollateralNotEnabled(token0);
        if (!_tokenRisk[token1].collateralEnabled) revert CollateralNotEnabled(token1);
    }

    /// @inheritdoc ITriptychRiskConfig
    function borrowFeeWad(address dex) external view override returns (uint64) {
        return _dex[dex].borrowFeeWad;
    }

    /// @inheritdoc ITriptychRiskConfig
    function borrowTerms(address dex) external view override returns (bool paused, uint64 feeWad) {
        Dex storage d = _dex[dex];
        return (d.borrowPaused, d.borrowFeeWad);
    }

    /// @inheritdoc ITriptychRiskConfig
    function feeCut(address dex) external view override returns (uint64 cutWad, address to) {
        return (_dex[dex].feeCutWad, ITriptychFactory(factory).protocolReserves());
    }

    /// @inheritdoc ITriptychRiskConfig
    function liquidationFeeWad(address dex) external view override returns (uint64) {
        return _dex[dex].liquidationFeeWad;
    }

    /// @inheritdoc ITriptychRiskConfig
    function isPaused(address target, bytes32 action) external view override returns (bool) {
        if (action == ACTION_SUPPLY) return _supplyPaused[target];
        Dex storage d = _dex[target];
        if (action == ACTION_BORROW) return d.borrowPaused;
        return action == ACTION_OPEN && d.openPaused;
    }

    /// @inheritdoc ITriptychRiskConfig
    function addDex(address dex) external override {
        if (msg.sender != factory) revert NotFactory();
        if (_dex[dex].added) revert DexAlreadyAdded(dex);
        _dex[dex].added = true;
        _dex[dex].liquidationFeeWad = DEFAULT_LIQUIDATION_FEE;
        emit DexAdded(dex);
        emit LiquidationFeeSet(dex, DEFAULT_LIQUIDATION_FEE);
    }

    /// @inheritdoc ITriptychRiskConfig
    function setTokenRisk(Currency token, uint64 sigmaWad, uint64 penaltyWad, bool collateralEnabled)
        external
        override
        onlyAdmin
    {
        if (sigmaWad < WAD || sigmaWad > MAX_SIGMA) revert InvalidSigma();
        if (penaltyWad < MIN_INCENTIVE || penaltyWad > MAX_PENALTY) revert InvalidPenalty();
        TokenRisk memory current = _tokenRisk[token];
        if (current.sigmaWad != 0 && (sigmaWad > current.sigmaWad || penaltyWad > current.penaltyWad)) {
            revert OnlyInBorrowersFavor();
        }
        _tokenRisk[token] = TokenRisk({
            sigmaWad: sigmaWad, penaltyWad: penaltyWad, collateralEnabled: collateralEnabled, liquid: current.liquid
        });
        emit TokenRiskSet(token, sigmaWad, penaltyWad, collateralEnabled);
    }

    /// @inheritdoc ITriptychRiskConfig
    function setLiquid(Currency token) external override onlyAdmin {
        TokenRisk storage risk = _tokenRisk[token];
        ITriptychOracle oracle = ITriptychOracle(ITriptychFactory(factory).oracle());
        // Pausable is set once with a token's first feed: replacing the feed keeps it
        (address aggregator,,) = oracle.feedOf(token);
        if (risk.sigmaWad == 0 || aggregator == address(0) || oracle.isPausable(token)) {
            revert CannotBeLiquid(token);
        }
        risk.liquid = true;
        emit LiquidSet(token);
    }

    /// @inheritdoc ITriptychRiskConfig
    function setBorrowFee(address dex, uint64 borrowFeeWad_) external override onlyAdmin onlyDex(dex) {
        if (borrowFeeWad_ > MAX_BORROW_FEE) revert InvalidBorrowFee();
        _dex[dex].borrowFeeWad = borrowFeeWad_;
        emit BorrowFeeSet(dex, borrowFeeWad_);
    }

    /// @inheritdoc ITriptychRiskConfig
    function setFeeCut(address dex, uint64 feeCutWad) external override onlyAdmin onlyDex(dex) {
        if (feeCutWad > MAX_FEE_CUT) revert InvalidFeeCut();
        _dex[dex].feeCutWad = feeCutWad;
        emit FeeCutSet(dex, feeCutWad);
    }

    /// @inheritdoc ITriptychRiskConfig
    function setLiquidationFee(address dex, uint64 liquidationFeeWad_) external override onlyAdmin onlyDex(dex) {
        if (liquidationFeeWad_ > MAX_LIQUIDATION_FEE) revert InvalidLiquidationFee();
        _dex[dex].liquidationFeeWad = liquidationFeeWad_;
        emit LiquidationFeeSet(dex, liquidationFeeWad_);
    }

    /// @inheritdoc ITriptychRiskConfig
    function setPaused(address target, bytes32 action, bool paused) external override {
        ITriptychFactory triptychFactory = ITriptychFactory(factory);
        if (msg.sender != triptychFactory.guardian() && msg.sender != triptychFactory.admin()) {
            revert NotGuardian();
        }
        if (action == ACTION_SUPPLY) {
            if (!triptychFactory.isPositionManager(target)) revert UnknownSet(target);
            _supplyPaused[target] = paused;
        } else {
            Dex storage d = _dex[target];
            if (!d.added) revert UnknownDex(target);
            if (action == ACTION_BORROW) d.borrowPaused = paused;
            else if (action == ACTION_OPEN) d.openPaused = paused;
            else revert InvalidAction();
        }
        emit PauseSet(target, action, paused);
    }
}
