import Triptych.Proofs.Basic

/-! # C1–C4: conversions round as labeled, by less than 1 -/

namespace Triptych.Proofs

open Spec

theorem floor_rat {n d r : ℕ} (hd : 0 < d) (hr : r = n / d) :
    (r : ℚ) ≤ (n : ℚ) / d ∧ (n : ℚ) / d < r + 1 := by
  obtain ⟨h1, h2⟩ := floor_bounds hd hr
  have hd' : (0 : ℚ) < d := by exact_mod_cast hd
  constructor
  · rw [le_div_iff₀ hd']
    exact_mod_cast h1
  · rw [div_lt_iff₀ hd', add_mul, one_mul]
    exact_mod_cast h2

theorem ceil_rat {n d r : ℕ} (hd : 0 < d) (hr : r = (n + d - 1) / d) :
    (n : ℚ) / d ≤ r ∧ (r : ℚ) < (n : ℚ) / d + 1 := by
  obtain ⟨h1, h2⟩ := ceil_bounds hd hr
  have hd' : (0 : ℚ) < d := by exact_mod_cast hd
  have h2' : (r : ℚ) * d < n + d := by exact_mod_cast h2
  constructor
  · rw [div_le_iff₀ hd']
    exact_mod_cast h1
  · rw [← sub_lt_iff_lt_add, lt_div_iff₀ hd']
    linarith

theorem exactShares_eq (x a s : ℕ) :
    exactShares x a s = ((x * (s + VIRTUAL_SHARES) : ℕ) : ℚ) / ((a + VIRTUAL_ASSETS : ℕ) : ℚ) := by
  rw [exactShares, Nat.cast_mul]

theorem exactAssets_eq (x a s : ℕ) :
    exactAssets x a s = ((x * (a + VIRTUAL_ASSETS) : ℕ) : ℚ) / ((s + VIRTUAL_SHARES : ℕ) : ℚ) := by
  rw [exactAssets, Nat.cast_mul]

theorem exactDebt_eq (p i : ℕ) : exactDebt p i = ((p * i : ℕ) : ℚ) / ((RAY : ℕ) : ℚ) := by
  rw [exactDebt, Nat.cast_mul]

theorem exactPrincipal_eq (x i : ℕ) : exactPrincipal x i = ((x * RAY : ℕ) : ℚ) / ((i : ℕ) : ℚ) := by
  rw [exactPrincipal, Nat.cast_mul]

theorem sharesRounding : SharesRounding toShares := by
  intro x a s r h
  rw [exactShares_eq]
  exact floor_rat (va_pos a) (toShares_down h)

theorem assetsRounding : AssetsRounding toAssets := by
  intro x a s r h
  rw [exactAssets_eq]
  exact floor_rat (vs_pos s) (toAssets_down h)

theorem debtRounding : DebtRounding toDebt := by
  intro p i r
  rw [exactDebt_eq]
  exact ⟨fun h => floor_rat ray_pos (toDebt_down h), fun h => ceil_rat ray_pos (toDebt_up h)⟩

theorem principalRounding : PrincipalRounding toPrincipal := by
  intro x i r
  rw [exactPrincipal_eq]
  exact ⟨fun h => floor_rat (toPrincipal_down h).1 (toPrincipal_down h).2,
    fun h => ceil_rat (toPrincipal_up h).1 (toPrincipal_up h).2⟩

end Triptych.Proofs
