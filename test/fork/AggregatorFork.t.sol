// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {DeployTriptych} from "../../script/DeployTriptych.s.sol";
import {ITriptychRouter} from "../../src/interfaces/ITriptychRouter.sol";
import {TriptychBaseRouter} from "../../src/periphery/TriptychBaseRouter.sol";
import {TriptychUniswapV3Router} from "../../src/periphery/routers/TriptychUniswapV3Router.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {Test} from "forge-std/Test.sol";

/// @notice A real quote from each aggregator (WETH -> USDG, recorded in `test/fork/fixtures/` with the router as
///         taker) filled through the router at the block it was quoted at: the aggregators' real contracts and a v3
///         set deployed from source on the fork. Needs ROBINHOOD_RPC_URL (archive)
contract AggregatorForkTest is Test {
    using stdJson for string;

    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;

    function test_zeroExFillsThroughTheRouter() public {
        _fill("0x");
    }

    function test_kyberSwapFillsThroughTheRouter() public {
        _fill("kyber");
    }

    function test_oneInchFillsThroughTheRouter() public {
        _fill("1inch");
    }

    function test_veloraFillsThroughTheRouter() public {
        _fill("velora");
    }

    function test_openOceanFillsThroughTheRouter() public {
        _fill("openocean");
    }

    function _fill(string memory name) internal {
        string memory rpc = vm.envOr("ROBINHOOD_RPC_URL", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        string memory q = vm.readFile(string.concat("test/fork/fixtures/aggregator-", name, ".json"));
        vm.createSelectFork(rpc, q.readUint(".block"));

        address taker = q.readAddress(".taker");
        address origin = q.readAddress(".origin");
        uint256 sell = q.readUint(".sellAmount");
        uint256 minOut = q.readUint(".minOut");
        bytes memory route = q.readBytes(".route");
        TriptychBaseRouter router = TriptychBaseRouter(payable(taker));

        // The new router's code at the address the quote was made for
        address adapter = new DeployTriptych().run().v3.adapter;
        vm.etch(taker, address(new TriptychUniswapV3Router(adapter, WETH, address(1), address(0))).code);
        assertTrue(router.isAggregator(address(bytes20(route))), "the quote's contract is on the router's list");

        bytes memory actions = abi.encodePacked(uint8(ITriptychRouter.Action.Pull), uint8(ITriptychRouter.Action.Swap));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(WETH, sell);
        params[1] = abi.encode(WETH, USDG, sell, minOut, route);

        deal(WETH, origin, sell);
        vm.startPrank(origin, origin);
        IERC20(WETH).approve(taker, sell);
        router.execute(actions, params, block.timestamp, false);
        vm.stopPrank();

        uint256 out = IERC20(USDG).balanceOf(origin);
        assertGe(out, minOut, "at least the quote's minimum");
        assertEq(IERC20(WETH).balanceOf(origin), 0, "the router sold exactly the amount");
        assertEq(IERC20(WETH).balanceOf(taker), 0, "nothing left in the router");
        assertEq(IERC20(USDG).balanceOf(taker), 0, "nothing left in the router");
        assertEq(IERC20(WETH).allowance(taker, address(bytes20(route))), 0, "no approval left");
        emit log_named_uint("USDG out", out);
    }
}
