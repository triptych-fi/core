// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {ITriptychFactory} from "../../src/interfaces/ITriptychFactory.sol";

/// @dev A set and the one adapter a test gives it
struct Set {
    bytes32 name;
    address marketManager;
    address positionManager;
    address adapter;
}

/// @dev An isolated set with `adapter`, which was deployed with `factory.positionManagerAddress(name)`. Two calls as the
///      factory's admin: under a prank, use `vm.startPrank`
function deploySet(ITriptychFactory factory, bytes32 name, address adapter) returns (Set memory set) {
    ITriptychFactory.Deployment memory d = factory.deploy(name, true);
    factory.addAdapter(name, adapter);
    set = Set({name: name, marketManager: d.marketManager, positionManager: d.positionManager, adapter: adapter});
}
