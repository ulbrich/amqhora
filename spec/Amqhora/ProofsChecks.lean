/-
Amqhora specification: checks that no container fails. The conformance
generator lists them (`neverFails`, `unreachable` in `Vectors/Harness.lean`)
so that it does not look for a step failing them, and fails if a step does.
These theorems prove the claims for every container that operations make from
a new one (`AllInv`, `reachable_allInv`):

* `version_content_passes`: `version_id.content` of `revert` and of reading
  (`readContent.checks`): every version's blob exists (`BlobInv`).
* `container_encrypted_passes`: `container.encrypted` of the operations that
  need the key only for sealed data (`Op.keyOnlyForSealed`): without a key
  nothing is sealed (`EncInv.keyless`).
* `create_nameFree_depth_passes`: `name.free` and `depth.limit` of creating
  a node (`nameDepthChecks`) never both fail: a name is taken only by a
  child of the parent, which is within the limit (`DepthInv`,
  `nameTaken_depth`).
* `newId_unused_buried_passes`: `unused` and `not_hard_deleted` of a new ID
  (`newIdChecks`) never both fail: no ID is both used and buried
  (`idUsed_not_buried`, from `BuriedInv`); `createFileWithContent_newId_passes`:
  the same for the `write` of `createFileWithContent` once the checks of
  creating the file pass.
* `createFileWithContent_write_passes`: the `write` checks of
  `createFileWithContent` about the file (`write.id.exists`, `write.id.file`,
  `write.id.not_in_trash`, `write.id.writable`, `write.version.length`) pass
  once the checks of creating it pass (`writeOnNewFile`).
* `nodeChecks_exists_passes`, `folderChecks_exists_passes`,
  `fileCheck_exists_passes`: a check about the node `exists` looks up passes
  when it is missing (no invariant needed).
* `softDelete_root_passes`: the root is never soft-deleted (`TreeInv`).

Every theorem names the checks it is about and proves that they exist, so
renaming one breaks it. A `PairKind` names a helper with its arguments and
`PairKind.checks` computes its checks, so the tag fixes the list;
`PairKind.never_both` proves them never both failing from the theorems above.
`Op.pairs` says which of these helpers each operation's checks contain, and
`Op.pairs_infix` that their checks are neighbours there; the generator
exempts a pair only at those positions.

States that only `merge` makes are not `Reachable`: on them the generator
checks these claims for every step but no theorem covers them.
-/
import Amqhora.ProofsAll

namespace Amqhora

/-! ### `version_id.content` -/

theorem findVersion?_mem {s : State} {i : Id} {v : Version} (h : s.findVersion? i = some v) : v ∈ s.versions :=
  List.mem_of_find?_eq_some h

/-- Every version's content is there. -/
theorem blobOf_isSome {s : State} (i : AllInv s) {v : Version} (hv : v ∈ s.versions) : (blobOf s v).isSome := by
  obtain ⟨b, hb, hh⟩ := i.blob.found v hv
  cases h : blobOf s v with
  | some _ => rfl
  | none =>
    simp only [blobOf, List.find?_eq_none, beq_iff_eq] at h
    exact absurd hh (h b hb)

theorem version_content_passes {s : State} (i : AllInv s) {file version vid : Id} {comment createdBy : Option String}
    {sealing : Sealing}
    {read : Option Id} :
    (∃ c ∈ revert.checks file version vid comment createdBy sealing s, c.name = "version_id.content") ∧
    (∀ c ∈ revert.checks file version vid comment createdBy sealing s, c.name = "version_id.content" → c.fails = false) ∧
    (∃ c ∈ readContent.checks file read s, c.name = "version_id.content") ∧
    (∀ c ∈ readContent.checks file read s, c.name = "version_id.content" → c.fails = false) := by
  have hv : ∀ j, (s.findVersion? j).any (fun v => (blobOf s v).isNone) = false := fun j => by
    cases h : s.findVersion? j with
    | none => rfl
    | some v => simpa [Option.isNone_iff_eq_none, ← Option.not_isSome_iff_eq_none] using blobOf_isSome i (findVersion?_mem h)
  refine ⟨?_, ?_, ?_, ?_⟩
  all_goals
    simp only [checks, List.forall_mem_append, List.forall_mem_cons]
    simp [hv]

/-! ### `container.encrypted` -/

/-- The operations that need the key only for sealed data. The conformance
generator takes them from here (`Run.step`); no wildcard, so a new operation
must be placed. -/
def Op.keyOnlyForSealed : Op → Bool
  | .rename .. | .move .. | .moveAs .. | .restore .. | .setPreview .. | .useAsContainerPreview ..
  | .signVersion .. | .verify .. | .copy .. => true
  | .createFolder .. | .createFile .. | .softDelete .. | .purge .. | .setDeletable .. | .setWritable ..
  | .write .. | .revert .. | .setHead .. | .setProperty .. | .removeProperty .. | .softDeleteVersion .. | .restoreVersion ..
  | .setKeepCopies .. | .emptyTrash .. | .gcBlobs .. | .removePreviews .. | .signContainer .. | .addKey ..
  | .unlock .. | .lock .. | .removeKey .. | .createSealed .. | .sealNode .. | .rekey ..
  | .createFileWithContent .. | .setNodeProperty .. | .removeNodeProperty .. | .registerExtension ..
  | .removeExtension .. | .sealValue .. => false

theorem copyPlan_mem {s : State} : ∀ (fuel : Nat) (id : Id), ∀ m ∈ s.copyPlan fuel id, m ∈ s.nodes
  | 0, _, m, hm => by simp [State.copyPlan] at hm
  | fuel + 1, id, m, hm => by
    unfold State.copyPlan at hm
    split at hm
    · simp at hm
    · rename_i n hn
      simp only [List.mem_cons, List.mem_flatMap] at hm
      rcases hm with rfl | ⟨c, -, hc⟩
      · exact (find?_mem hn).1
      · exact copyPlan_mem fuel c m hc

theorem assignIds_mem : ∀ (l : List Node) (ids : List Id) {e : Node × Id × Option Id}, e ∈ assignIds l ids → e.1 ∈ l
  | [], _, _, h => by simp [assignIds] at h
  | n :: rest, ids, e, h => by
    unfold assignIds at h
    split at h <;>
    · simp only [List.mem_cons] at h
      rcases h with rfl | h
      · exact List.mem_cons_self
      · exact List.mem_cons_of_mem _ (assignIds_mem rest _ h)

namespace Keyless
variable {s : State} (kl : Keyless s)
include kl

theorem find_any (j : Id) {f : Node → Bool} (hf : ∀ n, n.nameSealed = false → f n = false) :
    (s.find? j).any f = false := by
  cases h : s.find? j with
  | none => rfl
  | some n => simpa using hf n (kl.nodes n (find?_mem h).1)

theorem version_any (j : Id) {f : Version → Bool} (hf : ∀ v, v.sealed = false → f v = false) :
    (s.findVersion? j).any f = false := by
  cases h : s.findVersion? j with
  | none => rfl
  | some v => simpa using hf v (kl.versions v (findVersion?_mem h))

theorem mixed (p x : Id) : s.mixedNames p false x = false := by
  simp only [State.mixedNames, List.any_eq_false]
  intro n hn; simp [kl.nodes n hn]

theorem previews_any (j : Id) : (s.previewsOf j).any (·.sealed) = false := by
  simp only [State.previewsOf, List.any_eq_false, List.mem_filter]
  intro p hp; simp [kl.previews p hp.1]

end Keyless

/-- These operations have a check `container.encrypted`. -/
theorem container_encrypted_exists {s : State} {op : Op} (hop : op.keyOnlyForSealed = true) :
    ∃ c ∈ op.checks s, c.name = "container.encrypted" := by
  cases op <;> simp only [Op.keyOnlyForSealed, Bool.false_eq_true] at hop <;> simp [Op.checks, checks]

theorem container_encrypted_passes {s : State} (i : AllInv s) {op : Op} (hop : op.keyOnlyForSealed = true) :
    (∃ c ∈ op.checks s, c.name = "container.encrypted") ∧
    ∀ c ∈ op.checks s, c.name = "container.encrypted" → c.fails = false := by
  refine ⟨container_encrypted_exists hop, ?_⟩
  cases op <;> simp only [Op.keyOnlyForSealed, Bool.false_eq_true] at hop <;>
    simp only [Op.checks, checks, List.forall_mem_append, List.forall_mem_cons] <;> simp <;>
    intros <;> intro hk <;> rename_i h <;> have kl := i.enc.keyless hk
  case rename | moveAs =>
    rw [kl.find_any _ fun n hn => by simp [hn, kl.mixed]] at h; simp at h
  case move | restore =>
    rw [kl.find_any _ fun n hn => by simp [hn, kl.mixed]] at h; simp at h
  case signVersion =>
    rw [kl.version_any _ fun v hv => by simp [hv, Version.payloadNeedsKey]] at h; simp at h
  case setPreview => rename_i v hv _; simp [kl.versions v hv] at h
  case useAsContainerPreview => rename_i p hp; simp [kl.previews p (List.mem_filter.1 hp).1] at h
  case verify =>
    revert h
    cases (s.signatures.find? _) with
    | none => simp
    | some g =>
      cases hgv : g.version with
      | none => simp [hgv]
      | some j =>
        cases hfv : s.findVersion? j with
        | none => simp [hgv, hfv]
        | some v => simp [hgv, hfv, Version.payloadNeedsKey, kl.versions v (findVersion?_mem hfv)]
  case copy =>
    have hplan : ∀ (l : List (Node × Id × Option Id)), (∀ e ∈ l, e.1 ∈ s.nodes) →
        (l.any fun e => e.1.nameSealed || (s.previewsOf e.1.id).any (·.sealed)) = false := fun l hl => by
      simp only [List.any_eq_false]
      intro e he; simp [kl.nodes _ (hl e he), kl.previews_any]
    rw [kl.find_any _ fun n hn => by
      simp [hn, kl.mixed, hplan _ fun e he => copyPlan_mem _ _ _ (assignIds_mem _ _ he)]] at h
    simp at h

/-! ### `name.free` and `depth.limit` of creating a node -/

/-- A name in `parent` is taken only by a child of `parent`, which is within
the depth limit; so a node created there would be too. -/
theorem nameTaken_depth {s : State} (i : AllInv s) {parent : Id} {name : String} {except : Id}
    (h : s.nameTaken parent name except = true) : s.depth parent + 1 ≤ maxDepth := by
  simp only [State.nameTaken, List.any_eq_true, Bool.and_eq_true, beq_iff_eq] at h
  obtain ⟨n, hn, ⟨⟨hp, -⟩, -⟩, -⟩ := h
  have hpo : s.parentOf? n.id = some parent := by simp [State.parentOf?, find?_of_mem i.nodeIds hn, hp]
  rw [← i.tree.depth_parentOf hpo]
  exact i.depth n hn

/-! ### A new ID: `unused` and `not_hard_deleted` -/

/-- No ID is both in use and hard-deleted. -/
theorem idUsed_not_buried {s : State} (i : AllInv s) (x : Id) : ¬ (s.idUsed x = true ∧ s.idBuried x = true) := by
  rintro ⟨hu, hb⟩
  simp only [State.idUsed, Bool.or_eq_true, List.any_eq_true, beq_iff_eq, Option.isSome_iff_exists] at hu
  simp only [State.idBuried, Bool.or_eq_true, List.any_eq_true, beq_iff_eq, List.contains_iff_mem] at hb
  have hbm : x ∈ s.tombstones ∨ x ∈ s.versionTombstones.map (·.id) := by
    rcases hb with hb | ⟨t, ht, rfl⟩
    · exact .inl hb
    · exact .inr (List.mem_map_of_mem ht)
  rcases hu with ((⟨n, hn⟩ | ⟨v, hv, rfl⟩) | ⟨g, hg, rfl⟩) | ⟨w, hw, rfl⟩
  · obtain ⟨hnm, rfl⟩ := find?_mem hn
    rcases hbm with hbm | hbm
    · exact i.noTombstoned n hnm hbm
    · exact i.buried.nodes n hnm hbm
  · rcases hbm with hbm | hbm
    · exact (i.version.buried v hv).1 hbm
    · exact (i.version.buried v hv).2 hbm
  · rcases hbm with hbm | hbm
    · exact (i.buried.sigs g hg).1 hbm
    · exact (i.buried.sigs g hg).2 hbm
  · rcases hbm with hbm | hbm
    · exact (i.buried.keys w hw).1 hbm
    · exact (i.buried.keys w hw).2 hbm

/-- The two checks of a new ID (`newIdChecks`) never both fail. -/
theorem newId_unused_buried_passes {s : State} (i : AllInv s) (arg : String) (x : Id) :
    (∃ a ∈ newIdChecks arg x s, a.name = arg ++ ".unused") ∧
    (∃ b ∈ newIdChecks arg x s, b.name = arg ++ ".not_hard_deleted") ∧
    ∀ a ∈ newIdChecks arg x s, a.name = arg ++ ".unused" →
      ∀ b ∈ newIdChecks arg x s, b.name = arg ++ ".not_hard_deleted" → ¬ (a.fails ∧ b.fails) := by
  refine ⟨by simp, by simp, ?_⟩
  simp only [newIdChecks, List.mem_cons, List.not_mem_nil, or_false]
  rintro a (rfl | rfl) ha b (rfl | rfl) hb <;> simp at ha hb
  exact idUsed_not_buried i x

/-! ### The node a check looks up

`not_root`, `folder` and `file` look at the node that `exists` found
(`Option.any`), so they pass when it is missing: no container fails both. -/

theorem nodeChecks_exists_passes (arg : String) (id : Id) (s : State) :
    (∃ a ∈ nodeChecks arg id s, a.name = arg ++ ".exists") ∧
    (∃ b ∈ nodeChecks arg id s, b.name = arg ++ ".not_root") ∧
    ∀ a ∈ nodeChecks arg id s, a.name = arg ++ ".exists" →
      ∀ b ∈ nodeChecks arg id s, b.name = arg ++ ".not_root" → ¬ (a.fails ∧ b.fails) := by
  refine ⟨by simp, by simp, ?_⟩
  simp only [nodeChecks, existsCheck, List.mem_cons, List.not_mem_nil, or_false]
  rintro a (rfl | rfl) ha b (rfl | rfl) hb <;> simp at ha hb
  cases h : s.find? id <;> simp

theorem folderChecks_exists_passes (arg : String) (id : Id) (s : State) :
    (∃ a ∈ folderChecks arg id s, a.name = arg ++ ".exists") ∧
    (∃ b ∈ folderChecks arg id s, b.name = arg ++ ".folder") ∧
    ∀ a ∈ folderChecks arg id s, a.name = arg ++ ".exists" →
      ∀ b ∈ folderChecks arg id s, b.name = arg ++ ".folder" → ¬ (a.fails ∧ b.fails) := by
  refine ⟨by simp, by simp, ?_⟩
  simp only [folderChecks, existsCheck, List.mem_cons, List.not_mem_nil, or_false]
  rintro a (rfl | rfl) ha b (rfl | rfl) hb <;> simp at ha hb
  cases h : s.find? id <;> simp

/-- `fileNode`: `id.exists`, then `id.file`. -/
theorem fileCheck_exists_passes (id : Id) (s : State) :
    (∃ a ∈ fileNode id s, a.name = "id.exists") ∧
    (∃ b ∈ fileNode id s, b.name = "id.file") ∧
    ∀ a ∈ fileNode id s, a.name = "id.exists" →
      ∀ b ∈ fileNode id s, b.name = "id.file" → ¬ (a.fails ∧ b.fails) := by
  refine ⟨by simp, by simp, ?_⟩
  simp only [fileNode, existsCheck, fileCheck, List.mem_cons, List.not_mem_nil, or_false]
  rintro a (rfl | rfl) ha b (rfl | rfl) hb <;> simp at ha hb
  cases h : s.find? id <;> simp

/-- `nameDepthChecks`, the last two checks of `createNode`, never both fail:
a name is taken only by a child of the parent, which is within the limit. -/
theorem create_nameFree_depth_passes {s : State} (i : AllInv s) {id parent : Id} {name : String} :
    (∃ a ∈ nameDepthChecks id parent name s, a.name = "name.free") ∧
    (∃ b ∈ nameDepthChecks id parent name s, b.name = "depth.limit") ∧
    ∀ a ∈ nameDepthChecks id parent name s, a.name = "name.free" →
      ∀ b ∈ nameDepthChecks id parent name s, b.name = "depth.limit" → ¬ (a.fails ∧ b.fails) := by
  refine ⟨by simp, by simp, ?_⟩
  simp only [nameDepthChecks, List.mem_cons, List.not_mem_nil, or_false]
  rintro a (rfl | rfl) ha b (rfl | rfl) hb <;> simp at ha hb
  simp only [decide_eq_true_eq, not_and, Nat.not_lt]
  intro hf
  exact nameTaken_depth i hf

/-- `id.not_root` and `id.not_soft_deleted` of `softDelete` never both fail:
the root is never soft-deleted. -/
theorem softDelete_root_passes {s : State} (i : AllInv s) (id : Id) :
    (∃ a ∈ softDelete.checks id s, a.name = "id.not_root") ∧
    (∃ b ∈ softDelete.checks id s, b.name = "id.not_soft_deleted") ∧
    ∀ a ∈ softDelete.checks id s, a.name = "id.not_root" →
      ∀ b ∈ softDelete.checks id s, b.name = "id.not_soft_deleted" → ¬ (a.fails ∧ b.fails) := by
  refine ⟨by simp [checks], by simp [checks], ?_⟩
  simp only [checks, List.cons_append, List.nil_append, List.mem_cons, List.not_mem_nil, or_false]
  rintro a (rfl | rfl | rfl | rfl) ha b (rfl | rfl | rfl | rfl) hb <;> simp at ha hb
  cases h : s.find? id with
  | none => simp
  | some n =>
    simp only [Option.any_some, beq_iff_eq, Option.isSome_iff_ne_none, ne_eq, not_and, Classical.not_not]
    intro hr
    exact (i.tree.rootShape n (find?_mem h).1 hr).2.2.2

/-- The `write` of `createFileWithContent` runs on the file just created: if
the checks of creating it pass, that state is one an operation makes, so its
new version ID is not both in use and hard-deleted. -/
theorem createFileWithContent_newId_passes {s : State} (i : AllInv s) {id parent vid : Id} {name : String}
    {nameSealed : Bool} {now : Time} (hc : ∀ c ∈ createNode.checks id parent name nameSealed s, c.fails = false) :
    let cs := (newIdChecks "new_version_id" vid (createNode.effect .file id parent name nameSealed now s)).map
      fun c => { c with name := "write." ++ c.name }
    (∃ a ∈ cs, a.name = "write.new_version_id.unused") ∧
    (∃ b ∈ cs, b.name = "write.new_version_id.not_hard_deleted") ∧
    ∀ a ∈ cs, a.name = "write.new_version_id.unused" →
      ∀ b ∈ cs, b.name = "write.new_version_id.not_hard_deleted" → ¬ (a.fails ∧ b.fails) := by
  have hop : (if nameSealed then Op.createSealed .file id parent name now else Op.createFile id parent name now).apply s
      = .ok (createNode.effect .file id parent name nameSealed now s) := by
    cases nameSealed <;>
      simp only [Op.apply, createSealed, createFile, createNode, NewKind.toKind, Bool.false_eq_true, ite_true,
        ite_false] <;>
      exact runChecks_ok_iff.2 ⟨hc, rfl⟩
  have i' := i.step hop
  refine ⟨by simp, by simp, ?_⟩
  simp only [newIdChecks, List.map_cons, List.map_nil, List.mem_cons, List.not_mem_nil, or_false]
  rintro a (rfl | rfl) ha b (rfl | rfl) hb <;> simp at ha hb
  exact idUsed_not_buried i' vid

/-! ### The `write` of `createFileWithContent` on the file just created -/

theorem find?_append_fresh {s : State} {n : Node} {y : Id} (hy : y ≠ n.id) :
    ({ s with nodes := s.nodes ++ [n] } : State).find? y = s.find? y := by
  simp only [State.find?, List.find?_append]
  cases s.nodes.find? (·.id == y) with
  | some _ => rfl
  | none =>
    simp only [Option.none_or, List.find?_cons, List.find?_nil]
    have : (n.id == y) = false := by simpa using fun h => hy h.symm
    simp [this]

/-- Appending a node that no node has as its parent leaves the ancestors of
the others alone. -/
theorem ancestorsAux_append_fresh {s : State} (inv : TreeInv s) {n : Node} (hfresh : s.find? n.id = none) :
    ∀ k y, y ≠ n.id → ({ s with nodes := s.nodes ++ [n] } : State).ancestorsAux k y = s.ancestorsAux k y := by
  intro k
  induction k with
  | zero => intro y _; rfl
  | succ k ih =>
    intro y hy
    rw [ancestorsAux_succ, ancestorsAux_succ]
    have hpo : ({ s with nodes := s.nodes ++ [n] } : State).parentOf? y = s.parentOf? y := by
      simp only [State.parentOf?, find?_append_fresh hy]
    rw [hpo]
    cases hq : s.parentOf? y with
    | none => rfl
    | some q =>
      obtain ⟨m, hm⟩ := inv.parent_exists hq
      have hqn : q ≠ n.id := fun e => by rw [e, hfresh] at hm; cases hm
      simp only [ih q hqn]

/-- The checks of `write` in `createFileWithContent` that are about the file
(`write.id.exists`, `write.id.file`, `write.id.not_in_trash`,
`write.id.writable`, `write.version.length`) pass once the checks of creating
it pass: the new file exists, is a writable file outside the trash, and gets
version `1`. -/
theorem createFileWithContent_write_passes {s : State} (i : AllInv s) {id parent vid : Id} {name : String}
    {nameSealed : Bool} {mediaType : String} {comment createdBy : Option String} {sealed : Bool} {now : Time}
    (hc : ∀ c ∈ createNode.checks id parent name nameSealed s, c.fails = false) :
    let cs := createFileWithContent.checks id parent name nameSealed vid mediaType comment createdBy sealed now s
    let names := ["write.id.exists", "write.id.file", "write.id.not_in_trash", "write.id.writable",
      "write.version.length"]
    (∀ x ∈ names, ∃ c ∈ cs, c.name = x) ∧ ∀ c ∈ cs, c.name ∈ names → c.fails = false := by
  intro cs names
  have hused := hc _ (by simp [createNode.checks] : ⟨"id.unused", .idTaken, s.idUsed id⟩ ∈ _)
  have hparent := hc _ (by simp [createNode.checks] : ⟨"parent.exists", .notFound, (s.find? parent).isNone⟩ ∈ _)
  have htrash : s.inTrash parent = false :=
    hc _ (by simp [createNode.checks] : ⟨"parent.not_in_trash", .inTrash, s.inTrash parent⟩ ∈ _)
  simp only [State.idUsed, Bool.or_eq_false_iff] at hused
  have hfresh : s.find? id = none := by simpa using hused.1.1.1
  obtain ⟨m, hm⟩ : ∃ m, s.find? parent = some m := by
    cases h : s.find? parent with
    | none => simp [h] at hparent
    | some m => exact ⟨m, rfl⟩
  have hpid : parent ≠ id := fun e => by rw [e, hfresh] at hm; cases hm
  obtain ⟨n, hn⟩ : ∃ n : Node, n = { Node.new .file id (some parent) name now with nameSealed := nameSealed } :=
    ⟨_, rfl⟩
  have hnid : n.id = id := by subst hn; rfl
  obtain ⟨S, hS⟩ : ∃ S : State, S = { s with nodes := s.nodes ++ [n] } := ⟨_, rfl⟩
  have hs' : createNode.effect .file id parent name nameSealed now s = S := by subst hS hn; rfl
  have hfindS : ∀ y, y ≠ id → S.find? y = s.find? y := fun y hy => by
    subst hS; exact find?_append_fresh (hnid ▸ hy)
  have hfind : S.find? id = some n := by
    subst hS
    simp only [State.find?, List.find?_append]
    have : s.nodes.find? (·.id == id) = none := hfresh
    simp [this, hnid]
  have hlenS : S.nodes.length = s.nodes.length + 1 := by subst hS; simp
  have hancS : S.ancestorsAux s.nodes.length parent = s.ancestorsAux s.nodes.length parent := by
    subst hS; exact ancestorsAux_append_fresh i.tree (hnid ▸ hfresh) _ _ (hnid ▸ hpid)
  have hpo : S.parentOf? id = some parent := by simp [State.parentOf?, hfind, hn, Node.new]
  have htrash' : S.inTrash id = false := by
    simp only [State.inTrash, State.ancestors] at htrash ⊢
    rw [hlenS, ancestorsAux_succ, hpo]
    dsimp only
    rw [hancS]
    simp only [List.any_cons, hfind, Bool.or_eq_false_iff, List.any_eq_false] at htrash ⊢
    refine ⟨by simp [hn, Node.new], ?_, fun a ha => ?_⟩
    · rw [hfindS parent hpid]; exact htrash.1
    · by_cases hai : a = id
      · subst hai; simp [hfind, hn, Node.new]
      · rw [hfindS a hai]; exact htrash.2 a ha
  have hlen : (nextVersion S id none).utf8ByteSize ≤ maxVersionBytes := by
    show ("1" : String).utf8ByteSize ≤ 255
    decide
  refine ⟨by simp [cs, names], ?_⟩
  have hnot : ∀ c ∈ createNode.checks id parent name nameSealed s, c.name ∉ names := by
    simp [createNode.checks, names]
  have hwrite : ∀ d ∈ writeAs.checks sealed id vid mediaType comment createdBy S, "write." ++ d.name ∈ names →
      d.fails = false := by
    simp [writeAs.checks, names, hfind, htrash', hn, Node.new, Nat.not_lt.2 hlen]
  intro c hc' hname
  rcases List.mem_append.1 hc' with hc' | hc'
  · exact absurd hname (hnot c hc')
  · rw [hs'] at hc'
    obtain ⟨d, hd, rfl⟩ := List.mem_map.1 hc'
    exact hwrite d hd hname

/-! ### Which checks come from the helpers

The generator exempts a pair of neighbouring checks from needing a step that
fails both only when the pair comes from a helper proven above, not because
of its names. A `PairKind` names the helper and its arguments, and
`PairKind.checks` computes the helper's checks from them, so the tag fixes
the list; `PairKind.never_both` proves, from the theorems above, that its two
checks never both fail. `Op.pairs` lists, for each operation, the helpers its
checks contain; `Op.pairs_infix` proves that they do, as neighbours. -/

/-- A helper whose two checks never both fail, with its arguments. -/
inductive PairKind where
  /-- `nodeChecks arg id`: `exists`, then `not_root` (`nodeChecks_exists_passes`). -/
  | node (arg : String) (id : Id)
  /-- `folderChecks arg id`: `exists`, then `folder` (`folderChecks_exists_passes`). -/
  | folder (arg : String) (id : Id)
  /-- `fileNode id`: `id.exists`, then `id.file` (`fileCheck_exists_passes`). -/
  | file (id : Id)
  /-- `newIdChecks arg id` (`newId_unused_buried_passes`). -/
  | newId (arg : String) (id : Id)
  /-- `nameDepthChecks id parent name` (`create_nameFree_depth_passes`). -/
  | nameDepth (id parent : Id) (name : String)
  /-- `newIdChecks "new_version_id" vid` of the `write` in
  `createFileWithContent`, on the file just created, renamed `write.…`: never
  both fail once the checks of creating it pass
  (`createFileWithContent_newId_passes`). -/
  | newIdOnNewFile (id parent : Id) (name : String) (nameSealed : Bool) (now : Time) (vid : Id)
  deriving BEq, Repr

/-- The checks of the helper a `PairKind` names. -/
def PairKind.checks : PairKind → State → List Check
  | .node arg id, s => nodeChecks arg id s
  | .folder arg id, s => folderChecks arg id s
  | .file id, s => fileNode id s
  | .newId arg id, s => newIdChecks arg id s
  | .nameDepth id parent name, s => nameDepthChecks id parent name s
  | .newIdOnNewFile id parent name nameSealed now vid, s =>
    (newIdChecks "new_version_id" vid (createNode.effect .file id parent name nameSealed now s)).map
      fun c => { c with name := "write." ++ c.name }

/-- What the helper's theorem assumes besides `AllInv`: for the `write` on a
new file, that the checks of creating it pass (otherwise one of them fails
first). -/
def PairKind.pre : PairKind → State → Prop
  | .newIdOnNewFile id parent name nameSealed _ _, s =>
    ∀ c ∈ createNode.checks id parent name nameSealed s, c.fails = false
  | .node .., _ | .folder .., _ | .file .., _ | .newId .., _ | .nameDepth .., _ => True

/-- The two checks of every helper never both fail, by the helper's theorem. -/
theorem PairKind.never_both {s : State} (i : AllInv s) (k : PairKind) (h : k.pre s) :
    ∃ a b, k.checks s = [a, b] ∧ ¬ (a.fails ∧ b.fails) := by
  cases k with
  | node arg id => exact ⟨_, _, rfl, (nodeChecks_exists_passes arg id s).2.2 _ (by simp) rfl _ (by simp) rfl⟩
  | folder arg id => exact ⟨_, _, rfl, (folderChecks_exists_passes arg id s).2.2 _ (by simp) rfl _ (by simp) rfl⟩
  | file id => exact ⟨_, _, rfl, (fileCheck_exists_passes id s).2.2 _ (by simp) rfl _ (by simp) rfl⟩
  | newId arg id => exact ⟨_, _, rfl, (newId_unused_buried_passes i arg id).2.2 _ (by simp) rfl _ (by simp) rfl⟩
  | nameDepth id parent name =>
    exact ⟨_, _, rfl, (create_nameFree_depth_passes i (id := id) (parent := parent) (name := name)).2.2 _
      (by simp) rfl _ (by simp) rfl⟩
  | newIdOnNewFile id parent name nameSealed now vid =>
    exact ⟨_, _, rfl, (createFileWithContent_newId_passes (now := now) (vid := vid) i h).2.2 _ (by simp) rfl _
      (by simp) rfl⟩

/-- The proven helpers among an operation's checks. No wildcard. -/
def Op.pairs : Op → List PairKind
  | .createFolder id parent name _ | .createFile id parent name _ | .createSealed _ id parent name _ =>
    [.newId "id" id, .folder "parent" parent, .nameDepth id parent name]
  | .createFileWithContent id parent name nameSealed vid _ _ _ _ _ now =>
    [.newId "id" id, .folder "parent" parent, .nameDepth id parent name,
     .newIdOnNewFile id parent name nameSealed now vid]
  | .rename id .. | .softDelete id _ | .restore id .. | .purge id | .setDeletable id .. | .setWritable id ..
  | .setKeepCopies id .. | .useAsContainerPreview id _ =>
    [.node "id" id]
  | .move id parent _ | .moveAs id parent .. | .copy id parent .. =>
    [.node "id" id, .folder "parent" parent]
  | .write file vid .. | .revert file _ vid .. =>
    [.newId "new_version_id" vid, .file file]
  | .setHead file .. | .softDeleteVersion file .. | .restoreVersion file .. =>
    [.file file]
  | .signVersion file _ sid .. =>
    [.newId "new_signature_id" sid, .file file]
  | .signContainer sid .. => [.newId "new_signature_id" sid]
  | .addKey wid .. | .rekey wid .. => [.newId "id" wid]
  | .setProperty .. | .removeProperty .. | .emptyTrash .. | .gcBlobs .. | .setPreview ..
  | .removePreviews .. | .verify .. | .unlock .. | .lock .. | .removeKey .. | .sealNode ..
  | .setNodeProperty .. | .removeNodeProperty .. | .registerExtension .. | .removeExtension ..
  | .sealValue .. => []

/-- The proven helpers among the checks of reading (`readContent.checks`). -/
def readContent.pairs (file : Id) : List PairKind := [.file file]

theorem infix_append_of_left {α : Type} {l a b : List α} (h : l <:+: a) : l <:+: a ++ b :=
  h.trans (List.prefix_append a b).isInfix

theorem infix_append_of_right {α : Type} {l a b : List α} (h : l <:+: b) : l <:+: a ++ b :=
  h.trans (List.suffix_append a b).isInfix

theorem infix_map_of {α β : Type} {l m : List α} (f : α → β) (h : l <:+: m) : l.map f <:+: m.map f := by
  obtain ⟨a, b, rfl⟩ := h
  exact ⟨a.map f, b.map f, by simp⟩

/-- Prove `l <:+: a ++ b ++ …` where `l` is one of the appended lists. -/
syntax "infix_tac" : tactic
macro_rules
  | `(tactic| infix_tac) => `(tactic| first
      | exact List.infix_refl _
      | (apply infix_append_of_left; infix_tac)
      | (apply infix_append_of_right; infix_tac)
      | (apply infix_map_of; infix_tac))

/-- The checks of each helper `Op.pairs` lists are a run of neighbouring checks of the operation. -/
theorem Op.pairs_infix (op : Op) (s : State) : ∀ k ∈ op.pairs, k.checks s <:+: op.checks s := by
  cases op <;>
    simp only [Op.pairs, PairKind.checks, Op.checks, List.mem_cons, List.not_mem_nil, or_false, forall_eq_or_imp, forall_eq,
      false_imp_iff, imp_true_iff] <;>
    (repeat' apply And.intro) <;> infix_tac

theorem readContent.pairs_infix (file : Id) (version : Option Id) (s : State) :
    ∀ k ∈ readContent.pairs file, k.checks s <:+: readContent.checks file version s := by
  simp only [readContent.pairs, PairKind.checks, List.mem_cons, List.not_mem_nil, or_false, forall_eq]
  infix_tac

end Amqhora
