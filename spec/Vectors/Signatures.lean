/-
The signatures slice (`signatures.json`).
-/
import Vectors.Previews

open Lean (Json ToJson toJson)
open Amqhora

/-! ### Signatures -/

def verifyAt (sid : Id) : Time → Op := fun _ => .verify sid

/-- Text with every kind of character RFC 8785 treats differently. -/
def awkward : String := "say \"hi\" \\ back\x08\t\n\x0C\r \x01\x1F\x7F / é ✓ 😀"

def signatureScenarios : List (String × List (Time → Op)) := [
  ("sign a version", [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "hello", .write 1 102 "hello, world" md
      (some "Second draft") (some "Jane Doe <jane@example.com>") .likeCurrent,
    .signVersion 1 101 201 (some "Jane") (pk 0), .signVersion 1 102 202 none (pk 1), verifyAt 201,
    verifyAt 202, .signVersion 1 102 203 (some "") (pk 2), verifyAt 203, .rename 1 "b.txt",
    w 1 103 "more", verifyAt 201, verifyAt 999]),
  ("payloads are canonical JSON", [
    .createFile 1 0 "a.txt", .write 1 101 awkward txt (some awkward) (some awkward) .likeCurrent,
    .signVersion 1 101 201 (some awkward) (pk 0), .signContainer 202 (some awkward) (pk 1),
    verifyAt 201, verifyAt 202]),
  ("sign the container", [
    .createFolder 1 0 "F", .createFile 2 1 "a.txt", .createFile 3 0 "b.txt", .createFile 4 0 "empty",
    w 2 101 "a", w 3 102 "b", .signContainer 201 (some "Jane") (pk 0), verifyAt 201,
    .rename 2 "renamed.txt", .move 3 1, verifyAt 201, w 3 103 "b again", verifyAt 201,
    .signContainer 202 none (pk 0), verifyAt 202, .softDelete 1, verifyAt 202,
    .signContainer 203 none (pk 2), .restore 1 none, verifyAt 203, verifyAt 202]),
  ("signature IDs are like other IDs", [
    .createFile 1 0 "a.txt", w 1 101 "a", .signVersion 1 101 1 none (pk 0),
    .signVersion 1 101 101 none (pk 0), .signContainer 1 none (pk 0), .signVersion 1 101 201 none (pk 0),
    .signVersion 1 101 201 none (pk 0), .signContainer 201 none (pk 0), .createFile 201 0 "b.txt",
    w 1 201 "x", .createFile 2 0 "c.txt", purgeAt 2, .signContainer 2 none (pk 0)]),
  ("the first failing check wins for signatures", [
    .createFolder 1 0 "F", .createFile 2 0 "a.txt", .createFile 3 0 "b.txt", keepAll 2, w 2 101 "a",
    w 2 102 "b", w 3 103 "c", .signVersion 9 999 2 (some tooLongAuthor) (pk 0),
    .signVersion 9 999 201 (some tooLongAuthor) (pk 0), .signVersion 9 999 201 none (pk 0),
    .signVersion 1 101 201 none (pk 0), .signVersion 2 103 201 none (pk 0),
    .signVersion 2 999 201 none (pk 0), .softDeleteVersion 2 101, .signVersion 2 101 201 none (pk 0),
    .signContainer 201 (some tooLongAuthor) (pk 0), .softDelete 2, .signVersion 2 102 201 none (pk 0),
    .setWritable 3 false, .signVersion 3 103 202 none (pk 0)]),
  ("signed versions are never pruned", [
    .createFile 1 0 "a.txt", .setKeepCopies 1 (some 0), w 1 101 "one", .signVersion 1 101 201 none (pk 0),
    w 1 102 "two",
    w 1 103 "three", verifyAt 201, .setKeepCopies 1 none, .setKeepCopies 1 (some 0),
    .softDeleteVersion 1 101, verifyAt 201, emptyTrashAt, verifyAt 201, w 1 104 "four",
    .signVersion 1 104 202 none (pk 0), purgeAt 1, verifyAt 202]),
  ("scheme cms is reserved: rows another program stored", [
    .createFile 1 0 "a.txt", w 1 101 "hello", .signVersion 1 101 201 (some "Jane") .cms,
    .signContainer 202 none .cms, .signVersion 1 101 203 none (pk 0), verifyAt 201, verifyAt 202,
    verifyAt 203, verifyAt 999, w 1 102 "more", verifyAt 201, purgeAt 1, verifyAt 201, verifyAt 202]),
  -- each step fails two neighbouring checks and expects the first one's code
  ("the first of two failing checks wins: signatures", [
    .createFile 1 0 "gone", purgeAt 1, .createFolder 2 0 "F", .createFile 3 0 "a", keepAll 3, w 3 103 "one",
    w 3 104 "two", .softDeleteVersion 3 103, .createFile 4 0 "b", w 4 105 "b",
    .signVersion 3 104 1 (some tooLongAuthor) (pk 0), .signContainer 1 (some tooLongAuthor) (pk 0),
    .signVersion 2 999 201 none (pk 0), .signVersion 4 103 202 none (pk 0)])
]

/-- Random step of the signatures slice: signing and verifying, with content
and tree operations in between. -/
def randomSignatureOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  if kind < 500 then return randomHistoryOp s x
  let files := (s.nodes.filter (·.kind == .file)).map (·.id)
  let maxId := s.maxId (keys := false)
  let (r, x1) := roll x; x := x1
  let file := if r < 60 || files.isEmpty then maxId + 7 else pick files x
  let own := (s.versionsOf file).map (·.id)
  let (r, x1) := roll x; x := x1
  let version := if r < 60 || own.isEmpty then maxId + 9 else pick own x
  let (r, x1) := roll x; x := x1
  let sid :=
    if r < 60 && !s.signatures.isEmpty then pick (s.signatures.map (·.id)) x
    else if r < 100 && !own.isEmpty then pick own x
    else maxId + 1
  let (r, x1) := roll x; x := x1
  let signer := if r < 50 then some tooLongAuthor else if r < 500 then none else some "Jane"
  let (_, x1) := roll x; x := x1
  let key := pick (testKeys.map (SigKey.ed25519 <| publicKeyOf! ·.2)) x
  let (r, x1) := roll x; x := x1
  let toVerify := if r < 100 || s.signatures.isEmpty then maxId + 11 else pick (s.signatures.map (·.id)) x
  let op : Time → Op :=
    weighted kind [
      (750, .signVersion file version sid signer key),
      (100, .signContainer sid signer key)]
      (verifyAt toVerify)
  return (op, x)

def signatureCodes : List String :=
  [.notFound, .idTaken, .hardDeleted, .invalidText, .notAFile, .inTrash, .unsupportedVersion].map Error.code
