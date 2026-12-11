// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {ITriptychMarketManager} from "../interfaces/ITriptychMarketManager.sol";
import {ITriptychPositionManager} from "../interfaces/ITriptychPositionManager.sol";
import {ACTION_BORROW, ACTION_SUPPLY, MAX_MARKETS} from "../libraries/Constants.sol";
import {Market, Rounding} from "../libraries/Market.sol";
import {Currency, CurrencyLibrary} from "../types/Currency.sol";
import {TriptychCore} from "./TriptychCore.sol";

import {BorrowLogic, MarketManagerState} from "../libraries/BorrowLogic.sol";
import {DebtLanes} from "../libraries/DebtLanes.sol";
import {DebtLane} from "../types/DebtLane.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

import {ITriptychFactory} from "../interfaces/ITriptychFactory.sol";
import {ITriptychOracle} from "../interfaces/ITriptychOracle.sol";
import {ITriptychRiskConfig} from "../interfaces/ITriptychRiskConfig.sol";
import {IERC6909TokenSupply} from "@openzeppelin/contracts/interfaces/IERC6909.sol";
import {ERC6909TokenSupply} from "@openzeppelin/contracts/token/ERC6909/extensions/ERC6909TokenSupply.sol";

/**
 *  @title  TriptychMarketManager
 *  @author Triptych
 *  @notice Lender-facing core of a Triptych deployment, managing per-asset lending markets and borrower debt.
 *          - Lending markets: Each listed asset has one ERC-6909 share token (`id = asset.toId()`) that accrues borrow
 *            interest (net of the market's reserve factor) for suppliers.
 *          - Debt accounting: Tracks per-(account, lpId) debt lanes for positions managed by the paired
 *            `TriptychPositionManager`.
 *          - Access control: Anyone can supply, withdraw, or repay debt; only the paired `TriptychPositionManager` can
 *            originate borrows, settle liquidation repayments, or write off bad debt.
 */
contract TriptychMarketManager is ITriptychMarketManager, TriptychCore {
    using Market for Market.State;
    using SafeCastLib for uint256;

    /*  ================================================
                             STATE
        ================================================  */

    /// @dev Upper bound on a market's reserve factor (50% of accrued borrow interest)
    uint256 internal constant MAX_RESERVE_FACTOR = 0.5e18;

    /// @dev Default reserve factor assigned to newly created markets (20%); adjustable via `setReserveFactor`
    uint64 internal constant INITIAL_RESERVE_FACTOR = 0.2e18;

    /// @dev Packed storage struct holding all lending markets, market list, and per-(account, lpId) debt lanes
    MarketManagerState internal $;

    /*  ================================================
                          CONSTRUCTOR
        ================================================  */

    constructor() TriptychCore("Triptych Market Manager") {}

    /*  ================================================
                           MODIFIERS
        ================================================  */

    /// @dev Restricts calls to the factory admin
    modifier onlyAdmin() {
        if (msg.sender != ITriptychFactory(factory).admin()) revert NotAdmin();
        _;
    }

    /// @dev Restricts calls to the paired `TriptychPositionManager`
    modifier onlyPositionManager() {
        if (msg.sender != address(positionManager())) revert NotPositionManager();
        _;
    }

    /*  ================================================
                            DEPOSITS
        ================================================  */

    /// @inheritdoc ITriptychMarketManager
    function supply(Currency asset, uint256 assets, address to)
        external
        override
        nonReentrant
        returns (uint256 shares)
    {
        _requireNotPaused(_counterpart, ACTION_SUPPLY);
        if (assets == 0) revert ZeroAmount();

        Market.State storage market = _accrue(asset);

        uint256 id = asset.toId();
        shares = Market.toShares(assets, market.totalSupplyAssets, totalSupply(id));
        if (shares == 0) revert ZeroAmount();

        _pullExact(asset, msg.sender, assets);

        market.totalSupplyAssets += assets.toUint128();
        _mint(to, id, shares);

        emit Supply(to, asset, assets, shares);
    }

    /// @inheritdoc ITriptychMarketManager
    function redeem(Currency asset, uint256 shares, address receiver, address owner)
        external
        override
        nonReentrant
        returns (uint256 assets)
    {
        if (shares == 0) revert ZeroAmount();

        uint256 id = asset.toId();
        if (msg.sender != owner && !isOperator(owner, msg.sender)) _spendAllowance(owner, msg.sender, id, shares);

        Market.State storage market = _accrue(asset);
        assets = Market.toAssets(shares, market.totalSupplyAssets, totalSupply(id));
        if (assets == 0) revert ZeroAmount();
        if (assets > market.totalSupplyAssets - BorrowLogic.totalBorrowAssets(market)) {
            revert InsufficientCash(asset);
        }

        _burn(owner, id, shares);

        market.totalSupplyAssets -= assets.toUint128();

        asset.transfer(receiver, assets);

        emit Redeem(receiver, owner, asset, assets, shares);
    }

    /*  ================================================
                              DEBT
        ================================================  */

    /// @inheritdoc ITriptychMarketManager
    function accrueInterest(Currency asset) external override nonReentrant {
        _accrue(asset);
    }

    /// @inheritdoc ITriptychMarketManager
    function mintReserves(Currency asset) external override nonReentrant returns (uint256 shares) {
        Market.State storage market = $.markets[asset];
        if (!market.exists) return 0;
        shares = market.pendingReserveShares;
        if (shares == 0) return 0;
        market.pendingReserveShares = 0;
        _mintReserves(asset.toId(), shares);
    }

    /// @inheritdoc ITriptychMarketManager
    function repay(address account, uint256 id, Currency asset, uint256 assets)
        external
        override
        nonReentrant
        returns (uint256 repaid)
    {
        (, repaid) = _bookRepay(account, id, asset, assets);
        _pullExact(asset, msg.sender, repaid);
    }

    /// @inheritdoc ITriptychMarketManager
    function borrow(address adapter, address account, uint256 id, Currency asset, uint256 assets, address to)
        external
        override
        nonReentrant
        onlyPositionManager
        returns (uint256 principal)
    {
        (bool paused, uint256 feeWad) = ITriptychRiskConfig(riskConfig).borrowTerms(adapter);
        if (paused) revert Paused(ACTION_BORROW);
        if (assets == 0) revert ZeroAmount();
        Market.State storage market = _accrue(asset);

        uint256 fee = BorrowLogic.borrowFee(assets, feeWad);
        uint256 lender = asset.toId();
        uint256 feeShares;
        (principal, feeShares) = BorrowLogic.addDebt($, market, asset, account, id, assets, fee, totalSupply(lender));
        if (feeShares > 0) _bookReserves(market, lender, feeShares);

        asset.transfer(to, assets);

        emit Borrow(account, id, asset, to, assets, principal, fee, feeShares);
    }

    /*  ================================================
                     LOCK AND LIQUIDATIONS
        ================================================  */

    /// @inheritdoc ITriptychMarketManager
    function repayFor(address account, uint256 id, Currency asset, uint256 assets, uint256 fee)
        external
        override
        nonReentrant
        onlyPositionManager
        returns (uint256 repaid)
    {
        // Book repayment first (tokens are pulled later via `collectRepayment` when the locker settles)
        Market.State storage market = _accrue(asset);
        uint256 principal;
        (repaid, principal) = BorrowLogic.liquidationRepayAmounts($, market, account, id, assets);
        BorrowLogic.repay($, market, account, id, repaid, principal);
        emit Repay(account, id, asset, repaid, principal);
        if (fee > 0) {
            // Credit the protocol's liquidation fee as pending reserve shares backed by the settled fee tokens
            uint256 lender = asset.toId();
            uint256 feeShares = Market.toShares(fee, market.totalSupplyAssets, totalSupply(lender));
            market.totalSupplyAssets += fee.toUint128();
            if (feeShares > 0) _bookReserves(market, lender, feeShares);
        }
    }

    /// @inheritdoc ITriptychMarketManager
    function collectRepayment(address payer, Currency asset, uint256 assets)
        external
        override
        nonReentrant
        onlyPositionManager
    {
        _pullExact(asset, payer, assets);
    }

    /// @inheritdoc ITriptychMarketManager
    function writeOff(address account, uint256 id) external override nonReentrant onlyPositionManager {
        (DebtLane l0, DebtLane l1) = DebtLanes.parse($.debts[account][id]);
        if (l0.isEmpty()) revert NoDebt();
        // Clear lane 1 before lane 0: removing lane 0 shifts lane 1 down into slot 0
        if (!l1.isEmpty()) _writeOff($.marketList[l1.marketIndex()], account, id);
        _writeOff($.marketList[l0.marketIndex()], account, id);
    }

    /*  ================================================
                            MARKETS
        ================================================  */

    /// @inheritdoc ITriptychMarketManager
    function createMarket(Currency asset) external override {
        if ($.markets[asset].exists) revert MarketAlreadyExists(asset);
        if ($.marketCount == MAX_MARKETS) revert TooManyMarkets();

        (address aggregator,,) = ITriptychOracle(oracle).feedOf(asset);
        if (aggregator == address(0)) revert NoOracleFeed(asset);

        uint8 index = $.marketCount.toUint8();
        $.markets[asset] = Market.State({
            exists: true,
            index: index,
            totalSupplyAssets: 0,
            pendingReserveShares: 0,
            totalBorrowPrincipal: 0,
            borrowIndex: Market.INITIAL_BORROW_INDEX,
            lastAccrual: block.timestamp.toUint64(),
            reserveFactorWad: INITIAL_RESERVE_FACTOR,
            rateAtTarget: Market.INITIAL_RATE_AT_TARGET.toUint64()
        });
        $.marketList[index] = asset;
        ++$.marketCount;

        emit MarketCreated(asset, index, INITIAL_RESERVE_FACTOR);
    }

    /*  ================================================
                             ADMIN
        ================================================  */

    /// @inheritdoc ITriptychMarketManager
    function setReserveFactor(Currency asset, uint64 reserveFactorWad) external override nonReentrant onlyAdmin {
        if (reserveFactorWad > MAX_RESERVE_FACTOR) revert InvalidReserveFactor();
        Market.State storage market = _accrue(asset);
        market.reserveFactorWad = reserveFactorWad;
        emit MarketReserveFactorSet(asset, reserveFactorWad);
    }

    /*  ================================================
                             VIEWS
        ================================================  */

    /// @inheritdoc IERC6909TokenSupply
    /// @dev Includes unminted protocol reserve shares (`pendingReserveShares`) so every share-to-asset conversion
    ///      reflects the protocol's accrued cut without minting on every accrual
    function totalSupply(uint256 id) public view override(ERC6909TokenSupply, IERC6909TokenSupply) returns (uint256) {
        if (id > type(uint160).max) return 0;
        return super.totalSupply(id) + $.markets[CurrencyLibrary.fromId(id)].pendingReserveShares;
    }

    /// @inheritdoc ITriptychMarketManager
    function positionManager() public view override returns (ITriptychPositionManager) {
        return ITriptychPositionManager(_counterpart);
    }

    /// @inheritdoc ITriptychMarketManager
    function getMarket(Currency asset) external view override returns (Market.State memory) {
        return $.markets[asset];
    }

    /// @inheritdoc ITriptychMarketManager
    function borrowIndex(Currency asset) external view override returns (uint256) {
        Market.State memory market = $.markets[asset];
        if (!market.exists) revert MarketNotFound(asset);
        market.accrue();
        return market.borrowIndex;
    }

    /// @inheritdoc ITriptychMarketManager
    function marketAt(uint256 index) external view override returns (Currency) {
        if (index >= $.marketCount) revert IndexOutOfBounds(index);
        return $.marketList[index];
    }

    /// @inheritdoc ITriptychMarketManager
    function marketsLength() external view override returns (uint256) {
        return $.marketCount;
    }

    /// @inheritdoc ITriptychMarketManager
    function convertToAssets(Currency asset, uint256 shares) external view override returns (uint256) {
        (Market.State memory market, uint256 totalShares) = _expectedMarket(asset);
        return Market.toAssets(shares, market.totalSupplyAssets, totalShares);
    }

    /// @inheritdoc ITriptychMarketManager
    function convertToShares(Currency asset, uint256 assets) external view override returns (uint256) {
        (Market.State memory market, uint256 totalShares) = _expectedMarket(asset);
        return Market.toShares(assets, market.totalSupplyAssets, totalShares);
    }

    /// @inheritdoc ITriptychMarketManager
    function maxRedeem(Currency asset, address owner) external view override returns (uint256) {
        (Market.State memory market, uint256 totalShares) = _expectedMarket(asset);
        uint256 shares = balanceOf(owner, asset.toId());
        uint256 cash = market.cash();
        if (Market.toAssets(shares, market.totalSupplyAssets, totalShares) <= cash) return shares;
        return Market.toShares(cash, market.totalSupplyAssets, totalShares);
    }

    /// @inheritdoc ITriptychMarketManager
    function marketState(Currency asset)
        external
        view
        override
        returns (
            uint256 supplyAssets,
            uint256 borrowAssets,
            uint256 utilizationWad,
            uint256 borrowRateWad,
            uint256 supplyRateWad,
            uint256 rateAtTargetWad,
            uint256 borrowIndex
        )
    {
        (Market.State memory market,) = _expectedMarket(asset);
        supplyAssets = market.totalSupplyAssets;
        borrowAssets = market.totalBorrowAssets();
        utilizationWad = market.utilization();
        borrowRateWad = market.borrowRate();
        supplyRateWad = market.supplyRate(borrowRateWad);
        rateAtTargetWad = market.rateAtTarget;
        borrowIndex = market.borrowIndex;
    }

    /// @inheritdoc ITriptychMarketManager
    function debts(address account, uint256 id)
        external
        view
        override
        returns (Currency asset0, uint256 amount0, Currency asset1, uint256 amount1)
    {
        (DebtLane l0, DebtLane l1) = DebtLanes.parse($.debts[account][id]);
        if (l0.isEmpty()) return (CurrencyLibrary.ADDRESS_ZERO, 0, CurrencyLibrary.ADDRESS_ZERO, 0);

        asset0 = $.marketList[l0.marketIndex()];
        amount0 = _debtAssets(asset0, l0.principal());

        if (!l1.isEmpty()) {
            asset1 = $.marketList[l1.marketIndex()];
            amount1 = _debtAssets(asset1, l1.principal());
        }
    }

    /// @inheritdoc ITriptychMarketManager
    function debtOf(address account, uint256 id, Currency asset) external view override returns (uint256) {
        Market.State storage market = $.markets[asset];
        if (!market.exists) return 0;

        return _debtAssets(asset, BorrowLogic.principalOf($, market, account, id));
    }

    /// @inheritdoc ITriptychMarketManager
    function principalOf(address account, uint256 id, Currency asset) external view override returns (uint256) {
        Market.State storage market = $.markets[asset];
        if (!market.exists) return 0;

        return BorrowLogic.principalOf($, market, account, id);
    }

    /// @inheritdoc ITriptychMarketManager
    function hasDebt(address account, uint256 id) external view override returns (bool) {
        return DebtLanes.hasDebt($.debts[account][id]);
    }

    /*  ================================================
                            INTERNAL
        ================================================  */

    /// @dev Accrues interest for `asset` up to `block.timestamp`, updates storage, and books protocol reserve shares.
    ///      Copies into memory so the same `Market.accrue` routine is shared with read-only views
    function _accrue(Currency asset) internal returns (Market.State storage market) {
        market = $.markets[asset];
        if (!market.exists) revert MarketNotFound(asset);
        if (market.lastAccrual == block.timestamp) return market;

        Market.State memory accrued = market;
        (uint256 interest, uint256 reserveAssets) = accrued.accrue();
        $.markets[asset] = accrued;
        if (interest == 0) return market;

        uint256 id = asset.toId();
        uint256 reserveShares = accrued.reserveShares(reserveAssets, totalSupply(id));
        if (reserveShares > 0) _bookReserves(market, id, reserveShares);

        emit AccrueInterest(asset, interest, reserveShares, accrued.totalBorrowAssets(), accrued.rateAtTarget);
    }

    /// @dev Accrues interest and reduces `(account, id)`'s debt in `asset` without transferring tokens
    function _bookRepay(address account, uint256 id, Currency asset, uint256 assets)
        internal
        returns (Market.State storage market, uint256 repaid)
    {
        market = _accrue(asset);
        uint256 principal;
        (repaid, principal) = BorrowLogic.repayAmounts($, market, account, id, assets);
        BorrowLogic.repay($, market, account, id, repaid, principal);

        emit Repay(account, id, asset, repaid, principal);
    }

    /// @dev Zeroes `(account, id)`'s remaining debt in `asset` and socializes the loss across `totalSupplyAssets`
    function _writeOff(Currency asset, address account, uint256 id) internal {
        Market.State storage market = _accrue(asset);
        uint256 principal = BorrowLogic.principalOf($, market, account, id);
        uint256 loss = BorrowLogic.reduceDebt($, market, account, id, principal);
        market.totalSupplyAssets = loss > market.totalSupplyAssets ? 0 : market.totalSupplyAssets - loss.toUint128();

        emit BadDebt(account, id, asset, loss);
    }

    /// @dev Converts `principal` into current debt assets (including unaccrued interest to `block.timestamp`), rounded up
    function _debtAssets(Currency asset, uint256 principal) internal view returns (uint256) {
        if (principal == 0) return 0;
        Market.State storage market = $.markets[asset];
        if (market.lastAccrual == block.timestamp) return Market.toDebt(principal, market.borrowIndex, Rounding.Up);

        Market.State memory accrued = market;
        accrued.accrue();
        return Market.toDebt(principal, accrued.borrowIndex, Rounding.Up);
    }

    /// @dev Simulates interest accrual up to `block.timestamp` in memory, returning the updated market and total shares
    function _expectedMarket(Currency asset) internal view returns (Market.State memory market, uint256 totalShares) {
        market = $.markets[asset];
        if (!market.exists) revert MarketNotFound(asset);

        totalShares = totalSupply(asset.toId());
        (, uint256 reserveAssets) = market.accrue();
        totalShares += market.reserveShares(reserveAssets, totalShares);
    }

    /// @dev Accumulates protocol reserve shares in `pendingReserveShares` (deferred until `mintReserves`), flushing
    ///      immediately if the uint112 accumulator would overflow
    function _bookReserves(Market.State storage market, uint256 id, uint256 shares) internal {
        uint256 pending = market.pendingReserveShares + shares;
        if (pending > type(uint112).max) {
            market.pendingReserveShares = 0;
            _mintReserves(id, pending);
            return;
        }
        market.pendingReserveShares = pending.toUint112();
    }

    /// @dev Mints protocol reserve ERC-6909 shares to the factory's `protocolReserves` recipient
    function _mintReserves(uint256 id, uint256 shares) internal {
        _mint(ITriptychFactory(factory).protocolReserves(), id, shares);
    }

    /// @dev Pulls `assets` from `from` and verifies the exact balance increase, rejecting fee-on-transfer tokens
    function _pullExact(Currency asset, address from, uint256 assets) internal {
        uint256 before = asset.balanceOfSelf();
        // forge-lint: disable-next-line(arbitrary-send-erc20)
        asset.transferFrom(from, address(this), assets);
        if (asset.balanceOfSelf() - before < assets) revert UnsupportedToken(asset);
    }
}
