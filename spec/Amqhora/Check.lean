/-
Amqhora specification: checks as data.

Every operation is a list of named checks and an effect. The checks run in
the order of the list; the first that fails gives the operation's error and
nothing changes. When all pass, the effect gives the new state (`runChecks`).
So the order of an operation's checks is a value: the conformance generator
writes the tables of SPECIFICATION 3.3 from it and tests every pair of
neighbouring checks (spec/README.md lists the names).

A check may look at what an earlier check looked up, such as the node the
operation works on. It is written so that it cannot fail when that lookup
failed (`Option.any`): the earlier check wins anyway.
-/
import Amqhora.Basic
import Amqhora.CheckAttr

namespace Amqhora

/-- One check of an operation: its stable name (the libraries use it in
comments), the error it reports, and whether it fails. -/
structure Check where
  name : String
  error : Error
  fails : Bool
  deriving Repr

/-- The checks `cs`, each passing unless `b`: checks of something that may not be there. -/
@[checks] abbrev Check.onlyIf (b : Bool) (cs : List Check) : List Check :=
  cs.map fun c => { c with fails := b && c.fails }

/-- The first failing check's error, or else the effect. -/
def runChecks {α : Type} : List Check → (Unit → α) → Except Error α
  | [], effect => .ok (effect ())
  | c :: cs, effect => if c.fails then .error c.error else runChecks cs effect

/-- The first check that fails. -/
def firstFailure (cs : List Check) : Option Check := cs.find? (·.fails)

theorem runChecks_eq {α : Type} (cs : List Check) (effect : Unit → α) :
    runChecks cs effect = match firstFailure cs with
      | some c => .error c.error
      | none => .ok (effect ()) := by
  induction cs with
  | nil => rfl
  | cons c cs ih =>
    simp only [runChecks, firstFailure, List.find?_cons] at *
    cases c.fails <;> simp [ih]

/-- An operation succeeds exactly when no check fails, with the effect. -/
theorem runChecks_ok_iff {α : Type} {cs : List Check} {effect : Unit → α} {a : α} :
    runChecks cs effect = .ok a ↔ (∀ c ∈ cs, c.fails = false) ∧ effect () = a := by
  induction cs with
  | nil => simp [runChecks]
  | cons c cs ih =>
    simp only [runChecks, List.mem_cons, forall_eq_or_imp]
    cases c.fails <;> simp [ih]

/-- An operation fails with `e` exactly when check `i` fails with `e` and every
check before it passes. -/
theorem runChecks_error_iff {α : Type} {cs : List Check} {effect : Unit → α} {e : Error} :
    runChecks cs effect = .error e ↔
      ∃ i, ∃ h : i < cs.length, cs[i].fails = true ∧ cs[i].error = e ∧
        ∀ j (hj : j < i), cs[j].fails = false := by
  induction cs with
  | nil => simp [runChecks]
  | cons c cs ih =>
    simp only [runChecks]
    cases hc : c.fails
    · simp only [Bool.false_eq_true, ite_false, ih]
      constructor
      · rintro ⟨i, hi, h1, h2, h3⟩
        refine ⟨i + 1, by simp [hi], by simpa using h1, by simpa using h2, ?_⟩
        intro j hj
        cases j with
        | zero => simpa using hc
        | succ j => simpa using h3 j (by omega)
      · rintro ⟨i, hi, h1, h2, h3⟩
        cases i with
        | zero => simp [hc] at h1
        | succ i =>
          refine ⟨i, by simpa using hi, by simpa using h1, by simpa using h2, ?_⟩
          intro j hj
          simpa using h3 (j + 1) (by omega)
    · simp only [ite_true, Except.error.injEq]
      constructor
      · rintro rfl
        exact ⟨0, by simp, by simpa using hc, rfl, fun j hj => absurd hj (Nat.not_lt_zero j)⟩
      · rintro ⟨i, hi, h1, h2, h3⟩
        cases i with
        | zero => simpa using h2
        | succ i => simpa [hc] using h3 0 (by omega)

/-- A check that fails blocks the operation. -/
theorem runChecks_blocked {α : Type} {cs : List Check} {effect : Unit → α} {a : α} {c : Check}
    (hc : c ∈ cs) (hf : c.fails = true) : runChecks cs effect ≠ .ok a := fun h => by
  simp [(runChecks_ok_iff.1 h).1 c hc] at hf

/-- Two operations in a row are one: the checks of the first, then those of
the second on the first one's result. -/
theorem runChecks_bind {α β : Type} (cs : List Check) (e1 : Unit → α) (f : α → List Check)
    (g : α → Unit → β) :
    (runChecks cs e1).bind (fun a => runChecks (f a) (g a)) = runChecks (cs ++ f (e1 ())) (g (e1 ())) := by
  induction cs with
  | nil => rfl
  | cons c cs ih =>
    simp only [runChecks, List.cons_append]
    cases c.fails
    · simpa using ih
    · rfl

/-- The names of checks do not change what an operation does. -/
theorem runChecks_rename {α : Type} (a b : List Check) (f : String → String) (e : Unit → α) :
    runChecks (a ++ b.map fun c => { c with name := f c.name }) e = runChecks (a ++ b) e := by
  induction a with
  | nil =>
    induction b with
    | nil => rfl
    | cons c cs ih => simp only [List.nil_append, List.map_cons, runChecks] at *; rw [ih]
  | cons c cs ih => simp only [List.cons_append, runChecks]; rw [ih]

/-- Unfold a successful operation `h : runChecks cs effect = .ok s'` into one
hypothesis per check that passes (`runChecks_ok_iff`), then the effect: one
goal per path of the effect, impossible paths closed. The check lists are
tagged `checks`; the named effects that others build on, `effects`. -/
macro "op_cases" h:ident : tactic => `(tactic| (
  set_option linter.unusedSimpArgs false in
  simp only [runChecks_ok_iff, checks, List.cons_append, List.nil_append, List.map_cons, List.map_nil,
    List.forall_mem_cons, List.not_mem_nil, false_imp_iff, imp_true_iff, forall_const, and_true,
    true_and] at $h:ident
  try (obtain ⟨hc, $h:ident⟩ : _ ∧ _ := $h:ident; repeat' obtain ⟨_, hc⟩ : _ ∧ _ := hc)
  try simp only [effects] at $h:ident
  repeat' split at $h:ident
  all_goals try simp_all))

end Amqhora
