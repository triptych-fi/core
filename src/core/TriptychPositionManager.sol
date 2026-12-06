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
 *  @notice The borrowers' side of one Triptych deployment. Every DEX position opened through it is an ERC-6909 id whose
 *          non-transferable units borrow from the paired TriptychMarketManager. Health is enforced after risk-increasing
 *          actions, on redeem, at the end of `unlock()`, and in liquidations, by what the position's adapter says the
 *          units hold at the oracle's price and the four stress corners. Invariant: totalSupply(id) ==
 *          adapterOf(id).units(id).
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

    /// @dev An adapter's index plus one: 0 is not one of the set's
    mapping(address adapter => uint256) internal _adapterNumber;

    /// @dev The count of the last position each adapter opened: its ids count 1, 2, 3, … under its index
    mapping(uint256 adapterIndex => uint256) internal _positionCount;

    /// @dev Who called `unlock()`, zero outside a lock: only it liquidates and settles inside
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

    /// @notice Always reverts: units don't transfer
    function transfer(address, uint256, uint256) public pure override(ERC6909, IERC6909) returns (bool) {
        revert NonTransferable();
    }

    /// @notice Always reverts: units don't transfer
    function transferFrom(address, address, uint256, uint256) public pure override(ERC6909, IERC6909) returns (bool) {
        revert NonTransferable();
    }

    /// @notice Always reverts: units have no allowances. Operators (`setOperator`) still act for an account
    function approve(address, uint256, uint256) public pure override(ERC6909, IERC6909) returns (bool) {
        revert NonTransferable();
    }

    /*  ================================================
                           MODIFIERS
        ================================================  */

    modifier onlyAuthorized(address account) {
        _requireAuthorized(account);
        _;
    }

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
        // Holders only: units exist only for opened ids, and a non-holder's fee snapshot can be stale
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
            // An opened position: both its tokens must still be collateral
            (address token0, address token1) = ITriptychAdapter(adapter).tokens(id);
            ITriptychRiskConfig(riskConfig).requireListed(Currency.wrap(token0), Currency.wrap(token1));
        } else if (_locker == address(0)) {
            // Only inside a lock may it borrow for an id NOT opened yet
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
        if (LockLogic.isDeferred(borrower, id)) revert CheckPending(borrower, id);

        _requirePosition(id);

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

        // Owed until `settle` pays it: the seized units can fund it, and unlock() ends only once it's paid
        repaid = marketManager().repayFor(borrower, id, asset, repayAssets, fee);
        _accountDelta(asset, -(repaid + fee).toInt256());

        _seizeMove(borrower, id, receiver, seizedUnits);

        emit Liquidate(borrower, id, asset, receiver, seizedUnits, repaid, fee);

        // Taking the last unit leaves the rest of the debt with nothing behind it: written off now. A liquidation
        // that stops short leaves the loss waiting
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

    /// @dev What a health check of position `id` reads
    function _modules(uint256 id) internal view returns (HealthLogic.Modules memory) {
        return HealthLogic.Modules({
            oracle: oracle, riskConfig: riskConfig, marketManager: address(marketManager()), adapter: adapterOf(id)
        });
    }

    function _indexOf(address adapter) internal view returns (uint256) {
        uint256 number = _adapterNumber[adapter];
        if (number == 0) revert UnknownAdapter(adapter);
        return number - 1;
    }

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

    /// @dev No debt passes before the position check: a flash borrow repaid in its lock never opens one
    function _requireHealthy(address account, uint256 id) internal view {
        (Currency asset0, uint256 amount0, Currency asset1, uint256 amount1) = marketManager().debts(account, id);
        if (asset0.isAddressZero()) return;

        _requirePosition(id);

        HealthLogic.requireHealthy(
            _modules(id), id, balanceOf(account, id), totalSupply(id), asset0, amount0, asset1, amount1
        );
    }

    /// @dev Inside a lock the check waits for the lock's end
    function _requireHealthyOrDefer(address account, uint256 id) internal {
        if (_locker != address(0)) LockLogic.defer(account, id);
        else _requireHealthy(account, id);
    }

    /// @dev Adds `delta` to what the caller of `unlock` owes in `asset`: a liquidation's repayment and fee take it
    ///      below zero, `settle` pays it back, never past zero
    function _accountDelta(Currency asset, int256 delta) internal {
        if (delta == 0) return;

        (int256 previous, int256 next) = CurrencyDelta.applyDelta(asset, delta);
        if (next > 0) revert MoreThanUnsettled();

        if (next == 0) NonzeroDeltaCount.decrement();
        else if (previous == 0) NonzeroDeltaCount.increment();
    }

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

    /// @dev The adapter moves the seized units' fee bookmark first, reading only: a poke collects both pool tokens, so
    ///      a paused token or a call from inside the DEX's own lock would block the liquidation
    function _seizeMove(address from, uint256 id, address to, uint256 units) internal {
        ITriptychAdapter(adapterOf(id)).seize(id, from, to, balanceOf(to, id), units);
        _transfer(from, to, id, units);
    }
}
