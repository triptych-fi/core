// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

interface IPositionAccounts {
    function acceptsERC721(address token, address from) external view returns (bool);
}

/**
 *  @title  PositionAccount
 *  @author Triptych
 *  @notice One position's own account, cloned (EIP-1167) by an adapter whose DEX books balances, IOUs or rewards per
 *          address instead of per position. Calls only what the adapter tells it to, and accepts ERC-721 transfers
 *          only from the position managers and gauges the adapter names.
 */
contract PositionAccount {
    error NotAdapter();
    error NotAllowed();

    address private immutable _adapter;

    constructor() {
        _adapter = msg.sender;
    }

    /// @notice Calls `target` with `value` and `data`, bubbling a revert. Only the adapter
    function execute(address target, uint256 value, bytes calldata data)
        external
        payable
        returns (bytes memory result)
    {
        if (msg.sender != _adapter) revert NotAdapter();
        bool success;
        (success, result) = target.call{value: value}(data);
        if (!success) {
            assembly ("memory-safe") {
                revert(add(result, 0x20), mload(result))
            }
        }
    }

    /// @notice Accepts ERC-721 transfers only from the position managers and gauges the adapter names
    function onERC721Received(address, address from, uint256, bytes calldata) external view returns (bytes4) {
        if (!IPositionAccounts(_adapter).acceptsERC721(msg.sender, from)) revert NotAllowed();
        return this.onERC721Received.selector;
    }

    /// @notice Native ETH refunded or paid to the account
    receive() external payable {}
}
