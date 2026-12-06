// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {Timelocked} from "../../script/Timelocked.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychFactory} from "../../src/interfaces/ITriptychFactory.sol";
import {ITriptychPositionManager} from "../../src/interfaces/ITriptychPositionManager.sol";
import {ITriptychRiskConfig} from "../../src/interfaces/ITriptychRiskConfig.sol";
import {IUnlockCallback} from "../../src/interfaces/callback/IUnlockCallback.sol";
import {WAD} from "../../src/libraries/Constants.sol";
import {HealthLogic} from "../../src/libraries/HealthLogic.sol";
import {HealthMath} from "../../src/libraries/HealthMath.sol";
import {LiquidationLogic} from "../../src/libraries/LiquidationLogic.sol";
import {Market} from "../../src/libraries/Market.sol";
import {Currency} from "../../src/types/Currency.sol";
import {HealthResult} from "../../src/types/HealthResult.sol";
import {priceFromUsd} from "../../src/types/Price.sol";
import {MockAdapter, MockAggregator, MockERC20, MockSwapRouter} from "../mocks/Mocks.sol";
import {Set, deploySet} from "../utils/DeploySet.sol";
import {HubFixture} from "../utils/HubFixture.sol";
import {lockLiquidator} from "../utils/LockLiquidator.sol";
import {badDebtIn} from "../utils/Logs.sol";
import {RouterPlan} from "../utils/RouterPlan.sol";
import {UsdPrices} from "../utils/UsdPrices.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {Vm} from "forge-std/Vm.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

/// @dev Settles only `repaid` (skipping `fee`) to prove the lock rejects an unpaid fee
contract ShortSettler is IUnlockCallback {
    using Market for Market.State;

    function run(ITriptychPositionManager positionManager, address borrower, uint256 id, address asset) external {
        positionManager.unlock(abi.encode(borrower, id, asset));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (address borrower, uint256 id, address asset) = abi.decode(data, (address, uint256, address));
        ITriptychPositionManager positionManager = ITriptychPositionManager(msg.sender);
        (, uint256 repaid, uint256 fee) =
            positionManager.liquidate(borrower, id, Currency.wrap(asset), type(uint256).max, address(this));
        require(fee > 0, "expected non-zero fee");
        MockERC20(asset).mint(address(this), repaid);
        MockERC20(asset).approve(address(positionManager.marketManager()), repaid);
        positionManager.settle(Currency.wrap(asset), repaid);
        return "";
    }
}

contract LiquidationFeeTest is HubFixture {
    using Market for Market.State;

    using RouterPlan for RouterPlan.Plan;

    uint64 constant TEN_PCT = 0.1e18;
    uint64 constant TWENTY_PCT = 0.2e18;

    uint256 usdcId;

    function setUp() public override {
        super.setUp();
        usdcId = Currency.wrap(address(usdc)).toId();
        usdc.mint(CAROL, 1_000_000e6);
        weth.mint(CAROL, 1_000e18);
        vm.startPrank(CAROL);
        usdc.approve(address(marketManager), type(uint256).max);
        weth.approve(address(marketManager), type(uint256).max);
        vm.stopPrank();
    }

    function _daoUsdc() internal view returns (uint256) {
        uint256 shares = marketManager.balanceOf(DAO, usdcId)
            + marketManager.getMarket(Currency.wrap(address(usdc))).pendingReserveShares;
        return marketManager.convertToAssets(Currency.wrap(address(usdc)), shares);
    }

    /*  ================================================
                       RiskConfig & Lens
        ================================================  */

    function test_setLiquidationFee_defaultCapAdminAndPerDex() public {
        assertEq(riskConfig.liquidationFeeWad(address(adapter)), TEN_PCT, "10% from addDex");

        vm.expectEmit(address(riskConfig));
        emit ITriptychRiskConfig.LiquidationFeeSet(address(adapter), TEN_PCT);
        riskConfig.setLiquidationFee(address(adapter), TEN_PCT);
        assertEq(riskConfig.liquidationFeeWad(address(adapter)), TEN_PCT);

        // Movable both ways under the 20% cap
        riskConfig.setLiquidationFee(address(adapter), TWENTY_PCT);
        assertEq(riskConfig.liquidationFeeWad(address(adapter)), TWENTY_PCT);
        riskConfig.setLiquidationFee(address(adapter), 0);
        assertEq(riskConfig.liquidationFeeWad(address(adapter)), 0);

        // Above 20% reverts
        vm.expectRevert(ITriptychRiskConfig.InvalidLiquidationFee.selector);
        riskConfig.setLiquidationFee(address(adapter), TWENTY_PCT + 1);

        // Unknown DEX reverts
        vm.expectRevert(abi.encodeWithSelector(ITriptychRiskConfig.UnknownDex.selector, address(0xDE)));
        riskConfig.setLiquidationFee(address(0xDE), TEN_PCT);

        // Non-admin reverts
        vm.prank(ALICE);
        vm.expectRevert(ITriptychRiskConfig.NotAdmin.selector);
        riskConfig.setLiquidationFee(address(adapter), TEN_PCT);

        // Per-DEX isolation: a second deployment has its own liquidation fee
        Set memory other =
            deploySet(factory, "Other", address(new MockAdapter(factory.positionManagerAddress("Other"))));
        riskConfig.setLiquidationFee(address(adapter), TWENTY_PCT);
        riskConfig.setLiquidationFee(other.adapter, TEN_PCT);
        assertEq(riskConfig.liquidationFeeWad(address(adapter)), TWENTY_PCT);
        assertEq(riskConfig.liquidationFeeWad(other.adapter), TEN_PCT);
    }

    /*  ================================================
                 Worked Examples (0%, 10%, 20%)
        ================================================  */

    function _exampleHealth(uint256 collateralUsd) internal pure returns (HealthResult memory) {
        return
            HealthResult({
                minSurplusUsdWad: -1, healthWad: 0.9e18, collateralUsdWad: collateralUsd, debtUsdWad: 1_000e18
            });
    }

    function _exampleDebt() internal pure returns (HealthLogic.Debt memory) {
        return HealthLogic.Debt({
            asset: Currency.wrap(address(1)), amount: 1_000e6, price: priceFromUsd(1e18, 6), penaltyWad: 1.08e18
        });
    }

    function test_workedExample_case1_collateral1100() public pure {
        HealthResult memory h = _exampleHealth(1_100e18);
        HealthLogic.Debt memory d = _exampleDebt();
        uint256 units = 1_100e18;

        (uint256 s0, uint256 r0, uint256 f0) = LiquidationLogic.seizeFor(h, d, type(uint256).max, units, 0, false);
        (uint256 s10, uint256 r10, uint256 f10) =
            LiquidationLogic.seizeFor(h, d, type(uint256).max, units, TEN_PCT, false);
        (uint256 s20, uint256 r20, uint256 f20) =
            LiquidationLogic.seizeFor(h, d, type(uint256).max, units, TWENTY_PCT, false);

        // Borrower side identical across every fee setting
        assertEq(s0, 1_080e18);
        assertEq(s10, s0);
        assertEq(s20, s0);
        assertEq(r0, 1_000e6);
        assertEq(r10, 1_000e6);
        assertEq(r20, 1_000e6);

        // Bonus = $80 → protocol gets 0, 8, 16 USDG; liquidator keeps $80, $72, $64
        assertEq(f0, 0);
        assertEq(f10, 8e6);
        assertEq(f20, 16e6);
    }

    function test_workedExample_case2_collateral1050_shrunkPenalty() public pure {
        HealthResult memory h = _exampleHealth(1_050e18);
        HealthLogic.Debt memory d = _exampleDebt();
        uint256 units = 1_050e18;

        (uint256 s0, uint256 r0, uint256 f0) = LiquidationLogic.seizeFor(h, d, type(uint256).max, units, 0, false);
        (uint256 s10, uint256 r10, uint256 f10) =
            LiquidationLogic.seizeFor(h, d, type(uint256).max, units, TEN_PCT, false);
        (uint256 s20, uint256 r20, uint256 f20) =
            LiquidationLogic.seizeFor(h, d, type(uint256).max, units, TWENTY_PCT, false);

        assertEq(s0, units);
        assertEq(s10, units);
        assertEq(s20, units);
        assertEq(r0, 1_000e6);
        assertEq(r10, 1_000e6);
        assertEq(r20, 1_000e6);

        // Bonus = $50 → protocol gets 0, 5, 10 USDG; liquidator keeps $50, $45, $40
        assertEq(f0, 0);
        assertEq(f10, 5e6);
        assertEq(f20, 10e6);
    }

    function test_workedExample_case3_collateral1010_floorWriteOff() public pure {
        HealthResult memory h = _exampleHealth(1_010e18);
        HealthLogic.Debt memory d = _exampleDebt();
        uint256 units = 1_010e18;

        (uint256 s0, uint256 r0, uint256 f0) = LiquidationLogic.seizeFor(h, d, type(uint256).max, units, 0, false);
        (uint256 s10, uint256 r10, uint256 f10) =
            LiquidationLogic.seizeFor(h, d, type(uint256).max, units, TEN_PCT, false);
        (uint256 s20, uint256 r20, uint256 f20) =
            LiquidationLogic.seizeFor(h, d, type(uint256).max, units, TWENTY_PCT, false);

        assertEq(s0, units);
        assertEq(s10, units);
        assertEq(s20, units);

        // Repaid and write-off are unchanged; protocol takes nothing when any debt is written off
        assertEq(r0, 990_196_079);
        assertEq(r10, r0);
        assertEq(r20, r0);
        assertEq(f0, 0);
        assertEq(f10, 0);
        assertEq(f20, 0);
        assertEq(d.amount - r10, 9_803_921, "write-off unchanged");
    }

    /*  ================================================
              Write-off: Two-Debt & Partial Edge Cases
        ================================================  */

    /// @notice Two debts, full seize: even if Debt 0 is paid in full, Debt 1 writes off → protocol takes nothing
    function test_twoDebts_fullSeizeWritesOffSecondDebt_zeroesFee() public {
        riskConfig.setLiquidationFee(address(adapter), TEN_PCT);
        // Borrow USDC and WETH (~$7,300 against ~$8,944 collateral), then drop ETH to $525 (~$4,582 collateral):
        // taking all units for USDC leaves WETH bad debt → protocol takes 0
        _borrow(ALICE, address(usdc), 4_500e6);
        _borrow(ALICE, address(weth), 1.4e18);
        ethFeed.set(525e8, block.timestamp);

        HealthResult memory h = positionManager.health(ALICE, id);
        assertLt(h.minSurplusUsdWad, 0);

        vm.recordLogs();
        vm.prank(CAROL);
        (uint256 seized, uint256 repaid, uint256 fee) =
            lockLiquidator().liquidateWithFee(positionManager, ALICE, id, address(usdc), type(uint256).max, CAROL);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(seized, L, "all units taken");
        assertGt(repaid, 0);
        assertGt(badDebtIn(logs, address(marketManager), address(weth)), 0, "second debt written off");
        assertEq(fee, 0, "protocol takes nothing when any debt writes off");
        assertEq(marketManager.getMarket(Currency.wrap(address(usdc))).pendingReserveShares, 0);
    }

    /// @notice Two debts, full seize where Debt 0 is paid in full: another debt still writes off → fee is 0
    function test_twoDebts_fullSeizePaidInFull_zeroesFee() public pure {
        HealthResult memory h = _exampleHealth(1_050e18);
        HealthLogic.Debt memory d = _exampleDebt();
        (uint256 s, uint256 r, uint256 f) = LiquidationLogic.seizeFor(h, d, type(uint256).max, 1_050e18, TEN_PCT, true);
        assertEq(s, 1_050e18);
        assertEq(r, 1_000e6);
        assertEq(f, 0, "protocol takes nothing because another debt writes off");
    }

    /// @notice Partial liquidation when collateral is under 1.02x total debt pays no fee (bad debt is certain)
    function test_partialLiquidationUnderFloor_paysNoFee() public pure {
        HealthResult memory h = _exampleHealth(1_010e18);
        HealthLogic.Debt memory d = _exampleDebt();
        // Repay 500 USDG: partial seize (s < units), but collateral < 1.02x debt → protocol takes 0
        (uint256 s, uint256 r, uint256 f) = LiquidationLogic.seizeFor(h, d, 500e6, 1_010e18, TEN_PCT, true);
        assertLt(s, 1_010e18, "partial seize");
        assertEq(r, 500e6);
        assertEq(f, 0, "no fee when positionManager under 1.02x debt");
    }

    /// @notice Two-debt position under 1.02x total debt pays no fee on either call (even though call 1 is partial)
    function test_twoDebts_underFloor_paysNoFeeOnEitherCall() public {
        riskConfig.setLiquidationFee(address(adapter), TEN_PCT);
        // Collateral(P) = 200 * sqrt(P). At P = $676: collateral = $5,200, debt = $4,500 + 1.4*$676 = $5,446 (0.95x)
        _borrow(ALICE, address(usdc), 4_500e6);
        _borrow(ALICE, address(weth), 1.4e18);
        ethFeed.set(676e8, block.timestamp);

        HealthResult memory h = positionManager.health(ALICE, id);
        assertLt(h.minSurplusUsdWad, 0);
        assertLt(h.collateralUsdWad, FixedPointMathLib.fullMulDiv(h.debtUsdWad, 1.02e18, WAD), "under 1.02x");

        // Call 1: repay WETH (partial seize) -> still pays 0 fee because collateral < 1.02x debt
        weth.mint(CAROL, 10e18);
        vm.startPrank(CAROL);
        weth.approve(address(lockLiquidator()), type(uint256).max);
        (uint256 s1, uint256 r1, uint256 f1) =
            lockLiquidator().liquidateWithFee(positionManager, ALICE, id, address(weth), type(uint256).max, CAROL);
        vm.stopPrank();
        assertLt(s1, L, "call 1 leaves units for call 2");
        assertGt(r1, 0);
        assertEq(f1, 0, "call 1 pays no fee under 1.02x");

        // Call 2: repay USDC (takes remaining units, writes off bad debt) -> also pays 0 fee
        vm.recordLogs();
        vm.prank(CAROL);
        (uint256 s2, uint256 r2, uint256 f2) =
            lockLiquidator().liquidateWithFee(positionManager, ALICE, id, address(usdc), type(uint256).max, CAROL);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(s1 + s2, L, "all units taken across both calls");
        assertGt(r2, 0);
        assertEq(f2, 0, "call 2 pays no fee under 1.02x");
        assertGt(badDebtIn(logs, address(marketManager), address(usdc)), 0, "bad debt written off");
        assertEq(marketManager.getMarket(Currency.wrap(address(weth))).pendingReserveShares, 0);
        assertEq(marketManager.getMarket(Currency.wrap(address(usdc))).pendingReserveShares, 0);
    }

    /// @notice Two-debt position between 1.02x and penalty pays the fee on both calls and writes nothing off
    function test_twoDebts_betweenFloorAndPenalty_paysFeeOnBothCalls() public {
        // Pure seizeFor: $1,050 collateral, two $500 debts (1.05x, between 1.02 and 1.08)
        HealthResult memory h1 =
            HealthResult({minSurplusUsdWad: -1, healthWad: 0.9e18, collateralUsdWad: 1_050e18, debtUsdWad: 1_000e18});
        HealthLogic.Debt memory d500 = HealthLogic.Debt({
            asset: Currency.wrap(address(1)), amount: 500e6, price: priceFromUsd(1e18, 6), penaltyWad: 1.08e18
        });
        (uint256 ps1, uint256 pr1, uint256 pf1) =
            LiquidationLogic.seizeFor(h1, d500, type(uint256).max, 1_050e18, TEN_PCT, true);
        assertEq(ps1, 525e18);
        assertEq(pr1, 500e6);
        assertEq(pf1, 2.5e6, "call 1 fee = 10% of $25 bonus");

        HealthResult memory h2 =
            HealthResult({minSurplusUsdWad: -1, healthWad: 0.9e18, collateralUsdWad: 525e18, debtUsdWad: 500e18});
        (uint256 ps2, uint256 pr2, uint256 pf2) =
            LiquidationLogic.seizeFor(h2, d500, type(uint256).max, 525e18, TEN_PCT, false);
        assertEq(ps2, 525e18);
        assertEq(pr2, 500e6);
        assertEq(pf2, 2.5e6, "call 2 fee = 10% of $25 bonus");

        // On-chain two-debt position between 1.02x and 1.05x (HubFixture pair penalty is 1.05)
        // At P = $900: collateral = $6,000, debt = $4,500 + 1.4*$900 = $5,760 → ratio = 1.0417
        riskConfig.setLiquidationFee(address(adapter), TEN_PCT);
        _borrow(ALICE, address(usdc), 4_500e6);
        _borrow(ALICE, address(weth), 1.4e18);
        ethFeed.set(900e8, block.timestamp);

        HealthResult memory h = positionManager.health(ALICE, id);
        assertLt(h.minSurplusUsdWad, 0);
        assertGe(h.collateralUsdWad, FixedPointMathLib.fullMulDiv(h.debtUsdWad, 1.02e18, WAD), "at least 1.02x");
        assertLt(h.collateralUsdWad, FixedPointMathLib.fullMulDiv(h.debtUsdWad, 1.05e18, WAD), "under 1.05x penalty");

        vm.recordLogs();
        weth.mint(CAROL, 10e18);
        vm.startPrank(CAROL);
        weth.approve(address(lockLiquidator()), type(uint256).max);
        (uint256 s1, uint256 r1, uint256 f1) =
            lockLiquidator().liquidateWithFee(positionManager, ALICE, id, address(weth), type(uint256).max, CAROL);
        vm.stopPrank();
        assertEq(r1, 1.4e18, "WETH repaid in full");
        assertLt(s1, L, "partial seize");
        assertGt(f1, 0, "call 1 pays protocol fee");

        vm.prank(CAROL);
        (uint256 s2, uint256 r2, uint256 f2) =
            lockLiquidator().liquidateWithFee(positionManager, ALICE, id, address(usdc), type(uint256).max, CAROL);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(r2, 4_500e6, "USDC repaid in full");
        assertGt(s2, 0);
        assertGt(f2, 0, "call 2 pays protocol fee");
        assertEq(badDebtIn(logs, address(marketManager), address(usdc)), 0, "no USDC write-off");
        assertEq(badDebtIn(logs, address(marketManager), address(weth)), 0, "no WETH write-off");
    }

    /*  ================================================
             Settlement, Reserves, Event & Sweep
        ================================================  */

    function test_settleWithoutFee_reverts() public {
        riskConfig.setLiquidationFee(address(adapter), TEN_PCT);
        _borrow(ALICE, address(usdc), _usdcFor(0.8e18));
        ethFeed.set(1600e8, block.timestamp);

        ShortSettler short = new ShortSettler();
        vm.expectRevert(ITriptychPositionManager.CurrencyNotSettled.selector);
        short.run(positionManager, ALICE, id, address(usdc));
    }

    function test_feeSettlesIntoReserves_noLenderDilution() public {
        address reserves = makeAddr("reserves");
        factory.setProtocolReserves(reserves);

        riskConfig.setLiquidationFee(address(adapter), TEN_PCT);
        uint256 debt = _usdcFor(0.8e18);
        _borrow(ALICE, address(usdc), debt);
        ethFeed.set(1600e8, block.timestamp);

        uint256 bobBefore =
            marketManager.convertToAssets(Currency.wrap(address(usdc)), marketManager.balanceOf(BOB, usdcId));
        Market.State memory marketBefore = marketManager.getMarket(Currency.wrap(address(usdc)));
        uint256 carolBefore = usdc.balanceOf(CAROL);

        uint256 collateralUsd = positionManager.health(ALICE, id).collateralUsdWad;
        // Expect Liquidate event with the fee field
        vm.prank(CAROL);
        (uint256 seized, uint256 repaid, uint256 fee) =
            lockLiquidator().liquidateWithFee(positionManager, ALICE, id, address(usdc), debt / 2, CAROL);

        assertGt(seized, 0);
        assertEq(repaid, debt / 2);
        // Fee = 10% of (seizedAssets - repaid)
        uint256 seizedAssets =
            FixedPointMathLib.fullMulDiv(FixedPointMathLib.fullMulDiv(collateralUsd, seized, L), 1e6, 1e18);
        assertEq(fee, FixedPointMathLib.fullMulDiv(seizedAssets - repaid, TEN_PCT, WAD));
        assertEq(carolBefore - usdc.balanceOf(CAROL), repaid + fee, "liquidator paid repay + fee");

        // Market accounting & cash conservation
        Market.State memory marketAfter = marketManager.getMarket(Currency.wrap(address(usdc)));
        assertEq(marketAfter.totalSupplyAssets, marketBefore.totalSupplyAssets + fee, "fee added to supply");
        assertEq(
            usdc.balanceOf(address(marketManager)),
            marketAfter.totalSupplyAssets - marketAfter.totalBorrowAssets(),
            "cash conserved"
        );
        assertGt(marketAfter.pendingReserveShares, 0, "fee shares wait in pendingReserveShares");
        assertApproxEqAbs(
            marketManager.convertToAssets(Currency.wrap(address(usdc)), marketManager.balanceOf(BOB, usdcId)),
            bobBefore,
            1,
            "Bob is not diluted"
        );

        // Minting the pending reserve shares pays them to protocolReserves
        uint256 pending = marketAfter.pendingReserveShares;
        assertEq(marketManager.mintReserves(Currency.wrap(address(usdc))), pending);
        assertEq(marketManager.balanceOf(reserves, usdcId), pending);
        assertApproxEqAbs(marketManager.convertToAssets(Currency.wrap(address(usdc)), pending), fee, 1);
    }

    function test_liquidateEvent_emitsFee() public {
        riskConfig.setLiquidationFee(address(adapter), TEN_PCT);
        uint256 debt = _usdcFor(0.8e18);
        _borrow(ALICE, address(usdc), debt);
        ethFeed.set(1600e8, block.timestamp);

        uint256 repay = 1_000e6;
        uint256 collateralUsd = positionManager.health(ALICE, id).collateralUsdWad;
        uint256 expectedSeized = L * (repay * 1e12 * 1.05e18 / WAD) / collateralUsd;
        uint256 expectedSeizedAssets =
            FixedPointMathLib.fullMulDiv(FixedPointMathLib.fullMulDiv(collateralUsd, expectedSeized, L), 1e6, 1e18);
        uint256 expectedFee = FixedPointMathLib.fullMulDiv(expectedSeizedAssets - repay, TEN_PCT, WAD);

        vm.expectEmit(true, true, true, true, address(positionManager));
        emit ITriptychPositionManager.Liquidate(
            ALICE, id, Currency.wrap(address(usdc)), CAROL, expectedSeized, repay, expectedFee
        );
        vm.prank(CAROL);
        lockLiquidator().liquidateWithFee(positionManager, ALICE, id, address(usdc), repay, CAROL);
    }

    /*  ================================================
                       Rounding (Rule 5)
        ================================================  */

    /// @notice Fee rounds down; a 1-wei fee when share price > 1 rounds to 0 shares without reverting and stays with
    ///         lenders (cash conserved)
    function test_rounding_feeDownAndZeroFeeSharesDontRevert() public {
        // Pure unit rounding down: 124 wei repaid × 8% × 10% = 0.992 wei → 0; 125 wei → 1 wei
        HealthResult memory h = _exampleHealth(1_100e18);
        HealthLogic.Debt memory d = _exampleDebt();
        (,, uint256 f124) = LiquidationLogic.seizeFor(h, d, 124, 1_100e18, TEN_PCT, false);
        (,, uint256 f125) = LiquidationLogic.seizeFor(h, d, 125, 1_100e18, TEN_PCT, false);
        assertEq(f124, 0, "0.992 rounds down to 0");
        assertEq(f125, 1, "1.000 gives 1");

        // Raise share price above 1 via interest accrual so a 1-wei fee yields 0 shares (toShares rounds down)
        riskConfig.setLiquidationFee(address(adapter), TEN_PCT);
        uint256 debt = _usdcFor(0.8e18);
        _borrow(ALICE, address(usdc), debt);
        vm.warp(block.timestamp + 365 days);
        ethFeed.set(1600e8, block.timestamp);
        (address usdcAgg,,) = oracle.feedOf(Currency.wrap(address(usdc)));
        MockAggregator(usdcAgg).set(1e8, block.timestamp);
        marketManager.accrueInterest(Currency.wrap(address(usdc)));
        // Clear existing pending reserves so we observe the exact delta
        marketManager.mintReserves(Currency.wrap(address(usdc)));

        // 220 wei repaid at 5% penalty → ~10-11 wei bonus → 1 wei fee at 10%
        uint256 supplyBefore = marketManager.getMarket(Currency.wrap(address(usdc))).totalSupplyAssets;
        vm.prank(CAROL);
        (, uint256 repaid, uint256 fee) =
            lockLiquidator().liquidateWithFee(positionManager, ALICE, id, address(usdc), 220, CAROL);
        assertEq(repaid, 220);
        assertEq(fee, 1, "1-wei fee");

        // Cash conservation holds even if feeShares rounded to 0
        Market.State memory afterM = marketManager.getMarket(Currency.wrap(address(usdc)));
        assertGe(afterM.totalSupplyAssets, supplyBefore + 1);
        assertEq(
            usdc.balanceOf(address(marketManager)),
            afterM.totalSupplyAssets - afterM.totalBorrowAssets(),
            "cash conserved on 1-wei fee"
        );
    }

    struct SeizeFuzz {
        uint96 collateralUsd;
        uint96 debtUsd;
        uint96 debtAmount;
        uint64 penaltyWad;
        uint64 feeWad;
        uint96 maxRepay;
        uint96 units;
        bool hasOtherDebt;
    }

    function testFuzz_seizeFor_invariants(SeizeFuzz memory inp) public pure {
        uint256 collateralUsd = bound(inp.collateralUsd, 1e12, 1e27);
        uint256 debtUsd = bound(inp.debtUsd, 1e12, 1e27);
        uint256 debtAmount = bound(inp.debtAmount, 1, 1e18);
        uint256 penaltyWad = bound(inp.penaltyWad, 1.02e18, 1.25e18);
        uint256 feeWad = bound(inp.feeWad, 0, TWENTY_PCT);
        uint256 maxRepay = bound(inp.maxRepay, 1, 1e18);
        uint256 units = bound(inp.units, 1, 1e24);

        HealthResult memory h = HealthResult({
            minSurplusUsdWad: -1, healthWad: 0.9e18, collateralUsdWad: collateralUsd, debtUsdWad: debtUsd
        });
        HealthLogic.Debt memory d = HealthLogic.Debt({
            asset: Currency.wrap(address(1)), amount: debtAmount, price: priceFromUsd(1e18, 6), penaltyWad: penaltyWad
        });

        (uint256 s0, uint256 r0, uint256 f0) = LiquidationLogic.seizeFor(h, d, maxRepay, units, 0, inp.hasOtherDebt);
        (uint256 s, uint256 r, uint256 f) = LiquidationLogic.seizeFor(h, d, maxRepay, units, feeWad, inp.hasOtherDebt);

        // Borrower and lender sides untouched: seizedUnits and repayAssets never depend on feeWad
        assertEq(s, s0, "seized units independent of fee");
        assertEq(r, r0, "repaid assets independent of fee");
        assertEq(f0, 0, "zero fee setting gives zero fee");
        assertLe(r, debtAmount, "never repays past debt");

        // Fee is bounded by (seized value - repaid) * feeWad
        uint256 seizedAssets =
            FixedPointMathLib.fullMulDiv(FixedPointMathLib.fullMulDiv(collateralUsd, s, units), 1e6, 1e18);
        uint256 maxFee = seizedAssets > r ? FixedPointMathLib.fullMulDiv(seizedAssets - r, feeWad, WAD) : 0;
        assertLe(f, maxFee, "fee <= (seized - repaid) * feeWad");

        // No fee when collateral is under 1.02x debt or when taking the last unit writes debt off
        if (FixedPointMathLib.fullMulDiv(collateralUsd, WAD, 1.02e18) < debtUsd) {
            assertEq(f, 0, "no fee when positionManager under 1.02x debt");
        }
        if (s == units && (r < debtAmount || inp.hasOtherDebt)) {
            assertEq(f, 0, "no protocol fee on any write-off");
        }
    }

    /*  ================================================
             Mid-Flight Timelocked Fee Change
        ================================================  */

    /// @notice A liquidator builds a router plan while fee is 10%; a timelocked change moves the fee to 20% or 0%
    ///         before execution. The router settles the live `repaid + fee` reported by the core.
    function test_midFlightFeeChange_routerSettlesLiveFee() public {
        // Put the factory behind a timelock so the fee change goes through it
        address[] memory owner = new address[](1);
        owner[0] = address(this);
        TimelockController timelock = new TimelockController(0, owner, owner, address(0));
        factory.setPendingAdmin(address(timelock));
        Timelocked.execute(timelock, address(factory), abi.encodeCall(ITriptychFactory.acceptAdmin, ()));
        Timelocked.execute(
            timelock,
            address(riskConfig),
            abi.encodeCall(ITriptychRiskConfig.setLiquidationFee, (address(adapter), TEN_PCT))
        );

        uint256 debt = _usdcFor(0.8e18);
        _borrow(ALICE, address(usdc), debt);
        ethFeed.set(1600e8, block.timestamp);
        adapter.setPoolSqrtPrice(UsdPrices.sqrtPriceX96(1600e18, 1e18, 18, 6));

        // Router swaps WETH → USDC at $1600
        MockSwapRouter triptychRouter = new MockSwapRouter(positionManager.adapterAt(0), address(weth), address(0));
        triptychRouter.setRate(address(weth), address(usdc), 1600e6, 1e18);
        vm.prank(CAROL);
        positionManager.setOperator(address(triptychRouter), true);

        // Liquidator reads live fee (10%) from riskConfig and builds the router plan
        assertEq(riskConfig.liquidationFeeWad(address(adapter)), TEN_PCT);
        RouterPlan.Plan memory p;
        p = p.liquidate(ALICE, id, address(usdc), type(uint256).max);
        p = p.redeem(id, type(uint256).max, 0, 0);
        p = p.swap(address(weth), address(usdc), type(uint256).max, 0, "");

        // Mid-flight: timelock raises the liquidation fee from 10% to 20% before Carol's tx lands
        uint256 snap = vm.snapshotState();
        Timelocked.execute(
            timelock,
            address(riskConfig),
            abi.encodeCall(ITriptychRiskConfig.setLiquidationFee, (address(adapter), TWENTY_PCT))
        );

        uint256 carolBefore = usdc.balanceOf(CAROL);
        vm.prank(CAROL);
        triptychRouter.execute(p.actions, p.params, block.timestamp, false);

        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(address(usdc))), 0);
        // 5% penalty × 20% fee = 1% of debt went to protocol reserves
        assertApproxEqAbs(_daoUsdc(), debt / 100, 2, "settled live 20% fee");
        assertGt(usdc.balanceOf(CAROL) - carolBefore, 0, "liquidator kept remaining 80% of bonus");

        // Now test the opposite: timelock lowers fee to 0% mid-flight; same plan settles 0 fee
        vm.revertToState(snap);
        Timelocked.execute(
            timelock, address(riskConfig), abi.encodeCall(ITriptychRiskConfig.setLiquidationFee, (address(adapter), 0))
        );

        uint256 carolBefore0 = usdc.balanceOf(CAROL);
        vm.prank(CAROL);
        triptychRouter.execute(p.actions, p.params, block.timestamp, false);

        assertEq(marketManager.getMarket(Currency.wrap(address(usdc))).pendingReserveShares, 0, "settled live 0% fee");
        assertGt(usdc.balanceOf(CAROL) - carolBefore0, 0);
    }
}
