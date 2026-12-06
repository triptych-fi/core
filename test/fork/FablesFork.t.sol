// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {DeployTriptych} from "../../script/DeployTriptych.s.sol";
import {FablesAdapter} from "../../src/adapters/FablesAdapter.sol";
import {PositionAccount} from "../../src/adapters/PositionAccount.sol";
import {UniswapV4Adapter} from "../../src/adapters/UniswapV4Adapter.sol";
import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychAdapter} from "../../src/interfaces/ITriptychAdapter.sol";
import {ITriptychAdapterViews} from "../../src/interfaces/ITriptychAdapterViews.sol";
import {Shape} from "../../src/interfaces/ITriptychRangeAdapter.sol";
import {ITriptychRouter} from "../../src/interfaces/ITriptychRouter.sol";
import {IFablesLedger, IFablesLedgerV2} from "../../src/interfaces/external/IFables.sol";
import {TriptychFactory} from "../../src/modules/TriptychFactory.sol";
import {TriptychOracle} from "../../src/modules/TriptychOracle.sol";
import {TriptychRiskConfig} from "../../src/modules/TriptychRiskConfig.sol";
import {TriptychFablesRouter} from "../../src/periphery/routers/TriptychFablesRouter.sol";
import {Currency} from "../../src/types/Currency.sol";
import {RewardsAdapterSuite} from "../utils/AdapterSuite.sol";
import {lockLiquidator} from "../utils/LockLiquidator.sol";
import {RouterPlan} from "../utils/RouterPlan.sol";
import {UsdPrices} from "../utils/UsdPrices.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency as V4Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LibClone} from "solady/utils/LibClone.sol";

/// @dev Exact-input swaps straight against the PoolManager, native ETH included. Test-only volume generator
contract FablesSwapper {
    IPoolManager immutable pm;

    constructor(IPoolManager pm_) {
        pm = pm_;
    }

    receive() external payable {}

    function swap(PoolKey memory key, bool zeroForOne, uint256 amountIn) external {
        pm.unlock(abi.encode(key, zeroForOne, amountIn));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (PoolKey memory key, bool zeroForOne, uint256 amountIn) = abi.decode(data, (PoolKey, bool, uint256));
        uint160 limit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        BalanceDelta delta = pm.swap(key, SwapParams(zeroForOne, -int256(amountIn), limit), "");
        (V4Currency paid, V4Currency got) = zeroForOne ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        int128 out = zeroForOne ? delta.amount1() : delta.amount0();
        if (paid.isAddressZero()) {
            pm.settle{value: amountIn}();
        } else {
            pm.sync(paid);
            IERC20(V4Currency.unwrap(paid)).transfer(address(pm), amountIn);
            pm.settle();
        }
        pm.take(got, address(this), uint256(int256(out)));
        return "";
    }
}

/// @notice Fables in the Core set, as the deploy script makes it, on a Robinhood Chain fork: against Fables' live
///         ETH/USDG pool (native ETH, its FablesRampETH hook), NVDA/USDG (an ERC-20 pool, its FablesRWA hook) and
///         FABLES/USDG (the newer ledger), their real ledgers and gauges. Every position is staked. FABLES emissions
///         are posted off-chain as merkle roots: a claim to a position's account is simulated by sending FABLES
///         there. Needs ROBINHOOD_RPC_URL (read from .env); skipped without it.
/// @dev Fables' emission stream for test leaves: a leaf's proof is its own hash, the mint a transfer of FABLES it holds
contract MockEmissionStream {
    error InvalidProof();
    error NothingToClaim();

    IERC20 private immutable _fables;
    mapping(bytes32 key => uint256) public claimedOf;

    constructor(IERC20 fables) {
        _fables = fables;
    }

    function proofOf(uint8 kind, uint256 id, uint256 cumulative) public pure returns (bytes32[] memory proof) {
        proof = new bytes32[](1);
        proof[0] = keccak256(abi.encode(kind, id, cumulative));
    }

    function keyOf(uint8 kind, uint256 id) public pure returns (bytes32) {
        return keccak256(abi.encode(kind, id));
    }

    function claim(uint8 kind, uint256 id, uint256 cumulative, bytes32[] calldata proof) external {
        if (proof.length != 1 || proof[0] != proofOf(kind, id, cumulative)[0]) revert InvalidProof();
        bytes32 key = keyOf(kind, id);
        if (cumulative <= claimedOf[key]) revert NothingToClaim();
        uint256 amount = cumulative - claimedOf[key];
        claimedOf[key] = cumulative;
        _fables.transfer(address(uint160(id)), amount);
    }
}

contract FablesForkTest is RewardsAdapterSuite {
    using RouterPlan for RouterPlan.Plan;

    uint256 constant FORK_BLOCK = 121_900_000;

    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168; // 6 decimals
    address constant NVDA = 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC;
    address constant FABLES = 0xb63d07CEf74bE747231d601bb2FAa6B252c68106;
    address constant ETH_USD = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
    address constant NVDA_USD = 0x379EC4f7C378F34a1B47E4F3cbeBCbAC3E8E9F15;

    address constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address constant ETH_HOOK = 0x06a889870C8f83640D6816319f72e2aA579b6080; // FablesRampETH
    address constant NVDA_HOOK = 0x66622f77B797D506e5376F7798b67ab288966080; // FablesRWA
    address constant FABLES_HOOK = 0x08E52564Bad99E05a694b4809F397edcA417A080; // FablesRamp
    uint24 constant DYNAMIC_FEE = 0x800000;
    int24 constant SPACING = 10;
    int24 constant TEN_PERCENT = 953; // ln(1.1) / ln(1.0001)

    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA201);

    DeployTriptych.Deployed d;
    TriptychFactory factory;
    TriptychOracle oracle;
    TriptychRiskConfig riskConfig;
    TriptychMarketManager marketManager;
    TriptychPositionManager positionManager;
    FablesAdapter adapter;
    TriptychFablesRouter router;
    /// @dev The factory's admin
    address admin;
    PoolKey ethKey;
    PoolKey nvdaKey;
    PoolKey fablesKey;
    int24 tickLower;
    int24 tickUpper;

    function setUp() public {
        string memory rpc = vm.envOr("ROBINHOOD_RPC_URL", string(""));
        if (bytes(rpc).length == 0) vm.skip(true);
        vm.createSelectFork(rpc, FORK_BLOCK);

        d = new DeployTriptych().run();
        factory = d.factory;
        oracle = d.oracle;
        riskConfig = TriptychRiskConfig(factory.riskConfig());
        marketManager = TriptychMarketManager(d.fables.set.marketManager);
        positionManager = TriptychPositionManager(d.fables.set.positionManager);
        adapter = FablesAdapter(payable(d.fables.adapter));
        router = TriptychFablesRouter(payable(address(d.fables.router)));
        admin = address(d.timelock);

        vm.startPrank(admin);
        oracle.addFeed(Currency.wrap(NVDA), NVDA_USD, 30 days);
        riskConfig.setTokenRisk(Currency.wrap(NVDA), 1.15e18, 1.05e18, true);
        riskConfig.setFeeCut(address(adapter), 0.02e18);
        vm.stopPrank();

        deal(USDG, BOB, 1_000_000e6);
        vm.startPrank(BOB);
        IERC20(USDG).approve(address(marketManager), type(uint256).max);
        marketManager.supply(Currency.wrap(USDG), 1_000_000e6, BOB);
        vm.stopPrank();

        ethKey = PoolKey(V4Currency.wrap(address(0)), V4Currency.wrap(USDG), DYNAMIC_FEE, SPACING, IHooks(ETH_HOOK));
        nvdaKey = PoolKey(V4Currency.wrap(USDG), V4Currency.wrap(NVDA), DYNAMIC_FEE, SPACING, IHooks(NVDA_HOOK));
        fablesKey = PoolKey(V4Currency.wrap(USDG), V4Currency.wrap(FABLES), DYNAMIC_FEE, 200, IHooks(FABLES_HOOK));
        int24 tick = _tick(ethKey);
        tickLower = _floor(tick - TEN_PERCENT);
        tickUpper = _floor(tick + TEN_PERCENT) + SPACING;
    }

    /*  ================================================
                            Helpers
        ================================================  */

    /// @dev Between transactions the adapter holds exactly what it owes, and no position's account holds a token of
    ///      its pool or FABLES (what a claim sends there is booked at the next change)
    modifier booksBalance() {
        _;
        _suiteCheckBooks();
    }

    function _tick(PoolKey memory key) internal view returns (int24 tick) {
        bytes32 slot = keccak256(abi.encode(PoolId.unwrap(key.toId()), uint256(6)));
        uint256 slot0 = uint256(vm.load(POOL_MANAGER, slot));
        tick = int24(int256(slot0 >> 160));
    }

    function _floor(int24 t) internal pure returns (int24 r) {
        r = t / SPACING * SPACING;
        if (t < 0 && t % SPACING != 0) r -= SPACING;
    }

    function _mintData(PoolKey memory key, int24 lower, int24 upper) internal pure returns (bytes memory) {
        return abi.encode(FablesAdapter.MintData({poolKey: key, tickLower: lower, tickUpper: upper, liquidity: 0}));
    }

    /// @dev `who` sends 1 WETH + 4,000 USDG to the adapter, for an open or an add
    function _fund(address who) internal {
        deal(WETH, who, 1e18);
        deal(USDG, who, 4_000e6);
        vm.startPrank(who);
        IERC20(WETH).transfer(address(adapter), 1e18);
        IERC20(USDG).transfer(address(adapter), 4_000e6);
        vm.stopPrank();
    }

    /// @dev Alice opens a ±10% ETH/USDG position with 1 WETH + 4,000 USDG
    function _open() internal returns (uint256 id) {
        _fund(ALICE);
        vm.prank(ALICE);
        (id,,,,,) = positionManager.open(address(adapter), ALICE, ALICE, _mintData(ethKey, tickLower, tickUpper));
    }

    /// @dev `who` opens a ±8 tick-spacings position in FABLES/USDG (the newer ledger), FABLES listed first
    function _openFablesPool(address who) internal returns (uint256 id, int24 lower, int24 upper) {
        _listFables(2.02e6);
        lower = (_tick(fablesKey) / 200 - 8) * 200;
        upper = lower + 16 * 200;
        deal(USDG, who, 1_000e6);
        deal(FABLES, who, 60_000e18);
        vm.startPrank(who);
        IERC20(USDG).transfer(address(adapter), 1_000e6);
        IERC20(FABLES).transfer(address(adapter), 60_000e18);
        (id,,,,,) = positionManager.open(address(adapter), who, who, _mintData(fablesKey, lower, upper));
        vm.stopPrank();
    }

    /// @dev Lists FABLES as collateral at `price` (8 decimals), or moves its price
    function _listFables(int256 price) internal {
        address fablesUsd = address(0xFAB1E5);
        vm.mockCall(
            fablesUsd,
            abi.encodeWithSelector(AggregatorV3Interface.latestRoundData.selector),
            abi.encode(uint80(1), price, block.timestamp, block.timestamp, uint80(1))
        );
        (address listed,,) = oracle.feedOf(Currency.wrap(FABLES));
        if (listed != address(0)) return;
        vm.etch(fablesUsd, hex"00");
        vm.mockCall(fablesUsd, abi.encodeWithSelector(AggregatorV3Interface.decimals.selector), abi.encode(uint8(8)));
        vm.startPrank(admin);
        oracle.addFeed(Currency.wrap(FABLES), fablesUsd, 2 days);
        riskConfig.setTokenRisk(Currency.wrap(FABLES), 1.3e18, 1.05e18, true);
        vm.stopPrank();
    }

    function _rangeId(PoolKey memory key) internal view returns (uint256) {
        return uint256(keccak256(abi.encode(key.toId(), tickLower, tickUpper)));
    }

    function _ledgerPosition(uint256 id) internal view returns (IFablesLedger.UserPosition memory) {
        return IFablesLedger(ETH_HOOK).userPosition(_rangeId(ethKey), adapter.accountOf(id));
    }

    function _receipts(uint256 id) internal view returns (uint256) {
        return IERC20Like(ETH_HOOK).balanceOf(adapter.accountOf(id), _rangeId(ethKey));
    }

    function _usd(uint256 weth, uint256 usdg) internal view returns (uint256) {
        return weth * oracle.priceUsd(Currency.wrap(WETH)) / 1e18 + usdg * oracle.priceUsd(Currency.wrap(USDG)) / 1e6;
    }

    /// @dev Trades 10 ETH back and forth through the pool three times
    function _generateVolume() internal {
        FablesSwapper swapper = new FablesSwapper(IPoolManager(POOL_MANAGER));
        vm.deal(address(swapper), 30e18);
        deal(USDG, address(swapper), 200_000e6);
        uint256 price = oracle.priceUsd(Currency.wrap(WETH)) / 1e12;
        for (uint256 i; i < 3; ++i) {
            swapper.swap(ethKey, true, 10e18);
            swapper.swap(ethKey, false, 10 * price);
        }
    }

    function _borrow(uint256 id) internal {
        uint256 value = positionManager.health(ALICE, id).collateralUsdWad;
        vm.prank(ALICE);
        positionManager.borrow(ALICE, id, Currency.wrap(USDG), value * 60 / 100 / 1e12, ALICE);
    }

    function _crashEth() internal {
        uint256 crashed = oracle.priceUsd(Currency.wrap(WETH)) * 50 / 100;
        vm.mockCall(
            ETH_USD,
            abi.encodeWithSelector(AggregatorV3Interface.latestRoundData.selector),
            abi.encode(uint80(1), int256(crashed / 1e10), block.timestamp, block.timestamp, uint80(1))
        );
    }

    /// @dev Carol repays up to `repay` of Alice's USDG debt and takes the units it buys
    function _liquidate(uint256 id, uint256 repay) internal returns (uint256 seized) {
        deal(USDG, CAROL, 10_000e6);
        vm.startPrank(CAROL);
        IERC20(USDG).approve(address(marketManager), type(uint256).max);
        (seized,) = lockLiquidator().liquidate(positionManager, ALICE, id, USDG, repay, CAROL);
        vm.stopPrank();
    }

    /// @dev What Fables' emission stream does on a claim for the position's account: mint FABLES to it
    function _emit(uint256 id, uint256 amount) internal {
        address account = adapter.accountOf(id);
        deal(FABLES, account, IERC20(FABLES).balanceOf(account) + amount);
    }

    /// @dev Pauses the ETH hook's ledger (its `pausedUntil`), found by writing each slot until `paused()` reads true
    function _pauseLedger() internal {
        uint256 until = block.timestamp + 7 days;
        for (uint256 slot; slot < 400; ++slot) {
            bytes32 before = vm.load(ETH_HOOK, bytes32(slot));
            if (before != bytes32(0)) continue;
            vm.store(ETH_HOOK, bytes32(slot), bytes32(until));
            if (IFablesLedger(ETH_HOOK).paused()) return;
            vm.store(ETH_HOOK, bytes32(slot), before);
        }
        revert("pausedUntil not found");
    }

    /// @dev The ETH pool's gauge earns nothing
    function _gaugeOff() internal {
        address gate = IFablesLedger(ETH_HOOK).ballotGate();
        vm.mockCall(gate, abi.encodeWithSignature("isGaugeEarning(bytes32)"), abi.encode(false));
    }

    function _redeemAll(address who, uint256 id) internal returns (uint256 out0, uint256 out1) {
        uint256 units = positionManager.balanceOf(who, id);
        if (units == 0) return (0, 0);
        vm.prank(who);
        (out0, out1) = positionManager.redeem(who, id, units, who, "");
    }

    /*  ================================================
                             Tests
        ================================================  */

    function test_fork_fables_openValuesTheDepositThroughItsOwnAccount() public booksBalance {
        uint256 id = _open();
        address account = adapter.accountOf(id);
        assertGt(account.code.length, 0, "the position's account exists");
        assertEq(_receipts(id), adapter.units(id), "the account owns the receipts, 1:1 with liquidity");
        assertEq(_ledgerPosition(id).staked, adapter.units(id), "every receipt staked");
        assertEq(positionManager.totalSupply(id), adapter.units(id));

        Shape memory s = adapter.shape(id);
        assertEq(s.token0, WETH, "native ETH reported as WETH");
        assertEq(s.token1, USDG);
        uint256 usedUsd = _usd(1e18 - IERC20(WETH).balanceOf(ALICE), 4_000e6 - IERC20(USDG).balanceOf(ALICE));
        assertApproxEqRel(positionManager.health(ALICE, id).collateralUsdWad, usedUsd, 0.005e18);
        assertEq(IERC20(USDG).balanceOf(account), 0, "the account keeps nothing");
        assertEq(account.balance, 0, "the account keeps no ETH");
        assertEq(adapter.poolId(id), PoolId.unwrap(ethKey.toId()));
    }

    function test_fork_fables_poolPriceMatchesOracle() public booksBalance {
        uint256 id = _open();
        uint256 oracleSqrt =
            UsdPrices.sqrtPriceX96(oracle.priceUsd(Currency.wrap(WETH)), oracle.priceUsd(Currency.wrap(USDG)), 18, 6);
        assertApproxEqRel(adapter.poolSqrtPriceX96(id), oracleSqrt, 0.01e18);
    }

    /// @notice Fables is one of the Core set's adapters: its positions carry its index and borrow from the one
    ///         lending pool
    function test_fork_fables_borrowsFromCore() public booksBalance {
        assertEq(d.fables.set.marketManager, d.v4.set.marketManager, "one lending pool with Uniswap");
        assertEq(positionManager.adapterAt(d.fables.adapterIndex), address(adapter));
        uint256 id = _open();
        assertEq(id >> 248, d.fables.adapterIndex, "the id names the Fables adapter");
        assertEq(positionManager.adapterOf(id), address(adapter));

        vm.prank(ALICE);
        positionManager.borrow(ALICE, id, Currency.wrap(USDG), 1_000e6, ALICE);
        assertGt(marketManager.debtOf(ALICE, id, Currency.wrap(USDG)), 1_000e6 - 1, "borrowed from the Core lenders");
    }

    /// @notice One Fables pool, two ways in: a plain position through the Uniswap v4 adapter earns the swap fees, a
    ///         position through this adapter is staked and earns FABLES and no fees. Neither adapter pays anything
    ///         for the other's position (what every adapter joining Core must pass)
    function test_fork_fables_feesThroughV4AndFablesThroughHereInOnePool() public booksBalance {
        uint256 stakedId = _open();
        deal(WETH, BOB, 1e18);
        deal(USDG, BOB, 4_000e6);
        vm.startPrank(BOB);
        IERC20(WETH).transfer(d.v4.adapter, 1e18);
        IERC20(USDG).transfer(d.v4.adapter, 4_000e6);
        bytes memory plain = abi.encode(
            UniswapV4Adapter.MintData({poolKey: ethKey, tickLower: tickLower, tickUpper: tickUpper, liquidity: 0})
        );
        (uint256 plainId,,,,,) = positionManager.open(d.v4.adapter, BOB, BOB, plain);
        vm.stopPrank();
        assertEq(positionManager.adapterOf(plainId), d.v4.adapter);

        _generateVolume();
        _emit(stakedId, 10e18);
        (uint256 plain0, uint256 plain1) = ITriptychAdapterViews(d.v4.adapter).feesOwed(BOB, plainId);
        assertGt(plain0, 0, "the plain position earned ETH fees");
        assertGt(plain1, 0, "and USDG fees");
        (uint256 staked0, uint256 staked1) = adapter.feesOwed(ALICE, stakedId);
        assertEq(staked0 + staked1, 0, "the staked position earned no fees");
        assertEq(adapter.rewardsOwed(ALICE, stakedId), 9.8e18, "it earned FABLES");

        // Bob asks the Fables adapter about his v4 position
        (uint256 weth, uint256 usdg, uint256 fables) =
            (IERC20(WETH).balanceOf(BOB), IERC20(USDG).balanceOf(BOB), IERC20(FABLES).balanceOf(BOB));
        assertEq(adapter.rewardsOwed(BOB, plainId), 0);
        vm.startPrank(BOB);
        assertEq(adapter.claimRewards(BOB, plainId, BOB), 0, "no FABLES for a v4 position");
        (uint256 fee0, uint256 fee1) = adapter.collectFees(BOB, plainId, BOB);
        vm.stopPrank();
        assertEq(fee0 + fee1, 0, "no fees for a v4 position");
        assertEq(IERC20(WETH).balanceOf(BOB), weth);
        assertEq(IERC20(USDG).balanceOf(BOB), usdg);
        assertEq(IERC20(FABLES).balanceOf(BOB), fables);

        // Alice asks the v4 adapter about her Fables position
        (weth, usdg) = (IERC20(WETH).balanceOf(ALICE), IERC20(USDG).balanceOf(ALICE));
        vm.prank(ALICE);
        try ITriptychAdapter(d.v4.adapter).collectFees(ALICE, stakedId, ALICE) returns (uint256 got0, uint256 got1) {
            assertEq(got0 + got1, 0, "fees paid for a Fables position");
        } catch {}
        assertEq(IERC20(WETH).balanceOf(ALICE), weth);
        assertEq(IERC20(USDG).balanceOf(ALICE), usdg);
        assertEq(ALICE.balance, 0);
    }

    /// @notice Staked receipts give their fees to the pool's voters: through swaps, a partial redeem and the close,
    ///         Fables' ledger owes the position's account no fees, so the adapter has none to collect
    function test_fork_fables_stakedEarnsFablesNotFees() public booksBalance {
        uint256 id = _open();
        _generateVolume();
        (uint256 owed0, uint256 owed1) = adapter.feesOwed(ALICE, id);
        assertEq(owed0 + owed1, 0, "no fees owed");
        vm.prank(ALICE);
        (uint256 fee0, uint256 fee1) = adapter.collectFees(ALICE, id, ALICE);
        assertEq(fee0 + fee1, 0, "none paid");
        // A change settles the account on the ledger: what its staked receipts gave up is what Fables pays FABLES for
        vm.prank(ALICE);
        positionManager.redeem(ALICE, id, 1, ALICE, "");
        IFablesLedger.UserPosition memory up = _ledgerPosition(id);
        assertGt(up.forgone0 + up.forgone1, 0, "fees forgone, counted for FABLES");
        assertEq(up.owed0 + up.owed1, 0, "the ledger owes the account no fees");

        _emit(id, 100e18);
        assertApproxEqAbs(adapter.rewardsOwed(ALICE, id), 98e18, 1, "previewed, after the 2% cut");
        vm.prank(ALICE);
        uint256 paid = adapter.claimRewards(ALICE, id, ALICE);
        assertApproxEqAbs(paid, 98e18, 1);
        assertEq(IERC20(FABLES).balanceOf(ALICE), paid);
        assertEq(IERC20(FABLES).balanceOf(adapter.accountOf(id)), 0, "swept from the account");

        _generateVolume();
        _redeemAll(ALICE, id);
        up = _ledgerPosition(id);
        assertEq(up.owed0 + up.owed1, 0, "nothing left owed on the ledger after the close");
        assertEq(up.staked, 0);
        assertEq(_receipts(id), 0, "nothing left on the ledger");
    }

    function test_fork_fables_onlyAFullRedeemPaysRewards() public booksBalance {
        uint256 id = _open();
        _emit(id, 10e18);
        uint256 units = positionManager.balanceOf(ALICE, id);

        vm.prank(ALICE);
        positionManager.redeem(ALICE, id, units / 2, ALICE, "");
        assertEq(IERC20(FABLES).balanceOf(ALICE), 0, "a partial redeem pays no reward");
        assertApproxEqAbs(adapter.rewardsOwed(ALICE, id), 9.8e18, 1, "booked, not paid");
        assertEq(_ledgerPosition(id).staked, adapter.units(id), "the rest stays staked");

        _redeemAll(ALICE, id);
        assertApproxEqAbs(IERC20(FABLES).balanceOf(ALICE), 9.8e18, 1, "the last redeem pays it");
        assertEq(adapter.rewardsOwed(ALICE, id), 0);
        assertEq(adapter.lastHolder(id), ALICE);
    }

    function test_fork_fables_redeemPaysPrincipalAsWeth() public booksBalance {
        uint256 id = _open();
        uint256 weth = IERC20(WETH).balanceOf(ALICE);
        uint256 usdg = IERC20(USDG).balanceOf(ALICE);
        (uint256 out0, uint256 out1) = _redeemAll(ALICE, id);
        assertGt(out0, 0);
        assertGt(out1, 0);
        assertEq(IERC20(WETH).balanceOf(ALICE) - weth, out0, "ETH principal as WETH");
        assertEq(IERC20(USDG).balanceOf(ALICE) - usdg, out1);
        assertApproxEqRel(_usd(out0, out1), _usd(1e18, 4_000e6) - _usd(weth, usdg), 0.01e18);
    }

    function test_fork_fables_increaseStakesTheNewReceipts() public booksBalance {
        uint256 id = _open();
        uint256 opened = adapter.units(id);
        _fund(ALICE);
        vm.prank(ALICE);
        positionManager.increaseLiquidity(ALICE, id, ALICE, "");
        assertGt(adapter.units(id), opened);
        assertEq(_ledgerPosition(id).staked, adapter.units(id), "still all staked");
        assertEq(positionManager.totalSupply(id), adapter.units(id));
    }

    /// @notice A pool whose gauge earns nothing takes no open and no add: the same pool earns fees as a plain
    ///         position through the Uniswap v4 adapter. A position already there stays staked, and leaves freely
    function test_fork_fables_aGaugeThatEarnsNothingTakesNoOpenAndNoAdd() public booksBalance {
        uint256 id = _open();
        _gaugeOff();
        bytes memory gaugeOff = abi.encodeWithSelector(FablesAdapter.GaugeOff.selector, PoolId.unwrap(ethKey.toId()));

        _fund(ALICE);
        vm.startPrank(ALICE);
        vm.expectRevert(gaugeOff);
        positionManager.open(address(adapter), ALICE, ALICE, _mintData(ethKey, tickLower, tickUpper));
        vm.expectRevert(gaugeOff);
        positionManager.increaseLiquidity(ALICE, id, ALICE, "");
        vm.stopPrank();
        assertEq(_ledgerPosition(id).staked, adapter.units(id), "the position stays staked");

        (uint256 out0, uint256 out1) = _redeemAll(ALICE, id);
        assertGt(out0 + out1, 0, "and leaves");
        // What she sent for the open and the add that reverted is still the adapter's to refund: she takes it back
        // with an open once the gauge earns
        vm.clearMockedCalls();
        vm.prank(ALICE);
        positionManager.open(address(adapter), ALICE, ALICE, _mintData(ethKey, tickLower, tickUpper));
    }

    /// @dev Fables' pause stops deposits and stakes, never `withdraw`: the liquidation and every redeem go through
    function test_fork_fables_aPausedLedgerNeverBlocksALiquidation() public booksBalance {
        uint256 id = _open();
        _borrow(id);
        _crashEth();
        _pauseLedger();

        uint256 seized = _liquidate(id, type(uint256).max);
        assertGt(seized, 0, "seized while paused");
        vm.prank(CAROL);
        (uint256 out0, uint256 out1) = positionManager.redeem(CAROL, id, seized, CAROL, "");
        assertGt(out0 + out1, 0, "the liquidator's redeem withdraws while paused");

        _redeemAll(ALICE, id);
        _redeemAll(factory.protocolReserves(), id);
        assertEq(adapter.units(id), 0);

        _fund(ALICE);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(FablesAdapter.GaugeOff.selector, PoolId.unwrap(ethKey.toId())));
        positionManager.open(address(adapter), ALICE, ALICE, _mintData(ethKey, tickLower, tickUpper));
        // Sent for the open that reverted: back to Alice so the books match
        vm.startPrank(address(adapter));
        IERC20(WETH).transfer(ALICE, 1e18);
        IERC20(USDG).transfer(ALICE, 4_000e6);
        vm.stopPrank();
    }

    function test_fork_fables_fablesSettledAfterTheLastRedeemGoesToTheLastHolder() public booksBalance {
        uint256 id = _open();
        _redeemAll(ALICE, id);
        _emit(id, 3e18);
        assertApproxEqAbs(adapter.rewardsOwed(ALICE, id), 2.94e18, 1, "rewardsOwed shows late FABLES for lastHolder");
        assertEq(adapter.rewardsOwed(BOB, id), 0, "not owed to anyone else");
        vm.prank(ALICE);
        uint256 paid = adapter.claimRewards(ALICE, id, ALICE);
        assertApproxEqAbs(paid, 2.94e18, 1, "the hours before the exit, settled later");
        assertEq(adapter.rewardsOwed(ALICE, id), 0, "zero after claim");
    }

    function test_fork_fables_unbookedRewardsGoWithTheSeizedUnits() public booksBalance {
        uint256 id = _open();
        _borrow(id);
        _emit(id, 10e18);
        _crashEth();
        uint256 seized = _liquidate(id, 100e6);
        uint256 total = positionManager.totalSupply(id);

        vm.prank(CAROL);
        uint256 carol = adapter.claimRewards(CAROL, id, CAROL);
        assertApproxEqRel(carol, 9.8e18 * seized / total, 0.001e18, "split by units once booked");
        assertEq(_ledgerPosition(id).staked, adapter.units(id), "a shared position stays staked");
    }

    /// @dev FABLES/USDG: the adapter holds FABLES as rewards while FABLES passes through it as that pool's deposits,
    ///      and keeps them apart
    function test_fork_fables_aPoolOfTheRewardTokenKeepsRewardsAndDepositsApart() public booksBalance {
        uint256 staked = _open();
        _emit(staked, 10e18);
        vm.prank(ALICE);
        positionManager.redeem(ALICE, staked, 1, ALICE, "");
        uint256 pot = adapter.rewardsHeld();
        assertEq(pot, 10e18, "Alice's FABLES, held by the adapter");
        assertEq(IERC20(FABLES).balanceOf(address(adapter)), pot);

        (uint256 id,,) = _openFablesPool(CAROL);
        assertEq(adapter.rewardsHeld(), pot);
        assertEq(
            IERC20(FABLES).balanceOf(address(adapter)), pot, "the deposit used Carol's FABLES only, the rest refunded"
        );

        _redeemAll(CAROL, id);
        assertEq(IERC20(FABLES).balanceOf(address(adapter)), pot, "her principal came from the ledger");
        vm.prank(ALICE);
        assertApproxEqAbs(adapter.claimRewards(ALICE, staked, ALICE), pot * 98 / 100, 2, "Alice gets every reward");
        assertLe(adapter.held(FABLES), 2, "nothing but rounding dust left");
    }

    /// @dev The wallet claims through the deployment's router: paid to the wallet, nothing left in the router. The
    ///      router has no stake switch
    function test_fork_fables_claimsThroughTheRouter() public booksBalance {
        uint256 id = _open();
        _emit(id, 10e18);
        uint256 pending = adapter.rewardsOwed(ALICE, id);
        assertEq(pending, 9.8e18, "the account's FABLES, less the protocol's cut");
        RouterPlan.Plan memory claim;
        claim = claim.claimRewards(id);
        vm.startPrank(ALICE);
        positionManager.setOperator(address(router), true);
        router.execute(claim.actions, claim.params, block.timestamp, false);
        assertEq(IERC20(FABLES).balanceOf(ALICE), pending, "the wallet got what the preview said");
        assertEq(IERC20(FABLES).balanceOf(address(router)), 0, "nothing passed through the router");

        RouterPlan.Plan memory unstake;
        unstake = unstake.setStake(id, false);
        vm.expectRevert(
            abi.encodeWithSelector(ITriptychRouter.UnsupportedAction.selector, uint8(ITriptychRouter.Action.SetStake))
        );
        router.execute(unstake.actions, unstake.params, block.timestamp, false);
        vm.stopPrank();
    }

    /// @dev SETTLE_REWARDS then CLAIM_REWARDS: what the stream settled and what already reached the position, paid
    ///      in one call; a leaf someone already claimed is skipped, an outdated proof reverts the call
    function test_fork_fables_routerSettlesAndClaimsInOneCall() public booksBalance {
        (TriptychFablesRouter settling, MockEmissionStream stream) = _settlingRouter();
        uint256 id = _open();
        _emit(id, 10e18);
        uint256 leaf = uint160(adapter.accountOf(id));

        RouterPlan.Plan memory claim;
        claim = _settleStep(claim, settling, id, 5e18, stream.proofOf(0, leaf, 5e18));
        claim = claim.claimRewards(id);
        vm.startPrank(ALICE);
        positionManager.setOperator(address(settling), true);
        settling.execute(claim.actions, claim.params, block.timestamp, false);
        vm.stopPrank();
        assertEq(IERC20(FABLES).balanceOf(ALICE), 14.7e18, "settled and held FABLES, less the protocol's cut");
        assertEq(IERC20(FABLES).balanceOf(address(settling)), 0, "nothing passed through the router");

        // Someone claimed the next leaf straight from the stream: the plan skips the settle and still pays
        stream.claim(0, leaf, 8e18, stream.proofOf(0, leaf, 8e18));
        RouterPlan.Plan memory again;
        again = _settleStep(again, settling, id, 8e18, stream.proofOf(0, leaf, 8e18));
        again = again.claimRewards(id);
        vm.prank(ALICE);
        settling.execute(again.actions, again.params, block.timestamp, false);
        assertEq(IERC20(FABLES).balanceOf(ALICE), 14.7e18 + 2.94e18, "the leaf someone else claimed, paid");

        RouterPlan.Plan memory stale;
        stale = _settleStep(stale, settling, id, 9e18, stream.proofOf(0, leaf, 8.5e18));
        vm.prank(ALICE);
        vm.expectRevert(MockEmissionStream.InvalidProof.selector);
        settling.execute(stale.actions, stale.params, block.timestamp, false);

        // An unknown DEX-local action reverts UnsupportedAction rather than an enum-cast panic
        RouterPlan.Plan memory unknown;
        unknown = unknown.dex(129, "");
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ITriptychRouter.UnsupportedAction.selector, uint8(129)));
        settling.execute(unknown.actions, unknown.params, block.timestamp, false);
    }

    /// @dev A close that settles first pays everything Fables settled, leaving nothing to claim after
    function test_fork_fables_closeSettlesFirst() public booksBalance {
        (TriptychFablesRouter settling, MockEmissionStream stream) = _settlingRouter();
        uint256 id = _open();
        uint256 leaf = uint160(adapter.accountOf(id));

        RouterPlan.Plan memory close;
        close = _settleStep(close, settling, id, 5e18, stream.proofOf(0, leaf, 5e18));
        close = close.redeem(id, RouterPlan.ALL, 0, 0);
        vm.startPrank(ALICE);
        positionManager.setOperator(address(settling), true);
        settling.execute(close.actions, close.params, block.timestamp, false);
        vm.stopPrank();
        assertEq(adapter.units(id), 0, "closed");
        assertEq(IERC20(FABLES).balanceOf(ALICE), 4.9e18, "the settled FABLES, paid with the close");
        assertEq(adapter.rewardsOwed(ALICE, id), 0, "nothing left to claim");
        assertEq(IERC20(FABLES).balanceOf(adapter.accountOf(id)), 0, "nothing left in the position's account");
    }

    /// @dev Settling someone else's position pays only that position
    function test_fork_fables_settlingPaysOnlyThePosition() public booksBalance {
        (TriptychFablesRouter settling, MockEmissionStream stream) = _settlingRouter();
        uint256 id = _open();
        address account = adapter.accountOf(id);
        RouterPlan.Plan memory settle;
        settle = _settleStep(settle, settling, id, 5e18, stream.proofOf(0, uint160(account), 5e18));
        vm.prank(CAROL);
        settling.execute(settle.actions, settle.params, block.timestamp, false);
        assertEq(IERC20(FABLES).balanceOf(account), 5e18, "the position's account got its leaf");
        assertEq(IERC20(FABLES).balanceOf(CAROL), 0, "the caller got nothing");
        assertEq(IERC20(FABLES).balanceOf(address(settling)), 0);
    }

    function _settleStep(
        RouterPlan.Plan memory p,
        TriptychFablesRouter settling,
        uint256 id,
        uint256 cumulative,
        bytes32[] memory proof
    ) internal view returns (RouterPlan.Plan memory) {
        return p.dex(settling.ACTION_SETTLE_REWARDS(), abi.encode(id, cumulative, proof));
    }

    /// @dev A Fables router on a stream the test can settle leaves in
    function _settlingRouter() internal returns (TriptychFablesRouter settling, MockEmissionStream stream) {
        stream = new MockEmissionStream(IERC20(FABLES));
        deal(FABLES, address(stream), 100e18);
        settling = new TriptychFablesRouter(address(adapter), WETH, POOL_MANAGER, address(0), address(stream));
    }

    /// @notice A leveraged open through the deployment's router, in one call: margin pulled, the position opened and
    ///         staked, USDG borrowed from the Core lenders, half swapped to ETH in the Fables pool, and added (staked)
    function test_fork_fables_leveragedOpenThroughTheRouter() public booksBalance {
        PoolKey[] memory route = new PoolKey[](1);
        route[0] = ethKey;
        RouterPlan.Plan memory p;
        p = p.pull(USDG, 3_000e6);
        p = p.open(_mintData(ethKey, tickLower, tickUpper), WETH, USDG);
        p = p.borrow(0, USDG, 3_000e6);
        p = p.swap(USDG, WETH, 1_500e6, 0, abi.encode(route));
        p = p.increase(0, RouterPlan.ALL, RouterPlan.ALL, 0, 0);

        vm.deal(ALICE, 1 ether);
        deal(USDG, ALICE, 3_000e6);
        vm.startPrank(ALICE);
        IERC20(USDG).approve(address(router), type(uint256).max);
        positionManager.setOperator(address(router), true);
        uint256 id = router.execute{value: 1 ether}(p.actions, p.params, block.timestamp, false);
        vm.stopPrank();

        assertEq(positionManager.adapterOf(id), address(adapter));
        assertEq(_ledgerPosition(id).staked, adapter.units(id), "every receipt staked, the added ones too");
        assertGt(positionManager.health(ALICE, id).healthWad, 1e18);
        assertGt(marketManager.debtOf(ALICE, id, Currency.wrap(USDG)), 3_000e6 - 1, "borrowed from the Core lenders");
    }

    function test_fork_fables_erc20Pool() public booksBalance {
        int24 tick = _tick(nvdaKey);
        int24 lower = _floor(tick - TEN_PERCENT);
        int24 upper = _floor(tick + TEN_PERCENT) + SPACING;
        deal(USDG, ALICE, 2_000e6);
        deal(NVDA, ALICE, 10e18);
        vm.startPrank(ALICE);
        IERC20(USDG).transfer(address(adapter), 2_000e6);
        IERC20(NVDA).transfer(address(adapter), 10e18);
        (uint256 id,,,,,) = positionManager.open(address(adapter), ALICE, ALICE, _mintData(nvdaKey, lower, upper));
        vm.stopPrank();
        (address token0, address token1) = adapter.tokens(id);
        assertEq(token0, USDG);
        assertEq(token1, NVDA);
        address account = adapter.accountOf(id);
        uint256 rangeId = uint256(keccak256(abi.encode(nvdaKey.toId(), lower, upper)));
        assertEq(IFablesLedger(NVDA_HOOK).userPosition(rangeId, account).staked, adapter.units(id), "staked");
        assertEq(IERC20(USDG).allowance(account, NVDA_HOOK), 0, "no allowance left");
        assertEq(IERC20(NVDA).allowance(account, NVDA_HOOK), 0, "no allowance left");

        _emit(id, 4e18);
        assertApproxEqAbs(adapter.rewardsOwed(ALICE, id), 3.92e18, 1);
        (uint256 out0, uint256 out1) = _redeemAll(ALICE, id);
        assertGt(out0 + out1, 0);
        assertApproxEqAbs(IERC20(FABLES).balanceOf(ALICE), 3.92e18, 1, "the close paid the FABLES");
        assertEq(IERC20(USDG).balanceOf(account) + IERC20(NVDA).balanceOf(account), 0);
    }

    function test_fork_fables_quoteDepositMatchesTheMint() public booksBalance {
        bytes memory data = abi.encode(
            FablesAdapter.MintData({poolKey: ethKey, tickLower: tickLower, tickUpper: tickUpper, liquidity: 1e15})
        );
        (address token0, address token1, uint256 amount0, uint256 amount1) = adapter.quoteDeposit(data);
        assertEq(token0, WETH);
        assertEq(token1, USDG);
        deal(WETH, ALICE, amount0);
        deal(USDG, ALICE, amount1);
        vm.startPrank(ALICE);
        IERC20(WETH).transfer(address(adapter), amount0);
        IERC20(USDG).transfer(address(adapter), amount1);
        (uint256 id, uint256 units,,, uint256 used0, uint256 used1) =
            positionManager.open(address(adapter), ALICE, ALICE, data);
        vm.stopPrank();
        assertEq(units, 1e15);
        assertEq(used0, amount0, "the quote is what the mint takes");
        assertEq(used1, amount1);
        assertEq(adapter.units(id), 1e15);
    }

    function test_fork_fables_rejectsOtherHooks() public {
        PoolKey memory plain =
            PoolKey(V4Currency.wrap(address(0)), V4Currency.wrap(USDG), 500, SPACING, IHooks(address(0)));
        deal(WETH, ALICE, 1e18);
        vm.startPrank(ALICE);
        IERC20(WETH).transfer(address(adapter), 1e18);
        vm.expectRevert(abi.encodeWithSelector(ITriptychAdapter.HookNotAllowed.selector, address(0)));
        positionManager.open(address(adapter), ALICE, ALICE, _mintData(plain, tickLower, tickUpper));
        vm.stopPrank();
    }

    function test_fork_fables_onlyTheAdapterDrivesAnAccount() public {
        assertEq(
            adapter.accountOf(positionManager.nextPositionId(address(adapter))),
            address(0),
            "zero before account exists"
        );
        uint256 id = _open();
        PositionAccount account = PositionAccount(payable(adapter.accountOf(id)));
        vm.expectRevert(PositionAccount.NotAdapter.selector);
        account.execute(USDG, 0, "");
        address impl = adapter.accountImplementation();
        vm.expectRevert(PositionAccount.NotAdapter.selector);
        PositionAccount(payable(impl)).execute(USDG, 0, "");
        vm.expectRevert(PositionAccount.NotAllowed.selector);
        account.onERC721Received(ALICE, ALICE, 1, "");
    }

    function test_fork_fables_detectsLedgerVersionAndAddHookIsAdminOnly() public {
        address[] memory hooks = new DeployTriptych().fablesHooks();
        for (uint256 i; i < hooks.length; ++i) {
            assertTrue(adapter.isHook(hooks[i]), "every hook the script lists");
        }
        assertEq(adapter.hookVersion(ETH_HOOK), 1, "RampETH is v1");
        assertEq(adapter.hookVersion(NVDA_HOOK), 1, "NVDA RWA is v1");
        assertEq(adapter.hookVersion(FABLES_HOOK), 2, "FablesRamp is v2");

        // Add a hook after deploy: factory admin only, detects v2 via pausedFor
        address mockV2 = makeAddr("mockV2Hook");
        vm.etch(mockV2, hex"00");
        vm.mockCall(mockV2, abi.encodeCall(IFablesLedger.paused, ()), abi.encode(false));
        vm.mockCall(mockV2, abi.encodeCall(IFablesLedgerV2.pausedFor, (PoolId.wrap(bytes32(0)))), abi.encode(false));

        vm.prank(ALICE);
        vm.expectRevert(ITriptychAdapter.Unauthorized.selector);
        adapter.addHook(mockV2);

        vm.startPrank(admin);
        adapter.addHook(mockV2);
        assertEq(adapter.hookVersion(mockV2), 2, "detected v2 via pausedFor");
        assertTrue(adapter.isHook(mockV2));
        // Idempotent re-add
        adapter.addHook(mockV2);
        assertEq(adapter.hookVersion(mockV2), 2);

        vm.expectRevert(ITriptychAdapter.UnsupportedPool.selector);
        adapter.addHook(address(0));
        vm.expectRevert(ITriptychAdapter.UnsupportedPool.selector);
        adapter.addHook(makeAddr("eoa"));
        vm.stopPrank();
    }

    /// @dev Newer-ledger hook (FablesRamp): the 5-argument stake, and a per-pool pause (`pausedFor`) that stops adds
    ///      and never a liquidation or a redeem
    function test_fork_fables_newerLedgerStakesAndSurvivesPerPoolPause() public booksBalance {
        (uint256 id, int24 lower, int24 upper) = _openFablesPool(ALICE);
        PoolId pid = fablesKey.toId();
        uint256 rangeId = uint256(keccak256(abi.encode(pid, lower, upper)));
        assertEq(
            IFablesLedger(FABLES_HOOK).userPosition(rangeId, adapter.accountOf(id)).staked,
            adapter.units(id),
            "all receipts staked on the newer ledger"
        );

        uint256 value = positionManager.health(ALICE, id).collateralUsdWad;
        vm.prank(ALICE);
        positionManager.borrow(ALICE, id, Currency.wrap(USDG), value * 50 / 100 / 1e12, ALICE);

        // Per-pool pause: global paused() stays false, pausedFor(pid) reads true
        vm.mockCall(FABLES_HOOK, abi.encodeCall(IFablesLedgerV2.pausedFor, (pid)), abi.encode(true));
        deal(USDG, ALICE, 100e6);
        vm.startPrank(ALICE);
        IERC20(USDG).transfer(address(adapter), 100e6);
        vm.expectRevert(abi.encodeWithSelector(FablesAdapter.GaugeOff.selector, PoolId.unwrap(pid)));
        positionManager.increaseLiquidity(ALICE, id, ALICE, "");
        vm.stopPrank();
        vm.prank(address(adapter));
        IERC20(USDG).transfer(ALICE, 100e6);

        // FABLES falls: Alice is liquidatable while the pool is paused
        _listFables(0.5e6);
        uint256 seized = _liquidate(id, type(uint256).max);
        assertGt(seized, 0, "seized during per-pool pause");
        vm.prank(CAROL);
        (uint256 out0, uint256 out1) = positionManager.redeem(CAROL, id, seized, CAROL, "");
        assertGt(out0 + out1, 0, "redeem succeeds during per-pool pause");
        vm.clearMockedCalls();
    }

    /// @dev Pre-funding a deterministic PositionAccount cannot lower `used0`/`used1` below slippage minimums or leak
    ///      tokens into the adapter
    function test_fork_fables_accountDonationCannotGriefDepositOrLeakToAdapter() public booksBalance {
        uint256 nextId = positionManager.nextPositionId(address(adapter));
        assertEq(adapter.accountOf(nextId), address(0), "account does not exist before open");
        address nextAccount =
            LibClone.predictDeterministicAddress(adapter.accountImplementation(), bytes32(nextId), address(adapter));
        // Attacker pre-sends both ETH (> max0) and USDG (> max1) to the future PositionAccount
        vm.deal(nextAccount, 5e18);
        deal(USDG, nextAccount, 10_000e6);

        _fund(ALICE);
        vm.prank(ALICE);
        (uint256 id, uint256 units,,, uint256 used0, uint256 used1) =
            positionManager.open(address(adapter), ALICE, ALICE, _mintData(ethKey, tickLower, tickUpper));
        assertEq(adapter.accountOf(id), nextAccount, "the account is where the id says");
        assertGt(units, 0);
        assertGt(used0, 0, "donation did not zero out used0");
        assertGt(used1, 0, "donation did not zero out used1");
        assertEq(IERC20(WETH).balanceOf(ALICE), 1e18 - used0, "exact WETH refund");
        assertEq(IERC20(USDG).balanceOf(ALICE), 4_000e6 - used1, "exact USDG refund");

        // Donation before increaseLiquidity also does not distort used or leak into adapter
        vm.deal(nextAccount, nextAccount.balance + 2e18);
        deal(USDG, nextAccount, IERC20(USDG).balanceOf(nextAccount) + 5_000e6);
        _fund(ALICE);
        vm.prank(ALICE);
        (uint256 added, uint256 inc0, uint256 inc1) = positionManager.increaseLiquidity(ALICE, id, ALICE, "");
        assertGt(added, 0);
        assertGt(inc0, 0);
        assertGt(inc1, 0);
    }

    function test_fork_fables_quoteDepositChecksPoolAndReceiveRejectsStrangers() public {
        PoolKey memory plain =
            PoolKey(V4Currency.wrap(address(0)), V4Currency.wrap(USDG), 500, SPACING, IHooks(address(0)));
        bytes memory badData = abi.encode(
            FablesAdapter.MintData({poolKey: plain, tickLower: tickLower, tickUpper: tickUpper, liquidity: 1e15})
        );
        vm.expectRevert(abi.encodeWithSelector(ITriptychAdapter.HookNotAllowed.selector, address(0)));
        adapter.quoteDeposit(badData);

        vm.deal(ALICE, 1e18);
        vm.prank(ALICE);
        (bool ok,) = address(adapter).call{value: 1e18}("");
        assertFalse(ok, "stray ETH rejected");
    }

    /*  ================================================
                    RewardsAdapterSuite
        ================================================  */

    function _suitePositionManager() internal view override returns (TriptychPositionManager) {
        return positionManager;
    }

    function _suiteAdapter() internal view override returns (ITriptychAdapter) {
        return adapter;
    }

    function _suiteAlice() internal pure override returns (address) {
        return ALICE;
    }

    function _suiteLiquidator() internal pure override returns (address) {
        return CAROL;
    }

    function _suiteDepositTokens() internal pure override returns (address, address, uint256, uint256) {
        return (WETH, USDG, 1e18, 4_000e6);
    }

    function _suiteMintData() internal view override returns (bytes memory) {
        return _mintData(ethKey, tickLower, tickUpper);
    }

    /// @dev Every position is staked
    function _suiteMintDataStaked() internal view override returns (bytes memory) {
        return _mintData(ethKey, tickLower, tickUpper);
    }

    /// @dev Staked receipts earn no fees
    function _suiteHasSeparateFees() internal pure override returns (bool) {
        return false;
    }

    function _suiteHasStakeSwitch() internal pure override returns (bool) {
        return false;
    }

    function _suiteNativeEthWeth() internal pure override returns (address) {
        return WETH;
    }

    function _suiteIsStaked(uint256 id) internal view override returns (bool) {
        return _ledgerPosition(id).staked == adapter.units(id);
    }

    function _suiteGenerateFees() internal override {
        _generateVolume();
    }

    function _suiteAccrueRewards(uint256 id) internal override {
        _emit(id, 10e18);
    }

    function _suiteLiquidatePart(uint256 id) internal override returns (uint256 seized) {
        _borrow(id);
        _crashEth();
        seized = _liquidate(id, 100e6);
        vm.clearMockedCalls();
    }

    function _suiteLiquidateFull(uint256 id) internal override returns (uint256 seized) {
        _borrow(id);
        uint256 crashed = oracle.priceUsd(Currency.wrap(WETH)) * 30 / 100;
        vm.mockCall(
            ETH_USD,
            abi.encodeWithSelector(AggregatorV3Interface.latestRoundData.selector),
            abi.encode(uint80(1), int256(crashed / 1e10), block.timestamp, block.timestamp, uint80(1))
        );
        seized = _liquidate(id, type(uint256).max);
        vm.clearMockedCalls();
    }

    function _suiteRewardTokenPoolSetup() internal override returns (bytes memory, address, address, uint256, uint256) {
        _listFables(2.02e6);
        int24 lower = (_tick(fablesKey) / 200 - 8) * 200;
        return (_mintData(fablesKey, lower, lower + 16 * 200), USDG, FABLES, 1_000e6, 60_000e18);
    }

    function _suiteSwapRewardTokenPool() internal override {
        FablesSwapper swapper = new FablesSwapper(IPoolManager(POOL_MANAGER));
        deal(USDG, address(swapper), 1_000e6);
        deal(FABLES, address(swapper), 50_000e18);
        for (uint256 i; i < 3; ++i) {
            swapper.swap(fablesKey, true, 100e6);
            swapper.swap(fablesKey, false, 5_000e18);
        }
    }

    function _suiteCheckBooks() internal view override {
        address[4] memory tokens = [WETH, USDG, NVDA, FABLES];
        for (uint256 i; i < tokens.length; ++i) {
            assertEq(IERC20(tokens[i]).balanceOf(address(adapter)), adapter.held(tokens[i]), "adapter books = balance");
        }
        assertEq(address(adapter).balance, 0, "no ETH left in the adapter");
    }
}

interface IERC20Like {
    function balanceOf(address owner, uint256 id) external view returns (uint256);
}
