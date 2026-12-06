// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice A position id is `adapterIndex << 248 | number`: which of its set's adapters opened it, and its count
///         there, from 1. The first adapter's index is 0, so its ids are 1, 2, 3, …
library PositionId {
    uint256 internal constant ADAPTER_SHIFT = 248;

    /// @notice The most adapters a set can hold: an index fills the id's top byte
    uint256 internal constant MAX_ADAPTERS = 1 << 8;

    function toId(uint256 index, uint256 count) internal pure returns (uint256) {
        return (index << ADAPTER_SHIFT) | count;
    }

    function adapterIndex(uint256 id) internal pure returns (uint256) {
        return id >> ADAPTER_SHIFT;
    }

    /// @notice The id's count under its adapter: 0 is no position
    function number(uint256 id) internal pure returns (uint256) {
        return id & ((1 << ADAPTER_SHIFT) - 1);
    }
}
