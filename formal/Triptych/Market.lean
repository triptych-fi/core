import Triptych.Evm

/-!
# Lending markets

`toShares`/`toAssets` (lender shares) and `toDebt`/`toPrincipal` (a debt is its principal times the market's borrow
index) are `Market`'s, `addDebt`/`repayAmounts`/`liquidationRepayAmounts`/`repay`/`reduceDebt` are `BorrowLogic`'s,
`writeOff` is `TriptychMarketManager._writeOff`; the vectors compare them with the Solidity, reverts included.

`Lending` names the conversion each call site makes, so `Spec` can state properties of any wiring and
`Mutants` can show the statements reject wrong ones. `Pool` and `LendAction` model the lender side as a state
machine. It allows more than the contract does (no zero-amount reverts, no `uint128` caps, a withdrawal is
limited by all assets rather than cash), so a safety property proved for it holds for the contract too.
-/

namespace Triptych

inductive Rounding
  | down
  | up
  deriving DecidableEq, Repr

def VIRTUAL_SHARES : Nat := 1000000
def VIRTUAL_ASSETS : Nat := 1

/-- The borrow index's scale: a principal of 1 owes 1 at an index of `RAY`. -/
def RAY : Nat := 10 ^ 27

/-- `Market.toShares`: lender shares, rounded down. -/
def toShares (assets totalAssets totalShares : Nat) : Option Nat := do
  let shares ← add256 totalShares VIRTUAL_SHARES
  let total ← add256 totalAssets VIRTUAL_ASSETS
  mulDiv assets shares total

/-- `Market.toAssets`: what lender shares are worth, rounded down. -/
def toAssets (shares totalAssets totalShares : Nat) : Option Nat := do
  let total ← add256 totalAssets VIRTUAL_ASSETS
  let allShares ← add256 totalShares VIRTUAL_SHARES
  mulDiv shares total allShares

/-- `Market.toDebt`: what `principal` owes at `index`. -/
def toDebt (principal index : Nat) : Rounding → Option Nat
  | .up => mulDivUp principal index RAY
  | .down => mulDiv principal index RAY

/-- `Market.toPrincipal`: the principal that owes `assets` at `index`. -/
def toPrincipal (assets index : Nat) : Rounding → Option Nat
  | .up => mulDivUp assets RAY index
  | .down => mulDiv assets RAY index

/-- The accounting fields of `Market.State`. -/
structure Market where
  totalSupplyAssets : Nat
  totalBorrowPrincipal : Nat
  borrowIndex : Nat
  deriving DecidableEq, Repr

/-- `Market.totalBorrowAssets`: what the market is owed, its principal times the index, rounded down. Both are
`uint128` in the contract, so it never reverts there. -/
def Market.owed (m : Market) : Nat := m.totalBorrowPrincipal * m.borrowIndex / RAY

/-- `DebtLanes`: one position holds under 2^119 of principal in a market. -/
def MAX_POSITION_PRINCIPAL : Nat := 2 ^ 119 - 1

/-- The lender shares a borrow's fee mints (`BorrowLogic.addDebt`). -/
def feeSharesOf (m : Market) (fee totalSupplyShares : Nat) : Option Nat :=
  if fee = 0 then some 0 else toShares fee m.totalSupplyAssets totalSupplyShares

/-- `BorrowLogic.addDebt` for a position without debt in the market: `(principal, feeShares, market after)`.
Lenders get what the market is owed more than it sent. -/
def addDebt (m : Market) (assets fee totalSupplyShares : Nat) : Option (Nat × Nat × Market) := do
  let cash ← sub m.totalSupplyAssets m.owed
  require (assets ≤ cash)
  let feeShares ← feeSharesOf m fee totalSupplyShares
  let principal ← toPrincipal (← add256 assets fee) m.borrowIndex .up
  let total ← add128 m.totalBorrowPrincipal (← toU128 principal)
  let m₁ : Market := { m with totalBorrowPrincipal := total }
  let supply ← toU128 (m.totalSupplyAssets + m₁.owed - m.owed - assets)
  require (principal ≤ MAX_POSITION_PRINCIPAL)
  pure (principal, feeShares, { m₁ with totalSupplyAssets := supply })

/-- `BorrowLogic.repayAmounts`: `(assets repaid, principal cleared)`. A payment under the whole debt clears the
principal it covers, rounded down. -/
def repayAmounts (m : Market) (principal assets : Nat) : Option (Nat × Nat) := do
  require (principal ≠ 0)
  let debt ← toDebt principal m.borrowIndex .up
  if debt ≤ assets then pure (debt, principal) else do
    require (assets ≠ 0)
    pure (assets, ← toPrincipal assets m.borrowIndex .down)

/-- `BorrowLogic.liquidationRepayAmounts`: `(assets charged, principal cleared)`. A liquidation's payment under the
whole debt clears the principal it covers, rounded up, and is charged what that principal owes, rounded up: the
liquidator bears the rounding. -/
def liquidationRepayAmounts (m : Market) (principal assets : Nat) : Option (Nat × Nat) := do
  require (principal ≠ 0)
  let debt ← toDebt principal m.borrowIndex .up
  if debt ≤ assets then pure (debt, principal) else do
    require (assets ≠ 0)
    let cleared ← toPrincipal assets m.borrowIndex .up
    pure (← toDebt cleared m.borrowIndex .up, cleared)

/-- `BorrowLogic.reduceDebt`: `(what the market is owed less, market after)`. -/
def reduceDebt (m : Market) (principal : Nat) : Option (Nat × Market) := do
  let left ← sub m.totalBorrowPrincipal (← toU128 principal)
  let m₁ : Market := { m with totalBorrowPrincipal := left }
  pure (m.owed - m₁.owed, m₁)

/-- `BorrowLogic.repay`: the principal comes off; lenders get what was paid over what the market is owed less. -/
def repay (m : Market) (principal paid : Nat) : Option Market := do
  let (booked, m₁) ← reduceDebt m principal
  let total ← add256 m.totalSupplyAssets paid
  let supply ← toU128 (← sub total booked)
  pure { m₁ with totalSupplyAssets := supply }

/-- `TriptychMarketManager._writeOff` on an accrued market: `(what lenders lose, market after)`. The principal comes off
and lenders lose what the market is owed less; `totalSupplyAssets` stops at 0. -/
def writeOff (m : Market) (principal : Nat) : Option (Nat × Market) := do
  let (loss, m₁) ← reduceDebt m principal
  pure (loss, { m₁ with totalSupplyAssets := m.totalSupplyAssets - loss })

inductive MarketAction
  | supply (assets : Nat)
  | withdraw (assets : Nat)
  | borrow (assets fee totalSupplyShares : Nat)
  /-- A position holding `principal` repays up to `assets`. -/
  | repay (principal assets : Nat)
  /-- A position holding `principal` is written off. -/
  | writeOff (principal : Nat)
  /-- Interest: the borrow index grows to `index`. -/
  | accrue (index : Nat)
  deriving DecidableEq, Repr

/-- One action on a market's accounting, `writeOff` given so mutants can replace it. A position is any principal
up to the total. -/
def marketStep (wo : Market → Nat → Option (Nat × Market)) (m : Market) : MarketAction → Option Market
  | .supply x => pure { m with totalSupplyAssets := m.totalSupplyAssets + x }
  | .withdraw a => do
    let cash ← sub m.totalSupplyAssets m.owed
    require (a ≤ cash)
    pure { m with totalSupplyAssets := m.totalSupplyAssets - a }
  | .borrow d fee supplyShares => do
    let r ← addDebt m d fee supplyShares
    pure r.2.2
  | .repay q x => do
    require (q ≤ m.totalBorrowPrincipal)
    let r ← repayAmounts m q x
    repay m r.2 r.1
  | .writeOff q => do
    require (q ≤ m.totalBorrowPrincipal)
    let r ← wo m q
    pure r.2
  | .accrue index => do
    require (m.borrowIndex ≤ index)
    let m₁ : Market := { m with borrowIndex := index }
    pure { m₁ with totalSupplyAssets := m.totalSupplyAssets + (m₁.owed - m.owed) }

def marketRun (wo : Market → Nat → Option (Nat × Market)) (m : Market) : List MarketAction → Option Market
  | [] => pure m
  | act :: rest => do marketRun wo (← marketStep wo m act) rest

/-- The conversion each call site makes. The lender side takes an amount, total assets and total shares; the debt
side takes an amount and the borrow index. -/
structure Lending where
  supplyShares : Nat → Nat → Nat → Option Nat
  withdrawAssets : Nat → Nat → Nat → Option Nat
  borrowPrincipal : Nat → Nat → Option Nat
  debtOf : Nat → Nat → Option Nat
  repayPrincipal : Nat → Nat → Option Nat

/-- Triptych's wiring. -/
def triptych : Lending where
  -- `TriptychMarketManager.supply`; also the borrow fee's, the liquidation fee's and the reserve's shares
  supplyShares := toShares
  -- `TriptychMarketManager.withdraw`
  withdrawAssets := toAssets
  -- `BorrowLogic.addDebt`
  borrowPrincipal x i := toPrincipal x i .up
  -- `BorrowLogic.repayAmounts`, `TriptychMarketManager.debtOf`
  debtOf p i := toDebt p i .up
  -- `BorrowLogic.repayAmounts`, below the whole debt
  repayPrincipal x i := toPrincipal x i .down

/-- The lender side of a market: `totalSupplyAssets` and the lender shares' total supply. -/
structure Pool where
  assets : Nat
  shares : Nat
  deriving DecidableEq, Repr

inductive LendAction
  /-- A supply; the borrow fee, the liquidation fee and the reserve are supplies too. -/
  | supply (assets : Nat)
  | withdraw (shares : Nat)
  /-- Interest added to `totalSupplyAssets` (the part not minted to the reserve). -/
  | accrue (interest : Nat)
  deriving DecidableEq, Repr

/-- One action: the pool after it, and the assets it paid out (negative for a supply). -/
def Lending.step (l : Lending) (p : Pool) : LendAction → Option (Pool × Int)
  | .supply x => do
    let s ← l.supplyShares x p.assets p.shares
    pure (⟨p.assets + x, p.shares + s⟩, -(x : Int))
  | .withdraw s => do
    if p.shares < s then none
    let a ← l.withdrawAssets s p.assets p.shares
    if p.assets < a then none
    pure (⟨p.assets - a, p.shares - s⟩, (a : Int))
  | .accrue i => pure (⟨p.assets + i, p.shares⟩, 0)

/-- A sequence of actions: the pool after them, and the net assets paid out. -/
def Lending.run (l : Lending) (p : Pool) : List LendAction → Option (Pool × Int)
  | [] => pure (p, 0)
  | act :: rest => do
    let (p₁, out₁) ← l.step p act
    let (p₂, out₂) ← l.run p₁ rest
    pure (p₂, out₁ + out₂)

/-- Interest added by a sequence of actions. -/
def interestOf : List LendAction → Nat
  | [] => 0
  | .accrue i :: rest => i + interestOf rest
  | _ :: rest => interestOf rest

end Triptych
