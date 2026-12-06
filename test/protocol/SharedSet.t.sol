// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychAutomator} from "../../src/interfaces/ITriptychAutomator.sol";
import {ITriptychCore} from "../../src/interfaces/ITriptychCore.sol";
import {ITriptychFactory} from "../../src/interfaces/ITriptychFactory.sol";
import {ITriptychLens} from "../../src/interfaces/ITriptychLens.sol";
import {ITriptychPositionManager} from "../../src/interfaces/ITriptychPositionManager.sol";
import {ITriptychRiskConfig} from "../../src/interfaces/ITriptychRiskConfig.sol";
import {ITriptychRouter} from "../../src/interfaces/ITriptychRouter.sol";
import {ACTION_BORROW, ACTION_OPEN, ACTION_SUPPLY} from "../../src/libraries/Constants.sol";
import {TriptychAutomator} from "../../src/periphery/TriptychAutomator.sol";
import {TriptychLens} from "../../src/periphery/TriptychLens.sol";
import {Currency} from "../../src/types/Currency.sol";
import {MockAdapter, MockAggregator, MockSwapRouter} from "../mocks/Mocks.sol";
import {HubFixture} from "../utils/HubFixture.sol";
import {lockLiquidator} from "../utils/LockLiquidator.sol";
import {RouterPlan} from "../utils/RouterPlan.sol";
import {UsdPrices} from "../utils/UsdPrices.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

/**
 *  @notice A set that isn't isolated (the Core set): one position manager and one market
 *          manager shared by the adapters the factory's admin adds. Each position belongs to the adapter it was
 *          opened through, and every adapter's positions borrow from the same markets. The fixture's own set
 *          ("Uniswap") is isolated: the factory adds it one adapter and no more.
 */
contract SharedSetTest is HubFixture {
    using RouterPlan for RouterPlan.Plan;

    /// @dev The second adapter's ids: its index in the top byte
    uint256 constant SECOND = 1 << 248;

    TriptychPositionManager shared;
    TriptychMarketManager lending;
    MockAdapter first;
    MockAdapter second;
    Currency usdcMarket;
    Currency wethMarket;
    uint256 firstId; // Alice's, through `first`
    uint256 secondId; // Alice's, through `second`

    function setUp() public override {
        super.setUp();
        usdcMarket = Currency.wrap(address(usdc));
        wethMarket = Currency.wrap(address(weth));

        ITriptychFactory.Deployment memory d = factory.deploy("Core", false);
        shared = TriptychPositionManager(d.positionManager);
        lending = TriptychMarketManager(d.marketManager);
        first = _addAdapter();
        second = _addAdapter();

        lending.createMarket(usdcMarket);
        lending.setReserveFactor(usdcMarket, 0.1e18);
        lending.createMarket(wethMarket);
        lending.setReserveFactor(wethMarket, 0.1e18);
        weth.mint(BOB, 1_000e18);
        vm.startPrank(BOB);
        usdc.approve(address(lending), type(uint256).max);
        weth.approve(address(lending), type(uint256).max);
        lending.supply(usdcMarket, 1_000_000e6, BOB);
        lending.supply(wethMarket, 1_000e18, BOB);
        vm.stopPrank();

        firstId = _openThrough(first, ALICE);
        secondId = _openThrough(second, ALICE);
    }

    /*  ================================================
                            Helpers
        ================================================  */

    function _addAdapter() internal returns (MockAdapter adapter_) {
        adapter_ = new MockAdapter(address(shared));
        factory.addAdapter("Core", address(adapter_));
        adapter_.setPoolSqrtPrice(UsdPrices.sqrtPriceX96(2000e18, 1e18, 18, 6));
    }

    function _openThrough(MockAdapter adapter_, address who) internal returns (uint256 newId) {
        bytes memory data =
            abi.encode(address(weth), address(usdc), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, L);
        vm.prank(who);
        (newId,,,,,) = shared.open(address(adapter_), who, who, data);
    }

    function _borrowUsdc(uint256 positionId, uint256 amount) internal {
        vm.prank(ALICE);
        shared.borrow(ALICE, positionId, usdcMarket, amount, ALICE);
    }

    /// @dev USDC worth `fraction` of one of Alice's positions (both are the same size)
    function _usdcOf(uint256 fraction) internal view returns (uint256) {
        return shared.health(ALICE, firstId).collateralUsdWad * fraction / 1e18 / 1e12;
    }

    /*  ================================================
                       Adapters and position ids
        ================================================  */

    function test_eachAdapterCountsItsOwnIds() public {
        assertEq(shared.adaptersLength(), 2);
        assertEq(shared.adapterAt(0), address(first));
        assertEq(shared.adapterAt(1), address(second));
        assertEq(shared.adapterAt(2), address(0));

        assertEq(firstId, 1);
        assertEq(secondId, SECOND | 1);
        assertEq(shared.adapterOf(firstId), address(first));
        assertEq(shared.adapterOf(secondId), address(second));
        assertEq(shared.nextPositionId(address(first)), 2);
        assertEq(shared.nextPositionId(address(second)), SECOND | 2);

        assertEq(_openThrough(second, BOB), SECOND | 2);
        assertEq(shared.nextPositionId(address(first)), 2);
        // Each adapter holds its own positions, under the position manager's id
        assertEq(first.shape(firstId).liquidity, L);
        assertEq(second.shape(secondId).liquidity, L);
        assertEq(first.shape(secondId).liquidity, 0);
    }

    function test_open_onlyThroughTheSetsAdapters() public {
        bytes memory data =
            abi.encode(address(weth), address(usdc), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, L);
        // Another set's adapter is not this set's
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.UnknownAdapter.selector, address(adapter)));
        vm.prank(ALICE);
        shared.open(address(adapter), ALICE, ALICE, data);
    }

    function test_unopenedIdsOfAnyAdapterAreNotPositions() public {
        uint256[3] memory unknown = [uint256(SECOND), SECOND | 2, (2 << 248) | 1];
        for (uint256 i; i < unknown.length; ++i) {
            vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.PositionNotFound.selector, unknown[i]));
            vm.prank(ALICE);
            shared.borrow(ALICE, unknown[i], usdcMarket, 1e6, ALICE);
        }
    }

    function test_addAdapter_adminOnlyAndOnce() public {
        MockAdapter third = new MockAdapter(address(shared));

        vm.expectRevert(ITriptychFactory.NotAdmin.selector);
        vm.prank(ALICE);
        factory.addAdapter("Core", address(third));

        // Straight on the position manager: the factory only
        vm.expectRevert(ITriptychPositionManager.NotFactory.selector);
        shared.addAdapter(address(third));

        vm.expectRevert(abi.encodeWithSelector(ITriptychFactory.UnknownName.selector, bytes32("Nope")));
        factory.addAdapter("Nope", address(third));

        // An adapter built for another position manager
        vm.expectRevert(
            abi.encodeWithSelector(ITriptychFactory.AdapterMismatch.selector, address(adapter), address(shared))
        );
        factory.addAdapter("Core", address(adapter));

        vm.expectEmit(address(shared));
        emit ITriptychPositionManager.AdapterAdded(2, address(third));
        assertEq(factory.addAdapter("Core", address(third)), 2);
        assertTrue(riskConfig.isDex(address(third)));

        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.AdapterAlreadyAdded.selector, address(third)));
        factory.addAdapter("Core", address(third));
    }

    /// @dev The flag is the factory's alone, and only the factory can add an adapter to a position manager
    function test_isolatedSet_takesOneAdapter() public {
        assertTrue(factory.getDeploymentByName("Uniswap").isolated);
        assertFalse(factory.getDeploymentByName("Core").isolated);

        MockAdapter another = new MockAdapter(address(positionManager));
        vm.expectRevert(ITriptychFactory.Isolated.selector);
        factory.addAdapter("Uniswap", address(another));

        vm.expectRevert(ITriptychPositionManager.NotFactory.selector);
        positionManager.addAdapter(address(another));
    }

    function test_newSetHasNoAdapterUntilOneIsAdded() public {
        ITriptychFactory.Deployment memory d = factory.deploy("Empty", true);
        TriptychPositionManager empty = TriptychPositionManager(d.positionManager);
        assertEq(empty.adaptersLength(), 0);
        assertEq(empty.adapterAt(0), address(0));

        bytes memory data =
            abi.encode(address(weth), address(usdc), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, L);
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.UnknownAdapter.selector, address(0)));
        empty.open(address(0), ALICE, ALICE, data);
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.PositionNotFound.selector, 1));
        vm.prank(ALICE);
        empty.borrow(ALICE, 1, usdcMarket, 1e6, ALICE);
    }

    /*  ================================================
                        Settings per adapter
        ================================================  */

    function test_pauses_borrowAndOpenPerAdapter_supplyPerSet() public {
        riskConfig.setPaused(address(first), ACTION_BORROW, true);
        riskConfig.setPaused(address(first), ACTION_OPEN, true);

        vm.expectRevert(abi.encodeWithSelector(ITriptychCore.Paused.selector, ACTION_BORROW));
        _borrowUsdc(firstId, 1e6);
        _borrowUsdc(secondId, 1e6);

        bytes memory data =
            abi.encode(address(weth), address(usdc), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, L);
        vm.expectRevert(abi.encodeWithSelector(ITriptychCore.Paused.selector, ACTION_OPEN));
        vm.prank(BOB);
        shared.open(address(first), BOB, BOB, data);
        _openThrough(second, BOB);

        // Supply is the set's: paused by its position manager, never by an adapter
        vm.expectRevert(abi.encodeWithSelector(ITriptychRiskConfig.UnknownSet.selector, address(first)));
        riskConfig.setPaused(address(first), ACTION_SUPPLY, true);
        riskConfig.setPaused(address(shared), ACTION_SUPPLY, true);
        vm.expectRevert(abi.encodeWithSelector(ITriptychCore.Paused.selector, ACTION_SUPPLY));
        vm.prank(BOB);
        lending.supply(usdcMarket, 1e6, BOB);
        // The other set's supply is its own
        usdc.mint(BOB, 1e6);
        vm.prank(BOB);
        marketManager.supply(usdcMarket, 1e6, BOB);
    }

    function test_borrowFee_isThePositionsAdapters() public {
        riskConfig.setBorrowFee(address(second), 0.001e18);

        _borrowUsdc(firstId, 1_000e6);
        _borrowUsdc(secondId, 1_000e6);
        assertEq(lending.debtOf(ALICE, firstId, usdcMarket), 1_000e6);
        assertEq(lending.debtOf(ALICE, secondId, usdcMarket), 1_001e6);
    }

    function test_health_readsThePositionsOwnAdapter() public {
        uint256 debt = _usdcOf(0.8e18);
        _borrowUsdc(secondId, debt);
        ethFeed.set(1600e8, block.timestamp);

        usdc.mint(CAROL, debt);
        vm.prank(CAROL);
        (uint256 seized,) = lockLiquidator().liquidate(shared, ALICE, secondId, address(usdc), debt / 4, CAROL);
        // Units moved in the position manager, and the position's own adapter was told
        assertEq(shared.balanceOf(CAROL, secondId), seized);
        assertEq(shared.balanceOf(ALICE, secondId), L - seized);
        assertEq(shared.balanceOf(CAROL, firstId), 0);

        // A liquidator redeems what it seized through the same adapter
        vm.prank(CAROL);
        shared.redeem(CAROL, secondId, seized, CAROL, "");
        assertEq(second.shape(secondId).liquidity, L - seized);
        assertEq(first.shape(firstId).liquidity, L);
    }

    /*  ================================================
                             Periphery
        ================================================  */

    function test_router_actsOnItsAdaptersPositionsOnly() public {
        MockSwapRouter firstRouter = new MockSwapRouter(address(first), address(weth), address(0));
        assertEq(address(firstRouter.positionManager()), address(shared));
        assertEq(firstRouter.adapter(), address(first));
        vm.prank(ALICE);
        shared.setOperator(address(firstRouter), true);

        RouterPlan.Plan memory other;
        other = other.redeem(secondId, L / 10, 0, 0);
        vm.expectRevert(ITriptychRouter.NoPosition.selector);
        vm.prank(ALICE);
        firstRouter.execute(other.actions, other.params, block.timestamp, false);

        RouterPlan.Plan memory own;
        own = own.redeem(firstId, L / 10, 0, 0);
        vm.prank(ALICE);
        firstRouter.execute(own.actions, own.params, block.timestamp, false);
        assertEq(shared.balanceOf(ALICE, firstId), L - L / 10);
        assertEq(shared.balanceOf(ALICE, secondId), L);
    }

    function test_lens_readsItsAdaptersPositionsOnly() public {
        TriptychLens lens = new TriptychLens(address(first));
        assertEq(lens.positionManager(), address(shared));

        ITriptychLens.PositionView memory own = lens.getPosition(ALICE, firstId);
        assertEq(own.adapter, address(first));
        assertEq(own.units, L);

        ITriptychLens.PositionView memory other = lens.getPosition(ALICE, secondId);
        assertEq(other.adapter, address(0));
        assertEq(other.units, 0);
    }

    function test_automator_takesOrdersForItsRoutersAdapterOnly() public {
        MockSwapRouter firstRouter = new MockSwapRouter(address(first), address(weth), address(0));
        TriptychAutomator automator = new TriptychAutomator(address(shared), address(firstRouter), 50);

        vm.expectRevert(ITriptychAutomator.InvalidOrder.selector);
        vm.prank(ALICE);
        automator.placeOrder(_stopLossOn(secondId));

        vm.prank(ALICE);
        automator.placeOrder(_stopLossOn(firstId));
    }

    function _stopLossOn(uint256 positionId) internal view returns (ITriptychAutomator.Order memory) {
        return ITriptychAutomator.Order({
            owner: ALICE,
            id: positionId,
            kind: ITriptychAutomator.OrderType.RangeTrigger,
            active: false,
            priceToken: address(weth),
            lowerPriceWad: 1500e18,
            upperPriceWad: 0,
            interval: 0,
            lastExecuted: 0,
            keeperFeeBps: 30,
            maxSlippageBps: 100
        });
    }
}
