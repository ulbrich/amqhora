/-
The tree slice (`tree.json`): hand-written scenarios and random steps.
-/
import Vectors.Random

open Lean (Json ToJson toJson)
open Amqhora

/-! ### Hand-written scenarios -/

/-- One byte over the 1 KiB limit of `created_by`. -/
def tooLongAuthor : String := String.ofList (List.replicate 1025 'a')

/-- `purge` takes no time; this lets it sit in a list of timed steps. -/
def purgeAt (id : Id) : Time → Op := fun _ => .purge id

def longName (n : Nat) : String := String.ofList (List.replicate n 'ä')

def chars (n : Nat) (c : Char) : String := String.ofList (List.replicate n c)

/-- Property operations take no time. -/
def setPropertyAt (key value : String) : Time → Op := fun _ => .setProperty key value
def removePropertyAt (key : String) : Time → Op := fun _ => .removeProperty key

/-- Folders `1` to `255`, each in the one before, folder `255` at depth 255. -/
def deepChain : List (Time → Op) :=
  (List.range maxDepth).map fun i => .createFolder (i + 1) i "d"

/-- `count` folders, each in the one before, the top one in `parent`, with
IDs falling from `top` as they go deeper and all created at `time` (tests of
the fast paths of implementations that visit nodes in ID order). -/
def fallingChain (top count parent : Nat) (time : Time) : List (Time → Op) :=
  (List.range count).map fun i => fun _ =>
    .createFolder (top - i) (if i == 0 then parent else top - i + 1) (if i == 0 then s!"x{top}" else "d") time

def scenarios : List (String × List (Time → Op)) := [
  ("create folders and files", [
    .createFolder 1 0 "Docs", .createFolder 2 1 "Drafts", .createFile 3 2 "notes.md",
    .createFile 4 0 "README.md"]),
  ("names are unique per folder and case-sensitive", [
    .createFolder 1 0 "Docs", .createFolder 2 0 "Docs", .createFolder 3 0 "docs",
    .createFile 4 1 "Docs", .rename 3 "Docs", .rename 3 "DOCS"]),
  ("invalid names", [
    .createFile 1 0 "", .createFile 2 0 ".", .createFile 3 0 "..", .createFile 4 0 "a/b",
    .createFile 5 0 "tab\there", .createFile 6 0 "del\x7F", .createFile 7 0 (longName 128),
    .createFile 8 0 (longName 127), .createFile 9 0 "...", .createFile 10 0 "Ünïcödé ✓",
    .rename 10 "", .createFile 11 0 (longName 127 ++ "a"), .createFile 12 0 "nul\x00x",
    .createFile 13 0 "\x1F", .createFile 14 0 " ", .createFile 15 0 " a ", .createFile 16 0 "a",
    .rename 16 "a "]),
  ("parents must be folders and must exist", [
    .createFile 1 0 "a.txt", .createFile 2 1 "b.txt", .createFolder 3 99 "x",
    .createFolder 4 0 "F", .move 4 1, .move 1 4]),
  ("moving into the own subtree is a cycle", [
    .createFolder 1 0 "A", .createFolder 2 1 "B", .createFolder 3 2 "C",
    .move 1 3, .move 1 1, .move 3 0, .move 1 3]),
  ("soft delete hides the subtree", [
    .createFolder 1 0 "A", .createFolder 2 1 "B", .createFile 3 2 "c.txt",
    .softDelete 1, .createFile 4 2 "d.txt", .move 3 0, .createFolder 5 0 "E",
    .move 5 2, .softDelete 1, .softDelete 3, .restore 1 none]),
  ("restore needs a free name", [
    .createFile 1 0 "a.txt", .softDelete 1, .createFile 2 0 "a.txt", .restore 1 none,
    .restore 1 (some "a (2).txt"), .restore 2 none]),
  ("names may repeat in the trash", [
    .createFile 1 0 "a.txt", .softDelete 1, .createFile 2 0 "b.txt", .softDelete 2,
    .rename 2 "a.txt", .restore 2 none, .restore 1 none, .restore 1 (some "c.txt")]),
  ("non-deletable nodes protect the folders above", [
    .createFolder 1 0 "A", .createFolder 2 1 "B", .createFile 3 2 "keep.txt",
    .setDeletable 3 false, .softDelete 3, .softDelete 1, purgeAt 1, purgeAt 2,
    .setDeletable 3 true, .softDelete 1, purgeAt 1]),
  ("hard delete leaves tombstones", [
    .createFolder 1 0 "A", .createFile 2 1 "b.txt", .createFile 3 0 "c.txt", purgeAt 1,
    .createFile 1 0 "again.txt", .createFile 2 0 "again.txt", .move 3 1, purgeAt 1]),
  ("the root cannot be changed", [
    .rename 0 "x", .move 0 0, .softDelete 0, .restore 0 none, purgeAt 0,
    .setDeletable 0 false, .setWritable 0 false, .createFolder 0 0 "x"]),
  ("unknown IDs", [
    .rename 7 "x", .move 7 0, .softDelete 7, .restore 7 none, purgeAt 7,
    .setDeletable 7 false, .setWritable 7 false]),
  ("flags change changed_at, not updated_at", [
    .createFile 1 0 "a.txt", .setWritable 1 false, .setDeletable 1 false, .rename 1 "b.txt",
    .setWritable 1 true]),
  ("operations that change nothing count nothing", [
    .createFolder 1 0 "F", .createFile 2 1 "a.txt", .rename 2 "a.txt", .move 2 1,
    .setDeletable 2 true, .setWritable 2 true, .setWritable 1 false, .setWritable 2 false,
    .setWritable 2 false, .rename 2 "b.txt"]),
  ("the first failing check wins", [
    .createFile 1 0 "a.txt", .createFile 1 99 "", .createFile 2 99 "", .createFile 2 1 "x",
    .createFolder 3 0 "F", .softDelete 3, .createFile 4 3 "a.txt", .move 1 1, .move 3 1]),
  ("names below a soft-deleted folder stay taken", [
    .createFolder 1 0 "F", .createFile 2 1 "a", .createFile 3 1 "b", .softDelete 1,
    .rename 3 "a", .createFile 4 0 "a", .move 4 1, .restore 1 none]),
  ("restore inside a soft-deleted folder needs a free name", [
    .createFolder 1 0 "F", .createFile 2 1 "a", .softDelete 2, .createFile 3 1 "a",
    .softDelete 1, .restore 2 none, .restore 2 (some "b"), .restore 1 none]),
  ("nesting is limited to 255 levels", deepChain ++ [
    .createFolder 256 255 "d", .createFile 256 255 "f", .createFile 256 254 "f",
    .createFile 257 254 "f", .createFolder 300 0 "X", .createFolder 301 300 "Y",
    .move 300 253, .move 300 254, .createFolder 302 0 "Z", .move 302 254, .move 301 302,
    .move 301 0, .move 300 254, .createFolder 303 0 "f", .createFolder 304 303 "g",
    .move 303 254, .softDelete 255, .createFolder 305 255 "d"]),
  ("nesting is limited to 255 levels, IDs falling with depth", fallingChain 1255 255 0 created ++ [
    .createFolder 2000 1001 "d", .createFile 2000 1002 "f", .createFolder 2001 0 "Y",
    .createFolder 2002 2001 "Z", .move 2001 1003, .move 2001 1002, .move 2002 1001, .move 2002 0,
    .move 2001 1001, .move 1100 0, .createFolder 2003 1001 "deeper"]),
  ("move_as moves and renames in one change", [
    .createFolder 1 0 "A", .createFolder 2 0 "B", .createFile 3 1 "a.txt", .createFile 4 2 "x.txt",
    -- both at once: one changed_at, change_count + 1
    .moveAs 3 2 "b.txt",
    -- the same folder and name: nothing changes
    .moveAs 3 2 "b.txt",
    -- only the name (as rename), only the folder (as move)
    .moveAs 3 2 "c.txt", .moveAs 3 1 "c.txt",
    -- a folder moves with what is inside it
    .moveAs 1 2 "A2", .moveAs 3 0 "a.txt", .moveAs 1 0 "A"]),
  ("move_as: the first failing check wins", [
    .createFolder 1 0 "A", .createFolder 2 1 "B", .createFile 3 0 "f.txt", .createFile 4 0 "g.txt",
    .createFolder 5 0 "T", .createFile 6 5 "t", .createFolder 7 5 "U", .softDelete 5,
    -- the node, then the target, then the name
    .moveAs 99 98 "", .moveAs 0 98 "", .moveAs 3 98 "", .moveAs 3 4 "",
    -- the name before a cycle, a cycle before the trash
    .moveAs 1 2 "", .moveAs 1 2 "x", .moveAs 1 1 "x", .moveAs 5 7 "x",
    -- the name before the trash, the trash before a taken name
    .moveAs 3 5 "a/b", .moveAs 3 5 "t",
    -- a taken name in the same folder and in another
    .moveAs 3 0 "g.txt", .moveAs 3 1 "B", .moveAs 3 1 "f.txt"]),
  ("move_as and the root", [
    .createFile 1 0 "a", .createFolder 2 0 "F", .moveAs 0 0 "x", .moveAs 0 2 "x", .moveAs 7 0 "x",
    .moveAs 2 2 "F", .moveAs 1 2 "a", .moveAs 1 0 "b", .moveAs 2 0 "F"]),
  ("move_as and the trash", [
    .createFolder 1 0 "F", .createFile 2 1 "a", .createFile 3 1 "b", .createFolder 4 0 "G",
    .createFile 5 4 "a", .softDelete 1,
    -- in its folder in the trash: a rename, and names there stay taken
    .moveAs 3 1 "a", .moveAs 3 1 "c", .move 3 1,
    -- out of the trash by moving, under a free name
    .moveAs 3 4 "a", .moveAs 3 4 "c",
    -- a soft-deleted node may take a name in use, and stays in the trash
    .softDelete 5, .moveAs 5 1 "x", .moveAs 5 0 "G", .restore 5 none, .restore 5 (some "a2")]),
  ("move_as keeps the flags", [
    .createFile 1 0 "a.txt", .setWritable 1 false, .setDeletable 1 false, .createFolder 2 0 "F",
    .setDeletable 2 false, .moveAs 1 2 "b.txt", .moveAs 2 0 "G", .moveAs 1 0 "a.txt",
    .setWritable 1 true]),
  ("move_as and the nesting limit", deepChain ++ [
    .createFolder 300 0 "X", .createFolder 301 300 "Y",
    .moveAs 300 254 "n", .moveAs 300 253 "n", .moveAs 300 254 "d", .moveAs 300 0 "X2",
    .moveAs 301 254 "e", .moveAs 301 254 "f", .softDelete 255, .moveAs 300 255 "q",
    .moveAs 300 254 "f"]),
  ("app properties", [
    setPropertyAt "app" "1", setPropertyAt "app" "2", setPropertyAt "" "x",
    setPropertyAt "ä" "", setPropertyAt (chars 255 'k') "x", setPropertyAt (chars 256 'k') "x",
    setPropertyAt "v" (chars 65536 'v'), setPropertyAt "w" (chars 65537 'v'),
    setPropertyAt "" (chars 65537 'v'), setPropertyAt "Z" "upper", removePropertyAt "app",
    removePropertyAt "missing", removePropertyAt "v", setPropertyAt "app" "again"])
]

def validNames : List String := ["a", "b", "c", "A", "Docs", "notes.md", "Ünïcödé ✓"]
def invalidNames : List String := ["", ".", "a/b", "tab\there"]

/-- Random step chosen from the current state: mostly IDs, folders and names
that exist, sometimes ones that do not, so every error path is exercised. -/
def randomOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  let ids := (s.nodes.map (·.id)).filter (· != rootId)
  let folders := (s.nodes.filter (·.kind != .file)).map (·.id)
  let maxId := s.maxId (signatures := false) (keys := false)
  -- the node to act on: usually an existing one
  let (r, x1) := roll x; x := x1
  let target :=
    if r < 80 || ids.isEmpty then (if r < 40 then rootId else maxId + 1 + r % 3)
    else pick ids x
  -- the parent: usually an existing folder
  let (r, x1) := roll x; x := x1
  let parent :=
    if r < 250 then pick (s.nodes.map (·.id)) x
    else if r < 280 then maxId + 5
    else pick folders x
  -- the ID of a new node: usually fresh, sometimes taken or hard-deleted
  let (r, x1) := roll x; x := x1
  let newId :=
    if r < 60 && !s.tombstones.isEmpty then pick s.tombstones x
    else if r < 120 then pick (s.nodes.map (·.id)) x
    else maxId + 1
  let (r, x1) := roll x; x := x1
  let name := if r < 150 then pick invalidNames x else pick validNames x
  let (r, x1) := roll x; x := x1
  let flag := r < 400
  let op : Time → Op :=
    weighted kind [
      (200, .createFolder newId parent name),
      (130, .createFile newId parent name),
      (110, .rename target name),
      (180, .move target parent),
      (120, .softDelete target),
      (80, .restore target (if flag then some name else none)),
      (50, purgeAt target),
      (70, .setDeletable target flag),
      (40, .setWritable target flag),
      (12, setPropertyAt (if flag then "" else pick validNames x) name)]
      (removePropertyAt (pick validNames x))
  return (op, x)

/-- Random step of the tree slice with `moveAs`: often to the node's own folder
or under its own name, so that the comparison with `rename` and `move`
(`moveAsTwin`) has cases. -/
def randomMoveAsOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let (kind, x) := roll x
  if kind < 500 then return randomOp s x
  let ids := s.nodes.map (·.id)
  let folders := (s.nodes.filter (·.kind != .file)).map (·.id)
  let (r, x) := roll x
  let target := if r < 50 then ids.foldl max 0 + 1 else pick ids x
  let n? := s.find? target
  let (r, x) := roll x
  let parent :=
    if r < 300 then (n?.bind (·.parent)).getD rootId
    else if r < 350 then pick ids x
    else pick folders x
  let (r, x) := roll x
  let name :=
    if r < 100 then pick invalidNames x
    else if r < 400 then (n?.map (·.name)).getD "a"
    else pick validNames x
  return (.moveAs target parent name, x)

def treeCodes : List String :=
  [.notFound, .idTaken, .hardDeleted, .invalidName, .notAFolder, .isRoot, .nameTaken, .cycle,
   .inTrash, .notInTrash, .notDeletable, .notAFile, .nestedTooDeep, .invalidProperty].map
    Error.code
