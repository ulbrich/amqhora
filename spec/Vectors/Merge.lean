/-
The merge slice (`merge.json`): copies of one container, changed apart and merged.
-/
import Vectors.Values

open Lean (Json ToJson toJson)
open Amqhora

/-! ### Merging -/

def conflictJson (c : Conflict) : Json :=
  Json.mkObj [("kind", toJson c.kind), ("id", toJson (uuid c.id))]

/-- Every ID an operation names, through `f`, and a new data key with its
`key_id`, through `key`. No wildcard: a new constructor must say here which of
its arguments are IDs. -/
def Amqhora.Op.mapIds (f : Id → Id) (key : DataKey × Id → DataKey × Id := fun k => k) : Op → Op
  | .createFolder id p n t => .createFolder (f id) (f p) n t
  | .createFile id p n t => .createFile (f id) (f p) n t
  | .rename id n t => .rename (f id) n t
  | .move id p t => .move (f id) (f p) t
  | .moveAs id p n t => .moveAs (f id) (f p) n t
  | .softDelete id t => .softDelete (f id) t
  | .restore id n t => .restore (f id) n t
  | .purge id => .purge (f id)
  | .setDeletable id v t => .setDeletable (f id) v t
  | .setWritable id v t => .setWritable (f id) v t
  | .write fl v c m a b sg t => .write (f fl) (f v) c m a b sg t
  | .setHead fl v t => .setHead (f fl) (f v) t
  | .revert fl v nv a b sg t => .revert (f fl) (f v) (f nv) a b sg t
  | .setProperty k v => .setProperty k v
  | .removeProperty k => .removeProperty k
  | .softDeleteVersion fl v t => .softDeleteVersion (f fl) (f v) t
  | .restoreVersion fl v => .restoreVersion (f fl) (f v)
  | .setKeepCopies fl v t => .setKeepCopies (f fl) v t
  | .emptyTrash => .emptyTrash
  | .gcBlobs => .gcBlobs
  | .setPreview n i px t => .setPreview (f n) i px t
  | .useAsContainerPreview n t => .useAsContainerPreview (f n) t
  | .removePreviews n => .removePreviews (f n)
  | .signVersion fl v sid g k t => .signVersion (f fl) (f v) (f sid) g k t
  | .signContainer sid g k t => .signContainer (f sid) g k t
  | .verify sid => .verify (f sid)
  | .addKey wid sec l d k t => let (d', k') := key (d, k); .addKey (f wid) sec l d' k' t
  | .unlock sec => .unlock sec
  | .lock => .lock
  | .removeKey wid => .removeKey (f wid)
  | .createSealed k id p n t => .createSealed k (f id) (f p) n t
  | .copy id p n ids t => .copy (f id) (f p) n (ids.map f) t
  | .sealNode id => .sealNode (f id)
  | .rekey wid sec l d k t => let (d', k') := key (d, k); .rekey (f wid) sec l d' k' t
  | .createFileWithContent id p n ns v c m a b sd t => .createFileWithContent (f id) (f p) n ns (f v) c m a b sd t
  | .setNodeProperty id k v => .setNodeProperty (f id) k v
  | .removeNodeProperty id k => .removeNodeProperty (f id) k
  | .registerExtension n p o t => .registerExtension n p o t
  | .removeExtension n => .removeExtension n
  | .sealValue p t => .sealValue p t

/-- The other copy's ID offset in the tests. -/
def copyOffset : Nat := 1000000

/-- IDs that copies B and C make, as the other copies name them. -/
def ofB (i : Id) : Id := i + copyOffset
def ofC (i : Id) : Id := i + 2 * copyOffset

/-- IDs a copy creates are unique in practice (UUIDv7); in the tests, copy B
adds `offset` to every ID above `top`, the largest ID of the base, and below
`copyOffset`, so the copies never invent the same one; IDs from
`copyOffset` up name what another copy made. -/
def shiftNew (top offset : Nat) (op : Op) (mask : UInt8 := 0x55) : Op :=
  -- data keys are random too: B's first or new data key differs from A's
  let other (d : DataKey) : DataKey := ⟨d.bytes.map (· ^^^ mask), by simp [d.size]⟩
  op.mapIds (fun i => if i > top && i < copyOffset then i + offset else i) fun (d, k) => (other d, k + offset)

/-- A step of a merge case before the steps of `a` and `b`: an operation on
copy A (0), B (1) or C (2), or a merge of copy `source` into copy `into`. -/
inductive MergeStep where
  | on (copy : Nat) (op : Time → Op)
  | mergeInto (into source : Nat)

def copyName (i : Nat) : String := (["a", "b", "c"].getD i "?")

instance : Inhabited State := ⟨State.empty created⟩

/-- The data keys copy `i` makes in `between`. IDs there are written as they
are: those B and C make from `copyOffset` and twice that (`ofB`, `ofC`). -/
def copyShift (i : Nat) (op : Op) : Op :=
  if i == 0 then op else shiftNew (2 ^ 128) (i * copyOffset) op (if i == 1 then 0x55 else 0xAA)

/-- When a step of copy `i` runs in `between`, after the second it starts:
B half a second, C a quarter after A, unless `tie`. -/
def copyDelay (i : Nat) (tie : Bool) : Nat := if tie then 0 else ([0, 500, 250].getD i 0)

/-- A merge case: `base` steps on a new container. Copy B, and copy C if
`between` uses it, are copies of the file opened anew (so locked). Then the
steps of `between` run in order, one a second, each on its copy or a merge
of one copy into another. Then copy A takes `a` and copy B takes `b`, a
step every second, B half a second after A unless `tie`. Then A and B are
merged both ways, and the result merged again with A, with B and with
itself: the same state, and an empty report. With `other`, B is a
different container. `check` must hold for the merged state. -/
structure MergeCase where
  name : String
  base : List (Time → Op)
  a : List (Time → Op) := []
  b : List (Time → Op) := []
  between : List MergeStep := []
  tie : Bool := false
  other : Bool := false
  chunkSize : Nat := defaultChunkSize
  check : State → Bool := fun _ => true

/-- The number of steps a merge case has, for the counts `Slice.run` prints. -/
def MergeCase.length (c : MergeCase) : Nat := c.base.length + c.between.length + c.a.length + c.b.length

/-- Run a merge case (`MergeCase`). -/
def runMergeCase (c : MergeCase) : Except String CaseResult := do
  let { name, base, a := as, b := bs, between, tie, other, chunkSize, check } := c
  let mut r : Run := { state := State.empty created chunkSize }
  let mut now := created
  for op in base do
    now := now + 1000
    r ← r.step name (op now)
  let top := r.state.maxId
  let dumpOf (s : State) := (stateJson s).compress
  let bStart : State :=
    if other then { State.empty created chunkSize with containerId := 2 ^ 128 - 2 }
    else { r.state with unlocked := false }
  let mut copies : Array State := #[r.state, bStart, { r.state with unlocked := false }]
  let mut mid : Array Json := #[]
  let mut midCodes : List String := []
  let mut coverage := r.coverage
  -- A copy after a merge, and copy B of another container, is no `Reachable`
  -- state: the theorems of `ProofsChecks.lean` do not cover steps on it. The
  -- steps are still checked as every step is (`Run.step`: `wellFormed`,
  -- `neverFails`; `Coverage.report`: unreachable pairs).
  for st in between do
    match st with
    | .on i op =>
      now := now + 1000
      let one ← ({ state := copies[i]! } : Run).step name (copyShift i (op (now + copyDelay i tie)))
      copies := copies.set! i one.state
      mid := mid.push ((one.steps[0]!).setObjVal! "copy" (toJson (copyName i)))
      midCodes := one.errors ++ midCodes
      coverage ← coverage.union one.coverage
    | .mergeInto i k =>
      coverage ← coverage.noteIn name "merge" (merge.checks copies[i]! copies[k]!)
      let head := [("copy", toJson (copyName i)), ("op", toJson "merge"), ("from", toJson (copyName k))]
      match merge copies[i]! copies[k]!, merge copies[k]! copies[i]! with
      | .ok (m, cs), .ok (m', _) =>
        unless m.wellFormed do throw s!"invariant broken by a merge between in case '{name}'"
        unless dumpOf m == dumpOf m' do throw s!"merge between not symmetric in case '{name}'"
        copies := copies.set! i m
        mid := mid.push (Json.mkObj (head ++ [("expect", toJson "ok"),
          ("conflicts", Json.arr (cs.map conflictJson).toArray), ("merged", stateJson m)]))
        midCodes := cs.map (s!"conflict {·.kind}") ++ midCodes
      | .error e, .error _ =>
        mid := mid.push (Json.mkObj (head ++ [("expect", toJson e.code)]))
        midCodes := e.code :: midCodes
      | _, _ => throw s!"a merge between fails in one direction only in case '{name}'"
  let mut ra : Run := { state := copies[0]! }
  let mut t := now
  for op in as do
    t := t + 1000
    ra ← ra.step name (op t)
  let mut rb : Run := { state := copies[1]! }
  t := now + (if tie then 0 else 500)
  for op in bs do
    t := t + 1000
    rb ← rb.step name (shiftNew top copyOffset (op t))
  let common := [("name", toJson name), ("created_at", toJson created), ("chunk_size", toJson chunkSize),
    ("other_container", toJson other), ("base", Json.arr r.steps), ("a", Json.arr ra.steps),
    ("b", Json.arr rb.steps)] ++ (if mid.isEmpty then [] else [("between", Json.arr mid)])
  let errors := r.errors ++ midCodes ++ ra.errors ++ rb.errors
  coverage ← ((← (← coverage.union ra.coverage).union rb.coverage).noteIn name "merge" (merge.checks ra.state rb.state))
  match merge ra.state rb.state, merge rb.state ra.state with
  | .ok (m, cs), .ok (m', cs') =>
    unless m.wellFormed do throw s!"invariant broken by the merge in case '{name}'"
    unless dumpOf m == dumpOf m' do throw s!"merge not symmetric in case '{name}'"
    unless check m do throw s!"the merged state fails the case's check in case '{name}'"
    for (label, other) in [("A", ra.state), ("B", rb.state), ("itself", m)] do
      match merge m other with
      | .ok (m2, cs2) =>
        unless dumpOf m2 == dumpOf m do throw s!"merging again with {label} changes the result in case '{name}'"
        unless cs2.isEmpty do throw s!"merging again with {label} reports conflicts in case '{name}'"
      | .error e => throw s!"merging again with {label} fails with {e.code} in case '{name}'"
    return (Json.mkObj (common ++ [("expect", toJson "ok"), ("merged", stateJson m),
      ("conflicts", Json.arr (cs.map conflictJson).toArray),
      ("conflicts_b", Json.arr (cs'.map conflictJson).toArray)]),
      (cs ++ cs').eraseDups.map (s!"conflict {·.kind}") ++ errors, coverage)
  | .error e, .error e' =>
    unless e == e' do throw s!"merge errors differ in case '{name}'"
    return (Json.mkObj (common ++ [("expect", toJson e.code)]), e.code :: errors, coverage)
  | _, _ => throw s!"the merge fails in one direction only in case '{name}'"

/-- `count` folders, each in the one before, from `first`, the top one in `parent`. -/
def chainOf (first count parent : Nat) : List (Time → Op) :=
  (List.range count).map fun i =>
    .createFolder (first + i) (if i == 0 then parent else first + i - 1) (if i == 0 then s!"d{first}" else "d")

def emptyTrashOp : Time → Op := fun _ => .emptyTrash

/-- `count` writes on top of the head of `file`, with IDs from `first`. -/
def writes (file first count : Nat) (tag : String) : List (Time → Op) :=
  (List.range count).map fun i => w file (first + i) s!"{tag} {i}"

/-- File 1 with a head whose version string is 255 bytes long and ends in 8,
`"100" ++ ".1.1" * 63`, then `.2` to `.8` (IDs 7001 to 7007): its only
possible child string is `….9`. The versions above it on its level use `.1`
to `.8`, and `.10` would be 256 bytes; the version below that level,
`"100" ++ ".1.1" * 62` (ID 1124, 251 bytes), has a child `….2` (ID 1125)
and room for `….3`. -/
def versionAt255 : List (Time → Op) :=
  [.createFile 1 0 "a.txt", keepAll 1] ++ writes 1 801 99 "up to 99" ++ [w 1 1000 "100"] ++
  ((List.range 63).map fun k =>
    [w 1 (1001 + 2 * k) "sibling", .setHead 1 (1000 + 2 * k), w 1 (1002 + 2 * k) "deeper"]).flatten ++
  writes 1 7001 7 "chain"

/-- File 1 with a head whose version string is 251 bytes long,
`"1" ++ ".1.1" * 62 ++ ".100"` (ID 5099), and `branches` branches from it
besides its first child. A branch from it, `….b.1`, is 255 bytes for `b`
up to 9 and 256 bytes from 10. -/
def versionAt251 (branches : Nat) : List (Time → Op) :=
  [.createFile 1 0 "a.txt", keepAll 1, w 1 1000 "x"] ++
  ((List.range 62).map fun k =>
    [w 1 (1001 + 2 * k) "sibling", .setHead 1 (1000 + 2 * k), w 1 (1002 + 2 * k) "deeper"]).flatten ++
  writes 1 5001 99 "chain" ++ [w 1 5100 "first child"] ++
  ((List.range branches).map fun b => [.setHead 1 5099, w 1 (5101 + b) "branch"]).flatten

def mergeScenarios : List MergeCase := [
  { name := "nothing changed",
    base := [.createFolder 1 0 "F", .createFile 2 1 "a", w 2 102 "x"] },
  { name := "new files on both sides",
    base := [.createFolder 1 0 "F"],
    a := [.createFile 10 1 "a", w 10 110 "from A"],
    b := [.createFile 20 1 "b", w 20 120 "from B"] },
  { name := "both edit the same file",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "base"],
    a := [w 1 102 "A"],
    b := [w 1 103 "B", w 1 104 "B again"] },
  { name := "one edits, the other only reads",
    base := [.createFile 1 0 "a", .setKeepCopies 1 (some 0), w 1 101 "base"],
    a := [w 1 102 "A"] },
  { name := "the later rename wins",
    base := [.createFile 1 0 "a"],
    a := [.rename 1 "from A"],
    b := [.rename 1 "from B"] },
  { name := "equal times: the data decides",
    base := [.createFile 1 0 "a"],
    a := [.rename 1 "x"],
    b := [.rename 1 "y"],
    tie := true },
  { name := "two new files with the same name",
    base := [.createFolder 1 0 "F"],
    a := [.createFile 10 1 "notes.md", .createFile 11 1 ".profile"],
    b := [.createFile 20 1 "notes.md", .createFile 21 1 "notes (2).md", .createFile 22 1 ".profile"] },
  { name := "a name too long for a suffix",
    base := [],
    a := [.createFile 10 0 (longName 127)],
    b := [.createFile 20 0 (longName 127)] },
  { name := "concurrent moves make a cycle",
    base := [.createFolder 1 0 "F", .createFolder 2 0 "G"],
    a := [.move 1 2],
    b := [.move 2 1] },
  { name := "concurrent moves nest too deep",
    base := chainOf 1 100 0 ++ chainOf 201 100 0 ++ chainOf 401 100 0,
    a := [.move 201 100],
    b := [.move 401 300] },
  { name := "a new file in a folder the other copy purged",
    base := [.createFolder 1 0 "F", .createFile 2 1 "x"],
    a := [.softDelete 1, purgeAt 1],
    b := [.createFile 20 1 "new", w 20 120 "keep me", .setDeletable 2 false] },
  { name := "a new file in a folder the other copy soft-deleted",
    base := [.createFolder 1 0 "F"],
    a := [.softDelete 1],
    b := [.createFile 20 1 "new"] },
  { name := "a version string the other copy hard-deleted",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "1", w 1 102 "2"],
    a := [w 1 103 "A3", .setHead 1 102, .softDeleteVersion 1 103, emptyTrashOp],
    b := [w 1 104 "B3"] },
  { name := "pruning on one side",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "1", w 1 102 "2", w 1 103 "3"],
    a := [.setKeepCopies 1 (some 0)],
    b := [w 1 104 "4"] },
  { name := "both heads in the trash",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "1", w 1 102 "2"],
    a := [.setHead 1 101, .softDeleteVersion 1 102],
    b := [.softDeleteVersion 1 101] },
  { name := "read-only on one side, written on the other",
    base := [.createFile 1 0 "a", .setKeepCopies 1 (some 0), w 1 101 "1"],
    a := [.setWritable 1 false],
    b := [w 1 102 "2"] },
  { name := "previews and app properties",
    base := [.createFile 1 0 "a", setPropertyAt "k" "base"],
    a := [.setPreview 1 (png 1) 64, setPropertyAt "k" "from A", setPropertyAt "a" "1"],
    b := [.setPreview 1 (png 2) 64, .setPreview 1 (png 3) 32, setPropertyAt "k" "from B"] },
  { name := "signatures from both sides",
    base := [.createFile 1 0 "a", w 1 101 "x"],
    a := [.signVersion 1 101 201 none (pk 0)],
    b := [.signVersion 1 101 202 none (pk 1), .signContainer 203 none (pk 1)] },
  { name := "sealed on one side, signed on the other",
    base := [pw 90 "pw", .createFile 1 0 "a", w 1 101 "x", .createFile 2 0 "b",
      w 2 102 "y"],
    a := [sealAt 0],
    b := [unlockPw "pw", .signVersion 1 101 201 none (pk 0)] },
  { name := "both sign, one sealed first",
    base := [pw 90 "pw", .createFile 1 0 "a", w 1 101 "x"],
    a := [sealAt 1, .signVersion 1 101 201 none (pk 0)],
    b := [unlockPw "pw", .signVersion 1 101 202 none (pk 1)] },
  { name := "sealed on one side, the plain content kept by a hard-deleted version on the other",
    base := [pw 90 "pw", .createFile 1 0 "a", w 1 101 "x", .createFile 2 0 "b", keepAll 2, w 2 102 "x", w 2 103 "y"],
    a := [sealAt 1],
    b := [unlockPw "pw", .softDeleteVersion 2 102, emptyTrashOp] },
  { name := "the winning head is in the trash: the other copy's head",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "1", w 1 102 "2"],
    a := [.softDeleteVersion 1 101],
    b := [.setHead 1 101] },
  { name := "both heads in the trash: the latest live version",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "1", w 1 102 "2", w 1 103 "3"],
    a := [.setHead 1 101, .softDeleteVersion 1 102],
    b := [.setHead 1 102, .softDeleteVersion 1 101] },
  { name := "both copies add a first password",
    base := [.createFile 1 0 "a"],
    a := [pw 90 "pw"],
    b := [pw 91 "pw"] },
  { name := "keys and sealed names",
    base := [pw 90 "pw", .createFolder 1 0 "F", .createFile 2 1 "n"],
    a := [sealedFile 10 1 "s", ws 10 110 "secret", raw 91 (rawKey 0), sealAt 2],
    b := [unlockPw "pw", sealedFile 20 1 "s", .setPreview 2 (png 4) 64, .setDeletable 2 false] },
  { name := "concurrent moves nest exactly 255 levels",
    base := chainOf 1 100 0 ++ chainOf 201 100 0 ++ chainOf 401 55 0,
    a := [.move 201 100],
    b := [.move 401 300] },
  { name := "concurrent moves nest 256 levels",
    base := chainOf 1 100 0 ++ chainOf 201 100 0 ++ chainOf 401 56 0,
    a := [.move 201 100],
    b := [.move 401 300] },
  { name := "an extension too long for a suffix",
    base := [],
    a := [.createFile 10 0 ("a." ++ chars 252 'x')],
    b := [.createFile 20 0 ("a." ++ chars 252 'x')] },
  { name := "clocks that disagree",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "1"],
    a := [fun t => .write 1 102 "late" txt none none .likeCurrent (t + 9000),
      fun t => .write 1 104 "early" txt none none .likeCurrent (t - 1500)],
    b := [w 1 103 "B"] },
  { name := "long histories on both sides are renumbered",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "1", w 1 102 "2"],
    a := [w 1 150 "A3", .setHead 1 102, w 1 151 "A 2.1.1", .setHead 1 150, .softDeleteVersion 1 151, emptyTrashOp] ++
      writes 1 200 30 "A",
    b := writes 1 300 30 "B" ++ [.setHead 1 102, w 1 330 "B branch", w 1 331 "B branch 2"] },
  { name := "both copies write a file's first version",
    base := [.createFile 1 0 "a", keepAll 1, .createFile 2 0 "b"],
    a := [w 1 101 "A", w 2 102 "A"],
    b := [w 1 103 "B", w 1 104 "B2", w 2 105 "B", .setHead 2 105] },
  { name := "a renumbered version string of 255 bytes",
    base := versionAt251 7,
    a := [.setHead 1 5099, w 1 6001 "A"],
    b := [.setHead 1 5099, w 1 6002 "B"] },
  -- the branch `….10.1` would be 256 bytes: `….102` instead, with the same parent
  { name := "a renumbered version string of 256 bytes",
    base := versionAt251 8,
    a := [.setHead 1 5099, w 1 6001 "A"],
    b := [.setHead 1 5099, w 1 6002 "B"] },
  -- no string from the parent's level fits: `….3` one level up, which becomes the parent
  { name := "a renumbered version string with no room at its parent's level",
    base := versionAt255,
    a := [w 1 8001 "A"],
    b := [w 1 8002 "B"] },
  { name := "orphans with one name",
    base := [.createFile 50 0 "n.md"] ++ (List.range 6).map (fun i => .createFolder (i + 1) 0 s!"F{i}"),
    a := (List.range 6).map (fun i => purgeAt (i + 1)),
    b := (List.range 6).map (fun i => .createFile (60 + i) (i + 1) "n.md") ++
      [.createFile 70 0 "n (3).md", .createFile 71 0 "n (2).md", .softDelete 71, .createFile 72 0 "n (6).md",
       .createFile 73 1 "n (2).md"] },
  -- every node changed at the same time: each pass moves the node 2 deep, which has the largest ID
  { name := "concurrent moves nest too deep, IDs falling with depth",
    base := fallingChain 1300 100 0 created ++ fallingChain 1200 100 0 created ++ fallingChain 1100 100 0 created,
    a := [fun _ => .move 1200 1201 created],
    b := [fun _ => .move 1100 1101 created] },
  { name := "a cycle, then a path too deep",
    base := chainOf 1 100 0 ++ chainOf 201 100 0 ++ chainOf 401 160 0,
    a := [.move 1 300],
    b := [.move 201 100, .move 401 50] },
  { name := "pruning after the merge",
    base := [.createFile 1 0 "a", .setKeepCopies 1 (some 2), w 1 101 "1", w 1 102 "2",
      w 1 103 "3", w 1 104 "4"],
    a := [.setHead 1 102, w 1 110 "2.1.1", w 1 111 "2.1.2", w 1 112 "2.1.3", .softDeleteVersion 1 103, w 1 113 "2.1.4"],
    b := [.signVersion 1 102 130 none (pk 0), w 1 120 "5", w 1 121 "6", .setKeepCopies 1 (some 1)] },
  { name := "keep copies beyond the version count",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "1", w 1 102 "2"],
    a := [.setKeepCopies 1 (some maxKeep), w 1 103 "A"],
    b := [w 1 104 "B", w 1 105 "B2", w 1 106 "B3"] },
  { name := "a locked merge",
    base := [pw 90 "pw", lockAt] },
  { name := "different data keys",
    base := [pw 90 "pw"],
    a := [rekeyPw 91 "new"] },
  { name := "another container",
    base := [.createFile 1 0 "a"],
    other := true },
  { name := "metadata: node properties from both sides",
    base := [.createFile 1 0 "a", npOp 1 "title" "base"],
    a := [npOp 1 "title" "from A", npOp 1 "description" "only A", npOp 0 "purpose" "a"],
    b := [npOp 1 "title" "from B", npOp 1 "tags" "[]", npOp 0 "purpose" "b", .createFile 20 0 "b", npOp 20 "title" "new"] },
  { name := "metadata: a removed node property comes back",
    base := [.createFile 1 0 "a", npOp 1 "title" "t", npOp 1 "x" "y"],
    a := [rnpOp 1 "title"],
    b := [npOp 1 "x" "z"] },
  { name := "metadata: properties of a node the other copy purged",
    base := [.createFolder 1 0 "F", .createFile 2 1 "x",
      npOp 2 "title" "t"],
    a := [purgeAt 1],
    b := [npOp 2 "description" "d", npOp 1 "title" "f", .createFile 20 0 "y", npOp 20 "title" "kept"] },
  { name := "metadata: the register from both sides",
    base := [regOp "x_a" "base purpose"],
    a := [regOp "x_a" "from A" (some "A app"), regOp "x_only_a" "p", unregOp "x_gone"],
    b := [regOp "x_a" "from B", regOp "cache_b" "p" (some "B"), regOp "x_gone" "q"] },
  { name := "metadata: the register at equal times",
    base := [regOp "x_a" "base"],
    a := [regOp "x_a" "aaa" (some "z"), regOp "x_b" "same" (some "a")],
    b := [regOp "x_a" "bbb", regOp "x_b" "same" (some "b")],
    tie := true },
  { name := "metadata: a removed entry comes back",
    base := [regOp "x_a" "base", regOp "x_b" "base"],
    a := [unregOp "x_a"],
    b := [regOp "x_b" "changed"] },
  -- copy B moves and renames what it made and what the base had: its new IDs
  -- are shifted like those of every other operation (`Op.mapIds`)
  { name := "move_as on both sides",
    base := [.createFolder 1 0 "F", .createFile 2 0 "a"],
    a := [.moveAs 1 0 "F2"],
    b := [.createFolder 20 0 "G", .createFile 21 0 "x", .moveAs 21 20 "y", .moveAs 2 20 "b"],
    check := fun m =>
      (m.find? (ofB 21)).any (fun n => n.name == "y" && n.parent == some (ofB 20)) &&
      (m.find? 2).any (fun n => n.name == "b" && n.parent == some (ofB 20)) &&
      (m.find? 1).any (·.name == "F2") },
  -- both copies are locked: the data keys differ, which wins
  { name := "the data key before the lock", base := [.createFile 1 0 "a"], a := [pw 90 "pw", lockAt],
    b := [pw 91 "pw", lockAt] }
]

/-- File 1 with a head whose version string is 251 bytes long and ends in 99,
`"10" ++ ".1.1" * 61 ++ ".1.99"` (ID 5098), a first child `….100` (ID
5099) and branches `….99.1.1` to `….99.8.1` (IDs 5101 to 5108). The next
branch, `….99.9.1`, is 255 bytes; `….99.10.1` would be 256, and the smallest
free string at the head's level, `….101`, is a byte longer than the head. -/
def versionEndingIn99 : List (Time → Op) :=
  [.createFile 1 0 "a.txt", keepAll 1, w 1 991 "1"] ++ writes 1 992 8 "up to 9" ++ [w 1 1000 "10"] ++
  ((List.range 62).map fun k =>
    [w 1 (1001 + 2 * k) "sibling", .setHead 1 (1000 + 2 * k), w 1 (1002 + 2 * k) "deeper"]).flatten ++
  writes 1 5001 98 "chain" ++ [w 1 5099 "first child"] ++
  ((List.range 8).map fun b => [.setHead 1 5098, w 1 (5101 + b) "branch"]).flatten

def onA (op : Time → Op) : MergeStep := .on 0 op
def onB (op : Time → Op) : MergeStep := .on 1 op
def onC (op : Time → Op) : MergeStep := .on 2 op

/-- `op` at time `t`, whenever it runs: for steps of two copies at the same instant. -/
def atTime (t : Time) (op : Time → Op) : Time → Op := fun _ => op t

/-- An instant after every step of a case. -/
def sameInstant : Time := created + 900000

/-- Merge cases with up to three copies and merges between them, before the
steps of `a` and `b` and the final merge of A and B: name, base, steps
between, `a`, `b`, `tie`. -/
def threeCopyScenarios : List MergeCase := [
  { name := "three copies: A merges B, then C",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "1"],
    between := [onB (w 1 (ofB 120) "B"), onC (w 1 (ofC 130) "C"), onC (.rename 1 "c"), .mergeInto 0 1, .mergeInto 0 2, .mergeInto 0 2],
    a := [w 1 140 "A"] },
  { name := "three copies: B merges A after A merged C",
    base := [.createFolder 1 0 "F", .createFile 2 1 "a", keepAll 2, w 2 102 "1"],
    between := [onC (.createFile (ofC 30) 1 "c.txt"),
     onC (.setKeepCopies (ofC 30) (some 0)), onC (w (ofC 30) (ofC 131) "c"), onA (w 2 110 "A"), .mergeInto 0 2,
     .mergeInto 1 0, onB (w 2 (ofB 120) "B"), onB (w (ofC 30) (ofB 121) "B on C's file")],
    a := [w 2 111 "A2"],
    b := [.rename 2 "b"] },
  -- the second merge of a pair reports nothing and changes nothing
  { name := "three copies: the same pair merged again and again",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "1"],
    between := [onA (w 1 110 "A"), onA (.createFile 10 0 "n.md"), onB (w 1 (ofB 120) "B"), onB (.createFile (ofB 20) 0 "n.md"),
     .mergeInto 0 1, .mergeInto 0 1, .mergeInto 1 0, .mergeInto 1 0, .mergeInto 0 1,
     onA (w 1 111 "A2"), .mergeInto 1 0, onB (.rename 1 "x"), .mergeInto 0 1, .mergeInto 0 1] },
  { name := "three copies: tombstones travel",
    base := [.createFolder 1 0 "F", .createFile 2 1 "x", w 2 102 "x", .createFile 3 0 "y", keepAll 3, w 3 103 "1",
     w 3 104 "2", w 3 105 "3"],
    between := [onC (.softDelete 1), onC (purgeAt 1), onC (.setKeepCopies 3 (some 0)), .mergeInto 0 2,
     onB (w 2 (ofB 120) "B edits a purged file"), onB (.createFile (ofB 21) 1 "new in F"),
     onB (w 3 (ofB 121) "4")],
    a := [w 3 106 "A"] },
  -- the pruned version has the string 1.1.1 in A (renumbered there) and 2 in B
  { name := "three copies: a version pruned under two strings",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "1"],
    between := [onA (w 1 110 "A"), onB (w 1 (ofB 120) "B"), .mergeInto 0 1, onA (.setKeepCopies 1 (some 0)),
     onA (w 1 111 "A2"), onB (.setKeepCopies 1 (some 0)), onB (w 1 (ofB 121) "B2")] },
  { name := "three copies: renamed in two, moved in the third",
    base := [.createFolder 1 0 "F", .createFolder 2 0 "G", .createFile 3 1 "x"],
    between := [onA (.rename 3 "y"), onA (.createFile 4 2 "x"), onB (.rename 3 "z"), onC (.move 3 2), .mergeInto 2 0,
     .mergeInto 1 2, onA (.rename 3 "w")] },
  { name := "three copies: one version string in each",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "1"],
    between := [onA (w 1 110 "A"), onC (w 1 (ofC 130) "C"), onB (w 1 (ofB 120) "B"), .mergeInto 2 1, .mergeInto 0 2],
    a := [w 1 111 "A2"],
    b := [w 1 122 "B2"] },
  { name := "three copies: too long after repeated merges",
    base := versionEndingIn99,
    between := [onA (.setHead 1 5098), onA (w 1 6001 "A"), onB (.setHead 1 5098), onB (w 1 (ofB 6002) "B"),
     onC (.setHead 1 5098), onC (w 1 (ofC 6003) "C"), .mergeInto 0 1, .mergeInto 1 2, .mergeInto 0 2, .mergeInto 0 1] },
  -- each copy's head is hard-deleted in the other: file 1 falls back to the
  -- latest version, in the trash, so restored; file 2 to the latest live one
  { name := "three copies: both heads hard-deleted",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "1", .createFile 2 0 "b", keepAll 2, w 2 102 "1"],
    between := [onA (w 1 110 "A"), onA (w 2 111 "A"), onB (w 1 (ofB 120) "B"), onB (w 2 (ofB 121) "B"), .mergeInto 0 1,
     .mergeInto 2 0,
     onA (.setHead 1 110), onA (.setHead 2 111), onA (.softDeleteVersion 1 (ofB 120)),
     onA (.softDeleteVersion 2 (ofB 121)), onA emptyTrashOp, onA (.softDeleteVersion 1 101),
     onC (.setHead 1 (ofB 120)), onC (.setHead 2 (ofB 121)), onC (.softDeleteVersion 1 110),
     onC (.softDeleteVersion 2 111), onC emptyTrashOp, .mergeInto 1 2] },
  -- every version of the base made at one instant: A takes B's version with a
  -- string at an ancestor's level and that ancestor as its parent; B keeps
  -- the old parent, which is as old, so the larger ID decides between them
  { name := "three copies: too long, then two parents of the same age",
    base := versionAt255.map (atTime (created + 1000)),
    between := [onA (w 1 8001 "A"), onB (w 1 (ofB 8002) "B"), .mergeInto 0 1] },
  { name := "two copies at the same instant: the rest of the node order",
    base := [.createFolder 1 0 "G", .createFile 2 0 "d", .createFile 3 0 "p", .createFile 4 0 "del", .createFile 5 0 "wr",
     .createFile 6 0 "k"],
    between := [onA (atTime sameInstant (.softDelete 2)), onB (atTime sameInstant (.setDeletable 2 false)),
     onA (atTime sameInstant (.move 3 1)), onB (atTime sameInstant (.setDeletable 3 false)),
     onA (atTime sameInstant (.setDeletable 4 false)), onB (atTime sameInstant (.setWritable 4 false)),
     onA (atTime sameInstant (.setWritable 5 false)), onB (atTime sameInstant (.setKeepCopies 5 (some 3))),
     onA (atTime sameInstant (.setKeepCopies 6 (some 3))), onB (atTime sameInstant (.setKeepCopies 6 (some 4)))] },
  { name := "two copies write at the same instant",
    base := [.createFile 1 0 "a", keepAll 1, w 1 101 "1"],
    between := [onA (atTime sameInstant (w 1 110 "A")), onB (atTime sameInstant (w 1 (ofB 120) "B")),
     onA (atTime sameInstant (.setPreview 1 (png 1) 64)), onB (atTime sameInstant (.setPreview 1 (png 2) 64))] }
]

/-- Random steps for one copy: tree, content, history, previews,
signatures, copies, sealing and keys. -/
def randomMergeOp (s : State) (x : Nat) : (Time → Op) × Nat :=
  let (kind, x1) := roll x
  let gen := weighted kind [(550, randomHistoryOp), (150, randomCopyOp), (100, randomPreviewOp),
    (100, randomSignatureOp)] randomEncryptionOp
  gen s x1

/-- `n` random steps from `s`, the `i`-th at `time i`, each chosen from the
state the steps before leave. -/
def randomSteps (n : Nat) (s : State) (x : Nat) (time : Nat → Time) : List (Time → Op) × State × Nat :=
  Id.run do
    let mut st := s
    let mut xx := x
    let mut ops : List (Time → Op) := []
    for i in [0:n] do
      let (op, x') := randomMergeOp st xx
      xx := x'
      ops := ops ++ [op]
      if let .ok st' := (op (time i)).apply st then st := st'
    return (ops, st, xx)

/-- A base with folders, files with history and, every other case, a
password and sealed content; then random steps on both copies. -/
def runRandomMergeCase (name : String) (seed : Nat) (chunkSize : Nat) : Except String CaseResult := do
  let keyed := seed % 2 == 0
  let tie := seed % 5 == 0
  let fixed : List (Time → Op) :=
    [.createFolder 1 0 "F", .createFolder 2 1 "G", .createFile 3 0 "a.txt", keepAll 3, w 3 103 "one",
     w 3 104 "two", .createFile 4 1 "b.txt", w 4 105 "x", .createFile 5 2 "c", w 5 106 "y"] ++
    (if keyed then [pw 90 "pw", sealedFile 6 1 "s", ws 6 107 "secret"] else [])
  let mut s := State.empty created chunkSize
  for (op, i) in fixed.zipIdx do
    if let .ok st := (op (created + 1000 * (i + 1))).apply s then s := st
  let start := created + 1000 * fixed.length
  let (more, base, x) := randomSteps 10 s (nextRand (seed + 1)) fun i => start + 1000 * (i + 1)
  let split := start + 1000 * 10
  let (as, _, x) := randomSteps 15 base x fun i => split + 1000 * (i + 1)
  -- B opens the file anew: locked until it unlocks
  let b0 := { base with unlocked := false }
  let (bs, _, _) := randomSteps 15 (if keyed then { b0 with unlocked := true } else b0) x
    fun i => split + (if tie then 0 else 500) + 1000 * (i + (if keyed then 2 else 1))
  let bs := if keyed then unlockPw "pw" :: bs else bs
  runMergeCase { name, base := fixed ++ more, a := as, b := bs, chunkSize, tie }

/-- Merges of copies that only a damaged file gives, which operations cannot
make and `merge.json` therefore cannot carry: two rows of one key wrapping
with different labels, and of one signature with different payloads (the
result must not depend on the side: the larger label, none first; the larger
payload); and a damaged root (`CORRUPT`, in its place in the check order). -/
def mergeSelfCheck : Except String Unit := do
  let wrap (label : Option String) : KeyWrap := { id := 90, secret := .password "pw", label, createdAt := 0 }
  let sig (payload : String) (signer : Option String) : Signature :=
    { id := 201, version := none, signer, publicKey := (testKeys[0]!).2, payload, createdAt := 5 }
  let base : State := { State.empty created with dataKey := testDataKey, keyId := testKeyId, unlocked := true }
  let cases : List (String × State × State × (State → Bool)) := [
    ("key labels", { base with keys := [wrap (some "a")] }, { base with keys := [wrap (some "b")] },
      fun m => m.keys.map (·.label) == [some "b"]),
    ("a key label and none", { base with keys := [wrap none] }, { base with keys := [wrap (some "")] },
      fun m => m.keys.map (·.label) == [some ""]),
    ("signature payloads", { base with keys := [wrap none], signatures := [sig "p1" (some "z")] },
      { base with keys := [wrap none], signatures := [sig "p2" none] },
      fun m => m.signatures.map (·.payload) == ["p2"]),
    ("signers", { base with keys := [wrap none], signatures := [sig "p" (some "z")] },
      { base with keys := [wrap none], signatures := [sig "p" none] },
      fun m => m.signatures.map (·.signer) == [some "z"])]
  for (name, a, b, ok) in cases do
    match merge a b, merge b a with
    | .ok (m, _), .ok (m', _) =>
      unless (stateJson m).compress == (stateJson m').compress do throw s!"merge not symmetric: {name}"
      unless ok m do throw s!"merge picks the wrong row: {name}"
    | _, _ => throw s!"merge fails: {name}"
  -- a damaged root is CORRUPT, after OTHER_CONTAINER and before the key checks
  let good : State := State.empty created
  let folderRoot : State := { good with nodes := [{ Node.new .folder rootId (some 5) "r" created with parent := some 5 },
    Node.new .root 5 none "" created] }
  let damaged : List (String × State) := [
    ("no root", { good with nodes := [] }),
    ("a tombstone of the root", { good with tombstones := [rootId] }),
    ("the root's ID on a folder", folderRoot),
    ("a root with a parent", { good with nodes := [{ Node.new .root rootId (some 7) "" created with parent := some 7 },
      Node.new .folder 7 (some rootId) "f" created] })]
  let locked : State := { good with keys := [wrap none], dataKey := testDataKey, keyId := testKeyId }
  for (name, d0) in damaged do
    -- the damaged copy is locked and has another data key: WRONG_KEY and LOCKED would apply too
    let d := { d0 with keys := [wrap none], dataKey := testDataKey, keyId := testKeyId + 1 }
    for (other, want) in [(good, Error.corrupt), (locked, .corrupt), ({ good with containerId := 1 }, .otherContainer)] do
      match merge d other, merge other d with
      | .error e, .error e' =>
        unless e == want && e' == want do throw s!"merge with {name} gives {e.code}, {e'.code}, not {want.code}"
      | _, _ => throw s!"merge with {name} does not fail"

def mergeCodes : List String :=
  [Error.otherContainer, .wrongKey, .locked].map Error.code ++
    ["branch", "renamed", "cycle", "too_deep", "orphaned", "renumbered", "too_long", "restored", "unsigned"].map
      (s!"conflict {·}")
