import Triptych.Proofs.Basic

/-! Token flows in the SDK's swap-enabled reduction, before market principal rounding.
The sell debt is reserved first. A fixed route may spend less than its allowance. The
pool spends the entire remainder. The amounts the two routes return are arbitrary. -/

namespace Triptych.Deleverage

structure Result where
  sold : ℕ
  refund : ℕ
  paid : ℕ
  change : ℕ
  deriving DecidableEq

def execute (sell reserve spent direct quoted pool owed floor : ℕ) (sweep : Bool) : Option Result :=
  let rest := sell - reserve - spent
  let available := direct + quoted + pool
  if reserve + spent ≤ sell ∧ min owed floor ≤ available then
    some ⟨spent + (if sweep then rest else 0), if sweep then 0 else rest,
      min owed available, available - owed⟩
  else none

/-- Any successful execution conserves both tokens. Unless the debt is fully
paid, all proceeds go to repayment and at least the requested floor is paid. -/
theorem successful {sell reserve spent direct quoted pool owed floor : ℕ} {r : Result}
    (h : execute sell reserve spent direct quoted pool owed floor true = some r) :
    reserve + r.sold = sell ∧ r.refund = 0 ∧
    r.paid + r.change = direct + quoted + pool ∧
    min owed floor ≤ r.paid ∧ (r.paid < owed → r.change = 0) := by
  simp only [execute, ↓reduceIte] at h
  split at h
  · cases h
    dsimp only
    omega
  · contradiction

/-- Ignoring principal rounding between market calls, paying the floor then sweeping
pays the same total as a single bounded repayment. -/
theorem splitAndSingle (owed floor held : ℕ) (funded : min owed floor ≤ held) :
    let first := min owed floor
    first + min (owed - first) (held - first) = min owed held := by
  dsimp only
  omega

/-- Integer rounding of the repayment requirement can only tighten the loss budget. -/
theorem lossBound (target tolerance : ℕ) (ht : tolerance ≤ WAD) :
    (target - (target - target * tolerance / WAD)) * WAD ≤ target * tolerance := by
  have h : target * tolerance / WAD ≤ target := by
    apply Nat.div_le_of_le_mul
    rw [Nat.mul_comm WAD]
    exact Nat.mul_le_mul_left _ ht
  rw [Nat.sub_sub_self h]
  exact Nat.div_mul_le_self _ _

/-- CheckPosition uses a ceiling. A successful finite bound implies the
unrounded ratio is also within the limit, including outside-pair debt. -/
theorem finalLeverage {value debt limit actual : ℕ} (positive : debt < value)
    (calcOk : mulDivUp value WAD (value - debt) = some actual)
    (accepted : actual ≤ limit) :
    value * WAD ≤ limit * (value - debt) := by
  rw [Proofs.mulDivUp_some calcOk] at accepted
  exact (Proofs.le_ceil_mul _ _ (Nat.sub_pos_of_lt positive)).trans (Nat.mul_le_mul_right _ accepted)

/-- Position 17. Selling only the guaranteed payout fails the no-refund property. -/
theorem cappedSaleRefund :
    execute 2392981 0 1904344 1899671251400246 1296657304166129 0 12937159927240056 0 false =
      some ⟨1904344, 488637, 3196328555566375, 0⟩ := by decide

theorem insufficientRepaymentRejected :
    execute 2392981 0 1904344 1899671251400246 1296657304166129 0 12937159927240056 3500000000000000 true =
      none := by decide

end Triptych.Deleverage
