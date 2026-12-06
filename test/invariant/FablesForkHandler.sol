// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.28;

import {FablesAdapter} from "../../src/adapters/FablesAdapter.sol";
import {ITriptychFactory} from "../../src/interfaces/ITriptychFactory.sol";
import {IFablesLedger} from "../../src/interfaces/external/IFables.sol";
import {TriptychFablesRouter} from "../../src/periphery/routers/TriptychFablesRouter.sol";
import {Currency} from "../../src/types/Currency.sol";
import {FablesSwapper} from "../fork/FablesFork.t.sol";
import {Set, deploySet} from "../utils/DeploySet.sol";
import {ForkHandler} from "./ForkHandler.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {Currency as V4Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IStateView} from "@uniswap/v4-periphery/src/interfaces/IStateView.sol";

interface IReceipts {
    function balanceOf(address owner, uint256 id) external view returns (uint256);
}

/// @notice Fables on a Robinhood fork: its native ETH/USDG pool (FablesRampETH hook) and FABLES/USDG (FablesRamp
///         hook), a pool of the reward token itself, every position staked. FABLES is posted off-chain as merkle
///         roots: each wait sends every position's account what a claim would (blocks × 1e14), booked at the
///         account's next change. Adds reward claims by holders and former holders, and a stranger trying to claim
contract FablesForkHandler is ForkHandler {
    using PoolIdLibrary for PoolKey;

    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant FABLES = 0xb63d07CEf74bE747231d601bb2FAa6B252c68106;
    address internal constant ETH_USD = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
    address internal constant USDG_USD = 0x61B7e5650328764B076A108EFF5fa7282a1B9aD2;
    /// @dev FABLES has no feed: one mocked at its pool price at the fork block, $0.0202
    address internal constant FABLES_USD = address(0xFAB1E5);
    uint256 internal constant FABLES_PRICE = 2.02e6;
    address internal constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address internal constant STATE_VIEW = 0xF3334192D15450CdD385c8B70e03f9A6bD9E673b;
    address internal constant ETH_HOOK = 0x06a889870C8f83640D6816319f72e2aA579b6080;
    address internal constant FABLES_HOOK = 0x08E52564Bad99E05a694b4809F397edcA417A080;
    uint24 internal constant DYNAMIC_FEE = 0x800000;
    uint256 internal constant EMISSION_PER_BLOCK = 1e14;
    FablesAdapter public fables;
    FablesSwapper public swapper;
    PoolKey internal ethKey;
    PoolKey internal fablesKey;

    constructor() ForkHandler(WETH, ETH_USD, USDG, USDG_USD) {
        vm.etch(FABLES_USD, hex"00");
        vm.mockCall(FABLES_USD, abi.encodeWithSelector(AggregatorV3Interface.decimals.selector), abi.encode(uint8(8)));
        _refresh();
        oracle.addFeed(Currency.wrap(WETH), ETH_USD, 2 days);
        oracle.addFeed(Currency.wrap(USDG), USDG_USD, 2 days);
        oracle.addFeed(Currency.wrap(FABLES), FABLES_USD, 2 days);

        address[] memory hooks = new address[](2);
        (hooks[0], hooks[1]) = (ETH_HOOK, FABLES_HOOK);
        Set memory d = deploySet(
            factory,
            "Fables",
            address(new FablesAdapter(factory.positionManagerAddress("Fables"), POOL_MANAGER, WETH, FABLES, hooks))
        );
        fables = FablesAdapter(payable(d.adapter));
        risk.setTokenRisk(Currency.wrap(WETH), 1.15e18, uint64(PENALTY_WAD), true);
        risk.setTokenRisk(Currency.wrap(USDG), 1.02e18, uint64(PENALTY_WAD), true);
        risk.setTokenRisk(Currency.wrap(FABLES), 1.3e18, uint64(PENALTY_WAD), true);
        risk.setFeeCut(d.adapter, 0.02e18);
        _wire(d.adapter, d.marketManager, d.positionManager);
        _wireRouter(address(new TriptychFablesRouter(d.adapter, WETH, POOL_MANAGER, address(0), address(0))));
        swapper = new FablesSwapper(IPoolManager(POOL_MANAGER));
        ethKey = PoolKey(V4Currency.wrap(address(0)), V4Currency.wrap(USDG), DYNAMIC_FEE, 10, IHooks(ETH_HOOK));
        fablesKey = PoolKey(V4Currency.wrap(USDG), V4Currency.wrap(FABLES), DYNAMIC_FEE, 200, IHooks(FABLES_HOOK));
    }

    /*  ================================================
                           THE DEX
        ================================================  */

    function _poolCount() internal pure override returns (uint256) {
        return 2;
    }

    function _pool(uint256 p) internal pure override returns (Pool memory) {
        return p == 0 ? Pool(WETH, USDG, 10, 0.01e18, 17e6) : Pool(USDG, FABLES, 200, 10e6, 495e18);
    }

    function _key(uint256 p) internal view returns (PoolKey memory) {
        return p == 0 ? ethKey : fablesKey;
    }

    function _tick(uint256 p) internal view override returns (int24 tick) {
        (, tick,,) = IStateView(STATE_VIEW).getSlot0(_key(p).toId());
    }

    /// @dev Every position is staked: there is no choice to pass
    function _mintData(uint256 p, int24 lower, int24 upper, bool) internal view override returns (bytes memory) {
        return abi.encode(FablesAdapter.MintData({poolKey: _key(p), tickLower: lower, tickUpper: upper, liquidity: 0}));
    }

    /// @dev Staked receipts earn no fees
    function _hasSeparateFees() internal pure override returns (bool) {
        return false;
    }

    function _swap(uint256 p, bool zeroForOne, uint256 amountIn) internal override {
        PoolKey memory key = _key(p);
        V4Currency paid = zeroForOne ? key.currency0 : key.currency1;
        if (paid.isAddressZero()) vm.deal(address(swapper), amountIn);
        else _deal(V4Currency.unwrap(paid), address(swapper), amountIn);
        try swapper.swap(key, zeroForOne, amountIn) {} catch {}
    }

    function _swapper() internal view override returns (address) {
        return address(swapper);
    }

    function _route(uint256 p, address, address) internal view override returns (bytes memory) {
        PoolKey[] memory keys = new PoolKey[](1);
        keys[0] = _key(p);
        return abi.encode(keys);
    }

    function _held(address token) internal view override returns (uint256) {
        return fables.held(token);
    }

    function _refresh() internal override {
        super._refresh();
        _mockFeed(FABLES_USD, FABLES_PRICE);
    }

    /// @dev Time passing: Fables settles each position's FABLES to its account
    function _onWait(uint256 blocks) internal override {
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            (,,,, uint128 liquidity, address account) = fables.positions(id);
            if (liquidity == 0) continue;
            _deal(FABLES, account, IERC20(FABLES).balanceOf(account) + blocks * EMISSION_PER_BLOCK);
        }
    }

    function _rewardToken() internal pure override returns (address) {
        return FABLES;
    }

    function _rewardGrowth(uint256 id) internal view override returns (uint256) {
        return fables.rewardGrowthX128(id);
    }

    function _rewardMark(address account, uint256 id) internal view override returns (uint256 growth) {
        (growth,) = fables.rewardCheckpoints(account, id);
    }

    function _rewardsBooked(address account, uint256 id) internal view override returns (uint256) {
        (uint256 growth, uint256 owed) = fables.rewardCheckpoints(account, id);
        return _lessCut(
            owed + FullMath.mulDiv(positionManager.balanceOf(account, id), fables.rewardGrowthX128(id) - growth, Q128)
        );
    }

    function _rewardsOwed(address account, uint256 id) internal view override returns (uint256) {
        return fables.rewardsOwed(account, id);
    }

    /// @dev What reached the position's account and isn't booked yet
    function _projectedRewards(uint256 id) internal view override returns (uint256) {
        if (fables.units(id) == 0) return 0;
        return IERC20(FABLES).balanceOf(fables.accountOf(id));
    }

    /*  ================================================
                        FABLES' ACTIONS
        ================================================  */

    function _extraStep(uint256 kind, uint256 x) internal override {
        if (kind == 17) claimRewards(x);
        else strangerClaims(x);
    }

    /// @dev The steps every DEX has, and these two
    function _stepKinds() internal pure override returns (uint256) {
        return 24;
    }

    /// @dev A holder, or a former one (a borrower seized in full, a liquidator gone), claims its rewards
    function claimRewards(uint256 seed) public {
        if (ids.length == 0) return;
        _claim(ids[seed % ids.length], accounts[(seed >> 8) % accounts.length]);
    }

    function _claim(uint256 id, address account) internal watched(account) {
        _refresh();
        uint256 owed = fables.rewardsOwed(account, id);
        uint256 before = IERC20(FABLES).balanceOf(account);
        vm.prank(account);
        try fables.claimRewards(account, id, account) returns (uint256 paid) {
            if (paid + FEE_TOLERANCE < owed) _fail("a claim paid less than the rewards owed");
            if (IERC20(FABLES).balanceOf(account) - before != paid) _fail("a claim paid other than it reports");
            payouts.push(Payout(account, id, [uint256(0), 0, paid], [false, false, true]));
            if (paid > 0) ++calls[keccak256("claimRewards")];
        } catch {
            _fail("a claim reverted");
        }
    }

    /// @dev A stranger claims for itself (nothing) and for every account (refused: not its operator)
    function strangerClaims(uint256 idSeed) public watched(STRANGER) {
        if (ids.length == 0) return;
        uint256 id = ids[idSeed % ids.length];
        _refresh();
        vm.prank(STRANGER);
        try fables.claimRewards(STRANGER, id, STRANGER) returns (uint256 paid) {
            if (paid > 0) _fail("a stranger claimed rewards");
        } catch {}
        for (uint256 a; a < accounts.length; ++a) {
            vm.prank(STRANGER);
            try fables.claimRewards(accounts[a], id, STRANGER) {
                _fail("a stranger claimed an account's rewards");
            } catch {}
        }
        ++calls[keccak256("strangerClaims")];
    }

    /*  ================================================
                       FABLES' INVARIANTS
        ================================================  */

    /// @dev Each position's account owns exactly its units on the ledger, every one staked, and holds no pool token;
    ///      no position is ever owed a fee, and rewards owed never exceed what the adapter has
    function _extraChecks() internal view override {
        uint256 rewardsOwed;
        uint256 inAccounts;
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            (PoolKey memory key,, int24 lower, int24 upper, uint128 liquidity, address account) = fables.positions(id);
            uint256 rangeId = uint256(keccak256(abi.encode(key.toId(), lower, upper)));
            address hook = address(key.hooks);
            require(
                IReceipts(hook).balanceOf(account, rangeId) == positionManager.totalSupply(id),
                "the account's receipts != Triptych's count"
            );
            require(liquidity == positionManager.totalSupply(id), "the adapter's count != Triptych's");
            uint128 ledgerStaked = IFablesLedger(hook).userPosition(rangeId, account).staked;
            require(ledgerStaked == liquidity, "a receipt isn't staked");
            (address token0, address token1) = fables.tokens(id);
            require(
                (token0 == WETH ? account.balance : IERC20(token0).balanceOf(account)) == 0
                    && (token1 == FABLES || IERC20(token1).balanceOf(account) == 0),
                "an account kept a pool token"
            );

            (uint256 growth0, uint256 growth1, uint128 held0, uint128 held1) = fables.fees(id);
            require(growth0 == 0 && growth1 == 0 && held0 == 0 && held1 == 0, "a staked position booked fees");
            for (uint256 a; a < accounts.length; ++a) {
                (uint256 f0, uint256 f1) = fables.feesOwed(accounts[a], id);
                require(f0 == 0 && f1 == 0, "a staked position owes fees");
                rewardsOwed += fables.rewardsOwed(accounts[a], id);
            }
            if (liquidity > 0) inAccounts += IERC20(FABLES).balanceOf(account);
        }
        require(
            rewardsOwed <= fables.rewardsHeld() + inAccounts + accounts.length * ids.length,
            "rewards owed exceed the adapter's"
        );
        require(fables.held(FABLES) == fables.rewardsHeld(), "FABLES held != rewards held");
        require(fables.held(WETH) == 0 && fables.held(USDG) == 0, "the adapter holds a pool token");
        require(
            _dust(_lessCut(fables.rewardsHeld() + inAccounts), rewardsOwed) <= actions + accounts.length * ids.length,
            "rewards nobody is owed pile up in the adapter"
        );
    }

    /// @dev After every unit is redeemed and fees collected: every account claims its rewards, no receipt is left on
    ///      a ledger, and only rounding dust stays held
    function _unwindExtra() internal override {
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            (PoolKey memory key,, int24 lower, int24 upper,, address account) = fables.positions(id);
            uint256 rangeId = uint256(keccak256(abi.encode(key.toId(), lower, upper)));
            require(IReceipts(address(key.hooks)).balanceOf(account, rangeId) == 0, "unwindAll: receipts remained");
            for (uint256 a; a < accounts.length; ++a) {
                vm.prank(accounts[a]);
                fables.claimRewards(accounts[a], id, accounts[a]);
                require(fables.rewardsOwed(accounts[a], id) == 0, "unwindAll: rewards remained owed");
            }
        }
        require(
            fables.rewardsHeld() <= actions + accounts.length * ids.length + 2,
            "unwindAll: excess rewards stuck in adapter"
        );
    }

    function _dust(uint256 have, uint256 owed) internal pure returns (uint256) {
        return have > owed ? have - owed : 0;
    }
}
