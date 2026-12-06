// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {MockAggregator, MockStock} from "../mocks/Mocks.sol";
import {HubFixture} from "../utils/HubFixture.sol";
import {lockLiquidator} from "../utils/LockLiquidator.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ITriptychOracle} from "src/interfaces/ITriptychOracle.sol";
import {IUnlockCallback} from "src/interfaces/callback/IUnlockCallback.sol";
import {Currency} from "src/types/Currency.sol";

/// @notice A stock position while the US market is closed: nothing that
///         needs a price runs, every way out works, and it resumes at the open's first price
contract StockMarketHoursTest is HubFixture, IUnlockCallback {
    uint256 constant FRIDAY_NOON = 1_796_403_600; // Friday 2026-12-04 12:00 New York
    uint256 constant SATURDAY_NOON = FRIDAY_NOON + 1 days;
    uint256 constant SUNDAY_20 = FRIDAY_NOON + 56 hours;

    MockStock nvda;
    MockAggregator nvdaFeed;
    MockAggregator usdcFeed;
    uint256 stockId; // Carol's NVDA/USDC position, borrowing USDC and NVDA

    function setUp() public override {
        super.setUp();
        (address feed,,) = oracle.feedOf(Currency.wrap(address(usdc)));
        usdcFeed = MockAggregator(feed);
        _warp(FRIDAY_NOON);

        nvda = new MockStock("NVDA");
        nvdaFeed = new MockAggregator(8, 180e8);
        oracle.addPausableFeed(Currency.wrap(address(nvda)), address(nvdaFeed), 25 hours, true);
        marketManager.createMarket(Currency.wrap(address(nvda)));
        marketManager.setReserveFactor(Currency.wrap(address(nvda)), 0.1e18);
        riskConfig.setTokenRisk(Currency.wrap(address(nvda)), 1.33e18, 1.05e18, true);

        nvda.mint(BOB, 10_000e18);
        vm.startPrank(BOB);
        nvda.approve(address(marketManager), type(uint256).max);
        marketManager.supply(Currency.wrap(address(nvda)), 10_000e18, BOB);
        vm.stopPrank();

        bytes memory data =
            abi.encode(address(nvda), address(usdc), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, uint128(1e15));
        vm.startPrank(CAROL);
        (stockId,,,,,) = positionManager.open(address(adapter), CAROL, CAROL, data);
        positionManager.borrow(CAROL, stockId, Currency.wrap(address(usdc)), 5_000e6, CAROL);
        positionManager.borrow(CAROL, stockId, Currency.wrap(address(nvda)), 10e18, CAROL);
        // This contract closes for her inside one lock
        positionManager.setOperator(address(this), true);
        vm.stopPrank();

        usdc.mint(address(this), 10_000e6);
        nvda.mint(address(this), 100e18);
        usdc.approve(address(marketManager), type(uint256).max);
        nvda.approve(address(marketManager), type(uint256).max);
    }

    /// @dev The crypto feeds keep posting through the weekend
    function _warp(uint256 time) internal {
        vm.warp(time);
        ethFeed.set(2000e8, time);
        usdcFeed.set(1e8, time);
    }

    function _closed() internal view returns (bytes memory) {
        return abi.encodeWithSelector(ITriptychOracle.MarketClosed.selector, address(nvda));
    }

    /// @dev Redeems `units` of Carol's position first, then repays `usdcAssets` and `nvdaAssets` of its debts
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (uint256 units, uint256 usdcAssets, uint256 nvdaAssets) = abi.decode(data, (uint256, uint256, uint256));
        positionManager.redeem(CAROL, stockId, units, CAROL, "");
        marketManager.repay(CAROL, stockId, Currency.wrap(address(usdc)), usdcAssets);
        marketManager.repay(CAROL, stockId, Currency.wrap(address(nvda)), nvdaAssets);
        return "";
    }

    function test_closedMarket_nothingThatNeedsAPriceRuns() public {
        _warp(SATURDAY_NOON);
        uint256 units = positionManager.balanceOf(CAROL, stockId);

        vm.startPrank(CAROL);
        vm.expectRevert(_closed());
        positionManager.borrow(CAROL, stockId, Currency.wrap(address(usdc)), 100e6, CAROL);
        vm.expectRevert(_closed());
        positionManager.borrow(CAROL, stockId, Currency.wrap(address(nvda)), 1e18, CAROL);
        vm.expectRevert(_closed());
        positionManager.redeem(CAROL, stockId, units / 10, CAROL, "");
        vm.stopPrank();

        vm.prank(BOB);
        vm.expectRevert(_closed());
        lockLiquidator().liquidate(positionManager, CAROL, stockId, address(usdc), type(uint256).max, BOB);
    }

    /// @dev Collateral leaving with debt left behind is checked at the lock's end, and that needs the price
    function test_closedMarket_noDeleverageThatLeavesDebt() public {
        _warp(SATURDAY_NOON);
        uint256 units = positionManager.balanceOf(CAROL, stockId);

        vm.expectRevert(_closed());
        positionManager.unlock(abi.encode(units / 2, 2_500e6, 5e18));
    }

    /// @dev Redeemed first and repaid in full in the same lock: no debt is left to check, so no price is read
    function test_closedMarket_fullCloseInOneLock() public {
        _warp(SATURDAY_NOON);
        uint256 units = positionManager.balanceOf(CAROL, stockId);

        positionManager.unlock(abi.encode(units, type(uint256).max, type(uint256).max));

        assertEq(positionManager.balanceOf(CAROL, stockId), 0);
        assertEq(marketManager.debtOf(CAROL, stockId, Currency.wrap(address(usdc))), 0);
        assertEq(marketManager.debtOf(CAROL, stockId, Currency.wrap(address(nvda))), 0);
    }

    /// @dev Adding collateral, repaying a part, collecting, leaving once debt-free, and lenders' withdrawals all work
    function test_closedMarket_everyWayOutStillWorks() public {
        _warp(SATURDAY_NOON);

        adapter.setNextIncrease(1e14);
        vm.startPrank(CAROL);
        positionManager.increaseLiquidity(CAROL, stockId, CAROL, "");
        usdc.mint(CAROL, 100e6);
        usdc.approve(address(marketManager), type(uint256).max);
        marketManager.repay(CAROL, stockId, Currency.wrap(address(usdc)), 1_000e6);
        assertApproxEqAbs(marketManager.debtOf(CAROL, stockId, Currency.wrap(address(usdc))), 4_000e6, 1e6);
        marketManager.repay(CAROL, stockId, Currency.wrap(address(usdc)), type(uint256).max);
        nvda.mint(CAROL, 1e18);
        nvda.approve(address(marketManager), type(uint256).max);
        marketManager.repay(CAROL, stockId, Currency.wrap(address(nvda)), type(uint256).max);
        adapter.collectFees(CAROL, stockId, CAROL);
        uint256 units = positionManager.balanceOf(CAROL, stockId);
        positionManager.redeem(CAROL, stockId, units, CAROL, "");
        vm.stopPrank();
        assertEq(positionManager.balanceOf(CAROL, stockId), 0);

        uint256 nvdaShares = marketManager.balanceOf(BOB, Currency.wrap(address(nvda)).toId()) / 2;
        vm.prank(BOB);
        marketManager.redeem(Currency.wrap(address(nvda)), nvdaShares, BOB, BOB);
    }

    /// @dev Sunday 20:00: open again, and it waits for the feed's first round. A gap past the cushion is then
    ///      liquidated at the new price
    function test_closedMarket_resumesAtTheFirstNewPrice() public {
        _warp(SUNDAY_20);
        vm.prank(CAROL);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(nvda)));
        positionManager.borrow(CAROL, stockId, Currency.wrap(address(usdc)), 100e6, CAROL);

        nvdaFeed.set(180e8, SUNDAY_20);
        vm.prank(CAROL);
        positionManager.borrow(CAROL, stockId, Currency.wrap(address(usdc)), 100e6, CAROL);

        nvdaFeed.set(1e8, SUNDAY_20);
        usdc.mint(BOB, 10_000e6);
        vm.prank(BOB);
        (uint256 seized,) = lockLiquidator().liquidate(positionManager, CAROL, stockId, address(usdc), 1_000e6, BOB);
        assertGt(seized, 0);
    }
}
