// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 *  @title  ITriptychRewardsAdapter
 *  @author Triptych
 *  @notice The call of an adapter whose positions earn rewards (AeroCLAdapter, FablesAdapter). It takes the account,
 *          or its operator on the position manager
 */
interface ITriptychRewardsAdapter {
    /// @notice Pays `account`'s rewards from a position to `to`
    function claimRewards(address account, uint256 lpId, address to) external returns (uint256 amount);
}
