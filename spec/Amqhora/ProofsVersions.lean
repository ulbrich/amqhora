/-
Amqhora specification: proofs that every operation keeps versions and heads
valid.

`VersionInv` collects these invariants as propositions: node and version IDs
are unique, also across both; no version carries the ID of a hard-deleted
node or version; every version belongs to an existing file; only files have
a head, and it is a version of their own that is not in the trash; a node
without a head has no versions. Every operation keeps it, together with
`TreeInv` (`op_versionInv`), so every container has it
(`reachable_versions_wellFormed`), and with it the Boolean checks `idsUnique`,
`noTombstonedVersions` and `headsValid` of `State.wellFormed`.
-/
import Amqhora.ProofsTree
import Amqhora.ProofsContent

namespace Amqhora

theorem eraseDups_of_nodup {α} [BEq α] [LawfulBEq α] : ∀ {l : List α}, l.Nodup → l.eraseDups = l
  | [], _ => rfl
  | a :: as, h => by
    rw [List.eraseDups_cons]
    have ⟨ha, has⟩ := List.nodup_cons.1 h
    have : as.filter (fun b => !b == a) = as := by
      rw [List.filter_eq_self]; intro b hb; simp only [Bool.not_eq_true', beq_eq_false_iff_ne]
      rintro rfl; exact ha hb
    rw [this, eraseDups_of_nodup has]

/-- The invariants of versions and heads. -/
structure VersionInv (s : State) : Prop where
  ids : (s.nodes.map (·.id) ++ s.versions.map (·.id)).Nodup
  buried : ∀ v ∈ s.versions, v.id ∉ s.tombstones ∧ v.id ∉ s.versionTombstones.map (·.id)
  files : ∀ v ∈ s.versions, ∃ n ∈ s.nodes, n.id = v.node ∧ n.kind = .file
  heads : ∀ n ∈ s.nodes, ∀ h, n.head = some h →
    n.kind = .file ∧ ∃ v ∈ s.versions, v.id = h ∧ v.node = n.id ∧ v.deletedAt = none
  noHead : ∀ n ∈ s.nodes, n.head = none → ∀ v ∈ s.versions, v.node ≠ n.id

section
variable {s : State} (vinv : VersionInv s)
include vinv

theorem VersionInv.versionIds : (s.versions.map (·.id)).Nodup := (List.nodup_append.1 vinv.ids).2.1

theorem VersionInv.findVersion {v : Version} (hv : v ∈ s.versions) : s.findVersion? v.id = some v := by
  cases h : s.findVersion? v.id with
  | none =>
    simp only [State.findVersion?, List.find?_eq_none] at h
    exact absurd (by simp) (h v hv)
  | some w =>
    simp only [State.findVersion?] at h
    have hw := List.mem_of_find?_eq_some h
    have := List.find?_some h
    rw [eq_of_key_eq (·.id) vinv.versionIds hw hv (by simpa using this)]

theorem VersionInv.idsUnique : s.idsUnique = true := by
  simp only [State.idsUnique, beq_iff_eq]
  rw [eraseDups_of_nodup vinv.ids]

theorem VersionInv.noTombstonedVersions : s.noTombstonedVersions = true := by
  simp only [State.noTombstonedVersions, State.idBuried, List.all_eq_true, Bool.not_eq_true',
    Bool.or_eq_false_iff, List.any_eq_false, beq_iff_eq]
  intro v hv
  obtain ⟨h1, h2⟩ := vinv.buried v hv
  refine ⟨by simpa using h1, fun t ht heq => h2 (List.mem_map.2 ⟨t, ht, heq⟩)⟩

theorem VersionInv.headsValid : s.headsValid = true := by
  simp only [State.headsValid, List.all_eq_true]
  intro n hn
  cases hh : n.head with
  | none =>
    simp only [bne_iff_ne, ne_eq, Bool.or_eq_true, List.isEmpty_iff,
      State.versionsOf, List.filter_eq_nil_iff, beq_iff_eq]
    exact .inr (vinv.noHead n hn hh)
  | some h =>
    obtain ⟨hk, v, hv, hid, hnode, hd⟩ := vinv.heads n hn h hh
    subst hid
    simp [vinv.findVersion hv, hk, hnode, hd]

/-- The first check of `versionsValid`: every version belongs to an existing file. -/
theorem VersionInv.versionsOnFiles (inv : TreeInv s) :
    s.versions.all (fun v => (s.find? v.node).any (·.kind == .file)) = true := by
  simp only [List.all_eq_true]
  intro v hv
  obtain ⟨n, hn, hid, hk⟩ := vinv.files v hv
  rw [← hid, find?_of_mem inv.ids hn]
  simp [hk]

end

/-! ### Changes that keep IDs, kinds, heads and trash states -/

/-- Nodes and versions relabelled, keeping IDs, kinds, heads, the files of
versions, and not putting a version into the trash. -/
theorem VersionInv.map {s s' : State} (vinv : VersionInv s) (f : Node → Node) (g : Version → Version)
    (hn : s'.nodes = s.nodes.map f) (hf : ∀ n, (f n).id = n.id ∧ (f n).kind = n.kind ∧ (f n).head = n.head)
    (hv : s'.versions = s.versions.map g)
    (hg : ∀ v, (g v).id = v.id ∧ (g v).node = v.node ∧ (v.deletedAt = none → (g v).deletedAt = none))
    (ht : s'.tombstones = s.tombstones) (hvt : s'.versionTombstones = s.versionTombstones) : VersionInv s' := by
  have hfid : ((·.id) ∘ f) = (·.id : Node → Id) := funext fun n => (hf n).1
  have hgid : ((·.id) ∘ g) = (·.id : Version → Id) := funext fun v => (hg v).1
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · rw [hn, hv, List.map_map, List.map_map, hfid, hgid]; exact vinv.ids
  · intro v' hv'
    rw [hv] at hv'
    obtain ⟨v, hv, rfl⟩ := List.mem_map.1 hv'
    rw [ht, hvt, (hg v).1]; exact vinv.buried v hv
  · intro v' hv'
    rw [hv] at hv'
    obtain ⟨v, hv, rfl⟩ := List.mem_map.1 hv'
    obtain ⟨n, hn', hid, hk⟩ := vinv.files v hv
    exact ⟨f n, hn ▸ List.mem_map_of_mem hn', by rw [(hf n).1, hid, (hg v).2.1], by rw [(hf n).2.1, hk]⟩
  · intro n' hn' h hh
    rw [hn] at hn'
    obtain ⟨n, hn1, rfl⟩ := List.mem_map.1 hn'
    rw [(hf n).2.2] at hh
    obtain ⟨hk, v, hv1, hid, hnode, hd⟩ := vinv.heads n hn1 h hh
    refine ⟨(hf n).2.1 ▸ hk, g v, hv ▸ List.mem_map_of_mem hv1, (hg v).1.trans hid, ?_, (hg v).2.2 hd⟩
    rw [(hg v).2.1, hnode, (hf n).1]
  · intro n' hn' hh v' hv'
    rw [hn] at hn'
    obtain ⟨n, hn1, rfl⟩ := List.mem_map.1 hn'
    rw [hv] at hv'
    obtain ⟨v, hv1, rfl⟩ := List.mem_map.1 hv'
    rw [(hg v).2.1, (hf n).1]
    exact vinv.noHead n hn1 ((hf n).2.2 ▸ hh) v hv1

/-- A change of one node that keeps its ID, kind and head. -/
theorem VersionInv.modify {s : State} (vinv : VersionInv s) (x : Id) (g : Node → Node)
    (hg : ∀ n, (g n).id = n.id ∧ (g n).kind = n.kind ∧ (g n).head = n.head) : VersionInv (s.modify x g) := by
  refine vinv.map _ (fun v => v) rfl ?_ (by simp [State.modify]) (fun v => ⟨rfl, rfl, id⟩) rfl rfl
  intro n; split
  · exact hg n
  · exact ⟨rfl, rfl, rfl⟩

theorem VersionInv.of_eq {s s' : State} (vinv : VersionInv s) (hn : s'.nodes = s.nodes)
    (hv : s'.versions = s.versions) (ht : s'.tombstones = s.tombstones)
    (hvt : s'.versionTombstones = s.versionTombstones) : VersionInv s' :=
  vinv.map (fun n => n) (fun v => v) (by simp [hn]) (fun _ => ⟨rfl, rfl, rfl⟩) (by simp [hv])
    (fun _ => ⟨rfl, rfl, id⟩) ht hvt


theorem VersionInv.nodeIds {s : State} (vinv : VersionInv s) : NodeIdsUnique s := (List.nodup_append.1 vinv.ids).1

theorem VersionInv.not_node {s : State} (vinv : VersionInv s) {v : Version} (hv : v ∈ s.versions) {n : Node}
    (hn : n ∈ s.nodes) : n.id ≠ v.id :=
  (List.nodup_append.1 vinv.ids).2.2 _ (List.mem_map_of_mem hn) _ (List.mem_map_of_mem hv)

/-! ### Removing versions and nodes -/

/-- Hard-deleting versions that no head points to. -/
theorem VersionInv.removeVersions {s : State} (vinv : VersionInv s) (ids : List Id)
    (hh : ∀ n ∈ s.nodes, ∀ h, n.head = some h → ids.contains h = false) :
    VersionInv (s.removeVersions ids) := by
  have hmem : ∀ {v'}, v' ∈ (s.removeVersions ids).versions → ∃ v ∈ s.versions, ids.contains v.id = false ∧
      v'.id = v.id ∧ v'.node = v.node ∧ v'.deletedAt = v.deletedAt := by
    intro v' h
    simp only [State.removeVersions, List.mem_map, List.mem_filter, Bool.not_eq_true'] at h
    obtain ⟨v, ⟨hv, hc⟩, rfl⟩ := h
    exact ⟨v, hv, hc, rfl, rfl, rfl⟩
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · simp only [State.removeVersions, List.map_map]
    refine vinv.ids.sublist (List.Sublist.append_left ?_ _)
    have : ((·.id) ∘ fun v : Version => { v with parent := s.survivingParent ids s.versions.length v.parent }) =
      (·.id) := rfl
    rw [this]
    exact List.filter_sublist.map _
  · intro v' hv'
    obtain ⟨v, hv, hc, hid, -, -⟩ := hmem hv'
    obtain ⟨h1, h2⟩ := vinv.buried v hv
    refine ⟨hid ▸ h1, ?_⟩
    simp only [State.removeVersions, List.map_append, List.mem_append, not_or, List.map_map]
    refine ⟨hid ▸ h2, ?_⟩
    intro hm
    obtain ⟨w, hw, hwid⟩ := List.mem_map.1 hm
    have := (List.mem_filter.1 hw).2
    simp only [Function.comp_apply, Version.tombstone] at hwid
    rw [hwid, hid, hc] at this
    cases this
  · intro v' hv'
    obtain ⟨v, hv, -, -, hnode, -⟩ := hmem hv'
    rw [hnode]; exact vinv.files v hv
  · intro n hn h hhd
    obtain ⟨hk, v, hv, hid, hnode, hd⟩ := vinv.heads n hn h hhd
    refine ⟨hk, _, List.mem_map_of_mem (List.mem_filter.2 ⟨hv, ?_⟩), hid, hnode, hd⟩
    simp [← hid ▸ hh n hn h hhd]
  · intro n hn hhd v' hv'
    obtain ⟨v, hv, -, -, hnode, -⟩ := hmem hv'
    rw [hnode]; exact vinv.noHead n hn hhd v hv

/-- Hard-deleting nodes with their versions. -/
theorem VersionInv.removeNodes {s : State} (vinv : VersionInv s) (ids : List Id)
    (hids : ∀ i ∈ ids, ∃ n ∈ s.nodes, n.id = i) : VersionInv (s.removeNodes ids) := by
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · simp only [State.removeNodes]
    exact vinv.ids.sublist (List.Sublist.append (List.filter_sublist.map _) (List.filter_sublist.map _))
  · intro v hv
    simp only [State.removeNodes, List.mem_filter, Bool.not_eq_true'] at hv
    obtain ⟨h1, h2⟩ := vinv.buried v hv.1
    simp only [State.removeNodes, List.mem_append, List.map_append, not_or, List.map_map]
    refine ⟨⟨h1, fun hi => ?_⟩, h2, fun hm => ?_⟩
    · obtain ⟨n, hn, hni⟩ := hids _ hi
      exact vinv.not_node hv.1 hn hni
    · obtain ⟨w, hw, hwid⟩ := List.mem_map.1 hm
      have hw' := List.mem_filter.1 hw
      simp only [Function.comp_apply, Version.tombstone] at hwid
      have := eq_of_key_eq (·.id) vinv.versionIds hw'.1 hv.1 hwid
      subst this
      rw [hw'.2] at hv; cases hv.2
  · intro v hv
    simp only [State.removeNodes, List.mem_filter, Bool.not_eq_true'] at hv
    obtain ⟨n, hn, hid, hk⟩ := vinv.files v hv.1
    exact ⟨n, List.mem_filter.2 ⟨hn, by simp only [hid, hv.2, Bool.not_false]⟩, hid, hk⟩
  · intro n hn h hhd
    simp only [State.removeNodes, List.mem_filter, Bool.not_eq_true'] at hn
    obtain ⟨hk, v, hv, hid, hnode, hd⟩ := vinv.heads n hn.1 h hhd
    exact ⟨hk, v, List.mem_filter.2 ⟨hv, by simp only [hnode, hn.2, Bool.not_false]⟩, hid, hnode, hd⟩
  · intro n hn hhd v hv
    simp only [State.removeNodes, List.mem_filter] at hn hv
    exact vinv.noHead n hn.1 hhd v hv.1

/-- Pruning never removes a head. -/
theorem VersionInv.pruned_no_head {s : State} (vinv : VersionInv s) (file : Id) :
    ∀ n ∈ s.nodes, ∀ h, n.head = some h → (s.pruned file).contains h = false := by
  intro n hn h hhd
  obtain ⟨-, w, hw, hwid, hwnode, -⟩ := vinv.heads n hn h hhd
  unfold State.pruned
  cases hf : s.find? file with
  | none => rfl
  | some nf =>
    simp only
    cases hk : nf.keepCopies with
    | none => rfl
    | some k =>
      simp only [Bool.eq_false_iff, ne_eq, List.contains_iff_mem, List.mem_map, List.mem_filter, not_exists,
        not_and, Bool.and_eq_true, Bool.not_eq_true']
      intro v hv hvid
      obtain ⟨⟨hvf, hvl⟩, hvk, -⟩ := hv
      have hvf' := List.mem_filter.1 hvf
      have hvw := eq_of_key_eq (·.id) vinv.versionIds hvf'.1 hw (hvid.trans hwid.symm)
      subst hvw
      have hnf : nf = n := eq_of_id_eq vinv.nodeIds (find?_mem hf).1 hn
        ((find?_mem hf).2.trans ((beq_iff_eq.1 hvf'.2).symm.trans hwnode))
      subst hnf
      refine hvk (List.mem_flatMap.2 ⟨v, List.mem_filter.2 ⟨List.mem_filter.2 ⟨hvf, hvl⟩, ?_⟩,
        List.mem_cons_self ..⟩)
      simp [hhd, ← hvid]

theorem VersionInv.prune {s : State} (vinv : VersionInv s) (file : Id) : VersionInv (prune file s) :=
  vinv.removeVersions _ (vinv.pruned_no_head file)


/-! ### Adding a version, moving a head, the version trash -/

/-- Pointing the head of `file` at a version of it that is not in the trash,
perhaps a new one among `extra`. -/
theorem VersionInv.setHead {s s' : State} (vinv : VersionInv s) {file : Id} {n : Node}
    (hn : s.find? file = some n) (hk : n.kind = .file) (extra : List Version)
    (hex : (s.nodes.map (·.id) ++ (s.versions ++ extra).map (·.id)).Nodup)
    (hexb : ∀ v ∈ extra, v.id ∉ s.tombstones ∧ v.id ∉ s.versionTombstones.map (·.id))
    (hexn : ∀ v ∈ extra, v.node = file) {x : Id} {w : Version} (hw : w ∈ s.versions ++ extra) (hwid : w.id = x)
    (hwn : w.node = file) (hwd : w.deletedAt = none) (now : Time)
    (hnodes : s'.nodes = (s.modify file (fun n => { n with head := some x, updatedAt := now })).nodes)
    (hvers : s'.versions = s.versions ++ extra) (ht : s'.tombstones = s.tombstones)
    (hvt : s'.versionTombstones = s.versionTombstones) : VersionInv s' := by
  obtain ⟨hnm, hnid⟩ := find?_mem hn
  have hnx : ∀ m ∈ s.nodes, m.id = file → m = n :=
    fun m hm h => eq_of_id_eq vinv.nodeIds hm hnm (h.trans hnid.symm)
  have hmem : ∀ {m'}, m' ∈ s'.nodes → ∃ m ∈ s.nodes, m'.id = m.id ∧ m'.kind = m.kind ∧
      (m.id = file → m'.head = some x) ∧ (m.id ≠ file → m'.head = m.head) := by
    intro m' hm'
    rw [hnodes] at hm'
    simp only [State.modify, List.mem_map] at hm'
    obtain ⟨m, hm, rfl⟩ := hm'
    refine ⟨m, hm, ?_, ?_, ?_, ?_⟩ <;> by_cases h : m.id = file <;> simp [h]
  have hmem' : ∀ {m}, m ∈ s.nodes → ∃ m' ∈ s'.nodes, m'.id = m.id ∧ m'.kind = m.kind := by
    intro m hm
    rw [hnodes]
    refine ⟨_, List.mem_map_of_mem hm, ?_⟩
    by_cases h : m.id = file <;> simp [h]
  have hvmem : ∀ {v}, v ∈ s'.versions → v ∈ s.versions ∨ v ∈ extra := by
    intro v hv; rw [hvers] at hv; exact List.mem_append.1 hv
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · rw [hnodes, hvers, modify_ids (f := fun n => { n with head := some x, updatedAt := now }) (fun _ => rfl)]
    exact hex
  · intro v hv
    rw [ht, hvt]
    rcases hvmem hv with hv | hv
    · exact vinv.buried v hv
    · exact hexb v hv
  · intro v hv
    rcases hvmem hv with hv | hv
    · obtain ⟨m, hm, hid, hmk⟩ := vinv.files v hv
      obtain ⟨m', hm', hid', hk'⟩ := hmem' hm
      exact ⟨m', hm', hid'.trans hid, hk'.trans hmk⟩
    · obtain ⟨m', hm', hid', hk'⟩ := hmem' hnm
      exact ⟨m', hm', by rw [hid', hnid, hexn v hv], hk'.trans hk⟩
  · intro m' hm' h hh
    obtain ⟨m, hm, hid, hmk, hf, hnf⟩ := hmem hm'
    by_cases hmf : m.id = file
    · rw [hf hmf] at hh; cases hh
      rw [hnx m hm hmf] at hmk
      exact ⟨hmk.trans hk, w, hvers ▸ hw, hwid, by rw [hwn, hid, hmf], hwd⟩
    · rw [hnf hmf] at hh
      obtain ⟨hk', v, hv, hvid, hvnode, hvd⟩ := vinv.heads m hm h hh
      exact ⟨hmk.trans hk', v, hvers ▸ List.mem_append_left _ hv, hvid, hvnode.trans hid.symm, hvd⟩
  · intro m' hm' hh v hv
    obtain ⟨m, hm, hid, -, hf, hnf⟩ := hmem hm'
    by_cases hmf : m.id = file
    · rw [hf hmf] at hh; cases hh
    · rw [hnf hmf] at hh
      rw [hid]
      rcases hvmem hv with hv | hv
      · exact vinv.noHead m hm hh v hv
      · rw [hexn v hv]; exact Ne.symm hmf

theorem VersionInv.addVersion {s : State} (vinv : VersionInv s) {file vid : Id} {n : Node}
    (hn : s.find? file = some n) (hk : n.kind = .file) (hu : s.idUsed vid = false) (hb : s.idBuried vid = false)
    (blob : Blob) (mediaType : String) (comment createdBy : Option String) (now : Time) :
    VersionInv (addVersion file vid blob mediaType comment createdBy now s) := by
  simp only [State.idUsed, Bool.or_eq_false_iff, List.any_eq_false, beq_iff_eq] at hu
  simp only [State.idBuried, Bool.or_eq_false_iff, List.any_eq_false, beq_iff_eq] at hb
  have hnode : ∀ m ∈ s.nodes, m.id ≠ vid := find?_none (by simpa using hu.1.1.1)
  refine vinv.setHead hn hk _ ?_ ?_ ?_ (List.mem_append_right _ (List.mem_singleton_self _)) rfl rfl rfl now rfl
    rfl rfl rfl
  · rw [List.map_append, List.map_singleton, ← List.append_assoc]
    refine List.nodup_append.2 ⟨vinv.ids, by simp, ?_⟩
    intro a ha b hb heq
    simp only [List.mem_singleton] at hb
    subst hb heq
    rcases List.mem_append.1 ha with ha | ha
    · obtain ⟨m, hm, hmid⟩ := List.mem_map.1 ha
      exact hnode m hm hmid
    · obtain ⟨v, hv, hvid⟩ := List.mem_map.1 ha
      exact hu.1.1.2 v hv (by simpa using hvid)
  · intro v hv
    simp only [List.mem_singleton] at hv
    subst hv
    refine ⟨by simpa using hb.1, fun hm => ?_⟩
    obtain ⟨t, ht, htid⟩ := List.mem_map.1 hm
    exact hb.2 t ht htid
  · intro v hv; simp only [List.mem_singleton] at hv; subst hv; rfl


/-- Moving a version that is no head into the trash, or any version out of it. -/
theorem VersionInv.setVersionDeleted {s : State} (vinv : VersionInv s) (version : Id) (d : Option Time)
    (hno : d = none ∨ ∀ n ∈ s.nodes, n.head ≠ some version) : VersionInv (s.setVersionDeleted version d) := by
  have hmem : ∀ {v'}, v' ∈ (s.setVersionDeleted version d).versions → ∃ v ∈ s.versions, v'.id = v.id ∧
      v'.node = v.node ∧ (v.id ≠ version → v'.deletedAt = v.deletedAt) ∧
      (v.id = version → v'.deletedAt = d) := by
    intro v' hv'
    simp only [State.setVersionDeleted, List.mem_map] at hv'
    obtain ⟨v, hv, rfl⟩ := hv'
    refine ⟨v, hv, ?_, ?_, ?_, ?_⟩ <;> by_cases h : v.id = version <;> simp [h]
  have hids : (s.setVersionDeleted version d).versions.map (·.id) = s.versions.map (·.id) := by
    simp only [State.setVersionDeleted, List.map_map]
    apply List.map_congr_left; intro v _; simp only [Function.comp_apply]; split <;> rfl
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · rw [hids]; exact vinv.ids
  · intro v' hv'
    obtain ⟨v, hv, hid, -⟩ := hmem hv'
    rw [hid]; exact vinv.buried v hv
  · intro v' hv'
    obtain ⟨v, hv, -, hnode, -⟩ := hmem hv'
    rw [hnode]; exact vinv.files v hv
  · intro n hn h hh
    obtain ⟨hk, v, hv, hid, hnode, hd⟩ := vinv.heads n hn h hh
    by_cases hvv : v.id = version
    · rcases hno with rfl | hno
      · exact ⟨hk, { v with deletedAt := none }, List.mem_map.2 ⟨v, hv, by simp [hvv]⟩, hid, hnode, rfl⟩
      · exact absurd (hh.trans (hid ▸ congrArg some hvv)) (hno n hn)
    · exact ⟨hk, v, List.mem_map.2 ⟨v, hv, by simp [hvv]⟩, hid, hnode, hd⟩
  · intro n hn hh v' hv'
    obtain ⟨v, hv, -, hnode, -⟩ := hmem hv'
    rw [hnode]; exact vinv.noHead n hn hh v hv

/-! ### What each operation does to versions -/

theorem createNode_fresh {kind id parent name sealed now s s'}
    (h : createNode kind id parent name sealed now s = .ok s') :
    s.idUsed id = false := by
  simp only [createNode, requireKey] at h
  op_cases h

theorem versionOf_ok {file version s v} (h : versionOf file version s = .ok v) :
    s.findVersion? version = some v ∧ v.node = file := by
  simp only [versionOf] at h
  op_cases h

theorem writeAs_shape {sealed file vid content mediaType comment createdBy now s s'}
    (h : writeAs sealed file vid content mediaType comment createdBy now s = .ok s') :
    ∃ n blob, s.find? file = some n ∧ n.kind = .file ∧ s.idUsed vid = false ∧ s.idBuried vid = false ∧
      s' = prune file (addVersion file vid blob mediaType comment createdBy now s) := by
  simp only [writeAs, checkWritable, checkVersionLength, requireKey] at h
  op_cases h
  all_goals exact ⟨_, (fileNode_ok ‹_›).1, (fileNode_ok ‹_›).2, _, h.symm⟩

theorem revert_shape {file version vid comment createdBy now s s'}
    (h : revert file version vid comment createdBy now s = .ok s') :
    ∃ n blob mediaType, s.find? file = some n ∧ n.kind = .file ∧ s.idUsed vid = false ∧
      s.idBuried vid = false ∧
      s' = prune file (addVersion file vid blob mediaType comment createdBy now s) := by
  simp only [revert, checkWritable, checkVersionLength, requireKey] at h
  op_cases h
  all_goals exact ⟨_, (fileNode_ok ‹_›).1, (fileNode_ok ‹_›).2, _, _, h.symm⟩

theorem setHead_shape {file version now s s'} (h : setHead file version now s = .ok s') :
    s' = s ∨ ∃ n v, s.find? file = some n ∧ n.kind = .file ∧ s.findVersion? version = some v ∧
      v.node = file ∧
      v.deletedAt = none ∧ s' = s.modify file (fun n => { n with head := some version, updatedAt := now }) := by
  simp only [setHead, checkWritable] at h
  op_cases h
  all_goals exact .inr ⟨_, (fileNode_ok ‹_›).1, (fileNode_ok ‹_›).2, _, (versionOf_ok ‹_›).1,
    (versionOf_ok ‹_›).2, by assumption⟩

theorem softDeleteVersion_shape {file version now s s'} (h : softDeleteVersion file version now s = .ok s') :
    ∃ n v, s.find? file = some n ∧ s.findVersion? version = some v ∧ v.node = file ∧ n.head ≠ some version ∧
      s' = s.setVersionDeleted version (some now) := by
  simp only [softDeleteVersion, checkWritable] at h
  op_cases h
  all_goals exact ⟨_, (fileNode_ok ‹_›).1, _, (versionOf_ok ‹_›).1, (versionOf_ok ‹_›).2, by assumption⟩

theorem restoreVersion_shape {file version s s'} (h : restoreVersion file version s = .ok s') :
    s' = s.setVersionDeleted version none := by
  simp only [restoreVersion, checkWritable] at h
  op_cases h
  all_goals exact h.symm

theorem setKeepCopies_shape {file value now s s'} (h : setKeepCopies file value now s = .ok s') :
    s' = s ∨ s' = prune file (s.modify file (fun n => { n with keepCopies := value, changedAt := now })) := by
  simp only [setKeepCopies, checkWritable] at h
  op_cases h

/-- What the operations that change neither nodes nor versions keep. -/
def SameTree (s s' : State) : Prop :=
  s'.nodes = s.nodes ∧ s'.versions = s.versions ∧ s'.tombstones = s.tombstones ∧
    s'.versionTombstones = s.versionTombstones

theorem SameTree.inv {s s' : State} (h : SameTree s s') (vinv : VersionInv s) : VersionInv s' :=
  vinv.of_eq h.1 h.2.1 h.2.2.1 h.2.2.2

macro "same_tree" h:ident : tactic => `(tactic| (
  op_cases $h:ident
  all_goals first | exact ⟨rfl, rfl, rfl, rfl⟩ | (subst $h:ident; exact ⟨rfl, rfl, rfl, rfl⟩)))

theorem setProperty_same {key value s s'} (h : setProperty key value s = .ok s') : SameTree s s' := by
  simp only [setProperty] at h; same_tree h
theorem removeProperty_same {key s s'} (h : removeProperty key s = .ok s') : SameTree s s' := by
  simp only [removeProperty] at h; same_tree h
theorem setNodeProperty_same {id key value s s'} (h : setNodeProperty id key value s = .ok s') : SameTree s s' := by
  simp only [setNodeProperty] at h; same_tree h
theorem removeNodeProperty_same {id key s s'} (h : removeNodeProperty id key s = .ok s') : SameTree s s' := by
  simp only [removeNodeProperty] at h; same_tree h
theorem registerExtension_same {name purpose owner now s s'} (h : registerExtension name purpose owner now s = .ok s') : SameTree s s' := by
  simp only [registerExtension] at h; same_tree h
theorem removeExtension_same {name s s'} (h : removeExtension name s = .ok s') : SameTree s s' := by
  simp only [removeExtension] at h; same_tree h
theorem gcBlobs_same {s s'} (h : gcBlobs s = .ok s') : SameTree s s' := by
  simp only [gcBlobs] at h; same_tree h
theorem setPreview_same {node image maxPx now s s'} (h : setPreview node image maxPx now s = .ok s') :
    SameTree s s' := by
  simp only [setPreview, requireKey] at h; same_tree h
theorem useAsContainerPreview_same {node now s s'} (h : useAsContainerPreview node now s = .ok s') :
    SameTree s s' := by
  simp only [useAsContainerPreview, requireKey] at h; same_tree h
theorem removePreviews_same {node s s'} (h : removePreviews node s = .ok s') : SameTree s s' := by
  simp only [removePreviews] at h; same_tree h
theorem signVersion_same {file version sid signer publicKey now s s'}
    (h : signVersion file version sid signer publicKey now s = .ok s') : SameTree s s' := by
  simp only [signVersion] at h; same_tree h
theorem signContainer_same {sid signer publicKey now s s'}
    (h : signContainer sid signer publicKey now s = .ok s') : SameTree s s' := by
  simp only [signContainer] at h; same_tree h
theorem addKey_same {wid secret label dataKey keyId now s s'}
    (h : addKey wid secret label dataKey keyId now s = .ok s') : SameTree s s' := by
  simp only [addKey] at h; same_tree h
theorem unlock_same {secret s s'} (h : unlock secret s = .ok s') : SameTree s s' := by
  simp only [unlock] at h; same_tree h
theorem lock_same {s s'} (h : lock s = .ok s') : SameTree s s' := by
  simp only [lock] at h; same_tree h
theorem removeKey_same {wid s s'} (h : removeKey wid s = .ok s') : SameTree s s' := by
  simp only [removeKey] at h; same_tree h

theorem sealNode_tombstones {id s s'} (h : sealNode id s = .ok s') :
    s'.tombstones = s.tombstones ∧ s'.versionTombstones = s.versionTombstones := by
  simp only [sealNode, requireKey] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl⟩)

theorem rekey_shape {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s') :
    ∃ g : Version → Version, (∀ v, (g v).id = v.id ∧ (g v).node = v.node ∧ (g v).deletedAt = v.deletedAt) ∧
      s'.nodes = s.nodes ∧ s'.versions = s.versions.map g ∧ s'.tombstones = s.tombstones ∧
      s'.versionTombstones = s.versionTombstones := by
  simp only [rekey, requireKey] at h
  op_cases h
  all_goals (subst h; refine ⟨_, ?_, rfl, rfl, rfl, rfl⟩; intro v; exact ⟨rfl, rfl, rfl⟩)


/-! ### Copies -/

theorem copy_rest {id parent name ids now s s'} (h : copy id parent name ids now s = .ok s') :
    s'.versions = s.versions ++ s.copyVersions (assignIds (s.copyPlan (s.nodes.length + 1) id) ids) now ∧
      s'.tombstones = s.tombstones ∧ s'.versionTombstones = s.versionTombstones := by
  simp only [copy, requireKey] at h
  generalize assignIds (s.copyPlan (s.nodes.length + 1) id) ids = plan at h ⊢
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, rfl⟩)

theorem assignIds_head : ∀ (l : List Node) (ids : List Id), ∀ e ∈ assignIds l ids, e.2.2.isSome = e.1.head.isSome
  | [], _ => by simp [assignIds]
  | n :: rest, ids => by
    unfold assignIds
    split
    · rename_i h hh
      intro e he
      rcases List.mem_cons.1 he with rfl | he
      · simp [hh]
      · exact assignIds_head rest _ e he
    · rename_i hh
      intro e he
      rcases List.mem_cons.1 he with rfl | he
      · simp [hh]
      · exact assignIds_head rest _ e he

theorem freshIds_perm : ∀ plan : List (Node × Id × Option Id),
    List.Perm (freshIds plan) (plan.map (·.2.1) ++ plan.flatMap (·.2.2.toList))
  | [] => by simp [freshIds]
  | e :: rest => by
    simp only [freshIds, List.flatMap_cons, List.map_cons, List.cons_append] at *
    refine List.Perm.cons _ ?_
    exact ((freshIds_perm rest).append_left _).trans (List.perm_append_comm_assoc _ _ _)

theorem filterMap_sublist_of {α β} {f g : α → Option β} (h : ∀ a, f a = none ∨ f a = g a) :
    ∀ l : List α, (l.filterMap f).Sublist (l.filterMap g)
  | [] => by simp
  | a :: l => by
    simp only [List.filterMap_cons]
    rcases h a with ha | ha
    · rw [ha]; simp only
      split
      · exact filterMap_sublist_of h l
      · exact (filterMap_sublist_of h l).cons _
    · rw [ha]; split
      · exact filterMap_sublist_of h l
      · exact (filterMap_sublist_of h l).cons_cons _

theorem filterMap_toList {α β} (f : α → Option β) :
    ∀ l : List α, l.filterMap f = l.flatMap (fun a => (f a).toList)
  | [] => rfl
  | a :: l => by
    simp only [List.filterMap_cons, List.flatMap_cons]
    cases f a <;> simp [filterMap_toList f l]

/-- The version a copy gives one entry of the plan. -/
def copiedVersion (s : State) (now : Time) (e : Node × Id × Option Id) : Option Version :=
  e.2.2.bind fun x => (e.1.head.bind s.findVersion?).map fun w =>
    { w with id := x, node := e.2.1, parent := none, version := "1", comment := none, createdBy := none,
             createdAt := now, deletedAt := none }

theorem copyVersions_eq (s : State) (plan : List (Node × Id × Option Id)) (now : Time) :
    s.copyVersions plan now = plan.filterMap (copiedVersion s now) := by
  unfold State.copyVersions
  congr 1
  funext e
  obtain ⟨m, nid, vid⟩ := e
  cases vid with
  | none => rfl
  | some x =>
    cases hh : m.head with
    | none => simp [copiedVersion, hh, bind, Option.bind]
    | some h0 => cases hw : s.findVersion? h0 <;> simp [copiedVersion, hh, hw, bind, Option.bind, pure]

theorem copiedVersion_some {s : State} {now : Time} {e : Node × Id × Option Id} {v : Version}
    (h : copiedVersion s now e = some v) : ∃ x w, e.2.2 = some x ∧ e.1.head.bind s.findVersion? = some w ∧
      v.id = x ∧ v.node = e.2.1 ∧ v.deletedAt = none := by
  unfold copiedVersion at h
  cases hx : e.2.2 with
  | none => rw [hx] at h; cases h
  | some x =>
    rw [hx] at h
    cases hw : e.1.head.bind s.findVersion? with
    | none => simp [hw] at h
    | some w =>
      simp only [hw, Option.bind_some, Option.map_some, Option.some.injEq] at h
      exact ⟨x, w, rfl, rfl, by rw [← h], by rw [← h], by rw [← h]⟩

theorem copyVersions_ids_sublist (s : State) (plan : List (Node × Id × Option Id)) (now : Time) :
    ((s.copyVersions plan now).map (·.id)).Sublist (plan.flatMap (·.2.2.toList)) := by
  rw [copyVersions_eq, List.map_filterMap, ← filterMap_toList]
  apply filterMap_sublist_of
  intro e
  cases h : copiedVersion s now e with
  | none => left; rfl
  | some v =>
    right
    obtain ⟨x, -, hx, -, hid, -⟩ := copiedVersion_some h
    simp [hx, hid]

theorem copy_versions {id parent name ids now s s'} (inv : TreeInv s) (vinv : VersionInv s)
    (h : copy id parent name ids now s = .ok s') : VersionInv s' := by
  obtain ⟨n, p, hn, hk, hp, hpk, hfr, hv, ht, hs⟩ := copy_checks h
  obtain ⟨hvs, htomb, hvt⟩ := copy_rest h
  have hLspec := inv.copyPlan_spec (s.nodes.length + 1) id
  have hhead := assignIds_head (s.copyPlan (s.nodes.length + 1) id) ids
  have hfst := assignIds_fst (s.copyPlan (s.nodes.length + 1) id) ids
  generalize s.copyPlan (s.nodes.length + 1) id = L at hfr ht hs hvs hLspec hhead hfst
  generalize assignIds L ids = plan at hfr ht hs hvs hhead hfst
  generalize name.getD n.name = newName at hv ht hs
  obtain ⟨hfresh, hfnd⟩ := checkFresh_ok hfr
  rw [copyVersions_eq] at hvs
  have hinS : ∀ e ∈ plan, e.1 ∈ s.nodes := fun e he => (hLspec e.1 (hfst ▸ List.mem_map_of_mem he)).1
  have hpk2 : (plan.map (·.2.1)).Nodup := hfnd.sublist (map_sublist_freshIds plan)
  have hfr' : ∀ i ∈ freshIds plan, (∀ m ∈ s.nodes, m.id ≠ i) ∧ (∀ v ∈ s.versions, v.id ≠ i) ∧
      i ∉ s.tombstones ∧ i ∉ s.versionTombstones.map (·.id) := by
    intro i hi
    obtain ⟨hu, hb⟩ := hfresh i hi
    simp only [State.idUsed, Bool.or_eq_false_iff, List.any_eq_false, beq_iff_eq] at hu
    simp only [State.idBuried, Bool.or_eq_false_iff, List.any_eq_false, beq_iff_eq] at hb
    refine ⟨find?_none (by simpa using hu.1.1.1), fun v hv heq => hu.1.1.2 v hv (by simpa using heq),
      by simpa using hb.1, fun hm => ?_⟩
    obtain ⟨t, htm, htid⟩ := List.mem_map.1 hm
    exact hb.2 t htm htid
  have hallV : (plan.flatMap (·.2.2.toList)) ⊆ freshIds plan := fun x hx =>
    (freshIds_perm plan).symm.subset (List.mem_append_right _ hx)
  have hN : plan.map (·.2.1) ⊆ freshIds plan := (map_sublist_freshIds plan).subset
  have hW := copyVersions_ids_sublist s plan now
  rw [copyVersions_eq] at hW
  have hentry : ∀ e ∈ plan, ∀ x, e.2.2 = some x → x ∈ freshIds plan := by
    intro e he x hx
    exact hallV (List.mem_flatMap.2 ⟨e, he, by simp [hx]⟩)
  have hvmem : ∀ {v}, v ∈ s'.versions → v ∈ s.versions ∨ ∃ e ∈ plan, copiedVersion s now e = some v := by
    intro v hv
    rw [hvs] at hv
    rcases List.mem_append.1 hv with hv | hv
    · exact .inl hv
    · exact .inr (List.mem_filterMap.1 hv)
  -- the new nodes
  let G : Node × Id × Option Id → Node := fun e =>
    { e.1 with id := e.2.1,
               parent := if e.1.id == id then some parent
                         else (plan.find? fun e' => some e'.1.id == e.1.parent).map (·.2.1),
               name := if e.1.id == id then newName else e.1.name,
               head := e.2.2, changeCount := 0, createdAt := now, updatedAt := now, changedAt := now,
               deletedAt := none }
  have hns : State.copyNodes id parent newName plan now = plan.map G := by
    unfold State.copyNodes
    apply List.map_congr_left
    rintro ⟨m, nid, vid⟩ _; rfl
  rw [hns] at hs
  have hnmem : ∀ {m}, m ∈ s'.nodes → m ∈ s.nodes ∨ ∃ e ∈ plan, G e = m := by
    intro m hm
    rw [hs] at hm
    rcases List.mem_append.1 hm with hm | hm
    · exact .inl hm
    · exact .inr (List.mem_map.1 hm)
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · -- IDs: the old ones were unique, the new ones are fresh and different
    have hGids : (plan.map G).map (·.id) = plan.map (·.2.1) := by rw [List.map_map]; rfl
    have hNW : (plan.map (·.2.1) ++ (plan.filterMap (copiedVersion s now)).map (·.id)).Nodup :=
      ((freshIds_perm plan).nodup hfnd).sublist (List.Sublist.append_left hW _)
    rw [hs, hvs, List.map_append, List.map_append, hGids, List.append_assoc]
    have hperm := (List.perm_append_comm_assoc (plan.map (·.2.1)) (s.versions.map (·.id))
      ((plan.filterMap (copiedVersion s now)).map (·.id))).append_left (s.nodes.map (·.id))
    rw [← List.append_assoc (s.nodes.map (·.id)) (s.versions.map (·.id))] at hperm
    refine hperm.symm.nodup ?_
    · refine List.nodup_append.2 ⟨vinv.ids, hNW, ?_⟩
      intro a ha b hb heq
      subst heq
      have hbf : a ∈ freshIds plan := by
        rcases List.mem_append.1 hb with hb | hb
        · exact hN hb
        · exact hallV (hW.subset hb)
      obtain ⟨h1, h2, -, -⟩ := hfr' a hbf
      rcases List.mem_append.1 ha with ha | ha
      · obtain ⟨m, hm, rfl⟩ := List.mem_map.1 ha; exact h1 m hm rfl
      · obtain ⟨v, hv, rfl⟩ := List.mem_map.1 ha; exact h2 v hv rfl
  · intro v hv
    rw [htomb, hvt]
    rcases hvmem hv with hv | ⟨e, he, hcv⟩
    · exact vinv.buried v hv
    · obtain ⟨x, -, hx, -, hid, -, -⟩ := copiedVersion_some hcv
      obtain ⟨-, -, h3, h4⟩ := hfr' x (hentry e he x hx)
      rw [hid]; exact ⟨h3, h4⟩
  · intro v hv
    rcases hvmem hv with hv | ⟨e, he, hcv⟩
    · obtain ⟨m, hm, hid, hmk⟩ := vinv.files v hv
      exact ⟨m, hs ▸ List.mem_append_left _ hm, hid, hmk⟩
    · obtain ⟨x, w, -, hw, -, hnode, -⟩ := copiedVersion_some hcv
      obtain ⟨a, ha, -⟩ := Option.bind_eq_some_iff.1 hw
      obtain ⟨hk', -⟩ := vinv.heads e.1 (hinS e he) a ha
      exact ⟨G e, hs ▸ List.mem_append_right _ (List.mem_map_of_mem he), hnode.symm, hk'⟩
  · intro m hm hh0 hh
    rcases hnmem hm with hm | ⟨e, he, rfl⟩
    · obtain ⟨hk', v, hv, hvid, hvnode, hvd⟩ := vinv.heads m hm hh0 hh
      exact ⟨hk', v, hvs ▸ List.mem_append_left _ hv, hvid, hvnode, hvd⟩
    · have hx : e.2.2 = some hh0 := hh
      have := hhead e he
      rw [hx] at this
      obtain ⟨a, ha⟩ := Option.isSome_iff_exists.1 this.symm
      obtain ⟨hk', w, hw, hwid, -, -⟩ := vinv.heads e.1 (hinS e he) a ha
      have hcv : copiedVersion s now e =
          some { w with id := hh0, node := e.2.1, parent := none, version := "1", comment := none,
                        createdBy := none, createdAt := now, deletedAt := none } := by
        simp [copiedVersion, hx, ha, ← hwid, vinv.findVersion hw]
      exact ⟨hk', _, hvs ▸ List.mem_append_right _ (List.mem_filterMap.2 ⟨e, he, hcv⟩), rfl, rfl, rfl⟩
  · intro m hm hh v hv
    rcases hnmem hm with hm | ⟨e, he, rfl⟩
    · rcases hvmem hv with hv | ⟨e, he, hcv⟩
      · exact vinv.noHead m hm hh v hv
      · obtain ⟨x, -, hx, -, -, hnode, -⟩ := copiedVersion_some hcv
        rw [hnode]
        exact ((hfr' e.2.1 (hN (List.mem_map_of_mem he))).1 m hm).symm
    · have hx : e.2.2 = none := hh
      rcases hvmem hv with hv | ⟨e', he', hcv⟩
      · obtain ⟨k, hk, hkid, -⟩ := vinv.files v hv
        rw [← hkid]
        exact (hfr' e.2.1 (hN (List.mem_map_of_mem he))).1 k hk
      · obtain ⟨x, -, hx', -, -, hnode, -⟩ := copiedVersion_some hcv
        intro heq
        rw [hnode] at heq
        have := eq_of_key_eq (·.2.1) hpk2 he' he heq
        subst this
        rw [hx] at hx'; cases hx'


/-! ### Every operation, every container -/

theorem createNode_versions {kind id parent name sealed now s s'} (vinv : VersionInv s)
    (h : createNode kind id parent name sealed now s = .ok s') : VersionInv s' := by
  have hu := createNode_fresh h
  obtain ⟨hf, -, rfl⟩ := createNode_ok h
  simp only [State.idUsed, Bool.or_eq_false_iff, List.any_eq_false, beq_iff_eq] at hu
  have hnode := find?_none hf
  have hver : ∀ v ∈ s.versions, v.id ≠ id := fun v hv heq => hu.1.1.2 v hv (by simpa using heq)
  refine ⟨?_, vinv.buried, ?_, ?_, ?_⟩
  · simp only [List.map_append, List.map_cons, List.map_nil]
    have hperm := (List.perm_append_comm_assoc [id] (s.versions.map (·.id)) []).append_left (s.nodes.map (·.id))
    simp only [List.append_nil, List.singleton_append] at hperm
    rw [List.append_assoc]
    refine (List.perm_middle.trans (List.Perm.cons _ (List.Perm.refl _))).symm.nodup ?_
    refine List.nodup_cons.2 ⟨?_, vinv.ids⟩
    intro hm
    rcases List.mem_append.1 hm with hm | hm
    · obtain ⟨m, hm, hmid⟩ := List.mem_map.1 hm; exact hnode m hm hmid
    · obtain ⟨v, hv, hvid⟩ := List.mem_map.1 hm; exact hver v hv hvid
  · intro v hv
    obtain ⟨m, hm, hid, hk⟩ := vinv.files v hv
    exact ⟨m, List.mem_append_left _ hm, hid, hk⟩
  · intro m hm hh hhd
    rcases List.mem_append.1 hm with hm | hm
    · obtain ⟨hk, v, hv, hvid, hvnode, hvd⟩ := vinv.heads m hm hh hhd
      exact ⟨hk, v, hv, hvid, hvnode, hvd⟩
    · simp only [List.mem_singleton] at hm; subst hm; cases hhd
  · intro m hm hhd v hv
    rcases List.mem_append.1 hm with hm | hm
    · exact vinv.noHead m hm hhd v hv
    · simp only [List.mem_singleton] at hm
      subst hm
      obtain ⟨k, hk, hkid, -⟩ := vinv.files v hv
      rw [← hkid]; exact hnode k hk

theorem emptyTrash_eq {s s'} (h : emptyTrash s = .ok s') :
    s' = (s.removeNodes (s.trashedNodes.map (·.id))).removeVersions
      (s.removeNodes (s.trashedNodes.map (·.id))).trashedVersions := by
  simp only [emptyTrash, pure, Except.pure, Except.ok.injEq] at h
  exact h.symm

theorem VersionInv.trashed_no_head {s : State} (vinv : VersionInv s) :
    ∀ n ∈ s.nodes, ∀ h, n.head = some h → s.trashedVersions.contains h = false := by
  intro n hn h hh
  obtain ⟨-, w, hw, hwid, -, hwd⟩ := vinv.heads n hn h hh
  simp only [State.trashedVersions, Bool.eq_false_iff, ne_eq, List.contains_iff_mem, List.mem_map,
    List.mem_filter, not_exists, not_and, Bool.and_eq_true]
  intro v hv hvid
  have := eq_of_key_eq (·.id) vinv.versionIds hv.1 hw (hvid.trans hwid.symm)
  subst this
  simp [hwd] at hv

/-- Every operation keeps versions and heads valid (the tree's
invariants are needed for `copy`). -/
theorem op_versionInv {op : Op} {s s' : State} (inv : TreeInv s) (vinv : VersionInv s)
    (h : op.apply s = .ok s') : VersionInv s' := by
  cases op with
  | createFolder => exact createNode_versions vinv h
  | createFile => exact createNode_versions vinv h
  | rename =>
    rcases rename_checks h with rfl | ⟨_, _, _, _, _, rfl⟩
    · exact vinv
    · exact vinv.modify _ _ fun _ => ⟨rfl, rfl, rfl⟩
  | move =>
    rcases move_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, rfl⟩
    · exact vinv
    · exact vinv.modify _ _ fun _ => ⟨rfl, rfl, rfl⟩
  | moveAs =>
    rcases moveAs_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, _, rfl⟩
    · exact vinv
    · exact vinv.modify _ _ fun _ => ⟨rfl, rfl, rfl⟩
  | softDelete =>
    obtain ⟨_, _, _, rfl⟩ := softDelete_checks h
    exact vinv.modify _ _ fun _ => ⟨rfl, rfl, rfl⟩
  | restore =>
    obtain ⟨_, _, _, _, _, rfl⟩ := restore_checks h
    exact vinv.modify _ _ fun _ => ⟨rfl, rfl, rfl⟩
  | purge =>
    obtain ⟨-, rfl⟩ := purge_ok h
    refine vinv.removeNodes _ fun i hi => ?_
    obtain ⟨m, hm, rfl⟩ := List.mem_map.1 hi
    exact ⟨m, (List.mem_filter.1 hm).1, rfl⟩
  | setDeletable =>
    rcases setDeletable_checks h with rfl | ⟨_, _, _, rfl⟩
    · exact vinv
    · exact vinv.modify _ _ fun _ => ⟨rfl, rfl, rfl⟩
  | setWritable =>
    rcases setWritable_checks h with rfl | ⟨_, _, _, rfl⟩
    · exact vinv
    · exact vinv.modify _ _ fun _ => ⟨rfl, rfl, rfl⟩
  | write =>
    obtain ⟨n, blob, hn, hk, hu, hb, rfl⟩ := writeAs_shape h
    exact (vinv.addVersion hn hk hu hb blob _ _ _ _).prune _
  | setHead file version now =>
    rcases setHead_shape h with rfl | ⟨n, v, hn, hk, hv, hvn, hvd, rfl⟩
    · exact vinv
    · have hvm : v ∈ s.versions := List.mem_of_find?_eq_some hv
      have hvid : v.id = version := by simpa using List.find?_some hv
      exact vinv.setHead hn hk [] (by simpa using vinv.ids) (by simp) (by simp)
        (List.mem_append_left _ hvm) hvid hvn hvd _ rfl (by simp [State.modify]) rfl rfl
  | revert =>
    obtain ⟨n, blob, mt, hn, hk, hu, hb, rfl⟩ := revert_shape h
    exact (vinv.addVersion hn hk hu hb blob _ _ _ _).prune _
  | setProperty => exact (setProperty_same h).inv vinv
  | removeProperty => exact (removeProperty_same h).inv vinv
  | setNodeProperty => exact (setNodeProperty_same h).inv vinv
  | removeNodeProperty => exact (removeNodeProperty_same h).inv vinv
  | registerExtension => exact (registerExtension_same h).inv vinv
  | removeExtension => exact (removeExtension_same h).inv vinv
  | softDeleteVersion file version now =>
    obtain ⟨n, v, hn, hv, hvn, hnh, rfl⟩ := softDeleteVersion_shape h
    refine vinv.setVersionDeleted _ _ (.inr fun m hm hmh => ?_)
    obtain ⟨-, w, hw, hwid, hwnode, -⟩ := vinv.heads m hm version hmh
    have hvm : v ∈ s.versions := List.mem_of_find?_eq_some hv
    have hvid : v.id = version := by simpa using List.find?_some hv
    have := eq_of_key_eq (·.id) vinv.versionIds hw hvm (hwid.trans hvid.symm)
    subst this
    obtain ⟨hnm, hnid⟩ := find?_mem hn
    have : m = n := eq_of_id_eq vinv.nodeIds hm hnm (hwnode.symm.trans (hvn.trans hnid.symm))
    subst this
    exact hnh hmh
  | restoreVersion =>
    rw [restoreVersion_shape h]
    exact vinv.setVersionDeleted _ _ (.inl rfl)
  | setKeepCopies file value now =>
    rcases setKeepCopies_shape h with rfl | rfl
    · exact vinv
    · exact (vinv.modify file (fun n => { n with keepCopies := value, changedAt := now })
        fun _ => ⟨rfl, rfl, rfl⟩).prune file
  | emptyTrash =>
    rw [emptyTrash_eq h]
    have v1 := vinv.removeNodes (s.trashedNodes.map (·.id)) fun i hi => by
      obtain ⟨m, hm, rfl⟩ := List.mem_map.1 hi
      exact ⟨m, (List.mem_filter.1 hm).1, rfl⟩
    exact v1.removeVersions _ v1.trashed_no_head
  | gcBlobs => exact (gcBlobs_same h).inv vinv
  | setPreview => exact (setPreview_same h).inv vinv
  | useAsContainerPreview => exact (useAsContainerPreview_same h).inv vinv
  | removePreviews => exact (removePreviews_same h).inv vinv
  | signVersion => exact (signVersion_same h).inv vinv
  | signContainer => exact (signContainer_same h).inv vinv
  | verify => exact verify_ok h ▸ vinv
  | addKey => exact (addKey_same h).inv vinv
  | unlock => exact (unlock_same h).inv vinv
  | lock => exact (lock_same h).inv vinv
  | removeKey => exact (removeKey_same h).inv vinv
  | createSealed => exact createNode_versions vinv h
  | writeSealed =>
    obtain ⟨n, blob, hn, hk, hu, hb, rfl⟩ := writeAs_shape h
    exact (vinv.addVersion hn hk hu hb blob _ _ _ _).prune _
  | copy => exact copy_versions inv vinv h
  | sealNode =>
    obtain ⟨f, hf, hn⟩ := sealNode_nodes h
    obtain ⟨-, hv, -⟩ := sealNode_shape h
    obtain ⟨ht, hvt⟩ := sealNode_tombstones h
    refine vinv.map f _ hn (fun n => ⟨(hf n).1, (hf n).2.2.1, (hf n).2.2.2.2.2⟩) hv ?_ ht hvt
    intro v; split
    · exact ⟨rfl, rfl, id⟩
    · exact ⟨rfl, rfl, id⟩
  | rekey =>
    obtain ⟨g, hg, hn, hv, ht, hvt⟩ := rekey_shape h
    exact vinv.map (fun n => n) g (by simp [hn]) (fun _ => ⟨rfl, rfl, rfl⟩) hv
      (fun v => ⟨(hg v).1, (hg v).2.1, fun hd => (hg v).2.2.trans hd⟩) ht hvt
  | createFileWithContent =>
    obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
    obtain ⟨n, blob, hn, hk, hu, hb, rfl⟩ := writeAs_shape h2
    exact ((createNode_versions vinv h1).addVersion hn hk hu hb blob _ _ _ _).prune _

theorem empty_versionInv (now : Time) (chunkSize : Nat) : VersionInv (State.empty now chunkSize) := by
  refine ⟨by simp [State.empty, Node.new], ?_, ?_, ?_, ?_⟩ <;> simp [State.empty, Node.new]

theorem reachable_versionInv {s : State} (h : Reachable s) : TreeInv s ∧ VersionInv s := by
  induction h with
  | empty now chunkSize _ => exact ⟨empty_treeInv now chunkSize, empty_versionInv now chunkSize⟩
  | step _ _ hop ih => exact ⟨op_treeInv ih.1 hop, op_versionInv ih.1 ih.2 hop⟩

/-- In every container: unique node and version IDs, no version with the ID of
a hard-deleted node or version, versions only of existing files, and valid
heads: these checks of `State.wellFormed` hold. -/
theorem reachable_versions_wellFormed {s : State} (h : Reachable s) :
    s.idsUnique = true ∧ s.noTombstonedVersions = true ∧ s.headsValid = true ∧
      s.versions.all (fun v => (s.find? v.node).any (·.kind == .file)) = true :=
  have ⟨inv, vinv⟩ := reachable_versionInv h
  ⟨vinv.idsUnique, vinv.noTombstonedVersions, vinv.headsValid, vinv.versionsOnFiles inv⟩

/-! ### The chunk size never changes -/

macro "chunk_same" h:ident : tactic => `(tactic| (
  op_cases $h:ident
  all_goals first | rfl | (subst $h:ident; rfl)))

theorem setProperty_chunk {key value s s'} (h : setProperty key value s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [setProperty] at h; chunk_same h
theorem removeProperty_chunk {key s s'} (h : removeProperty key s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [removeProperty] at h; chunk_same h
theorem setNodeProperty_chunk {id key value s s'} (h : setNodeProperty id key value s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [setNodeProperty] at h; chunk_same h
theorem removeNodeProperty_chunk {id key s s'} (h : removeNodeProperty id key s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [removeNodeProperty] at h; chunk_same h
theorem registerExtension_chunk {name purpose owner now s s'} (h : registerExtension name purpose owner now s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [registerExtension] at h; chunk_same h
theorem removeExtension_chunk {name s s'} (h : removeExtension name s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [removeExtension] at h; chunk_same h
theorem gcBlobs_chunk {s s'} (h : gcBlobs s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [gcBlobs] at h; chunk_same h
theorem setPreview_chunk {node image maxPx now s s'} (h : setPreview node image maxPx now s = .ok s') :
    s'.chunkSize = s.chunkSize := by
  simp only [setPreview, requireKey] at h; chunk_same h
theorem useAsContainerPreview_chunk {node now s s'} (h : useAsContainerPreview node now s = .ok s') :
    s'.chunkSize = s.chunkSize := by
  simp only [useAsContainerPreview, requireKey] at h; chunk_same h
theorem removePreviews_chunk {node s s'} (h : removePreviews node s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [removePreviews] at h; chunk_same h
theorem signVersion_chunk {file version sid signer publicKey now s s'}
    (h : signVersion file version sid signer publicKey now s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [signVersion] at h; chunk_same h
theorem signContainer_chunk {sid signer publicKey now s s'}
    (h : signContainer sid signer publicKey now s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [signContainer] at h; chunk_same h
theorem addKey_chunk {wid secret label dataKey keyId now s s'}
    (h : addKey wid secret label dataKey keyId now s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [addKey] at h; chunk_same h
theorem unlock_chunk {secret s s'} (h : unlock secret s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [unlock] at h; chunk_same h
theorem lock_chunk {s s'} (h : lock s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [lock] at h; chunk_same h
theorem removeKey_chunk {wid s s'} (h : removeKey wid s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [removeKey] at h; chunk_same h
theorem sealNode_chunk {id s s'} (h : sealNode id s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [sealNode, requireKey] at h; chunk_same h
theorem rekey_chunk {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s') : s'.chunkSize = s.chunkSize := by
  simp only [rekey, requireKey] at h; chunk_same h
theorem copy_chunk {id parent name ids now s s'} (h : copy id parent name ids now s = .ok s') :
    s'.chunkSize = s.chunkSize := by
  simp only [copy, requireKey] at h
  generalize assignIds (s.copyPlan (s.nodes.length + 1) id) ids = plan at h
  chunk_same h

/-- No operation changes the chunk size. -/
theorem op_chunkSize {op : Op} {s s' : State} (h : op.apply s = .ok s') : s'.chunkSize = s.chunkSize := by
  cases op with
  | createFolder | createFile | createSealed => obtain ⟨-, -, rfl⟩ := createNode_ok h; rfl
  | rename => rcases rename_checks h with rfl | ⟨_, _, _, _, _, rfl⟩ <;> rfl
  | move => rcases move_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, rfl⟩ <;> rfl
  | moveAs => rcases moveAs_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, _, rfl⟩ <;> rfl
  | softDelete => obtain ⟨_, _, _, rfl⟩ := softDelete_checks h; rfl
  | restore => obtain ⟨_, _, _, _, _, rfl⟩ := restore_checks h; rfl
  | purge => obtain ⟨-, rfl⟩ := purge_ok h; rfl
  | setDeletable => rcases setDeletable_checks h with rfl | ⟨_, _, _, rfl⟩ <;> rfl
  | setWritable => rcases setWritable_checks h with rfl | ⟨_, _, _, rfl⟩ <;> rfl
  | write | writeSealed => obtain ⟨_, _, _, _, _, _, rfl⟩ := writeAs_shape h; rfl
  | setHead => rcases setHead_shape h with rfl | ⟨_, _, _, _, _, _, _, rfl⟩ <;> rfl
  | revert => obtain ⟨_, _, _, _, _, _, _, rfl⟩ := revert_shape h; rfl
  | setProperty => exact setProperty_chunk h
  | removeProperty => exact removeProperty_chunk h
  | setNodeProperty => exact setNodeProperty_chunk h
  | removeNodeProperty => exact removeNodeProperty_chunk h
  | registerExtension => exact registerExtension_chunk h
  | removeExtension => exact removeExtension_chunk h
  | softDeleteVersion => obtain ⟨_, _, _, _, _, _, rfl⟩ := softDeleteVersion_shape h; rfl
  | restoreVersion => rw [restoreVersion_shape h]; rfl
  | setKeepCopies => rcases setKeepCopies_shape h with rfl | rfl <;> rfl
  | emptyTrash => rw [emptyTrash_eq h]; rfl
  | gcBlobs => exact gcBlobs_chunk h
  | setPreview => exact setPreview_chunk h
  | useAsContainerPreview => exact useAsContainerPreview_chunk h
  | removePreviews => exact removePreviews_chunk h
  | signVersion => exact signVersion_chunk h
  | signContainer => exact signContainer_chunk h
  | verify => rw [verify_ok h]
  | addKey => exact addKey_chunk h
  | unlock => exact unlock_chunk h
  | lock => exact lock_chunk h
  | removeKey => exact removeKey_chunk h
  | copy => exact copy_chunk h
  | sealNode => exact sealNode_chunk h
  | rekey => exact rekey_chunk h
  | createFileWithContent =>
    obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
    obtain ⟨-, -, rfl⟩ := createNode_ok h1
    obtain ⟨_, _, _, _, _, _, rfl⟩ := writeAs_shape h2
    rfl

/-- The chunk size is valid in every container (`validChunkSize`). -/
theorem reachable_validChunkSize {s : State} (h : Reachable s) : validChunkSize s.chunkSize = true := by
  induction h with
  | empty now chunkSize hc => exact hc
  | step _ _ hop ih => rw [op_chunkSize hop]; exact ih

end Amqhora
