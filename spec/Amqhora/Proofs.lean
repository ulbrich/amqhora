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
* `versions_kept`: a version never disappears without a tombstone; together
  with the operations never changing a version's fields, versions are immutable.
* `content_frozen`: `write`, `setHead` and `revert` fail on a file that is not
  writable. (A deletable read-only file can still be purged as a whole.)
* `setProperty_ok`, `removeProperty_ok`: the app-property operations change
  nothing but the properties (`KeepsContent`), so every theorem above holds
  for them too.

Still checked only by the test generator (`State.wellFormed`, listed in
spec/README.md): a single root, valid parents, no cycles, unique and valid
names, and the invariants of versions, heads and blobs. The propositions here
are stated on their own; no lemma yet ties them to the Boolean checks of
`wellFormed`.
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

/-- Close `Modifies s s'` from a hypothesis `h : … = s'` whose nodes are
`s.modify id f`. -/
macro "modifies_from" h:ident : tactic => `(tactic| (
  subst $h:ident
  refine ⟨_, _, ?_, rfl, rfl, ?_⟩
  · intro _; rfl
  · intro v hv; simp [State.modify, addVersion, hv]))

/-! ### What each successful operation does -/

/-- Shorthand for the shape of a successful operation that changes one node
and keeps every version (it may add some). -/
def Modifies (s s' : State) : Prop :=
  ∃ id f, (∀ m, (f m).id = m.id) ∧ s'.nodes = (s.modify id f).nodes ∧
    s'.tombstones = s.tombstones ∧ ∀ v ∈ s.versions, v ∈ s'.versions

theorem createNode_ok {kind id parent name now s s'}
    (h : createNode kind id parent name now s = .ok s') :
    s.find? id = none ∧ s.tombstones.contains id = false ∧
    s' = { s with nodes := s.nodes ++ [Node.new kind id (some parent) name now] } := by
  simp only [createNode, State.idUsed, State.idBuried] at h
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

theorem write_ok {file vid content mediaType comment createdBy now s s'}
    (h : write file vid content mediaType comment createdBy now s = .ok s') : Modifies s s' := by
  simp only [write, fileNode, checkWritable, checkVersionLength] at h
  op_cases h
  all_goals modifies_from h

theorem revert_ok {file version vid comment createdBy now s s'}
    (h : revert file version vid comment createdBy now s = .ok s') : Modifies s s' := by
  simp only [revert, fileNode, versionOf, checkWritable, checkVersionLength] at h
  op_cases h
  all_goals modifies_from h

/-- The property operations touch nothing but `properties`. -/
def KeepsContent (s s' : State) : Prop :=
  s'.nodes = s.nodes ∧ s'.tombstones = s.tombstones ∧ s'.versions = s.versions ∧
    s'.versionTombstones = s.versionTombstones

theorem setProperty_ok {key value s s'} (h : setProperty key value s = .ok s') :
    KeepsContent s s' := by
  simp only [setProperty] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, rfl, rfl⟩)

theorem removeProperty_ok {key s s'} (h : removeProperty key s = .ok s') : KeepsContent s s' := by
  simp only [removeProperty] at h
  op_cases h
  all_goals (subst h; exact ⟨rfl, rfl, rfl, rfl⟩)

theorem setHead_ok {file version now s s'} (h : setHead file version now s = .ok s') :
    s' = s ∨ Modifies s s' := by
  simp only [setHead, fileNode, versionOf, checkWritable] at h
  op_cases h
  all_goals first
    | exact .inl h.symm
    | exact .inr (by modifies_from h)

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

theorem Modifies.versions {s s' : State} (h : Modifies s s') : ∀ v ∈ s.versions, v ∈ s'.versions := by
  obtain ⟨_, _, _, _, _, hv⟩ := h
  exact hv

theorem Modifies.mem_id {s s' : State} (h : Modifies s s') {n : Node} (hn : n ∈ s.nodes) :
    ∃ n' ∈ s'.nodes, n'.id = n.id := by
  have : n.id ∈ s'.nodes.map (·.id) := by rw [h.ids]; exact List.mem_map_of_mem hn
  simpa using this

/-! ### Every operation as one case analysis -/

/-- What a successful operation can be: no change to the tree, a change to one
node, a new node, a hard delete, or a change to the app properties alone. -/
inductive Outcome (s s' : State) : Prop where
  | same : s' = s → Outcome s s'
  | modifies : Modifies s s' → Outcome s s'
  | creates (n : Node) : s.find? n.id = none → s.tombstones.contains n.id = false →
      s' = { s with nodes := s.nodes ++ [n] } → Outcome s s'
  | purges (sub : List Node) : sub.all (·.isDeletable) → (∀ m ∈ sub, m ∈ s.nodes) →
      s' = s.removeNodes (sub.map (·.id)) → Outcome s s'
  | keeps : KeepsContent s s' → Outcome s s'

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
    exact .purges _ h1 (subtree_sub s id) rfl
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
  | purges sub _ _ h' => subst h'; exact List.mem_append_left _ ht
  | keeps hk => rw [hk.2.1]; exact ht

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
  | purges sub _ _ h' =>
    subst h'
    intro m hm
    have ⟨hm1, hm2⟩ := List.mem_filter.1 hm
    simp only [State.removeNodes, List.mem_append, not_or]
    refine ⟨inv m hm1, ?_⟩
    simpa using hm2
  | keeps hk => intro n hn; rw [hk.2.1]; rw [hk.1] at hn; exact inv n hn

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
  | purges sub _ _ h' =>
    subst h'
    exact inv.sublist ((List.filter_sublist).map _)
  | keeps hk => rw [hk.1]; exact inv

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
  | purges sub hall hsub h' =>
    subst h'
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

/-- A soft delete succeeds only if everything it hides is deletable. -/
theorem softDelete_needs_deletable_subtree {id : Id} {now : Time} {s s' : State}
    (h : softDelete id now s = .ok s') : ∀ n ∈ s.subtree id, n.isDeletable = true := by
  intro n hn
  exact List.all_eq_true.1 (softDelete_ok h).1 n hn

/-- A version never disappears without leaving a tombstone. No operation changes
a version's fields (each one keeps `v` itself), so versions are immutable. -/
theorem versions_kept {op : Op} {s s' : State} (h : op.apply s = .ok s') :
    ∀ v ∈ s.versions, v ∈ s'.versions ∨ v.id ∈ s'.versionTombstones := by
  intro v hv
  cases outcome h with
  | same h' => subst h'; exact .inl hv
  | modifies hm => exact .inl (hm.versions v hv)
  | creates n _ _ h' => subst h'; exact .inl hv
  | purges sub _ _ h' =>
    subst h'
    cases hc : (sub.map (·.id)).contains v.node
    · exact .inl (List.mem_filter.2 ⟨hv, by simpa using hc⟩)
    · exact .inr (List.mem_append_right _ (List.mem_map_of_mem (List.mem_filter.2 ⟨hv, hc⟩)))
  | keeps hk => exact .inl (hk.2.2.1 ▸ hv)

/-- The checks shared by every content change refuse a file that is not writable. -/
theorem checkWritable_refuses {s : State} {file : Id} {n : Node} (hn : s.find? file = some n)
    (hw : n.isWritable = false) {m : Node} {u : Unit}
    (h1 : fileNode file s = .ok m) (h2 : checkWritable file m s = .ok u) : False := by
  simp only [fileNode, hn, throw, throwThe, MonadExceptOf.throw, bind, Except.bind, pure,
    Except.pure] at h1
  split at h1 <;> simp_all [checkWritable, throw, throwThe, MonadExceptOf.throw, bind, Except.bind,
    pure, Except.pure]
  split at h2 <;> simp_all

/-- `write`, `setHead` and `revert` fail on a file that is not writable. -/
theorem content_frozen {s : State} {file : Id} {n : Node} (hn : s.find? file = some n)
    (hw : n.isWritable = false) :
    (∀ vid content mediaType comment createdBy now s',
      write file vid content mediaType comment createdBy now s ≠ .ok s') ∧
    (∀ version now s', setHead file version now s ≠ .ok s') ∧
    (∀ version vid comment createdBy now s',
      revert file version vid comment createdBy now s ≠ .ok s') := by
  refine ⟨?_, ?_, ?_⟩
  · intro vid content mediaType comment createdBy now s' h
    simp only [write] at h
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


/-! ### From "preserved" to "always"

The theorems above show that an operation keeps a property. Together with the
new container having it, the property holds in every container that
operations can produce. -/

/-- The states operations can produce from a new container. -/
inductive Reachable : State → Prop
  | empty (now : Time) (chunkSize : Nat) : Reachable (State.empty now chunkSize)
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
  | empty now chunkSize => exact empty_nodeIdsUnique now chunkSize
  | step _ _ hop ih => exact ids_stay_unique ih hop

/-- No node carries a tombstoned ID in any container. -/
theorem reachable_noTombstonedNodes {s : State} (h : Reachable s) : NoTombstonedNodes s := by
  induction h with
  | empty now chunkSize => exact empty_noTombstonedNodes now chunkSize
  | step _ _ hop ih => exact hard_deleted_never_return ih hop

/-- A non-deletable node survives every single operation, in every container.
(A sequence may first make it deletable.) -/
theorem reachable_non_deletable_survives {op : Op} {s s' : State} (hr : Reachable s) {n : Node}
    (hn : n ∈ s.nodes) (hd : n.isDeletable = false) (h : op.apply s = .ok s') :
    ∃ n' ∈ s'.nodes, n'.id = n.id :=
  non_deletable_survives (reachable_nodeIdsUnique hr) hn hd h

end Amqhora
