// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ITriptychAdapter} from "../src/interfaces/ITriptychAdapter.sol";
import {TriptychAutomator} from "../src/periphery/TriptychAutomator.sol";
import {TriptychBaseRouter} from "../src/periphery/TriptychBaseRouter.sol";
import {TriptychUniswapV3Router} from "../src/periphery/routers/TriptychUniswapV3Router.sol";
import {DeployTriptych} from "./DeployTriptych.s.sol";
import {Script, console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";

interface IHasFactory {
    function factory() external view returns (address);
}

interface IHasPoolManager {
    function poolManager() external view returns (address);
}

/**
 *  @notice Replaces the router and the automator (which fixes its router) of each set in `deployments/robinhood.json`
 *          with the source ones, the same DEX addresses and keeper fee cap as before; nothing else changes and no
 *          admin call is made. Users approve the new router and make it their operator again; open automator orders
 *          stay in the old automator. Writes `.deployments.<set>.router` and `.automator`.
 *
 *          Dry run:  FOUNDRY_PROFILE=solc forge script script/ReplaceRouters.s.sol --rpc-url $ROBINHOOD_RPC_URL --account triptych-deployer
 *          Send:     the same with --broadcast --slow (never --verify: contracts stay unverified)
 */
contract ReplaceRouters is Script {
    string constant PATH = "deployments/robinhood.json";

    function run() external {
        string memory json = vm.readFile(PATH);
        DeployTriptych.ChainConfig memory c = new DeployTriptych().chainConfig(block.chainid);
        address v3Factory = IHasFactory(c.v3PositionManager).factory();
        address poolManager = IHasPoolManager(c.v4PositionManager).poolManager();

        vm.startBroadcast();
        _replace(json, "uniswap-v3", c, v3Factory);
        _replace(json, "uniswap-v4", c, poolManager);
        vm.stopBroadcast();
    }

    function _replace(string memory json, string memory key, DeployTriptych.ChainConfig memory c, address dex)
        internal
    {
        string memory path = string.concat(".deployments.", key);
        address positionManager = vm.parseJsonAddress(json, string.concat(path, ".positionManager"));
        // The DEX's own adapter: a set can hold several (Uniswap v3 and v4 share the Core set's position manager)
        address adapter = vm.parseJsonAddress(json, string.concat(path, ".adapter"));
        require(ITriptychAdapter(adapter).positionManager() == positionManager, "the file's adapter is another set's");
        TriptychAutomator old = TriptychAutomator(vm.parseJsonAddress(json, string.concat(path, ".automator")));
        require(old.positionManager() == positionManager, "the file's automator is another set's");

        TriptychBaseRouter router;
        if (keccak256(bytes(key)) == keccak256("uniswap-v3")) {
            router = new TriptychUniswapV3Router(adapter, c.weth, dex, c.pyth);
        } else if (keccak256(bytes(key)) == keccak256("uniswap-v4")) {
            // From its artifact: importing it would compile this script, and the other routers, at its 800 runs
            router = TriptychBaseRouter(
                payable(vm.deployCode(
                        "TriptychUniswapV4Router.sol:TriptychUniswapV4Router", abi.encode(adapter, c.weth, dex, c.pyth)
                    ))
            );
        } else {
            revert("no router for this DEX");
        }
        TriptychAutomator automator = new TriptychAutomator(positionManager, address(router), old.maxKeeperFeeBps());

        require(
            address(router.positionManager()) == positionManager && router.aggregators().length == 6, "router not wired"
        );
        console2.log(key);
        console2.log("  router   ", address(router));
        console2.log("  automator", address(automator));
        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) {
            vm.writeJson(vm.toString(address(router)), PATH, string.concat(path, ".router"));
            vm.writeJson(vm.toString(address(automator)), PATH, string.concat(path, ".automator"));
        }
    }
}
