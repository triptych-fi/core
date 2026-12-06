// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychAdapter} from "../../src/interfaces/ITriptychAdapter.sol";
import {ITriptychFactory} from "../../src/interfaces/ITriptychFactory.sol";
import {ITriptychPositionManager} from "../../src/interfaces/ITriptychPositionManager.sol";
import {HealthMath} from "../../src/libraries/HealthMath.sol";
import {TriptychFactory} from "../../src/modules/TriptychFactory.sol";
import {TriptychOracle} from "../../src/modules/TriptychOracle.sol";
import {TriptychRiskConfig} from "../../src/modules/TriptychRiskConfig.sol";
import {MarketManagerDeployer} from "../../src/modules/deployers/MarketManagerDeployer.sol";
import {PositionManagerDeployer} from "../../src/modules/deployers/PositionManagerDeployer.sol";
import {Currency} from "../../src/types/Currency.sol";
import {MockAdapter, MockAggregator, MockERC20} from "../mocks/Mocks.sol";
import {Set, deploySet} from "../utils/DeploySet.sol";
import {UsdPrices} from "../utils/UsdPrices.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Test} from "forge-std/Test.sol";

/// @notice The point of one deployment per DEX: a broken or malicious adapter on one DEX can drain that DEX's
///         lenders, and nothing else.
contract IsolationTest is Test {
    address constant ATTACKER = address(0xBAD);
    address constant UNI_LENDER = address(0x1111);
    address constant EKUBO_LENDER = address(0x2222);

    TriptychFactory factory;
    MockERC20 weth;
    MockERC20 usdc;
    Set uni;
    Set ekubo;

    function setUp() public {
        vm.warp(1_000_000);
        factory = new TriptychFactory(
            address(this),
            address(0x6A6D),
            address(0xDA0),
            address(new MarketManagerDeployer()),
            address(new PositionManagerDeployer())
        );
        TriptychOracle oracle = TriptychOracle(factory.oracle());

        weth = new MockERC20("WETH", 18);
        usdc = new MockERC20("USDC", 6);
        oracle.addFeed(Currency.wrap(address(weth)), address(new MockAggregator(8, 2000e8)), 1 days);
        oracle.addFeed(Currency.wrap(address(usdc)), address(new MockAggregator(8, 1e8)), 1 days);

        uni = deploySet(factory, "Uniswap", address(new MockAdapter(factory.positionManagerAddress("Uniswap"))));
        ekubo = deploySet(factory, "Ekubo", address(new MockAdapter(factory.positionManagerAddress("Ekubo"))));

        _setUpDeployment(uni, UNI_LENDER);
        _setUpDeployment(ekubo, EKUBO_LENDER);
    }

    function _setUpDeployment(Set memory d, address lender) internal {
        TriptychMarketManager(d.marketManager).createMarket(Currency.wrap(address(usdc)));
        TriptychMarketManager(d.marketManager).setReserveFactor(Currency.wrap(address(usdc)), 0.1e18);
        TriptychMarketManager(d.marketManager).createMarket(Currency.wrap(address(weth)));
        TriptychMarketManager(d.marketManager).setReserveFactor(Currency.wrap(address(weth)), 0.1e18);
        TriptychRiskConfig risk = TriptychRiskConfig(factory.riskConfig());
        risk.setTokenRisk(Currency.wrap(address(weth)), 1.15e18, 1.05e18, true);
        risk.setTokenRisk(Currency.wrap(address(usdc)), 1.02e18, 1.05e18, true);

        usdc.mint(lender, 1_000_000e6);
        vm.startPrank(lender);
        usdc.approve(d.marketManager, type(uint256).max);
        TriptychMarketManager(d.marketManager).supply(Currency.wrap(address(usdc)), 1_000_000e6, lender);
        vm.stopPrank();
    }

    /// @dev Lists a pair that can borrow USDC on `d`'s MockAdapter (bound at deployment)
    function _allowAdapter(Set memory d) internal returns (MockAdapter adapter) {
        adapter = MockAdapter(d.adapter);
        adapter.setPoolSqrtPrice(UsdPrices.sqrtPriceX96(2000e18, 1e18, 18, 6));
    }

    function _lenderValue(Set memory d, address lender) internal view returns (uint256) {
        TriptychMarketManager b = TriptychMarketManager(d.marketManager);
        return b.convertToAssets(Currency.wrap(address(usdc)), b.balanceOf(lender, Currency.wrap(address(usdc)).toId()));
    }

    function test_maliciousAdapterOnlyDrainsItsOwnDeployment() public {
        // Ekubo's adapter is broken: it reports liquidity that doesn't exist (MockAdapter credits any shape)
        _allowAdapter(ekubo);

        uint256 uniLenderBefore = _lenderValue(uni, UNI_LENDER);
        uint256 uniCashBefore = usdc.balanceOf(uni.marketManager);

        // The attacker opens a fake $2M+ position through it and borrows all of Ekubo's USDC
        vm.startPrank(ATTACKER);
        (uint256 id,,,,,) = TriptychPositionManager(ekubo.positionManager)
            .open(
                ekubo.adapter,
                ATTACKER,
                ATTACKER,
                abi.encode(
                    address(weth), address(usdc), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, uint128(1e17)
                )
            );
        TriptychPositionManager(ekubo.positionManager)
            .borrow(ATTACKER, id, Currency.wrap(address(usdc)), 1_000_000e6, ATTACKER);
        vm.stopPrank();

        assertEq(usdc.balanceOf(ATTACKER), 1_000_000e6, "Ekubo lenders were drained");
        assertEq(usdc.balanceOf(ekubo.marketManager), 0);

        // Uniswap's lenders and cash are untouched
        assertEq(usdc.balanceOf(uni.marketManager), uniCashBefore);
        assertEq(_lenderValue(uni, UNI_LENDER), uniLenderBefore);
        uint256 shares =
            TriptychMarketManager(uni.marketManager).balanceOf(UNI_LENDER, Currency.wrap(address(usdc)).toId());
        vm.prank(UNI_LENDER);
        TriptychMarketManager(uni.marketManager).redeem(Currency.wrap(address(usdc)), shares, UNI_LENDER, UNI_LENDER);
        assertApproxEqAbs(usdc.balanceOf(UNI_LENDER), 1_000_000e6, 1);
    }

    /// @dev A deployment's adapter serves only its own position manager: another deployment's position manager calling it is
    ///      refused by the adapter itself (and `open` takes no adapter, so it could never name one anyway)
    function test_adapterCantBeUsedOnAnotherDeployment() public {
        MockAdapter ekuboAdapter = _allowAdapter(ekubo);
        assertTrue(TriptychPositionManager(uni.positionManager).adapterAt(0) != address(ekuboAdapter));

        vm.prank(uni.positionManager);
        vm.expectRevert(ITriptychAdapter.NotPositionManager.selector);
        ekuboAdapter.deposit(
            1,
            ATTACKER,
            ATTACKER,
            abi.encode(address(weth), address(usdc), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, uint128(1e17))
        );
    }

    function test_marketManagerOnlyLendsToItsOwnPositionManager() public {
        // Even the Ekubo position manager can't borrow from Uniswap's market manager
        vm.prank(ekubo.positionManager);
        vm.expectRevert();
        TriptychMarketManager(uni.marketManager)
            .borrow(uni.adapter, ATTACKER, 1, Currency.wrap(address(usdc)), 1e6, ATTACKER);
    }
}
