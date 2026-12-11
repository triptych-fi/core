// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ITriptychAdapter} from "../interfaces/ITriptychAdapter.sol";
import {ITriptychAdapterViews} from "../interfaces/ITriptychAdapterViews.sol";
import {ITriptychERC6909} from "../interfaces/ITriptychERC6909.sol";
import {ITriptychRangeAdapter, Shape} from "../interfaces/ITriptychRangeAdapter.sol";
import {RangeAmounts} from "../libraries/RangeAmounts.sol";
import {LiquidityAmounts} from "../libraries/uniswap/LiquidityAmounts.sol";
import {PoolAddress} from "../libraries/uniswap/PoolAddress.sol";
import {Holdings} from "../types/Holdings.sol";
import {PricePoints} from "../types/Price.sol";
import {BaseAdapter} from "./BaseAdapter.sol";
import {FeeLedger} from "./FeeLedger.sol";
import {IUniswapV3Pool} from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

/**
 *  @title  UniswapV3Adapter
 *  @author Triptych
 *  @notice Holds Uniswap v3 liquidity directly in v3 pools (no NFT manager), pooling all `lpId`s sharing the same
 *          `(pool, tickLower, tickUpper)` into a single pool position while tracking each `lpId`'s share.
 *          - Deposits: `deposit` expects `abi.encode(MintData)`. Tokens must be transferred to the adapter beforehand;
 *            unused amounts are refunded to `refundTo`.
 *          - Fees: Uses `FeeLedger` to track per-holder fees directly in the v3 pool. Because pool rounding can leave
 *            a range's collected fees a few wei below the sum of holders' shares, `collectFees` returns the exact
 *            amount the pool pays out.
 *          - External mints: Anyone can mint v3 liquidity with this adapter as owner; unsolicited liquidity is not
 *            credited to any `lpId`.
 */
contract UniswapV3Adapter is FeeLedger, ITriptychRangeAdapter {
    using SafeCastLib for uint256;
    using SafeTransferLib for address;

    /*  ================================================
                             TYPES
        ================================================  */

    /// @notice `liquidity`: exactly this much; 0: as much as the tokens sent make at the pool price
    struct MintData {
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
    }

    struct Position {
        address pool;
        int24 tickLower;
        int24 tickUpper;
    }

    struct PoolTokens {
        address token0;
        address token1;
    }

    error NotPool();

    /*  ================================================
                             STATE
        ================================================  */

    /// @notice Uniswap v3 factory
    address public immutable factory;

    /// @notice Triptych positions by lpId
    mapping(uint256 lpId => Position) public positions;

    /// @notice Pool tokens cached once per pool on its first deposit
    mapping(address pool => PoolTokens) public poolTokens;

    address internal transient _minting;

    /*  ================================================
                          CONSTRUCTOR
        ================================================  */

    constructor(address positionManager_, address factory_) FeeLedger(positionManager_) {
        factory = factory_;
    }

    /*  ================================================
                            DEPOSITS
        ================================================  */

    /// @inheritdoc ITriptychAdapter
    function deposit(uint256 lpId, address to, address refundTo, bytes calldata data)
        external
        override
        onlyPositionManager
        returns (uint256 liquidity, address token0, address token1, uint256 used0, uint256 used1)
    {
        MintData memory d = abi.decode(data, (MintData));
        (token0, token1) = (d.token0, d.token1);

        IUniswapV3Pool pool = _checkPool(token0, token1, d.fee);
        if (poolTokens[address(pool)].token0 == address(0)) {
            poolTokens[address(pool)] = PoolTokens({token0: token0, token1: token1});
        }
        Position memory p = Position({pool: address(pool), tickLower: d.tickLower, tickUpper: d.tickUpper});
        (liquidity, used0, used1) = _add(pool, token0, token1, p.tickLower, p.tickUpper, d.liquidity, refundTo);
        if (liquidity == 0) revert NoLiquidity();

        positions[lpId] = p;
        // Every position on a range shares the adapter's pool position, whose record the mint just set to the range's
        // fee growth inside: one read instead of `_feeGrowthInside`'s five
        (, uint256 growth0, uint256 growth1,,) = pool.positions(_rangeKey(p));
        _checkpoint(to, lpId, 0, growth0, growth1);
    }

    /// @inheritdoc ITriptychAdapter
    function increaseLiquidity(uint256 lpId, address account, uint256 balance, address refundTo, bytes calldata data)
        external
        override
        onlyPositionManager
        returns (uint256 liquidityAdded, uint256 used0, uint256 used1)
    {
        Position memory p = positions[lpId];
        PoolTokens memory pt = poolTokens[p.pool];
        IUniswapV3Pool pool = IUniswapV3Pool(p.pool);
        (liquidityAdded, used0, used1) =
            _add(pool, pt.token0, pt.token1, p.tickLower, p.tickUpper, _exactLiquidity(data), refundTo);
        if (liquidityAdded == 0) return (0, 0, 0);
        // The mint just set the range's pool position to the current fee growth inside: one read instead of five
        (, uint256 growth0, uint256 growth1,,) = pool.positions(_rangeKey(p));
        _checkpoint(account, lpId, balance, growth0, growth1);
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
        Position memory p = positions[lpId];
        uint128 removed = liquidity.toUint128();
        IUniswapV3Pool pool = IUniswapV3Pool(p.pool);
        (amount0, amount1) = pool.burn(p.tickLower, p.tickUpper, removed);
        // `pool.burn` updates the range's feeGrowthInsideLast even when the range's liquidity drops to zero
        (, uint256 growth0, uint256 growth1,,) = pool.positions(_rangeKey(p));
        _checkpoint(account, lpId, balance, growth0, growth1);
        // Principal first: the range's fees sit in the pool beside it, so a fee pot a few wei short is the fees'
        // (audit M-01)
        if (amount0 > 0 || amount1 > 0) {
            (amount0, amount1) = pool.collect(to, p.tickLower, p.tickUpper, amount0.toUint128(), amount1.toUint128());
        }
        if (balance == liquidity) _payFeesOwed(account, lpId, account);
    }

    /*  ================================================
                           CALLBACKS
        ================================================  */

    /// @notice Uniswap v3 mint callback; pays only the pool the adapter is minting in
    function uniswapV3MintCallback(uint256 amount0Owed, uint256 amount1Owed, bytes calldata data) external {
        if (msg.sender != _minting) revert NotPool();
        (address token0, address token1, uint256 balance0, uint256 balance1) =
            abi.decode(data, (address, address, uint256, uint256));
        if (amount0Owed > balance0 || amount1Owed > balance1) {
            revert Underfunded();
        }
        if (amount0Owed > 0) token0.safeTransfer(msg.sender, amount0Owed);
        if (amount1Owed > 0) token1.safeTransfer(msg.sender, amount1Owed);
    }

    /*  ================================================
                             VIEWS
        ================================================  */

    /// @inheritdoc ITriptychAdapter
    function tokens(uint256 lpId) external view override returns (address, address) {
        PoolTokens storage pt = poolTokens[positions[lpId].pool];
        return (pt.token0, pt.token1);
    }

    /// @inheritdoc ITriptychAdapter
    function amountsAt(uint256 lpId, uint256 accountUnits, uint256 totalUnits, PricePoints calldata points)
        external
        view
        override
        returns (Holdings memory)
    {
        Position memory p = positions[lpId];
        return RangeAmounts.holdingsAt(
            TickMath.getSqrtPriceAtTick(p.tickLower),
            TickMath.getSqrtPriceAtTick(p.tickUpper),
            totalUnits == 0 ? 0 : accountUnits.toUint128(),
            points
        );
    }

    /// @inheritdoc ITriptychRangeAdapter
    function shape(uint256 lpId) public view override returns (Shape memory) {
        Position memory p = positions[lpId];
        PoolTokens memory pt = poolTokens[p.pool];
        return Shape({
            token0: pt.token0,
            token1: pt.token1,
            sqrtPaX96: TickMath.getSqrtPriceAtTick(p.tickLower),
            sqrtPbX96: TickMath.getSqrtPriceAtTick(p.tickUpper),
            liquidity: ITriptychERC6909(positionManager).totalSupply(lpId).toUint128()
        });
    }

    /// @inheritdoc ITriptychAdapterViews
    function units(uint256 lpId) public view override returns (uint256) {
        return ITriptychERC6909(positionManager).totalSupply(lpId);
    }

    /// @inheritdoc ITriptychAdapterViews
    function poolId(uint256 lpId) external view override returns (bytes32) {
        return bytes32(uint256(uint160(positions[lpId].pool)));
    }

    /// @inheritdoc ITriptychAdapterViews
    function poolSqrtPriceX96(uint256 lpId) external view override returns (uint160 sqrtPriceX96) {
        (sqrtPriceX96,,,,,,) = IUniswapV3Pool(positions[lpId].pool).slot0();
    }

    /// @inheritdoc ITriptychAdapterViews
    function quoteDeposit(bytes calldata data)
        external
        view
        override
        returns (address token0, address token1, uint256 amount0, uint256 amount1)
    {
        MintData memory d = abi.decode(data, (MintData));
        if (d.liquidity == 0) revert NoExactDeposit();
        (uint160 sqrtPriceX96,,,,,,) = _checkPool(d.token0, d.token1, d.fee).slot0();
        (amount0, amount1) = LiquidityAmounts.mintAmountsAtTicks(sqrtPriceX96, d.tickLower, d.tickUpper, d.liquidity);
        (token0, token1) = (d.token0, d.token1);
    }

    /// @inheritdoc ITriptychAdapterViews
    function quoteIncrease(uint256 lpId, uint256 amount0Max, uint256 amount1Max)
        external
        view
        override
        returns (uint256 amount0, uint256 amount1, bytes memory data)
    {
        Position memory p = positions[lpId];
        (uint160 sqrtPriceX96,,,,,,) = IUniswapV3Pool(p.pool).slot0();
        uint128 liquidity =
            LiquidityAmounts.liquidityAtTicks(sqrtPriceX96, p.tickLower, p.tickUpper, amount0Max, amount1Max);
        (amount0, amount1) = LiquidityAmounts.mintAmountsAtTicks(sqrtPriceX96, p.tickLower, p.tickUpper, liquidity);
        data = abi.encode(liquidity);
    }

    /*  ================================================
                            INTERNAL
        ================================================  */

    /// @dev The pool's Tick.getFeeGrowthInside, whose arithmetic must wrap
    function _feeGrowthInside(Position memory p) internal view returns (uint256 inside0, uint256 inside1) {
        IUniswapV3Pool pool = IUniswapV3Pool(p.pool);
        (, int24 tick,,,,,) = pool.slot0();
        (,, uint256 lower0, uint256 lower1,,,,) = pool.ticks(p.tickLower);
        (,, uint256 upper0, uint256 upper1,,,,) = pool.ticks(p.tickUpper);
        uint256 global0 = pool.feeGrowthGlobal0X128();
        uint256 global1 = pool.feeGrowthGlobal1X128();

        unchecked {
            uint256 below0 = tick >= p.tickLower ? lower0 : global0 - lower0;
            uint256 below1 = tick >= p.tickLower ? lower1 : global1 - lower1;
            uint256 above0 = tick < p.tickUpper ? upper0 : global0 - upper0;
            uint256 above1 = tick < p.tickUpper ? upper1 : global1 - upper1;
            inside0 = global0 - below0 - above0;
            inside1 = global1 - below1 - above1;
        }
    }

    /// @dev The key of the adapter's own position on the range, in the pool's `positions`
    function _rangeKey(Position memory p) private view returns (bytes32) {
        return keccak256(abi.encodePacked(address(this), p.tickLower, p.tickUpper));
    }

    /// @dev The factory's pool for sorted tokens and one of its fee tiers: any other address has no code
    function _checkPool(address token0, address token1, uint24 fee) internal view returns (IUniswapV3Pool pool) {
        pool = IUniswapV3Pool(PoolAddress.compute(factory, token0, token1, fee));
        if (address(pool).code.length == 0) revert UnsupportedPool();
    }

    function _previewGrowth(uint256 lpId) internal view override returns (uint256, uint256) {
        return _feeGrowthInside(positions[lpId]);
    }

    /// @dev Pokes the pool's range position with a zero burn (when it has liquidity) so one `positions` read gives the
    ///      exact fee growth inside and credits the pool's `tokensOwed` for the collect that follows
    function _pokeGrowth(uint256 lpId) internal override returns (uint256 growth0, uint256 growth1) {
        Position memory p = positions[lpId];
        IUniswapV3Pool pool = IUniswapV3Pool(p.pool);
        bytes32 key = _rangeKey(p);
        (uint128 rangeLiquidity, uint256 g0, uint256 g1,,) = pool.positions(key);
        if (rangeLiquidity == 0) return (g0, g1);
        pool.burn(p.tickLower, p.tickUpper, 0);
        (, growth0, growth1,,) = pool.positions(key);
    }

    function _sendFees(uint256 lpId, address to, uint128 amount0, uint128 amount1)
        internal
        override
        returns (uint256 paid0, uint256 paid1)
    {
        Position memory p = positions[lpId];
        return IUniswapV3Pool(p.pool).collect(to, p.tickLower, p.tickUpper, amount0, amount1);
    }

    /// @dev Collects directly from the pool to the holder first and the protocol cut second, so a pot a few wei short
    ///      takes from the cut before the holder (and skips bouncing through the adapter)
    function _sendFeesAndCut(
        uint256 lpId,
        address to,
        uint128 amount0,
        uint128 amount1,
        address feeTo,
        uint128 cut0,
        uint128 cut1
    ) internal override returns (uint256 paid0, uint256 paid1, uint256 paidCut0, uint256 paidCut1) {
        Position memory p = positions[lpId];
        IUniswapV3Pool pool = IUniswapV3Pool(p.pool);
        if (amount0 > 0 || amount1 > 0) {
            (paid0, paid1) = pool.collect(to, p.tickLower, p.tickUpper, amount0, amount1);
        }
        if (cut0 > 0 || cut1 > 0) {
            (paidCut0, paidCut1) = pool.collect(feeTo, p.tickLower, p.tickUpper, cut0, cut1);
        }
    }

    function _add(
        IUniswapV3Pool pool,
        address token0,
        address token1,
        int24 tickLower,
        int24 tickUpper,
        uint128 exact,
        address refundTo
    ) private returns (uint128 liquidity, uint256 used0, uint256 used1) {
        uint256 balance0 = token0.balanceOf(address(this));
        uint256 balance1 = token1.balanceOf(address(this));
        liquidity = exact;
        if (liquidity == 0) {
            (uint160 sqrtPriceX96,,,,,,) = pool.slot0();
            liquidity = LiquidityAmounts.liquidityAtTicks(sqrtPriceX96, tickLower, tickUpper, balance0, balance1);
        }

        if (liquidity > 0) {
            // forge-lint: disable-next-line(missing-events-access-control)
            _minting = address(pool);
            (used0, used1) = pool.mint(
                address(this), tickLower, tickUpper, liquidity, abi.encode(token0, token1, balance0, balance1)
            );
            _minting = address(0);
        }

        _sendPair(token0, token1, balance0 - used0, balance1 - used1, refundTo);
    }
}
