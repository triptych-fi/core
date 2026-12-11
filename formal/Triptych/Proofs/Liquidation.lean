import Mathlib.Tactic.Ring
import Triptych.Proofs.Repayments

/-! # Q1–Q4: liquidations -/

namespace Triptych.Proofs

open Spec

theorem mulDiv_spec {a b c r : ℕ} (h : mulDiv a b c = some r) : 0 < c ∧ r = a * b / c := by
  unfold mulDiv at h
  split_ifs at h with hc
  exact ⟨Nat.pos_of_ne_zero hc, (Option.some.inj h).symm⟩

theorem mulDivUp_spec {a b c r : ℕ} (h : mulDivUp a b c = some r) : 0 < c ∧ r = (a * b + c - 1) / c := by
  unfold mulDivUp at h
  split_ifs at h with hc
  exact ⟨Nat.pos_of_ne_zero hc, (Option.some.inj h).symm⟩

theorem wad_pos : 0 < WAD := by unfold WAD; positivity

/-- The penalty borne is at least `MIN_INCENTIVE` and, for a position covered at `MIN_INCENTIVE`, at most collateral /
debt. -/
theorem bearable_spec {C D pen b : ℕ} (h : bearable C D pen = some b) (hpen : MIN_INCENTIVE ≤ pen) :
    MIN_INCENTIVE ≤ b ∧ b ≤ pen ∧ (MIN_INCENTIVE * D ≤ C * WAD → b * D ≤ C * WAD) := by
  unfold bearable at h
  split_ifs at h with hD
  · obtain rfl := Option.some.inj h
    subst hD
    exact ⟨hpen, le_refl _, fun _ => by simp⟩
  · simp only [Option.pure_def, Option.bind_eq_bind, Option.bind_eq_some_iff, Option.some.injEq] at h
    obtain ⟨ratio, hr, rfl⟩ := h
    obtain ⟨-, rfl⟩ := mulDiv_spec hr
    have hD' : 0 < D := Nat.pos_of_ne_zero hD
    have hle : C * WAD / D * D ≤ C * WAD := Nat.div_mul_le_self _ _
    refine ⟨?_, ?_, fun hc => ?_⟩
    · split_ifs <;> omega
    · split_ifs <;> omega
    · have : MIN_INCENTIVE ≤ C * WAD / D := (Nat.le_div_iff_mul_le hD').mpr hc
      split_ifs with h1 h2
      · exact le_trans (Nat.mul_le_mul_right _ h1) hle
      · omega
      · exact hle

theorem liquidate_some {C D d P unit pen maxRepay U s R : ℕ}
    (h : triptychLiquidation.liquidate C D d P unit pen maxRepay U = some (s, R)) :
    C ≠ 0 ∧ d ≠ 0 ∧ ∃ b, bearable C D pen = some b ∧ seize U C (min maxRepay d) P unit b = some (s, R) := by
  by_cases hC : C = 0
  · simp [Liquidation.liquidate, require, hC] at h
  by_cases hd : d = 0
  · simp [Liquidation.liquidate, require, hd] at h
  have hr : min maxRepay d ≠ 0 := by
    intro h0
    simp [Liquidation.liquidate, require, hC, hd, h0] at h
  simp only [Liquidation.liquidate, triptychLiquidation, require, Option.bind_eq_bind, Option.bind_eq_some_iff] at h
  obtain ⟨-, -, -, -, -, -, b, hb, hs⟩ := h
  exact ⟨hC, hd, b, hb, hs⟩

/-- A seize takes at most the units and repays at most what was offered, and the units it takes, times the
collateral's value, are worth at most the repayment × the penalty (in whole numbers: `s·C·unit·WAD ≤ U·R·P·b`). -/
theorem seize_spec {U C R P unit b s R' : ℕ} (h : seize U C R P unit b = some (s, R')) (hb : MIN_INCENTIVE ≤ b) :
    0 < unit ∧ s ≤ U ∧ R' ≤ R ∧ s * C * (unit * WAD) ≤ U * (R' * P * b) := by
  simp only [seize, Option.pure_def, Option.bind_eq_bind, Option.bind_eq_some_iff] at h
  obtain ⟨rUsd, hr, x, hx, h⟩ := h
  obtain ⟨hu, hr⟩ := mulDiv_spec hr
  obtain ⟨-, hx⟩ := mulDiv_spec hx
  have fr := (floor_bounds hu hr).1
  have fx := (floor_bounds wad_pos hx).1
  -- what `x` is worth, in the repayment's terms
  have key : x * (unit * WAD) ≤ R * P * b := by
    calc x * (unit * WAD) = x * WAD * unit := by ring
      _ ≤ rUsd * b * unit := Nat.mul_le_mul_right _ fx
      _ = rUsd * unit * b := by ring
      _ ≤ R * P * b := Nat.mul_le_mul_right _ fr
  split_ifs at h with hcap
  · simp only [Option.bind_eq_some_iff, Option.some.injEq, Prod.mk.injEq] at h
    obtain ⟨atMin, ha, cov, hc, rfl, rfl⟩ := h
    obtain ⟨-, ha⟩ := mulDivUp_spec ha
    obtain ⟨hP, hc⟩ := mulDivUp_spec hc
    have ca := (ceil_bounds (by unfold MIN_INCENTIVE; positivity) ha).1
    have cc := (ceil_bounds hP hc).1
    -- taking every unit: they were worth at most `x`
    have hCx : U * C ≤ U * x := Nat.mul_le_mul_left _ hcap
    refine ⟨hu, le_refl _, by split_ifs <;> omega, ?_⟩
    split_ifs with hlt
    · -- the repayment capped at what the collateral covers at `MIN_INCENTIVE`
      have : C * (unit * WAD) ≤ cov * P * b := by
        calc C * (unit * WAD) = C * WAD * unit := by ring
          _ ≤ atMin * MIN_INCENTIVE * unit := Nat.mul_le_mul_right _ ca
          _ ≤ atMin * b * unit := Nat.mul_le_mul_right _ (Nat.mul_le_mul_left _ hb)
          _ = atMin * unit * b := by ring
          _ ≤ cov * P * b := Nat.mul_le_mul_right _ cc
      calc U * C * (unit * WAD) = U * (C * (unit * WAD)) := by ring
        _ ≤ U * (cov * P * b) := Nat.mul_le_mul_left _ this
    · calc U * C * (unit * WAD) = (U * C) * (unit * WAD) := rfl
        _ ≤ (U * x) * (unit * WAD) := Nat.mul_le_mul_right _ hCx
        _ = U * (x * (unit * WAD)) := by ring
        _ ≤ U * (R * P * b) := Nat.mul_le_mul_left _ key
  · simp only [Option.bind_eq_some_iff, Option.some.injEq, Prod.mk.injEq] at h
    obtain ⟨sd, hsd, rfl, rfl⟩ := h
    obtain ⟨hC, hsd⟩ := mulDiv_spec hsd
    have fs := floor_bounds hC hsd
    -- worth less than the collateral, so less than every unit
    have hsU : sd ≤ U :=
      Nat.le_of_mul_le_mul_right (le_trans fs.1 (Nat.mul_le_mul_left _ (Nat.le_of_lt (Nat.lt_of_not_le hcap)))) hC
    refine ⟨hu, hsU, le_refl _, ?_⟩
    calc sd * C * (unit * WAD) ≤ (U * x) * (unit * WAD) := Nat.mul_le_mul_right _ fs.1
      _ = U * (x * (unit * WAD)) := by ring
      _ ≤ U * (R * P * b) := Nat.mul_le_mul_left _ key

/-- Q1's value bound, as rationals. -/
theorem seized_value {U C R P unit b s : ℕ} (hu : 0 < unit) (hs : s * C * (unit * WAD) ≤ U * (R * P * b)) :
    (s : ℚ) * C / U ≤ (R : ℚ) * P / unit * b / WAD := by
  rcases Nat.eq_zero_or_pos U with rfl | hU
  · simp only [Nat.cast_zero, div_zero]
    positivity
  have hU' : (0 : ℚ) < U := by exact_mod_cast hU
  have hu' : (0 : ℚ) < unit := by exact_mod_cast hu
  have hw : (0 : ℚ) < WAD := by exact_mod_cast wad_pos
  have hs' : (s : ℚ) * C * (unit * WAD) ≤ U * (R * P * b) := by exact_mod_cast hs
  rw [div_mul_eq_mul_div, div_div, div_le_div_iff₀ hU' (by positivity)]
  linarith [hs', show (U : ℚ) * (R * P * b) = R * P * b * U by ring]

theorem liquidatorTakesNoMore : LiquidatorTakesNoMore triptychLiquidation := by
  intro C D d P unit pen maxRepay U s R b hpen h hb
  obtain ⟨-, -, b', hb', hs⟩ := liquidate_some h
  rw [show triptychLiquidation.bearable = bearable from rfl, hb'] at hb
  obtain rfl := Option.some.inj hb
  obtain ⟨hmin, -, -⟩ := bearable_spec hb' hpen
  obtain ⟨hu, hsU, hR, hv⟩ := seize_spec hs hmin
  exact ⟨le_trans hR (min_le_right _ _), le_trans hR (min_le_left _ _), hsU, seized_value hu hv⟩

/-! ## The debt a repayment leaves -/

theorem toDebt_zero_up {i r : ℕ} (h : toDebt 0 i .up = some r) : r = 0 := by
  rw [toDebt_up h, Nat.zero_mul, Nat.zero_add]
  exact Nat.div_eq_of_lt (Nat.sub_lt ray_pos Nat.one_pos)

/-- Repaying `R` of a debt of `d` (the position's principal `q`, rounded up) leaves at most `d - R`, what one unit
of principal owes and 2 wei: the principal cleared rounds down. -/
theorem debt_left {m m' : Market} {q d R d' : ℕ} {r : ℕ × ℕ}
    (hd : toDebt q m.borrowIndex .up = some d) (hR : R ≤ d)
    (hr : repayAmounts m q R = some r) (hm : repay m r.2 r.1 = some m')
    (hd' : toDebt (q - r.2) m'.borrowIndex .up = some d') :
    r.1 = R ∧ (d' : ℚ) ≤ d - R + debtPrice m + 2 := by
  have hpr : (0 : ℚ) ≤ debtPrice m := by unfold debtPrice; positivity
  obtain ⟨-, -, -, -, -, hi, -, -⟩ := repay_some hm
  rw [hi] at hd'
  simp only [repayAmounts, Option.pure_def, Option.bind_eq_bind, Option.bind_eq_some_iff] at hr
  obtain ⟨-, -, debt, hdebt, hr⟩ := hr
  rw [hd] at hdebt
  obtain rfl := Option.some.inj hdebt
  split_ifs at hr with hle
  · obtain rfl := Option.some.inj hr
    obtain rfl : d = R := le_antisymm hle hR
    simp only [Nat.sub_self] at hd'
    obtain rfl := toDebt_zero_up hd'
    simp only [Nat.cast_zero, true_and]
    linarith
  simp only [Option.bind_eq_some_iff, Option.some.injEq] at hr
  obtain ⟨-, -, c, hc, rfl⟩ := hr
  refine ⟨rfl, ?_⟩
  dsimp only at hd' ⊢
  set i := m.borrowIndex
  obtain ⟨hi0, hc⟩ := toPrincipal_down hc
  have fb := floor_bounds hi0 hc
  have cd := ceil_bounds ray_pos (toDebt_up hd)
  have cd' := ceil_bounds ray_pos (toDebt_up hd')
  -- the principal cleared is less than the position's
  have hlt : c < q := by
    have h1 : (R + 1) * RAY ≤ d * RAY := Nat.mul_le_mul_right _ (by omega)
    rw [Nat.succ_mul] at h1
    exact Nat.lt_of_mul_lt_mul_right (a := i) (by omega)
  have hR0 : (0 : ℚ) < ((RAY : ℕ) : ℚ) := Nat.cast_pos.mpr ray_pos
  have q1 : ((q * i : ℕ) : ℚ) ≤ ((d * RAY : ℕ) : ℚ) := Nat.cast_le.mpr cd.1
  have q2 : ((R * RAY : ℕ) : ℚ) < ((c * i + i : ℕ) : ℚ) := Nat.cast_lt.mpr fb.2
  have q3 : ((d' * RAY : ℕ) : ℚ) < (((q - c) * i + RAY : ℕ) : ℚ) := Nat.cast_lt.mpr cd'.2
  have eq : ((q - c : ℕ) : ℚ) = (q : ℚ) - c := Nat.cast_sub hlt.le
  push_cast [eq] at q1 q2 q3
  have key : (d' : ℚ) * RAY < ((d : ℚ) - R + 1) * RAY + i := by linarith
  have e : (d : ℚ) - R + debtPrice m + 2 = (((d : ℚ) - R + 1) * RAY + i) / RAY + 1 := by
    unfold debtPrice; field_simp; ring
  rw [e]
  have : (d' : ℚ) < (((d : ℚ) - R + 1) * RAY + i) / RAY := by rw [lt_div_iff₀ hR0]; exact key
  linarith

/-- A liquidation's booking of `R` against a debt of `d` (the position's principal `q`, rounded up): the whole
debt, or principal worth at least `R` and at most `q`, charged what it owes rounded up. -/
theorem book_spec {m : Market} {q d R : ℕ} {r : ℕ × ℕ} (hd : toDebt q m.borrowIndex .up = some d)
    (hr : liquidationRepayAmounts m q R = some r) :
    0 < q ∧ ((d ≤ R ∧ r = (d, q)) ∨
      (R < d ∧ 0 < R ∧ r.2 ≤ q ∧ R * RAY ≤ r.2 * m.borrowIndex ∧ r.2 * m.borrowIndex < R * RAY + m.borrowIndex ∧
        r.1 * RAY < r.2 * m.borrowIndex + RAY)) := by
  have hq : q ≠ 0 := by
    intro h0
    simp [liquidationRepayAmounts, require, h0] at hr
  have rq : require (q ≠ 0) = some () := by simp [require, hq]
  simp only [liquidationRepayAmounts, rq, hd, Option.bind_eq_bind, Option.bind_some, Option.pure_def] at hr
  refine ⟨Nat.pos_of_ne_zero hq, ?_⟩
  split_ifs at hr with hle
  · exact Or.inl ⟨hle, (Option.some.inj hr).symm⟩
  have hR : R ≠ 0 := by
    intro h0
    simp [require, h0] at hr
  have rR : require (R ≠ 0) = some () := by simp [require, hR]
  simp only [rR, Option.bind_some, Option.bind_eq_some_iff] at hr
  obtain ⟨p, hp, c, hc, hr⟩ := hr
  obtain rfl := Option.some.inj hr
  obtain ⟨hi, hp⟩ := toPrincipal_up hp
  have cp := ceil_bounds hi hp
  have cc := ceil_bounds ray_pos (toDebt_up hc)
  have cd := ceil_bounds ray_pos (toDebt_up hd)
  have hlt : R < d := Nat.lt_of_not_le hle
  -- worth less than the debt, so less than the position's principal
  have hRq : R * RAY < q * m.borrowIndex := by
    have h1 : (R + 1) * RAY ≤ d * RAY := Nat.mul_le_mul_right _ hlt
    rw [Nat.succ_mul] at h1
    omega
  have hpq : p ≤ q := by
    by_contra h
    have : (q + 1) * m.borrowIndex ≤ p * m.borrowIndex := Nat.mul_le_mul_right _ (by omega)
    rw [Nat.succ_mul] at this
    omega
  exact Or.inr ⟨hlt, Nat.pos_of_ne_zero hR, hpq, cp.1, cp.2, cc.2⟩

/-- A liquidation's booking of `R` of a debt of `d` leaves at most `d - R`: the principal cleared rounds up. -/
theorem book_left {m m' : Market} {q d R d' : ℕ} {r : ℕ × ℕ}
    (hd : toDebt q m.borrowIndex .up = some d) (hR : R ≤ d)
    (hr : liquidationRepayAmounts m q R = some r) (hm : repay m r.2 r.1 = some m')
    (hd' : toDebt (q - r.2) m'.borrowIndex .up = some d') : d' + R ≤ d := by
  obtain ⟨-, -, -, -, -, hi, -, -⟩ := repay_some hm
  rw [hi] at hd'
  obtain ⟨-, hbook⟩ := book_spec hd hr
  rcases hbook with ⟨-, rfl⟩ | ⟨-, -, hpq, hlo, -, -⟩
  · simp only [Nat.sub_self] at hd'
    obtain rfl := toDebt_zero_up hd'
    omega
  set i := m.borrowIndex
  have cd := (ceil_bounds ray_pos (toDebt_up hd)).1
  have cd' := (ceil_bounds ray_pos (toDebt_up hd')).2
  have e : (q - r.2) * i + r.2 * i = q * i := by rw [← Nat.add_mul, Nat.sub_add_cancel hpq]
  have : (d' + R) * RAY < (d + 1) * RAY := by
    rw [Nat.add_mul, Nat.succ_mul]
    omega
  exact Nat.lt_succ_iff.mp (Nat.lt_of_mul_lt_mul_right this)

/-! ## Q2, Q3 -/

theorem lendersLoseOnlyRounding : LendersLoseOnlyRounding triptychLiquidation := by
  intro m q C D o P unit pen maxRepay U b C' D' ε hL
  obtain ⟨d, Dd, cap, s, R, r, m', d', Dd', hU, hpen, -, hd, hDd, rfl, hb, -, hl, hr, hm, hd', hDd', rfl, hC'⟩ := hL
  obtain ⟨-, -, b', hb', hs⟩ := liquidate_some hl
  rw [show triptychLiquidation.bearable = bearable from rfl, hb'] at hb
  obtain rfl := (Option.some.inj hb).symm
  obtain ⟨hmin, -, -⟩ := bearable_spec hb' hpen
  obtain ⟨hu, hsU, hRle, hv⟩ := seize_spec hs hmin
  have hd'le : (d' : ℚ) ≤ d - R + debtPrice m + 2 := by
    have : ((d' + R : ℕ) : ℚ) ≤ d := by exact_mod_cast book_left hd (le_trans hRle (min_le_right _ _)) hr hm hd'
    have hpr : (0 : ℚ) ≤ debtPrice m := by unfold debtPrice; positivity
    push_cast at this
    linarith
  have cD := (ceil_bounds hu (mulDivUp_spec hDd).2).1
  have cD' := (ceil_bounds hu (mulDivUp_spec hDd').2).2
  have hv' := seized_value hu hv
  have u0 : (0 : ℚ) < unit := by exact_mod_cast hu
  have U0 : (0 : ℚ) < U := by exact_mod_cast hU
  have w0 : (0 : ℚ) < WAD := by exact_mod_cast wad_pos
  have hP : (0 : ℚ) ≤ P := Nat.cast_nonneg P
  -- the debt in USD, before and after
  have e1 : (d : ℚ) * P / unit ≤ Dd := by
    rw [div_le_iff₀ u0]; exact_mod_cast cD
  have e2 : (Dd' : ℚ) < d' * P / unit + 1 := by
    rw [div_add_one u0.ne', lt_div_iff₀ u0]; exact_mod_cast cD'
  have e3 : (d' : ℚ) * P / unit ≤ (d - R + debtPrice m + 2) * P / unit :=
    div_le_div_of_nonneg_right (mul_le_mul_of_nonneg_right hd'le hP) u0.le
  -- the collateral after
  have e4 : ((U - s : ℕ) : ℚ) * C / U = C - s * C / U := by
    rw [Nat.cast_sub hsU]; field_simp
  rw [e4] at hC'
  have hk : (0 : ℚ) ≤ (b : ℚ) / WAD := by positivity
  have e5 : (b : ℚ) / WAD * Dd' ≤ (b : ℚ) / WAD * (Dd - R * P / unit + (debtPrice m + 2) * P / unit + 1) := by
    apply mul_le_mul_of_nonneg_left _ hk
    have : (d - R + debtPrice m + 2) * P / unit = (d : ℚ) * P / unit - R * P / unit + (debtPrice m + 2) * P / unit := by
      ring
    linarith
  have e6 : (R : ℚ) * P / unit * b / WAD = (b : ℚ) / WAD * (R * P / unit) := by ring
  unfold liquidationRounding
  push_cast
  nlinarith

theorem coveredStaysCovered : CoveredStaysCovered triptychLiquidation := by
  intro m q C D o P unit pen maxRepay U b C' D' ε hL hcov hdust
  have q2 := lendersLoseOnlyRounding m q C D o P unit pen maxRepay U b C' D' ε hL
  obtain ⟨-, -, -, -, -, -, -, -, -, -, hpen, -, -, -, -, hb, -⟩ := hL
  obtain ⟨hmin, -, hcap⟩ := bearable_spec hb hpen
  have hbD := hcap hcov
  have w0 : (0 : ℚ) < WAD := by exact_mod_cast wad_pos
  have hkD : (b : ℚ) / WAD * D ≤ C := by
    rw [div_mul_eq_mul_div, div_le_iff₀ w0]; exact_mod_cast hbD
  have hWM : WAD ≤ MIN_INCENTIVE := by unfold WAD MIN_INCENTIVE; norm_num
  rw [Nat.cast_sub hWM] at hdust
  have hkD' : (MIN_INCENTIVE : ℚ) / WAD * D' ≤ (b : ℚ) / WAD * D' := by
    apply mul_le_mul_of_nonneg_right _ (Nat.cast_nonneg _)
    exact div_le_div_of_nonneg_right (by exact_mod_cast hmin) w0.le
  have e : (MIN_INCENTIVE : ℚ) / WAD * D' - ((MIN_INCENTIVE : ℚ) - WAD) / WAD * D' = D' := by
    field_simp; ring
  have : (D' : ℚ) ≤ C' := by linarith
  exact_mod_cast this

/-! ## Q4: what doesn't revert -/

theorem mulDiv_ok {a b c : ℕ} (hc : 0 < c) (h : a * b / c < U256) : mulDiv a b c = some (a * b / c) := by
  simp [mulDiv, hc.ne', h]

theorem mulDivUp_ok {a b c : ℕ} (hc : 0 < c) (h : (a * b + c - 1) / c < U256) :
    mulDivUp a b c = some ((a * b + c - 1) / c) := by
  simp [mulDivUp, hc.ne', h]

theorem add256_ok {a b : ℕ} (h : a + b < U256) : add256 a b = some (a + b) := by simp [add256, h]
theorem sub_ok {a b : ℕ} (h : b ≤ a) : sub a b = some (a - b) := by simp [sub, h]
theorem toU128_ok {a : ℕ} (h : a < U128) : toU128 a = some a := by simp [toU128, h]
theorem require_ok {c : Prop} [Decidable c] (h : c) : require c = some () := by simp [require, h]

theorem u128_lt_u256 : U128 < U256 := by unfold U128 U256; norm_num

theorem ceil_pos {n d r : ℕ} (hd : 0 < d) (hr : r = (n + d - 1) / d) (hn : 0 < n) : 0 < r := by
  have := (ceil_bounds hd hr).1
  rcases Nat.eq_zero_or_pos r with rfl | h
  · simp at this; omega
  · exact h

/-- A ceiling of `n / d` is at most `n`. -/
theorem ceil_le_self {n d r : ℕ} (hd : 0 < d) (hr : r = (n + d - 1) / d) : r ≤ n := by
  have := (ceil_bounds hd hr).2
  by_contra h
  have : (n + 1) * d ≤ r * d := Nat.mul_le_mul_right _ (by omega)
  nlinarith

/-- A repayment of at most the market's principal never reverts while supply stays in its 128 bits. -/
theorem repay_ok {m : Market} {c p : ℕ} (hc : c ≤ m.totalBorrowPrincipal) (hP : m.totalBorrowPrincipal < U128)
    (hA : m.owed ≤ m.totalSupplyAssets) (hsup : m.totalSupplyAssets + p < U128) :
    ∃ m', repay m c p = some m' := by
  have hu := u128_lt_u256
  have hle : Market.owed { m with totalBorrowPrincipal := m.totalBorrowPrincipal - c } ≤ m.owed :=
    owed_mono (Nat.sub_le _ _) le_rfl
  simp only [repay, reduceDebt, toU128_ok (show c < U128 by omega), sub_ok hc,
    add256_ok (show m.totalSupplyAssets + p < U256 by omega), Option.bind_eq_bind, Option.bind_some,
    Option.pure_def]
  rw [sub_ok (by omega), Option.bind_some, toU128_ok (by omega)]
  exact ⟨_, rfl⟩

theorem bearable_ok {C D pen : ℕ} (hC : C < 2 ^ 120) : ∃ b, bearable C D pen = some b := by
  unfold bearable
  split_ifs with hD
  · exact ⟨_, rfl⟩
  · have : C * WAD / D < U256 := by
      refine lt_of_le_of_lt (Nat.div_le_self _ _) ?_
      calc C * WAD < 2 ^ 120 * 2 ^ 136 := Nat.mul_lt_mul_of_lt_of_le hC (by unfold WAD; norm_num) (by positivity)
        _ = U256 := by unfold U256; norm_num
    rw [mulDiv_ok (Nat.pos_of_ne_zero hD) this]
    exact ⟨_, rfl⟩

/-- A seize within bounds never reverts, and repays something. -/
theorem seize_ok {U C R P unit b : ℕ} (hu : 0 < unit) (hP : 0 < P) (hC : 0 < C) (hR : 0 < R)
    (hRP : R * P / unit < 2 ^ 120) (hb : b ≤ 2 * WAD) (hU : U < 2 ^ 128) (hC' : C < 2 ^ 120)
    (hu' : unit < 2 ^ 120) : ∃ s R', seize U C R P unit b = some (s, R') ∧ 0 < R' ∧ R' ≤ R := by
  have hM : 0 < MIN_INCENTIVE := by unfold MIN_INCENTIVE; norm_num
  have hWM : WAD ≤ MIN_INCENTIVE := by unfold WAD MIN_INCENTIVE; norm_num
  have h256 : (2 : ℕ) ^ 241 < U256 := by unfold U256; norm_num
  set x := R * P / unit with hx
  set w := x * b / WAD with hw
  have hw2 : w ≤ 2 * x := by
    calc x * b / WAD ≤ x * (2 * WAD) / WAD := Nat.div_le_div_right (Nat.mul_le_mul_left _ hb)
      _ = 2 * x := by rw [show x * (2 * WAD) = 2 * x * WAD by ring, Nat.mul_div_cancel _ wad_pos]
  set sd := U * w / C with hsd
  set atMin := (C * WAD + MIN_INCENTIVE - 1) / MIN_INCENTIVE with hat
  have hatC : atMin ≤ C := by
    have := (ceil_bounds hM hat).2
    have : C * WAD ≤ C * MIN_INCENTIVE := Nat.mul_le_mul_left _ hWM
    by_contra h
    have : (C + 1) * MIN_INCENTIVE ≤ atMin * MIN_INCENTIVE := Nat.mul_le_mul_right _ (by omega)
    nlinarith
  have hat0 : 0 < atMin := ceil_pos hM hat (Nat.mul_pos hC wad_pos)
  set cov := (atMin * unit + P - 1) / P with hcov
  have hcovle : cov ≤ atMin * unit := ceil_le_self hP hcov
  have hcov0 : 0 < cov := ceil_pos hP hcov (Nat.mul_pos hat0 hu)
  have e1 : mulDiv R P unit = some x := mulDiv_ok hu (by omega)
  have e2 : mulDiv x b WAD = some w := mulDiv_ok wad_pos (by omega)
  have e3 : mulDiv U w C = some sd := by
    refine mulDiv_ok hC (lt_of_le_of_lt (Nat.div_le_self _ _) ?_)
    calc U * w < 2 ^ 128 * 2 ^ 121 := Nat.mul_lt_mul_of_lt_of_le hU (by omega) (by positivity)
      _ < U256 := by unfold U256; norm_num
  have e4 : mulDivUp C WAD MIN_INCENTIVE = some atMin := mulDivUp_ok hM (by omega)
  have e5 : mulDivUp atMin unit P = some cov := by
    refine mulDivUp_ok hP (lt_of_le_of_lt hcovle ?_)
    calc atMin * unit < 2 ^ 120 * 2 ^ 120 := Nat.mul_lt_mul_of_lt_of_le (by omega) hu'.le (by positivity)
      _ < U256 := by unfold U256; norm_num
  simp only [seize, e1, e2, e3, e4, e5, Option.bind_eq_bind, Option.bind_some, Option.pure_def]
  split_ifs with h1 h2
  · exact ⟨_, _, rfl, hcov0, h2.le⟩
  · exact ⟨_, _, rfl, hR, le_refl _⟩
  · exact ⟨_, _, rfl, hR, le_refl _⟩

/-- A liquidation's booking of less than the whole debt, from its steps. -/
theorem book_partial {m : Market} {q R d c x : ℕ} (hq : q ≠ 0) (hR : R ≠ 0) (hdR : ¬d ≤ R)
    (hd : toDebt q m.borrowIndex .up = some d) (hp : toPrincipal R m.borrowIndex .up = some c)
    (hx : toDebt c m.borrowIndex .up = some x) : liquidationRepayAmounts m q R = some (x, c) := by
  -- witnesses, not a rewrite with `hp`: the kernel runs out of memory re-checking that one
  unfold liquidationRepayAmounts
  simp only [Option.bind_eq_bind, Option.bind_eq_some_iff]
  refine ⟨(), require_ok hq, d, hd, ?_⟩
  simp only [hdR, ↓reduceIte, Option.bind_eq_some_iff, Option.pure_def, Option.some.injEq]
  exact ⟨(), require_ok hR, c, hp, x, hx, rfl⟩

theorem dustNeverBlocks : DustNeverBlocks triptychLiquidation := by
  intro m q C o P unit pen U d Dd hq0 hqS hS hi1 hAsup hsupd hd hDd hC hP hu hpen hpenMax hC120 hD120 hU120 hu120
  set i := m.borrowIndex with hi
  have hi0 : 0 < i := lt_of_lt_of_le ray_pos hi1
  have cd := ceil_bounds ray_pos (toDebt_up hd)
  have hd0 : 0 < d := ceil_pos ray_pos (toDebt_up hd) (Nat.mul_pos hq0 hi0)
  -- the debt in USD bounds the repayment's
  have cD := (ceil_bounds hu (mulDivUp_spec hDd).2).1
  have hRP : d * P / unit < 2 ^ 120 := lt_of_le_of_lt (Nat.div_le_of_le_mul (le_of_le_of_eq cD (Nat.mul_comm _ _))) (by omega)
  obtain ⟨b, hb⟩ := bearable_ok (D := Dd + o) (pen := pen) hC120
  obtain ⟨hmin, hbpen, -⟩ := bearable_spec hb hpen
  have hb2 : b ≤ 2 * WAD := by unfold MAX_PENALTY at hpenMax; unfold WAD; omega
  obtain ⟨s, R, hs, hR0, hRd⟩ := seize_ok hu hP hC hd0 hRP hb2 (by unfold U128 at hU120; exact hU120) hC120 hu120
  have hl : triptychLiquidation.liquidate C (Dd + o) d P unit pen d U = some (s, R) := by
    simp only [Liquidation.liquidate, triptychLiquidation, require_ok hC.ne', require_ok hd0.ne', min_self,
      Option.bind_eq_bind, Option.bind_some, hb, hs]
  -- the whole debt isn't cut
  have hcut : triptychLiquidation.cutOffer m q d = some d := by
    simp only [triptychLiquidation, wholePrincipal, ← hi, hd, Option.bind_eq_bind, Option.bind_some, lt_irrefl,
      ↓reduceIte, Option.pure_def]
  have hsup : m.totalSupplyAssets + R < U128 := by omega
  by_cases hdR : d ≤ R
  · obtain rfl : R = d := le_antisymm hRd hdR
    have hr : liquidationRepayAmounts m q R = some (R, q) := by
      simp only [liquidationRepayAmounts, require_ok hq0.ne', ← hi, hd, Option.bind_eq_bind, Option.bind_some,
        le_refl, ↓reduceIte, Option.pure_def]
    obtain ⟨m', hm⟩ := repay_ok hqS hS hAsup hsup
    exact ⟨R, s, R, (R, q), m', hcut, hl, hr, hm⟩
  · -- repaying less than the debt clears principal worth it, rounded up, at most the position's
    have hRq : R * RAY < q * i := by
      have h1 : (R + 1) * RAY ≤ d * RAY := Nat.mul_le_mul_right _ (by omega)
      rw [Nat.succ_mul] at h1
      omega
    obtain ⟨c, hc⟩ : ∃ c, c = (R * RAY + i - 1) / i := ⟨_, rfl⟩
    have cc := ceil_bounds hi0 hc
    have hcq : c ≤ q := by
      by_contra h
      have : (q + 1) * i ≤ c * i := Nat.mul_le_mul_right _ (by omega)
      rw [Nat.succ_mul] at this
      omega
    obtain ⟨x, hx⟩ : ∃ x, x = (c * i + RAY - 1) / RAY := ⟨_, rfl⟩
    have cx := ceil_bounds ray_pos hx
    have hxd : x ≤ d := by
      have : x * RAY < (d + 1) * RAY := by
        rw [Nat.succ_mul]
        have : c * i ≤ q * i := Nat.mul_le_mul_right _ hcq
        omega
      exact Nat.lt_succ_iff.mp (Nat.lt_of_mul_lt_mul_right this)
    have hu := u128_lt_u256
    have hp : toPrincipal R i .up = some c := by rw [hc]; exact mulDivUp_ok hi0 (by rw [← hc]; omega)
    have hx' : toDebt c i .up = some x := by rw [hx]; exact mulDivUp_ok ray_pos (by rw [← hx]; omega)
    have hR0 : R ≠ 0 := by omega
    have hr : liquidationRepayAmounts m q R = some (x, c) := book_partial hq0.ne' hR0 hdR hd hp hx'
    obtain ⟨m', hm⟩ := repay_ok (show c ≤ m.totalBorrowPrincipal by omega) hS hAsup
      (show m.totalSupplyAssets + x < U128 by omega)
    exact ⟨d, s, R, (x, c), m', hcut, hl, hr, hm⟩

/-! ## Q5, Q6: a liquidation pays for what it clears -/

theorem liquidate_offer_pos {C D d P unit pen maxRepay U s R : ℕ}
    (h : triptychLiquidation.liquidate C D d P unit pen maxRepay U = some (s, R)) : 0 < min maxRepay d := by
  by_contra h0
  have h0 : min maxRepay d = 0 := by omega
  by_cases hC : C = 0
  · simp [Liquidation.liquidate, require, hC] at h
  by_cases hd : d = 0
  · simp [Liquidation.liquidate, require, hd] at h
  simp [Liquidation.liquidate, require, hC, hd, h0] at h

/-- A seize of a positive repayment against collateral repays something, and at most what was offered. -/
theorem seize_repaid {U C R P unit b s R' : ℕ} (h : seize U C R P unit b = some (s, R')) (hC : 0 < C)
    (hR : 0 < R) : 0 < R' ∧ R' ≤ R := by
  simp only [seize, Option.pure_def, Option.bind_eq_bind, Option.bind_eq_some_iff] at h
  obtain ⟨rUsd, hr, x, -, h⟩ := h
  obtain ⟨hu, -⟩ := mulDiv_spec hr
  split_ifs at h
  · simp only [Option.bind_eq_some_iff, Option.some.injEq, Prod.mk.injEq] at h
    obtain ⟨atMin, ha, cov, hc, -, rfl⟩ := h
    obtain ⟨-, ha⟩ := mulDivUp_spec ha
    obtain ⟨hP, hc⟩ := mulDivUp_spec hc
    have ha0 := ceil_pos (by unfold MIN_INCENTIVE; norm_num) ha (Nat.mul_pos hC wad_pos)
    have hc0 := ceil_pos hP hc (Nat.mul_pos ha0 hu)
    split_ifs <;> omega
  · simp only [Option.bind_eq_some_iff, Option.some.injEq, Prod.mk.injEq] at h
    obtain ⟨-, -, -, rfl⟩ := h
    omega

/-- The cut keeps an offer of the whole debt or more; an offer under it becomes what principal `p` owes, rounded
down, with `p` worth at most the offer. -/
theorem cut_spec {m : Market} {q a c d : ℕ} (hd : toDebt q m.borrowIndex .up = some d)
    (h : wholePrincipal m q a = some c) :
    (d ≤ a ∧ c = a) ∨ ∃ p, p * m.borrowIndex ≤ a * RAY ∧ c * RAY ≤ p * m.borrowIndex := by
  simp only [wholePrincipal, hd, Option.bind_eq_bind, Option.bind_some, Option.pure_def] at h
  split_ifs at h with hlt
  · right
    simp only [Option.bind_eq_some_iff] at h
    obtain ⟨p, hp, hc⟩ := h
    obtain ⟨hi, hp⟩ := toPrincipal_down hp
    obtain ⟨-, hc⟩ := mulDiv_spec (show mulDiv p m.borrowIndex RAY = some c from hc)
    exact ⟨p, (floor_bounds hi hp).1, (floor_bounds ray_pos hc).1⟩
  · exact Or.inl ⟨Nat.le_of_not_lt hlt, (Option.some.inj h).symm⟩

theorem liquidationClearsDebt : LiquidationClearsDebt triptychLiquidation := by
  intro m q d C D P unit pen a U cap s R r hd hcut hl hr
  have hpos := liquidate_offer_pos hl
  obtain ⟨hC, -, b, -, hs⟩ := liquidate_some hl
  obtain ⟨hR0, hRle⟩ := seize_repaid hs (Nat.pos_of_ne_zero hC) hpos
  have hRc : R ≤ cap := le_trans hRle (min_le_left _ _)
  have hcap := cut_spec hd hcut
  obtain ⟨hq, hbook⟩ := book_spec hd hr
  set i := m.borrowIndex
  -- the cut is at most the offer
  have hca : cap ≤ a := by
    rcases hcap with ⟨-, rfl⟩ | ⟨p, hp1, hp2⟩
    · exact le_refl _
    · exact Nat.le_of_mul_le_mul_right (le_trans hp2 hp1) ray_pos
  rcases hbook with ⟨hdR, rfl⟩ | ⟨-, -, hpq, hlo, hup, hhi⟩
  · exact ⟨hq, by dsimp only; omega⟩
  refine ⟨?_, ?_⟩
  · rcases Nat.eq_zero_or_pos r.2 with h0 | h0
    · rw [h0, Nat.zero_mul] at hlo
      have := Nat.mul_pos hR0 ray_pos
      omega
    · exact h0
  rcases hcap with ⟨hda, rfl⟩ | ⟨p, hp1, hp2⟩
  · -- no cut: the principal cleared is at most the position's, so the charge is at most the debt
    have cd := (ceil_bounds ray_pos (toDebt_up hd)).1
    have : r.2 * i ≤ q * i := Nat.mul_le_mul_right _ hpq
    have : r.1 * RAY < (d + 1) * RAY := by rw [Nat.succ_mul]; omega
    have := Nat.lt_succ_iff.mp (Nat.lt_of_mul_lt_mul_right this)
    omega
  · -- cut: the principal cleared is at most the whole principal the offer buys
    have h3 : R * RAY ≤ cap * RAY := Nat.mul_le_mul_right _ hRc
    have hr2p : r.2 ≤ p := by
      by_contra hlt
      have : (p + 1) * i ≤ r.2 * i := Nat.mul_le_mul_right _ (by omega)
      rw [Nat.succ_mul] at this
      omega
    have h4 : r.2 * i ≤ p * i := Nat.mul_le_mul_right _ hr2p
    have : r.1 * RAY < (a + 1) * RAY := by rw [Nat.succ_mul]; omega
    exact Nat.lt_succ_iff.mp (Nat.lt_of_mul_lt_mul_right this)

/-- Q5: the units seized are worth at most what was repaid × the penalty (Q1), the booking clears at least what was
repaid (`book_left`), and the debts in USD fall by that, less 10^-18 USD of rounding. -/
theorem borrowerPaysForWhatIsCleared : BorrowerPaysForWhatIsCleared triptychLiquidation := by
  intro m q C D o P unit pen a U b C' D' ε hL
  obtain ⟨d, Dd, cap, s, R, r, m', d', Dd', hU, hpen, -, hd, hDd, rfl, hb, -, hl, hr, hm, hd', hDd', rfl, hC'⟩ := hL
  obtain ⟨-, -, b', hb', hs⟩ := liquidate_some hl
  rw [show triptychLiquidation.bearable = bearable from rfl, hb'] at hb
  obtain rfl := (Option.some.inj hb).symm
  obtain ⟨hmin, -, -⟩ := bearable_spec hb' hpen
  obtain ⟨hu, hsU, hRle, hv⟩ := seize_spec hs hmin
  have hleft : ((d' + R : ℕ) : ℚ) ≤ d := by
    exact_mod_cast book_left hd (le_trans hRle (min_le_right _ _)) hr hm hd'
  have cD : ((d * P : ℕ) : ℚ) ≤ ((Dd * unit : ℕ) : ℚ) := by
    exact_mod_cast (ceil_bounds hu (mulDivUp_spec hDd).2).1
  have cD' : ((Dd' * unit : ℕ) : ℚ) < ((d' * P + unit : ℕ) : ℚ) := by
    exact_mod_cast (ceil_bounds hu (mulDivUp_spec hDd').2).2
  have hv' := seized_value hu hv
  have u0 : (0 : ℚ) < unit := by exact_mod_cast hu
  have hP : (0 : ℚ) ≤ P := Nat.cast_nonneg P
  push_cast at hleft cD cD'
  -- what the repayment is worth is at most the debts cleared, plus 10^-18 USD
  have key : (R : ℚ) * P / unit ≤ (Dd : ℚ) - Dd' + 1 := by
    have h4 : ((d' : ℚ) + R) * P ≤ d * P := mul_le_mul_of_nonneg_right hleft hP
    rw [div_le_iff₀ u0]
    nlinarith
  have e4 : ((U - s : ℕ) : ℚ) * C / U = C - s * C / U := by
    rw [Nat.cast_sub hsU]; field_simp
  rw [e4] at hC'
  have hk : (0 : ℚ) ≤ (b : ℚ) / WAD := by positivity
  have e6 : (R : ℚ) * P / unit * b / WAD = (b : ℚ) / WAD * (R * P / unit) := by ring
  have h5 := mul_le_mul_of_nonneg_left key hk
  push_cast
  nlinarith

end Triptych.Proofs
