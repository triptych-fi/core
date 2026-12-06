// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 *  @title  ITriptychFactory
 *  @notice Admin registry for every Triptych deployment, each a set (TriptychMarketManager, TriptychPositionManager) and the
 *          adapters added to it: lenders of one set are never exposed to another's positions. An isolated set takes
 *          one adapter for good; any other shares its lending markets between the adapters the admin adds to it,
 *          never removed. Also records the admin, guardian, protocol reserves, the shared oracle and the shared risk
 *          config. Holds no funds.
 */
interface ITriptychFactory {
    /// @notice One set. Its adapters are on its position manager (`adaptersLength`, `adapterAt`)
    struct Deployment {
        bytes32 name;
        address marketManager;
        address positionManager;
        bool isolated;
    }

    error NotAdmin();
    error NotPendingAdmin();
    error ZeroAddress();
    error NameTaken(bytes32 name);
    error UnknownName(bytes32 name);
    error AdapterMismatch(address adapter, address positionManager);
    /// @custom:error Isolated Reverts when `addAdapter` is called on an isolated set that has its adapter
    error Isolated();
    error PositionManagerAddressMismatch(address expected, address deployed);

    event NewPendingAdmin(address oldPendingAdmin, address newPendingAdmin);
    event NewAdmin(address oldAdmin, address newAdmin);
    event NewGuardian(address oldGuardian, address newGuardian);
    event NewProtocolReserves(address oldProtocolReserves, address newProtocolReserves);
    event DeploymentCreated(
        uint256 indexed index, bytes32 indexed name, address marketManager, address positionManager, bool isolated
    );
    event AdapterAdded(bytes32 indexed name, address indexed adapter, uint256 adapterIndex);

    function admin() external view returns (address);
    function pendingAdmin() external view returns (address);
    function guardian() external view returns (address);
    function protocolReserves() external view returns (address);

    /// @notice The risk config every deployment reads, created with this factory; each setting in it is per DEX
    function riskConfig() external view returns (address);

    /// @notice USD price oracle shared by every deployment (set once)
    function oracle() external view returns (address);

    /// @notice Deployer contracts used by `deploy`
    function marketManagerDeployer() external view returns (address);
    function positionManagerDeployer() external view returns (address);

    function deploymentsLength() external view returns (uint256);
    function getDeployment(uint256 index) external view returns (Deployment memory);

    /// @notice Deployment by name (reverts if unknown)
    function getDeploymentByName(bytes32 name) external view returns (Deployment memory);

    /// @notice Whether `positionManager` belongs to a registered deployment
    function isPositionManager(address positionManager) external view returns (bool);

    function setPendingAdmin(address newPendingAdmin) external;
    function acceptAdmin() external;
    function setGuardian(address newGuardian) external;
    function setProtocolReserves(address newProtocolReserves) external;

    /// @notice Where the position manager of the set named `name` is (or will be) created
    function positionManagerAddress(bytes32 name) external view returns (address);

    /**
     *  @notice Admin only. Deploys a new set (market manager, position manager), with no adapter yet, and registers it under
     *          `name`. The market manager and the position manager hold each other's addresses as immutables
     *  @param isolated Fixed for good: `true` and the set takes one adapter; `false` and it takes any number, all
     *         borrowing from the same markets
     */
    function deploy(bytes32 name, bool isolated) external returns (Deployment memory deployment);

    /**
     *  @notice Admin only. Adds `adapter`, deployed with the set's position manager as its own, to the set named `name`,
     *          for good, and its DEX to the risk config. An isolated set takes one and reverts on a second
     *  @return adapterIndex The adapter's index in the set
     */
    function addAdapter(bytes32 name, address adapter) external returns (uint256 adapterIndex);
}
