// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import {FablesForkHandler} from "./FablesForkHandler.sol";
import {ForkHandler} from "./ForkHandler.sol";
import {V3ForkHandler, V4ForkHandler} from "./UniswapForkHandlers.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";

/// @notice The core and a real adapter on a fork, after any sequence of actions (`ForkHandler`). Needs the fork's RPC
///         URL; skipped without it
/// forge-config: default.invariant.runs = 16
/// forge-config: default.invariant.depth = 40
/// forge-config: default.invariant.fail-on-revert = true
abstract contract ForkInvariantTest is Test {
    ForkHandler handler;

    function _rpcVar() internal pure virtual returns (string memory);
    function _forkBlock() internal pure virtual returns (uint256);
    function _deploy() internal virtual returns (ForkHandler);
    function _extraSelectors() internal pure virtual returns (bytes4[] memory s) {}
    function _extraActions() internal pure virtual returns (string[] memory s) {}
    function _afterLiquidation() internal virtual {}

    /// @dev Forks the chain, or skips the test without its RPC URL
    function _fork() internal virtual {
        string memory rpc = vm.envOr(_rpcVar(), string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc, _forkBlock());
    }

    /// @dev How many pseudo-random steps the reach test takes after the scenario
    function _reachSteps() internal pure virtual returns (uint256) {
        return 600;
    }

    function setUp() public {
        _fork();
        handler = _deploy();
        bytes4[] memory extra = _extraSelectors();
        bytes4[] memory selectors = new bytes4[](23 + extra.length);
        selectors[0] = ForkHandler.open.selector;
        selectors[1] = ForkHandler.increase.selector;
        selectors[2] = ForkHandler.redeem.selector;
        selectors[3] = ForkHandler.liquidatorExits.selector;
        selectors[4] = ForkHandler.borrow.selector;
        selectors[5] = ForkHandler.repay.selector;
        selectors[6] = ForkHandler.moveVolatilePrice.selector;
        selectors[7] = ForkHandler.liquidate.selector;
        selectors[8] = ForkHandler.resolveBadDebt.selector;
        selectors[9] = ForkHandler.swap.selector;
        selectors[10] = ForkHandler.wait.selector;
        selectors[11] = ForkHandler.collectFees.selector;
        selectors[12] = ForkHandler.everyoneCollects.selector;
        selectors[13] = ForkHandler.strangerCollects.selector;
        selectors[14] = ForkHandler.supply.selector;
        selectors[15] = ForkHandler.withdraw.selector;
        selectors[16] = ForkHandler.routerOpen.selector;
        selectors[17] = ForkHandler.leverUp.selector;
        selectors[18] = ForkHandler.deleverage.selector;
        selectors[19] = ForkHandler.routerClose.selector;
        selectors[20] = ForkHandler.routerLiquidate.selector;
        selectors[21] = ForkHandler.selfLiquidate.selector;
        selectors[22] = ForkHandler.donateLiquidity.selector;
        for (uint256 i; i < extra.length; ++i) {
            selectors[23 + i] = extra[i];
        }
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    function invariant_forkAdapterHolds() public view {
        handler.checkAll();
    }

    function afterInvariant() public {
        handler.unwindAll();
    }

    /// @notice Six borrowers earn fees (Aero: rewards), borrow, and are liquidated: two in part (one position shared by
    ///         two liquidators), two in full, then volume after, exits, everyone collecting. Every step is checked, the
    ///         shadow ledger included, and every account must end owed its pro-rata fees and rewards
    function test_liquidationsSplitFeesProRata() public {
        _scenario();
        assertGt(handler.calls(keccak256("partialLiquidation")), 0, "partial");
        assertGt(handler.calls(keccak256("fullLiquidation")), 0, "full");
        console2.log("partial liquidations", handler.calls(keccak256("partialLiquidation")));
        console2.log("full liquidations", handler.calls(keccak256("fullLiquidation")));
        console2.log("write-offs", handler.calls(keccak256("writeOff")));
        console2.log("max fee drift (wei)", handler.maxFeeDrift());
        handler.unwindAll();
    }

    /// @notice The scenario, then a long pseudo-random run, must reach every action, or a green invariant means little
    function test_handlerReachesEveryAction() public {
        _scenario();
        uint256 seed = 0x7121;
        for (uint256 i; i < _reachSteps(); ++i) {
            seed = uint256(keccak256(abi.encode(seed)));
            handler.step(seed);
            handler.checkAll();
        }
        string[22] memory names = [
            "open",
            "increase",
            "redeem",
            "exit",
            "borrow",
            "repay",
            "price",
            "partialLiquidation",
            "fullLiquidation",
            "selfLiquidate",
            "swap",
            "wait",
            "collectFees",
            "stranger",
            "supply",
            "withdraw",
            "everyoneCollects",
            "routerOpen",
            "leverUp",
            "deleverage",
            "routerClose",
            "routerLiquidate"
        ];
        for (uint256 i; i < names.length; ++i) {
            if (!handler.hasSeparateFees() && keccak256(bytes(names[i])) == keccak256("collectFees")) continue;
            _reached(names[i]);
        }
        if (handler.canDonateLiquidity()) _reached("donateLiquidity");
        string[] memory extra = _extraActions();
        for (uint256 i; i < extra.length; ++i) {
            _reached(extra[i]);
        }
        console2.log("writeOff", handler.calls(keccak256("writeOff")));
        console2.log("max fee drift (wei)", handler.maxFeeDrift());
        handler.unwindAll();
    }

    function _scenario() internal {
        // Aero: the last one unstaked, earning fees
        for (uint256 i; i < 6; ++i) {
            handler.open(i, 0, i < 5, 3 + i, 40 + i * 10);
        }
        // DEX-level donation into position 5 (unstaked on Aero, shared range on v3, LP tokens on v2)
        handler.donateLiquidity(5, 10);
        _volume();
        for (uint256 i; i < 6; ++i) {
            handler.borrow(i, i, 55);
        }
        handler.moveVolatilePrice(0);
        handler.liquidate(0, 0, 0, 1); // half, liquidator 0
        handler.liquidate(0, 0, 1, 2); // a sliver more, liquidator 1: three holders now
        handler.liquidate(1, 1, 2, 0); // full, liquidator 2
        handler.liquidate(2, 2, 0, 0); // full, liquidator 0
        handler.liquidate(3, 3, 1, 1); // half, liquidator 1
        handler.selfLiquidate(4, 4, 1); // half, borrower self-liquidates (`from == to`)
        handler.checkAll();
        _volume();
        handler.liquidatorExits(0, 1); // part
        handler.liquidatorExits(1, 0); // all
        handler.liquidatorExits(2, 0);
        _afterLiquidation();
        _volume();
        handler.resolveBadDebt(1, 1);
        handler.resolveBadDebt(2, 2);
        handler.everyoneCollects();
        handler.moveVolatilePrice(50);
        handler.withdraw(0, 0);
        handler.supply(1, 5);
        handler.checkAll();
    }

    function _volume() internal {
        for (uint256 i; i < 4; ++i) {
            handler.swap(0, true, 60);
            handler.swap(0, false, 60);
        }
        handler.wait(300);
    }

    function _reached(string memory name) internal view {
        uint256 n = handler.calls(keccak256(bytes(name)));
        console2.log(name, n);
        assertGt(n, 0, name);
    }
}

contract V3ForkInvariantTest is ForkInvariantTest {
    function _rpcVar() internal pure override returns (string memory) {
        return "ETH_RPC_URL";
    }

    function _forkBlock() internal pure override returns (uint256) {
        return 26_055_083;
    }

    function _deploy() internal override returns (ForkHandler) {
        return new V3ForkHandler();
    }
}

contract V4ForkInvariantTest is ForkInvariantTest {
    function _rpcVar() internal pure override returns (string memory) {
        return "ETH_RPC_URL";
    }

    function _forkBlock() internal pure override returns (uint256) {
        return 26_055_083;
    }

    function _deploy() internal override returns (ForkHandler) {
        return new V4ForkHandler();
    }
}

/// @notice Fables' native ETH/USDG pool and FABLES/USDG through its ledger, staked for FABLES (simulated settlements)
contract FablesForkInvariantTest is ForkInvariantTest {
    function _rpcVar() internal pure override returns (string memory) {
        return "ROBINHOOD_RPC_URL";
    }

    function _forkBlock() internal pure override returns (uint256) {
        return 121_900_000;
    }

    function _deploy() internal override returns (ForkHandler) {
        return new FablesForkHandler();
    }

    function _extraSelectors() internal pure override returns (bytes4[] memory s) {
        s = new bytes4[](2);
        s[0] = FablesForkHandler.claimRewards.selector;
        s[1] = FablesForkHandler.strangerClaims.selector;
    }

    /// @dev As Aero: every former and current holder claims
    function _afterLiquidation() internal override {
        FablesForkHandler fables = FablesForkHandler(address(handler));
        for (uint256 i; i < 6; ++i) {
            fables.strangerClaims(i);
            fables.claimRewards(i | i << 8);
            for (uint256 a = handler.borrowerCount(); a < handler.borrowerCount() + 4; ++a) {
                fables.claimRewards(i | a << 8);
            }
        }
    }

    function _extraActions() internal pure override returns (string[] memory s) {
        s = new string[](2);
        s[0] = "claimRewards";
        s[1] = "strangerClaims";
    }
}
