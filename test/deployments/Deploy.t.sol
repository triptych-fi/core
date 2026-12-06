// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {UniswapV4Adapter} from "../../src/adapters/UniswapV4Adapter.sol";
import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychAutomator} from "../../src/interfaces/ITriptychAutomator.sol";
import {ITriptychFactory} from "../../src/interfaces/ITriptychFactory.sol";
import {ITriptychMarketManager} from "../../src/interfaces/ITriptychMarketManager.sol";
import {ITriptychRiskConfig} from "../../src/interfaces/ITriptychRiskConfig.sol";
import {ACTION_BORROW} from "../../src/libraries/Constants.sol";
import {TriptychFactory} from "../../src/modules/TriptychFactory.sol";
import {TriptychOracle} from "../../src/modules/TriptychOracle.sol";
import {TriptychRiskConfig} from "../../src/modules/TriptychRiskConfig.sol";
import {MarketManagerDeployer} from "../../src/modules/deployers/MarketManagerDeployer.sol";
import {PositionManagerDeployer} from "../../src/modules/deployers/PositionManagerDeployer.sol";
import {TriptychAutomator} from "../../src/periphery/TriptychAutomator.sol";
import {TriptychBaseRouter} from "../../src/periphery/TriptychBaseRouter.sol";
import {TriptychLens} from "../../src/periphery/TriptychLens.sol";
import {TriptychUniswapV3Router} from "../../src/periphery/routers/TriptychUniswapV3Router.sol";
import {Currency} from "../../src/types/Currency.sol";
import {MockAdapter} from "../mocks/Mocks.sol";
import {Set, deploySet} from "../utils/DeploySet.sol";
import {Test} from "forge-std/Test.sol";

/// @notice TriptychFactory deploys sets (market manager, position manager) through the deployers and adds their adapters
contract DeployTest is Test {
    TriptychFactory factory;
    TriptychOracle oracle;

    function setUp() public {
        factory = new TriptychFactory(
            address(this),
            address(0xBEEF),
            address(0xDA0),
            address(new MarketManagerDeployer()),
            address(new PositionManagerDeployer())
        );
        oracle = TriptychOracle(factory.oracle());
    }

    /// @dev A MockAdapter for the set `name` will be (deployed first, at the position manager's future address)
    function _adapter(TriptychFactory f, bytes32 name) internal returns (address) {
        return address(new MockAdapter(f.positionManagerAddress(name)));
    }

    /// @dev A set with a MockAdapter
    function _deploy(TriptychFactory f, bytes32 name) internal returns (Set memory) {
        return deploySet(f, name, _adapter(f, name));
    }

    function test_deployWiresEverything() public {
        Set memory d = _deploy(factory, "Uniswap");
        TriptychMarketManager marketManager = TriptychMarketManager(d.marketManager);
        TriptychPositionManager positionManager = TriptychPositionManager(d.positionManager);

        assertEq(address(marketManager.positionManager()), d.positionManager);
        assertEq(address(positionManager.marketManager()), d.marketManager);
        assertEq(positionManager.riskConfig(), factory.riskConfig());
        assertEq(TriptychMarketManager(d.marketManager).riskConfig(), factory.riskConfig());
        assertTrue(TriptychRiskConfig(factory.riskConfig()).isDex(d.adapter));
        assertEq(positionManager.oracle(), address(oracle));
        assertEq(positionManager.factory(), address(factory));
        assertTrue(factory.isPositionManager(d.positionManager));
        assertEq(factory.getDeploymentByName("Uniswap").positionManager, d.positionManager);
        assertTrue(positionManager.supportsInterface(0x0f632fb3));
        assertEq(positionManager.adapterAt(0), d.adapter);
        assertEq(MockAdapter(d.adapter).positionManager(), d.positionManager);
        assertEq(positionManager.adaptersLength(), 1);
        assertTrue(factory.getDeploymentByName("Uniswap").isolated);

        // Periphery wires to one deployment
        TriptychBaseRouter triptychRouter =
            new TriptychUniswapV3Router(d.adapter, address(0x3E7), address(0xFAC), address(0));
        assertEq(address(triptychRouter.marketManager()), d.marketManager);
        assertEq(
            new TriptychAutomator(d.positionManager, address(triptychRouter), 50).positionManager(), d.positionManager
        );
        // An automator only on its own deployment's router
        vm.expectRevert(ITriptychAutomator.WrongRouter.selector);
        new TriptychAutomator(address(0xC011), address(triptychRouter), 50);
        assertEq(new TriptychLens(d.adapter).positionManager(), d.positionManager);
    }

    /// @dev The oracle is the factory's own from its constructor: no setter, so it can never be swapped
    function test_factoryCreatesItsOracle() public {
        TriptychFactory fresh = new TriptychFactory(
            address(this),
            address(0xBEEF),
            address(0xDA0),
            address(new MarketManagerDeployer()),
            address(new PositionManagerDeployer())
        );
        assertEq(TriptychOracle(fresh.oracle()).factory(), address(fresh));
        Set memory d = deploySet(fresh, "Uniswap", _adapter(fresh, "Uniswap"));
        assertEq(TriptychPositionManager(d.positionManager).oracle(), fresh.oracle());
    }

    function test_eachDeploymentIsSeparate() public {
        Set memory uni = _deploy(factory, "Uniswap");
        Set memory ekubo = _deploy(factory, "Ekubo");

        assertTrue(uni.marketManager != ekubo.marketManager);
        assertTrue(uni.positionManager != ekubo.positionManager);
        assertEq(
            TriptychPositionManager(ekubo.positionManager).riskConfig(),
            TriptychPositionManager(uni.positionManager).riskConfig(),
            "one risk config"
        );
        assertEq(factory.deploymentsLength(), 2);
        assertEq(factory.getDeployment(1).positionManager, ekubo.positionManager);
    }

    /// @dev One risk config: a token's risk is one setting for every DEX, fees and pauses are per DEX
    function test_riskConfig_tokenRiskSharedTheRestPerDex() public {
        Set memory uni = _deploy(factory, "Uniswap");
        Set memory ekubo = _deploy(factory, "Ekubo");
        TriptychRiskConfig risk = TriptychRiskConfig(factory.riskConfig());

        address weth = address(0xE7);
        risk.setTokenRisk(Currency.wrap(weth), 1.15e18, 1.08e18, true);
        risk.setTokenRisk(Currency.wrap(weth), 1.1e18, 1.03e18, true);
        risk.setBorrowFee(uni.adapter, 0.001e18);
        risk.setPaused(uni.adapter, ACTION_BORROW, true);

        assertEq(risk.tokenRisk(Currency.wrap(weth)).sigmaWad, 1.1e18, "lowered once, for every DEX");
        assertEq(risk.tokenRisk(Currency.wrap(weth)).penaltyWad, 1.03e18);
        (uint256 sigma0,, uint256 penalty) = risk.pairRisk(Currency.wrap(weth), Currency.wrap(address(0xB7C)));
        assertEq(sigma0, 1.1e18, "every DEX's health check reads the same sigma");
        assertEq(penalty, 1.03e18);
        assertEq(risk.tokenRisk(Currency.wrap(address(0xB7C))).sigmaWad, 0, "unlisted");
        assertEq(risk.borrowFeeWad(ekubo.adapter), 0);
        assertTrue(risk.isPaused(uni.adapter, ACTION_BORROW));
        assertFalse(risk.isPaused(ekubo.adapter, ACTION_BORROW), "pausing one DEX leaves the others running");
    }

    /// @dev Only the factory adds a DEX (as it deploys the set), once; nothing can be set for an address it didn't add
    function test_riskConfig_onlyAddedDexes() public {
        Set memory uni = _deploy(factory, "Uniswap");
        TriptychRiskConfig risk = TriptychRiskConfig(factory.riskConfig());

        vm.expectRevert(ITriptychRiskConfig.NotFactory.selector);
        risk.addDex(address(0xD3C));
        vm.prank(address(factory));
        vm.expectRevert(abi.encodeWithSelector(ITriptychRiskConfig.DexAlreadyAdded.selector, uni.adapter));
        risk.addDex(uni.adapter);

        // The next set's adapter can't be configured before the factory deploys its set
        address next = _adapter(factory, "Ekubo");
        vm.expectRevert(abi.encodeWithSelector(ITriptychRiskConfig.UnknownDex.selector, next));
        risk.setBorrowFee(next, 0);
        vm.expectRevert(abi.encodeWithSelector(ITriptychRiskConfig.UnknownDex.selector, next));
        risk.setPaused(next, ACTION_BORROW, true);
    }

    function test_deploy_onlyAdminAndUniqueNames() public {
        _deploy(factory, "Uniswap");
        vm.expectRevert(abi.encodeWithSelector(ITriptychFactory.NameTaken.selector, bytes32("Uniswap")));
        factory.deploy("Uniswap", true);

        vm.prank(address(0xBAD));
        vm.expectRevert(ITriptychFactory.NotAdmin.selector);
        factory.deploy("Ekubo", true);

        vm.expectRevert(abi.encodeWithSelector(ITriptychFactory.UnknownName.selector, bytes32("Ekubo")));
        factory.getDeploymentByName("Ekubo");
    }

    /// @dev Every link in a set is an immutable set at construction: the position manager's address is known first
    ///      (CREATE2), the adapter and the market manager are created with it, then the position manager with theirs. There is
    ///      no setter anywhere, so nothing (the admin included) can re-point any of them
    function test_setIsWiredImmutablyBothWays() public {
        Set memory uni = _deploy(factory, "Uniswap");
        Set memory ekubo = _deploy(factory, "Ekubo");

        assertEq(
            uni.positionManager,
            PositionManagerDeployer(factory.positionManagerDeployer())
                .positionManagerAddress("Uniswap", address(factory))
        );
        assertEq(address(TriptychMarketManager(uni.marketManager).positionManager()), uni.positionManager);
        assertEq(address(TriptychPositionManager(uni.positionManager).marketManager()), uni.marketManager);
        assertEq(TriptychPositionManager(uni.positionManager).adapterAt(0), uni.adapter);
        assertEq(MockAdapter(uni.adapter).positionManager(), uni.positionManager);
        assertTrue(uni.adapter != ekubo.adapter && uni.positionManager != ekubo.positionManager, "each set has its own");
        assertEq(TriptychPositionManager(ekubo.positionManager).adapterAt(0), ekubo.adapter);
    }

    /// @dev A set is only created around an adapter built for its position manager's address: one built for another
    ///      set's (or no contract at all) is refused
    function test_addAdapter_revertsOnAnAdapterForAnotherPositionManager() public {
        factory.deploy("Uniswap", true);
        MockAdapter forEkubo = new MockAdapter(factory.positionManagerAddress("Ekubo"));
        vm.expectRevert(
            abi.encodeWithSelector(
                ITriptychFactory.AdapterMismatch.selector, address(forEkubo), factory.positionManagerAddress("Uniswap")
            )
        );
        factory.addAdapter("Uniswap", address(forEkubo));

        // Not a contract
        vm.expectPartialRevert(ITriptychFactory.AdapterMismatch.selector);
        factory.addAdapter("Uniswap", address(0xAD));
        assertEq(TriptychPositionManager(factory.positionManagerAddress("Uniswap")).adaptersLength(), 0);
    }

    /// @dev A set made through the deployers by anyone but the factory points at that caller, lands elsewhere (the
    ///      caller is in the salt) and isn't registered. (A lookalike can still be deployed directly; the registry is
    ///      what says which sets are Triptych's.)
    function test_deployersMakeTheCallerTheFactory() public {
        PositionManagerDeployer positionManagerDeployer = PositionManagerDeployer(factory.positionManagerDeployer());
        address attacker = address(0xBAD);
        vm.startPrank(attacker);
        address risk = address(new TriptychRiskConfig(attacker));
        address predicted = positionManagerDeployer.positionManagerAddress("Uniswap", attacker);
        address marketManager =
            MarketManagerDeployer(factory.marketManagerDeployer()).deploy(address(oracle), risk, predicted);
        address positionManager = positionManagerDeployer.deploy("Uniswap", address(oracle), risk, marketManager);
        vm.stopPrank();

        assertEq(positionManager, predicted);
        assertTrue(positionManager != positionManagerDeployer.positionManagerAddress("Uniswap", address(factory)));
        assertEq(TriptychMarketManager(marketManager).factory(), attacker);
        assertEq(TriptychPositionManager(positionManager).factory(), attacker);
        // Both halves were wired from their deployer's parameters, read once in TriptychCore
        assertEq(address(TriptychMarketManager(marketManager).positionManager()), positionManager);
        assertEq(address(TriptychPositionManager(positionManager).marketManager()), marketManager);
        // A set starts with no adapter: only its factory (here the attacker) adds one
        assertEq(TriptychPositionManager(positionManager).adaptersLength(), 0);
        assertFalse(factory.isPositionManager(positionManager));
    }

    function test_v4AdapterIsWiredToItsSet() public {
        Set memory uni = deploySet(
            factory,
            "Uniswap v4",
            address(new UniswapV4Adapter(factory.positionManagerAddress("Uniswap v4"), address(0x3), address(0x6)))
        );
        UniswapV4Adapter v4 = UniswapV4Adapter(payable(uni.adapter));
        assertEq(v4.positionManager(), uni.positionManager);
        assertEq(address(v4.poolManager()), address(0x3));
    }

    function test_ids() public pure {
        address usdc = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
        assertEq(Currency.wrap(usdc).toId(), uint256(uint160(usdc)));
    }

    /*  ================================================
                           size limit
        ================================================  */

    uint256 constant EIP170_LIMIT = 24_576;

    /// @dev Every contract that goes onchain stays under the EIP-170 limit (the core deploys through deployers, which
    ///      carry its creation code, so the deployers are checked too)
    function test_everyContractFitsTheSizeLimit() public {
        Set memory d = _deploy(factory, "Uniswap");
        _assertFits("TriptychMarketManager", d.marketManager.code.length);
        _assertFits("TriptychPositionManager", d.positionManager.code.length);
        _assertFits("TriptychRiskConfig", factory.riskConfig().code.length);
        _assertFits("TriptychFactory", address(factory).code.length);
        _assertFits("TriptychOracle", address(oracle).code.length);

        string[11] memory artifacts = [
            "MarketManagerDeployer.sol:MarketManagerDeployer",
            "PositionManagerDeployer.sol:PositionManagerDeployer",
            "UniswapV3Adapter.sol:UniswapV3Adapter",
            "UniswapV4Adapter.sol:UniswapV4Adapter",
            "FablesAdapter.sol:FablesAdapter",
            "TriptychUniswapV3Router.sol:TriptychUniswapV3Router",
            "TriptychUniswapV4Router.sol:TriptychUniswapV4Router",
            "TriptychFablesRouter.sol:TriptychFablesRouter",
            "TriptychLens.sol:TriptychLens",
            "TriptychAutomator.sol:TriptychAutomator",
            "TimelockController.sol:TimelockController"
        ];
        for (uint256 i; i < artifacts.length; ++i) {
            _assertFits(artifacts[i], vm.getDeployedCode(artifacts[i]).length);
        }
    }

    function _assertFits(string memory name, uint256 size) internal pure {
        assertLe(size, EIP170_LIMIT, string.concat(name, " is over 24KB"));
    }
}
