/-
Amqhora specification: proofs that every operation keeps the folder tree
valid.

`TreeInv` collects the tree's invariants as propositions: unique node IDs,
exactly one root (with the root's ID, no parent, no name, no head, never
soft-deleted), every other node has a parent that exists and is a folder or
the root, no cycles (`ranked`: a parent ranks below its child), unique names
among the siblings that are not soft-deleted, and valid names. Every
operation keeps it (`op_treeInv`), so every container has it
(`reachable_treeInv`), and with it the Boolean checks of `State.wellFormed`:
`onlyRoot`, `parentsValid`, `acyclic`, `namesUnique` and `namesValid`
(`reachable_tree_wellFormed`).
-/
import Amqhora.Proofs
import Amqhora.Invariants

namespace Amqhora

/-! ### Finding nodes -/

theorem find?_mem {s : State} {i : Id} {m : Node} (h : s.find? i = some m) : m ∈ s.nodes ∧ m.id = i := by
  simp only [State.find?] at h
  exact ⟨List.mem_of_find?_eq_some h, by simpa using List.find?_some h⟩

theorem find?_of_mem {s : State} (hu : NodeIdsUnique s) {n : Node} (hn : n ∈ s.nodes) :
    s.find? n.id = some n := by
  cases h : s.find? n.id with
  | none => exact absurd rfl (find?_none h n hn)
  | some m =>
    obtain ⟨hm, hid⟩ := find?_mem h
    rw [eq_of_id_eq hu hm hn hid]

theorem find?_some_of_mem {s : State} {n : Node} (hn : n ∈ s.nodes) : ∃ m, s.find? n.id = some m := by
  cases h : s.find? n.id with
  | none => exact absurd rfl (find?_none h n hn)
  | some m => exact ⟨m, rfl⟩

/-! ### Ancestors without fuel -/

/-- `x` is an ancestor of `y`: some number of parent links lead from `y` to `x`. -/
def Anc (s : State) (x y : Id) : Prop := ∃ k, x ∈ s.ancestorsAux k y

theorem ancestorsAux_succ (s : State) (k : Nat) (y : Id) :
    s.ancestorsAux (k + 1) y = match s.parentOf? y with
      | none => []
      | some p => p :: s.ancestorsAux k p := rfl

theorem anc_of_parent {s : State} {x y q : Id} (h : s.parentOf? y = some q) :
    Anc s x y ↔ x = q ∨ Anc s x q := by
  constructor
  · rintro ⟨k, hk⟩
    cases k with
    | zero => simp [State.ancestorsAux] at hk
    | succ k =>
      rw [ancestorsAux_succ, h] at hk
      rcases List.mem_cons.1 hk with hk | hk
      · exact .inl hk
      · exact .inr ⟨k, hk⟩
  · rintro (rfl | ⟨k, hk⟩)
    · exact ⟨1, by rw [ancestorsAux_succ, h]; simp⟩
    · exact ⟨k + 1, by rw [ancestorsAux_succ, h]; exact List.mem_cons_of_mem _ hk⟩

theorem not_anc_of_none {s : State} {x y : Id} (h : s.parentOf? y = none) : ¬ Anc s x y := by
  rintro ⟨k, hk⟩
  cases k with
  | zero => simp [State.ancestorsAux] at hk
  | succ k => rw [ancestorsAux_succ, h] at hk; simp at hk

theorem anc_trans {s : State} {x y z : Id} (hxy : Anc s x y) (hzx : Anc s z x) : Anc s z y := by
  obtain ⟨k, hk⟩ := hxy
  induction k generalizing y with
  | zero => simp [State.ancestorsAux] at hk
  | succ k ih =>
    rw [ancestorsAux_succ] at hk
    cases hp : s.parentOf? y with
    | none => rw [hp] at hk; simp at hk
    | some q =>
      rw [hp] at hk
      refine (anc_of_parent hp).2 (.inr ?_)
      rcases List.mem_cons.1 hk with rfl | hk
      · exact hzx
      · exact ih hk

theorem ancestorsAux_prefix_succ (s : State) : ∀ k y, s.ancestorsAux k y <+: s.ancestorsAux (k + 1) y
  | 0, _ => by simp [State.ancestorsAux]
  | k + 1, y => by
    rw [ancestorsAux_succ, ancestorsAux_succ s (k + 1)]
    cases s.parentOf? y with
    | none => exact List.prefix_refl _
    | some p => exact (List.prefix_cons_inj p).2 (ancestorsAux_prefix_succ s k p)

theorem ancestorsAux_mono {s : State} {k k' : Nat} {x y : Id} (hk : k ≤ k') (h : x ∈ s.ancestorsAux k y) :
    x ∈ s.ancestorsAux k' y := by
  induction hk with
  | refl => exact h
  | step _ ih => exact (ancestorsAux_prefix_succ s _ y).subset ih

theorem ancestorsAux_stable_succ (s : State) : ∀ k y, (s.ancestorsAux k y).length < k →
    s.ancestorsAux (k + 1) y = s.ancestorsAux k y
  | 0, _, h => by simp at h
  | k + 1, y, h => by
    rw [ancestorsAux_succ] at h
    rw [ancestorsAux_succ s (k + 1), ancestorsAux_succ s k]
    cases hp : s.parentOf? y with
    | none => rfl
    | some p =>
      rw [hp] at h
      simp only [List.length_cons, Nat.add_lt_add_iff_right] at h
      simp only [ancestorsAux_stable_succ s k p h]

theorem ancestorsAux_stable {s : State} {k : Nat} {y : Id} (h : (s.ancestorsAux k y).length < k) :
    ∀ k', k ≤ k' → s.ancestorsAux k' y = s.ancestorsAux k y := by
  intro k' hk
  induction hk with
  | refl => rfl
  | step hle ih =>
    rename_i m
    rw [ancestorsAux_stable_succ s m y (by rw [ih]; exact Nat.lt_of_lt_of_le h hle), ih]

/-- Two ancestors of one node: one is an ancestor of the other, or they are equal. -/
theorem anc_linear {s : State} {x1 x2 y : Id} (h1 : Anc s x1 y) (h2 : Anc s x2 y) :
    x1 = x2 ∨ Anc s x1 x2 ∨ Anc s x2 x1 := by
  obtain ⟨k, hk1⟩ := h1
  obtain ⟨k2, hk2⟩ := h2
  have hk1' := ancestorsAux_mono (Nat.le_max_left k k2) hk1
  have hk2' := ancestorsAux_mono (Nat.le_max_right k k2) hk2
  clear hk1 hk2
  generalize max k k2 = m at hk1' hk2'
  induction m generalizing y with
  | zero => simp [State.ancestorsAux] at hk1'
  | succ m ih =>
    rw [ancestorsAux_succ] at hk1' hk2'
    cases hp : s.parentOf? y with
    | none => rw [hp] at hk1'; simp at hk1'
    | some q =>
      rw [hp] at hk1' hk2'
      rcases List.mem_cons.1 hk1' with rfl | h1 <;> rcases List.mem_cons.1 hk2' with rfl | h2
      · exact .inl rfl
      · exact .inr (.inr ⟨m, h2⟩)
      · exact .inr (.inl ⟨m, h1⟩)
      · exact ih h1 h2

/-! ### The invariant -/

/-- The folder tree's invariants. -/
structure TreeInv (s : State) : Prop where
  ids : NodeIdsUnique s
  roots : (s.nodes.filter (·.kind == .root)).map (·.id) = [rootId]
  rootShape : ∀ r ∈ s.nodes, r.kind = .root →
    r.parent = none ∧ r.name = "" ∧ r.head = none ∧ r.deletedAt = none
  parents : ∀ n ∈ s.nodes, n.kind ≠ .root →
    ∃ p m, n.parent = some p ∧ s.find? p = some m ∧ m.kind ≠ .file
  /-- No cycles: some rank decreases from every node to its parent. -/
  ranked : ∃ r : Id → Nat, ∀ n ∈ s.nodes, ∀ p, n.parent = some p → r p < r n.id
  names : ∀ a ∈ s.nodes, ∀ b ∈ s.nodes, a.deletedAt = none → b.deletedAt = none → a.parent.isSome →
    a.parent = b.parent → a.name = b.name → a.id = b.id
  valid : ∀ n ∈ s.nodes, n.kind ≠ .root → validName n.name = true

theorem TreeInv.of_nodes {s s' : State} (h : s'.nodes = s.nodes) (inv : TreeInv s) : TreeInv s' := by
  have hf : ∀ p, s'.find? p = s.find? p := by intro p; simp [State.find?, h]
  obtain ⟨h1, h2, h3, h4, h5, h6, h7⟩ := inv
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp only [NodeIdsUnique, hf, h] at * <;> assumption

section
variable {s : State} (inv : TreeInv s)
include inv

theorem TreeInv.root_mem : ∃ r ∈ s.nodes, r.id = rootId ∧ r.kind = .root := by
  have h := inv.roots
  have : rootId ∈ (s.nodes.filter (·.kind == .root)).map (·.id) := by rw [h]; simp
  obtain ⟨r, hr, hid⟩ := List.mem_map.1 this
  have := List.mem_filter.1 hr
  exact ⟨r, this.1, hid, by simpa using this.2⟩

theorem TreeInv.root_id {r : Node} (hr : r ∈ s.nodes) (hk : r.kind = .root) : r.id = rootId := by
  have : r.id ∈ (s.nodes.filter (·.kind == .root)).map (·.id) :=
    List.mem_map_of_mem (List.mem_filter.2 ⟨hr, by simp [hk]⟩)
  rw [inv.roots] at this
  simpa using this

/-- A node with a parent is not the root. -/
theorem TreeInv.not_root_of_parent {n : Node} (hn : n ∈ s.nodes) {p : Id} (hp : n.parent = some p) :
    n.kind ≠ .root := by
  intro hk
  rw [(inv.rootShape n hn hk).1] at hp
  cases hp

theorem TreeInv.parent_exists {y q : Id} (h : s.parentOf? y = some q) : ∃ m, s.find? q = some m := by
  simp only [State.parentOf?, Option.bind_eq_some_iff] at h
  obtain ⟨n, hn, hq⟩ := h
  obtain ⟨hmem, -⟩ := find?_mem hn
  obtain ⟨p, m, hp, hm, -⟩ := inv.parents n hmem (inv.not_root_of_parent hmem hq)
  rw [hq] at hp
  cases hp
  exact ⟨m, hm⟩

omit inv in
theorem rank_parent {r : Id → Nat} (hr : ∀ n ∈ s.nodes, ∀ p, n.parent = some p → r p < r n.id)
    {y q : Id} (h : s.parentOf? y = some q) : r q < r y := by
  simp only [State.parentOf?, Option.bind_eq_some_iff] at h
  obtain ⟨n, hn, hq⟩ := h
  obtain ⟨hmem, hid⟩ := find?_mem hn
  exact hid ▸ hr n hmem q hq

omit inv in
theorem rank_anc {r : Id → Nat} (hr : ∀ n ∈ s.nodes, ∀ p, n.parent = some p → r p < r n.id)
    {x y : Id} (h : Anc s x y) : r x < r y := by
  obtain ⟨k, hk⟩ := h
  induction k generalizing y with
  | zero => simp [State.ancestorsAux] at hk
  | succ k ih =>
    rw [ancestorsAux_succ] at hk
    cases hp : s.parentOf? y with
    | none => rw [hp] at hk; simp at hk
    | some q =>
      rw [hp] at hk
      have hq := rank_parent hr hp
      rcases List.mem_cons.1 hk with rfl | hk
      · exact hq
      · exact Nat.lt_trans (ih hk) hq

theorem TreeInv.not_anc_self {x : Id} : ¬ Anc s x x := by
  obtain ⟨r, hr⟩ := inv.ranked
  intro h
  exact Nat.lt_irrefl _ (rank_anc hr h)

/-- The ancestors of any node fit into fewer links than there are nodes. -/
theorem TreeInv.ancestorsAux_short (k : Nat) (y : Id) : (s.ancestorsAux k y).length < s.nodes.length := by
  obtain ⟨r, hr⟩ := inv.ranked
  obtain ⟨root, hroot, -, -⟩ := inv.root_mem
  have hpos : 0 < s.nodes.length := List.length_pos_of_mem hroot
  -- every ancestor is a node and ranks below the ones before it
  have key : ∀ k y, (s.ancestorsAux k y).Pairwise (fun a b => r b < r a) ∧
      ∀ x ∈ s.ancestorsAux k y, x ∈ s.nodes.map (·.id) ∧ r x < r y := by
    intro k
    induction k with
    | zero => intro y; simp [State.ancestorsAux]
    | succ k ih =>
      intro y
      rw [ancestorsAux_succ]
      cases hp : s.parentOf? y with
      | none => simp
      | some q =>
        obtain ⟨hpw, hmem⟩ := ih q
        have hq := rank_parent hr hp
        obtain ⟨m, hm⟩ := inv.parent_exists hp
        obtain ⟨hm1, hm2⟩ := find?_mem hm
        refine ⟨List.pairwise_cons.2 ⟨fun a ha => (hmem a ha).2, hpw⟩, ?_⟩
        intro x hx
        rcases List.mem_cons.1 hx with rfl | hx
        · exact ⟨List.mem_map.2 ⟨m, hm1, hm2⟩, hq⟩
        · exact ⟨(hmem x hx).1, Nat.lt_trans (hmem x hx).2 hq⟩
  obtain ⟨hpw, hmem⟩ := key k y
  cases hy : s.find? y with
  | none =>
    cases k with
    | zero => simpa [State.ancestorsAux] using hpos
    | succ k =>
      rw [ancestorsAux_succ]
      simp [State.parentOf?, hy, hpos]
  | some n =>
    obtain ⟨hn, hid⟩ := find?_mem hy
    have hnd : (y :: s.ancestorsAux k y).Nodup := by
      refine List.nodup_cons.2 ⟨fun h => Nat.lt_irrefl _ (hmem y h).2, ?_⟩
      refine List.nodup_iff_pairwise_ne.2 (hpw.imp fun h heq => ?_)
      subst heq; exact Nat.lt_irrefl _ h
    have hsub : (y :: s.ancestorsAux k y) ⊆ s.nodes.map (·.id) := by
      intro x hx
      rcases List.mem_cons.1 hx with rfl | hx
      · exact List.mem_map.2 ⟨n, hn, hid⟩
      · exact (hmem x hx).1
    have := hnd.length_le_of_subset hsub
    simp only [List.length_cons, List.length_map] at this
    omega

theorem TreeInv.mem_ancestors_iff {x y : Id} : x ∈ s.ancestors y ↔ Anc s x y := by
  constructor
  · intro h; exact ⟨_, h⟩
  · rintro ⟨k, hk⟩
    unfold State.ancestors
    by_cases hle : k ≤ s.nodes.length
    · exact ancestorsAux_mono hle hk
    · have := ancestorsAux_stable (inv.ancestorsAux_short s.nodes.length y) k (by omega)
      rw [← this]; exact hk

/-- Every node but the root has the root as an ancestor. -/
theorem TreeInv.anc_root {n : Node} (hn : n ∈ s.nodes) : n.id = rootId ∨ Anc s rootId n.id := by
  obtain ⟨r, hr⟩ := inv.ranked
  generalize hk : r n.id = k
  induction k using Nat.strongRecOn generalizing n with
  | _ k ih =>
    by_cases hroot : n.kind = .root
    · exact .inl (inv.root_id hn hroot)
    · obtain ⟨p, m, hp, hm, -⟩ := inv.parents n hn hroot
      have hpo : s.parentOf? n.id = some p := by
        simp [State.parentOf?, find?_of_mem inv.ids hn, hp]
      obtain ⟨hm1, hm2⟩ := find?_mem hm
      have hlt : r m.id < k := hk ▸ hm2 ▸ hr n hn p hp
      refine .inr ((anc_of_parent hpo).2 ?_)
      rcases ih _ hlt hm1 rfl with h | h
      · exact .inl (h ▸ hm2.symm ▸ rfl)
      · exact .inr (hm2 ▸ h)

end

/-! ### The Boolean checks follow -/

section
variable {s : State} (inv : TreeInv s)
include inv

theorem TreeInv.find_root : ∃ r, s.find? rootId = some r ∧ r.kind = .root := by
  obtain ⟨r, hr, hid, hk⟩ := inv.root_mem
  exact ⟨r, hid ▸ find?_of_mem inv.ids hr, hk⟩

theorem TreeInv.onlyRoot : s.onlyRoot = true := by
  obtain ⟨r, hr, hk⟩ := inv.find_root
  obtain ⟨h1, h2, h3, h4⟩ := inv.rootShape r (find?_mem hr).1 hk
  simp [State.onlyRoot, inv.roots, hr, h1, h2, h3, h4]

theorem TreeInv.parentsValid : s.parentsValid = true := by
  simp only [State.parentsValid, List.all_eq_true, Bool.or_eq_true, beq_iff_eq]
  intro n hn
  by_cases hk : n.kind = .root
  · exact .inl hk
  · obtain ⟨p, m, hp, hm, hf⟩ := inv.parents n hn hk
    refine .inr ?_
    simp [hp, hm, hf]

theorem TreeInv.acyclic : s.acyclic = true := by
  simp only [State.acyclic, List.all_eq_true, Bool.or_eq_true, beq_iff_eq, List.contains_iff_mem]
  intro n hn
  rcases inv.anc_root hn with h | h
  · exact .inl h
  · exact .inr (inv.mem_ancestors_iff.2 h)

theorem TreeInv.namesValid : s.namesValid = true := by
  simp only [State.namesValid, List.all_eq_true, Bool.or_eq_true, beq_iff_eq]
  intro n hn
  by_cases hk : n.kind = .root
  · exact .inl hk
  · exact .inr (inv.valid n hn hk)

omit inv in
/-- A list without duplicates whose elements all equal `n`, and that holds
`n`, is `[n]`. -/
theorem length_eq_one_of_all_eq {α} {l : List α} {n : α} (hd : l.Nodup) (hn : n ∈ l)
    (hall : ∀ m ∈ l, m = n) : l.length = 1 := by
  match l, hd with
  | [], _ => simp at hn
  | [_], _ => rfl
  | a :: b :: rest, hd =>
    have ha := hall a (by simp)
    have hb := hall b (by simp)
    subst ha
    simp [hb] at hd

theorem TreeInv.nodes_nodup : s.nodes.Nodup := by
  have := inv.ids
  unfold NodeIdsUnique at this
  refine List.nodup_iff_pairwise_ne.2 ((List.pairwise_map.1 (List.nodup_iff_pairwise_ne.1 this)).imp ?_)
  intro a b h heq
  exact h (congrArg Node.id heq)

theorem TreeInv.namesUnique : s.namesUnique = true := by
  simp only [State.namesUnique, List.all_eq_true, Bool.or_eq_true, beq_iff_eq]
  intro n hn
  by_cases hk : n.kind = .root
  · exact .inl (.inl hk)
  cases hd : n.deletedAt with
  | some _ => exact .inl (.inr rfl)
  | none =>
    refine .inr (length_eq_one_of_all_eq (inv.nodes_nodup.sublist List.filter_sublist)
      (List.mem_filter.2 ⟨hn, by simp [hd]⟩) ?_)
    intro m hm
    obtain ⟨hm1, hm2⟩ := List.mem_filter.1 hm
    simp only [Bool.and_eq_true, beq_iff_eq, Option.isNone_iff_eq_none] at hm2
    obtain ⟨p, -, hp, -, -⟩ := inv.parents n hn hk
    exact eq_of_id_eq inv.ids hm1 hn
      (inv.names m hm1 n hn hm2.2 hd (by simp [hm2.1.1, hp]) hm2.1.1 hm2.1.2)

end

/-! ### Changing nodes in place -/

theorem find?_map_ids {l : List Node} {f : Node → Node} (hf : ∀ n ∈ l, (f n).id = n.id) (p : Id) :
    (l.map f).find? (·.id == p) = (l.find? (·.id == p)).map f := by
  induction l with
  | nil => rfl
  | cons a l ih =>
    simp only [List.map_cons, List.find?_cons, hf a (by simp)]
    split
    · rfl
    · exact ih fun n hn => hf n (List.mem_cons_of_mem _ hn)

theorem roots_map {l : List Node} {f : Node → Node} (hf : ∀ n ∈ l, (f n).id = n.id ∧ (f n).kind = n.kind) :
    ((l.map f).filter (·.kind == .root)).map (·.id) = (l.filter (·.kind == .root)).map (·.id) := by
  induction l with
  | nil => rfl
  | cons a l ih =>
    have ha := hf a (by simp)
    have ih := ih fun n hn => hf n (List.mem_cons_of_mem _ hn)
    simp only [List.map_cons, List.filter_cons, ha.2]
    split <;> simp [ih, ha.1]

/-- Changing one node `x`: the change keeps its ID and kind and it is not the
root; its parent exists, is no file, and is neither `x` nor below it; its
name is valid; if it is not soft-deleted, no other node that is not
soft-deleted has its parent and name. -/
theorem TreeInv.update {s s' : State} (inv : TreeInv s) {x : Id} {nx : Node} (hx : s.find? x = some nx)
    (F : Node → Node) (hF : ∀ n ∈ s.nodes, n.id ≠ x → F n = n) (hs' : s'.nodes = s.nodes.map F)
    (hid : (F nx).id = x) (hkind : (F nx).kind = nx.kind) (hroot : nx.kind ≠ .root)
    (hpar : ∃ p m, (F nx).parent = some p ∧ s.find? p = some m ∧ m.kind ≠ .file ∧ p ≠ x ∧ ¬ Anc s x p)
    (hname : validName (F nx).name = true)
    (hlive : (F nx).deletedAt = none → ∀ b ∈ s.nodes, b.id ≠ x → b.deletedAt = none →
      b.parent = (F nx).parent → b.name = (F nx).name → False) :
    TreeInv s' := by
  classical
  obtain ⟨hxm, hxid⟩ := find?_mem hx
  have hnx : ∀ n ∈ s.nodes, n.id = x → n = nx := fun n hn h => eq_of_id_eq inv.ids hn hxm (h.trans hxid.symm)
  have hik : ∀ n ∈ s.nodes, (F n).id = n.id ∧ (F n).kind = n.kind := by
    intro n hn
    by_cases h : n.id = x
    · rw [hnx n hn h, hid, hkind, hxid]; exact ⟨rfl, rfl⟩
    · rw [hF n hn h]; exact ⟨rfl, rfl⟩
  have hfind : ∀ p, s'.find? p = (s.find? p).map F := by
    intro p; simp only [State.find?, hs']; exact find?_map_ids (fun n hn => (hik n hn).1) p
  have hmem : ∀ {n'}, n' ∈ s'.nodes → ∃ n ∈ s.nodes, F n = n' := by
    intro n' h; rw [hs'] at h; exact List.mem_map.1 h
  obtain ⟨p, m, hp, hm, hmk, hpx, hanc⟩ := hpar
  obtain ⟨r, hr⟩ := inv.ranked
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · unfold NodeIdsUnique
    rw [hs', List.map_map]
    have : ∀ n ∈ s.nodes, ((·.id) ∘ F) n = n.id := fun n hn => (hik n hn).1
    rw [List.map_congr_left this]
    exact inv.ids
  · rw [hs', roots_map hik, inv.roots]
  · intro n' hn' hk
    obtain ⟨n, hn, rfl⟩ := hmem hn'
    by_cases h : n.id = x
    · rw [hnx n hn h, hkind] at hk; exact absurd hk hroot
    · rw [hF n hn h] at hk ⊢; exact inv.rootShape n hn hk
  · intro n' hn' hk
    obtain ⟨n, hn, rfl⟩ := hmem hn'
    by_cases h : n.id = x
    · subst h
      rw [hnx n hn rfl]
      refine ⟨p, F m, hp, by rw [hfind, hm]; rfl, ?_⟩
      rw [(hik m (find?_mem hm).1).2]; exact hmk
    · rw [hF n hn h] at hk ⊢
      obtain ⟨q, k, hq, hk', hkf⟩ := inv.parents n hn hk
      refine ⟨q, F k, hq, by rw [hfind, hk']; rfl, ?_⟩
      rw [(hik k (find?_mem hk').1).2]; exact hkf
  · -- the moved subtree ranks above its new parent
    refine ⟨fun y => if y = x ∨ Anc s x y then r y + r p + 1 else r y, ?_⟩
    intro n' hn' q hq
    obtain ⟨n, hn, rfl⟩ := hmem hn'
    by_cases h : n.id = x
    · have := hnx n hn h
      subst this
      rw [hp] at hq
      cases hq
      dsimp only
      simp only [hid, hpx, hanc, or_self, true_or, ite_true, ite_false]
      omega
    · rw [hF n hn h] at hq ⊢
      have hpo : s.parentOf? n.id = some q := by simp [State.parentOf?, find?_of_mem inv.ids hn, hq]
      have hlt := hr n hn q hq
      by_cases ha : Anc s x n.id
      · have : x = q ∨ Anc s x q := (anc_of_parent hpo).1 ha
        have c : q = x ∨ Anc s x q := by rcases this with h | h; exact .inl h.symm; exact .inr h
        dsimp only
        simp only [ha, c, or_true, ite_true]
        omega
      · have h1 : ¬ (q = x ∨ Anc s x q) := by
          rintro (rfl | h')
          · exact ha ((anc_of_parent hpo).2 (.inl rfl))
          · exact ha ((anc_of_parent hpo).2 (.inr h'))
        dsimp only
        simp only [h, ha, h1, or_self, ite_false]
        exact hlt
  · intro a' ha' b' hb' hda hdb hsome hpar' hname'
    obtain ⟨a, ha, rfl⟩ := hmem ha'
    obtain ⟨b, hb, rfl⟩ := hmem hb'
    by_cases hax : a.id = x <;> by_cases hbx : b.id = x
    · rw [(hik a ha).1, (hik b hb).1, hax, hbx]
    · rw [hnx a ha hax] at hda hpar' hname'
      rw [hF b hb hbx] at hdb hpar' hname'
      exact (hlive hda b hb hbx hdb hpar'.symm hname'.symm).elim
    · rw [hnx b hb hbx] at hdb hpar' hname'
      rw [hF a ha hax] at hda hpar' hname'
      exact (hlive hdb a ha hax hda hpar' hname').elim
    · rw [hF a ha hax] at *
      rw [hF b hb hbx] at *
      exact inv.names a ha b hb hda hdb hsome hpar' hname'
  · intro n' hn' hk
    obtain ⟨n, hn, rfl⟩ := hmem hn'
    by_cases h : n.id = x
    · rw [hnx n hn h]; exact hname
    · rw [hF n hn h] at hk ⊢; exact inv.valid n hn hk

theorem TreeInv.modify {s : State} (inv : TreeInv s) {x : Id} {nx : Node} (hx : s.find? x = some nx)
    (g : Node → Node) (hid : (g nx).id = x) (hkind : (g nx).kind = nx.kind) (hroot : nx.kind ≠ .root)
    (hpar : ∃ p m, (g nx).parent = some p ∧ s.find? p = some m ∧ m.kind ≠ .file ∧ p ≠ x ∧ ¬ Anc s x p)
    (hname : validName (g nx).name = true)
    (hlive : (g nx).deletedAt = none → ∀ b ∈ s.nodes, b.id ≠ x → b.deletedAt = none →
      b.parent = (g nx).parent → b.name = (g nx).name → False) :
    TreeInv (s.modify x g) := by
  have hxid := (find?_mem hx).2
  refine inv.update hx (fun n => if n.id == x then { g n with changeCount := bumpChangeCount n.changeCount } else n)
    ?_ rfl ?_ ?_ hroot ?_ ?_ ?_
  · intro n _ h; simp [h]
  all_goals simp only [hxid, beq_self_eq_true, ite_true]
  all_goals assumption

/-- The parent of a node that is not the root is fine as a parent. -/
theorem TreeInv.parent_ok {s : State} (inv : TreeInv s) {x : Id} {nx : Node} (hx : s.find? x = some nx)
    (hroot : nx.kind ≠ .root) :
    ∃ p m, nx.parent = some p ∧ s.find? p = some m ∧ m.kind ≠ .file ∧ p ≠ x ∧ ¬ Anc s x p := by
  obtain ⟨hxm, hxid⟩ := find?_mem hx
  obtain ⟨p, m, hp, hm, hmk⟩ := inv.parents nx hxm hroot
  obtain ⟨r, hr⟩ := inv.ranked
  have hlt := hr nx hxm p hp
  rw [hxid] at hlt
  refine ⟨p, m, hp, hm, hmk, fun h => ?_, fun h => ?_⟩
  · subst h; exact Nat.lt_irrefl _ hlt
  · exact Nat.lt_asymm hlt (rank_anc hr h)

/-- A node that is not soft-deleted keeps its name and parent: no other node clashes. -/
theorem TreeInv.live_ok {s : State} (inv : TreeInv s) {x : Id} {nx : Node} (hx : s.find? x = some nx)
    (hroot : nx.kind ≠ .root) :
    nx.deletedAt = none → ∀ b ∈ s.nodes, b.id ≠ x → b.deletedAt = none →
      b.parent = nx.parent → b.name = nx.name → False := by
  intro hd b hb hbx hdb hp hn
  obtain ⟨hxm, hxid⟩ := find?_mem hx
  obtain ⟨p, -, hp', -, -⟩ := inv.parents nx hxm hroot
  exact hbx ((inv.names b hb nx hxm hdb hd (by simp [hp, hp']) hp hn).trans hxid)

/-- A change of a node that is not the root and keeps everything the tree depends on. -/
theorem TreeInv.modify_same {s : State} (inv : TreeInv s) {x : Id} {nx : Node} (hx : s.find? x = some nx)
    (hroot : nx.kind ≠ .root) (g : Node → Node) (hid : (g nx).id = nx.id) (hkind : (g nx).kind = nx.kind)
    (hp : (g nx).parent = nx.parent) (hn : (g nx).name = nx.name) (hd : (g nx).deletedAt = nx.deletedAt) :
    TreeInv (s.modify x g) := by
  have hxid := (find?_mem hx).2
  refine inv.modify hx g (hid.trans hxid) hkind hroot (hp ▸ inv.parent_ok hx hroot) ?_ ?_
  · rw [hn]; exact inv.valid nx (find?_mem hx).1 hroot
  · rw [hp, hn, hd]; exact inv.live_ok hx hroot

/-! ### Adding, removing and relabelling nodes -/

theorem find?_append_of_some {l l' : List Node} {p : Id} {m : Node} (h : l.find? (·.id == p) = some m) :
    (l ++ l').find? (·.id == p) = some m := by
  rw [List.find?_append, h]; rfl

/-- Appending new nodes: fresh, distinct IDs, none a root, parents that exist
(perhaps among the new nodes) and are no files, ranks that still decrease,
valid names, and no clash with a sibling. -/
theorem TreeInv.append {s s' : State} (inv : TreeInv s) (ns : List Node) (hs' : s'.nodes = s.nodes ++ ns)
    (hfresh : ∀ n ∈ ns, s.find? n.id = none) (hnd : (ns.map (·.id)).Nodup)
    (hkind : ∀ n ∈ ns, n.kind ≠ .root)
    (hpar : ∀ n ∈ ns, ∃ p m, n.parent = some p ∧ s'.find? p = some m ∧ m.kind ≠ .file)
    (hrank : ∃ r : Id → Nat, ∀ n ∈ s'.nodes, ∀ p, n.parent = some p → r p < r n.id)
    (hname : ∀ n ∈ ns, validName n.name = true)
    (hlive : ∀ a ∈ ns, ∀ b ∈ s'.nodes, a.deletedAt = none → b.deletedAt = none →
      a.parent = b.parent → a.name = b.name → a.id = b.id) :
    TreeInv s' := by
  have hfind : ∀ p m, s.find? p = some m → s'.find? p = some m := by
    intro p m h; simp only [State.find?, hs'] at h ⊢; exact find?_append_of_some h
  refine ⟨?_, ?_, ?_, ?_, hrank, ?_, ?_⟩
  · unfold NodeIdsUnique
    rw [hs', List.map_append]
    refine List.nodup_append.2 ⟨inv.ids, hnd, ?_⟩
    intro a ha b hb heq
    obtain ⟨m, hm, rfl⟩ := List.mem_map.1 ha
    obtain ⟨k, hk, rfl⟩ := List.mem_map.1 hb
    exact find?_none (hfresh k hk) m hm heq
  · rw [hs', List.filter_append, List.map_append, inv.roots]
    have : ns.filter (·.kind == .root) = [] := by
      rw [List.filter_eq_nil_iff]; intro n hn; simpa using hkind n hn
    rw [this]; rfl
  · intro r hr hk
    rw [hs'] at hr
    rcases List.mem_append.1 hr with hr | hr
    · exact inv.rootShape r hr hk
    · exact absurd hk (hkind r hr)
  · intro n hn hk
    rw [hs'] at hn
    rcases List.mem_append.1 hn with hn | hn
    · obtain ⟨p, m, hp, hm, hmk⟩ := inv.parents n hn hk
      exact ⟨p, m, hp, hfind p m hm, hmk⟩
    · exact hpar n hn
  · intro a ha b hb hda hdb hsome hp hn
    have hb' := hb
    rw [hs'] at ha hb
    rcases List.mem_append.1 ha with ha | ha
    · rcases List.mem_append.1 hb with hb | hb
      · exact inv.names a ha b hb hda hdb hsome hp hn
      · exact (hlive b hb a (hs' ▸ List.mem_append_left _ ha) hdb hda hp.symm hn.symm).symm
    · exact hlive a ha b hb' hda hdb hp hn
  · intro n hn hk
    rw [hs'] at hn
    rcases List.mem_append.1 hn with hn | hn
    · exact inv.valid n hn hk
    · exact hname n hn

/-- Adding one new node. -/
theorem TreeInv.append_one {s : State} (inv : TreeInv s) (n : Node) (hfresh : s.find? n.id = none)
    (hkind : n.kind ≠ .root) {p : Id} {m : Node} (hp : n.parent = some p) (hm : s.find? p = some m)
    (hmk : m.kind ≠ .file) (hname : validName n.name = true)
    (hlive : n.deletedAt = none → ∀ b ∈ s.nodes, b.deletedAt = none → b.parent = n.parent →
      b.name = n.name → False) :
    TreeInv { s with nodes := s.nodes ++ [n] } := by
  classical
  obtain ⟨r, hr⟩ := inv.ranked
  have hmm := find?_mem hm
  refine inv.append [n] rfl (by simpa using hfresh) (by simp) (by simpa using hkind) ?_ ?_ (by simpa using hname) ?_
  · intro k hk
    simp only [List.mem_singleton] at hk
    subst hk
    refine ⟨p, m, hp, ?_, hmk⟩
    show (s.nodes ++ [k]).find? (·.id == p) = some m
    exact find?_append_of_some hm
  · refine ⟨fun i => if i = n.id then r p + 1 else r i, ?_⟩
    intro k hk q hq
    rcases List.mem_append.1 hk with hk | hk
    · have hkn : k.id ≠ n.id := fun h => find?_none hfresh k hk h
      have hqn : q ≠ n.id := by
        intro h
        obtain ⟨p', m', hp', hm', -⟩ := inv.parents k hk (inv.not_root_of_parent hk hq)
        rw [hq] at hp'; cases hp'
        exact find?_none hfresh m' (find?_mem hm').1 ((find?_mem hm').2.trans h)
      simp only [hkn, hqn, ite_false]
      exact hr k hk q hq
    · simp only [List.mem_singleton] at hk
      subst hk
      rw [hp] at hq; cases hq
      have hpn : p ≠ k.id := fun h => find?_none hfresh m hmm.1 (hmm.2.trans h)
      simp [hpn]
  · intro a ha b hb hda hdb hpar hn
    simp only [List.mem_singleton] at ha
    subst ha
    rcases List.mem_append.1 hb with hb | hb
    · exact (hlive hda b hb hdb hpar.symm hn.symm).elim
    · simp only [List.mem_singleton] at hb; rw [hb]

theorem find?_filter_of_some {l : List Node} {q : Node → Bool} {p : Id} {m : Node}
    (h : l.find? (·.id == p) = some m) (hq : q m = true) : (l.filter q).find? (·.id == p) = some m := by
  induction l with
  | nil => simp at h
  | cons a l ih =>
    rw [List.find?_cons] at h
    cases ha : (a.id == p)
    · rw [ha] at h
      simp only [List.filter_cons]
      split
      · rw [List.find?_cons, ha]; exact ih h
      · exact ih h
    · rw [ha] at h; cases h
      simp [hq, ha]

/-- Removing nodes: never the root, and every node that stays keeps its parent. -/
theorem TreeInv.remove {s s' : State} (inv : TreeInv s) (ids : List Id)
    (hs' : s'.nodes = s.nodes.filter (fun m => !ids.contains m.id))
    (hroot : ∀ r ∈ s.nodes, r.kind = .root → ids.contains r.id = false)
    (hclosed : ∀ n ∈ s.nodes, ids.contains n.id = false → ∀ p, n.parent = some p → ids.contains p = false) :
    TreeInv s' := by
  have hmem : ∀ {n}, n ∈ s'.nodes → n ∈ s.nodes ∧ ids.contains n.id = false := by
    intro n h; rw [hs'] at h; have := List.mem_filter.1 h; exact ⟨this.1, by simpa using this.2⟩
  obtain ⟨r, hr⟩ := inv.ranked
  refine ⟨?_, ?_, ?_, ?_, ⟨r, fun n hn => hr n (hmem hn).1⟩, ?_, ?_⟩
  · unfold NodeIdsUnique; rw [hs']; exact inv.ids.sublist (List.filter_sublist.map _)
  · rw [hs', List.filter_filter]
    have : ∀ n ∈ s.nodes, ((fun m : Node => m.kind == .root) n && !ids.contains n.id) =
        (fun m : Node => m.kind == .root) n := by
      intro n hn
      by_cases hk : n.kind = .root
      · have := hroot n hn hk
        simp only [hk, beq_self_eq_true, Bool.true_and, this, Bool.not_false]
      · simp [hk]
    rw [List.filter_congr this, inv.roots]
  · intro n hn hk; exact inv.rootShape n (hmem hn).1 hk
  · intro n hn hk
    obtain ⟨hn1, hn2⟩ := hmem hn
    obtain ⟨p, m, hp, hm, hmk⟩ := inv.parents n hn1 hk
    refine ⟨p, m, hp, ?_, hmk⟩
    have hmid := (find?_mem hm).2
    simp only [State.find?, hs'] at hm ⊢
    have := hclosed n hn1 hn2 p hp
    exact find?_filter_of_some hm (by simp only [hmid, this, Bool.not_false])
  · intro a ha b hb; exact inv.names a (hmem ha).1 b (hmem hb).1
  · intro n hn; exact inv.valid n (hmem hn).1

/-- Relabelling every node without touching what the tree depends on. -/
theorem TreeInv.map_same {s s' : State} (inv : TreeInv s) (f : Node → Node) (hs' : s'.nodes = s.nodes.map f)
    (hf : ∀ n, (f n).id = n.id ∧ (f n).parent = n.parent ∧ (f n).kind = n.kind ∧ (f n).name = n.name ∧
      (f n).deletedAt = n.deletedAt ∧ (f n).head = n.head) : TreeInv s' := by
  have hfind : ∀ p, s'.find? p = (s.find? p).map f := by
    intro p; simp only [State.find?, hs']; exact find?_map_ids (fun n _ => (hf n).1) p
  have hmem : ∀ {n'}, n' ∈ s'.nodes → ∃ n ∈ s.nodes, f n = n' := by
    intro n' h; rw [hs'] at h; exact List.mem_map.1 h
  obtain ⟨r, hr⟩ := inv.ranked
  refine ⟨?_, ?_, ?_, ?_, ⟨r, ?_⟩, ?_, ?_⟩
  · unfold NodeIdsUnique; rw [hs', List.map_map]
    have : ((·.id) ∘ f) = (·.id : Node → Id) := funext fun n => (hf n).1
    rw [this]; exact inv.ids
  · rw [hs', roots_map fun n _ => ⟨(hf n).1, (hf n).2.2.1⟩, inv.roots]
  · intro n' hn' hk
    obtain ⟨n, hn, rfl⟩ := hmem hn'
    obtain ⟨_, h2, h3, h4, h5, h6⟩ := hf n
    rw [h2, h4, h6, h5]; exact inv.rootShape n hn (h3 ▸ hk)
  · intro n' hn' hk
    obtain ⟨n, hn, rfl⟩ := hmem hn'
    obtain ⟨p, m, hp, hm, hmk⟩ := inv.parents n hn ((hf n).2.2.1 ▸ hk)
    exact ⟨p, f m, (hf n).2.1 ▸ hp, by rw [hfind, hm]; rfl, (hf m).2.2.1 ▸ hmk⟩
  · intro n' hn' p hp
    obtain ⟨n, hn, rfl⟩ := hmem hn'
    rw [(hf n).1]; exact hr n hn p ((hf n).2.1 ▸ hp)
  · intro a' ha' b' hb' hda hdb hsome hp hn
    obtain ⟨a, ha, rfl⟩ := hmem ha'
    obtain ⟨b, hb, rfl⟩ := hmem hb'
    simp only [(hf a).1, (hf b).1, (hf a).2.1, (hf b).2.1, (hf a).2.2.2.1, (hf b).2.2.2.1, (hf a).2.2.2.2.1,
      (hf b).2.2.2.2.1] at *
    exact inv.names a ha b hb hda hdb hsome hp hn
  · intro n' hn' hk
    obtain ⟨n, hn, rfl⟩ := hmem hn'
    rw [(hf n).2.2.2.1]; exact inv.valid n hn ((hf n).2.2.1 ▸ hk)

/-! ### What each operation checks -/

theorem createNode_checks {kind id parent name sealed now s s'}
    (h : createNode kind id parent name sealed now s = .ok s') :
    ∃ p, s.find? parent = some p ∧ p.kind ≠ .file ∧ validName name = true ∧
      s.nameTaken parent name id = false := by
  simp only [createNode, requireKey] at h
  op_cases h

theorem rename_checks {id name now s s'} (h : rename id name now s = .ok s') :
    s' = s ∨ ∃ n, s.find? id = some n ∧ n.kind ≠ .root ∧ validName name = true ∧
      (n.deletedAt = none → s.nameTaken (n.parent.getD rootId) name id = false) ∧
      s' = s.modify id (fun n => { n with name, changedAt := now }) := by
  simp only [rename, requireKey] at h
  op_cases h

theorem move_checks {id parent now s s'} (h : move id parent now s = .ok s') :
    s' = s ∨ ∃ n p, s.find? id = some n ∧ n.kind ≠ .root ∧ s.find? parent = some p ∧ p.kind ≠ .file ∧
      parent ≠ id ∧ (s.ancestors parent).contains id = false ∧
      (n.deletedAt = none → s.nameTaken parent n.name id = false) ∧
      s' = s.modify id (fun n => { n with parent := some parent, changedAt := now }) := by
  simp only [move, requireKey] at h
  op_cases h

theorem moveAs_checks {id parent name now s s'} (h : moveAs id parent name now s = .ok s') :
    s' = s ∨ ∃ n p, s.find? id = some n ∧ n.kind ≠ .root ∧ s.find? parent = some p ∧ p.kind ≠ .file ∧
      validName name = true ∧ parent ≠ id ∧ (s.ancestors parent).contains id = false ∧
      (n.deletedAt = none → s.nameTaken parent name id = false) ∧
      s' = s.modify id (fun n => { n with parent := some parent, name, changedAt := now }) := by
  simp only [moveAs, requireKey] at h
  op_cases h

theorem softDelete_checks {id now s s'} (h : softDelete id now s = .ok s') :
    ∃ n, s.find? id = some n ∧ n.kind ≠ .root ∧
      s' = s.modify id (fun n => { n with deletedAt := some now, changedAt := now }) := by
  simp only [softDelete] at h
  op_cases h

theorem restore_checks {id newName now s s'} (h : restore id newName now s = .ok s') :
    ∃ n, s.find? id = some n ∧ n.kind ≠ .root ∧ validName (newName.getD n.name) = true ∧
      s.nameTaken (n.parent.getD rootId) (newName.getD n.name) id = false ∧
      s' = s.modify id (fun m => { m with name := newName.getD n.name, deletedAt := none, changedAt := now }) := by
  simp only [restore, requireKey] at h
  op_cases h

theorem setDeletable_checks {id value now s s'} (h : setDeletable id value now s = .ok s') :
    s' = s ∨ ∃ n, s.find? id = some n ∧ n.kind ≠ .root ∧
      s' = s.modify id (fun n => { n with isDeletable := value, changedAt := now }) := by
  simp only [setDeletable] at h
  op_cases h

theorem setWritable_checks {id value now s s'} (h : setWritable id value now s = .ok s') :
    s' = s ∨ ∃ n, s.find? id = some n ∧ n.kind ≠ .root ∧
      s' = s.modify id (fun n => { n with isWritable := value, changedAt := now }) := by
  simp only [setWritable] at h
  op_cases h

theorem fileNode_ok {file s n} (h : fileNode file s = .ok n) : s.find? file = some n ∧ n.kind = .file := by
  simp only [fileNode] at h
  op_cases h

@[simp] theorem prune_nodes (file : Id) (s : State) : (prune file s).nodes = s.nodes := rfl

@[simp] theorem addVersion_nodes (file vid : Id) (blob : Blob) (mediaType : String)
    (comment createdBy : Option String) (now : Time) (s : State) :
    (addVersion file vid blob mediaType comment createdBy now s).nodes =
      (s.modify file fun n => { n with head := some vid, updatedAt := now }).nodes := rfl

theorem writeAs_checks {sealed file vid content mediaType comment createdBy now s s'}
    (h : writeAs sealed file vid content mediaType comment createdBy now s = .ok s') :
    ∃ n, s.find? file = some n ∧ n.kind = .file ∧
      s'.nodes = (s.modify file (fun n => { n with head := some vid, updatedAt := now })).nodes := by
  simp only [writeAs, checkWritable, checkVersionLength, requireKey] at h
  op_cases h
  all_goals exact ⟨_, (fileNode_ok ‹_›).1, (fileNode_ok ‹_›).2, by subst h; rfl⟩

theorem revert_checks {file version vid comment createdBy now s s'}
    (h : revert file version vid comment createdBy now s = .ok s') :
    ∃ n, s.find? file = some n ∧ n.kind = .file ∧
      s'.nodes = (s.modify file (fun n => { n with head := some vid, updatedAt := now })).nodes := by
  simp only [revert, versionOf, checkWritable, checkVersionLength, requireKey] at h
  op_cases h
  all_goals exact ⟨_, (fileNode_ok ‹_›).1, (fileNode_ok ‹_›).2, by subst h; rfl⟩

theorem setHead_checks {file version now s s'} (h : setHead file version now s = .ok s') :
    s' = s ∨ ∃ n, s.find? file = some n ∧ n.kind = .file ∧
      s' = s.modify file (fun n => { n with head := some version, updatedAt := now }) := by
  simp only [setHead, versionOf, checkWritable] at h
  op_cases h
  all_goals exact .inr ⟨_, (fileNode_ok ‹_›).1, (fileNode_ok ‹_›).2⟩

theorem setKeepCopies_checks {file value now s s'} (h : setKeepCopies file value now s = .ok s') :
    s' = s ∨ ∃ n, s.find? file = some n ∧ n.kind = .file ∧
      s'.nodes = (s.modify file (fun n => { n with keepCopies := value, changedAt := now })).nodes := by
  simp only [setKeepCopies, checkWritable] at h
  op_cases h
  all_goals (subst h; exact .inr rfl)


theorem purge_checks {id s s'} (h : purge id s = .ok s') : ∃ n, s.find? id = some n ∧ n.kind ≠ .root := by
  simp only [purge] at h
  op_cases h

theorem sealNode_nodes {id s s'} (h : sealNode id s = .ok s') :
    ∃ f : Node → Node, (∀ n, (f n).id = n.id ∧ (f n).parent = n.parent ∧ (f n).kind = n.kind ∧
      (f n).name = n.name ∧ (f n).deletedAt = n.deletedAt ∧ (f n).head = n.head) ∧ s'.nodes = s.nodes.map f := by
  simp only [sealNode, requireKey] at h
  op_cases h
  all_goals (subst h; exact ⟨_, fun n => by split <;> simp, rfl⟩)

/-! ### Every operation keeps the tree valid -/

theorem nameTaken_false {s : State} {parent : Id} {name : String} {except : Id}
    (h : s.nameTaken parent name except = false) {b : Node} (hb : b ∈ s.nodes) (hp : b.parent = some parent)
    (hn : b.name = name) (hd : b.deletedAt = none) (hid : b.id ≠ except) : False := by
  simp only [State.nameTaken, List.any_eq_false] at h
  exact h b hb (by simp [hp, hn, hd, hid])

theorem not_anc_of_contains {s : State} (inv : TreeInv s) {x y : Id} (h : (s.ancestors y).contains x = false) :
    ¬ Anc s x y := by
  intro ha
  have := inv.mem_ancestors_iff.2 ha
  simp [this] at h

theorem createNode_tree {kind id parent name sealed now s s'} (hk : kind ≠ .root) (inv : TreeInv s)
    (h : createNode kind id parent name sealed now s = .ok s') : TreeInv s' := by
  obtain ⟨p, hp, hpk, hv, ht⟩ := createNode_checks h
  obtain ⟨hf, -, rfl⟩ := createNode_ok h
  refine inv.append_one _ hf hk rfl hp hpk hv ?_
  intro _ b hb hd hpar hn
  exact nameTaken_false ht hb hpar hn hd (fun e => find?_none hf b hb e)

theorem rename_tree {id name now s s'} (inv : TreeInv s) (h : rename id name now s = .ok s') : TreeInv s' := by
  rcases rename_checks h with rfl | ⟨n, hn, hk, hv, ht, rfl⟩
  · exact inv
  obtain ⟨p, m, hp, hm, hmk, hpx, hanc⟩ := inv.parent_ok hn hk
  refine inv.modify hn _ (find?_mem hn).2 rfl hk ⟨p, m, hp, hm, hmk, hpx, hanc⟩ hv ?_
  intro hd b hb hbx hdb hbp hbn
  exact nameTaken_false (by simpa [hp] using ht hd) hb (hbp.trans hp) hbn hdb hbx

theorem move_tree {id parent now s s'} (inv : TreeInv s) (h : move id parent now s = .ok s') : TreeInv s' := by
  rcases move_checks h with rfl | ⟨n, p, hn, hk, hp, hpk, hne, hanc, ht, rfl⟩
  · exact inv
  refine inv.modify hn _ (find?_mem hn).2 rfl hk ⟨parent, p, rfl, hp, hpk, hne, not_anc_of_contains inv hanc⟩
    (inv.valid n (find?_mem hn).1 hk) ?_
  intro hd b hb hbx hdb hbp hbn
  exact nameTaken_false (ht hd) hb hbp hbn hdb hbx

theorem moveAs_tree {id parent name now s s'} (inv : TreeInv s) (h : moveAs id parent name now s = .ok s') :
    TreeInv s' := by
  rcases moveAs_checks h with rfl | ⟨n, p, hn, hk, hp, hpk, hv, hne, hanc, ht, rfl⟩
  · exact inv
  refine inv.modify hn _ (find?_mem hn).2 rfl hk ⟨parent, p, rfl, hp, hpk, hne, not_anc_of_contains inv hanc⟩
    hv ?_
  intro hd b hb hbx hdb hbp hbn
  exact nameTaken_false (ht hd) hb hbp hbn hdb hbx

theorem softDelete_tree {id now s s'} (inv : TreeInv s) (h : softDelete id now s = .ok s') : TreeInv s' := by
  obtain ⟨n, hn, hk, rfl⟩ := softDelete_checks h
  obtain ⟨p, m, hp, hm, hmk, hpx, hanc⟩ := inv.parent_ok hn hk
  refine inv.modify hn _ (find?_mem hn).2 rfl hk ⟨p, m, hp, hm, hmk, hpx, hanc⟩ (inv.valid n (find?_mem hn).1 hk) ?_
  intro hd; cases hd

theorem restore_tree {id newName now s s'} (inv : TreeInv s) (h : restore id newName now s = .ok s') :
    TreeInv s' := by
  obtain ⟨n, hn, hk, hv, ht, rfl⟩ := restore_checks h
  obtain ⟨p, m, hp, hm, hmk, hpx, hanc⟩ := inv.parent_ok hn hk
  refine inv.modify hn _ (find?_mem hn).2 rfl hk ⟨p, m, hp, hm, hmk, hpx, hanc⟩ hv ?_
  intro _ b hb hbx hdb hbp hbn
  exact nameTaken_false (by simpa [hp] using ht) hb (hbp.trans hp) hbn hdb hbx

theorem setDeletable_tree {id value now s s'} (inv : TreeInv s) (h : setDeletable id value now s = .ok s') :
    TreeInv s' := by
  rcases setDeletable_checks h with rfl | ⟨n, hn, hk, rfl⟩
  · exact inv
  · exact inv.modify_same hn hk _ rfl rfl rfl rfl rfl

theorem setWritable_tree {id value now s s'} (inv : TreeInv s) (h : setWritable id value now s = .ok s') :
    TreeInv s' := by
  rcases setWritable_checks h with rfl | ⟨n, hn, hk, rfl⟩
  · exact inv
  · exact inv.modify_same hn hk _ rfl rfl rfl rfl rfl

theorem file_not_root {n : Node} (h : n.kind = .file) : n.kind ≠ .root := by rw [h]; decide

theorem writeAs_tree {sealed file vid content mediaType comment createdBy now s s'} (inv : TreeInv s)
    (h : writeAs sealed file vid content mediaType comment createdBy now s = .ok s') : TreeInv s' := by
  obtain ⟨n, hn, hk, hs⟩ := writeAs_checks h
  exact TreeInv.of_nodes hs (inv.modify_same hn (file_not_root hk) _ rfl rfl rfl rfl rfl)

theorem revert_tree {file version vid comment createdBy now s s'} (inv : TreeInv s)
    (h : revert file version vid comment createdBy now s = .ok s') : TreeInv s' := by
  obtain ⟨n, hn, hk, hs⟩ := revert_checks h
  exact TreeInv.of_nodes hs (inv.modify_same hn (file_not_root hk) _ rfl rfl rfl rfl rfl)

theorem setHead_tree {file version now s s'} (inv : TreeInv s) (h : setHead file version now s = .ok s') :
    TreeInv s' := by
  rcases setHead_checks h with rfl | ⟨n, hn, hk, rfl⟩
  · exact inv
  · exact inv.modify_same hn (file_not_root hk) _ rfl rfl rfl rfl rfl

theorem setKeepCopies_tree {file value now s s'} (inv : TreeInv s) (h : setKeepCopies file value now s = .ok s') :
    TreeInv s' := by
  rcases setKeepCopies_checks h with rfl | ⟨n, hn, hk, hs⟩
  · exact inv
  · exact TreeInv.of_nodes hs (inv.modify_same hn (file_not_root hk) _ rfl rfl rfl rfl rfl)

theorem sealNode_tree {id s s'} (inv : TreeInv s) (h : sealNode id s = .ok s') : TreeInv s' := by
  obtain ⟨f, hf, hs⟩ := sealNode_nodes h
  exact inv.map_same f hs hf

/-- The subtree of `x`, by ID: `x` and the nodes below it. -/
theorem TreeInv.mem_subtree {s : State} (inv : TreeInv s) {x : Id} {n : Node} (hn : n ∈ s.nodes) :
    n ∈ s.subtree x ↔ n.id = x ∨ Anc s x n.id := by
  simp only [State.subtree, List.mem_filter, hn, true_and, Bool.or_eq_true, beq_iff_eq,
    List.contains_iff_mem, inv.mem_ancestors_iff]

theorem TreeInv.root_not_anc {s : State} (inv : TreeInv s) {r : Node} (hr : r ∈ s.nodes) (hk : r.kind = .root)
    (x : Id) : ¬ Anc s x r.id :=
  not_anc_of_none (by simp [State.parentOf?, find?_of_mem inv.ids hr, (inv.rootShape r hr hk).1])

theorem purge_tree {id s s'} (inv : TreeInv s) (h : purge id s = .ok s') : TreeInv s' := by
  obtain ⟨n, hn, hk⟩ := purge_checks h
  obtain ⟨-, rfl⟩ := purge_ok h
  obtain ⟨hnm, hnid⟩ := find?_mem hn
  have hids : ∀ i, ((s.subtree id).map (·.id)).contains i = true →
      ∃ m ∈ s.nodes, m.id = i ∧ (i = id ∨ Anc s id i) := by
    intro i hi
    simp only [List.contains_iff_mem, List.mem_map] at hi
    obtain ⟨m, hm, rfl⟩ := hi
    have hm' := (List.mem_filter.1 hm).1
    exact ⟨m, hm', rfl, (inv.mem_subtree hm').1 hm⟩
  refine inv.remove _ rfl ?_ ?_
  · intro r hr hrk
    cases hc : ((s.subtree id).map (·.id)).contains r.id
    · rfl
    · obtain ⟨m, hm, hmid, h1 | h1⟩ := hids _ hc
      · have := eq_of_id_eq inv.ids hr hnm (h1.trans hnid.symm)
        subst this; exact absurd hrk hk
      · exact absurd h1 (inv.root_not_anc hr hrk id)
  · intro k hkm hkept p hp
    cases hc : ((s.subtree id).map (·.id)).contains p
    · rfl
    · obtain ⟨m, hm, hmid, h1⟩ := hids _ hc
      have hpo : s.parentOf? k.id = some p := by simp [State.parentOf?, find?_of_mem inv.ids hkm, hp]
      have : k ∈ s.subtree id := (inv.mem_subtree hkm).2 (.inr ((anc_of_parent hpo).2 (h1.imp Eq.symm fun h => h)))
      have : ((s.subtree id).map (·.id)).contains k.id = true := by
        simp only [List.contains_iff_mem]; exact List.mem_map_of_mem this
      rw [this] at hkept; cases hkept

theorem emptyTrash_tree {s s'} (inv : TreeInv s) (h : emptyTrash s = .ok s') : TreeInv s' := by
  obtain ⟨-, -, hk⟩ := emptyTrash_ok h
  refine TreeInv.of_nodes hk.1 ?_
  -- the nodes `trashedNodes` removes are closed downwards and never the root
  have htr : ∀ m, m ∈ s.trashedNodes ↔ m ∈ s.nodes ∧ m.isDeletable = true ∧
      ∃ d ∈ s.nodes, d.deletedAt.isSome = true ∧ (∀ k ∈ s.subtree d.id, k.isDeletable = true) ∧
        (m.id = d.id ∨ Anc s d.id m.id) := by
    intro m
    simp only [State.trashedNodes, List.mem_filter, List.any_eq_true, Bool.and_eq_true, List.all_eq_true,
      Bool.or_eq_true, beq_iff_eq, List.contains_iff_mem]
    constructor
    · rintro ⟨hm, hd, d, ⟨hdm, hds, hall⟩, hor⟩
      exact ⟨hm, hd, d, hdm, hds, hall, hor.imp id (inv.mem_ancestors_iff.1)⟩
    · rintro ⟨hm, hd, d, hdm, hds, hall, hor⟩
      exact ⟨hm, hd, d, ⟨hdm, hds, hall⟩, hor.imp id (inv.mem_ancestors_iff.2)⟩
  have hids : ∀ i, (s.trashedNodes.map (·.id)).contains i = true → ∃ m ∈ s.trashedNodes, m.id = i := by
    intro i hi
    simp only [List.contains_iff_mem, List.mem_map] at hi
    exact hi
  refine inv.remove _ rfl ?_ ?_
  · intro r hr hrk
    cases hc : (s.trashedNodes.map (·.id)).contains r.id
    · rfl
    · obtain ⟨m, hm, hmid⟩ := hids _ hc
      obtain ⟨hm1, -, d, hdm, hds, -, hor⟩ := (htr m).1 hm
      have hmr := eq_of_id_eq inv.ids hm1 hr hmid
      subst hmr
      rcases hor with h1 | h1
      · have := eq_of_id_eq inv.ids hm1 hdm h1
        subst this
        simp [(inv.rootShape m hm1 hrk).2.2.2] at hds
      · exact absurd h1 (inv.root_not_anc hm1 hrk d.id)
  · intro k hkm hkept p hp
    cases hc : (s.trashedNodes.map (·.id)).contains p
    · rfl
    · obtain ⟨m, hm, hmid⟩ := hids _ hc
      obtain ⟨-, -, d, hdm, hds, hall, hor⟩ := (htr m).1 hm
      have hpo : s.parentOf? k.id = some p := by simp [State.parentOf?, find?_of_mem inv.ids hkm, hp]
      have hak : Anc s d.id k.id := (anc_of_parent hpo).2 (by rw [← hmid]; exact hor.imp Eq.symm id)
      have hkd := hall k ((inv.mem_subtree hkm).2 (.inr hak))
      have : k ∈ s.trashedNodes := (htr k).2 ⟨hkm, hkd, d, hdm, hds, hall, .inr hak⟩
      have : (s.trashedNodes.map (·.id)).contains k.id = true := by
        simp only [List.contains_iff_mem]; exact List.mem_map_of_mem this
      rw [this] at hkept; cases hkept


/-! ### Copies -/

theorem eq_of_key_eq {α β} (key : α → β) {l : List α} (hl : (l.map key).Nodup) {a b : α}
    (ha : a ∈ l) (hb : b ∈ l) (h : key a = key b) : a = b := by
  induction l with
  | nil => simp at ha
  | cons x xs ih =>
    simp only [List.map_cons, List.nodup_cons, List.mem_map] at hl
    rcases List.mem_cons.1 ha with ha' | ha' <;> rcases List.mem_cons.1 hb with hb' | hb'
    · rw [ha', hb']
    · subst ha'; exact absurd ⟨b, hb', h.symm⟩ hl.1
    · subst hb'; exact absurd ⟨a, ha', h⟩ hl.1
    · exact ih hl.2 ha' hb'

theorem find?_of_mem_list {l : List Node} (hl : (l.map (·.id)).Nodup) {n : Node} (hn : n ∈ l) :
    l.find? (·.id == n.id) = some n := by
  cases h : l.find? (·.id == n.id) with
  | none => rw [List.find?_eq_none] at h; exact absurd (by simp) (h n hn)
  | some m =>
    have hm := List.mem_of_find?_eq_some h
    have := List.find?_some h
    rw [eq_of_key_eq (·.id) hl hm hn (by simpa using this)]

theorem assignIds_fst : ∀ (l : List Node) (ids : List Id), (assignIds l ids).map (·.1) = l
  | [], _ => rfl
  | n :: rest, ids => by
    unfold assignIds
    split <;> simp [assignIds_fst rest]

/-- A child and its parent: the child is not an ancestor of the parent. -/
theorem TreeInv.not_anc_parent {s : State} (inv : TreeInv s) {c x : Id} (hp : s.parentOf? c = some x) :
    ¬ (c = x ∨ Anc s c x) := by
  have hxc : Anc s x c := (anc_of_parent hp).2 (.inl rfl)
  rintro (rfl | h)
  · exact inv.not_anc_self hxc
  · exact inv.not_anc_self (anc_trans hxc h)

theorem TreeInv.parentOf_of_mem {s : State} (inv : TreeInv s) {n : Node} (hn : n ∈ s.nodes) {p : Id}
    (hp : n.parent = some p) : s.parentOf? n.id = some p := by
  simp [State.parentOf?, find?_of_mem inv.ids hn, hp]

/-- What `copyPlan` lists: nodes at or below `x`; each but `x` is not
soft-deleted and has its parent in the list. -/
theorem TreeInv.copyPlan_spec {s : State} (inv : TreeInv s) : ∀ fuel x, ∀ m ∈ s.copyPlan fuel x,
    m ∈ s.nodes ∧ (m.id = x ∨ Anc s x m.id) ∧
      (m.id = x ∨ (m.deletedAt = none ∧ ∃ q ∈ s.copyPlan fuel x, m.parent = some q.id)) := by
  intro fuel
  induction fuel with
  | zero => intro x m hm; simp [State.copyPlan] at hm
  | succ fuel ih =>
    intro x m hm
    unfold State.copyPlan at hm ⊢
    cases hx : s.find? x with
    | none => rw [hx] at hm; simp at hm
    | some n0 =>
      rw [hx] at hm
      simp only at hm ⊢
      obtain ⟨hn0, hn0id⟩ := find?_mem hx
      rcases List.mem_cons.1 hm with rfl | hm
      · exact ⟨hn0, .inl hn0id, .inl hn0id⟩
      · obtain ⟨c, hc, hmc⟩ := List.mem_flatMap.1 hm
        rw [List.mem_mergeSort] at hc
        obtain ⟨cn, hcn, rfl⟩ := List.mem_map.1 hc
        obtain ⟨hcn1, hcn2⟩ := List.mem_filter.1 hcn
        simp only [Bool.and_eq_true, beq_iff_eq, Option.isNone_iff_eq_none] at hcn2
        have hpc : s.parentOf? cn.id = some x := inv.parentOf_of_mem hcn1 hcn2.1
        have hxc : Anc s x cn.id := (anc_of_parent hpc).2 (.inl rfl)
        obtain ⟨hm1, hm2, hm3⟩ := ih cn.id m hmc
        refine ⟨hm1, .inr ?_, .inr ?_⟩
        · rcases hm2 with h | h
          · rw [h]; exact hxc
          · exact anc_trans h hxc
        · rcases hm3 with h | ⟨hd, q, hq, hqp⟩
          · have := eq_of_id_eq inv.ids hm1 hcn1 h
            subst this
            exact ⟨hcn2.2, n0, List.mem_cons_self .., by rw [hcn2.1, hn0id]⟩
          · exact ⟨hd, q, List.mem_cons_of_mem _ (List.mem_flatMap_of_mem (by simpa using hc) hq), hqp⟩

theorem TreeInv.copyPlan_nodup {s : State} (inv : TreeInv s) : ∀ fuel x, ((s.copyPlan fuel x).map (·.id)).Nodup := by
  intro fuel
  induction fuel with
  | zero => intro x; simp [State.copyPlan]
  | succ fuel ih =>
    intro x
    have hspec := inv.copyPlan_spec (fuel + 1) x
    unfold State.copyPlan at hspec ⊢
    cases hx : s.find? x with
    | none => simp
    | some n0 =>
      rw [hx] at hspec
      simp only at hspec ⊢
      obtain ⟨hn0, hn0id⟩ := find?_mem hx
      rw [List.map_cons, List.nodup_cons]
      constructor
      · intro hmem
        obtain ⟨m, hm, hmid⟩ := List.mem_map.1 hmem
        obtain ⟨c, hc, hmc⟩ := List.mem_flatMap.1 hm
        obtain ⟨-, hm2, -⟩ := inv.copyPlan_spec fuel c m hmc
        rw [List.mem_mergeSort] at hc
        obtain ⟨cn, hcn, rfl⟩ := List.mem_map.1 hc
        obtain ⟨hcn1, hcn2⟩ := List.mem_filter.1 hcn
        simp only [Bool.and_eq_true, beq_iff_eq] at hcn2
        have hpc := inv.parentOf_of_mem hcn1 hcn2.1
        rw [hmid, hn0id] at hm2
        exact inv.not_anc_parent hpc (hm2.imp_left Eq.symm)
      · rw [List.map_flatMap]
        refine List.nodup_iff_pairwise_ne.2 (List.pairwise_flatMap.2 ⟨?_, ?_⟩)
        · intro c _; exact List.nodup_iff_pairwise_ne.1 (ih c)
        · have hnd : (((s.nodes.filter fun c => c.parent == some x && c.deletedAt.isNone).map (·.id)).mergeSort
              (· ≤ ·)).Nodup :=
            (List.mergeSort_perm _ _).symm.nodup (inv.ids.sublist (List.filter_sublist.map _))
          refine (List.nodup_iff_pairwise_ne.1 hnd).imp_of_mem ?_
          intro c1 c2 hc1 hc2 hne a ha b hb heq
          obtain ⟨m1, hm1, rfl⟩ := List.mem_map.1 ha
          obtain ⟨m2, hm2, rfl⟩ := List.mem_map.1 hb
          have parent_of : ∀ c, c ∈ ((s.nodes.filter fun c => c.parent == some x && c.deletedAt.isNone).map
              (·.id)).mergeSort (· ≤ ·) → s.parentOf? c = some x := by
            intro c hc
            rw [List.mem_mergeSort] at hc
            obtain ⟨cn, hcn, rfl⟩ := List.mem_map.1 hc
            obtain ⟨hcn1, hcn2⟩ := List.mem_filter.1 hcn
            simp only [Bool.and_eq_true, beq_iff_eq] at hcn2
            exact inv.parentOf_of_mem hcn1 hcn2.1
          have hp1 := parent_of c1 hc1
          have hp2 := parent_of c2 hc2
          have h1 := (inv.copyPlan_spec fuel c1 m1 hm1).2.1
          have h2 := (inv.copyPlan_spec fuel c2 m2 hm2).2.1
          rw [← heq] at h2
          -- `m1` is at or below both children of `x`, so they are the same
          apply hne
          rcases h1 with e1 | a1 <;> rcases h2 with e2 | a2
          · exact e1.symm.trans e2
          · exact absurd ((anc_of_parent hp1).1 (e1 ▸ a2)) (fun h => inv.not_anc_parent hp2 h)
          · exact absurd ((anc_of_parent hp2).1 (e2 ▸ a1)) (fun h => inv.not_anc_parent hp1 h)
          · rcases anc_linear a1 a2 with e | a | a
            · exact e
            · exact absurd ((anc_of_parent hp2).1 a) (fun h => inv.not_anc_parent hp1 h)
            · exact absurd ((anc_of_parent hp1).1 a) (fun h => inv.not_anc_parent hp2 h)

theorem copy_checks {id parent name ids now s s'} (h : copy id parent name ids now s = .ok s') :
    ∃ n p, s.find? id = some n ∧ n.kind ≠ .root ∧ s.find? parent = some p ∧ p.kind ≠ .file ∧
      checkFresh s (freshIds (assignIds (s.copyPlan (s.nodes.length + 1) id) ids)) = .ok () ∧
      validName (name.getD n.name) = true ∧
      s.nameTaken parent (name.getD n.name)
        (((assignIds (s.copyPlan (s.nodes.length + 1) id) ids).head?.map (·.2.1)).getD rootId) = false ∧
      s'.nodes = s.nodes ++ State.copyNodes id parent (name.getD n.name)
        (assignIds (s.copyPlan (s.nodes.length + 1) id) ids) now := by
  simp only [copy, requireKey] at h
  generalize assignIds (s.copyPlan (s.nodes.length + 1) id) ids = plan at h ⊢
  op_cases h
  all_goals (subst h; rfl)

theorem copy_tree {id parent name ids now s s'} (inv : TreeInv s) (h : copy id parent name ids now s = .ok s') :
    TreeInv s' := by
  classical
  obtain ⟨n, p, hn, hk, hp, hpk, hfr, hv, ht, hs⟩ := copy_checks h
  have hLspec := inv.copyPlan_spec (s.nodes.length + 1) id
  have hLnd := inv.copyPlan_nodup (s.nodes.length + 1) id
  have hLhead : ∃ rest, s.copyPlan (s.nodes.length + 1) id = n :: rest := by
    simp only [State.copyPlan, hn]; exact ⟨_, rfl⟩
  generalize s.copyPlan (s.nodes.length + 1) id = L at hfr ht hs hLspec hLnd hLhead
  have hfst : (assignIds L ids).map (·.1) = L := assignIds_fst L ids
  generalize assignIds L ids = plan at hfr ht hs hfst
  generalize name.getD n.name = newName at hv ht hs
  obtain ⟨hfresh, hfnd⟩ := checkFresh_ok hfr
  obtain ⟨hnm, hnid⟩ := find?_mem hn
  obtain ⟨rest, rfl⟩ := hLhead
  -- the plan: fresh IDs, one entry per copied node, the first one for `id`
  have hpk2 : (plan.map (·.2.1)).Nodup := hfnd.sublist (map_sublist_freshIds plan)
  have hpk1 : (plan.map (·.1.id)).Nodup := by
    have : plan.map (·.1.id) = (plan.map (·.1)).map (·.id) := by simp [List.map_map]
    rw [this, hfst]; exact hLnd
  have hinL : ∀ e ∈ plan, e.1 ∈ n :: rest := fun e he => hfst ▸ List.mem_map_of_mem he
  have hnew : ∀ e ∈ plan, s.find? e.2.1 = none := by
    intro e he
    have := (hfresh e.2.1 ((map_sublist_freshIds plan).subset (List.mem_map_of_mem he))).1
    simp only [State.idUsed, Bool.or_eq_false_iff] at this
    exact Option.isSome_eq_false_iff.1 this.1.1.1 |> fun h => by simpa using h
  have hnew' : ∀ e ∈ plan, ∀ k ∈ s.nodes, k.id ≠ e.2.1 := fun e he k hk => find?_none (hnew e he) k hk
  obtain ⟨e0, plan', rfl⟩ : ∃ e0 plan', plan = e0 :: plan' := by
    cases plan with
    | nil => simp at hfst
    | cons e0 plan' => exact ⟨e0, plan', rfl⟩
  have he0 : e0.1 = n := by simp at hfst; exact hfst.1
  have htop : ∀ e ∈ e0 :: plan', e.1.id = id → e = e0 := by
    intro e he hid
    exact eq_of_key_eq (·.1.id) hpk1 he (List.mem_cons_self ..) (by simp [hid, he0, hnid])
  simp only [List.head?_cons, Option.map_some, Option.getD_some] at ht
  generalize e0 :: plan' = plan at *
  -- the parent of a copied node below `id` is a copied node
  have hparent : ∀ m ∈ n :: rest, m.id ≠ id → ∃ e ∈ plan,
      (plan.find? fun e => some e.1.id == m.parent) = some e ∧ m.parent = some e.1.id ∧ m.deletedAt = none := by
    intro m hm hne
    obtain ⟨-, -, h3⟩ := hLspec m hm
    rcases h3 with h3 | ⟨hd, q, hq, hqp⟩
    · exact absurd h3 hne
    obtain ⟨eq, heq, rfl⟩ := List.mem_map.1 (hfst ▸ hq : q ∈ plan.map (·.1))
    have : (plan.find? fun e => some e.1.id == m.parent).isSome := by
      rw [List.find?_isSome]; exact ⟨eq, heq, by simp [hqp]⟩
    obtain ⟨e, he⟩ := Option.isSome_iff_exists.1 this
    have hpe := List.find?_some he
    simp only [hqp, beq_iff_eq, Option.some.injEq] at hpe
    exact ⟨e, List.mem_of_find?_eq_some he, he, by rw [hqp, hpe], hd⟩
  -- the new nodes, one per entry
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
  have hGid : ∀ e, (G e).id = e.2.1 := fun _ => rfl
  have hGkind : ∀ e, (G e).kind = e.1.kind := fun _ => rfl
  have hGd : ∀ e, (G e).deletedAt = none := fun _ => rfl
  have hGtop : ∀ e, e.1.id = id → (G e).parent = some parent ∧ (G e).name = newName := by
    intro e he; simp [G, he]
  have hGbelow : ∀ e, e.1.id ≠ id →
      (G e).parent = (plan.find? fun e' => some e'.1.id == e.1.parent).map (·.2.1) ∧
      (G e).name = e.1.name := by
    intro e he; simp [G, he]
  have hGids : (plan.map G).map (·.id) = plan.map (·.2.1) := by rw [List.map_map]; rfl
  -- the IDs of the result are unique
  have hids' : (s'.nodes.map (·.id)).Nodup := by
    rw [hs, List.map_append, hGids]
    refine List.nodup_append.2 ⟨inv.ids, hpk2, ?_⟩
    intro a ha b hb heq
    obtain ⟨k, hk, rfl⟩ := List.mem_map.1 ha
    obtain ⟨e, he, rfl⟩ := List.mem_map.1 hb
    exact hnew' e he k hk heq
  have hfindG : ∀ e ∈ plan, s'.find? e.2.1 = some (G e) := by
    intro e he
    have := find?_of_mem_list hids' (hs ▸ List.mem_append_right _ (List.mem_map_of_mem he) : G e ∈ s'.nodes)
    exact this
  have hfindOld : ∀ q m, s.find? q = some m → s'.find? q = some m := by
    intro q m hm; simp only [State.find?, hs] at hm ⊢; exact find?_append_of_some hm
  obtain ⟨r, hr⟩ := inv.ranked
  refine inv.append (plan.map G) hs ?_ (by rw [hGids]; exact hpk2) ?_ ?_ ?_ ?_ ?_
  · intro n' hn'
    obtain ⟨e, he, rfl⟩ := List.mem_map.1 hn'
    exact hnew e he
  · intro n' hn'
    obtain ⟨e, he, rfl⟩ := List.mem_map.1 hn'
    rw [hGkind]
    by_cases hid : e.1.id = id
    · rw [htop e he hid, he0]; exact hk
    · obtain ⟨_, _, _, hpe, _⟩ := hparent e.1 (hinL e he) hid
      exact inv.not_root_of_parent (hLspec e.1 (hinL e he)).1 hpe
  · intro n' hn'
    obtain ⟨e, he, rfl⟩ := List.mem_map.1 hn'
    by_cases hid : e.1.id = id
    · exact ⟨parent, p, (hGtop e hid).1, hfindOld _ _ hp, hpk⟩
    · obtain ⟨e', he', hfe, hpe, -⟩ := hparent e.1 (hinL e he) hid
      refine ⟨e'.2.1, G e', by rw [(hGbelow e hid).1, hfe]; rfl, hfindG e' he', ?_⟩
      rw [hGkind]
      have hem := (hLspec e.1 (hinL e he)).1
      obtain ⟨q, k, hq, hkf, hkk⟩ := inv.parents e.1 hem (inv.not_root_of_parent hem hpe)
      rw [hpe] at hq; cases hq
      rw [find?_of_mem inv.ids (hLspec e'.1 (hinL e' he')).1] at hkf
      cases hkf; exact hkk
  · -- copies rank above their originals' ranks, shifted above the new parent
    refine ⟨fun i => match plan.find? (·.2.1 == i) with
      | some e => r e.1.id + r parent + 1
      | none => r i, ?_⟩
    have rnew : ∀ e ∈ plan, (match plan.find? (·.2.1 == e.2.1) with
        | some e => r e.1.id + r parent + 1
        | none => r e.2.1) = r e.1.id + r parent + 1 := by
      intro e he
      have : (plan.find? (·.2.1 == e.2.1)).isSome := by rw [List.find?_isSome]; exact ⟨e, he, by simp⟩
      obtain ⟨e', he'⟩ := Option.isSome_iff_exists.1 this
      rw [he']
      have := eq_of_key_eq (·.2.1) hpk2 (List.mem_of_find?_eq_some he') he (by simpa using List.find?_some he')
      rw [this]
    have rold : ∀ k ∈ s.nodes, (match plan.find? (·.2.1 == k.id) with
        | some e => r e.1.id + r parent + 1
        | none => r k.id) = r k.id := by
      intro k hk
      have : plan.find? (·.2.1 == k.id) = none := by
        rw [List.find?_eq_none]; intro e he; simpa using (hnew' e he k hk).symm
      rw [this]
    intro n' hn' q hq
    rw [hs] at hn'
    rcases List.mem_append.1 hn' with hn' | hn'
    · obtain ⟨q', m, hq', hm, -⟩ := inv.parents n' hn' (inv.not_root_of_parent hn' hq)
      rw [hq] at hq'; cases hq'
      obtain ⟨hm1, hm2⟩ := find?_mem hm
      dsimp only
      rw [← hm2, rold m hm1, rold n' hn', hm2]
      exact hr n' hn' _ hq
    · obtain ⟨e, he, rfl⟩ := List.mem_map.1 hn'
      dsimp only
      rw [hGid, rnew e he]
      by_cases hid : e.1.id = id
      · rw [(hGtop e hid).1] at hq; cases hq
        have := rold p (find?_mem hp).1
        rw [(find?_mem hp).2] at this
        rw [this]
        omega
      · obtain ⟨e', he', hfe, hpe, -⟩ := hparent e.1 (hinL e he) hid
        rw [(hGbelow e hid).1, hfe] at hq; cases hq
        rw [rnew e' he']
        have := hr e.1 (hLspec e.1 (hinL e he)).1 _ hpe
        omega
  · intro n' hn'
    obtain ⟨e, he, rfl⟩ := List.mem_map.1 hn'
    by_cases hid : e.1.id = id
    · rw [(hGtop e hid).2]; exact hv
    · obtain ⟨_, _, _, hpe, _⟩ := hparent e.1 (hinL e he) hid
      rw [(hGbelow e hid).2]
      have hem := (hLspec e.1 (hinL e he)).1
      exact inv.valid e.1 hem (inv.not_root_of_parent hem hpe)
  · -- a copy clashes with nothing: the top was checked, the others copy siblings
    intro a ha b hb _ hdb hpar hname
    obtain ⟨ea, hea, rfl⟩ := List.mem_map.1 ha
    rw [hs] at hb
    have hparent_fresh : ∀ e ∈ plan, ∀ k ∈ s.nodes, k.parent ≠ some e.2.1 := by
      intro e he k hk hkp
      obtain ⟨q, m, hq, hm, -⟩ := inv.parents k hk (inv.not_root_of_parent hk hkp)
      rw [hkp] at hq; cases hq
      rw [hnew e he] at hm; cases hm
    have hpar_not_new : ∀ e ∈ plan, parent ≠ e.2.1 := by
      intro e he hpe; rw [hpe, hnew e he] at hp; cases hp
    rcases List.mem_append.1 hb with hb | hb
    · by_cases hid : ea.1.id = id
      · obtain ⟨h1, h2⟩ := hGtop ea hid
        refine (nameTaken_false ht hb (hpar.symm.trans h1) (hname.symm.trans h2) hdb ?_).elim
        exact hnew' e0 (htop ea hea hid ▸ hea) b hb
      · obtain ⟨e', he', hfe, -, -⟩ := hparent ea.1 (hinL ea hea) hid
        rw [(hGbelow ea hid).1, hfe] at hpar
        exact (hparent_fresh e' he' b hb hpar.symm).elim
    · obtain ⟨eb, heb, rfl⟩ := List.mem_map.1 hb
      by_cases hida : ea.1.id = id <;> by_cases hidb : eb.1.id = id
      · rw [htop ea hea hida, htop eb heb hidb]
      · obtain ⟨e', he', hfe, -, -⟩ := hparent eb.1 (hinL eb heb) hidb
        rw [(hGtop ea hida).1, (hGbelow eb hidb).1, hfe] at hpar
        cases hpar; exact (hpar_not_new e' he' rfl).elim
      · obtain ⟨e', he', hfe, -, -⟩ := hparent ea.1 (hinL ea hea) hida
        rw [(hGtop eb hidb).1, (hGbelow ea hida).1, hfe] at hpar
        cases hpar; exact (hpar_not_new e' he' rfl).elim
      · obtain ⟨ea', hea', hfa, hpa, hda⟩ := hparent ea.1 (hinL ea hea) hida
        obtain ⟨eb', heb', hfb, hpb, hdb'⟩ := hparent eb.1 (hinL eb heb) hidb
        rw [(hGbelow ea hida).1, (hGbelow eb hidb).1, hfa, hfb] at hpar
        simp only [Option.map_some, Option.some.injEq] at hpar
        have := eq_of_key_eq (·.2.1) hpk2 hea' heb' hpar
        subst this
        rw [(hGbelow ea hida).2, (hGbelow eb hidb).2] at hname
        have hma := (hLspec ea.1 (hinL ea hea)).1
        have hmb := (hLspec eb.1 (hinL eb heb)).1
        have := inv.names ea.1 hma eb.1 hmb hda hdb' (by simp [hpa]) (hpa.trans hpb.symm) hname
        rw [eq_of_key_eq (·.1.id) hpk1 hea heb this]


/-! ### Every operation, every container -/

/-- Every operation keeps the tree valid. -/
theorem op_treeInv {op : Op} {s s' : State} (inv : TreeInv s) (h : op.apply s = .ok s') :
    TreeInv s' := by
  cases op with
  | createFolder => exact createNode_tree (by decide) inv h
  | createFile => exact createNode_tree (by decide) inv h
  | rename => exact rename_tree inv h
  | move => exact move_tree inv h
  | moveAs => exact moveAs_tree inv h
  | softDelete => exact softDelete_tree inv h
  | restore => exact restore_tree inv h
  | purge => exact purge_tree inv h
  | setDeletable => exact setDeletable_tree inv h
  | setWritable => exact setWritable_tree inv h
  | write => exact writeAs_tree inv h
  | setHead => exact setHead_tree inv h
  | revert => exact revert_tree inv h
  | setProperty => exact TreeInv.of_nodes (setProperty_ok h).1 inv
  | removeProperty => exact TreeInv.of_nodes (removeProperty_ok h).1 inv
  | setNodeProperty => exact TreeInv.of_nodes (setNodeProperty_ok h).1 inv
  | removeNodeProperty => exact TreeInv.of_nodes (removeNodeProperty_ok h).1 inv
  | registerExtension => exact TreeInv.of_nodes (registerExtension_ok h).1 inv
  | removeExtension => exact TreeInv.of_nodes (removeExtension_ok h).1 inv
  | softDeleteVersion => exact TreeInv.of_nodes (softDeleteVersion_ok h).1 inv
  | restoreVersion => exact TreeInv.of_nodes (restoreVersion_ok h).1 inv
  | setKeepCopies => exact setKeepCopies_tree inv h
  | emptyTrash => exact emptyTrash_tree inv h
  | gcBlobs => exact TreeInv.of_nodes (gcBlobs_ok h).1 inv
  | setPreview => exact TreeInv.of_nodes (setPreview_ok h).1 inv
  | useAsContainerPreview => exact TreeInv.of_nodes (useAsContainerPreview_ok h).1 inv
  | removePreviews => exact TreeInv.of_nodes (removePreviews_ok h).1 inv
  | signVersion => exact TreeInv.of_nodes (signVersion_ok h).1 inv
  | signContainer => exact TreeInv.of_nodes (signContainer_ok h).1 inv
  | verify => exact verify_ok h ▸ inv
  | addKey => exact TreeInv.of_nodes (addKey_ok h).1 inv
  | unlock => exact TreeInv.of_nodes (unlock_ok h).1 inv
  | lock => exact TreeInv.of_nodes (lock_ok h).1 inv
  | removeKey => exact TreeInv.of_nodes (removeKey_ok h).1 inv
  | createSealed kind => exact createNode_tree (by cases kind <;> decide) inv h
  | writeSealed => exact writeAs_tree inv h
  | copy => exact copy_tree inv h
  | sealNode => exact sealNode_tree inv h
  | rekey => exact TreeInv.of_nodes (rekey_ok h).1 inv
  | createFileWithContent =>
    obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
    exact writeAs_tree (createNode_tree (by decide) inv h1) h2

theorem empty_treeInv (now : Time) (chunkSize : Nat) : TreeInv (State.empty now chunkSize) := by
  refine ⟨by simp [NodeIdsUnique, State.empty], rfl, ?_, ?_, ⟨fun _ => 0, ?_⟩, ?_, ?_⟩ <;>
    simp [State.empty, Node.new]

theorem reachable_treeInv {s : State} (h : Reachable s) : TreeInv s := by
  induction h with
  | empty now chunkSize _ => exact empty_treeInv now chunkSize
  | step _ _ hop ih => exact op_treeInv ih hop

/-- In every container: exactly one root, valid parents, no cycles, unique
names among the siblings not soft-deleted, valid names: the tree checks of
`State.wellFormed`. -/
theorem reachable_tree_wellFormed {s : State} (h : Reachable s) :
    s.onlyRoot = true ∧ s.parentsValid = true ∧ s.acyclic = true ∧ s.namesUnique = true ∧
      s.namesValid = true :=
  have inv := reachable_treeInv h
  ⟨inv.onlyRoot, inv.parentsValid, inv.acyclic, inv.namesUnique, inv.namesValid⟩

end Amqhora
