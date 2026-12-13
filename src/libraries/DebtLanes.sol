// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {ITriptychMarketManager} from "../interfaces/ITriptychMarketManager.sol";
import {DebtLane} from "../types/DebtLane.sol";

/**
 *  @title  DebtLanes
 *  @notice A position's debts: at most two, in any two markets, as two lanes (`DebtLane`) in one slot: lane 0 in the
 *          low 128 bits, lane 1 in the high. Used lanes are always the first ones.
 */
library DebtLanes {
    /// @dev A lane is `principal << 8 | marketIndex`: 119 bits of principal and 8 of index fill `LANE_MASK`'s 127
    uint256 internal constant MAX_PRINCIPAL = 1 << 119;

    uint256 private constant LANE_MASK = (1 << 127) - 1;

    function hasDebt(uint256 word) internal pure returns (bool) {
        return word != 0;
    }

    /// @notice Unpacks both lanes onto the stack with no memory allocation
    function parse(uint256 word) internal pure returns (DebtLane l0, DebtLane l1) {
        l0 = DebtLane.wrap(word & LANE_MASK);
        l1 = DebtLane.wrap((word >> 128) & LANE_MASK);
    }

    function principalOf(uint256 word, uint8 idx) internal pure returns (uint256) {
        (DebtLane l0, DebtLane l1) = parse(word);
        // An empty lane already has zero principal, including when idx is zero.
        if (l0.marketIndex() == idx) return l0.principal();
        return l1.marketIndex() == idx ? l1.principal() : 0;
    }

    /// @notice Adds `amount` of principal to market `idx`'s lane, or takes the free lane if the position owes one market
    function add(uint256 word, uint8 idx, uint256 amount) internal pure returns (uint256) {
        if (amount == 0) return word;
        (DebtLane l0, DebtLane l1) = parse(word);
        if (l0.isEmpty() || l0.marketIndex() == idx) return _setLane0(word, lane(idx, l0.principal() + amount));
        if (l1.isEmpty() || l1.marketIndex() == idx) return _setLane1(word, lane(idx, l1.principal() + amount));
        revert ITriptychMarketManager.TooManyDebts();
    }

    /// @notice Takes `amount` of principal off market `idx`'s lane; an emptied lane 0 is filled by lane 1
    function sub(uint256 word, uint8 idx, uint256 amount) internal pure returns (uint256) {
        (DebtLane l0, DebtLane l1) = parse(word);
        if (l0.isEmpty()) revert ITriptychMarketManager.NoDebt();
        if (l0.marketIndex() == idx) {
            uint256 left0 = l0.principal() - amount;
            return left0 == 0 ? word >> 128 : _setLane0(word, lane(idx, left0));
        }
        if (l1.isEmpty() || l1.marketIndex() != idx) revert ITriptychMarketManager.NoDebt();
        uint256 left1 = l1.principal() - amount;
        return left1 == 0 ? word & LANE_MASK : _setLane1(word, lane(idx, left1));
    }

    function lane(uint8 idx, uint256 amount) internal pure returns (DebtLane) {
        if (amount >= MAX_PRINCIPAL) revert ITriptychMarketManager.DebtTooLarge();
        return DebtLane.wrap((amount << 8) | idx);
    }

    function _setLane0(uint256 word, DebtLane l) private pure returns (uint256) {
        return (word & ~LANE_MASK) | DebtLane.unwrap(l);
    }

    function _setLane1(uint256 word, DebtLane l) private pure returns (uint256) {
        return (word & LANE_MASK) | (DebtLane.unwrap(l) << 128);
    }
}
