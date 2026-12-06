# Triptych core

Triptych is a lending protocol that turns DEX liquidity positions into collateral. A liquidity provider borrows
against their position to add leverage, and lenders earn the interest. This repository holds the smart contracts,
their tests, and Lean proofs about the core math.

- Docs: [docs.triptych.fi](https://docs.triptych.fi)
- Live addresses (Robinhood Chain, chain id 4663): [`deployments/robinhood.json`](deployments/robinhood.json)

## How it fits together

<p align="center"><img src="images/architecture.svg" alt="How Triptych's contracts connect" width="720"></p>

A **set** is a pair of immutable contracts, created by `TriptychFactory`:

- **`TriptychMarketManager`**: the lenders' side. One lending market per asset (lender shares are ERC-6909, id = asset)
  and the debt of positions. Anyone can supply, withdraw and repay; only its paired position manager can open, move or
  write off debt.
- **`TriptychPositionManager`**: the borrowers' side. LP positions (ERC-6909, id = position, balance = units), health
  checks, liquidations and `unlock()`.

Each DEX joins a set through an **adapter**, the only code that knows about that exchange. The live Core set shares one
lending pool between Uniswap v3, Uniswap v4 and Fables. Settings live in one `TriptychRiskConfig`, prices come from
`TriptychOracle` (Chainlink), and the factory admin is an OpenZeppelin `TimelockController`, which also receives
the protocol's fees.

A position is healthy when its collateral still covers its debt times the liquidation penalty with each token's price
stressed down and up: the four-corner check, explained in the docs under
[The health check](https://docs.triptych.fi/math/health-check).

## Layout

```
src/
├── core/          TriptychCore (shared base) → TriptychMarketManager, TriptychPositionManager
├── modules/       TriptychFactory, TriptychRiskConfig, TriptychOracle, PythFeed (a Pyth feed read as a Chainlink
│                  aggregator), deployers/ (the 24 KB limit)
├── adapters/      BaseAdapter, FeeLedger, HeldFeesAdapter, RewardLedger, PoolRegistry, PositionAccount(s),
│                  UniswapV3Adapter, UniswapV4Adapter, FablesAdapter; README: writing an adapter
├── periphery/     TriptychBaseRouter (+ routers/, one per DEX), TriptychAutomator, TriptychLens, TriptychPreviews
├── tokens/        TriptychERC6909, ERC20
├── interfaces/    the contracts' APIs, plus external/ (Pyth's interface files, copied unmodified)
├── types/         one file a type: Currency, Price, Holdings, HealthResult, TokenRisk, DebtLane, ...
└── libraries/     Market, HealthMath, HealthLogic, BorrowLogic, LiquidationLogic, FeeLogic, RangeAmounts, ...
                   (all inlined), uniswap/ (Triptych code on Uniswap's math)
test/              unit, fuzz and invariant tests, fork tests (fork/), Medusa harnesses
script/            DeployTriptych (the whole deployment), the vector generator, maintenance scripts
deployments/       the live addresses
formal/            Lean 4 + Mathlib proofs about a model of the core math, and a Quint model of unlock()
```

Libraries are git submodules in `lib/`, pinned: Uniswap v3-core, v3-periphery, v4-core and v4-periphery, Permit2,
OpenZeppelin, Solady, Chainlink (`chainlink-brownie-contracts`) and forge-std. `remappings.txt` lists them all.

## Build and test

Needs [Foundry](https://getfoundry.sh).

```
git clone --recurse-submodules https://github.com/triptych-fi/core.git && cd core
forge build
forge test                                     # unit, fuzz, invariant and fork tests, on Solar (fast)
FOUNDRY_PROFILE=solc forge test                # on the deploy compiler (solc, via-IR); CI runs this
FOUNDRY_PROFILE=solc forge test --match-contract GasBenchmark -vv
FOUNDRY_PROFILE=slither slither .              # static analysis (slither-analyzer 0.11.6)
medusa fuzz                                    # the Medusa campaign (medusa.json)
```

Copy `.env.example` to `.env` to set the optional variables. Fork tests read `ETH_RPC_URL` and `ROBINHOOD_RPC_URL`
and skip without them.

The Lean proofs: `cd formal && scripts/check.sh` (see [`formal/README.md`](formal/README.md)). It checks that the
statements are unchanged, builds the proofs, rejects any `sorry` or axiom, and replays the Solidity's test vectors
(`formal/vectors`, written by `script/SdkVectors.s.sol`) through the model.

## Rules

- No proxies, no upgradeability. Changeable behavior lives in separate immutable modules the core points to.
- The core is exchange-agnostic. Exchange code lives only in adapters.
- The contracts and their defaults are the same on every chain.

## Security

The contracts have not been audited yet. Report vulnerabilities privately: see [SECURITY.md](SECURITY.md).

## License

The core (`src/core/`) and the libraries holding its logic (`BorrowLogic`, `DebtLanes`, `HealthLogic`,
`LiquidationLogic`, `LockLogic`, `CurrencyDelta`, `NonzeroDeltaCount`, `Market`, `DebtLane`) are under the Business
Source License 1.1 ([BUSL_LICENSE](licenses/BUSL_LICENSE)), which becomes MIT on 2030-11-23. Everything else
(interfaces, types, math, tokens, adapters, modules, periphery and scripts) is MIT
([MIT_LICENSE](licenses/MIT_LICENSE)). Each file states its license in its header; tests are `UNLICENSED`; vendored
code keeps its own license.
