// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {ITriptychMarketManager} from "../../src/interfaces/ITriptychMarketManager.sol";
import {DebtLanes} from "../../src/libraries/DebtLanes.sol";
import {DebtLane} from "../../src/types/DebtLane.sol";
import {Test} from "forge-std/Test.sol";

/// @notice Exhaustive Halmos symbolic proofs for DebtLanes bit-packing on real EVM bytecode
contract DebtLanesSymbolicTest is Test {
    function _isValidWord(uint256 word) internal pure returns (bool) {
        // High guard bits 127 and 255 must be 0
        if ((word >> 127) & 1 != 0) return false;
        if ((word >> 255) != 0) return false;
        (DebtLane l0, DebtLane l1) = DebtLanes.parse(word);
        if (l0.isEmpty()) return l1.isEmpty();
        if (l0.principal() == 0) return false;
        if (!l1.isEmpty()) {
            if (l1.principal() == 0) return false;
            if (l0.marketIndex() == l1.marketIndex()) return false;
        }
        return true;
    }

    function _callAdd(uint256 word, uint8 idx, uint256 amount) external pure returns (uint256) {
        return DebtLanes.add(word, idx, amount);
    }

    function _callSub(uint256 word, uint8 idx, uint256 amount) external pure returns (uint256) {
        return DebtLanes.sub(word, idx, amount);
    }

    /// @notice Adding principal (including 0) preserves validity, updates target lane exactly, and never mutates any other market
    /// @dev mirrors: TriptychVerity.CoreAccounting.addDebtWord_zero_amount_noop,
    ///      TriptychVerity.CoreAccounting.addDebtWord_preserves_valid
    function check_add_preservesValidityAndOtherMarkets(uint256 word, uint8 idx, uint8 otherIdx, uint256 amount)
        public
        view
    {
        vm.assume(_isValidWord(word));
        vm.assume(amount < DebtLanes.MAX_PRINCIPAL);
        vm.assume(otherIdx != idx);

        uint256 beforeIdx = DebtLanes.principalOf(word, idx);
        uint256 beforeOther = DebtLanes.principalOf(word, otherIdx);

        try this._callAdd(word, idx, amount) returns (uint256 next) {
            assert(_isValidWord(next));
            assert(DebtLanes.principalOf(next, idx) == beforeIdx + amount);
            assert(DebtLanes.principalOf(next, otherIdx) == beforeOther);
            assert(DebtLanes.hasDebt(next) == (amount > 0 || DebtLanes.hasDebt(word)));
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            assert(
                sel == ITriptychMarketManager.TooManyDebts.selector
                    || sel == ITriptychMarketManager.DebtTooLarge.selector
            );
        }
    }

    /// @notice Subtracting principal preserves validity, compacts lane 1 -> lane 0 when lane 0 empties, never touches others
    function check_sub_preservesValidityAndCompacts(uint256 word, uint8 idx, uint8 otherIdx, uint256 amount)
        public
        view
    {
        vm.assume(_isValidWord(word));
        vm.assume(otherIdx != idx);

        uint256 beforeIdx = DebtLanes.principalOf(word, idx);
        uint256 beforeOther = DebtLanes.principalOf(word, otherIdx);

        if (beforeIdx == 0) {
            try this._callSub(word, idx, amount) returns (uint256) {
                assert(false); // must revert NoDebt
            } catch (bytes memory err) {
                assert(bytes4(err) == ITriptychMarketManager.NoDebt.selector);
            }
            return;
        }

        vm.assume(amount <= beforeIdx);
        uint256 next = DebtLanes.sub(word, idx, amount);
        assert(_isValidWord(next));
        assert(DebtLanes.principalOf(next, idx) == beforeIdx - amount);
        assert(DebtLanes.principalOf(next, otherIdx) == beforeOther);
        if (beforeIdx == amount && beforeOther > 0) {
            // Remaining market must now sit in lane 0 with lane 1 empty
            (DebtLane l0, DebtLane l1) = DebtLanes.parse(next);
            assert(!l0.isEmpty() && l1.isEmpty());
            assert(l0.marketIndex() == otherIdx && l0.principal() == beforeOther);
        }
    }

    /// @notice Add then sub of the same positive amount leaves exact principal for both markets
    function check_addSub_roundTrip(uint256 word, uint8 idx, uint8 otherIdx, uint256 amount) public view {
        vm.assume(_isValidWord(word));
        vm.assume(amount > 0 && amount < DebtLanes.MAX_PRINCIPAL);
        vm.assume(otherIdx != idx);

        uint256 beforeIdx = DebtLanes.principalOf(word, idx);
        uint256 beforeOther = DebtLanes.principalOf(word, otherIdx);

        try this._callAdd(word, idx, amount) returns (uint256 mid) {
            uint256 after_ = DebtLanes.sub(mid, idx, amount);
            assert(_isValidWord(after_));
            assert(DebtLanes.principalOf(after_, idx) == beforeIdx);
            assert(DebtLanes.principalOf(after_, otherIdx) == beforeOther);
            assert(DebtLanes.hasDebt(after_) == DebtLanes.hasDebt(word));
        } catch {}
    }

    /// @notice A third distinct market ALWAYS reverts TooManyDebts
    /// @dev mirrors: TriptychVerity.CoreAccounting.third_market_always_reverts
    function check_thirdMarket_alwaysReverts(uint8 idx0, uint8 idx1, uint8 idx2, uint64 s0, uint64 s1, uint64 s2)
        public
        view
    {
        vm.assume(idx0 != idx1 && idx0 != idx2 && idx1 != idx2);
        vm.assume(s0 > 0 && s1 > 0 && s2 > 0);
        uint256 word = DebtLanes.add(DebtLanes.add(0, idx0, s0), idx1, s1);
        try this._callAdd(word, idx2, s2) returns (uint256) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychMarketManager.TooManyDebts.selector);
        }
    }

    /// @notice Principal >= 2^119 ALWAYS reverts DebtTooLarge
    function check_principalPast119Bits_alwaysReverts(uint8 idx, uint256 amount) public view {
        vm.assume(amount >= DebtLanes.MAX_PRINCIPAL);
        try this._callAdd(0, idx, amount) returns (uint256) {
            assert(false);
        } catch (bytes memory err) {
            assert(bytes4(err) == ITriptychMarketManager.DebtTooLarge.selector);
        }
    }
}
