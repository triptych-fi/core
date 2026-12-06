// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {TriptychMarketManager} from "../../core/TriptychMarketManager.sol";
import {IMarketManagerDeployer, ITriptychDeployer} from "../../interfaces/IDeployers.sol";

/**
 *  @title  MarketManagerDeployer
 *  @author Triptych
 *  @notice Deploys TriptychMarketManager contracts
 */
contract MarketManagerDeployer is IMarketManagerDeployer {
    address internal transient _factory;
    address internal transient _oracle;
    address internal transient _riskConfig;
    address internal transient _positionManager;

    /// @inheritdoc ITriptychDeployer
    function parameters()
        external
        view
        override
        returns (address factory, address oracle, address riskConfig, address positionManager)
    {
        return (_factory, _oracle, _riskConfig, _positionManager);
    }

    /// @inheritdoc IMarketManagerDeployer
    function deploy(address oracle, address riskConfig, address positionManager)
        external
        override
        returns (address marketManager)
    {
        (_factory, _oracle, _riskConfig, _positionManager) = (msg.sender, oracle, riskConfig, positionManager);
        marketManager = address(new TriptychMarketManager());
    }
}
