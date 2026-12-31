/-
Amqhora specification: the sealed values in extension tables. Every one is
sealed with the data key the container has now, each place holds one, and
without a key there is none (`ValueInv`). Only `sealValue` and `rekey` change
the values, and `addKey` the `key_id`; every other operation keeps them by
the frame lemma. So whatever operations run, a stored value opens at its place
(`reachable_values_open` in `ProofsAll.lean`), and `rekey` keeps every plain
text (`rekey_keeps_values`).
-/
import Amqhora.ProofsMetadata
import Amqhora.ProofsEncryption

namespace Amqhora

structure ValueInv (s : State) : Prop where
  places : (s.values.map (·.place)).Nodup
  table : ∀ v ∈ s.values, validTableName v.table = true
  key : ∀ v ∈ s.values, v.keyId = s.keyId
  keyless : s.keys = [] → s.values = []

theorem empty_valueInv (now : Time) (chunkSize : Nat) : ValueInv (State.empty now chunkSize) :=
  ⟨by simp [State.empty], by simp [State.empty], by simp [State.empty], fun _ => rfl⟩

/-- What sealing a stored value again does to it. -/
abbrev SealedValue.resealed (v : SealedValue) (old new : Id) : SealedValue :=
  if v.keyId == old then { v with keyId := new } else v

theorem SealedValue.resealed_place (v : SealedValue) (old new : Id) :
    (v.resealed old new).place = v.place ∧ (v.resealed old new).table = v.table ∧
      (v.resealed old new).plain = v.plain := by
  unfold SealedValue.resealed
  split <;> exact ⟨rfl, rfl, rfl⟩

theorem rekey_values {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s') :
    s'.values = s.values.map (·.resealed s.keyId keyId) ∧ s'.keyId = keyId ∧ s'.keys ≠ [] := by
  simp only [rekey] at h
  op_cases h
  all_goals (subst h; exact ⟨by simp [SealedValue.resealed], rfl, by simp⟩)

/-- Removing a key leaves another. -/
theorem removeKey_keys {wid s s'} (ei : EncInv s) (h : removeKey wid s = .ok s') : s'.keys ≠ [] := by
  obtain ⟨⟨w, hw, hid⟩, hlen, rfl⟩ := removeKey_enc h
  intro he
  have hall : ∀ x ∈ s.keys, x.id = wid := by
    intro x hx
    have := List.filter_eq_nil_iff.1 he x hx
    simpa using this
  match hks : s.keys with
  | [] => rw [hks] at hw; simp at hw
  | [_] => rw [hks] at hlen; simp at hlen
  | a :: b :: rest =>
    have hnd := ei.ids
    rw [hks] at hnd hall
    simp only [List.map_cons] at hnd
    have ha := hall a (by simp)
    have hb := hall b (by simp)
    exact (List.nodup_cons.1 hnd).1 (List.mem_cons.2 (.inl (ha.trans hb.symm)))

theorem op_valueInv {op : Op} {s s' : State} (vi : ValueInv s) (ei : EncInv s) (h : op.apply s = .ok s') :
    ValueInv s' := by
  cases op
  case sealValue p plain =>
    simp only [Op.apply, sealValue, runChecks_ok_iff] at h
    obtain ⟨hc, rfl⟩ := h
    have ht := hc _ (List.mem_cons_self ..)
    have hk := hc _ (List.mem_cons.2 (.inr (List.mem_cons_self ..)))
    simp only [Bool.not_eq_false', Bool.true_and] at ht hk
    have ⟨hnd, hout⟩ := nodup_filter_key (key := SealedValue.place) (k := p) vi.places
    refine ⟨?_, ?_, ?_, ?_⟩
    · simp only [List.map_append, List.map_cons, List.map_nil]
      exact List.nodup_append.2 ⟨hnd, by simp, by
        intro a ha b hb; simp [SealedValue.place] at hb; subst hb; rintro rfl; exact hout ha⟩
    · intro v hv
      rcases List.mem_append.1 hv with hv | hv
      · exact vi.table v (List.mem_filter.1 hv).1
      · simp at hv; subst hv; exact ht
    · intro v hv
      rcases List.mem_append.1 hv with hv | hv
      · exact vi.key v (List.mem_filter.1 hv).1
      · simp at hv; subst hv; rfl
    · intro he; simp only at he; simp [he] at hk
  case rekey wid secret label dataKey keyId now =>
    obtain ⟨hv, hi, hk⟩ := rekey_values h
    refine ⟨?_, ?_, ?_, fun he => absurd he hk⟩
    · rw [hv, List.map_map]
      have : (SealedValue.place ∘ fun v : SealedValue => v.resealed s.keyId keyId) = SealedValue.place :=
        funext fun v => (v.resealed_place _ _).1
      rw [this]; exact vi.places
    · intro v' hv'
      rw [hv] at hv'
      obtain ⟨v, hm, rfl⟩ := List.mem_map.1 hv'
      rw [(v.resealed_place _ _).2.1]; exact vi.table v hm
    · intro v' hv'
      rw [hv] at hv'
      obtain ⟨v, hm, rfl⟩ := List.mem_map.1 hv'
      simp [SealedValue.resealed, vi.key v hm, hi]
  case addKey wid secret label dataKey keyId now =>
    have hvals := (Op.frame h).values (by untouched)
    simp only [Op.apply, addKey] at h
    op_cases h
    all_goals
      subst h
      refine ⟨vi.places, vi.table, ?_, by simp⟩
      first
        | exact vi.key
        | (intro v hv; have he := vi.keyless (by simp_all); simp [he] at hv)
  case removeKey wid =>
    have hvals := (Op.frame h).values (by untouched)
    have hid := (Op.frame h).keyId (by untouched)
    simp only [Op.apply] at h
    refine ⟨hvals ▸ vi.places, hvals ▸ vi.table, by rw [hvals, hid]; exact vi.key, ?_⟩
    intro he
    exact absurd he (removeKey_keys ei h)
  all_goals
    have hvals := (Op.frame h).values (by untouched)
    have hid := (Op.frame h).keyId (by untouched)
    have hks := (Op.frame h).keys (by untouched)
    exact ⟨hvals ▸ vi.places, hvals ▸ vi.table, by rw [hvals, hid]; exact vi.key,
      by rw [hvals, hks]; exact vi.keyless⟩

/-- A new data key loses no value: every place holds the same plain text as before. -/
theorem rekey_keeps_values {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s') :
    s'.values.map (fun v => (v.place, v.plain)) = s.values.map (fun v => (v.place, v.plain)) := by
  rw [(rekey_values h).1, List.map_map]
  congr 1
  funext v
  have hr := v.resealed_place s.keyId keyId
  simp only [Function.comp, hr.1, hr.2.2]

theorem ValueInv.valid_bool {s : State} (vi : ValueInv s) : s.valuesValid = true := by
  simp only [State.valuesValid, Bool.and_eq_true, beq_iff_eq, List.all_eq_true, Bool.or_eq_true,
    Bool.not_eq_true']
  refine ⟨⟨by rw [eraseDups_of_nodup vi.places], fun v hv => ⟨vi.table v hv, vi.key v hv⟩⟩, ?_⟩
  cases hk : s.keys with
  | nil => exact .inl (by simp [vi.keyless hk])
  | cons _ _ => exact .inr rfl

end Amqhora
