// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {ITriptychCore} from "../interfaces/ITriptychCore.sol";
import {TriptychERC6909} from "../tokens/TriptychERC6909.sol";

import {ITriptychDeployer} from "../interfaces/IDeployers.sol";
import {ITriptychRiskConfig} from "../interfaces/ITriptychRiskConfig.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

/**
 *  @title  TriptychCore
 *  @author Triptych
 *  @notice Base of TriptychMarketManager and TriptychPositionManager: the ERC-6909 token, the set's immutable wiring
 *          and OpenZeppelin's transient reentrancy guard
 */
abstract contract TriptychCore is ITriptychCore, TriptychERC6909, ReentrancyGuardTransient {
    /// @dev The other half of the set: `marketManager()` in the position manager, `positionManager()` in the market manager
    address internal immutable _counterpart;

    /// @inheritdoc ITriptychCore
    address public immutable override factory;
    /// @inheritdoc ITriptychCore
    address public immutable override oracle;
    /// @inheritdoc ITriptychCore
    address public immutable override riskConfig;

    constructor(string memory name_) TriptychERC6909(name_) {
        (factory, oracle, riskConfig, _counterpart) = ITriptychDeployer(msg.sender).parameters();
    }

    /// @dev `target`: the set's position manager for a supply, the position's adapter for an open
    function _requireNotPaused(address target, bytes32 action) internal view {
        if (ITriptychRiskConfig(riskConfig).isPaused(target, action)) revert Paused(action);
    }
}
