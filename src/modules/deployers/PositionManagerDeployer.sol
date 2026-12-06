// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {TriptychPositionManager} from "../../core/TriptychPositionManager.sol";
import {IPositionManagerDeployer, ITriptychDeployer} from "../../interfaces/IDeployers.sol";

/**
 *  @title  PositionManagerDeployer
 *  @author Triptych
 *  @notice Deploys TriptychPositionManager contracts at CREATE2 addresses known before they exist
 */
contract PositionManagerDeployer is IPositionManagerDeployer {
    /// @inheritdoc IPositionManagerDeployer
    bytes32 public immutable override initCodeHash = keccak256(type(TriptychPositionManager).creationCode);

    address internal transient _factory;
    address internal transient _oracle;
    address internal transient _riskConfig;
    address internal transient _marketManager;

    /// @inheritdoc IPositionManagerDeployer
    function positionManagerAddress(bytes32 salt, address factory) public view override returns (address) {
        bytes32 hash = keccak256(abi.encodePacked(bytes1(0xff), address(this), _salt(salt, factory), initCodeHash));
        return address(uint160(uint256(hash)));
    }

    /// @inheritdoc ITriptychDeployer
    function parameters()
        external
        view
        override
        returns (address factory, address oracle, address riskConfig, address marketManager)
    {
        return (_factory, _oracle, _riskConfig, _marketManager);
    }

    /// @inheritdoc IPositionManagerDeployer
    function deploy(bytes32 salt, address oracle, address riskConfig, address marketManager)
        external
        override
        returns (address positionManager)
    {
        (_factory, _oracle, _riskConfig, _marketManager) = (msg.sender, oracle, riskConfig, marketManager);
        positionManager = address(new TriptychPositionManager{salt: _salt(salt, msg.sender)}());
    }

    function _salt(bytes32 salt, address factory) private pure returns (bytes32) {
        return keccak256(abi.encode(salt, factory));
    }
}
