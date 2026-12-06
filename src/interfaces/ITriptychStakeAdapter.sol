// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 *  @title  ITriptychStakeAdapter
 *  @author Triptych
 *  @notice The call of an adapter whose positions are staked in a gauge or not, as their holder chooses
 *          (AeroCLAdapter). It takes the account, or its operator on the position manager
 */
interface ITriptychStakeAdapter {
    /// @notice Stakes a position or unstakes it for good, paying the account what it is owed in it
    function setStake(address account, uint256 lpId, bool on) external;
}
