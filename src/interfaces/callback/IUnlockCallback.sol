// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 *  @title  IUnlockCallback
 *  @notice Implemented by routers that call `TriptychPositionManager.unlock()`. Inside the callback the caller can supply,
 *          borrow, add liquidity, redeem, repay and liquidate in any order, and must `settle` its liquidations before
 *          it returns. Health is checked once, after it returns.
 */
interface IUnlockCallback {
    /**
     *  @notice Called by TriptychPositionManager on the caller of `unlock()`, with the lock held
     *  @param data What the caller passed to `unlock()`
     *  @return What `unlock()` returns to its caller
     */
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}
