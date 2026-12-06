// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychCore} from "../../src/interfaces/ITriptychCore.sol";
import {ITriptychPositionManager} from "../../src/interfaces/ITriptychPositionManager.sol";
import {ITriptychRiskConfig} from "../../src/interfaces/ITriptychRiskConfig.sol";
import {ACTION_BORROW, ACTION_OPEN, ACTION_SUPPLY} from "../../src/libraries/Constants.sol";
import {TriptychRiskConfig} from "../../src/modules/TriptychRiskConfig.sol";
import {Currency} from "../../src/types/Currency.sol";
import {SymAdapter, SymDeployment, SymERC20, SymLocker, SymOracle} from "./SymbolicMocks.sol";
import {Test} from "forge-std/Test.sol";

/// @notice Halmos symbolic proofs on real TriptychPositionManager EVM bytecode
///         (access control, non-transferability, delisting, unlock settlement/reentrancy, pauses, bad debt)
contract PositionManagerSymbolicTest is Test {
    SymDeployment dep;
    TriptychMarketManager marketManager;
    TriptychPositionManager positionManager;
    TriptychRiskConfig riskConfig;
    SymOracle oracle;
    SymAdapter adapter;
    SymLocker locker;

    SymERC20 token0;
    SymERC20 token1;
    Currency cur0;
    Currency cur1;

    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);
    uint256 id;

    function setUp() public {
        vm.warp(1_000_000);
        dep = new SymDeployment();
        marketManager = dep.marketManager();
        positionManager = dep.positionManager();
        riskConfig = TriptychRiskConfig(dep.riskConfig());
        oracle = SymOracle(dep.oracle());
        adapter = dep.adapter();
        locker = new SymLocker(positionManager, marketManager);

        token0 = new SymERC20(18);
        token1 = new SymERC20(18);
        cur0 = Currency.wrap(address(token0));
        cur1 = Currency.wrap(address(token1));

        oracle.setPrice(cur0, 1e36);
        oracle.setPrice(cur1, 1e36);

        marketManager.createMarket(cur0);
        marketManager.setReserveFactor(cur0, 0.1e18);
        marketManager.createMarket(cur1);
        marketManager.setReserveFactor(cur1, 0.1e18);

        riskConfig.setTokenRisk(cur0, 1.1e18, 1.05e18, true);
        riskConfig.setLiquid(cur0);
        riskConfig.setTokenRisk(cur1, 1.1e18, 1.05e18, true);
        riskConfig.setLiquid(cur1);

        token0.mint(BOB, 1_000_000e18);
        token1.mint(BOB, 1_000_000e18);
        vm.startPrank(BOB);
        token0.approve(address(marketManager), type(uint256).max);
        token1.approve(address(marketManager), type(uint256).max);
        marketManager.supply(cur0, 1_000_000e18, BOB);
        marketManager.supply(cur1, 1_000_000e18, BOB);
        vm.stopPrank();

        // Open position 1 for ALICE: 100 units, each unit holds 1e18 token0 + 1e18 token1 ($2/unit = $200 total)
        bytes memory openData = abi.encode(address(token0), address(token1), uint256(100), uint256(1e18), uint256(1e18));
        (id,,,,,) = positionManager.open(address(adapter), ALICE, ALICE, openData);
    }

    /// @notice Position units can NEVER be transferred or approved
    /// @dev mirrors: TriptychVerity.CoreImports.positionManager_transfer_always_reverts,
    ///      TriptychVerity.CoreImports.positionManager_transferFrom_always_reverts,
    ///      TriptychVerity.CoreImports.positionManager_approve_always_reverts
    function check_nonTransferable(address from, address to, uint256 posId, uint256 amt) public view {
        try positionManager.transfer(to, posId, amt) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.NonTransferable.selector);
        }

        try positionManager.transferFrom(from, to, posId, amt) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.NonTransferable.selector);
        }

        try positionManager.approve(to, posId, amt) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.NonTransferable.selector);
        }
    }

    /// @notice Unauthorized callers cannot increaseLiquidity, redeem, or borrow for ALICE
    function check_authorization(address caller, uint256 amt) public {
        vm.assume(caller != ALICE);
        vm.assume(!positionManager.isOperator(ALICE, caller));

        vm.startPrank(caller);
        try positionManager.increaseLiquidity(ALICE, id, caller, abi.encode(uint256(1))) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.Unauthorized.selector);
        }

        try positionManager.redeem(ALICE, id, amt, caller, "") {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.Unauthorized.selector);
        }

        try positionManager.borrow(ALICE, id, cur0, amt, caller) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.Unauthorized.selector);
        }
        vm.stopPrank();
    }

    /// @notice liquidate and settle ALWAYS revert NotLocker for EVERY caller (including address(0)) outside an active unlock
    function check_onlyLocker_enforcedOutsideUnlock(address caller, uint256 maxRepay, uint256 settleAmt) public {
        vm.startPrank(caller);
        try positionManager.liquidate(ALICE, id, cur0, maxRepay, caller) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.NotLocker.selector);
        }

        try positionManager.settle(cur0, settleAmt) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.NotLocker.selector);
        }
        vm.stopPrank();
    }

    /// @notice Delisting cannot be bypassed even inside unlock() via borrow(bob, id) + liquidate(alice, id, receiver=bob)
    /// @dev mirrors: TriptychVerity.RiskConfigImport.requireListed_reverts_if_token0_delisted,
    ///      TriptychVerity.RiskConfigImport.requireListed_reverts_if_token1_delisted
    function check_delistedToken_cannotBorrow_evenInUnlockWithLiquidate(uint64 borrowAmt) public {
        vm.assume(borrowAmt > 0 && borrowAmt <= 100e18);

        vm.prank(ALICE);
        positionManager.borrow(ALICE, id, cur0, 100e18, ALICE);

        adapter.setHoldingsPerUnit(id, 0.5e18, 0.5e18);
        riskConfig.setTokenRisk(cur0, 1.1e18, 1.05e18, false);

        vm.prank(BOB);
        positionManager.setOperator(address(locker), true);
        token0.mint(address(locker), 200e18);
        vm.prank(address(locker));
        token0.approve(address(marketManager), type(uint256).max);

        bytes memory data =
            abi.encode(SymLocker.Mode.BorrowThenLiquidate, ALICE, BOB, id, cur0, uint256(borrowAmt), type(uint256).max);
        try locker.run(data) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychRiskConfig.CollateralNotEnabled.selector);
        }
    }

    /// @notice Healthy positions can NEVER be liquidated for any maxRepay
    function check_healthyPosition_neverLiquidatable(uint256 maxRepay) public {
        vm.prank(ALICE);
        positionManager.borrow(ALICE, id, cur0, 100e18, ALICE);
        assert(positionManager.health(ALICE, id).minSurplusUsdWad >= 0);

        bytes memory data =
            abi.encode(SymLocker.Mode.LiquidateAndSettle, ALICE, id, cur0, maxRepay, BOB, uint256(0), true);
        try locker.run(data) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.NotLiquidatable.selector);
        }
    }

    /// @notice Across ALL 2^256 settleAmt values, unlock() succeeds IFF settleAmt == repaid + fee
    function check_unlock_settlementExactness(uint256 settleAmt) public {
        vm.prank(ALICE);
        positionManager.borrow(ALICE, id, cur0, 100e18, ALICE);
        // Drop collateral so position is liquidatable
        adapter.setHoldingsPerUnit(id, 0.5e18, 0.5e18);

        token0.mint(address(locker), 500e18);
        vm.prank(address(locker));
        token0.approve(address(marketManager), type(uint256).max);

        bytes memory data =
            abi.encode(SymLocker.Mode.LiquidateAndSettle, ALICE, id, cur0, uint256(50e18), BOB, settleAmt, false);
        try locker.run(data) {
            uint256 due = locker.lastRepaid() + locker.lastFee();
            assert(settleAmt == due);
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            // Under-settle -> CurrencyNotSettled, over-settle -> MoreThanUnsettled, > int256.max -> SafeCast Overflow
            assert(
                sel == ITriptychPositionManager.CurrencyNotSettled.selector
                    || sel == ITriptychPositionManager.MoreThanUnsettled.selector
                    || settleAmt > uint256(type(int256).max)
            );
        }
    }

    /// @notice A position queued for deferred check inside unlock() CANNOT be liquidated in the same lock
    function check_unlock_cannotLiquidateDeferred(uint256 maxRepay) public {
        vm.prank(ALICE);
        positionManager.setOperator(address(locker), true);

        bytes memory data = abi.encode(SymLocker.Mode.LiquidateDeferred, ALICE, id, cur0, uint256(10e18), maxRepay);
        try locker.run(data) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.CheckPending.selector);
        }
    }

    /// @notice Nested unlock() and resolveBadDebt() inside unlock() ALWAYS revert AlreadyUnlocked
    function check_unlock_noNestingOrResolveBadDebt() public {
        try locker.run(abi.encode(SymLocker.Mode.NestedUnlock)) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.AlreadyUnlocked.selector);
        }

        try locker.run(abi.encode(SymLocker.Mode.ResolveBadDebtInUnlock, ALICE, id)) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.AlreadyUnlocked.selector);
        }
    }

    /// @notice resolveBadDebt reverts CollateralRemaining whenever collateral has non-zero USD value
    function check_resolveBadDebt_neverStealsValuableCollateral(address caller) public {
        vm.prank(ALICE);
        positionManager.borrow(ALICE, id, cur0, 50e18, ALICE);
        assert(positionManager.health(ALICE, id).collateralUsdWad > 0);

        vm.prank(caller);
        try positionManager.resolveBadDebt(ALICE, id) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.CollateralRemaining.selector);
        }
    }

    /// @notice Unopened position ids (0 or > _positionCount) ALWAYS revert PositionNotFound on health() and direct borrow()
    function check_unopenedPosition_revertsPositionNotFound(uint256 badId, uint256 amt) public {
        vm.assume(badId == 0 || badId >= positionManager.nextPositionId(address(adapter)));

        try positionManager.health(ALICE, badId) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.PositionNotFound.selector);
        }

        vm.prank(ALICE);
        try positionManager.borrow(ALICE, badId, cur0, amt, ALICE) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.PositionNotFound.selector);
        }
    }

    /// @notice Pauses block open/supply/borrow, while exits (redeem, full repay, withdraw) remain live
    function check_pauses_blockEntry_neverBlockExits(address actor) public {
        vm.assume(actor != address(0));
        vm.prank(ALICE);
        positionManager.borrow(ALICE, id, cur0, 50e18, ALICE);

        riskConfig.setPaused(address(adapter), ACTION_OPEN, true);
        riskConfig.setPaused(address(positionManager), ACTION_SUPPLY, true);
        riskConfig.setPaused(address(adapter), ACTION_BORROW, true);

        bytes memory openData = abi.encode(address(token0), address(token1), uint256(10), uint256(1e18), uint256(1e18));
        vm.prank(actor);
        try positionManager.open(address(adapter), ALICE, ALICE, openData) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychCore.Paused.selector);
        }

        token0.mint(actor, 1e18);
        vm.prank(actor);
        try marketManager.supply(cur0, 1e18, actor) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychCore.Paused.selector);
        }

        vm.prank(ALICE);
        try positionManager.borrow(ALICE, id, cur0, 1e18, ALICE) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychCore.Paused.selector);
        }

        // Exits remain unblocked even while all entries are paused
        uint256 owed = marketManager.debtOf(ALICE, id, cur0);
        token0.mint(ALICE, owed);
        vm.startPrank(ALICE);
        token0.approve(address(marketManager), owed);
        marketManager.repay(ALICE, id, cur0, type(uint256).max);
        positionManager.redeem(ALICE, id, 100, ALICE, "");
        vm.stopPrank();
        assert(positionManager.balanceOf(ALICE, id) == 0);
        assert(!marketManager.hasDebt(ALICE, id));

        vm.prank(BOB);
        marketManager.redeem(cur0, 1e18, BOB, BOB);
    }

    /// @notice Borrow-before-open inside unlock() enforces end-of-lock health and leaves transient state clean
    function check_unlock_borrowBeforeOpen_andCleanExit(address recipient) public {
        vm.assume(recipient != address(0));
        vm.prank(recipient);
        positionManager.setOperator(address(locker), true);

        bytes memory openData = abi.encode(address(token0), address(token1), uint256(100), uint256(1e18), uint256(1e18));
        locker.run(abi.encode(SymLocker.Mode.BorrowThenOpen, recipient, cur0, uint256(50e18), openData));

        uint256 newId = positionManager.nextPositionId(address(adapter)) - 1;
        assert(positionManager.balanceOf(recipient, newId) == 100);
        assert(positionManager.health(recipient, newId).minSurplusUsdWad >= 0);

        // Second unlock succeeds, proving _locker == 0 and deferred flags/count were cleared
        locker.run(abi.encode(SymLocker.Mode.BorrowThenOpen, recipient, cur0, uint256(10e18), openData));
    }

    /// @notice Borrowing an illiquid token outside the collateral pair ALWAYS reverts IlliquidDebtOutsideItsPair
    /// @dev mirrors: TriptychVerity.Proof.PositionManager.illiquid_debt_gate
    function check_illiquidDebtOutsidePair_alwaysReverts(address borrower) public {
        vm.assume(borrower != address(0));
        SymERC20 token2 = new SymERC20(18);
        Currency cur2 = Currency.wrap(address(token2));
        oracle.setPrice(cur2, 1e36);
        marketManager.createMarket(cur2);
        marketManager.setReserveFactor(cur2, 0.1e18);
        // Set risk for token2 WITHOUT marking it liquid (`liquid == false`)
        riskConfig.setTokenRisk(cur2, 1.1e18, 1.05e18, true);

        token2.mint(BOB, 1_000e18);
        vm.startPrank(BOB);
        token2.approve(address(marketManager), 1_000e18);
        marketManager.supply(cur2, 1_000e18, BOB);
        vm.stopPrank();

        // Open a heavily overcollateralized ($200) position for arbitrary borrower; borrowing $10 of illiquid token2 still reverts
        bytes memory openData = abi.encode(address(token0), address(token1), uint256(100), uint256(1e18), uint256(1e18));
        (uint256 posId,,,,,) = positionManager.open(address(adapter), borrower, borrower, openData);

        vm.prank(borrower);
        try positionManager.borrow(borrower, posId, cur2, 10e18, borrower) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.IlliquidDebtOutsideItsPair.selector);
        }
    }

    /// @notice Full-seize underwater liquidation charges 0 protocol fee, auto-writes off remaining debt,
    ///         and strictly conserves positionManager totalSupply(id) == adapter.trackedUnits(id)
    /// @dev mirrors: TriptychVerity.Proof.PositionManager.seizeFor_complete_safety,
    ///      TriptychVerity.Proof.PositionManager.unit_supply_discipline
    function check_liquidate_fullSeizeAutoWritesOffAndZeroFee() public {
        riskConfig.setLiquidationFee(address(adapter), 0.1e18);
        vm.prank(ALICE);
        positionManager.borrow(ALICE, id, cur0, 100e18, ALICE);

        // Drop collateral to $20 ($0.10 + $0.10 per unit * 100) vs $100 debt -> deeply underwater
        adapter.setHoldingsPerUnit(id, 0.1e18, 0.1e18);

        uint256 totalSupplyBefore = positionManager.totalSupply(id);
        token0.mint(address(locker), 200e18);
        vm.prank(address(locker));
        token0.approve(address(marketManager), type(uint256).max);

        bytes memory data =
            abi.encode(SymLocker.Mode.LiquidateAndSettle, ALICE, id, cur0, type(uint256).max, BOB, uint256(0), true);
        locker.run(data);

        // 1. All 100 units seized to BOB; totalSupply(id) conserved identically
        assert(locker.lastSeized() == 100);
        assert(positionManager.balanceOf(ALICE, id) == 0);
        assert(positionManager.balanceOf(BOB, id) == 100);
        assert(positionManager.totalSupply(id) == totalSupplyBefore);
        assert(positionManager.totalSupply(id) == adapter.trackedUnits(id));

        // 2. Underwater liquidation charges ZERO protocol fee
        assert(locker.lastFee() == 0);

        // 3. Last-unit seizure atomically wrote off unbacked residual debt (no zombie debt)
        assert(!marketManager.hasDebt(ALICE, id));
    }

    /// @notice Unit supply discipline across open, increaseLiquidity (non-holder rejected), and redeem
    /// @dev mirrors: TriptychVerity.Proof.PositionManager.unit_supply_discipline
    function check_unitSupplyDiscipline_openIncreaseRedeem(uint64 addUnits, uint64 redeemUnits) public {
        vm.assume(addUnits > 0 && addUnits <= 1000);
        vm.assume(redeemUnits > 0 && redeemUnits <= 100 + addUnits);

        // Non-holder BOB cannot increaseLiquidity on ALICE's position
        vm.prank(BOB);
        try positionManager.increaseLiquidity(BOB, id, BOB, abi.encode(uint256(addUnits))) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.NotAHolder.selector);
        }

        // open() with 0 units reverts ZeroAmount
        bytes memory zeroOpen = abi.encode(address(token0), address(token1), uint256(0), uint256(1e18), uint256(1e18));
        try positionManager.open(address(adapter), ALICE, ALICE, zeroOpen) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.ZeroAmount.selector);
        }

        // Holder ALICE increases liquidity -> totalSupply(id) == adapter.trackedUnits(id)
        vm.prank(ALICE);
        positionManager.increaseLiquidity(ALICE, id, ALICE, abi.encode(uint256(addUnits)));
        assert(positionManager.totalSupply(id) == 100 + uint256(addUnits));
        assert(positionManager.totalSupply(id) == adapter.trackedUnits(id));

        // Holder ALICE redeems -> totalSupply(id) == adapter.trackedUnits(id)
        vm.prank(ALICE);
        positionManager.redeem(ALICE, id, redeemUnits, ALICE, "");
        assert(positionManager.totalSupply(id) == 100 + uint256(addUnits) - uint256(redeemUnits));
        assert(positionManager.totalSupply(id) == adapter.trackedUnits(id));
    }
}
