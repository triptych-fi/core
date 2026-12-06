// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @notice Minimal surface of the LP ledger every live Fables hook carries (`FablesLedger`, verified on Robinhood
///         Chain). Older hooks (RampETH, NVDA/GLD/SPY/TSLA RWA) expose 4-arg `stake` and global `paused`; newer hooks
///         (FablesRamp, SPCX RWA) also implement `IFablesLedgerV2` (5-arg `stake` and per-pool `pausedFor`)
interface IFablesLedger {
    /// @dev Layout as the ledger's `LedgerTypes.sol`
    struct UserPosition {
        uint128 staked;
        uint128 owed0;
        uint128 owed1;
        uint256 checkpoint0X128;
        uint256 checkpoint1X128;
        uint256 stakedCheckpoint0X128;
        uint256 stakedCheckpoint1X128;
        uint256 forgone0;
        uint256 forgone1;
    }

    /// @dev Layout as the ledger's `LedgerTypes.sol`
    struct RangeState {
        uint128 totalShares;
        uint128 totalStaked;
        uint256 accFee0X128;
        uint256 accFee1X128;
        uint256 accStaked0X128;
        uint256 accStaked1X128;
        uint128 stakedResidual0;
        uint128 stakedResidual1;
        uint64 collectionSeq;
        uint64 resetSeq;
    }

    /// @notice Mints `liquidity` receipts to the caller and pulls what they cost from it (native ETH: `msg.value` at
    ///         least `amount0Max`, the rest refunded). Paused with the ledger
    function deposit(
        PoolKey calldata key,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        uint128 amount0Max,
        uint128 amount1Max,
        uint256 deadline
    ) external payable;

    /// @notice Burns the caller's receipts, unstaking what it needs, and pays the principal to `to`. Never paused
    function withdraw(
        PoolKey calldata key,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        address to,
        uint128 amount0Min,
        uint128 amount1Min,
        uint256 deadline
    ) external;

    /// @notice Pays the caller's fees, the claim fee already taken. Paused with the ledger
    function claimFees(PoolKey calldata key, int24 tickLower, int24 tickUpper, address to, uint16 maxFeeBps) external;

    /// @notice Staked receipts give their fees to the pool's voters and earn FABLES. Paused with the ledger
    function stake(PoolKey calldata key, int24 tickLower, int24 tickUpper, uint128 shares) external;

    /// @notice Never paused
    function unstake(PoolKey calldata key, int24 tickLower, int24 tickUpper, uint128 shares) external;

    function paused() external view returns (bool);

    /// @notice The voter, which says which pools' gauges earn
    function ballotGate() external view returns (address);

    function userPosition(uint256 rangeId, address owner) external view returns (UserPosition memory);

    function rangeState(uint256 rangeId) external view returns (RangeState memory);
}

/// @notice Extensions on Fables' newer ledger (FablesRamp, SPCX RWA): per-pool pause and a 5-argument `stake`
interface IFablesLedgerV2 is IFablesLedger {
    /// @notice Staked receipts give their fees to the pool's voters and earn FABLES. `minGaugeWeight` 0: no check
    function stake(PoolKey calldata key, int24 tickLower, int24 tickUpper, uint128 shares, uint256 minGaugeWeight)
        external;

    /// @notice Whether `poolId` is paused (blocks `deposit`, `claimFees` and `stake`, never `withdraw` or `unstake`)
    function pausedFor(PoolId poolId) external view returns (bool);
}

/// @notice Fables' voter, as the ledger reads it
interface IFablesBallotGate {
    /// @notice Whether staking in the pool earns FABLES: a live gauge with votes
    function isGaugeEarning(PoolId poolId) external view returns (bool);
}

/// @notice Fables' emission stream (`FablesEmissionStream`, verified on Robinhood Chain): FABLES settled off-chain each
///         hour as a merkle root of running totals, one leaf per account
interface IFablesEmissionStream {
    /// @notice Mints `cumulative` less what the leaf already claimed to its account; anyone may call. `kind` 0 is an
    ///         account, its `id` the address as a number. Proofs: `fables-proofs.s3.amazonaws.com/stream/latest.json`
    function claim(uint8 kind, uint256 id, uint256 cumulative, bytes32[] calldata proof) external;

    /// @notice A leaf's key, for `claimedOf`
    function keyOf(uint8 kind, uint256 id) external pure returns (bytes32);

    /// @notice What a leaf has claimed so far, of its running total
    function claimedOf(bytes32 key) external view returns (uint256);

    /// @notice How many roots were posted; the latest is `rootAt(rootCount() - 1)`
    function rootCount() external view returns (uint256);

    /// @notice A posted root, its total and the hour it settles
    function rootAt(uint256 seq) external view returns (bytes32 root, uint256 cumulativeTotal, uint64 asOf);
}
