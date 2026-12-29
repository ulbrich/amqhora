/-
`make spec-axioms`: every theorem and definition of the model, the proofs
and the generators rests on Lean's three standard axioms at most (`propext`,
`Classical.choice`, `Quot.sound`). A `sorry` shows as the axiom `sorryAx`,
`native_decide` as an axiom of its own; either fails the check, also in a
theorem that nothing else uses, and so does an axiom the package declares.
It walks every constant of the package's modules, so no list of theorems
needs keeping.
-/
import Lean
import Amqhora
import Vectors

open Lean Elab Command

/-- The axioms a proof may use. -/
def allowedAxioms : List Name := [``propext, ``Classical.choice, ``Quot.sound]

/-- Whether `m` is a module of this package. -/
def ownModule (m : Name) : Bool :=
  [`Amqhora, `Vectors, `ExchangeVectors, `OpenVectors, `WriteGuardVectors].any (·.isPrefixOf m)

/-- The axioms below `c`, with `seen` shared between the calls so that each
constant is visited once. -/
partial def axiomsOf (env : Environment) (c : Name) :
    StateM (Std.HashMap Name (Array Name)) (Array Name) := do
  if let some r := (← get)[c]? then return r
  modify (·.insert c #[]) -- a cycle through a definition adds nothing
  let r ← match env.find? c with
    | some (ConstantInfo.axiomInfo _) => pure #[c]
    | some info =>
      -- a theorem's proof too, which `value?` leaves out
      let deps := info.type.getUsedConstants ++ ((info.value? (allowOpaque := true)).map (·.getUsedConstants)).getD #[]
      let mut acc : Array Name := #[]
      for d in deps do
        for a in ← axiomsOf env d do
          unless acc.contains a do acc := acc.push a
      pure acc
    | none => pure #[]
  modify (·.insert c r)
  return r

run_cmd do
  let env ← getEnv
  let mut theorems := 0
  let mut constants : Array Name := #[]
  for (c, info) in env.constants.map₁.toList do
    if let some idx := env.getModuleIdxFor? c then
      if ownModule env.header.moduleNames[idx.toNat]! then
        constants := constants.push c
        if let .thmInfo _ := info then theorems := theorems + 1
  let mut bad : Array String := #[]
  let mut cache : Std.HashMap Name (Array Name) := {}
  for t in constants do
    let (axs, cache') := (axiomsOf env t).run cache
    cache := cache'
    let wrong := axs.filter (!allowedAxioms.contains ·)
    unless wrong.isEmpty do bad := bad.push s!"{t}: {wrong.toList}"
  if bad.isEmpty then
    logInfo m!"{constants.size} constants, {theorems} of them theorems, each resting on {allowedAxioms} at most"
  else
    throwError m!"constants that rest on other axioms:\n{"\n".intercalate bad.toList}"
