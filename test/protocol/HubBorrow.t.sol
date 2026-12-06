// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {HealthMath} from "../../src/libraries/HealthMath.sol";
import {Currency} from "../../src/types/Currency.sol";
import {HealthResult} from "../../src/types/HealthResult.sol";
import {MockAdapter, MockAggregator, MockERC20} from "../mocks/Mocks.sol";
import {UsdPrices} from "../utils/UsdPrices.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {HubFixture} from "../utils/HubFixture.sol";
import {lockLiquidator} from "../utils/LockLiquidator.sol";
import {badDebtIn} from "../utils/Logs.sol";
import {Vm} from "forge-std/Vm.sol";
import {ITriptychMarketManager} from "src/interfaces/ITriptychMarketManager.sol";
import {ITriptychOracle} from "src/interfaces/ITriptychOracle.sol";
import {ITriptychPositionManager} from "src/interfaces/ITriptychPositionManager.sol";
import {ITriptychRiskConfig} from "src/interfaces/ITriptychRiskConfig.sol";
import {TriptychPreviews} from "src/periphery/TriptychPreviews.sol";

contract HubBorrowTest is HubFixture {
    /*  ================================================
                              open
        ================================================  */

    function test_open_mintsLiquidity() public view {
        assertEq(positionManager.balanceOf(ALICE, id), L);
        assertEq(positionManager.nextPositionId(address(adapter)), 2);
        assertEq(keccak256(abi.encode(address(adapter), adapter.shape(id).token0, adapter.shape(id).token1)), pairKey);
        assertApproxEqRel(_collateralUsd(), 8944e18, 0.01e18);
        _assertSupplyMatchesAdapter(id);
    }

    /// @dev Positions open only through the set's adapter: `open` and `reserve` take none, so no other adapter
    ///      (not even one built for this very position manager) can ever be named
    function test_open_alwaysThroughTheSetsAdapter() public {
        new MockAdapter(address(positionManager)); // exists, but nothing can route a position to it
        uint256 other = _open(BOB, L);
        assertEq(positionManager.adapterAt(0), address(adapter));
        assertEq(
            keccak256(abi.encode(address(adapter), adapter.shape(other).token0, adapter.shape(other).token1)),
            pairKey,
            "held by the set's adapter"
        );
    }

    function test_open_tokensMustBeCollateral() public {
        MockERC20 meme = new MockERC20("MEME", 18);
        bytes memory data = abi.encode(address(meme), address(usdc), uint160(1), uint160(2), uint128(1));
        vm.expectRevert(abi.encodeWithSelector(ITriptychRiskConfig.CollateralNotEnabled.selector, address(meme)));
        positionManager.open(address(adapter), ALICE, address(this), data);
    }

    /// @dev No list of pairs: two tokens enabled as collateral open on any DEX whose adapter takes the pool
    function test_open_anyPairOfCollateralTokens() public {
        MockERC20 wbtc = new MockERC20("WBTC", 8);
        oracle.addFeed(Currency.wrap(address(wbtc)), address(new MockAggregator(8, 60_000e8)), 1 days);
        bytes memory data =
            abi.encode(address(wbtc), address(usdc), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, L);

        vm.expectRevert(abi.encodeWithSelector(ITriptychRiskConfig.CollateralNotEnabled.selector, address(wbtc)));
        positionManager.open(address(adapter), ALICE, ALICE, data);

        riskConfig.setTokenRisk(Currency.wrap(address(wbtc)), 1.15e18, 1.05e18, true);
        vm.expectEmit(address(positionManager));
        emit ITriptychPositionManager.Open(ALICE, 2, L, 0, 0, address(wbtc), address(usdc));
        (uint256 newId,,,,,) = positionManager.open(address(adapter), ALICE, ALICE, data);
        assertEq(positionManager.balanceOf(ALICE, newId), L);
    }

    /*  ================================================
                             borrow
        ================================================  */

    function test_borrow_withinLimit() public {
        uint256 amount = _usdcFor(0.5e18);
        _borrow(ALICE, address(usdc), amount);

        assertEq(usdc.balanceOf(ALICE), amount);
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc))), amount);
        assertTrue(marketManager.hasDebt(ALICE, id));
        HealthResult memory h = positionManager.health(ALICE, id);
        assertGt(h.healthWad, 1e18);
        assertApproxEqRel(h.debtUsdWad, amount * 1e12, 1e12);
    }

    /// @dev No buffer: the borrow check is the liquidation check. The lens's max borrow (a search that stops within
    ///      1e-6 of the limit, on the safe side) passes and leaves the position not liquidatable at the same prices;
    ///      anything past that tolerance is refused
    function test_borrow_upToTheLiquidationLine() public {
        TriptychPreviews lens = new TriptychPreviews(positionManager.adapterAt(0));
        uint256 max = lens.maxBorrow(ALICE, id, Currency.wrap(address(usdc)));
        assertGt(max, _usdcFor(0.85e18), "the limit is the liquidation line (~87%)");

        vm.prank(ALICE);
        vm.expectRevert(ITriptychPositionManager.InsufficientCollateral.selector);
        positionManager.borrow(ALICE, id, Currency.wrap(address(usdc)), max + max / 1e6 + 1, ALICE);

        _borrow(ALICE, address(usdc), max);
        assertFalse(
            positionManager.health(ALICE, id).minSurplusUsdWad < 0, "a borrow that passes is never liquidatable"
        );
        assertGe(positionManager.health(ALICE, id).minSurplusUsdWad, 0);
    }

    /// @dev The lens books a borrow exactly as the market manager does (shares rounded up, merged with the position's
    ///      existing debt in that asset), so its maximum always passes, also on dust positions where its search is
    ///      exact to the unit, and again after interest accrues. A randomized invariant run caught it adding the new
    ///      debt as a separate line instead (1-2 units short) once the borrow buffer was gone
    function testFuzz_borrow_lensMaximumAlwaysPasses(uint128 liquidity, bool weth_, bool withFee, uint32 wait) public {
        liquidity = uint128(bound(liquidity, 1e6, 1e11)); // dust: the lens's search is exact to the unit
        if (withFee) riskConfig.setBorrowFee(address(adapter), 0.001e18);
        address asset = weth_ ? address(weth) : address(usdc);
        // A market where a debt share is worth more than one unit: others borrowed, and interest accrued
        _borrow(ALICE, asset, weth_ ? 1e18 : 2_000e6);
        vm.warp(block.timestamp + 12 hours);
        uint256 dust = _open(CAROL, liquidity);
        TriptychPreviews lens = new TriptychPreviews(positionManager.adapterAt(0));

        for (uint256 round; round < 2; ++round) {
            uint256 max = lens.maxBorrow(CAROL, dust, Currency.wrap(asset));
            if (max == 0) return;
            vm.prank(CAROL);
            positionManager.borrow(CAROL, dust, Currency.wrap(asset), max, CAROL);
            assertFalse(
                positionManager.health(CAROL, dust).minSurplusUsdWad < 0, "a borrow that passes is never liquidatable"
            );
            vm.warp(block.timestamp + bound(wait, 0, 12 hours)); // interest accrues (feeds stay fresh: 1-day heartbeat)
        }
    }

    function test_borrow_tiedDebtAllowsMoreThanUnrelatedWouldNot() public {
        // Borrowing WETH (token0 of the collateral) moves with the collateral, so 80% is fine
        uint256 wethAmount = _collateralUsd() * 0.8e18 / 1e18 / 2000;
        _borrow(ALICE, address(weth), wethAmount);
        assertGt(positionManager.health(ALICE, id).healthWad, 1e18);
    }

    function test_borrow_onlyAccountOrOperator() public {
        vm.prank(BOB);
        vm.expectRevert(ITriptychPositionManager.Unauthorized.selector);
        positionManager.borrow(ALICE, id, Currency.wrap(address(usdc)), 100e6, BOB);
    }

    /// @dev The market manager's debt book moves only through its position manager: `collectRepayment` would otherwise pull
    ///      from any wallet that approved the market manager (Bob's, here)
    function test_marketManager_debtOnlyThroughThePositionManager() public {
        _borrow(ALICE, address(usdc), 1_000e6);
        vm.startPrank(ALICE);
        vm.expectRevert(ITriptychMarketManager.NotPositionManager.selector);
        marketManager.borrow(address(adapter), ALICE, id, Currency.wrap(address(usdc)), 1e6, ALICE);
        vm.expectRevert(ITriptychMarketManager.NotPositionManager.selector);
        marketManager.repayFor(ALICE, id, Currency.wrap(address(usdc)), 1_000e6, 0);
        vm.expectRevert(ITriptychMarketManager.NotPositionManager.selector);
        marketManager.collectRepayment(BOB, Currency.wrap(address(usdc)), 1e6);
        vm.expectRevert(ITriptychMarketManager.NotPositionManager.selector);
        marketManager.writeOff(ALICE, id);
        vm.stopPrank();
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc))), 1_000e6);
    }

    /// @dev Borrows and withdrawals take up to the cash and not one unit more
    function test_cash_boundsBorrowAndWithdraw() public {
        vm.startPrank(BOB);
        marketManager.redeem(
            Currency.wrap(address(usdc)),
            marketManager.convertToShares(Currency.wrap(address(usdc)), 995_000e6),
            BOB,
            BOB
        );
        vm.stopPrank();
        _borrow(ALICE, address(usdc), 4_000e6);
        (uint256 supplied, uint256 borrowed,,,,,) = marketManager.marketState(Currency.wrap(address(usdc)));
        uint256 cash = supplied - borrowed;
        assertGt(cash, 0);

        bytes memory noCash = abi.encodeWithSelector(ITriptychMarketManager.InsufficientCash.selector, address(usdc));
        vm.prank(ALICE);
        vm.expectRevert(noCash);
        positionManager.borrow(ALICE, id, Currency.wrap(address(usdc)), cash + 1, ALICE);

        uint256 bobShares = marketManager.balanceOf(BOB, Currency.wrap(address(usdc)).toId());
        vm.prank(BOB);
        vm.expectRevert(noCash);
        marketManager.redeem(Currency.wrap(address(usdc)), bobShares, BOB, BOB);

        uint256 maxShares = marketManager.maxRedeem(Currency.wrap(address(usdc)), BOB);
        assertEq(
            maxShares, marketManager.convertToShares(Currency.wrap(address(usdc)), cash), "as many as the cash pays"
        );
        assertLt(maxShares, bobShares);
        vm.prank(BOB);
        uint256 withdrawn = marketManager.redeem(Currency.wrap(address(usdc)), maxShares, BOB, BOB);
        assertApproxEqAbs(withdrawn, cash, 1, "the whole cash, less rounding");
        assertEq(
            marketManager.convertToAssets(
                Currency.wrap(address(usdc)), marketManager.maxRedeem(Currency.wrap(address(usdc)), BOB)
            ),
            cash - withdrawn
        );
    }

    function test_openAndRedeem_zeroUnitsRevert() public {
        bytes memory empty =
            abi.encode(address(weth), address(usdc), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, uint128(0));
        vm.prank(ALICE);
        vm.expectRevert(ITriptychPositionManager.ZeroAmount.selector);
        positionManager.open(address(adapter), ALICE, ALICE, empty);

        vm.prank(ALICE);
        vm.expectRevert(ITriptychPositionManager.ZeroAmount.selector);
        positionManager.redeem(ALICE, id, 0, ALICE, "");
    }

    /// @dev One named error for redeeming more than the balance, with or without debt
    function test_redeem_moreThanTheBalanceReverts() public {
        vm.prank(ALICE);
        vm.expectRevert(ITriptychPositionManager.InsufficientUnits.selector);
        positionManager.redeem(ALICE, id, L + 1, ALICE, "");

        _borrow(ALICE, address(usdc), 1_000e6);
        vm.prank(ALICE);
        vm.expectRevert(ITriptychPositionManager.InsufficientUnits.selector);
        positionManager.redeem(ALICE, id, L + 1, ALICE, "");
    }

    function test_repay_withoutDebtReverts() public {
        vm.prank(BOB);
        vm.expectRevert(ITriptychMarketManager.NoDebt.selector);
        marketManager.repay(ALICE, id, Currency.wrap(address(usdc)), 1e6);
    }

    /// @dev Two debts in any markets, a third doesn't fit
    function test_borrow_atMostTwoDebts() public {
        MockERC20 other = new MockERC20("TKN", 6);
        oracle.addFeed(Currency.wrap(address(other)), address(new MockAggregator(8, 1e8)), 1 days);
        marketManager.createMarket(Currency.wrap(address(other)));
        marketManager.setReserveFactor(Currency.wrap(address(other)), 0.1e18);
        riskConfig.setTokenRisk(Currency.wrap(address(other)), 1.05e18, 1.05e18, false);
        riskConfig.setLiquid(Currency.wrap(address(other)));
        other.mint(BOB, 1_000e6);
        vm.startPrank(BOB);
        other.approve(address(marketManager), type(uint256).max);
        marketManager.supply(Currency.wrap(address(other)), 1_000e6, BOB);
        vm.stopPrank();

        _borrow(ALICE, address(usdc), 1_000e6);
        _borrow(ALICE, address(weth), 0.1e18);
        vm.prank(ALICE);
        vm.expectRevert(ITriptychMarketManager.TooManyDebts.selector);
        positionManager.borrow(ALICE, id, Currency.wrap(address(other)), 10e6, ALICE);
    }

    function test_borrow_multipleMarkets() public {
        _borrow(ALICE, address(usdc), 2_000e6);
        _borrow(ALICE, address(weth), 1e18);
        (Currency asset0,, Currency asset1,) = marketManager.debts(ALICE, id);
        assertEq(Currency.unwrap(asset0), address(usdc));
        assertEq(Currency.unwrap(asset1), address(weth));
        assertApproxEqRel(positionManager.health(ALICE, id).debtUsdWad, 4_000e18, 1e12);
    }

    function test_interestAccrues() public {
        _borrow(ALICE, address(usdc), 4_000e6);
        vm.warp(block.timestamp + 365 days);
        ethFeed.set(2000e8, block.timestamp);
        MockAggregator(_usdcFeed()).set(1e8, block.timestamp);
        assertGt(marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc))), 4_000e6);
    }

    function _usdcFeed() internal view returns (address feed) {
        (feed,,) = oracle.feedOf(Currency.wrap(address(usdc)));
    }

    /*  ================================================
                             repay
        ================================================  */

    function test_repay_partialThenFullByAnyone() public {
        _borrow(ALICE, address(usdc), 4_000e6);

        vm.prank(BOB);
        marketManager.repay(ALICE, id, Currency.wrap(address(usdc)), 1_000e6);
        assertApproxEqAbs(marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc))), 3_000e6, 1);

        vm.prank(BOB);
        uint256 repaid = marketManager.repay(ALICE, id, Currency.wrap(address(usdc)), type(uint256).max);
        assertApproxEqAbs(repaid, 3_000e6, 1);
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc))), 0);
        assertFalse(marketManager.hasDebt(ALICE, id));
        assertEq(marketManager.getMarket(Currency.wrap(address(usdc))).totalBorrowPrincipal, 0);
    }

    /*  ================================================
                    units and the burn hook
        ================================================  */

    /// @dev Units don't transfer, with or without debt; an operator still acts for the owner
    function test_unitsDontTransfer() public {
        vm.startPrank(ALICE);
        vm.expectRevert(ITriptychPositionManager.NonTransferable.selector);
        positionManager.transfer(BOB, id, 1);
        vm.expectRevert(ITriptychPositionManager.NonTransferable.selector);
        positionManager.transferFrom(ALICE, BOB, id, 1);
        vm.expectRevert(ITriptychPositionManager.NonTransferable.selector);
        positionManager.approve(BOB, id, type(uint256).max);
        positionManager.setOperator(BOB, true);
        vm.stopPrank();
        assertEq(positionManager.balanceOf(ALICE, id), L);

        vm.prank(BOB);
        positionManager.redeem(ALICE, id, L / 10, BOB, "");
        assertEq(positionManager.balanceOf(ALICE, id), L - L / 10);
    }

    function test_hook_redeemChecksHealth() public {
        _borrow(ALICE, address(usdc), _usdcFor(0.5e18));
        vm.prank(ALICE);
        vm.expectRevert(ITriptychPositionManager.InsufficientCollateral.selector);
        positionManager.redeem(ALICE, id, L / 2, ALICE, "");

        vm.prank(ALICE);
        positionManager.redeem(ALICE, id, L / 20, ALICE, "");
        _assertSupplyMatchesAdapter(id);
    }

    /*  ================================================
                         reserve factor
        ================================================  */

    /// @dev Interest earned before a reserve factor change is split at the old factor: the setter accrues first
    function test_setReserveFactor_accruesFirst() public {
        _borrow(ALICE, address(usdc), _usdcFor(0.5e18));
        vm.warp(block.timestamp + 365 days);
        uint256 lender = Currency.wrap(address(usdc)).toId();

        // What the DAO gets for the year at the old 10%...
        uint256 snapshot = vm.snapshotState();
        marketManager.accrueInterest(Currency.wrap(address(usdc)));
        uint256 atOldFactor = marketManager.balanceOf(DAO, lender)
            + marketManager.getMarket(Currency.wrap(address(usdc))).pendingReserveShares;
        assertGt(atOldFactor, 0);
        vm.revertToState(snapshot);

        // ...is what it gets when the factor drops to 0 at the end of that year
        marketManager.setReserveFactor(Currency.wrap(address(usdc)), 0);
        assertEq(
            marketManager.balanceOf(DAO, lender)
                + marketManager.getMarket(Currency.wrap(address(usdc))).pendingReserveShares,
            atOldFactor
        );

        // From then on, nothing more
        vm.warp(block.timestamp + 365 days);
        marketManager.accrueInterest(Currency.wrap(address(usdc)));
        assertEq(
            marketManager.balanceOf(DAO, lender)
                + marketManager.getMarket(Currency.wrap(address(usdc))).pendingReserveShares,
            atOldFactor
        );
    }

    /*  ================================================
             The pool price never gates a position
        ================================================  */

    /// @dev Valuation is oracle-only, so wherever the pool is pushed, health doesn't move and an indebted position
    ///      can still redeem (the borrow check still applies). Removing liquidity at a pushed price pays the
    ///      remover more than the oracle value of what they removed (the LP holdings are worth least at the true
    ///      price), and that extra comes from whoever pushed the pool, never from lenders.
    function testFuzz_poolPrice_neverMovesHealthOrBlocksRedeem(uint256 pushBps) public {
        pushBps = bound(pushBps, 1, 30_000); // the pool anywhere from ≈0 to 4x the oracle (√ price × 0.0001..4)
        _borrow(ALICE, address(usdc), _usdcFor(0.5e18));
        HealthResult memory before = positionManager.health(ALICE, id);

        uint160 oracleSqrt = UsdPrices.sqrtPriceX96(2000e18, 1e18, 18, 6);
        uint256 pushed = oracleSqrt * pushBps / 10_000;
        adapter.setPoolSqrtPrice(uint160(pushed == 0 ? 1 : pushed));

        HealthResult memory moved = positionManager.health(ALICE, id);
        assertEq(moved.minSurplusUsdWad, before.minSurplusUsdWad, "health ignores the pool price");
        assertEq(moved.collateralUsdWad, before.collateralUsdWad);

        vm.prank(ALICE);
        positionManager.redeem(ALICE, id, L / 20, ALICE, "");
        // The borrow check still decides how much can come out
        vm.prank(ALICE);
        vm.expectRevert(ITriptychPositionManager.InsufficientCollateral.selector);
        positionManager.redeem(ALICE, id, L / 2, ALICE, "");
    }

    /*  ================================================
                              fees
        ================================================  */

    function test_fees_collectedByHolder() public {
        uint256 lpId = id;
        adapter.accrueFees(lpId, 1e18, 100e6);

        (uint256 fee0, uint256 fee1) = adapter.feesOwed(ALICE, id);
        assertApproxEqAbs(fee0, 1e18, 1e6);
        assertApproxEqAbs(fee1, 100e6, 1);

        vm.prank(ALICE);
        adapter.collectFees(ALICE, id, ALICE);
        assertEq(weth.balanceOf(ALICE), fee0);
        (fee0, fee1) = adapter.feesOwed(ALICE, id);
        assertEq(fee0, 0);
        assertEq(fee1, 0);
    }

    /// @dev A seize is the one way units change hands: the seized units take what they earned and Alice hadn't
    ///      collected, and each holder earns from then on at its own balance
    function test_fees_splitByUnitsAcrossASeize() public {
        uint256 lpId = id;
        adapter.accrueFees(lpId, 1e18, 0);

        // Carol liquidates part of Alice's debt and receives units
        _liquidatePart(CAROL);
        uint256 alice = positionManager.balanceOf(ALICE, id);
        uint256 carol = positionManager.balanceOf(CAROL, id);
        assertGt(carol, 0);
        assertEq(alice + carol, L);

        adapter.accrueFees(lpId, 1e18, 0);
        (uint256 aliceFees,) = adapter.feesOwed(ALICE, id);
        (uint256 carolFees,) = adapter.feesOwed(CAROL, id);
        // Neither was collected: each holder gets its units' share of both
        assertApproxEqAbs(aliceFees, 2e18 * alice / L, 1e6);
        assertApproxEqAbs(carolFees, 2e18 * carol / L, 1e6);
    }

    /*  ================================================
                              lock
        ================================================  */

    function _leverageCalls(uint256 borrowAmount, bool addLiquidity) internal view returns (bytes[] memory calls) {
        calls = new bytes[](addLiquidity ? 2 : 1);
        calls[0] = abi.encodeCall(
            positionManager.borrow, (ALICE, id, Currency.wrap(address(usdc)), borrowAmount, address(router))
        );
        if (addLiquidity) {
            calls[1] = abi.encodeCall(positionManager.increaseLiquidity, (ALICE, id, address(router), ""));
        }
    }

    function test_lock_leverageCheckedOnceAtTheEnd() public {
        // 120% of the collateral would fail on its own, but the same lock doubles the collateral
        uint256 amount = _usdcFor(1.2e18);
        adapter.setNextIncrease(L * 2);

        router.run(_leverageCalls(amount, true));

        assertEq(positionManager.balanceOf(ALICE, id), L * 3);
        assertGt(positionManager.health(ALICE, id).healthWad, 1e18);
        _assertSupplyMatchesAdapter(id);
    }

    function test_lock_unhealthyAtTheEndReverts() public {
        uint256 amount = _usdcFor(1.2e18);
        vm.expectRevert(ITriptychPositionManager.InsufficientCollateral.selector);
        router.run(_leverageCalls(amount, false));
    }

    /// @dev The audit's lock drain (2026-10-05): borrow a market's whole cash inside a lock, then write the debt off in
    ///      the same lock. Bad debt is only
    ///      resolved outside a lock, after every deferred check has run
    function test_lock_resolveBadDebtRefusedInsideALock() public {
        uint256 cash = usdc.balanceOf(address(marketManager));
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(
            positionManager.borrow, (address(router), id, Currency.wrap(address(usdc)), cash, address(router))
        );
        calls[1] = abi.encodeCall(positionManager.resolveBadDebt, (address(router), id));

        vm.expectRevert(ITriptychPositionManager.AlreadyUnlocked.selector);
        router.run(calls);
        assertEq(usdc.balanceOf(address(marketManager)), cash);
    }

    /// @dev Audit 2026-10-05: one unit worth nothing at oracle prices used to block both the liquidation (nothing to
    ///      seize) and the write-off (collateral remaining), leaving the bad debt on lender books forever. A unit
    ///      worth exactly zero now goes to the DAO reserves with the write-off
    function test_resolveBadDebt_zeroValueUnitsDontBlockIt() public {
        address dave = address(0xDA7E);
        uint256 did = _openNarrowAndBorrowWeth(dave);
        _liquidateDownToZeroValueUnits(dave, did);

        uint256 daoBefore = positionManager.balanceOf(DAO, did);
        uint256 dust = positionManager.balanceOf(dave, did);
        vm.recordLogs();
        positionManager.resolveBadDebt(dave, did);
        assertFalse(marketManager.hasDebt(dave, did));
        assertEq(positionManager.balanceOf(dave, did), 0);
        assertEq(positionManager.balanceOf(DAO, did), daoBefore + dust);
        assertGt(badDebtIn(vm.getRecordedLogs(), address(marketManager), address(weth)), 0);
    }

    /// @dev Whether the units are worth zero is the pair's prices alone: a debt outside the pair whose feed has
    ///      stopped fails the position's health check, and its bad debt is still written off
    function test_resolveBadDebt_outsideDebtsDeadFeedDoesntBlockIt() public {
        MockERC20 dai = new MockERC20("DAI", 18);
        MockAggregator daiFeed = new MockAggregator(8, 3e8);
        oracle.addFeed(Currency.wrap(address(dai)), address(daiFeed), 1 days);
        marketManager.createMarket(Currency.wrap(address(dai)));
        riskConfig.setTokenRisk(Currency.wrap(address(dai)), 1.05e18, 1.05e18, false);
        riskConfig.setLiquid(Currency.wrap(address(dai)));
        dai.mint(BOB, 1_000e18);
        vm.startPrank(BOB);
        dai.approve(address(marketManager), type(uint256).max);
        marketManager.supply(Currency.wrap(address(dai)), 1_000e18, BOB);
        vm.stopPrank();

        address dave = address(0xDA7E);
        uint256 did = _openNarrowAndBorrowWeth(dave);
        uint256 borrowDai = positionManager.health(dave, did).collateralUsdWad / 100 / 3; // 1% of the collateral
        vm.prank(dave);
        positionManager.borrow(dave, did, Currency.wrap(address(dai)), borrowDai, dave);
        _liquidateDownToZeroValueUnits(dave, did);
        assertGt(marketManager.debtOf(dave, did, Currency.wrap(address(dai))), 0);

        daiFeed.set(3e8, block.timestamp - 1 days - 1);
        vm.expectRevert(abi.encodeWithSelector(ITriptychOracle.StalePrice.selector, address(dai)));
        positionManager.health(dave, did);

        vm.recordLogs();
        positionManager.resolveBadDebt(dave, did);
        assertFalse(marketManager.hasDebt(dave, did));
        assertEq(positionManager.balanceOf(dave, did), 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertGt(badDebtIn(logs, address(marketManager), address(weth)), 0);
        assertGt(badDebtIn(logs, address(marketManager), address(dai)), 0);
    }

    /// @dev A WETH/USDC position in a $1,500 to $2,500 range, owing WETH worth 70% of it
    function _openNarrowAndBorrowWeth(address who) internal returns (uint256 did) {
        bytes memory data = abi.encode(
            address(weth),
            address(usdc),
            UsdPrices.sqrtPriceX96(1500e18, 1e18, 18, 6),
            UsdPrices.sqrtPriceX96(2500e18, 1e18, 18, 6),
            uint128(1e15)
        );
        vm.prank(who);
        (did,,,,,) = positionManager.open(address(adapter), who, who, data);
        uint256 borrowWeth = positionManager.health(who, did).collateralUsdWad * 7 / 10 / 2000;
        vm.prank(who);
        positionManager.borrow(who, did, Currency.wrap(address(weth)), borrowWeth, who);
    }

    /// @dev ETH runs above the range, and Carol's liquidation leaves `who` units worth exactly zero and WETH debt
    function _liquidateDownToZeroValueUnits(address who, uint256 did) internal {
        // The position is all USDC and worth less than the WETH debt
        ethFeed.set(3500e8, block.timestamp);
        weth.mint(CAROL, 100e18);
        vm.startPrank(CAROL);
        weth.approve(address(marketManager), type(uint256).max);
        vm.stopPrank();
        // The liquidation that leaves the borrower the fewest units (units don't transfer, so a liquidator leaving dust
        // is how zero-value units stay behind): the largest repay that still leaves some, found by bisection
        uint256 debtLeft = marketManager.debtOf(who, did, Currency.wrap(address(weth)));
        (uint256 lo, uint256 hi) = (0, debtLeft);
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            vm.prank(CAROL);
            lockLiquidator().liquidate(positionManager, who, did, address(weth), mid, CAROL);
            bool left = positionManager.balanceOf(who, did) > 0;
            vm.revertToState(snap);
            (lo, hi) = left ? (mid, hi) : (lo, mid);
        }
        vm.prank(CAROL);
        lockLiquidator().liquidate(positionManager, who, did, address(weth), lo, CAROL);
        assertGt(positionManager.balanceOf(who, did), 0);
        assertEq(positionManager.health(who, did).collateralUsdWad, 0);
        assertGt(marketManager.debtOf(who, did, Currency.wrap(address(weth))), 0);
    }

    /// @dev Audit 2026-10-06: inside a lock a BORROW leaves the position short until the INCREASE it pays for, and code
    ///      running in that lock (a callback, an allowance spender's own lock) could liquidate it right then and take
    ///      the incentive. A position waiting for its end-of-lock check can't be liquidated, flash or not
    function test_lock_positionWithADeferredCheckCantBeLiquidated() public {
        usdc.mint(address(router), 1_000_000e6);
        vm.prank(address(router));
        usdc.approve(address(marketManager), type(uint256).max);

        bytes[] memory calls = new bytes[](2);
        calls[0] =
            abi.encodeCall(positionManager.borrow, (ALICE, id, Currency.wrap(address(usdc)), _usdcFor(1.2e18), ALICE));
        calls[1] = abi.encodeCall(
            positionManager.liquidate, (ALICE, id, Currency.wrap(address(usdc)), type(uint256).max, address(router))
        );
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.CheckPending.selector, ALICE, id));
        router.run(calls);

        calls[1] = abi.encodeCall(
            positionManager.liquidate, (ALICE, id, Currency.wrap(address(usdc)), type(uint256).max, address(router))
        );
        vm.expectRevert(abi.encodeWithSelector(ITriptychPositionManager.CheckPending.selector, ALICE, id));
        router.run(calls);
    }

    function test_lock_notReentrant() public {
        bytes[] memory calls = new bytes[](1);
        calls[0] = abi.encodeWithSignature("unlock(bytes)", abi.encode(new bytes[](0)));
        vm.expectRevert(ITriptychPositionManager.AlreadyUnlocked.selector);
        router.run(calls);
    }

    /*  ================================================
                       unsupported tokens
        ================================================  */

    function test_feeOnTransfer_repayReverts() public {
        _borrow(ALICE, address(usdc), 1_000e6);

        usdc.setTransferFee(10); // 0.1%
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(ITriptychMarketManager.UnsupportedToken.selector, address(usdc)));
        marketManager.repay(ALICE, id, Currency.wrap(address(usdc)), 500e6);
    }
}
