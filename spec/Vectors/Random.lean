/-
Pseudo-random sequences: the generator, choosing by weight, and random cases.
-/
import Vectors.Harness

open Lean (Json ToJson toJson)
open Amqhora

/-! ### Pseudo-random sequences -/

def nextRand (x : Nat) : Nat := (x * 6364136223846793005 + 1442695040888963407) % 2 ^ 64

def pick {α} [Inhabited α] (xs : List α) (r : Nat) : α := xs[(r / 65536) % xs.length]!

/-- Choose by weight, out of 1000: with `r` below 1000 the first choice takes
the `r` below its weight, the next one the following ones, and `last` the
rest. -/
def weighted {α} (r : Nat) : List (Nat × α) → α → α
  | [], last => last
  | (w, a) :: rest, last => if r < w then a else weighted (r - w) rest last

/-- The next pseudo-random number below 1000, and the new generator state. -/
def roll (x : Nat) : Nat × Nat :=
  let y := nextRand x
  ((y / 65536) % 1000, y)

/-- A random case: `steps` steps, each chosen from the state the previous ones left. -/
def runRandomCase (name : String) (seed steps : Nat)
    (gen : State → Nat → (Time → Op) × Nat) (chunkSize := defaultChunkSize) :
    Except String CaseResult := do
  let mut r : Run := { state := State.empty created chunkSize }
  let mut now := created
  let mut x := nextRand (seed + 1)
  for _ in [0:steps] do
    now := now + 1000
    let (op, x') := gen r.state x
    x := x'
    r ← r.step name (op now)
  return (caseJson name chunkSize r, r.errors, r.coverage)

/-- A random case of steps, after the steps of `first`, which count among `steps`. -/
def runRandomSteps (name : String) (seed : Nat) (gen : State → Nat → (Time → Step) × Nat)
    (chunkSize := defaultChunkSize) (steps : Nat := 40) (first : List (Time → Step) := []) :
    Except String CaseResult := do
  let mut r : Run := { state := State.empty created chunkSize }
  let mut now := created
  let mut x := nextRand (seed + 1)
  for step in first do
    now := now + 1000
    r ← r.runStep name (step now)
  for _ in [first.length:steps] do
    now := now + 1000
    let (step, x') := gen r.state x
    x := x'
    r ← r.runStep name (step now)
  return (caseJson name chunkSize r, r.errors, r.coverage)
