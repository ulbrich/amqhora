/-
The copy slice (`copy.json`).
-/
import Vectors.Encryption

open Lean (Json ToJson toJson)
open Amqhora

/-! ### Copies -/

def copyAt (id parent : Id) (name : Option String) (ids : List Id) : Time → Op := .copy id parent name ids

def copyScenarios : List (String × List (Time → Op)) := [
  ("copy a file", [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "one", .write 1 102 "two" txt (some "c") (some "Jane") .likeCurrent,
    .setPreview 1 (png 1) 64, .setKeepCopies 1 (some 3), copyAt 1 0 (some "b.txt") [2, 103],
    copyAt 1 0 none [3, 104], .createFolder 4 0 "F", copyAt 1 4 none [5, 105], .setWritable 1 false,
    .setDeletable 1 false, copyAt 1 4 (some "c") [6, 106], w 6 107 "three", .createFile 7 0 "empty",
    copyAt 7 4 none [8], .softDeleteVersion 2 103, copyAt 2 4 (some "d") [9, 108]]),
  ("copy a folder", [
    .createFolder 1 0 "F", .createFolder 2 1 "G", .createFile 3 1 "x", .createFile 4 2 "y",
    .createFile 5 1 "gone", w 3 103 "x", w 4 104 "y", w 5 105 "z", .softDelete 5, .setPreview 2 (png 2) 32,
    copyAt 1 0 (some "F2") [10, 11, 12, 112, 13, 113], copyAt 1 2 none [20, 21, 22, 122, 23, 123],
    copyAt 2 2 none [30, 31, 131]]),
  ("the first failing check wins for copies", [
    .createFolder 1 0 "F", .createFile 2 1 "a", w 2 102 "a", .createFolder 3 0 "Gone", .softDelete 3,
    .createFile 4 0 "purged", purgeAt 4, copyAt 9 1 none [10], copyAt 0 1 none [10], copyAt 2 9 none [10],
    copyAt 1 2 none [10], copyAt 2 1 none [1, 110], copyAt 2 1 none [10, 10], copyAt 2 1 none [10],
    copyAt 2 1 none [4, 110], copyAt 2 1 (some "a/b") [10, 110], copyAt 3 0 (some "x") [10],
    copyAt 2 3 none [10, 110], copyAt 2 1 none [10, 110], copyAt 2 1 (some "b") [10, 110],
    copyAt 3 1 none [11]]),
  ("copies are not nested too deep", deepChain ++ [
    .createFile 300 254 "f", copyAt 300 255 none [301], copyAt 300 254 (some "g") [302],
    copyAt 254 253 (some "e") [303, 304, 305], copyAt 254 254 (some "e") ((List.range 10).map (· + 306)),
    .softDelete 255, copyAt 254 254 (some "e") ((List.range 10).map (· + 316)),
    -- only what is copied counts: what is in the trash stays behind
    copyAt 253 253 (some "e") ((List.range 10).map (· + 326)), .softDelete 254,
    copyAt 253 253 (some "e") ((List.range 10).map (· + 336))]),
  ("copies of sealed names", [
    pw 90 "pw", .createFolder 1 0 "F", sealedFile 2 1 "s", .createFile 3 0 "plain", w 3 103 "p",
    ws 2 102 "secret", lockAt, copyAt 2 0 none [10, 110], copyAt 3 1 none [11, 111],
    copyAt 3 0 (some "p2") [12, 112], unlockPw "pw", copyAt 2 0 none [13, 113],
    copyAt 1 0 (some "G") [14, 15, 115]]),
  -- each step fails two neighbouring checks and expects the first one's code
  ("the first of two failing checks wins: copies", [
    .createFolder 1 0 "F", .createFile 2 1 "a", .createFile 4 0 "purged", purgeAt 4, copyAt 0 99 none [10],
    copyAt 1 0 (some "G") [4, 4], copyAt 2 1 (some "a/b") [4]]),
  ("copies: the name before the nesting limit", deepChain ++ [
    .createFolder 300 0 "x", .createFolder 301 300 "d", copyAt 1 300 none ((List.range 300).map (· + 400))])
]

/-- A random copy: of an existing node, usually with exactly the IDs it needs. -/
def randomCopyOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  if kind < 600 then return randomContentOp s x
  let maxId := s.maxId (signatures := false) (keys := false)
  let ids := s.nodes.map (·.id)
  let folders := (s.nodes.filter (·.kind != .file)).map (·.id)
  let (r, x1) := roll x; x := x1
  let others := ids.filter (· != rootId)
  let node := if r < 30 || others.isEmpty then rootId else pick others x
  let (_, x1) := roll x; x := x1
  let parent := pick folders x
  let (r, x1) := roll x; x := x1
  let name := if r < 300 then none else some (pick (validNames ++ [""]) x)
  let plan := s.copyPlan (s.nodes.length + 1) node
  let needed := plan.length + (plan.filter (·.head.isSome)).length
  let (r, x1) := roll x; x := x1
  let fresh := (List.range needed).map (· + maxId + 1)
  let newIds :=
    if r < 60 then fresh.take (needed - 1)
    else if r < 100 then fresh.set 0 (pick ids x)
    else fresh
  return (copyAt node parent name newIds, x)

def copyCodes : List String :=
  [.notFound, .isRoot, .notAFolder, .idTaken, .hardDeleted, .invalidName, .inTrash, .nameTaken,
   .nestedTooDeep, .locked].map Error.code
