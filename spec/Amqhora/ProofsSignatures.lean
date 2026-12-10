/-
Amqhora specification: proofs that signatures stay valid.

`SigInv` states most of `signaturesValid` as propositions: signature IDs are
unique and unlike any node or version ID, a signer is non-empty and at most
1 KiB, and a version's signature belongs to an existing version. Every
operation keeps it (`op_sigInv`), so every container has it
(`reachable_signatures`).

Not proven here: that the payload of a version's signature is still that
version's payload (`versionPayload` reads the blob found by hash and, for a
sealed version, the data key; after `rekey` that rests on keyed MACs not
colliding with other hashes), and that an Ed25519 signature has a public key:
`signVersion` and `signContainer` accept an empty one, so that check of
`signaturesValid` can fail (spec/README.md).
-/
import Amqhora.ProofsPreviews

namespace Amqhora

abbrev SignerValid (g : Signature) : Prop := g.signer.all (fun t => !t.isEmpty && validCreatedBy t) = true

/-- An Ed25519 signature has a public key, a CMS signature none. -/
def KeyValid (g : Signature) : Prop := g.cms.isSome = g.publicKey.isEmpty

theorem SigKey.keyValid (k : SigKey) : k.cms?.isSome = k.publicKey.isEmpty := by
  cases k with
  | ed25519 p =>
    have h : p.hex ≠ "" := fun e => by have := p.size; rw [e] at this; cases this
    simp only [SigKey.cms?, SigKey.publicKey, Option.isSome_none]
    exact (Bool.eq_false_iff.2 fun e => h (String.isEmpty_iff.1 e)).symm
  | cms c => rfl

structure SigInv (s : State) : Prop where
  ids : (s.signatures.map (·.id)).Nodup
  notNode : ∀ g ∈ s.signatures, ∀ n ∈ s.nodes, n.id ≠ g.id
  notVersion : ∀ g ∈ s.signatures, ∀ v ∈ s.versions, v.id ≠ g.id
  signer : ∀ g ∈ s.signatures, SignerValid g
  version : ∀ g ∈ s.signatures, ∀ vid, g.version = some vid → ∃ v ∈ s.versions, v.id = vid
  key : ∀ g ∈ s.signatures, KeyValid g

theorem idUsed_false {s : State} {i : Id} (h : s.idUsed i = false) :
    (∀ n ∈ s.nodes, n.id ≠ i) ∧ (∀ v ∈ s.versions, v.id ≠ i) ∧ (∀ g ∈ s.signatures, g.id ≠ i) := by
  simp only [State.idUsed, Bool.or_eq_false_iff, List.any_eq_false, beq_iff_eq] at h
  obtain ⟨⟨⟨h1, h2⟩, h3⟩, -⟩ := h
  refine ⟨fun n hn e => ?_, h2, h3⟩
  have : s.find? i = none := by simpa using h1
  exact find?_none this n hn e

/-! ### Shapes of change -/

/-- The signatures stay; nodes and versions are old ones (by ID) or have IDs
that were unused; every old version's ID stays. -/
theorem SigInv.frame {s s' : State} (si : SigInv s) (hsig : s'.signatures = s.signatures)
    (hn : ∀ n' ∈ s'.nodes, (∃ n ∈ s.nodes, n.id = n'.id) ∨ s.idUsed n'.id = false)
    (hv : ∀ v' ∈ s'.versions, (∃ v ∈ s.versions, v.id = v'.id) ∨ s.idUsed v'.id = false)
    (hkeep : ∀ v ∈ s.versions, ∃ v' ∈ s'.versions, v'.id = v.id) : SigInv s' := by
  have mem : ∀ g ∈ s'.signatures, g ∈ s.signatures := fun g hg => hsig ▸ hg
  refine ⟨hsig ▸ si.ids, ?_, ?_, fun g hg => si.signer g (mem g hg), ?_, fun g hg => si.key g (mem g hg)⟩
  · intro g hg n' hn'
    rcases hn n' hn' with ⟨n, hn, e⟩ | hf
    · rw [← e]; exact si.notNode g (mem g hg) n hn
    · exact fun e => (idUsed_false hf).2.2 g (mem g hg) e.symm
  · intro g hg v' hv'
    rcases hv v' hv' with ⟨v, hv, e⟩ | hf
    · rw [← e]; exact si.notVersion g (mem g hg) v hv
    · exact fun e => (idUsed_false hf).2.2 g (mem g hg) e.symm
  · intro g hg vid hvid
    obtain ⟨v, hv, e⟩ := si.version g (mem g hg) vid hvid
    obtain ⟨v', hv', e'⟩ := hkeep v hv
    exact ⟨v', hv', e'.trans e⟩

theorem SigInv.of_ids {s s' : State} (si : SigInv s) (hsig : s'.signatures = s.signatures)
    (hn : s'.nodes.map (·.id) = s.nodes.map (·.id)) (hv : s'.versions.map (·.id) = s.versions.map (·.id)) :
    SigInv s' := by
  have mem : ∀ {α} (l l' : List α) (f : α → Id), l'.map f = l.map f → ∀ a' ∈ l', ∃ a ∈ l, f a = f a' := by
    intro α l l' f h a' ha'
    have : f a' ∈ l.map f := h ▸ List.mem_map_of_mem ha'
    simpa using this
  refine si.frame hsig (fun n' hn' => .inl (mem _ _ _ hn n' hn')) (fun v' hv' => .inl (mem _ _ _ hv v' hv')) ?_
  intro v hv'
  exact mem _ _ _ hv.symm v hv'

theorem SigInv.same {s s' : State} (si : SigInv s) (hs : SameTree s s') (hsig : s'.signatures = s.signatures) :
    SigInv s' :=
  si.of_ids hsig (by rw [hs.1]) (by rw [hs.2.1])

theorem SigInv.removeVersions {s : State} (si : SigInv s) (ids : List Id) : SigInv (s.removeVersions ids) := by
  refine ⟨si.ids.sublist (List.filter_sublist.map _), ?_, ?_, ?_, ?_, fun g hg => si.key g (List.mem_filter.1 hg).1⟩
  · intro g hg n hn; exact si.notNode g (List.mem_filter.1 hg).1 n hn
  · intro g hg v' hv'
    simp only [State.removeVersions, List.mem_map, List.mem_filter] at hv'
    obtain ⟨v, ⟨hv, -⟩, rfl⟩ := hv'
    exact si.notVersion g (List.mem_filter.1 hg).1 v hv
  · intro g hg; exact si.signer g (List.mem_filter.1 hg).1
  · intro g hg vid hvid
    obtain ⟨hg1, hg2⟩ := List.mem_filter.1 hg
    obtain ⟨v, hv, rfl⟩ := si.version g hg1 vid hvid
    refine ⟨_, List.mem_map_of_mem (List.mem_filter.2 ⟨hv, ?_⟩), rfl⟩
    rw [hvid] at hg2
    simpa using hg2

theorem SigInv.removeNodes {s : State} (si : SigInv s) (ids : List Id) : SigInv (s.removeNodes ids) := by
  refine ⟨si.ids.sublist (List.filter_sublist.map _), ?_, ?_, ?_, ?_, fun g hg => si.key g (List.mem_filter.1 hg).1⟩
  · intro g hg n hn; exact si.notNode g (List.mem_filter.1 hg).1 n (List.mem_filter.1 hn).1
  · intro g hg v hv; exact si.notVersion g (List.mem_filter.1 hg).1 v (List.mem_filter.1 hv).1
  · intro g hg; exact si.signer g (List.mem_filter.1 hg).1
  · intro g hg vid hvid
    obtain ⟨hg1, hg2⟩ := List.mem_filter.1 hg
    obtain ⟨v, hv, rfl⟩ := si.version g hg1 vid hvid
    refine ⟨v, List.mem_filter.2 ⟨hv, ?_⟩, rfl⟩
    rw [hvid] at hg2
    simp only [Option.all_some, Bool.not_eq_true', List.any_eq_false, Bool.and_eq_true, beq_iff_eq, not_and]
      at hg2
    simpa using hg2 v hv rfl

/-- Adding a version with an unused ID. -/
theorem SigInv.write {s : State} (si : SigInv s) {file vid : Id} (hvid : s.idUsed vid = false) (blob : Blob)
    (mediaType : String) (comment createdBy : Option String) (now : Time) :
    SigInv (prune file (addVersion file vid blob mediaType comment createdBy now s)) := by
  unfold prune
  refine SigInv.removeVersions (s := Amqhora.addVersion file vid blob mediaType comment createdBy now s)
    (si.frame rfl ?_ ?_ ?_) _
  · intro n' hn'
    left
    have : n'.id ∈ s.nodes.map (·.id) := by
      rw [← modify_ids (s := s) (id := file) (f := fun n => { n with head := some vid, updatedAt := now })
        (fun _ => rfl)]
      exact List.mem_map_of_mem hn'
    simpa using this
  · intro v' hv'
    simp only [addVersion, List.mem_append, List.mem_singleton] at hv'
    rcases hv' with hv' | rfl
    · exact .inl ⟨v', hv', rfl⟩
    · exact .inr hvid
  · intro v hv; exact ⟨v, by simp [addVersion, hv], rfl⟩

/-! ### What the operations do to signatures -/

macro "same_signatures" h:ident : tactic => `(tactic| (
  op_cases $h:ident
  all_goals first | rfl | (subst $h:ident; rfl)))

theorem setProperty_signatures {key value s s'} (h : setProperty key value s = .ok s') :
    s'.signatures = s.signatures := by simp only [setProperty] at h; same_signatures h
theorem removeProperty_signatures {key s s'} (h : removeProperty key s = .ok s') :
    s'.signatures = s.signatures := by simp only [removeProperty] at h; same_signatures h
theorem gcBlobs_signatures {s s'} (h : gcBlobs s = .ok s') : s'.signatures = s.signatures := by
  simp only [gcBlobs] at h; same_signatures h
theorem setPreview_signatures {node image maxPx now s s'} (h : setPreview node image maxPx now s = .ok s') :
    s'.signatures = s.signatures := by simp only [setPreview, requireKey] at h; same_signatures h
theorem useAsContainerPreview_signatures {node now s s'} (h : useAsContainerPreview node now s = .ok s') :
    s'.signatures = s.signatures := by simp only [useAsContainerPreview, requireKey] at h; same_signatures h
theorem removePreviews_signatures {node s s'} (h : removePreviews node s = .ok s') :
    s'.signatures = s.signatures := by simp only [removePreviews] at h; same_signatures h
theorem addKey_signatures {wid secret label dataKey keyId now s s'}
    (h : addKey wid secret label dataKey keyId now s = .ok s') : s'.signatures = s.signatures := by
  simp only [addKey] at h; same_signatures h
theorem unlock_signatures {secret s s'} (h : unlock secret s = .ok s') : s'.signatures = s.signatures := by
  simp only [unlock] at h; same_signatures h
theorem lock_signatures {s s'} (h : lock s = .ok s') : s'.signatures = s.signatures := by
  simp only [lock] at h; same_signatures h
theorem removeKey_signatures {wid s s'} (h : removeKey wid s = .ok s') : s'.signatures = s.signatures := by
  simp only [removeKey] at h; same_signatures h
theorem rekey_signatures {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s') : s'.signatures = s.signatures := by
  simp only [rekey, requireKey] at h; same_signatures h
theorem sealNode_signatures {id s s'} (h : sealNode id s = .ok s') : s'.signatures = s.signatures := by
  simp only [sealNode, requireKey] at h; same_signatures h
theorem copy_signatures {id parent name ids now s s'} (h : copy id parent name ids now s = .ok s') :
    s'.signatures = s.signatures := by
  simp only [copy, requireKey] at h
  generalize assignIds (s.copyPlan (s.nodes.length + 1) id) ids = plan at h
  same_signatures h

theorem sealNode_versions {id s s'} (h : sealNode id s = .ok s') :
    s'.versions.map (·.id) = s.versions.map (·.id) := by
  simp only [sealNode, requireKey] at h
  op_cases h
  all_goals (subst h; simp only [List.map_map]; apply List.map_congr_left; intro v _; simp only
    [Function.comp_apply]; split <;> rfl)

theorem setVersionDeleted_ids (s : State) (version : Id) (d : Option Time) :
    (s.setVersionDeleted version d).versions.map (·.id) = s.versions.map (·.id) := by
  simp only [State.setVersionDeleted, List.map_map]
  apply List.map_congr_left; intro v _; simp only [Function.comp_apply]; split <;> rfl

theorem signVersion_shape {file version sid signer key now s s'}
    (h : signVersion file version sid signer key now s = .ok s') :
    s.idUsed sid = false ∧ validSigner signer = true ∧ (∃ v, s.findVersion? version = some v) ∧
      ∃ g : Signature, g.id = sid ∧ g.version = some version ∧ g.signer = nonEmpty signer ∧ KeyValid g ∧
        s' = { s with signatures := s.signatures ++ [g] } := by
  simp only [signVersion, requireKey] at h
  op_cases h
  all_goals (subst h; refine ⟨⟨_, (versionOf_ok ‹_›).1⟩, _, rfl, rfl, rfl, ?_, rfl⟩; exact key.keyValid)

theorem signContainer_shape {sid signer key now s s'}
    (h : signContainer sid signer key now s = .ok s') :
    s.idUsed sid = false ∧ validSigner signer = true ∧
      ∃ g : Signature, g.id = sid ∧ g.version = none ∧ g.signer = nonEmpty signer ∧ KeyValid g ∧
        s' = { s with signatures := s.signatures ++ [g] } := by
  simp only [signContainer] at h
  op_cases h
  all_goals (subst h; refine ⟨_, rfl, rfl, rfl, ?_, rfl⟩; exact key.keyValid)

theorem nonEmpty_signer {signer : Option String} (h : validSigner signer = true) :
    (nonEmpty signer).all (fun t => !t.isEmpty && validCreatedBy t) = true := by
  cases signer with
  | none => rfl
  | some t =>
    simp only [validSigner, Option.all_some] at h
    by_cases ht : t = ""
    · simp [nonEmpty, ht]
    · simp [nonEmpty, ht, h, String.isEmpty]

/-- Adding a signature with an unused ID. -/
theorem SigInv.sign {s : State} (si : SigInv s) {g : Signature} (hid : s.idUsed g.id = false)
    (hsg : SignerValid g) (hv : ∀ vid, g.version = some vid → ∃ v ∈ s.versions, v.id = vid) (hk : KeyValid g) :
    SigInv { s with signatures := s.signatures ++ [g] } := by
  obtain ⟨hn, hvs, hgs⟩ := idUsed_false hid
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · simp only [List.map_append, List.map_cons, List.map_nil]
    refine List.nodup_append.2 ⟨si.ids, by simp, ?_⟩
    intro a ha b hb heq
    simp only [List.mem_singleton] at hb; subst hb heq
    obtain ⟨g', hg', e⟩ := List.mem_map.1 ha
    exact hgs g' hg' e
  · intro g' hg' n hn'
    rcases List.mem_append.1 hg' with hg' | hg'
    · exact si.notNode g' hg' n hn'
    · simp only [List.mem_singleton] at hg'; subst hg'; exact hn n hn'
  · intro g' hg' v hv'
    rcases List.mem_append.1 hg' with hg' | hg'
    · exact si.notVersion g' hg' v hv'
    · simp only [List.mem_singleton] at hg'; subst hg'; exact hvs v hv'
  · intro g' hg'
    rcases List.mem_append.1 hg' with hg' | hg'
    · exact si.signer g' hg'
    · simp only [List.mem_singleton] at hg'; subst hg'; exact hsg
  · intro g' hg'
    rcases List.mem_append.1 hg' with hg' | hg'
    · exact si.version g' hg'
    · simp only [List.mem_singleton] at hg'; subst hg'; exact hv
  · intro g' hg'
    rcases List.mem_append.1 hg' with hg' | hg'
    · exact si.key g' hg'
    · simp only [List.mem_singleton] at hg'; subst hg'; exact hk

/-- Changing what a signature's CMS facts are. -/
theorem SigInv.augment {s : State} (si : SigInv s) (sid : Id) (r : Cms) :
    SigInv { s with signatures := s.signatures.map (·.augmented sid r) } := by
  have f := Signature.augmented_fields sid r
  have mem : ∀ g' ∈ s.signatures.map (·.augmented sid r), ∃ g ∈ s.signatures, g' = g.augmented sid r :=
    fun g' hg' => by obtain ⟨g, hg, rfl⟩ := List.mem_map.1 hg'; exact ⟨g, hg, rfl⟩
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · simp only [List.map_map]
    have : (fun g : Signature => (g.augmented sid r).id) = (fun g : Signature => g.id) := funext fun g => (f g).1
    simp only [Function.comp_def, this]; exact si.ids
  · intro g' hg' n hn; obtain ⟨g, hg, rfl⟩ := mem g' hg'; rw [(f g).1]; exact si.notNode g hg n hn
  · intro g' hg' v hv; obtain ⟨g, hg, rfl⟩ := mem g' hg'; rw [(f g).1]; exact si.notVersion g hg v hv
  · intro g' hg'; obtain ⟨g, hg, rfl⟩ := mem g' hg'
    have := si.signer g hg; unfold SignerValid at this ⊢; rw [(f g).2.2.1]; exact this
  · intro g' hg' vid hv; obtain ⟨g, hg, rfl⟩ := mem g' hg'; rw [(f g).2.1] at hv; exact si.version g hg vid hv
  · intro g' hg'; obtain ⟨g, hg, rfl⟩ := mem g' hg'
    have := si.key g hg; unfold KeyValid at this ⊢; rw [(f g).2.2.2.1, (f g).2.2.2.2]; exact this

/-! ### Copies and new nodes -/

theorem copy_sigInv {id parent name ids now s s'} (si : SigInv s) (h : copy id parent name ids now s = .ok s') :
    SigInv s' := by
  have hsig := copy_signatures h
  obtain ⟨hvs, -, -⟩ := copy_rest h
  obtain ⟨n, p, -, -, -, -, hfr, -, -, hs⟩ := copy_checks h
  generalize assignIds (s.copyPlan (s.nodes.length + 1) id) ids = plan at hfr hs hvs
  obtain ⟨hfresh, -⟩ := checkFresh_ok hfr
  refine si.frame hsig ?_ ?_ ?_
  · intro n' hn'
    rw [hs] at hn'
    rcases List.mem_append.1 hn' with hn' | hn'
    · exact .inl ⟨n', hn', rfl⟩
    · right
      have : n'.id ∈ plan.map (·.2.1) := by rw [← copyNodes_ids id parent _ plan now]; exact List.mem_map_of_mem hn'
      exact (hfresh _ ((map_sublist_freshIds plan).subset this)).1
  · intro v' hv'
    rw [hvs] at hv'
    rcases List.mem_append.1 hv' with hv' | hv'
    · exact .inl ⟨v', hv', rfl⟩
    · right
      have h1 : v'.id ∈ plan.flatMap (·.2.2.toList) :=
        (copyVersions_ids_sublist s plan now).subset (List.mem_map_of_mem hv')
      have h2 : v'.id ∈ freshIds plan := by
        simp only [freshIds, List.mem_flatMap, List.mem_cons] at h1 ⊢
        obtain ⟨e, he, hm⟩ := h1
        exact ⟨e, he, .inr hm⟩
      exact (hfresh _ h2).1
  · intro v hv; exact ⟨v, by rw [hvs]; exact List.mem_append_left _ hv, rfl⟩

theorem SigInv.createNode {kind id parent name sealed now s s'} (si : SigInv s)
    (h : createNode kind id parent name sealed now s = .ok s') : SigInv s' := by
  have hf := createNode_fresh h
  obtain ⟨-, -, rfl⟩ := createNode_ok h
  refine si.frame rfl ?_ (fun v hv => .inl ⟨v, hv, rfl⟩) (fun v hv => ⟨v, hv, rfl⟩)
  intro n' hn'
  rcases List.mem_append.1 hn' with hn' | hn'
  · exact .inl ⟨n', hn', rfl⟩
  · simp only [List.mem_singleton] at hn'; subst hn'; exact .inr hf

/-! ### Every operation, every container -/

theorem op_sigInv {op : Op} {s s' : State} (si : SigInv s) (h : op.apply s = .ok s') : SigInv s' := by
  have hm : ∀ {x : Id} {g : Node → Node}, (∀ m, (g m).id = m.id) → SigInv (s.modify x g) :=
    fun hg => si.of_ids rfl (modify_ids hg) rfl
  cases op with
  | createFolder | createFile | createSealed => exact si.createNode h
  | rename => rcases rename_checks h with rfl | ⟨_, _, _, _, _, rfl⟩; exact si; exact hm fun _ => rfl
  | move => rcases move_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, rfl⟩; exact si; exact hm fun _ => rfl
  | softDelete => obtain ⟨_, _, _, rfl⟩ := softDelete_checks h; exact hm fun _ => rfl
  | restore => obtain ⟨_, _, _, _, _, rfl⟩ := restore_checks h; exact hm fun _ => rfl
  | setDeletable => rcases setDeletable_checks h with rfl | ⟨_, _, _, rfl⟩; exact si; exact hm fun _ => rfl
  | setWritable => rcases setWritable_checks h with rfl | ⟨_, _, _, rfl⟩; exact si; exact hm fun _ => rfl
  | setHead => rcases setHead_checks h with rfl | ⟨_, _, _, rfl⟩; exact si; exact hm fun _ => rfl
  | setKeepCopies file value now =>
    rcases setKeepCopies_shape h with rfl | rfl
    · exact si
    · unfold prune
      exact (hm (x := file) (g := fun n => { n with keepCopies := value, changedAt := now }) fun _ => rfl).removeVersions _
  | write | writeSealed =>
    obtain ⟨_, _, _, _, hv, _, rfl⟩ := writeAs_shape h
    exact si.write hv _ _ _ _ _
  | revert =>
    obtain ⟨_, _, _, _, _, hv, _, rfl⟩ := revert_shape h
    exact si.write hv _ _ _ _ _
  | createFileWithContent =>
    obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
    obtain ⟨_, _, _, _, hv, _, rfl⟩ := writeAs_shape h2
    exact (si.createNode h1).write hv _ _ _ _ _
  | purge => obtain ⟨-, rfl⟩ := purge_ok h; exact si.removeNodes _
  | emptyTrash => rw [emptyTrash_eq h]; exact (si.removeNodes _).removeVersions _
  | softDeleteVersion =>
    obtain ⟨_, _, _, _, _, _, rfl⟩ := softDeleteVersion_shape h
    exact si.of_ids rfl rfl (setVersionDeleted_ids _ _ _)
  | restoreVersion => rw [restoreVersion_shape h]; exact si.of_ids rfl rfl (setVersionDeleted_ids _ _ _)
  | setProperty => exact si.same (setProperty_same h) (setProperty_signatures h)
  | removeProperty => exact si.same (removeProperty_same h) (removeProperty_signatures h)
  | gcBlobs => exact si.same (gcBlobs_same h) (gcBlobs_signatures h)
  | setPreview => exact si.same (setPreview_same h) (setPreview_signatures h)
  | useAsContainerPreview => exact si.same (useAsContainerPreview_same h) (useAsContainerPreview_signatures h)
  | removePreviews => exact si.same (removePreviews_same h) (removePreviews_signatures h)
  | addKey => exact si.same (addKey_same h) (addKey_signatures h)
  | unlock => exact si.same (unlock_same h) (unlock_signatures h)
  | lock => exact si.same (lock_same h) (lock_signatures h)
  | removeKey => exact si.same (removeKey_same h) (removeKey_signatures h)
  | rekey =>
    obtain ⟨g, hg, hn, hv, -, -⟩ := rekey_shape h
    refine si.of_ids (rekey_signatures h) (by rw [hn]) ?_
    rw [hv, List.map_map]; exact List.map_congr_left fun v _ => (hg v).1
  | sealNode =>
    obtain ⟨f, hf, hn⟩ := sealNode_nodes h
    refine si.of_ids (sealNode_signatures h) ?_ (sealNode_versions h)
    rw [hn, List.map_map]; exact List.map_congr_left fun n _ => (hf n).1
  | copy => exact copy_sigInv si h
  | verify => exact verify_ok h ▸ si
  | augmentSignature sid a => rw [augmentSignature_shape h]; exact si.augment sid a.result
  | signVersion =>
    obtain ⟨hid, hsg, ⟨v, hv⟩, g, rfl, hgv, hgs, hgk, rfl⟩ := signVersion_shape h
    refine si.sign hid (by rw [SignerValid, hgs]; exact nonEmpty_signer hsg) ?_ hgk
    intro vid hvid
    rw [hgv] at hvid; cases hvid
    simp only [State.findVersion?] at hv
    exact ⟨v, List.mem_of_find?_eq_some hv, by simpa using List.find?_some hv⟩
  | signContainer =>
    obtain ⟨hid, hsg, g, rfl, hgv, hgs, hgk, rfl⟩ := signContainer_shape h
    exact si.sign hid (by rw [SignerValid, hgs]; exact nonEmpty_signer hsg) (by simp [hgv]) hgk

theorem empty_sigInv (now : Time) (chunkSize : Nat) : SigInv (State.empty now chunkSize) :=
  ⟨by simp [State.empty], by simp [State.empty], by simp [State.empty], by simp [State.empty],
    by simp [State.empty], by simp [State.empty]⟩

theorem reachable_sigInv {s : State} (h : Reachable s) : SigInv s := by
  induction h with
  | empty now chunkSize _ => exact empty_sigInv now chunkSize
  | step _ _ hop ih => exact op_sigInv ih hop

/-- In every container: signature IDs are unique and unlike any node or
version ID, signers are valid, an Ed25519 signature has a public key and a CMS
signature none, and a version's signature belongs to an existing version.
These are the checks of `signaturesValid` but for the payload. -/
theorem reachable_signatures {s : State} (h : Reachable s) :
    let ids := s.signatures.map (·.id)
    ids.eraseDups.length == ids.length ∧
    s.signatures.all (fun g =>
      (s.find? g.id).isNone && !s.versions.any (·.id == g.id) &&
      g.signer.all (fun t => !t.isEmpty && validCreatedBy t) &&
      g.cms.isSome == g.publicKey.isEmpty &&
      g.version.all fun v => s.versions.any (·.id == v)) = true := by
  have si := reachable_sigInv h
  refine ⟨by simp [eraseDups_of_nodup si.ids], ?_⟩
  simp only [List.all_eq_true, Bool.and_eq_true, Bool.not_eq_true', List.any_eq_false, beq_iff_eq]
  intro g hg
  refine ⟨⟨⟨⟨?_, fun v hv => si.notVersion g hg v hv⟩, si.signer g hg⟩, si.key g hg⟩, ?_⟩
  · cases hf : s.find? g.id with
    | none => rfl
    | some m => exact absurd (find?_mem hf).2 (si.notNode g hg m (find?_mem hf).1)
  · cases hv : g.version with
    | none => rfl
    | some vid =>
      obtain ⟨v, hv1, hv2⟩ := si.version g hg vid hv
      simp only [Option.all_some, List.any_eq_true, beq_iff_eq]
      exact ⟨v, hv1, hv2⟩

end Amqhora
