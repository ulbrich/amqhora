/-
The history slice (`history.json`): the version trash, pruning, emptying the trash.
-/
import Vectors.Content

open Lean (Json ToJson toJson)
open Amqhora

/-! ### The version trash, pruning, emptying the trash -/

def emptyTrashAt : Time → Op := fun _ => .emptyTrash
def gcBlobsAt : Time → Op := fun _ => .gcBlobs
def restoreVersionAt (file version : Id) : Time → Op := fun _ => .restoreVersion file version

/-- The largest `keep_copies` a file can store: a signed 64-bit integer. -/
def maxKeep : Nat := 2 ^ 63 - 1

def historyScenarios : List (String × List (Time → Op)) := [
  ("versions go to the trash and back", [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "one", w 1 102 "two", w 1 103 "three",
    .softDeleteVersion 1 102, .softDeleteVersion 1 102, .softDeleteVersion 1 103, .setHead 1 102,
    restoreVersionAt 1 103, restoreVersionAt 1 102, .setHead 1 102, .softDeleteVersion 1 103,
    .softDeleteVersion 1 101, .revert 1 101 104 none none .likeCurrent, restoreVersionAt 1 101]),
  ("versions are found through their file", [
    .createFolder 1 0 "F", .createFile 2 0 "a.txt", .createFile 3 0 "b.txt", w 2 101 "a",
    w 3 102 "b", .softDeleteVersion 0 101, .softDeleteVersion 1 101, .softDeleteVersion 9 101,
    .softDeleteVersion 2 102, .softDeleteVersion 2 999, restoreVersionAt 0 101,
    restoreVersionAt 1 101, restoreVersionAt 9 101, restoreVersionAt 2 102, restoreVersionAt 2 999,
    .setKeepCopies 0 none, .setKeepCopies 1 none, .setKeepCopies 9 none]),
  ("the version trash needs a writable file outside the trash", [
    .createFolder 1 0 "F", .createFile 2 1 "a.txt", keepAll 2, w 2 101 "one", w 2 102 "two",
    w 2 103 "three", .softDeleteVersion 2 101, .setWritable 2 false, .softDeleteVersion 2 102,
    .softDeleteVersion 2 103, restoreVersionAt 2 101, restoreVersionAt 2 102,
    .setKeepCopies 2 (some 0), emptyTrashAt, .setWritable 2 true, .softDelete 1,
    .softDeleteVersion 2 102, restoreVersionAt 2 101, .setKeepCopies 2 (some 0),
    .setDeletable 2 false, emptyTrashAt, .setDeletable 2 true, .restore 1 none,
    restoreVersionAt 2 101, .softDeleteVersion 2 101, emptyTrashAt, .softDeleteVersion 2 101,
    .softDeleteVersion 2 103]),
  ("emptying the trash hard-deletes versions", [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "one", w 1 102 "two", w 1 103 "three",
    .softDeleteVersion 1 102, emptyTrashAt, emptyTrashAt, .setHead 1 102, restoreVersionAt 1 102,
    w 1 102 "again", w 1 104 "four"]),
  ("version strings are never used twice", [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "one", w 1 102 "two", .setHead 1 101,
    w 1 103 "branch", .setHead 1 102, .softDeleteVersion 1 103, emptyTrashAt, .setHead 1 101,
    w 1 104 "second branch", .setHead 1 101, .softDeleteVersion 1 102, .softDeleteVersion 1 104,
    emptyTrashAt, w 1 105 "after the trash"]),
  ("emptying the trash hard-deletes nodes", [
    .createFolder 1 0 "A", .createFolder 2 1 "B", .createFile 3 2 "c.txt", .createFile 4 1 "d.txt",
    .createFolder 5 0 "E", .createFile 6 5 "keep.txt", .createFile 7 0 "f.txt", w 3 101 "c",
    w 6 102 "k", .softDelete 2, .softDelete 1, .softDelete 5, .setDeletable 6 false,
    .softDelete 7, .setDeletable 7 false, emptyTrashAt, .createFile 1 0 "again",
    .createFile 8 5 "x", emptyTrashAt,
    .setDeletable 6 true, emptyTrashAt, restoreVersionAt 7 999]),
  ("a new file keeps three copies", [
    .createFile 1 0 "a.txt", .createFolder 2 0 "F", cw 3 2 "b.txt" 301 "one",
    w 1 101 "1", w 1 102 "2", w 1 103 "3", w 1 104 "4", w 1 105 "5", w 1 106 "6",
    .setKeepCopies 1 (some defaultKeepCopies), .setHead 1 104, w 1 107 "4.1.1",
    .setKeepCopies 2 (some 0), .setKeepCopies 3 (some defaultKeepCopies)]),
  ("a file keeping no copies keeps only its branch tips", [
    .createFile 1 0 "a.txt", .setKeepCopies 1 (some 0), w 1 101 "one", w 1 102 "two", w 1 103 "three", .setHead 1 101,
    .setHead 1 103, .revert 1 101 104 none none .likeCurrent, w 1 105 "five"]),
  ("keep copies per branch", [
    .createFile 1 0 "a.txt", .setKeepCopies 1 (some 2), w 1 101 "1", w 1 102 "2", w 1 103 "3",
    w 1 104 "4", .setHead 1 102, w 1 105 "2.1.1", w 1 106 "2.1.2", .setHead 1 103,
    w 1 107 "3.1.1", .setKeepCopies 1 (some 2), .setKeepCopies 1 none, .setKeepCopies 1 (some 1),
    .setKeepCopies 1 (some 0)]),
  ("the head keeps copies too", [
    .createFile 1 0 "a.txt", .setKeepCopies 1 (some 1), w 1 101 "1", w 1 102 "2", w 1 103 "3",
    .setHead 1 102, .setKeepCopies 1 (some 0), .setHead 1 103, w 1 104 "4", .setHead 1 103]),
  ("pruning skips versions in the trash", [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "1", w 1 102 "2", w 1 103 "3", w 1 104 "4",
    .softDeleteVersion 1 103, .setKeepCopies 1 (some 1), restoreVersionAt 1 103,
    .softDeleteVersion 1 103, .softDeleteVersion 1 102,
    .setKeepCopies 1 (some 0), emptyTrashAt, w 1 105 "5"]),
  ("keep copies needs a writable file outside the trash", [
    .createFolder 1 0 "F", .createFile 2 1 "a.txt", .setWritable 2 false, .setKeepCopies 2 none,
    .setWritable 2 true, .softDelete 1, .setKeepCopies 2 none, .restore 1 none,
    .setKeepCopies 2 (some 0), .setKeepCopies 2 none, .setKeepCopies 2 none]),
  ("keep copies beyond the version count", [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "1", w 1 102 "2", w 1 103 "3",
    .setKeepCopies 1 (some maxKeep), w 1 104 "4", .setHead 1 102, w 1 105 "2.1.1",
    .setKeepCopies 1 (some maxKeep), .setKeepCopies 1 (some 4), .setKeepCopies 1 (some 1),
    .setKeepCopies 1 (some maxKeep), w 1 106 "2.1.2", .setKeepCopies 1 (some 0)]),
  ("tips share copies above a branch", [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "1", w 1 102 "2", w 1 103 "3", w 1 104 "4",
    .setHead 1 102, w 1 105 "2.1.1", .setHead 1 104, .setKeepCopies 1 (some 2),
    .createFile 2 0 "b.txt", keepAll 2, w 2 201 "1", w 2 202 "2", .setHead 2 201, w 2 203 "1.1.1",
    w 2 204 "1.1.2", w 2 205 "1.1.3", .setHead 2 202, .setKeepCopies 2 (some 2), .setKeepCopies 2 (some 1),
    .createFile 3 0 "c.txt", keepAll 3, w 3 301 "1", w 3 302 "2", w 3 303 "3", w 3 304 "4",
    w 3 305 "5", w 3 306 "6", .softDeleteVersion 3 302, .softDeleteVersion 3 304, .setHead 3 303,
    w 3 307 "3.1.1", .setHead 3 306, .setKeepCopies 3 (some 1), restoreVersionAt 3 304,
    .setKeepCopies 3 (some 0)]),
  ("unused content is collected", [
    .createFile 1 0 "a.txt", .createFile 2 0 "b.txt", keepAll 1, w 1 101 "shared",
    w 2 102 "shared", w 1 103 "only a", w 1 104 "in the trash", w 1 105 "last",
    .softDeleteVersion 1 104, gcBlobsAt, purgeAt 2, w 1 106 "only b", gcBlobsAt,
    .setKeepCopies 1 (some 0), gcBlobsAt, emptyTrashAt, gcBlobsAt, gcBlobsAt]),
  -- each step fails two neighbouring checks and expects the first one's code
  ("the first of two failing checks wins: history", [
    .createFolder 1 0 "Gone", .softDelete 1, .setKeepCopies 1 none, .createFile 2 0 "a", keepAll 2,
    w 2 102 "one", w 2 103 "two", .softDeleteVersion 2 102, .createFile 3 0 "b", w 3 104 "b",
    .softDeleteVersion 3 102, .setWritable 2 false, .setHead 2 102, .softDelete 2, restoreVersionAt 2 102])
]

/-- Random step of the version-trash slice: content and tree operations with
the trash of versions, pruning, emptying the trash and collecting content in
between. -/
def randomHistoryOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  if kind < 450 then return randomContentOp s x
  let files := (s.nodes.filter (·.kind == .file)).map (·.id)
  let maxId := s.maxId (signatures := false) (keys := false)
  let (r, x1) := roll x; x := x1
  let file :=
    if r < 50 || files.isEmpty then (if r < 25 then rootId else maxId + 7)
    else pick files x
  let own := (s.versionsOf file).map (·.id)
  let (r, x1) := roll x; x := x1
  let version :=
    if r < 60 || own.isEmpty then
      (if r < 30 && !s.versions.isEmpty then pick (s.versions.map (·.id)) x else maxId + 9)
    else pick own x
  let (r, x1) := roll x; x := x1
  let keep : Option Nat := if r < 250 then none else some (r % 3)
  let op : Time → Op :=
    weighted kind [
      (650, .softDeleteVersion file version),
      (120, restoreVersionAt file version),
      (110, .setKeepCopies file keep),
      (60, emptyTrashAt)]
      (gcBlobsAt)
  return (op, x)

def historyCodes : List String :=
  [.notFound, .isRoot, .notAFile, .inTrash, .notInTrash, .notWritable, .isHead].map Error.code
