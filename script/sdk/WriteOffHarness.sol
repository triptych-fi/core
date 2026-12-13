// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {BorrowLogic} from "../../src/libraries/BorrowLogic.sol";
import {DebtLanes} from "../../src/libraries/DebtLanes.sol";
import {Market, Rounding} from "../../src/libraries/Market.sol";
import {Currency} from "../../src/types/Currency.sol";
import {DebtLane} from "../../src/types/DebtLane.sol";

/**
 *  @title  WriteOffHarness
 *  @notice TriptychMarketManager unchanged, plus entry points that set a market and a position and run the real
 *          `_writeOff` or `_bookRepay` on them, for the vectors. Its wiring is all zero: at zero elapsed time neither
 *          calls another contract. Never deployed; only run by `script/SdkVectors.s.sol`.
 */
contract WriteOffHarness is TriptychMarketManager {
    address internal constant ASSET = address(0x12);
    uint256 internal constant POSITION = 1;

    /// @return next The market after the write-off
    /// @return left The position's principal after it
    function runWriteOff(Market.State memory market, uint256 principal)
        external
        returns (Market.State memory next, uint256 left)
    {
        _setPosition(market, principal);
        _writeOff(Currency.wrap(ASSET), address(this), POSITION);

        return (
            $.markets[Currency.wrap(ASSET)],
            BorrowLogic.principalOf($, $.markets[Currency.wrap(ASSET)], address(this), POSITION)
        );
    }

    /// @return repaid What the repayment takes from the payer
    /// @return next The market after it
    /// @return left The position's principal after it
    function runRepay(Market.State memory market, uint256 principal, uint256 assets)
        external
        returns (uint256 repaid, Market.State memory next, uint256 left)
    {
        _setPosition(market, principal);
        (, repaid) = _bookRepay(address(this), POSITION, Currency.wrap(ASSET), assets, Rounding.Down);
        return (
            repaid,
            $.markets[Currency.wrap(ASSET)],
            BorrowLogic.principalOf($, $.markets[Currency.wrap(ASSET)], address(this), POSITION)
        );
    }

    function _setPosition(Market.State memory market, uint256 principal) internal {
        market.exists = true;
        market.lastAccrual = uint64(block.timestamp);
        $.markets[Currency.wrap(ASSET)] = market;
        $.debts[address(this)][POSITION] = DebtLane.unwrap(DebtLanes.lane(market.index, principal));
    }
}

/// @notice Deploys the harness, answering its constructor's `parameters()` with zero wiring
contract WriteOffHarnessDeployer {
    function parameters() external pure returns (address, address, address, address) {}

    function deploy() external returns (WriteOffHarness) {
        return new WriteOffHarness();
    }
}
