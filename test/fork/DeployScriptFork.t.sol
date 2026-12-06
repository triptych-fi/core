// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {DeployTriptych} from "../../script/DeployTriptych.s.sol";
import {Timelocked} from "../../script/Timelocked.sol";
import {UniswapV3Adapter} from "../../src/adapters/UniswapV3Adapter.sol";
import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychAdapter} from "../../src/interfaces/ITriptychAdapter.sol";
import {ITriptychAdapterViews} from "../../src/interfaces/ITriptychAdapterViews.sol";
import {ITriptychAutomator} from "../../src/interfaces/ITriptychAutomator.sol";
import {ITriptychLens} from "../../src/interfaces/ITriptychLens.sol";
import {ITriptychPreviews} from "../../src/interfaces/ITriptychPreviews.sol";
import {TriptychRiskConfig} from "../../src/modules/TriptychRiskConfig.sol";
import {TriptychPreviews} from "../../src/periphery/TriptychPreviews.sol";
import {Currency} from "../../src/types/Currency.sol";
import {HealthResult} from "../../src/types/HealthResult.sol";
import {RouterPlan} from "../utils/RouterPlan.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IUniswapV3Pool} from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Test} from "forge-std/Test.sol";

interface ISwapRouter02 {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

/// @notice Runs the mainnet deploy script on a fork, then lends and opens a leveraged position against it.
///         Needs ETH_RPC_URL (read from .env); skipped without it.
contract DeployScriptForkTest is Test {
    uint256 constant FORK_BLOCK = 26_055_083;

    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant POOL = 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640; // USDC/WETH 0.05%
    address constant BOB = address(0xB0B);
    address constant ALICE = address(0xA11CE);
    address constant KEEPER = address(0x4EE9E4);
    address constant WHALE = address(0x3A1E);
    address constant SWAP_ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45;

    DeployTriptych.Deployed d;

    function setUp() public {
        string memory rpc = vm.envOr("ETH_RPC_URL", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc, FORK_BLOCK);

        d = new DeployTriptych().run();
    }

    function test_fork_scriptWiring() public view {
        assertEq(d.factory.oracle(), address(d.oracle));
        // The Core set: one position manager and one market manager for Uniswap v3 and v4, each through its own adapter
        TriptychPositionManager core = TriptychPositionManager(d.v3.set.positionManager);
        assertEq(d.factory.getDeploymentByName("Core").positionManager, address(core));
        assertEq(d.v4.set.positionManager, address(core));
        assertEq(d.v4.set.marketManager, d.v3.set.marketManager);
        assertFalse(d.factory.getDeploymentByName("Core").isolated);
        assertEq(core.adaptersLength(), 2);
        assertEq(core.adapterAt(d.v3.adapterIndex), d.v3.adapter);
        assertEq(core.adapterAt(d.v4.adapterIndex), d.v4.adapter);
        assertEq(ITriptychAdapter(d.v3.adapter).positionManager(), address(core));
        assertEq(ITriptychAdapter(d.v4.adapter).positionManager(), address(core));
        assertEq(d.v3.router.adapter(), d.v3.adapter);
        assertEq(d.v4.router.adapter(), d.v4.adapter);
        assertEq(address(TriptychMarketManager(d.v3.set.marketManager).positionManager()), d.v3.set.positionManager);
        assertEq(address(TriptychPositionManager(d.v3.set.positionManager).marketManager()), d.v3.set.marketManager);
        assertEq(address(d.v3.router.marketManager()), d.v3.set.marketManager);
        // The factory is the timelock's: delay 0 before launch, run by the deployer without TRIPTYCH_ADMIN, and roles
        // change only through the timelock
        assertEq(d.factory.admin(), address(d.timelock));
        assertEq(d.factory.pendingAdmin(), address(0));
        assertEq(d.timelock.getMinDelay(), 0);
        (, address deployer,) = vm.readCallers();
        assertTrue(d.timelock.hasRole(d.timelock.PROPOSER_ROLE(), deployer));
        assertTrue(d.timelock.hasRole(d.timelock.EXECUTOR_ROLE(), deployer));
        assertFalse(d.timelock.hasRole(d.timelock.DEFAULT_ADMIN_ROLE(), deployer));
    }

    /// @notice With TRIPTYCH_ADMIN set the factory is only offered: the admin accepts it through the timelock, which
    ///         proves it runs the timelock; until then the deployer is still the admin and can offer it again
    function test_fork_aSeparateAdminAcceptsTheFactory() public {
        address admin = address(0xAD);
        DeployTriptych.Deployed memory e = new DeployWithAdmin().deployWith(admin);
        (, address deployer,) = vm.readCallers();
        assertEq(e.factory.admin(), deployer);
        assertEq(e.factory.pendingAdmin(), address(e.timelock));
        assertTrue(e.timelock.hasRole(e.timelock.PROPOSER_ROLE(), admin));
        assertFalse(e.timelock.hasRole(e.timelock.PROPOSER_ROLE(), deployer));
        assertFalse(e.timelock.hasRole(e.timelock.EXECUTOR_ROLE(), deployer));

        vm.startPrank(admin);
        Timelocked.execute(e.timelock, address(e.factory), abi.encodeCall(e.factory.acceptAdmin, ()));
        vm.stopPrank();
        assertEq(e.factory.admin(), address(e.timelock));
        assertEq(e.factory.pendingAdmin(), address(0));

        TriptychRiskConfig risk = TriptychRiskConfig(d.factory.riskConfig());
        assertEq(risk.liquidationFeeWad(d.v3.adapter), 0.1e18);
        assertEq(risk.liquidationFeeWad(d.v4.adapter), 0.1e18);
    }

    function test_fork_lendAndOpenLeveraged() public {
        TriptychMarketManager marketManager = TriptychMarketManager(d.v3.set.marketManager);
        TriptychPositionManager positionManager = TriptychPositionManager(d.v3.set.positionManager);

        // What the Create Position panel shows before opening (oracle price, ideal swap)
        (, int24 tick,,,,,) = IUniswapV3Pool(POOL).slot0();
        ITriptychPreviews.OpenPreview memory preview = _preview((tick - 953) / 10 * 10, (tick + 953) / 10 * 10);
        assertTrue(preview.allowed);
        assertApproxEqRel(preview.leverageWad, 2.05e18, 0.01e18); // ($5,690 margin + $6,000 debt) / $5,690

        (uint256 id,,) = _lendAndOpen();

        assertApproxEqAbs(
            marketManager.debtOf(ALICE, id, Currency.wrap(USDC)), 6_006e6, 1, "6,000 borrowed and the 0.10% opening fee"
        );
        assertGt(positionManager.health(ALICE, id).healthWad, 1e18);

        ITriptychLens.PositionView memory v = d.v3.lens.getPosition(ALICE, id);
        assertEq(v.healthWad, positionManager.health(ALICE, id).healthWad, "lens = positionManager");
        assertEq(Currency.unwrap(v.liquidation.token), WETH);

        // The preview assumes an ideal swap into the range; this fixed 3,000 USDC swap leaves some tokens over,
        // which are refunded. Position + refunds = preview, less the pool fee and price impact
        uint256 refundedUsd = IERC20(USDC).balanceOf(ALICE) * d.oracle.priceUsd(Currency.wrap(USDC)) / 1e6
            + IERC20(WETH).balanceOf(ALICE) * d.oracle.priceUsd(Currency.wrap(WETH)) / 1e18;
        assertApproxEqRel(v.collateralUsdWad + refundedUsd, preview.collateralUsdWad, 0.005e18, "size + refunds");
        assertLe(v.collateralUsdWad, preview.collateralUsdWad);
        assertGe(v.liquidation.lowerWad, preview.liquidation.lowerWad, "less positionManager, higher liquidation price");
    }

    /// @notice A take-profit trigger closes the leveraged position: real redeem, real swap into USDC, full repay
    function test_fork_automatorClosesPosition() public {
        (uint256 id,,) = _lendAndOpen();
        TriptychPositionManager positionManager = TriptychPositionManager(d.v3.set.positionManager);

        // "Close when ETH >= X", with X just under the current price, so it is executable right away
        uint256 ethPrice = d.oracle.priceUsd(Currency.wrap(WETH));
        vm.startPrank(ALICE);
        positionManager.setOperator(address(d.v3.automator), true);
        uint256 orderId = d.v3.automator
            .placeOrder(
                ITriptychAutomator.Order({
                    owner: ALICE,
                    id: id,
                    kind: ITriptychAutomator.OrderType.RangeTrigger,
                    active: false,
                    priceToken: WETH,
                    lowerPriceWad: 0,
                    upperPriceWad: ethPrice * 99 / 100,
                    interval: 0,
                    lastExecuted: 0,
                    keeperFeeBps: 20,
                    maxSlippageBps: 100
                })
            );
        vm.stopPrank();
        assertTrue(d.v3.automator.canExecute(orderId));

        HealthResult memory h = positionManager.health(ALICE, id);
        uint256 equityUsd = h.collateralUsdWad - h.debtUsdWad;
        uint256 aliceUsdc = IERC20(USDC).balanceOf(ALICE);
        uint256 aliceWeth = IERC20(WETH).balanceOf(ALICE);

        // The keeper sells 1 WETH of the redeemed tokens for USDC, enough to cover the 6,000 USDC debt
        ITriptychAutomator.SwapParam[] memory swaps = new ITriptychAutomator.SwapParam[](1);
        swaps[0] = ITriptychAutomator.SwapParam({
            tokenIn: WETH, tokenOut: USDC, amountIn: 1e18, route: abi.encodePacked(WETH, uint24(500), USDC)
        });
        vm.prank(KEEPER);
        d.v3.automator.execute(orderId, swaps);

        assertFalse(TriptychMarketManager(d.v3.set.marketManager).hasDebt(ALICE, id), "debt repaid");
        assertEq(positionManager.balanceOf(ALICE, id), 0, "position closed");

        // Alice + keeper got the equity, less the pool fee and price impact of the swap
        uint256 receivedUsd = (IERC20(USDC).balanceOf(ALICE) - aliceUsdc + IERC20(USDC).balanceOf(KEEPER)) * 1e12
            + (IERC20(WETH).balanceOf(ALICE) - aliceWeth + IERC20(WETH).balanceOf(KEEPER)) * ethPrice / 1e18;
        assertApproxEqRel(receivedUsd, equityUsd, 0.005e18);
        assertGt(IERC20(USDC).balanceOf(KEEPER), 0, "keeper paid");
    }

    /// @notice Auto-compound after real trading volume through Alice's range
    function test_fork_automatorCompoundsRealFees() public {
        (uint256 id,,) = _lendAndOpen();
        TriptychPositionManager positionManager = TriptychPositionManager(d.v3.set.positionManager);

        vm.startPrank(ALICE);
        positionManager.setOperator(address(d.v3.automator), true);
        uint256 orderId = d.v3.automator
            .placeOrder(
                ITriptychAutomator.Order({
                    owner: ALICE,
                    id: id,
                    kind: ITriptychAutomator.OrderType.AutoCompound,
                    active: false,
                    priceToken: address(0),
                    lowerPriceWad: 0,
                    upperPriceWad: 0,
                    interval: 1 days,
                    lastExecuted: 0,
                    keeperFeeBps: 500,
                    maxSlippageBps: 200 // the owner accepts the pool within 2% of the oracle
                })
            );
        vm.stopPrank();

        // A whale trades back and forth through the pool
        deal(USDC, WHALE, 20_000_000e6);
        vm.startPrank(WHALE);
        IERC20(USDC).approve(SWAP_ROUTER, type(uint256).max);
        IERC20(WETH).approve(SWAP_ROUTER, type(uint256).max);
        for (uint256 i; i < 3; ++i) {
            uint256 out = ISwapRouter02(SWAP_ROUTER)
                .exactInputSingle(ISwapRouter02.ExactInputSingleParams(USDC, WETH, 500, WHALE, 5_000_000e6, 0, 0));
            ISwapRouter02(SWAP_ROUTER)
                .exactInputSingle(ISwapRouter02.ExactInputSingleParams(WETH, USDC, 500, WHALE, out, 0, 0));
        }
        vm.stopPrank();

        (uint256 fee0, uint256 fee1) = ITriptychAdapterViews(d.v3.adapter).feesOwed(ALICE, id);
        assertGt(fee0 + fee1, 0);
        assertTrue(d.v3.automator.canExecute(orderId));

        uint256 unitsBefore = positionManager.balanceOf(ALICE, id);
        vm.prank(KEEPER);
        d.v3.automator.execute(orderId, new ITriptychAutomator.SwapParam[](0));

        assertGt(positionManager.balanceOf(ALICE, id), unitsBefore, "fees became liquidity");
        assertApproxEqAbs(IERC20(USDC).balanceOf(KEEPER), fee0 * 500 / 10_000, 1);
        assertApproxEqAbs(IERC20(WETH).balanceOf(KEEPER), fee1 * 500 / 10_000, 1);
        assertFalse(d.v3.automator.canExecute(orderId), "interval");
    }

    /// @notice The lens's swap quote sizes the leverage swap so almost nothing is refunded (a fixed 3,000 USDC swap
    ///         left ~3% of the size unused)
    function test_fork_swapForRangeLeavesNothingUnused() public {
        (uint160 sqrtPrice, int24 tick,,,,,) = IUniswapV3Pool(POOL).slot0();
        int24 tickLower = (tick - 953) / 10 * 10;
        int24 tickUpper = (tick + 953) / 10 * 10;

        // Everything that goes in: 3,000 USDC margin + 6,000 USDC borrowed (token0), 1 WETH (token1)
        ITriptychPreviews.SwapQuote memory q = new TriptychPreviews(d.v3.adapter)
            .swapForRange(
                Currency.wrap(USDC),
                Currency.wrap(WETH),
                TickMath.getSqrtPriceAtTick(tickLower),
                TickMath.getSqrtPriceAtTick(tickUpper),
                9_000e6,
                1e18,
                sqrtPrice, // the pool's price, where the swap runs
                0.0005e18
            );
        assertTrue(q.zeroForOne, "too much USDC: sell USDC for WETH");

        (uint256 id,,) = _lendAndOpenSwapping(q.amountIn);

        uint256 sizeUsd = TriptychPositionManager(d.v3.set.positionManager).health(ALICE, id).collateralUsdWad;
        uint256 refundedUsd = IERC20(USDC).balanceOf(ALICE) * d.oracle.priceUsd(Currency.wrap(USDC)) / 1e6
            + IERC20(WETH).balanceOf(ALICE) * d.oracle.priceUsd(Currency.wrap(WETH)) / 1e18;
        assertLt(refundedUsd, sizeUsd / 1000, "under 0.1% of the size left over");
    }

    /// @dev Bob lends 1M USDC; Alice deposits 3,000 USDC + 1 WETH in a ±10% range, borrows 6,000 USDC and swaps
    ///      half of it into WETH, in one transaction
    function _lendAndOpen() internal returns (uint256 id, int24 tickLower, int24 tickUpper) {
        return _lendAndOpenSwapping(3_000e6);
    }

    /// @dev _lendAndOpen with `usdcToSwap` of the USDC (margin + borrowed) swapped into WETH
    function _lendAndOpenSwapping(uint256 usdcToSwap) internal returns (uint256 id, int24 tickLower, int24 tickUpper) {
        TriptychMarketManager marketManager = TriptychMarketManager(d.v3.set.marketManager);
        TriptychPositionManager positionManager = TriptychPositionManager(d.v3.set.positionManager);

        // Bob lends 1M USDC
        deal(USDC, BOB, 1_000_000e6);
        vm.startPrank(BOB);
        IERC20(USDC).approve(address(marketManager), type(uint256).max);
        marketManager.supply(Currency.wrap(USDC), 1_000_000e6, BOB);
        vm.stopPrank();

        // Alice deposits 3,000 USDC + 1 WETH in a ±10% range, borrows 6,000 USDC and swaps half into WETH
        (, int24 tick,,,,,) = IUniswapV3Pool(POOL).slot0();
        tickLower = (tick - 953) / 10 * 10;
        tickUpper = (tick + 953) / 10 * 10;
        bytes memory mintData = abi.encode(
            UniswapV3Adapter.MintData({
                token0: USDC, token1: WETH, fee: 500, tickLower: tickLower, tickUpper: tickUpper, liquidity: 0
            })
        );
        bytes memory swapData = abi.encodePacked(USDC, uint24(500), WETH);
        RouterPlan.Plan memory p;
        p = RouterPlan.pull(p, USDC, 3_000e6);
        p = RouterPlan.pull(p, WETH, 1e18);
        p = RouterPlan.open(p, mintData, USDC, WETH);
        p = RouterPlan.borrow(p, 0, USDC, 6_000e6);
        p = RouterPlan.swap(p, USDC, WETH, usdcToSwap, 0, swapData);
        p = RouterPlan.increase(p, 0, RouterPlan.ALL, RouterPlan.ALL, 0, 0);

        deal(USDC, ALICE, 3_000e6);
        deal(WETH, ALICE, 1e18);
        vm.startPrank(ALICE);
        IERC20(USDC).approve(address(d.v3.router), type(uint256).max);
        IERC20(WETH).approve(address(d.v3.router), type(uint256).max);
        positionManager.setOperator(address(d.v3.router), true);
        id = d.v3.router.execute(p.actions, p.params, block.timestamp, false);
        vm.stopPrank();
    }

    function _preview(int24 tickLower, int24 tickUpper) internal returns (ITriptychPreviews.OpenPreview memory) {
        Currency[] memory assets = new Currency[](1);
        uint256[] memory amounts = new uint256[](1);
        (assets[0], amounts[0]) = (Currency.wrap(USDC), 6_000e6);
        return new TriptychPreviews(d.v3.adapter)
            .previewOpen(
                ITriptychPreviews.OpenParams({
                    token0: Currency.wrap(USDC),
                    token1: Currency.wrap(WETH),
                    sqrtPaX96: TickMath.getSqrtPriceAtTick(tickLower),
                    sqrtPbX96: TickMath.getSqrtPriceAtTick(tickUpper),
                    deposit0: 3_000e6,
                    deposit1: 1e18,
                    borrowAssets: assets,
                    borrowAmounts: amounts,
                    swap: true
                })
            );
    }
}

/// @dev The deploy script with TRIPTYCH_ADMIN set, without touching the environment other tests read
contract DeployWithAdmin is DeployTriptych {
    function deployWith(address admin) external returns (Deployed memory) {
        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        _deploy(chainConfig(block.chainid), deployer, admin, deployer);
        vm.stopBroadcast();
        return _d;
    }
}
