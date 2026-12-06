// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {ITriptychLens} from "../../src/interfaces/ITriptychLens.sol";
import {ITriptychPositionManager} from "../../src/interfaces/ITriptychPositionManager.sol";
import {ITriptychPreviews} from "../../src/interfaces/ITriptychPreviews.sol";
import {ITriptychRiskConfig} from "../../src/interfaces/ITriptychRiskConfig.sol";
import {Market} from "../../src/libraries/Market.sol";
import {TriptychPreviews} from "../../src/periphery/TriptychPreviews.sol";
import {Currency} from "../../src/types/Currency.sol";
import {HubFixture} from "../utils/HubFixture.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

/// @notice Optional opening fee: charged on every borrow, added to the debt, minted to the DAO as lender shares
contract BorrowFeeTest is HubFixture {
    using Market for Market.State;

    uint256 usdcId;

    function setUp() public override {
        super.setUp();
        usdcId = Currency.wrap(address(usdc)).toId();
    }

    function _daoUsdc() internal view returns (uint256) {
        uint256 shares = marketManager.balanceOf(DAO, usdcId)
            + marketManager.getMarket(Currency.wrap(address(usdc))).pendingReserveShares;
        return marketManager.convertToAssets(Currency.wrap(address(usdc)), shares);
    }

    function test_defaultIsZero() public {
        assertEq(riskConfig.borrowFeeWad(address(adapter)), 0);
        _borrow(ALICE, address(usdc), 1_000e6);
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc))), 1_000e6);
        assertEq(marketManager.balanceOf(DAO, usdcId), 0);
    }

    function test_setBorrowFee_bounds() public {
        riskConfig.setBorrowFee(address(adapter), 0.002e18);
        assertEq(riskConfig.borrowFeeWad(address(adapter)), 0.002e18);

        vm.expectRevert(ITriptychRiskConfig.InvalidBorrowFee.selector);
        riskConfig.setBorrowFee(address(adapter), 0.002e18 + 1);

        vm.prank(ALICE);
        vm.expectRevert(ITriptychRiskConfig.NotAdmin.selector);
        riskConfig.setBorrowFee(address(adapter), 0);
    }

    function test_feeIsDebtAndGoesToTheDao() public {
        riskConfig.setBorrowFee(address(adapter), 0.002e18); // 0.20%
        uint256 bobBefore =
            marketManager.convertToAssets(Currency.wrap(address(usdc)), marketManager.balanceOf(BOB, usdcId));
        Market.State memory before = marketManager.getMarket(Currency.wrap(address(usdc)));

        _borrow(ALICE, address(usdc), 1_000e6);

        // Alice receives 1,000 and owes 1,002
        assertEq(usdc.balanceOf(ALICE), 1_000e6);
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc))), 1_002e6);

        // Cash only drops by what left; supply and borrows both grow by the fee
        Market.State memory afterBorrow = marketManager.getMarket(Currency.wrap(address(usdc)));
        assertEq(afterBorrow.totalSupplyAssets, before.totalSupplyAssets + 2e6);
        assertEq(afterBorrow.totalBorrowAssets(), before.totalBorrowAssets() + 1_002e6);

        // The DAO owns the fee as lender shares; Bob isn't diluted
        assertApproxEqAbs(_daoUsdc(), 2e6, 1);
        assertApproxEqAbs(
            marketManager.convertToAssets(Currency.wrap(address(usdc)), marketManager.balanceOf(BOB, usdcId)),
            bobBefore,
            1
        );
    }

    /// @notice The protocol's shares wait in the market until `mintReserves`: minting them, at any moment, moves no
    ///         lender's assets and no share price, only where the shares are held
    function test_mintReserves_changesNoSharePrice() public {
        riskConfig.setBorrowFee(address(adapter), 0.002e18);
        _borrow(ALICE, address(usdc), 1_000e6);
        vm.warp(block.timestamp + 30 days);
        marketManager.accrueInterest(Currency.wrap(address(usdc)));

        uint256 pending = marketManager.getMarket(Currency.wrap(address(usdc))).pendingReserveShares;
        assertGt(pending, 0, "fee and reserve shares wait");
        uint256 supply = marketManager.totalSupply(usdcId);
        uint256 bob = marketManager.convertToAssets(Currency.wrap(address(usdc)), marketManager.balanceOf(BOB, usdcId));
        uint256 bobMax = marketManager.maxRedeem(Currency.wrap(address(usdc)), BOB);
        uint256 dao = _daoUsdc();
        uint256 carolShares = _supplyAsCarol(1_000e6);

        vm.prank(CAROL);
        assertEq(marketManager.mintReserves(Currency.wrap(address(usdc))), pending, "anyone may mint them");

        assertEq(marketManager.getMarket(Currency.wrap(address(usdc))).pendingReserveShares, 0);
        assertEq(marketManager.balanceOf(DAO, usdcId), pending, "to protocolReserves");
        assertEq(marketManager.totalSupply(usdcId), supply, "the supply already counted them");
        assertEq(marketManager.convertToAssets(Currency.wrap(address(usdc)), marketManager.balanceOf(BOB, usdcId)), bob);
        assertEq(marketManager.maxRedeem(Currency.wrap(address(usdc)), BOB), bobMax);
        assertEq(_daoUsdc(), dao);
        assertEq(_supplyAsCarol(1_000e6), carolShares, "a new lender gets the same shares");
        assertEq(marketManager.mintReserves(Currency.wrap(address(usdc))), 0, "nothing left to mint");
    }

    /// @notice The protocol's shares earn interest while they wait unminted, exactly what minted ones earn: the
    ///         protocol ends with the same whether `mintReserves` is called at once or never
    function test_pendingReserves_earnTheSameAsMinted() public {
        Currency asset = Currency.wrap(address(usdc));
        riskConfig.setBorrowFee(address(adapter), 0.002e18);
        _borrow(ALICE, address(usdc), 1_000e6);
        vm.warp(block.timestamp + 30 days);
        marketManager.accrueInterest(asset);

        uint256 firstShares = marketManager.getMarket(asset).pendingReserveShares;
        uint256 firstWorth = marketManager.convertToAssets(asset, firstShares);
        assertGt(firstShares, 0, "fee and reserve shares wait");
        uint256 snapshot = vm.snapshotState();

        // Never minted
        vm.warp(block.timestamp + 365 days);
        marketManager.accrueInterest(asset);
        assertEq(marketManager.balanceOf(DAO, usdcId), 0, "still unminted");
        uint256 worthUnminted = marketManager.convertToAssets(asset, firstShares);
        uint256 daoUnminted = _daoUsdc();

        // Minted at once
        vm.revertToState(snapshot);
        marketManager.mintReserves(asset);
        vm.warp(block.timestamp + 365 days);
        marketManager.accrueInterest(asset);

        assertGt(worthUnminted, firstWorth, "unminted shares earned interest");
        assertEq(marketManager.convertToAssets(asset, firstShares), worthUnminted, "what minted ones earned");
        assertEq(_daoUsdc(), daoUnminted, "the protocol ends with the same");
    }

    /// @notice The protocol's shares are supply like any lender's: when every borrower has repaid and every lender
    ///         has left, their assets are still in the market, until they are minted and withdrawn
    function test_reserves_stayWhenEveryoneLeaves() public {
        Currency asset = Currency.wrap(address(usdc));
        riskConfig.setBorrowFee(address(adapter), 0.002e18);
        _borrow(ALICE, address(usdc), _usdcFor(0.5e18));
        vm.warp(block.timestamp + 365 days);
        marketManager.accrueInterest(asset);

        usdc.mint(ALICE, marketManager.debtOf(ALICE, id, asset));
        vm.startPrank(ALICE);
        usdc.approve(address(marketManager), type(uint256).max);
        marketManager.repay(ALICE, id, asset, type(uint256).max);
        vm.stopPrank();
        uint256 bobShares = marketManager.balanceOf(BOB, usdcId);
        vm.prank(BOB);
        marketManager.redeem(asset, bobShares, BOB, BOB);

        uint256 pending = marketManager.getMarket(asset).pendingReserveShares;
        uint256 worth = marketManager.convertToAssets(asset, pending);
        assertEq(marketManager.totalSupply(usdcId), pending, "only the protocol's shares are left, unminted");
        assertGt(worth, 0);
        assertEq(usdc.balanceOf(address(marketManager)), marketManager.getMarket(asset).totalSupplyAssets, "in tokens");
        assertApproxEqAbs(worth, usdc.balanceOf(address(marketManager)), 1, "all of it the protocol's");

        marketManager.mintReserves(asset);
        vm.prank(DAO);
        assertEq(marketManager.redeem(asset, pending, DAO, DAO), worth, "the protocol withdraws like a lender");
        assertLe(usdc.balanceOf(address(marketManager)), 1, "a wei of rounding at most");
    }

    /// @dev Shares a supply by Carol would get now, without keeping it
    function _supplyAsCarol(uint256 assets) internal returns (uint256 shares) {
        uint256 snapshot = vm.snapshotState();
        usdc.mint(CAROL, assets);
        vm.startPrank(CAROL);
        usdc.approve(address(marketManager), assets);
        shares = marketManager.supply(Currency.wrap(address(usdc)), assets, CAROL);
        vm.stopPrank();
        vm.revertToState(snapshot);
    }

    function test_feeCountsInHealth() public {
        // The largest borrow without a fee fails with one: the fee is debt too
        TriptychPreviews lens = new TriptychPreviews(positionManager.adapterAt(0));
        uint256 maxNoFee = lens.maxBorrow(ALICE, id, Currency.wrap(address(usdc)));

        riskConfig.setBorrowFee(address(adapter), 0.002e18);
        uint256 maxWithFee = lens.maxBorrow(ALICE, id, Currency.wrap(address(usdc)));
        assertApproxEqRel(maxWithFee, maxNoFee * 1e18 / 1.002e18, 1e14);

        vm.prank(ALICE);
        vm.expectRevert(ITriptychPositionManager.InsufficientCollateral.selector);
        positionManager.borrow(ALICE, id, Currency.wrap(address(usdc)), maxWithFee * 1001 / 1000, ALICE);
        _borrow(ALICE, address(usdc), maxWithFee);
    }

    function test_previewIncludesFee() public {
        riskConfig.setBorrowFee(address(adapter), 0.002e18);
        TriptychPreviews lens = new TriptychPreviews(positionManager.adapterAt(0));
        Currency[] memory assets = new Currency[](1);
        uint256[] memory amounts = new uint256[](1);
        (assets[0], amounts[0]) = (Currency.wrap(address(usdc)), 2_000e6);
        ITriptychPreviews.OpenPreview memory p = lens.previewOpen(
            ITriptychPreviews.OpenParams({
                token0: Currency.wrap(address(weth)),
                token1: Currency.wrap(address(usdc)),
                sqrtPaX96: TickMath.MIN_SQRT_PRICE,
                sqrtPbX96: TickMath.MAX_SQRT_PRICE,
                deposit0: 1e18,
                deposit1: 0,
                borrowAssets: assets,
                borrowAmounts: amounts,
                swap: true
            })
        );
        assertEq(p.debtUsdWad, 2_004e18);
        assertApproxEqRel(p.collateralUsdWad, 4_000e18, 1e9, "size counts what was borrowed, not the fee");
    }
}
