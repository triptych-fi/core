// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {ITriptychPositionManager} from "../../src/interfaces/ITriptychPositionManager.sol";
import {CurrencyDelta} from "../../src/libraries/CurrencyDelta.sol";
import {LockLogic} from "../../src/libraries/LockLogic.sol";
import {NonzeroDeltaCount} from "../../src/libraries/NonzeroDeltaCount.sol";
import {Currency} from "../../src/types/Currency.sol";
import {Test} from "forge-std/Test.sol";

/// @notice Exhaustive Halmos symbolic proofs on real transient storage libraries
///         (CurrencyDelta, NonzeroDeltaCount, LockLogic) compiled to Cancun TLOAD/TSTORE bytecode
contract TransientLockSymbolicTest is Test {
    function _accountDelta(Currency asset, int256 delta) internal {
        if (delta == 0) return;
        (int256 previous, int256 next) = CurrencyDelta.applyDelta(asset, delta);
        if (next > 0) revert ITriptychPositionManager.MoreThanUnsettled();
        if (next == 0) NonzeroDeltaCount.decrement();
        else if (previous == 0) NonzeroDeltaCount.increment();
    }

    function _callAccountDelta(Currency asset, int256 delta) external {
        _accountDelta(asset, delta);
    }

    /// @notice Two distinct currencies never collide in CurrencyDelta transient slots, and NonzeroDeltaCount
    ///         always equals the exact number of currencies with nonzero delta
    /// @dev mirrors: TriptychVerity.Proof.PositionManager.unlock_delta_soundness,
    ///      TriptychVerity.CoreAccounting.accountDelta_preserves_inv,
    ///      TriptychVerity.CoreAccounting.unlock_clean_exit_iff_all_settled
    function check_currencyDelta_exactCountAndIsolation(
        address a0,
        address a1,
        uint128 owe0,
        uint128 owe1,
        uint128 pay0,
        uint128 pay1
    ) public {
        vm.assume(a0 != a1);
        vm.assume(owe0 > 0 && owe1 > 0);
        vm.assume(pay0 <= owe0 && pay1 <= owe1);

        Currency c0 = Currency.wrap(a0);
        Currency c1 = Currency.wrap(a1);

        assert(NonzeroDeltaCount.read() == 0);

        _accountDelta(c0, -int256(uint256(owe0)));
        assert(CurrencyDelta.getDelta(c0) == -int256(uint256(owe0)));
        assert(CurrencyDelta.getDelta(c1) == 0);
        assert(NonzeroDeltaCount.read() == 1);

        _accountDelta(c1, -int256(uint256(owe1)));
        assert(CurrencyDelta.getDelta(c0) == -int256(uint256(owe0)));
        assert(CurrencyDelta.getDelta(c1) == -int256(uint256(owe1)));
        assert(NonzeroDeltaCount.read() == 2);

        _accountDelta(c0, int256(uint256(pay0)));
        _accountDelta(c1, int256(uint256(pay1)));

        uint256 expectedNonzero = (pay0 < owe0 ? 1 : 0) + (pay1 < owe1 ? 1 : 0);
        assert(NonzeroDeltaCount.read() == expectedNonzero);
        assert(CurrencyDelta.getDelta(c0) == int256(uint256(pay0)) - int256(uint256(owe0)));
        assert(CurrencyDelta.getDelta(c1) == int256(uint256(pay1)) - int256(uint256(owe1)));
    }

    /// @notice Settling past 0 ALWAYS reverts MoreThanUnsettled (both from zero and from negative delta)
    /// @dev mirrors: TriptychVerity.Proof.PositionManager.unlock_delta_soundness,
    ///      TriptychVerity.CoreAccounting.accountDelta_preserves_inv
    function check_currencyDelta_overSettleAlwaysReverts(address a, uint128 owe, uint128 pay) public {
        vm.assume(pay > owe);
        Currency c = Currency.wrap(a);
        if (owe > 0) _accountDelta(c, -int256(uint256(owe)));

        try this._callAccountDelta(c, int256(uint256(pay))) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychPositionManager.MoreThanUnsettled.selector);
        }
    }

    /// @notice LockLogic.defer deduplicates repeated (account, id) and stores distinct entries accurately; after
    ///         clearDeferred the count is zero, and the next lock sees no flag of this one
    function check_lockLogic_dedupAndCleanClear(address acc0, uint256 id0, address acc1, uint256 id1) public {
        vm.assume(acc0 != acc1 || id0 != id1);

        LockLogic.start();
        assert(LockLogic.deferredCount() == 0);
        assert(!LockLogic.isDeferred(acc0, id0));
        assert(!LockLogic.isDeferred(acc1, id1));

        // Defer (acc0, id0) twice -> queued only once
        LockLogic.defer(acc0, id0);
        LockLogic.defer(acc0, id0);
        assert(LockLogic.deferredCount() == 1);
        assert(LockLogic.isDeferred(acc0, id0));
        assert(!LockLogic.isDeferred(acc1, id1));

        // Defer distinct (acc1, id1) -> queued second
        LockLogic.defer(acc1, id1);
        LockLogic.defer(acc1, id1);
        assert(LockLogic.deferredCount() == 2);
        assert(LockLogic.isDeferred(acc1, id1));

        // Drain queue as _runDeferredChecks() does
        (address outAcc0, uint256 outId0) = LockLogic.deferredAt(0);
        (address outAcc1, uint256 outId1) = LockLogic.deferredAt(1);
        LockLogic.clearDeferred();

        assert(outAcc0 == acc0 && outId0 == id0);
        assert(outAcc1 == acc1 && outId1 == id1);
        assert(LockLogic.deferredCount() == 0);

        // The transaction's next lock: both can be queued again
        LockLogic.start();
        assert(!LockLogic.isDeferred(acc0, id0));
        assert(!LockLogic.isDeferred(acc1, id1));
        LockLogic.defer(acc0, id0);
        assert(LockLogic.deferredCount() == 1);
        assert(LockLogic.isDeferred(acc0, id0));
        assert(!LockLogic.isDeferred(acc1, id1));
    }
}
