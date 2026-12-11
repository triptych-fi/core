import Triptych.Proofs.Adapters
import Triptych.Proofs.BadDebt
import Triptych.Proofs.Borrowers
import Triptych.Proofs.Fee
import Triptych.Proofs.Fees
import Triptych.Proofs.Liquidation
import Triptych.Proofs.Repayments
import Triptych.Proofs.Rewards
import Triptych.Proofs.Health
import Triptych.Proofs.Range

/-!
# Each frozen statement, proved for Triptych

One theorem per row of the README's table, typed by the statement in `Spec.lean` applied to Triptych's wiring.
-/

namespace Triptych.Check

open Spec Proofs FeeModel

theorem c1 : SharesRounding toShares := sharesRounding
theorem c2 : AssetsRounding toAssets := assetsRounding
theorem c3 : DebtRounding toDebt := debtRounding
theorem c4 : PrincipalRounding toPrincipal := principalRounding
theorem l1 : SupplyWithdrawRoundTrip triptych := supplyWithdrawRoundTrip
theorem l2 : RoundTripLoss triptych := roundTripLoss
theorem l3 : PriceNeverFalls triptych := priceNeverFalls
theorem l4 : PriceNeverFallsOverAnySequence triptych := priceNeverFallsOverAnySequence
theorem l5 : NoFreeLunch triptych := noFreeLunch
theorem b1 : BorrowOwesAtLeastBorrowed triptych := borrowOwesAtLeastBorrowed
theorem b2 : RepayNeverOverCredits triptych := repayNeverOverCredits
theorem m1 : CashNeverNegative writeOff := cashNeverNegative
theorem w1 : WriteOffCostsAtMostTheDebt writeOff := writeOffCostsAtMostTheDebt
theorem w2 : BorrowThenWriteOff writeOff := borrowThenWriteOff
theorem w3 : WriteOffChargesNoOneElse writeOff := writeOffChargesNoOneElse
theorem w4 : LastWriteOffLeavesNoDebt writeOff := lastWriteOffLeavesNoDebt
theorem b3 : RepayNeverLowersDebtPrice repay := repayNeverLowersDebtPrice
theorem b4 : RepayPaysLenders repay := repayPaysLenders
theorem b5 : LastRepayLeavesNoDebt repay := lastRepayLeavesNoDebt
theorem r1 : NothingStuck triptychRewards := nothingStuck
theorem r2 : PaidAtMostArrived triptychRewards := paidAtMostArrived
theorem r3 : CreditedAtMostItsShare triptychRewards := creditedAtMostItsShare
theorem fl1 {A : Type} [Fintype A] [DecidableEq A] : FeesCollectable (triptychFees A) := feesCollectable
theorem fl2 {A : Type} [Fintype A] [DecidableEq A] : FeesPaidAtMostEarned (triptychFees A) := feesPaidAtMostEarned
theorem fl3 {A : Type} [Fintype A] [DecidableEq A] : FeesCreditedAtMostItsShare (triptychFees A) :=
  feesCreditedAtMostItsShare
theorem s1 {A : Type} [Fintype A] [DecidableEq A] : SeizeMovesItsShare (triptychFees A) := seizeMovesItsShare
theorem s2 {A : Type} [Fintype A] [DecidableEq A] : SeizeNeverReverts (triptychFees A) := seizeNeverReverts
theorem q1 : LiquidatorTakesNoMore triptychLiquidation := liquidatorTakesNoMore
theorem q2 : LendersLoseOnlyRounding triptychLiquidation := lendersLoseOnlyRounding
theorem q3 : CoveredStaysCovered triptychLiquidation := coveredStaysCovered
theorem q4 : DustNeverBlocks triptychLiquidation := dustNeverBlocks
theorem q5 : BorrowerPaysForWhatIsCleared triptychLiquidation := borrowerPaysForWhatIsCleared
theorem q6 : LiquidationClearsDebt triptychLiquidation := liquidationClearsDebt
theorem f1 : FeeAtMostShareOfGain liquidationFee := feeAtMostShareOfGain
theorem f2 : NoFeeOnBadDebt liquidationFee := noFeeOnBadDebt
theorem f3 : FeeLosesOnlyRounding liquidationFee := feeLosesOnlyRounding
theorem h1 : CheckCoversBox fourCorners := checkCoversBox
theorem a1 : NeverOverReports amountsAt := neverOverReports
theorem a2 : RangeValueConcave rangeValue := rangeValueConcave
theorem a3 : NeverReverts amountsAt := neverReverts
theorem a4 : SplittingAddsNothing amountsAt := splittingAddsNothing
theorem i1 : IdsNeverCollide positionId := idsNeverCollide
theorem p1 : PausedAdapterCannotBorrow adapterIndex := pausedAdapterCannotBorrow

/-- Statement 4 for every adapter: a range position that passes the exact check is covered across the box. -/
theorem rangePositionCovered {a b L : ℝ} (ha : 0 < a) (hab : a < b) (hL : 0 ≤ L) :
    ∀ p σ d others pen, 0 < p.1 → 0 < p.2 → 1 ≤ σ.1 → 1 ≤ σ.2 → 0 ≤ d.1 → 0 ≤ d.2 → 0 ≤ pen →
      fourCorners (rangeValue a b L) p σ d others pen →
      ∀ q ∈ box p σ, ∀ others' ≤ others, pen * debtsAt d others' q ≤ rangeValue a b L q :=
  fun p σ d others pen => h1 (rangeValue a b L) p σ d others pen (a2 a b L ha hab hL)

end Triptych.Check
