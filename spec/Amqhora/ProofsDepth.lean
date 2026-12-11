/-
Amqhora specification: proofs that no node is ever deeper than `maxDepth`.

`DepthInv` states `depthValid` as a proposition. In a valid tree
`State.depth` is the length of the full chain of parents: the root has depth
0 and every other node one more than its parent (`TreeInv.depth_parent`), and
any function with these two properties is the depth (`TreeInv.depth_eq`).
So each operation is shown to keep the bound by giving the new depths: `move`
shifts the moved subtree by the same amount, `copy` gives each copy the
depth of its original shifted the same way, and their checks bound the
deepest node of the subtree (`State.height`). Every operation keeps it
(`op_depthInv`), so every container has it (`reachable_depthValid`).
-/
import Amqhora.ProofsBlobs

namespace Amqhora

/-- No node is deeper than `maxDepth`. -/
def DepthInv (s : State) : Prop := ∀ n ∈ s.nodes, s.depth n.id ≤ maxDepth

/-! ### Depth in a valid tree -/

section
variable {s : State} (inv : TreeInv s)
include inv

theorem TreeInv.depth_root : s.depth rootId = 0 := by
  obtain ⟨r, hr, hk⟩ := inv.find_root
  have hp : s.parentOf? rootId = none := by
    simp [State.parentOf?, hr, (inv.rootShape r (find?_mem hr).1 hk).1]
  unfold State.depth State.ancestors
  cases s.nodes.length with
  | zero => rfl
  | succ k => rw [ancestorsAux_succ, hp]; rfl

/-- A node is one deeper than its parent. -/
theorem TreeInv.depth_parentOf {y q : Id} (hpo : s.parentOf? y = some q) : s.depth y = s.depth q + 1 := by
  have hshort := inv.ancestorsAux_short s.nodes.length y
  unfold State.depth State.ancestors at *
  generalize s.nodes.length = L at *
  cases L with
  | zero => simp at hshort
  | succ k =>
    rw [ancestorsAux_succ, hpo] at hshort ⊢
    simp only [List.length_cons] at hshort ⊢
    rw [ancestorsAux_stable (s := s) (k := k) (y := q) (by omega) (k + 1) (by omega)]

theorem TreeInv.depth_parent {n : Node} (hn : n ∈ s.nodes) {p : Id} (hp : n.parent = some p) :
    s.depth n.id = s.depth p + 1 :=
  inv.depth_parentOf (inv.parentOf_of_mem hn hp)

/-- An ancestor is less deep. -/
theorem TreeInv.depth_anc {x y : Id} (h : Anc s x y) : s.depth x < s.depth y := by
  obtain ⟨k, hk⟩ := h
  induction k generalizing y with
  | zero => simp [State.ancestorsAux] at hk
  | succ k ih =>
    rw [ancestorsAux_succ] at hk
    cases hp : s.parentOf? y with
    | none => rw [hp] at hk; simp at hk
    | some q =>
      rw [hp] at hk
      rw [inv.depth_parentOf hp]
      rcases List.mem_cons.1 hk with rfl | hk
      · omega
      · have := ih hk; omega

/-- Any function that is 0 at the root and grows by one from each parent to
its child is the depth. -/
theorem TreeInv.depth_eq (d : Id → Nat) (h0 : d rootId = 0)
    (hd : ∀ n ∈ s.nodes, ∀ p, n.parent = some p → d n.id = d p + 1) :
    ∀ n ∈ s.nodes, s.depth n.id = d n.id := by
  obtain ⟨r, hr⟩ := inv.ranked
  intro n hn
  generalize hk : r n.id = k
  induction k using Nat.strongRecOn generalizing n with
  | _ k ih =>
    by_cases hroot : n.kind = .root
    · rw [inv.root_id hn hroot, h0, inv.depth_root]
    · obtain ⟨p, m, hp, hm, -⟩ := inv.parents n hn hroot
      obtain ⟨hm1, hm2⟩ := find?_mem hm
      have hlt : r m.id < k := by rw [hm2, ← hk]; exact hr n hn p hp
      rw [inv.depth_parent hn hp, hd n hn p hp, ← hm2, ih _ hlt m hm1 rfl]

theorem TreeInv.depthInv_of (d : Id → Nat) (h0 : d rootId = 0)
    (hd : ∀ n ∈ s.nodes, ∀ p, n.parent = some p → d n.id = d p + 1)
    (hb : ∀ n ∈ s.nodes, d n.id ≤ maxDepth) : DepthInv s :=
  fun n hn => (inv.depth_eq d h0 hd n hn) ▸ hb n hn

end

theorem le_foldl_max_init (l : List Nat) : ∀ (a : Nat), a ≤ l.foldl max a := by
  induction l with
  | nil => intro a; exact Nat.le_refl a
  | cons b l ih => intro a; exact Nat.le_trans (Nat.le_max_left a b) (ih (max a b))

theorem le_foldl_max {l : List Nat} {x : Nat} (hx : x ∈ l) : ∀ (a : Nat), x ≤ l.foldl max a := by
  induction l with
  | nil => simp at hx
  | cons b l ih =>
    intro a
    rcases List.mem_cons.1 hx with rfl | hx
    · exact Nat.le_trans (Nat.le_max_right a x) (le_foldl_max_init l _)
    · exact ih hx _

/-! ### Operations that keep every parent -/

/-- Every node of `s'` is a node of `s` with the same parent. -/
theorem DepthInv.sub {s s' : State} (inv : TreeInv s) (inv' : TreeInv s') (di : DepthInv s)
    (h : ∀ n' ∈ s'.nodes, ∃ n ∈ s.nodes, n.id = n'.id ∧ n.parent = n'.parent) : DepthInv s' := by
  refine inv'.depthInv_of s.depth inv.depth_root ?_ ?_
  · intro n' hn' p hp
    obtain ⟨n, hn, hid, hpar⟩ := h n' hn'
    rw [← hid]; exact inv.depth_parent hn (hpar ▸ hp)
  · intro n' hn'
    obtain ⟨n, hn, hid, -⟩ := h n' hn'
    rw [← hid]; exact di n hn

theorem DepthInv.of_nodes {s s' : State} (inv : TreeInv s) (inv' : TreeInv s') (di : DepthInv s)
    (h : s'.nodes = s.nodes) : DepthInv s' :=
  di.sub inv inv' fun n' hn' => ⟨n', h ▸ hn', rfl, rfl⟩

theorem modify_sub {s : State} {x : Id} {g : Node → Node} (hg : ∀ n, (g n).id = n.id ∧ (g n).parent = n.parent) :
    ∀ n' ∈ (s.modify x g).nodes, ∃ n ∈ s.nodes, n.id = n'.id ∧ n.parent = n'.parent := by
  intro n' hn'
  simp only [State.modify, List.mem_map] at hn'
  obtain ⟨n, hn, rfl⟩ := hn'
  refine ⟨n, hn, ?_⟩
  split <;> simp [hg]

theorem modify_mem_id {s : State} {x : Id} {g : Node → Node} (hg : ∀ n, (g n).id = n.id) :
    ∀ n' ∈ (s.modify x g).nodes, ∃ n ∈ s.nodes, n.id = n'.id := by
  intro n' hn'
  simp only [State.modify, List.mem_map] at hn'
  obtain ⟨n, hn, rfl⟩ := hn'
  refine ⟨n, hn, ?_⟩
  split <;> simp [hg]

theorem DepthInv.modify {s s' : State} (inv : TreeInv s) (inv' : TreeInv s') (di : DepthInv s) {x : Id}
    {g : Node → Node} (h : s'.nodes = (s.modify x g).nodes)
    (hg : ∀ n, (g n).id = n.id ∧ (g n).parent = n.parent) : DepthInv s' :=
  di.sub inv inv' fun n' hn' => modify_sub hg n' (h ▸ hn')

theorem DepthInv.filter {s s' : State} (inv : TreeInv s) (inv' : TreeInv s') (di : DepthInv s)
    {q : Node → Bool} (h : s'.nodes = s.nodes.filter q) : DepthInv s' :=
  di.sub inv inv' fun n' hn' => ⟨n', (List.mem_filter.1 (h ▸ hn')).1, rfl, rfl⟩

/-! ### Adding nodes -/

/-- New nodes whose depths `d` gives: `d` is the depth on the old nodes, and
grows by one from each new node's parent. -/
theorem DepthInv.append {s s' : State} (inv : TreeInv s) (inv' : TreeInv s') (di : DepthInv s)
    (ns : List Node) (hs' : s'.nodes = s.nodes ++ ns) (d : Id → Nat)
    (hold : ∀ k ∈ s.nodes, d k.id = s.depth k.id)
    (hnew : ∀ n ∈ ns, ∀ p, n.parent = some p → d n.id = d p + 1)
    (hb : ∀ n ∈ ns, d n.id ≤ maxDepth) : DepthInv s' := by
  obtain ⟨r, hr, hrid, -⟩ := inv.root_mem
  refine inv'.depthInv_of d (by rw [← hrid, hold r hr, hrid, inv.depth_root]) ?_ ?_
  · intro n hn p hp
    rw [hs'] at hn
    rcases List.mem_append.1 hn with hn | hn
    · obtain ⟨q, m, hq, hm, -⟩ := inv.parents n hn (inv.not_root_of_parent hn hp)
      rw [hp] at hq; cases hq
      obtain ⟨hm1, hm2⟩ := find?_mem hm
      rw [hold n hn, ← hm2, hold m hm1]
      exact hm2 ▸ inv.depth_parent hn hp
    · exact hnew n hn p hp
  · intro n hn
    rw [hs'] at hn
    rcases List.mem_append.1 hn with hn | hn
    · rw [hold n hn]; exact di n hn
    · exact hb n hn

theorem createNode_depth {kind id parent name sealed now s s'}
    (h : createNode kind id parent name sealed now s = .ok s') : s.depth parent + 1 ≤ maxDepth := by
  simp only [createNode, requireKey] at h
  op_cases h
  all_goals omega

theorem createNode_depthInv {kind id parent name sealed now s s'} (hk : kind ≠ .root) (inv : TreeInv s)
    (di : DepthInv s) (h : createNode kind id parent name sealed now s = .ok s') : DepthInv s' := by
  classical
  have inv' := createNode_tree hk inv h
  have hb := createNode_depth h
  obtain ⟨p, hp, -⟩ := createNode_checks h
  obtain ⟨hfresh, -, rfl⟩ := createNode_ok h
  have hpid : parent ≠ id := fun e => find?_none hfresh p (find?_mem hp).1 ((find?_mem hp).2.trans e)
  refine di.append inv inv' _ rfl (fun y => if y = id then s.depth parent + 1 else s.depth y) ?_ ?_ ?_
  · intro k hk
    have : k.id ≠ id := find?_none hfresh k hk
    simp [this]
  · intro n hn q hq
    simp only [List.mem_singleton] at hn
    subst hn
    simp only [Node.new] at hq ⊢
    cases hq
    simp [hpid]
  · intro n hn
    simp only [List.mem_singleton] at hn
    subst hn
    simpa [Node.new] using hb

/-! ### Moving a subtree -/

theorem move_depth {id parent now s s'} (h : move id parent now s = .ok s') :
    s' = s ∨ s.depth parent + 1 + s.height id ≤ maxDepth := by
  simp only [move, requireKey] at h
  op_cases h
  all_goals first | exact .inl h.symm | (right; omega)

/-- A node of the subtree is at most `height` deeper than its top. -/
theorem TreeInv.depth_le_height {s : State} (inv : TreeInv s) {x : Id} {n : Node} (hn : n ∈ s.nodes)
    (h : n.id = x ∨ Anc s x n.id) : s.depth n.id ≤ s.depth x + s.height x := by
  have hm : s.depth n.id ∈ (s.subtree x).map (s.depth ·.id) :=
    List.mem_map_of_mem ((inv.mem_subtree hn).2 h)
  have := le_foldl_max hm 0
  unfold State.height
  omega

theorem move_depthInv {id parent now s s'} (inv : TreeInv s) (di : DepthInv s)
    (h : move id parent now s = .ok s') : DepthInv s' := by
  classical
  have inv' := move_tree inv h
  rcases move_depth h with rfl | hb
  · exact di
  rcases move_checks h with rfl | ⟨n, p, hn, hk, hp, -, hpid, hcont, -, rfl⟩
  · exact di
  have hpanc : ¬ Anc s id parent := not_anc_of_contains inv hcont
  obtain ⟨hnm, hnid⟩ := find?_mem hn
  have hpm := (find?_mem hp)
  let S : Id → Prop := fun y => y = id ∨ Anc s id y
  let d : Id → Nat := fun y => if S y then s.depth y - s.depth id + s.depth parent + 1 else s.depth y
  have hdS : ∀ y, S y → d y = s.depth y - s.depth id + s.depth parent + 1 := fun y hy => by simp [d, hy]
  have hdN : ∀ y, ¬ S y → d y = s.depth y := fun y hy => by simp [d, hy]
  have hS_le : ∀ y, S y → s.depth id ≤ s.depth y := by
    rintro y (rfl | hy)
    · exact Nat.le_refl _
    · exact Nat.le_of_lt (inv.depth_anc hy)
  refine inv'.depthInv_of d ?_ ?_ ?_
  · obtain ⟨r, hr, hrk⟩ := inv.find_root
    have hrm := find?_mem hr
    have : ¬ S rootId := by
      rintro (e | a)
      · rw [e, hn] at hr; cases hr; exact hk hrk
      · exact inv.root_not_anc hrm.1 hrk id (hrm.2 ▸ a)
    rw [hdN _ this, inv.depth_root]
  · intro n' hn' q hq
    simp only [State.modify, List.mem_map] at hn'
    obtain ⟨m, hm, rfl⟩ := hn'
    by_cases hmx : m.id = id
    · simp only [hmx, beq_self_eq_true, ite_true] at hq ⊢
      cases hq
      have : ¬ S parent := fun h => h.elim hpid hpanc
      rw [hdS id (.inl rfl), hdN parent this]
      omega
    · have hmx' : (m.id == id) = false := by simpa using hmx
      simp only [hmx', Bool.false_eq_true, ite_false] at hq ⊢
      have hpo := inv.parentOf_of_mem hm hq
      have hdm := inv.depth_parent hm hq
      by_cases hS : S m.id
      · have hSq : S q := by
          rcases hS with e | a
          · exact absurd e hmx
          · rcases (anc_of_parent hpo).1 a with e | a
            · exact .inl e.symm
            · exact .inr a
        have := hS_le q hSq
        rw [hdS _ hS, hdS _ hSq]
        omega
      · have hSq : ¬ S q := by
          rintro (e | a)
          · exact hS (.inr ((anc_of_parent hpo).2 (.inl e.symm)))
          · exact hS (.inr ((anc_of_parent hpo).2 (.inr a)))
        rw [hdN _ hS, hdN _ hSq]
        exact hdm
  · intro n' hn'
    obtain ⟨m, hm, hid⟩ := modify_mem_id (g := fun n => { n with parent := some parent, changedAt := now }) (fun _ => rfl) n' hn'
    rw [← hid]
    by_cases hS : S m.id
    · rw [hdS _ hS]
      have := inv.depth_le_height hm hS
      have := hS_le _ hS
      omega
    · rw [hdN _ hS]; exact di m hm

theorem moveAs_depth {id parent name now s s'} (h : moveAs id parent name now s = .ok s') :
    s' = s ∨ s.depth parent + 1 + s.height id ≤ maxDepth := by
  simp only [moveAs, requireKey] at h
  op_cases h
  all_goals first | exact .inl h.symm | (right; omega)

theorem moveAs_depthInv {id parent name now s s'} (inv : TreeInv s) (di : DepthInv s)
    (h : moveAs id parent name now s = .ok s') : DepthInv s' := by
  classical
  have inv' := moveAs_tree inv h
  rcases moveAs_depth h with rfl | hb
  · exact di
  rcases moveAs_checks h with rfl | ⟨n, p, hn, hk, hp, -, -, hpid, hcont, -, rfl⟩
  · exact di
  have hpanc : ¬ Anc s id parent := not_anc_of_contains inv hcont
  obtain ⟨hnm, hnid⟩ := find?_mem hn
  have hpm := (find?_mem hp)
  let S : Id → Prop := fun y => y = id ∨ Anc s id y
  let d : Id → Nat := fun y => if S y then s.depth y - s.depth id + s.depth parent + 1 else s.depth y
  have hdS : ∀ y, S y → d y = s.depth y - s.depth id + s.depth parent + 1 := fun y hy => by simp [d, hy]
  have hdN : ∀ y, ¬ S y → d y = s.depth y := fun y hy => by simp [d, hy]
  have hS_le : ∀ y, S y → s.depth id ≤ s.depth y := by
    rintro y (rfl | hy)
    · exact Nat.le_refl _
    · exact Nat.le_of_lt (inv.depth_anc hy)
  refine inv'.depthInv_of d ?_ ?_ ?_
  · obtain ⟨r, hr, hrk⟩ := inv.find_root
    have hrm := find?_mem hr
    have : ¬ S rootId := by
      rintro (e | a)
      · rw [e, hn] at hr; cases hr; exact hk hrk
      · exact inv.root_not_anc hrm.1 hrk id (hrm.2 ▸ a)
    rw [hdN _ this, inv.depth_root]
  · intro n' hn' q hq
    simp only [State.modify, List.mem_map] at hn'
    obtain ⟨m, hm, rfl⟩ := hn'
    by_cases hmx : m.id = id
    · simp only [hmx, beq_self_eq_true, ite_true] at hq ⊢
      cases hq
      have : ¬ S parent := fun h => h.elim hpid hpanc
      rw [hdS id (.inl rfl), hdN parent this]
      omega
    · have hmx' : (m.id == id) = false := by simpa using hmx
      simp only [hmx', Bool.false_eq_true, ite_false] at hq ⊢
      have hpo := inv.parentOf_of_mem hm hq
      have hdm := inv.depth_parent hm hq
      by_cases hS : S m.id
      · have hSq : S q := by
          rcases hS with e | a
          · exact absurd e hmx
          · rcases (anc_of_parent hpo).1 a with e | a
            · exact .inl e.symm
            · exact .inr a
        have := hS_le q hSq
        rw [hdS _ hS, hdS _ hSq]
        omega
      · have hSq : ¬ S q := by
          rintro (e | a)
          · exact hS (.inr ((anc_of_parent hpo).2 (.inl e.symm)))
          · exact hS (.inr ((anc_of_parent hpo).2 (.inr a)))
        rw [hdN _ hS, hdN _ hSq]
        exact hdm
  · intro n' hn'
    obtain ⟨m, hm, hid⟩ := modify_mem_id (g := fun n => { n with parent := some parent, name, changedAt := now }) (fun _ => rfl) n' hn'
    rw [← hid]
    by_cases hS : S m.id
    · rw [hdS _ hS]
      have := inv.depth_le_height hm hS
      have := hS_le _ hS
      omega
    · rw [hdN _ hS]; exact di m hm

/-! ### Copies -/

theorem copy_depth {id parent name ids now s s'} (h : copy id parent name ids now s = .ok s') :
    s.depth parent + 1 + (((assignIds (s.copyPlan (s.nodes.length + 1) id) ids).map
      fun e => s.depth e.1.id).foldl max 0 - s.depth id) ≤ maxDepth := by
  simp only [copy, requireKey] at h
  generalize assignIds (s.copyPlan (s.nodes.length + 1) id) ids = plan at h ⊢
  op_cases h
  all_goals omega

theorem copy_depthInv {id parent name ids now s s'} (inv : TreeInv s) (di : DepthInv s)
    (h : copy id parent name ids now s = .ok s') : DepthInv s' := by
  classical
  have inv' := copy_tree inv h
  have hb := copy_depth h
  obtain ⟨n, p, hn, -, hp, -, hfr, -, -, hs⟩ := copy_checks h
  have hLspec := inv.copyPlan_spec (s.nodes.length + 1) id
  generalize s.copyPlan (s.nodes.length + 1) id = L at hfr hs hLspec hb
  have hfst : (assignIds L ids).map (·.1) = L := assignIds_fst L ids
  generalize assignIds L ids = plan at hfr hs hfst hb
  generalize name.getD n.name = newName at hs
  obtain ⟨hfresh, hfnd⟩ := checkFresh_ok hfr
  have hpk2 : (plan.map (·.2.1)).Nodup := hfnd.sublist (map_sublist_freshIds plan)
  have hinL : ∀ e ∈ plan, e.1 ∈ L := fun e he => hfst ▸ List.mem_map_of_mem he
  have hnew : ∀ e ∈ plan, s.find? e.2.1 = none := by
    intro e he
    have := (hfresh e.2.1 ((map_sublist_freshIds plan).subset (List.mem_map_of_mem he))).1
    simp only [State.idUsed, Bool.or_eq_false_iff] at this
    exact Option.isSome_eq_false_iff.1 this.1.1.1 |> fun h => by simpa using h
  have hnew' : ∀ e ∈ plan, ∀ k ∈ s.nodes, k.id ≠ e.2.1 := fun e he k hk => find?_none (hnew e he) k hk
  have hparent : ∀ m ∈ L, m.id ≠ id → ∃ e ∈ plan,
      (plan.find? fun e => some e.1.id == m.parent) = some e ∧ m.parent = some e.1.id := by
    intro m hm hne
    obtain ⟨-, -, h3⟩ := hLspec m hm
    rcases h3 with h3 | ⟨-, q, hq, hqp⟩
    · exact absurd h3 hne
    obtain ⟨eq, heq, rfl⟩ := List.mem_map.1 (hfst ▸ hq : q ∈ plan.map (·.1))
    have : (plan.find? fun e => some e.1.id == m.parent).isSome := by
      rw [List.find?_isSome]; exact ⟨eq, heq, by simp [hqp]⟩
    obtain ⟨e, he⟩ := Option.isSome_iff_exists.1 this
    have hpe := List.find?_some he
    simp only [hqp, beq_iff_eq, Option.some.injEq] at hpe
    exact ⟨e, List.mem_of_find?_eq_some he, he, by rw [hqp, hpe]⟩
  have hle : ∀ e ∈ plan, s.depth id ≤ s.depth e.1.id := by
    intro e he
    rcases (hLspec e.1 (hinL e he)).2.1 with h1 | h1
    · rw [h1]; exact Nat.le_refl _
    · exact Nat.le_of_lt (inv.depth_anc h1)
  let d : Id → Nat := fun i => match plan.find? (·.2.1 == i) with
    | some e => s.depth e.1.id - s.depth id + s.depth parent + 1
    | none => s.depth i
  have dnew : ∀ e ∈ plan, d e.2.1 = s.depth e.1.id - s.depth id + s.depth parent + 1 := by
    intro e he
    have : (plan.find? (·.2.1 == e.2.1)).isSome := by rw [List.find?_isSome]; exact ⟨e, he, by simp⟩
    obtain ⟨e', he'⟩ := Option.isSome_iff_exists.1 this
    have := eq_of_key_eq (·.2.1) hpk2 (List.mem_of_find?_eq_some he') he (by simpa using List.find?_some he')
    simp only [d, he', this]
  have dold : ∀ k ∈ s.nodes, d k.id = s.depth k.id := by
    intro k hk
    have : plan.find? (·.2.1 == k.id) = none := by
      rw [List.find?_eq_none]; intro e he; simpa using (hnew' e he k hk).symm
    simp only [d, this]
  have dpar : d parent = s.depth parent := (find?_mem hp).2 ▸ dold p (find?_mem hp).1
  refine di.append inv inv' _ hs d dold ?_ ?_
  · intro n' hn' q hq
    simp only [State.copyNodes, List.mem_map] at hn'
    obtain ⟨⟨m, nid, vid⟩, he, rfl⟩ := hn'
    rw [dnew _ he]
    by_cases hid : m.id = id
    · simp only [hid, beq_self_eq_true, ite_true, Option.some.injEq] at hq ⊢
      subst hq
      rw [dpar]; omega
    · have hid' : (m.id == id) = false := by simpa using hid
      obtain ⟨e', he', hfe, hpe⟩ := hparent m (hinL _ he) hid
      simp only [hid', Bool.false_eq_true, ite_false, hfe, Option.map_some, Option.some.injEq] at hq
      subst hq
      rw [dnew e' he']
      have := inv.depth_parent (hLspec m (hinL _ he)).1 hpe
      have := hle e' he'
      have := hle _ he
      have := dpar
      dsimp only at *
      omega
  · intro n' hn'
    simp only [State.copyNodes, List.mem_map] at hn'
    obtain ⟨⟨m, nid, vid⟩, he, rfl⟩ := hn'
    rw [dnew _ he]
    have hm : s.depth m.id ∈ plan.map fun e => s.depth e.1.id := List.mem_map_of_mem (f := fun e => s.depth e.1.id) he
    have := le_foldl_max hm 0
    have := hle _ he
    have := dpar
    dsimp only at *
    omega

/-! ### Every operation, every container -/

/-- Every operation keeps every node within `maxDepth`. -/
theorem op_depthInv {op : Op} {s s' : State} (inv : TreeInv s) (di : DepthInv s) (h : op.apply s = .ok s') :
    DepthInv s' := by
  have inv' := op_treeInv inv h
  cases op with
  | createFolder => exact createNode_depthInv (by decide) inv di h
  | createFile => exact createNode_depthInv (by decide) inv di h
  | createSealed kind => exact createNode_depthInv (by cases kind <;> decide) inv di h
  | move => exact move_depthInv inv di h
  | moveAs => exact moveAs_depthInv inv di h
  | copy => exact copy_depthInv inv di h
  | rename =>
    rcases rename_checks h with rfl | ⟨_, _, _, _, _, rfl⟩
    · exact di
    · exact di.modify inv inv' rfl (fun _ => ⟨rfl, rfl⟩)
  | softDelete =>
    obtain ⟨_, _, _, rfl⟩ := softDelete_checks h
    exact di.modify inv inv' rfl (fun _ => ⟨rfl, rfl⟩)
  | restore =>
    obtain ⟨_, _, _, _, _, rfl⟩ := restore_checks h
    exact di.modify inv inv' rfl (fun _ => ⟨rfl, rfl⟩)
  | setDeletable =>
    rcases setDeletable_checks h with rfl | ⟨_, _, _, rfl⟩
    · exact di
    · exact di.modify inv inv' rfl (fun _ => ⟨rfl, rfl⟩)
  | setWritable =>
    rcases setWritable_checks h with rfl | ⟨_, _, _, rfl⟩
    · exact di
    · exact di.modify inv inv' rfl (fun _ => ⟨rfl, rfl⟩)
  | write | writeSealed =>
    obtain ⟨_, _, _, hn⟩ := writeAs_checks h
    exact di.modify inv inv' hn (fun _ => ⟨rfl, rfl⟩)
  | revert =>
    obtain ⟨_, _, _, hn⟩ := revert_checks h
    exact di.modify inv inv' hn (fun _ => ⟨rfl, rfl⟩)
  | setHead =>
    rcases setHead_checks h with rfl | ⟨_, _, _, rfl⟩
    · exact di
    · exact di.modify inv inv' rfl (fun _ => ⟨rfl, rfl⟩)
  | setKeepCopies =>
    rcases setKeepCopies_checks h with rfl | ⟨_, _, _, hn⟩
    · exact di
    · exact di.modify inv inv' hn (fun _ => ⟨rfl, rfl⟩)
  | purge =>
    obtain ⟨-, rfl⟩ := purge_ok h
    exact di.filter inv inv' rfl
  | emptyTrash =>
    rw [emptyTrash_eq h] at inv' ⊢
    exact di.filter inv inv' rfl
  | sealNode =>
    obtain ⟨f, hf, hn⟩ := sealNode_nodes h
    refine di.sub inv inv' fun n' hn' => ?_
    rw [hn] at hn'
    obtain ⟨n, hn, rfl⟩ := List.mem_map.1 hn'
    exact ⟨n, hn, (hf n).1.symm, (hf n).2.1.symm⟩
  | createFileWithContent =>
    obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
    have inv1 := createNode_tree (by decide) inv h1
    have di1 := createNode_depthInv (by decide) inv di h1
    obtain ⟨_, _, _, hn⟩ := writeAs_checks h2
    exact di1.modify inv1 inv' hn (fun _ => ⟨rfl, rfl⟩)
  | setProperty => exact di.of_nodes inv inv' (setProperty_ok h).1
  | removeProperty => exact di.of_nodes inv inv' (removeProperty_ok h).1
  | setNodeProperty => exact di.of_nodes inv inv' (setNodeProperty_ok h).1
  | removeNodeProperty => exact di.of_nodes inv inv' (removeNodeProperty_ok h).1
  | registerExtension => exact di.of_nodes inv inv' (registerExtension_ok h).1
  | removeExtension => exact di.of_nodes inv inv' (removeExtension_ok h).1
  | softDeleteVersion => exact di.of_nodes inv inv' (softDeleteVersion_ok h).1
  | restoreVersion => exact di.of_nodes inv inv' (restoreVersion_ok h).1
  | gcBlobs => exact di.of_nodes inv inv' (gcBlobs_ok h).1
  | setPreview => exact di.of_nodes inv inv' (setPreview_ok h).1
  | useAsContainerPreview => exact di.of_nodes inv inv' (useAsContainerPreview_ok h).1
  | removePreviews => exact di.of_nodes inv inv' (removePreviews_ok h).1
  | signVersion => exact di.of_nodes inv inv' (signVersion_ok h).1
  | signContainer => exact di.of_nodes inv inv' (signContainer_ok h).1
  | verify => exact verify_ok h ▸ di
  | addKey => exact di.of_nodes inv inv' (addKey_ok h).1
  | unlock => exact di.of_nodes inv inv' (unlock_ok h).1
  | lock => exact di.of_nodes inv inv' (lock_ok h).1
  | removeKey => exact di.of_nodes inv inv' (removeKey_ok h).1
  | rekey => exact di.of_nodes inv inv' (rekey_ok h).1

theorem empty_depthInv (now : Time) (chunkSize : Nat) : DepthInv (State.empty now chunkSize) := by
  intro n hn
  simp [State.empty] at hn
  subst hn
  have := (empty_treeInv now chunkSize).depth_root
  simp only [Node.new] at this ⊢
  rw [this]; decide

theorem reachable_depthInv {s : State} (h : Reachable s) : DepthInv s := by
  induction h with
  | empty now chunkSize _ => exact empty_depthInv now chunkSize
  | step _ hr hop ih => exact op_depthInv (reachable_treeInv hr) ih hop

/-- In every container no node is deeper than `maxDepth`: the depth check of
`State.wellFormed`. -/
theorem reachable_depthValid {s : State} (h : Reachable s) : s.depthValid = true := by
  simp only [State.depthValid, List.all_eq_true, decide_eq_true_eq]
  exact reachable_depthInv h

end Amqhora
