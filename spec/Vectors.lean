/-
Generates the conformance tests from the model.

  lake exe vectors <output directory> [--spec <SPECIFICATION.md>]

Writes one JSON file per slice (`tree.json`, `content.json`, …): hand-written
scenarios plus pseudo-random operation sequences. For every step the model
decides the expected result; after every step the generator checks all
invariants (`State.wellFormed`) and fails if one is broken, so generating the
tests also tests the model. With `--spec` it also writes the check-order table
into SPECIFICATION 3.3. It writes nothing unless every slice and the check
order pass (`Coverage.report`).

The parts live in `Vectors/`: `Json` (UUIDs, `opJson`, `stateJson`),
`Harness` (running steps, coverage of the check order), `Random` (the
generator and `weighted`), `Crypto` (vectors of the primitives), and one file
of scenarios per slice, each importing the one before.
`ExchangeVectors.lean` and `OpenVectors.lean` write `exchange.json` and
`open.json` (opening damaged files, whose expected results come from
SPECIFICATION 5, not from the model); `WriteGuardVectors.lean` writes
`write_guard.json` (the statements of a write's callback, from SPECIFICATION
5.6).
-/
import Vectors.Merge
import Vectors.Crypto
import ExchangeVectors
import OpenVectors
import WriteGuardVectors

open Lean (Json ToJson toJson)
open Amqhora

def main (args : List String) : IO UInt32 := do
  let dir := args.headD "../conformance"
  let mut coverage : Coverage := {}
  unless hmacOk do
    IO.eprintln "HMAC-SHA-256 or HKDF does not match its test vectors"
    return 1
  unless sha256Ok do
    IO.eprintln "SHA-256 does not match its test vectors"
    return 1
  if let .error msg := mergeSelfCheck then
    IO.eprintln msg
    return 1
  let randomSteps := 40
  -- every other random case, by seed, has tiny chunks
  let chunk (seed : Nat) := if seed % 2 == 0 then 4 else defaultChunkSize
  let random (n seed : Nat) (run : String → Nat → Except String CaseResult) :=
    (List.range n).map fun i => (run s!"random {i + 1}" (seed + i), randomSteps)
  let slices : List Slice := [
    { name := "tree", codes := treeCodes, runs :=
        scenarios.map (fun (name, ops) => (runCase name ops, ops.length)) ++
        random 200 0 (runRandomCase · · randomSteps randomOp) ++
        (List.range 50).map fun i =>
          (runRandomCase s!"random move_as {i + 1}" (900 + i) randomSteps randomMoveAsOp, randomSteps) },
    { name := "content", codes := contentCodes, runs :=
        contentScenarios.map (fun (name, chunk, ops) => (runCase name ops chunk, ops.length)) ++
        random 200 1000 (fun n seed => runRandomCase n seed randomSteps randomContentOp (chunk seed)) ++
        rangeScenarios.map (fun (name, chunk, steps) => (runSteps name steps chunk, steps.length)) },
    { name := "history", codes := historyCodes, runs :=
        historyScenarios.map (fun (name, ops) => (runCase name ops, ops.length)) ++
        random 200 2000 (fun n seed => runRandomCase n seed randomSteps randomHistoryOp (chunk seed)) },
    { name := "previews", codes := previewCodes, runs :=
        previewScenarios.map (fun (name, ops) => (runCase name ops, ops.length)) ++
        random 100 3000 (runRandomCase · · randomSteps randomPreviewOp) },
    { name := "signatures", codes := signatureCodes, runs :=
        signatureScenarios.map (fun (name, ops) => (runCase name ops, ops.length)) ++
        random 100 4000 (runRandomCase · · randomSteps randomSignatureOp) },
    { name := "encryption", codes := encryptionCodes, runs :=
        encryptionScenarios.map (fun (name, ops) => (runCase name ops, ops.length)) ++
        encryptionChunkScenarios.map (fun (name, chunk, ops) => (runCase name ops chunk, ops.length)) ++
        random 100 5000 (fun n seed => runRandomCase n seed randomSteps randomEncryptionOp (chunk seed)) },
    { name := "copy", codes := copyCodes, runs :=
        copyScenarios.map (fun (name, ops) => (runCase name ops, ops.length)) ++
        random 100 6000 (fun n seed => runRandomCase n seed randomSteps randomCopyOp (chunk seed)) },
    { name := "metadata", codes := metadataCodes, runs :=
        metadataScenarios.map (fun (name, steps) => (runSteps name steps, steps.length)) ++
        random 100 8000 (fun n seed => runRandomSteps n seed randomMetadataStep (chunk seed) randomSteps) },
    { name := "values", codes := valueCodes, runs :=
        valueScenarios.map (fun (name, chunk, steps) => (runSteps name steps chunk, steps.length)) ++
        (List.range 50).map fun i =>
          (runRandomValues s!"random {i + 1}" (9000 + i) (chunk i) randomSteps, randomSteps) },
    { name := "merge", codes := mergeCodes, runs :=
        (mergeScenarios ++ threeCopyScenarios).map (fun c => (runMergeCase c, c.length)) ++
        (List.range 100).map fun i =>
          (runRandomMergeCase s!"random {i + 1}" (7000 + i) (chunk (7000 + i)), 50) }]
  -- every error code is in some slice's list, or is said not to be
  let mut codesOk := true
  for e in Error.all do
    let listed := slices.any (·.codes.contains e.code)
    match noSliceCode e, listed with
    | none, false => IO.eprintln s!"no slice lists the error code {e.code}"; codesOk := false
    | some why, true => IO.eprintln s!"a slice lists the error code {e.code}, said not to ({why})"; codesOk := false
    | _, _ => pure ()
  unless codesOk do return 1
  -- run every slice and check the order of the checks before writing anything
  let mut files : List (String × String) := []
  for sl in slices do
    let some (text, c) ← sl.run | return 1
    files := files ++ [(sl.name, text)]
    match coverage.union c with
    | .ok c => coverage := c
    | .error msg => IO.eprintln msg; return 1
  unless ← coverage.report do return 1
  IO.FS.createDirAll dir
  for (name, text) in files do
    IO.FS.writeFile (dir ++ s!"/{name}.json") text
  if let [_, "--spec", path] := args then
    unless ← spliceSection path coverage.table do return 1
  unless ← ExchangeVectors.generate dir do return 1
  unless ← OpenVectors.generate dir do return 1
  unless ← WriteGuardVectors.generate dir do return 1
  writeCrypto dir
  return 0
