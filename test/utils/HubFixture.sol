// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychFactory} from "../../src/interfaces/ITriptychFactory.sol";
import {HealthMath} from "../../src/libraries/HealthMath.sol";
import {TriptychFactory} from "../../src/modules/TriptychFactory.sol";
import {TriptychOracle} from "../../src/modules/TriptychOracle.sol";
import {TriptychRiskConfig} from "../../src/modules/TriptychRiskConfig.sol";
import {MarketManagerDeployer} from "../../src/modules/deployers/MarketManagerDeployer.sol";
import {PositionManagerDeployer} from "../../src/modules/deployers/PositionManagerDeployer.sol";
import {Currency} from "../../src/types/Currency.sol";
import {MockAdapter, MockAggregator, MockERC20, MockLockRouter} from "../mocks/Mocks.sol";
import {lockLiquidator} from "./LockLiquidator.sol";
import {UsdPrices} from "./UsdPrices.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Test} from "forge-std/Test.sol";

/// @dev WETH/USDC markets, a mock adapter, Bob lending and Alice holding a full-range position `id`
abstract contract HubFixture is Test {
    address constant DAO = address(0xDA0);
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA201);
    uint128 constant L = 1e14; // full-range WETH/USDC worth about $8.9k at $2000

    TriptychFactory factory;
    TriptychOracle oracle;
    TriptychRiskConfig riskConfig;
    TriptychMarketManager marketManager;
    TriptychPositionManager positionManager;
    MockAdapter adapter;
    MockLockRouter router;
    MockERC20 weth;
    MockERC20 usdc;
    MockAggregator ethFeed;
    bytes32 pairKey;
    uint256 id; // Alice's position

    function setUp() public virtual {
        vm.warp(1_000_000);
        factory = new TriptychFactory(
            address(this),
            address(0x6A6D),
            DAO,
            address(new MarketManagerDeployer()),
            address(new PositionManagerDeployer())
        );
        oracle = TriptychOracle(factory.oracle());
        adapter = new MockAdapter(factory.positionManagerAddress("Uniswap"));
        riskConfig = TriptychRiskConfig(factory.riskConfig());
        ITriptychFactory.Deployment memory d = factory.deploy("Uniswap", true);
        factory.addAdapter("Uniswap", address(adapter));
        marketManager = TriptychMarketManager(d.marketManager);
        positionManager = TriptychPositionManager(d.positionManager);

        weth = new MockERC20("WETH", 18);
        usdc = new MockERC20("USDC", 6);
        ethFeed = new MockAggregator(8, 2000e8);
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 1 days);
        oracle.addFeed(Currency.wrap(address(usdc)), address(new MockAggregator(8, 1e8)), 1 days);

        marketManager.createMarket(Currency.wrap(address(usdc)));
        marketManager.setReserveFactor(Currency.wrap(address(usdc)), 0.1e18);
        marketManager.createMarket(Currency.wrap(address(weth)));
        marketManager.setReserveFactor(Currency.wrap(address(weth)), 0.1e18);

        adapter.setPoolSqrtPrice(UsdPrices.sqrtPriceX96(2000e18, 1e18, 18, 6));

        riskConfig.setTokenRisk(Currency.wrap(address(weth)), 1.15e18, 1.05e18, true);
        riskConfig.setLiquid(Currency.wrap(address(weth)));
        riskConfig.setTokenRisk(Currency.wrap(address(usdc)), 1.02e18, 1.05e18, true);
        riskConfig.setLiquid(Currency.wrap(address(usdc)));
        pairKey = keccak256(abi.encode(address(adapter), address(weth), address(usdc)));

        // Bob lends
        usdc.mint(BOB, 2_000_000e6);
        weth.mint(BOB, 1_000e18);
        vm.startPrank(BOB);
        usdc.approve(address(marketManager), type(uint256).max);
        weth.approve(address(marketManager), type(uint256).max);
        marketManager.supply(Currency.wrap(address(usdc)), 1_000_000e6, BOB);
        marketManager.supply(Currency.wrap(address(weth)), 1_000e18, BOB);
        vm.stopPrank();

        // Alice opens a full-range WETH/USDC position
        id = _open(ALICE, L);

        router = new MockLockRouter(address(positionManager));
        vm.prank(ALICE);
        positionManager.setOperator(address(router), true);
    }

    /*  ================================================
                            Helpers
        ================================================  */

    function _open(address who, uint128 liquidity) internal returns (uint256 newId) {
        bytes memory data =
            abi.encode(address(weth), address(usdc), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, liquidity);
        vm.prank(who);
        (newId,,,,,) = positionManager.open(address(adapter), who, who, data);
    }

    function _collateralUsd() internal view returns (uint256) {
        return positionManager.health(ALICE, id).collateralUsdWad;
    }

    /// @dev USDC amount worth `fraction` of Alice's collateral
    function _usdcFor(uint256 fraction) internal view returns (uint256) {
        return _collateralUsd() * fraction / 1e18 / 1e12;
    }

    function _borrow(address who, address asset, uint256 amount) internal {
        vm.prank(who);
        positionManager.borrow(who, id, Currency.wrap(asset), amount, who);
    }

    /**
     *  @dev A second holder of Alice's position: units don't transfer, so a liquidation is how they change hands. Alice
     *       borrows 80% of her collateral in USDC, ETH drops 20%, `liquidator` repays a quarter of the debt and gets
     *       units, and the price comes back. Alice keeps the rest of the debt
     */
    function _liquidatePart(address liquidator) internal returns (uint256 seized, uint256 debtLeft) {
        uint256 debt = _usdcFor(0.8e18);
        _borrow(ALICE, address(usdc), debt);
        ethFeed.set(1600e8, block.timestamp);
        usdc.mint(liquidator, debt);
        vm.startPrank(liquidator);
        usdc.approve(address(marketManager), type(uint256).max);
        (seized,) = lockLiquidator().liquidate(positionManager, ALICE, id, address(usdc), debt / 4, liquidator);
        vm.stopPrank();
        ethFeed.set(2000e8, block.timestamp);
        debtLeft = marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc)));
    }

    function _assertSupplyMatchesAdapter(uint256 positionId) internal view {
        uint256 lpId = positionId;
        assertEq(
            positionManager.totalSupply(positionId), adapter.shape(lpId).liquidity, "totalSupply != adapter liquidity"
        );
    }
}
