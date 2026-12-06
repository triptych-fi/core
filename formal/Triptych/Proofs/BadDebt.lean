import Triptych.Proofs.Conversions
import Triptych.Proofs.Lenders

/-! # M1, W1–W4: bad debt and solvency -/

namespace Triptych.Proofs

open Spec

theorem marketStep_cash {m m' : Market} {act : MarketAction} (hm : m.owed ≤ m.totalSupplyAssets)
    (h : marketStep writeOff m act = some m') : m'.owed ≤ m'.totalSupplyAssets := by
  cases act with
  | supply x =>
    simp only [marketStep, Option.pure_def, Option.some.injEq] at h
    subst h
    change m.owed ≤ m.totalSupplyAssets + x
    omega
  | withdraw a =>
    simp only [marketStep, Option.pure_def, Option.bind_eq_bind, Option.bind_eq_some_iff,
      Option.some.injEq] at h
    obtain ⟨cash, hcash, u, hok, rfl⟩ := h
    obtain ⟨-, rfl⟩ := sub_some hcash
    have := require_some hok
    change m.owed ≤ m.totalSupplyAssets - a
    omega
  | borrow d fee ss =>
    simp only [marketStep, Option.pure_def, Option.bind_eq_bind, Option.bind_eq_some_iff,
      Option.some.injEq] at h
    obtain ⟨⟨q, fs, m₁⟩, hd, rfl⟩ := h
    obtain ⟨hle, -, -, -, ho, hs⟩ := addDebt_some hd
    dsimp only
    omega
  | repay q x =>
    simp only [marketStep, Option.bind_eq_bind, Option.bind_eq_some_iff] at h
    obtain ⟨-, -, r, -, hr⟩ := h
    obtain ⟨booked, -, hbk, hs, -, -, hle, hb⟩ := repay_some hr
    omega
  | writeOff q =>
    simp only [marketStep, Option.pure_def, Option.bind_eq_bind, Option.bind_eq_some_iff,
      Option.some.injEq] at h
    obtain ⟨-, -, ⟨loss, m₁⟩, hw, rfl⟩ := h
    obtain ⟨-, hs, -, -, hle, hl⟩ := writeOff_some hw
    dsimp only
    omega
  | accrue index =>
    simp only [marketStep, Option.pure_def, Option.bind_eq_bind, Option.bind_eq_some_iff,
      Option.some.injEq] at h
    obtain ⟨-, -, rfl⟩ := h
    change Market.owed { m with borrowIndex := index } ≤
      m.totalSupplyAssets + (Market.owed { m with borrowIndex := index } - m.owed)
    omega

theorem cashNeverNegative : CashNeverNegative writeOff := by
  intro m acts
  induction acts generalizing m with
  | nil =>
    intro m' hm h
    simp only [marketRun, Option.pure_def, Option.some.injEq] at h
    exact h ▸ hm
  | cons act rest ih =>
    intro m' hm h
    simp only [marketRun, Option.bind_eq_bind, Option.bind_eq_some_iff] at h
    obtain ⟨m₁, h₁, h₂⟩ := h
    exact ih m₁ m' (marketStep_cash hm h₁) h₂

/-- Two floors a multiple of `z` apart differ by less than `z / d + 1`. -/
theorem floor_diff_lt {x y z d : ℕ} (hd : 0 < d) (h : y + z = x) : (x / d - y / d) * d < z + d := by
  have h1 := Nat.div_mul_le_self x d
  have h2 := lt_floor_succ_mul y d hd
  rw [Nat.sub_mul]
  rw [Nat.add_mul, Nat.one_mul] at h2
  omega

theorem writeOffCostsAtMostTheDebt : WriteOffCostsAtMostTheDebt writeOff := by
  intro m q loss m' h
  obtain ⟨hq, hs, hp, hi, -, hl⟩ := writeOff_some h
  have hsplit : (m.totalBorrowPrincipal - q) * m.borrowIndex + q * m.borrowIndex =
      m.totalBorrowPrincipal * m.borrowIndex := by
    rw [← Nat.add_mul, Nat.sub_add_cancel hq]
  have hlt : loss * RAY < q * m.borrowIndex + RAY := by
    rw [hl, Market.owed, Market.owed, hp, hi]
    exact floor_diff_lt ray_pos hsplit
  have hR : (0 : ℚ) < ((RAY : ℕ) : ℚ) := Nat.cast_pos.mpr ray_pos
  have hltq : ((loss * RAY : ℕ) : ℚ) < ((q * m.borrowIndex + RAY : ℕ) : ℚ) := Nat.cast_lt.mpr hlt
  push_cast at hltq
  have hloss : (loss : ℚ) < exactDebt q m.borrowIndex + 1 := by
    have e : exactDebt q m.borrowIndex + 1 = ((q : ℚ) * m.borrowIndex + RAY) / RAY := by
      rw [exactDebt]; field_simp
    rw [e, lt_div_iff₀ hR]
    exact hltq
  have hsup : (m.totalSupplyAssets : ℚ) ≤ ((m'.totalSupplyAssets + loss : ℕ) : ℚ) := Nat.cast_le.mpr (by omega)
  push_cast at hsup
  linarith

theorem borrowThenWriteOff : BorrowThenWriteOff writeOff := by
  intro m d fee ss p fs m₁ loss m₂ hd hw
  obtain ⟨hle, -, hp₁, hi₁, ho, hs₁⟩ := addDebt_some hd
  obtain ⟨-, hs₂, hp₂, hi₂, -, hl⟩ := writeOff_some hw
  have hback : m₂.owed = m.owed := owed_congr (by omega) (by omega)
  omega

theorem writeOffChargesNoOneElse : WriteOffChargesNoOneElse writeOff := by
  intro m q loss m' h
  obtain ⟨-, -, -, hi, -, -⟩ := writeOff_some h
  rw [debtPrice, debtPrice, hi]

theorem lastWriteOffLeavesNoDebt : LastWriteOffLeavesNoDebt writeOff := by
  intro m loss m' h
  obtain ⟨-, -, hp, -, -, -⟩ := writeOff_some h
  rw [Nat.sub_self] at hp
  rw [Market.owed, hp, Nat.zero_mul, Nat.zero_div]

end Triptych.Proofs
