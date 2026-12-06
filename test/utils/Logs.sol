// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {ITriptychMarketManager} from "../../src/interfaces/ITriptychMarketManager.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice Bad debt `marketManager` wrote off in `asset` in recorded logs (vm.recordLogs): the core keeps no running
///         total, an indexer sums the BadDebt events
function badDebtIn(Vm.Log[] memory logs, address marketManager, address asset) pure returns (uint256 total) {
    for (uint256 i; i < logs.length; ++i) {
        Vm.Log memory l = logs[i];
        if (l.emitter != marketManager || l.topics[0] != ITriptychMarketManager.BadDebt.selector) continue;
        if (address(uint160(uint256(l.topics[3]))) != asset) continue;
        total += abi.decode(l.data, (uint256));
    }
}
