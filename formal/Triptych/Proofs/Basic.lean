import Mathlib.Tactic.Linarith
import Mathlib.Tactic.Positivity
import Mathlib.Tactic.FieldSimp
import Triptych.Spec

/-!
# Shared lemmas

What a successful `mulDiv`, `mulDivUp`, `toShares`, `toAssets`, `toDebt` and `toPrincipal` computed, and the floor
and ceiling bounds the proofs use.
-/

namespace Triptych.Proofs

theorem vs_pos (s : ℕ) : 0 < s + VIRTUAL_SHARES := by unfold VIRTUAL_SHARES; omega

theorem va_pos (a : ℕ) : 0 < a + VIRTUAL_ASSETS := by unfold VIRTUAL_ASSETS; omega

theorem lt_floor_succ_mul (n d : ℕ) (hd : 0 < d) : n < (n / d + 1) * d := by
  have := Nat.div_add_mod n d
  have := Nat.mod_lt n hd
  nlinarith

theorem le_ceil_mul (n d : ℕ) (hd : 0 < d) : n ≤ (n + d - 1) / d * d := by
  have h := lt_floor_succ_mul (n + d - 1) d hd
  rw [add_mul, one_mul] at h
  generalize (n + d - 1) / d * d = p at h
  omega

theorem ceil_mul_lt (n d : ℕ) (hd : 0 < d) : (n + d - 1) / d * d < n + d := by
  have h := Nat.div_mul_le_self (n + d - 1) d
  omega

theorem add256_some {a b r : ℕ} (h : add256 a b = some r) : r = a + b := by
  unfold add256 at h
  split_ifs at h
  exact (Option.some.inj h).symm

theorem mulDiv_some {a b c r : ℕ} (h : mulDiv a b c = some r) : r = a * b / c := by
  unfold mulDiv at h
  split_ifs at h
  exact (Option.some.inj h).symm

theorem mulDivUp_some {a b c r : ℕ} (h : mulDivUp a b c = some r) : r = (a * b + c - 1) / c := by
  unfold mulDivUp at h
  split_ifs at h
  exact (Option.some.inj h).symm

theorem mulDiv_den {a b c r : ℕ} (h : mulDiv a b c = some r) : 0 < c := by
  unfold mulDiv at h
  split_ifs at h with hc
  exact Nat.pos_of_ne_zero hc

theorem mulDivUp_den {a b c r : ℕ} (h : mulDivUp a b c = some r) : 0 < c := by
  unfold mulDivUp at h
  split_ifs at h with hc
  exact Nat.pos_of_ne_zero hc

theorem ray_pos : 0 < RAY := by unfold RAY; norm_num

/-- A successful lender conversion is `mulDiv` on the totals plus the virtual shares and assets. -/
theorem toShares_down {x a s r : ℕ} (h : toShares x a s = some r) :
    r = x * (s + VIRTUAL_SHARES) / (a + VIRTUAL_ASSETS) := by
  unfold toShares at h
  cases h1 : add256 s VIRTUAL_SHARES with
  | none => simp only [h1, Option.bind_eq_bind, Option.bind_none, reduceCtorEq] at h
  | some n =>
    cases h2 : add256 a VIRTUAL_ASSETS with
    | none => simp only [h1, h2, Option.bind_eq_bind, Option.bind_some, Option.bind_none, reduceCtorEq] at h
    | some t =>
      simp only [h1, h2, Option.bind_eq_bind, Option.bind_some] at h
      obtain rfl := add256_some h1
      obtain rfl := add256_some h2
      exact mulDiv_some h

theorem toAssets_down {x a s r : ℕ} (h : toAssets x a s = some r) :
    r = x * (a + VIRTUAL_ASSETS) / (s + VIRTUAL_SHARES) := by
  unfold toAssets at h
  cases h1 : add256 a VIRTUAL_ASSETS with
  | none => simp only [h1, Option.bind_eq_bind, Option.bind_none, reduceCtorEq] at h
  | some n =>
    cases h2 : add256 s VIRTUAL_SHARES with
    | none => simp only [h1, h2, Option.bind_eq_bind, Option.bind_some, Option.bind_none, reduceCtorEq] at h
    | some t =>
      simp only [h1, h2, Option.bind_eq_bind, Option.bind_some] at h
      obtain rfl := add256_some h1
      obtain rfl := add256_some h2
      exact mulDiv_some h

theorem toDebt_down {p i r : ℕ} (h : toDebt p i .down = some r) : r = p * i / RAY :=
  mulDiv_some (show mulDiv p i RAY = some r from h)

theorem toDebt_up {p i r : ℕ} (h : toDebt p i .up = some r) : r = (p * i + RAY - 1) / RAY :=
  mulDivUp_some (show mulDivUp p i RAY = some r from h)

theorem toPrincipal_down {x i r : ℕ} (h : toPrincipal x i .down = some r) : 0 < i ∧ r = x * RAY / i :=
  ⟨mulDiv_den (show mulDiv x RAY i = some r from h), mulDiv_some (show mulDiv x RAY i = some r from h)⟩

theorem toPrincipal_up {x i r : ℕ} (h : toPrincipal x i .up = some r) : 0 < i ∧ r = (x * RAY + i - 1) / i :=
  ⟨mulDivUp_den (show mulDivUp x RAY i = some r from h), mulDivUp_some (show mulDivUp x RAY i = some r from h)⟩

/-- A floor: `r·d ≤ n < (r + 1)·d`. -/
theorem floor_bounds {n d r : ℕ} (hd : 0 < d) (hr : r = n / d) : r * d ≤ n ∧ n < r * d + d := by
  subst hr
  have := lt_floor_succ_mul n d hd
  exact ⟨Nat.div_mul_le_self n d, by linarith⟩

/-- A ceiling: `n ≤ r·d < n + d`. -/
theorem ceil_bounds {n d r : ℕ} (hd : 0 < d) (hr : r = (n + d - 1) / d) : n ≤ r * d ∧ r * d < n + d := by
  subst hr
  exact ⟨le_ceil_mul n d hd, ceil_mul_lt n d hd⟩

end Triptych.Proofs
