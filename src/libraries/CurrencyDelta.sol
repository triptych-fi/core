// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Currency} from "../types/Currency.sol";
import {TransientSlot} from "../types/TransientSlot.sol";

/**
 *  @title  CurrencyDelta
 *  @author Triptych
 *  @notice What the caller of `TriptychPositionManager.unlock()` owes in each asset, in transient storage: a liquidation's
 *          repayment and fee, until `settle` pays them. Negative is owed, as in Uniswap v4. Each asset's delta is
 *          at DELTAS + asset (one slot an asset, no hashing, like Ekubo's debts)
 */
library CurrencyDelta {
    TransientSlot internal constant DELTAS = TransientSlot.wrap(keccak256("triptych.positionManager.currencyDelta"));

    function _slot(Currency asset) private pure returns (TransientSlot) {
        return DELTAS.offset(asset.toId());
    }

    /// @notice The unlock's delta in `asset`: below zero while a liquidation's repayment is unpaid
    function getDelta(Currency asset) internal view returns (int256) {
        // forge-lint: disable-next-line(unsafe-typecast) the slot holds an int256, stored by `applyDelta`
        return int256(_slot(asset).load());
    }

    /// @notice Adds `delta` to the unlock's delta in `asset`
    function applyDelta(Currency asset, int256 delta) internal returns (int256 previous, int256 next) {
        TransientSlot slot = _slot(asset);
        // forge-lint: disable-next-line(unsafe-typecast) the slot holds an int256
        previous = int256(slot.load());
        next = previous + delta;
        // forge-lint: disable-next-line(unsafe-typecast) read back as an int256
        slot.store(uint256(next));
    }
}
