// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {TransientSlot} from "../types/TransientSlot.sol";

/// @notice How many assets have a nonzero CurrencyDelta: `TriptychPositionManager.unlock()` ends only at zero
library NonzeroDeltaCount {
    TransientSlot internal constant NONZERO_DELTA_COUNT =
        TransientSlot.wrap(keccak256("triptych.positionManager.nonzeroDeltaCount"));

    function read() internal view returns (uint256) {
        return NONZERO_DELTA_COUNT.load();
    }

    function increment() internal {
        NONZERO_DELTA_COUNT.store(NONZERO_DELTA_COUNT.load() + 1);
    }

    function decrement() internal {
        NONZERO_DELTA_COUNT.store(NONZERO_DELTA_COUNT.load() - 1);
    }
}
