/-
Amqhora specification: proofs that every version's blob exists and every
blob is split into chunks of the chunk size.

`BlobInv` states both as propositions. Every operation keeps it (`op_blobInv`),
so every container has it (`reachable_blobs_wellFormed`), and with it the blob
check of `versionsValid` and the chunk check of `blobsValid`. That blob hashes
are unique is not proven: after `sealNode` and `rekey` it rests on keyed MACs
of different content being different.
-/
import Amqhora.ProofsParents

namespace Amqhora

structure BlobInv (s : State) : Prop where
  found : ∀ v ∈ s.versions, ∃ b ∈ s.blobs, b.hash = v.blob
  chunks : ∀ b ∈ s.blobs, b.chunks = chunkSizes s.chunkSize b.size

theorem BlobInv.mono {s s' : State} (bi : BlobInv s)
    (hv : ∀ v' ∈ s'.versions, ∃ v ∈ s.versions, v'.blob = v.blob) (hb : s'.blobs = s.blobs)
    (hc : s'.chunkSize = s.chunkSize) : BlobInv s' := by
  refine ⟨fun v' hv' => ?_, fun b hb' => ?_⟩
  · obtain ⟨v, hv1, heq⟩ := hv v' hv'
    obtain ⟨b, hb1, hbh⟩ := bi.found v hv1
    exact ⟨b, by rw [hb]; exact hb1, hbh.trans heq.symm⟩
  · rw [hb] at hb'; rw [hc]; exact bi.chunks b hb'

theorem BlobInv.of_eq {s s' : State} (bi : BlobInv s) (hv : s'.versions = s.versions) (hb : s'.blobs = s.blobs)
    (hc : s'.chunkSize = s.chunkSize) : BlobInv s' :=
  bi.mono (fun v' h => ⟨v', by rw [← hv]; exact h, rfl⟩) hb hc

theorem BlobInv.removeVersions {s : State} (bi : BlobInv s) (ids : List Id) : BlobInv (s.removeVersions ids) :=
  bi.mono (fun v' hv' => by
    simp only [State.removeVersions, List.mem_map, List.mem_filter] at hv'
    obtain ⟨v, ⟨hv, -⟩, rfl⟩ := hv'
    exact ⟨v, hv, rfl⟩) rfl rfl

theorem BlobInv.removeNodes {s : State} (bi : BlobInv s) (ids : List Id) : BlobInv (s.removeNodes ids) :=
  bi.mono (fun v' hv' => ⟨v', (List.mem_filter.1 hv').1, rfl⟩) rfl rfl

theorem BlobInv.setVersionDeleted {s : State} (bi : BlobInv s) (version : Id) (d : Option Time) :
    BlobInv (s.setVersionDeleted version d) :=
  bi.mono (fun v' hv' => by
    simp only [State.setVersionDeleted, List.mem_map] at hv'
    obtain ⟨v, hv, rfl⟩ := hv'
    exact ⟨v, hv, by split <;> rfl⟩) rfl rfl

theorem addVersion_blobs (file vid : Id) (blob : Blob) (mediaType : String)
    (comment createdBy : Option String) (now : Time) (s : State) :
    (addVersion file vid blob mediaType comment createdBy now s).blobs =
      if s.blobs.any (·.hash == blob.hash) then s.blobs else s.blobs ++ [blob] := rfl

/-- A new version whose blob is split into chunks of the chunk size. -/
theorem BlobInv.addVersion {s : State} (bi : BlobInv s) (file vid : Id) (blob : Blob) (mediaType : String)
    (comment createdBy : Option String) (now : Time) (hb : blob.chunks = chunkSizes s.chunkSize blob.size) :
    BlobInv (addVersion file vid blob mediaType comment createdBy now s) := by
  have hsub : ∀ b ∈ s.blobs, b ∈ (Amqhora.addVersion file vid blob mediaType comment createdBy now s).blobs := by
    intro b h; rw [addVersion_blobs]; split
    · exact h
    · exact List.mem_append_left _ h
  refine ⟨fun v' hv' => ?_, fun b hb' => ?_⟩
  · rw [addVersion_versions, List.mem_append, List.mem_singleton] at hv'
    rcases hv' with hv' | rfl
    · obtain ⟨b, h1, h2⟩ := bi.found v' hv'
      exact ⟨b, hsub b h1, h2⟩
    · rw [addVersion_blobs]
      split
      · rename_i hany
        obtain ⟨b, h1, h2⟩ := List.any_eq_true.1 hany
        exact ⟨b, h1, by simpa using h2⟩
      · exact ⟨blob, List.mem_append_right _ (List.mem_singleton_self _), rfl⟩
  · show b.chunks = chunkSizes s.chunkSize b.size
    rw [addVersion_blobs] at hb'
    split at hb'
    · exact bi.chunks b hb'
    · rcases List.mem_append.1 hb' with h1 | h1
      · exact bi.chunks b h1
      · rw [List.mem_singleton.1 h1]; exact hb

/-! ### What each operation does to blobs -/

theorem writeAs_blob {sealed file vid content mediaType comment createdBy now s s'}
    (h : writeAs sealed file vid content mediaType comment createdBy now s = .ok s') :
    ∃ blob : Blob, blob.chunks = chunkSizes s.chunkSize blob.size ∧
      s' = prune file (addVersion file vid blob mediaType comment createdBy now s) := by
  simp only [writeAs, checkWritable, checkVersionLength, requireKey] at h
  op_cases h
  all_goals (refine ⟨_, ?_, h.symm⟩; rfl)

theorem revert_blob {file version vid comment createdBy now s s'}
    (h : revert file version vid comment createdBy now s = .ok s') :
    ∃ blob mediaType, blob ∈ s.blobs ∧
      s' = prune file (addVersion file vid blob mediaType comment createdBy now s) := by
  simp only [revert, checkWritable, checkVersionLength, requireKey] at h
  op_cases h
  all_goals first
    | exact ⟨_, List.mem_of_find?_eq_some ‹_›, _, h.symm⟩
    | exact ⟨_, _, List.mem_of_find?_eq_some ‹_›, h.symm⟩

theorem gcBlobs_eq {s s'} (h : gcBlobs s = .ok s') :
    s' = { s with blobs := s.blobs.filter fun b => s.versions.any (·.blob == b.hash) } := by
  simp only [gcBlobs, pure, Except.pure, Except.ok.injEq] at h
  exact h.symm

theorem setProperty_blobs {key value s s'} (h : setProperty key value s = .ok s') : s'.blobs = s.blobs := by
  simp only [setProperty] at h; chunk_same h
theorem removeProperty_blobs {key s s'} (h : removeProperty key s = .ok s') : s'.blobs = s.blobs := by
  simp only [removeProperty] at h; chunk_same h
theorem setNodeProperty_blobs {id key value s s'} (h : setNodeProperty id key value s = .ok s') : s'.blobs = s.blobs := by
  simp only [setNodeProperty] at h; chunk_same h
theorem removeNodeProperty_blobs {id key s s'} (h : removeNodeProperty id key s = .ok s') : s'.blobs = s.blobs := by
  simp only [removeNodeProperty] at h; chunk_same h
theorem registerExtension_blobs {name purpose owner now s s'} (h : registerExtension name purpose owner now s = .ok s') : s'.blobs = s.blobs := by
  simp only [registerExtension] at h; chunk_same h
theorem removeExtension_blobs {name s s'} (h : removeExtension name s = .ok s') : s'.blobs = s.blobs := by
  simp only [removeExtension] at h; chunk_same h
theorem setPreview_blobs {node image maxPx now s s'} (h : setPreview node image maxPx now s = .ok s') :
    s'.blobs = s.blobs := by
  simp only [setPreview, requireKey] at h; chunk_same h
theorem useAsContainerPreview_blobs {node now s s'} (h : useAsContainerPreview node now s = .ok s') :
    s'.blobs = s.blobs := by
  simp only [useAsContainerPreview, requireKey] at h; chunk_same h
theorem removePreviews_blobs {node s s'} (h : removePreviews node s = .ok s') : s'.blobs = s.blobs := by
  simp only [removePreviews] at h; chunk_same h
theorem signVersion_blobs {file version sid signer publicKey now s s'}
    (h : signVersion file version sid signer publicKey now s = .ok s') : s'.blobs = s.blobs := by
  simp only [signVersion] at h; chunk_same h
theorem signContainer_blobs {sid signer publicKey now s s'}
    (h : signContainer sid signer publicKey now s = .ok s') : s'.blobs = s.blobs := by
  simp only [signContainer] at h; chunk_same h
theorem addKey_blobs {wid secret label dataKey keyId now s s'}
    (h : addKey wid secret label dataKey keyId now s = .ok s') : s'.blobs = s.blobs := by
  simp only [addKey] at h; chunk_same h
theorem unlock_blobs {secret s s'} (h : unlock secret s = .ok s') : s'.blobs = s.blobs := by
  simp only [unlock] at h; chunk_same h
theorem lock_blobs {s s'} (h : lock s = .ok s') : s'.blobs = s.blobs := by
  simp only [lock] at h; chunk_same h
theorem removeKey_blobs {wid s s'} (h : removeKey wid s = .ok s') : s'.blobs = s.blobs := by
  simp only [removeKey] at h; chunk_same h
theorem copy_blobs {id parent name ids now s s'} (h : copy id parent name ids now s = .ok s') :
    s'.blobs = s.blobs := by
  simp only [copy, requireKey] at h
  generalize assignIds (s.copyPlan (s.nodes.length + 1) id) ids = plan at h
  chunk_same h

theorem copiedVersion_blob {s : State} {now : Time} {e : Node × Id × Option Id} {v : Version}
    (h : copiedVersion s now e = some v) : ∃ w ∈ s.versions, v.blob = w.blob := by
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
      exact ⟨w, List.mem_of_find?_eq_some ha, by rw [← h]⟩

/-- A blob that some version uses passes the filter of `sealNode`. -/
theorem mem_filter_used {B : List Blob} {A : Blob → Bool} {vs : List Version} {b : Blob} (hb : b ∈ B)
    {v : Version} (hv : v ∈ vs) (hh : v.blob = b.hash) :
    b ∈ B.filter (fun b => !A b || vs.any (·.blob == b.hash)) :=
  List.mem_filter.2 ⟨hb, by
    simp only [Bool.or_eq_true]
    exact .inr (List.any_eq_true.2 ⟨v, hv, by simp [hh]⟩)⟩

theorem BlobInv.sealNode {id s s'} (bi : BlobInv s) (h : sealNode id s = .ok s') : BlobInv s' := by
  obtain ⟨-, hv, hb⟩ := sealNode_shape h
  have hc := sealNode_chunk h
  refine ⟨fun v' hv' => ?_, fun b hb' => ?_⟩
  · have hv'' := hv'
    rw [hv] at hv'
    obtain ⟨v, hvm, rfl⟩ := List.mem_map.1 hv'
    obtain ⟨b0, hb0, hb0h⟩ := bi.found v hvm
    rw [hv] at hv''
    cases hcv : (((s.subtree id).map (·.id)).contains v.node && !v.sealed)
    · simp only [hcv, Bool.false_eq_true, ↓reduceIte] at hv'' ⊢
      exact ⟨b0, by rw [hb]; exact mem_filter_used (List.mem_append_left _ hb0) hv'' (by simp [hb0h]),
        hb0h⟩
    · simp only [hcv, ↓reduceIte] at hv'' ⊢
      cases hf : s.blobs.find? (·.hash == v.blob) with
      | none => exact absurd (List.find?_eq_none.1 hf b0 hb0) (by simp [hb0h])
      | some b1 =>
        simp only [hf, Option.map_some, Option.getD_some] at hv'' ⊢
        by_cases hany : s.blobs.any (·.hash == (b1.sealWith s.dataKey).hash) = true
        · obtain ⟨b3, hb3, hb3h⟩ := List.any_eq_true.1 hany
          have hb3h' : b3.hash = (b1.sealWith s.dataKey).hash := by simpa using hb3h
          refine ⟨b3, ?_, hb3h'⟩
          rw [hb]
          exact mem_filter_used (List.mem_append_left _ hb3) hv'' (by simp [hb3h'])
        · refine ⟨b1.sealWith s.dataKey, ?_, rfl⟩
          rw [hb]
          refine mem_filter_used (List.mem_append_right _ (List.mem_eraseDups.2 (List.mem_filter.2
            ⟨List.mem_map.2 ⟨v, List.mem_filter.2 ⟨hvm, hcv⟩, by simp [hf]⟩, by simpa using hany⟩))) hv'' rfl
  · rw [hb] at hb'
    obtain ⟨hb1, -⟩ := List.mem_filter.1 hb'
    rw [hc]
    rcases List.mem_append.1 hb1 with h1 | h1
    · exact bi.chunks b h1
    · obtain ⟨h2, -⟩ := List.mem_filter.1 (List.mem_eraseDups.1 h1)
      obtain ⟨v, -, rfl⟩ := List.mem_map.1 h2
      cases hf : s.blobs.find? (·.hash == v.blob) with
      | none =>
        have h0 : (default : Blob).size = 0 := rfl
        have h1 : (default : Blob).chunks = [] := rfl
        simp [h0, h1, chunkSizes]
      | some b1 =>
        simp only [Option.map_some, Option.getD_some]
        exact bi.chunks b1 (List.mem_of_find?_eq_some hf)

theorem rekey_blobs {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s') :
    s'.versions = s.versions.map (fun v => { v with blob := (match s.blobs.find? (·.hash == v.blob) with
      | some b => if b.sealed then (b.sealWith dataKey.bytes).hash else v.blob
      | none => v.blob) }) ∧
    s'.blobs = s.blobs.map (fun b => if b.sealed then b.sealWith dataKey.bytes else b) := by
  simp only [rekey, requireKey] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl⟩)

theorem BlobInv.rekey {wid secret label dataKey keyId now s s'} (bi : BlobInv s)
    (h : rekey wid secret label dataKey keyId now s = .ok s') : BlobInv s' := by
  obtain ⟨hv, hb⟩ := rekey_blobs h
  have hc := rekey_chunk h
  refine ⟨fun v' hv' => ?_, fun b hb' => ?_⟩
  · rw [hv] at hv'
    obtain ⟨v, hvm, rfl⟩ := List.mem_map.1 hv'
    obtain ⟨b0, hb0, hb0h⟩ := bi.found v hvm
    cases hf : s.blobs.find? (·.hash == v.blob) with
    | none => exact absurd (List.find?_eq_none.1 hf b0 hb0) (by simp [hb0h])
    | some b1 =>
      have hb1 := List.mem_of_find?_eq_some hf
      have hb1h : b1.hash = v.blob := by simpa using List.find?_some hf
      refine ⟨if b1.sealed then b1.sealWith dataKey.bytes else b1, by rw [hb]; exact List.mem_map_of_mem hb1, ?_⟩
      cases hs : b1.sealed <;> simp [hs, hb1h]
  · rw [hb] at hb'
    obtain ⟨b0, hb0, rfl⟩ := List.mem_map.1 hb'
    rw [hc]
    have := bi.chunks b0 hb0
    cases hs : b0.sealed <;> simp [Blob.sealWith, this]

/-- Every operation keeps every version's blob and the chunks of every blob. -/
theorem op_blobInv {op : Op} {s s' : State} (bi : BlobInv s) (h : op.apply s = .ok s') : BlobInv s' := by
  cases op with
  | createFolder | createFile | createSealed =>
    obtain ⟨-, -, rfl⟩ := createNode_ok h; exact bi.of_eq rfl rfl rfl
  | rename => rcases rename_checks h with rfl | ⟨_, _, _, _, _, rfl⟩ <;> exact bi.of_eq rfl rfl rfl
  | move => rcases move_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, rfl⟩ <;> exact bi.of_eq rfl rfl rfl
  | moveAs => rcases moveAs_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, _, rfl⟩ <;> exact bi.of_eq rfl rfl rfl
  | softDelete => obtain ⟨_, _, _, rfl⟩ := softDelete_checks h; exact bi.of_eq rfl rfl rfl
  | restore => obtain ⟨_, _, _, _, _, rfl⟩ := restore_checks h; exact bi.of_eq rfl rfl rfl
  | purge => obtain ⟨-, rfl⟩ := purge_ok h; exact bi.removeNodes _
  | setDeletable => rcases setDeletable_checks h with rfl | ⟨_, _, _, rfl⟩ <;> exact bi.of_eq rfl rfl rfl
  | setWritable => rcases setWritable_checks h with rfl | ⟨_, _, _, rfl⟩ <;> exact bi.of_eq rfl rfl rfl
  | write | writeSealed =>
    obtain ⟨blob, hb, rfl⟩ := writeAs_blob h
    exact (bi.addVersion _ _ blob _ _ _ _ hb).removeVersions _
  | setHead => rcases setHead_shape h with rfl | ⟨_, _, _, _, _, _, _, rfl⟩ <;> exact bi.of_eq rfl rfl rfl
  | revert =>
    obtain ⟨blob, _, hb, rfl⟩ := revert_blob h
    exact (bi.addVersion _ _ blob _ _ _ _ (bi.chunks blob hb)).removeVersions _
  | setProperty => exact bi.of_eq (setProperty_same h).2.1 (setProperty_blobs h) (op_chunkSize h)
  | removeProperty => exact bi.of_eq (removeProperty_same h).2.1 (removeProperty_blobs h) (op_chunkSize h)
  | setNodeProperty => exact bi.of_eq (setNodeProperty_same h).2.1 (setNodeProperty_blobs h) (op_chunkSize h)
  | removeNodeProperty => exact bi.of_eq (removeNodeProperty_same h).2.1 (removeNodeProperty_blobs h) (op_chunkSize h)
  | registerExtension => exact bi.of_eq (registerExtension_same h).2.1 (registerExtension_blobs h) (op_chunkSize h)
  | removeExtension => exact bi.of_eq (removeExtension_same h).2.1 (removeExtension_blobs h) (op_chunkSize h)
  | softDeleteVersion =>
    obtain ⟨_, _, _, _, _, _, rfl⟩ := softDeleteVersion_shape h
    exact bi.setVersionDeleted _ _
  | restoreVersion => rw [restoreVersion_shape h]; exact bi.setVersionDeleted _ _
  | setKeepCopies file value now =>
    rcases setKeepCopies_shape h with rfl | rfl
    · exact bi
    · have bi1 : BlobInv (s.modify file fun n => { n with keepCopies := value, changedAt := now }) :=
        bi.of_eq rfl rfl rfl
      exact bi1.removeVersions _
  | emptyTrash => rw [emptyTrash_eq h]; exact (bi.removeNodes _).removeVersions _
  | gcBlobs =>
    rw [gcBlobs_eq h]
    refine ⟨fun v hv => ?_, fun b hb => bi.chunks b (List.mem_filter.1 hb).1⟩
    obtain ⟨b, h1, h2⟩ := bi.found v hv
    exact ⟨b, List.mem_filter.2 ⟨h1, List.any_eq_true.2 ⟨v, hv, by simp [h2]⟩⟩, h2⟩
  | setPreview => exact bi.of_eq (setPreview_same h).2.1 (setPreview_blobs h) (op_chunkSize h)
  | useAsContainerPreview =>
    exact bi.of_eq (useAsContainerPreview_same h).2.1 (useAsContainerPreview_blobs h) (op_chunkSize h)
  | removePreviews => exact bi.of_eq (removePreviews_same h).2.1 (removePreviews_blobs h) (op_chunkSize h)
  | signVersion => exact bi.of_eq (signVersion_same h).2.1 (signVersion_blobs h) (op_chunkSize h)
  | signContainer => exact bi.of_eq (signContainer_same h).2.1 (signContainer_blobs h) (op_chunkSize h)
  | verify => exact verify_ok h ▸ bi
  | addKey => exact bi.of_eq (addKey_same h).2.1 (addKey_blobs h) (op_chunkSize h)
  | unlock => exact bi.of_eq (unlock_same h).2.1 (unlock_blobs h) (op_chunkSize h)
  | lock => exact bi.of_eq (lock_same h).2.1 (lock_blobs h) (op_chunkSize h)
  | removeKey => exact bi.of_eq (removeKey_same h).2.1 (removeKey_blobs h) (op_chunkSize h)
  | copy =>
    obtain ⟨hvs, -, -⟩ := copy_rest h
    rw [copyVersions_eq] at hvs
    refine bi.mono (fun v' hv' => ?_) (copy_blobs h) (op_chunkSize h)
    rw [hvs] at hv'
    rcases List.mem_append.1 hv' with hv' | hv'
    · exact ⟨v', hv', rfl⟩
    · obtain ⟨e, -, he⟩ := List.mem_filterMap.1 hv'
      exact copiedVersion_blob he
  | sealNode => exact bi.sealNode h
  | rekey => exact bi.rekey h
  | createFileWithContent =>
    obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
    have bi1 : BlobInv s1 := by obtain ⟨-, -, rfl⟩ := createNode_ok h1; exact bi.of_eq rfl rfl rfl
    obtain ⟨blob, hb, rfl⟩ := writeAs_blob h2
    exact (bi1.addVersion _ _ blob _ _ _ _ hb).removeVersions _

theorem empty_blobInv (now : Time) (chunkSize : Nat) : BlobInv (State.empty now chunkSize) :=
  ⟨by simp [State.empty], by simp [State.empty]⟩

theorem reachable_blobInv {s : State} (h : Reachable s) : BlobInv s := by
  induction h with
  | empty now chunkSize _ => exact empty_blobInv now chunkSize
  | step _ _ hop ih => exact op_blobInv ih hop

/-- In every container every version's blob exists (that check of
`versionsValid`) and every blob is split into chunks of the chunk size (that
check of `blobsValid`). -/
theorem reachable_blobs_wellFormed {s : State} (h : Reachable s) :
    s.versions.all (fun v => s.blobs.any (·.hash == v.blob)) = true ∧
    s.blobs.all (fun b => b.chunks == chunkSizes s.chunkSize b.size) = true := by
  have bi := reachable_blobInv h
  refine ⟨?_, ?_⟩
  · simp only [List.all_eq_true, List.any_eq_true, beq_iff_eq]
    exact bi.found
  · simp only [List.all_eq_true, beq_iff_eq]
    exact bi.chunks

end Amqhora
