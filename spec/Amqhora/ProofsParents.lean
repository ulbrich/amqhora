/-
Amqhora specification: proofs that every operation keeps version parents,
version descriptions and the flags of folders valid.

`ShapeInv` collects two invariants as propositions:

* every version's parent is a version of the same file, and a rank `r` on
  IDs falls from each version to its parent, so parent chains have no cycles
  (`ParentsRanked`). Pruning moves a version up to the nearest ancestor that
  stays (`survivingParent`); it follows at most as many links as there are
  versions, and the rank shows that this always reaches that ancestor
  (`survivingParent_spec`);
* every version's media type is valid, and its comment and author, if any,
  are non-empty and within their limits (`VersionFieldsValid`).

`FlagsInv`: folders and the root are writable and keep `keepCopies = some 0`.

Every operation keeps them (`op_shapeInv`, `op_flagsInv`), so every container
has them (`reachable_shapeInv`, `reachable_flagsInv`), and with them the
Boolean checks of `State.wellFormed` (`reachable_parents_wellFormed`).
-/
import Amqhora.ProofsVersions

namespace Amqhora

/-- A version's media type is valid; its comment and author are non-empty and
within their limits. -/
abbrev VersionFieldsValid (v : Version) : Prop :=
  validMediaType v.mediaType = true ∧ v.comment.all (fun c => !c.isEmpty && validComment c) = true ∧
    v.createdBy.all (fun c => !c.isEmpty && validCreatedBy c) = true

/-- Every parent is a version of the same file, ranked below its child. -/
def ParentsRanked (s : State) (r : Id → Nat) : Prop :=
  ∀ v ∈ s.versions, ∀ p, v.parent = some p → ∃ w ∈ s.versions, w.id = p ∧ w.node = v.node ∧ r p < r v.id

structure ShapeInv (s : State) : Prop where
  ranked : ∃ r, ParentsRanked s r
  fields : ∀ v ∈ s.versions, VersionFieldsValid v

/-! ### Lists -/

theorem filter_length_mono {α} {p q : α → Bool} (hpq : ∀ a, p a = true → q a = true) :
    ∀ l : List α, (l.filter p).length ≤ (l.filter q).length
  | [] => Nat.le_refl _
  | b :: l => by
    have ih := filter_length_mono hpq l
    by_cases hb : p b = true
    · simp [hb, hpq b hb]; omega
    · cases hq : q b <;> simp [hb, hq] <;> omega

theorem filter_length_lt {α} {p q : α → Bool} (hpq : ∀ a, p a = true → q a = true) {a : α}
    (hq : q a = true) (hp : p a = false) : ∀ {l : List α}, a ∈ l → (l.filter p).length < (l.filter q).length
  | [], h => by simp at h
  | b :: l, h => by
    rcases List.mem_cons.1 h with rfl | h
    · have := filter_length_mono hpq l
      simp [hp, hq]; omega
    · have ih := filter_length_lt hpq hq hp h
      by_cases hb : p b = true
      · simp [hb, hpq b hb]; omega
      · cases hq' : q b <;> simp [hb, hq'] <;> omega

theorem le_sum_map {α} (f : α → Nat) {a : α} : ∀ {l : List α}, a ∈ l → f a ≤ (l.map f).sum
  | [], h => by simp at h
  | b :: l, h => by
    simp only [List.map_cons, List.sum_cons]
    rcases List.mem_cons.1 h with rfl | h
    · omega
    · have := le_sum_map f h; omega

theorem nonEmpty_all {P : String → Bool} {c : Option String} (h : c.all P = true) :
    (nonEmpty c).all (fun t => !t.isEmpty && P t) = true := by
  cases c with
  | none => rfl
  | some t =>
    simp only [nonEmpty, Option.bind_some]
    split
    · rfl
    · simp_all

/-! ### Pruning follows parent chains to their end -/

theorem survivingParent_none (s : State) (ids : List Id) : ∀ fuel, s.survivingParent ids fuel none = none
  | 0 => rfl
  | _ + 1 => rfl

/-- With fuel for every version ranked at most `w`, the walk from `w` ends at
a version of the same file that stays, ranked at most `w`, or at none. -/
theorem survivingParent_spec {s : State} (vinv : VersionInv s) {r : Id → Nat} (hr : ParentsRanked s r)
    (ids : List Id) : ∀ (fuel : Nat) (w : Version), w ∈ s.versions →
      (s.versions.filter fun u => decide (r u.id ≤ r w.id)).length ≤ fuel →
      ∀ y, s.survivingParent ids fuel (some w.id) = some y →
        ∃ u ∈ s.versions, u.id = y ∧ u.node = w.node ∧ r y ≤ r w.id ∧ ids.contains y = false := by
  intro fuel
  induction fuel with
  | zero =>
    intro w hw hlen
    have : 0 < (s.versions.filter fun u => decide (r u.id ≤ r w.id)).length :=
      List.length_pos_of_mem (List.mem_filter.2 ⟨hw, by simp⟩)
    exfalso; omega
  | succ fuel ih =>
    intro w hw hlen y hy
    simp only [State.survivingParent] at hy
    cases hc : ids.contains w.id
    · simp only [hc, Bool.false_eq_true, ↓reduceIte, Option.some.injEq] at hy
      subst hy
      exact ⟨w, hw, rfl, rfl, Nat.le_refl _, hc⟩
    · simp only [hc, ↓reduceIte, vinv.findVersion hw, Option.bind_some] at hy
      cases hp : w.parent with
      | none => rw [hp, survivingParent_none] at hy; cases hy
      | some p =>
        rw [hp] at hy
        obtain ⟨w', hw', hid, hnode, hlt⟩ := hr w hw p hp
        subst hid
        have hlen' : (s.versions.filter fun u => decide (r u.id ≤ r w'.id)).length ≤ fuel := by
          have := filter_length_lt (l := s.versions) (a := w) (p := fun u => decide (r u.id ≤ r w'.id))
            (q := fun u => decide (r u.id ≤ r w.id)) (fun a ha => by simp at ha ⊢; omega) (by simp)
            (by simp; omega) hw
          omega
        obtain ⟨u, hu, huid, hun, hle, hcu⟩ := ih w' hw' hlen' y hy
        exact ⟨u, hu, huid, hun.trans hnode, by omega, hcu⟩

/-! ### How the operations change versions -/

theorem ShapeInv.map {s s' : State} (si : ShapeInv s) (g : Version → Version)
    (hg : ∀ v, (g v).id = v.id ∧ (g v).node = v.node ∧ (g v).parent = v.parent ∧
      (g v).mediaType = v.mediaType ∧ (g v).comment = v.comment ∧ (g v).createdBy = v.createdBy)
    (hvs : s'.versions = s.versions.map g) : ShapeInv s' := by
  obtain ⟨⟨r, hr⟩, hf⟩ := si
  refine ⟨⟨r, fun v' hv' p hp => ?_⟩, fun v' hv' => ?_⟩
  · rw [hvs] at hv'
    obtain ⟨v, hv1, rfl⟩ := List.mem_map.1 hv'
    obtain ⟨h1, h2, h3, -⟩ := hg v
    rw [h3] at hp
    obtain ⟨w, hw, hwid, hwn, hlt⟩ := hr v hv1 p hp
    refine ⟨g w, by rw [hvs]; exact List.mem_map_of_mem hw, (hg w).1.trans hwid, ?_, by rw [h1]; exact hlt⟩
    rw [(hg w).2.1, h2, hwn]
  · rw [hvs] at hv'
    obtain ⟨v, hv1, rfl⟩ := List.mem_map.1 hv'
    obtain ⟨-, -, -, h4, h5, h6⟩ := hg v
    obtain ⟨f1, f2, f3⟩ := hf v hv1
    exact ⟨by rw [h4]; exact f1, by rw [h5]; exact f2, by rw [h6]; exact f3⟩

theorem ShapeInv.of_eq {s s' : State} (si : ShapeInv s) (hvs : s'.versions = s.versions) : ShapeInv s' :=
  si.map (fun v => v) (fun _ => ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩) (by simp [hvs])

/-- Adding versions without parents. -/
theorem ShapeInv.append {s s' : State} (si : ShapeInv s) (extra : List Version)
    (hex : ∀ v ∈ extra, v.parent = none ∧ VersionFieldsValid v) (hvs : s'.versions = s.versions ++ extra) :
    ShapeInv s' := by
  obtain ⟨⟨r, hr⟩, hf⟩ := si
  refine ⟨⟨r, fun v hv' p hp => ?_⟩, fun v hv' => ?_⟩
  · rw [hvs] at hv'
    rcases List.mem_append.1 hv' with h1 | h1
    · obtain ⟨w, hw, hwid, hwn, hlt⟩ := hr v h1 p hp
      exact ⟨w, by rw [hvs]; exact List.mem_append_left _ hw, hwid, hwn, hlt⟩
    · rw [(hex v h1).1] at hp; cases hp
  · rw [hvs] at hv'
    rcases List.mem_append.1 hv' with h1 | h1
    · exact hf v h1
    · exact (hex v h1).2

/-- Removing nodes with their versions: a version's parent belongs to the
same file, so it stays exactly when the version does. -/
theorem ShapeInv.removeNodes {s : State} (si : ShapeInv s) (ids : List Id) : ShapeInv (s.removeNodes ids) := by
  obtain ⟨⟨r, hr⟩, hf⟩ := si
  refine ⟨⟨r, fun v hv p hp => ?_⟩, fun v hv => ?_⟩
  · simp only [State.removeNodes, List.mem_filter] at hv ⊢
    obtain ⟨w, hw, hwid, hwn, hlt⟩ := hr v hv.1 p hp
    exact ⟨w, ⟨hw, by rw [hwn]; exact hv.2⟩, hwid, hwn, hlt⟩
  · simp only [State.removeNodes, List.mem_filter] at hv
    exact hf v hv.1

/-- Hard-deleting versions: each child moves up to the nearest ancestor that
stays, a version of the same file ranked lower. -/
theorem ShapeInv.removeVersions {s : State} (si : ShapeInv s) (vinv : VersionInv s) (ids : List Id) :
    ShapeInv (s.removeVersions ids) := by
  obtain ⟨⟨r, hr⟩, hf⟩ := si
  have hmem : ∀ {v'}, v' ∈ (s.removeVersions ids).versions → ∃ v ∈ s.versions, ids.contains v.id = false ∧
      v' = { v with parent := s.survivingParent ids s.versions.length v.parent } := by
    intro v' h
    simp only [State.removeVersions, List.mem_map, List.mem_filter, Bool.not_eq_true'] at h
    obtain ⟨v, ⟨hv, hc⟩, rfl⟩ := h
    exact ⟨v, hv, hc, rfl⟩
  refine ⟨⟨r, fun v' hv' p hp => ?_⟩, fun v' hv' => ?_⟩
  · obtain ⟨v, hv, -, rfl⟩ := hmem hv'
    simp only at hp
    cases hvp : v.parent with
    | none => rw [hvp, survivingParent_none] at hp; cases hp
    | some q =>
      rw [hvp] at hp
      obtain ⟨w, hw, hwid, hwn, hlt⟩ := hr v hv q hvp
      subst hwid
      obtain ⟨u, hu, huid, hun, hle, hcu⟩ :=
        survivingParent_spec vinv hr ids _ w hw (List.length_filter_le _ _) p hp
      refine ⟨{ u with parent := s.survivingParent ids s.versions.length u.parent }, ?_, huid,
        hun.trans hwn, by simp only; omega⟩
      simp only [State.removeVersions, List.mem_map, List.mem_filter, Bool.not_eq_true']
      exact ⟨u, ⟨hu, by rw [huid]; exact hcu⟩, rfl⟩
  · obtain ⟨v, hv, -, rfl⟩ := hmem hv'
    exact hf v hv

theorem addVersion_versions (file vid : Id) (blob : Blob) (mediaType : String)
    (comment createdBy : Option String) (now : Time) (s : State) :
    (addVersion file vid blob mediaType comment createdBy now s).versions = s.versions ++
      [{ id := vid, node := file, parent := (s.find? file).bind (·.head),
         version := nextVersion s file (((s.find? file).bind (·.head)).bind s.findVersion?),
         blob := blob.hash, mediaType, comment := nonEmpty comment, createdBy := nonEmpty createdBy,
         createdAt := now, deletedAt := none, sealed := blob.sealed }] := rfl

/-- A new version on top of the head: the head is a version of the file, and
the new version is ranked above every other. -/
theorem ShapeInv.addVersion {s : State} (si : ShapeInv s) (vinv : VersionInv s) {file vid : Id} {n : Node}
    (hn : s.find? file = some n) (hu : s.idUsed vid = false) (blob : Blob) (mediaType : String)
    (comment createdBy : Option String) (now : Time) (hmt : validMediaType mediaType = true)
    (hc : comment.all validComment = true) (hcb : createdBy.all validCreatedBy = true) :
    ShapeInv (addVersion file vid blob mediaType comment createdBy now s) := by
  obtain ⟨⟨r, hr⟩, hf⟩ := si
  simp only [State.idUsed, Bool.or_eq_false_iff, List.any_eq_false, beq_iff_eq] at hu
  have hfresh : ∀ v ∈ s.versions, v.id ≠ vid := fun v hv heq => hu.1.1.2 v hv (by simpa using heq)
  refine ⟨⟨fun x => if x = vid then (s.versions.map fun w => r w.id).sum + 1 else r x, ?_⟩, ?_⟩
  · intro v' hv' p hp
    rw [addVersion_versions, List.mem_append, List.mem_singleton] at hv'
    rcases hv' with hv' | rfl
    · obtain ⟨w, hw, hwid, hwn, hlt⟩ := hr v' hv' p hp
      subst hwid
      refine ⟨w, by rw [addVersion_versions]; exact List.mem_append_left _ hw, rfl, hwn, ?_⟩
      simp only [hfresh w hw, hfresh v' hv', ↓reduceIte]
      exact hlt
    · simp only [hn, Option.bind_some] at hp
      obtain ⟨-, w, hw, hwid, hwn, -⟩ := vinv.heads n (find?_mem hn).1 p hp
      subst hwid
      refine ⟨w, by rw [addVersion_versions]; exact List.mem_append_left _ hw, rfl, ?_, ?_⟩
      · rw [hwn, (find?_mem hn).2]
      · have := le_sum_map (fun w => r w.id) hw
        simp only [hfresh w hw, ↓reduceIte]
        omega
  · intro v' hv'
    rw [addVersion_versions, List.mem_append, List.mem_singleton] at hv'
    rcases hv' with hv' | rfl
    · exact hf v' hv'
    · exact ⟨hmt, nonEmpty_all hc, nonEmpty_all hcb⟩

/-! ### What each operation does to versions -/

theorem writeAs_valid {sealed file vid content mediaType comment createdBy now s s'}
    (h : writeAs sealed file vid content mediaType comment createdBy now s = .ok s') :
    validMediaType mediaType = true ∧ comment.all validComment = true ∧ createdBy.all validCreatedBy = true := by
  simp only [writeAs, checkWritable, checkVersionLength, requireKey] at h
  op_cases h

theorem revert_valid {file version vid comment createdBy now s s'}
    (h : revert file version vid comment createdBy now s = .ok s') :
    comment.all validComment = true ∧ createdBy.all validCreatedBy = true := by
  simp only [revert, checkWritable, checkVersionLength, requireKey] at h
  op_cases h

/-- `revert` takes the media type of a version of the file. -/
theorem revert_media {file version vid comment createdBy now s s'}
    (h : revert file version vid comment createdBy now s = .ok s') :
    ∃ v blob, s.findVersion? version = some v ∧
      s' = prune file (addVersion file vid blob v.mediaType comment createdBy now s) := by
  simp only [revert, checkWritable, checkVersionLength, requireKey] at h
  op_cases h
  all_goals exact ⟨_, (versionOf_ok ‹_›).1, _, h.symm⟩

theorem rekey_versions {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s') :
    ∃ g : Version → Version, (∀ v, (g v).id = v.id ∧ (g v).node = v.node ∧ (g v).parent = v.parent ∧
      (g v).mediaType = v.mediaType ∧ (g v).comment = v.comment ∧ (g v).createdBy = v.createdBy) ∧
      s'.versions = s.versions.map g := by
  simp only [rekey, requireKey] at h
  op_cases h
  all_goals (subst h; refine ⟨_, ?_, rfl⟩; intro v; exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩)

/-- What `copy` gives a copied file: its head's description, no parent, no
comment, no author. -/
theorem copiedVersion_shape {s : State} {now : Time} {e : Node × Id × Option Id} {v : Version}
    (h : copiedVersion s now e = some v) :
    ∃ w ∈ s.versions, v.parent = none ∧ v.mediaType = w.mediaType ∧ v.comment = none ∧ v.createdBy = none := by
  unfold copiedVersion at h
  cases hx : e.2.2 with
  | none => rw [hx] at h; cases h
  | some x =>
    rw [hx] at h
    cases hw : e.1.head.bind s.findVersion? with
    | none => simp [hw] at h
    | some w =>
      simp only [hw, Option.bind_some, Option.map_some, Option.some.injEq] at h
      obtain ⟨a, -, ha⟩ := Option.bind_eq_some_iff.1 hw
      exact ⟨w, List.mem_of_find?_eq_some ha, by rw [← h], by rw [← h], by rw [← h], by rw [← h]⟩

/-- Every operation keeps version parents and descriptions valid. -/
theorem op_shapeInv {op : Op} {s s' : State} (vinv : VersionInv s) (si : ShapeInv s)
    (h : op.apply s = .ok s') : ShapeInv s' := by
  cases op with
  | createFolder | createFile | createSealed => obtain ⟨-, -, rfl⟩ := createNode_ok h; exact si.of_eq rfl
  | rename => rcases rename_checks h with rfl | ⟨_, _, _, _, _, rfl⟩ <;> exact si.of_eq rfl
  | move => rcases move_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, rfl⟩ <;> exact si.of_eq rfl
  | moveAs => rcases moveAs_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, _, rfl⟩ <;> exact si.of_eq rfl
  | softDelete => obtain ⟨_, _, _, rfl⟩ := softDelete_checks h; exact si.of_eq rfl
  | restore => obtain ⟨_, _, _, _, _, rfl⟩ := restore_checks h; exact si.of_eq rfl
  | purge => obtain ⟨-, rfl⟩ := purge_ok h; exact si.removeNodes _
  | setDeletable => rcases setDeletable_checks h with rfl | ⟨_, _, _, rfl⟩ <;> exact si.of_eq rfl
  | setWritable => rcases setWritable_checks h with rfl | ⟨_, _, _, rfl⟩ <;> exact si.of_eq rfl
  | write | writeSealed =>
    have hval := writeAs_valid h
    obtain ⟨n, blob, hn, hk, hu, hb, rfl⟩ := writeAs_shape h
    exact (si.addVersion vinv hn hu blob _ _ _ _ hval.1 hval.2.1 hval.2.2).removeVersions
      (vinv.addVersion hn hk hu hb blob _ _ _ _) _
  | setHead => rcases setHead_shape h with rfl | ⟨_, _, _, _, _, _, _, rfl⟩ <;> exact si.of_eq rfl
  | revert =>
    obtain ⟨n, _, _, hn, hk, hu, hb, -⟩ := revert_shape h
    have hval := revert_valid h
    obtain ⟨v, blob, hv, rfl⟩ := revert_media h
    exact (si.addVersion vinv hn hu blob _ _ _ _ (si.fields v (List.mem_of_find?_eq_some hv)).1 hval.1
      hval.2).removeVersions (vinv.addVersion hn hk hu hb blob _ _ _ _) _
  | setProperty => exact si.of_eq (setProperty_same h).2.1
  | removeProperty => exact si.of_eq (removeProperty_same h).2.1
  | setNodeProperty => exact si.of_eq (setNodeProperty_same h).2.1
  | removeNodeProperty => exact si.of_eq (removeNodeProperty_same h).2.1
  | registerExtension => exact si.of_eq (registerExtension_same h).2.1
  | removeExtension => exact si.of_eq (removeExtension_same h).2.1
  | softDeleteVersion =>
    obtain ⟨_, _, _, _, _, _, rfl⟩ := softDeleteVersion_shape h
    refine si.map _ ?_ rfl
    intro v; split <;> exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩
  | restoreVersion =>
    rw [restoreVersion_shape h]
    refine si.map _ ?_ rfl
    intro v; split <;> exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩
  | setKeepCopies file value now =>
    rcases setKeepCopies_shape h with rfl | rfl
    · exact si
    · have si1 : ShapeInv (s.modify file fun n => { n with keepCopies := value, changedAt := now }) := si.of_eq rfl
      exact si1.removeVersions
        (vinv.modify file (fun n => { n with keepCopies := value, changedAt := now }) fun _ => ⟨rfl, rfl, rfl⟩) _
  | emptyTrash =>
    rw [emptyTrash_eq h]
    have v1 := vinv.removeNodes (s.trashedNodes.map (·.id)) fun i hi => by
      obtain ⟨m, hm, rfl⟩ := List.mem_map.1 hi
      exact ⟨m, (List.mem_filter.1 hm).1, rfl⟩
    exact (si.removeNodes _).removeVersions v1 _
  | gcBlobs => exact si.of_eq (gcBlobs_same h).2.1
  | setPreview => exact si.of_eq (setPreview_same h).2.1
  | useAsContainerPreview => exact si.of_eq (useAsContainerPreview_same h).2.1
  | removePreviews => exact si.of_eq (removePreviews_same h).2.1
  | signVersion => exact si.of_eq (signVersion_same h).2.1
  | signContainer => exact si.of_eq (signContainer_same h).2.1
  | verify => exact verify_ok h ▸ si
  | addKey => exact si.of_eq (addKey_same h).2.1
  | unlock => exact si.of_eq (unlock_same h).2.1
  | lock => exact si.of_eq (lock_same h).2.1
  | removeKey => exact si.of_eq (removeKey_same h).2.1
  | copy =>
    obtain ⟨hvs, -, -⟩ := copy_rest h
    rw [copyVersions_eq] at hvs
    refine si.append _ (fun v hv => ?_) hvs
    obtain ⟨e, -, he⟩ := List.mem_filterMap.1 hv
    obtain ⟨w, hw, hp, hm, hc, hcb⟩ := copiedVersion_shape he
    obtain ⟨f1, -, -⟩ := si.fields w hw
    exact ⟨hp, by rw [hm]; exact f1, by rw [hc]; rfl, by rw [hcb]; rfl⟩
  | sealNode =>
    obtain ⟨-, hv, -⟩ := sealNode_shape h
    refine si.map _ ?_ hv
    intro v; split <;> exact ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩
  | rekey =>
    obtain ⟨g, hg, hv⟩ := rekey_versions h
    exact si.map g hg hv
  | createFileWithContent =>
    obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
    have vinv1 := createNode_versions vinv h1
    have si1 : ShapeInv s1 := by obtain ⟨-, -, rfl⟩ := createNode_ok h1; exact si.of_eq rfl
    have hval := writeAs_valid h2
    obtain ⟨n, blob, hn, hk, hu, hb, rfl⟩ := writeAs_shape h2
    exact (si1.addVersion vinv1 hn hu blob _ _ _ _ hval.1 hval.2.1 hval.2.2).removeVersions
      (vinv1.addVersion hn hk hu hb blob _ _ _ _) _

theorem empty_shapeInv (now : Time) (chunkSize : Nat) : ShapeInv (State.empty now chunkSize) :=
  ⟨⟨fun _ => 0, by simp [ParentsRanked, State.empty]⟩, by simp [State.empty]⟩

theorem reachable_shapeInv {s : State} (h : Reachable s) : ShapeInv s := by
  induction h with
  | empty now chunkSize _ => exact empty_shapeInv now chunkSize
  | step _ hr hop ih => exact op_shapeInv (reachable_versionInv hr).2 ih hop

/-! ### Flags of folders and the root -/

/-- Folders and the root are writable and keep `keepCopies = some 0`. -/
def FlagsInv (s : State) : Prop :=
  ∀ n ∈ s.nodes, n.kind = .file ∨ (n.isWritable = true ∧ n.keepCopies = some 0)

theorem FlagsInv.of_nodes {s s' : State} (fi : FlagsInv s) (h : s'.nodes = s.nodes) : FlagsInv s' :=
  fun n hn => fi n (h ▸ hn)

/-- Changing one node, keeping its kind, and its flags unless it is a file. -/
theorem FlagsInv.modify {s : State} (fi : FlagsInv s) (x : Id) (f : Node → Node)
    (hf : ∀ n ∈ s.nodes, n.id = x → (f n).kind = n.kind ∧
      (n.kind ≠ .file → (f n).isWritable = n.isWritable ∧ (f n).keepCopies = n.keepCopies)) :
    FlagsInv (s.modify x f) := by
  intro m hm
  simp only [State.modify, List.mem_map] at hm
  obtain ⟨n, hn, rfl⟩ := hm
  by_cases hx : n.id = x
  · simp only [hx, beq_self_eq_true, ↓reduceIte]
    obtain ⟨hk, hw⟩ := hf n hn hx
    by_cases hkf : n.kind = .file
    · exact .inl (hk.trans hkf)
    · obtain ⟨h3, h4⟩ := hw hkf
      rcases fi n hn with h1 | ⟨h1, h2⟩
      · exact absurd h1 hkf
      · exact .inr ⟨h3.trans h1, h4.trans h2⟩
  · have : (n.id == x) = false := by simpa using hx
    simp only [this, Bool.false_eq_true, ↓reduceIte]
    exact fi n hn

theorem FlagsInv.modify_same {s : State} (fi : FlagsInv s) (x : Id) (f : Node → Node)
    (hf : ∀ n, (f n).kind = n.kind ∧ (f n).isWritable = n.isWritable ∧ (f n).keepCopies = n.keepCopies) :
    FlagsInv (s.modify x f) :=
  fi.modify x f fun n _ _ => ⟨(hf n).1, fun _ => (hf n).2⟩

/-- A change of a file's flags. -/
theorem FlagsInv.modify_file {s : State} (fi : FlagsInv s) (inv : TreeInv s) {x : Id} {n : Node}
    (hn : s.find? x = some n) (hk : n.kind = .file) (f : Node → Node) (hf : ∀ n, (f n).kind = n.kind) :
    FlagsInv (s.modify x f) := by
  refine fi.modify x f fun m hm hmid => ⟨hf m, fun hkm => absurd ?_ hkm⟩
  obtain ⟨hnm, hnid⟩ := find?_mem hn
  rw [eq_of_id_eq inv.ids hm hnm (hmid.trans hnid.symm), hk]

theorem setWritable_kind {id value now s s'} (h : setWritable id value now s = .ok s') :
    s' = s ∨ ∃ n, s.find? id = some n ∧ n.kind = .file := by
  simp only [setWritable] at h
  op_cases h

theorem setKeepCopies_kind {file value now s s'} (h : setKeepCopies file value now s = .ok s') :
    s' = s ∨ ∃ n, s.find? file = some n ∧ n.kind = .file := by
  simp only [setKeepCopies, checkWritable] at h
  op_cases h

theorem sealNode_flags {id s s'} (h : sealNode id s = .ok s') :
    ∃ f : Node → Node, (∀ n, (f n).kind = n.kind ∧ (f n).isWritable = n.isWritable ∧
      (f n).keepCopies = n.keepCopies) ∧ s'.nodes = s.nodes.map f := by
  simp only [sealNode, requireKey] at h
  op_cases h
  all_goals (subst h; exact ⟨_, fun n => by split <;> simp, rfl⟩)

theorem copyNodes_flags {id parent : Id} {newName : String} {plan : List (Node × Id × Option Id)} {now : Time}
    {m : Node} (hm : m ∈ State.copyNodes id parent newName plan now) :
    ∃ e ∈ plan, m.kind = e.1.kind ∧ m.isWritable = e.1.isWritable ∧ m.keepCopies = e.1.keepCopies := by
  simp only [State.copyNodes, List.mem_map] at hm
  obtain ⟨⟨m0, nid, vid⟩, he, rfl⟩ := hm
  exact ⟨_, he, rfl, rfl, rfl⟩

theorem FlagsInv.writeAs {sealed file vid content mediaType comment createdBy now s s'} (fi : FlagsInv s)
    (h : writeAs sealed file vid content mediaType comment createdBy now s = .ok s') : FlagsInv s' := by
  obtain ⟨_, _, _, hs⟩ := writeAs_checks h
  exact (fi.modify_same file (fun n => { n with head := some vid, updatedAt := now })
    fun _ => ⟨rfl, rfl, rfl⟩).of_nodes hs

/-- Every operation keeps folders writable with `keepCopies = some 0`. -/
theorem op_flagsInv {op : Op} {s s' : State} (inv : TreeInv s) (fi : FlagsInv s)
    (h : op.apply s = .ok s') : FlagsInv s' := by
  cases op with
  | createFolder | createFile | createSealed =>
    obtain ⟨-, -, rfl⟩ := createNode_ok h
    intro m hm
    rcases List.mem_append.1 hm with hm | hm
    · exact fi m hm
    · simp only [List.mem_singleton] at hm; subst hm; exact .inr ⟨rfl, rfl⟩
  | rename =>
    rcases rename_checks h with rfl | ⟨_, _, _, _, _, rfl⟩
    · exact fi
    · exact fi.modify_same _ _ fun _ => ⟨rfl, rfl, rfl⟩
  | move =>
    rcases move_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, rfl⟩
    · exact fi
    · exact fi.modify_same _ _ fun _ => ⟨rfl, rfl, rfl⟩
  | moveAs =>
    rcases moveAs_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, _, rfl⟩
    · exact fi
    · exact fi.modify_same _ _ fun _ => ⟨rfl, rfl, rfl⟩
  | softDelete =>
    obtain ⟨_, _, _, rfl⟩ := softDelete_checks h
    exact fi.modify_same _ _ fun _ => ⟨rfl, rfl, rfl⟩
  | restore =>
    obtain ⟨_, _, _, _, _, rfl⟩ := restore_checks h
    exact fi.modify_same _ _ fun _ => ⟨rfl, rfl, rfl⟩
  | purge =>
    obtain ⟨-, rfl⟩ := purge_ok h
    exact fun m hm => fi m (List.mem_filter.1 hm).1
  | setDeletable =>
    rcases setDeletable_checks h with rfl | ⟨_, _, _, rfl⟩
    · exact fi
    · exact fi.modify_same _ _ fun _ => ⟨rfl, rfl, rfl⟩
  | setWritable =>
    rcases setWritable_kind h with rfl | ⟨n, hn, hk⟩
    · exact fi
    · rcases setWritable_checks h with rfl | ⟨_, _, _, rfl⟩
      · exact fi
      · exact fi.modify_file inv hn hk _ fun _ => rfl
  | write | writeSealed => exact fi.writeAs h
  | setHead =>
    rcases setHead_shape h with rfl | ⟨_, _, _, _, _, _, _, rfl⟩
    · exact fi
    · exact fi.modify_same _ _ fun _ => ⟨rfl, rfl, rfl⟩
  | revert file version vid comment createdBy now =>
    obtain ⟨_, _, _, hs⟩ := revert_checks h
    exact (fi.modify_same file (fun n => { n with head := some vid, updatedAt := now })
      fun _ => ⟨rfl, rfl, rfl⟩).of_nodes hs
  | setProperty => exact fi.of_nodes (setProperty_same h).1
  | removeProperty => exact fi.of_nodes (removeProperty_same h).1
  | setNodeProperty => exact fi.of_nodes (setNodeProperty_same h).1
  | removeNodeProperty => exact fi.of_nodes (removeNodeProperty_same h).1
  | registerExtension => exact fi.of_nodes (registerExtension_same h).1
  | removeExtension => exact fi.of_nodes (removeExtension_same h).1
  | softDeleteVersion =>
    obtain ⟨_, _, _, _, _, _, rfl⟩ := softDeleteVersion_shape h
    exact fi.of_nodes rfl
  | restoreVersion => rw [restoreVersion_shape h]; exact fi.of_nodes rfl
  | setKeepCopies file value now =>
    rcases setKeepCopies_kind h with rfl | ⟨n, hn, hk⟩
    · exact fi
    · rcases setKeepCopies_shape h with rfl | rfl
      · exact fi
      · exact (fi.modify_file inv hn hk (fun n => { n with keepCopies := value, changedAt := now })
          fun _ => rfl).of_nodes rfl
  | emptyTrash =>
    rw [emptyTrash_eq h]
    exact fun m hm => fi m (List.mem_filter.1 hm).1
  | gcBlobs => exact fi.of_nodes (gcBlobs_same h).1
  | setPreview => exact fi.of_nodes (setPreview_same h).1
  | useAsContainerPreview => exact fi.of_nodes (useAsContainerPreview_same h).1
  | removePreviews => exact fi.of_nodes (removePreviews_same h).1
  | signVersion => exact fi.of_nodes (signVersion_same h).1
  | signContainer => exact fi.of_nodes (signContainer_same h).1
  | verify => exact verify_ok h ▸ fi
  | addKey => exact fi.of_nodes (addKey_same h).1
  | unlock => exact fi.of_nodes (unlock_same h).1
  | lock => exact fi.of_nodes (lock_same h).1
  | removeKey => exact fi.of_nodes (removeKey_same h).1
  | copy id parent name ids now =>
    obtain ⟨n, p, -, -, -, -, -, -, -, hs⟩ := copy_checks h
    intro m hm
    rw [hs] at hm
    rcases List.mem_append.1 hm with hm | hm
    · exact fi m hm
    · obtain ⟨e, he, hk, hw, hc⟩ := copyNodes_flags hm
      have he1 : e.1 ∈ s.nodes := (inv.copyPlan_spec _ _ e.1 (by
        rw [← assignIds_fst (s.copyPlan (s.nodes.length + 1) id) ids]
        exact List.mem_map.2 ⟨e, he, rfl⟩)).1
      rcases fi e.1 he1 with h1 | ⟨h1, h2⟩
      · exact .inl (hk.trans h1)
      · exact .inr ⟨hw.trans h1, hc.trans h2⟩
  | sealNode =>
    obtain ⟨f, hf, hs⟩ := sealNode_flags h
    intro m hm
    rw [hs] at hm
    obtain ⟨n, hn, rfl⟩ := List.mem_map.1 hm
    obtain ⟨h1, h2, h3⟩ := hf n
    rcases fi n hn with h | ⟨h4, h5⟩
    · exact .inl (h1.trans h)
    · exact .inr ⟨h2.trans h4, h3.trans h5⟩
  | rekey =>
    obtain ⟨_, _, hn, -⟩ := rekey_shape h
    exact fi.of_nodes hn
  | createFileWithContent =>
    obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
    obtain ⟨-, -, rfl⟩ := createNode_ok h1
    refine FlagsInv.writeAs (fun m hm => ?_) h2
    rcases List.mem_append.1 hm with hm | hm
    · exact fi m hm
    · simp only [List.mem_singleton] at hm; subst hm; exact .inr ⟨rfl, rfl⟩

theorem empty_flagsInv (now : Time) (chunkSize : Nat) : FlagsInv (State.empty now chunkSize) := by
  intro n hn
  simp only [State.empty, List.mem_singleton] at hn
  subst hn
  exact .inr ⟨rfl, rfl⟩

theorem reachable_flagsInv {s : State} (h : Reachable s) : FlagsInv s := by
  induction h with
  | empty now chunkSize _ => exact empty_flagsInv now chunkSize
  | step _ hr hop ih => exact op_flagsInv (reachable_treeInv hr) ih hop

/-! ### The Boolean checks -/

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
  have vinv := (reachable_versionInv h).2
  obtain ⟨⟨r, hr⟩, hf⟩ := reachable_shapeInv h
  have fi := reachable_flagsInv h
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

end Amqhora
