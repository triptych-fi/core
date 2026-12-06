// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

/// @notice An ERC-20 token the protocol lends, borrows or values as collateral. Named as Uniswap v4's, and a type
///         of its own so a token can't be passed where an account goes. Never native ETH: adapters report WETH
type Currency is address;

using {equals as ==, notEquals as !=} for Currency global;
using CurrencyLibrary for Currency global;

function equals(Currency currency, Currency other) pure returns (bool) {
    return Currency.unwrap(currency) == Currency.unwrap(other);
}

function notEquals(Currency currency, Currency other) pure returns (bool) {
    return Currency.unwrap(currency) != Currency.unwrap(other);
}

library CurrencyLibrary {
    Currency internal constant ADDRESS_ZERO = Currency.wrap(address(0));

    /// @notice The ERC-6909 id of a lender's shares of `currency` in a market manager
    function toId(Currency currency) internal pure returns (uint256) {
        return uint160(Currency.unwrap(currency));
    }

    /// @notice The currency whose lender shares have `id`: reverts for an id no address has
    function fromId(uint256 id) internal pure returns (Currency) {
        return Currency.wrap(address(SafeCastLib.toUint160(id)));
    }

    function isAddressZero(Currency currency) internal pure returns (bool) {
        return Currency.unwrap(currency) == address(0);
    }

    function balanceOfSelf(Currency currency) internal view returns (uint256) {
        return SafeTransferLib.balanceOf(Currency.unwrap(currency), address(this));
    }

    function transfer(Currency currency, address to, uint256 amount) internal {
        SafeTransferLib.safeTransfer(Currency.unwrap(currency), to, amount);
    }

    /// @dev `from` is always who pays the caller: its `msg.sender`, or the locker settling its own liquidation
    function transferFrom(Currency currency, address from, address to, uint256 amount) internal {
        // slither-disable-next-line arbitrary-send-erc20
        SafeTransferLib.safeTransferFrom(Currency.unwrap(currency), from, to, amount);
    }
}
