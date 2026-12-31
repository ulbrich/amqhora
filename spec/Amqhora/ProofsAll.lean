/-
Amqhora specification: every invariant at once. `AllInv` bundles the
invariants of the proof files; each file proves that every operation keeps its
own (`op_treeInv`, `op_versionInv`, …), most of them by the frame lemma for
the operations that do not touch what the invariant is about. Here one
induction over `Reachable` gives them all for every container
(`reachable_allInv`), and from them the Boolean checks of `State.wellFormed`.
-/
import Amqhora.ProofsVersionStrings
import Amqhora.ProofsVersionForm
import Amqhora.ProofsEncryption
import Amqhora.ProofsDepth
import Amqhora.ProofsMetadata
import Amqhora.ProofsBuried
import Amqhora.ProofsValues

namespace Amqhora

/-- Every invariant the proofs maintain. -/
structure AllInv (s : State) : Prop where
  nodeIds : NodeIdsUnique s
  noTombstoned : NoTombstonedNodes s
  tree : TreeInv s
  version : VersionInv s
  shape : ShapeInv s
  flags : FlagsInv s
  blob : BlobInv s
  depth : DepthInv s
  preview : PreviewInv s
  sig : SigInv s
  enc : EncInv s
  dataKey : DataKeyInv s
  vstr : VStrInv s
  vform : VFormInv s
  props : PropInv s
  ext : ExtInv s
  value : ValueInv s
  buried : BuriedInv s
  chunk : validChunkSize s.chunkSize = true

theorem AllInv.treeVersion {s : State} (i : AllInv s) : TreeInv s ∧ VersionInv s := ⟨i.tree, i.version⟩

theorem AllInv.empty (now : Time) (chunkSize : Nat) (hc : validChunkSize chunkSize = true) :
    AllInv (State.empty now chunkSize) where
  nodeIds := empty_nodeIdsUnique now chunkSize
  noTombstoned := empty_noTombstonedNodes now chunkSize
  tree := empty_treeInv now chunkSize
  version := empty_versionInv now chunkSize
  shape := empty_shapeInv now chunkSize
  flags := empty_flagsInv now chunkSize
  blob := empty_blobInv now chunkSize
  depth := empty_depthInv now chunkSize
  preview := empty_previewInv now chunkSize
  sig := empty_sigInv now chunkSize
  enc := empty_encInv now chunkSize
  dataKey := .inl rfl
  vstr := empty_vstrInv now chunkSize
  vform := empty_vformInv now chunkSize
  props := empty_propInv now chunkSize
  ext := empty_extInv now chunkSize
  value := empty_valueInv now chunkSize
  buried := empty_buriedInv now chunkSize
  chunk := hc

/-- Every operation keeps every invariant. -/
theorem AllInv.step {op : Op} {s s' : State} (i : AllInv s) (h : op.apply s = .ok s') : AllInv s' where
  nodeIds := ids_stay_unique i.nodeIds h
  noTombstoned := hard_deleted_never_return i.noTombstoned h
  tree := op_treeInv i.tree h
  version := op_versionInv i.tree i.version h
  shape := op_shapeInv i.version i.shape h
  flags := op_flagsInv i.tree i.flags h
  blob := op_blobInv i.blob h
  depth := op_depthInv i.tree i.depth h
  preview := op_previewInv i.tree i.preview h
  sig := op_sigInv i.sig h
  enc := op_encInv i.tree i.version i.preview i.enc h
  dataKey := op_dataKeyInv i.dataKey h
  vstr := op_vstrInv i.version i.vstr h
  vform := op_vformInv i.version i.shape (op_versionInv i.tree i.version h) i.vform h
  props := op_propInv i.props h
  ext := op_extInv i.ext h
  value := op_valueInv i.value i.enc h
  buried := op_buriedInv i.buried (IdsApart.of i.version i.sig i.enc) h
  chunk := (op_chunkSize h).symm ▸ i.chunk

/-- Every container that operations produce from a new one has every invariant. -/
theorem reachable_allInv {s : State} (h : Reachable s) : AllInv s := by
  induction h with
  | empty now chunkSize hc => exact AllInv.empty now chunkSize hc
  | step _ _ hop ih => exact ih.step hop

/-! ### The Boolean checks of `State.wellFormed` -/

/-- Node IDs are unique in every container. -/
theorem reachable_nodeIdsUnique {s : State} (h : Reachable s) : NodeIdsUnique s := (reachable_allInv h).nodeIds

/-- No node carries a tombstoned ID in any container. -/
theorem reachable_noTombstonedNodes {s : State} (h : Reachable s) : NoTombstonedNodes s :=
  (reachable_allInv h).noTombstoned

/-- The chunk size is valid in every container (`validChunkSize`). -/
theorem reachable_validChunkSize {s : State} (h : Reachable s) : validChunkSize s.chunkSize = true :=
  (reachable_allInv h).chunk

/-- A non-deletable node survives every single operation, in every container.
(A sequence may first make it deletable.) -/
theorem reachable_non_deletable_survives {op : Op} {s s' : State} (hr : Reachable s) {n : Node}
    (hn : n ∈ s.nodes) (hd : n.isDeletable = false) (h : op.apply s = .ok s') :
    ∃ n' ∈ s'.nodes, n'.id = n.id :=
  non_deletable_survives ((reachable_allInv hr).nodeIds) hn hd h

/-- In every container: exactly one root, valid parents, no cycles, unique
names among the siblings not soft-deleted, valid names: the tree checks of
`State.wellFormed`. -/
theorem reachable_tree_wellFormed {s : State} (h : Reachable s) :
    s.onlyRoot = true ∧ s.parentsValid = true ∧ s.acyclic = true ∧ s.namesUnique = true ∧
      s.namesValid = true :=
  have inv := (reachable_allInv h).tree
  ⟨inv.onlyRoot, inv.parentsValid, inv.acyclic, inv.namesUnique, inv.namesValid⟩

/-- In every container: unique node and version IDs, no version with the ID of
a hard-deleted node or version, versions only of existing files, and valid
heads: these checks of `State.wellFormed` hold. -/
theorem reachable_versions_wellFormed {s : State} (h : Reachable s) :
    s.idsUnique = true ∧ s.noTombstonedVersions = true ∧ s.headsValid = true ∧
      s.versions.all (fun v => (s.find? v.node).any (·.kind == .file)) = true :=
  have ⟨inv, vinv⟩ := (reachable_allInv h).treeVersion
  ⟨vinv.idsUnique, vinv.noTombstonedVersions, vinv.headsValid, vinv.versionsOnFiles inv⟩

/-- In every container: version parents are versions of the same file (the
parent check of `versionsValid`), parent chains have no cycles, media types,
comments and authors are valid (those checks of `versionsValid`), and
`flagsValid` holds. -/
theorem reachable_parents_wellFormed {s : State} (h : Reachable s) :
    s.versions.all (fun v => match v.parent with
      | none => true
      | some p => (s.findVersion? p).any (·.node == v.node)) = true ∧
    (∃ r : Id → Nat, ∀ v ∈ s.versions, ∀ p, v.parent = some p → r p < r v.id) ∧
    s.versions.all (fun v => v.comment.all (fun c => !c.isEmpty && validComment c) &&
      v.createdBy.all (fun c => !c.isEmpty && validCreatedBy c) && validMediaType v.mediaType) = true ∧
    s.flagsValid = true := by
  have vinv := (reachable_allInv h).version
  obtain ⟨⟨r, hr⟩, hf⟩ := (reachable_allInv h).shape
  have fi := (reachable_allInv h).flags
  refine ⟨?_, ⟨r, fun v hv p hp => (hr v hv p hp).elim fun w hw => hw.2.2.2⟩, ?_, ?_⟩
  · simp only [List.all_eq_true]
    intro v hv
    cases hp : v.parent with
    | none => rfl
    | some p =>
      obtain ⟨w, hw, rfl, hwn, -⟩ := hr v hv p hp
      simp [vinv.findVersion hw, hwn]
  · simp only [List.all_eq_true, Bool.and_eq_true]
    intro v hv
    obtain ⟨a, b, c⟩ := hf v hv
    exact ⟨⟨b, c⟩, a⟩
  · simp only [State.flagsValid, List.all_eq_true, Bool.or_eq_true, beq_iff_eq, Bool.and_eq_true]
    intro n hn
    exact fi n hn

/-- In every container every version's blob exists (that check of
`versionsValid`) and every blob is split into chunks of the chunk size (that
check of `blobsValid`). -/
theorem reachable_blobs_wellFormed {s : State} (h : Reachable s) :
    s.versions.all (fun v => s.blobs.any (·.hash == v.blob)) = true ∧
    s.blobs.all (fun b => b.chunks == chunkSizes s.chunkSize b.size) = true := by
  have bi := (reachable_allInv h).blob
  refine ⟨?_, ?_⟩
  · simp only [List.all_eq_true, List.any_eq_true, beq_iff_eq]
    exact bi.found
  · simp only [List.all_eq_true, beq_iff_eq]
    exact bi.chunks

/-- In every container every version string is valid (`validVersionString`),
at most 255 bytes, has an odd number of parts and descends from its parent's
(`descendsFrom`): those checks of `versionsValid`. -/
theorem reachable_versionStrings_wellFormed {s : State} (h : Reachable s) :
    s.versions.all (fun v => validVersionString v.version && v.version.utf8ByteSize ≤ maxVersionBytes &&
      (v.version.splitOn ".").length % 2 == 1 &&
      State.descendsFrom ((v.parent.bind s.findVersion?).map (·.version)) v.version) = true := by
  have vi := (reachable_allInv h).vform
  simp only [List.all_eq_true, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq]
  intro v hv
  obtain ⟨h1, h2, h3⟩ := vi.form v hv
  refine ⟨⟨⟨h1, h2⟩, h3⟩, ?_⟩
  cases hp : v.parent with
  | none => rfl
  | some p =>
    cases hf : s.findVersion? p with
    | none => simp [hf, State.descendsFrom]
    | some w =>
      have hid : w.id = p := by simpa using List.find?_some hf
      simpa [hf] using vi.desc v hv w (List.mem_of_find?_eq_some hf) (by rw [hp, hid])

/-- In every container no node is deeper than `maxDepth`: the depth check of
`State.wellFormed`. -/
theorem reachable_depthValid {s : State} (h : Reachable s) : s.depthValid = true := by
  simp only [State.depthValid, List.all_eq_true, decide_eq_true_eq]
  exact (reachable_allInv h).depth

/-- In every container previews belong to existing nodes, one per node and
size, with valid sizes and media types: `previewsValid`. -/
theorem reachable_previewsValid {s : State} (h : Reachable s) : s.previewsValid = true :=
  (reachable_allInv h).preview.previewsValid

/-- In every container: signature IDs are unique and unlike any node or
version ID, signers are valid, an Ed25519 signature has a public key and one
of scheme `cms` none, and a version's signature belongs to an existing version.
These are the checks of `signaturesValid` but for the payload. -/
theorem reachable_signatures {s : State} (h : Reachable s) :
    let ids := s.signatures.map (·.id)
    ids.eraseDups.length == ids.length ∧
    s.signatures.all (fun g =>
      (s.find? g.id).isNone && !s.versions.any (·.id == g.id) &&
      g.signer.all (fun t => !t.isEmpty && validCreatedBy t) &&
      g.cms == g.publicKey.isEmpty &&
      g.version.all fun v => s.versions.any (·.id == v)) = true := by
  have si := (reachable_allInv h).sig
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

/-- In every container: wrapping IDs are unique and unlike any node, version
or signature ID, secrets and labels are valid, nothing is sealed or unlocked
without a key, the root's name is never sealed, and a node with sealed
content has only sealed previews. These are the checks of `encryptionValid`
but for the data key's length (`reachable_dataKey`) and the sealed flags of versions and their
blobs. -/
theorem reachable_encryption {s : State} (h : Reachable s) :
    let ids := s.keys.map (·.id)
    let sealedAny := s.nodes.any (·.nameSealed) || s.versions.any (·.sealed) ||
      s.blobs.any (·.sealed) || s.previews.any (·.sealed)
    ids.eraseDups.length == ids.length &&
    s.keys.all (fun w =>
      w.secret.valid && w.label.all (fun t => !t.isEmpty && validCreatedBy t) &&
      (s.find? w.id).isNone && !s.versions.any (·.id == w.id) && !s.signatures.any (·.id == w.id)) &&
    (!sealedAny || !s.keys.isEmpty) &&
    (!s.unlocked || !s.keys.isEmpty) &&
    s.nodes.all (fun n => n.kind != .root || !n.nameSealed) &&
    s.previews.all (fun p => p.sealed || !s.versions.any (fun v => v.node == p.node && v.sealed)) = true := by
  have ei := (reachable_allInv h).enc
  have hids : (s.keys.map (·.id)).eraseDups.length == (s.keys.map (·.id)).length := by
    simp [eraseDups_of_nodup ei.ids]
  have hkeys : s.keys.all (fun w =>
      w.secret.valid && w.label.all (fun t => !t.isEmpty && validCreatedBy t) &&
      (s.find? w.id).isNone && !s.versions.any (·.id == w.id) && !s.signatures.any (·.id == w.id)) = true := by
    simp only [List.all_eq_true, Bool.and_eq_true, Bool.not_eq_true', List.any_eq_false, beq_iff_eq]
    intro w hw
    refine ⟨⟨⟨⟨(ei.valid w hw).1, (ei.valid w hw).2⟩, ?_⟩, ei.notVersion w hw⟩, ei.notSig w hw⟩
    cases hf : s.find? w.id with
    | none => rfl
    | some m => exact absurd (find?_mem hf).2 (ei.notNode w hw m (find?_mem hf).1)
  have hkl : ∀ P : Bool, (s.keys = [] → P = false) → (!P || !s.keys.isEmpty) = true := by
    intro P hP
    cases hk : s.keys with
    | nil => simp [hP hk]
    | cons _ _ => simp
  have hsealed := hkl (s.nodes.any (·.nameSealed) || s.versions.any (·.sealed) ||
      s.blobs.any (·.sealed) || s.previews.any (·.sealed)) (fun he => by
    have kl := ei.keyless he
    simp only [Bool.or_eq_false_iff, List.any_eq_false, Bool.not_eq_true]
    exact ⟨⟨⟨kl.nodes, kl.versions⟩, kl.blobs⟩, kl.previews⟩)
  have hunl := hkl s.unlocked (fun he => (ei.keyless he).unlocked)
  have hroot : s.nodes.all (fun n => n.kind != .root || !n.nameSealed) = true := by
    simp only [List.all_eq_true, Bool.or_eq_true, bne_iff_ne, ne_eq, Bool.not_eq_true']
    intro n hn
    by_cases hr : n.kind = .root
    · exact .inr (ei.root n hn hr)
    · exact .inl hr
  have hprev : s.previews.all (fun p => p.sealed || !s.versions.any (fun v => v.node == p.node && v.sealed)) =
      true := by
    simp only [List.all_eq_true, Bool.or_eq_true, Bool.not_eq_true', List.any_eq_false, Bool.and_eq_true,
      beq_iff_eq, not_and, Bool.not_eq_true]
    intro p hp
    cases hps : p.sealed
    · exact .inr fun v hv hvn => ei.previews p hp hps v hv hvn
    · exact .inl rfl
  simp only [hids, hkeys, hsealed, hunl, hroot, hprev, Bool.and_self]
  decide

/-- In every container with a key the data key has 32 bytes: that check of
`encryptionValid`. -/
theorem reachable_dataKey {s : State} (h : Reachable s) : (s.keys.isEmpty || s.dataKey.length == 32) = true := by
  rcases (reachable_allInv h).dataKey with hk | hk <;> simp [hk]

/-- In every container version strings are unique per file, also against the
strings of hard-deleted versions: that check of `versionsValid`. -/
theorem reachable_versionStrings_unique {s : State} (h : Reachable s) :
    s.versions.all (fun v => ((s.usedVersions v.node).filter (· == v.version)).length == 1) = true := by
  have vi := (reachable_allInv h).vstr
  simp only [List.all_eq_true, beq_iff_eq]
  intro v hv
  have hmem : v.version ∈ s.usedVersions v.node := by
    simp only [State.usedVersions, State.versionsOf, List.mem_append, List.mem_map, List.mem_filter, beq_iff_eq]
    exact .inl ⟨v, ⟨hv, rfl⟩, rfl⟩
  refine length_eq_one_of_all_eq ((vi.unique v.node).sublist List.filter_sublist)
    (List.mem_filter.2 ⟨hmem, by simp⟩) ?_
  intro x hx
  simpa using (List.mem_filter.1 hx).2

/-- The container's properties are valid in every container (`propertiesValid`). -/
theorem reachable_propertiesValid {s : State} (h : Reachable s) : s.propertiesValid = true :=
  (reachable_allInv h).props.valid_bool

/-- The register of extension tables is valid in every container (`extensionsValid`). -/
theorem reachable_extensionsValid {s : State} (h : Reachable s) : s.extensionsValid = true :=
  (reachable_allInv h).ext.valid_bool

/-- The sealed values in extension tables are valid in every container (`valuesValid`). -/
theorem reachable_valuesValid {s : State} (h : Reachable s) : s.valuesValid = true :=
  (reachable_allInv h).value.valid_bool

/-- In every container a stored sealed value opens at its place, however often
the data key changed since: `openValue` gives its plain text once unlocked. -/
theorem reachable_values_open {s : State} (h : Reachable s) {v : SealedValue} (hv : v ∈ s.values)
    (hu : s.unlocked = true) : openValue v.place (some v) s = .ok v.plain := by
  have vi := (reachable_allInv h).value
  have ht : validTableName v.place.table = true := vi.table v hv
  have hk : s.keys.isEmpty = false := by
    cases hk : s.keys with
    | nil => rw [vi.keyless hk] at hv; simp at hv
    | cons _ _ => rfl
  simp only [openValue, runChecks_ok_iff]
  refine ⟨?_, rfl⟩
  simp [requireKey, ht, hk, hu, SealedValue.opensAt, vi.key v hv]

end Amqhora
