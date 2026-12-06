// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 *  @title  ITriptychAdapterViews
 *  @author Triptych
 *  @notice What every adapter answers for the periphery, the app and indexers. The core calls none of it
 *          (`ITriptychAdapter` is all the core knows of an adapter).
 */
interface ITriptychAdapterViews {
    /// @notice Units a position holds. TriptychPositionManager's totalSupply of its id always equals this: read from the DEX
    ///         where only the adapter can change the position, the adapter's own count otherwise
    function units(uint256 lpId) external view returns (uint256);

    /// @notice The pool's current price. Never used for valuation
    function poolSqrtPriceX96(uint256 lpId) external view returns (uint160);

    /// @notice The position's pool as its DEX names it, for indexers: the pool's address on v2, v3 and Aero (left-padded),
    ///         its id on v4 and Ekubo
    function poolId(uint256 lpId) external view returns (bytes32);

    /// @notice LP fees `account` would be paid from a position now, after the protocol's cut (never collateral)
    function feesOwed(address account, uint256 lpId) external view returns (uint256 fee0, uint256 fee1);

    /// @notice Tokens and amounts a `deposit` of `data` with an exact liquidity takes at the pool's price now, rounded
    ///         as the pool rounds them. Reverts for data without an exact liquidity, or an adapter without exact
    ///         deposits. Where the DEX mints by amounts only (Aero), the liquidity is a target: a deposit mints what the
    ///         amounts sent make at the pool's price then
    function quoteDeposit(bytes calldata data)
        external
        view
        returns (address token0, address token1, uint256 amount0, uint256 amount1);

    /// @notice What an `increaseLiquidity` of `lpId` takes at the pool's price now to add the most liquidity
    ///         `amount0Max` and `amount1Max` cover, and the `data` that adds exactly that: an increase with these
    ///         amounts sent and this `data` uses all of them, nothing comes back. Reverts for an adapter without
    ///         exact deposits. Where the DEX mints by amounts only (Aero), `data` is empty and the amounts mint what
    ///         they make
    function quoteIncrease(uint256 lpId, uint256 amount0Max, uint256 amount1Max)
        external
        view
        returns (uint256 amount0, uint256 amount1, bytes memory data);
}
