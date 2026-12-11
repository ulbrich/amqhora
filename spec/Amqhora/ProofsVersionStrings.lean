/-
Amqhora specification: proofs that version strings are unique per file.

`VStrInv` states that the strings a file has used, by its versions and its
hard-deleted versions (`State.usedVersions`), are all different. A new
version's string is never one of them (`nextVersion_fresh`): incrementing the
last number is checked against them, and a new branch `p.b.1` takes a `b`
that no used string starts with as `p.b.`. Such a `b` is among the first
`used.length + 1` numbers, since a string starts with `p.b.` for at most one
`b` (`branch_unique`), so the fallback of `nextVersion`'s `getD` never
applies (`free_branch_exists`). Every operation keeps the invariant
(`op_vstrInv`), so every container has it (`reachable_versionStrings_unique`).

Not proven here: that version strings are valid, at most 255 bytes, have an
odd number of parts and descend from their parent's.
-/
import Amqhora.ProofsEncryption

namespace Amqhora

/-! ### Strings -/

theorem dot_split : ∀ {d1 d2 t1 t2 : List Char}, '.' ∉ d1 → '.' ∉ d2 → d1 ++ '.' :: t1 = d2 ++ '.' :: t2 →
    d1 = d2
  | [], [], _, _, _, _, _ => rfl
  | [], c :: d2, _, _, _, h2, h => by
    simp only [List.nil_append, List.cons_append, List.cons.injEq] at h
    exact absurd (List.mem_cons.2 (.inl h.1)) h2
  | a :: d1, [], _, _, h1, _, h => by
    simp only [List.nil_append, List.cons_append, List.cons.injEq] at h
    exact absurd (List.mem_cons.2 (.inl h.1.symm)) h1
  | a :: d1, c :: d2, _, _, h1, h2, h => by
    simp only [List.cons_append, List.cons.injEq] at h
    rw [h.1, dot_split (fun hm => h1 (List.mem_cons_of_mem _ hm)) (fun hm => h2 (List.mem_cons_of_mem _ hm)) h.2]

theorem dot_not_mem_toString (b : Nat) : '.' ∉ (toString b).toList := by
  rw [Nat.toString_eq_ofList_toDigits, String.toList_ofList]
  intro h
  have := Nat.isDigit_of_mem_toDigits (by decide) (by decide) h
  revert this; decide

theorem toString_toList_inj {b1 b2 : Nat} (h : (toString b1).toList = (toString b2).toList) : b1 = b2 := by
  rw [Nat.toString_eq_ofList_toDigits, Nat.toString_eq_ofList_toDigits, String.toList_ofList,
    String.toList_ofList] at h
  rw [← Nat.ofDigitChars_ten_toDigits (n := b1), ← Nat.ofDigitChars_ten_toDigits (n := b2), h]

/-- A string starts with `q.b.` for at most one number `b`. -/
theorem branch_unique {q u : String} {b1 b2 : Nat}
    (h1 : u.startsWith (q ++ "." ++ toString b1 ++ ".") = true)
    (h2 : u.startsWith (q ++ "." ++ toString b2 ++ ".") = true) : b1 = b2 := by
  rw [String.startsWith_string_iff] at h1 h2
  obtain ⟨t1, ht1⟩ := h1
  obtain ⟨t2, ht2⟩ := h2
  have hdot : ".".toList = ['.'] := by decide
  simp only [String.toList_append, hdot, List.append_assoc, List.singleton_append] at ht1 ht2
  have := ht1.trans ht2.symm
  simp only [List.append_cancel_left_eq, List.cons_append, List.cons.injEq, true_and] at this
  exact toString_toList_inj (dot_split (dot_not_mem_toString b1) (dot_not_mem_toString b2) this)

/-- The pigeonhole behind `nextVersion`: among `1 … used.length + 1` some `b`
is free. -/
theorem free_branch_exists (used : List String) (q : String) :
    (((List.range (used.length + 1)).map (· + 1)).find? fun b =>
      used.all fun u => !(u.startsWith (q ++ "." ++ toString b ++ "."))).isSome = true := by
  classical
  rw [List.find?_isSome]
  apply Classical.byContradiction
  intro hno
  have hb : ∀ b ∈ (List.range (used.length + 1)).map (· + 1),
      ∃ u ∈ used, u.startsWith (q ++ "." ++ toString b ++ ".") = true := by
    intro b hbL
    apply Classical.byContradiction
    intro hc
    apply hno
    refine ⟨b, hbL, List.all_eq_true.2 fun u hu => ?_⟩
    cases hs : u.startsWith (q ++ "." ++ toString b ++ ".")
    · rfl
    · exact absurd ⟨u, hu, hs⟩ hc
  let g : String → Option Nat := fun u =>
    if h : ∃ b, u.startsWith (q ++ "." ++ toString b ++ ".") = true then some (Classical.choose h) else none
  have hg : ∀ u b, u.startsWith (q ++ "." ++ toString b ++ ".") = true → g u = some b := by
    intro u b hub
    have h : ∃ b, u.startsWith (q ++ "." ++ toString b ++ ".") = true := ⟨b, hub⟩
    simp only [g, h, ↓reduceDIte, Option.some.injEq]
    exact branch_unique (Classical.choose_spec h) hub
  have hsub : (List.range (used.length + 1)).map (· + 1) ⊆ used.filterMap g := by
    intro b hbL
    obtain ⟨u, hu, hs⟩ := hb b hbL
    exact List.mem_filterMap.2 ⟨u, hu, hg u b hs⟩
  have hnd : ((List.range (used.length + 1)).map (· + 1)).Nodup :=
    List.nodup_iff_pairwise_ne.2 (List.pairwise_map.2
      ((List.nodup_iff_pairwise_ne.1 List.nodup_range).imp fun h e => h (by omega)))
  have h1 := hnd.length_le_of_subset hsub
  have h2 := List.length_filterMap_le g used
  simp only [List.length_map, List.length_range] at h1
  omega

/-- The string of a new child of `p` is one the file never used. -/
theorem nextVersion_fresh (s : State) (file : Id) (p : Version) :
    nextVersion s file (some p) ∉ s.usedVersions file := by
  simp only [nextVersion]
  split
  · rename_i hc
    simp only [Bool.and_eq_true, Bool.not_eq_true'] at hc
    intro hm
    have := List.contains_iff_mem.2 hm
    rw [hc.2] at this; cases this
  · obtain ⟨b, hb⟩ := Option.isSome_iff_exists.1 (free_branch_exists (s.usedVersions file) p.version)
    rw [hb, Option.getD_some]
    intro hm
    have hfree := List.find?_some hb
    simp only [List.all_eq_true] at hfree
    have := hfree _ hm
    have hst : (p.version ++ "." ++ toString b ++ ".1").startsWith (p.version ++ "." ++ toString b ++ ".") = true := by
      have : p.version ++ "." ++ toString b ++ ".1" = (p.version ++ "." ++ toString b ++ ".") ++ "1" := by
        rw [String.append_assoc (s₁ := p.version ++ "." ++ toString b)]; rfl
      rw [this]; simp
    rw [hst] at this; cases this

/-! ### The invariant -/

/-- The strings each file has used are all different; a hard-deleted
version's file exists or was hard-deleted; a file without a head has no
hard-deleted versions (so its first version can be `1`). -/
structure VStrInv (s : State) : Prop where
  unique : ∀ f, (s.usedVersions f).Nodup
  tombNodes : ∀ t ∈ s.versionTombstones, (∃ n ∈ s.nodes, n.id = t.node) ∨ t.node ∈ s.tombstones
  noHead : ∀ n ∈ s.nodes, n.head = none → ∀ t ∈ s.versionTombstones, t.node ≠ n.id

/-! ### Lists of strings -/

theorem perm_split {α β} (l : List α) (p : α → Bool) (h : α → β) (T : List β) :
    ((l.filter p).map h ++ (T ++ (l.filter (fun a => !p a)).map h)).Perm (l.map h ++ T) := by
  refine (List.Perm.append_left _ List.perm_append_comm).trans ?_
  rw [← List.append_assoc]
  refine List.Perm.append_right _ ?_
  rw [← List.map_append]
  exact (List.filter_append_perm p l).map h

theorem filter_map_version (p : Version → Bool) (g : Version → Version)
    (hg : ∀ v, (g v).node = v.node ∧ (g v).version = v.version) (f : Id) :
    ∀ l : List Version, (((l.filter p).map g).filter (·.node == f)).map (·.version) =
      ((l.filter (·.node == f)).filter p).map (·.version)
  | [] => rfl
  | a :: l => by
    have ih := filter_map_version p g hg f l
    by_cases hp : p a = true <;> by_cases hn : a.node = f <;>
      simp [hp, hn, (hg a).1, (hg a).2, ih]

theorem filter_tombstone_version (q : Version → Bool) (f : Id) :
    ∀ l : List Version, (((l.filter q).map Version.tombstone).filter (·.node == f)).map (·.version) =
      ((l.filter (·.node == f)).filter q).map (·.version)
  | [] => rfl
  | a :: l => by
    have ih := filter_tombstone_version q f l
    by_cases hp : q a = true <;> by_cases hn : a.node = f <;>
      simp [hp, hn, Version.tombstone, ih]

/-- Moving some versions to the tombstones keeps each file's strings. -/
theorem used_perm {s s' : State} (p : Version → Bool) (g : Version → Version)
    (hg : ∀ v, (g v).node = v.node ∧ (g v).version = v.version)
    (hv : s'.versions = (s.versions.filter p).map g)
    (ht : s'.versionTombstones = s.versionTombstones ++ (s.versions.filter (fun v => !p v)).map Version.tombstone)
    (f : Id) : (s'.usedVersions f).Perm (s.usedVersions f) := by
  simp only [State.usedVersions, State.versionsOf, hv, ht, List.filter_append, List.map_append,
    filter_map_version p g hg f, filter_tombstone_version (fun v => !p v) f]
  exact perm_split _ p _ _

theorem used_eq_of_map {s s' : State} (g : Version → Version)
    (hg : ∀ v, (g v).node = v.node ∧ (g v).version = v.version)
    (hv : s'.versions = s.versions.map g) (ht : s'.versionTombstones = s.versionTombstones) (f : Id) :
    s'.usedVersions f = s.usedVersions f := by
  have : ∀ l : List Version, ((l.map g).filter (·.node == f)).map (·.version) =
      (l.filter (·.node == f)).map (·.version) := by
    intro l
    induction l with
    | nil => rfl
    | cons a l ih => by_cases hn : a.node = f <;> simp [hn, (hg a).1, (hg a).2, ih]
  simp only [State.usedVersions, State.versionsOf, hv, ht, this]

/-! ### Shapes of change -/

theorem VStrInv.map {s s' : State} (vi : VStrInv s) (f : Node → Node) (g : Version → Version)
    (hn : s'.nodes = s.nodes.map f) (hf : ∀ n, (f n).id = n.id ∧ ((f n).head = none → n.head = none))
    (hv : s'.versions = s.versions.map g) (hg : ∀ v, (g v).node = v.node ∧ (g v).version = v.version)
    (ht : s'.tombstones = s.tombstones) (hvt : s'.versionTombstones = s.versionTombstones) : VStrInv s' := by
  refine ⟨fun f' => by rw [used_eq_of_map g hg hv hvt]; exact vi.unique f', ?_, ?_⟩
  · intro t htm
    rw [hvt] at htm
    rcases vi.tombNodes t htm with ⟨n, hn', e⟩ | h
    · exact .inl ⟨f n, by rw [hn]; exact List.mem_map_of_mem hn', (hf n).1.trans e⟩
    · exact .inr (ht ▸ h)
  · intro n' hn' hh t htm
    rw [hn] at hn'
    obtain ⟨n, hnm, rfl⟩ := List.mem_map.1 hn'
    rw [hvt] at htm
    rw [(hf n).1]
    exact vi.noHead n hnm ((hf n).2 hh) t htm

theorem VStrInv.modify {s : State} (vi : VStrInv s) (x : Id) (g : Node → Node)
    (hg : ∀ n, (g n).id = n.id ∧ ((g n).head = none → n.head = none)) : VStrInv (s.modify x g) := by
  refine vi.map _ id rfl ?_ (by simp [State.modify]) (fun _ => ⟨rfl, rfl⟩) rfl rfl
  intro n; split
  · exact hg n
  · exact ⟨rfl, id⟩

theorem VStrInv.of_same {s s' : State} (vi : VStrInv s) (h : SameTree s s') : VStrInv s' :=
  vi.map id id (by rw [h.1, List.map_id]) (fun _ => ⟨rfl, id⟩) (by rw [h.2.1, List.map_id])
    (fun _ => ⟨rfl, rfl⟩) h.2.2.1 h.2.2.2

theorem VStrInv.removeVersions {s : State} (vi : VStrInv s) (vinv : VersionInv s) (ids : List Id) :
    VStrInv (s.removeVersions ids) := by
  refine ⟨fun f => ?_, ?_, ?_⟩
  · refine ((used_perm (s' := s.removeVersions ids) (fun v => !ids.contains v.id)
      (fun v => { v with parent := s.survivingParent ids s.versions.length v.parent }) (fun _ => ⟨rfl, rfl⟩) rfl
      (by simp only [State.removeVersions, Bool.not_not]) f).nodup_iff).2 (vi.unique f)
  · intro t ht
    simp only [State.removeVersions, List.mem_append, List.mem_map, List.mem_filter] at ht
    rcases ht with ht | ⟨v, ⟨hv, -⟩, rfl⟩
    · exact vi.tombNodes t ht
    · obtain ⟨n, hn, e, -⟩ := vinv.files v hv
      exact .inl ⟨n, hn, e⟩
  · intro n hn hh t ht
    simp only [State.removeVersions, List.mem_append, List.mem_map, List.mem_filter] at ht
    rcases ht with ht | ⟨v, ⟨hv, -⟩, rfl⟩
    · exact vi.noHead n hn hh t ht
    · exact vinv.noHead n hn hh v hv

theorem VStrInv.removeNodes {s : State} (vi : VStrInv s) (ids : List Id) : VStrInv (s.removeNodes ids) := by
  refine ⟨fun f => ?_, ?_, ?_⟩
  · refine ((used_perm (s' := s.removeNodes ids) (fun v => !ids.contains v.node) id (fun _ => ⟨rfl, rfl⟩)
      (by simp [State.removeNodes]) (by simp only [State.removeNodes, Bool.not_not]) f).nodup_iff).2 (vi.unique f)
  · intro t ht
    simp only [State.removeNodes, List.mem_append, List.mem_map, List.mem_filter] at ht
    rcases ht with ht | ⟨v, ⟨-, hv⟩, rfl⟩
    · rcases vi.tombNodes t ht with ⟨n, hn, e⟩ | h
      · by_cases hc : ids.contains n.id = true
        · right; simp only [State.removeNodes, List.mem_append]; right
          rw [← e]; exact List.contains_iff_mem.1 hc
        · left; exact ⟨n, List.mem_filter.2 ⟨hn, by simpa using hc⟩, e⟩
      · right; simp only [State.removeNodes, List.mem_append]; left; exact h
    · right; simp only [State.removeNodes, List.mem_append]; right
      exact List.contains_iff_mem.1 hv
  · intro n hn hh t ht
    simp only [State.removeNodes, List.mem_filter] at hn
    simp only [State.removeNodes, List.mem_append, List.mem_map, List.mem_filter] at ht
    rcases ht with ht | ⟨v, ⟨-, hv⟩, rfl⟩
    · exact vi.noHead n hn.1 hh t ht
    · intro e
      simp only [Version.tombstone] at e
      rw [e] at hv
      simp_all

theorem VStrInv.setVersionDeleted {s : State} (vi : VStrInv s) (version : Id) (d : Option Time) :
    VStrInv (s.setVersionDeleted version d) :=
  vi.map id _ (by simp [State.setVersionDeleted]) (fun _ => ⟨rfl, id⟩) rfl
    (fun v => by constructor <;> split <;> rfl) rfl rfl

/-! ### Adding a version -/

theorem VStrInv.write {s : State} (vi : VStrInv s) (vinv : VersionInv s) {file vid : Id} {n : Node}
    (hn : s.find? file = some n) (blob : Blob) (mediaType : String) (comment createdBy : Option String)
    (now : Time) : VStrInv (Amqhora.addVersion file vid blob mediaType comment createdBy now s) := by
  obtain ⟨hnm, hnid⟩ := find?_mem hn
  -- the new string is unused
  have hfresh : nextVersion s file (((s.find? file).bind (·.head)).bind s.findVersion?) ∉ s.usedVersions file := by
    cases hp : ((s.find? file).bind (·.head)).bind s.findVersion? with
    | some p => exact nextVersion_fresh s file p
    | none =>
      have hh : n.head = none := by
        cases hh : n.head with
        | none => rfl
        | some h0 =>
          obtain ⟨-, w, hw, hwid, -, -⟩ := vinv.heads n hnm h0 hh
          rw [hn] at hp
          simp only [Option.bind_some, hh] at hp
          rw [← hwid, vinv.findVersion hw] at hp
          cases hp
      have hused : s.usedVersions file = [] := by
        simp only [State.usedVersions, State.versionsOf, List.append_eq_nil_iff, List.map_eq_nil_iff,
          List.filter_eq_nil_iff, beq_iff_eq]
        exact ⟨fun v hv e => vinv.noHead n hnm hh v hv (e.trans hnid.symm),
          fun t ht e => vi.noHead n hnm hh t ht (e.trans hnid.symm)⟩
      rw [hused]; simp
  refine ⟨fun f => ?_, ?_, ?_⟩
  · simp only [State.usedVersions, State.versionsOf, addVersion, State.modify, List.filter_append,
      List.map_append]
    by_cases hf : file = f
    · subst hf
      simp only [List.filter_cons, beq_self_eq_true, ite_true, List.filter_nil, List.map_cons, List.map_nil]
      have hu := vi.unique file
      simp only [State.usedVersions, State.versionsOf] at hu hfresh
      refine (List.perm_append_comm.append_right _).nodup_iff.2 ?_
      rw [List.append_assoc]
      simp only [List.singleton_append, List.nodup_cons, List.mem_append]
      simp only [List.mem_append] at hfresh
      exact ⟨hfresh, by simpa using hu⟩
    · simp only [List.filter_cons, List.filter_nil, List.map_nil, List.append_nil, beq_iff_eq, hf,
        ite_false]
      exact vi.unique f
  · intro t ht
    rcases vi.tombNodes t ht with ⟨k, hk, e⟩ | h
    · obtain ⟨k', hk', e'⟩ := ids_mem_of_map (s' := addVersion file vid blob mediaType comment createdBy now s)
        (modify_ids fun _ => rfl) k hk
      exact .inl ⟨k', hk', e'.trans e⟩
    · exact .inr h
  · intro k hk hh t ht
    simp only [addVersion, State.modify, List.mem_map] at hk
    obtain ⟨k0, hk0, rfl⟩ := hk
    by_cases hx : (k0.id == file) = true
    · simp [hx] at hh
    · simp only [hx, Bool.false_eq_true, ite_false] at hh ⊢
      exact vi.noHead k0 hk0 hh t ht

/-! ### New nodes -/

theorem VStrInv.createNode {kind id parent name sealed now s s'} (vi : VStrInv s)
    (h : createNode kind id parent name sealed now s = .ok s') : VStrInv s' := by
  obtain ⟨hf, ht, rfl⟩ := createNode_ok h
  refine ⟨vi.unique, ?_, ?_⟩
  · intro t htm
    rcases vi.tombNodes t htm with ⟨n, hn, e⟩ | h'
    · exact .inl ⟨n, List.mem_append_left _ hn, e⟩
    · exact .inr h'
  · intro n hn hh t htm
    rcases List.mem_append.1 hn with hn | hn
    · exact vi.noHead n hn hh t htm
    · simp only [List.mem_singleton] at hn; subst hn
      intro e
      rcases vi.tombNodes t htm with ⟨k, hk, e'⟩ | h'
      · exact find?_none hf k hk (e'.trans e)
      · rw [e] at h'
        have := List.contains_iff_mem.2 h'
        simp only [Node.new] at this
        rw [ht] at this; cases this

theorem length_le_one_of_const {l : List Id} {a : Id} (hl : l.Nodup) (h : ∀ x ∈ l, x = a) : l.length ≤ 1 := by
  match l, hl with
  | [], _ => simp
  | [_], _ => simp
  | x :: y :: rest, hl =>
    have hx := h x (by simp)
    have hy := h y (by simp)
    subst hx
    simp [hy] at hl

theorem nodup_of_length_le_one {α} {l : List α} (h : l.length ≤ 1) : l.Nodup := by
  match l, h with
  | [], _ => simp
  | [_], _ => simp

theorem VStrInv.copy {id parent name ids now s s'} (vi : VStrInv s) (vinv : VersionInv s)
    (h : copy id parent name ids now s = .ok s') : VStrInv s' := by
  obtain ⟨hvs, ht, hvt⟩ := copy_rest h
  rw [copyVersions_eq] at hvs
  obtain ⟨n, p, -, -, -, -, hfr, -, -, hs⟩ := copy_checks h
  generalize assignIds (s.copyPlan (s.nodes.length + 1) id) ids = plan at hfr hs hvs
  generalize name.getD n.name = newName at hs
  obtain ⟨hfresh, hfnd⟩ := checkFresh_ok hfr
  have hpk2 : (plan.map (·.2.1)).Nodup := hfnd.sublist (map_sublist_freshIds plan)
  have hfreshN : ∀ e ∈ plan, s.idUsed e.2.1 = false ∧ s.idBuried e.2.1 = false :=
    fun e he => hfresh _ ((map_sublist_freshIds plan).subset (List.mem_map_of_mem he))
  -- the copied versions belong to distinct new files
  have hnodes : ((plan.filterMap (copiedVersion s now)).map (·.node)).Nodup := by
    refine hpk2.sublist ?_
    rw [List.map_filterMap]
    have := filterMap_sublist_of (f := fun e => (copiedVersion s now e).map (·.node))
      (g := fun e => some e.2.1) (fun e => by
        cases hc : copiedVersion s now e with
        | none => left; rfl
        | some v =>
          right; obtain ⟨-, -, -, -, -, hn, -⟩ := copiedVersion_some hc; simp [hn]) plan
    simpa using this
  have hcv : ∀ v ∈ plan.filterMap (copiedVersion s now), ∃ e ∈ plan, v.node = e.2.1 := by
    intro v hv
    obtain ⟨e, he, hc⟩ := List.mem_filterMap.1 hv
    obtain ⟨-, -, -, -, -, hn, -⟩ := copiedVersion_some hc
    exact ⟨e, he, hn⟩
  -- a new file had no versions and no hard-deleted ones
  have hnone : ∀ e ∈ plan, s.usedVersions e.2.1 = [] := by
    intro e he
    obtain ⟨hu, hb⟩ := hfreshN e he
    have hn := (idUsed_false hu).1
    simp only [State.usedVersions, State.versionsOf, List.append_eq_nil_iff, List.map_eq_nil_iff,
      List.filter_eq_nil_iff, beq_iff_eq]
    refine ⟨fun v hv e' => ?_, fun t htm e' => ?_⟩
    · obtain ⟨k, hk, hkid, -⟩ := vinv.files v hv
      exact hn k hk (hkid.trans e')
    · rcases vi.tombNodes t htm with ⟨k, hk, e''⟩ | h'
      · exact hn k hk (e''.trans e')
      · simp only [State.idBuried, Bool.or_eq_false_iff] at hb
        rw [e'] at h'
        exact absurd h' (by simpa using hb.1)
  refine ⟨fun f => ?_, ?_, ?_⟩
  · have hsplit : s'.usedVersions f = (s.versions.filter (·.node == f)).map (·.version) ++
        ((plan.filterMap (copiedVersion s now)).filter (·.node == f)).map (·.version) ++
        (s.versionTombstones.filter (·.node == f)).map (·.version) := by
      simp only [State.usedVersions, State.versionsOf, hvs, hvt, List.filter_append, List.map_append]
    rw [hsplit]
    cases hC : (plan.filterMap (copiedVersion s now)).filter (·.node == f) with
    | nil => simpa [State.usedVersions, State.versionsOf] using vi.unique f
    | cons v rest =>
      have hvC : v ∈ (plan.filterMap (copiedVersion s now)).filter (·.node == f) := hC ▸ List.mem_cons_self ..
      have hv : v ∈ plan.filterMap (copiedVersion s now) := (List.mem_filter.1 hvC).1
      have hvf : v.node = f := beq_iff_eq.1 (List.mem_filter.1 hvC).2
      obtain ⟨e, he, hve⟩ := hcv v hv
      have hu := hnone e he
      rw [← hve, hvf] at hu
      simp only [State.usedVersions, State.versionsOf, List.append_eq_nil_iff, List.map_eq_nil_iff] at hu
      rw [hu.1, hu.2, ← hC]
      simp only [List.map_nil, List.nil_append, List.append_nil]
      refine nodup_of_length_le_one ?_
      rw [List.length_map, ← List.length_map (f := (·.node))]
      refine length_le_one_of_const (a := f) (hnodes.sublist (List.filter_sublist.map _)) ?_
      intro x hx
      obtain ⟨w, hw, rfl⟩ := List.mem_map.1 hx
      simpa using (List.mem_filter.1 hw).2
  · intro t htm
    rw [hvt] at htm
    rcases vi.tombNodes t htm with ⟨k, hk, e⟩ | h'
    · exact .inl ⟨k, by rw [hs]; exact List.mem_append_left _ hk, e⟩
    · exact .inr (ht ▸ h')
  · intro k hk hh t htm
    rw [hvt] at htm
    rw [hs] at hk
    rcases List.mem_append.1 hk with hk | hk
    · exact vi.noHead k hk hh t htm
    · have : k.id ∈ plan.map (·.2.1) := by
        rw [← copyNodes_ids id parent newName plan now]; exact List.mem_map_of_mem hk
      obtain ⟨e, he, hkid⟩ := List.mem_map.1 this
      have hu := hnone e he
      simp only [State.usedVersions, List.append_eq_nil_iff, List.map_eq_nil_iff, List.filter_eq_nil_iff,
        beq_iff_eq] at hu
      intro e'
      exact hu.2 t htm (e'.trans hkid.symm)

/-! ### Every operation, every container -/

theorem rekey_vstr {wid secret label dataKey keyId now s s'}
    (h : rekey wid secret label dataKey keyId now s = .ok s') :
    ∃ g : Version → Version, (∀ v, (g v).node = v.node ∧ (g v).version = v.version) ∧
      s'.versions = s.versions.map g ∧ s'.nodes = s.nodes ∧ s'.tombstones = s.tombstones ∧
      s'.versionTombstones = s.versionTombstones := by
  simp only [rekey, requireKey] at h
  op_cases h
  all_goals (subst h; refine ⟨_, ?_, rfl, rfl, rfl, rfl⟩; intro v; exact ⟨rfl, rfl⟩)

theorem op_vstrInv {op : Op} {s s' : State} (vinv : VersionInv s) (vi : VStrInv s) (h : op.apply s = .ok s') :
    VStrInv s' := by
  have hm : ∀ {x : Id} {g : Node → Node}, (∀ n, (g n).id = n.id ∧ (g n).head = n.head) → VStrInv (s.modify x g) :=
    fun hg => vi.modify _ _ fun n => ⟨(hg n).1, fun e => (hg n).2 ▸ e⟩
  cases op with
  | createFolder | createFile | createSealed => exact vi.createNode h
  | rename => rcases rename_checks h with rfl | ⟨_, _, _, _, _, rfl⟩; exact vi; exact hm fun _ => ⟨rfl, rfl⟩
  | move => rcases move_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, rfl⟩; exact vi; exact hm fun _ => ⟨rfl, rfl⟩
  | moveAs => rcases moveAs_checks h with rfl | ⟨_, _, _, _, _, _, _, _, _, _, rfl⟩; exact vi; exact hm fun _ => ⟨rfl, rfl⟩
  | softDelete => obtain ⟨_, _, _, rfl⟩ := softDelete_checks h; exact hm fun _ => ⟨rfl, rfl⟩
  | restore => obtain ⟨_, _, _, _, _, rfl⟩ := restore_checks h; exact hm fun _ => ⟨rfl, rfl⟩
  | setDeletable => rcases setDeletable_checks h with rfl | ⟨_, _, _, rfl⟩; exact vi; exact hm fun _ => ⟨rfl, rfl⟩
  | setWritable => rcases setWritable_checks h with rfl | ⟨_, _, _, rfl⟩; exact vi; exact hm fun _ => ⟨rfl, rfl⟩
  | setHead =>
    rcases setHead_checks h with rfl | ⟨_, _, _, rfl⟩
    · exact vi
    · exact vi.modify _ _ fun _ => ⟨rfl, fun e => by simp at e⟩
  | setKeepCopies file value now =>
    rcases setKeepCopies_shape h with rfl | rfl
    · exact vi
    · unfold prune
      exact (hm (x := file) (g := fun n => { n with keepCopies := value, changedAt := now })
        fun _ => ⟨rfl, rfl⟩).removeVersions (vinv.modify file _ fun _ => ⟨rfl, rfl, rfl⟩) _
  | write | writeSealed =>
    obtain ⟨n, blob, hn, hk, hu, hb, rfl⟩ := writeAs_shape h
    unfold prune
    exact (vi.write vinv hn blob _ _ _ _).removeVersions (vinv.addVersion hn hk hu hb blob _ _ _ _) _
  | revert =>
    obtain ⟨n, blob, mt, hn, hk, hu, hb, rfl⟩ := revert_shape h
    unfold prune
    exact (vi.write vinv hn blob _ _ _ _).removeVersions (vinv.addVersion hn hk hu hb blob _ _ _ _) _
  | createFileWithContent =>
    obtain ⟨s1, h1, h2⟩ := createFileWithContent_ok_iff.1 h
    have vi1 := vi.createNode h1
    have vinv1 := createNode_versions vinv h1
    obtain ⟨n, blob, hn, hk, hu, hb, rfl⟩ := writeAs_shape h2
    unfold prune
    exact (vi1.write vinv1 hn blob _ _ _ _).removeVersions (vinv1.addVersion hn hk hu hb blob _ _ _ _) _
  | purge => obtain ⟨-, rfl⟩ := purge_ok h; exact vi.removeNodes _
  | emptyTrash =>
    rw [emptyTrash_eq h]
    have v1 := vinv.removeNodes (s.trashedNodes.map (·.id)) fun i hi => by
      obtain ⟨m, hm, rfl⟩ := List.mem_map.1 hi
      exact ⟨m, (List.mem_filter.1 hm).1, rfl⟩
    exact (vi.removeNodes _).removeVersions v1 _
  | softDeleteVersion =>
    obtain ⟨_, _, _, _, _, _, rfl⟩ := softDeleteVersion_shape h
    exact vi.setVersionDeleted _ _
  | restoreVersion => rw [restoreVersion_shape h]; exact vi.setVersionDeleted _ _
  | setProperty => exact vi.of_same (setProperty_same h)
  | removeProperty => exact vi.of_same (removeProperty_same h)
  | setNodeProperty => exact vi.of_same (setNodeProperty_same h)
  | removeNodeProperty => exact vi.of_same (removeNodeProperty_same h)
  | registerExtension => exact vi.of_same (registerExtension_same h)
  | removeExtension => exact vi.of_same (removeExtension_same h)
  | gcBlobs => exact vi.of_same (gcBlobs_same h)
  | setPreview => exact vi.of_same (setPreview_same h)
  | useAsContainerPreview => exact vi.of_same (useAsContainerPreview_same h)
  | removePreviews => exact vi.of_same (removePreviews_same h)
  | signVersion => exact vi.of_same (signVersion_same h)
  | signContainer => exact vi.of_same (signContainer_same h)
  | verify => exact verify_ok h ▸ vi
  | addKey => exact vi.of_same (addKey_same h)
  | unlock => exact vi.of_same (unlock_same h)
  | lock => exact vi.of_same (lock_same h)
  | removeKey => exact vi.of_same (removeKey_same h)
  | rekey =>
    obtain ⟨g, hg, hv, hn, ht, hvt⟩ := rekey_vstr h
    exact vi.map id g (by rw [hn, List.map_id]) (fun _ => ⟨rfl, id⟩) hv hg ht hvt
  | sealNode =>
    obtain ⟨f, hf, hn⟩ := sealNode_nodes h
    obtain ⟨-, hv, -⟩ := sealNode_shape h
    obtain ⟨ht, hvt⟩ := sealNode_tombstones h
    refine vi.map f _ hn (fun n => ⟨(hf n).1, fun e => (hf n).2.2.2.2.2 ▸ e⟩) hv ?_ ht hvt
    intro v; constructor <;> split <;> rfl
  | copy => exact vi.copy vinv h

theorem empty_vstrInv (now : Time) (chunkSize : Nat) : VStrInv (State.empty now chunkSize) :=
  ⟨fun _ => by simp [State.empty, State.usedVersions, State.versionsOf], by simp [State.empty],
    by simp [State.empty]⟩

theorem reachable_vstrInv {s : State} (h : Reachable s) : VStrInv s := by
  induction h with
  | empty now chunkSize _ => exact empty_vstrInv now chunkSize
  | step _ hr hop ih => exact op_vstrInv (reachable_versionInv hr).2 ih hop

/-- In every container version strings are unique per file, also against the
strings of hard-deleted versions: that check of `versionsValid`. -/
theorem reachable_versionStrings_unique {s : State} (h : Reachable s) :
    s.versions.all (fun v => ((s.usedVersions v.node).filter (· == v.version)).length == 1) = true := by
  have vi := reachable_vstrInv h
  simp only [List.all_eq_true, beq_iff_eq]
  intro v hv
  have hmem : v.version ∈ s.usedVersions v.node := by
    simp only [State.usedVersions, State.versionsOf, List.mem_append, List.mem_map, List.mem_filter, beq_iff_eq]
    exact .inl ⟨v, ⟨hv, rfl⟩, rfl⟩
  refine length_eq_one_of_all_eq ((vi.unique v.node).sublist List.filter_sublist)
    (List.mem_filter.2 ⟨hmem, by simp⟩) ?_
  intro x hx
  simpa using (List.mem_filter.1 hx).2

end Amqhora
