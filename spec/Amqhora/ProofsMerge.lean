/-
Amqhora specification: what a merge's result does not depend on.

SPECIFICATION section 6 says that merging `b` into `a` and `a` into `b` give
the same container. The generator checks that for every merge case by
comparing both dumps. This file proves the parts of it that hold for any
two states:

* `merge_refuses_symm`: the checks refuse both orders alike, with the same
  error code.
* `unionBy_comm`: the step that joins the rows of both copies, one per key,
  gives the same list in both orders when the choice between two rows of
  one key does not depend on their order.
* `cmpStr` is a total order on strings, so `laterString` (the version string
  that wins) and the choices by name and value are symmetric.

That the whole merged state is the same in both orders also needs the
fix-ups of steps 4 to 7 (orphans, cycles, depth, names, version strings,
heads) proven order-free, and rests on the copies sharing their history:
two rows of one key wrapping, for example, agree on all but their label
only because operations made them so. Those parts are checked only.
-/
import Amqhora.Merge

namespace Amqhora
namespace Merge

/-! ### The checks -/

/-- The checks of `merge b a` fail exactly where those of `merge a b` do, with
the same errors. -/
theorem merge_checks_symm (a b : State) :
    (merge.checks a b).map (fun c => (c.error, c.fails)) = (merge.checks b a).map (fun c => (c.error, c.fails)) := by
  simp only [merge.checks, List.map_cons, List.map_nil, List.cons.injEq, Prod.mk.injEq, true_and, and_true]
  refine ⟨bne_comm, Bool.or_comm _ _, ?_, ?_⟩
  · rw [Bool.and_comm (!a.keys.isEmpty), bne_comm]
  · rw [Bool.or_comm (!a.keys.isEmpty), Bool.or_comm a.unlocked]

private theorem runChecks_error_of_map {α β : Type} {cs ds : List Check} (f : Unit → α) (g : Unit → β)
    (h : cs.map (fun c => (c.error, c.fails)) = ds.map (fun c => (c.error, c.fails))) (e : Error) :
    runChecks cs f = .error e ↔ runChecks ds g = .error e := by
  induction cs generalizing ds with
  | nil =>
    cases ds with
    | nil => simp [runChecks]
    | cons => simp at h
  | cons c cs ih =>
    cases ds with
    | nil => simp at h
    | cons d ds =>
      simp only [List.map_cons, List.cons.injEq, Prod.mk.injEq] at h
      obtain ⟨⟨he, hf⟩, hr⟩ := h
      simp only [runChecks, hf, he]
      split
      · simp only [Except.error.injEq]
      · exact ih hr

/-- `merge a b` refuses with an error exactly when `merge b a` does. -/
theorem merge_refuses_symm (a b : State) (e : Error) : merge a b = .error e ↔ merge b a = .error e :=
  runChecks_error_of_map _ _ (merge_checks_symm a b) e

/-! ### Joining the rows of both copies -/

private theorem nodup_eraseDups : ∀ (l : List Nat), l.eraseDups.Nodup
  | [] => List.nodup_nil
  | a :: as => by
    rw [List.eraseDups_cons]
    refine List.nodup_cons.2 ⟨fun h => ?_, nodup_eraseDups _⟩
    have := List.mem_filter.1 (List.mem_eraseDups.1 h)
    simp at this
  termination_by l => l.length
  decreasing_by simp only [List.length_cons]; have := List.length_filter_le (fun b => !b == a) as; omega

/-- The keys of both lists, sorted: the same in both orders. -/
theorem unionKeys_comm (xs ys : List Nat) :
    (xs ++ ys).eraseDups.mergeSort (· ≤ ·) = (ys ++ xs).eraseDups.mergeSort (· ≤ ·) := by
  have trans : ∀ a b c : Nat, decide (a ≤ b) = true → decide (b ≤ c) = true → decide (a ≤ c) = true := by
    intro a b c h1 h2; simp at *; omega
  have total : ∀ a b : Nat, (decide (a ≤ b) || decide (b ≤ a)) = true := by intro a b; simp; omega
  apply List.Perm.eq_of_pairwise (le := fun a b => decide (a ≤ b) = true)
  · intro a b _ _ h1 h2; simp at h1 h2; omega
  · exact List.pairwise_mergeSort trans total _
  · exact List.pairwise_mergeSort trans total _
  · refine (List.mergeSort_perm _ _).trans (List.Perm.trans ?_ (List.mergeSort_perm _ _).symm)
    refine (List.perm_ext_iff_of_nodup (nodup_eraseDups _) (nodup_eraseDups _)).2 fun i => ?_
    simp only [List.mem_eraseDups, List.mem_append]
    exact Or.comm

private theorem filterMap_congr {α β : Type} {f g : α → Option β} {l : List α} (h : ∀ x, f x = g x) :
    l.filterMap f = l.filterMap g := by
  rw [show f = g from funext h]

/-- Joining the rows of two copies gives the same list in both orders,
provided the choice between two rows of one key does not depend on their
order. -/
theorem unionBy_comm {α : Type} (key : α → Id) (pick : α → α → α) (xs ys : List α)
    (hpick : ∀ x ∈ xs, ∀ y ∈ ys, key x = key y → pick x y = pick y x) :
    unionBy key pick xs ys = unionBy key pick ys xs := by
  unfold unionBy
  rw [unionKeys_comm]
  apply filterMap_congr
  intro i
  cases hx : xs.find? (key · == i) <;> cases hy : ys.find? (key · == i) <;> simp only
  rename_i x y
  have kx := List.find?_some hx
  have ky := List.find?_some hy
  simp only [beq_iff_eq] at kx ky
  exact congrArg some (hpick x (List.mem_of_find?_eq_some hx) y (List.mem_of_find?_eq_some hy) (kx.trans ky.symm))

/-! ### Comparing strings -/

theorem cmpStr_swap (x y : String) : cmpStr x y = (cmpStr y x).swap :=
  Std.OrientedCmp.eq_swap (cmp := (compare : List Nat → List Nat → Ordering))

private theorem map_toNat_inj : ∀ {l m : List Char}, l.map Char.toNat = m.map Char.toNat → l = m
  | [], [], _ => rfl
  | [], _ :: _, h => by simp at h
  | _ :: _, [], h => by simp at h
  | c :: l, d :: m, h => by
    simp only [List.map_cons, List.cons.injEq] at h
    rw [Char.toNat_inj.1 h.1, map_toNat_inj h.2]

theorem cmpStr_eq {x y : String} (h : cmpStr x y = .eq) : x = y :=
  String.ext (map_toNat_inj (Std.LawfulEqCmp.eq_of_compare (cmp := (compare : List Nat → List Nat → Ordering)) h))

/-- The version string that wins does not depend on the order of the two. -/
theorem laterString_comm (x y : String) : laterString x y = laterString y x := by
  unfold laterString
  by_cases hs : x.utf8ByteSize = y.utf8ByteSize
  · simp only [hs, bne_self_eq_false, Bool.false_eq_true, ite_false]
    cases hc : cmpStr x y with
    | lt => simp [cmpStr_swap y x, hc]
    | gt =>
      have : cmpStr y x = .lt := by rw [cmpStr_swap, hc]; rfl
      simp [this]
    | eq => simp [cmpStr_eq hc]
  · have hs' : y.utf8ByteSize ≠ x.utf8ByteSize := fun e => hs e.symm
    simp only [bne_iff_ne, ne_eq, hs, hs', not_false_eq_true, ite_true]
    by_cases h : x.utf8ByteSize > y.utf8ByteSize
    · have : ¬ y.utf8ByteSize > x.utf8ByteSize := by omega
      simp [h, this]
    · have : y.utf8ByteSize > x.utf8ByteSize := by omega
      simp [h, this]

/-- Of two values, the larger by code points: the same in both orders. -/
theorem larger_comm (x y : String) :
    (if cmpStr x y == .lt then y else x) = (if cmpStr y x == .lt then x else y) := by
  cases hc : cmpStr x y with
  | lt => simp [cmpStr_swap y x, hc]
  | gt =>
    have : cmpStr y x = .lt := by rw [cmpStr_swap, hc]; rfl
    simp [this]
  | eq => simp [cmpStr_eq hc]

end Merge
end Amqhora
