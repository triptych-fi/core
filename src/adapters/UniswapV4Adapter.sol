// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ITriptychAdapter} from "../interfaces/ITriptychAdapter.sol";
import {ITriptychAdapterViews} from "../interfaces/ITriptychAdapterViews.sol";
import {ITriptychRangeAdapter, Shape} from "../interfaces/ITriptychRangeAdapter.sol";
import {RangeAmounts} from "../libraries/RangeAmounts.sol";
import {LiquidityAmounts} from "../libraries/uniswap/LiquidityAmounts.sol";
import {UniswapV4State} from "../libraries/uniswap/UniswapV4State.sol";
import {Holdings} from "../types/Holdings.sol";
import {PricePoints} from "../types/Price.sol";
import {HeldFeesAdapter} from "./HeldFeesAdapter.sol";
import {PoolRegistry} from "./PoolRegistry.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IWETH9} from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

/**
 *  @title  UniswapV4Adapter
 *  @author Triptych
 *  @notice Holds Uniswap v4 LP positions directly in the PoolManager, using `bytes32(lpId)` as each position's salt.
 *          - Deposits: `deposit` expects `abi.encode(MintData)`. Fund and call atomically. Any unreserved balance
 *            is available to the next deposit or increase, with unused tokens refunded to `refundTo`.
 *          - Native ETH: Pools with native ETH (`address(0)`) are wrapped/unwrapped automatically and exposed as WETH.
 *          - Fees: Uniswap v4 settles accrued fees on every liquidity modification, so this adapter inherits
 *            `HeldFeesAdapter` to custody and track them separately from deposit balances.
 *          - Hooks: Permissionlessly supports hookless pools and any hook whose address does not set the four blocked
 *            flags in `LIQUIDITY_FLAGS`. Add hooks can revert an add. A before-add hook must leave the mint costs
 *            unchanged. Removal and fee collection never invoke a hook.
 */
contract UniswapV4Adapter is HeldFeesAdapter, PoolRegistry, ITriptychRangeAdapter, IUnlockCallback {
    using SafeTransferLib for address;
    using SafeCast for uint256;
    using SafeCast for int128;

    /*  ================================================
                             TYPES
        ================================================  */

    /// @notice The permissions no pool's hook may have here: called before or after a removal (a fee collection is a
    ///         removal of zero), or taking a share of what an add or a removal moves
    uint160 public constant LIQUIDITY_FLAGS = Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG
        | Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG;

    /// @notice `liquidity`: exactly this much; 0: as much as the tokens sent make at the pool price
    struct MintData {
        PoolKey poolKey;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
    }

    /// @dev 1 storage slot
    struct Position {
        uint32 poolIndex;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
    }

    struct Pool {
        PoolKey key;
        bytes32 id;
    }

    error NotPoolManager();
    error MintAmountsChanged();

    /*  ================================================
                             STATE
        ================================================  */

    /// @notice Uniswap v4 PoolManager
    IPoolManager public immutable poolManager;

    /// @notice WETH, reported for native ETH
    address public immutable weth;

    mapping(uint256 lpId => Position) internal _positions;

    mapping(uint32 poolIndex => Pool) internal _pools;

    /*  ================================================
                          CONSTRUCTOR
        ================================================  */

    constructor(address positionManager_, address poolManager_, address weth_) HeldFeesAdapter(positionManager_) {
        poolManager = IPoolManager(poolManager_);
        weth = weth_;
    }

    /*  ================================================
                            DEPOSITS
        ================================================  */

    /// @inheritdoc ITriptychAdapter
    function deposit(uint256 lpId, address, address refundTo, bytes calldata data)
        external
        override
        onlyPositionManager
        returns (uint256 liquidity, address token0, address token1, uint256 used0, uint256 used1)
    {
        MintData memory d = abi.decode(data, (MintData));
        _checkPool(d.poolKey);
        Pool memory pool = Pool(d.poolKey, PoolId.unwrap(d.poolKey.toId()));
        (uint32 index, bool isNew) = _registerPool(pool.id);
        if (isNew) _pools[index] = pool;

        Position memory p = Position(index, d.tickLower, d.tickUpper, 0);
        (p.liquidity, used0, used1) = _add(lpId, p, pool, d.liquidity, refundTo);
        if (p.liquidity == 0) revert NoLiquidity();
        _positions[lpId] = p;
        liquidity = p.liquidity;
        (token0, token1) = _pairOf(pool.key);
    }

    /// @inheritdoc ITriptychAdapter
    function increaseLiquidity(uint256 lpId, address account, uint256 balance, address refundTo, bytes calldata data)
        external
        override
        onlyPositionManager
        returns (uint256 liquidityAdded, uint256 used0, uint256 used1)
    {
        Position memory p = _positions[lpId];
        (liquidityAdded, used0, used1) = _add(lpId, p, _pools[p.poolIndex], _exactLiquidity(data), refundTo);
        _checkpointHeld(account, lpId, balance);
        _positions[lpId].liquidity = p.liquidity + liquidityAdded.toUint128();
    }

    /// @inheritdoc ITriptychAdapter
    function decreaseLiquidity(
        uint256 lpId,
        uint256 liquidity,
        address account,
        uint256 balance,
        address to,
        bytes calldata
    ) external override onlyPositionManager returns (uint256 amount0, uint256 amount1) {
        Position memory p = _positions[lpId];
        PoolKey memory key = _pools[p.poolIndex].key;
        uint128 removed = liquidity.toUint128();
        BalanceDelta principal = _modify(lpId, p, key, -int256(uint256(removed)), to);
        (amount0, amount1) = (principal.amount0().toUint128(), principal.amount1().toUint128());
        if (key.currency0.isAddressZero() && amount0 > 0) weth.safeTransfer(to, amount0);
        _checkpointHeld(account, lpId, balance);
        _positions[lpId].liquidity = p.liquidity - removed;
        if (balance == liquidity) _payFeesOwed(account, lpId, account);
    }

    /*  ================================================
                           CALLBACKS
        ================================================  */

    /// @notice Native ETH taken from the PoolManager and from unwrapping WETH
    receive() external payable {}

    /// @notice Uniswap v4 unlock callback, from the PoolManager only
    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (PoolKey memory key, ModifyLiquidityParams memory params, address recipient) =
            abi.decode(data, (PoolKey, ModifyLiquidityParams, address));
        (BalanceDelta net, BalanceDelta accrued) = poolManager.modifyLiquidity(key, params, "");
        BalanceDelta principal = net - accrued;
        _settle(key.currency0, net.amount0(), principal.amount0(), recipient);
        _settle(key.currency1, net.amount1(), principal.amount1(), recipient);
        return abi.encode(principal, accrued);
    }

    /*  ================================================
                             VIEWS
        ================================================  */

    /// @notice A position with its pool
    function positions(uint256 lpId)
        external
        view
        returns (PoolKey memory poolKey, bytes32 id, int24 tickLower, int24 tickUpper, uint128 liquidity)
    {
        Position memory p = _positions[lpId];
        Pool storage pool = _pools[p.poolIndex];
        return (pool.key, pool.id, p.tickLower, p.tickUpper, p.liquidity);
    }

    /// @inheritdoc ITriptychAdapter
    function tokens(uint256 lpId) external view override returns (address, address) {
        return _tokens(lpId);
    }

    /// @inheritdoc ITriptychAdapter
    function amountsAt(uint256 lpId, uint256 accountUnits, uint256 totalUnits, PricePoints calldata points)
        external
        view
        override
        returns (Holdings memory)
    {
        Position memory p = _positions[lpId];
        return RangeAmounts.holdingsAt(
            TickMath.getSqrtPriceAtTick(p.tickLower),
            TickMath.getSqrtPriceAtTick(p.tickUpper),
            totalUnits == 0 ? 0 : accountUnits.toUint128(),
            points
        );
    }

    /// @inheritdoc ITriptychRangeAdapter
    function shape(uint256 lpId) public view override returns (Shape memory) {
        Position memory p = _positions[lpId];
        PoolKey storage key = _pools[p.poolIndex].key;
        return Shape({
            token0: _token(key.currency0),
            token1: Currency.unwrap(key.currency1),
            sqrtPaX96: TickMath.getSqrtPriceAtTick(p.tickLower),
            sqrtPbX96: TickMath.getSqrtPriceAtTick(p.tickUpper),
            liquidity: p.liquidity
        });
    }

    /// @inheritdoc ITriptychAdapterViews
    /// @dev Read from the PoolManager, not the adapter's own count
    function units(uint256 lpId) public view override returns (uint256) {
        Position memory p = _positions[lpId];
        if (p.poolIndex == 0) return 0;
        return UniswapV4State.positionLiquidity(
            poolManager, _pools[p.poolIndex].id, address(this), p.tickLower, p.tickUpper, bytes32(lpId)
        );
    }

    /// @inheritdoc ITriptychAdapterViews
    function poolId(uint256 lpId) external view override returns (bytes32) {
        return _pools[_positions[lpId].poolIndex].id;
    }

    /// @inheritdoc ITriptychAdapterViews
    function poolSqrtPriceX96(uint256 lpId) public view override returns (uint160 sqrtPriceX96) {
        sqrtPriceX96 = UniswapV4State.sqrtPriceX96(poolManager, _pools[_positions[lpId].poolIndex].id);
    }

    /// @inheritdoc ITriptychAdapterViews
    function quoteDeposit(bytes calldata data)
        external
        view
        override
        returns (address token0, address token1, uint256 amount0, uint256 amount1)
    {
        MintData memory d = abi.decode(data, (MintData));
        _checkPool(d.poolKey);
        if (d.liquidity == 0) revert NoExactDeposit();
        uint160 sqrtPriceX96 = UniswapV4State.sqrtPriceX96(poolManager, PoolId.unwrap(d.poolKey.toId()));
        (amount0, amount1) = LiquidityAmounts.mintAmountsAtTicks(sqrtPriceX96, d.tickLower, d.tickUpper, d.liquidity);
        (token0, token1) = _pairOf(d.poolKey);
    }

    /// @inheritdoc ITriptychAdapterViews
    function quoteIncrease(uint256 lpId, uint256 amount0Max, uint256 amount1Max)
        external
        view
        override
        returns (uint256 amount0, uint256 amount1, bytes memory data)
    {
        Position memory p = _positions[lpId];
        uint160 sqrtPriceX96 = UniswapV4State.sqrtPriceX96(poolManager, _pools[p.poolIndex].id);
        uint128 liquidity =
            LiquidityAmounts.liquidityAtTicks(sqrtPriceX96, p.tickLower, p.tickUpper, amount0Max, amount1Max);
        (amount0, amount1) = LiquidityAmounts.mintAmountsAtTicks(sqrtPriceX96, p.tickLower, p.tickUpper, liquidity);
        data = abi.encode(liquidity);
    }

    /*  ================================================
                            INTERNAL
        ================================================  */

    function _pendingFees(uint256 lpId) internal view override returns (uint256, uint256, uint256) {
        Position memory p = _positions[lpId];
        if (p.liquidity == 0) return (0, 0, 0);
        (uint256 inside0, uint256 inside1, uint256 last0, uint256 last1) = UniswapV4State.positionFees(
            poolManager, _pools[p.poolIndex].id, address(this), p.tickLower, p.tickUpper, bytes32(lpId)
        );
        // v4 fee growth wraps.
        unchecked {
            return (
                FullMath.mulDiv(inside0 - last0, p.liquidity, Q128),
                FullMath.mulDiv(inside1 - last1, p.liquidity, Q128),
                p.liquidity
            );
        }
    }

    function _collectPending(uint256 lpId) internal override {
        (uint256 pending0, uint256 pending1,) = _pendingFees(lpId);
        if (pending0 == 0 && pending1 == 0) return;
        Position memory p = _positions[lpId];
        _modify(lpId, p, _pools[p.poolIndex].key, 0, address(0));
    }

    function _add(uint256 lpId, Position memory p, Pool memory pool, uint128 exact, address refundTo)
        private
        returns (uint128 liquidity, uint256 used0, uint256 used1)
    {
        (address token0, address token1) = _pairOf(pool.key);
        uint256 amount0 = _sentIn(token0);
        uint256 amount1 = _sentIn(token1);
        bool checkMint = uint160(address(pool.key.hooks)) & Hooks.BEFORE_ADD_LIQUIDITY_FLAG != 0;
        uint160 price;
        if (exact == 0 || checkMint) price = UniswapV4State.sqrtPriceX96(poolManager, pool.id);
        liquidity =
            exact == 0 ? LiquidityAmounts.liquidityAtTicks(price, p.tickLower, p.tickUpper, amount0, amount1) : exact;

        if (liquidity > 0) {
            BalanceDelta principal = _modify(lpId, p, pool.key, int256(uint256(liquidity)), address(0));
            (used0, used1) = ((-principal.amount0()).toUint128(), (-principal.amount1()).toUint128());
            if (used0 > amount0 || used1 > amount1) revert Underfunded();
            // A hook can move the price before minting and restore it afterwards. Check principal, excluding fees.
            if (checkMint) {
                (uint256 quoted0, uint256 quoted1) =
                    LiquidityAmounts.mintAmountsAtTicks(price, p.tickLower, p.tickUpper, liquidity);
                if (used0 != quoted0 || used1 != quoted1) revert MintAmountsChanged();
            }
        }
        _sendPair(token0, token1, amount0 - used0, amount1 - used1, refundTo);
    }

    /// @dev v4 realizes fees on every change. Credit them over the liquidity before the change.
    function _modify(uint256 lpId, Position memory p, PoolKey memory key, int256 delta, address recipient)
        private
        returns (BalanceDelta principal)
    {
        ModifyLiquidityParams memory params = ModifyLiquidityParams(p.tickLower, p.tickUpper, delta, bytes32(lpId));
        BalanceDelta accrued;
        (principal, accrued) =
            abi.decode(poolManager.unlock(abi.encode(key, params, recipient)), (BalanceDelta, BalanceDelta));
        if (BalanceDelta.unwrap(accrued) != 0 && p.liquidity != 0) {
            (address token0, address token1) = _pairOf(key);
            _bookFees(lpId, token0, token1, accrued.amount0().toUint128(), accrued.amount1().toUint128(), p.liquidity);
        }
    }

    function _settle(Currency currency, int128 net, int128 principal, address recipient) private {
        // Only a removal has positive principal. Pay ERC-20s directly and wrap native proceeds before forwarding.
        if (principal > 0 && !currency.isAddressZero()) {
            poolManager.take(currency, recipient, principal.toUint128());
            net -= principal;
        }
        if (net < 0) {
            uint256 owed = (-net).toUint128();
            if (currency.isAddressZero()) {
                IWETH9(weth).withdraw(owed);
                poolManager.sync(currency);
                poolManager.settle{value: owed}();
            } else {
                poolManager.sync(currency);
                Currency.unwrap(currency).safeTransfer(address(poolManager), owed);
                poolManager.settle();
            }
        } else if (net > 0) {
            uint256 credit = net.toUint128();
            poolManager.take(currency, address(this), credit);
            // slither-disable-next-line arbitrary-send-eth
            if (currency.isAddressZero()) IWETH9(weth).deposit{value: credit}();
        }
    }

    function _checkPool(PoolKey memory key) private view {
        // ETH/WETH would report the same token twice.
        if (key.currency1.isAddressZero() || (key.currency0.isAddressZero() && Currency.unwrap(key.currency1) == weth))
        {
            revert UnsupportedPool();
        }
        address hooks = address(key.hooks);
        if (uint160(hooks) & LIQUIDITY_FLAGS != 0) revert HookNotAllowed(hooks);
    }

    function _tokens(uint256 lpId) internal view override returns (address, address) {
        PoolKey storage key = _pools[_positions[lpId].poolIndex].key;
        return (_token(key.currency0), Currency.unwrap(key.currency1));
    }

    /// @dev The pool's two tokens as Triptych reports them: WETH for native ETH
    function _pairOf(PoolKey memory key) private view returns (address, address) {
        return (_token(key.currency0), Currency.unwrap(key.currency1));
    }

    function _token(Currency currency) private view returns (address) {
        return currency.isAddressZero() ? weth : Currency.unwrap(currency);
    }
}
