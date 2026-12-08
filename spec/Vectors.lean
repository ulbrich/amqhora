/-
Generates the conformance tests from the model.

  lake exe vectors <output directory>

Writes `tree.json` (the folder tree) and `content.json` (content and
versions): hand-written scenarios plus pseudo-random operation sequences.
For every step the model decides the expected result; after every step the
generator checks all invariants (`State.wellFormed`) and fails if one is
broken, so generating the tests also tests the model.
-/
import Amqhora
import Lean.Data.Json

open Lean (Json ToJson toJson)
open Amqhora

/-- ID `n` as the UUID whose last bytes hold `n` (32 lowercase hex digits). -/
def uuid (n : Id) : String :=
  let hex := String.ofList (Nat.toDigits 16 n)
  String.ofList (List.replicate (32 - hex.length) '0') ++ hex

def jsonTime (t : Option Time) : Json :=
  match t with
  | some t => toJson t
  | none => Json.null

def optId (i : Option Id) : Json :=
  match i with
  | some i => toJson (uuid i)
  | none => Json.null

def optStr (s : Option String) : Json :=
  match s with
  | some s => toJson s
  | none => Json.null

def nodeJson (n : Node) : Json :=
  Json.mkObj [
    ("id", toJson (uuid n.id)),
    ("parent", optId n.parent),
    ("type", toJson n.kind.code),
    ("name", toJson n.name),
    ("head", optId n.head),
    ("is_writable", toJson n.isWritable),
    ("is_deletable", toJson n.isDeletable),
    ("change_count", toJson n.changeCount),
    ("created_at", toJson n.createdAt),
    ("updated_at", toJson n.updatedAt),
    ("changed_at", toJson n.changedAt),
    ("deleted_at", jsonTime n.deletedAt)]

def versionJson (v : Version) : Json :=
  Json.mkObj [
    ("id", toJson (uuid v.id)),
    ("node", toJson (uuid v.node)),
    ("parent", optId v.parent),
    ("version", toJson v.version),
    ("blob", toJson v.blob),
    ("media_type", toJson v.mediaType),
    ("comment", optStr v.comment),
    ("created_by", optStr v.createdBy),
    ("created_at", toJson v.createdAt),
    ("deleted_at", jsonTime v.deletedAt)]

def blobJson (b : Blob) : Json :=
  Json.mkObj [("hash", toJson b.hash), ("size", toJson b.size), ("chunks", toJson b.chunks)]

/-- The canonical dump: nodes, versions and tombstones sorted by ID, blobs by
hash, app properties by key. -/
def stateJson (s : State) : Json :=
  let nodes := s.nodes.toArray.qsort (fun a b => a.id < b.id)
  let versions := s.versions.toArray.qsort (fun a b => a.id < b.id)
  let blobs := s.blobs.toArray.qsort (fun a b => a.hash < b.hash)
  let props := s.properties.toArray.qsort (fun a b => a.1 < b.1)
  let tombs := ((s.tombstones.map (·, "node")) ++ (s.versionTombstones.map (·, "version"))).toArray
    |>.qsort (fun a b => a.1 < b.1)
  Json.mkObj [
    ("nodes", Json.arr (nodes.map nodeJson)),
    ("versions", Json.arr (versions.map versionJson)),
    ("blobs", Json.arr (blobs.map blobJson)),
    ("tombstones", Json.arr (tombs.map fun (t, kind) =>
      Json.mkObj [("id", toJson (uuid t)), ("kind", toJson kind)])),
    ("properties", Json.arr (props.map fun (k, v) =>
      Json.mkObj [("key", toJson k), ("value", toJson v)]))]

def opJson : Op → List (String × Json)
  | .createFolder id parent name now =>
    [("op", toJson "create_folder"), ("id", toJson (uuid id)), ("parent", toJson (uuid parent)),
     ("name", toJson name), ("now", toJson now)]
  | .createFile id parent name now =>
    [("op", toJson "create_file"), ("id", toJson (uuid id)), ("parent", toJson (uuid parent)),
     ("name", toJson name), ("now", toJson now)]
  | .rename id name now =>
    [("op", toJson "rename"), ("id", toJson (uuid id)), ("name", toJson name), ("now", toJson now)]
  | .move id parent now =>
    [("op", toJson "move"), ("id", toJson (uuid id)), ("parent", toJson (uuid parent)),
     ("now", toJson now)]
  | .softDelete id now =>
    [("op", toJson "soft_delete"), ("id", toJson (uuid id)), ("now", toJson now)]
  | .restore id newName now =>
    [("op", toJson "restore"), ("id", toJson (uuid id)),
     ("name", match newName with | some n => toJson n | none => Json.null), ("now", toJson now)]
  | .purge id =>
    [("op", toJson "purge"), ("id", toJson (uuid id))]
  | .setDeletable id value now =>
    [("op", toJson "set_deletable"), ("id", toJson (uuid id)), ("value", toJson value),
     ("now", toJson now)]
  | .setWritable id value now =>
    [("op", toJson "set_writable"), ("id", toJson (uuid id)), ("value", toJson value),
     ("now", toJson now)]
  | .write file vid content mediaType comment createdBy now =>
    [("op", toJson "write"), ("id", toJson (uuid file)), ("new_version_id", toJson (uuid vid)),
     ("content", toJson content), ("media_type", toJson mediaType),
     ("comment", optStr comment), ("created_by", optStr createdBy), ("now", toJson now)]
  | .setHead file version now =>
    [("op", toJson "set_head"), ("id", toJson (uuid file)), ("version_id", toJson (uuid version)),
     ("now", toJson now)]
  | .revert file version vid comment createdBy now =>
    [("op", toJson "revert"), ("id", toJson (uuid file)), ("version_id", toJson (uuid version)),
     ("new_version_id", toJson (uuid vid)), ("comment", optStr comment),
     ("created_by", optStr createdBy), ("now", toJson now)]
  | .setProperty key value =>
    [("op", toJson "set_property"), ("key", toJson key), ("value", toJson value)]
  | .removeProperty key =>
    [("op", toJson "remove_property"), ("key", toJson key)]

structure Run where
  steps : Array Json := #[]
  state : State
  errors : List String := []

/-- Apply one operation, record the expected result and check the invariants. -/
def Run.step (r : Run) (caseName : String) (op : Op) : Except String Run := do
  match op.apply r.state with
  | .ok s' =>
    unless s'.wellFormed do
      throw s!"invariant broken in case '{caseName}' after {repr op}"
    return { r with steps := r.steps.push (Json.mkObj (opJson op ++ [("expect", toJson "ok")])),
                    state := s' }
  | .error e =>
    return { r with steps := r.steps.push (Json.mkObj (opJson op ++ [("expect", toJson e.code)])),
                    errors := e.code :: r.errors }

def created : Time := 1700000000000

def caseJson (name : String) (chunkSize : Nat) (r : Run) : Json :=
  Json.mkObj [("name", toJson name), ("created_at", toJson created),
              ("chunk_size", toJson chunkSize),
              ("steps", Json.arr r.steps), ("final", stateJson r.state)]

def runCase (name : String) (ops : List (Time → Op)) (chunkSize := defaultChunkSize) :
    Except String (Json × List String) := do
  let mut r : Run := { state := State.empty created chunkSize }
  let mut now := created
  for op in ops do
    now := now + 1000
    r ← r.step name (op now)
  return (caseJson name chunkSize r, r.errors)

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
  ("app properties", [
    setPropertyAt "app" "1", setPropertyAt "app" "2", setPropertyAt "" "x",
    setPropertyAt "ä" "", setPropertyAt (chars 255 'k') "x", setPropertyAt (chars 256 'k') "x",
    setPropertyAt "v" (chars 65536 'v'), setPropertyAt "w" (chars 65537 'v'),
    setPropertyAt "" (chars 65537 'v'), setPropertyAt "Z" "upper", removePropertyAt "app",
    removePropertyAt "missing", removePropertyAt "v", setPropertyAt "app" "again"])
]

def txt : String := "text/plain"
def md : String := "text/markdown; charset=utf-8"

/-- Writes with no comment and no author. -/
def w (file vid : Id) (content : String) (mediaType := txt) : Time → Op :=
  .write file vid content mediaType none none

/-- Version `"1" ++ ".1.1" * k` gets ID `1000 + 2k`, its sibling `…2` ID
`1001 + 2k`. Level 63 is 253 bytes long; the branch to level 64 would be 257
bytes and fails. -/
def longVersionChain : List (Time → Op) :=
  [.createFile 1 0 "a.txt", w 1 1000 "x"] ++
  ((List.range 64).map fun k =>
    [w 1 (1001 + 2 * k) "sibling", .setHead 1 (1000 + 2 * k), w 1 (1002 + 2 * k) "deeper"]).flatten

/-- Content scenarios and their chunk size. -/
def contentScenarios : List (String × Nat × List (Time → Op)) := [
  ("write versions", defaultChunkSize, [
    .createFile 1 0 "a.md", w 1 101 "# Hello" md, w 1 102 "# Hello, world" md,
    .write 1 103 "# Hello, world!" md (some "Punctuation") (some "Jane Doe <jane@example.com>")]),
  ("version strings branch", defaultChunkSize, [
    .createFile 1 0 "a.txt", w 1 101 "one", w 1 102 "two", w 1 103 "three",
    .setHead 1 101, w 1 104 "one, branch 1", w 1 105 "one, branch 1 again",
    .setHead 1 101, w 1 106 "one, branch 2", .setHead 1 102, w 1 107 "two, branch 1",
    .setHead 1 103, w 1 108 "four", .setHead 1 104, w 1 109 "branch of a branch",
    .setHead 1 108, .setHead 1 108]),
  ("identical content is stored once", defaultChunkSize, [
    .createFile 1 0 "a.txt", .createFile 2 0 "b.txt", w 1 101 "same", w 2 102 "same",
    w 1 103 "other", w 1 104 "same", w 2 105 ""]),
  ("content is split into chunks", 4, [
    .createFile 1 0 "a.txt", w 1 101 "abcd", w 1 102 "abcdefghij", w 1 103 "",
    w 1 104 "äöü", w 1 105 "x"]),
  ("revert copies an old version", defaultChunkSize, [
    .createFile 1 0 "avatar", w 1 101 "jpeg bytes" "image/jpeg", w 1 102 "png bytes" "image/png",
    .revert 1 101 103 (some "Back to the JPEG") none, .revert 1 102 104 none none,
    .revert 1 999 105 none none]),
  ("only files have content", defaultChunkSize, [
    .createFolder 1 0 "F", w 1 101 "x", w 0 102 "x", w 7 103 "x", .setHead 0 101,
    .createFile 2 1 "a.txt", w 2 104 "x", .setHead 1 104, .revert 1 104 105 none none]),
  ("versions must belong to the file", defaultChunkSize, [
    .createFile 1 0 "a.txt", .createFile 2 0 "b.txt", w 1 101 "a", w 2 102 "b",
    .setHead 1 102, .setHead 1 999, .revert 1 102 103 none none, .setHead 1 101]),
  ("read-only files keep their content", defaultChunkSize, [
    .createFile 1 0 "a.txt", w 1 101 "one", w 1 102 "two", .setWritable 1 false,
    w 1 103 "three", .setHead 1 101, .revert 1 101 104 none none, .rename 1 "b.txt",
    .setWritable 1 true, .setHead 1 101]),
  ("no content changes in the trash", defaultChunkSize, [
    .createFolder 1 0 "F", .createFile 2 1 "a.txt", w 2 101 "one", w 2 102 "two",
    .softDelete 1, w 2 103 "three", .setHead 2 101, .revert 2 101 104 none none,
    .restore 1 none, w 2 105 "three"]),
  ("version IDs are unique and never return", defaultChunkSize, [
    .createFile 1 0 "a.txt", w 1 101 "one", w 1 101 "again", w 1 1 "again",
    .createFolder 101 0 "F", .createFile 2 0 "b.txt", w 2 102 "b", purgeAt 2,
    w 1 102 "again", .createFolder 102 0 "G", .setHead 1 102]),
  ("media types", defaultChunkSize, [
    .createFile 1 0 "a", w 1 101 "x" "text/plain", w 1 102 "x" "application/vnd.example+json",
    w 1 103 "x" "text/plain; charset=utf-8", w 1 104 "x" "TEXT/Plain",
    w 1 105 "x" "", w 1 106 "x" "text", w 1 107 "x" "text/", w 1 108 "x" "/plain",
    w 1 109 "x" "text/plain/x", w 1 110 "x" "text/pl ain", w 1 111 "x" "text/plain; ä=1",
    w 1 112 "x" "-text/plain", w 1 113 "x" "text/-plain", w 1 114 "x" "text/plain; a=\x7F",
    w 1 115 "x" "application/x!#$&^_.+-y", w 1 116 "x" "text/plain; a=1; b=ä",
    w 1 117 "x" " text/plain", w 1 118 "x" "text/plain "]),
  ("comments and authors", defaultChunkSize, [
    .createFile 1 0 "a", .write 1 101 "x" txt (some "") (some ""),
    .write 1 102 "x" txt (some (String.ofList (List.replicate 65536 'c'))) none,
    .write 1 103 "x" txt (some (String.ofList (List.replicate 65537 'c'))) none,
    .write 1 104 "x" txt none (some (String.ofList (List.replicate 512 'ä'))),
    .write 1 105 "x" txt none (some (String.ofList (List.replicate 513 'ä'))),
    .revert 1 101 106 none (some tooLongAuthor)]),
  ("the first failing check wins for content", defaultChunkSize, [
    .createFile 1 0 "a", w 1 101 "x", .createFolder 2 0 "F", .write 9 101 "x" "bad" (some "") none,
    .write 9 9 "x" "bad" none none, .write 9 102 "x" txt none (some tooLongAuthor),
    w 9 102 "x", w 2 102 "x", .setWritable 1 false, .softDelete 1, w 1 102 "x",
    .setHead 9 999, .setHead 2 999, .setHead 1 999, .revert 1 999 1 none none]),
  ("check order: media type before text, text before the file", defaultChunkSize, [
    .createFile 1 0 "a", w 1 101 "x", .write 1 102 "x" "bad" none (some tooLongAuthor),
    .revert 9 999 102 none (some tooLongAuthor), .revert 1 999 102 none (some tooLongAuthor),
    .createFolder 2 0 "F", .createFile 3 2 "b", w 3 103 "y", .setWritable 3 false, .softDelete 2,
    .revert 3 101 104 none (some tooLongAuthor), .revert 3 101 104 none none, .revert 3 103 104 none none,
    .restore 2 none, .revert 3 103 104 none none]),
  ("hard delete buries versions", defaultChunkSize, [
    .createFolder 1 0 "F", .createFile 2 1 "a.txt", w 2 101 "one", w 2 102 "two",
    .createFile 3 0 "b.txt", w 3 103 "one", purgeAt 1, w 3 101 "x", .setHead 3 102,
    w 3 1 "x", .revert 3 103 2 none none]),
  ("inputs at their limits", defaultChunkSize, [
    .createFile 1 0 "a",
    w 1 101 "x" ("text/" ++ String.ofList (List.replicate 250 'x')),
    w 1 102 "x" ("text/" ++ String.ofList (List.replicate 251 'x')),
    w 1 103 "x" "text/plain;\tq=1", w 1 104 "x" "text/plain;", w 1 105 "x" "text/plain;q=1",
    .write 1 106 "x" txt (some (String.ofList (List.replicate 32768 'ä'))) none,
    .write 1 107 "x" txt (some (String.ofList (List.replicate 32769 'ä'))) none,
    .createFile 2 0 "next\u0085line", .createFile 3 0 "zero\u200Bwidth"]),
  ("version strings are limited to 255 bytes", defaultChunkSize, longVersionChain ++ [
    .revert 1 1000 2000 none none, .setWritable 1 false, w 1 2001 "x",
    .setWritable 1 true, .setHead 1 1000, w 1 2002 "short again"])
]

/-! ### Pseudo-random sequences -/

def nextRand (x : Nat) : Nat := (x * 6364136223846793005 + 1442695040888963407) % 2 ^ 64

def pick {α} [Inhabited α] (xs : List α) (r : Nat) : α := xs[(r / 65536) % xs.length]!

def validNames : List String := ["a", "b", "c", "A", "Docs", "notes.md", "Ünïcödé ✓"]
def invalidNames : List String := ["", ".", "a/b", "tab\there"]

/-- The next pseudo-random number below 1000, and the new generator state. -/
def roll (x : Nat) : Nat × Nat :=
  let y := nextRand x
  ((y / 65536) % 1000, y)

/-- Random step chosen from the current state: mostly IDs, folders and names
that exist, sometimes ones that do not, so every error path is exercised. -/
def randomOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  let ids := (s.nodes.map (·.id)).filter (· != rootId)
  let folders := (s.nodes.filter (·.kind != .file)).map (·.id)
  let maxId := (s.nodes.map (·.id) ++ s.versions.map (·.id) ++ s.tombstones ++
    s.versionTombstones).foldl max 0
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
    if kind < 200 then .createFolder newId parent name
    else if kind < 330 then .createFile newId parent name
    else if kind < 440 then .rename target name
    else if kind < 620 then .move target parent
    else if kind < 740 then .softDelete target
    else if kind < 820 then .restore target (if flag then some name else none)
    else if kind < 870 then purgeAt target
    else if kind < 940 then .setDeletable target flag
    else if kind < 980 then .setWritable target flag
    else if kind < 992 then setPropertyAt (if flag then "" else pick validNames x) name
    else removePropertyAt (pick validNames x)
  return (op, x)

def contents : List String := ["", "a", "hello", "hello, world", "äöü ✓", "a longer text of some bytes"]
def mediaTypes : List String := [txt, md, "image/png", "application/octet-stream"]
def badMediaTypes : List String := ["", "text", "text/pl ain"]
def notes : List (Option String) := [none, none, some "", some "a comment"]
/-- Authors, one of them over the 1 KiB limit. (Comments over 64 KiB are left to
the scenarios, to keep the file small.) -/
def authors : List (Option String) := notes ++ [some tooLongAuthor]

/-- Random step of the content slice: mostly content operations on files that
exist, with some tree operations in between. -/
def randomContentOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  if kind < 250 then return randomOp s x
  let files := (s.nodes.filter (·.kind == .file)).map (·.id)
  let maxId := (s.nodes.map (·.id) ++ s.versions.map (·.id) ++ s.tombstones ++
    s.versionTombstones).foldl max 0
  let (r, x1) := roll x; x := x1
  let file :=
    if r < 60 || files.isEmpty then (if r < 30 then rootId else maxId + 7)
    else pick files x
  let own := (s.versionsOf file).map (·.id)
  let (r, x1) := roll x; x := x1
  let version :=
    if r < 80 || own.isEmpty then
      (if r < 40 && !s.versions.isEmpty then pick (s.versions.map (·.id)) x else maxId + 9)
    else pick own x
  let (r, x1) := roll x; x := x1
  let vid :=
    if r < 20 && !s.tombstones.isEmpty then pick s.tombstones x
    else if r < 40 && !s.versionTombstones.isEmpty then pick s.versionTombstones x
    else if r < 80 && !s.versions.isEmpty then pick (s.versions.map (·.id)) x
    else maxId + 1
  let (r, x1) := roll x; x := x1
  let mediaType := if r < 60 then pick badMediaTypes x else pick mediaTypes x
  let (_, x1) := roll x; x := x1
  let content := pick contents x
  let (_, x1) := roll x; x := x1
  let comment := pick notes x
  let (_, x1) := roll x; x := x1
  let createdBy := pick authors x
  let op : Time → Op :=
    if kind < 650 then .write file vid content mediaType comment createdBy
    else if kind < 800 then .setHead file version
    else if kind < 900 then .revert file version vid comment createdBy
    else if kind < 950 then .setWritable file (kind % 2 == 0)
    else .createFile (maxId + 1) rootId (pick validNames x)
  return (op, x)

/-- A random case: `steps` steps, each chosen from the state the previous ones left. -/
def runRandomCase (name : String) (seed steps : Nat)
    (gen : State → Nat → (Time → Op) × Nat := randomOp) (chunkSize := defaultChunkSize) :
    Except String (Json × List String) := do
  let mut r : Run := { state := State.empty created chunkSize }
  let mut now := created
  let mut x := nextRand (seed + 1)
  for _ in [0:steps] do
    now := now + 1000
    let (op, x') := gen r.state x
    x := x'
    r ← r.step name (op now)
  return (caseJson name chunkSize r, r.errors)

def treeCodes : List String :=
  [.notFound, .idTaken, .hardDeleted, .invalidName, .notAFolder, .isRoot, .nameTaken, .cycle,
   .inTrash, .notInTrash, .notDeletable, .notAFile, .nestedTooDeep, .invalidProperty].map
    Error.code

def contentCodes : List String :=
  [.notFound, .idTaken, .hardDeleted, .notAFile, .inTrash, .notWritable, .invalidMediaType,
   .invalidText, .versionTooLong].map Error.code

/-- Run the cases, check that every expected error code occurs, write the file. -/
def generate (dir slice : String) (codes : List String)
    (runs : List (Except String (Json × List String) × Nat)) : IO Bool := do
  let mut out : Array Json := #[]
  let mut seen : List String := []
  let mut steps := 0
  for (run, n) in runs do
    match run with
    | .error msg =>
      IO.eprintln msg
      return false
    | .ok (json, errors) =>
      out := out.push json
      seen := seen ++ errors
      steps := steps + n
  let missing := codes.filter (!seen.contains ·)
  unless missing.isEmpty do
    IO.eprintln s!"{slice}: no test produces these error codes: {missing}"
    return false
  let doc := Json.mkObj [
    ("format", toJson "amqhora-conformance/1"),
    ("slice", toJson slice),
    ("generated_by", toJson s!"spec/Vectors.lean, Lean {Lean.versionString}"),
    ("license", toJson "CC0-1.0"),
    ("cases", Json.arr out)]
  IO.FS.createDirAll dir
  IO.FS.writeFile (dir ++ s!"/{slice}.json") (doc.pretty ++ "\n")
  let counts := codes.map fun c => s!"{c} {seen.count c}"
  let failed := seen.length
  IO.println (s!"{slice}.json: {out.size} cases, {steps} steps ({steps - failed} succeed, " ++
    s!"{failed} fail as expected), all invariants hold after every step")
  IO.println s!"  errors: {", ".intercalate counts}"
  return true

/-- Standard test vectors of SHA-256 (FIPS 180-4 examples). -/
def sha256Ok : Bool :=
  contentHash "abc" == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" &&
  contentHash "" == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" &&
  contentHash "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq" ==
    "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"

def main (args : List String) : IO UInt32 := do
  let dir := args.headD "../conformance"
  unless sha256Ok do
    IO.eprintln "SHA-256 does not match its test vectors"
    return 1
  let randomSteps := 40
  let tree :=
    scenarios.map (fun (name, ops) => (runCase name ops, ops.length)) ++
    (List.range 200).map fun i => (runRandomCase s!"random {i + 1}" i randomSteps, randomSteps)
  let content :=
    contentScenarios.map (fun (name, chunk, ops) => (runCase name ops chunk, ops.length)) ++
    (List.range 200).map fun i =>
      (runRandomCase s!"random {i + 1}" (1000 + i) randomSteps randomContentOp
        (if i % 2 == 0 then 4 else defaultChunkSize), randomSteps)
  unless ← generate dir "tree" treeCodes tree do return 1
  unless ← generate dir "content" contentCodes content do return 1
  return 0
