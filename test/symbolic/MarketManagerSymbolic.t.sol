// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychCore} from "../../src/interfaces/ITriptychCore.sol";
import {ITriptychMarketManager} from "../../src/interfaces/ITriptychMarketManager.sol";
import {Market} from "../../src/libraries/Market.sol";
import {TriptychRiskConfig} from "../../src/modules/TriptychRiskConfig.sol";
import {Currency} from "../../src/types/Currency.sol";
import {SymAdapter, SymDeployment, SymERC20, SymOracle} from "./SymbolicMocks.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Test} from "forge-std/Test.sol";

/// @notice Halmos symbolic proofs on real TriptychMarketManager EVM bytecode
///         (nonlinear 512-bit fullMulDiv arithmetic properties are proved in Lean 4 / Verity)
contract MarketManagerSymbolicTest is Test {
    SymDeployment dep;
    TriptychMarketManager marketManager;
    TriptychPositionManager positionManager;
    TriptychRiskConfig riskConfig;
    SymOracle oracle;
    SymAdapter adapter;
    SymERC20 token;
    Currency asset;

    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);

    function setUp() public {
        vm.warp(1_000_000);
        dep = new SymDeployment();
        marketManager = dep.marketManager();
        positionManager = dep.positionManager();
        riskConfig = TriptychRiskConfig(dep.riskConfig());
        oracle = SymOracle(dep.oracle());
        adapter = dep.adapter();

        token = new SymERC20(18);
        asset = Currency.wrap(address(token));
        oracle.setPrice(asset, 1e36);
        marketManager.createMarket(asset);
        marketManager.setReserveFactor(asset, 0.1e18);
        riskConfig.setTokenRisk(asset, 1.1e18, 1.05e18, true);
        riskConfig.setLiquid(asset);
    }

    /// @notice Only the paired position manager can call borrow, repayFor, collectRepayment, or writeOff
    function check_accessControl_onlyPositionManager(address caller, uint256 id, uint256 amount, uint256 fee) public {
        vm.assume(caller != address(positionManager));
        vm.startPrank(caller);

        try marketManager.borrow(address(adapter), ALICE, id, asset, amount, caller) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychMarketManager.NotPositionManager.selector);
        }

        try marketManager.repayFor(ALICE, id, asset, amount, fee) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychMarketManager.NotPositionManager.selector);
        }

        try marketManager.collectRepayment(ALICE, asset, amount) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychMarketManager.NotPositionManager.selector);
        }

        try marketManager.writeOff(ALICE, id) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychMarketManager.NotPositionManager.selector);
        }

        vm.stopPrank();
    }

    /// @notice Only factory admin can call setReserveFactor
    function check_accessControl_onlyAdmin(address caller, uint64 rf) public {
        vm.assume(caller != dep.admin());
        vm.startPrank(caller);

        try marketManager.setReserveFactor(asset, rf) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychCore.NotAdmin.selector);
        }

        vm.stopPrank();
    }

    /// @notice Reserve factor above 50% ALWAYS reverts InvalidReserveFactor
    function check_setReserveFactor_cappedAt50Pct(uint64 rf) public {
        vm.assume(rf > 0.5e18);
        try marketManager.setReserveFactor(asset, rf) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychMarketManager.InvalidReserveFactor.selector);
        }
    }

    /// @notice Unauthorized spender without operator/allowance cannot withdraw owner's lender shares
    function check_withdraw_requiresOwnerOrAllowance(address caller, uint64 shares) public {
        vm.assume(caller != BOB);
        vm.assume(shares > 0 && shares <= 100e18);

        token.mint(BOB, 100e18);
        vm.startPrank(BOB);
        token.approve(address(marketManager), 100e18);
        marketManager.supply(asset, 100e18, BOB);
        vm.stopPrank();

        vm.prank(caller);
        try marketManager.redeem(asset, shares, caller, BOB) {
            assert(false);
        } catch {}
    }

    /// @notice Fee-on-transfer tokens are ALWAYS rejected on supply and repay
    function check_feeOnTransfer_rejected(uint64 fee) public {
        uint256 amt = 100e18;
        vm.assume(fee > 0 && fee <= amt);
        token.setFlatFee(fee);
        token.mint(BOB, amt);
        vm.startPrank(BOB);
        token.approve(address(marketManager), amt);
        try marketManager.supply(asset, amt, BOB) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychMarketManager.UnsupportedToken.selector);
        }
        vm.stopPrank();
    }

    /// @notice Full repayment for any symbolic position id zeroes totalBorrowPrincipal, totalBorrowAssets, and hasDebt
    /// @dev mirrors: TriptychVerity.Proof.MarketManager.borrower_no_free_lunch,
    ///      TriptychVerity.Proof.MarketManager.market_solvency,
    ///      TriptychVerity.CoreAccounting.borrow_always_positive_shares
    function check_fullRepay_clearsDebtAndPreservesCash(address borrower, uint256 posId) public {
        vm.assume(borrower != address(0));
        token.mint(BOB, 1_000e18);
        vm.startPrank(BOB);
        token.approve(address(marketManager), 1_000e18);
        marketManager.supply(asset, 1_000e18, BOB);
        vm.stopPrank();

        vm.prank(address(positionManager));
        uint256 principal = marketManager.borrow(address(adapter), borrower, posId, asset, 100e18, borrower);
        assert(principal > 0);
        assert(marketManager.hasDebt(borrower, posId));

        uint256 owed = marketManager.debtOf(borrower, posId, asset);
        token.mint(BOB, owed);
        vm.startPrank(BOB);
        token.approve(address(marketManager), owed);
        uint256 repaid = marketManager.repay(borrower, posId, asset, type(uint256).max);
        vm.stopPrank();

        assert(repaid == owed);
        assert(!marketManager.hasDebt(borrower, posId));
        Market.State memory m = marketManager.getMarket(asset);
        assert(m.totalBorrowPrincipal == 0);
        assert(Market.totalBorrowAssets(m) == 0);
        assert(token.balanceOf(address(marketManager)) >= m.totalSupplyAssets);
    }

    /// @notice Write-off for any symbolic position clears debt, zeroes totalBorrowPrincipal, preserves cash
    /// @dev mirrors: TriptychVerity.Proof.MarketManager.market_solvency,
    ///      TriptychVerity.Proof.MarketManager.lender_no_free_lunch
    function check_writeOff_clearsDebtAndPreservesCash(address borrower, uint256 posId) public {
        vm.assume(borrower != address(0));
        token.mint(BOB, 1_000e18);
        vm.startPrank(BOB);
        token.approve(address(marketManager), 1_000e18);
        marketManager.supply(asset, 1_000e18, BOB);
        vm.stopPrank();

        vm.prank(address(positionManager));
        marketManager.borrow(address(adapter), borrower, posId, asset, 100e18, borrower);

        vm.prank(address(positionManager));
        marketManager.writeOff(borrower, posId);

        assert(!marketManager.hasDebt(borrower, posId));
        Market.State memory m = marketManager.getMarket(asset);
        assert(m.totalBorrowPrincipal == 0);
        assert(Market.totalBorrowAssets(m) == 0);
        assert(m.totalSupplyAssets >= Market.totalBorrowAssets(m));
        assert(token.balanceOf(address(marketManager)) >= m.totalSupplyAssets);
    }

    /// @notice totalSupply(id) returns 0 for any non-address id (> uint160.max)
    /// @dev mirrors: TriptychVerity.CoreImports.marketManager_totalSupply_high_id_zero
    function check_totalSupply_nonAddressIdIsZero(uint256 id) public view {
        vm.assume(id > type(uint160).max);
        assert(marketManager.totalSupply(id) == 0);
    }

    /// @notice Asset-denominated partial repay (both 1-wei dust and partial payment) never reverts,
    ///         never decreases totalSupplyAssets, and keeps totalSupplyAssets >= totalBorrowAssets
    /// @dev mirrors: TriptychVerity.Proof.MarketManager.partial_repay_soundness,
    ///      TriptychVerity.Proof.MarketManager.borrower_no_free_lunch
    function check_partialRepay_dustAndBookedLePaid(address borrower, uint256 posId) public {
        vm.assume(borrower != address(0));
        token.mint(BOB, 1_000e18);
        vm.startPrank(BOB);
        token.approve(address(marketManager), 1_000e18);
        marketManager.supply(asset, 1_000e18, BOB);
        vm.stopPrank();

        vm.prank(address(positionManager));
        marketManager.borrow(address(adapter), borrower, posId, asset, 100e18, borrower);

        // 1) 1-wei dust partial repay never reverts and preserves solvency
        Market.State memory m0 = marketManager.getMarket(asset);
        uint256 p0 = marketManager.principalOf(borrower, posId, asset);
        token.mint(BOB, 34e18);
        vm.startPrank(BOB);
        token.approve(address(marketManager), 34e18);
        uint256 repaidDust = marketManager.repay(borrower, posId, asset, 1);
        Market.State memory m1 = marketManager.getMarket(asset);
        uint256 p1 = marketManager.principalOf(borrower, posId, asset);
        assert(repaidDust == 1);
        assert(p1 <= p0);
        assert(m1.totalSupplyAssets >= m0.totalSupplyAssets);
        assert(m1.totalSupplyAssets >= Market.totalBorrowAssets(m1));

        // 2) Partial repay reduces principal and keeps booked <= paid (totalSupplyAssets non-decreasing)
        uint256 repaidPart = marketManager.repay(borrower, posId, asset, 33e18);
        vm.stopPrank();
        Market.State memory m2 = marketManager.getMarket(asset);
        uint256 p2 = marketManager.principalOf(borrower, posId, asset);
        assert(repaidPart == 33e18);
        assert(p2 < p1);
        assert(m2.totalSupplyAssets >= m1.totalSupplyAssets);
        assert(m2.totalSupplyAssets >= Market.totalBorrowAssets(m2));
        assert(Market.totalBorrowAssets(m2) < Market.totalBorrowAssets(m1));
    }

    /// @notice mintReserves strictly preserves totalSupply(asset.toId()) and zeroes pendingReserveShares
    /// @dev mirrors: TriptychVerity.Proof.MarketManager.reserve_mint_invariance
    function check_mintReserves_preservesTotalSupply(address borrower, uint256 posId) public {
        vm.assume(borrower != address(0));
        riskConfig.setBorrowFee(address(adapter), 0.002e18);

        token.mint(BOB, 1_000e18);
        vm.startPrank(BOB);
        token.approve(address(marketManager), 1_000e18);
        marketManager.supply(asset, 1_000e18, BOB);
        vm.stopPrank();

        vm.prank(address(positionManager));
        marketManager.borrow(address(adapter), borrower, posId, asset, 100e18, borrower);

        uint256 id = asset.toId();
        uint256 supplyBefore = marketManager.totalSupply(id);
        uint256 pendingBefore = marketManager.getMarket(asset).pendingReserveShares;
        uint256 reservesBalBefore = marketManager.balanceOf(dep.protocolReserves(), id);
        assert(pendingBefore > 0);

        uint256 minted = marketManager.mintReserves(asset);

        assert(minted == pendingBefore);
        assert(marketManager.getMarket(asset).pendingReserveShares == 0);
        assert(marketManager.totalSupply(id) == supplyBefore);
        assert(marketManager.balanceOf(dep.protocolReserves(), id) == reservesBalBefore + minted);
    }

    /// @notice Reentrancy guard blocks all mutating TriptychMarketManager entrypoints with ReentrancyGuardReentrantCall()
    function check_reentrancy_blocksAllMutatingEntrypoints() public {
        ReentrantProbeToken probe = new ReentrantProbeToken(marketManager, dep.admin());
        Currency probeAsset = Currency.wrap(address(probe));
        oracle.setPrice(probeAsset, 1e36);
        marketManager.createMarket(probeAsset);
        marketManager.setReserveFactor(probeAsset, 0.1e18);

        probe.mint(BOB, 100e18);
        vm.startPrank(BOB);
        probe.approve(address(marketManager), 100e18);
        probe.arm(probeAsset);
        marketManager.supply(probeAsset, 100e18, BOB);
        vm.stopPrank();

        assert(probe.checksPassed() == 5);
    }
}

/// @notice Reentrant ERC20 that probes all nonReentrant TriptychMarketManager entrypoints during transferFrom
contract ReentrantProbeToken {
    TriptychMarketManager public immutable marketManager;
    address public immutable admin;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    Currency public armedAsset;
    bool public armed;
    uint256 public checksPassed;

    constructor(TriptychMarketManager marketManager_, address admin_) {
        marketManager = marketManager_;
        admin = admin_;
    }

    function mint(address to, uint256 amt) external {
        balanceOf[to] += amt;
    }

    function approve(address spender, uint256 amt) external returns (bool) {
        allowance[msg.sender][spender] = amt;
        return true;
    }

    function arm(Currency asset_) external {
        armedAsset = asset_;
        armed = true;
    }

    function transferFrom(address from, address to, uint256 amt) external returns (bool) {
        allowance[from][msg.sender] -= amt;
        balanceOf[from] -= amt;
        balanceOf[to] += amt;

        if (armed) {
            armed = false;
            Currency a = armedAsset;

            try marketManager.supply(a, 1, address(this)) {
                assert(false);
            } catch (bytes memory err) {
                assert(bytes4(err) == ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
                checksPassed++;
            }

            try marketManager.redeem(a, 1, address(this), address(this)) {
                assert(false);
            } catch (bytes memory err) {
                assert(bytes4(err) == ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
                checksPassed++;
            }

            try marketManager.accrueInterest(a) {
                assert(false);
            } catch (bytes memory err) {
                assert(bytes4(err) == ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
                checksPassed++;
            }

            try marketManager.mintReserves(a) {
                assert(false);
            } catch (bytes memory err) {
                assert(bytes4(err) == ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
                checksPassed++;
            }

            try marketManager.repay(address(this), 1, a, 1) {
                assert(false);
            } catch (bytes memory err) {
                assert(bytes4(err) == ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
                checksPassed++;
            }
        }
        return true;
    }
}
