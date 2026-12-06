// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {WriteOffHarness, WriteOffHarnessDeployer} from "../../script/sdk/WriteOffHarness.sol";
import {Market} from "../../src/libraries/Market.sol";
import {Test, Vm} from "forge-std/Test.sol";

/// @notice Audit M-03: a debt rounds up and can pass what the market is owed; a write-off takes from lenders only
///         what the market is owed less
contract WriteOffCapTest is Test {
    using Market for Market.State;

    function _market(uint256 principal) internal pure returns (Market.State memory m) {
        (m.totalSupplyAssets, m.totalBorrowPrincipal, m.borrowIndex) = (1000, uint128(principal), 1.5e27);
    }

    function test_writeOff_takesAtMostWhatTheMarketIsOwed() public {
        WriteOffHarness h = new WriteOffHarnessDeployer().deploy();
        // A principal of 3 at 1.5 owes 4.5: the debt reads 5, the market's books 4
        (Market.State memory next, uint256 left) = h.runWriteOff(_market(3), 3);
        assertEq(left, 0);
        assertEq(next.totalBorrowAssets(), 0);
        assertEq(next.totalSupplyAssets, 996, "lenders lose the 4 booked, not 5");
    }

    function test_writeOff_theLastPrincipalLeavesNoDebt() public {
        WriteOffHarness h = new WriteOffHarnessDeployer().deploy();
        vm.recordLogs();
        (Market.State memory next, uint256 left) = h.runWriteOff(_market(100), 100);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(abi.decode(logs[logs.length - 1].data, (uint256)), 150, "BadDebt reports what lenders lost");
        assertEq(left, 0);
        assertEq(next.totalBorrowPrincipal, 0);
        assertEq(next.totalBorrowAssets(), 0, "no debt left that no one owes");
        assertEq(next.totalSupplyAssets, 850, "lenders lose all that was owed");
    }

    function test_writeOff_principalLeftLosesOnlyItsDebt() public {
        WriteOffHarness h = new WriteOffHarnessDeployer().deploy();
        // 1 of 3 at 1.5: the market is owed 4 before and 3 after
        (Market.State memory next,) = h.runWriteOff(_market(3), 1);
        assertEq(next.totalBorrowPrincipal, 2);
        assertEq(next.totalBorrowAssets(), 3);
        assertEq(next.totalSupplyAssets, 999);
    }
}
