// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ITriptychERC6909} from "./ITriptychERC6909.sol";

/**
 *  @title  ITriptychCore
 *  @notice What TriptychMarketManager and TriptychPositionManager share (TriptychCore): the ERC-6909 token, the set's wiring
 *          (factory, oracle, risk config), the reentrancy guard (OpenZeppelin's ReentrancyGuardTransient: a reentrant
 *          call reverts with its `ReentrancyGuardReentrantCall`) and the pause check.
 */
interface ITriptychCore is ITriptychERC6909 {
    error NotAdmin();
    error Paused(bytes32 action);

    /// @notice The TriptychFactory that deployed this set
    function factory() external view returns (address);

    /// @notice USD price oracle shared by every deployment
    function oracle() external view returns (address);

    /// @notice The one risk config: a DEX's settings are keyed by its adapter, a set's supply pause by its position manager
    function riskConfig() external view returns (address);
}
