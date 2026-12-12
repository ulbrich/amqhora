/-
Amqhora specification: the container's properties and the register of
extension tables. Each key and each table name is there once, and every entry
is within its limits (`PropInv`, `ExtInv`). Only `setProperty` and
`removeProperty` change the properties, only `registerExtension` and
`removeExtension` the register; every other operation keeps both by the frame
lemma. `ProofsAll.lean` turns them into `propertiesValid` and
`extensionsValid` of `State.wellFormed`.
-/
import Amqhora.ProofsVersions

namespace Amqhora

/-- The container's properties: each key once, keys and values within their limits. -/
structure PropInv (s : State) : Prop where
  keys : (s.properties.map (·.1)).Nodup
  valid : ∀ p ∈ s.properties, validPropertyKey p.1 = true ∧ validPropertyValue p.2 = true

/-- The register of extension tables: each name once, valid names, purposes and owners. -/
structure ExtInv (s : State) : Prop where
  names : (s.extensions.map (·.name)).Nodup
  valid : ∀ e ∈ s.extensions, validTableName e.name = true ∧ validPurpose e.purpose = true ∧
    e.owner.all (fun o => !o.isEmpty && validOwner o) = true

theorem empty_propInv (now : Time) (chunkSize : Nat) : PropInv (State.empty now chunkSize) :=
  ⟨by simp [State.empty], by simp [State.empty]⟩

theorem empty_extInv (now : Time) (chunkSize : Nat) : ExtInv (State.empty now chunkSize) :=
  ⟨by simp [State.empty], by simp [State.empty]⟩

/-- Dropping the entries under one key keeps the keys unique and leaves the key out. -/
theorem nodup_filter_key {α β : Type} [BEq α] [LawfulBEq α] {l : List β} {key : β → α} {k : α}
    (h : (l.map key).Nodup) :
    ((l.filter (key · != k)).map key).Nodup ∧ k ∉ (l.filter (key · != k)).map key :=
  ⟨h.sublist (List.filter_sublist.map _), by simp⟩

theorem op_propInv {op : Op} {s s' : State} (pi : PropInv s) (h : op.apply s = .ok s') : PropInv s' := by
  cases op
  case setProperty key value =>
    simp only [Op.apply, setProperty, runChecks_ok_iff] at h
    obtain ⟨hc, rfl⟩ := h
    have hk := hc _ (List.mem_cons_self ..)
    have hv := hc _ (List.mem_cons.2 (.inr (List.mem_cons_self ..)))
    simp only [Bool.not_eq_false'] at hk hv
    have ⟨hn, hout⟩ := nodup_filter_key (k := key) pi.keys
    refine ⟨?_, ?_⟩
    · simp only [List.map_append, List.map_cons, List.map_nil]
      exact List.nodup_append.2 ⟨hn, by simp, by
        intro a ha b hb; simp at hb; subst hb; rintro rfl; exact hout ha⟩
    · intro p hp
      rcases List.mem_append.1 hp with hp | hp
      · exact pi.valid p (List.mem_filter.1 hp).1
      · simp at hp; subst hp; exact ⟨hk, hv⟩
  case removeProperty key =>
    simp only [Op.apply, removeProperty, runChecks_ok_iff] at h
    obtain ⟨-, rfl⟩ := h
    exact ⟨(nodup_filter_key pi.keys).1, fun p hp => pi.valid p (List.mem_filter.1 hp).1⟩
  all_goals
    have hp := (Op.frame h).properties (by untouched)
    exact ⟨hp ▸ pi.keys, hp ▸ pi.valid⟩

theorem op_extInv {op : Op} {s s' : State} (ei : ExtInv s) (h : op.apply s = .ok s') : ExtInv s' := by
  cases op
  case registerExtension name purpose owner now =>
    simp only [Op.apply, registerExtension, runChecks_ok_iff] at h
    obtain ⟨hc, rfl⟩ := h
    have hn := hc _ (List.mem_cons_self ..)
    have hp := hc _ (List.mem_cons.2 (.inr (List.mem_cons_self ..)))
    have ho := hc _ (List.mem_cons.2 (.inr (List.mem_cons.2 (.inr (List.mem_cons_self ..)))))
    simp only [Bool.not_eq_false'] at hn hp ho
    split
    · exact ei
    · have ⟨hnd, hout⟩ := nodup_filter_key (key := Extension.name) (k := name) ei.names
      refine ⟨?_, ?_⟩
      · simp only [List.map_append, List.map_cons, List.map_nil]
        exact List.nodup_append.2 ⟨hnd, by simp, by
          intro a ha b hb; simp at hb; subst hb; rintro rfl; exact hout ha⟩
      · intro e he
        rcases List.mem_append.1 he with he | he
        · exact ei.valid e (List.mem_filter.1 he).1
        · simp at he; subst he
          refine ⟨hn, hp, ?_⟩
          cases owner with
          | none => rfl
          | some o =>
            simp only [nonEmpty, Option.bind_some] at ho ⊢
            split <;> simp_all
  case removeExtension name =>
    simp only [Op.apply, removeExtension, runChecks_ok_iff] at h
    obtain ⟨-, rfl⟩ := h
    split
    · exact ⟨(nodup_filter_key (key := Extension.name) ei.names).1, fun e he => ei.valid e (List.mem_filter.1 he).1⟩
    · exact ei
  all_goals
    have hx := (Op.frame h).extensions (by untouched)
    exact ⟨hx ▸ ei.names, hx ▸ ei.valid⟩

theorem PropInv.valid_bool {s : State} (pi : PropInv s) : s.propertiesValid = true := by
  simp only [State.propertiesValid, Bool.and_eq_true, beq_iff_eq, List.all_eq_true]
  refine ⟨by rw [eraseDups_of_nodup pi.keys, List.length_map], fun p hp => ?_⟩
  have := pi.valid p hp; simp_all

theorem ExtInv.valid_bool {s : State} (ei : ExtInv s) : s.extensionsValid = true := by
  simp only [State.extensionsValid, Bool.and_eq_true, beq_iff_eq, List.all_eq_true]
  refine ⟨by rw [eraseDups_of_nodup ei.names], fun e he => ?_⟩
  have := ei.valid e he; simp_all

end Amqhora
