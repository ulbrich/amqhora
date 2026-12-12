/-
Amqhora specification: sealing keeps every version's plain content.

`VersionsKept` (`Proofs.lean`) compares a version's description; sealing
changes its blob's hash and `sealed`. The theorems here show that the plain
content the version's blob holds is the same before and after `sealNode` and
`rekey`.

The model's hashes are SHA-256 and HMAC-SHA-256 for real, so a collision
cannot be ruled out by proof. Each theorem therefore assumes what the checks
of `State.wellFormed` see: every version's blob exists before, blob hashes
are unique after (`blobsValid`), and, for `sealNode`, no blob already
carries the MAC of another blob's content.
-/
import Amqhora.Proofs

namespace Amqhora

/-- The plain content of a version: that of the blob it points to. -/
def State.plainContent (s : State) (v : Version) : Option String :=
  (s.blobs.find? (·.hash == v.blob)).map (·.content)

theorem find?_hash_of_mem {l : List Blob} (hl : (l.map (·.hash)).Nodup) {b : Blob} (hb : b ∈ l) {h : Hash}
    (hh : b.hash = h) : l.find? (·.hash == h) = some b := by
  induction l with
  | nil => simp at hb
  | cons x xs ih =>
    simp only [List.map_cons, List.nodup_cons, List.mem_map] at hl
    rw [List.find?_cons]
    rcases List.mem_cons.1 hb with rfl | hb'
    · simp [hh]
    · have : (x.hash == h) = false := by
        simp only [beq_eq_false_iff_ne]
        rintro rfl; exact hl.1 ⟨b, hb', hh⟩
      rw [this]; exact ih hl.2 hb'

theorem find?_hash_exists {l : List Blob} {h : Hash} (he : ∃ b ∈ l, b.hash = h) :
    ∃ b, l.find? (·.hash == h) = some b := by
  have : (l.find? (·.hash == h)).isSome := by
    rw [List.find?_isSome]; obtain ⟨b, hb, rfl⟩ := he; exact ⟨b, hb, by simp⟩
  exact Option.isSome_iff_exists.1 this

/-- `rekey` keeps the plain content of every version. -/
theorem rekey_keeps_plain {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s')
    (hblobs : ∀ v ∈ s.versions, ∃ b ∈ s.blobs, b.hash = v.blob)
    (huniq : (s'.blobs.map (·.hash)).Nodup) :
    ∀ v ∈ s.versions, ∃ v' ∈ s'.versions, v'.content = v.content ∧ s'.plainContent v' = s.plainContent v := by
  simp only [rekey] at h
  op_cases h
  all_goals (
    subst h
    intro v hv
    refine ⟨_, List.mem_map_of_mem hv, rfl, ?_⟩
    obtain ⟨b0, hb0⟩ := find?_hash_exists (hblobs v hv)
    have hb0m := List.mem_of_find?_eq_some hb0
    have hb0h : b0.hash = v.blob := by simpa using List.find?_some hb0
    simp only [State.plainContent, hb0, Option.map_some]
    rw [find?_hash_of_mem huniq (List.mem_map_of_mem hb0m)]
    · split <;> rfl
    · split <;> simp_all [Blob.sealWith])

/-- The versions and blobs after `sealNode`. -/
theorem sealNode_shape {id s s'} (h : sealNode id s = .ok s') :
    s'.dataKey = s.dataKey ∧
    s'.versions = s.versions.map (fun v =>
      if ((s.subtree id).map (·.id)).contains v.node && !v.sealed then
        { v with blob := (((s.blobs.find? (·.hash == v.blob)).map (Blob.sealWith s.dataKey)).getD default).hash,
                 sealed := true }
      else v) ∧
    s'.blobs = (s.blobs ++ (((s.versions.filter fun v => ((s.subtree id).map (·.id)).contains v.node && !v.sealed).map
        fun v => ((s.blobs.find? (·.hash == v.blob)).map (Blob.sealWith s.dataKey)).getD default).filter
          fun b => !s.blobs.any (·.hash == b.hash)).eraseDups).filter (fun b =>
      !((s.versions.filter fun v => ((s.subtree id).map (·.id)).contains v.node && !v.sealed).any
          (·.blob == b.hash)) ||
        (s.versions.map (fun v =>
          if ((s.subtree id).map (·.id)).contains v.node && !v.sealed then
            { v with blob := (((s.blobs.find? (·.hash == v.blob)).map (Blob.sealWith s.dataKey)).getD default).hash,
                     sealed := true }
          else v)).any (·.blob == b.hash)) := by
  obtain ⟨hc, h⟩ := runChecks_ok_iff.1 h
  have : (s.find? id).isNone = false :=
    hc (existsCheck "id" id s) (by simp only [sealNode.checks, List.cons_append, List.mem_cons, true_or])
  split at h
  · subst h; exact ⟨rfl, rfl, rfl⟩
  · simp_all


/-- `sealNode` keeps the plain content of every version. -/
theorem sealNode_keeps_plain {id s s'} (h : sealNode id s = .ok s')
    (hblobs : ∀ v ∈ s.versions, ∃ b ∈ s.blobs, b.hash = v.blob)
    (huniq : (s'.blobs.map (·.hash)).Nodup)
    (hmac : ∀ b ∈ s.blobs, ∀ c ∈ s.blobs, b.hash = contentMac s.dataKey c.content → b.content = c.content) :
    ∀ v ∈ s.versions, ∃ v' ∈ s'.versions, v'.content = v.content ∧ s'.plainContent v' = s.plainContent v := by
  obtain ⟨-, hvs, hbs⟩ := sealNode_shape h
  intro v hv
  obtain ⟨b0, hb0⟩ := find?_hash_exists (hblobs v hv)
  have hb0m := List.mem_of_find?_eq_some hb0
  have hb0h : b0.hash = v.blob := by simpa using List.find?_some hb0
  rw [hvs]
  refine ⟨_, List.mem_map_of_mem hv, by split <;> rfl, ?_⟩
  generalize hP : (((s.subtree id).map (·.id)).contains v.node && !v.sealed) = P at hbs
  -- a blob of the result with the hash the version points to, and the content of `b0`
  suffices H : ∃ b ∈ s'.blobs, b.hash = (if P = true then
        (((s.blobs.find? (·.hash == v.blob)).map (Blob.sealWith s.dataKey)).getD default).hash else v.blob) ∧
      b.content = b0.content by
    obtain ⟨b, hb, hbh, hbc⟩ := H
    have : (if P = true then
        { v with blob := (((s.blobs.find? (·.hash == v.blob)).map (Blob.sealWith s.dataKey)).getD default).hash,
                 sealed := true }
        else v).blob = b.hash := by rw [hbh]; split <;> rfl
    simp only [State.plainContent]
    rw [this, find?_hash_of_mem huniq hb rfl, hb0]; simp [hbc]
  have keep : ∀ b, b ∈ s.blobs ++ (((s.versions.filter fun v => ((s.subtree id).map (·.id)).contains v.node &&
      !v.sealed).map fun v => ((s.blobs.find? (·.hash == v.blob)).map (Blob.sealWith s.dataKey)).getD default).filter
        fun b => !s.blobs.any (·.hash == b.hash)).eraseDups →
      b.hash = (if P = true then
        (((s.blobs.find? (·.hash == v.blob)).map (Blob.sealWith s.dataKey)).getD default).hash else v.blob) →
      b ∈ s'.blobs := by
    intro b hb hbh
    rw [hbs]
    refine List.mem_filter.2 ⟨hb, ?_⟩
    simp only [Bool.or_eq_true]
    refine .inr (List.any_eq_true.2 ⟨_, List.mem_map_of_mem hv, ?_⟩)
    rw [hP, hbh]
    split <;> simp
  cases P with
  | true =>
    simp only [ite_true, hb0, Option.map_some, Option.getD_some] at keep ⊢
    by_cases hex : ∃ b ∈ s.blobs, b.hash = (Blob.sealWith s.dataKey b0).hash
    · obtain ⟨b, hb, hbh⟩ := hex
      exact ⟨b, keep b (List.mem_append_left _ hb) hbh, hbh, hmac b hb b0 hb0m hbh⟩
    · refine ⟨Blob.sealWith s.dataKey b0, keep _ (List.mem_append_right _ ?_) rfl, rfl, rfl⟩
      rw [List.mem_eraseDups]
      refine List.mem_filter.2 ⟨List.mem_map.2 ⟨v, List.mem_filter.2 ⟨hv, hP⟩, by simp [hb0]⟩, ?_⟩
      simp only [Bool.not_eq_true', List.any_eq_false, beq_iff_eq]
      intro b hb hbh; exact hex ⟨b, hb, hbh⟩
  | false =>
    simp only [Bool.false_eq_true, ite_false] at keep ⊢
    exact ⟨b0, keep b0 (List.mem_append_left _ hb0m) hb0h, hb0h, rfl⟩

end Amqhora
