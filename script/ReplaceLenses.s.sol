// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {TriptychLens} from "../src/periphery/TriptychLens.sol";
import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";

/**
 *  @notice Replaces the lens of each set in `deployments/robinhood.json` with the source one. Nothing references a
 *          lens, so nothing else changes and no admin call is made. Writes `.deployments.<set>.lens`.
 *
 *          Dry run:  FOUNDRY_PROFILE=solc forge script script/ReplaceLenses.s.sol --rpc-url $ROBINHOOD_RPC_URL --account triptych-deployer
 *          Send:     the same with --broadcast --slow (never --verify: contracts stay unverified)
 */
contract ReplaceLenses is Script {
    string constant PATH = "deployments/robinhood.json";

    function run() external {
        string memory json = vm.readFile(PATH);
        vm.startBroadcast();
        _replace(json, "uniswap-v3");
        _replace(json, "uniswap-v4");
        _replace(json, "aero");
        vm.stopBroadcast();
    }

    function _replace(string memory json, string memory key) internal {
        string memory path = string.concat(".deployments.", key);
        address positionManager = vm.parseJsonAddress(json, string.concat(path, ".positionManager"));
        // The DEX's own adapter: a set can hold several (Uniswap v3 and v4 share the Core set's position manager)
        TriptychLens lens = new TriptychLens(vm.parseJsonAddress(json, string.concat(path, ".adapter")));

        require(lens.positionManager() == positionManager, "lens not wired");
        lens.getMarkets(); // reads on a closed market too
        console2.log(key);
        console2.log("  lens", address(lens));
        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) {
            vm.writeJson(vm.toString(address(lens)), PATH, string.concat(path, ".lens"));
        }
    }
}
