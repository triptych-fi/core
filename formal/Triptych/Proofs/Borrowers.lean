import Triptych.Proofs.Model

/-! # B1, B2: borrowers -/

namespace Triptych.Proofs

open Spec

theorem borrowOwesAtLeastBorrowed : BorrowOwesAtLeastBorrowed triptych := by
  intro d i p owed hp ho
  obtain ⟨hi, hp⟩ := toPrincipal_up hp
  obtain ⟨h1, h2⟩ := ceil_bounds hi hp
  obtain ⟨h3, h4⟩ := ceil_bounds ray_pos (toDebt_up ho)
  refine ⟨Nat.le_of_mul_le_mul_right (le_trans h1 h3) ray_pos, ?_⟩
  have hR : (0 : ℚ) < ((RAY : ℕ) : ℚ) := Nat.cast_pos.mpr ray_pos
  have h5 : ((owed * RAY : ℕ) : ℚ) < ((d * RAY + i + RAY : ℕ) : ℚ) := Nat.cast_lt.mpr (by omega)
  push_cast at h5
  have h6 : (d : ℚ) + (i : ℚ) / RAY + 1 = (d * RAY + i + RAY) / RAY := by field_simp
  rw [h6, lt_div_iff₀ hR]
  exact h5

theorem repayNeverOverCredits : RepayNeverOverCredits triptych := by
  intro x i p h
  obtain ⟨hi, hp⟩ := toPrincipal_down h
  obtain ⟨h1, -⟩ := floor_bounds hi hp
  have hR : (0 : ℚ) < ((RAY : ℕ) : ℚ) := Nat.cast_pos.mpr ray_pos
  have h2 : ((p * i : ℕ) : ℚ) ≤ ((x * RAY : ℕ) : ℚ) := Nat.cast_le.mpr h1
  push_cast at h2
  rw [exactDebt, div_le_iff₀ hR]
  exact h2

end Triptych.Proofs
