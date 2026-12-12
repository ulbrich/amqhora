/-
Amqhora specification: no ID is both in use and hard-deleted. `BuriedInv`:
no node carries the ID of a hard-deleted version, and no signature or key
carries the ID of anything hard-deleted. With `NoTombstonedNodes` and
`VersionInv.buried` it gives `idUsed_not_buried`: the checks `….unused` and
`….not_hard_deleted` of a new ID (`newIdChecks`) never both fail, which the
conformance generator relies on (`unreachable` in `Vectors/Harness.lean`).
-/
import Amqhora.ProofsEncryption

namespace Amqhora

/-- No node, signature or key carries the ID of something hard-deleted. -/
structure BuriedInv (s : State) : Prop where
  nodes : ∀ n ∈ s.nodes, n.id ∉ s.versionTombstones.map (·.id)
  sigs : ∀ g ∈ s.signatures, g.id ∉ s.tombstones ∧ g.id ∉ s.versionTombstones.map (·.id)
  keys : ∀ w ∈ s.keys, w.id ∉ s.tombstones ∧ w.id ∉ s.versionTombstones.map (·.id)

/-- IDs of different kinds differ (from `VersionInv`, `SigInv`, `EncInv`). -/
structure IdsApart (s : State) : Prop where
  nv : ∀ n ∈ s.nodes, ∀ v ∈ s.versions, n.id ≠ v.id
  gn : ∀ g ∈ s.signatures, ∀ n ∈ s.nodes, n.id ≠ g.id
  gv : ∀ g ∈ s.signatures, ∀ v ∈ s.versions, v.id ≠ g.id
  kn : ∀ w ∈ s.keys, ∀ n ∈ s.nodes, n.id ≠ w.id
  kv : ∀ w ∈ s.keys, ∀ v ∈ s.versions, v.id ≠ w.id

theorem IdsApart.of {s : State} (vinv : VersionInv s) (si : SigInv s) (ei : EncInv s) : IdsApart s :=
  ⟨fun _ hn _ hv => vinv.not_node hv hn, si.notNode, si.notVersion, ei.notNode, ei.notVersion⟩

/-- An ID that is neither used nor buried, as `newIdChecks` demands. -/
def Fresh (s : State) (i : Id) : Prop := s.idUsed i = false ∧ s.idBuried i = false

theorem Fresh.facts {s : State} {i : Id} (h : Fresh s i) :
    (∀ n ∈ s.nodes, n.id ≠ i) ∧ (∀ v ∈ s.versions, v.id ≠ i) ∧ (∀ g ∈ s.signatures, g.id ≠ i) ∧
      (∀ w ∈ s.keys, w.id ≠ i) ∧ i ∉ s.tombstones ∧ i ∉ s.versionTombstones.map (·.id) := by
  obtain ⟨hn, hv, hg⟩ := idUsed_false h.1
  have hk := idUsed_keys h.1
  have hb := h.2
  simp only [State.idBuried, Bool.or_eq_false_iff, List.any_eq_false, beq_iff_eq] at hb
  refine ⟨hn, hv, hg, hk, by simpa using hb.1, ?_⟩
  simp only [List.mem_map, not_exists, not_and]
  exact hb.2

theorem mem_of_map_ids {l l' : List Node} (h : l'.map (·.id) = l.map (·.id)) {n' : Node} (hn' : n' ∈ l') :
    ∃ n ∈ l, n.id = n'.id := by
  have : n'.id ∈ l.map (·.id) := h ▸ List.mem_map_of_mem hn'
  simpa using this

/-- The general step: nodes, signatures and keys are old or fresh, new
tombstones are IDs of old nodes and new version tombstones IDs of old
versions. -/
theorem BuriedInv.step {s s' : State} (bi : BuriedInv s) (ap : IdsApart s)
    (hN : ∀ n' ∈ s'.nodes, (∃ n ∈ s.nodes, n.id = n'.id) ∨ Fresh s n'.id)
    (hG : ∀ g ∈ s'.signatures, g ∈ s.signatures ∨ Fresh s g.id)
    (hK : ∀ w ∈ s'.keys, w ∈ s.keys ∨ Fresh s w.id)
    (hT : ∀ t ∈ s'.tombstones, t ∈ s.tombstones ∨ ∃ n ∈ s.nodes, n.id = t)
    (hV : ∀ t ∈ s'.versionTombstones, t ∈ s.versionTombstones ∨ ∃ v ∈ s.versions, v.id = t.id) :
    BuriedInv s' := by
  have vt : ∀ x, x ∉ s.versionTombstones.map (·.id) → (∀ v ∈ s.versions, v.id ≠ x) →
      x ∉ s'.versionTombstones.map (·.id) := by
    intro x hx hxv hm
    obtain ⟨t, ht, rfl⟩ := List.mem_map.1 hm
    rcases hV t ht with h | ⟨v, hv, e⟩
    · exact hx (List.mem_map_of_mem h)
    · exact hxv v hv e
  have tb : ∀ x, x ∉ s.tombstones → (∀ n ∈ s.nodes, n.id ≠ x) → x ∉ s'.tombstones := by
    intro x hx hxn hm
    rcases hT x hm with h | ⟨n, hn, e⟩
    · exact hx h
    · exact hxn n hn e
  refine ⟨?_, ?_, ?_⟩
  · intro n' hn'
    rcases hN n' hn' with ⟨n, hn, e⟩ | hf
    · rw [← e]; exact vt _ (bi.nodes n hn) fun v hv h => ap.nv n hn v hv h.symm
    · obtain ⟨-, hv, -, -, -, hvt⟩ := hf.facts
      exact vt _ hvt hv
  · intro g hg
    rcases hG g hg with hg | hf
    · exact ⟨tb _ (bi.sigs g hg).1 (ap.gn g hg), vt _ (bi.sigs g hg).2 (ap.gv g hg)⟩
    · obtain ⟨hn, hv, -, -, ht, hvt⟩ := hf.facts
      exact ⟨tb _ ht hn, vt _ hvt hv⟩
  · intro w hw
    rcases hK w hw with hw | hf
    · exact ⟨tb _ (bi.keys w hw).1 (ap.kn w hw), vt _ (bi.keys w hw).2 (ap.kv w hw)⟩
    · obtain ⟨hn, hv, -, -, ht, hvt⟩ := hf.facts
      exact ⟨tb _ ht hn, vt _ hvt hv⟩

/-- Nodes keep their IDs or are fresh; signatures, keys and tombstones stay. -/
theorem BuriedInv.of_nodes {s s' : State} (bi : BuriedInv s) (ap : IdsApart s)
    (hN : ∀ n' ∈ s'.nodes, (∃ n ∈ s.nodes, n.id = n'.id) ∨ Fresh s n'.id)
    (hg : s'.signatures = s.signatures) (hk : s'.keys = s.keys) (ht : s'.tombstones = s.tombstones)
    (hvt : s'.versionTombstones = s.versionTombstones) : BuriedInv s' :=
  bi.step ap hN (fun _ h => .inl (hg ▸ h)) (fun _ h => .inl (hk ▸ h)) (fun _ h => .inl (ht ▸ h))
    (fun _ h => .inl (hvt ▸ h))

theorem BuriedInv.of_ids {s s' : State} (bi : BuriedInv s) (ap : IdsApart s)
    (hn : s'.nodes.map (·.id) = s.nodes.map (·.id))
    (hg : s'.signatures = s.signatures) (hk : s'.keys = s.keys) (ht : s'.tombstones = s.tombstones)
    (hvt : s'.versionTombstones = s.versionTombstones) : BuriedInv s' :=
  bi.of_nodes ap (fun _ h => .inl (mem_of_map_ids hn h)) hg hk ht hvt

theorem BuriedInv.modify {s : State} (bi : BuriedInv s) (ap : IdsApart s) {x : Id} {f : Node → Node}
    (hf : ∀ m, (f m).id = m.id) : BuriedInv (s.modify x f) :=
  bi.of_ids ap (modify_ids hf) rfl rfl rfl rfl

theorem BuriedInv.removeVersions {s : State} (bi : BuriedInv s) (ap : IdsApart s) (ids : List Id) :
    BuriedInv (s.removeVersions ids) := by
  refine bi.step ap (fun n h => .inl ⟨n, h, rfl⟩) (fun _ h => .inl (List.mem_filter.1 h).1)
    (fun _ h => .inl h) (fun _ h => .inl h) ?_
  intro t ht
  simp only [State.removeVersions, List.mem_append, List.mem_map, List.mem_filter] at ht
  rcases ht with ht | ⟨v, ⟨hv, -⟩, rfl⟩
  · exact .inl ht
  · exact .inr ⟨v, hv, rfl⟩

theorem BuriedInv.removeNodes {s : State} (bi : BuriedInv s) (ap : IdsApart s) (ids : List Id)
    (hids : ∀ i ∈ ids, ∃ n ∈ s.nodes, n.id = i) : BuriedInv (s.removeNodes ids) := by
  refine bi.step ap (fun n h => .inl ⟨n, (List.mem_filter.1 h).1, rfl⟩) (fun g h => .inl (List.mem_filter.1 h).1)
    (fun w h => .inl h) ?_ ?_
  · intro t ht
    simp only [State.removeNodes, List.mem_append] at ht
    rcases ht with ht | ht
    · exact .inl ht
    · exact .inr (hids t ht)
  · intro t ht
    simp only [State.removeNodes, List.mem_append, List.mem_map, List.mem_filter] at ht
    rcases ht with ht | ⟨v, ⟨hv, -⟩, rfl⟩
    · exact .inl ht
    · exact .inr ⟨v, hv, rfl⟩

theorem IdsApart.removeNodes {s : State} (ap : IdsApart s) (ids : List Id) : IdsApart (s.removeNodes ids) := by
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · intro n hn v hv; exact ap.nv n (List.mem_filter.1 hn).1 v (List.mem_filter.1 hv).1
  · intro g hg n hn; exact ap.gn g (List.mem_filter.1 hg).1 n (List.mem_filter.1 hn).1
  · intro g hg v hv; exact ap.gv g (List.mem_filter.1 hg).1 v (List.mem_filter.1 hv).1
  · intro w hw n hn; exact ap.kn w hw n (List.mem_filter.1 hn).1
  · intro w hw v hv; exact ap.kv w hw v (List.mem_filter.1 hv).1

theorem IdsApart.modify {s : State} (ap : IdsApart s) {x : Id} {f : Node → Node} (hf : ∀ m, (f m).id = m.id) :
    IdsApart (s.modify x f) := by
  have mem : ∀ n' ∈ (s.modify x f).nodes, ∃ n ∈ s.nodes, n.id = n'.id := fun _ h => mem_of_map_ids (modify_ids hf) h
  refine ⟨?_, ap.gn |> fun _ => ?_, ap.gv, ?_, ap.kv⟩
  · intro n' hn' v hv; obtain ⟨n, hn, e⟩ := mem n' hn'; rw [← e]; exact ap.nv n hn v hv
  · intro g hg n' hn'; obtain ⟨n, hn, e⟩ := mem n' hn'; rw [← e]; exact ap.gn g hg n hn
  · intro w hw n' hn'; obtain ⟨n, hn, e⟩ := mem n' hn'; rw [← e]; exact ap.kn w hw n hn

/-- Adding a version with an unused ID changes no node ID, signature, key or tombstone. -/
theorem BuriedInv.addVersion {s : State} (bi : BuriedInv s) (ap : IdsApart s) {file vid : Id} (blob : Blob)
    (mediaType : String) (comment createdBy : Option String) (now : Time) :
    BuriedInv (addVersion file vid blob mediaType comment createdBy now s) :=
  bi.of_ids ap (modify_ids (f := fun n => { n with head := some vid, updatedAt := now }) fun _ => rfl) rfl rfl rfl rfl

theorem IdsApart.addVersion {s : State} (ap : IdsApart s) {file vid : Id} (hu : s.idUsed vid = false) (blob : Blob)
    (mediaType : String) (comment createdBy : Option String) (now : Time) :
    IdsApart (addVersion file vid blob mediaType comment createdBy now s) := by
  obtain ⟨hn, -, hg⟩ := idUsed_false hu
  have hk := idUsed_keys hu
  have ap1 := ap.modify (x := file) (f := fun n => { n with head := some vid, updatedAt := now }) fun _ => rfl
  refine ⟨?_, ap1.gn, ?_, ap1.kn, ?_⟩
  · intro n' hn' v hv
    simp only [Amqhora.addVersion, List.mem_append, List.mem_singleton] at hv
    rcases hv with hv | rfl
    · exact ap1.nv n' hn' v hv
    · obtain ⟨n, hn1, e⟩ := mem_of_map_ids
        (modify_ids (s := s) (id := file) (f := fun n => { n with head := some vid, updatedAt := now }) fun _ => rfl)
        hn'
      rw [← e]; exact hn n hn1
  · intro g hg' v hv
    simp only [Amqhora.addVersion, List.mem_append, List.mem_singleton] at hv
    rcases hv with hv | rfl
    · exact ap.gv g hg' v hv
    · exact fun e => hg g hg' e.symm
  · intro w hw v hv
    simp only [Amqhora.addVersion, List.mem_append, List.mem_singleton] at hv
    rcases hv with hv | rfl
    · exact ap.kv w hw v hv
    · exact fun e => hk w hw e.symm

/-- `write`, `writeSealed`, `revert`: a version with a fresh ID, then pruning. -/
theorem BuriedInv.write {s : State} (bi : BuriedInv s) (ap : IdsApart s) {file vid : Id} (hu : s.idUsed vid = false)
    (blob : Blob) (mediaType : String) (comment createdBy : Option String) (now : Time) :
    BuriedInv (prune file (Amqhora.addVersion file vid blob mediaType comment createdBy now s)) :=
  (bi.addVersion ap blob mediaType comment createdBy now).removeVersions (ap.addVersion hu _ _ _ _ _) _

theorem createNode_fresh' {kind id parent name sealed now s s'}
    (h : createNode kind id parent name sealed now s = .ok s') : Fresh s id := by
  simp only [createNode] at h
  op_cases h
  exact ⟨by assumption, by assumption⟩

theorem BuriedInv.createNode {kind id parent name sealed now} {s s' : State} (bi : BuriedInv s) (ap : IdsApart s)
    (h : Amqhora.createNode kind id parent name sealed now s = .ok s') : BuriedInv s' ∧ IdsApart s' := by
  have hf := createNode_fresh' h
  obtain ⟨-, -, rfl⟩ := createNode_ok h
  obtain ⟨hn, hv, hg, hk, -, -⟩ := hf.facts
  refine ⟨bi.of_nodes ap ?_ rfl rfl rfl rfl, ?_, ap.gn |> fun _ => ?_, ap.gv, ?_, ap.kv⟩
  · intro n' hn'
    rcases List.mem_append.1 hn' with hn' | hn'
    · exact .inl ⟨n', hn', rfl⟩
    · simp only [List.mem_singleton] at hn'; subst hn'; exact .inr hf
  · intro n' hn' v hv'
    rcases List.mem_append.1 hn' with hn' | hn'
    · exact ap.nv n' hn' v hv'
    · simp only [List.mem_singleton] at hn'; subst hn'; exact fun e => hv v hv' e.symm
  · intro g hg' n' hn'
    rcases List.mem_append.1 hn' with hn' | hn'
    · exact ap.gn g hg' n' hn'
    · simp only [List.mem_singleton] at hn'; subst hn'; exact fun e => hg g hg' e.symm
  · intro w hw n' hn'
    rcases List.mem_append.1 hn' with hn' | hn'
    · exact ap.kn w hw n' hn'
    · simp only [List.mem_singleton] at hn'; subst hn'; exact fun e => hk w hw e.symm

theorem signVersion_fresh {file version sid signer key now s s'}
    (h : signVersion file version sid signer key now s = .ok s') : s.idBuried sid = false := by
  simp only [signVersion] at h
  op_cases h

theorem signContainer_fresh {sid signer key now s s'}
    (h : signContainer sid signer key now s = .ok s') : s.idBuried sid = false := by
  simp only [signContainer] at h
  op_cases h

theorem addKey_fresh {wid secret label dataKey keyId now s s'}
    (h : addKey wid secret label dataKey keyId now s = .ok s') : s.idBuried wid = false := by
  simp only [addKey] at h
  op_cases h

theorem rekey_fresh {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s') : s.idBuried wid = false := by
  simp only [rekey] at h
  op_cases h

/-- Adding a signature with a fresh ID. -/
theorem BuriedInv.sign {s : State} (bi : BuriedInv s) (ap : IdsApart s) {g : Signature} (hf : Fresh s g.id) :
    BuriedInv { s with signatures := s.signatures ++ [g] } := by
  refine bi.step ap (fun n h => .inl ⟨n, h, rfl⟩) ?_ (fun _ h => .inl h) (fun _ h => .inl h) (fun _ h => .inl h)
  intro g' hg'
  rcases List.mem_append.1 hg' with hg' | hg'
  · exact .inl hg'
  · simp only [List.mem_singleton] at hg'; subst hg'; exact .inr hf

/-! ### Every operation -/

theorem op_buriedInv {op : Op} {s s' : State} (bi : BuriedInv s) (ap : IdsApart s) (h : op.apply s = .ok s') :
    BuriedInv s' := by
  have hm : ∀ {x : Id} {g : Node → Node}, (∀ m, (g m).id = m.id) → BuriedInv (s.modify x g) :=
    fun hg => bi.modify ap hg
  cases op
  case createFolder | createFile | createSealed => exact (bi.createNode ap h).1
  case rename => rcases rename_checks h with rfl | ⟨_, _, _, _, _, rfl⟩; exact bi; exact hm fun _ => rfl
  case move => rcases move_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, rfl⟩; exact bi; exact hm fun _ => rfl
  case moveAs => rcases moveAs_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, _, rfl⟩; exact bi; exact hm fun _ => rfl
  case softDelete => obtain ⟨_, _, _, rfl⟩ := softDelete_checks h; exact hm fun _ => rfl
  case restore => obtain ⟨_, _, _, _, _, rfl⟩ := restore_checks h; exact hm fun _ => rfl
  case setDeletable => rcases setDeletable_checks h with rfl | ⟨_, _, _, rfl⟩; exact bi; exact hm fun _ => rfl
  case setWritable => rcases setWritable_checks h with rfl | ⟨_, _, _, rfl⟩; exact bi; exact hm fun _ => rfl
  case setHead => rcases setHead_checks h with rfl | ⟨_, _, _, rfl⟩; exact bi; exact hm fun _ => rfl
  case setKeepCopies file value now =>
    rcases setKeepCopies_shape h with rfl | rfl
    · exact bi
    · exact (hm (x := file) (g := fun n => { n with keepCopies := value, changedAt := now }) fun _ => rfl).removeVersions
        (ap.modify fun _ => rfl) _
  case write | writeSealed =>
    obtain ⟨_, _, _, _, hv, _, rfl⟩ := writeAs_shape h
    exact bi.write ap hv _ _ _ _ _
  case revert =>
    obtain ⟨_, _, _, _, _, hv, _, rfl⟩ := revert_shape h
    exact bi.write ap hv _ _ _ _ _
  case createFileWithContent =>
    obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
    obtain ⟨bi1, ap1⟩ := bi.createNode ap h1
    obtain ⟨_, _, _, _, hv, _, rfl⟩ := writeAs_shape h2
    exact bi1.write ap1 hv _ _ _ _ _
  case purge =>
    obtain ⟨-, rfl⟩ := purge_ok h
    refine bi.removeNodes ap _ fun i hi => ?_
    obtain ⟨m, hm, rfl⟩ := List.mem_map.1 hi
    exact ⟨m, (List.mem_filter.1 hm).1, rfl⟩
  case emptyTrash =>
    rw [emptyTrash_eq h]
    refine (bi.removeNodes ap _ fun i hi => ?_).removeVersions (ap.removeNodes _) _
    obtain ⟨m, hm, rfl⟩ := List.mem_map.1 hi
    exact ⟨m, (List.mem_filter.1 hm).1, rfl⟩
  case sealNode =>
    obtain ⟨f, hf, hn⟩ := sealNode_nodes h
    refine bi.of_ids ap ?_ ((Op.frame h).signatures (by untouched)) ((Op.frame h).keys (by untouched))
      ((Op.frame h).tombstones (by untouched)) ((Op.frame h).versionTombstones (by untouched))
    rw [hn, List.map_map]; exact List.map_congr_left fun n _ => (hf n).1
  case copy =>
    obtain ⟨_, _, _, _, _, _, hfr, _, _, hs⟩ := copy_checks h
    generalize assignIds (s.copyPlan (s.nodes.length + 1) _) _ = plan at hfr hs
    refine bi.of_nodes ap ?_ ((Op.frame h).signatures (by untouched)) ((Op.frame h).keys (by untouched))
      ((Op.frame h).tombstones (by untouched)) ((Op.frame h).versionTombstones (by untouched))
    intro n' hn'
    rw [hs] at hn'
    rcases List.mem_append.1 hn' with hn' | hn'
    · exact .inl ⟨n', hn', rfl⟩
    · right
      have : n'.id ∈ plan.map (·.2.1) := by rw [← copyNodes_ids _ _ _ plan _]; exact List.mem_map_of_mem hn'
      exact hfr.1 _ ((map_sublist_freshIds plan).subset this)
  case signVersion =>
    have hb := signVersion_fresh h
    obtain ⟨hid, -, -, g, rfl, -, -, -, rfl⟩ := signVersion_shape h
    exact bi.sign ap ⟨hid, hb⟩
  case signContainer =>
    have hb := signContainer_fresh h
    obtain ⟨hid, -, g, rfl, -, -, -, rfl⟩ := signContainer_shape h
    exact bi.sign ap ⟨hid, hb⟩
  case addKey =>
    have hb := addKey_fresh h
    obtain ⟨hid, -, -, hcase⟩ := addKey_enc h
    have hw : ∀ w ∈ s'.keys, w ∈ s.keys ∨ Fresh s w.id := by
      rcases hcase with ⟨-, rfl⟩ | ⟨-, rfl⟩
      · intro w hw; simp only [List.mem_singleton] at hw; subst hw; exact .inr ⟨hid, hb⟩
      · intro w hw
        rcases List.mem_append.1 hw with hw | hw
        · exact .inl hw
        · simp only [List.mem_singleton] at hw; subst hw; exact .inr ⟨hid, hb⟩
    have fr := Op.frame h
    exact bi.step ap (fun n hn => .inl ⟨n, fr.nodes (by untouched) ▸ hn, rfl⟩)
      (fun g hg => .inl (fr.signatures (by untouched) ▸ hg)) hw
      (fun t ht => .inl (fr.tombstones (by untouched) ▸ ht)) (fun t ht => .inl (fr.versionTombstones (by untouched) ▸ ht))
  case rekey =>
    have hb := rekey_fresh h
    obtain ⟨hid, -, -, -, hk, -, -, -, -, -⟩ := rekey_enc h
    have fr := Op.frame h
    refine bi.step ap (fun n hn => .inl ⟨n, fr.nodes (by untouched) ▸ hn, rfl⟩)
      (fun g hg => .inl (fr.signatures (by untouched) ▸ hg)) ?_
      (fun t ht => .inl (fr.tombstones (by untouched) ▸ ht)) (fun t ht => .inl (fr.versionTombstones (by untouched) ▸ ht))
    intro w hw; rw [hk] at hw; simp only [List.mem_singleton] at hw; subst hw; exact .inr ⟨hid, hb⟩
  case removeKey =>
    obtain ⟨-, -, rfl⟩ := removeKey_enc h
    exact bi.step ap (fun n hn => .inl ⟨n, hn, rfl⟩) (fun g hg => .inl hg) (fun w hw => .inl (List.mem_filter.1 hw).1)
      (fun t ht => .inl ht) (fun t ht => .inl ht)
  all_goals
    have fr := Op.frame h
    exact bi.of_nodes ap (fun n hn => .inl ⟨n, fr.nodes (by untouched) ▸ hn, rfl⟩)
      (fr.signatures (by untouched)) (fr.keys (by untouched)) (fr.tombstones (by untouched))
      (fr.versionTombstones (by untouched))

theorem empty_buriedInv (now : Time) (chunkSize : Nat) : BuriedInv (State.empty now chunkSize) :=
  ⟨by simp [State.empty], by simp [State.empty], by simp [State.empty]⟩

end Amqhora
