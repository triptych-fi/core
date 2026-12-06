// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {DeployTriptych} from "../../script/DeployTriptych.s.sol";
import {UniswapV3Adapter} from "../../src/adapters/UniswapV3Adapter.sol";
import {UniswapV4Adapter} from "../../src/adapters/UniswapV4Adapter.sol";
import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychAdapter} from "../../src/interfaces/ITriptychAdapter.sol";
import {ITriptychAdapterViews} from "../../src/interfaces/ITriptychAdapterViews.sol";
import {ITriptychRiskConfig} from "../../src/interfaces/ITriptychRiskConfig.sol";
import {ITriptychRouter} from "../../src/interfaces/ITriptychRouter.sol";
import {Market} from "../../src/libraries/Market.sol";
import {LiquidityAmounts} from "../../src/libraries/uniswap/LiquidityAmounts.sol";
import {Currency} from "../../src/types/Currency.sol";
import {HealthResult} from "../../src/types/HealthResult.sol";
import {RouterPlan} from "../utils/RouterPlan.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IUniswapV3Pool} from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency as V4Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IStateView} from "@uniswap/v4-periphery/src/interfaces/IStateView.sol";
import {StdStorage, Test, stdStorage} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";

interface IWETH {
    function deposit() external payable;
}

/// @notice Robinhood Chain (4663) fork: the deploy script, then leverage in the real Uniswap v3 WETH/USDG 0.01% pool
///         and a hookless v4 ETH/USDG pool, and a capital-free liquidation. Needs ROBINHOOD_RPC_URL; skipped without.
contract RobinhoodForkTest is Test {
    using Market for Market.State;

    using stdStorage for StdStorage;
    using RouterPlan for RouterPlan.Plan;

    uint256 constant FORK_BLOCK = 76_572_978; // ETH ≈ $2,700

    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168; // 6 decimals
    address constant ETH_USD = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
    address constant V3_POOL = 0x52e65B17fB6E5BA00Ed806f37Afcd2DaA50271Ca; // WETH/USDG 0.01%
    uint24 constant V3_FEE = 100;
    // v4 ETH/USDG: dynamic fee, tick spacing 10, a beforeInitialize + beforeSwap hook
    address constant V4_HOOK = 0x06a889870C8f83640D6816319f72e2aA579b6080;
    uint24 constant V4_DYNAMIC_FEE = 0x800000;
    int24 constant V4_SPACING = 10;

    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA201);

    DeployTriptych.Deployed d;
    TriptychMarketManager marketManager;
    TriptychPositionManager positionManager;

    function setUp() public {
        string memory rpc = vm.envOr("ROBINHOOD_RPC_URL", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc, FORK_BLOCK);

        d = new DeployTriptych().run();
        marketManager = TriptychMarketManager(d.v3.set.marketManager);
        positionManager = TriptychPositionManager(d.v3.set.positionManager);

        // Bob lends 2M USDG to the Core set: one pool, Uniswap v3 and v4 both borrow from it
        deal(USDG, BOB, 2_000_000e6);
        vm.startPrank(BOB);
        IERC20(USDG).approve(address(marketManager), type(uint256).max);
        marketManager.supply(Currency.wrap(USDG), 2_000_000e6, BOB);
        vm.stopPrank();
    }

    /*  ================================================
                            Helpers
        ================================================  */

    /// @dev The v3 router's route through the WETH/USDG 0.01% pool
    function _route(address tokenIn, address tokenOut) internal pure returns (bytes memory) {
        return abi.encodePacked(tokenIn, V3_FEE, tokenOut);
    }

    /// @dev Approves a deployment's router for `who`: its tokens, and operator on that deployment's position manager
    function _approveRouter(address who, DeployTriptych.ExchangeDeployment memory e) internal {
        vm.startPrank(who);
        IERC20(WETH).approve(address(e.router), type(uint256).max);
        IERC20(USDG).approve(address(e.router), type(uint256).max);
        TriptychPositionManager(e.set.positionManager).setOperator(address(e.router), true);
        vm.stopPrank();
    }

    function _approveRouter(address who) internal {
        _approveRouter(who, d.v3);
    }

    function _floor(int24 t, int24 spacing) internal pure returns (int24 r) {
        r = t / spacing * spacing;
        if (t < 0 && t % spacing != 0) r -= spacing;
    }

    /// @dev Alice: 1 WETH + 3,000 USDG of margin in a ±10% v3 range, borrows 6,000 USDG and swaps half into WETH
    function _openV3() internal returns (uint256 id) {
        (, int24 tick,,,,,) = IUniswapV3Pool(V3_POOL).slot0();
        bytes memory mint = abi.encode(
            UniswapV3Adapter.MintData({
                token0: WETH, token1: USDG, fee: V3_FEE, tickLower: tick - 953, tickUpper: tick + 953, liquidity: 0
            })
        );
        RouterPlan.Plan memory p;
        p = p.pull(WETH, 1e18);
        p = p.pull(USDG, 3_000e6);
        p = p.open(mint, WETH, USDG);
        p = p.borrow(0, USDG, 6_000e6);
        p = p.swap(USDG, WETH, 3_000e6, 0, _route(USDG, WETH));
        p = p.increase(0, RouterPlan.ALL, RouterPlan.ALL, 0, 0);

        vm.deal(ALICE, 1 ether);
        vm.prank(ALICE);
        IWETH(WETH).deposit{value: 1 ether}();
        deal(USDG, ALICE, 3_000e6);
        _approveRouter(ALICE);
        vm.prank(ALICE);
        id = d.v3.router.execute(p.actions, p.params, block.timestamp, false);
    }

    /// @dev A ±10% v3 mint with whatever the router pushes to the adapter
    function _v3Mint() internal view returns (bytes memory) {
        (, int24 tick,,,,,) = IUniswapV3Pool(V3_POOL).slot0();
        return abi.encode(
            UniswapV3Adapter.MintData({
                token0: WETH, token1: USDG, fee: V3_FEE, tickLower: tick - 953, tickUpper: tick + 953, liquidity: 0
            })
        );
    }

    /// @dev Alice's margin and approvals for a v3 open
    /// @dev A loan's debt: the loan plus the script's 0.10% opening fee, rounded up
    function _withBorrowFee(uint256 loan) internal pure returns (uint256) {
        return loan + (loan * 10 + 9_999) / 10_000;
    }

    function _fundAlice() internal {
        vm.deal(ALICE, 1 ether);
        vm.prank(ALICE);
        IWETH(WETH).deposit{value: 1 ether}();
        deal(USDG, ALICE, 3_000e6);
        _approveRouter(ALICE);
    }

    /*  ================================================
                             Tests
        ================================================  */

    /// @dev The leveraged open of `_openV3` the way v2 runs it: OPEN with the margin, BORROW, SWAP, INCREASE
    function _v2FlowPlan() internal view returns (RouterPlan.Plan memory p) {
        p = p.pull(WETH, 1e18);
        p = p.pull(USDG, 3_000e6);
        p = p.open(_v3Mint(), WETH, USDG);
        p = p.borrow(0, USDG, 6_000e6);
        p = p.swap(USDG, WETH, 3_000e6, 0, _route(USDG, WETH));
        p = p.increase(0, RouterPlan.ALL, RouterPlan.ALL, 0, 0);
    }

    /// @dev The same open with one mint: BORROW against the next id, SWAP, OPEN. Margin and loan go into the range
    ///      together; what doesn't fit is swept back
    function _oneMintPlan() internal view returns (RouterPlan.Plan memory p) {
        p = p.pull(WETH, 1e18);
        p = p.pull(USDG, 3_000e6);
        p = p.borrow(0, USDG, 6_000e6);
        p = p.swap(USDG, WETH, 3_000e6, 0, _route(USDG, WETH));
        p = p.open(_v3Mint(), WETH, USDG);
    }

    /// @dev Net gas of the last external call, counting EIP-3529 refunds capped at gasTotalUsed / 5
    function _netGas() internal view returns (uint256) {
        VmSafe.Gas memory g = vm.lastCallGas();
        uint256 refunded = g.gasRefunded > 0 ? uint256(uint64(g.gasRefunded)) : 0;
        uint256 cap = uint256(g.gasTotalUsed) / 5;
        return uint256(g.gasTotalUsed) - (refunded < cap ? refunded : cap);
    }

    /// @dev Gas of Alice running `p` (the router's execute only, net of EIP-3529 refunds; a tx adds 21k + calldata)
    function _gasOf(RouterPlan.Plan memory p) internal returns (uint256 used, uint256 id) {
        vm.prank(ALICE);
        id = d.v3.router.execute(p.actions, p.params, block.timestamp, false);
        used = _netGas();
    }

    /// @dev Every contract an open touches back to cold, as in a transaction of its own (Foundry keeps one test's
    ///      calls in one transaction, so a second open would otherwise read warm storage)
    function _coolEverything() internal {
        address[14] memory touched = [
            address(d.v3.router),
            d.v3.set.positionManager,
            d.v3.set.marketManager,
            d.factory.riskConfig(),
            d.v3.adapter,
            address(d.factory),
            address(d.oracle),
            WETH,
            USDG,
            V3_POOL,
            ETH_USD,
            IAggregatorV3Proxy(ETH_USD).aggregator(),
            d.config.stableUsd,
            IAggregatorV3Proxy(d.config.stableUsd).aggregator()
        ];
        for (uint256 i; i < touched.length; ++i) {
            vm.cool(touched[i]);
        }
    }

    /// @dev The leveraged open in one mint, the first one on a fresh deployment
    function test_robinhood_v3LeveragedOpenInOneMint() public {
        _fundAlice();
        (uint256 gasUsed, uint256 id) = _gasOf(_oneMintPlan());

        assertGt(positionManager.balanceOf(ALICE, id), 0);
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(USDG)), _withBorrowFee(6_000e6));
        HealthResult memory h = positionManager.health(ALICE, id);
        assertGt(h.healthWad, 1e18);
        assertGt(h.collateralUsdWad, 10_000e18, "margin + borrowed, in the pool, in one mint");
        assertEq(IERC20(USDG).balanceOf(address(d.v3.router)), 0);
        assertEq(IERC20(WETH).balanceOf(address(d.v3.router)), 0);
        emit log_named_uint("gas, borrow + swap + open, first open", gasUsed);
    }

    /// @dev The same open once one has run before (the one-time approvals set), every contract cold again
    function test_robinhood_v3LeveragedOpenInOneMint_steadyState() public {
        _fundAlice();
        _gasOf(_oneMintPlan());
        _fundAlice();
        _coolEverything();
        (uint256 gasUsed,) = _gasOf(_oneMintPlan());
        emit log_named_uint("gas, borrow + swap + open, steady state", gasUsed);
    }

    /// @dev The v2 flow, for comparison
    function test_robinhood_v3LeveragedOpenTheV2Way() public {
        _fundAlice();
        (uint256 gasUsed, uint256 id) = _gasOf(_v2FlowPlan());
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(USDG)), _withBorrowFee(6_000e6));
        emit log_named_uint("gas, open + borrow + swap + increase, first open", gasUsed);
    }

    function test_robinhood_scriptWiring() public view {
        assertEq(block.chainid, 4663);
        assertGt(d.oracle.priceUsd(Currency.wrap(WETH)), 1_000e18, "ETH/USD feed live");
        assertApproxEqRel(d.oracle.priceUsd(Currency.wrap(USDG)), 1e18, 0.01e18, "USDG/USD feed live");
        ITriptychRiskConfig risk = ITriptychRiskConfig(d.factory.riskConfig());
        assertTrue(
            risk.tokenRisk(Currency.wrap(WETH)).liquid && risk.tokenRisk(Currency.wrap(USDG)).liquid, "majors liquid"
        );
        address[2] memory adapters = [d.v3.adapter, d.v4.adapter];
        for (uint256 i; i < adapters.length; ++i) {
            assertEq(risk.borrowFeeWad(adapters[i]), 0.001e18, "0.10% per borrow");
            (uint64 cutWad, address cutTo) = risk.feeCut(adapters[i]);
            assertEq(cutWad, 0, "no cut of LP fees and rewards for now");
            assertEq(cutTo, d.factory.protocolReserves(), "to protocolReserves");
        }
    }

    /// @notice Uniswap v3 and v4 share the Core set, one lending pool, each through its own adapter; Aero's set is
    ///         its own
    function test_robinhood_v3AndV4ShareTheCoreSet() public view {
        TriptychPositionManager core = TriptychPositionManager(d.v3.set.positionManager);
        assertEq(d.factory.getDeploymentByName("Core").positionManager, address(core));
        assertEq(d.v4.set.positionManager, address(core), "one positionManager");
        assertEq(d.v4.set.marketManager, d.v3.set.marketManager, "one lending pool");
        assertFalse(d.factory.getDeploymentByName("Core").isolated);
        assertEq(core.adaptersLength(), 2);
        assertEq(core.adapterAt(d.v3.adapterIndex), d.v3.adapter);
        assertEq(core.adapterAt(d.v4.adapterIndex), d.v4.adapter);
    }

    /*  ================================================
                          Exact opens
        ================================================  */

    /// @dev The app's leveraged open today (the 2026-10-24 tx): margin in both tokens, both borrowed, the router's
    ///      tokens pushed and what didn't fit refunded and swept back
    function _pushPlan(bytes memory mint, uint256 borrow0, uint256 borrow1)
        internal
        pure
        returns (RouterPlan.Plan memory p)
    {
        p = p.pull(WETH, 1e18);
        p = p.pull(USDG, 3_000e6);
        p = p.borrow(0, WETH, borrow0);
        p = p.borrow(0, USDG, borrow1);
        p = p.open(mint, WETH, USDG);
    }

    /// @dev 3x of 1 WETH + 3,000 USDG in a ±10% range: the liquidity, its exact amounts now, and both mint datas
    function _threeX()
        internal
        returns (bytes memory exact, bytes memory pushed, uint256 amount0, uint256 amount1, uint128 liquidity)
    {
        // WETH lenders for the WETH half of the loan
        deal(WETH, BOB, 100e18);
        vm.startPrank(BOB);
        IERC20(WETH).approve(d.v3.set.marketManager, type(uint256).max);
        TriptychMarketManager(d.v3.set.marketManager).supply(Currency.wrap(WETH), 100e18, BOB);
        vm.stopPrank();

        (uint160 sqrtPriceX96, int24 tick,,,,,) = IUniswapV3Pool(V3_POOL).slot0();
        (int24 lower, int24 upper) = (tick - 953, tick + 953);
        (uint160 a, uint160 b) = (TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper));
        // The most 1 WETH + 3,000 USDG make, times three
        liquidity = 3 * LiquidityAmounts.getLiquidityForAmounts(sqrtPriceX96, a, b, 1e18, 3_000e6);
        (amount0, amount1) = LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, a, b, liquidity);
        UniswapV3Adapter.MintData memory m = UniswapV3Adapter.MintData({
            token0: WETH, token1: USDG, fee: V3_FEE, tickLower: lower, tickUpper: upper, liquidity: liquidity
        });
        exact = abi.encode(m);
        m.liquidity = 0;
        pushed = abi.encode(m);
    }

    /// @dev OPEN_EXACT pays exactly what the liquidity takes: the wallet's part straight to the adapter, the rest
    ///      borrowed straight to it, nothing refunded, repaid or swept; what the wallet isn't asked for stays there
    function test_robinhood_v3OpenExact() public {
        (bytes memory exact,, uint256 amount0, uint256 amount1, uint128 liquidity) = _threeX();
        _fundAlice();
        RouterPlan.Plan memory p;
        p = p.openExact(exact, 1e18, 3_000e6, RouterPlan.ALL, RouterPlan.ALL);
        (uint256 gasUsed, uint256 id) = _gasOf(p);

        assertEq(ITriptychAdapterViews(d.v3.adapter).units(id), liquidity, "exactly the liquidity asked for");
        uint256 margin0 = 1e18 - IERC20(WETH).balanceOf(ALICE);
        uint256 margin1 = 3_000e6 - IERC20(USDG).balanceOf(ALICE);
        // Rounded up as the pool takes it: a wei over the rounded-down amounts at most
        assertApproxEqAbs(
            marketManager.debtOf(ALICE, id, Currency.wrap(WETH)),
            _withBorrowFee(amount0 - margin0),
            1,
            "WETH: margin + loan = the mint's"
        );
        assertApproxEqAbs(
            marketManager.debtOf(ALICE, id, Currency.wrap(USDG)),
            _withBorrowFee(amount1 - margin1),
            1,
            "USDG: margin + loan = the mint's"
        );
        assertGt(margin0, 0);
        assertGt(margin1, 0);
        assertTrue(margin0 == 1e18 || margin1 == 3_000e6, "the margin's binding token is all used");
        assertEq(IERC20(WETH).balanceOf(d.v3.adapter), 0, "nothing left in the adapter");
        assertEq(IERC20(USDG).balanceOf(d.v3.adapter), 0);
        assertEq(IERC20(WETH).balanceOf(address(d.v3.router)), 0, "or the router");
        assertEq(IERC20(USDG).balanceOf(address(d.v3.router)), 0);
        assertGt(positionManager.health(ALICE, id).healthWad, 1e18);
        emit log_named_uint("gas, exact open 3x (both borrowed), first open", gasUsed);
    }

    /// @dev Exact against pushed, each a steady-state open (the second on the deployment, everything cold again)
    function test_robinhood_v3OpenExact_vsPushed_steadyState() public {
        (bytes memory exact, bytes memory pushed, uint256 amount0, uint256 amount1,) = _threeX();
        RouterPlan.Plan memory e;
        e = e.openExact(exact, 1e18, 3_000e6, RouterPlan.ALL, RouterPlan.ALL);
        // The push flow borrows what the frontend computed, a little over (here 1%), the overshoot swept back
        RouterPlan.Plan memory q = _pushPlan(pushed, (amount0 - 1e18) * 101 / 100, (amount1 - 3_000e6) * 101 / 100);

        _fundAlice();
        _gasOf(e);
        _fundAlice();
        _coolEverything();
        (uint256 exactGas,) = _gasOf(e);
        _fundAlice();
        _coolEverything();
        (uint256 pushedGas,) = _gasOf(q);
        emit log_named_uint("gas, exact open 3x, steady state", exactGas);
        emit log_named_uint("gas, pushed open 3x, steady state", pushedGas);
        assertLt(exactGas, pushedGas);
    }

    /// @dev A loan over maxBorrow (the price moved against the user) reverts; the margin caps what the wallet gives
    function test_robinhood_v3OpenExact_maxBorrow() public {
        (bytes memory exact,, uint256 amount0,,) = _threeX();
        _fundAlice();
        RouterPlan.Plan memory p;
        p = p.openExact(exact, 1e18, 3_000e6, amount0 - 1e18 - 1, RouterPlan.ALL);
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(
                ITriptychRouter.ExcessiveInput.selector, WETH, amount0 - 1e18 + 1, amount0 - 1e18 - 1
            )
        );
        d.v3.router.execute(p.actions, p.params, block.timestamp, false);
    }

    /// @dev Without an exact liquidity, OPEN_EXACT reverts (it would have nothing to size)
    function test_robinhood_v3OpenExact_needsLiquidity() public {
        (, bytes memory pushed,,,) = _threeX();
        _fundAlice();
        RouterPlan.Plan memory p;
        p = p.openExact(pushed, 1e18, 3_000e6, 0, 0);
        vm.prank(ALICE);
        vm.expectRevert(ITriptychAdapter.NoExactDeposit.selector);
        d.v3.router.execute(p.actions, p.params, block.timestamp, false);
    }

    function test_robinhood_v3LeveragedOpen() public {
        uint256 id = _openV3();

        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(USDG)), 6_006e6, "the script's 0.10% opening fee");
        HealthResult memory h = positionManager.health(ALICE, id);
        assertGt(h.healthWad, 1e18);
        assertGt(h.collateralUsdWad, 10_000e18, "margin + borrowed, in the pool");
        assertEq(IERC20(USDG).balanceOf(address(d.v3.router)), 0);
        assertEq(IERC20(WETH).balanceOf(address(d.v3.router)), 0);
    }

    /// @dev The app's plan for a deposit with no borrow and no swap: pull, open, and nothing after (no INCREASE, which
    ///      only moved the mint's leftovers router → adapter → router). What didn't fit the range is swept back.
    function test_robinhood_v3OpenWithoutBorrowNeedsNoIncrease() public {
        (, int24 tick,,,,,) = IUniswapV3Pool(V3_POOL).slot0();
        bytes memory mint = abi.encode(
            UniswapV3Adapter.MintData({
                token0: WETH, token1: USDG, fee: V3_FEE, tickLower: tick - 953, tickUpper: tick + 953, liquidity: 0
            })
        );
        RouterPlan.Plan memory p;
        p = p.pull(WETH, 1e18);
        p = p.pull(USDG, 3_000e6);
        p = p.open(mint, WETH, USDG);

        deal(WETH, ALICE, 1e18);
        deal(USDG, ALICE, 3_000e6);
        _approveRouter(ALICE);
        vm.prank(ALICE);
        uint256 id = d.v3.router.execute(p.actions, p.params, block.timestamp, false);

        assertGt(positionManager.balanceOf(ALICE, id), 0);
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(USDG)), 0);
        // 1 WETH and 3,000 USDG aren't the ±10% range's ratio at ETH ≈ $2,700: one side is left, and comes back
        uint256 back0 = IERC20(WETH).balanceOf(ALICE);
        uint256 back1 = IERC20(USDG).balanceOf(ALICE);
        assertTrue(back0 > 0 || back1 > 0, "the leftover is returned");
        assertLt(back0, 1e18);
        assertLt(back1, 3_000e6);
        assertEq(IERC20(WETH).balanceOf(address(d.v3.router)), 0);
        assertEq(IERC20(USDG).balanceOf(address(d.v3.router)), 0);
        assertEq(IERC20(WETH).balanceOf(d.v3.adapter), 0);
        assertEq(IERC20(USDG).balanceOf(d.v3.adapter), 0);
    }

    /// @notice The v4 adapter takes the live ETH/USDG pool, whose hook only sets the fee (it has no liquidity
    ///         permission), and a hookless native-ETH pool, started here at its price, takes a leveraged open
    function test_robinhood_v4NativeEthPoolWithAndWithoutHook() public {
        PoolKey memory hooked = PoolKey({
            currency0: V4Currency.wrap(address(0)),
            currency1: V4Currency.wrap(USDG),
            fee: V4_DYNAMIC_FEE,
            tickSpacing: V4_SPACING,
            hooks: IHooks(V4_HOOK)
        });
        UniswapV4Adapter v4Adapter = UniswapV4Adapter(payable(d.v4.adapter));
        (uint160 sqrtPrice,,,) = IStateView(d.config.v4StateView).getSlot0(PoolId.wrap(keccak256(abi.encode(hooked))));
        int24 tick = TickMath.getTickAtSqrtPrice(sqrtPrice);
        int24 tickLower = _floor(tick - 953, V4_SPACING);
        int24 tickUpper = _floor(tick + 953, V4_SPACING) + V4_SPACING;

        assertEq(uint160(V4_HOOK) & v4Adapter.LIQUIDITY_FLAGS(), 0, "the live hook has a liquidity permission");
        deal(WETH, BOB, 1e18);
        deal(USDG, BOB, 3_000e6);
        vm.startPrank(BOB);
        IERC20(WETH).transfer(address(v4Adapter), 1e18);
        IERC20(USDG).transfer(address(v4Adapter), 3_000e6);
        (, uint256 hookedUnits,,,,) = TriptychPositionManager(d.v4.set.positionManager)
            .open(d.v4.adapter, BOB, BOB, _v4Mint(hooked, tickLower, tickUpper));
        vm.stopPrank();
        assertGt(hookedUnits, 0, "opened in the hooked pool");

        PoolKey memory key = PoolKey({
            currency0: V4Currency.wrap(address(0)),
            currency1: V4Currency.wrap(USDG),
            fee: 500,
            tickSpacing: V4_SPACING,
            hooks: IHooks(address(0))
        });
        (uint160 existing,,,) = IStateView(d.config.v4StateView).getSlot0(PoolId.wrap(keccak256(abi.encode(key))));
        if (existing == 0) v4Adapter.poolManager().initialize(key, sqrtPrice);
        bytes memory mint = _v4Mint(key, tickLower, tickUpper);
        // Liquidity for the swap: Carol opens a position of her own first, without borrowing
        deal(WETH, CAROL, 5e18);
        deal(USDG, CAROL, 15_000e6);
        vm.startPrank(CAROL);
        IERC20(WETH).transfer(address(v4Adapter), 5e18);
        IERC20(USDG).transfer(address(v4Adapter), 15_000e6);
        TriptychPositionManager(d.v4.set.positionManager).open(d.v4.adapter, CAROL, CAROL, mint);
        vm.stopPrank();
        _v4LeveragedOpen(mint, key);
    }

    /// @notice A position opened through the Core v4 adapter in Fables' live ETH/USDG pool earns the pool's swap fees
    ///         like any other liquidity there: the hook only sets the fee (beforeSwap, no deltas), so a swap's whole
    ///         fee is the pool's fee growth and the position gets its share of it by liquidity, with no cut
    function test_robinhood_v4FablesPoolPaysAPlainPositionItsShareOfTheFees() public {
        PoolKey memory hooked = PoolKey({
            currency0: V4Currency.wrap(address(0)),
            currency1: V4Currency.wrap(USDG),
            fee: V4_DYNAMIC_FEE,
            tickSpacing: V4_SPACING,
            hooks: IHooks(V4_HOOK)
        });
        PoolId poolId = PoolId.wrap(keccak256(abi.encode(hooked)));
        IStateView stateView = IStateView(d.config.v4StateView);
        UniswapV4Adapter v4Adapter = UniswapV4Adapter(payable(d.v4.adapter));
        (uint160 sqrtPrice,,,) = stateView.getSlot0(poolId);
        int24 tick = TickMath.getTickAtSqrtPrice(sqrtPrice);
        bytes memory mint = _v4Mint(hooked, _floor(tick - 953, V4_SPACING), _floor(tick + 953, V4_SPACING) + V4_SPACING);

        deal(WETH, BOB, 1e18);
        deal(USDG, BOB, 3_000e6);
        vm.startPrank(BOB);
        IERC20(WETH).transfer(address(v4Adapter), 1e18);
        IERC20(USDG).transfer(address(v4Adapter), 3_000e6);
        (uint256 bobId,,,,,) = TriptychPositionManager(d.v4.set.positionManager).open(d.v4.adapter, BOB, BOB, mint);
        vm.stopPrank();
        uint256 bobLiquidity = v4Adapter.shape(bobId).liquidity;

        // Alice's open sells 1,500 USDG for WETH in this pool
        (, uint256 growthBefore) = stateView.getFeeGrowthGlobals(poolId);
        _v4LeveragedOpen(mint, hooked);
        (, uint256 growthAfter) = stateView.getFeeGrowthGlobals(poolId);

        (uint256 fee0, uint256 fee1) = ITriptychAdapterViews(d.v4.adapter).feesOwed(BOB, bobId);
        assertEq(fee0, 0, "the swap paid its fee in USDG");
        assertGt(fee1, 0, "the swap paid Bob");
        uint256 poolGrowth = (growthAfter - growthBefore) * bobLiquidity >> 128;
        assertApproxEqAbs(fee1, poolGrowth, 1, "the pool's fee growth on his liquidity, nothing taken");
    }

    /// @dev OPEN_EXACT on v4, native ETH: the ETH sent is the router's balance it pays from first (the rest comes
    ///      back as ETH), the wallet's USDG next, the USDG loan last; the adapter mints exactly that liquidity
    /// @dev A hookless native ETH/USDG 0.05% v4 pool at the v3 pool's price, and a ±10% range
    function _hooklessV4() internal returns (PoolKey memory key, uint160 sqrtPrice, int24 tickLower, int24 tickUpper) {
        UniswapV4Adapter v4Adapter = UniswapV4Adapter(payable(d.v4.adapter));
        key = PoolKey({
            currency0: V4Currency.wrap(address(0)),
            currency1: V4Currency.wrap(USDG),
            fee: 500,
            tickSpacing: V4_SPACING,
            hooks: IHooks(address(0))
        });
        (sqrtPrice,,,) = IStateView(d.config.v4StateView).getSlot0(PoolId.wrap(keccak256(abi.encode(key))));
        if (sqrtPrice == 0) {
            (, int24 t,,,,,) = IUniswapV3Pool(V3_POOL).slot0();
            sqrtPrice = TickMath.getSqrtPriceAtTick(t);
            v4Adapter.poolManager().initialize(key, sqrtPrice);
        }
        int24 tick = TickMath.getTickAtSqrtPrice(sqrtPrice);
        tickLower = _floor(tick - 953, V4_SPACING);
        tickUpper = _floor(tick + 953, V4_SPACING) + V4_SPACING;
    }

    function test_robinhood_v4OpenExactNativeEth() public {
        (PoolKey memory key, uint160 sqrtPrice, int24 tickLower, int24 tickUpper) = _hooklessV4();
        (uint160 a, uint160 b) = (TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper));
        // As much as 0.99 ETH makes: the USDG side is bought with 1,000 USDG of margin and a loan
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(sqrtPrice, a, b, 0.99e18, 1e18);
        (uint256 amount0, uint256 amount1) = LiquidityAmounts.getAmountsForLiquidity(sqrtPrice, a, b, liquidity);
        bytes memory mint = abi.encode(
            UniswapV4Adapter.MintData({poolKey: key, tickLower: tickLower, tickUpper: tickUpper, liquidity: liquidity})
        );
        RouterPlan.Plan memory p;
        p = p.openExact(mint, 0, 1_000e6, 0, RouterPlan.ALL);

        vm.deal(ALICE, 1 ether);
        deal(USDG, ALICE, 1_000e6);
        _approveRouter(ALICE, d.v4);
        vm.prank(ALICE);
        uint256 id = d.v4.router.execute{value: 1 ether}(p.actions, p.params, block.timestamp, true);

        TriptychMarketManager v4MarketManager = TriptychMarketManager(d.v4.set.marketManager);
        assertEq(ITriptychAdapterViews(d.v4.adapter).units(id), liquidity, "exactly the liquidity asked for");
        assertApproxEqAbs(ALICE.balance, 1e18 - amount0, 1, "the ETH not taken comes back as ETH");
        assertEq(IERC20(USDG).balanceOf(ALICE), 0, "the wallet's USDG goes first");
        assertApproxEqAbs(
            v4MarketManager.debtOf(ALICE, id, Currency.wrap(USDG)),
            _withBorrowFee(amount1 - 1_000e6),
            1,
            "then the loan"
        );
        assertEq(IERC20(WETH).balanceOf(d.v4.adapter), 0, "nothing left in the adapter");
        assertEq(IERC20(USDG).balanceOf(d.v4.adapter), 0);
        assertEq(d.v4.adapter.balance, 0);
        assertEq(IERC20(WETH).balanceOf(address(d.v4.router)), 0, "or the router");
        assertEq(IERC20(USDG).balanceOf(address(d.v4.router)), 0);
        assertGt(TriptychPositionManager(d.v4.set.positionManager).health(ALICE, id).healthWad, 1e18);
    }

    /// @dev An exact mint sent less than it takes is never paid from the fees the v4 adapter holds for others
    function test_robinhood_v4ExactMintNeverSpendsHeldFees() public {
        (PoolKey memory key, uint160 sqrtPrice, int24 tickLower, int24 tickUpper) = _hooklessV4();
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPrice, TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), 1e18, 1e18
        );
        bytes memory mint = abi.encode(
            UniswapV4Adapter.MintData({poolKey: key, tickLower: tickLower, tickUpper: tickUpper, liquidity: liquidity})
        );
        // Fees held for other positions: 10 WETH and 50,000 USDG, enough to pay the whole mint
        address adapter = d.v4.adapter;
        deal(WETH, adapter, 10e18);
        deal(USDG, adapter, 50_000e6);
        stdstore.target(adapter).sig("held(address)").with_key(WETH).checked_write(uint256(10e18));
        stdstore.target(adapter).sig("held(address)").with_key(USDG).checked_write(uint256(50_000e6));

        vm.prank(ALICE);
        vm.expectRevert(ITriptychAdapter.Underfunded.selector);
        TriptychPositionManager(d.v4.set.positionManager).open(d.v4.adapter, ALICE, ALICE, mint);
    }

    function _v4Mint(PoolKey memory key, int24 tickLower, int24 tickUpper) internal pure returns (bytes memory) {
        return
            abi.encode(
                UniswapV4Adapter.MintData({poolKey: key, tickLower: tickLower, tickUpper: tickUpper, liquidity: 0})
            );
    }

    function _v4LeveragedOpen(bytes memory mint, PoolKey memory key) internal {
        // Through the v4 deployment's own router: 1 ETH of margin sent as native ETH (the router wraps it), plus 3,000
        // USDG; borrow 3,000 USDG from the v4 lenders, half to WETH, swapped in the same v4 pool by its router
        PoolKey[] memory route = new PoolKey[](1);
        route[0] = key;
        RouterPlan.Plan memory p;
        p = p.pull(USDG, 3_000e6);
        p = p.open(mint, WETH, USDG);
        p = p.borrow(0, USDG, 3_000e6);
        p = p.swap(USDG, WETH, 1_500e6, 0, abi.encode(route));
        p = p.increase(0, RouterPlan.ALL, RouterPlan.ALL, 0, 0);

        vm.deal(ALICE, 1 ether);
        deal(USDG, ALICE, 3_000e6);
        _approveRouter(ALICE, d.v4);
        vm.prank(ALICE);
        uint256 id = d.v4.router.execute{value: 1 ether}(p.actions, p.params, block.timestamp, false);

        TriptychPositionManager v4PositionManager = TriptychPositionManager(d.v4.set.positionManager);
        assertEq(v4PositionManager.adapterOf(id), d.v4.adapter);
        assertGt(UniswapV4Adapter(payable(d.v4.adapter)).shape(id).liquidity, 0, "held by the v4 adapter");
        assertGt(v4PositionManager.health(ALICE, id).healthWad, 1e18);
        assertGt(v4PositionManager.health(ALICE, id).collateralUsdWad, 7_000e18);
        assertEq(
            TriptychMarketManager(d.v4.set.marketManager).debtOf(ALICE, id, Currency.wrap(USDG)),
            _withBorrowFee(3_000e6),
            "borrowed from the Core lenders"
        );
    }

    /// @notice In the Core set an account holds units of both adapters' positions under one position manager. An adapter
    ///         asked for the fees of the other adapter's position pays nothing: it keeps no record of that id, so it
    ///         reverts or books zero. The core doesn't check this (an adapter's own calls are its own); every adapter
    ///         joining Core must pass this test
    function test_robinhood_anAdapterPaysNothingForAnotherAdaptersPosition() public {
        uint256 v3Id = _openV3();
        (PoolKey memory key,, int24 tickLower, int24 tickUpper) = _hooklessV4();
        deal(WETH, ALICE, 1e18);
        deal(USDG, ALICE, 3_000e6);
        vm.startPrank(ALICE);
        IERC20(WETH).transfer(d.v4.adapter, 1e18);
        IERC20(USDG).transfer(d.v4.adapter, 3_000e6);
        (uint256 v4Id,,,,,) = positionManager.open(d.v4.adapter, ALICE, ALICE, _v4Mint(key, tickLower, tickUpper));
        vm.stopPrank();
        assertEq(positionManager.adapterOf(v3Id), d.v3.adapter);
        assertEq(positionManager.adapterOf(v4Id), d.v4.adapter);
        assertGt(positionManager.balanceOf(ALICE, v3Id), 0);
        assertGt(positionManager.balanceOf(ALICE, v4Id), 0);

        _paysNothing(d.v4.adapter, v3Id);
        _paysNothing(d.v3.adapter, v4Id);
    }

    function _paysNothing(address wrongAdapter, uint256 id) internal {
        (uint256 weth, uint256 usdg, uint256 eth) =
            (IERC20(WETH).balanceOf(ALICE), IERC20(USDG).balanceOf(ALICE), ALICE.balance);
        vm.prank(ALICE);
        try ITriptychAdapter(wrongAdapter).collectFees(ALICE, id, ALICE) returns (uint256 fee0, uint256 fee1) {
            assertEq(fee0, 0, "fees paid for another adapter's position");
            assertEq(fee1, 0, "fees paid for another adapter's position");
        } catch {}
        assertEq(IERC20(WETH).balanceOf(ALICE), weth);
        assertEq(IERC20(USDG).balanceOf(ALICE), usdg);
        assertEq(ALICE.balance, eth);
    }

    function test_robinhood_flashLiquidationNeedsNoCapital() public {
        uint256 id = _openV3();
        uint256 debt = marketManager.debtOf(ALICE, id, Currency.wrap(USDG));

        // ETH falls 45% on the oracle (the pool keeps its price, so the liquidator sells above the oracle)
        (uint80 round, int256 answer,,,) = AggregatorV3Interface(ETH_USD).latestRoundData();
        vm.mockCall(
            ETH_USD,
            abi.encodeWithSelector(AggregatorV3Interface.latestRoundData.selector),
            abi.encode(round, answer * 55 / 100, block.timestamp, block.timestamp, round)
        );
        assertTrue(positionManager.health(ALICE, id).minSurplusUsdWad < 0);

        // The swap calldata needs the WETH amount; a bot learns it by simulating. Here: the same liquidation paid with
        // capital (identical amounts), measured in a snapshot
        _approveRouter(CAROL);
        uint256 snapshot = vm.snapshotState();
        deal(USDG, CAROL, debt);
        RouterPlan.Plan memory probe;
        probe = probe.pull(USDG, debt);
        probe = probe.liquidate(ALICE, id, USDG, RouterPlan.ALL);
        probe = probe.redeem(id, RouterPlan.ALL, 0, 0);
        vm.prank(CAROL);
        d.v3.router.execute(probe.actions, probe.params, block.timestamp, false);
        uint256 wethOut = IERC20(WETH).balanceOf(CAROL);
        vm.revertToState(snapshot);
        assertGt(wethOut, 0);

        // Carol owns nothing: seize, redeem the units, sell the WETH, and the proceeds repay when the lock ends
        RouterPlan.Plan memory p;
        p = p.liquidate(ALICE, id, USDG, RouterPlan.ALL);
        p = p.redeem(id, RouterPlan.ALL, 0, 0);
        p = p.swap(WETH, USDG, wethOut, 0, _route(WETH, USDG));
        vm.prank(CAROL);
        d.v3.router.execute(p.actions, p.params, block.timestamp, false);

        assertLt(marketManager.debtOf(ALICE, id, Currency.wrap(USDG)), debt, "debt repaid");
        assertGt(IERC20(USDG).balanceOf(CAROL), 0, "profit from no capital");
        assertEq(positionManager.balanceOf(CAROL, id), 0);
        assertEq(IERC20(USDG).balanceOf(address(d.v3.router)), 0, "router holds nothing");
    }

    /*  ================================================
                     Additional flow gas
        ================================================  */

    /// @dev Steady-state close via router: repay from wallet + full redeem, and flash close (redeem + swapForDebt + repay)
    function test_robinhood_v3Gas_close() public {
        _fundAlice();
        (, uint256 id) = _gasOf(_oneMintPlan());
        uint256 debt = marketManager.debtOf(ALICE, id, Currency.wrap(USDG));
        // Warm the router's one-time max approval to market manager (steady state)
        vm.prank(address(d.v3.router));
        IERC20(USDG).approve(address(marketManager), type(uint256).max);

        // 1) Repay + redeem (no swap): wallet pays debt, redeems all units
        uint256 snap = vm.snapshotState();
        deal(USDG, ALICE, debt + 100e6);
        RouterPlan.Plan memory directClose;
        directClose = directClose.pull(USDG, debt);
        directClose = directClose.repay(id, USDG, RouterPlan.ALL);
        directClose = directClose.redeem(id, RouterPlan.ALL, 0, 0);
        _coolEverything();
        (uint256 repayRedeemGas,) = _gasOf(directClose);
        assertEq(positionManager.balanceOf(ALICE, id), 0);
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(USDG)), 0);
        emit log_named_uint("gas, close (repay + redeem, router), steady state", repayRedeemGas);

        // 2) Flash close (redeem + swapForDebt + repay, no wallet cash)
        vm.revertToState(snap);
        RouterPlan.Plan memory flashClose;
        flashClose = flashClose.redeem(id, RouterPlan.ALL, 0, 0);
        flashClose = flashClose.swapForDebt(id, USDG, WETH, RouterPlan.ALL, _route(WETH, USDG));
        flashClose = flashClose.repay(id, USDG, RouterPlan.ALL);
        _coolEverything();
        (uint256 flashCloseGas,) = _gasOf(flashClose);
        assertEq(positionManager.balanceOf(ALICE, id), 0);
        assertEq(marketManager.debtOf(ALICE, id, Currency.wrap(USDG)), 0);
        emit log_named_uint("gas, close (redeem + swapForDebt + repay), steady state", flashCloseGas);
    }

    /// @dev Steady-state increase liquidity through the router
    function test_robinhood_v3Gas_increaseLiquidity() public {
        _fundAlice();
        (, uint256 id) = _gasOf(_oneMintPlan());
        _fundAlice();
        RouterPlan.Plan memory p;
        p = p.increaseFromUser(id, 0.5e18, 1_500e6, 0, 0);
        _coolEverything();
        (uint256 gasUsed,) = _gasOf(p);
        emit log_named_uint("gas, increase liquidity (router), steady state", gasUsed);
    }

    /// @dev Token transfers of WETH and USDG in the last recorded call
    function _pairTransfers() internal returns (uint256 count) {
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            bool pairToken = logs[i].emitter == WETH || logs[i].emitter == USDG;
            if (pairToken && logs[i].topics[0] == keccak256("Transfer(address,address,uint256)")) ++count;
        }
    }

    /// @dev Adding both tokens to a position. IncreaseFromUser sends the amounts typed and the mint refunds what
    ///      didn't fit; IncreaseExact pulls what the mint takes at the pool's price in the block: one transfer per
    ///      token to the adapter, one to the pool, nothing back
    function test_robinhood_v3_increaseExactMovesOnlyWhatTheMintTakes() public {
        _fundAlice();
        (, uint256 id) = _gasOf(_oneMintPlan());
        _fundAlice();
        uint256 weth0 = IERC20(WETH).balanceOf(ALICE);
        uint256 usdg0 = IERC20(USDG).balanceOf(ALICE);
        (address token0,) = ITriptychAdapter(d.v3.adapter).tokens(id);
        (uint256 max0, uint256 max1) =
            token0 == WETH ? (uint256(0.5e18), uint256(1_500e6)) : (uint256(1_500e6), uint256(0.5e18));
        (uint256 q0, uint256 q1,) = ITriptychAdapterViews(d.v3.adapter).quoteIncrease(id, max0, max1);
        (uint256 wethIn, uint256 usdgIn) = token0 == WETH ? (q0, q1) : (q1, q0);
        assertTrue(q0 < max0 || q1 < max1, "one token is more than the range's ratio takes");

        uint256 snap = vm.snapshotState();
        RouterPlan.Plan memory fromUser;
        fromUser = fromUser.increaseFromUser(id, max0, max1, 0, 0);
        _coolEverything();
        vm.recordLogs();
        (uint256 fromUserGas,) = _gasOf(fromUser);
        uint256 fromUserTransfers = _pairTransfers();

        vm.revertToState(snap);
        RouterPlan.Plan memory exact;
        exact = exact.increaseExact(id, max0, max1, q0, q1);
        _coolEverything();
        vm.recordLogs();
        (uint256 exactGas,) = _gasOf(exact);

        assertEq(_pairTransfers(), 4, "wallet to adapter and adapter to pool, per token");
        assertGt(fromUserTransfers, 4, "the refund IncreaseFromUser needs");
        assertEq(weth0 - IERC20(WETH).balanceOf(ALICE), wethIn, "exactly the mint's WETH left the wallet");
        assertEq(usdg0 - IERC20(USDG).balanceOf(ALICE), usdgIn, "exactly the mint's USDG left the wallet");
        assertEq(IERC20(WETH).balanceOf(address(d.v3.router)), 0);
        assertEq(IERC20(USDG).balanceOf(address(d.v3.router)), 0);
        emit log_named_uint("token transfers, add both tokens (IncreaseFromUser)", fromUserTransfers);
        emit log_named_uint("gas, add both tokens (IncreaseFromUser), steady state", fromUserGas);
        emit log_named_uint("gas, add both tokens (IncreaseExact), steady state", exactGas);
    }

    /// @dev Steady-state collect fees (direct adapter call and via router) after real swap volume in the pool
    function test_robinhood_v3Gas_collectFees() public {
        _fundAlice();
        (, uint256 id) = _gasOf(_oneMintPlan());
        // Generate real swap fees in the WETH/USDG pool
        deal(USDG, CAROL, 50_000e6);
        vm.startPrank(CAROL);
        IERC20(USDG).approve(address(d.v3.router), type(uint256).max);
        IERC20(WETH).approve(address(d.v3.router), type(uint256).max);
        uint256 wethOut = d.v3.router.swap(USDG, WETH, 50_000e6, 0, _route(USDG, WETH));
        d.v3.router.swap(WETH, USDG, wethOut, 0, _route(WETH, USDG));
        vm.stopPrank();
        (uint256 f0, uint256 f1) = ITriptychAdapterViews(d.v3.adapter).feesOwed(ALICE, id);
        assertGt(f0 + f1, 0, "fees accrued");

        uint256 snap = vm.snapshotState();
        _coolEverything();
        vm.cool(d.factory.protocolReserves());
        vm.prank(ALICE);
        ITriptychAdapter(d.v3.adapter).collectFees(ALICE, id, ALICE);
        uint256 directGas = _netGas();
        emit log_named_uint("gas, collect fees (direct), steady state", directGas);

        vm.revertToState(snap);
        RouterPlan.Plan memory p;
        p = p.collectFees(id);
        _coolEverything();
        vm.cool(d.factory.protocolReserves());
        (uint256 routerGas,) = _gasOf(p);
        emit log_named_uint("gas, collect fees (router), steady state", routerGas);
    }

    /// @dev Steady-state partial repay directly on TriptychMarketManager
    function test_robinhood_v3Gas_partialRepay() public {
        _fundAlice();
        (, uint256 id) = _gasOf(_oneMintPlan());
        deal(USDG, ALICE, 4_000e6);
        vm.prank(ALICE);
        IERC20(USDG).approve(address(marketManager), type(uint256).max);
        // Warm up market manager's steady-state repayment path, then cool everything
        _coolEverything();
        vm.prank(ALICE);
        marketManager.repay(ALICE, id, Currency.wrap(USDG), 2_000e6);
        uint256 gasUsed = _netGas();
        emit log_named_uint("gas, partial repay (direct), steady state", gasUsed);
    }

    /// @dev Steady-state supply and withdraw directly on TriptychMarketManager (existing lender, non-zero balance)
    function test_robinhood_v3Gas_supplyAndWithdraw() public {
        deal(USDG, BOB, 50_000e6);
        _coolEverything();
        vm.prank(BOB);
        uint256 shares = marketManager.supply(Currency.wrap(USDG), 10_000e6, BOB);
        uint256 supplyGas = _netGas();
        emit log_named_uint("gas, supply (direct, steady state)", supplyGas);

        _coolEverything();
        vm.prank(BOB);
        marketManager.redeem(Currency.wrap(USDG), shares, BOB, BOB);
        uint256 withdrawGas = _netGas();
        emit log_named_uint("gas, withdraw (direct, steady state)", withdrawGas);
    }
}

interface IAggregatorV3Proxy {
    function aggregator() external view returns (address);
}
