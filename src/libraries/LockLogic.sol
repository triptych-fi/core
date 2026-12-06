// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {TransientSlot} from "../types/TransientSlot.sol";

/**
 *  @title  LockLogic
 *  @author Triptych
 *  @notice The health checks `TriptychPositionManager.unlock()` defers to its end, in transient storage: a count, then one
 *          (account, id) entry per changed position, two slots each, and a flag per (account, id) so a position is
 *          queued once. What the caller owes meanwhile is CurrencyDelta's. It also numbers the transaction's locks:
 *          a queued position's flag and a liquidated position's mark hold their lock's number, so one from an
 *          earlier lock never counts and nothing is cleared
 */
library LockLogic {
    TransientSlot internal constant DEFERRED_COUNT =
        TransientSlot.wrap(keccak256("triptych.positionManager.deferredChecks.count"));
    TransientSlot internal constant DEFERRED_ENTRIES =
        TransientSlot.wrap(keccak256("triptych.positionManager.deferredChecks.entries"));
    bytes32 internal constant DEFERRED_FLAGS = keccak256("triptych.positionManager.deferredChecks.flags");
    TransientSlot internal constant LOCK_NUMBER = TransientSlot.wrap(keccak256("triptych.positionManager.lockNumber"));
    bytes32 internal constant LIQUIDATED_MARKS = keccak256("triptych.positionManager.liquidated.marks");

    function _entry(uint256 i) private pure returns (TransientSlot) {
        return DEFERRED_ENTRIES.offset(2 * i);
    }

    function _flag(address account, uint256 id) private pure returns (TransientSlot) {
        return TransientSlot.wrap(keccak256(abi.encode(DEFERRED_FLAGS, account, id)));
    }

    function _mark(address account, uint256 id) private pure returns (TransientSlot) {
        return TransientSlot.wrap(keccak256(abi.encode(LIQUIDATED_MARKS, account, id)));
    }

    /// @notice Starts a lock: the transaction's next lock number, 1 for its first
    function start() internal {
        LOCK_NUMBER.store(LOCK_NUMBER.load() + 1);
    }

    /// @notice Whether (account, id) was liquidated earlier in this lock
    function isLiquidated(address account, uint256 id) internal view returns (bool) {
        return _mark(account, id).load() == LOCK_NUMBER.load();
    }

    /// @notice Marks (account, id) as liquidated in this lock
    function markLiquidated(address account, uint256 id) internal {
        _mark(account, id).store(LOCK_NUMBER.load());
    }

    /// @notice Whether (account, id) is queued for a deferred check in this lock
    function isDeferred(address account, uint256 id) internal view returns (bool) {
        return _flag(account, id).load() == LOCK_NUMBER.load();
    }

    /// @notice Queues (account, id) for a health check when the lock ends, once
    function defer(address account, uint256 id) internal {
        TransientSlot flag = _flag(account, id);
        uint256 lockNumber = LOCK_NUMBER.load();
        if (flag.load() == lockNumber) return;
        flag.store(lockNumber);
        uint256 n = DEFERRED_COUNT.load();
        TransientSlot entry = _entry(n);
        entry.store(uint160(account));
        entry.offset(1).store(id);
        DEFERRED_COUNT.store(n + 1);
    }

    /// @notice How many checks are queued
    function deferredCount() internal view returns (uint256) {
        return DEFERRED_COUNT.load();
    }

    /// @notice Deferred check `i`
    function deferredAt(uint256 i) internal view returns (address account, uint256 id) {
        TransientSlot entry = _entry(i);
        // forge-lint: disable-next-line(unsafe-typecast)
        account = address(uint160(entry.load()));
        id = entry.offset(1).load();
    }

    /// @notice Empties the queue, after every check has run
    function clearDeferred() internal {
        DEFERRED_COUNT.store(0);
    }
}
