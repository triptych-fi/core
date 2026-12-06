// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {AttackHook} from "../utils/AttackHook.sol";
import {EmptyMarketInvariantTest, LocalInvariantTest} from "./LocalInvariant.t.sol";
import {LocalRouterHandler} from "./LocalRouterHandler.sol";
import {V4AttackHookHandler, V4EmptyMarketHandler, V4Handler} from "./V4Handler.sol";

/// @notice The core and the real UniswapV4Adapter on Uniswap v4's real PoolManager: the native ETH/USDC pool
contract V4InvariantTest is LocalInvariantTest {
    function _newHandler() internal override returns (LocalRouterHandler) {
        return new V4Handler(true);
    }
}

/// @notice The same on a WETH/USDC pool of two ERC-20s, USDC its currency0
contract V4InvariantErc20Test is LocalInvariantTest {
    function _newHandler() internal override returns (LocalRouterHandler) {
        return new V4Handler(false);
    }
}

/// @notice Cold-start empty-market mode on the real Uniswap v4 PoolManager
contract V4EmptyMarketInvariantTest is EmptyMarketInvariantTest {
    function _newHandler() internal override returns (LocalRouterHandler) {
        return new V4EmptyMarketHandler();
    }
}

/// @notice The core, the real UniswapV4Adapter and the router that swaps through hooks, in a dynamic-fee pool
///         whose hook attacks in every swap, the router's included
abstract contract V4AttackHookInvariant is LocalInvariantTest {
    function _native() internal pure virtual returns (bool);

    function _newHandler() internal override returns (LocalRouterHandler) {
        return new V4AttackHookHandler(_native());
    }

    /// @notice The hook must have done each thing it can, and tried each attack, or a green invariant means little
    function test_theHookDoesEverythingAndBreachesNothing() public {
        AttackHook hook = V4AttackHookHandler(payable(address(handler))).hook();
        uint256 seed = 0xBADC0DE;
        for (uint256 i; i < 600; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            if (i % 6 == 0) handler.open(seed, seed >> 16, seed >> 32, true);
            else if (i % 6 == 1) handler.leveredOpen(seed, seed >> 16, seed >> 32, seed >> 64, seed >> 96);
            else if (i % 6 == 2) handler.donate(seed, seed >> 16);
            else if (i % 6 == 3) handler.routerOpen(seed, seed >> 16, seed >> 32, seed >> 64, seed >> 96);
            else if (i % 6 == 4) handler.routerLeverUp(seed, seed >> 16, seed >> 32, seed >> 64);
            else handler.swap(seed % 2 == 0, seed >> 16);
        }
        handler.checkAll();
        assertGt(hook.jits(), 0, "no just-in-time liquidity");
        assertGt(hook.donations(), 0, "no donation inside a swap");
        assertGt(hook.taxes(), 0, "no share kept of a swap");
        for (uint256 kind; kind < hook.KINDS(); ++kind) {
            assertGt(hook.attempts(kind), 0, "an attack never ran");
        }
        assertEq(hook.breaches(), 0, "an attack on a position passed");
    }
}

contract V4HooksInvariantTest is V4AttackHookInvariant {
    function _native() internal pure override returns (bool) {
        return true;
    }
}

/// @notice The same on a hooked WETH/USDC pool of two ERC-20s
contract V4HooksInvariantErc20Test is V4AttackHookInvariant {
    function _native() internal pure override returns (bool) {
        return false;
    }
}
