// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Holdings} from "../types/Holdings.sol";
import {PricePoints} from "../types/Price.sol";

/**
 *  @title  ITriptychAdapter
 *  @notice Holds the DEX positions of one TriptychPositionManager, each a position of one two-token pool. Only that position manager
 *          changes liquidity. Everything else an exchange offers (fees, rewards) is the adapter's own: it counts them
 *          per holder, told of every balance change, and holders collect from it directly. The position manager values a
 *          position by what its units hold at the oracle's price and at the four stress corners (`amountsAt`), so
 *          any pool whose holdings at a price depend on that price alone fits, whatever its curve. `data` on
 *          `deposit`, `increaseLiquidity` and `decreaseLiquidity` is the caller's, passed through the position manager
 *          unread: what an exchange needs beyond the core's arguments (hook data, per-bin amounts).
 */
interface ITriptychAdapter {
    error NotPositionManager();
    error UnsupportedPool();
    error HookNotAllowed(address hook);
    /// @notice A deposit that would add no liquidity
    error NoLiquidity();
    /// @notice A deposit of an exact liquidity that costs more than was sent to the adapter
    error Underfunded();
    error NoExactDeposit();
    error Unauthorized();

    /// @notice `fee0`/`fee1` paid to `to`; `cut0`/`cut1` to the protocol (`ITriptychRiskConfig.feeCut`)
    event CollectFees(
        address indexed account,
        uint256 indexed lpId,
        address to,
        uint256 fee0,
        uint256 fee1,
        uint256 cut0,
        uint256 cut1
    );

    /// @notice The only caller allowed to mutate positions (the TriptychPositionManager this adapter serves)
    function positionManager() external view returns (address);

    /// @notice A position's pool tokens, sorted as the pool sorts them (native ETH as WETH)
    function tokens(uint256 lpId) external view returns (address token0, address token1);

    /**
     *  @notice What `accountUnits` of a position (of its `totalUnits`) would hold if the pool traded at each of
     *          `points`, rounded down: the token amounts the health check values at the oracle's prices and at its
     *          four stress corners. A point is each token's price (`ITriptychOracle.priceOf`), so the pool's price there
     *          is `prices0[i] / prices1[i]` token1 per token0, in smallest units; the adapter turns it into whatever
     *          its exchange counts in. Rules every adapter keeps, since lenders' solvency rests on them:
     *          - What the position would hold once the pool was traded to that price, from the position's own state
     *            and the pool's invariant (k, the range's L, each bin's liquidity), never from the pool's current
     *            price or reserves, which anyone can move within a transaction.
     *          - A function of the price alone, so the position's value is concave in prices and its worst case is
     *            at a corner. A curve that moves on its own (bins that follow the price, a re-pegging price scale,
     *            ramping weights) breaks the stress test.
     *          - Bounded gas and no revert for a position that exists: liquidations call it.
     *          Fees and rewards owed are never counted.
     */
    function amountsAt(uint256 lpId, uint256 accountUnits, uint256 totalUnits, PricePoints calldata points)
        external
        view
        returns (Holdings memory);

    /**
     *  @notice Mints the DEX position `data` encodes (the adapter's `MintData`) with the tokens already sent to the
     *          adapter, and returns its units and its tokens as `tokens` reports them (native ETH as WETH). No minimum
     *          amounts: the caller checks what went in. Reverts with `UnsupportedPool` for a pool
     *          the adapter doesn't take, `NoLiquidity` when nothing would be added.
     *  @param to The account that gets the units: its fees count from here
     *  @param refundTo Who gets back what the mint didn't use
     */
    function deposit(uint256 lpId, address to, address refundTo, bytes calldata data)
        external
        returns (uint256 units, address token0, address token1, uint256 used0, uint256 used1);

    /// @notice Adds the token0/token1 already sent to the adapter as liquidity to `lpId`, for `account`, and sends
    ///         whatever doesn't fit the position's ratio back to `refundTo`. No minimum amounts: the caller checks
    ///         what went in. Returns 0, everything refunded, when nothing would be added
    /// @param balance The account's units before the increase
    /// @param data The caller's, unread by the position manager: what the exchange needs for an add, empty when nothing.
    ///        Uniswap v3, v4 and Fables read an exact liquidity to add (`quoteIncrease` builds it) and revert when
    ///        the tokens sent don't cover it; empty adds what the tokens sent make
    function increaseLiquidity(uint256 lpId, address account, uint256 balance, address refundTo, bytes calldata data)
        external
        returns (uint256 unitsAdded, uint256 used0, uint256 used1);

    /// @notice Removes `units` of the position, burned from `account`, and sends the tokens to `to`. A redeem of all
    ///         the account's units (`units == balance`) also pays the account itself, never `to`, every fee (and
    ///         reward, where the DEX pays one) it is owed in the position, as `collectFees` pays them: nothing is
    ///         left behind by leaving. A partial one pays none. No minimum amounts: the caller checks what came out
    /// @param balance The account's units before the burn
    /// @param data The caller's, unread by the position manager. Empty data always removes: seized units, the DAO's and an
    ///        automator's redeem with none. No data changes what `units` pay, their share of the position, since
    ///        several accounts can hold units of one position after a seize
    /// @return amount0 The liquidity's token0, without the fees
    /// @return amount1 The liquidity's token1, without the fees
    function decreaseLiquidity(
        uint256 lpId,
        uint256 units,
        address account,
        uint256 balance,
        address to,
        bytes calldata data
    ) external returns (uint256 amount0, uint256 amount1);

    /// @notice Before a seize moves `units` from `from` to `to` (holding `toBalance`): the seized units take what they
    ///         earned and wasn't collected with them, so it is split by units when it is. Books nothing, only reads
    ///         the DEX and never moves a token: a paused token or the DEX's own lock can't block a liquidation
    function seize(uint256 lpId, address from, address to, uint256 toBalance, uint256 units) external;

    /// @notice Pays `account` its fees in a position, to `to`, less the protocol's cut (`ITriptychRiskConfig.feeCut`).
    ///         The account or its operator on the position manager. A v3 position can pay a few wei less than owed: the
    ///         pool rounds a range's fees down at every poke
    function collectFees(address account, uint256 lpId, address to) external returns (uint256 fee0, uint256 fee1);
}
