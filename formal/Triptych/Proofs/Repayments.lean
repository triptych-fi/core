import Triptych.Proofs.Lenders

/-! # B3–B5: repayments -/

namespace Triptych.Proofs

open Spec

theorem repayNeverLowersDebtPrice : RepayNeverLowersDebtPrice repay := by
  intro m q x r m' _ _ h
  obtain ⟨b, -, -, -, -, hi, -, -⟩ := repay_some h
  rw [debtPrice, debtPrice, hi]

theorem repayPaysLenders : RepayPaysLenders repay := by
  intro m q x r m' _ _ h
  obtain ⟨b, -, hbp, hs, -, -, hle, hb⟩ := repay_some h
  omega

theorem lastRepayLeavesNoDebt : LastRepayLeavesNoDebt repay := by
  intro m q x r m' _ _ he h
  obtain ⟨b, -, -, -, hp, -, -, -⟩ := repay_some h
  rw [he, Nat.sub_self] at hp
  rw [Market.owed, hp, Nat.zero_mul, Nat.zero_div]

end Triptych.Proofs
