// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 *  @title  IMarketManagerDeployer / IPositionManagerDeployer
 *  @notice Deployers used by TriptychFactory, which can't carry the market manager's and position manager's creation code itself
 *          (24 KB limit). Permissionless; each makes its caller the factory of what it deploys. Only TriptychFactory's
 *          registry (isPositionManager, getDeployment) says which sets are Triptych's.
 *
 *          The position manager is created with CREATE2 and no constructor arguments (it reads them back from its
 *          deployer), so its address is known before it exists.
 */
/// @notice What both deployers give what they create, read back in its constructor (TriptychCore): the factory (the
///         caller of `deploy`), the oracle, the risk config, the counterpart (the position manager for a market manager, the
///         market manager for a position manager). Written by each `deploy`.
interface ITriptychDeployer {
    function parameters()
        external
        view
        returns (address factory, address oracle, address riskConfig, address counterpart);
}

interface IMarketManagerDeployer is ITriptychDeployer {
    /// @notice A market manager whose factory is the caller, lending only to `positionManager`
    function deploy(address oracle, address riskConfig, address positionManager)
        external
        returns (address marketManager);
}

interface IPositionManagerDeployer is ITriptychDeployer {
    /// @notice keccak256 of TriptychPositionManager's creation code (the same for every set: it takes no arguments)
    function initCodeHash() external view returns (bytes32);

    /// @notice Where `deploy(salt, …)` called by `factory` creates its position manager
    function positionManagerAddress(bytes32 salt, address factory) external view returns (address);

    /// @notice A position manager whose factory is the caller, at `positionManagerAddress(salt, msg.sender)`, with no adapter yet
    function deploy(bytes32 salt, address oracle, address riskConfig, address marketManager)
        external
        returns (address positionManager);
}
