// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {FeeLedger} from "../../src/adapters/FeeLedger.sol";
import {TriptychMarketManager} from "../../src/core/TriptychMarketManager.sol";
import {TriptychPositionManager} from "../../src/core/TriptychPositionManager.sol";
import {ITriptychAdapter} from "../../src/interfaces/ITriptychAdapter.sol";
import {ITriptychAdapterViews} from "../../src/interfaces/ITriptychAdapterViews.sol";
import {ITriptychOracle} from "../../src/interfaces/ITriptychOracle.sol";
import {ITriptychRangeAdapter} from "../../src/interfaces/ITriptychRangeAdapter.sol";
import {Shape} from "../../src/interfaces/ITriptychRangeAdapter.sol";
import {ITriptychRouter} from "../../src/interfaces/ITriptychRouter.sol";
import {Market} from "../../src/libraries/Market.sol";
import {LiquidityAmounts} from "../../src/libraries/uniswap/LiquidityAmounts.sol";
import {TriptychFactory} from "../../src/modules/TriptychFactory.sol";
import {TriptychOracle} from "../../src/modules/TriptychOracle.sol";
import {TriptychRiskConfig} from "../../src/modules/TriptychRiskConfig.sol";
import {MarketManagerDeployer} from "../../src/modules/deployers/MarketManagerDeployer.sol";
import {PositionManagerDeployer} from "../../src/modules/deployers/PositionManagerDeployer.sol";
import {Currency} from "../../src/types/Currency.sol";
import {HealthResult} from "../../src/types/HealthResult.sol";
import {lockLiquidator} from "../utils/LockLiquidator.sol";
import {RouterPlan} from "../utils/RouterPlan.sol";
import {UsdPrices} from "../utils/UsdPrices.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {Vm} from "forge-std/Vm.sol";

interface IFeeAdapter {
    function units(uint256 lpId) external view returns (uint256);
    function feesOwed(address account, uint256 lpId) external view returns (uint256 fee0, uint256 fee1);
    function feeGrowth(uint256 lpId) external view returns (uint256 growth0X128, uint256 growth1X128);
    function collectFees(address account, uint256 lpId, address to) external returns (uint256 fee0, uint256 fee1);
}

/**
 *  @notice The core and a real adapter on a fork, against real pools, driven by random actions of 20 borrowers, 10
 *          lenders and 3 liquidators, straight on the core and through the DEX's router (leveraged opens,
 *          leveraging up, deleveraging, closing, flash liquidations, its swaps in the positions' own pool). One handler
 *          for every DEX: a subclass names the pools, how to mint in them, how to swap and route, and how time moves.
 *
 *          Every action runs `watched`, which checks after it that no account but the one acting lost fees or rewards
 *          owed or saw its wallet move, and that every account is owed exactly its pro-rata share of its positions'
 *          fees and (Aero) rewards: a shadow ledger credits each holder its units × the growth over every action, at
 *          the units it held before that action (growth an action books, as a seize or a collect, was earned before
 *          it). Liquidations, partial and full, are checked where they happen; what must hold between
 *          calls is in `checkAll`.
 */
abstract contract ForkHandler is StdCheats {
    using Market for Market.State;

    using RouterPlan for RouterPlan.Plan;

    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant DAO = address(0xDA0);
    address internal constant STRANGER = address(0x5794);
    /// @dev Where redeems send their tokens: a full redeem pays fees and rewards to the account, never there
    address internal constant RECIPIENT = address(0x7EC1);
    uint256 internal constant BORROWERS = 20;
    uint256 internal constant LENDERS = 10;
    uint256 internal constant LIQUIDATORS = 3;
    uint256 internal constant MAX_IDS = 12;
    uint256 internal constant PENALTY_WAD = 1.05e18;
    uint256 internal constant Q128 = 1 << 128;
    /// @dev Fee previews round down a wei per pool read
    uint256 internal constant FEE_TOLERANCE = 2;

    struct Pool {
        address token0;
        address token1;
        int24 spacing;
        uint256 unit0;
        uint256 unit1;
    }

    /// @dev Three slots: the two tokens' fees, then rewards (zero where the DEX pays none)
    struct Snapshot {
        uint256[3][] owed;
        uint256[] units;
        uint256[] balances;
        uint256[] projected;
        uint256 ids;
    }

    /// @dev What an action paid an account from a position, and which slots it settled
    struct Payout {
        address account;
        uint256 id;
        uint256[3] paid;
        bool[3] settles;
    }

    TriptychFactory public factory;
    TriptychOracle public oracle;
    TriptychRiskConfig public risk;
    TriptychMarketManager public marketManager;
    TriptychPositionManager public positionManager;
    IFeeAdapter public adapter;
    ITriptychRouter public router;

    address public volatileToken;
    address public stable;
    address internal volatileFeed;
    address internal stableFeed;
    uint256 public volatilePrice;
    uint256 internal basePrice;

    /// @dev Borrowers, then liquidators, then the DAO (which a write-off pays): everyone who can hold units
    address[] public accounts;
    address[] public lenders;
    address[] public tokens;
    uint256[] public ids;
    mapping(uint256 id => uint256) public poolOf;

    /// @dev The shadow ledger: each account's fair amounts owed, × 2^128, and each position's growth when last read
    mapping(address account => mapping(uint256 id => uint256[3])) internal fairQ;
    /// @dev The part of `fairQ` earned since the account's own last checkpoint: a seize moves the seized units' part
    ///      of it to the liquidator, and the account's next checkpoint makes it its own
    mapping(address account => mapping(uint256 id => uint256[3])) internal openQ;
    /// @dev Each account's bookmarks (fee0, fee1, rewards) when the shadow last looked: one that moved is a checkpoint
    mapping(address account => mapping(uint256 id => uint256[3])) internal seenMarks;

    /// @dev A seize this action made: `units` of the `held` the borrower had went to `to`
    struct Seize {
        address from;
        address to;
        uint256 id;
        uint256 units;
        uint256 held;
    }

    Seize[] internal seizes;
    mapping(uint256 id => uint256[3]) internal lastGrowth;
    Payout[] internal payouts;
    uint256 public actions;
    uint256 public maxFeeDrift;
    uint256 internal _actionDepth;

    uint256 public violations;
    string public lastViolation;
    mapping(bytes32 => uint256) public calls;

    constructor(address volatile_, address volatileFeed_, address stable_, address stableFeed_) {
        (volatileToken, volatileFeed, stable, stableFeed) = (volatile_, volatileFeed_, stable_, stableFeed_);
        factory = new TriptychFactory(
            address(this),
            address(0x6A6D),
            DAO,
            address(new MarketManagerDeployer()),
            address(new PositionManagerDeployer())
        );
        oracle = TriptychOracle(factory.oracle());
        risk = TriptychRiskConfig(factory.riskConfig());
        (, int256 answer,,,) = AggregatorV3Interface(volatileFeed).latestRoundData();
        (volatilePrice, basePrice) = (uint256(answer), uint256(answer));
        _refresh();
        for (uint256 i; i < _borrowers(); ++i) {
            accounts.push(address(uint160(0xB0000 + i)));
        }
        for (uint256 i; i < _liquidators(); ++i) {
            accounts.push(address(uint160(0x11D00 + i)));
        }
        accounts.push(DAO);
        for (uint256 i; i < _lenders(); ++i) {
            lenders.push(address(uint160(0x1E000 + i)));
        }
    }

    /// @dev Called by the subclass once the adapter is deployed: the market, its first lenders, the tokens watched
    function _wire(address adapter_, address marketManager_, address positionManager_) internal {
        adapter = IFeeAdapter(adapter_);
        marketManager = TriptychMarketManager(marketManager_);
        positionManager = TriptychPositionManager(positionManager_);
        marketManager.createMarket(Currency.wrap(stable));
        marketManager.setReserveFactor(Currency.wrap(stable), 0.1e18);
        for (uint256 i; i < _lenders(); ++i) {
            _supply(lenders[i], 200_000 * 10 ** IERC20Metadata(stable).decimals());
        }
        for (uint256 p; p < _poolCount(); ++p) {
            Pool memory pool = _pool(p);
            _addToken(pool.token0);
            _addToken(pool.token1);
        }
        if (_rewardToken() != address(0)) _addToken(_rewardToken());
    }

    /// @dev Called by the subclass with its DEX's router: borrowers and liquidators approve it and make it their operator
    function _wireRouter(address router_) internal {
        router = ITriptychRouter(router_);
        for (uint256 a; a < _borrowers() + _liquidators(); ++a) {
            vm.startPrank(accounts[a]);
            positionManager.setOperator(router_, true);
            for (uint256 t; t < tokens.length; ++t) {
                IERC20(tokens[t]).approve(router_, type(uint256).max);
            }
            vm.stopPrank();
        }
    }

    function borrowerCount() external pure returns (uint256) {
        return _borrowers();
    }

    /*  ================================================
                        WHAT A DEX DEFINES
        ================================================  */

    function _poolCount() internal view virtual returns (uint256);
    function _pool(uint256 p) internal view virtual returns (Pool memory);
    function _tick(uint256 p) internal view virtual returns (int24);
    function _mintData(uint256 p, int24 lower, int24 upper, bool stake) internal view virtual returns (bytes memory);
    function _swap(uint256 p, bool zeroForOne, uint256 amountIn) internal virtual;
    /// @dev Where `_swap` delivers what it buys
    function _swapper() internal view virtual returns (address);
    /// @dev The router's route from `tokenIn` to `tokenOut` through pool `p`
    function _route(uint256 p, address tokenIn, address tokenOut) internal view virtual returns (bytes memory);

    /// @dev What the adapter books as held of `token`: it holds exactly this between calls
    function _held(address token) internal view virtual returns (uint256);

    function _onWait(uint256 blocks) internal virtual {}

    function _hasSeparateFees() internal pure virtual returns (bool) {
        return true;
    }

    function hasSeparateFees() external pure returns (bool) {
        return _hasSeparateFees();
    }

    function _feeGrowth(uint256 id) internal view virtual returns (uint256, uint256) {
        return adapter.feeGrowth(id);
    }

    function _rewardToken() internal view virtual returns (address) {}
    function _rewardGrowth(uint256 id) internal view virtual returns (uint256) {}
    function _rewardsOwed(address account, uint256 id) internal view virtual returns (uint256) {}

    /// @dev Rewards owed of what the DEX paid so far, the shadow's measure: what it hasn't paid can still be cancelled,
    ///      and a seize moves it with the units
    function _rewardsBooked(address account, uint256 id) internal view virtual returns (uint256) {
        return _rewardsOwed(account, id);
    }

    function _rewardsOwedOnExit(address account, uint256 id) internal view virtual returns (uint256) {
        return _rewardsOwed(account, id);
    }
    function _extraStep(uint256 kind, uint256 x) internal virtual {}

    /// @dev How many kinds of step there are: 22 for every DEX, then the DEX's own from kind 17 of `_extraStep`
    function _stepKinds() internal view virtual returns (uint256) {
        return 25;
    }
    function _extraChecks() internal view virtual {}
    /// @dev Whether the adapter's rewards ran short of what's owed (Aero: deferred by a gauge that can't mint), so
    ///      a payout may leave rewards owed for a later claim
    function _rewardsShort(address, uint256) internal view virtual returns (bool) {}

    /// @dev What the DEX says it would pay the position now, unbooked: an account's rewards view follows it down
    ///      when the DEX lowers it and nobody was checkpointed above (nothing credited, nothing taken)
    function _projectedRewards(uint256) internal view virtual returns (uint256) {}

    function _minVolatilePct() internal pure virtual returns (uint256) {
        return 50;
    }

    function _canDonateLiquidity() internal pure virtual returns (bool) {
        return false;
    }

    function canDonateLiquidity() external pure returns (bool) {
        return _canDonateLiquidity();
    }

    function _donateLiquidity(uint256, uint256) internal virtual returns (bool) {
        return false;
    }

    function _borrowers() internal pure virtual returns (uint256) {
        return BORROWERS;
    }

    function _liquidators() internal pure virtual returns (uint256) {
        return LIQUIDATORS;
    }

    function _lenders() internal pure virtual returns (uint256) {
        return LENDERS;
    }

    function _maxIds() internal pure virtual returns (uint256) {
        return MAX_IDS;
    }

    function _placeStandIns() internal virtual {}
    function _afterAction() internal virtual {}
    function _prepareUnwind() internal virtual {}
    function _unwindExtra() internal virtual {}

    /*  ================================================
                         BORROWER ACTIONS
        ================================================  */

    modifier watched(address actor) {
        ++_actionDepth;
        _placeStandIns();
        Snapshot memory before = _snapshot();
        _;
        _settleShadow(before, false);
        _compare(before, actor);
        delete seizes;
        ++actions;
        if (--_actionDepth == 0) _afterAction();
    }

    /// @dev For a router action whose units change before its swap (a redeem or a seize, then a swap in the same
    ///      pool): the swap's fees went to the units held after
    modifier watchedAfter(address actor) {
        ++_actionDepth;
        _placeStandIns();
        Snapshot memory before = _snapshot();
        _;
        _settleShadow(before, true);
        _compare(before, actor);
        delete seizes;
        ++actions;
        if (--_actionDepth == 0) _afterAction();
    }

    function open(uint256 actorSeed, uint256 poolSeed, bool stake, uint256 width, uint256 size)
        public
        watched(accounts[actorSeed % _borrowers()])
    {
        if (ids.length == _maxIds()) return;
        _refresh();
        address actor = accounts[actorSeed % _borrowers()];
        uint256 p = poolSeed % _poolCount();
        Pool memory pool = _pool(p);
        size = 1 + size % 100;
        _fund(pool.token0, size * pool.unit0);
        _fund(pool.token1, size * pool.unit1);
        bytes memory data = _mintData(p, width, stake);
        vm.prank(actor);
        try positionManager.open(address(adapter), actor, actor, data) returns (
            uint256 id, uint256, address, address, uint256, uint256
        ) {
            ids.push(id);
            poolOf[id] = p;
            ++calls[keccak256("open")];
        } catch {}
        _sweep(pool.token0, pool.token1, actor);
    }

    function increase(uint256 idSeed, uint256 holderSeed, uint256 size) public {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        address holder = _holder(id, holderSeed);
        if (holder == address(0)) return;
        _increase(id, holder, size);
    }

    function _increase(uint256 id, address holder, uint256 size) internal watched(holder) {
        _refresh();
        Pool memory pool = _pool(poolOf[id]);
        size = 1 + size % 50;
        _fund(pool.token0, size * pool.unit0);
        _fund(pool.token1, size * pool.unit1);
        vm.prank(holder);
        try positionManager.increaseLiquidity(holder, id, holder, "") {
            ++calls[keccak256("increase")];
        } catch {}
        _sweep(pool.token0, pool.token1, holder);
    }

    function redeem(uint256 idSeed, uint256 holderSeed, uint256 fraction) public {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        address holder = _holder(id, holderSeed);
        if (holder == address(0)) return;
        uint256 units = positionManager.balanceOf(holder, id);
        _redeem(id, holder, fraction % 3 == 0 ? units : 1 + units * (fraction % 100) / 100);
    }

    /// @dev The tokens go to RECIPIENT; a redeem of all an account's units pays its fees and rewards to the account
    ///      itself (what its wallet got); a partial one pays none
    function _redeem(uint256 id, address holder, uint256 amount) internal watched(holder) {
        _refresh();
        bool exits = amount == positionManager.balanceOf(holder, id);
        Pool memory pool = _pool(poolOf[id]);
        address reward = _rewardToken();
        bool rewardPool = pool.token0 == reward || pool.token1 == reward;
        uint256[3] memory owed = _owedOnExit(holder, id);
        uint256[3] memory before = _walletOf(id, holder);
        uint256[3] memory sent = _walletOf(id, RECIPIENT);
        vm.prank(holder);
        try positionManager.redeem(holder, id, amount, RECIPIENT, "") returns (uint256 amount0, uint256 amount1) {
            ++calls[keccak256(_isLiquidator(holder) ? bytes("exit") : bytes("redeem"))];
            uint256[3] memory recipient = _walletOf(id, RECIPIENT);
            if (recipient[0] - sent[0] != amount0 || recipient[1] - sent[1] != amount1) {
                _fail("the recipient got more or less than the liquidity's tokens");
            }
            if (!rewardPool && recipient[2] != sent[2]) _fail("rewards went to the redeem's recipient");
            if (exits) return _recordPayout(id, holder, owed, before);
            uint256[3] memory wallet = _walletOf(id, holder);
            if (wallet[0] != before[0] || wallet[1] != before[1] || (!rewardPool && wallet[2] != before[2])) {
                _fail("a partial redeem paid fees or rewards");
            }
        } catch {}
    }

    /// @dev What `holder`'s wallet got since `before` is a payout of everything it was owed. In a pool of the reward
    ///      token the two arrive as one amount, split fees first
    function _recordPayout(uint256 id, address holder, uint256[3] memory owed, uint256[3] memory before) internal {
        Pool memory pool = _pool(poolOf[id]);
        address reward = _rewardToken();
        uint256[3] memory paid = _walletOf(id, holder);
        paid[0] -= before[0];
        paid[1] -= before[1];
        paid[2] = pool.token0 == reward || pool.token1 == reward ? 0 : paid[2] - before[2];
        for (uint256 k; k < 2; ++k) {
            if ((k == 0 ? pool.token0 : pool.token1) != reward) continue;
            paid[2] = paid[k] > owed[k] ? paid[k] - owed[k] : 0;
            paid[k] -= paid[2];
        }
        for (uint256 k; k < 3; ++k) {
            if (paid[k] + FEE_TOLERANCE < owed[k] && !(k == 2 && _rewardsShort(holder, id))) {
                _fail("paid less than the fees or rewards owed");
            }
        }
        payouts.push(Payout(holder, id, paid, [true, true, true]));
    }

    function _walletOf(uint256 id, address holder) internal view returns (uint256[3] memory w) {
        Pool memory pool = _pool(poolOf[id]);
        address reward = _rewardToken();
        w[0] = IERC20(pool.token0).balanceOf(holder);
        w[1] = IERC20(pool.token1).balanceOf(holder);
        if (reward != address(0)) w[2] = IERC20(reward).balanceOf(holder);
    }

    function borrow(uint256 idSeed, uint256 holderSeed, uint256 pct) public {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        address holder = _holder(id, holderSeed);
        if (holder == address(0) || _isLiquidator(holder) || holder == DAO) return;
        _borrow(id, holder, pct);
    }

    function _borrow(uint256 id, address holder, uint256 pct) internal watched(holder) {
        _refresh();
        (uint256 price, uint8 decimals) = UsdPrices.priceWithDecimals(ITriptychOracle(address(oracle)), stable);
        uint256 value = positionManager.health(holder, id).collateralUsdWad;
        uint256 amount = value * (10 + pct % 70) / 100 * 10 ** decimals / price;
        if (amount == 0) return;
        vm.prank(holder);
        try positionManager.borrow(holder, id, Currency.wrap(stable), amount, holder) {
            ++calls[keccak256("borrow")];
        } catch {}
    }

    function repay(uint256 idSeed, uint256 holderSeed, uint256 fraction) public {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        address debtor = _debtor(id, holderSeed);
        if (debtor == address(0)) return;
        uint256 debt = marketManager.debtOf(debtor, id, Currency.wrap(stable));
        _repay(id, debtor, fraction % 2 == 0 ? debt : 1 + debt * (fraction % 100) / 100);
    }

    function _repay(uint256 id, address debtor, uint256 amount) internal watched(debtor) {
        _refresh();
        _deal(stable, debtor, IERC20(stable).balanceOf(debtor) + amount);
        vm.startPrank(debtor);
        IERC20(stable).approve(address(marketManager), amount);
        try marketManager.repay(debtor, id, Currency.wrap(stable), amount) {
            ++calls[keccak256("repay")];
        } catch {}
        vm.stopPrank();
    }

    /// @dev The first account from the seed that is owed fees there, or the seed's own if none is
    function collectFees(uint256 idSeed, uint256 accountSeed) public {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        address account = accounts[accountSeed % accounts.length];
        for (uint256 k; k < accounts.length; ++k) {
            address a = accounts[(accountSeed % accounts.length + k) % accounts.length];
            (uint256 f0, uint256 f1) = adapter.feesOwed(a, id);
            if (f0 + f1 > 0) {
                account = a;
                break;
            }
        }
        _collect(id, account);
    }

    /// @dev Every account collects in every position: what each is owed is always there to pay
    function everyoneCollects() public {
        ++_actionDepth;
        for (uint256 i; i < ids.length; ++i) {
            for (uint256 a; a < accounts.length; ++a) {
                if (positionManager.balanceOf(accounts[a], ids[i]) == 0) {
                    (uint256 f0, uint256 f1) = adapter.feesOwed(accounts[a], ids[i]);
                    if (f0 + f1 == 0) continue;
                }
                _collect(ids[i], accounts[a]);
            }
        }
        ++calls[keccak256("everyoneCollects")];
        if (--_actionDepth == 0) {
            _placeStandIns();
            _afterAction();
        }
    }

    function _collect(uint256 id, address account) internal watched(account) {
        _refresh();
        (uint256 owed0, uint256 owed1) = adapter.feesOwed(account, id);
        vm.prank(account);
        try adapter.collectFees(account, id, account) returns (uint256 paid0, uint256 paid1) {
            if (paid0 + FEE_TOLERANCE < owed0 || paid1 + FEE_TOLERANCE < owed1) _fail("collect paid less than owed");
            payouts.push(Payout(account, id, [paid0, paid1, 0], [true, true, false]));
            if (owed0 + owed1 > 0) ++calls[keccak256("collectFees")];
        } catch {
            _fail("collectFees reverted");
        }
    }

    /// @dev Someone who holds nothing collects from a position, then for a holder without being its operator
    function strangerCollects(uint256 idSeed) public watched(STRANGER) {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        vm.prank(STRANGER);
        try adapter.collectFees(STRANGER, id, STRANGER) returns (uint256 paid0, uint256 paid1) {
            if (paid0 + paid1 > 0) _fail("a stranger collected fees");
        } catch {}
        address holder = _holder(id, idSeed);
        if (holder == address(0)) return;
        vm.prank(STRANGER);
        try adapter.collectFees(holder, id, STRANGER) returns (uint256 paid0, uint256 paid1) {
            if (_hasSeparateFees() || paid0 + paid1 > 0) _fail("a stranger collected a holder's fees");
        } catch {}
        ++calls[keccak256("stranger")];
    }

    /// @notice Third-party DEX-level liquidity donation directly into an opened position's DEX pool/NFT (v3 range
    ///         mint, Aero unstaked NFT increaseLiquidity, v2 LP token mint to adapter). Must never corrupt units,
    ///         health, or another holder's fees/rewards
    function donateLiquidity(uint256 idSeed, uint256 amountSeed) public watched(address(0)) {
        if (ids.length == 0 || !_canDonateLiquidity()) return;
        _refresh();
        uint256 id = ids[idSeed % ids.length];
        if (_donateLiquidity(id, amountSeed)) ++calls[keccak256("donateLiquidity")];
    }

    /*  ================================================
                          ROUTER ACTIONS
        ================================================  */

    /// @notice A leveraged open in one transaction, as the app does it: margin pulled, a borrow against the next id,
    ///         half of it swapped in the position's own pool, then the open with everything the router holds
    function routerOpen(uint256 actorSeed, uint256 poolSeed, bool stake, uint256 width, uint256 size, uint256 lev)
        public
        watched(accounts[actorSeed % _borrowers()])
    {
        if (ids.length == _maxIds()) return;
        _refresh();
        address actor = accounts[actorSeed % _borrowers()];
        uint256 p = poolSeed % _poolCount();
        RouterPlan.Plan memory plan = _leveragedOpen(actor, p, _mintData(p, width, stake), 1 + size % 100, lev);
        uint256 next = positionManager.nextPositionId(address(adapter));
        if (!_execute(actor, plan)) return;
        ids.push(next);
        poolOf[next] = p;
        ++calls[keccak256("routerOpen")];
    }

    /// @dev Funds the margin (`size` units of each token) and plans the borrow of 10% to 120% of about its worth
    ///      (twice its stable side), half swapped, and the open
    function _leveragedOpen(address actor, uint256 p, bytes memory data, uint256 size, uint256 lev)
        internal
        returns (RouterPlan.Plan memory plan)
    {
        Pool memory pool = _pool(p);
        _deal(pool.token0, actor, IERC20(pool.token0).balanceOf(actor) + size * pool.unit0);
        _deal(pool.token1, actor, IERC20(pool.token1).balanceOf(actor) + size * pool.unit1);
        uint256 borrowed = size * (pool.token0 == stable ? pool.unit0 : pool.unit1) * 2 * (10 + lev % 111) / 100;
        address other = _other(pool);
        plan = plan.pull(pool.token0, size * pool.unit0);
        plan = plan.pull(pool.token1, size * pool.unit1);
        plan = plan.borrow(0, stable, borrowed);
        plan = plan.swap(stable, other, borrowed / 2, 0, _route(p, stable, other));
        plan = plan.open(data, pool.token0, pool.token1);
    }

    /// @notice Leverage up: borrow more against the position, swap half in its pool, add it all
    function leverUp(uint256 idSeed, uint256 holderSeed, uint256 lev) public {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        address holder = _holder(id, holderSeed);
        if (holder == address(0) || _isLiquidator(holder) || holder == DAO) return;
        _leverUp(id, holder, lev);
    }

    function _leverUp(uint256 id, address holder, uint256 lev) internal watched(holder) {
        _refresh();
        uint256 p = poolOf[id];
        address other = _other(_pool(p));
        (uint256 price, uint8 decimals) = UsdPrices.priceWithDecimals(ITriptychOracle(address(oracle)), stable);
        uint256 amount =
            positionManager.health(holder, id).collateralUsdWad * (5 + lev % 60) / 100 * 10 ** decimals / price;
        if (amount == 0) return;
        RouterPlan.Plan memory plan;
        plan = plan.borrow(id, stable, amount);
        plan = plan.swap(stable, other, amount / 2, 0, _route(p, stable, other));
        plan = plan.increase(id, RouterPlan.ALL, RouterPlan.ALL, 0, 0);
        if (_execute(holder, plan)) ++calls[keccak256("leverUp")];
    }

    /// @notice Deleverage: redeem part of the position, swap what isn't the stable into it, repay with all of it. A
    ///         partial redeem pays no fees or rewards: the shadow ledger catches one that does. The stable comes back
    ///         to the user only once the debt is gone
    function deleverage(uint256 idSeed, uint256 holderSeed, uint256 fraction) public {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        address holder = _holder(id, holderSeed);
        if (holder == address(0) || holder == DAO) return;
        uint256 units = positionManager.balanceOf(holder, id);
        if (units < 2) return;
        _deleverage(id, holder, 1 + (units - 2) * (fraction % 100) / 100);
    }

    function _deleverage(uint256 id, address holder, uint256 units) internal watchedAfter(holder) {
        _refresh();
        uint256 p = poolOf[id];
        address other = _other(_pool(p));
        RouterPlan.Plan memory plan;
        plan = plan.redeem(id, units, 0, 0);
        plan = plan.swap(other, stable, RouterPlan.ALL, 0, _route(p, other, stable));
        plan = plan.repay(id, stable, RouterPlan.ALL);
        uint256 cash = IERC20(stable).balanceOf(holder);
        if (!_execute(holder, plan)) return;
        if (marketManager.hasDebt(holder, id) && IERC20(stable).balanceOf(holder) != cash) {
            _fail("a deleverage kept debt and paid back the stable");
        }
        ++calls[keccak256("deleverage")];
    }

    /// @notice Close: redeem every unit, buy back exactly the debt in the position's pool, repay it. Leaving pays the
    ///         account everything it is owed there. A position worth twice its debt at the pool's price (what a close
    ///         sells at) must close, unless the pool runs out of the stable before it has sold the whole debt
    function routerClose(uint256 idSeed, uint256 holderSeed) public {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        address holder = _holder(id, holderSeed);
        if (holder == address(0) || holder == DAO) return;
        _routerClose(id, holder);
    }

    function _routerClose(uint256 id, address holder) internal watchedAfter(holder) {
        _refresh();
        uint256 p = poolOf[id];
        address other = _other(_pool(p));
        uint256[3] memory owed = _owedOnExit(holder, id);
        uint256 debt = marketManager.debtOf(holder, id, Currency.wrap(stable));
        // Read before the close: a failed one reverts, so the depth is the same after
        bool mustClose = debt * 2 < _poolWorth(id, holder) && _stableDepth(p) >= debt;
        RouterPlan.Plan memory plan;
        plan = plan.redeem(id, RouterPlan.ALL, 0, 0);
        plan = plan.swapForDebt(id, stable, other, RouterPlan.ALL, _route(p, other, stable));
        plan = plan.repay(id, stable, RouterPlan.ALL);
        if (!_execute(holder, plan)) {
            if (mustClose) _fail("a well-covered position couldn't close");
            return;
        }
        _exited(id, holder, owed);
        if (marketManager.hasDebt(holder, id)) _fail("a close left debt");
        ++calls[keccak256("routerClose")];
    }

    /// @notice A flash liquidation with no capital: seize, redeem every unit the liquidator holds, sell the rest for
    ///         the stable; the router settles the repayment from what the swap bought
    function routerLiquidate(uint256 idSeed, uint256 holderSeed, uint256 liquidatorSeed, uint256 mode) public {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        address borrower = _debtor(id, holderSeed);
        if (borrower == address(0)) return;
        _routerLiquidate(id, borrower, accounts[_borrowers() + liquidatorSeed % _liquidators()], mode % 3);
    }

    function _routerLiquidate(uint256 id, address borrower, address liquidator, uint256 mode)
        internal
        watchedAfter(liquidator)
    {
        _refresh();
        uint256 debt = marketManager.debtOf(borrower, id, Currency.wrap(stable));
        uint256 units = positionManager.balanceOf(borrower, id);
        bool liquidatable = positionManager.health(borrower, id).minSurplusUsdWad < 0;
        uint256[3] memory owed = _owedOnExit(liquidator, id);
        uint256 mine = positionManager.balanceOf(liquidator, id);
        if (!_execute(liquidator, _flashLiquidation(id, borrower, mode, debt))) return;
        // The redeem after the seize unstakes: the DEX pays rewards to the units held then
        uint256 left = positionManager.balanceOf(borrower, id);
        if (left < units) seizes.push(Seize(borrower, liquidator, id, units - left, units));
        rewardUnits.push(RewardUnits(borrower, id, left));
        rewardUnits.push(RewardUnits(liquidator, id, mine + units - left));
        if (!liquidatable) _fail("liquidated a healthy position");
        if (positionManager.balanceOf(borrower, id) >= units) _fail("a liquidation seized nothing");
        if (marketManager.debtOf(borrower, id, Currency.wrap(stable)) >= debt) _fail("a liquidation repaid nothing");
        _checkWrittenOff(id, borrower);
        _exited(id, liquidator, owed);
        ++calls[keccak256("routerLiquidate")];
    }

    /// @dev Seize (mode 0: the whole debt; 1: half; 2: a sliver), redeem every unit held, sell the rest for the stable
    function _flashLiquidation(uint256 id, address borrower, uint256 mode, uint256 debt)
        internal
        view
        returns (RouterPlan.Plan memory plan)
    {
        uint256 p = poolOf[id];
        address other = _other(_pool(p));
        plan = plan.liquidate(
            borrower, id, stable, mode == 0 ? type(uint256).max : mode == 1 ? debt / 2 + 1 : debt / 50 + 1
        );
        plan = plan.redeem(id, RouterPlan.ALL, 0, 0);
        plan = plan.swap(other, stable, RouterPlan.ALL, 0, _route(p, other, stable));
    }

    /// @dev `holder` redeemed every unit inside a router call: everything it was owed is paid (to it, mixed in its
    ///      wallet with what the router swept back, so the payout is read from the adapter)
    function _exited(uint256 id, address holder, uint256[3] memory owed) internal {
        if (positionManager.balanceOf(holder, id) != 0) _fail("an exit left units");
        uint256[3] memory left = _owed(holder, id);
        for (uint256 k; k < 3; ++k) {
            if (left[k] > FEE_TOLERANCE && !(k == 2 && _rewardsShort(holder, id))) {
                _fail("an exit left fees or rewards owed");
            }
            owed[k] = owed[k] > left[k] ? owed[k] - left[k] : 0;
        }
        payouts.push(Payout(holder, id, owed, [true, true, true]));
    }

    /// @dev Runs the plan for `user`; the router must hold nothing after, whether it went through or reverted
    function _execute(address user, RouterPlan.Plan memory plan) internal returns (bool ok) {
        vm.prank(user);
        try router.execute(plan.actions, plan.params, block.timestamp, false) {
            ok = true;
        } catch {}
        for (uint256 t; t < tokens.length; ++t) {
            if (IERC20(tokens[t]).balanceOf(address(router)) != 0) _fail("the router kept tokens");
        }
        if (address(router).balance != 0) _fail("the router kept ETH");
    }

    /// @dev What `holder`'s share of the position is worth in the stable, at the pool's price
    function _poolWorth(uint256 id, address holder) internal view returns (uint256) {
        Shape memory sh = ITriptychRangeAdapter(address(adapter)).shape(id);
        uint160 sqrtP = ITriptychAdapterViews(address(adapter)).poolSqrtPriceX96(id);
        uint128 liquidity =
            uint128(FullMath.mulDiv(sh.liquidity, positionManager.balanceOf(holder, id), adapter.units(id)));
        (uint256 a0, uint256 a1) = LiquidityAmounts.getAmountsForLiquidity(sqrtP, sh.sqrtPaX96, sh.sqrtPbX96, liquidity);
        uint256 priceX128 = FullMath.mulDiv(sqrtP, sqrtP, 1 << 64);
        return
            sh.token0 == stable ? a0 + FullMath.mulDiv(a1, Q128, priceX128) : a1 + FullMath.mulDiv(a0, priceX128, Q128);
    }

    /// @dev The most of the stable pool `p` sells for its other token, probed in a snapshot. Taken before a close, it
    ///      counts the position's own stable, which the close holds before it buys: it can buy back a debt up to this
    function _stableDepth(uint256 p) internal returns (uint256 out) {
        uint256 snapshot = vm.snapshotState();
        uint256 before = IERC20(stable).balanceOf(_swapper());
        _swap(p, _pool(p).token0 != stable, 1e36);
        out = IERC20(stable).balanceOf(_swapper()) - before;
        vm.revertToState(snapshot);
    }

    /// @dev A range of 1 to 20 spacings each side of the pool's tick
    function _mintData(uint256 p, uint256 width, bool stake) internal view virtual returns (bytes memory) {
        int24 spacing = _pool(p).spacing;
        int24 half = int24(int256(1 + width % 20)) * spacing;
        int24 lower = _tick(p) / spacing * spacing - half;
        return _mintData(p, lower, lower + 2 * half, stake);
    }

    function _other(Pool memory pool) internal view returns (address) {
        return pool.token0 == stable ? pool.token1 : pool.token0;
    }

    /*  ================================================
                          LENDER ACTIONS
        ================================================  */

    function supply(uint256 lenderSeed, uint256 amount) public watched(address(0)) {
        _refresh();
        _supply(lenders[lenderSeed % _lenders()], (1 + amount % 100_000) * 10 ** IERC20Metadata(stable).decimals());
        ++calls[keccak256("supply")];
    }

    /// @dev A lender takes out part or all of what it can: what the market has in cash, it pays
    function withdraw(uint256 lenderSeed, uint256 fraction) public watched(address(0)) {
        _refresh();
        address lender = lenders[lenderSeed % _lenders()];
        uint256 shares = marketManager.balanceOf(lender, Currency.wrap(stable).toId());
        shares = fraction % 3 == 0 ? shares : shares * (fraction % 100) / 100;
        if (shares == 0) return;
        uint256 assets = marketManager.convertToAssets(Currency.wrap(stable), shares);
        Market.State memory m = marketManager.getMarket(Currency.wrap(stable));
        uint256 before = IERC20(stable).balanceOf(lender);
        vm.prank(lender);
        try marketManager.redeem(Currency.wrap(stable), shares, lender, lender) returns (uint256 paid) {
            if (IERC20(stable).balanceOf(lender) - before != paid) _fail("withdraw paid other than it reports");
            ++calls[keccak256("withdraw")];
        } catch {
            // Only an empty market (all lent out) or dust may refuse a lender
            if (assets > 0 && assets + 1 < m.totalSupplyAssets - m.totalBorrowAssets()) {
                _fail("a lender couldn't withdraw");
            }
        }
    }

    /*  ================================================
                           LIQUIDATIONS
        ================================================  */

    /// @param mode 0: the whole debt (a full liquidation); 1: half; 2: a sliver
    function liquidate(uint256 idSeed, uint256 holderSeed, uint256 liquidatorSeed, uint256 mode) public {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        address borrower = _debtor(id, holderSeed);
        if (borrower == address(0)) return;
        _liquidate(id, borrower, accounts[_borrowers() + liquidatorSeed % _liquidators()], mode % 3);
    }

    /// @notice Borrower liquidates itself (`receiver == borrower`): tests `seize` with `from == to`
    function selfLiquidate(uint256 idSeed, uint256 holderSeed, uint256 mode) public {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        address borrower = _debtor(id, holderSeed);
        if (borrower == address(0)) return;
        _liquidate(id, borrower, borrower, mode % 3);
    }

    function _liquidate(uint256 id, address borrower, address liquidator, uint256 mode) internal watched(liquidator) {
        _refresh();
        uint256 debt = marketManager.debtOf(borrower, id, Currency.wrap(stable));
        uint256 amount = mode == 0 ? type(uint256).max : mode == 1 ? debt / 2 + 1 : debt / 50 + 1;
        bool liquidatable = positionManager.health(borrower, id).minSurplusUsdWad < 0;
        HealthResult memory h = positionManager.health(borrower, id);
        uint256 units = positionManager.balanceOf(borrower, id);
        uint256 mine = positionManager.balanceOf(liquidator, id);
        _deal(stable, liquidator, 100_000_000 * 10 ** IERC20Metadata(stable).decimals());

        (bool ok, uint256 seized, uint256 repaid) = _execLiquidate(liquidator, borrower, id, amount);
        if (!ok) return;
        if (seized > 0 && borrower != liquidator) seizes.push(Seize(borrower, liquidator, id, seized, units));
        if (!liquidatable) {
            _fail("liquidated a healthy position");
            return;
        }
        if (seized > units) _fail("seized more units than the borrower had");
        if (repaid > debt) _fail("repaid more than owed");
        if (borrower == liquidator) {
            if (positionManager.balanceOf(borrower, id) != units) _fail("self-liquidation changed borrower's units");
            ++calls[keccak256("selfLiquidate")];
        } else {
            if (positionManager.balanceOf(borrower, id) != units - seized) _fail("borrower's units off");
            if (positionManager.balanceOf(liquidator, id) != mine + seized) _fail("liquidator's units off");
        }
        if (marketManager.debtOf(borrower, id, Currency.wrap(stable)) > debt - repaid + 1) {
            _fail("debt fell by less than repaid");
        }
        (uint256 price, uint8 decimals) = UsdPrices.priceWithDecimals(ITriptychOracle(address(oracle)), stable);
        uint256 repaidUsd = FullMath.mulDivRoundingUp(repaid, price, 10 ** decimals);
        uint256 seizedUsd = FullMath.mulDiv(h.collateralUsdWad, seized, units);
        if (seizedUsd > FullMath.mulDivRoundingUp(repaidUsd, PENALTY_WAD, 1e18) + 1e12) {
            _fail("seized more value than the repayment and its penalty");
        }
        bool full = seized == units || repaid == debt;
        ++calls[keccak256(full ? bytes("fullLiquidation") : bytes("partialLiquidation"))];
        _checkWrittenOff(id, borrower);
        ++calls[keccak256("liquidate")];
    }

    function _execLiquidate(address liquidator, address borrower, uint256 id, uint256 amount)
        internal
        virtual
        returns (bool ok, uint256 seized, uint256 repaid)
    {
        vm.prank(liquidator);
        try lockLiquidator().liquidate(positionManager, borrower, id, stable, amount, liquidator) returns (
            uint256 s, uint256 r
        ) {
            return (true, s, r);
        } catch {}
    }

    /// @dev A liquidator redeems all (as the router does right after the seize) or part of what it seized
    function liquidatorExits(uint256 idSeed, uint256 fraction) public {
        for (uint256 k; k < ids.length * _liquidators(); ++k) {
            uint256 id = ids[(idSeed % ids.length + k) % ids.length];
            address liquidator = accounts[_borrowers() + (idSeed % _liquidators() + k / ids.length) % _liquidators()];
            uint256 units = positionManager.balanceOf(liquidator, id);
            if (units == 0) continue;
            _redeem(id, liquidator, fraction % 2 == 0 ? units : 1 + units * (fraction % 100) / 100);
            return;
        }
    }

    function resolveBadDebt(uint256 idSeed, uint256 holderSeed) public {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        address borrower = _debtor(id, holderSeed);
        if (borrower == address(0)) return;
        _resolveBadDebt(id, borrower);
    }

    /// @dev Anyone writes off a position worth nothing: its units go to the DAO, every lender loses its share of
    ///      exactly the debt (rounded up a wei at most; the market's last borrower, all the market's debt), the market's cash and every other debt stay as they were, and
    ///      what the units earned and the borrower hadn't collected goes with them
    function _resolveBadDebt(uint256 id, address borrower) internal watched(STRANGER) {
        _refresh();
        bool worthless =
            positionManager.balanceOf(borrower, id) == 0 || positionManager.health(borrower, id).collateralUsdWad == 0;
        uint256 debt = marketManager.debtOf(borrower, id, Currency.wrap(stable));
        uint256 units = positionManager.balanceOf(borrower, id);
        uint256 daoUnits = positionManager.balanceOf(DAO, id);
        (uint256 supplied, uint256 borrowed,,,,,) = marketManager.marketState(Currency.wrap(stable));
        uint256[] memory debts = _debts();
        vm.prank(STRANGER);
        try positionManager.resolveBadDebt(borrower, id) {
            if (units > 0) seizes.push(Seize(borrower, DAO, id, units, units));
            if (!worthless) _fail("wrote off debt with positionManager left");
            if (marketManager.hasDebt(borrower, id)) _fail("a write-off left debt");
            if (positionManager.balanceOf(DAO, id) != daoUnits + units) {
                _fail("a write-off's units didn't go to the DAO");
            }
            (uint256 suppliedAfter, uint256 borrowedAfter,,,,,) = marketManager.marketState(Currency.wrap(stable));
            uint256 lost = supplied - suppliedAfter;
            // No debt left: the market's last borrower, or a debt rounded up past the market's
            if (borrowedAfter == 0 ? lost != borrowed : lost > debt || lost + 1 < debt) {
                _fail("lenders lost other than the debt written off");
            }
            if (
                suppliedAfter - borrowedAfter + 1 < supplied - borrowed
                    || suppliedAfter - borrowedAfter > supplied - borrowed
            ) {
                _fail("a write-off moved the market's cash");
            }
            uint256[] memory after_ = _debts();
            for (uint256 k; k < debts.length; ++k) {
                if (_debtSlot(k) != borrower && (after_[k] > debts[k] || after_[k] + 1 < debts[k])) {
                    _fail("a write-off moved another debt");
                }
            }
            ++calls[keccak256("writeOff")];
        } catch {}
    }

    /// @dev A liquidation that took the borrower's last unit wrote off the rest in the same call
    function _checkWrittenOff(uint256 id, address borrower) internal {
        if (positionManager.balanceOf(borrower, id) != 0) return;
        if (marketManager.hasDebt(borrower, id)) _fail("a full seize left bad debt waiting");
        ++calls[keccak256("writeOff")];
    }

    /// @dev Every account's debt in every position, in `accounts` × `ids` order
    function _debts() internal view returns (uint256[] memory d) {
        d = new uint256[](accounts.length * ids.length);
        for (uint256 a; a < accounts.length; ++a) {
            for (uint256 i; i < ids.length; ++i) {
                d[a * ids.length + i] = marketManager.debtOf(accounts[a], ids[i], Currency.wrap(stable));
            }
        }
    }

    function _debtSlot(uint256 k) internal view returns (address) {
        return accounts[k / ids.length];
    }

    /*  ================================================
                             MARKET
        ================================================  */

    /// @dev Between `_minVolatilePct()`% and 150% of the fork's price
    function moveVolatilePrice(uint256 pct) public watched(address(0)) {
        uint256 lo = _minVolatilePct();
        volatilePrice = basePrice * (lo + pct % (151 - lo)) / 100;
        _refresh();
        ++calls[keccak256("price")];
    }

    function swap(uint256 poolSeed, bool zeroForOne, uint256 size) public watched(address(0)) {
        uint256 p = poolSeed % _poolCount();
        Pool memory pool = _pool(p);
        size = 1 + size % 100;
        _swap(p, zeroForOne, size * (zeroForOne ? pool.unit0 : pool.unit1) * 5);
        ++calls[keccak256("swap")];
    }

    function wait(uint256 blocks) public watched(address(0)) {
        blocks = 1 + blocks % 2000;
        vm.roll(block.number + blocks);
        vm.warp(block.timestamp + blocks * 2);
        _onWait(blocks);
        _refresh();
        ++calls[keccak256("wait")];
    }

    /// @dev For the coverage test: one random action
    function step(uint256 seed) external {
        uint256 kind = seed % _stepKinds();
        uint256 x = seed >> 8;
        uint256 y = seed >> 72;
        uint256 z = seed >> 136;
        if (kind < 2 || ids.length == 0) {
            open(x, y, z % 2 == 0, x >> 3, y >> 3);
        } else if (kind == 2) {
            increase(x, y, z);
        } else if (kind == 3) {
            redeem(x, y, z);
        } else if (kind == 4) {
            borrow(x, y, z);
        } else if (kind == 5) {
            repay(x, y, z);
        } else if (kind == 6) {
            moveVolatilePrice(x);
        } else if (kind == 7) {
            if (z % 4 == 0) selfLiquidate(x, y, x >> 5);
            else liquidate(x, y, z, x >> 5);
        } else if (kind == 8) {
            liquidatorExits(x, y);
        } else if (kind == 9 || kind == 10) {
            swap(x, y % 2 == 0, z);
        } else if (kind == 11) {
            wait(x);
        } else if (kind == 12) {
            collectFees(x, y);
        } else if (kind == 13) {
            if (y % 2 == 0 && _canDonateLiquidity()) donateLiquidity(x, z);
            else strangerCollects(x);
        } else if (kind == 14) {
            resolveBadDebt(x, y);
        } else if (kind == 15) {
            supply(x, y);
        } else if (kind == 16) {
            withdraw(x, y);
        } else if (kind == 17) {
            routerOpen(x, y, z % 2 == 0, x >> 3, y >> 3, z);
        } else if (kind == 18) {
            leverUp(x, y, z);
        } else if (kind == 19) {
            deleverage(x, y, z);
        } else if (kind == 20) {
            routerClose(x, y);
        } else if (kind == 21) {
            routerLiquidate(x, y, z, x >> 5);
        } else {
            _extraStep(kind - 5, x);
        }
    }

    /*  ================================================
                            INVARIANTS
        ================================================  */

    function checkAll() external view {
        require(violations == 0, lastViolation);
        checkUnits();
        checkBooks();
        checkMarket();
        _extraChecks();
    }

    /// @notice Every position's units: the accounts' sum, the core's supply and the adapter's liquidity agree
    function checkUnits() public view {
        for (uint256 i; i < ids.length; ++i) {
            uint256 sum;
            for (uint256 a; a < accounts.length; ++a) {
                sum += positionManager.balanceOf(accounts[a], ids[i]);
            }
            require(sum == positionManager.totalSupply(ids[i]), "holders' units != totalSupply");
            require(sum == adapter.units(ids[i]), "totalSupply != adapter units");
        }
    }

    /// @notice The adapter holds exactly what it books as held, and the position manager holds no tokens at all
    function checkBooks() public view {
        for (uint256 t; t < tokens.length; ++t) {
            require(IERC20(tokens[t]).balanceOf(address(adapter)) == _held(tokens[t]), "adapter books != balance");
            require(IERC20(tokens[t]).balanceOf(address(positionManager)) == 0, "the positionManager holds tokens");
        }
    }

    /// @notice The market holds its cash, debts and lender shares add up, it never lends more than it has, and the
    ///         lenders' claims fit in what it is owed and holds
    function checkMarket() public view {
        Market.State memory m = marketManager.getMarket(Currency.wrap(stable));
        require(m.totalBorrowAssets() <= m.totalSupplyAssets, "borrowed more than supplied");
        require(
            IERC20(stable).balanceOf(address(marketManager)) >= m.totalSupplyAssets - m.totalBorrowAssets(),
            "market holds less than its cash"
        );
        uint256 principals;
        for (uint256 i; i < ids.length; ++i) {
            for (uint256 a; a < accounts.length; ++a) {
                principals += marketManager.principalOf(accounts[a], ids[i], Currency.wrap(stable));
            }
        }
        require(principals == m.totalBorrowPrincipal, "principals != totalBorrowPrincipal");
        uint256 supplyId = Currency.wrap(stable).toId();
        uint256 shares = marketManager.balanceOf(DAO, supplyId) + m.pendingReserveShares;
        uint256 claims = marketManager.convertToAssets(Currency.wrap(stable), shares);
        for (uint256 l; l < _lenders(); ++l) {
            uint256 balance = marketManager.balanceOf(lenders[l], supplyId);
            shares += balance;
            claims += marketManager.convertToAssets(Currency.wrap(stable), balance);
        }
        require(shares == marketManager.totalSupply(supplyId), "lender shares != totalSupply");
        (uint256 supplied,,,,,,) = marketManager.marketState(Currency.wrap(stable));
        require(claims <= supplied, "lenders' claims exceed the supply");
    }

    /// @notice End-of-sequence exit liveness: repays every debt, redeems every unit, collects every fee (and reward),
    ///         sweeps reserves and withdraws every lender share. Nothing may revert, and only bounded dust may remain:
    ///           - Market manager book supply: at most the 1e6 virtual offset's share (`virtualWorth`) + 1 wei floor per
    ///             lender withdrawal (`_lenders() + 1` for DAO)
    ///           - Market manager balance: book supply + at most 1 wei per repayment round-up (`actions`)
    ///           - Adapter: matches `_held(token)`, bounded by per-checkpoint/cut floor rounding dust
    function unwindAll() external {
        _placeStandIns();
        require(violations == 0, lastViolation);
        _refresh();

        // 1. Repay every remaining debt across all positions and accounts
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            for (uint256 a; a < accounts.length; ++a) {
                address account = accounts[a];
                uint256 debt = marketManager.debtOf(account, id, Currency.wrap(stable));
                if (debt == 0) continue;
                _deal(stable, account, IERC20(stable).balanceOf(account) + debt + 1);
                vm.startPrank(account);
                IERC20(stable).approve(address(marketManager), debt + 1);
                marketManager.repay(account, id, Currency.wrap(stable), type(uint256).max);
                vm.stopPrank();
                require(marketManager.debtOf(account, id, Currency.wrap(stable)) == 0, "unwindAll: debt remained");
            }
        }
        Market.State memory mAfterRepay = marketManager.getMarket(Currency.wrap(stable));
        require(
            mAfterRepay.totalBorrowPrincipal == 0 && mAfterRepay.totalBorrowAssets() == 0, "unwindAll: borrow remained"
        );

        // 2. Redeem every unit across all positions and accounts (runs before `_prepareUnwind` so exits never depend
        //    on gauge mints working)
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            for (uint256 a; a < accounts.length; ++a) {
                address account = accounts[a];
                uint256 bal = positionManager.balanceOf(account, id);
                if (bal == 0) continue;
                vm.prank(account);
                positionManager.redeem(account, id, bal, account, "");
            }
            require(positionManager.totalSupply(id) == 0, "unwindAll: positionManager supply remained");
            require(adapter.units(id) == 0, "unwindAll: adapter units remained");
        }

        // 3. Re-enable gauge mints (AeroLocal) if the run disabled them, then collect every remaining fee & reward
        _prepareUnwind();
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            for (uint256 a; a < accounts.length; ++a) {
                address account = accounts[a];
                vm.prank(account);
                adapter.collectFees(account, id, account);
                (uint256 f0, uint256 f1) = adapter.feesOwed(account, id);
                require(f0 == 0 && f1 == 0, "unwindAll: fees remained owed");
            }
        }
        _unwindExtra();

        // 4. Sweep reserves and withdraw every withdrawable lender share (lenders + DAO)
        marketManager.mintReserves(Currency.wrap(stable));
        uint256 virtualWorth = marketManager.convertToAssets(Currency.wrap(stable), 1e6) + 1;
        uint256 supplyId = Currency.wrap(stable).toId();
        for (uint256 l; l < _lenders(); ++l) {
            _unwindWithdraw(lenders[l], supplyId);
        }
        _unwindWithdraw(DAO, supplyId);

        Market.State memory m = marketManager.getMarket(Currency.wrap(stable));
        require(m.pendingReserveShares == 0, "unwindAll: pending reserves remained");
        for (uint256 l; l < _lenders(); ++l) {
            uint256 rem = marketManager.balanceOf(lenders[l], supplyId);
            require(
                rem == 0 || marketManager.convertToAssets(Currency.wrap(stable), rem) == 0,
                "unwindAll: lender shares remained"
            );
        }
        uint256 daoRem = marketManager.balanceOf(DAO, supplyId);
        require(
            daoRem == 0 || marketManager.convertToAssets(Currency.wrap(stable), daoRem) == 0,
            "unwindAll: DAO shares remained"
        );
        require(m.totalSupplyAssets <= virtualWorth + _lenders() + 1, "unwindAll: excess supply left in marketManager");
        require(
            IERC20(stable).balanceOf(address(marketManager)) <= m.totalSupplyAssets + actions + 1,
            "unwindAll: excess tokens stuck in marketManager"
        );

        // 5. Adapter holds only bounded rounding dust; the position manager holds nothing
        checkBooks();
        uint256 feeDustBound = actions * 2 + accounts.length * ids.length + 2;
        for (uint256 t; t < tokens.length; ++t) {
            require(_held(tokens[t]) <= feeDustBound, "unwindAll: excess tokens stuck in adapter");
        }
    }

    function _unwindWithdraw(address owner, uint256 supplyId) private {
        uint256 shares = marketManager.balanceOf(owner, supplyId);
        if (shares == 0 || marketManager.convertToAssets(Currency.wrap(stable), shares) == 0) return;
        vm.prank(owner);
        marketManager.redeem(Currency.wrap(stable), shares, owner, owner);
    }

    /*  ================================================
                           SHADOW LEDGER
        ================================================  */

    /// @dev Units an account held when this action's DEX paid rewards, where neither before nor after it says
    ///      (a router liquidation pays them at its redeem, after the seize): read once by `_settleShadow`
    struct RewardUnits {
        address account;
        uint256 id;
        uint256 units;
    }

    RewardUnits[] internal rewardUnits;

    function _rewardUnits(address account, uint256 id, uint256 held) internal view returns (uint256) {
        for (uint256 i; i < rewardUnits.length; ++i) {
            if (rewardUnits[i].account == account && rewardUnits[i].id == id) return rewardUnits[i].units;
        }
        return held;
    }

    /// @dev Growth found after an action was earned at the units held before it (`after_`: after it; rewards: when
    ///      the DEX paid them); a payout then zeroes what it settled
    function _settleShadow(Snapshot memory before, bool after_) internal {
        uint256 seen = before.ids;
        _moveSeized();
        // An action that swaps after its units change checkpointed before the swap's fees, any other after its growth
        if (after_) _closeCheckpointed();
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            uint256[3] memory g = _growth(id);
            if (i < seen) {
                uint256[3] memory d;
                unchecked {
                    for (uint256 k; k < 3; ++k) {
                        d[k] = g[k] - lastGrowth[id][k];
                    }
                }
                for (uint256 a; a < accounts.length; ++a) {
                    uint256 held = before.units[a * seen + i];
                    uint256 units = after_ ? positionManager.balanceOf(accounts[a], id) : held;
                    uint256[3] storage fair = fairQ[accounts[a]][id];
                    uint256 rewardUnits_ = _rewardUnits(accounts[a], id, held);
                    uint256[3] storage unclaimed = openQ[accounts[a]][id];
                    unchecked {
                        fair[0] += units * d[0];
                        fair[1] += units * d[1];
                        // Rewards are booked before the units change (the unstake comes first)
                        fair[2] += rewardUnits_ * d[2];
                        unclaimed[0] += units * d[0];
                        unclaimed[1] += units * d[1];
                        unclaimed[2] += rewardUnits_ * d[2];
                    }
                }
            }
            lastGrowth[id] = g;
        }
        delete rewardUnits;
        if (!after_) _closeCheckpointed();
        for (uint256 c; c < payouts.length; ++c) {
            Payout memory p = payouts[c];
            uint256[3] storage fair = fairQ[p.account][p.id];
            for (uint256 k; k < 3; ++k) {
                if (!p.settles[k]) continue;
                if (p.paid[k] > fair[k] / Q128 + FEE_TOLERANCE) _fail("a payout exceeded its pro-rata share");
                // Rewards still deferred for this account & position stay fair; everything else is settled
                uint256 paidQ = _beforeCut(p.paid[k]) * Q128;
                bool unpaidStays = k == 2 && _rewardsShort(p.account, p.id) && fair[k] > paidQ;
                fair[k] = unpaidStays ? fair[k] - paidQ : 0;
                uint256[3] storage unclaimed = openQ[p.account][p.id];
                if (unclaimed[k] > fair[k]) unclaimed[k] = fair[k];
            }
        }
        delete payouts;
        for (uint256 i; i < seen; ++i) {
            for (uint256 a; a < accounts.length; ++a) {
                uint256[3] memory owed = _owed(accounts[a], ids[i]);
                for (uint256 k; k < 3; ++k) {
                    _checkFair(owed[k], fairQ[accounts[a]][ids[i]][k] / Q128);
                }
            }
        }
    }

    /// @dev Each seized unit takes its pro-rata share of everything unclaimed (credited and open)
    function _moveSeized() internal {
        for (uint256 s; s < seizes.length; ++s) {
            Seize memory z = seizes[s];
            for (uint256 k; k < 3; ++k) {
                uint256 moved = FullMath.mulDiv(fairQ[z.from][z.id][k], z.units, z.held);
                fairQ[z.from][z.id][k] -= moved;
                fairQ[z.to][z.id][k] += moved;
            }
        }
    }

    /// @dev An account whose bookmark moved checkpointed its own units, unless it only took seized ones: fees and
    ///      rewards apart, as a claim checkpoints rewards alone
    function _closeCheckpointed() internal {
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            for (uint256 a; a < accounts.length; ++a) {
                uint256[3] memory mark = _marks(accounts[a], id);
                uint256[3] storage seen = seenMarks[accounts[a]][id];
                bool tookSeizedOnly = _tookSeizedOnly(accounts[a], id);
                if (mark[0] != seen[0] || mark[1] != seen[1]) {
                    if (!tookSeizedOnly) (openQ[accounts[a]][id][0], openQ[accounts[a]][id][1]) = (0, 0);
                    (seen[0], seen[1]) = (mark[0], mark[1]);
                }
                if (mark[2] != seen[2]) {
                    if (!tookSeizedOnly) openQ[accounts[a]][id][2] = 0;
                    seen[2] = mark[2];
                }
            }
        }
    }

    function _tookSeizedOnly(address account, uint256 id) internal view returns (bool) {
        for (uint256 s; s < seizes.length; ++s) {
            if (seizes[s].to == account && seizes[s].id == id) return true;
        }
        return false;
    }

    function _seizedFrom(address account, uint256 id) internal view returns (bool) {
        for (uint256 s; s < seizes.length; ++s) {
            if (seizes[s].from == account && seizes[s].id == id) return true;
        }
        return false;
    }

    /// @dev An account's bookmarks in a position: the adapter's fee checkpoint, then its reward checkpoint
    function _marks(address account, uint256 id) internal view returns (uint256[3] memory m) {
        if (_hasSeparateFees()) (m[0], m[1],,) = FeeLedger(address(adapter)).checkpoints(account, id);
        m[2] = _rewardMark(account, id);
    }

    function _rewardMark(address, uint256) internal view virtual returns (uint256) {}

    function _growth(uint256 id) internal view returns (uint256[3] memory g) {
        (g[0], g[1]) = _feeGrowth(id);
        g[2] = _rewardGrowth(id);
    }

    function _owed(address account, uint256 id) internal view returns (uint256[3] memory o) {
        (o[0], o[1]) = adapter.feesOwed(account, id);
        o[2] = _rewardsBooked(account, id);
    }

    /// @dev What `account` would be paid once the action about to run unstakes the position, as every exit does:
    ///      rewards booked, and what the DEX pays at the unstake
    function _owedOnExit(address account, uint256 id) internal view returns (uint256[3] memory o) {
        o = _owed(account, id);
        o[2] = _rewardsOwedOnExit(account, id);
    }

    /// @dev The adapter floors each checkpoint, the ledger once: it is owed at most the fair amount, and at most a
    ///      wei per action under it
    /// @dev An amount less the protocol's cut, as the adapter's views and payouts show it: the shadows here count
    ///      fees and rewards before it
    function _lessCut(uint256 amount) internal view returns (uint256) {
        (uint256 cutWad,) = TriptychRiskConfig(positionManager.riskConfig()).feeCut(address(adapter));
        return amount - amount * cutWad / 1e18;
    }

    /// @dev What a payout of `net` took off the account, the cut included
    function _beforeCut(uint256 net) internal view returns (uint256) {
        (uint256 cutWad,) = TriptychRiskConfig(positionManager.riskConfig()).feeCut(address(adapter));
        return net * 1e18 / (1e18 - cutWad);
    }

    function _checkFair(uint256 owed, uint256 fair) internal {
        fair = _lessCut(fair);
        if (owed > fair + FEE_TOLERANCE) _fail("an account is owed more than its pro-rata share");
        if (owed + actions + FEE_TOLERANCE < fair) _fail("an account is owed less than its pro-rata share");
        uint256 drift = owed > fair ? owed - fair : fair - owed;
        if (drift > maxFeeDrift) maxFeeDrift = drift;
    }

    /*  ================================================
                              HELPERS
        ================================================  */

    function idCount() external view returns (uint256) {
        return ids.length;
    }

    function _snapshot() internal view returns (Snapshot memory s) {
        uint256 n = accounts.length;
        uint256 m = ids.length;
        s.owed = new uint256[3][](n * m);
        s.units = new uint256[](n * m);
        s.balances = new uint256[](n * tokens.length);
        s.projected = new uint256[](m);
        s.ids = m;
        for (uint256 i; i < m; ++i) {
            s.projected[i] = _projectedRewards(ids[i]);
        }
        for (uint256 a; a < n; ++a) {
            for (uint256 i; i < m; ++i) {
                s.owed[a * m + i] = _owed(accounts[a], ids[i]);
                s.units[a * m + i] = positionManager.balanceOf(accounts[a], ids[i]);
            }
            for (uint256 t; t < tokens.length; ++t) {
                s.balances[a * tokens.length + t] = IERC20(tokens[t]).balanceOf(accounts[a]);
            }
        }
    }

    /// @dev Ids opened by this action come after the snapshot's: only those it saw are compared
    function _compare(Snapshot memory before, address actor) internal {
        uint256 seen = before.ids;
        for (uint256 a; a < accounts.length; ++a) {
            if (accounts[a] == actor) continue;
            for (uint256 i; i < seen; ++i) {
                if (_seizedFrom(accounts[a], ids[i])) continue;
                uint256[3] memory owedNow = _owed(accounts[a], ids[i]);
                uint256[3] memory was = before.owed[a * seen + i];
                bool projectionFell = _projectedRewards(ids[i]) < before.projected[i];
                for (uint256 k; k < 3; ++k) {
                    if (k == 2 && projectionFell) continue;
                    if (owedNow[k] + FEE_TOLERANCE < was[k]) {
                        _fail("an action lowered another account's fees or rewards");
                    }
                }
            }
            // The DAO's wallet takes the protocol's cut of every payout
            for (uint256 t; t < tokens.length && accounts[a] != DAO; ++t) {
                if (IERC20(tokens[t]).balanceOf(accounts[a]) != before.balances[a * tokens.length + t]) {
                    _fail("an action moved another account's wallet");
                }
            }
        }
    }

    function _fail(string memory reason) internal {
        ++violations;
        lastViolation = reason;
    }

    function _isLiquidator(address a) internal pure returns (bool) {
        return uint160(a) >= 0x11D00 && uint160(a) < 0x11D00 + _liquidators();
    }

    function _holder(uint256 id, uint256 seed) internal view returns (address) {
        for (uint256 k; k < accounts.length; ++k) {
            address a = accounts[(seed % accounts.length + k) % accounts.length];
            if (positionManager.balanceOf(a, id) > 0) return a;
        }
        return address(0);
    }

    function _debtor(uint256 id, uint256 seed) internal view returns (address) {
        for (uint256 k; k < accounts.length; ++k) {
            address a = accounts[(seed % accounts.length + k) % accounts.length];
            if (marketManager.hasDebt(a, id)) return a;
        }
        return address(0);
    }

    function _supply(address lender, uint256 amount) internal {
        _deal(stable, lender, IERC20(stable).balanceOf(lender) + amount);
        vm.startPrank(lender);
        IERC20(stable).approve(address(marketManager), amount);
        marketManager.supply(Currency.wrap(stable), amount, lender);
        vm.stopPrank();
    }

    function _addToken(address token) internal {
        for (uint256 t; t < tokens.length; ++t) {
            if (tokens[t] == token) return;
        }
        tokens.push(token);
    }

    /// @dev Sends tokens in as a router would, in the same transaction as the call that uses them
    function _fund(address token, uint256 amount) internal {
        _deal(token, address(this), amount);
        IERC20(token).transfer(address(adapter), amount);
    }

    /// @dev A refused call leaves what was sent with the adapter, where a router would have reverted it all
    function _sweep(address token0, address token1, address to) internal {
        address[2] memory pair = [token0, token1];
        for (uint256 i; i < 2; ++i) {
            uint256 extra = IERC20(pair[i]).balanceOf(address(adapter)) - _held(pair[i]);
            if (extra > 0) {
                vm.prank(address(adapter));
                IERC20(pair[i]).transfer(to, extra);
            }
        }
    }

    function _refresh() internal virtual {
        _mockFeed(volatileFeed, volatilePrice);
        _mockFeed(stableFeed, 1e8);
    }

    /// @dev Sets `to`'s balance of `token` (forge-std's `deal` on a fork; a local token mints)
    function _deal(address token, address to, uint256 amount) internal virtual {
        deal(token, to, amount);
    }

    function _mockFeed(address feed, uint256 price) internal virtual {
        vm.mockCall(
            feed,
            abi.encodeWithSelector(AggregatorV3Interface.latestRoundData.selector),
            abi.encode(uint80(1), int256(price), block.timestamp, block.timestamp, uint80(1))
        );
    }
}
