/-
Amqhora specification: proofs that previews stay valid.

`PreviewInv` states `previewsValid` as propositions: every preview belongs to
an existing node, its size is 16 to 4,096 pixels and its media type is the
image's, and no two previews share node and size (`Preview.key`). Every
operation keeps it (`op_previewInv`), so every container has it
(`reachable_previewsValid`).

Most operations either leave the previews alone, seal some (`map`), or drop
some and add others (`filter_append`): `setPreview` replaces the one of its
size, `useAsContainerPreview` replaces the root's, `removePreviews`, `purge`
and `emptyTrash` drop those of a node, `copy` adds those of the copies, which
have fresh IDs.
-/
import Amqhora.ProofsDepth

namespace Amqhora

/-- What makes previews unique: node and size. -/
def Preview.key (p : Preview) : Id × Nat := (p.node, p.maxPx)

abbrev PreviewFields (p : Preview) : Prop :=
  validPreviewPx p.maxPx = true ∧ previewMediaType p.image = some p.mediaType

structure PreviewInv (s : State) : Prop where
  nodes : ∀ p ∈ s.previews, ∃ n ∈ s.nodes, n.id = p.node
  fields : ∀ p ∈ s.previews, PreviewFields p
  keys : (s.previews.map Preview.key).Nodup

/-! ### Shapes of change -/

/-- Sealing previews: each keeps its node, size, image and media type. -/
theorem PreviewInv.map {s s' : State} (pi : PreviewInv s) (f : Preview → Preview)
    (hf : ∀ p, (f p).node = p.node ∧ (f p).maxPx = p.maxPx ∧ (f p).image = p.image ∧ (f p).mediaType = p.mediaType)
    (hp : s'.previews = s.previews.map f) (hn : ∀ n ∈ s.nodes, ∃ n' ∈ s'.nodes, n'.id = n.id) : PreviewInv s' := by
  have hk : ∀ p, (f p).key = p.key := fun p => by simp [Preview.key, (hf p).1, (hf p).2.1]
  refine ⟨?_, ?_, ?_⟩
  · intro p' hp'
    rw [hp] at hp'
    obtain ⟨p, hpm, rfl⟩ := List.mem_map.1 hp'
    obtain ⟨n, hnm, hnid⟩ := pi.nodes p hpm
    obtain ⟨n', hn'm, hn'id⟩ := hn n hnm
    exact ⟨n', hn'm, by rw [hn'id, hnid, (hf p).1]⟩
  · intro p' hp'
    rw [hp] at hp'
    obtain ⟨p, hpm, rfl⟩ := List.mem_map.1 hp'
    obtain ⟨h1, h2⟩ := pi.fields p hpm
    exact ⟨(hf p).2.1 ▸ h1, by rw [(hf p).2.2.1, (hf p).2.2.2]; exact h2⟩
  · rw [hp, List.map_map]
    have : (Preview.key ∘ f) = Preview.key := funext hk
    rw [this]; exact pi.keys

/-- Dropping the previews `q` refuses and adding `new` ones. -/
theorem PreviewInv.filter_append {s s' : State} (pi : PreviewInv s) (q : Preview → Bool) (new : List Preview)
    (hs' : s'.previews = s.previews.filter q ++ new)
    (hold : ∀ p ∈ s.previews, q p = true → ∃ n ∈ s'.nodes, n.id = p.node)
    (hnewN : ∀ p ∈ new, ∃ n ∈ s'.nodes, n.id = p.node)
    (hnewF : ∀ p ∈ new, PreviewFields p)
    (hnewK : (new.map Preview.key).Nodup)
    (hdisj : ∀ p ∈ s.previews, q p = true → ∀ p' ∈ new, p.key ≠ p'.key) : PreviewInv s' := by
  refine ⟨?_, ?_, ?_⟩
  · intro p hp
    rw [hs'] at hp
    rcases List.mem_append.1 hp with hp | hp
    · exact hold p (List.mem_filter.1 hp).1 (List.mem_filter.1 hp).2
    · exact hnewN p hp
  · intro p hp
    rw [hs'] at hp
    rcases List.mem_append.1 hp with hp | hp
    · exact pi.fields p (List.mem_filter.1 hp).1
    · exact hnewF p hp
  · rw [hs', List.map_append]
    refine List.nodup_append.2 ⟨pi.keys.sublist (List.filter_sublist.map _), hnewK, ?_⟩
    intro a ha b hb heq
    obtain ⟨p, hp, rfl⟩ := List.mem_map.1 ha
    obtain ⟨p', hp', rfl⟩ := List.mem_map.1 hb
    exact hdisj p (List.mem_filter.1 hp).1 (List.mem_filter.1 hp).2 p' hp' heq

theorem PreviewInv.of_eq {s s' : State} (pi : PreviewInv s) (hp : s'.previews = s.previews)
    (hn : ∀ n ∈ s.nodes, ∃ n' ∈ s'.nodes, n'.id = n.id) : PreviewInv s' :=
  pi.map id (fun _ => ⟨rfl, rfl, rfl, rfl⟩) (by rw [hp, List.map_id]) hn

theorem ids_mem_of_map {s s' : State} (h : s'.nodes.map (·.id) = s.nodes.map (·.id)) :
    ∀ n ∈ s.nodes, ∃ n' ∈ s'.nodes, n'.id = n.id := by
  intro n hn
  have : n.id ∈ s'.nodes.map (·.id) := by rw [h]; exact List.mem_map_of_mem hn
  simpa using this

theorem ids_mem_refl {s s' : State} (h : s'.nodes = s.nodes) :
    ∀ n ∈ s.nodes, ∃ n' ∈ s'.nodes, n'.id = n.id :=
  fun n hn => ⟨n, h ▸ hn, rfl⟩

theorem nodup_of_map {α β} {f : α → β} {l : List α} (h : (l.map f).Nodup) : l.Nodup :=
  List.nodup_iff_pairwise_ne.2 ((List.pairwise_map.1 (List.nodup_iff_pairwise_ne.1 h)).imp
    fun hne e => hne (congrArg f e))

/-- The previews of one node, moved to another node: still one per size. -/
theorem keys_relabel {l : List Preview} (hl : (l.map Preview.key).Nodup) {x : Id} (hx : ∀ p ∈ l, p.node = x)
    (y : Id) (f : Preview → Preview) (hf : ∀ p, (f p).node = y ∧ (f p).maxPx = p.maxPx) :
    ((l.map f).map Preview.key).Nodup := by
  rw [List.map_map]
  have hnd : l.Nodup := nodup_of_map hl
  refine List.nodup_iff_pairwise_ne.2 (List.pairwise_map.2 ((List.nodup_iff_pairwise_ne.1 hnd).imp_of_mem ?_))
  intro a b ha hb hne heq
  simp only [Function.comp_apply, Preview.key, (hf a).1, (hf b).1, (hf a).2, (hf b).2, Prod.mk.injEq,
    true_and] at heq
  exact hne (eq_of_key_eq Preview.key hl ha hb (by simp [Preview.key, hx a ha, hx b hb, heq]))

theorem previewsOf_keys {s : State} (pi : PreviewInv s) (x : Id) :
    ((s.previewsOf x).map Preview.key).Nodup :=
  pi.keys.sublist (List.filter_sublist.map _)

theorem previewsOf_node {s : State} {x : Id} : ∀ p ∈ s.previewsOf x, p.node = x := by
  intro p hp
  simpa using (List.mem_filter.1 hp).2

/-! ### What the operations do to previews -/

macro "same_previews" h:ident : tactic => `(tactic| (
  op_cases $h:ident
  all_goals first | rfl | (subst $h:ident; rfl)))

theorem setProperty_previews {key value s s'} (h : setProperty key value s = .ok s') :
    s'.previews = s.previews := by simp only [setProperty] at h; same_previews h
theorem removeProperty_previews {key s s'} (h : removeProperty key s = .ok s') :
    s'.previews = s.previews := by simp only [removeProperty] at h; same_previews h
theorem setNodeProperty_previews {id key value s s'} (h : setNodeProperty id key value s = .ok s') :
    s'.previews = s.previews := by simp only [setNodeProperty] at h; same_previews h
theorem removeNodeProperty_previews {id key s s'} (h : removeNodeProperty id key s = .ok s') :
    s'.previews = s.previews := by simp only [removeNodeProperty] at h; same_previews h
theorem registerExtension_previews {name purpose owner now s s'} (h : registerExtension name purpose owner now s = .ok s') :
    s'.previews = s.previews := by simp only [registerExtension] at h; same_previews h
theorem removeExtension_previews {name s s'} (h : removeExtension name s = .ok s') :
    s'.previews = s.previews := by simp only [removeExtension] at h; same_previews h
theorem softDeleteVersion_previews {file version now s s'} (h : softDeleteVersion file version now s = .ok s') :
    s'.previews = s.previews := by
  obtain ⟨_, _, _, _, _, _, rfl⟩ := softDeleteVersion_shape h; rfl
theorem restoreVersion_previews {file version s s'} (h : restoreVersion file version s = .ok s') :
    s'.previews = s.previews := by rw [restoreVersion_shape h]; rfl
theorem gcBlobs_previews {s s'} (h : gcBlobs s = .ok s') : s'.previews = s.previews := by
  simp only [gcBlobs] at h; same_previews h
theorem signVersion_previews {file version sid signer key now s s'}
    (h : signVersion file version sid signer key now s = .ok s') : s'.previews = s.previews := by
  simp only [signVersion] at h; same_previews h
theorem signContainer_previews {sid signer key now s s'}
    (h : signContainer sid signer key now s = .ok s') : s'.previews = s.previews := by
  simp only [signContainer] at h; same_previews h

theorem addKey_previews {wid secret label dataKey keyId now s s'}
    (h : addKey wid secret label dataKey keyId now s = .ok s') : s'.previews = s.previews := by
  simp only [addKey] at h; same_previews h
theorem unlock_previews {secret s s'} (h : unlock secret s = .ok s') : s'.previews = s.previews := by
  simp only [unlock] at h; same_previews h
theorem lock_previews {s s'} (h : lock s = .ok s') : s'.previews = s.previews := by
  simp only [lock] at h; same_previews h
theorem removeKey_previews {wid s s'} (h : removeKey wid s = .ok s') : s'.previews = s.previews := by
  simp only [removeKey] at h; same_previews h
theorem rekey_previews {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s') : s'.previews = s.previews := by
  simp only [rekey, requireKey] at h; same_previews h

theorem setPreview_shape {node image maxPx now s s'} (h : setPreview node image maxPx now s = .ok s') :
    s' = s ∨ (s'.nodes = s.nodes ∧ (∃ m, s.find? node = some m) ∧ ∃ new : Preview,
      s'.previews = s.previews.filter (fun p => !(p.node == node && p.maxPx == maxPx)) ++ [new] ∧
      new.node = node ∧ new.maxPx = maxPx ∧ PreviewFields new) := by
  simp only [setPreview, requireKey] at h
  op_cases h
  all_goals first
    | exact .inl h.symm
    | (right; subst h; exact ⟨rfl, _, rfl, rfl, rfl, by assumption, by assumption⟩)

theorem useAsContainerPreview_shape {node now s s'} (h : useAsContainerPreview node now s = .ok s') :
    s' = s ∨ s' = { s with previews := s.previews.filter (·.node != rootId) ++
        (s.previewsOf node).map fun p => { p with node := rootId, createdAt := now } } := by
  simp only [useAsContainerPreview, requireKey] at h
  op_cases h
  all_goals first | exact .inl h.symm | exact .inr h.symm

theorem removePreviews_shape {node s s'} (h : removePreviews node s = .ok s') :
    s' = { s with previews := s.previews.filter (·.node != node) } := by
  simp only [removePreviews] at h
  op_cases h
  all_goals exact h.symm

theorem copy_previews {id parent name ids now s s'} (h : copy id parent name ids now s = .ok s') :
    s'.previews = s.previews ++ s.copyPreviews (assignIds (s.copyPlan (s.nodes.length + 1) id) ids) now := by
  simp only [copy, requireKey] at h
  generalize assignIds (s.copyPlan (s.nodes.length + 1) id) ids = plan at h ⊢
  op_cases h
  all_goals (subst h; rfl)

theorem sealNode_previews {id s s'} (h : sealNode id s = .ok s') :
    ∃ f : Preview → Preview, (∀ p, (f p).node = p.node ∧ (f p).maxPx = p.maxPx ∧ (f p).image = p.image ∧
      (f p).mediaType = p.mediaType) ∧ s'.previews = s.previews.map f := by
  simp only [sealNode, requireKey] at h
  op_cases h
  all_goals (subst h; exact ⟨_, fun p => by split <;> simp, rfl⟩)

/-! ### Removing nodes -/

theorem PreviewInv.removeNodes {s : State} (pi : PreviewInv s) (ids : List Id) :
    PreviewInv (s.removeNodes ids) := by
  refine pi.filter_append (fun p => !ids.contains p.node) [] (by simp only [State.removeNodes, List.append_nil])
    ?_ (by simp) (by simp) (by simp) (by simp)
  intro p hp hq
  obtain ⟨n, hn, hnid⟩ := pi.nodes p hp
  refine ⟨n, ?_, hnid⟩
  simp only [State.removeNodes]
  exact List.mem_filter.2 ⟨hn, by rw [hnid]; exact hq⟩

/-! ### Writing -/

theorem PreviewInv.write {s : State} (pi : PreviewInv s) (file vid : Id) (blob : Blob) (mediaType : String)
    (comment createdBy : Option String) (now : Time) :
    PreviewInv (prune file (addVersion file vid blob mediaType comment createdBy now s)) := by
  have hn := ids_mem_of_map (s := s)
    (s' := prune file (Amqhora.addVersion file vid blob mediaType comment createdBy now s))
    (modify_ids (fun _ => rfl))
  by_cases hb : blob.sealed = true
  · exact pi.map (fun p => if p.node == file then { p with sealed := true } else p) (fun p => by split <;> simp)
      (by simp [prune, State.removeVersions, addVersion, hb, State.sealPreviews]) hn
  · exact pi.of_eq (by simp [prune, State.removeVersions, addVersion, hb]) hn

/-! ### Copies -/

theorem copy_previewInv {id parent name ids now s s'} (pi : PreviewInv s)
    (h : copy id parent name ids now s = .ok s') : PreviewInv s' := by
  have hp := copy_previews h
  obtain ⟨n, p, -, -, -, -, hfr, -, -, hs⟩ := copy_checks h
  generalize assignIds (s.copyPlan (s.nodes.length + 1) id) ids = plan at hfr hs hp
  generalize name.getD n.name = newName at hs
  obtain ⟨hfresh, hfnd⟩ := checkFresh_ok hfr
  have hpk2 : (plan.map (·.2.1)).Nodup := hfnd.sublist (map_sublist_freshIds plan)
  have hnew : ∀ e ∈ plan, s.find? e.2.1 = none := by
    intro e he
    have := (hfresh e.2.1 ((map_sublist_freshIds plan).subset (List.mem_map_of_mem he))).1
    simp only [State.idUsed, Bool.or_eq_false_iff] at this
    exact Option.isSome_eq_false_iff.1 this.1.1.1 |> fun h => by simpa using h
  have hcopy : ∀ p' ∈ s.copyPreviews plan now, ∃ e ∈ plan, ∃ p ∈ s.previewsOf e.1.id,
      p' = { p with node := e.2.1, createdAt := now } := by
    intro p' hp'
    simp only [State.copyPreviews, List.mem_flatMap, List.mem_map] at hp'
    obtain ⟨⟨m, nid, vid⟩, he, p, hpm, rfl⟩ := hp'
    exact ⟨_, he, p, hpm, rfl⟩
  refine pi.filter_append (fun _ => true) (s.copyPreviews plan now) (by rw [hp, List.filter_eq_self.2 (fun _ _ => rfl)]) ?_ ?_ ?_ ?_ ?_
  · intro p hp _
    obtain ⟨n, hn, hnid⟩ := pi.nodes p hp
    exact ⟨n, by rw [hs]; exact List.mem_append_left _ hn, hnid⟩
  · intro p' hp'
    obtain ⟨e, he, p, -, rfl⟩ := hcopy p' hp'
    have : e.2.1 ∈ (State.copyNodes id parent newName plan now).map (·.id) := by
      rw [copyNodes_ids]; exact List.mem_map_of_mem he
    obtain ⟨n, hn, hnid⟩ := List.mem_map.1 this
    exact ⟨n, by rw [hs]; exact List.mem_append_right _ hn, hnid⟩
  · intro p' hp'
    obtain ⟨e, -, p, hpm, rfl⟩ := hcopy p' hp'
    exact pi.fields p (List.mem_filter.1 hpm).1
  · simp only [State.copyPreviews, List.map_flatMap]
    refine List.nodup_iff_pairwise_ne.2 (List.pairwise_flatMap.2 ⟨?_, ?_⟩)
    · intro e _
      exact List.nodup_iff_pairwise_ne.1
        (keys_relabel (previewsOf_keys pi e.1.id) previewsOf_node e.2.1 _ fun _ => ⟨rfl, rfl⟩)
    · have : plan.Pairwise (fun a b => a.2.1 ≠ b.2.1) := List.pairwise_map.1 (List.nodup_iff_pairwise_ne.1 hpk2)
      refine this.imp ?_
      intro a b hab x hx y hy hxy
      simp only [List.mem_map] at hx hy
      obtain ⟨_, ⟨p, -, rfl⟩, rfl⟩ := hx
      obtain ⟨_, ⟨q, -, rfl⟩, rfl⟩ := hy
      simp only [Preview.key, Prod.mk.injEq] at hxy
      exact hab hxy.1
  · intro p hp _ p' hp' heq
    obtain ⟨e, he, q, -, rfl⟩ := hcopy p' hp'
    obtain ⟨n, hn, hnid⟩ := pi.nodes p hp
    simp only [Preview.key, Prod.mk.injEq] at heq
    exact find?_none (hnew e he) n hn (hnid.trans heq.1)

/-! ### Every operation, every container -/

theorem op_previewInv {op : Op} {s s' : State} (inv : TreeInv s) (pi : PreviewInv s) (h : op.apply s = .ok s') :
    PreviewInv s' := by
  cases op with
  | createFolder | createFile | createSealed =>
    obtain ⟨-, -, rfl⟩ := createNode_ok h
    exact pi.of_eq rfl fun n hn => ⟨n, List.mem_append_left _ hn, rfl⟩
  | rename =>
    rcases rename_checks h with rfl | ⟨_, _, _, _, _, rfl⟩
    · exact pi
    · exact pi.of_eq rfl (ids_mem_of_map (modify_ids fun _ => rfl))
  | move =>
    rcases move_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, rfl⟩
    · exact pi
    · exact pi.of_eq rfl (ids_mem_of_map (modify_ids fun _ => rfl))
  | moveAs =>
    rcases moveAs_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, _, rfl⟩
    · exact pi
    · exact pi.of_eq rfl (ids_mem_of_map (modify_ids fun _ => rfl))
  | softDelete =>
    obtain ⟨_, _, _, rfl⟩ := softDelete_checks h
    exact pi.of_eq rfl (ids_mem_of_map (modify_ids fun _ => rfl))
  | restore =>
    obtain ⟨_, _, _, _, _, rfl⟩ := restore_checks h
    exact pi.of_eq rfl (ids_mem_of_map (modify_ids fun _ => rfl))
  | setDeletable =>
    rcases setDeletable_checks h with rfl | ⟨_, _, _, rfl⟩
    · exact pi
    · exact pi.of_eq rfl (ids_mem_of_map (modify_ids fun _ => rfl))
  | setWritable =>
    rcases setWritable_checks h with rfl | ⟨_, _, _, rfl⟩
    · exact pi
    · exact pi.of_eq rfl (ids_mem_of_map (modify_ids fun _ => rfl))
  | setHead =>
    rcases setHead_checks h with rfl | ⟨_, _, _, rfl⟩
    · exact pi
    · exact pi.of_eq rfl (ids_mem_of_map (modify_ids fun _ => rfl))
  | setKeepCopies =>
    rcases setKeepCopies_shape h with rfl | rfl
    · exact pi
    · exact pi.of_eq rfl (ids_mem_of_map (modify_ids fun _ => rfl))
  | write | writeSealed =>
    obtain ⟨_, _, _, _, _, _, rfl⟩ := writeAs_shape h
    exact pi.write _ _ _ _ _ _ _
  | revert =>
    obtain ⟨_, _, _, _, _, _, _, rfl⟩ := revert_shape h
    exact pi.write _ _ _ _ _ _ _
  | createFileWithContent =>
    obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
    have pi1 : PreviewInv s1 := by
      obtain ⟨-, -, rfl⟩ := createNode_ok h1
      exact pi.of_eq rfl fun n hn => ⟨n, List.mem_append_left _ hn, rfl⟩
    obtain ⟨_, _, _, _, _, _, rfl⟩ := writeAs_shape h2
    exact pi1.write _ _ _ _ _ _ _
  | purge =>
    obtain ⟨-, rfl⟩ := purge_ok h
    exact pi.removeNodes _
  | emptyTrash =>
    rw [emptyTrash_eq h]
    exact (pi.removeNodes _).of_eq rfl (ids_mem_refl rfl)
  | setPreview node image maxPx now =>
    rcases setPreview_shape h with rfl | ⟨hn, ⟨m, hm⟩, new, hp, hnode, hpx, hf⟩
    · exact pi
    refine pi.filter_append _ [new] hp (fun p hp _ => by rw [hn]; exact pi.nodes p hp) ?_ ?_ (by simp) ?_
    · intro p hp
      simp only [List.mem_singleton] at hp; subst hp
      exact ⟨m, hn ▸ (find?_mem hm).1, (find?_mem hm).2.trans hnode.symm⟩
    · intro p hp
      simp only [List.mem_singleton] at hp; subst hp
      exact hf
    · intro p _ hq p' hp' heq
      simp only [List.mem_singleton] at hp'; subst hp'
      simp only [Preview.key, Prod.mk.injEq] at heq
      simp [heq.1, heq.2, hnode, hpx] at hq
  | useAsContainerPreview node now =>
    rcases useAsContainerPreview_shape h with rfl | rfl
    · exact pi
    obtain ⟨r, hr, -⟩ := inv.find_root
    refine pi.filter_append _ _ rfl (fun p hp _ => pi.nodes p hp) ?_ ?_
      (keys_relabel (previewsOf_keys pi node) previewsOf_node rootId _ fun _ => ⟨rfl, rfl⟩) ?_
    · intro p hp
      obtain ⟨q, -, rfl⟩ := List.mem_map.1 hp
      exact ⟨r, (find?_mem hr).1, (find?_mem hr).2⟩
    · intro p hp
      obtain ⟨q, hq, rfl⟩ := List.mem_map.1 hp
      exact pi.fields q (List.mem_filter.1 hq).1
    · intro p _ hq p' hp' heq
      obtain ⟨q, -, rfl⟩ := List.mem_map.1 hp'
      simp only [Preview.key, Prod.mk.injEq] at heq
      simp [heq.1] at hq
  | removePreviews node =>
    rw [removePreviews_shape h]
    exact pi.filter_append (fun p => p.node != node) [] (by simp) (fun p hp _ => pi.nodes p hp) (by simp) (by simp) (by simp) (by simp)
  | sealNode =>
    obtain ⟨f, hf, hp⟩ := sealNode_previews h
    obtain ⟨g, hg, hn⟩ := sealNode_nodes h
    exact pi.map f hf hp (ids_mem_of_map (by rw [hn, List.map_map]; exact List.map_congr_left fun n _ => (hg n).1))
  | copy => exact copy_previewInv pi h
  | setProperty => exact pi.of_eq (setProperty_previews h) (ids_mem_refl (setProperty_ok h).1)
  | removeProperty => exact pi.of_eq (removeProperty_previews h) (ids_mem_refl (removeProperty_ok h).1)
  | setNodeProperty => exact pi.of_eq (setNodeProperty_previews h) (ids_mem_refl (setNodeProperty_ok h).1)
  | removeNodeProperty => exact pi.of_eq (removeNodeProperty_previews h) (ids_mem_refl (removeNodeProperty_ok h).1)
  | registerExtension => exact pi.of_eq (registerExtension_previews h) (ids_mem_refl (registerExtension_ok h).1)
  | removeExtension => exact pi.of_eq (removeExtension_previews h) (ids_mem_refl (removeExtension_ok h).1)
  | softDeleteVersion => exact pi.of_eq (softDeleteVersion_previews h) (ids_mem_refl (softDeleteVersion_ok h).1)
  | restoreVersion => exact pi.of_eq (restoreVersion_previews h) (ids_mem_refl (restoreVersion_ok h).1)
  | gcBlobs => exact pi.of_eq (gcBlobs_previews h) (ids_mem_refl (gcBlobs_ok h).1)
  | signVersion => exact pi.of_eq (signVersion_previews h) (ids_mem_refl (signVersion_ok h).1)
  | signContainer => exact pi.of_eq (signContainer_previews h) (ids_mem_refl (signContainer_ok h).1)
  | verify => exact verify_ok h ▸ pi
  | addKey => exact pi.of_eq (addKey_previews h) (ids_mem_refl (addKey_ok h).1)
  | unlock => exact pi.of_eq (unlock_previews h) (ids_mem_refl (unlock_ok h).1)
  | lock => exact pi.of_eq (lock_previews h) (ids_mem_refl (lock_ok h).1)
  | removeKey => exact pi.of_eq (removeKey_previews h) (ids_mem_refl (removeKey_ok h).1)
  | rekey => exact pi.of_eq (rekey_previews h) (ids_mem_refl (rekey_ok h).1)

theorem empty_previewInv (now : Time) (chunkSize : Nat) : PreviewInv (State.empty now chunkSize) :=
  ⟨by simp [State.empty], by simp [State.empty], by simp [State.empty]⟩

theorem reachable_previewInv {s : State} (h : Reachable s) : PreviewInv s := by
  induction h with
  | empty now chunkSize _ => exact empty_previewInv now chunkSize
  | step _ hr hop ih => exact op_previewInv (reachable_treeInv hr) ih hop

theorem PreviewInv.previewsValid {s : State} (pi : PreviewInv s) : s.previewsValid = true := by
  simp only [State.previewsValid, List.all_eq_true, Bool.and_eq_true, beq_iff_eq]
  intro p hp
  obtain ⟨n, hn, hnid⟩ := pi.nodes p hp
  obtain ⟨m, hm⟩ := find?_some_of_mem hn
  obtain ⟨h1, h2⟩ := pi.fields p hp
  refine ⟨⟨⟨by rw [← hnid, hm]; rfl, h1⟩, h2⟩, ?_⟩
  have hnd : s.previews.Nodup := nodup_of_map pi.keys
  refine length_eq_one_of_all_eq (hnd.sublist List.filter_sublist) (List.mem_filter.2 ⟨hp, by simp⟩) ?_
  intro q hq
  obtain ⟨hq1, hq2⟩ := List.mem_filter.1 hq
  simp only [Bool.and_eq_true, beq_iff_eq] at hq2
  exact eq_of_key_eq Preview.key pi.keys hq1 hp (by simp [Preview.key, hq2.1, hq2.2])

/-- In every container previews belong to existing nodes, one per node and
size, with valid sizes and media types: `previewsValid`. -/
theorem reachable_previewsValid {s : State} (h : Reachable s) : s.previewsValid = true :=
  (reachable_previewInv h).previewsValid

end Amqhora
