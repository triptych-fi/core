import Triptych.Proofs.Model
import Triptych.Spec

/-! # I1, P1: sets with several adapters -/

namespace Triptych.Proofs

open Spec

/-! ## I1 -/

/-- Below 256 adapters and 2^248 positions each, an id is the index's multiple of 2^248 plus the count. -/
theorem positionId_eq {a c : ℕ} (ha : a < MAX_ADAPTERS) (hc : c < 2 ^ ADAPTER_SHIFT) :
    positionId a c = a * 2 ^ ADAPTER_SHIFT + c := by
  unfold positionId
  have hlt : a * 2 ^ ADAPTER_SHIFT < U256 := by
    unfold MAX_ADAPTERS at ha
    unfold U256 ADAPTER_SHIFT
    calc a * 2 ^ 248 < 2 ^ 8 * 2 ^ 248 := Nat.mul_lt_mul_of_pos_right ha (by positivity)
      _ = 2 ^ 256 := by norm_num
  rw [Nat.shiftLeft_eq, Nat.mod_eq_of_lt hlt, ← Nat.shiftLeft_eq, ← Nat.shiftLeft_add_eq_or_of_lt hc,
    Nat.shiftLeft_eq]

theorem adapterIndex_of {a c : ℕ} (hc : c < 2 ^ ADAPTER_SHIFT) :
    adapterIndex (a * 2 ^ ADAPTER_SHIFT + c) = a := by
  unfold adapterIndex
  rw [Nat.shiftRight_eq_div_pow, Nat.add_comm, Nat.add_mul_div_right _ _ (by positivity),
    Nat.div_eq_of_lt hc, Nat.zero_add]

theorem number_of {a c : ℕ} (hc : c < 2 ^ ADAPTER_SHIFT) : number (a * 2 ^ ADAPTER_SHIFT + c) = c := by
  unfold number
  rw [Nat.and_two_pow_sub_one_eq_mod, Nat.add_comm, Nat.add_mul_mod_self_right, Nat.mod_eq_of_lt hc]

theorem positionId_inj {a b c d : ℕ} (ha : a < MAX_ADAPTERS) (hb : b < MAX_ADAPTERS)
    (hc : c < 2 ^ ADAPTER_SHIFT) (hd : d < 2 ^ ADAPTER_SHIFT) (h : positionId a c = positionId b d) :
    a = b ∧ c = d := by
  rw [positionId_eq ha hc, positionId_eq hb hd] at h
  have h1 := congrArg adapterIndex h
  have h2 := congrArg number h
  rw [adapterIndex_of hc, adapterIndex_of hd] at h1
  rw [number_of hc, number_of hd] at h2
  exact ⟨h1, h2⟩

/-- What a sequence of opens did, from any counts. -/
theorem openIds_spec (opens : List ℕ) (counts : ℕ → ℕ) :
    (∀ a ∈ opens, a < MAX_ADAPTERS) →
    (∀ a, (openIds positionId counts opens).2 a < 2 ^ ADAPTER_SHIFT) →
    (∀ a, counts a ≤ (openIds positionId counts opens).2 a) ∧
    (∀ id ∈ (openIds positionId counts opens).1, ∃ a c, a < MAX_ADAPTERS ∧ id = positionId a c ∧
      counts a < c ∧ c ≤ (openIds positionId counts opens).2 a) ∧
    (openIds positionId counts opens).1.Nodup ∧
    List.Forall₂ (fun a id => adapterIndex id = a ∧ number id ≠ 0) opens
      (openIds positionId counts opens).1 := by
  induction opens generalizing counts with
  | nil =>
    intro _ _
    simp [openIds]
  | cons a rest ih =>
    intro hopens hfinal
    simp only [openIds] at hfinal ⊢
    have ha : a < MAX_ADAPTERS := hopens a (by simp)
    set counts' := Function.update counts a (counts a + 1) with hcounts'
    have hrest : ∀ b ∈ rest, b < MAX_ADAPTERS := fun b hb => hopens b (by simp [hb])
    have hfinal' : ∀ b, (openIds positionId counts' rest).2 b < 2 ^ ADAPTER_SHIFT := hfinal
    obtain ⟨hgrow, hmem, hnodup, hall⟩ := ih counts' hrest hfinal'
    have hca : counts' a = counts a + 1 := by simp [hcounts']
    have hle : ∀ b, counts b ≤ counts' b := by
      intro b
      by_cases hb : b = a
      · subst hb; omega
      · simp [hcounts', Function.update_of_ne hb]
    have hheadc : counts a + 1 < 2 ^ ADAPTER_SHIFT := by
      have := hgrow a; have := hfinal' a; omega
    refine ⟨fun b => le_trans (hle b) (hgrow b), ?_, ?_, ?_⟩
    · intro id hid
      simp only [List.mem_cons] at hid
      rcases hid with rfl | hid
      · exact ⟨a, counts a + 1, ha, rfl, by omega, by have := hgrow a; rw [hca] at this; omega⟩
      · obtain ⟨b, c, hb, rfl, hlt, hcle⟩ := hmem id hid
        exact ⟨b, c, hb, rfl, lt_of_le_of_lt (hle b) hlt, hcle⟩
    · simp only [List.nodup_cons]
      refine ⟨?_, hnodup⟩
      intro hin
      obtain ⟨b, c, hb, heq, hlt, hcle⟩ := hmem _ hin
      have hc : c < 2 ^ ADAPTER_SHIFT := lt_of_le_of_lt hcle (hfinal' b)
      obtain ⟨rfl, rfl⟩ := positionId_inj ha hb hheadc hc heq
      omega
    · refine List.Forall₂.cons ⟨?_, ?_⟩ hall
      · rw [positionId_eq ha hheadc, adapterIndex_of hheadc]
      · rw [positionId_eq ha hheadc, number_of hheadc]; omega

theorem idsNeverCollide : IdsNeverCollide positionId := by
  intro opens hopens hfinal
  obtain ⟨-, -, hnodup, hall⟩ := openIds_spec opens (fun _ => 0) hopens hfinal
  exact ⟨hnodup, hall⟩

/-! ## P1 -/

theorem pausedAdapterCannotBorrow : PausedAdapterCannotBorrow adapterIndex := by
  intro paused m id d fee ss hp
  simp [adapterBorrow, hp, require]

end Triptych.Proofs
