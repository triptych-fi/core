// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IMarketManagerDeployer, IPositionManagerDeployer} from "./IDeployers.sol";

/**
 *  @title  ITriptychFactory
 *  @notice Admin registry for every Triptych deployment, each a set (TriptychMarketManager, TriptychPositionManager) and the
 *          adapters added to it: lenders of one set are never exposed to another's positions. An isolated set takes
 *          one adapter for good; any other shares its lending markets between the adapters the admin adds to it,
 *          never removed. Also records the admin, guardian, protocol reserves, the shared oracle and the shared risk
 *          config. Holds no funds.
 */
interface ITriptychFactory {
    /// @notice One deployment set. Its adapters are on its position manager (`adaptersLength`, `adapterAt`)
    struct Deployment {
        /// @notice Unique identifier for the deployment set
        bytes32 name;
        /// @notice The set's TriptychMarketManager contract address
        address marketManager;
        /// @notice The set's TriptychPositionManager contract address
        address positionManager;
        /// @notice Whether the set is permanently limited to a single adapter
        bool isolated;
    }

    /// @notice Reverts when the caller is not the current admin
    error NotAdmin();

    /// @notice Reverts when the caller is not the pending admin
    error NotPendingAdmin();

    /// @notice Reverts when a required address argument is the zero address
    error ZeroAddress();

    /// @notice Reverts when `deploy` is called with a `name` that is already registered
    /// @param name The already-registered deployment name
    error NameTaken(bytes32 name);

    /// @notice Reverts when no deployment is registered under `name`
    /// @param name The unregistered deployment name
    error UnknownName(bytes32 name);

    /// @notice Reverts when `adapter` has no deployed code or points to a different position manager
    /// @param adapter The invalid adapter address
    /// @param positionManager The expected position manager address of the set
    error AdapterMismatch(address adapter, address positionManager);

    /// @notice Reverts when `addAdapter` is called on an isolated set that already has its adapter
    error Isolated();

    /// @notice Reverts when the deployed position manager address does not match its precomputed CREATE2 address
    /// @param expected The precomputed CREATE2 address
    /// @param deployed The actual deployed address
    error WrongManagerAddress(address expected, address deployed);

    /// @notice Emitted when a new pending admin is nominated
    /// @param oldPendingAdmin The previous pending admin address
    /// @param newPendingAdmin The newly nominated pending admin address
    event NewPendingAdmin(address oldPendingAdmin, address newPendingAdmin);

    /// @notice Emitted when the admin role is transferred (or initialized at construction)
    /// @param oldAdmin The previous admin address (`address(0)` at construction)
    /// @param newAdmin The new admin address
    event NewAdmin(address oldAdmin, address newAdmin);

    /// @notice Emitted when the guardian address is updated (or initialized at construction)
    /// @param oldGuardian The previous guardian address (`address(0)` at construction)
    /// @param newGuardian The new guardian address
    event NewGuardian(address oldGuardian, address newGuardian);

    /// @notice Emitted when the protocol reserves address is updated (or initialized at construction)
    /// @param oldProtocolReserves The previous protocol reserves address (`address(0)` at construction)
    /// @param newProtocolReserves The new protocol reserves address
    event NewProtocolReserves(address oldProtocolReserves, address newProtocolReserves);

    /// @notice Emitted when a new deployment set is created and registered
    /// @param index Zero-based index of the deployment in the registry
    /// @param name Unique name of the deployment set
    /// @param marketManager Address of the deployed TriptychMarketManager
    /// @param positionManager Address of the deployed TriptychPositionManager
    /// @param isolated Whether the set is restricted to a single adapter
    event DeploymentCreated(
        uint256 indexed index, bytes32 indexed name, address marketManager, address positionManager, bool isolated
    );

    /// @notice Emitted when an adapter is added to a deployment set
    /// @param name Name of the deployment set
    /// @param adapter Address of the added adapter
    /// @param adapterIndex Index of the adapter on the set's position manager
    event AdapterAdded(bytes32 indexed name, address indexed adapter, uint256 adapterIndex);

    /// @notice Current protocol admin authorized to manage deployments, adapters, and governance roles
    function admin() external view returns (address);

    /// @notice Address nominated to become admin via two-step transfer (`acceptAdmin`)
    function pendingAdmin() external view returns (address);

    /// @notice Address authorized to trigger emergency pauses on the shared risk config
    function guardian() external view returns (address);

    /// @notice Recipient of the protocol's share of fees and liquidation reserves
    function protocolReserves() external view returns (address);

    /// @notice The risk config every deployment reads, created with this factory; each setting in it is per DEX
    function riskConfig() external view returns (address);

    /// @notice USD price oracle shared by every deployment (set once)
    function oracle() external view returns (address);

    /// @notice Deployer contract used by `deploy` to create TriptychMarketManager instances
    function marketManagerDeployer() external view returns (IMarketManagerDeployer);

    /// @notice Deployer contract used by `deploy` to deterministically create TriptychPositionManager instances
    function positionManagerDeployer() external view returns (IPositionManagerDeployer);

    /// @notice Total number of registered deployment sets
    function deploymentsLength() external view returns (uint256);

    /// @notice Returns the deployment set at `index` in the registry
    /// @param index Zero-based index into the deployments list
    function getDeployment(uint256 index) external view returns (Deployment memory);

    /// @notice Returns the deployment set registered under `name` (reverts with `UnknownName` if not found)
    /// @param name Unique name of the deployment set
    function getDeploymentByName(bytes32 name) external view returns (Deployment memory);

    /// @notice Whether `positionManager` belongs to a registered deployment
    /// @param positionManager Address to check
    function isPositionManager(address positionManager) external view returns (bool);

    /// @notice Admin only. Nominates `newPendingAdmin` to accept the admin role via `acceptAdmin`
    /// @param newPendingAdmin Address of the proposed new admin (may be `address(0)` to cancel a pending transfer)
    function setPendingAdmin(address newPendingAdmin) external;

    /// @notice Pending admin only. Completes the two-step admin transfer and clears `pendingAdmin`
    function acceptAdmin() external;

    /// @notice Admin only. Updates the guardian address
    /// @param newGuardian New guardian address (may be `address(0)` to disable the guardian role)
    function setGuardian(address newGuardian) external;

    /// @notice Admin only. Updates the protocol reserves recipient (reverts with `ZeroAddress` if zero)
    /// @param newProtocolReserves New protocol reserves address
    function setProtocolReserves(address newProtocolReserves) external;

    /// @notice Deterministic address where the position manager of the set named `name` is (or will be) created
    /// @param name Unique name of the deployment set (used as the CREATE2 salt)
    function positionManagerAddress(bytes32 name) external view returns (address);

    /**
     *  @notice Admin only. Deploys a new set (market manager, position manager), with no adapter yet, and registers it under
     *          `name`. The market manager and the position manager hold each other's addresses as immutables
     *  @param name Unique name for the new deployment set (reverts with `NameTaken` if already used)
     *  @param isolated Fixed for good: `true` and the set takes one adapter; `false` and it takes any number, all
     *         borrowing from the same markets
     *  @return deployment The newly created and registered deployment record
     */
    function deploy(bytes32 name, bool isolated) external returns (Deployment memory deployment);

    /**
     *  @notice Admin only. Adds `adapter`, deployed with the set's position manager as its own, to the set named `name`,
     *          for good, and its DEX to the risk config. An isolated set takes one and reverts on a second
     *  @param name Unique name of the target deployment set
     *  @param adapter Address of the adapter contract targeting the set's position manager
     *  @return adapterIndex The adapter's index in the set
     */
    function addAdapter(bytes32 name, address adapter) external returns (uint256 adapterIndex);
}
