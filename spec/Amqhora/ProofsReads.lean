/-
Amqhora specification: what the reads return, proven for every container.

The reads (`Reads.lean`) change nothing, so no invariant needs them; these
theorems pin down what they list. `children` lists exactly the live children,
each once; `versions` and `list_signatures` list each version or signature
once, oldest first; and `node_at` finds every node outside the trash at the
path that `path_of` gives it.
-/
import Amqhora.Reads
import Amqhora.ProofsAll

namespace Amqhora

/-! ### Listings -/

/-- `children` lists exactly the node's children that are not soft-deleted. -/
theorem children_mem {s : State} {id : Id} {l : List Id} (h : children id s = .ok l) (x : Id) :
    x ∈ l ↔ ∃ n ∈ s.nodes, n.id = x ∧ n.parent = some id ∧ n.deletedAt = none := by
  unfold children at h
  split at h
  · cases h
  · cases h
    simp only [List.mem_map, (List.mergeSort_perm _ _).mem_iff, List.mem_filter, Bool.and_eq_true,
      beq_iff_eq, Option.isNone_iff_eq_none]
    constructor
    · rintro ⟨n, ⟨hn, hp, hd⟩, rfl⟩; exact ⟨n, hn, rfl, hp, hd⟩
    · rintro ⟨n, hn, rfl, hp, hd⟩; exact ⟨n, ⟨hn, hp, hd⟩, rfl⟩

/-- `children` lists each child once. -/
theorem children_nodup {s : State} (inv : AllInv s) {id : Id} {l : List Id} (h : children id s = .ok l) :
    l.Nodup := by
  unfold children at h
  split at h
  · cases h
  · cases h
    have hu : (s.nodes.map (·.id)).Nodup := inv.nodeIds
    exact ((List.mergeSort_perm _ _).map _).nodup_iff.2 ((List.filter_sublist).map _ |>.nodup hu)

/-- The order of `versions` and `list_signatures`: by time, then by ID. -/
def OldestFirst (t₁ i₁ t₂ i₂ : Nat) : Prop := t₁ < t₂ ∨ (t₁ = t₂ ∧ i₁ ≤ i₂)

/-- The comparison both listings sort with is an order of all items: transitive and total. -/
private theorem byTime_trans {α : Type} (t i : α → Nat) (a b c : α) :
    (t a < t b || (t a == t b && i a ≤ i b)) = true → (t b < t c || (t b == t c && i b ≤ i c)) = true →
      (t a < t c || (t a == t c && i a ≤ i c)) = true := by
  simp only [Bool.or_eq_true, decide_eq_true_eq, Bool.and_eq_true, beq_iff_eq]; omega

private theorem byTime_total {α : Type} (t i : α → Nat) (a b : α) :
    ((t a < t b || (t a == t b && i a ≤ i b)) || (t b < t a || (t b == t a && i b ≤ i a))) = true := by
  simp only [Bool.or_eq_true, decide_eq_true_eq, Bool.and_eq_true, beq_iff_eq]; omega

/-- `versions` lists the file's versions, those in the trash too, each once,
oldest first and then by ID. -/
theorem versionList_spec {s : State} (inv : AllInv s) {id : Id} {l : List Id} (h : versionList id s = .ok l) :
    ∃ vs : List Version, l = vs.map (·.id) ∧ vs.Perm (s.versionsOf id) ∧ l.Nodup ∧
      vs.Pairwise fun a b => OldestFirst a.createdAt a.id b.createdAt b.id := by
  unfold versionList at h
  split at h
  · cases h
  · split at h
    · cases h
    · cases h
      refine ⟨_, rfl, List.mergeSort_perm _ _, ?_, ?_⟩
      · have hv : (s.versions.map (·.id)).Nodup := inv.version.versionIds
        exact ((List.mergeSort_perm _ _).map _).nodup_iff.2 ((List.filter_sublist).map _ |>.nodup hv)
      · refine (List.pairwise_mergeSort (byTime_trans Version.createdAt Version.id)
          (byTime_total Version.createdAt Version.id) _).imp fun h => ?_
        simp only [Bool.or_eq_true, decide_eq_true_eq, Bool.and_eq_true, beq_iff_eq] at h
        unfold OldestFirst; omega

/-- `list_signatures` lists every signature once, oldest first and then by ID. -/
theorem signatureList_spec {s : State} (inv : AllInv s) :
    ∃ gs : List Signature, signatureList s = gs.map (·.id) ∧ gs.Perm s.signatures ∧ (signatureList s).Nodup ∧
      gs.Pairwise fun a b => OldestFirst a.createdAt a.id b.createdAt b.id := by
  refine ⟨_, rfl, List.mergeSort_perm _ _, ((List.mergeSort_perm _ _).map _).nodup_iff.2 inv.sig.ids, ?_⟩
  refine (List.pairwise_mergeSort (byTime_trans Signature.createdAt Signature.id)
    (byTime_total Signature.createdAt Signature.id) _).imp fun h => ?_
  simp only [Bool.or_eq_true, decide_eq_true_eq, Bool.and_eq_true, beq_iff_eq] at h
  unfold OldestFirst; omega

/-! ### Paths -/

theorem splitAt_ne_nil (sep : Char) (l : List Char) : splitAt sep l ≠ [] := by
  cases l with
  | nil => simp [splitAt]
  | cons c cs => simp only [splitAt]; split <;> simp

/-- Splitting a run without separators in front of more text. -/
theorem splitAt_append {sep : Char} {w : List Char} (hw : sep ∉ w) (rest : List Char) :
    splitAt sep (w ++ rest) = (w ++ (splitAt sep rest).headD []) :: (splitAt sep rest).tail := by
  induction w with
  | nil =>
    cases h : splitAt sep rest with
    | nil => exact absurd h (splitAt_ne_nil sep rest)
    | cons r rs => simpa using h
  | cons c cs ih =>
    have hc : c ≠ sep := fun h => hw (h ▸ List.mem_cons_self)
    have hcs : sep ∉ cs := fun h => hw (List.mem_cons_of_mem _ h)
    simp only [List.cons_append, splitAt, hc, ite_false, ih hcs, List.headD_cons, List.tail_cons]

/-- Joining runs without separators and splitting again gives the runs back. -/
theorem splitAt_intercalate {sep : Char} : ∀ {ws : List (List Char)}, ws ≠ [] → (∀ w ∈ ws, sep ∉ w) →
    splitAt sep ([sep].intercalate ws) = ws
  | [], h, _ => absurd rfl h
  | [w], _, hw => by
    rw [List.intercalate_singleton, ← List.append_nil w, splitAt_append (hw w List.mem_cons_self)]
    simp [splitAt]
  | w :: w' :: rest, _, hw => by
    rw [List.intercalate_cons_cons, List.append_assoc, splitAt_append (hw w List.mem_cons_self)]
    have ih := splitAt_intercalate (ws := w' :: rest) (List.cons_ne_nil _ _)
      (fun x hx => hw x (List.mem_cons_of_mem _ hx))
    simp [splitAt, ih]

/-- A valid name is not empty and holds no `/`. -/
theorem validName_toList {name : String} (h : validName name = true) : name.toList ≠ [] ∧ '/' ∉ name.toList := by
  simp only [validName, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true, validNameChar] at h
  have h1 := h.1.1.1.1
  have h5 := h.2
  refine ⟨fun he => ?_, fun hm => ?_⟩
  · have : name = "" := by rw [← String.ofList_toList (s := name), he]
    subst this; simp at h1
  · have := h5 '/' hm
    simp at this

/-- The names of a path joined from valid names are those names. -/
theorem pathNames_intercalate {names : List String} (h : ∀ n ∈ names, validName n = true) :
    pathNames ("/".intercalate names) = names := by
  unfold pathNames
  rw [String.toList_intercalate]
  cases names with
  | nil => simp [splitAt]
  | cons n ns =>
    have hall : ∀ w ∈ (n :: ns).map String.toList, '/' ∉ w := by
      intro w hw
      obtain ⟨x, hx, rfl⟩ := List.mem_map.1 hw
      exact (validName_toList (h x hx)).2
    have : "/".toList = ['/'] := rfl
    rw [this, splitAt_intercalate (by simp) hall, List.filter_eq_self.2]
    · simp [List.map_map, Function.comp_def, String.ofList_toList]
    · intro w hw
      obtain ⟨x, hx, rfl⟩ := List.mem_map.1 hw
      simpa [List.isEmpty_iff] using (validName_toList (h x hx)).1

section
variable {s : State} (inv : TreeInv s)
include inv

/-- In a valid tree a node's ancestors are its parent and the parent's ancestors. -/
theorem TreeInv.ancestors_of_parent {y p : Id} (h : s.parentOf? y = some p) :
    s.ancestors y = p :: s.ancestors p := by
  obtain ⟨root, hroot, -, -⟩ := inv.root_mem
  unfold State.ancestors
  obtain ⟨L, hL⟩ : ∃ L, s.nodes.length = L + 1 := ⟨s.nodes.length - 1, by
    have := List.length_pos_of_mem hroot; omega⟩
  rw [hL, ancestorsAux_succ, h]
  have hs := inv.ancestorsAux_short (L + 1) y
  rw [hL, ancestorsAux_succ, h, List.length_cons] at hs
  rw [ancestorsAux_stable (k := L) (by omega) (L + 1) (by omega)]

/-- A node without a parent, such as the root, has no ancestors. -/
theorem ancestors_of_none {y : Id} (h : s.parentOf? y = none) : s.ancestors y = [] := by
  obtain ⟨root, hroot, -, -⟩ := inv.root_mem
  unfold State.ancestors
  obtain ⟨L, hL⟩ : ∃ L, s.nodes.length = L + 1 := ⟨s.nodes.length - 1, by
    have := List.length_pos_of_mem hroot; omega⟩
  rw [hL, ancestorsAux_succ, h]

end

/-- The named nodes from `id` up to the root, nearest first: what `pathOf`
joins. -/
def pathChain (s : State) (id : Id) : List Node :=
  ((id :: s.ancestors id).filterMap s.find?).filter (·.kind != .root)

theorem pathOf_eq (s : State) (id : Id) : pathOf id s = match s.find? id with
    | none => .error .notFound
    | some _ => if !s.unlocked && (pathChain s id).any (·.nameSealed) then .error .locked
      else .ok ("/".intercalate ((pathChain s id).reverse.map (·.name))) := rfl

/-- The step of `nodeAt` finds a node by its name among the live children of
its parent: names are unique there. -/
theorem nodeAtStep_live {s : State} (inv : TreeInv s) {n : Node} (hn : n ∈ s.nodes) {p : Id}
    (hp : n.parent = some p) (hd : n.deletedAt = none) (hr : (!n.nameSealed || s.unlocked) = true) :
    nodeAtStep s p n.name = .ok n.id := by
  unfold nodeAtStep
  dsimp only
  split
  next m hf =>
    have hm := List.mem_of_find?_eq_some hf
    have hpm := List.find?_some hf
    simp only [List.mem_filter, Bool.and_eq_true, beq_iff_eq, Option.isNone_iff_eq_none] at hm hpm
    rw [inv.names m hm.1 n hn hm.2.2 hd (by simp [hm.2.1]) (by rw [hm.2.1, hp]) hpm.1]
  next hf =>
    exfalso
    rw [List.find?_eq_none] at hf
    exact hf n (List.mem_filter.2 ⟨hn, by simp [hp, hd]⟩) (by simp [hr])

/-- The heart of the round trip: following the names of a node's chain from
the root by `nodeAt`'s step ends at the node, if no node on the way is
soft-deleted and each name can be read. -/
theorem foldl_pathChain {s : State} (inv : TreeInv s) : ∀ (k : Nat) (n : Node), n ∈ s.nodes →
    (∃ r : Id → Nat, (∀ m ∈ s.nodes, ∀ p, m.parent = some p → r p < r m.id) ∧ r n.id = k) →
    s.inTrash n.id = false → (∀ c ∈ pathChain s n.id, (!c.nameSealed || s.unlocked) = true) →
    ((pathChain s n.id).reverse.map (·.name)).foldlM (init := rootId) (nodeAtStep s) = .ok n.id := by
  intro k
  induction k using Nat.strongRecOn with
  | _ k ih =>
    intro n hn ⟨r, hr, hk⟩ htrash hread
    have hfind := find?_of_mem inv.ids hn
    have hdel : n.deletedAt = none := by
      unfold State.inTrash at htrash
      simp only [List.any_cons, hfind, Bool.or_eq_false_iff] at htrash
      cases hd : n.deletedAt with
      | none => rfl
      | some _ => simp [hd] at htrash
    by_cases hroot : n.kind = .root
    · have hid := inv.root_id hn hroot
      have hpo : s.parentOf? n.id = none := by
        simp [State.parentOf?, hfind, (inv.rootShape n hn hroot).1]
      have hnil : pathChain s n.id = [] := by simp [pathChain, ancestors_of_none inv hpo, hfind, hroot]
      rw [hnil, hid]; rfl
    · obtain ⟨p, m, hp, hm, -⟩ := inv.parents n hn hroot
      have hpo : s.parentOf? n.id = some p := by simp [State.parentOf?, hfind, hp]
      obtain ⟨hm1, hm2⟩ := find?_mem hm
      have hanc := inv.ancestors_of_parent hpo
      have hchain : pathChain s n.id = n :: pathChain s p := by
        simp [pathChain, hanc, hfind, hroot]
      have hmtrash : s.inTrash p = false := by
        unfold State.inTrash at htrash ⊢
        rw [hanc] at htrash
        simp only [List.any_cons, Bool.or_eq_false_iff] at htrash ⊢
        exact htrash.2
      have hlt : r m.id < k := hk ▸ hm2 ▸ hr n hn p hp
      have hprev := ih (r m.id) hlt m hm1 ⟨r, hr, rfl⟩ (hm2 ▸ hmtrash)
        (fun c hc => hread c (by rw [hchain]; exact List.mem_cons_of_mem _ (hm2 ▸ hc)))
      rw [hm2] at hprev
      rw [hchain, List.reverse_cons, List.map_append, List.foldlM_append, hprev]
      have hstep := nodeAtStep_live inv hn hp hdel (hread n (by rw [hchain]; exact List.mem_cons_self))
      simp only [List.map_cons, List.map_nil, List.foldlM_cons, List.foldlM_nil, bind_pure]
      exact hstep

/-- `node_at` finds every node outside the trash at the path that `path_of`
gives it. -/
theorem nodeAt_pathOf {s : State} (inv : AllInv s) {id : Id} {path : String} (hp : pathOf id s = .ok path)
    (ht : s.inTrash id = false) : nodeAt path s = .ok id := by
  rw [pathOf_eq] at hp
  cases hf : s.find? id with
  | none => rw [hf] at hp; cases hp
  | some n =>
    rw [hf] at hp
    simp only at hp
    split at hp
    · cases hp
    · rename_i hlock
      cases hp
      obtain ⟨hn, rfl⟩ := find?_mem hf
      have hread : ∀ c ∈ pathChain s n.id, (!c.nameSealed || s.unlocked) = true := by
        intro c hc
        simp only [Bool.and_eq_false_iff, Bool.not_eq_false', List.any_eq_false,
          Bool.not_eq_true] at hlock
        cases hu : s.unlocked <;> simp_all
      have hvalid : ∀ x ∈ (pathChain s n.id).reverse.map (·.name), validName x = true := by
        intro x hx
        obtain ⟨c, hc, rfl⟩ := List.mem_map.1 hx
        have hc' := List.mem_reverse.1 hc
        simp only [pathChain, List.mem_filter, List.mem_filterMap, bne_iff_ne, ne_eq] at hc'
        obtain ⟨⟨a, -, ha⟩, hk⟩ := hc'
        exact inv.tree.valid c (find?_mem ha).1 hk
      unfold nodeAt
      rw [pathNames_intercalate hvalid]
      obtain ⟨r, hr⟩ := inv.tree.ranked
      exact foldl_pathChain inv.tree _ n hn ⟨r, hr, rfl⟩ ht hread

end Amqhora
