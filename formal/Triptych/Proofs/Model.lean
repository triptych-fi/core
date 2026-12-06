import Triptych.Proofs.Basic

/-! # What a successful step of the model did -/

namespace Triptych.Proofs

theorem sub_some {a b r : ℕ} (h : sub a b = some r) : b ≤ a ∧ r = a - b := by
  unfold sub at h
  split_ifs at h with hb
  exact ⟨hb, (Option.some.inj h).symm⟩

theorem require_some {c : Prop} [Decidable c] {u : Unit} (h : require c = some u) : c := by
  unfold require at h
  split_ifs at h with hc
  exact hc

theorem add128_some {a b r : ℕ} (h : add128 a b = some r) : r = a + b := by
  unfold add128 at h
  split_ifs at h
  exact (Option.some.inj h).symm

theorem toU128_some {a r : ℕ} (h : toU128 a = some r) : r = a := by
  unfold toU128 at h
  split_ifs at h
  exact (Option.some.inj h).symm

theorem step_supply {l : Lending} {p p' : Pool} {x : ℕ} {out : ℤ}
    (h : l.step p (.supply x) = some (p', out)) :
    ∃ m, l.supplyShares x p.assets p.shares = some m ∧ p' = ⟨p.assets + x, p.shares + m⟩ ∧ out = -x := by
  simp only [Lending.step, Option.pure_def, Option.bind_eq_bind, Option.bind_eq_some_iff, Option.some.injEq,
    Prod.mk.injEq] at h
  obtain ⟨m, hm, rfl, rfl⟩ := h
  exact ⟨m, hm, rfl, rfl⟩

theorem step_withdraw {l : Lending} {p p' : Pool} {s : ℕ} {out : ℤ}
    (h : l.step p (.withdraw s) = some (p', out)) :
    s ≤ p.shares ∧ ∃ a, l.withdrawAssets s p.assets p.shares = some a ∧ a ≤ p.assets ∧
      p' = ⟨p.assets - a, p.shares - s⟩ ∧ out = a := by
  simp only [Lending.step, Option.pure_def, Option.bind_eq_bind, Option.bind_none, Option.ite_none_left_eq_some,
    not_lt, Option.bind_eq_some_iff, Option.some.injEq, Prod.mk.injEq] at h
  obtain ⟨hs, a, ha, hle, rfl, rfl⟩ := h
  exact ⟨hs, a, ha, hle, rfl, rfl⟩

theorem step_accrue {l : Lending} {p p' : Pool} {i : ℕ} {out : ℤ}
    (h : l.step p (.accrue i) = some (p', out)) : p' = ⟨p.assets + i, p.shares⟩ ∧ out = 0 := by
  simp only [Lending.step, Option.pure_def, Option.some.injEq, Prod.mk.injEq] at h
  exact ⟨h.1.symm, h.2.symm⟩

theorem run_nil {l : Lending} {p p' : Pool} {out : ℤ} (h : l.run p [] = some (p', out)) :
    p' = p ∧ out = 0 := by
  simp only [Lending.run, Option.pure_def, Option.some.injEq, Prod.mk.injEq] at h
  exact ⟨h.1.symm, h.2.symm⟩

theorem run_cons {l : Lending} {p p₂ : Pool} {act : LendAction} {rest : List LendAction} {out : ℤ}
    (h : l.run p (act :: rest) = some (p₂, out)) :
    ∃ p₁ o₁ o₂, l.step p act = some (p₁, o₁) ∧ l.run p₁ rest = some (p₂, o₂) ∧ out = o₁ + o₂ := by
  simp only [Lending.run, Option.pure_def, Option.bind_eq_bind, Option.bind_eq_some_iff, Option.some.injEq,
    Prod.mk.injEq] at h
  obtain ⟨⟨p₁, o₁⟩, h₁, ⟨p₂', o₂⟩, h₂, rfl, rfl⟩ := h
  exact ⟨p₁, o₁, o₂, h₁, h₂, rfl⟩

/-- What a market is owed depends only on its principal and its index. -/
theorem owed_congr {m m' : Market} (hp : m'.totalBorrowPrincipal = m.totalBorrowPrincipal)
    (hi : m'.borrowIndex = m.borrowIndex) : m'.owed = m.owed := by
  unfold Market.owed
  rw [hp, hi]

theorem owed_mono {m m' : Market} (hp : m'.totalBorrowPrincipal ≤ m.totalBorrowPrincipal)
    (hi : m'.borrowIndex ≤ m.borrowIndex) : m'.owed ≤ m.owed :=
  Nat.div_le_div_right (Nat.mul_le_mul hp hi)

/-- Taking principal off a market: the market after, and what it is owed less. -/
theorem reduceDebt_some {m m₁ : Market} {q b : ℕ} (h : reduceDebt m q = some (b, m₁)) :
    q ≤ m.totalBorrowPrincipal ∧ m₁.totalSupplyAssets = m.totalSupplyAssets ∧
      m₁.totalBorrowPrincipal = m.totalBorrowPrincipal - q ∧ m₁.borrowIndex = m.borrowIndex ∧
      m₁.owed ≤ m.owed ∧ b = m.owed - m₁.owed := by
  simp only [reduceDebt, Option.pure_def, Option.bind_eq_bind, Option.bind_eq_some_iff, Option.some.injEq,
    Prod.mk.injEq] at h
  obtain ⟨q', hq', left, hleft, rfl, rfl⟩ := h
  obtain rfl := toU128_some hq'
  obtain ⟨hq, rfl⟩ := sub_some hleft
  exact ⟨hq, rfl, rfl, rfl, owed_mono (Nat.sub_le _ _) le_rfl, rfl⟩

theorem repay_some {m m' : Market} {q paid : ℕ} (h : repay m q paid = some m') :
    ∃ booked, q ≤ m.totalBorrowPrincipal ∧ booked ≤ m.totalSupplyAssets + paid ∧
      m'.totalSupplyAssets = m.totalSupplyAssets + paid - booked ∧
      m'.totalBorrowPrincipal = m.totalBorrowPrincipal - q ∧ m'.borrowIndex = m.borrowIndex ∧
      m'.owed ≤ m.owed ∧ booked = m.owed - m'.owed := by
  simp only [repay, Option.pure_def, Option.bind_eq_bind, Option.bind_eq_some_iff, Option.some.injEq] at h
  obtain ⟨⟨booked, m₁⟩, hr, total, htot, s₁, hs₁, s₂, hs₂, rfl⟩ := h
  obtain ⟨hq, -, hp, hi, hle, hb⟩ := reduceDebt_some hr
  obtain rfl := add256_some htot
  obtain ⟨hbk, rfl⟩ := sub_some hs₁
  obtain rfl := toU128_some hs₂
  have ho : Market.owed { m₁ with totalSupplyAssets := m.totalSupplyAssets + paid - booked } = m₁.owed := rfl
  exact ⟨booked, hq, hbk, rfl, hp, hi, ho ▸ hle, ho ▸ hb⟩

theorem writeOff_some {m m' : Market} {q loss : ℕ} (h : writeOff m q = some (loss, m')) :
    q ≤ m.totalBorrowPrincipal ∧ m'.totalSupplyAssets = m.totalSupplyAssets - loss ∧
      m'.totalBorrowPrincipal = m.totalBorrowPrincipal - q ∧ m'.borrowIndex = m.borrowIndex ∧
      m'.owed ≤ m.owed ∧ loss = m.owed - m'.owed := by
  simp only [writeOff, Option.pure_def, Option.bind_eq_bind, Option.bind_eq_some_iff, Option.some.injEq,
    Prod.mk.injEq] at h
  obtain ⟨⟨b, m₁⟩, hr, rfl, rfl⟩ := h
  obtain ⟨hq, -, hp, hi, hle, hb⟩ := reduceDebt_some hr
  have ho : Market.owed { m₁ with totalSupplyAssets := m.totalSupplyAssets - b } = m₁.owed := rfl
  exact ⟨hq, rfl, hp, hi, ho ▸ hle, ho ▸ hb⟩

/-- A borrow: the cash covered it, its principal is the debt's rounded up, and lenders get what the market is owed
more than it sent. -/
theorem addDebt_some {m m' : Market} {d fee ss p fs : ℕ} (h : addDebt m d fee ss = some (p, fs, m')) :
    m.owed + d ≤ m.totalSupplyAssets ∧ toPrincipal (d + fee) m.borrowIndex .up = some p ∧
      m'.totalBorrowPrincipal = m.totalBorrowPrincipal + p ∧ m'.borrowIndex = m.borrowIndex ∧
      m.owed ≤ m'.owed ∧ m'.totalSupplyAssets = m.totalSupplyAssets + m'.owed - m.owed - d := by
  simp only [addDebt, Option.pure_def, Option.bind_eq_bind, Option.bind_eq_some_iff, Option.some.injEq,
    Prod.mk.injEq] at h
  obtain ⟨cash, hcash, u, hcashOk, fsh, -, debt, hdebt, pr, hpr, p128, hp128, total, htotal, supply, hsupply,
    u₂, -, rfl, -, rfl⟩ := h
  obtain ⟨hle, rfl⟩ := sub_some hcash
  have hd := require_some hcashOk
  obtain rfl := add256_some hdebt
  obtain rfl := toU128_some hp128
  obtain rfl := add128_some htotal
  obtain rfl := toU128_some hsupply
  exact ⟨by omega, hpr, rfl, rfl, Nat.div_le_div_right (Nat.mul_le_mul_right _ (Nat.le_add_right _ _)), rfl⟩

end Triptych.Proofs
