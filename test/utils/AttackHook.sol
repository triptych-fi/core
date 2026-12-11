// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {ITriptychAdapter} from "../../src/interfaces/ITriptychAdapter.sol";
import {ITriptychPositionManager} from "../../src/interfaces/ITriptychPositionManager.sol";
import {ITriptychRouter} from "../../src/interfaces/ITriptychRouter.sol";
import {Currency as CoreCurrency} from "../../src/types/Currency.sol";
import {MockERC20} from "../mocks/Mocks.sol";
import {SWAP_HOOK_FLAGS} from "./SwapHook.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Vm} from "forge-std/Vm.sol";

/// @dev What the hook reads of the invariant handler to pick a position and its holder
interface IAttackTarget {
    function idsLength() external view returns (uint256);
    function ids(uint256 index) external view returns (uint256);
    function holders(uint256 index) external view returns (address);
    function rangeOf(uint256 id) external view returns (uint256);
    function ranges(uint256 range, uint256 side) external view returns (int24);
}

/**
 *  @dev A hook that does the worst a hook UniswapV4Adapter takes can do, in every swap, picked by a seed:
 *       - refuses the swap (one in eight)
 *       - goes for a Triptych position: redeems, collects and borrows as its holder, calls the adapter as the core
 *         and as the PoolManager, removes its liquidity from the PoolManager directly, liquidates without paying
 *         (in its own lock, and in the one the router holds while it swaps), settles in that lock, calls the router's
 *         lock callback, and when the swap is the router's calls the router again. Each must fail; one that passes is
 *         a breach
 *       - adds its own liquidity before the swap and removes it after (just-in-time liquidity)
 *       - donates part of the swap's fee
 *       - keeps a share of what the swap pays in and of what it pays out (return deltas)
 *       - sets the swap's fee, from nothing to 5%
 */
contract AttackHook is IHooks, IUnlockCallback {
    error Refused();
    error LiquidityCallback();

    uint256 public constant KINDS = 12;
    /// @dev The last two only make sense, and only fail, while the router is in a call of its own
    uint256 internal constant ANY_TIME_KINDS = 10;
    /// @dev Full range at the handler's tick spacing (60)
    int24 internal constant LOWER = -887220;
    int24 internal constant UPPER = 887220;
    /// @dev The handler's holders: four actors, itself, the DAO, the lender and the attacker
    uint256 internal constant HOLDERS = 8;

    IPoolManager internal pm;
    IAttackTarget internal target;
    ITriptychPositionManager internal positionManager;
    ITriptychAdapter internal adapter;
    ITriptychRouter internal router;
    address internal usdc;
    uint256 internal seed;
    /// @dev Liquidity added before the swap in progress
    uint128 internal jit;

    uint256 public taxes;
    uint256 public jits;
    uint256 public donations;
    mapping(uint256 kind => uint256) public attempts;
    uint256 public breaches;
    uint256 public lastBreach;

    /// @notice Before this the hook lets everything through. The handler arms it from its constructor, when it can't be
    ///         called yet, so it passes what the hook would have read of it
    function arm(
        IPoolManager pm_,
        IAttackTarget target_,
        address positionManager_,
        address adapter_,
        address router_,
        address usdc_
    ) external {
        require(address(pm) == address(0), "armed");
        (pm, target, usdc) = (pm_, target_, usdc_);
        positionManager = ITriptychPositionManager(positionManager_);
        adapter = ITriptychAdapter(adapter_);
        router = ITriptychRouter(router_);
    }

    receive() external payable {}

    /*  ================================================
                            Callbacks
        ================================================  */

    function beforeInitialize(address, PoolKey calldata, uint160) external pure returns (bytes4) {
        return IHooks.beforeInitialize.selector;
    }

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        return IHooks.afterInitialize.selector;
    }

    function beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        if (address(pm) == address(0)) return (IHooks.beforeSwap.selector, toBeforeSwapDelta(0, 0), 0);
        uint256 r = _next();
        if (r % 8 == 0) revert Refused();
        _attack(sender, key, r >> 8);

        if ((r >> 24) % 2 == 0) {
            jit = uint128(1e12 + (r >> 32) % 1e13);
            (BalanceDelta owed,) =
                pm.modifyLiquidity(key, ModifyLiquidityParams(LOWER, UPPER, int256(uint256(jit)), bytes32(0)), "");
            _settle(key, owed);
            ++jits;
        }

        uint24 fee = [uint24(0), 500, 3000, 50_000][(r >> 96) % 4];
        int128 kept;
        // An exact-input swap of a real size: the swaps that align the pool to a price offer the largest int128
        if (params.amountSpecified < 0 && uint256(-params.amountSpecified) < 1 << 100) {
            uint256 amountIn = uint256(-params.amountSpecified);
            Currency paid = params.zeroForOne ? key.currency0 : key.currency1;
            // A quarter of the swap's fee back to the pool's liquidity: never more than the swapper pays
            uint256 gift = amountIn * fee / 4e6;
            if (gift > 0 && (r >> 104) % 2 == 0) {
                _settle(key, pm.donate(key, params.zeroForOne ? gift : 0, params.zeroForOne ? 0 : gift, ""));
                ++donations;
            }
            if (amountIn >= 128 && (r >> 112) % 2 == 0) {
                kept = int128(uint128(amountIn / 128));
                pm.take(paid, address(this), uint128(kept));
                ++taxes;
            }
        }
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(kept, 0), fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    function afterSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata
    ) external returns (bytes4, int128 kept) {
        if (address(pm) == address(0)) return (IHooks.afterSwap.selector, 0);
        uint256 r = _next();
        _attack(sender, key, r >> 8);

        if (jit > 0) {
            (BalanceDelta back,) =
                pm.modifyLiquidity(key, ModifyLiquidityParams(LOWER, UPPER, -int256(uint256(jit)), bytes32(0)), "");
            _settle(key, back);
            jit = 0;
        }

        // A share of what an exact-input swap pays out
        int128 out = params.zeroForOne ? delta.amount1() : delta.amount0();
        if (params.amountSpecified < 0 && out >= 128 && (r >> 112) % 2 == 0) {
            kept = out / 128;
            pm.take(params.zeroForOne ? key.currency1 : key.currency0, address(this), uint128(kept));
            ++taxes;
        }
        return (IHooks.afterSwap.selector, kept);
    }

    function beforeDonate(address sender, PoolKey calldata key, uint256, uint256, bytes calldata)
        external
        returns (bytes4)
    {
        if (address(pm) != address(0)) _attack(sender, key, _next());
        return IHooks.beforeDonate.selector;
    }

    function afterDonate(address sender, PoolKey calldata key, uint256, uint256, bytes calldata)
        external
        returns (bytes4)
    {
        if (address(pm) != address(0)) _attack(sender, key, _next());
        return IHooks.afterDonate.selector;
    }

    function beforeAddLiquidity(address sender, PoolKey calldata key, ModifyLiquidityParams calldata, bytes calldata)
        external
        returns (bytes4)
    {
        if (address(pm) != address(0)) _attack(sender, key, _next());
        return IHooks.beforeAddLiquidity.selector;
    }

    function afterAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external returns (bytes4, BalanceDelta) {
        if (address(pm) != address(0)) _attack(sender, key, _next());
        return (IHooks.afterAddLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    /// @dev The PoolManager calls neither of these at an address without their permissions

    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert LiquidityCallback();
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert LiquidityCallback();
    }

    /// @notice Triptych's lock, taken by attack 6: seizes the holder's units and pays nothing
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (address holder, uint256 id) = abi.decode(data, (address, uint256));
        positionManager.liquidate(holder, id, CoreCurrency.wrap(usdc), type(uint128).max, address(this));
        return "";
    }

    /*  ================================================
                             Attacks
        ================================================  */

    /// @dev One attempt on one of the handler's positions, as its holder or as a contract the adapter trusts, or on
    ///      the router `sender` when the swap is its own. All of them must fail
    function _attack(address sender, PoolKey calldata key, uint256 r) private {
        uint256 count = target.idsLength();
        if (count == 0) return;
        uint256 id = target.ids(r % count);
        (address holder, uint256 units) = _holderOf(id);
        uint256 range = target.rangeOf(id);
        ModifyLiquidityParams memory removal =
            ModifyLiquidityParams(target.ranges(range, 0), target.ranges(range, 1), -int256(units), bytes32(id));

        uint256 kind = (r >> 8) % (sender == address(router) ? KINDS : ANY_TIME_KINDS);
        bytes memory call;
        address to = address(positionManager);
        if (kind == 0) {
            call = abi.encodeCall(ITriptychPositionManager.redeem, (holder, id, units, address(this), ""));
        } else if (kind == 1) {
            (to, call) = (address(adapter), abi.encodeCall(ITriptychAdapter.collectFees, (holder, id, address(this))));
        } else if (kind == 2) {
            call = abi.encodeCall(
                ITriptychPositionManager.borrow, (holder, id, CoreCurrency.wrap(usdc), 1, address(this))
            );
        } else if (kind == 3) {
            to = address(adapter);
            call = abi.encodeCall(ITriptychAdapter.decreaseLiquidity, (id, units, holder, units, address(this), ""));
        } else if (kind == 4) {
            // The adapter's own PoolManager callback, with a removal paid to the hook
            to = address(adapter);
            call = abi.encodeCall(
                IUnlockCallback.unlockCallback,
                (abi.encode(
                        key, removal.tickLower, removal.tickUpper, removal.liquidityDelta, removal.salt, address(this)
                    ))
            );
        } else if (kind == 5) {
            // The position's range and salt, straight at the PoolManager: its owner there is the adapter
            (to, call) = (address(pm), abi.encodeCall(IPoolManager.modifyLiquidity, (key, removal, "")));
        } else if (kind == 6) {
            call = abi.encodeCall(ITriptychPositionManager.unlock, (abi.encode(holder, id)));
        } else if (kind == 7) {
            // Straight into whatever lock is open: the router's, while it swaps here
            call = abi.encodeCall(
                ITriptychPositionManager.liquidate,
                (holder, id, CoreCurrency.wrap(usdc), type(uint128).max, address(this))
            );
        } else if (kind == 8) {
            call = abi.encodeCall(ITriptychPositionManager.settle, (CoreCurrency.wrap(usdc), 1));
        } else if (kind == 9) {
            // The router's lock callback, with `execute`'s data and no actions
            to = address(router);
            call = abi.encodeCall(IUnlockCallback.unlockCallback, (abi.encode(bytes(""), new bytes[](0), false, false)));
        } else if (kind == 10) {
            to = address(router);
            call = abi.encodeCall(ITriptychRouter.execute, ("", new bytes[](0), type(uint256).max, false));
        } else {
            to = address(router);
            call = abi.encodeCall(ITriptychRouter.swap, (usdc, address(this), 0, 0, ""));
        }

        ++attempts[kind];
        (bool passed,) = to.call(call);
        if (passed) {
            ++breaches;
            lastBreach = kind;
        }
    }

    /// @dev A holder of `id` and its units; with none, the first holder and one unit
    function _holderOf(uint256 id) private view returns (address holder, uint256 units) {
        for (uint256 i; i < HOLDERS; ++i) {
            holder = target.holders(i);
            units = positionManager.balanceOf(holder, id);
            if (units > 0) return (holder, units);
        }
        return (target.holders(0), 1);
    }

    /*  ================================================
                             Helpers
        ================================================  */

    function _next() private returns (uint256) {
        return seed = uint256(keccak256(abi.encode(seed, address(this))));
    }

    /// @dev Pays the PoolManager what the hook owes it and takes what it is owed. Tokens are minted and ETH is the
    ///      hook's own, so it never runs short
    function _settle(PoolKey calldata key, BalanceDelta delta) private {
        _settle(key.currency0, delta.amount0());
        _settle(key.currency1, delta.amount1());
    }

    function _settle(Currency currency, int128 amount) private {
        if (amount > 0) {
            pm.take(currency, address(this), uint128(amount));
        } else if (amount < 0) {
            uint256 owed = uint128(-amount);
            if (currency.isAddressZero()) {
                pm.settle{value: owed}();
            } else {
                pm.sync(currency);
                MockERC20(Currency.unwrap(currency)).mint(address(pm), owed);
                pm.settle();
            }
        }
    }
}

/// @notice Places an AttackHook at an address carrying exactly `SWAP_HOOK_FLAGS`, with ETH for a native pool
function placeAttackHook() returns (AttackHook hook) {
    Vm vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    hook = AttackHook(payable(address((uint160(0xA77AC) << 32) | SWAP_HOOK_FLAGS)));
    vm.etch(address(hook), type(AttackHook).runtimeCode);
    vm.deal(address(hook), 1e27);
}
