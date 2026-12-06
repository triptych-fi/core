// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {UniswapV3Adapter} from "../../src/adapters/UniswapV3Adapter.sol";
import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychAutomator} from "../../src/interfaces/ITriptychAutomator.sol";
import {ITriptychFactory} from "../../src/interfaces/ITriptychFactory.sol";
import {ITriptychOracle} from "../../src/interfaces/ITriptychOracle.sol";
import {WAD} from "../../src/libraries/Constants.sol";
import {HealthMath} from "../../src/libraries/HealthMath.sol";
import {Market} from "../../src/libraries/Market.sol";
import {TriptychFactory} from "../../src/modules/TriptychFactory.sol";
import {TriptychOracle} from "../../src/modules/TriptychOracle.sol";
import {TriptychRiskConfig} from "../../src/modules/TriptychRiskConfig.sol";
import {MarketManagerDeployer} from "../../src/modules/deployers/MarketManagerDeployer.sol";
import {PositionManagerDeployer} from "../../src/modules/deployers/PositionManagerDeployer.sol";
import {TriptychAutomator} from "../../src/periphery/TriptychAutomator.sol";
import {TriptychUniswapV3Router} from "../../src/periphery/routers/TriptychUniswapV3Router.sol";
import {Currency} from "../../src/types/Currency.sol";
import {MockAggregator, MockERC20, MockPermit2} from "../mocks/Mocks.sol";
import {Set, deploySet} from "../utils/DeploySet.sol";
import {deployUniswapV3Factory} from "../utils/UniswapV3Bytecode.sol";
import {UsdPrices} from "../utils/UsdPrices.sol";
import {IUniswapV3FactoryLike, PoolUser} from "./V3Handler.sol";
import {IUniswapV3Pool} from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Vm} from "forge-std/Vm.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

/// @dev Aggregator that consumes only `spendAmount` of `amountIn` and mints `outAmount` of `tokenOut` to the router:
///      tests TriptychBaseRouter.swap returning unspent tokenIn (audit M-01) and zeroing allowance afterwards
contract PartialFillAggregator {
    using Market for Market.State;

    function partialSwap(address tokenIn, uint256 spendAmount, address tokenOut, uint256 outAmount) external {
        if (spendAmount > 0) MockERC20(tokenIn).transferFrom(msg.sender, address(this), spendAmount);
        if (outAmount > 0) MockERC20(tokenOut).mint(msg.sender, outAmount);
    }
}

/**
 *  @notice Stateful fuzz target for TriptychAutomator + TriptychUniswapV3Router against a real local Uniswap v3 pool
 *          (`medusa fuzz --target-contracts AutomatorMedusa`). Exercises RangeTrigger closes, AutoCompound orders,
 *          oracle/pool price divergence, keeper fee caps, slippage enforcement, operator revocation, partial-fill
 *          aggregator swaps, and unauthorized caller attacks.
 */
contract AutomatorMedusa {
    using Market for Market.State;

    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    bytes4 internal constant PANIC_SELECTOR = 0x4e487b71;
    uint24 internal constant FEE = 3000;
    int24 internal constant SPACING = 60;
    uint256 internal constant BPS = 10_000;
    uint16 internal constant MAX_KEEPER_FEE_BPS = 500;
    uint256 internal constant MAX_IDS = 8;
    uint256 internal constant MAX_ORDERS = 24;
    uint256 internal constant RANGES = 4;

    address internal constant DAO = address(0xDA0);
    address internal constant LENDER = address(0x1E4D);
    address internal constant KEEPER = address(0xFEE1);
    address internal constant OUTSIDER = address(0xBAD);
    address internal constant KYBERSWAP = 0x6131B5fae19EA4f9D964eAc0408E4408b66337b5;

    TriptychFactory public factory;
    TriptychOracle public oracle;
    TriptychRiskConfig public riskConfig;
    TriptychMarketManager public marketManager;
    TriptychPositionManager public positionManager;
    UniswapV3Adapter public adapter;
    TriptychUniswapV3Router public router;
    TriptychAutomator public automator;

    IUniswapV3Pool public pool;
    PoolUser public poolUser;

    MockERC20 public weth;
    MockERC20 public usdc;
    MockERC20 public token0;
    MockERC20 public token1;
    MockERC20 public junk;

    MockAggregator public ethFeed;
    MockAggregator public usdcFeed;

    address[] public actors;
    address[] public holders;
    uint256[] public ids;
    int24[2][RANGES] public ranges;
    mapping(uint256 id => uint256) public rangeOf;

    mapping(bytes32 => uint256) public calls;
    uint256 public totalCalls;
    uint256 public violations;
    string public lastViolation;

    constructor() {
        vm.warp(1_000_000);
        vm.roll(1_000);

        factory = new TriptychFactory(
            address(this),
            address(0x6A6D),
            DAO,
            address(new MarketManagerDeployer()),
            address(new PositionManagerDeployer())
        );
        oracle = TriptychOracle(factory.oracle());
        riskConfig = TriptychRiskConfig(factory.riskConfig());

        address v3 = deployUniswapV3Factory();
        Set memory d = deploySet(factory, "V3", address(new UniswapV3Adapter(factory.positionManagerAddress("V3"), v3)));
        marketManager = TriptychMarketManager(d.marketManager);
        positionManager = TriptychPositionManager(d.positionManager);
        adapter = UniswapV3Adapter(d.adapter);

        weth = new MockERC20("WETH", 18);
        do {
            usdc = new MockERC20("USDC", 6);
        } while (address(weth) > address(usdc));
        (token0, token1) = (weth, usdc);
        junk = new MockERC20("JUNK", 18);

        ethFeed = new MockAggregator(8, 2000e8);
        usdcFeed = new MockAggregator(8, 1e8);
        oracle.addFeed(Currency.wrap(address(weth)), address(ethFeed), 30 days);
        oracle.addFeed(Currency.wrap(address(usdc)), address(usdcFeed), 30 days);

        marketManager.createMarket(Currency.wrap(address(usdc)));
        marketManager.setReserveFactor(Currency.wrap(address(usdc)), 0.1e18);
        marketManager.createMarket(Currency.wrap(address(weth)));
        marketManager.setReserveFactor(Currency.wrap(address(weth)), 0.1e18);
        riskConfig.setBorrowFee(d.adapter, 0.001e18);
        riskConfig.setFeeCut(d.adapter, 0.02e18);
        riskConfig.setTokenRisk(Currency.wrap(address(weth)), 1.15e18, 1.05e18, true);
        riskConfig.setLiquid(Currency.wrap(address(weth)));
        riskConfig.setTokenRisk(Currency.wrap(address(usdc)), 1.02e18, 1.05e18, true);
        riskConfig.setLiquid(Currency.wrap(address(usdc)));

        usdc.mint(address(this), 2_000_000e6);
        weth.mint(address(this), 1_000e18);
        usdc.approve(address(marketManager), type(uint256).max);
        weth.approve(address(marketManager), type(uint256).max);
        marketManager.supply(Currency.wrap(address(usdc)), 2_000_000e6, LENDER);
        marketManager.supply(Currency.wrap(address(weth)), 1_000e18, LENDER);

        router = new TriptychUniswapV3Router(d.adapter, address(weth), v3, address(0));
        automator = new TriptychAutomator(d.positionManager, address(router), MAX_KEEPER_FEE_BPS);
        _placeStandIns();

        pool = IUniswapV3Pool(IUniswapV3FactoryLike(v3).createPool(address(token0), address(token1), FEE));
        pool.initialize(_oracleSqrtPriceX96());
        (, int24 tick,,,,,) = pool.slot0();
        int24 base = (tick / SPACING) * SPACING;
        if (tick < 0 && tick % SPACING != 0) base -= SPACING;
        ranges[0] = [int24(-887220), int24(887220)];
        ranges[1] = [base - 1800, base + 1800];
        ranges[2] = [base - 600, base + 600];
        ranges[3] = [base + 300, base + 2400];

        poolUser = new PoolUser();
        poolUser.mint(pool, address(poolUser), ranges[0][0], ranges[0][1], 1e16);

        actors = [address(0xA11CE), address(0xB0B), address(0xCA201), address(0xDA7E)];
        for (uint256 i; i < actors.length; ++i) {
            address a = actors[i];
            holders.push(a);
            vm.startPrank(a);
            positionManager.setOperator(address(router), true);
            positionManager.setOperator(address(automator), true);
            token0.approve(address(router), type(uint256).max);
            token1.approve(address(router), type(uint256).max);
            vm.stopPrank();
        }
        holders.push(DAO);
        holders.push(LENDER);
    }

    /*  ================================================
                       POSITIONS & POOL
        ================================================  */

    function open(uint256 actorSeed, uint256 rangeSeed, uint256 liquidity) external {
        _freshen();
        if (ids.length >= MAX_IDS) return;
        address a = actors[actorSeed % actors.length];
        uint256 r = rangeSeed % RANGES;
        uint128 l = uint128(_bound(liquidity, 1e10, 1e14));
        bytes memory data = _mintData(r, l);
        (,, uint256 amount0, uint256 amount1) = adapter.quoteDeposit(data);
        token0.mint(address(adapter), amount0);
        token1.mint(address(adapter), amount1);
        vm.prank(a);
        try positionManager.open(address(adapter), a, a, data) returns (
            uint256 id, uint256, address, address, uint256, uint256
        ) {
            ids.push(id);
            rangeOf[id] = r;
            _count("open");
        } catch (bytes memory err) {
            _checkNoPanic(err, "open panicked");
            token0.burn(address(adapter), token0.balanceOf(address(adapter)));
            token1.burn(address(adapter), token1.balanceOf(address(adapter)));
        }
    }

    function borrow(uint256 actorSeed, uint256 idSeed, uint256 assetSeed, uint256 bps) external {
        _freshen();
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        address h = _holderOf(id, actorSeed);
        if (h == address(0)) return;
        MockERC20 asset = assetSeed % 2 == 0 ? usdc : weth;
        uint256 usd = positionManager.health(h, id).collateralUsdWad * _bound(bps, 1, 5500) / 10_000;
        (uint256 price, uint8 dec) = UsdPrices.priceWithDecimals(ITriptychOracle(address(oracle)), address(asset));
        uint256 amount = usd * 10 ** dec / price;
        if (amount == 0) return;
        vm.prank(h);
        try positionManager.borrow(h, id, Currency.wrap(address(asset)), amount, h) {
            _count("borrow");
        } catch (bytes memory err) {
            _checkNoPanic(err, "borrow panicked");
        }
    }

    function repay(uint256 actorSeed, uint256 idSeed, uint256 assetSeed, uint256 fraction) external {
        _freshen();
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        address h = _debtorOf(id, actorSeed);
        if (h == address(0)) return;
        MockERC20 asset = assetSeed % 2 == 0 ? usdc : weth;
        uint256 debt = marketManager.debtOf(h, id, Currency.wrap(address(asset)));
        if (debt == 0) return;
        uint256 amount = debt * _bound(fraction, 1, 1e18) / 1e18;
        if (amount == 0) amount = 1;
        asset.mint(address(this), amount);
        uint256 before = asset.balanceOf(address(this));
        try marketManager.repay(h, id, Currency.wrap(address(asset)), amount) {
            _count("repay");
        } catch (bytes memory err) {
            _checkNoPanic(err, "repay panicked");
        }
        uint256 leftover = asset.balanceOf(address(this)) - (before - amount);
        if (leftover > 0) asset.burn(address(this), leftover);
    }

    function poolSwap(bool zeroForOne, uint256 amount) external {
        _freshen();
        amount = zeroForOne ? _bound(amount, 1e16, 40e18) : _bound(amount, 10e6, 80_000e6);
        try poolUser.swap(pool, zeroForOne, int256(amount)) {
            _count("poolSwap");
        } catch {}
    }

    function setEthPrice(uint256 price) external {
        ethFeed.set(int256(_bound(price, 800e8, 5_000e8)), block.timestamp);
        usdcFeed.set(usdcFeed.answer(), block.timestamp);
        _count("setEthPrice");
    }

    function warp(uint256 secs) external {
        vm.warp(block.timestamp + _bound(secs, 1, 7 days));
        _freshen();
        _count("warp");
    }

    /*  ================================================
                          AUTOMATOR
        ================================================  */

    function placeRangeTrigger(
        uint256 actorSeed,
        uint256 idSeed,
        uint256 lowerPct,
        uint256 upperPct,
        uint256 feeBps,
        uint256 slippageBps
    ) external {
        _freshen();
        if (ids.length == 0 || automator.ordersLength() >= MAX_ORDERS) return;
        uint256 id = ids[idSeed % ids.length];
        address h = _holderOf(id, actorSeed);
        if (h == address(0)) return;
        uint256 spot = oracle.priceUsd(Currency.wrap(address(weth)));
        uint256 lo = spot * _bound(lowerPct, 60, 105) / 100;
        uint256 hi = spot * _bound(upperPct, 95, 150) / 100;
        if (lo >= hi) hi = lo + 100e18;

        ITriptychAutomator.Order memory o = ITriptychAutomator.Order({
            owner: h,
            id: id,
            kind: ITriptychAutomator.OrderType.RangeTrigger,
            priceToken: address(weth),
            lowerPriceWad: lo,
            upperPriceWad: hi,
            keeperFeeBps: uint16(_bound(feeBps, 0, MAX_KEEPER_FEE_BPS)),
            maxSlippageBps: uint16(_bound(slippageBps, 100, 1_000)),
            interval: 0,
            lastExecuted: 0,
            active: false
        });
        vm.prank(h);
        try automator.placeOrder(o) returns (uint256 orderId) {
            ITriptychAutomator.Order memory stored = automator.getOrder(orderId);
            if (!stored.active || stored.owner != h || stored.id != id) _fail("placeRangeTrigger stored wrong order");
            _count("placeRangeTrigger");
        } catch (bytes memory err) {
            _checkNoPanic(err, "placeRangeTrigger panicked");
        }
    }

    function placeAutoCompound(uint256 actorSeed, uint256 idSeed, uint256 interval, uint256 feeBps, uint256 slippageBps)
        external
    {
        _freshen();
        if (ids.length == 0 || automator.ordersLength() >= MAX_ORDERS) return;
        uint256 id = ids[idSeed % ids.length];
        address h = _holderOf(id, actorSeed);
        if (h == address(0)) return;

        ITriptychAutomator.Order memory o = ITriptychAutomator.Order({
            owner: h,
            id: id,
            kind: ITriptychAutomator.OrderType.AutoCompound,
            priceToken: address(0),
            lowerPriceWad: 0,
            upperPriceWad: 0,
            keeperFeeBps: uint16(_bound(feeBps, 0, 500)),
            maxSlippageBps: uint16(_bound(slippageBps, 50, 1_000)),
            interval: uint32(_bound(interval, 0, 2 days)),
            lastExecuted: 0,
            active: false
        });
        vm.prank(h);
        try automator.placeOrder(o) returns (uint256 orderId) {
            ITriptychAutomator.Order memory stored = automator.getOrder(orderId);
            if (!stored.active || stored.keeperFeeBps == 0) _fail("placeAutoCompound stored invalid order");
            _count("placeAutoCompound");
        } catch (bytes memory err) {
            _checkNoPanic(err, "placeAutoCompound panicked");
        }
    }

    function cancelOrder(uint256 orderSeed) external {
        uint256 n = automator.ordersLength();
        if (n == 0) return;
        uint256 orderId = orderSeed % n;
        ITriptychAutomator.Order memory o = automator.getOrder(orderId);
        vm.prank(o.owner);
        try automator.cancelOrder(orderId) {
            if (automator.getOrder(orderId).active) _fail("cancelOrder left order active");
            _count("cancelOrder");
        } catch (bytes memory err) {
            _checkNoPanic(err, "cancelOrder panicked");
            _fail("owner cancelOrder reverted");
        }
    }

    function toggleAutomatorOperator(uint256 actorSeed) external {
        address a = actors[actorSeed % actors.length];
        bool current = positionManager.isOperator(a, address(automator));
        vm.prank(a);
        positionManager.setOperator(address(automator), !current);
        _count("toggleAutomatorOperator");
    }

    /// @notice Keeper executes a RangeTrigger order with real V3 swap routes (or intentionally empty routes)
    function executeRangeTrigger(uint256 orderSeed, bool emptySwaps) external {
        _placeStandIns();
        _freshen();
        uint256 orderId = _findOrder(orderSeed, ITriptychAutomator.OrderType.RangeTrigger);
        if (orderId == type(uint256).max) return;
        ITriptychAutomator.Order memory o = automator.getOrder(orderId);
        bool executableBefore = automator.canExecute(orderId);

        uint256 k0Before = token0.balanceOf(KEEPER);
        uint256 k1Before = token1.balanceOf(KEEPER);
        uint256 o0Before = token0.balanceOf(o.owner);
        uint256 o1Before = token1.balanceOf(o.owner);

        ITriptychAutomator.SwapParam[] memory swaps =
            emptySwaps ? new ITriptychAutomator.SwapParam[](0) : _closeSwaps(o);

        vm.prank(KEEPER);
        try automator.execute(orderId, swaps) {
            if (!executableBefore) _fail("executed a non-executable RangeTrigger");
            if (automator.getOrder(orderId).active) _fail("RangeTrigger remained active after execute");
            if (positionManager.balanceOf(o.owner, o.id) != 0) _fail("RangeTrigger left owner units");
            if (marketManager.hasDebt(o.owner, o.id)) _fail("RangeTrigger left owner debt");

            uint256 k0Gain = token0.balanceOf(KEEPER) - k0Before;
            uint256 k1Gain = token1.balanceOf(KEEPER) - k1Before;
            uint256 o0Gain = token0.balanceOf(o.owner) - o0Before;
            uint256 o1Gain = token1.balanceOf(o.owner) - o1Before;
            if (
                k0Gain * (BPS - o.keeperFeeBps) > o0Gain * o.keeperFeeBps
                    || k1Gain * (BPS - o.keeperFeeBps) > o1Gain * o.keeperFeeBps
            ) {
                _fail("RangeTrigger paid keeper above keeperFeeBps");
            }
            _count("executeRangeTrigger");
        } catch (bytes memory err) {
            _checkNoPanic(err, "executeRangeTrigger panicked");
        }
        _checkContractsEmpty();
    }

    /// @notice Keeper executes an AutoCompound order; must strictly add units and respect interval, price & fee caps
    function executeAutoCompound(uint256 orderSeed) external {
        _placeStandIns();
        _freshen();
        uint256 orderId = _findOrder(orderSeed, ITriptychAutomator.OrderType.AutoCompound);
        if (orderId == type(uint256).max) return;
        ITriptychAutomator.Order memory o = automator.getOrder(orderId);
        bool executableBefore = automator.canExecute(orderId);
        uint256 unitsBefore = positionManager.balanceOf(o.owner, o.id);
        (uint256 owed0, uint256 owed1) = adapter.feesOwed(o.owner, o.id);
        uint256 k0Before = token0.balanceOf(KEEPER);
        uint256 k1Before = token1.balanceOf(KEEPER);

        ITriptychAutomator.SwapParam[] memory swaps = new ITriptychAutomator.SwapParam[](0);
        vm.prank(KEEPER);
        try automator.execute(orderId, swaps) {
            if (!executableBefore) _fail("executed a non-executable AutoCompound");
            if (positionManager.balanceOf(o.owner, o.id) <= unitsBefore) {
                _fail("AutoCompound succeeded without adding units");
            }
            if (automator.getOrder(orderId).lastExecuted != block.timestamp) {
                _fail("AutoCompound didn't update lastExecuted");
            }
            uint256 k0Gain = token0.balanceOf(KEEPER) - k0Before;
            uint256 k1Gain = token1.balanceOf(KEEPER) - k1Before;
            // Fee previews round down by up to 2 wei vs booked collect
            if (k0Gain > (owed0 + 2) * o.keeperFeeBps / BPS + 1 || k1Gain > (owed1 + 2) * o.keeperFeeBps / BPS + 1) {
                _fail("AutoCompound paid keeper above keeperFeeBps");
            }
            if (_poolDeviationBps() > o.maxSlippageBps) {
                _fail("AutoCompound ran with pool price past maxSlippageBps");
            }
            _count("executeAutoCompound");
        } catch (bytes memory err) {
            _checkNoPanic(err, "executeAutoCompound panicked");
        }
        _checkContractsEmpty();
    }

    /// @notice Tests TriptychBaseRouter.swap with a partial-fill aggregator: unspent tokenIn must return to caller
    function partialFillSwap(uint256 actorSeed, uint256 amountIn, uint256 fillBps) external {
        _placeStandIns();
        address a = actors[actorSeed % actors.length];
        amountIn = _bound(amountIn, 100, 10e18);
        uint256 spend = amountIn * _bound(fillBps, 0, 10_000) / 10_000;
        uint256 minOut = 1e6;

        token0.mint(a, amountIn);
        uint256 bal0Before = token0.balanceOf(a);
        uint256 bal1Before = token1.balanceOf(a);

        bytes memory route = abi.encodePacked(
            KYBERSWAP,
            abi.encodeCall(PartialFillAggregator.partialSwap, (address(token0), spend, address(token1), minOut))
        );
        vm.prank(a);
        try router.swap(address(token0), address(token1), amountIn, minOut, route) returns (uint256 out) {
            if (out != minOut) _fail("partialFillSwap reported wrong amountOut");
            if (token0.balanceOf(a) != bal0Before - spend) _fail("partialFillSwap didn't return unspent tokenIn");
            if (token1.balanceOf(a) != bal1Before + minOut) _fail("partialFillSwap didn't pay tokenOut");
            if (token0.allowance(address(router), KYBERSWAP) != 0) _fail("router left aggregator approved");
            _count("partialFillSwap");
        } catch (bytes memory err) {
            _checkNoPanic(err, "partialFillSwap panicked");
            _fail("partialFillSwap reverted unexpectedly");
        }
        _checkContractsEmpty();
    }

    /// @notice Unauthorized calls against TriptychAutomator: spoofed owner, outsider cancel, raw lock callback, bad swap
    function adversarialAutomator(uint256 kind, uint256 victimSeed, uint256 orderSeed) external {
        _placeStandIns();
        _freshen();
        kind %= 5;
        address victim = actors[victimSeed % actors.length];
        if (kind == 0) {
            ITriptychAutomator.Order memory o = ITriptychAutomator.Order({
                owner: victim,
                id: 1,
                kind: ITriptychAutomator.OrderType.AutoCompound,
                priceToken: address(0),
                lowerPriceWad: 0,
                upperPriceWad: 0,
                keeperFeeBps: 100,
                maxSlippageBps: 500,
                interval: 1 hours,
                lastExecuted: 0,
                active: false
            });
            vm.prank(OUTSIDER);
            try automator.placeOrder(o) {
                _fail("outsider placed order for victim");
            } catch {}
        } else if (kind == 1) {
            uint256 n = automator.ordersLength();
            if (n == 0) return;
            vm.prank(OUTSIDER);
            try automator.cancelOrder(orderSeed % n) {
                _fail("outsider cancelled an order");
            } catch {}
        } else if (kind == 2) {
            vm.prank(OUTSIDER);
            try automator.unlockCallback("") {
                _fail("outsider called automator.unlockCallback");
            } catch {}
        } else if (kind == 3) {
            vm.prank(address(positionManager));
            try automator.unlockCallback("") {
                _fail("positionManager called automator.unlockCallback outside execute");
            } catch {}
        } else {
            uint256 orderId = _findOrder(orderSeed, ITriptychAutomator.OrderType.RangeTrigger);
            if (orderId == type(uint256).max || !automator.canExecute(orderId)) return;
            ITriptychAutomator.SwapParam[] memory badSwaps = new ITriptychAutomator.SwapParam[](1);
            badSwaps[0] = ITriptychAutomator.SwapParam({
                tokenIn: address(token0), tokenOut: address(junk), amountIn: 1, route: ""
            });
            vm.prank(KEEPER);
            try automator.execute(orderId, badSwaps) {
                _fail("automator accepted a swap into an unrelated token");
            } catch {}
        }
        _checkContractsEmpty();
        _count("adversarialAutomator");
    }

    /*  ================================================
                          PROPERTIES
        ================================================  */

    function property_noViolations() public view returns (bool) {
        return violations == 0;
    }

    function property_automatorAndRouterEmpty() public view returns (bool) {
        address a = address(automator);
        address r = address(router);
        return token0.balanceOf(a) == 0 && token1.balanceOf(a) == 0 && junk.balanceOf(a) == 0 && a.balance == 0
            && token0.balanceOf(r) == 0 && token1.balanceOf(r) == 0 && junk.balanceOf(r) == 0 && r.balance == 0
            && token0.allowance(r, KYBERSWAP) == 0 && token1.allowance(r, KYBERSWAP) == 0;
    }

    function property_coreSolvent() public view returns (bool) {
        for (uint256 i; i < ids.length; ++i) {
            uint256 sum;
            for (uint256 j; j < holders.length; ++j) {
                sum += positionManager.balanceOf(holders[j], ids[i]);
            }
            if (sum != positionManager.totalSupply(ids[i]) || sum != adapter.units(ids[i])) return false;
        }
        return _checkMarket(usdc) && _checkMarket(weth);
    }

    /*  ================================================
                            HELPERS
        ================================================  */

    /// @dev Medusa keeps `vm.etch` code only for the transaction that etches it, so router actions place the
    ///      partial-fill aggregator and Permit2 (Solady assumes Permit2 exists on chain id 1) before calling the router
    function _placeStandIns() internal {
        if (KYBERSWAP.code.length == 0) vm.etch(KYBERSWAP, address(new PartialFillAggregator()).code);
        if (SafeTransferLib.PERMIT2.code.length == 0) {
            vm.etch(SafeTransferLib.PERMIT2, address(new MockPermit2()).code);
        }
    }

    function _checkMarket(MockERC20 asset) internal view returns (bool) {
        Market.State memory m = marketManager.getMarket(Currency.wrap(address(asset)));
        if (m.totalBorrowAssets() > m.totalSupplyAssets) return false;
        if (asset.balanceOf(address(marketManager)) < m.totalSupplyAssets - m.totalBorrowAssets()) return false;
        uint256 principals;
        for (uint256 i; i < ids.length; ++i) {
            for (uint256 j; j < holders.length; ++j) {
                principals += marketManager.principalOf(holders[j], ids[i], Currency.wrap(address(asset)));
            }
        }
        if (principals != m.totalBorrowPrincipal) return false;
        uint256 supplyId = Currency.wrap(address(asset)).toId();
        uint256 shares = m.pendingReserveShares;
        for (uint256 j; j < holders.length; ++j) {
            shares += marketManager.balanceOf(holders[j], supplyId);
        }
        return shares == marketManager.totalSupply(supplyId);
    }

    function _closeSwaps(ITriptychAutomator.Order memory o)
        internal
        view
        returns (ITriptychAutomator.SwapParam[] memory swaps)
    {
        uint256 d0 = marketManager.debtOf(o.owner, o.id, Currency.wrap(address(token0)));
        uint256 d1 = marketManager.debtOf(o.owner, o.id, Currency.wrap(address(token1)));
        if (d0 > 0 && d1 == 0) {
            swaps = new ITriptychAutomator.SwapParam[](1);
            swaps[0] = ITriptychAutomator.SwapParam({
                tokenIn: address(token1),
                tokenOut: address(token0),
                amountIn: type(uint256).max,
                route: abi.encodePacked(address(token1), FEE, address(token0))
            });
        } else if (d1 > 0 && d0 == 0) {
            swaps = new ITriptychAutomator.SwapParam[](1);
            swaps[0] = ITriptychAutomator.SwapParam({
                tokenIn: address(token0),
                tokenOut: address(token1),
                amountIn: type(uint256).max,
                route: abi.encodePacked(address(token0), FEE, address(token1))
            });
        } else {
            swaps = new ITriptychAutomator.SwapParam[](0);
        }
    }

    function _findOrder(uint256 seed, ITriptychAutomator.OrderType kind) internal view returns (uint256) {
        uint256 n = automator.ordersLength();
        for (uint256 i; i < n; ++i) {
            uint256 id = (seed + i) % n;
            if (automator.getOrder(id).kind == kind) return id;
        }
        return type(uint256).max;
    }

    function _poolDeviationBps() internal view returns (uint256) {
        (uint160 sqrtP,,,,,,) = pool.slot0();
        uint256 oracleSqrt = _oracleSqrtPriceX96();
        uint256 ratio = FullMath.mulDiv(sqrtP, WAD, oracleSqrt);
        uint256 priceRatio = FullMath.mulDiv(ratio, ratio, WAD);
        uint256 deviation = priceRatio > WAD ? priceRatio - WAD : WAD - priceRatio;
        return deviation * BPS / WAD;
    }

    function _checkContractsEmpty() internal {
        if (!property_automatorAndRouterEmpty()) _fail("automator or router retained tokens or allowance");
    }

    function _oracleSqrtPriceX96() internal view returns (uint160) {
        (uint256 p0, uint8 d0) = UsdPrices.priceWithDecimals(ITriptychOracle(address(oracle)), address(token0));
        (uint256 p1, uint8 d1) = UsdPrices.priceWithDecimals(ITriptychOracle(address(oracle)), address(token1));
        return UsdPrices.sqrtPriceX96(p0, p1, d0, d1);
    }

    function _mintData(uint256 r, uint128 liquidity) internal view returns (bytes memory) {
        return abi.encode(
            UniswapV3Adapter.MintData({
                token0: address(token0),
                token1: address(token1),
                fee: FEE,
                tickLower: ranges[r][0],
                tickUpper: ranges[r][1],
                liquidity: liquidity
            })
        );
    }

    function _freshen() internal {
        ethFeed.set(ethFeed.answer(), block.timestamp);
        usdcFeed.set(usdcFeed.answer(), block.timestamp);
    }

    function _holderOf(uint256 id, uint256 seed) internal view returns (address) {
        for (uint256 i; i < actors.length; ++i) {
            address a = actors[(seed + i) % actors.length];
            if (positionManager.balanceOf(a, id) > 0) return a;
        }
        return address(0);
    }

    function _debtorOf(uint256 id, uint256 seed) internal view returns (address) {
        for (uint256 i; i < actors.length; ++i) {
            address a = actors[(seed + i) % actors.length];
            if (marketManager.hasDebt(a, id)) return a;
        }
        return address(0);
    }

    function _checkNoPanic(bytes memory err, string memory reason) internal {
        if (err.length >= 4) {
            bytes4 sel;
            assembly ("memory-safe") {
                sel := mload(add(err, 32))
            }
            if (sel == PANIC_SELECTOR) _fail(reason);
        }
    }

    function _fail(string memory reason) internal {
        ++violations;
        lastViolation = reason;
    }

    function _count(bytes32 name) internal {
        ++calls[name];
        ++totalCalls;
    }

    function _bound(uint256 x, uint256 lo, uint256 hi) internal pure returns (uint256) {
        return lo + x % (hi - lo + 1);
    }
}
