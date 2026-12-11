// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 *  @title  PoolRegistry
 *  @author Triptych
 *  @notice Assigns a compact 4-byte `uint32` index (starting at 1) to each pool the first time a position opens in it.
 *          - Purpose: Lets adapters whose pool keys don't fit in a single position storage slot (e.g., Uniswap v4,
 *            Ekubo, Aero, Fables) store a `uint32 poolIndex` per position and keep full pool metadata in `_pools[index]`.
 */
abstract contract PoolRegistry {
    uint32 private _poolCount;

    mapping(bytes32 poolId => uint32) private _poolIndexOf;

    /// @return index From 1
    /// @return isNew When this call numbered the pool: the adapter stores its details then
    function _registerPool(bytes32 poolId) internal returns (uint32 index, bool isNew) {
        index = _poolIndexOf[poolId];
        if (index != 0) return (index, false);
        index = ++_poolCount;
        _poolIndexOf[poolId] = index;
        return (index, true);
    }
}
