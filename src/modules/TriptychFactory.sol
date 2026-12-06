// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IMarketManagerDeployer, IPositionManagerDeployer} from "../interfaces/IDeployers.sol";
import {ITriptychAdapter} from "../interfaces/ITriptychAdapter.sol";
import {ITriptychFactory} from "../interfaces/ITriptychFactory.sol";
import {ITriptychPositionManager} from "../interfaces/ITriptychPositionManager.sol";
import {ITriptychRiskConfig} from "../interfaces/ITriptychRiskConfig.sol";
import {TriptychOracle} from "./TriptychOracle.sol";
import {TriptychRiskConfig} from "./TriptychRiskConfig.sol";

/**
 *  @title  TriptychFactory
 *  @author Triptych
 *  @notice Admin registry for every Triptych deployment. Deploys each set (a TriptychMarketManager and a
 *          TriptychPositionManager, wired to each other immutably), adds its adapters (one to an isolated set), and deploys
 *          the one TriptychOracle and TriptychRiskConfig they all share. Holds no funds.
 */
contract TriptychFactory is ITriptychFactory {
    /// @inheritdoc ITriptychFactory
    address public override admin;

    /// @inheritdoc ITriptychFactory
    address public override pendingAdmin;

    /// @inheritdoc ITriptychFactory
    address public override guardian;

    /// @inheritdoc ITriptychFactory
    address public override protocolReserves;

    /// @inheritdoc ITriptychFactory
    address public immutable override oracle;

    /// @inheritdoc ITriptychFactory
    address public immutable override riskConfig;

    /// @inheritdoc ITriptychFactory
    address public immutable override marketManagerDeployer;

    /// @inheritdoc ITriptychFactory
    address public immutable override positionManagerDeployer;

    Deployment[] internal _deployments;

    mapping(bytes32 name => uint256) internal _byName;
    mapping(address positionManager => bool) internal _isPositionManager;

    constructor(
        address admin_,
        address guardian_,
        address protocolReserves_,
        address marketManagerDeployer_,
        address positionManagerDeployer_
    ) {
        if (
            admin_ == address(0) || protocolReserves_ == address(0) || marketManagerDeployer_ == address(0)
                || positionManagerDeployer_ == address(0)
        ) revert ZeroAddress();
        admin = admin_;
        guardian = guardian_;
        protocolReserves = protocolReserves_;
        marketManagerDeployer = marketManagerDeployer_;
        positionManagerDeployer = positionManagerDeployer_;
        oracle = address(new TriptychOracle(address(this)));
        riskConfig = address(new TriptychRiskConfig(address(this)));
        emit NewAdmin(address(0), admin_);
        emit NewGuardian(address(0), guardian_);
        emit NewProtocolReserves(address(0), protocolReserves_);
    }

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    /// @inheritdoc ITriptychFactory
    function deploymentsLength() external view override returns (uint256) {
        return _deployments.length;
    }

    /// @inheritdoc ITriptychFactory
    function getDeployment(uint256 index) external view override returns (Deployment memory) {
        return _deployments[index];
    }

    /// @inheritdoc ITriptychFactory
    function getDeploymentByName(bytes32 name) external view override returns (Deployment memory) {
        uint256 i = _byName[name];
        if (i == 0) revert UnknownName(name);
        return _deployments[i - 1];
    }

    /// @inheritdoc ITriptychFactory
    function isPositionManager(address positionManager) public view override returns (bool) {
        return _isPositionManager[positionManager];
    }

    /// @inheritdoc ITriptychFactory
    function setPendingAdmin(address newPendingAdmin) external override onlyAdmin {
        emit NewPendingAdmin(pendingAdmin, newPendingAdmin);
        pendingAdmin = newPendingAdmin;
    }

    /// @inheritdoc ITriptychFactory
    function acceptAdmin() external override {
        if (msg.sender != pendingAdmin) revert NotPendingAdmin();
        emit NewAdmin(admin, msg.sender);
        emit NewPendingAdmin(msg.sender, address(0));
        admin = msg.sender;
        pendingAdmin = address(0);
    }

    /// @inheritdoc ITriptychFactory
    function setGuardian(address newGuardian) external override onlyAdmin {
        emit NewGuardian(guardian, newGuardian);
        guardian = newGuardian;
    }

    /// @inheritdoc ITriptychFactory
    function setProtocolReserves(address newProtocolReserves) external override onlyAdmin {
        if (newProtocolReserves == address(0)) revert ZeroAddress();
        emit NewProtocolReserves(protocolReserves, newProtocolReserves);
        protocolReserves = newProtocolReserves;
    }

    /// @inheritdoc ITriptychFactory
    function positionManagerAddress(bytes32 name) public view override returns (address) {
        return IPositionManagerDeployer(positionManagerDeployer).positionManagerAddress(name, address(this));
    }

    /// @inheritdoc ITriptychFactory
    function deploy(bytes32 name, bool isolated) external override onlyAdmin returns (Deployment memory d) {
        if (_byName[name] != 0) revert NameTaken(name);

        address positionManager = positionManagerAddress(name);

        d.name = name;
        d.isolated = isolated;
        d.marketManager = IMarketManagerDeployer(marketManagerDeployer).deploy(oracle, riskConfig, positionManager);
        d.positionManager =
            IPositionManagerDeployer(positionManagerDeployer).deploy(name, oracle, riskConfig, d.marketManager);
        if (d.positionManager != positionManager) {
            revert PositionManagerAddressMismatch(positionManager, d.positionManager);
        }

        _deployments.push(d);
        _byName[name] = _deployments.length;
        _isPositionManager[d.positionManager] = true;

        emit DeploymentCreated(_deployments.length - 1, name, d.marketManager, d.positionManager, isolated);
    }

    /// @inheritdoc ITriptychFactory
    function addAdapter(bytes32 name, address adapter) external override onlyAdmin returns (uint256 adapterIndex) {
        uint256 i = _byName[name];
        if (i == 0) revert UnknownName(name);
        Deployment storage d = _deployments[i - 1];
        address positionManager = d.positionManager;
        if (adapter.code.length == 0 || ITriptychAdapter(adapter).positionManager() != positionManager) {
            revert AdapterMismatch(adapter, positionManager);
        }
        if (d.isolated && ITriptychPositionManager(positionManager).adaptersLength() != 0) revert Isolated();

        adapterIndex = ITriptychPositionManager(positionManager).addAdapter(adapter);
        ITriptychRiskConfig(riskConfig).addDex(adapter);

        emit AdapterAdded(name, adapter, adapterIndex);
    }
}
