// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {ITriptychAutomator} from "../../src/interfaces/ITriptychAutomator.sol";
import {HealthMath} from "../../src/libraries/HealthMath.sol";
import {TriptychAutomator} from "../../src/periphery/TriptychAutomator.sol";
import {MockERC20, MockSwapRouter} from "../mocks/Mocks.sol";
import {HubFixture} from "../utils/HubFixture.sol";
import {UsdPrices} from "../utils/UsdPrices.sol";

contract TriptychAutomatorTest is HubFixture {
    address constant KEEPER = address(0x4EE9E4);

    TriptychAutomator automator;
    MockSwapRouter swapRouter;

    function setUp() public override {
        super.setUp();
        swapRouter = new MockSwapRouter(positionManager.adapterAt(0), address(weth), address(0));
        automator = new TriptychAutomator(address(positionManager), address(swapRouter), 50);
        vm.prank(ALICE);
        positionManager.setOperator(address(automator), true);
    }

    /*  ================================================
                            Helpers
        ================================================  */

    /// @dev Moves ETH on the oracle and the pool together
    function _setEth(uint256 priceWad) internal {
        ethFeed.set(int256(priceWad / 1e10), block.timestamp);
        adapter.setPoolSqrtPrice(UsdPrices.sqrtPriceX96(priceWad, 1e18, 18, 6));
    }

    function _stopLoss(uint256 lowerPriceWad, uint16 maxSlippageBps) internal returns (uint256 orderId) {
        vm.prank(ALICE);
        orderId = automator.placeOrder(
            ITriptychAutomator.Order({
                owner: ALICE,
                id: id,
                kind: ITriptychAutomator.OrderType.RangeTrigger,
                active: false,
                priceToken: address(weth),
                lowerPriceWad: lowerPriceWad,
                upperPriceWad: 0,
                interval: 0,
                lastExecuted: 0,
                keeperFeeBps: 30,
                maxSlippageBps: maxSlippageBps
            })
        );
    }

    function _autoCompound(uint32 interval, uint16 keeperFeeBps) internal returns (uint256 orderId) {
        return _autoCompound(interval, keeperFeeBps, 200);
    }

    /// @param maxDeviationBps How far the owner lets the pool be from the oracle when a keeper compounds
    function _autoCompound(uint32 interval, uint16 keeperFeeBps, uint16 maxDeviationBps)
        internal
        returns (uint256 orderId)
    {
        vm.prank(ALICE);
        orderId = automator.placeOrder(
            ITriptychAutomator.Order({
                owner: ALICE,
                id: id,
                kind: ITriptychAutomator.OrderType.AutoCompound,
                active: false,
                priceToken: address(0),
                lowerPriceWad: 0,
                upperPriceWad: 0,
                interval: interval,
                lastExecuted: 0,
                keeperFeeBps: keeperFeeBps,
                maxSlippageBps: maxDeviationBps
            })
        );
    }

    function _swapWethToUsdc(uint256 usdcPerEth) internal returns (ITriptychAutomator.SwapParam[] memory swaps) {
        swapRouter.setRate(address(weth), address(usdc), usdcPerEth, 1e18);
        swaps = new ITriptychAutomator.SwapParam[](1);
        swaps[0] = ITriptychAutomator.SwapParam({
            tokenIn: address(weth), tokenOut: address(usdc), amountIn: type(uint256).max, route: ""
        });
    }

    function _execute(uint256 orderId, ITriptychAutomator.SwapParam[] memory swaps) internal {
        vm.prank(KEEPER);
        automator.execute(orderId, swaps);
    }

    /*  ================================================
                         Placing orders
        ================================================  */

    function test_placeOrder_validation() public {
        ITriptychAutomator.Order memory o = ITriptychAutomator.Order({
            owner: ALICE,
            id: id,
            kind: ITriptychAutomator.OrderType.RangeTrigger,
            active: false,
            priceToken: address(weth),
            lowerPriceWad: 1_800e18,
            upperPriceWad: 2_500e18,
            interval: 0,
            lastExecuted: 0,
            keeperFeeBps: 30,
            maxSlippageBps: 100
        });

        vm.expectRevert(ITriptychAutomator.NotOwner.selector);
        automator.placeOrder(o);

        vm.startPrank(ALICE);
        o.keeperFeeBps = 51;
        vm.expectRevert(ITriptychAutomator.FeeTooHigh.selector);
        automator.placeOrder(o);
        o.keeperFeeBps = 30;

        o.lowerPriceWad = 3_000e18; // above upper
        vm.expectRevert(ITriptychAutomator.InvalidOrder.selector);
        automator.placeOrder(o);
        o.lowerPriceWad = 1_800e18;

        o.maxSlippageBps = 1_001;
        vm.expectRevert(ITriptychAutomator.InvalidOrder.selector);
        automator.placeOrder(o);
        o.maxSlippageBps = 100;

        uint256 orderId = automator.placeOrder(o);
        vm.stopPrank();
        assertTrue(automator.getOrder(orderId).active);
    }

    function test_cancelOrder() public {
        uint256 orderId = _stopLoss(1_800e18, 100);
        vm.expectRevert(ITriptychAutomator.NotOwner.selector);
        automator.cancelOrder(orderId);

        vm.prank(ALICE);
        automator.cancelOrder(orderId);
        _setEth(1_700e18);
        assertFalse(automator.canExecute(orderId));
    }

    /*  ================================================
                            Triggers
        ================================================  */

    function test_trigger_onlyWhenOraclePriceCrosses() public {
        uint256 orderId = _stopLoss(1_800e18, 100);
        assertFalse(automator.canExecute(orderId));

        vm.prank(KEEPER);
        vm.expectRevert(abi.encodeWithSelector(ITriptychAutomator.NotExecutable.selector, orderId));
        automator.execute(orderId, new ITriptychAutomator.SwapParam[](0));

        _setEth(1_790e18);
        assertTrue(automator.canExecute(orderId));

        // Not executable once the owner revokes the automator
        vm.prank(ALICE);
        positionManager.setOperator(address(automator), false);
        assertFalse(automator.canExecute(orderId));
    }

    function test_stopLoss_closesWithoutSwap() public {
        // USDC debt smaller than the USDC side of the position: redeeming covers it
        _borrow(ALICE, address(usdc), _usdcFor(0.25e18));
        uint256 orderId = _stopLoss(1_800e18, 100);
        _setEth(1_790e18);

        (uint256 collateralUsd, uint256 debtUsd) =
            (positionManager.health(ALICE, id).collateralUsdWad, positionManager.health(ALICE, id).debtUsdWad);
        uint256 aliceUsdcBefore = usdc.balanceOf(ALICE);

        _execute(orderId, new ITriptychAutomator.SwapParam[](0));

        assertFalse(marketManager.hasDebt(ALICE, id), "debt repaid");
        assertEq(positionManager.balanceOf(ALICE, id), 0, "position redeemed");
        assertFalse(automator.getOrder(orderId).active);
        assertFalse(automator.canExecute(orderId));

        // Alice gets her equity minus the 0.30% keeper fee
        uint256 aliceUsd = (usdc.balanceOf(ALICE) - aliceUsdcBefore) * 1e12 + weth.balanceOf(ALICE) * 1_790;
        uint256 keeperUsd = usdc.balanceOf(KEEPER) * 1e12 + weth.balanceOf(KEEPER) * 1_790;
        assertApproxEqRel(aliceUsd + keeperUsd, collateralUsd - debtUsd, 1e14);
        assertApproxEqRel(keeperUsd, (aliceUsd + keeperUsd) * 30 / 10_000, 1e14);
        assertEq(weth.balanceOf(address(automator)) + usdc.balanceOf(address(automator)), 0, "nothing left behind");
    }

    function test_stopLoss_swapsToRepay() public {
        // USDC debt larger than the USDC side: the keeper swaps the WETH into USDC
        _borrow(ALICE, address(usdc), _usdcFor(0.6e18));
        uint256 orderId = _stopLoss(1_800e18, 100);
        _setEth(1_790e18);

        // Without a swap the debt can't be repaid
        vm.prank(KEEPER);
        vm.expectRevert(ITriptychAutomator.DebtNotRepaid.selector);
        automator.execute(orderId, new ITriptychAutomator.SwapParam[](0));

        _execute(orderId, _swapWethToUsdc(1_790e6));
        assertFalse(marketManager.hasDebt(ALICE, id));
        assertGt(usdc.balanceOf(ALICE), 0);
    }

    function test_stopLoss_badSwapReverts() public {
        _borrow(ALICE, address(usdc), _usdcFor(0.6e18));
        uint256 orderId = _stopLoss(1_800e18, 100); // 1% max slippage
        _setEth(1_790e18);

        // A keeper routing WETH at 3% under the oracle price can't close
        ITriptychAutomator.SwapParam[] memory bad = _swapWethToUsdc(1_736e6);
        vm.prank(KEEPER);
        vm.expectPartialRevert(ITriptychAutomator.Slippage.selector);
        automator.execute(orderId, bad);

        // Within 1% it can
        _execute(orderId, _swapWethToUsdc(1_785e6));
        assertFalse(marketManager.hasDebt(ALICE, id));
    }

    function test_takeProfit_upperTrigger() public {
        vm.prank(ALICE);
        uint256 orderId = automator.placeOrder(
            ITriptychAutomator.Order({
                owner: ALICE,
                id: id,
                kind: ITriptychAutomator.OrderType.RangeTrigger,
                active: false,
                priceToken: address(weth),
                lowerPriceWad: 0,
                upperPriceWad: 2_200e18,
                interval: 0,
                lastExecuted: 0,
                keeperFeeBps: 0,
                maxSlippageBps: 0
            })
        );
        _setEth(2_190e18);
        assertFalse(automator.canExecute(orderId));
        _setEth(2_210e18);
        _execute(orderId, new ITriptychAutomator.SwapParam[](0));
        assertEq(positionManager.balanceOf(ALICE, id), 0);
    }

    /*  ================================================
                         Auto-compound
        ================================================  */

    function test_autoCompound() public {
        uint256 orderId = _autoCompound(1 days, 500); // keeper takes 5% of the fees
        assertFalse(automator.canExecute(orderId), "no fees yet");

        uint256 lpId = id;
        adapter.accrueFees(lpId, 0.1e18, 200e6);
        adapter.setNextIncrease(1e12);
        assertTrue(automator.canExecute(orderId));

        uint256 unitsBefore = positionManager.balanceOf(ALICE, id);
        _execute(orderId, new ITriptychAutomator.SwapParam[](0));

        assertEq(positionManager.balanceOf(ALICE, id), unitsBefore + 1e12, "fees added back as liquidity");
        assertApproxEqAbs(weth.balanceOf(KEEPER), 0.005e18, 1);
        assertApproxEqAbs(usdc.balanceOf(KEEPER), 10e6, 1);
        (uint256 owed0, uint256 owed1) = adapter.feesOwed(ALICE, id);
        assertEq(owed0 + owed1, 0);

        // Not again before the interval, even with new fees
        adapter.accrueFees(lpId, 0.1e18, 0);
        assertFalse(automator.canExecute(orderId));
        vm.warp(block.timestamp + 1 days);
        ethFeed.set(2000e8, block.timestamp);
        assertTrue(automator.canExecute(orderId));
        assertTrue(automator.getOrder(orderId).active, "compound orders stay active");
    }

    function test_autoCompound_feeCapAndDefault() public {
        vm.expectRevert(ITriptychAutomator.FeeTooHigh.selector);
        _autoCompound(1 days, 501);

        // 0 means the 1% default
        uint256 orderId = _autoCompound(1 days, 0);
        assertEq(automator.getOrder(orderId).keeperFeeBps, 100);

        adapter.accrueFees(id, 0.1e18, 200e6);
        adapter.setNextIncrease(1e12);
        _execute(orderId, new ITriptychAutomator.SwapParam[](0));
        assertApproxEqAbs(weth.balanceOf(KEEPER), 0.001e18, 1);
        assertApproxEqAbs(usdc.balanceOf(KEEPER), 2e6, 1);
    }

    /// @dev Fees the position can't take (an out-of-range position's other token) all come back: no keeper fee
    function test_autoCompound_paysNothingWhenNothingIsAdded() public {
        uint256 orderId = _autoCompound(1 days, 500);
        adapter.accrueFees(id, 0.1e18, 0);
        vm.prank(KEEPER);
        vm.expectRevert(abi.encodeWithSelector(ITriptychAutomator.NothingCompounded.selector, id));
        automator.execute(orderId, new ITriptychAutomator.SwapParam[](0));
        assertEq(weth.balanceOf(KEEPER), 0);
    }

    function test_keeperFeeCapAtMostAll() public {
        vm.expectRevert(ITriptychAutomator.FeeTooHigh.selector);
        new TriptychAutomator(address(positionManager), address(swapRouter), 10_001);
    }

    function test_autoCompound_refusesAMovedPool() public {
        // The core never checks the pool price; the automator does, at the owner's bound (2% here)
        uint256 orderId = _autoCompound(1 days, 0);
        adapter.accrueFees(id, 0.1e18, 200e6);
        adapter.setNextIncrease(1e12);

        // A keeper pushed the pool 5% above the oracle
        adapter.setPoolSqrtPrice(UsdPrices.sqrtPriceX96(2_100e18, 1e18, 18, 6));
        vm.prank(KEEPER);
        vm.expectRevert(abi.encodeWithSelector(ITriptychAutomator.PoolPriceOff.selector, id));
        automator.execute(orderId, new ITriptychAutomator.SwapParam[](0));

        // Within 2% it compounds
        adapter.setPoolSqrtPrice(UsdPrices.sqrtPriceX96(2_030e18, 1e18, 18, 6));
        _execute(orderId, new ITriptychAutomator.SwapParam[](0));
    }

    function test_autoCompound_theOwnerSetsTheBound() public {
        // 0 would never run (a pool is never exactly at the oracle), above 10% is refused
        vm.expectRevert(ITriptychAutomator.InvalidOrder.selector);
        _autoCompound(1 days, 0, 0);
        vm.expectRevert(ITriptychAutomator.InvalidOrder.selector);
        _autoCompound(1 days, 0, 1_001);

        // An owner who accepts 6% compounds with the pool 5% away
        uint256 orderId = _autoCompound(1 days, 0, 600);
        adapter.accrueFees(id, 0.1e18, 200e6);
        adapter.setNextIncrease(1e12);
        adapter.setPoolSqrtPrice(UsdPrices.sqrtPriceX96(2_100e18, 1e18, 18, 6));
        _execute(orderId, new ITriptychAutomator.SwapParam[](0));
    }

    /*  ================================================
                        Audit 2026-10-06
        ================================================  */

    /// @dev As the router: the order's owner is kept in transient storage while its close runs, so outside one even the
    ///      position manager can't make the automator redeem a position it is the operator of
    function test_callbackOnlyInsideItsOwnClose() public {
        uint256 units = positionManager.balanceOf(ALICE, id);
        vm.prank(address(positionManager));
        vm.expectRevert(ITriptychAutomator.NotPositionManager.selector);
        automator.unlockCallback(abi.encode(id, new address[](2), new ITriptychAutomator.SwapParam[](0)));
        assertEq(positionManager.balanceOf(ALICE, id), units, "nothing redeemed");
    }

    /// @dev Audit 2026-10-06: the keeper wrote the swap calldata, so it named itself as the recipient (or pulled
    ///      tokens through the router) and kept up to maxSlippageBps of the equity on top of its fee. It picks only a
    ///      v3 path now: from the swap's tokenIn, into one of the position's tokens or debt assets, always to the
    ///      automator
    function test_close_keeperPicksOnlyAPath() public {
        _borrow(ALICE, address(usdc), _usdcFor(0.5e18));
        uint256 orderId = _stopLoss(1_800e18, 100);
        _setEth(1_790e18);
        swapRouter.setRate(address(weth), address(usdc), 1_790e6, 1e18);
        MockERC20 junk = new MockERC20("JUNK", 18);
        swapRouter.setRate(address(weth), address(junk), 1, 1);

        ITriptychAutomator.SwapParam[] memory swaps = new ITriptychAutomator.SwapParam[](1);
        // Into a token the position doesn't hold or owe
        swaps[0] = ITriptychAutomator.SwapParam(address(weth), address(junk), type(uint256).max, "");
        vm.prank(KEEPER);
        vm.expectRevert(ITriptychAutomator.InvalidSwap.selector);
        automator.execute(orderId, swaps);

        // Into the token it sells
        swaps[0] = ITriptychAutomator.SwapParam(address(weth), address(weth), type(uint256).max, "");
        vm.prank(KEEPER);
        vm.expectRevert(ITriptychAutomator.InvalidSwap.selector);
        automator.execute(orderId, swaps);

        // A real swap: the swap's output reaches the automator, and the keeper gets only its fee
        uint256 aliceBefore = usdc.balanceOf(ALICE);
        _execute(orderId, _swapWethToUsdc(1_790e6));
        uint256 aliceGot = usdc.balanceOf(ALICE) - aliceBefore;
        uint256 keeperGot = usdc.balanceOf(KEEPER);
        assertFalse(marketManager.hasDebt(ALICE, id), "debt repaid");
        assertEq(weth.balanceOf(KEEPER), 0, "no WETH to the keeper");
        assertApproxEqRel(keeperGot, (aliceGot + keeperGot) * 30 / 10_000, 1e14, "the keeper gets its 30 bps, no more");
    }

    /// @dev Audit 2026-10-06: the v3 NFPM can pay a few wei less than the holders' summed fees, but the position manager
    ///      reported the owed amounts, so the automator forwarded tokens it didn't hold and the compound reverted.
    ///      collectFees reports what was paid now
    function test_autoCompound_forwardsWhatThePositionPaid() public {
        uint256 orderId = _autoCompound(1 days, 500);
        adapter.accrueFees(id, 0.1e18, 200e6);
        adapter.setNextIncrease(1e12);
        adapter.setShortPay(1);

        _execute(orderId, new ITriptychAutomator.SwapParam[](0));
        assertApproxEqAbs(weth.balanceOf(KEEPER), 0.005e18, 1);
        assertEq(weth.balanceOf(address(automator)) + usdc.balanceOf(address(automator)), 0, "nothing left behind");
    }
}
