/-
Running cases: a step applies an operation, records the expected result
and checks the invariants; a case is a list of steps; `Slice.run` runs a
slice. Also the check-order coverage and the table of SPECIFICATION 3.3.
-/
import Vectors.Json

open Lean (Json ToJson toJson)
open Amqhora

/-- Which checks the steps ran: every operation's checks (name and code, in
order), and each pair of neighbouring checks `i`, `i + 1` that some failing
step had failing both, so that it expected the code of `i`. -/
structure Coverage where
  checks : List (String × List (String × String)) := []
  pairs : List (String × Nat) := []
  /-- Each check (operation, name) that was the first failing check of a step. -/
  firsts : List (String × String) := []
  /-- The operations that need the key only for sealed data
  (`Op.keyOnlyForSealed`), by name. -/
  keyOnly : List String := []
  /-- The pairs of neighbouring checks (operation, position of the first)
  that a helper proven never to fail both makes (`Op.pairs`), and why
  (`PairKind.why`). -/
  proven : List (String × Nat × String) := []
  /-- The constructors of `Op` (`Op.name`) that some step ran. -/
  ran : List String := []

/-- Checks that no reachable state fails in this operation, and why.
`Coverage.note` fails generation if a step fails one. The claims are proven
in `Amqhora/ProofsChecks.lean` for every container that operations make from
an empty one (`Reachable`, `AllInv`), except that of `merge` (only a damaged
file, which no operation makes, breaks the root), which is checked only. Steps
on a merged copy (`Vectors/Merge.lean`) start from a state no proof covers,
since `merge` is not an `Op`: there the generator only checks, as for every
step, that `wellFormed` holds and that no check said never to fail does:

* `version_id.content`: `version_content_passes`;
* `container.encrypted`: `container_encrypted_passes`, for the operations
  of `Op.keyOnlyForSealed`, which `Run.step` records by name in `keyOnly`. -/
def neverFails (keyOnly : List String) (op check : String) : Option String :=
  if (op == "revert" || op == "read_range") && check == "version_id.content" then
    some "every version's content exists"
  else if op == "merge" && check == "roots.intact" then
    -- checked only: no theorem (a damaged file is no `State` of the model)
    some "only a damaged file breaks the root"
  else if keyOnly.contains op && check == "container.encrypted" then
    some "these operations need the key only for sealed data, which exists only with a key"
  else none

/-- The checks of `write` in `create_file_with_content` that pass on the file
just created; a test by name, without a reason (`unreachable` gives one). They run on the state after creating it, so they can fail, but
only when a check of creating it (one not named `write.…`) fails first
(`createFileWithContent_write_passes`); `Coverage.note` also fails generation
if a step shows otherwise. -/
def writeOnNewFile (op check : String) : Bool :=
  op == "create_file_with_content" && ["write.id.exists", "write.id.file", "write.id.not_in_trash",
    "write.id.writable", "write.version.length"].contains check

/-- Why the two checks of a proven helper (`PairKind`) never both fail. -/
def Amqhora.PairKind.why : PairKind → String
  | .node .. | .folder .. | .file .. => "the second check is about what the first looks up"
  | .newId .. => "an ID in use is not a tombstone"
  | .nameDepth .. => "a name is taken only by a child of the parent, which is within the limit"
  | .newIdOnNewFile .. => "an ID in use is not a tombstone, also once the file is created"

/-- Why no reachable state fails both neighbouring checks `a` and `b`, at
positions `i` and `i + 1` of operation `op`, if none does. The generator
fails if a step does. Each claim is proven in `Amqhora/ProofsChecks.lean`
(for states that operations make; see `neverFails` for merged copies):

* a check of `neverFails`, or of `write` on the file just created
  (`createFileWithContent_write_passes`);
* the two checks of a helper that `Op.pairs` (or `readContent.pairs`) lists
  for the operation at that position (`proven`): `PairKind.checks` computes
  them from the helper's arguments, `Op.pairs_infix` proves that the
  operation has them as neighbours, and `PairKind.never_both` that they never
  both fail: `exists`, then a check on the node
  it found (`nodeChecks_exists_passes`, `folderChecks_exists_passes`,
  `fileCheck_exists_passes`); `unused`, then `not_hard_deleted` of a new ID
  (`newId_unused_buried_passes`); `name.free`, then `depth.limit` of
  creating a node (`create_nameFree_depth_passes`); `unused`, then
  `not_hard_deleted` of the `write` of `create_file_with_content` once the
  file is created (`createFileWithContent_newId_passes`). These are
  exempted by position, not by name: `copy`'s `new_ids.unused` comes from no
  helper, so it is not exempted;
* `id.not_root`, then `id.not_soft_deleted` of `soft_delete`: the root is
  never soft-deleted (`softDelete_root_passes`).

The first and the last go by name, each backed by its theorem; the helper
pairs go by position. `writeOnNewFile` only tells which checks run on the file
just created; their reason is the one given here. -/
def unreachable (keyOnly : List String) (proven : List (String × Nat × String)) (op : String) (i : Nat)
    (a b : String) : Option String :=
  match neverFails keyOnly op a, neverFails keyOnly op b with
  | some why, _ | _, some why => some why
  | none, none =>
    if writeOnNewFile op a || (writeOnNewFile op b && a.startsWith "write.") then
      some "`write` runs on the file just created"
    else if let some (_, _, why) := proven.find? fun (o, j, _) => o == op && j == i then
      some why
    else if op == "soft_delete" && a == "id.not_root" && b == "id.not_soft_deleted" then
      some "the root is never soft-deleted"
    else none

/-- Every error code of the model. `Error.mem_all` breaks the build when a
case is missing, so the generator sees a new code. -/
def Error.all : List Error :=
  [.notFound, .idTaken, .hardDeleted, .invalidName, .notAFolder, .isRoot, .nameTaken, .cycle, .inTrash,
   .notInTrash, .notDeletable, .notAFile, .notWritable, .invalidMediaType, .invalidText, .nestedTooDeep,
   .versionTooLong, .invalidProperty, .isHead, .invalidPreview, .notEncrypted, .locked, .wrongKey, .lastKey,
   .invalidKey, .signed, .otherContainer, .corrupt, .unsupportedVersion, .invalidTable, .invalidQuery]

theorem Error.mem_all (e : Error) : e ∈ Error.all := by
  cases e <;> simp [Error.all]

/-- Error codes that no slice's code list holds, and why: none now. The generator
fails if another code is missing from every list, or if one of these is in one. -/
def noSliceCode : Error → Option String := fun _ => none

/-- Add the checks of operation `op`; fails if `op` already has other checks. -/
def Coverage.addChecks (checks : List (String × List (String × String))) (op : String)
    (cs : List (String × String)) : Except String (List (String × List (String × String))) :=
  match checks.lookup op with
  | none => .ok (checks ++ [(op, cs)])
  | some prev =>
    if prev == cs then .ok checks
    else .error s!"{op}: the checks differ between steps: {prev.map (·.1)}, then {cs.map (·.1)}"

def Coverage.union (a b : Coverage) : Except String Coverage := do
  let checks ← b.checks.foldlM (fun acc (op, cs) => Coverage.addChecks acc op cs) a.checks
  let add {α} [BEq α] (acc : List α) (e : α) := if acc.contains e then acc else acc ++ [e]
  for op in a.keyOnly ++ b.keyOnly do
    if a.checks.lookup op |>.isSome then
      unless a.keyOnly.contains op do throw s!"{op}: needs the key only for sealed data in some steps"
    if b.checks.lookup op |>.isSome then
      unless b.keyOnly.contains op do throw s!"{op}: needs the key only for sealed data in some steps"
  return { checks, pairs := b.pairs.foldl add a.pairs, firsts := b.firsts.foldl add a.firsts,
           keyOnly := b.keyOnly.foldl add a.keyOnly, proven := b.proven.foldl add a.proven,
           ran := b.ran.foldl add a.ran }

/-- The position in `cs` of the run `frag` (by name), if it is there once. -/
def fragmentAt (cs frag : List Check) : Except String Nat :=
  let names := cs.map (·.name)
  let f := frag.map (·.name)
  match (List.range cs.length).filter fun i => (names.drop i).take f.length == f with
  | [i] => .ok i
  | [] => .error s!"the checks {f} are not among {names}"
  | _ => .error s!"the checks {f} occur more than once among {names}"

/-- Note the checks of one step of operation `op`, which needs the key only
for sealed data if `keyOnly` (`Op.keyOnlyForSealed`), with the proven helpers
among them (`Op.pairs`; `PairKind.checks` computes their checks in the step's
state `s`). Fails if they are not the checks of every other step
of `op`, if `keyOnly` differs from another step's, or if a check said never to
fail (`neverFails`) fails. -/
def Coverage.note (c : Coverage) (op : String) (cs : List Check) (keyOnly := false)
    (helpers : List PairKind := []) (s : State := State.empty 0) : Except String Coverage := do
  if (c.checks.lookup op).isSome && keyOnly != c.keyOnly.contains op then
    throw s!"{op}: needs the key only for sealed data in some steps"
  let c := if keyOnly && !c.keyOnly.contains op then { c with keyOnly := c.keyOnly ++ [op] } else c
  let mut c := c
  for k in helpers do
    let frag := k.checks s
    let i ← (fragmentAt cs frag).mapError (s!"{op}: " ++ ·)
    unless frag.length == 2 do throw s!"{op}: a proven helper of {frag.length} checks"
    unless c.proven.contains (op, i, k.why) do c := { c with proven := c.proven ++ [(op, i, k.why)] }
  let checks ← Coverage.addChecks c.checks op (cs.map fun k => (k.name, k.error.code))
  let created := cs.all fun k => k.name.startsWith "write." || !k.fails
  for k in cs do
    if k.fails then
      if let some why := neverFails c.keyOnly op k.name then
        throw s!"{op}: check {k.name} fails, said never to ({why})"
      if writeOnNewFile op k.name && created then
        throw s!"{op}: check {k.name} fails on the file just created"
  match cs.findIdx? (·.fails) with
  | some i =>
    let first := (op, ((cs.find? (·.fails)).map (·.name)).getD "")
    let firsts := if c.firsts.contains first then c.firsts else c.firsts ++ [first]
    if (cs[i + 1]?.map (·.fails)).getD false && !c.pairs.contains (op, i) then
      return { c with checks, firsts, pairs := c.pairs ++ [(op, i)] }
    else return { c with checks, firsts }
  | none => return { c with checks }

/-- `note` inside a case: its errors name the case. -/
def Coverage.noteIn (c : Coverage) (caseName op : String) (cs : List Check) (keyOnly := false)
    (helpers : List PairKind := []) (s : State := State.empty 0) : Except String Coverage :=
  match c.note op cs keyOnly helpers s with
  | .ok c => .ok c
  | .error msg => .error s!"{msg} in case '{caseName}'"

structure Run where
  steps : Array Json := #[]
  state : State
  errors : List String := []
  coverage : Coverage := {}

/-- The name of an operation in the tests. -/
def opName (s : State) (op : Op) : String :=
  match (opJson s op).lookup "op" with
  | some (.str n) => n
  | _ => "?"

/-- A case's JSON, the codes its failing steps expect and the checks it ran. -/
abbrev CaseResult := Json × List String × Coverage

/-- The operation a `moveAs` must behave exactly like: `rename` when it stays
in its folder, `move` when it keeps its name and the name is plain (a sealed
name needs the key to compare, so its `moveAs` needs the key where `move` may
not). -/
def moveAsTwin (s : State) : Op → Option Op
  | .moveAs id parent name now => do
    let n ← s.find? id
    if n.parent == some parent then return .rename id name now
    if n.name == name && !n.nameSealed then return .move id parent now
    none
  | .createFolder .. | .createFile .. | .rename .. | .move .. | .softDelete .. | .restore .. | .purge ..
  | .setDeletable .. | .setWritable .. | .write .. | .setHead .. | .revert .. | .setProperty ..
  | .removeProperty .. | .softDeleteVersion .. | .restoreVersion .. | .setKeepCopies .. | .emptyTrash ..
  | .gcBlobs .. | .setPreview .. | .useAsContainerPreview .. | .removePreviews .. | .signVersion ..
  | .signContainer .. | .verify .. | .addKey .. | .unlock .. | .lock .. | .removeKey .. | .createSealed ..
  | .copy .. | .sealNode .. | .rekey .. | .createFileWithContent .. | .setNodeProperty ..
  | .removeNodeProperty .. | .registerExtension .. | .removeExtension .. | .sealValue .. => none

/-- What a successful step reports besides `expect`: a query its result. -/
def resultJson (s : State) : Op → List (String × Json)
  | .verify sid =>
    match s.signatures.find? (·.id == sid) with
    | some g => [("result", toJson (s.verifyResult g))]
    | none => []
  | .createFolder .. | .createFile .. | .rename .. | .move .. | .moveAs .. | .softDelete .. | .restore ..
  | .purge .. | .setDeletable .. | .setWritable .. | .write .. | .setHead .. | .revert .. | .setProperty ..
  | .removeProperty .. | .softDeleteVersion .. | .restoreVersion .. | .setKeepCopies .. | .emptyTrash ..
  | .gcBlobs .. | .setPreview .. | .useAsContainerPreview .. | .removePreviews .. | .signVersion ..
  | .signContainer .. | .addKey .. | .unlock .. | .lock .. | .removeKey .. | .createSealed ..
  | .copy .. | .sealNode .. | .rekey .. | .createFileWithContent .. | .setNodeProperty ..
  | .removeNodeProperty .. | .registerExtension .. | .removeExtension .. | .sealValue .. => []

/-- Whether two operations fail with the same code or give the same state. -/
def sameResult (s : State) (a b : Op) : Bool :=
  match a.apply s, b.apply s with
  | .ok x, .ok y => (stateJson x).compress == (stateJson y).compress
  | .error e, .error f => e.code == f.code
  | _, _ => false

/-- Apply one operation, record the expected result and check the invariants
(and that a `moveAs` that only renames or only moves is `rename` or `move`). -/
def Run.step (r : Run) (caseName : String) (op : Op) : Except String Run := do
  -- a row of scheme `cms` is SQL, not an operation
  let name := opName r.state op
  let r ← if name == "sql" then pure r else
    let c ← r.coverage.noteIn caseName name (op.checks r.state) op.keyOnlyForSealed op.pairs r.state
    pure { r with coverage := if c.ran.contains op.name then c else { c with ran := c.ran ++ [op.name] } }
  if let some twin := moveAsTwin r.state op then
    unless sameResult r.state op twin do
      throw s!"{repr op} differs from {repr twin} in case '{caseName}'"
  match op.apply r.state with
  | .ok s' =>
    unless s'.wellFormed do
      throw s!"invariant broken in case '{caseName}' after {repr op}"
    return { r with steps := r.steps.push (Json.mkObj (opJson r.state op ++ [("expect", toJson "ok")] ++ resultJson s' op)),
                    state := s' }
  | .error e =>
    -- a row of scheme `cms` is stored with SQL, which checks nothing
    if (opJson r.state op).lookup "op" == some (toJson "sql") then
      throw s!"a row of scheme cms fails in case '{caseName}'"
    return { r with steps := r.steps.push (Json.mkObj (opJson r.state op ++ [("expect", toJson e.code)])),
                    errors := e.code :: r.errors }

def created : Time := 1700000000000

/-! ### Reads of the final state

What the reading calls return on the final state of a case (`Reads.lean`):
for every node and every purged ID, its children, whether it is in the
trash, its path, the node at that path, its versions and its previews at
each size that tells them apart; every sealed value in an app's table; and the
signatures in their order. -/

/-- One read: its fields, then `expect` and, when it succeeds, its result
under `key`. -/
def readJson (fields : List (String × Json)) (key : String) (result : Except Error Json) : Json :=
  match result with
  | .ok v => Json.mkObj (fields ++ [("expect", toJson "ok"), (key, v)])
  | .error e => Json.mkObj (fields ++ [("expect", toJson e.code)])

def idsJson (ids : List Id) : Json := Json.arr (ids.toArray.map fun i => toJson (uuid i))

/-- The sizes to ask `get_preview` for: 1, each stored size and one above
the largest, so that each preview is the answer once. -/
def previewAsks (s : State) (id : Id) : List Nat :=
  let sizes := ((s.previewsOf id).map (·.maxPx)).mergeSort (· ≤ ·)
  1 :: sizes ++ (match sizes.getLast? with | some m => [m + 1] | none => [])

def nodeAtJson (s : State) (path : String) : Json :=
  readJson [("read", toJson "node_at"), ("path", toJson path)] "id" ((nodeAt path s).map (toJson ∘ uuid))

def readsOf (s : State) (id : Id) : List Json :=
  let idField := [("id", toJson (uuid id))]
  let path := pathOf id s
  [readJson (("read", toJson "children") :: idField) "ids" ((children id s).map idsJson),
   readJson (("read", toJson "is_in_trash") :: idField) "value" ((isInTrash id s).map toJson),
   readJson (("read", toJson "path_of") :: idField) "path" (path.map toJson)] ++
  (match path with | .ok p => if id == rootId then [] else [nodeAtJson s p] | .error _ => []) ++
  [readJson (("read", toJson "versions") :: idField) "ids" ((versionList id s).map idsJson)] ++
  (previewAsks s id).map fun px =>
    readJson (("read", toJson "get_preview") :: idField ++ [("min_px", toJson px)]) "max_px"
      ((getPreview id px s).map fun | some m => toJson m | none => Json.null)

def readsJson (s : State) : Json :=
  let ids := ((s.nodes.map (·.id)) ++ s.tombstones).mergeSort (· ≤ ·)
  -- a path with empty parts, and a name no node has
  let deepest := (s.nodes.filter fun n => (pathOf n.id s).toOption.any (·.contains '/')).getLast?
  let odd := match deepest.map (pathOf ·.id s) with
    | some (.ok p) => [nodeAtJson s ("/" ++ "//".intercalate (p.splitOn "/") ++ "/")]
    | _ => []
  -- every sealed value an app's table holds, at its place
  let values := s.values.map fun v =>
    readJson ([("read", toJson "open_value")] ++ placeJson v.place ++ [("sql", toJson (loadSql (some v.place)))])
      "plain" ((openValue v.place (some v) s).map toJson)
  Json.arr ((ids.flatMap (readsOf s) ++ odd ++ values ++ [nodeAtJson s "no such name",
    Json.mkObj [("read", toJson "signatures"), ("expect", toJson "ok"), ("ids", idsJson (signatureList s))]]).toArray)

def caseJson (name : String) (chunkSize : Nat) (r : Run) : Json :=
  Json.mkObj [("name", toJson name), ("created_at", toJson created),
              ("chunk_size", toJson chunkSize),
              ("steps", Json.arr r.steps), ("final", stateJson r.state), ("reads", readsJson r.state)]

def runCase (name : String) (ops : List (Time → Op)) (chunkSize := defaultChunkSize) :
    Except String CaseResult := do
  let mut r : Run := { state := State.empty created chunkSize }
  let mut now := created
  for op in ops do
    now := now + 1000
    r ← r.step name (op now)
  return (caseJson name chunkSize r, r.errors, r.coverage)

/-! ### Byte ranges and writes in pieces

Reading changes nothing, so a read is a step of the tests but not an `Op`. A
write in pieces is `write` with its content split: the implementations stream
it (SPECIFICATION 3.1), and the result must be the one `write` gives. -/

inductive Step where
  | op (o : Op)
  /-- Bytes `start` up to `stop` (`none`: the end) of the file's current
  version or of `version` (`State.readRange`). -/
  | readRange (file : Id) (version : Option Id) (start : Int) (stop : Option Int)
  /-- `write` of the pieces' concatenation, sealed as `sealing` says, with
  no comment and no author. -/
  | writePieces (sealing : Sealing) (file vid : Id) (pieces : List String) (now : Time)
  /-- `createFileWithContent` of the pieces' concatenation, with no comment
  and no author: the streamed creation. -/
  | createPieces (id parent : Id) (name : String) (nameSealed : Bool) (vid : Id) (pieces : List String)
      (mediaType : String) (sealing : Sealing) (now : Time)
  /-- A full-text search (`search`): the hits as a set, by ID. -/
  | search (query : String) (limit : Nat)
  /-- `openValue` for `place` with the value stored at `stored`; `none`: with
  bytes that nothing sealed. -/
  | openValue (place : Place) (stored : Option Place)
  /-- A statement another program runs on the container. Only statements that
  change nothing the dump shows: the search index, an app's tables. -/
  | sql (stmt : String)

/-- A step that is an operation. -/
def o (f : Time → Op) : Time → Step := fun t => .op (f t)

def rr (file : Id) (start : Int) (stop : Option Int) (version : Option Id := none) : Time → Step :=
  fun _ => .readRange file version start stop

/-- The conformance tests' name for a range outside the content. -/
def invalidRange : String := "INVALID_RANGE"

def intJson (i : Int) : Json := toJson i

/-- Run one step. A write in pieces must succeed: its checks run partly
before and partly after the pieces (the library documentation says which), so
the order of the first failing check is not that of `write`. -/
def Run.runStep (r : Run) (caseName : String) : Step → Except String Run
  | .op op => r.step caseName op
  | .writePieces sealing file vid pieces now => do
    let content := String.join pieces
    let op := Op.write file vid content txt none none sealing now
    let r' ← r.step caseName op
    unless r'.errors.length == r.errors.length do
      throw s!"a write in pieces fails in case '{caseName}'"
    let last := Json.mkObj (opJson r.state op ++
      [("pieces", Json.arr (pieces.map toJson).toArray), ("expect", toJson "ok")])
    return { r' with steps := r'.steps.pop.push last }
  | .createPieces id parent name nameSealed vid pieces mediaType sealing now => do
    -- all checks run before the first piece is read, in the order of
    -- `createFileWithContent`, and none depends on the content: a failing
    -- case fails as `createFileWithContent` does
    let op := Op.createFileWithContent id parent name nameSealed vid (String.join pieces) mediaType none none
      sealing now
    let r' ← r.step caseName op
    let expect := if r'.errors.length == r.errors.length then "ok" else r'.errors.headD ""
    let last := Json.mkObj (opJson r.state op ++
      [("pieces", Json.arr (pieces.map toJson).toArray), ("expect", toJson expect)])
    return { r' with steps := r'.steps.pop.push last }
  | .readRange file version start stop => do
    let c ← r.coverage.noteIn caseName "read_range" (readContent.checks file version r.state) false
      (readContent.pairs file) r.state
    let r := { r with coverage := c }
    let fields := [("op", toJson "read_range"), ("id", toJson (uuid file)), ("version_id", optId version),
      ("start", intJson start), ("end", match stop with | some e => intJson e | none => Json.null)]
    match readRange file version start stop r.state with
    | .ok (some bytes) =>
      return { r with steps := r.steps.push (Json.mkObj (fields ++
        [("expect", toJson "ok"), ("bytes", toJson (hexBytes bytes))])) }
    | .ok none =>
      return { r with steps := r.steps.push (Json.mkObj (fields ++ [("expect", toJson invalidRange)])),
                      errors := invalidRange :: r.errors }
    | .error e =>
      return { r with steps := r.steps.push (Json.mkObj (fields ++ [("expect", toJson e.code)])),
                      errors := e.code :: r.errors }
  | .search query limit => do
    let r := { r with coverage := ← r.coverage.noteIn caseName "search" (search.checks query limit) }
    let fields := [("op", toJson "search"), ("query", toJson query), ("limit", toJson limit)]
    match search query limit r.state with
    | .ok hits =>
      if hits.length > limit then throw s!"more hits than the limit in case '{caseName}'"
      return { r with steps := r.steps.push (Json.mkObj (fields ++ [("expect", toJson "ok"),
        ("hits", Json.arr (hits.toArray.map fun h => Json.mkObj [("id", toJson (uuid h.id)),
          ("version_id", optId h.version), ("path", toJson h.path)]))])) }
    | .error e =>
      return { r with steps := r.steps.push (Json.mkObj (fields ++ [("expect", toJson e.code)])),
                      errors := e.code :: r.errors }
  | .openValue p stored => do
    let v ← match stored with
      | none => pure none
      | some q =>
        let some v := r.state.valueAt? q | throw s!"nothing is stored at {repr q} in case '{caseName}'"
        pure (some v)
    let r := { r with coverage := ← r.coverage.noteIn caseName "open_value" (openValue.checks p v r.state) }
    let fields := [("op", toJson "open_value")] ++ placeJson p ++ [("sql", toJson (loadSql stored))]
    match openValue p v r.state with
    | .ok plain =>
      return { r with steps := r.steps.push (Json.mkObj (fields ++ [("expect", toJson "ok"), ("plain", toJson plain)])) }
    | .error e =>
      return { r with steps := r.steps.push (Json.mkObj (fields ++ [("expect", toJson e.code)])),
                      errors := e.code :: r.errors }
  | .sql stmt =>
    return { r with steps := r.steps.push (Json.mkObj [("op", toJson "sql"), ("sql", toJson stmt),
      ("expect", toJson "ok")]) }

def runSteps (name : String) (steps : List (Time → Step)) (chunkSize := defaultChunkSize) :
    Except String CaseResult := do
  let mut r : Run := { state := State.empty created chunkSize }
  let mut now := created
  for step in steps do
    now := now + 1000
    r ← r.runStep name (step now)
  return (caseJson name chunkSize r, r.errors, r.coverage)

/-- One file of the conformance tests: its name, the error codes its steps
must produce, and its cases with their numbers of steps. -/
structure Slice where
  name : String
  codes : List String
  runs : List (Except String CaseResult × Nat)

/-- Run a slice's cases and check that every expected error code occurs: the
file's text and the checks the steps ran. Writes nothing. -/
def Slice.run (sl : Slice) : IO (Option (String × Coverage)) := do
  let mut out : Array Json := #[]
  let mut seen : List String := []
  let mut steps := 0
  let mut coverage : Coverage := {}
  for (run, n) in sl.runs do
    match run with
    | .error msg =>
      IO.eprintln msg
      return none
    | .ok (json, errors, cov) =>
      out := out.push json
      seen := seen ++ errors
      steps := steps + n
      match coverage.union cov with
      | .ok c => coverage := c
      | .error msg => IO.eprintln msg; return none
  let missing := sl.codes.filter (!seen.contains ·)
  unless missing.isEmpty do
    IO.eprintln s!"{sl.name}: no test produces these error codes: {missing}"
    return none
  let doc := Json.mkObj [
    ("format", toJson "amqhora-conformance/1"),
    ("slice", toJson sl.name),
    ("generated_by", toJson s!"spec/Vectors.lean, Lean {Lean.versionString}"),
    ("license", toJson "CC0-1.0"),
    ("cases", Json.arr out)]
  let counts := sl.codes.map fun c => s!"{c} {seen.count c}"
  let failed := seen.length
  IO.println (s!"{sl.name}.json: {out.size} cases, {steps} steps ({steps - failed} succeed, " ++
    s!"{failed} fail as expected), all invariants hold after every step")
  IO.println s!"  errors: {", ".intercalate counts}"
  return some (doc.pretty ++ "\n", coverage)

/-! ### Check order

Every operation of the model is a list of named checks. From the checks the
steps ran, the generator writes the table of section 3.3 of the specification
and finds, for each pair of neighbouring checks, a step that fails both: it
expects the first one's code, so the conformance tests fix their order. -/

inductive PairStatus where
  | covered | sameCode | unreachable | uncovered
  deriving BEq

/-- Each pair of neighbouring checks: operation, the two checks and its status. -/
def Coverage.status (c : Coverage) : List (String × String × String × PairStatus) :=
  c.checks.flatMap fun (op, cs) =>
    (cs.zip cs.tail).zipIdx.map fun (((n1, c1), (n2, _c2)), i) =>
      let st :=
        if c.pairs.contains (op, i) then .covered
        else if c1 == _c2 then .sameCode
        else if (unreachable c.keyOnly c.proven op i n1 n2).isSome then .unreachable
        else .uncovered
      (op, n1, n2, st)

/-- Print how many pairs the tests cover; false if one is neither covered nor
known to be unreachable. -/
def Coverage.report (c : Coverage) : IO Bool := do
  let st := c.status
  let count (k : PairStatus) := (st.filter (·.2.2.2 == k)).length
  IO.println (s!"check order: {c.checks.length} operations, {st.length} pairs of neighbouring checks: " ++
    s!"{count .covered} covered by a step failing both, {count .sameCode} with the same code, " ++
    s!"{count .unreachable} unreachable, {count .uncovered} not covered")
  for (op, a, b, k) in st do
    if k == .uncovered then IO.eprintln s!"  {op}: no step fails both {a} and {b}"
  -- a pair said to be unreachable must be
  let wrong := c.checks.flatMap fun (op, cs) => (cs.zip cs.tail).zipIdx.filterMap fun (((a, _), (b, _)), i) =>
    if c.pairs.contains (op, i) && (unreachable c.keyOnly c.proven op i a b).isSome then some s!"{op}: {a}, {b}"
    else none
  for w in wrong do IO.eprintln s!"  a step fails both checks said to be unreachable: {w}"
  -- every check must be the first failing check of some step
  let notFirst := c.checks.flatMap fun (op, cs) => cs.filterMap fun (n, _) =>
    if c.firsts.contains (op, n) || (neverFails c.keyOnly op n).isSome || writeOnNewFile op n then none
    else some s!"{op}: {n}"
  let firstWrong := c.firsts.filterMap fun (op, n) =>
    if (neverFails c.keyOnly op n).isSome || writeOnNewFile op n then some s!"{op}: {n}" else none
  let total := (c.checks.map (·.2.length)).sum
  IO.println (s!"first failing check: {total} checks, {c.firsts.length} first in some step, " ++
    s!"{total - c.firsts.length - notFirst.length} never fail first (`neverFails`, `writeOnNewFile`), " ++
    s!"{notFirst.length} not covered")
  for w in notFirst do IO.eprintln s!"  no step fails first in {w}"
  for w in firstWrong do IO.eprintln s!"  a step fails first in a check said never to: {w}"
  -- every operation of the model ran in some step, so it has a row in the table
  let notRun := Op.names.filter (!c.ran.contains ·)
  IO.println s!"operations: {Op.names.length} in the model, {Op.names.length - notRun.length} run by some step"
  for n in notRun do IO.eprintln s!"  no step runs the operation {n} (`Op.name`)"
  return count .uncovered == 0 && wrong.isEmpty && notFirst.isEmpty && firstWrong.isEmpty && notRun.isEmpty

/-- The table of section 3.3: each operation's checks in order, operations
with the same checks in one row. -/
def Coverage.table (c : Coverage) : String := Id.run do
  let mut rows : List (List String × List (String × String)) := []
  for (op, cs) in c.checks do
    match rows.findIdx? (·.2 == cs) with
    | some i => rows := rows.modify i fun (ops, cs) => (ops ++ [op], cs)
    | none => rows := rows ++ [([op], cs)]
  let cell (ops : List String) := ", ".intercalate (ops.map (s!"`{·}`"))
  let checks (cs : List (String × String)) :=
    if cs.isEmpty then "none: never fails"
    else ", ".intercalate (cs.map fun (n, code) => s!"`{code}` ({n})")
  let lines := rows.map fun (ops, cs) => s!"| {cell ops} | {checks cs} |"
  return "\n".intercalate (["| Operation | Checks, in order |", "|---|---|"] ++ lines) ++ "\n"

def beginMarker : String := "<!-- BEGIN check order: generated by `make conformance` from spec/Amqhora -->"
def endMarker : String := "<!-- END check order -->"

/-- Replace what stands between the markers in `path` with `body`. -/
def spliceSection (path body : String) : IO Bool := do
  let text ← IO.FS.readFile path
  match text.splitOn beginMarker with
  | [before, rest] =>
    match rest.splitOn endMarker with
    | [_, after] =>
      IO.FS.writeFile path (before ++ beginMarker ++ "\n\n" ++ body ++ "\n" ++ endMarker ++ after)
      return true
    | _ => IO.eprintln s!"{path}: no single '{endMarker}'"; return false
  | _ => IO.eprintln s!"{path}: no single '{beginMarker}'"; return false
