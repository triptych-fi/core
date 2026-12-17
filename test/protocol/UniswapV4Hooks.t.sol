// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {UniswapV4Adapter} from "../../src/adapters/UniswapV4Adapter.sol";
import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychAdapter} from "../../src/interfaces/ITriptychAdapter.sol";
import {ITriptychPositionManager} from "../../src/interfaces/ITriptychPositionManager.sol";
import {ITriptychRouter} from "../../src/interfaces/ITriptychRouter.sol";
import {Currency} from "../../src/types/Currency.sol";
import {V4HooksHandler, V4PoolUser} from "../invariant/V4Handler.sol";
import {MockAggregator, MockERC20, MockWETH} from "../mocks/Mocks.sol";
import {ExploitedHook} from "../utils/ExploitedHook.sol";
import {LockLiquidator, lockLiquidator} from "../utils/LockLiquidator.sol";
import {SWAP_HOOK_FLAGS, SwapHook} from "../utils/SwapHook.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Test} from "forge-std/Test.sol";

/// @notice UniswapV4Adapter on Uniswap v4's real PoolManager (no fork), in a dynamic-fee pool whose hook has every
///         permission the adapter takes: which hooks it takes, and that a hook it takes never runs in a removal or fee
///         collection
abstract contract UniswapV4HooksTest is Test {
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA201);
    address constant LIQUIDATOR = address(0x11C);
    /// @dev The handler's ranges: ±12% around the price
    uint256 constant RANGE = 1;
    uint128 constant LIQUIDITY = 1e14;

    V4HooksHandler handler;
    TriptychPositionManager positionManager;
    TriptychMarketManager marketManager;
    UniswapV4Adapter adapter;
    SwapHook hook;
    V4PoolUser poolUser;
    PoolKey key;
    MockERC20 weth;
    MockERC20 usdc;
    IPoolManager pm;

    function _native() internal pure virtual returns (bool);

    function setUp() public {
        vm.warp(1_000_000);
        handler = new V4HooksHandler(_native());
        positionManager = handler.positionManager();
        marketManager = handler.marketManager();
        adapter = UniswapV4Adapter(payable(address(handler.adapter())));
        hook = handler.hook();
        poolUser = handler.poolUser();
        key = handler.poolKey();
        (weth, usdc) = (handler.weth(), handler.usdc());
        pm = adapter.poolManager();
    }

    /*  ================================================
                        Which hooks it takes
        ================================================  */

    function test_liquidityFlagsAreTheFourBlockedPermissions() public view {
        // Bits 9-8 (before and after a removal) and bits 1-0 (add and removal return deltas)
        assertEq(adapter.LIQUIDITY_FLAGS(), 0x0303);
        assertEq(adapter.LIQUIDITY_FLAGS() & SWAP_HOOK_FLAGS, 0);
        assertEq(adapter.LIQUIDITY_FLAGS() | SWAP_HOOK_FLAGS, Hooks.ALL_HOOK_MASK);
    }

    function test_rejectsEachLiquidityPermission() public {
        uint160[4] memory flags = [
            Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG,
            Hooks.AFTER_REMOVE_LIQUIDITY_FLAG,
            Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG,
            Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG
        ];
        for (uint256 i; i < flags.length; ++i) {
            // Alone, and beside every permission the adapter takes
            _expectRejected(address((uint160(1) << 100) | flags[i]));
            _expectRejected(address((uint160(1) << 100) | SWAP_HOOK_FLAGS | flags[i]));
        }
    }

    function testFuzz_rejectsAnyHookWithALiquidityPermission(address hooks) public {
        vm.assume(uint160(hooks) & adapter.LIQUIDITY_FLAGS() != 0);
        _expectRejected(hooks);
    }

    /// @dev Past the hook check, a quote with no exact liquidity stops at `NoExactDeposit`
    function testFuzz_takesAnyHookWithout(address hooks) public {
        vm.assume(uint160(hooks) & adapter.LIQUIDITY_FLAGS() == 0);
        bytes memory data = _mintData(hooks, 0);
        vm.expectRevert(ITriptychAdapter.NoExactDeposit.selector);
        adapter.quoteDeposit(data);
    }

    function test_openRejectsALiquidityHook() public {
        address hooks = address(uint160(address(hook)) | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG);
        bytes memory data = _mintData(hooks, LIQUIDITY);
        vm.expectRevert(abi.encodeWithSelector(ITriptychAdapter.HookNotAllowed.selector, hooks));
        vm.prank(ALICE);
        positionManager.open(address(adapter), ALICE, ALICE, data);
    }

    function test_addRejectsChangedMintAmountsEvenWithEnoughFunds() public {
        uint256 id = _open(ALICE);
        _fund(handler.mintDataFor(RANGE, LIQUIDITY));

        // Model a change between sizing and execution. The adapter sees the upper tick at sizing,
        // while the PoolManager mints in range. Both token balances cover the actual mint.
        bytes32 slot = keccak256(abi.encode(key.toId(), StateLibrary.POOLS_SLOT));
        uint160 upper = TickMath.getSqrtPriceAtTick(handler.ranges(RANGE, 1));
        vm.mockCall(address(pm), abi.encodeWithSignature("extsload(bytes32)", slot), abi.encode(upper));

        vm.startPrank(ALICE);
        vm.expectRevert(UniswapV4Adapter.MintAmountsChanged.selector);
        positionManager.increaseLiquidity(ALICE, id, ALICE, "");
        vm.expectRevert(UniswapV4Adapter.MintAmountsChanged.selector);
        positionManager.increaseLiquidity(ALICE, id, ALICE, abi.encode(LIQUIDITY));
        vm.stopPrank();
        assertEq(adapter.units(id), LIQUIDITY);
    }

    /*  ================================================
                 A hook it takes never runs on exits
        ================================================  */

    function test_hookRunsInAddsAndSwapsAndNeverInARemoval() public {
        uint256 calls = hook.calls();
        assertGt(calls, 0, "the hook ran when the pool was created");

        uint256 id = _open(ALICE);
        _increase(ALICE, id);
        assertEq(hook.calls(), calls + 4, "open and add each ran before and after add-liquidity");
        calls = hook.calls();

        _trade();
        assertGt(hook.calls(), calls, "the hook runs in swaps");
        calls = hook.calls();

        vm.prank(ALICE);
        (uint256 fee0, uint256 fee1) = adapter.collectFees(ALICE, id, ALICE);
        assertGt(fee0 + fee1, 0, "the swaps paid fees");
        uint256 units = positionManager.balanceOf(ALICE, id);
        vm.startPrank(ALICE);
        positionManager.redeem(ALICE, id, units / 2, ALICE, "");
        positionManager.redeem(ALICE, id, units - units / 2, ALICE, "");
        vm.stopPrank();
        assertEq(hook.calls(), calls, "a fee collection or a redeem called the hook");
    }

    function test_hostileHookCannotStopARedeemOrALiquidation() public {
        uint256 aliceId = _open(ALICE);
        uint256 bobId = _open(BOB);
        uint256 borrowed = positionManager.health(BOB, bobId).collateralUsdWad * 60 / 100 / 1e12;
        vm.prank(BOB);
        positionManager.borrow(BOB, bobId, Currency.wrap(address(usdc)), borrowed, BOB);
        _trade();

        // From here the hook reverts in every call it gets: nobody can trade or add liquidity in the pool
        hook.setHostile(true);
        vm.expectRevert();
        poolUser.swap(key, true, _native() ? 1e15 : 1e6);

        // New opens and adds revert, while fee collections, liquidations and redeems go on
        bytes memory data = handler.mintDataFor(RANGE, LIQUIDITY);
        _fund(data);
        vm.expectRevert();
        vm.prank(CAROL);
        positionManager.open(address(adapter), CAROL, CAROL, data);

        vm.prank(ALICE);
        (uint256 fee0, uint256 fee1) = adapter.collectFees(ALICE, aliceId, ALICE);
        assertGt(fee0 + fee1, 0, "fees earned before the hook turned are paid");

        // ETH falls until Bob is liquidatable
        MockAggregator ethFeed = handler.ethFeed();
        int256 price = ethFeed.answer();
        while (positionManager.health(BOB, bobId).minSurplusUsdWad >= 0) {
            price -= 50e8;
            ethFeed.set(price, block.timestamp);
        }

        // A liquidator repays Bob's debt, takes his units and turns them into the pool's tokens
        uint256 debt = marketManager.debtOf(BOB, bobId, Currency.wrap(address(usdc)));
        LockLiquidator liquidator = lockLiquidator();
        usdc.mint(LIQUIDATOR, debt * 2);
        vm.prank(LIQUIDATOR);
        usdc.approve(address(liquidator), type(uint256).max);
        vm.prank(LIQUIDATOR);
        (uint256 seized, uint256 repaid) = liquidator.liquidate(
            ITriptychPositionManager(address(positionManager)), BOB, bobId, address(usdc), debt, LIQUIDATOR
        );
        assertGt(seized, 0, "the liquidation seized units");
        assertGt(repaid, 0, "the liquidation repaid debt");
        assertEq(positionManager.balanceOf(LIQUIDATOR, bobId), seized);
        vm.prank(LIQUIDATOR);
        (uint256 got0, uint256 got1) = positionManager.redeem(LIQUIDATOR, bobId, seized, LIQUIDATOR, "");
        assertGt(got0 + got1, 0, "the seized units redeemed for tokens");
        assertEq(positionManager.balanceOf(LIQUIDATOR, bobId), 0);

        // Alice, who owes nothing, takes everything out
        uint256 units = positionManager.balanceOf(ALICE, aliceId);
        vm.prank(ALICE);
        (uint256 out0, uint256 out1) = positionManager.redeem(ALICE, aliceId, units, ALICE, "");
        assertGt(out0 + out1, 0, "a holder redeemed in full");
        assertEq(adapter.units(aliceId), 0, "the PoolManager holds none of the position's liquidity");
    }

    /*  ================================================
                    A hook that someone exploits
        ================================================  */

    /// @notice An exploited hook cannot take the tokens behind a position: taking them from the PoolManager and
    ///         claiming more than a swap reverts the swap, and what it can keep is the swapper's money
    function test_anExploitedHookTakesNoneOfAPositionsTokens() public {
        uint256 aliceId = _open(ALICE);
        _trade();
        ExploitedHook exploited = _exploit();
        uint256 amountIn = _native() ? 1e15 : 1e6;

        exploited.order(pm, ExploitedHook.Order.TakeTokens);
        vm.expectRevert(IPoolManager.CurrencyNotSettled.selector);
        poolUser.swap(key, true, amountIn);

        exploited.order(pm, ExploitedHook.Order.OverclaimInput);
        vm.expectRevert(Hooks.HookDeltaExceedsSwapAmount.selector);
        poolUser.swap(key, true, amountIn);

        // What it can keep is what the swapper pays in or is paid out: the pool's liquidity is not touched
        uint256 hookHad = key.currency0.balanceOf(address(exploited));
        (uint160 priceBefore,,,) = StateLibrary.getSlot0(pm, key.toId());
        exploited.order(pm, ExploitedHook.Order.KeepInput);
        poolUser.swap(key, true, amountIn);
        (uint160 priceAfter,,,) = StateLibrary.getSlot0(pm, key.toId());
        assertEq(key.currency0.balanceOf(address(exploited)) - hookHad, amountIn, "the hook kept the swapper's input");
        assertEq(priceAfter, priceBefore, "the pool never traded");

        hookHad = key.currency1.balanceOf(address(exploited));
        exploited.order(pm, ExploitedHook.Order.KeepOutput);
        poolUser.swap(key, true, amountIn);
        assertGt(key.currency1.balanceOf(address(exploited)), hookHad, "the hook kept the swapper's output");

        // A trade towards the oracle's price lowers what a position redeems for, down to what the core counts and
        // no further: that is the bound that holds
        uint256 counted = positionManager.health(ALICE, aliceId).collateralUsdWad;
        assertGe(_redeemValue(ALICE, aliceId) + 1e12, counted, "a position redeems for less than the core counts");
    }

    function test_aHookThatPushesThePriceDownLeavesLendersWhole() public {
        _pushedPriceLeavesLendersWhole(ExploitedHook.Order.PushDown);
    }

    function test_aHookThatPushesThePriceUpLeavesLendersWhole() public {
        _pushedPriceLeavesLendersWhole(ExploitedHook.Order.PushUp);
    }

    /// @dev The hook trades the pool at no fee until its price is 7.4 times off: a position then holds one token only.
    ///      It redeems for no less than the core counts it at, and a liquidation still pays the lenders in full
    function _pushedPriceLeavesLendersWhole(ExploitedHook.Order push) internal {
        uint256 aliceId = _open(ALICE);
        uint256 bobId = _open(BOB);
        uint256 borrowed = positionManager.health(BOB, bobId).collateralUsdWad * 60 / 100 / 1e12;
        vm.prank(BOB);
        positionManager.borrow(BOB, bobId, Currency.wrap(address(usdc)), borrowed, BOB);

        ExploitedHook exploited = _exploit();
        (, int24 tickBefore,,) = StateLibrary.getSlot0(pm, key.toId());
        exploited.order(pm, push);
        poolUser.swap(key, true, _native() ? 1e15 : 1e6);
        exploited.order(pm, ExploitedHook.Order.Nothing);
        (, int24 tickAfter,,) = StateLibrary.getSlot0(pm, key.toId());
        assertGt(tickAfter > tickBefore ? tickAfter - tickBefore : tickBefore - tickAfter, 19_000, "the price moved");

        // The core counts the position at the oracle's price, whatever the pool's is
        uint256 counted = positionManager.health(ALICE, aliceId).collateralUsdWad;
        assertGe(_redeemValue(ALICE, aliceId) + 1e12, counted, "a position redeems for less than the core counts");
        assertGe(
            positionManager.health(BOB, bobId).minSurplusUsdWad, 0, "the pool's price made a position liquidatable"
        );

        // ETH falls until Bob is liquidatable; the liquidator repays his whole debt and redeems what it seized
        MockAggregator ethFeed = handler.ethFeed();
        int256 price = ethFeed.answer();
        while (positionManager.health(BOB, bobId).minSurplusUsdWad >= 0) {
            price -= 50e8;
            ethFeed.set(price, block.timestamp);
        }
        uint256 debt = marketManager.debtOf(BOB, bobId, Currency.wrap(address(usdc)));
        LockLiquidator liquidator = lockLiquidator();
        usdc.mint(LIQUIDATOR, debt * 2);
        vm.prank(LIQUIDATOR);
        usdc.approve(address(liquidator), type(uint256).max);
        vm.prank(LIQUIDATOR);
        (uint256 seized, uint256 repaid) = liquidator.liquidate(
            ITriptychPositionManager(address(positionManager)), BOB, bobId, address(usdc), debt, LIQUIDATOR
        );
        assertEq(repaid, debt, "the whole debt was repaid");
        assertEq(marketManager.debtOf(BOB, bobId, Currency.wrap(address(usdc))), 0, "the lenders are owed nothing");
        vm.prank(LIQUIDATOR);
        (uint256 got0, uint256 got1) = positionManager.redeem(LIQUIDATOR, bobId, seized, LIQUIDATOR, "");
        assertGt(_usdWad(got0, got1), _usdWad(usdc, repaid), "the liquidator was paid less than it repaid");
    }

    /*  ================================================
                       Routes through a hook
        ================================================  */

    /// @notice The v4 router takes a route through a hook and holds it to its minimum, so a hook that keeps what the
    ///         swap pays reverts the swap
    function test_aRouteThroughAHookIsHeldToItsMinimum() public {
        _open(BOB);
        ITriptychRouter hooksRouter = handler.router();
        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = key;
        bytes memory route = abi.encode(keys);
        uint256 amountIn = 100e6;
        usdc.mint(ALICE, amountIn * 5);

        vm.startPrank(ALICE);
        usdc.approve(address(hooksRouter), type(uint256).max);

        uint256 calls = hook.calls();
        uint256 out = hooksRouter.swap(address(usdc), address(weth), amountIn, 1, route);
        assertEq(weth.balanceOf(ALICE), out, "the swap paid its caller");
        assertEq(hook.calls(), calls + 2, "the hook ran before and after the swap");
        vm.stopPrank();

        // The same swap again with 5% of slippage allowed, through a hook that now keeps what it can
        uint256 minimum = out * 95 / 100;
        ExploitedHook exploited = _exploit();
        bytes memory refused =
            abi.encodeWithSelector(ITriptychRouter.InsufficientOutput.selector, address(weth), 0, minimum);
        exploited.order(pm, ExploitedHook.Order.KeepOutput);
        vm.expectRevert(refused);
        vm.prank(ALICE);
        hooksRouter.swap(address(usdc), address(weth), amountIn, minimum, route);
        exploited.order(pm, ExploitedHook.Order.KeepInput);
        vm.expectRevert(refused);
        vm.prank(ALICE);
        hooksRouter.swap(address(usdc), address(weth), amountIn, minimum, route);

        exploited.order(pm, ExploitedHook.Order.Nothing);
        vm.prank(ALICE);
        assertGe(hooksRouter.swap(address(usdc), address(weth), amountIn, minimum, route), minimum);
        assertEq(usdc.balanceOf(ALICE), amountIn * 3, "a refused swap took nothing");
        assertEq(usdc.balanceOf(address(hooksRouter)) + weth.balanceOf(address(hooksRouter)), 0, "the router kept");
    }

    /*  ================================================
                             Helpers
        ================================================  */

    /// @dev Puts an ExploitedHook where the pool's hook is, with ETH for its own trades in a native pool
    function _exploit() internal returns (ExploitedHook exploited) {
        vm.etch(address(hook), type(ExploitedHook).runtimeCode);
        vm.deal(address(hook), 1e30);
        return ExploitedHook(payable(address(hook)));
    }

    /// @dev What `holder` would be paid for the whole position now, at the oracle's prices
    function _redeemValue(address holder, uint256 id) internal returns (uint256 usdWad) {
        uint256 snapshot = vm.snapshotState();
        uint256 units = positionManager.balanceOf(holder, id);
        vm.prank(holder);
        (uint256 got0, uint256 got1) = positionManager.redeem(holder, id, units, holder, "");
        usdWad = _usdWad(got0, got1);
        vm.revertToState(snapshot);
    }

    function _usdWad(uint256 amount0, uint256 amount1) internal view returns (uint256) {
        return _usdWad(handler.token0(), amount0) + _usdWad(handler.token1(), amount1);
    }

    function _usdWad(MockERC20 token, uint256 amount) internal view returns (uint256) {
        if (token == weth) return amount * uint256(handler.ethFeed().answer()) / 1e8;
        return amount * uint256(handler.usdcFeed().answer()) * 1e4;
    }

    /// @dev The data is built first: `expectRevert` applies to the next call, and building it reads the handler
    function _expectRejected(address hooks) internal {
        bytes memory data = _mintData(hooks, LIQUIDITY);
        vm.expectRevert(abi.encodeWithSelector(ITriptychAdapter.HookNotAllowed.selector, hooks));
        adapter.quoteDeposit(data);
    }

    /// @dev The handler's pool with `hooks` in place of its hook
    function _mintData(address hooks, uint128 liquidity) internal view returns (bytes memory) {
        PoolKey memory k = key;
        k.hooks = IHooks(hooks);
        return abi.encode(
            UniswapV4Adapter.MintData({
                poolKey: k,
                tickLower: handler.ranges(RANGE, 0),
                tickUpper: handler.ranges(RANGE, 1),
                liquidity: liquidity
            })
        );
    }

    function _open(address account) internal returns (uint256 id) {
        bytes memory data = handler.mintDataFor(RANGE, LIQUIDITY);
        _fund(data);
        vm.prank(account);
        (id,,,,,) = positionManager.open(address(adapter), account, account, data);
    }

    function _increase(address account, uint256 id) internal {
        _fund(handler.mintDataFor(RANGE, LIQUIDITY / 2));
        vm.prank(account);
        (uint256 added,,) = positionManager.increaseLiquidity(account, id, account, "");
        assertGt(added, 0, "the add minted units");
    }

    /// @dev Sends the adapter what `data`'s deposit takes; its WETH is backed by ETH, which a native pool is paid in
    function _fund(bytes memory data) internal {
        (address token0, address token1, uint256 amount0, uint256 amount1) = adapter.quoteDeposit(data);
        _send(token0, amount0);
        _send(token1, amount1);
    }

    function _send(address token, uint256 amount) internal {
        if (token != address(weth)) {
            MockERC20(token).mint(address(adapter), amount);
            return;
        }
        vm.deal(address(this), amount);
        MockWETH(address(weth)).deposit{value: amount}();
        weth.transfer(address(adapter), amount);
    }

    /// @dev Someone else sells 1 ETH and then 2,000 USDC in the pool
    function _trade() internal {
        bool wethIsToken0 = handler.token0() == weth;
        poolUser.swap(key, wethIsToken0, 1e18);
        poolUser.swap(key, !wethIsToken0, 2_000e6);
    }
}

/// @notice The native ETH/USDC pool
contract UniswapV4HooksNativeTest is UniswapV4HooksTest {
    function test_nativeAddsResetAnEarlierErc20Sync() public {
        // Keep the transient sync and the deposit in one transaction even under Forge isolation.
        this.openAndIncreaseAfterSync();
    }

    function openAndIncreaseAfterSync() external {
        pm.sync(key.currency1);
        uint256 id = _open(ALICE);
        pm.sync(key.currency1);
        _increase(ALICE, id);
        assertEq(adapter.units(id), positionManager.balanceOf(ALICE, id));
    }

    function _native() internal pure override returns (bool) {
        return true;
    }
}

/// @notice A USDC/WETH pool of two ERC-20s
contract UniswapV4HooksErc20Test is UniswapV4HooksTest {
    function _native() internal pure override returns (bool) {
        return false;
    }
}
