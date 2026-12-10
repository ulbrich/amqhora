/-
Amqhora specification: proofs about the tree, its content and versions.

Proven for every operation (each keeps the property), and with `Reachable`
at the end for every container that operations can produce from a new one:

* `tombstones_grow`: hard deletes are never undone; tombstones only grow.
* `hard_deleted_never_return`: no node ever carries the ID of a hard-deleted
  node (`reachable_noTombstonedNodes`). Version tombstones are checked by the
  generator.
* `ids_stay_unique`: node IDs stay unique (`reachable_nodeIdsUnique`).
* `non_deletable_survives`: a node that is not deletable is never removed.
* `softDelete_needs_deletable_subtree`: a soft delete succeeds only if
  everything it hides is deletable.
* `versions_kept`: a version never disappears without a tombstone, and its
  description never changes. That sealing keeps its plain content is in
  `ProofsContent.lean`.
* `content_frozen`: `write`, `setHead` and `revert` fail on a file that is not
  writable. (A deletable read-only file can still be purged as a whole.)
* `createFileWithContent_ok_iff`, `createFileWithContent_error_iff`: creating
  a file with content succeeds exactly when `createNode` and then `writeAs`
  do, and otherwise fails with the first one's error; `_ok` and `_head`: it
  adds just the new file, whose head is the new version.
* `setProperty_ok`, `removeProperty_ok`: the app-property operations change
  nothing but the properties (`KeepsContent`), so every theorem above holds
  for them too.

`Reachable` starts from a new container with a valid chunk size. More
theorems build on this file: `ProofsTree.lean` (a single root, valid parents,
no cycles, unique and valid names), `ProofsVersions.lean` (unique IDs,
versions of existing files, heads, the chunk size) and `ProofsContent.lean`
(sealing keeps plain content); those tie their propositions to the Boolean
checks of `State.wellFormed`. What is still checked only by the test
generator is listed in spec/README.md.
-/
import Amqhora.Ops

namespace Amqhora

/-! ### Propositions -/

/-- Node IDs are unique. (`State.idsUnique` also covers versions; that part is
checked by the generator.) -/
def NodeIdsUnique (s : State) : Prop := (s.nodes.map (·.id)).Nodup

def NoTombstonedNodes (s : State) : Prop := ∀ n ∈ s.nodes, n.id ∉ s.tombstones

/-- Unfold an operation's `do` block: one goal per path, failing paths closed. -/
macro "op_cases" h:ident : tactic => `(tactic| (
  simp only [throw, throwThe, MonadExceptOf.throw, bind, Except.bind, pure, Except.pure,
    Functor.map, Except.map] at $h:ident
  repeat' split at $h:ident
  all_goals simp_all))

/-! ### Versions keep their content -/

/-- What never changes about a version: everything but its parent (pruning
moves it up), `deletedAt` (the version trash), and its blob's hash and
`sealed`, which change when the same content is sealed (`sealNode`, `rekey`). -/
def Version.content (v : Version) :=
  (v.id, v.node, v.version, v.mediaType, v.comment, v.createdBy, v.createdAt)

/-- Every version is still there with the same content, or has left a
tombstone; version tombstones only grow. -/
def VersionsKept (s s' : State) : Prop :=
  (∀ v ∈ s.versions,
    (∃ v' ∈ s'.versions, v'.content = v.content) ∨ v.id ∈ s'.versionTombstones.map (·.id)) ∧
  ∀ t ∈ s.versionTombstones, t ∈ s'.versionTombstones

theorem VersionsKept.refl (s : State) : VersionsKept s s :=
  ⟨fun v hv => .inl ⟨v, hv, rfl⟩, fun _ ht => ht⟩

theorem VersionsKept.trans {s s1 s' : State} (h1 : VersionsKept s s1) (h2 : VersionsKept s1 s') :
    VersionsKept s s' := by
  refine ⟨fun v hv => ?_, fun t ht => h2.2 t (h1.2 t ht)⟩
  rcases h1.1 v hv with ⟨v1, hv1, hc⟩ | ht
  · rcases h2.1 v1 hv1 with ⟨v', hv', hc'⟩ | ht'
    · exact .inl ⟨v', hv', hc'.trans hc⟩
    · have : v1.id = v.id := congrArg Prod.fst hc
      exact .inr (this ▸ ht')
  · obtain ⟨t, ht, heq⟩ := List.mem_map.1 ht
    exact .inr (List.mem_map.2 ⟨t, h2.2 t ht, heq⟩)

/-- Keeping every version as it is, and every tombstone, keeps the versions. -/
theorem VersionsKept.of_subset {s s' : State} (hv : ∀ v ∈ s.versions, v ∈ s'.versions)
    (ht : s'.versionTombstones = s.versionTombstones) : VersionsKept s s' :=
  ⟨fun v h => .inl ⟨v, hv v h, rfl⟩, fun _ h => ht ▸ h⟩

/-- Changing versions only in what `content` leaves out keeps them. -/
theorem VersionsKept.of_map {s s' : State} (f : Version → Version) (hf : ∀ v, (f v).content = v.content)
    (hv : s'.versions = s.versions.map f) (ht : s'.versionTombstones = s.versionTombstones) :
    VersionsKept s s' :=
  ⟨fun v h => .inl ⟨f v, hv ▸ List.mem_map_of_mem h, hf v⟩, fun _ h => ht ▸ h⟩

theorem removeVersions_kept (s : State) (ids : List Id) : VersionsKept s (s.removeVersions ids) := by
  refine ⟨fun v hv => ?_, fun t ht => List.mem_append_left _ ht⟩
  cases hc : ids.contains v.id
  · refine .inl ⟨{ v with parent := s.survivingParent ids s.versions.length v.parent }, ?_, rfl⟩
    exact List.mem_map.2 ⟨v, List.mem_filter.2 ⟨hv, by simpa using hc⟩, rfl⟩
  · refine .inr (List.mem_map.2 ⟨v.tombstone, List.mem_append_right _ ?_, rfl⟩)
    exact List.mem_map.2 ⟨v, List.mem_filter.2 ⟨hv, hc⟩, rfl⟩

theorem removeNodes_kept (s : State) (ids : List Id) : VersionsKept s (s.removeNodes ids) := by
  refine ⟨fun v hv => ?_, fun t ht => List.mem_append_left _ ht⟩
  cases hc : ids.contains v.node
  · exact .inl ⟨v, List.mem_filter.2 ⟨hv, by simpa using hc⟩, rfl⟩
  · refine .inr (List.mem_map.2 ⟨v.tombstone, List.mem_append_right _ ?_, rfl⟩)
    exact List.mem_map.2 ⟨v, List.mem_filter.2 ⟨hv, hc⟩, rfl⟩

theorem setVersionDeleted_kept (s : State) (version : Id) (d : Option Time) :
    VersionsKept s (s.setVersionDeleted version d) := by
  refine ⟨fun v hv => .inl ?_, fun _ ht => ht⟩
  by_cases h : v.id = version
  · exact ⟨{ v with deletedAt := d }, List.mem_map.2 ⟨v, hv, by simp [h]⟩, rfl⟩
  · exact ⟨v, List.mem_map.2 ⟨v, hv, by simp [h]⟩, rfl⟩

/-- Close `Modifies s s'` from a hypothesis `h : … = s'` whose nodes are
`s.modify id f`. -/
macro "modifies_from" h:ident : tactic => `(tactic| (
  subst $h:ident
  refine ⟨_, _, ?_, rfl, rfl, ?_⟩
  · intro _; rfl
  · exact VersionsKept.of_subset (by intro v hv; simp [State.modify, addVersion, hv]) rfl))

/-! ### What each successful operation does -/

/-- Shorthand for the shape of a successful operation that changes one node
and keeps the content of every version (it may add some and prune some). -/
def Modifies (s s' : State) : Prop :=
  ∃ id f, (∀ m, (f m).id = m.id) ∧ s'.nodes = (s.modify id f).nodes ∧
    s'.tombstones = s.tombstones ∧ VersionsKept s s'

/-- Pruning after changing one node still changes just that node. -/
theorem Modifies.removeVersions {s s1 : State} {ids : List Id} (h : Modifies s s1) :
    Modifies s (s1.removeVersions ids) := by
  obtain ⟨id, f, hf, hn, ht, hv⟩ := h
  exact ⟨id, f, hf, hn, ht, hv.trans (removeVersions_kept s1 ids)⟩

/-- `modifies_from` for an operation that prunes afterwards: `h : prune file … = s'`. -/
macro "pruned_from" h:ident : tactic => `(tactic| (
  subst $h:ident
  refine Modifies.removeVersions (ids := State.pruned _ _) ?_
  refine ⟨_, _, ?_, rfl, rfl, ?_⟩
  · intro _; rfl
  · exact VersionsKept.of_subset (by intro v hv; simp [State.modify, addVersion, hv]) rfl))

theorem createNode_ok {kind id parent name sealed now s s'}
    (h : createNode kind id parent name sealed now s = .ok s') :
    s.find? id = none ∧ s.tombstones.contains id = false ∧
    s' = { s with nodes := s.nodes ++ [{ Node.new kind id (some parent) name now with nameSealed := sealed }] } := by
  simp only [createNode, State.idUsed, State.idBuried, requireKey] at h
  op_cases h
  all_goals (cases h2 : s.find? id <;> simp_all)

theorem rename_ok {id name now s s'} (h : rename id name now s = .ok s') :
    s' = s ∨ Modifies s s' := by
  simp only [rename] at h
  op_cases h
  all_goals first
    | exact .inl h.symm
    | exact .inr (by modifies_from h)

theorem move_ok {id parent now s s'} (h : move id parent now s = .ok s') :
    s' = s ∨ Modifies s s' := by
  simp only [move] at h
  op_cases h
  all_goals first
    | exact .inl h.symm
    | exact .inr (by modifies_from h)

theorem softDelete_ok {id now s s'} (h : softDelete id now s = .ok s') :
    (s.subtree id).all (·.isDeletable) ∧ Modifies s s' := by
  simp only [softDelete] at h
  op_cases h
  all_goals modifies_from h

theorem restore_ok {id newName now s s'} (h : restore id newName now s = .ok s') :
    Modifies s s' := by
  simp only [restore] at h
  op_cases h
  all_goals modifies_from h

theorem setDeletable_ok {id value now s s'} (h : setDeletable id value now s = .ok s') :
    s' = s ∨ Modifies s s' := by
  simp only [setDeletable] at h
  op_cases h
  all_goals first
    | exact .inl h.symm
    | exact .inr (by modifies_from h)

theorem setWritable_ok {id value now s s'} (h : setWritable id value now s = .ok s') :
    s' = s ∨ Modifies s s' := by
  simp only [setWritable] at h
  op_cases h
  all_goals first
    | exact .inl h.symm
    | exact .inr (by modifies_from h)

theorem purge_ok {id s s'} (h : purge id s = .ok s') :
    (s.subtree id).all (·.isDeletable) ∧ s' = s.removeNodes ((s.subtree id).map (·.id)) := by
  simp only [purge] at h
  op_cases h

theorem writeAs_ok {sealed file vid content mediaType comment createdBy now s s'}
    (h : writeAs sealed file vid content mediaType comment createdBy now s = .ok s') : Modifies s s' := by
  simp only [writeAs, fileNode, checkWritable, checkVersionLength, requireKey] at h
  op_cases h
  all_goals pruned_from h

theorem write_ok {file vid content mediaType comment createdBy now s s'}
    (h : write file vid content mediaType comment createdBy now s = .ok s') : Modifies s s' :=
  writeAs_ok h

theorem revert_ok {file version vid comment createdBy now s s'}
    (h : revert file version vid comment createdBy now s = .ok s') : Modifies s s' := by
  simp only [revert, fileNode, versionOf, checkWritable, checkVersionLength] at h
  op_cases h
  all_goals pruned_from h

/-- `writeAs` changes the file it writes and no other node. -/
theorem writeAs_modifies {sealed file vid content mediaType comment createdBy now s s'}
    (h : writeAs sealed file vid content mediaType comment createdBy now s = .ok s') :
    ∃ f : Node → Node, (∀ m, (f m).id = m.id) ∧ s'.nodes = (s.modify file f).nodes ∧
      s'.tombstones = s.tombstones ∧ VersionsKept s s' := by
  simp only [writeAs, fileNode, checkWritable, checkVersionLength, requireKey, prune] at h
  op_cases h
  all_goals
    subst h
    refine ⟨_, ?_, rfl, rfl, ?_⟩
    · intro _; rfl
    · refine VersionsKept.trans ?_ (removeVersions_kept _ _)
      exact VersionsKept.of_subset (by intro v hv; simp [State.modify, addVersion, hv]) rfl

/-- `createFileWithContent` is `createNode` of a file, then `writeAs` on it. -/
theorem createFileWithContent_eq (id parent : Id) (name : String) (nameSealed : Bool) (vid : Id)
    (content mediaType : String) (comment createdBy : Option String) (sealed : Bool) (now : Time)
    (s : State) :
    createFileWithContent id parent name nameSealed vid content mediaType comment createdBy sealed now s =
      (createNode .file id parent name nameSealed now s).bind
        (writeAs sealed id vid content mediaType comment createdBy now) := rfl

/-- Without sealing, it is `createFile`, then `write`. -/
theorem createFileWithContent_plain (id parent : Id) (name : String) (vid : Id)
    (content mediaType : String) (comment createdBy : Option String) (now : Time) (s : State) :
    createFileWithContent id parent name false vid content mediaType comment createdBy false now s =
      (createFile id parent name now s).bind (write id vid content mediaType comment createdBy now) := rfl

/-- It succeeds exactly when `createNode` succeeds and `writeAs` succeeds on its result. -/
theorem createFileWithContent_ok_iff {id parent name nameSealed vid content mediaType comment createdBy
    sealed now s s'} :
    createFileWithContent id parent name nameSealed vid content mediaType comment createdBy sealed now s =
        .ok s' ↔
      ∃ s1, createNode .file id parent name nameSealed now s = .ok s1 ∧
        writeAs sealed id vid content mediaType comment createdBy now s1 = .ok s' := by
  rw [createFileWithContent_eq]
  cases createNode .file id parent name nameSealed now s <;> simp [Except.bind]

/-- It fails with the error of `createNode`, or else with that of `writeAs`:
the create checks come first. A failed operation returns no state, so nothing
changes. -/
theorem createFileWithContent_error_iff {id parent name nameSealed vid content mediaType comment createdBy
    sealed now s e} :
    createFileWithContent id parent name nameSealed vid content mediaType comment createdBy sealed now s =
        .error e ↔
      createNode .file id parent name nameSealed now s = .error e ∨
        ∃ s1, createNode .file id parent name nameSealed now s = .ok s1 ∧
          writeAs sealed id vid content mediaType comment createdBy now s1 = .error e := by
  rw [createFileWithContent_eq]
  cases createNode .file id parent name nameSealed now s <;> simp [Except.bind]

/-- Changing a node appended with a fresh ID changes only that node. -/
theorem modify_append_fresh {s : State} {n : Node} {f : Node → Node} (hf : s.find? n.id = none) :
    (({ s with nodes := s.nodes ++ [n] } : State).modify n.id f).nodes =
      s.nodes ++ [{ f n with changeCount := bumpChangeCount n.changeCount }] := by
  simp only [State.find?, List.find?_eq_none] at hf
  simp only [State.modify, List.map_append, List.map_cons, List.map_nil, beq_self_eq_true, ite_true]
  congr 1
  conv => rhs; rw [← List.map_id s.nodes]
  apply List.map_congr_left
  intro m hm
  simp [hf m hm]

/-- On success the container has one node more, the new file, and keeps every
other node, every tombstone and the content of every version. -/
theorem createFileWithContent_ok {id parent name nameSealed vid content mediaType comment createdBy
    sealed now s s'}
    (h : createFileWithContent id parent name nameSealed vid content mediaType comment createdBy sealed now s =
      .ok s') :
    ∃ n : Node, n.id = id ∧ s.find? id = none ∧ id ∉ s.tombstones ∧ s'.nodes = s.nodes ++ [n] ∧
      s'.tombstones = s.tombstones ∧ VersionsKept s s' := by
  obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
  obtain ⟨hf, ht, rfl⟩ := createNode_ok h1
  obtain ⟨f, hid, hn, ht', hv⟩ := writeAs_modifies h2
  let n : Node := { Node.new .file id (some parent) name now with nameSealed }
  have hnid : n.id = id := rfl
  refine ⟨{ f n with changeCount := bumpChangeCount n.changeCount }, by simp [hid, hnid], hf,
    by simpa using ht, ?_, ht', ?_⟩
  · exact hn.trans (modify_append_fresh (n := n) hf)
  · exact (VersionsKept.of_subset (fun _ hv => hv) rfl).trans hv

/-- After `writeAs`, the new version is the file's head. -/
theorem writeAs_head {sealed file vid content mediaType comment createdBy now s s'}
    (h : writeAs sealed file vid content mediaType comment createdBy now s = .ok s') {n : Node}
    (hn : n ∈ s.nodes) (hid : n.id = file) : ∃ n' ∈ s'.nodes, n'.id = file ∧ n'.head = some vid := by
  simp only [writeAs, fileNode, checkWritable, checkVersionLength, requireKey, prune] at h
  op_cases h
  all_goals
    subst h
    exact ⟨_, List.mem_map.2 ⟨n, hn, rfl⟩, by simp [hid], by simp [hid]⟩

/-- On success the new file's head is the new version. -/
theorem createFileWithContent_head {id parent name nameSealed vid content mediaType comment createdBy
    sealed now s s'}
    (h : createFileWithContent id parent name nameSealed vid content mediaType comment createdBy sealed now s =
      .ok s') : ∃ n ∈ s'.nodes, n.id = id ∧ n.head = some vid := by
  obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
  obtain ⟨_, _, rfl⟩ := createNode_ok h1
  exact writeAs_head h2 (List.mem_append_right _ (List.mem_singleton_self _)) rfl

/-- Operations that leave the nodes alone: app properties, the version trash,
removing unused content, previews. -/
def KeepsNodes (s s' : State) : Prop :=
  s'.nodes = s.nodes ∧ s'.tombstones = s.tombstones ∧ VersionsKept s s'

theorem KeepsNodes.removeVersions (s : State) (ids : List Id) : KeepsNodes s (s.removeVersions ids) :=
  ⟨rfl, rfl, removeVersions_kept s ids⟩

theorem setProperty_ok {key value s s'} (h : setProperty key value s = .ok s') :
    KeepsNodes s s' := by
  simp only [setProperty] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, VersionsKept.refl _⟩)

theorem removeProperty_ok {key s s'} (h : removeProperty key s = .ok s') : KeepsNodes s s' := by
  simp only [removeProperty] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, VersionsKept.refl _⟩)

theorem softDeleteVersion_ok {file version now s s'} (h : softDeleteVersion file version now s = .ok s') :
    KeepsNodes s s' := by
  simp only [softDeleteVersion, fileNode, versionOf, checkWritable] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, setVersionDeleted_kept _ _ _⟩)

theorem restoreVersion_ok {file version s s'} (h : restoreVersion file version s = .ok s') :
    KeepsNodes s s' := by
  simp only [restoreVersion, fileNode, versionOf, checkWritable] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, setVersionDeleted_kept _ _ _⟩)

theorem gcBlobs_ok {s s'} (h : gcBlobs s = .ok s') : KeepsNodes s s' := by
  simp only [gcBlobs, pure, Except.pure, Except.ok.injEq] at h
  subst h
  exact ⟨rfl, rfl, VersionsKept.refl _⟩

theorem setPreview_ok {node image maxPx now s s'} (h : setPreview node image maxPx now s = .ok s') :
    KeepsNodes s s' := by
  simp only [setPreview] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, VersionsKept.refl _⟩)

theorem useAsContainerPreview_ok {node now s s'} (h : useAsContainerPreview node now s = .ok s') :
    KeepsNodes s s' := by
  simp only [useAsContainerPreview] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, VersionsKept.refl _⟩)

theorem removePreviews_ok {node s s'} (h : removePreviews node s = .ok s') : KeepsNodes s s' := by
  simp only [removePreviews] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, VersionsKept.refl _⟩)

theorem signVersion_ok {file version sid signer publicKey now s s'}
    (h : signVersion file version sid signer publicKey now s = .ok s') : KeepsNodes s s' := by
  simp only [signVersion, fileNode, versionOf] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, VersionsKept.refl _⟩)

theorem signContainer_ok {sid signer publicKey now s s'}
    (h : signContainer sid signer publicKey now s = .ok s') : KeepsNodes s s' := by
  simp only [signContainer] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, VersionsKept.refl _⟩)

theorem verify_ok {sid o s s'} (h : verify sid o s = .ok s') : s' = s := by
  simp only [verify] at h
  op_cases h

theorem augmentSignature_shape {sid a s s'} (h : augmentSignature sid a s = .ok s') :
    s' = { s with signatures := s.signatures.map (·.augmented sid a.result) } := by
  simp only [augmentSignature] at h
  op_cases h
  all_goals (subst h; rfl)

theorem augmentSignature_ok {sid a s s'} (h : augmentSignature sid a s = .ok s') : KeepsNodes s s' := by
  rw [augmentSignature_shape h]; exact ⟨rfl, rfl, VersionsKept.refl _⟩

theorem Signature.augmented_fields (sid : Id) (r : Cms) (g : Signature) :
    (g.augmented sid r).id = g.id ∧ (g.augmented sid r).version = g.version ∧
      (g.augmented sid r).signer = g.signer ∧ (g.augmented sid r).publicKey = g.publicKey ∧
      (g.augmented sid r).cms.isSome = g.cms.isSome := by
  unfold Signature.augmented; split
  · rename_i hc; simp only [Bool.and_eq_true] at hc; simp [hc.2]
  · exact ⟨rfl, rfl, rfl, rfl, rfl⟩

/-- Ed25519 verification never fails with `CORRUPT` or `UNSUPPORTED_VERSION`:
those come only from a CMS signature's bytes. -/
theorem verifyStatus_ed25519 {s : State} {g : Signature} {o : VerifyOpts} (h : g.cms = none) :
    s.verifyStatus g o = .ok (s.verifyResult g) := by
  simp [State.verifyStatus, h]

/-- A CMS signature over the size limit is `CORRUPT`, whatever else holds. -/
theorem cmsStatus_too_large {s : State} {g : Signature} {c : Cms} {o : VerifyOpts}
    (h : c.size > maxCmsBytes) : s.cmsStatus g c o = .error .corrupt := by
  simp [State.cmsStatus, Cms.corrupt, h, throw, throwThe, MonadExceptOf.throw, bind, Except.bind]

/-- A path the greedy search finds never has more than `maxChainCerts`
certificates. -/
theorem buildPath_length {anchors pool : List Cert} :
    ∀ {fuel : Nat} {path p : List Cert}, buildPath anchors pool fuel path = some p →
      p.length ≤ path.length + fuel
  | 0, _, _, h => by simp [buildPath] at h
  | _ + 1, [], _, h => by simp [buildPath] at h
  | fuel + 1, c :: rest, p, h => by
    simp only [buildPath] at h
    split at h
    · simp at h; subst h; simp; omega
    · split at h
      · have := buildPath_length h; simp at this ⊢; omega
      · simp at h

theorem pathTo_length {anchors pool : List Cert} {leaf : Cert} {p : List Cert}
    (h : pathTo anchors pool leaf = some p) : p.length ≤ maxChainCerts := by
  have := buildPath_length h
  simp [maxChainCerts] at this ⊢; omega

theorem addKey_ok {wid secret label dataKey keyId now s s'}
    (h : addKey wid secret label dataKey keyId now s = .ok s') : KeepsNodes s s' := by
  simp only [addKey] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, VersionsKept.refl _⟩)

theorem unlock_ok {secret s s'} (h : unlock secret s = .ok s') : KeepsNodes s s' := by
  simp only [unlock] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, VersionsKept.refl _⟩)

theorem lock_ok {s s'} (h : lock s = .ok s') : KeepsNodes s s' := by
  simp only [lock, pure, Except.pure] at h
  cases h
  exact ⟨rfl, rfl, VersionsKept.refl _⟩

theorem removeKey_ok {wid s s'} (h : removeKey wid s = .ok s') : KeepsNodes s s' := by
  simp only [removeKey] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, VersionsKept.refl _⟩)

theorem setKeepCopies_ok {file value now s s'} (h : setKeepCopies file value now s = .ok s') :
    s' = s ∨ Modifies s s' := by
  simp only [setKeepCopies, checkWritable] at h
  op_cases h
  all_goals first
    | exact .inl h.symm
    | exact .inr (by pruned_from h)

/-- Emptying the trash removes deletable nodes only, then versions. -/
theorem emptyTrash_ok {s s'} (h : emptyTrash s = .ok s') :
    s.trashedNodes.all (·.isDeletable) ∧ (∀ m ∈ s.trashedNodes, m ∈ s.nodes) ∧
    KeepsNodes (s.removeNodes (s.trashedNodes.map (·.id))) s' := by
  simp only [emptyTrash, pure, Except.pure, Except.ok.injEq] at h
  subst h
  refine ⟨?_, fun m hm => (List.mem_filter.1 hm).1, KeepsNodes.removeVersions _ _⟩
  apply List.all_eq_true.2
  intro m hm
  have := (List.mem_filter.1 hm).2
  simp only [Bool.and_eq_true] at this
  exact this.1

theorem setHead_ok {file version now s s'} (h : setHead file version now s = .ok s') :
    s' = s ∨ Modifies s s' := by
  simp only [setHead, fileNode, versionOf, checkWritable] at h
  op_cases h
  all_goals first
    | exact .inl h.symm
    | exact .inr (by modifies_from h)

theorem map_sublist_freshIds (plan : List (Node × Id × Option Id)) :
    (plan.map (·.2.1)).Sublist (freshIds plan) := by
  induction plan with
  | nil => simp [freshIds]
  | cons e rest ih =>
    simp only [freshIds, List.flatMap_cons, List.map_cons] at *
    exact List.Sublist.cons_cons _ (ih.trans (List.sublist_append_right _ _))

set_option linter.unusedSimpArgs false in
theorem checkFresh_ok {s : State} {fresh : List Id} {u : Unit} (h : checkFresh s fresh = .ok u) :
    (∀ i ∈ fresh, s.idUsed i = false ∧ s.idBuried i = false) ∧ fresh.Nodup := by
  simp only [checkFresh] at h
  by_cases h1 : (fresh.any s.idUsed || !decide fresh.Nodup) = true
  · simp [h1, throw, throwThe, MonadExceptOf.throw, bind, Except.bind] at h
  · by_cases h2 : fresh.any s.idBuried = true
    · simp [h1, h2, throw, throwThe, MonadExceptOf.throw] at h
    · simp only [Bool.or_eq_true, List.any_eq_true, Bool.not_eq_true', decide_eq_false_iff_not, not_or,
        not_exists, not_and, Decidable.not_not, Bool.not_eq_true] at h1 h2
      exact ⟨fun i hi => ⟨h1.1 i hi, h2 i hi⟩, h1.2⟩

theorem copyNodes_ids (id parent : Id) (newName : String) (plan : List (Node × Id × Option Id))
    (now : Time) : (State.copyNodes id parent newName plan now).map (·.id) = plan.map (·.2.1) := by
  simp [State.copyNodes, List.map_map]

/-- A copy adds nodes with fresh, distinct IDs and keeps everything else. -/
theorem copy_ok {id parent name ids now s s'} (h : copy id parent name ids now s = .ok s') :
    ∃ ns : List Node, (∀ n ∈ ns, s.find? n.id = none ∧ n.id ∉ s.tombstones) ∧
      (ns.map (·.id)).Nodup ∧ s'.nodes = s.nodes ++ ns ∧ s'.tombstones = s.tombstones ∧
      VersionsKept s s' := by
  simp only [copy, requireKey] at h
  generalize assignIds (s.copyPlan (s.nodes.length + 1) id) ids = plan at h
  op_cases h
  all_goals (
    subst h
    obtain ⟨hf, hd⟩ := checkFresh_ok ‹checkFresh s (freshIds plan) = Except.ok _›
    have hsub := map_sublist_freshIds plan
    refine ⟨_, ?_, ?_, rfl, rfl, VersionsKept.of_subset (fun v hv => List.mem_append_left _ hv) rfl⟩
    · intro n hn
      have : n.id ∈ freshIds plan := by
        apply hsub.subset
        rw [← copyNodes_ids id parent _ plan now]
        exact List.mem_map_of_mem hn
      have := hf _ this
      simp only [State.idUsed, State.idBuried, Bool.or_eq_false_iff] at this
      refine ⟨Option.isSome_eq_false_iff.1 ?_ |> fun h => by simpa using h, ?_⟩
      · exact this.1.1.1.1
      · intro ht; simp [ht] at this
    · rw [copyNodes_ids]; exact hd.sublist hsub)

theorem sealNode_ok {id s s'} (h : sealNode id s = .ok s') :
    ∃ f : Node → Node, (∀ m, (f m).id = m.id) ∧ s'.nodes = s.nodes.map f ∧
      s'.tombstones = s.tombstones ∧ VersionsKept s s' := by
  simp only [sealNode, requireKey] at h
  op_cases h
  all_goals (
    subst h
    refine ⟨_, ?_, rfl, rfl, VersionsKept.of_map _ ?_ rfl rfl⟩
    · intro m; split <;> rfl
    · intro v; split <;> rfl)

theorem rekey_ok {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s') : KeepsNodes s s' := by
  simp only [rekey, requireKey] at h
  op_cases h
  all_goals (
    subst h
    refine ⟨rfl, rfl, VersionsKept.of_map _ ?_ rfl rfl⟩
    intro v; rfl)

/-! ### Changing one node keeps all IDs and tombstones -/

theorem modify_ids {s : State} {id f} (hf : ∀ m, (f m).id = m.id) :
    (s.modify id f).nodes.map (·.id) = s.nodes.map (·.id) := by
  simp only [State.modify, List.map_map]
  apply List.map_congr_left
  intro n _
  simp only [Function.comp_apply]
  split <;> simp [hf]

theorem Modifies.ids {s s' : State} (h : Modifies s s') : s'.nodes.map (·.id) = s.nodes.map (·.id) := by
  obtain ⟨id, f, hf, hn, -, -⟩ := h
  rw [hn]
  exact modify_ids hf

theorem Modifies.tombstones {s s' : State} (h : Modifies s s') : s'.tombstones = s.tombstones := by
  obtain ⟨_, _, _, _, ht, _⟩ := h
  exact ht

theorem Modifies.versions {s s' : State} (h : Modifies s s') : VersionsKept s s' := by
  obtain ⟨_, _, _, _, _, hv⟩ := h
  exact hv

theorem Modifies.mem_id {s s' : State} (h : Modifies s s') {n : Node} (hn : n ∈ s.nodes) :
    ∃ n' ∈ s'.nodes, n'.id = n.id := by
  have : n.id ∈ s'.nodes.map (·.id) := by rw [h.ids]; exact List.mem_map_of_mem hn
  simpa using this

/-! ### Every operation as one case analysis -/

/-- What a successful operation can be: no change, a change to one node, a
new node, a hard delete of deletable nodes (perhaps followed by a change that
leaves the nodes alone), or a change that leaves the nodes alone. -/
inductive Outcome (s s' : State) : Prop where
  | same : s' = s → Outcome s s'
  | modifies : Modifies s s' → Outcome s s'
  | creates (n : Node) : s.find? n.id = none → s.tombstones.contains n.id = false →
      s' = { s with nodes := s.nodes ++ [n] } → Outcome s s'
  | purges (sub : List Node) : sub.all (·.isDeletable) → (∀ m ∈ sub, m ∈ s.nodes) →
      KeepsNodes (s.removeNodes (sub.map (·.id))) s' → Outcome s s'
  | keeps : KeepsNodes s s' → Outcome s s'
  | adds (ns : List Node) : (∀ n ∈ ns, s.find? n.id = none ∧ n.id ∉ s.tombstones) →
      (ns.map (·.id)).Nodup → s'.nodes = s.nodes ++ ns → s'.tombstones = s.tombstones →
      VersionsKept s s' → Outcome s s'
  | maps (f : Node → Node) : (∀ m, (f m).id = m.id) → s'.nodes = s.nodes.map f →
      s'.tombstones = s.tombstones → VersionsKept s s' → Outcome s s'

theorem subtree_sub (s : State) (id : Id) : ∀ m ∈ s.subtree id, m ∈ s.nodes := by
  intro m hm
  exact (List.mem_filter.1 hm).1

theorem outcome {op : Op} {s s' : State} (h : op.apply s = .ok s') : Outcome s s' := by
  cases op with
  | createFolder id parent name now =>
    obtain ⟨h1, h2, rfl⟩ := createNode_ok h
    exact .creates _ h1 h2 rfl
  | createFile id parent name now =>
    obtain ⟨h1, h2, rfl⟩ := createNode_ok h
    exact .creates _ h1 h2 rfl
  | rename id name now =>
    rcases rename_ok h with h' | h'
    · exact .same h'
    · exact .modifies h'
  | move id parent now =>
    rcases move_ok h with h' | h'
    · exact .same h'
    · exact .modifies h'
  | softDelete id now => exact .modifies (softDelete_ok h).2
  | restore id newName now => exact .modifies (restore_ok h)
  | purge id =>
    obtain ⟨h1, rfl⟩ := purge_ok h
    exact .purges _ h1 (subtree_sub s id) ⟨rfl, rfl, VersionsKept.refl _⟩
  | setDeletable id value now =>
    rcases setDeletable_ok h with h' | h'
    · exact .same h'
    · exact .modifies h'
  | setWritable id value now =>
    rcases setWritable_ok h with h' | h'
    · exact .same h'
    · exact .modifies h'
  | write file vid content mediaType comment createdBy now => exact .modifies (write_ok h)
  | setHead file version now =>
    rcases setHead_ok h with h' | h'
    · exact .same h'
    · exact .modifies h'
  | revert file version vid comment createdBy now => exact .modifies (revert_ok h)
  | setProperty key value => exact .keeps (setProperty_ok h)
  | removeProperty key => exact .keeps (removeProperty_ok h)
  | softDeleteVersion file version now => exact .keeps (softDeleteVersion_ok h)
  | restoreVersion file version => exact .keeps (restoreVersion_ok h)
  | setKeepCopies file value now =>
    rcases setKeepCopies_ok h with h' | h'
    · exact .same h'
    · exact .modifies h'
  | emptyTrash =>
    obtain ⟨h1, h2, h3⟩ := emptyTrash_ok h
    exact .purges _ h1 h2 h3
  | gcBlobs => exact .keeps (gcBlobs_ok h)
  | setPreview node image maxPx now => exact .keeps (setPreview_ok h)
  | useAsContainerPreview node now => exact .keeps (useAsContainerPreview_ok h)
  | removePreviews node => exact .keeps (removePreviews_ok h)
  | signVersion file version sid signer publicKey now => exact .keeps (signVersion_ok h)
  | signContainer sid signer publicKey now => exact .keeps (signContainer_ok h)
  | verify sid o => exact .same (verify_ok h)
  | augmentSignature sid a => exact .keeps (augmentSignature_ok h)
  | addKey wid secret label dataKey keyId now => exact .keeps (addKey_ok h)
  | unlock secret => exact .keeps (unlock_ok h)
  | lock => exact .keeps (lock_ok h)
  | removeKey wid => exact .keeps (removeKey_ok h)
  | createSealed kind id parent name now =>
    obtain ⟨h1, h2, rfl⟩ := createNode_ok h
    exact .creates _ h1 h2 rfl
  | writeSealed file vid content mediaType comment createdBy now => exact .modifies (writeAs_ok h)
  | copy id parent name ids now =>
    obtain ⟨ns, h1, h2, h3, h4, h5⟩ := copy_ok h
    exact .adds ns h1 h2 h3 h4 h5
  | sealNode id =>
    obtain ⟨f, h1, h2, h3, h4⟩ := sealNode_ok h
    exact .maps f h1 h2 h3 h4
  | rekey wid secret label dataKey keyId now => exact .keeps (rekey_ok h)
  | createFileWithContent id parent name nameSealed vid content mediaType comment createdBy sealed now =>
    obtain ⟨n, hid, hf, ht, hn, ht', hv⟩ := createFileWithContent_ok h
    refine .adds [n] (by simp [hid, hf, ht]) (by simp) hn ht' hv

/-! ### The theorems -/

theorem find?_none {s : State} {id : Id} (h : s.find? id = none) : ∀ n ∈ s.nodes, n.id ≠ id := by
  intro n hn heq
  simp only [State.find?, List.find?_eq_none] at h
  exact absurd (by simp [heq]) (h n hn)

/-- Hard deletes are never undone: tombstones only grow. -/
theorem tombstones_grow {op : Op} {s s' : State} (h : op.apply s = .ok s') :
    ∀ t ∈ s.tombstones, t ∈ s'.tombstones := by
  intro t ht
  cases outcome h with
  | same h' => subst h'; exact ht
  | modifies hm => rw [hm.tombstones]; exact ht
  | creates n _ _ h' => subst h'; exact ht
  | purges sub _ _ hk => rw [hk.2.1]; exact List.mem_append_left _ ht
  | keeps hk => rw [hk.2.1]; exact ht
  | adds _ _ _ _ ht' _ => rw [ht']; exact ht
  | maps _ _ _ ht' _ => rw [ht']; exact ht

/-- No node ever carries the ID of a hard-deleted node. -/
theorem hard_deleted_never_return {op : Op} {s s' : State}
    (inv : NoTombstonedNodes s) (h : op.apply s = .ok s') : NoTombstonedNodes s' := by
  cases outcome h with
  | same h' => subst h'; exact inv
  | modifies hm =>
    intro n' hn'
    rw [hm.tombstones]
    have : n'.id ∈ s.nodes.map (·.id) := by rw [← hm.ids]; exact List.mem_map_of_mem hn'
    obtain ⟨n, hn, heq⟩ := List.mem_map.1 this
    rw [← heq]
    exact inv n hn
  | creates n _ hc h' =>
    subst h'
    intro m hm
    rcases List.mem_append.1 hm with hm | hm
    · exact inv m hm
    · simp at hm; subst hm; simpa using hc
  | purges sub _ _ hk =>
    intro m hm
    rw [hk.1] at hm
    rw [hk.2.1]
    have ⟨hm1, hm2⟩ := List.mem_filter.1 hm
    simp only [State.removeNodes, List.mem_append, not_or]
    refine ⟨inv m hm1, ?_⟩
    simpa using hm2
  | keeps hk => intro n hn; rw [hk.2.1]; rw [hk.1] at hn; exact inv n hn
  | adds ns hf _ hn ht _ =>
    intro m hm
    rw [ht]
    rw [hn] at hm
    rcases List.mem_append.1 hm with hm | hm
    · exact inv m hm
    · exact (hf m hm).2
  | maps f hf hn ht _ =>
    intro m hm
    rw [ht]
    rw [hn] at hm
    obtain ⟨k, hk, rfl⟩ := List.mem_map.1 hm
    rw [hf k]
    exact inv k hk

/-- Node IDs stay unique. -/
theorem ids_stay_unique {op : Op} {s s' : State} (inv : NodeIdsUnique s) (h : op.apply s = .ok s') :
    NodeIdsUnique s' := by
  unfold NodeIdsUnique at *
  cases outcome h with
  | same h' => subst h'; exact inv
  | modifies hm => rw [hm.ids]; exact inv
  | creates n hf _ h' =>
    subst h'
    simp only [List.map_append, List.map_cons, List.map_nil]
    apply List.nodup_append.2
    refine ⟨inv, by simp, ?_⟩
    intro a ha b hb
    simp at hb
    subst hb
    obtain ⟨m, hm, rfl⟩ := List.mem_map.1 ha
    exact find?_none hf m hm
  | purges sub _ _ hk =>
    rw [hk.1]
    exact inv.sublist ((List.filter_sublist).map _)
  | keeps hk => rw [hk.1]; exact inv
  | adds ns hf hd hn _ _ =>
    rw [hn, List.map_append]
    apply List.nodup_append.2
    refine ⟨inv, hd, ?_⟩
    intro a ha b hb
    obtain ⟨m, hm, rfl⟩ := List.mem_map.1 ha
    obtain ⟨k, hk, rfl⟩ := List.mem_map.1 hb
    exact find?_none (hf k hk).1 m hm
  | maps f hf hn _ _ =>
    rw [hn, List.map_map]
    have : ((·.id) ∘ f) = (·.id : Node → Id) := funext hf
    rw [this]
    exact inv

/-- Two nodes with the same ID are the same node, as long as IDs are unique. -/
theorem eq_of_id_eq {l : List Node} (hl : (l.map (·.id)).Nodup) {a b : Node}
    (ha : a ∈ l) (hb : b ∈ l) (h : a.id = b.id) : a = b := by
  induction l with
  | nil => simp at ha
  | cons x xs ih =>
    simp only [List.map_cons, List.nodup_cons, List.mem_map] at hl
    rcases List.mem_cons.1 ha with ha' | ha' <;> rcases List.mem_cons.1 hb with hb' | hb'
    · rw [ha', hb']
    · subst ha'; exact absurd ⟨b, hb', h.symm⟩ hl.1
    · subst hb'; exact absurd ⟨a, ha', h⟩ hl.1
    · exact ih hl.2 ha' hb'

/-- A node that is not deletable is never removed, by any operation. -/
theorem non_deletable_survives {op : Op} {s s' : State} (inv : NodeIdsUnique s) {n : Node}
    (hn : n ∈ s.nodes) (hd : n.isDeletable = false) (h : op.apply s = .ok s') :
    ∃ n' ∈ s'.nodes, n'.id = n.id := by
  cases outcome h with
  | same h' => subst h'; exact ⟨n, hn, rfl⟩
  | modifies hm => exact hm.mem_id hn
  | creates m _ _ h' => subst h'; exact ⟨n, List.mem_append_left _ hn, rfl⟩
  | purges sub hall hsub hk =>
    rw [hk.1]
    refine ⟨n, List.mem_filter.2 ⟨hn, ?_⟩, rfl⟩
    cases hc : (sub.map (·.id)).contains n.id
    · rfl
    · exfalso
      simp only [List.contains_iff_mem, List.mem_map] at hc
      obtain ⟨m, hm, heq⟩ := hc
      have := eq_of_id_eq inv (hsub m hm) hn heq
      subst this
      have := List.all_eq_true.1 hall m hm
      simp_all
  | keeps hk => exact ⟨n, hk.1 ▸ hn, rfl⟩
  | adds _ _ _ hn' _ _ => exact ⟨n, hn' ▸ List.mem_append_left _ hn, rfl⟩
  | maps f hf hn' _ _ => exact ⟨f n, hn' ▸ List.mem_map_of_mem hn, hf n⟩

/-- A soft delete succeeds only if everything it hides is deletable. -/
theorem softDelete_needs_deletable_subtree {id : Id} {now : Time} {s s' : State}
    (h : softDelete id now s = .ok s') : ∀ n ∈ s.subtree id, n.isDeletable = true := by
  intro n hn
  exact List.all_eq_true.1 (softDelete_ok h).1 n hn

/-- A version never disappears without leaving a tombstone, and its
description never changes (only its parent, when pruning moves it up, its
`deletedAt`, and its blob when it is sealed). Version tombstones only grow. -/
theorem versions_kept {op : Op} {s s' : State} (h : op.apply s = .ok s') : VersionsKept s s' := by
  cases outcome h with
  | same h' => subst h'; exact VersionsKept.refl _
  | modifies hm => exact hm.versions
  | creates n _ _ h' => subst h'; exact VersionsKept.of_subset (fun _ hv => hv) rfl
  | purges sub _ _ hk => exact (removeNodes_kept s _).trans hk.2.2
  | keeps hk => exact hk.2.2
  | adds _ _ _ _ _ hv => exact hv
  | maps _ _ _ _ hv => exact hv

/-- The checks shared by every content change refuse a file that is not writable. -/
theorem checkWritable_refuses {s : State} {file : Id} {n : Node} (hn : s.find? file = some n)
    (hw : n.isWritable = false) {m : Node} {u : Unit}
    (h1 : fileNode file s = .ok m) (h2 : checkWritable file m s = .ok u) : False := by
  simp only [fileNode, hn, throw, throwThe, MonadExceptOf.throw, bind, Except.bind, pure,
    Except.pure] at h1
  split at h1 <;> simp_all [checkWritable, throw, throwThe, MonadExceptOf.throw, bind, Except.bind,
    pure, Except.pure]
  split at h2 <;> simp_all

/-- Every operation that changes a file's versions fails on a file that is not
writable: `write`, `setHead`, `revert`, `softDeleteVersion`, `restoreVersion`
and `setKeepCopies` (which prunes). `emptyTrash` leaves the versions of such a
file alone (`State.trashedVersions`). -/
theorem content_frozen {s : State} {file : Id} {n : Node} (hn : s.find? file = some n)
    (hw : n.isWritable = false) :
    (∀ sealed vid content mediaType comment createdBy now s',
      writeAs sealed file vid content mediaType comment createdBy now s ≠ .ok s') ∧
    (∀ version now s', setHead file version now s ≠ .ok s') ∧
    (∀ version vid comment createdBy now s',
      revert file version vid comment createdBy now s ≠ .ok s') ∧
    (∀ version now s', softDeleteVersion file version now s ≠ .ok s') ∧
    (∀ version s', restoreVersion file version s ≠ .ok s') ∧
    (∀ value now s', setKeepCopies file value now s ≠ .ok s') := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro sealed vid content mediaType comment createdBy now s' h
    simp only [writeAs] at h
    op_cases h
    all_goals exact checkWritable_refuses hn hw ‹_› ‹_›
  · intro version now s' h
    simp only [setHead] at h
    op_cases h
    all_goals exact checkWritable_refuses hn hw ‹_› ‹_›
  · intro version vid comment createdBy now s' h
    simp only [revert] at h
    op_cases h
    all_goals exact checkWritable_refuses hn hw ‹_› ‹_›
  · intro version now s' h
    simp only [softDeleteVersion] at h
    op_cases h
    all_goals exact checkWritable_refuses hn hw ‹_› ‹_›
  · intro version s' h
    simp only [restoreVersion] at h
    op_cases h
    all_goals exact checkWritable_refuses hn hw ‹_› ‹_›
  · intro value now s' h
    simp only [setKeepCopies, checkWritable, hn, hw] at h
    op_cases h
    all_goals (revert ‹(if _ then _ else _) = Except.ok _›; split <;> simp)


/-! ### From "preserved" to "always"

The theorems above show that an operation keeps a property. Together with the
new container having it, the property holds in every container that
operations can produce. -/

/-- The states operations can produce from a new container. -/
inductive Reachable : State → Prop
  | empty (now : Time) (chunkSize : Nat) : validChunkSize chunkSize = true →
      Reachable (State.empty now chunkSize)
  | step {s s' : State} (op : Op) : Reachable s → op.apply s = .ok s' → Reachable s'

theorem empty_nodeIdsUnique (now : Time) (chunkSize : Nat) :
    NodeIdsUnique (State.empty now chunkSize) := by
  simp [NodeIdsUnique, State.empty]

theorem empty_noTombstonedNodes (now : Time) (chunkSize : Nat) :
    NoTombstonedNodes (State.empty now chunkSize) := by
  simp [NoTombstonedNodes, State.empty]

/-- Node IDs are unique in every container. -/
theorem reachable_nodeIdsUnique {s : State} (h : Reachable s) : NodeIdsUnique s := by
  induction h with
  | empty now chunkSize _ => exact empty_nodeIdsUnique now chunkSize
  | step _ _ hop ih => exact ids_stay_unique ih hop

/-- No node carries a tombstoned ID in any container. -/
theorem reachable_noTombstonedNodes {s : State} (h : Reachable s) : NoTombstonedNodes s := by
  induction h with
  | empty now chunkSize _ => exact empty_noTombstonedNodes now chunkSize
  | step _ _ hop ih => exact hard_deleted_never_return ih hop

/-- A non-deletable node survives every single operation, in every container.
(A sequence may first make it deletable.) -/
theorem reachable_non_deletable_survives {op : Op} {s s' : State} (hr : Reachable s) {n : Node}
    (hn : n ∈ s.nodes) (hd : n.isDeletable = false) (h : op.apply s = .ok s') :
    ∃ n' ∈ s'.nodes, n'.id = n.id :=
  non_deletable_survives (reachable_nodeIdsUnique hr) hn hd h

end Amqhora
