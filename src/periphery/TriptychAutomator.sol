// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ITriptychAdapter} from "../interfaces/ITriptychAdapter.sol";
import {ITriptychAdapterViews} from "../interfaces/ITriptychAdapterViews.sol";
import {ITriptychAutomator} from "../interfaces/ITriptychAutomator.sol";
import {ITriptychMarketManager} from "../interfaces/ITriptychMarketManager.sol";
import {ITriptychOracle} from "../interfaces/ITriptychOracle.sol";
import {ITriptychPositionManager} from "../interfaces/ITriptychPositionManager.sol";
import {IUnlockCallback} from "../interfaces/callback/IUnlockCallback.sol";
import {WAD} from "../libraries/Constants.sol";
import {RangeAmounts} from "../libraries/RangeAmounts.sol";
import {Currency} from "../types/Currency.sol";
import {HealthResult} from "../types/HealthResult.sol";
import {PRICE_SCALE} from "../types/Price.sol";
import {TriptychBaseRouter} from "./TriptychBaseRouter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

/**
 *  @title  TriptychAutomator
 *  @author Triptych
 *  @notice Range-trigger close and auto-compound orders. Owners place them and make the automator their ERC-6909
 *          operator; keepers execute them for a capped fee, choosing swap routes on the deployment's router.
 */
contract TriptychAutomator is ITriptychAutomator, IUnlockCallback {
    using SafeTransferLib for address;
    using SafeCastLib for uint256;

    uint256 internal constant BPS = 10_000;

    /// @notice Max keeper share of the compounded fees
    uint16 public constant MAX_COMPOUND_FEE_BPS = 500;

    /// @notice Keeper share of the compounded fees when an order sets 0
    uint16 public constant DEFAULT_COMPOUND_FEE_BPS = 100;

    /// @notice Max slippage an owner can accept: on a triggered close, and the pool's distance from the oracle when
    ///         compounding
    uint16 public constant MAX_SLIPPAGE_BPS = 1_000;

    Order[] internal _orders;

    /// @inheritdoc ITriptychAutomator
    address public immutable override positionManager;

    /// @inheritdoc ITriptychAutomator
    address public immutable override marketManager;

    /// @inheritdoc ITriptychAutomator
    address public immutable override oracle;

    /// @inheritdoc ITriptychAutomator
    address public immutable override router;

    address internal immutable _adapter;

    /// @inheritdoc ITriptychAutomator
    uint16 public immutable override maxKeeperFeeBps;

    bool internal transient _entered;
    /// @dev The owner of the order being closed, while its lock runs: the lock callback acts for it alone, never for an
    ///      account read from data
    address internal transient _closing;

    constructor(address positionManager_, address router_, uint16 maxKeeperFeeBps_) {
        if (address(TriptychBaseRouter(payable(router_)).positionManager()) != positionManager_) {
            revert WrongRouter();
        }
        positionManager = positionManager_;
        marketManager = address(ITriptychPositionManager(positionManager_).marketManager());
        oracle = ITriptychPositionManager(positionManager_).oracle();
        _adapter = TriptychBaseRouter(payable(router_)).adapter();
        router = router_;
        if (maxKeeperFeeBps_ > BPS) revert FeeTooHigh();
        maxKeeperFeeBps = maxKeeperFeeBps_;
    }

    modifier nonReentrant() {
        if (_entered) revert Reentrant();
        _entered = true;
        _;
        _entered = false;
    }

    /// @inheritdoc ITriptychAutomator
    function getOrder(uint256 orderId) external view override returns (Order memory) {
        return _orders[orderId];
    }

    /// @inheritdoc ITriptychAutomator
    function ordersLength() external view override returns (uint256) {
        return _orders.length;
    }

    /// @inheritdoc ITriptychAutomator
    function canExecute(uint256 orderId) public view override returns (bool) {
        if (orderId >= _orders.length) return false;
        Order memory o = _orders[orderId];
        ITriptychPositionManager c = ITriptychPositionManager(positionManager);
        // forge-lint: disable-next-line(incorrect-strict-equality)
        if (!o.active || c.balanceOf(o.owner, o.id) == 0 || !c.isOperator(o.owner, address(this))) return false;

        if (o.kind == OrderType.AutoCompound) {
            // forge-lint: disable-next-line(block-timestamp)
            if (block.timestamp < uint256(o.lastExecuted) + o.interval) return false;
            (uint256 fee0, uint256 fee1) = ITriptychAdapterViews(_adapter).feesOwed(o.owner, o.id);
            return fee0 > 0 || fee1 > 0;
        }

        uint256 price = ITriptychOracle(oracle).priceUsd(Currency.wrap(o.priceToken));
        return (o.lowerPriceWad != 0 && price <= o.lowerPriceWad) || (o.upperPriceWad != 0 && price >= o.upperPriceWad);
    }

    /// @inheritdoc ITriptychAutomator
    function placeOrder(Order calldata order) external override returns (uint256 orderId) {
        if (order.owner != msg.sender) revert NotOwner();
        // The router's adapter is the one this automator reads positions through
        if (ITriptychPositionManager(positionManager).adapterOf(order.id) != _adapter) revert InvalidOrder();
        if (order.kind == OrderType.RangeTrigger) {
            if (order.keeperFeeBps > maxKeeperFeeBps) revert FeeTooHigh();
            if (
                order.priceToken == address(0) || (order.lowerPriceWad == 0 && order.upperPriceWad == 0)
                    || (order.upperPriceWad != 0 && order.lowerPriceWad >= order.upperPriceWad)
                    || order.maxSlippageBps > MAX_SLIPPAGE_BPS
            ) revert InvalidOrder();
        } else {
            if (order.keeperFeeBps > MAX_COMPOUND_FEE_BPS) revert FeeTooHigh();
            if (order.maxSlippageBps == 0 || order.maxSlippageBps > MAX_SLIPPAGE_BPS) {
                revert InvalidOrder();
            }
        }

        Order memory o = order;
        if (o.kind == OrderType.AutoCompound && o.keeperFeeBps == 0) o.keeperFeeBps = DEFAULT_COMPOUND_FEE_BPS;
        o.active = true;
        o.lastExecuted = 0;
        orderId = _orders.length;
        _orders.push(o);
        emit OrderPlaced(orderId, o.owner, o.id, o.kind);
    }

    /// @inheritdoc ITriptychAutomator
    function cancelOrder(uint256 orderId) external override {
        Order storage o = _orders[orderId];
        if (o.owner != msg.sender) revert NotOwner();
        o.active = false;
        emit OrderCancelled(orderId);
    }

    /// @inheritdoc ITriptychAutomator
    function execute(uint256 orderId, SwapParam[] calldata swaps) external override nonReentrant {
        if (!canExecute(orderId)) revert NotExecutable(orderId);
        Order memory o = _orders[orderId];

        if (o.kind == OrderType.AutoCompound) {
            _orders[orderId].lastExecuted = block.timestamp.toUint64();
            _compound(orderId, o);
        } else {
            _orders[orderId].active = false;
            _close(orderId, o, swaps);
        }
    }

    /// @inheritdoc IUnlockCallback
    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        address owner = _closing;
        if (msg.sender != positionManager || owner == address(0)) revert NotPositionManager();
        (uint256 id, address[] memory tokens, SwapParam[] memory swaps) =
            abi.decode(data, (uint256, address[], SwapParam[]));

        ITriptychPositionManager(positionManager)
            .redeem(owner, id, ITriptychPositionManager(positionManager).balanceOf(owner, id), address(this), "");
        _swap(swaps, tokens);
        for (uint256 i = 2; i < tokens.length; ++i) {
            address asset = tokens[i];
            uint256 balance = asset.balanceOf(address(this));
            if (balance == 0) continue;
            _approveMax(asset, marketManager, balance);
            ITriptychMarketManager(marketManager).repay(owner, id, Currency.wrap(asset), balance);
        }
        if (ITriptychMarketManager(marketManager).hasDebt(owner, id)) revert DebtNotRepaid();
        return "";
    }

    function _close(uint256 orderId, Order memory o, SwapParam[] calldata swaps) private {
        HealthResult memory h = ITriptychPositionManager(positionManager).health(o.owner, o.id);
        uint256 equityUsd = h.collateralUsdWad > h.debtUsdWad ? h.collateralUsdWad - h.debtUsdWad : 0;

        (address token0, address token1) = _tokens(o.id);
        (Currency debt0,, Currency debt1,) = ITriptychMarketManager(marketManager).debts(o.owner, o.id);
        uint256 debtCount = debt0.isAddressZero() ? 0 : (debt1.isAddressZero() ? 1 : 2);
        address[] memory tokens = new address[](debtCount + 2);
        (tokens[0], tokens[1]) = (token0, token1);
        if (debtCount > 0) tokens[2] = Currency.unwrap(debt0);
        if (debtCount > 1) tokens[3] = Currency.unwrap(debt1);
        _closing = o.owner;
        ITriptychPositionManager(positionManager).unlock(abi.encode(o.id, tokens, swaps));
        _closing = address(0);

        uint256 receivedUsd;
        uint256 keeperFeeUsd;
        for (uint256 i; i < tokens.length; ++i) {
            if (_seen(tokens, i)) continue;
            (uint256 value, uint256 fee) = _split(tokens[i], o.owner, o.keeperFeeBps);
            receivedUsd += value;
            keeperFeeUsd += fee;
        }

        uint256 minUsd = FixedPointMathLib.fullMulDiv(equityUsd, BPS - o.maxSlippageBps, BPS);
        if (receivedUsd < minUsd) revert Slippage(receivedUsd, minUsd);

        emit PositionClosed(orderId, msg.sender, receivedUsd, keeperFeeUsd);
    }

    function _compound(uint256 orderId, Order memory o) private {
        ITriptychPositionManager c = ITriptychPositionManager(positionManager);
        (address token0, address token1) = _tokens(o.id);
        _checkPoolPrice(o.id, token0, token1, o.maxSlippageBps);
        (uint256 fee0, uint256 fee1) = ITriptychAdapter(_adapter).collectFees(o.owner, o.id, address(this));

        uint256 keeper0 = fee0 * o.keeperFeeBps / BPS;
        uint256 keeper1 = fee1 * o.keeperFeeBps / BPS;
        if (keeper0 > 0) token0.safeTransfer(msg.sender, keeper0);
        if (keeper1 > 0) token1.safeTransfer(msg.sender, keeper1);

        uint256 unitsAdded;
        if (fee0 - keeper0 > 0) token0.safeTransfer(_adapter, fee0 - keeper0);
        if (fee1 - keeper1 > 0) token1.safeTransfer(_adapter, fee1 - keeper1);
        if (fee0 - keeper0 > 0 || fee1 - keeper1 > 0) {
            (unitsAdded,,) = c.increaseLiquidity(o.owner, o.id, address(this), "");
        }
        // The keeper is paid for liquidity added, never for fees that all came back
        if (unitsAdded == 0) revert NothingCompounded(o.id);

        _sweep(token0, o.owner);
        _sweep(token1, o.owner);

        emit Compounded(orderId, msg.sender, unitsAdded, keeper0, keeper1);
    }

    function _checkPoolPrice(uint256 id, address token0, address token1, uint16 maxDeviationBps) private view {
        (uint256 price0, uint256 price1) =
            ITriptychOracle(oracle).pricesOf(Currency.wrap(token0), Currency.wrap(token1));
        uint256 oracleSqrt = RangeAmounts.sqrtPriceX96FromRatio(price0, price1);

        uint256 ratio =
            FixedPointMathLib.fullMulDiv(ITriptychAdapterViews(_adapter).poolSqrtPriceX96(id), WAD, oracleSqrt);
        uint256 priceRatio = FixedPointMathLib.fullMulDiv(ratio, ratio, WAD);
        uint256 deviation = priceRatio > WAD ? priceRatio - WAD : WAD - priceRatio;
        if (deviation > maxDeviationBps * WAD / BPS) {
            revert PoolPriceOff(id);
        }
    }

    function _split(address token, address owner, uint16 keeperFeeBps)
        private
        returns (uint256 valueUsd, uint256 keeperFeeUsd)
    {
        uint256 balance = token.balanceOf(address(this));
        if (balance == 0) return (0, 0);
        uint256 fee = balance * keeperFeeBps / BPS;
        if (fee > 0) token.safeTransfer(msg.sender, fee);
        token.safeTransfer(owner, balance - fee);

        uint256 price = ITriptychOracle(oracle).priceOf(Currency.wrap(token));
        valueUsd = FixedPointMathLib.fullMulDiv(balance, price, PRICE_SCALE);
        keeperFeeUsd = FixedPointMathLib.fullMulDiv(fee, price, PRICE_SCALE);
    }

    function _swap(SwapParam[] memory swaps, address[] memory tokens) private {
        for (uint256 i; i < swaps.length; ++i) {
            SwapParam memory s = swaps[i];
            if (s.tokenIn == s.tokenOut || !_contains(tokens, s.tokenOut)) revert InvalidSwap();
            uint256 amount = s.amountIn == type(uint256).max ? s.tokenIn.balanceOf(address(this)) : s.amountIn;
            if (amount == 0) continue;
            _approveMax(s.tokenIn, router, amount);
            TriptychBaseRouter(payable(router)).swap(s.tokenIn, s.tokenOut, amount, 0, s.route);
        }
    }

    function _approveMax(address token, address spender, uint256 amount) private {
        if (IERC20(token).allowance(address(this), spender) < amount) {
            token.safeApproveWithRetry(spender, type(uint256).max);
        }
    }

    function _contains(address[] memory tokens, address token) private pure returns (bool) {
        for (uint256 i; i < tokens.length; ++i) {
            if (tokens[i] == token) return true;
        }
        return false;
    }

    function _sweep(address token, address to) private {
        uint256 balance = token.balanceOf(address(this));
        if (balance > 0) token.safeTransfer(to, balance);
    }

    function _seen(address[] memory tokens, uint256 i) private pure returns (bool) {
        for (uint256 j; j < i; ++j) {
            if (tokens[j] == tokens[i]) return true;
        }
        return false;
    }

    function _tokens(uint256 id) private view returns (address token0, address token1) {
        return ITriptychAdapter(_adapter).tokens(id);
    }
}
