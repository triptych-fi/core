// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ITriptychAdapter} from "../interfaces/ITriptychAdapter.sol";
import {ITriptychAdapterViews} from "../interfaces/ITriptychAdapterViews.sol";
import {ITriptychCore} from "../interfaces/ITriptychCore.sol";
import {ITriptychFactory} from "../interfaces/ITriptychFactory.sol";
import {ITriptychRangeAdapter, Shape} from "../interfaces/ITriptychRangeAdapter.sol";
import {ITriptychRewardsAdapter} from "../interfaces/ITriptychRewardsAdapter.sol";
import {IFablesBallotGate, IFablesLedger, IFablesLedgerV2} from "../interfaces/external/IFables.sol";
import {RangeAmounts} from "../libraries/RangeAmounts.sol";
import {LiquidityAmounts} from "../libraries/uniswap/LiquidityAmounts.sol";
import {UniswapV4State} from "../libraries/uniswap/UniswapV4State.sol";
import {Holdings} from "../types/Holdings.sol";
import {PricePoints} from "../types/Price.sol";
import {PoolRegistry} from "./PoolRegistry.sol";
import {PositionAccounts} from "./PositionAccounts.sol";
import {RewardLedger} from "./RewardLedger.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IWETH9} from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

/**
 *  @title  FablesAdapter
 *  @author Triptych
 *  @notice Fables liquidity, staked: Uniswap v4 pools whose hook keeps an LP ledger, deposited through that ledger
 *          and staked in it. Each `lpId` owns its receipts through its own account (`PositionAccount`, created at
 *          open at `accountOf(lpId)`): Fables pays FABLES per owner address, so it is exact per position. Hooks from an
 *          add-only allowlist (initial hooks at deploy, later hooks added by the factory admin through the timelock),
 *          supporting both Fables' older ledger (4-arg `stake`, global `paused`) and newer ledger (5-arg `stake`,
 *          per-pool `pausedFor`). `deposit` data: abi.encode(MintData). Native ETH is reported, paid and taken as WETH.
 *            - Staking: every receipt is staked, at open and at every add. Staked receipts give their swap fees to the
 *              pool's voters and earn FABLES, so a position here earns no fees (`feesOwed` is zero, `collectFees`
 *              pays nothing). The same pools earn fees as plain positions through UniswapV4Adapter
 *            - A pool whose gauge earns nothing, or a paused ledger: opens and adds revert (`GaugeOff`). A position
 *              already there stays staked
 *            - FABLES: Fables posts what each account earned as a merkle root; anyone can claim it to the account
 *              (`FablesEmissionStream.claim`, the account as the leaf). The adapter books what reached the account
 *              at the next change or `claimRewards`, split by units and time (RewardLedger)
 *            - Leaving never depends on Fables: `withdraw` can't be paused and the decrease path reads no gauge.
 *              FABLES that reaches a position after its last units left (settled later) is owed to the account that
 *              redeemed them (`lastHolder`)
 */
contract FablesAdapter is RewardLedger, PoolRegistry, PositionAccounts, ITriptychRangeAdapter, ITriptychRewardsAdapter {
    using SafeTransferLib for address;
    using SafeCastLib for uint256;

    /*  ================================================
                             TYPES
        ================================================  */

    /// @notice `liquidity`: exactly this much; 0: as much as the tokens sent make at the pool price
    struct MintData {
        PoolKey poolKey;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
    }

    /// @dev 1 storage slot
    struct Position {
        uint32 poolIndex;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
    }

    struct Pool {
        PoolKey key;
        bytes32 id;
    }

    event AddHook(address indexed hook, uint8 version);

    /// @notice The pool's gauge earns nothing, or the ledger is paused: nothing can be staked there now
    error GaugeOff(bytes32 poolId);

    /*  ================================================
                             STATE
        ================================================  */

    /// @notice Uniswap v4 PoolManager
    IPoolManager public immutable poolManager;

    /// @notice WETH, reported for native ETH
    address public immutable weth;

    /// @notice Allowed Fables hooks by ledger version (0: disallowed, 1: older ledger, 2: newer ledger with `pausedFor`
    ///         and 5-arg `stake`). Add-only: initial hooks at deploy, later ones via `addHook`
    mapping(address hook => uint8) public hookVersion;

    /// @notice Who redeemed a position's last units: owed what reaches the position after
    mapping(uint256 lpId => address) public lastHolder;

    mapping(uint256 lpId => Position) internal _positions;

    mapping(uint32 poolIndex => Pool) internal _pools;

    /// @dev Position account permitted to return native ETH during `_depositFrom`
    address private transient _ethFrom;

    /*  ================================================
                          CONSTRUCTOR
        ================================================  */

    /// @param rewardToken_ FABLES
    /// @param hooks Initial Fables hooks, each carrying `IFablesLedger` (or `IFablesLedgerV2`)
    constructor(
        address positionManager_,
        address poolManager_,
        address weth_,
        address rewardToken_,
        address[] memory hooks
    ) RewardLedger(positionManager_, rewardToken_) {
        poolManager = IPoolManager(poolManager_);
        weth = weth_;
        for (uint256 i; i < hooks.length; ++i) {
            _addHook(hooks[i]);
        }
    }

    /*  ================================================
                              ADMIN
        ================================================  */

    /// @notice Adds a Fables hook to the allowlist (add-only, factory admin / timelock only). Detects its ledger version
    function addHook(address hook) external {
        if (msg.sender != ITriptychFactory(ITriptychCore(positionManager).factory()).admin()) revert Unauthorized();
        _addHook(hook);
    }

    /*  ================================================
                            DEPOSITS
        ================================================  */

    /// @inheritdoc ITriptychAdapter
    function deposit(uint256 lpId, address, address refundTo, bytes calldata data)
        external
        override
        onlyPositionManager
        returns (uint256 liquidity, address token0, address token1, uint256 used0, uint256 used1)
    {
        MintData memory d = abi.decode(data, (MintData));
        PoolKey memory key = d.poolKey;
        _checkPool(key);

        bytes32 id = PoolId.unwrap(key.toId());
        if (!_stakeable(key, id)) revert GaugeOff(id);
        (uint32 poolIndex, bool isNew) = _registerPool(id);
        if (isNew) _pools[poolIndex] = Pool({key: key, id: id});

        address account = _ensureAccount(lpId);
        Position memory p;
        (p.poolIndex, p.tickLower, p.tickUpper) = (poolIndex, d.tickLower, d.tickUpper);
        (p.liquidity, used0, used1) = _add(lpId, account, key, id, p, d.liquidity, refundTo);
        if (p.liquidity == 0) revert NoLiquidity();

        _stake(lpId, key, p.tickLower, p.tickUpper, p.liquidity);
        _positions[lpId] = p;
        liquidity = p.liquidity;
        (token0, token1) = _pairOf(key);
    }

    /// @inheritdoc ITriptychAdapter
    // Reviewed: the calls before the books' writes go to the position's own account, the listed Fables hooks, the
    // PoolManager and WETH only; re-entry needs the position manager (nonReentrant) or the account's authorization
    // slither-disable-next-line reentrancy-eth
    function increaseLiquidity(uint256 lpId, address account, uint256 balance, address refundTo, bytes calldata data)
        external
        override
        onlyPositionManager
        returns (uint256 liquidityAdded, uint256 used0, uint256 used1)
    {
        Position memory p = _positions[lpId];
        Pool memory pool = _pools[p.poolIndex];
        if (!_stakeable(pool.key, pool.id)) revert GaugeOff(pool.id);
        address fablesAccount = accountOf(lpId);
        _settle(lpId, p, fablesAccount, account, balance);

        uint128 added;
        (added, used0, used1) = _add(lpId, fablesAccount, pool.key, pool.id, p, _exactLiquidity(data), refundTo);
        if (added == 0) return (0, 0, 0);
        _stake(lpId, pool.key, p.tickLower, p.tickUpper, added);
        _positions[lpId].liquidity = p.liquidity + added;
        liquidityAdded = added;
    }

    /// @inheritdoc ITriptychAdapter
    // Reviewed: the calls before the books' writes go to the position's own account, the listed Fables hooks, the
    // PoolManager and WETH only; re-entry needs the position manager (nonReentrant) or the account's authorization
    // slither-disable-next-line reentrancy-eth
    function decreaseLiquidity(
        uint256 lpId,
        uint256 liquidity,
        address account,
        uint256 balance,
        address to,
        bytes calldata
    ) external override onlyPositionManager returns (uint256 amount0, uint256 amount1) {
        Position memory p = _positions[lpId];
        PoolKey memory key = _pools[p.poolIndex].key;
        _settle(lpId, p, accountOf(lpId), account, balance);

        uint128 removed = liquidity.toUint128();
        (amount0, amount1) = _remove(lpId, key, p, removed, to);
        p.liquidity -= removed;
        _positions[lpId].liquidity = p.liquidity;
        if (p.liquidity == 0) lastHolder[lpId] = account;
        if (balance == liquidity) _payRewards(account, lpId, account);
    }

    /*  ================================================
                            REWARDS
        ================================================  */

    /// @notice Pays `account` its FABLES from a position: what reached the position's account by then (claim it there
    ///         from Fables' emission stream first). The account, or its operator on the position manager
    function claimRewards(address account, uint256 lpId, address to)
        external
        override
        onlyAuthorized(account)
        returns (uint256 amount)
    {
        _sweepRewards(lpId, _positions[lpId], accountOf(lpId));
        _checkpointRewards(account, lpId, _balanceOf(account, lpId));
        amount = _payRewards(account, lpId, to);
    }

    /*  ================================================
                           CALLBACKS
        ================================================  */

    /// @notice Native ETH: principal the PoolManager or a hook pays, WETH unwrapped, an account's refund
    receive() external payable {
        if (msg.sender != weth && msg.sender != address(poolManager) && !isHook(msg.sender) && msg.sender != _ethFrom) {
            revert UnsupportedPool();
        }
    }

    /*  ================================================
                             VIEWS
        ================================================  */

    /// @notice Whether `hook` is an allowed Fables hook
    function isHook(address hook) public view returns (bool) {
        return hookVersion[hook] != 0;
    }

    /// @notice A position with its pool
    function positions(uint256 lpId)
        external
        view
        returns (
            PoolKey memory poolKey,
            bytes32 id,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            address account
        )
    {
        Position memory p = _positions[lpId];
        Pool memory pool = _pools[p.poolIndex];
        return (pool.key, pool.id, p.tickLower, p.tickUpper, p.liquidity, accountOf(lpId));
    }

    /// @inheritdoc ITriptychAdapter
    function tokens(uint256 lpId) external view override returns (address, address) {
        return _tokens(lpId);
    }

    /// @inheritdoc ITriptychAdapter
    function amountsAt(uint256 lpId, uint256 accountUnits, uint256 totalUnits, PricePoints calldata points)
        external
        view
        override
        returns (Holdings memory)
    {
        Position memory p = _positions[lpId];
        return RangeAmounts.holdingsAt(
            TickMath.getSqrtPriceAtTick(p.tickLower),
            TickMath.getSqrtPriceAtTick(p.tickUpper),
            totalUnits == 0 ? 0 : accountUnits.toUint128(),
            points
        );
    }

    /// @inheritdoc ITriptychRangeAdapter
    function shape(uint256 lpId) public view override returns (Shape memory) {
        Position memory p = _positions[lpId];
        PoolKey storage key = _pools[p.poolIndex].key;
        return Shape({
            token0: _token(key.currency0),
            token1: Currency.unwrap(key.currency1),
            sqrtPaX96: TickMath.getSqrtPriceAtTick(p.tickLower),
            sqrtPbX96: TickMath.getSqrtPriceAtTick(p.tickUpper),
            liquidity: p.liquidity
        });
    }

    /// @inheritdoc ITriptychAdapterViews
    /// @dev The adapter's own count: anyone can transfer receipts to a position's account
    function units(uint256 lpId) public view override returns (uint256) {
        return _positions[lpId].liquidity;
    }

    /// @inheritdoc ITriptychAdapterViews
    function poolId(uint256 lpId) external view override returns (bytes32) {
        return _pools[_positions[lpId].poolIndex].id;
    }

    /// @inheritdoc ITriptychAdapterViews
    function poolSqrtPriceX96(uint256 lpId) public view override returns (uint160) {
        return UniswapV4State.sqrtPriceX96(poolManager, _pools[_positions[lpId].poolIndex].id);
    }

    /// @inheritdoc ITriptychAdapterViews
    function quoteDeposit(bytes calldata data)
        external
        view
        override
        returns (address token0, address token1, uint256 amount0, uint256 amount1)
    {
        MintData memory d = abi.decode(data, (MintData));
        if (d.liquidity == 0) revert NoExactDeposit();
        _checkPool(d.poolKey);
        uint160 sqrtPriceX96 = UniswapV4State.sqrtPriceX96(poolManager, PoolId.unwrap(d.poolKey.toId()));
        (amount0, amount1) = LiquidityAmounts.mintAmountsAtTicks(sqrtPriceX96, d.tickLower, d.tickUpper, d.liquidity);
        (token0, token1) = _pairOf(d.poolKey);
    }

    /// @inheritdoc ITriptychAdapterViews
    function quoteIncrease(uint256 lpId, uint256 amount0Max, uint256 amount1Max)
        external
        view
        override
        returns (uint256 amount0, uint256 amount1, bytes memory data)
    {
        Position memory p = _positions[lpId];
        uint160 sqrtPriceX96 = UniswapV4State.sqrtPriceX96(poolManager, _pools[p.poolIndex].id);
        uint128 liquidity =
            LiquidityAmounts.liquidityAtTicks(sqrtPriceX96, p.tickLower, p.tickUpper, amount0Max, amount1Max);
        (amount0, amount1) = LiquidityAmounts.mintAmountsAtTicks(sqrtPriceX96, p.tickLower, p.tickUpper, liquidity);
        data = abi.encode(liquidity);
    }

    /*  ================================================
                            INTERNAL
        ================================================  */

    /// @dev Staked receipts earn no fees: nothing is ever pending
    function _pendingFees(uint256) internal pure override returns (uint256, uint256, uint256) {
        return (0, 0, 0);
    }

    // forge-lint: disable-next-line(empty-block)
    function _collectPending(uint256) internal override {}

    /// @dev Includes FABLES sitting in the position's account for a closed position's `lastHolder`
    function _rewardsOwedBeforeCut(address account, uint256 lpId) internal view override returns (uint256) {
        uint256 owed = super._rewardsOwedBeforeCut(account, lpId);
        Position memory p = _positions[lpId];
        if (p.poolIndex != 0 && p.liquidity == 0 && account == lastHolder[lpId]) {
            owed += rewardToken.balanceOf(accountOf(lpId));
        }
        return owed;
    }

    /// @dev FABLES that reached the position's account, not yet booked
    function _unbookedRewardGrowth(uint256 lpId) internal view override returns (uint256) {
        uint128 liquidity = _positions[lpId].liquidity;
        if (liquidity == 0) return 0;
        return FullMath.mulDiv(rewardToken.balanceOf(accountOf(lpId)), Q128, liquidity);
    }

    /// @dev A Fables hook from the allowlist, and never native ETH paired with WETH (both are reported as WETH)
    function _checkPool(PoolKey memory key) private view {
        address hooks = address(key.hooks);
        if (!isHook(hooks)) revert HookNotAllowed(hooks);
        if (key.currency1.isAddressZero()) revert UnsupportedPool();
        if (key.currency0.isAddressZero() && Currency.unwrap(key.currency1) == weth) {
            revert UnsupportedPool();
        }
    }

    /// @dev Deposits through the account what the tokens sent make (sized 1 wei under them: v4 rounds up what it
    ///      takes), or exactly `exact`, and refunds the rest to `refundTo`
    function _add(
        uint256 lpId,
        address account,
        PoolKey memory key,
        bytes32 id,
        Position memory p,
        uint128 exact,
        address refundTo
    ) private returns (uint128 liquidity, uint256 used0, uint256 used1) {
        (address token0, address token1) = _pairOf(key);
        uint256 amount0 = _sentIn(token0);
        uint256 amount1 = _sentIn(token1);
        uint160 sqrtPriceX96 = UniswapV4State.sqrtPriceX96(poolManager, id);

        liquidity = exact;
        if (liquidity == 0) {
            liquidity = LiquidityAmounts.liquidityAtTicks(
                sqrtPriceX96, p.tickLower, p.tickUpper, amount0 > 0 ? amount0 - 1 : 0, amount1 > 0 ? amount1 - 1 : 0
            );
        }
        if (liquidity > 0) {
            (used0, used1) = LiquidityAmounts.mintAmountsAtTicks(sqrtPriceX96, p.tickLower, p.tickUpper, liquidity);
            if (used0 > amount0 || used1 > amount1) revert Underfunded();
            (used0, used1) = _depositFrom(lpId, account, key, p, liquidity, used0, used1);
        }
        _sendPair(token0, token1, amount0 - used0, amount1 - used1, refundTo);
    }

    /// @dev Moves `max0`/`max1` to the account, which deposits `liquidity` with them; only the part of `max0`/`max1`
    ///      the ledger didn't take comes back to the adapter, so pre-existing donations on `account` neither lower
    ///      `used` below slippage minimums nor leak unbooked tokens into the adapter
    function _depositFrom(
        uint256 lpId,
        address account,
        PoolKey memory key,
        Position memory p,
        uint128 liquidity,
        uint256 max0,
        uint256 max1
    ) private returns (uint256 used0, uint256 used1) {
        bool native = key.currency0.isAddressZero();
        address token0 = Currency.unwrap(key.currency0);
        address token1 = Currency.unwrap(key.currency1);
        address hook = address(key.hooks);
        uint256 before0 = native ? account.balance : token0.balanceOf(account);
        uint256 before1 = token1.balanceOf(account);
        bytes memory depositCall = abi.encodeCall(
            IFablesLedger.deposit,
            (key, p.tickLower, p.tickUpper, liquidity, max0.toUint128(), max1.toUint128(), block.timestamp)
        );
        if (max1 > 0) {
            token1.safeTransfer(account, max1);
            _accountApprove(lpId, token1, hook, max1);
        }
        if (native) {
            if (max0 > 0) {
                IWETH9(weth).withdraw(max0);
                // The position's own account, which this adapter created; the ledger refunds what it didn't take
                // forge-lint: disable-next-line(arbitrary-send-eth)
                account.safeTransferETH(max0);
            }
        } else if (max0 > 0) {
            token0.safeTransfer(account, max0);
            _accountApprove(lpId, token0, hook, max0);
        }
        _accountCall(lpId, hook, native ? max0 : 0, depositCall);
        uint256 after0 = native ? account.balance : token0.balanceOf(account);
        uint256 after1 = token1.balanceOf(account);
        uint256 left0 = after0 > before0 ? after0 - before0 : 0;
        uint256 left1 = after1 > before1 ? after1 - before1 : 0;
        if (left0 > max0) left0 = max0;
        if (left1 > max1) left1 = max1;
        if (left0 > 0) {
            if (native) {
                _pullEth(lpId, account, left0);
                IWETH9(weth).deposit{value: left0}();
            } else {
                _takeBack(lpId, token0, hook, left0);
            }
        }
        if (left1 > 0) {
            _takeBack(lpId, token1, hook, left1);
        }
        used0 = max0 - left0;
        used1 = max1 - left1;
    }

    /// @dev Withdraws `liquidity` from the account's receipts: ERC-20 principal straight to `to`, a native pool's
    ///      through the adapter (its ETH paid as WETH)
    function _remove(uint256 lpId, PoolKey memory key, Position memory p, uint128 liquidity, address to)
        private
        returns (uint256 amount0, uint256 amount1)
    {
        bool native = key.currency0.isAddressZero();
        address token0 = Currency.unwrap(key.currency0);
        address token1 = Currency.unwrap(key.currency1);
        address recipient = native ? address(this) : to;
        uint256 before0 = native ? address(this).balance : token0.balanceOf(recipient);
        uint256 before1 = token1.balanceOf(recipient);
        _ledgerCall(
            lpId,
            key,
            abi.encodeCall(
                IFablesLedger.withdraw, (key, p.tickLower, p.tickUpper, liquidity, recipient, 0, 0, block.timestamp)
            )
        );
        amount0 = (native ? address(this).balance : token0.balanceOf(recipient)) - before0;
        amount1 = token1.balanceOf(recipient) - before1;
        if (native) {
            if (amount0 > 0) IWETH9(weth).deposit{value: amount0}();
            _sendPair(weth, token1, amount0, amount1, to);
        }
    }

    /// @dev Before any change to a position's liquidity: the FABLES that reached its account comes in and `account`'s
    ///      share of it is booked
    function _settle(uint256 lpId, Position memory p, address fablesAccount, address account, uint256 balance) private {
        _sweepRewards(lpId, p, fablesAccount);
        _checkpointRewards(account, lpId, balance);
    }

    /// @dev What a deposit left in the position's account comes back, and the hook's allowance ends
    function _takeBack(uint256 lpId, address token, address hook, uint256 amount) private {
        _accountApprove(lpId, token, hook, 0);
        _accountTransfer(lpId, token, address(this), amount);
    }

    /// @dev Moves the FABLES that reached the account to the adapter and books it: over the position's units, or to
    ///      `lastHolder` once they left
    function _sweepRewards(uint256 lpId, Position memory p, address account) private {
        if (account == address(0)) return;
        uint256 amount = rewardToken.balanceOf(account);
        if (amount == 0) return;
        _accountTransfer(lpId, rewardToken, address(this), amount);
        _holdRewards(amount);
        if (p.liquidity > 0) {
            _bookRewardGrowth(lpId, amount, p.liquidity);
        } else {
            rewardCheckpoints[lastHolder[lpId]][lpId].owed += amount;
            positionRewards[lpId] += amount;
        }
    }

    /// @dev Staking earns FABLES only while the ledger and the pool take stakes (a global pause on every ledger, a
    ///      per-pool one on the newer ledger) and the pool's gauge earns
    function _stakeable(PoolKey memory key, bytes32 id) private view returns (bool) {
        address hook = address(key.hooks);
        if (IFablesLedger(hook).paused()) return false;
        if (hookVersion[hook] == 2 && IFablesLedgerV2(hook).pausedFor(PoolId.wrap(id))) return false;
        address gate = IFablesLedger(hook).ballotGate();
        return gate != address(0) && IFablesBallotGate(gate).isGaugeEarning(PoolId.wrap(id));
    }

    /// @dev Stakes receipts with the hook's ledger signature (4-arg v1, 5-arg v2 with `minGaugeWeight = 0`)
    function _stake(uint256 lpId, PoolKey memory key, int24 tickLower, int24 tickUpper, uint128 shares) private {
        bytes memory data = hookVersion[address(key.hooks)] == 2
            ? abi.encodeCall(IFablesLedgerV2.stake, (key, tickLower, tickUpper, shares, 0))
            : abi.encodeCall(IFablesLedger.stake, (key, tickLower, tickUpper, shares));
        _ledgerCall(lpId, key, data);
    }

    /// @dev Adds a hook (idempotent) and detects whether it runs the newer ledger (`pausedFor`)
    function _addHook(address hook) private {
        if (hook == address(0) || hook.code.length == 0) revert UnsupportedPool();
        if (hookVersion[hook] != 0) return;
        IFablesLedger(hook).paused();
        (bool ok, bytes memory ret) =
            hook.staticcall(abi.encodeCall(IFablesLedgerV2.pausedFor, (PoolId.wrap(bytes32(0)))));
        uint8 version = ok && ret.length == 32 ? 2 : 1;
        // forge-lint: disable-next-line(missing-events-access-control)
        hookVersion[hook] = version;
        emit AddHook(hook, version);
    }

    /// @dev Returns native ETH from a position's account to this adapter during `_depositFrom`
    function _pullEth(uint256 lpId, address account, uint256 amount) private {
        // forge-lint: disable-next-line(missing-events-access-control)
        _ethFrom = account;
        _accountCall(lpId, address(this), amount, "");
        _ethFrom = address(0);
    }

    /// @dev Only an allowed hook: the balances read around it measure what it paid
    function _ledgerCall(uint256 lpId, PoolKey memory key, bytes memory data) private {
        // forge-lint: disable-next-line(reentrancy-balance)
        _accountCall(lpId, address(key.hooks), data);
    }

    function _tokens(uint256 lpId) internal view override returns (address, address) {
        PoolKey storage key = _pools[_positions[lpId].poolIndex].key;
        return (_token(key.currency0), Currency.unwrap(key.currency1));
    }

    /// @dev The pool's two tokens as Triptych reports them: WETH for native ETH
    function _pairOf(PoolKey memory key) private view returns (address, address) {
        return (_token(key.currency0), Currency.unwrap(key.currency1));
    }

    function _token(Currency currency) private view returns (address) {
        return currency.isAddressZero() ? weth : Currency.unwrap(currency);
    }
}
