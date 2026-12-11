// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {ITriptychPositionManager} from "../interfaces/ITriptychPositionManager.sol";
import {ACTION_OPEN} from "../libraries/Constants.sol";
import {Currency} from "../types/Currency.sol";
import {HealthResult} from "../types/HealthResult.sol";
import {TriptychCore} from "./TriptychCore.sol";
import {IERC6909} from "@openzeppelin/contracts/interfaces/IERC6909.sol";
import {ERC6909} from "@openzeppelin/contracts/token/ERC6909/ERC6909.sol";

import {CurrencyDelta} from "../libraries/CurrencyDelta.sol";
import {HealthLogic} from "../libraries/HealthLogic.sol";
import {LiquidationLogic} from "../libraries/LiquidationLogic.sol";
import {LockLogic} from "../libraries/LockLogic.sol";
import {Market, Rounding} from "../libraries/Market.sol";
import {NonzeroDeltaCount} from "../libraries/NonzeroDeltaCount.sol";
import {PositionId} from "../libraries/PositionId.sol";

import {ITriptychAdapter} from "../interfaces/ITriptychAdapter.sol";
import {ITriptychFactory} from "../interfaces/ITriptychFactory.sol";
import {ITriptychMarketManager} from "../interfaces/ITriptychMarketManager.sol";
import {ITriptychRiskConfig} from "../interfaces/ITriptychRiskConfig.sol";
import {IUnlockCallback} from "../interfaces/callback/IUnlockCallback.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

/**
 *  @title  TriptychPositionManager
 *  @author Triptych
 *  @notice Borrower-facing core of a Triptych deployment, managing LP collateral positions across registered adapters.
 *          - Positions: Each opened DEX position is represented as a non-transferable ERC-6909 token ID whose units
 *            mirror the adapter's liquidity (`totalSupply(id) == adapterOf(id).units(id)`).
 *          - Borrowing & health: Positions borrow from the paired `TriptychMarketManager`. Health is checked after
 *            borrows, redemptions, and at the end of `unlock()` using the adapter's holdings at the oracle spot price
 *            and four stress-test price corners.
 *          - Flash locks & liquidations: `unlock()` defers health checks and debt settlement until the callback ends,
 *            enabling atomic leveraged opens, deleveraging, and capital-free liquidations (`liquidate` / `settle`).
 */
contract TriptychPositionManager is ITriptychPositionManager, TriptychCore {
    using SafeCastLib for uint256;
    using PositionId for uint256;

    /*  ================================================
                             STATE
        ================================================  */

    /// @inheritdoc ITriptychPositionManager
    uint256 public override adaptersLength;

    /// @inheritdoc ITriptychPositionManager
    mapping(uint256 index => address) public override adapterAt;

    /// @dev Adapter index + 1 (0 means the adapter is not registered in this deployment)
    mapping(address adapter => uint256) internal _adapterNumber;

    /// @dev Sequential position counter per adapter index; position IDs are packed as `(adapterIndex, 1..N)`
    mapping(uint256 adapterIndex => uint256) internal _positionCount;

    /// @dev Active `unlock()` caller (address(0) outside a lock); only the active locker may call `liquidate` or `settle`
    address internal transient _locker;

    /*  ================================================
                          CONSTRUCTOR
        ================================================  */

    constructor() TriptychCore("Triptych Position Manager") {}

    /*  ================================================
                            ADAPTERS
        ================================================  */

    /// @inheritdoc ITriptychPositionManager
    function addAdapter(address adapter) external override returns (uint256 index) {
        if (msg.sender != factory) revert NotFactory();
        if (_adapterNumber[adapter] != 0) revert AdapterAlreadyAdded(adapter);

        index = adaptersLength;
        if (index == PositionId.MAX_ADAPTERS) revert TooManyAdapters();
        adaptersLength = index + 1;
        adapterAt[index] = adapter;
        _adapterNumber[adapter] = index + 1;

        emit AdapterAdded(index, adapter);
    }

    /*  ================================================
                            ERC-6909
        ================================================  */

    /// @notice Always reverts: position units are non-transferable
    function transfer(address, uint256, uint256) public pure override(ERC6909, IERC6909) returns (bool) {
        revert NonTransferable();
    }

    /// @notice Always reverts: position units are non-transferable
    function transferFrom(address, address, uint256, uint256) public pure override(ERC6909, IERC6909) returns (bool) {
        revert NonTransferable();
    }

    /// @notice Always reverts: position units have no ERC-6909 allowances (use `setOperator` to delegate management)
    function approve(address, uint256, uint256) public pure override(ERC6909, IERC6909) returns (bool) {
        revert NonTransferable();
    }

    /*  ================================================
                           MODIFIERS
        ================================================  */

    /// @dev Allows only `account` itself or an approved ERC-6909 operator for `account`
    modifier onlyAuthorized(address account) {
        _requireAuthorized(account);
        _;
    }

    /// @dev Allows only the active `unlock()` callback caller
    modifier onlyLocker() {
        _requireLocker();
        _;
    }

    /*  ================================================
                            DEPOSITS
        ================================================  */

    /// @inheritdoc ITriptychPositionManager
    function open(address adapter, address to, address refundTo, bytes calldata data)
        external
        override
        nonReentrant
        returns (uint256 id, uint256 units, address token0, address token1, uint256 used0, uint256 used1)
    {
        uint256 index = _indexOf(adapter);
        _requireNotPaused(adapter, ACTION_OPEN);

        id = PositionId.toId(index, ++_positionCount[index]);
        (units, token0, token1, used0, used1) = ITriptychAdapter(adapter).deposit(id, to, refundTo, data);
        if (units == 0) revert ZeroAmount();
        ITriptychRiskConfig(riskConfig).requireListed(Currency.wrap(token0), Currency.wrap(token1));

        _mint(to, id, units);

        emit Open(to, id, units, used0, used1, token0, token1);
    }

    /// @inheritdoc ITriptychPositionManager
    function increaseLiquidity(address account, uint256 id, address refundTo, bytes calldata data)
        external
        override
        nonReentrant
        onlyAuthorized(account)
        returns (uint256 unitsAdded, uint256 used0, uint256 used1)
    {
        // Restrict to existing holders: guarantees `id` is already opened and avoids minting onto a stale fee checkpoint
        uint256 balance = balanceOf(account, id);
        if (balance == 0) revert NotAHolder(account, id);

        (unitsAdded, used0, used1) =
            ITriptychAdapter(adapterOf(id)).increaseLiquidity(id, account, balance, refundTo, data);
        if (unitsAdded == 0) return (0, 0, 0);

        _mint(account, id, unitsAdded);

        emit IncreaseLiquidity(account, id, unitsAdded, used0, used1);
    }

    /// @inheritdoc ITriptychPositionManager
    function redeem(address account, uint256 id, uint256 units, address to, bytes calldata data)
        external
        override
        nonReentrant
        onlyAuthorized(account)
        returns (uint256 amount0, uint256 amount1)
    {
        if (units == 0) revert ZeroAmount();

        uint256 balance = balanceOf(account, id);
        if (units > balance) revert InsufficientUnits();

        _burn(account, id, units);

        (amount0, amount1) = ITriptychAdapter(adapterOf(id)).decreaseLiquidity(id, units, account, balance, to, data);

        _requireHealthyOrDefer(account, id);

        emit Redeem(account, id, to, units, amount0, amount1);
    }

    /*  ================================================
                              DEBT
        ================================================  */

    /// @inheritdoc ITriptychPositionManager
    function borrow(address account, uint256 id, Currency asset, uint256 assets, address to)
        external
        override
        nonReentrant
        onlyAuthorized(account)
        returns (uint256 principal)
    {
        address adapter = adapterOf(id);
        if (adapter == address(0) || id.number() == 0) revert PositionNotFound(id);
        if (_isOpened(id)) {
            // Position already exists: verify both underlying pool tokens are still listed as collateral
            (address token0, address token1) = ITriptychAdapter(adapter).tokens(id);
            ITriptychRiskConfig(riskConfig).requireListed(Currency.wrap(token0), Currency.wrap(token1));
        } else if (_locker == address(0)) {
            // Borrowing against a not-yet-opened ID is only allowed inside `unlock()` (e.g., leveraged open or flash borrow)
            revert PositionNotFound(id);
        }
        principal = marketManager().borrow(adapter, account, id, asset, assets, to);

        _requireHealthyOrDefer(account, id);
    }

    /*  ================================================
                     LOCK AND LIQUIDATIONS
        ================================================  */

    /// @inheritdoc ITriptychPositionManager
    function unlock(bytes calldata data) external override returns (bytes memory result) {
        if (_locker != address(0)) revert AlreadyUnlocked();
        if (_reentrancyGuardEntered()) revert ReentrancyGuardReentrantCall();
        _locker = msg.sender;
        LockLogic.start();

        result = IUnlockCallback(msg.sender).unlockCallback(data);

        _runDeferredChecks();

        _locker = address(0);
    }

    /// @inheritdoc ITriptychPositionManager
    function liquidate(address borrower, uint256 id, Currency asset, uint256 maxRepayAssets, address receiver)
        external
        override
        nonReentrant
        onlyLocker
        returns (uint256 seizedUnits, uint256 repaid, uint256 fee)
    {
        // Disallow liquidating a position that already has a deferred health check pending in this lock
        if (LockLogic.isDeferred(borrower, id)) revert CheckPending(borrower, id);

        _requirePosition(id);

        // An offer under the whole debt buys whole units of principal: what it buys of them, rounded down, prices the
        // seize; the market then clears that principal and charges what it owes, rounded up, at most a wei more and
        // never over the offer. One worth under a unit is 0 and reverts, so no seize leaves the debt as it was. An
        // offer of the whole debt or more is left as it is
        if (maxRepayAssets < marketManager().debtOf(borrower, id, asset)) {
            uint256 index = marketManager().borrowIndex(asset);
            maxRepayAssets =
                Market.toDebt(Market.toPrincipal(maxRepayAssets, index, Rounding.Down), index, Rounding.Down);
        }

        uint256 repayAssets;
        (seizedUnits, repayAssets, fee) = LiquidationLogic.liquidate(
            _modules(id),
            borrower,
            id,
            asset,
            maxRepayAssets,
            balanceOf(borrower, id),
            totalSupply(id),
            LockLogic.isLiquidated(borrower, id)
        );
        LockLogic.markLiquidated(borrower, id);

        // Record debt reduction immediately and debit the locker's transient delta; `unlock()` requires `settle()` to
        // cover `repaid + fee` before the lock exits (seized units may be redeemed inside the callback to fund it)
        repaid = marketManager().repayFor(borrower, id, asset, repayAssets, fee);
        _accountDelta(asset, -(repaid + fee).toInt256());

        _seizeMove(borrower, id, receiver, seizedUnits);

        emit Liquidate(borrower, id, asset, receiver, seizedUnits, repaid, fee);

        // If the borrower's last collateral unit was seized and debt remains, socialize the bad debt immediately
        if (balanceOf(borrower, id) == 0 && marketManager().hasDebt(borrower, id)) {
            marketManager().writeOff(borrower, id);
        }
    }

    /// @inheritdoc ITriptychPositionManager
    function settle(Currency asset, uint256 assets) external override nonReentrant onlyLocker {
        if (assets == 0) return;

        _accountDelta(asset, assets.toInt256());

        marketManager().collectRepayment(msg.sender, asset, assets);
    }

    /// @inheritdoc ITriptychPositionManager
    function resolveBadDebt(address borrower, uint256 id) external override nonReentrant {
        if (_locker != address(0)) revert AlreadyUnlocked();
        if (!marketManager().hasDebt(borrower, id)) revert NoDebt();

        uint256 units = balanceOf(borrower, id);
        if (units != 0) {
            // Only write off when remaining collateral has zero oracle value; sweep any dust units to protocol reserves
            if (HealthLogic.collateralValue(_modules(id), id, units, totalSupply(id)) != 0) {
                revert CollateralRemaining();
            }

            _seizeMove(borrower, id, ITriptychFactory(factory).protocolReserves(), units);
        }
        marketManager().writeOff(borrower, id);
    }

    /*  ================================================
                             VIEWS
        ================================================  */

    /// @inheritdoc ITriptychPositionManager
    function marketManager() public view override returns (ITriptychMarketManager) {
        return ITriptychMarketManager(_counterpart);
    }

    /// @inheritdoc ITriptychPositionManager
    function adapterOf(uint256 id) public view override returns (address) {
        return adapterAt[id.adapterIndex()];
    }

    /// @inheritdoc ITriptychPositionManager
    function nextPositionId(address adapter) external view override returns (uint256) {
        uint256 index = _indexOf(adapter);
        return PositionId.toId(index, _positionCount[index] + 1);
    }

    /// @inheritdoc ITriptychPositionManager
    function health(address account, uint256 id) public view override returns (HealthResult memory) {
        _requirePosition(id);
        return
            HealthLogic.evaluate(
                HealthLogic.position(_modules(id), account, id, balanceOf(account, id), totalSupply(id))
            );
    }

    /*  ================================================
                            INTERNAL
        ================================================  */

    /// @dev Bundles the external module addresses needed to evaluate health or liquidation for position `id`
    function _modules(uint256 id) internal view returns (HealthLogic.Modules memory) {
        return HealthLogic.Modules({
            oracle: oracle, riskConfig: riskConfig, marketManager: address(marketManager()), adapter: adapterOf(id)
        });
    }

    /// @dev Returns the 0-based adapter index, reverting if `adapter` is not registered
    function _indexOf(address adapter) internal view returns (uint256) {
        uint256 number = _adapterNumber[adapter];
        if (number == 0) revert UnknownAdapter(adapter);
        return number - 1;
    }

    /// @dev True if `id` has been opened via `open()` (non-zero sequence number within its adapter's count)
    function _isOpened(uint256 id) internal view returns (bool) {
        uint256 count = id.number();
        return count != 0 && count <= _positionCount[id.adapterIndex()];
    }

    function _requireAuthorized(address account) internal view {
        if (msg.sender != account && !isOperator(account, msg.sender)) revert Unauthorized();
    }

    function _requireLocker() internal view {
        if (_locker == address(0) || msg.sender != _locker) revert NotLocker();
    }

    function _requirePosition(uint256 id) internal view {
        if (!_isOpened(id)) revert PositionNotFound(id);
    }

    /// @dev Enforces solvency for `(account, id)`. Positions with zero debt pass immediately (allowing flash borrows
    ///      that are repaid within the same `unlock()` without ever opening a position)
    function _requireHealthy(address account, uint256 id) internal view {
        (Currency asset0, uint256 amount0, Currency asset1, uint256 amount1) = marketManager().debts(account, id);
        if (asset0.isAddressZero()) return;

        _requirePosition(id);

        HealthLogic.requireHealthy(
            _modules(id), id, balanceOf(account, id), totalSupply(id), asset0, amount0, asset1, amount1
        );
    }

    /// @dev Checks health immediately outside a lock, or queues `(account, id)` for verification when `unlock()` ends
    function _requireHealthyOrDefer(address account, uint256 id) internal {
        if (_locker != address(0)) LockLogic.defer(account, id);
        else _requireHealthy(account, id);
    }

    /// @dev Updates the locker's transient settlement delta for `asset`: `liquidate` debits it negative and `settle`
    ///      credits it back toward zero (overpaying past zero reverts)
    function _accountDelta(Currency asset, int256 delta) internal {
        if (delta == 0) return;

        (int256 previous, int256 next) = CurrencyDelta.applyDelta(asset, delta);
        if (next > 0) revert MoreThanUnsettled();

        if (next == 0) NonzeroDeltaCount.decrement();
        else if (previous == 0) NonzeroDeltaCount.increment();
    }

    /// @dev Finalizes `unlock()`: requires all liquidation deltas to be settled and every deferred position to be healthy
    function _runDeferredChecks() internal {
        if (NonzeroDeltaCount.read() != 0) revert CurrencyNotSettled();

        uint256 n = LockLogic.deferredCount();
        if (n == 0) return;

        for (uint256 i; i < n; ++i) {
            (address account, uint256 id) = LockLogic.deferredAt(i);
            _requireHealthy(account, id);
        }
        LockLogic.clearDeferred();
    }

    /// @dev Transfers seized units from `from` to `to`, updating the adapter's fee/reward bookmarks first without
    ///      collecting tokens (so a paused token or active DEX lock cannot block liquidation)
    function _seizeMove(address from, uint256 id, address to, uint256 units) internal {
        ITriptychAdapter(adapterOf(id)).seize(id, from, to, balanceOf(to, id), units);
        _transfer(from, to, id, units);
    }
}
