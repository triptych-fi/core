# Writing an adapter

An adapter turns one DEX's liquidity positions into Triptych collateral. The core only calls `ITriptychAdapter`
(`interfaces/ITriptychAdapter.sol`); everything that knows about the DEX lives here. The protocol is explained at
[docs.triptych.fi](https://docs.triptych.fi).

## 1. Pick the base(s) and interfaces

| The DEX | Base | Adapters |
|---|---|---|
| keeps fees inside the position, where they compound | `BaseAdapter` | v2 |
| keeps fees per position in the pool until collected | `FeeLedger` | v3 |
| forces fee collection on every change, or only all at once | `HeldFeesAdapter` | v4, Ekubo |
| also pays rewards | `RewardLedger` | Aero, Fables |
| pool key doesn't fit in the position slot | `PoolRegistry` | v4, Ekubo, Aero, Fables |
| books balances, IOUs or rewards per address instead of per position | `PositionAccounts` | Aero, Fables |

`UniswapV4Adapter` takes pools without a hook and with any hook whose address has none of the four removal and
liquidity-delta permissions (`LIQUIDITY_FLAGS`; hook policy).

Interfaces: `ITriptychRangeAdapter`, plus `ITriptychRewardsAdapter` when there are rewards and `ITriptychStakeAdapter`
when a holder stakes and unstakes a position (Aero; a Fables position is always staked). `BaseAdapter` already brings
`ITriptychAdapter` (what the core calls) and `ITriptychAdapterViews` (views for the periphery, the app and indexers).

## 2. Storage

- `mapping(uint256 lpId => Position) _positions` (or `positions`, public, when the struct already says everything a
  reader needs). Keep a `Position` in as few slots as possible: health checks read it.
- Key the pool by the DEX's own id when it fits in the position's slot (v2 and v3: the pool address); otherwise inherit
  `PoolRegistry`, store `uint32 poolIndex` in `Position`, and store details in `mapping(uint32 => Pool) _pools`.
- A `positions(lpId)` view returns the position with its pool, for apps and tests.

## 3. Names

| Name | Does |
|---|---|
| `_checkPool` | reverts at open unless the pool is the DEX's own and supported (no hook or extension) |
| `_mint` | creates the DEX position, where minting is separate from adding (Ekubo, Aero) |
| `_add` | adds the tokens sent to the adapter and refunds what wasn't used |
| `_remove` | removes liquidity and sends principal to `to` |
| `_pairOf`, `_token` | a pool's tokens as Triptych reports them (native ETH as WETH) |
| `_tokens` | a position's tokens (`HeldFeesAdapter`) |
| `_pendingFees`, `_collectPending`, `_collectFees` | pending fee preview and collection (`HeldFeesAdapter`) |
| `_unbookedRewardGrowth`, `_stakeable`, `_stake`, `_unstake` | rewards and staking (`RewardLedger`) |

Sections, in order: types, state, constructor, deposits (rewards, fees), callbacks, views, internal.

## 4. Rules

- No `try`/`catch`.
- The DEX's own math, never Solady math (exception: a Uniswap v2 adapter uses `FixedPointMathLib.sqrt`, as Uniswap v2 has no Solidity 0.8 square root).
- No minimum sizes below the router.
- Hold nothing: forced payouts go to the user in the same call.
- Only a full redeem of an account's units pays fees and rewards.
- A liquidation is a unit transfer, and bookmarks move with the seized units.
- No adapter overrides `seize`, `_moveMarks`, `collectFees`, or the checkpoint or payout functions of `FeeLedger` / `RewardLedger`. `_previewGrowth` must never revert.
- A DEX's pause or emergency mode never blocks a redeem or a liquidation.
- Every adapter works for pools that contain its reward token and for pools with native ETH.
- Collateral value (`amountsAt`) is liquidity at oracle prices only, never fees or rewards.
- Events are named after functions.
- NatSpec on the public API; no other comments except gotchas about the outside protocol.
- Per-position accounts (`PositionAccounts` / `PositionAccount`, non-upgradeable EIP-1167 clones with `_adapter` fixed on each adapter's implementation copy) only when the DEX books balances, IOUs or rewards per address instead of per position (Aero, Fables). Never for Uniswap v2/v3/v4 or Ekubo.

## 5. Tests

- Inherit `AdapterSuite` (or `RewardsAdapterSuite`) from `test/utils/AdapterSuite.sol`.
- Check Triptych's count against the DEX after every test (`positionManager.totalSupply(id) == adapter.units(id)` and balance
  accounting).
- Run `forge test`.
