// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {MockAggregator, MockERC20, MockStock} from "../mocks/Mocks.sol";
import {HubFixture} from "../utils/HubFixture.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {ITriptychPositionManager} from "src/interfaces/ITriptychPositionManager.sol";
import {ITriptychPreviews} from "src/interfaces/ITriptychPreviews.sol";
import {ITriptychRiskConfig} from "src/interfaces/ITriptychRiskConfig.sol";
import {TriptychPreviews} from "src/periphery/TriptychPreviews.sol";
import {Currency} from "src/types/Currency.sol";

/// @notice A debt is one of the position's pair tokens or a token flagged `liquid`: a
///         liquidator must buy the debt token to repay it, so a thin token is owed only in its own pair
contract LiquidDebtTest is HubFixture {
    MockERC20 thin;
    ITriptychPreviews lens;

    function setUp() public override {
        super.setUp();
        lens = new TriptychPreviews(positionManager.adapterAt(0));
        thin = new MockERC20("THIN", 18);
        oracle.addFeed(Currency.wrap(address(thin)), address(new MockAggregator(8, 10e8)), 1 days);
        marketManager.createMarket(Currency.wrap(address(thin)));
        marketManager.setReserveFactor(Currency.wrap(address(thin)), 0.1e18);
        riskConfig.setTokenRisk(Currency.wrap(address(thin)), 1.3e18, 1.05e18, true);

        thin.mint(BOB, 10_000e18);
        vm.startPrank(BOB);
        thin.approve(address(marketManager), type(uint256).max);
        marketManager.supply(Currency.wrap(address(thin)), 10_000e18, BOB);
        vm.stopPrank();
    }

    function test_illiquidDebtOutsideThePair_isRefused() public {
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(ITriptychPositionManager.IlliquidDebtOutsideItsPair.selector, address(thin))
        );
        positionManager.borrow(ALICE, id, Currency.wrap(address(thin)), 10e18, ALICE);
    }

    function test_liquidDebtOutsideThePair_isAllowed() public {
        riskConfig.setLiquid(Currency.wrap(address(thin)));
        _borrow(ALICE, address(thin), 10e18);
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(thin))), 10e18);
    }

    /// @dev In its own pair a token needs no flag: the position holds it, and its pool is where it trades
    function test_pairTokenNeedsNoFlag() public {
        bytes memory data =
            abi.encode(address(thin), address(usdc), TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE, uint128(1e15));
        vm.startPrank(CAROL);
        (uint256 thinId,,,,,) = positionManager.open(address(adapter), CAROL, CAROL, data);
        positionManager.borrow(CAROL, thinId, Currency.wrap(address(thin)), 10e18, CAROL);
        vm.stopPrank();
        assertFalse(riskConfig.tokenRisk(Currency.wrap(address(thin))).liquid);
        assertEq(marketManager.debtOf(CAROL, thinId, Currency.wrap(address(thin))), 10e18);
    }

    /// @dev Set-only: no way to clear it, and setting σ or the penalty again keeps it
    function test_setLiquid_isKeptBySetTokenRisk() public {
        vm.expectEmit(address(riskConfig));
        emit ITriptychRiskConfig.LiquidSet(Currency.wrap(address(thin)));
        riskConfig.setLiquid(Currency.wrap(address(thin)));
        riskConfig.setTokenRisk(Currency.wrap(address(thin)), 1.2e18, 1.04e18, false);
        assertTrue(riskConfig.tokenRisk(Currency.wrap(address(thin))).liquid);
    }

    function test_setLiquid_rules() public {
        vm.prank(ALICE);
        vm.expectRevert(ITriptychRiskConfig.NotAdmin.selector);
        riskConfig.setLiquid(Currency.wrap(address(thin)));

        // Only a token with its risk set
        MockERC20 unlisted = new MockERC20("NEW", 18);
        vm.expectRevert(abi.encodeWithSelector(ITriptychRiskConfig.CannotBeLiquid.selector, address(unlisted)));
        riskConfig.setLiquid(Currency.wrap(address(unlisted)));

        // Only a token with its feed: one listed first and given a pausable feed after must not stay liquid
        MockStock early = new MockStock("EARLY");
        riskConfig.setTokenRisk(Currency.wrap(address(early)), 1.15e18, 1.05e18, true);
        vm.expectRevert(abi.encodeWithSelector(ITriptychRiskConfig.CannotBeLiquid.selector, address(early)));
        riskConfig.setLiquid(Currency.wrap(address(early)));

        // Never a stock: its price pauses, and a liquidation of a position owing it outside its pair would wait
        MockStock nvda = new MockStock("NVDA");
        oracle.addPausableFeed(Currency.wrap(address(nvda)), address(new MockAggregator(8, 180e8)), 1 days, false);
        riskConfig.setTokenRisk(Currency.wrap(address(nvda)), 1.15e18, 1.05e18, true);
        vm.expectRevert(abi.encodeWithSelector(ITriptychRiskConfig.CannotBeLiquid.selector, address(nvda)));
        riskConfig.setLiquid(Currency.wrap(address(nvda)));
    }

    /// @dev The previews offer nothing the borrow would refuse
    function test_previews_offerNoIlliquidBorrowOutsideThePair() public {
        assertEq(lens.maxBorrow(ALICE, id, Currency.wrap(address(thin))), 0);
        assertEq(
            lens.maxLeverage(
                Currency.wrap(address(weth)),
                Currency.wrap(address(usdc)),
                TickMath.MIN_SQRT_PRICE,
                TickMath.MAX_SQRT_PRICE,
                Currency.wrap(address(thin))
            ),
            1e18
        );
        assertFalse(lens.previewOpen(_openBorrowing(10e18)).allowed);
        assertTrue(lens.previewOpen(_openBorrowing(0)).allowed, "a zero amount is no debt");

        riskConfig.setLiquid(Currency.wrap(address(thin)));
        assertGt(lens.maxBorrow(ALICE, id, Currency.wrap(address(thin))), 0);
        assertGt(
            lens.maxLeverage(
                Currency.wrap(address(weth)),
                Currency.wrap(address(usdc)),
                TickMath.MIN_SQRT_PRICE,
                TickMath.MAX_SQRT_PRICE,
                Currency.wrap(address(thin))
            ),
            1e18
        );
        assertTrue(lens.previewOpen(_openBorrowing(10e18)).allowed);
    }

    /// @dev A position owes at most two assets: no third to offer
    function test_previews_offerNoThirdDebt() public {
        riskConfig.setLiquid(Currency.wrap(address(thin)));
        _borrow(ALICE, address(usdc), 100e6);
        assertGt(lens.maxBorrow(ALICE, id, Currency.wrap(address(thin))), 0, "a second debt");
        _borrow(ALICE, address(weth), 0.01e18);
        assertEq(lens.maxBorrow(ALICE, id, Currency.wrap(address(thin))), 0, "no third");
        assertGt(lens.maxBorrow(ALICE, id, Currency.wrap(address(usdc))), 0, "more of one it owes");

        ITriptychPreviews.OpenParams memory params = _openBorrowing(10e18);
        params.borrowAssets = new Currency[](3);
        (params.borrowAssets[0], params.borrowAssets[1], params.borrowAssets[2]) =
        (Currency.wrap(address(thin)), Currency.wrap(address(usdc)), Currency.wrap(address(weth)));
        params.borrowAmounts = new uint256[](3);
        (params.borrowAmounts[0], params.borrowAmounts[1], params.borrowAmounts[2]) = (1e18, 10e6, 0.001e18);
        assertFalse(lens.previewOpen(params).allowed, "three debts");
        params.borrowAmounts[2] = 0;
        assertTrue(lens.previewOpen(params).allowed, "a zero amount is no debt");

        params.borrowAmounts = new uint256[](2);
        vm.expectRevert(ITriptychPreviews.LengthMismatch.selector);
        lens.previewOpen(params);
    }

    function _openBorrowing(uint256 amount) internal view returns (ITriptychPreviews.OpenParams memory params) {
        params.token0 = Currency.wrap(address(weth) < address(usdc) ? address(weth) : address(usdc));
        params.token1 = Currency.wrap(address(weth) < address(usdc) ? address(usdc) : address(weth));
        params.sqrtPaX96 = TickMath.MIN_SQRT_PRICE;
        params.sqrtPbX96 = TickMath.MAX_SQRT_PRICE;
        (params.deposit0, params.deposit1) = Currency.unwrap(params.token0) == address(weth)
            ? (uint256(1e18), uint256(2_000e6))
            : (uint256(2_000e6), uint256(1e18));
        params.borrowAssets = new Currency[](1);
        params.borrowAssets[0] = Currency.wrap(address(thin));
        params.borrowAmounts = new uint256[](1);
        params.borrowAmounts[0] = amount;
        params.swap = true;
    }
}
