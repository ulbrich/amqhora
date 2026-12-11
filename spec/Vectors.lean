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
import ExchangeVectors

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

/-- Sealed text: as it is while unlocked, `null` while locked. -/
def sealedStr (s : State) (sealed : Bool) (t : Option String) : Json :=
  if sealed && !s.unlocked then Json.null else optStr t

def nodeJson (s : State) (n : Node) : Json :=
  Json.mkObj [
    ("id", toJson (uuid n.id)),
    ("parent", optId n.parent),
    ("type", toJson n.kind.code),
    ("name", sealedStr s n.nameSealed (some n.name)),
    ("name_sealed", toJson n.nameSealed),
    ("name_mac", if n.nameSealed then toJson (nameMac s.dataKey n.name) else Json.null),
    ("head", optId n.head),
    ("is_writable", toJson n.isWritable),
    ("is_deletable", toJson n.isDeletable),
    ("keep_copies", match n.keepCopies with | some k => toJson k | none => Json.null),
    ("change_count", toJson n.changeCount),
    ("created_at", toJson n.createdAt),
    ("updated_at", toJson n.updatedAt),
    ("changed_at", toJson n.changedAt),
    ("deleted_at", jsonTime n.deletedAt)]

def versionJson (s : State) (v : Version) : Json :=
  Json.mkObj [
    ("id", toJson (uuid v.id)),
    ("node", toJson (uuid v.node)),
    ("parent", optId v.parent),
    ("version", toJson v.version),
    ("blob", toJson v.blob),
    ("media_type", toJson v.mediaType),
    ("comment", sealedStr s v.sealed v.comment),
    ("created_by", sealedStr s v.sealed v.createdBy),
    ("created_at", toJson v.createdAt),
    ("deleted_at", jsonTime v.deletedAt),
    ("sealed", toJson v.sealed)]

/-- Bytes as lowercase hex digits. -/
def hexBytes (bytes : List UInt8) : String :=
  String.join (bytes.map fun b =>
    let h := String.ofList (Nat.toDigits 16 b.toNat)
    if h.length == 1 then "0" ++ h else h)

def previewJson (s : State) (p : Preview) : Json :=
  Json.mkObj [
    ("node", toJson (uuid p.node)),
    ("max_px", toJson p.maxPx),
    ("media_type", toJson p.mediaType),
    ("hash", if p.sealed && !s.unlocked then Json.null else toJson (Sha256.hash (ByteArray.mk p.image.toArray))),
    ("size", toJson p.image.length),
    ("created_at", toJson p.createdAt),
    ("sealed", toJson p.sealed)]

/-- Ed25519 keys of RFC 8032, section 7.1 (tests 1 to 3): the private key
(seed) the implementations sign with, and its public key. -/
def testKeys : List (String × String) := [
  ("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
   "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"),
  ("4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
   "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c"),
  ("c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7",
   "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025")]

/-- A public key from its hex digits; the generator's keys are all valid. -/
def publicKeyOf! (hex : String) : PublicKey :=
  if h : hex.length = 64 ∧ hex.toList.all isHexLower = true then ⟨hex, h.1, h.2⟩
  else panic! s!"not an Ed25519 public key: {hex}"

/-- The public key of test key `i`. -/
def pk (i : Nat) : SigKey := .ed25519 (publicKeyOf! (testKeys[i]!).2)

def seedOf (publicKey : String) : String :=
  ((testKeys.find? (·.2 == publicKey)).map (·.1)).getD ""

def signatureJson (g : Signature) : Json :=
  Json.mkObj [
    ("id", toJson (uuid g.id)),
    ("scope", toJson (if g.version.isSome then "version" else "container")),
    ("version", optId g.version),
    ("scheme", toJson (if g.cms then "cms" else "ed25519")),
    ("signer", optStr g.signer),
    ("public_key", if g.cms then Json.null else toJson g.publicKey),
    ("payload", toJson g.payload),
    ("created_at", toJson g.createdAt)]

def blobJson (b : Blob) : Json :=
  Json.mkObj [("hash", toJson b.hash), ("size", toJson b.size), ("chunks", toJson b.chunks),
              ("sealed", toJson b.sealed)]

def keyJson (s : State) (k : KeyWrap) : Json :=
  Json.mkObj [("id", toJson (uuid k.id)), ("key_id", toJson (uuid s.keyId)), ("kdf", toJson k.secret.kdf),
              ("label", optStr k.label), ("created_at", toJson k.createdAt)]

/-- The canonical dump: nodes, versions and tombstones sorted by ID, blobs by
hash, app properties by key, node properties by node and key, the register of
extension tables by name, previews by node and size, signatures and key
wrappings by ID; whether the connection holds the data key. -/
def stateJson (s : State) : Json :=
  let nodes := s.nodes.toArray.qsort (fun a b => a.id < b.id)
  let versions := s.versions.toArray.qsort (fun a b => a.id < b.id)
  let blobs := s.blobs.toArray.qsort (fun a b => a.hash < b.hash)
  let props := s.properties.toArray.qsort (fun a b => a.1 < b.1)
  let previews := s.previews.toArray.qsort fun a b => a.node < b.node || (a.node == b.node && a.maxPx < b.maxPx)
  let tombs := ((s.tombstones.map fun t => (t, "node", Json.null, Json.null)) ++
    (s.versionTombstones.map fun t => (t.id, "version", toJson (uuid t.node), toJson t.version))).toArray
    |>.qsort (fun a b => a.1 < b.1)
  Json.mkObj [
    ("nodes", Json.arr (nodes.map (nodeJson s))),
    ("versions", Json.arr (versions.map (versionJson s))),
    ("blobs", Json.arr (blobs.map blobJson)),
    ("tombstones", Json.arr (tombs.map fun (t, kind, node, version) =>
      Json.mkObj [("id", toJson (uuid t)), ("kind", toJson kind), ("node", node),
                  ("version", version)])),
    ("properties", Json.arr (props.map fun (k, v) =>
      Json.mkObj [("key", toJson k), ("value", toJson v)])),
    ("node_properties", Json.arr ((s.nodeProps.toArray.qsort fun a b =>
        a.node < b.node || (a.node == b.node && a.key < b.key)).map fun p =>
      Json.mkObj [("node", toJson (uuid p.node)), ("key", toJson p.key), ("value", toJson p.value)])),
    ("extension_tables", Json.arr ((s.extensions.toArray.qsort fun a b => a.name < b.name).map fun e =>
      Json.mkObj [("name", toJson e.name), ("purpose", toJson e.purpose), ("owner", optStr e.owner),
                  ("changed_at", toJson e.changedAt)])),
    ("previews", Json.arr (previews.map (previewJson s))),
    ("signatures", Json.arr ((s.signatures.toArray.qsort (fun a b => a.id < b.id)).map signatureJson)),
    ("keys", Json.arr ((s.keys.toArray.qsort (fun a b => a.id < b.id)).map (keyJson s))),
    ("unlocked", toJson s.unlocked)]

/-- `add_password` with `password`, or `add_key` with `raw_key` (hex). -/
def secretJson (pre : String) : Secret → List (String × Json)
  | .password text => [("op", toJson (pre ++ "password")), ("password", toJson text)]
  | .raw key => [("op", toJson (pre ++ "key")), ("raw_key", toJson (hexBytes key))]

/-- The key pair of an Ed25519 signing step. A row of scheme `cms` is not a
library operation: `stepJson` writes it as an `sql` step. -/
def keyJson' : SigKey → List (String × Json)
  | .ed25519 publicKey => [("private_key", toJson (seedOf publicKey.hex)), ("public_key", toJson publicKey.hex)]
  | .cms => [("scheme", toJson "cms")]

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
  | .moveAs id parent name now =>
    [("op", toJson "move_as"), ("id", toJson (uuid id)), ("parent", toJson (uuid parent)),
     ("name", toJson name), ("now", toJson now)]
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
  | .softDeleteVersion file version now =>
    [("op", toJson "soft_delete_version"), ("id", toJson (uuid file)),
     ("version_id", toJson (uuid version)), ("now", toJson now)]
  | .restoreVersion file version =>
    [("op", toJson "restore_version"), ("id", toJson (uuid file)),
     ("version_id", toJson (uuid version))]
  | .setKeepCopies file value now =>
    [("op", toJson "set_keep_copies"), ("id", toJson (uuid file)),
     ("value", match value with | some k => toJson k | none => Json.null), ("now", toJson now)]
  | .emptyTrash => [("op", toJson "empty_trash")]
  | .gcBlobs => [("op", toJson "gc_blobs")]
  | .setPreview node image maxPx now =>
    [("op", toJson "set_preview"), ("id", toJson (uuid node)), ("image", toJson (hexBytes image)),
     ("max_px", toJson maxPx), ("now", toJson now)]
  | .useAsContainerPreview node now =>
    [("op", toJson "use_as_container_preview"), ("id", toJson (uuid node)), ("now", toJson now)]
  | .removePreviews node => [("op", toJson "remove_previews"), ("id", toJson (uuid node))]
  | .signVersion file version sid signer key now =>
    [("op", toJson "sign_version"), ("id", toJson (uuid file)), ("version_id", toJson (uuid version)),
     ("new_signature_id", toJson (uuid sid))] ++ keyJson' key ++ [("signer", optStr signer), ("now", toJson now)]
  | .signContainer sid signer key now =>
    [("op", toJson "sign_container"), ("new_signature_id", toJson (uuid sid))] ++ keyJson' key ++
    [("signer", optStr signer), ("now", toJson now)]
  | .verify sid => [("op", toJson "verify"), ("id", toJson (uuid sid))]
  | .addKey wid secret label dataKey keyId now =>
    secretJson "add_" secret ++
    [("id", toJson (uuid wid)), ("label", optStr label), ("data_key", toJson (hexBytes dataKey.bytes)),
     ("key_id", toJson (uuid keyId)), ("now", toJson now)]
  | .unlock secret => secretJson "" secret |>.map fun (k, v) => if k == "op" then (k, toJson "unlock") else (k, v)
  | .lock => [("op", toJson "lock")]
  | .removeKey wid => [("op", toJson "remove_key"), ("id", toJson (uuid wid))]
  | .createSealed kind id parent name now =>
    [("op", toJson (if kind == .file then "create_file" else "create_folder")), ("id", toJson (uuid id)),
     ("parent", toJson (uuid parent)), ("name", toJson name), ("sealed", toJson true), ("now", toJson now)]
  | .writeSealed file vid content mediaType comment createdBy now =>
    [("op", toJson "write"), ("id", toJson (uuid file)), ("new_version_id", toJson (uuid vid)),
     ("content", toJson content), ("media_type", toJson mediaType),
     ("comment", optStr comment), ("created_by", optStr createdBy), ("sealed", toJson true),
     ("now", toJson now)]
  | .copy id parent name ids now =>
    [("op", toJson "copy"), ("id", toJson (uuid id)), ("parent", toJson (uuid parent)),
     ("name", optStr name), ("new_ids", Json.arr (ids.map (toJson ∘ uuid)).toArray), ("now", toJson now)]
  | .sealNode id => [("op", toJson "seal"), ("id", toJson (uuid id))]
  | .createFileWithContent id parent name nameSealed vid content mediaType comment createdBy sealed now =>
    [("op", toJson "create_file_with_content"), ("id", toJson (uuid id)), ("parent", toJson (uuid parent)),
     ("name", toJson name), ("new_version_id", toJson (uuid vid)), ("content", toJson content),
     ("media_type", toJson mediaType), ("comment", optStr comment), ("created_by", optStr createdBy)] ++
    (if nameSealed then [("sealed_name", toJson true)] else []) ++
    (if sealed then [("sealed", toJson true)] else []) ++ [("now", toJson now)]
  | .setNodeProperty id key value =>
    [("op", toJson "set_node_property"), ("id", toJson (uuid id)), ("key", toJson key), ("value", toJson value)]
  | .removeNodeProperty id key =>
    [("op", toJson "remove_node_property"), ("id", toJson (uuid id)), ("key", toJson key)]
  | .registerExtension name purpose owner now =>
    [("op", toJson "register_extension"), ("name", toJson name), ("purpose", toJson purpose),
     ("owner", optStr owner), ("now", toJson now)]
  | .removeExtension name => [("op", toJson "remove_extension"), ("name", toJson name)]
  | .rekey wid secret label dataKey keyId now =>
    [("op", toJson "rekey")] ++ (secretJson "" secret).filter (·.1 != "op") ++
    [("id", toJson (uuid wid)), ("label", optStr label), ("data_key", toJson (hexBytes dataKey.bytes)),
     ("key_id", toJson (uuid keyId)), ("now", toJson now)]

/-- An `sql` step that stores a signature of scheme `cms` as another program
would: the row the model adds, with a stand-in for the SignedData (an empty
DER SEQUENCE), which the libraries never read. -/
def cmsRowSql (sid : Id) (version : Option Id) (signer : Option String) (payload : String) (now : Time) :
    List (String × Json) :=
  let blob (h : String) := s!"x'{h}'"
  let signerSql := match nonEmpty signer with
    | some t => s!"CAST({blob (hexBytes t.toUTF8.toList)} AS TEXT)"
    | none => "NULL"
  let (scope, vid) := match version with
    | some v => ("'version'", blob (uuid v))
    | none => ("'container'", "NULL")
  [("op", toJson "sql"), ("sql", toJson (
    "INSERT INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, created_at) " ++
    s!"VALUES ({blob (uuid sid)}, {scope}, {vid}, 'cms', {signerSql}, NULL, " ++
    s!"{blob (hexBytes payload.toUTF8.toList)}, x'3000', {now})"))]

/-- A step's fields. `data_key` and `key_id` only where the step would create
the data key: the random source must then give exactly these bytes first. A
signature of scheme `cms` becomes an `sql` step. -/
def stepJson (s : State) (op : Op) : List (String × Json) :=
  match op with
  | .addKey .. => if s.keys.isEmpty then opJson op else (opJson op).filter fun (k, _) => k != "data_key" && k != "key_id"
  | .signVersion _ version sid signer .cms now =>
    cmsRowSql sid (some version) signer (((s.findVersion? version).map s.versionPayload).getD "") now
  | .signContainer sid signer .cms now => cmsRowSql sid none signer (s.containerPayload now) now
  | _ => opJson op

structure Run where
  steps : Array Json := #[]
  state : State
  errors : List String := []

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
  | _ => none

/-- Whether two operations fail with the same code or give the same state. -/
def sameResult (s : State) (a b : Op) : Bool :=
  match a.apply s, b.apply s with
  | .ok x, .ok y => (stateJson x).compress == (stateJson y).compress
  | .error e, .error f => e.code == f.code
  | _, _ => false

/-- Apply one operation, record the expected result and check the invariants
(and that a `moveAs` that only renames or only moves is `rename` or `move`). -/
def Run.step (r : Run) (caseName : String) (op : Op) : Except String Run := do
  if let some twin := moveAsTwin r.state op then
    unless sameResult r.state op twin do
      throw s!"{repr op} differs from {repr twin} in case '{caseName}'"
  match op.apply r.state with
  | .ok s' =>
    unless s'.wellFormed do
      throw s!"invariant broken in case '{caseName}' after {repr op}"
    -- a query also gives its result
    let result := match op with
      | .verify sid =>
        match s'.signatures.find? (·.id == sid) with
        | some g => [("result", toJson (s'.verifyResult g))]
        | none => []
      | _ => []
    return { r with steps := r.steps.push (Json.mkObj (stepJson r.state op ++ [("expect", toJson "ok")] ++ result)),
                    state := s' }
  | .error e =>
    -- a row of scheme `cms` is stored with SQL, which checks nothing
    if let .signVersion _ _ _ _ .cms _ := op then throw s!"a row of scheme cms fails in case '{caseName}'"
    if let .signContainer _ _ .cms _ := op then throw s!"a row of scheme cms fails in case '{caseName}'"
    return { r with steps := r.steps.push (Json.mkObj (stepJson r.state op ++ [("expect", toJson e.code)])),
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

def txt : String := "text/plain"
def md : String := "text/markdown; charset=utf-8"

/-- Keep every version of a file (`keepCopies = none`); a new file keeps only
its branch tips. -/
def keepAll (file : Id) : Time → Op := .setKeepCopies file none

/-- Writes with no comment and no author. -/
def w (file vid : Id) (content : String) (mediaType := txt) : Time → Op :=
  .write file vid content mediaType none none

/-- Version `"1" ++ ".1.1" * k` gets ID `1000 + 2k`, its sibling `…2` ID
`1001 + 2k`. Level 63 is 253 bytes long; the branch to level 64 would be 257
bytes and fails. -/
def longVersionChain : List (Time → Op) :=
  [.createFile 1 0 "a.txt", keepAll 1, w 1 1000 "x"] ++
  ((List.range 64).map fun k =>
    [w 1 (1001 + 2 * k) "sibling", .setHead 1 (1000 + 2 * k), w 1 (1002 + 2 * k) "deeper"]).flatten

/-- Create a file with content, plain, with no comment and no author. -/
def cw (id parent : Id) (name : String) (vid : Id) (content : String) (mediaType := txt) : Time → Op :=
  .createFileWithContent id parent name false vid content mediaType none none false

/-- Content scenarios and their chunk size. -/
def contentScenarios : List (String × Nat × List (Time → Op)) := [
  ("write versions", defaultChunkSize, [
    .createFile 1 0 "a.md", keepAll 1, w 1 101 "# Hello" md, w 1 102 "# Hello, world" md,
    .write 1 103 "# Hello, world!" md (some "Punctuation") (some "Jane Doe <jane@example.com>")]),
  ("version strings branch", defaultChunkSize, [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "one", w 1 102 "two", w 1 103 "three",
    .setHead 1 101, w 1 104 "one, branch 1", w 1 105 "one, branch 1 again",
    .setHead 1 101, w 1 106 "one, branch 2", .setHead 1 102, w 1 107 "two, branch 1",
    .setHead 1 103, w 1 108 "four", .setHead 1 104, w 1 109 "branch of a branch",
    .setHead 1 108, .setHead 1 108]),
  ("identical content is stored once", defaultChunkSize, [
    .createFile 1 0 "a.txt", .createFile 2 0 "b.txt", keepAll 1, keepAll 2, w 1 101 "same", w 2 102 "same",
    w 1 103 "other", w 1 104 "same", w 2 105 ""]),
  ("content is split into chunks", 4, [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "abcd", w 1 102 "abcdefghij", w 1 103 "",
    w 1 104 "äöü", w 1 105 "x"]),
  ("revert copies an old version", defaultChunkSize, [
    .createFile 1 0 "avatar", keepAll 1, w 1 101 "jpeg bytes" "image/jpeg", w 1 102 "png bytes" "image/png",
    .revert 1 101 103 (some "Back to the JPEG") none, .revert 1 102 104 none none,
    .revert 1 999 105 none none]),
  ("only files have content", defaultChunkSize, [
    .createFolder 1 0 "F", w 1 101 "x", w 0 102 "x", w 7 103 "x", .setHead 0 101,
    .createFile 2 1 "a.txt", w 2 104 "x", .setHead 1 104, .revert 1 104 105 none none]),
  ("versions must belong to the file", defaultChunkSize, [
    .createFile 1 0 "a.txt", .createFile 2 0 "b.txt", w 1 101 "a", w 2 102 "b",
    .setHead 1 102, .setHead 1 999, .revert 1 102 103 none none, .setHead 1 101]),
  ("read-only files keep their content", defaultChunkSize, [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "one", w 1 102 "two", .setWritable 1 false,
    w 1 103 "three", .setHead 1 101, .revert 1 101 104 none none, .rename 1 "b.txt",
    .setWritable 1 true, .setHead 1 101]),
  ("no content changes in the trash", defaultChunkSize, [
    .createFolder 1 0 "F", .createFile 2 1 "a.txt", keepAll 2, w 2 101 "one", w 2 102 "two",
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
  ("create a file with content", defaultChunkSize, [
    cw 1 0 "a.txt" 101 "hello", w 1 102 "hello again", .createFolder 2 0 "F",
    .createFileWithContent 3 2 "b.md" false 103 "# B" md (some "First") (some "Jane Doe") false,
    cw 4 0 "empty" 104 "", cw 5 2 "same" 105 "hello", .setHead 1 101, w 1 106 "branch"]),
  ("create a file with content in chunks", 4, [
    cw 1 0 "a" 101 "abcd", cw 2 0 "b" 102 "abcdefghij", cw 3 0 "c" 103 "abcdefghij", cw 4 0 "d" 104 "äöü"]),
  ("create with content: the create checks come first", defaultChunkSize, [
    .createFolder 1 0 "F", .createFile 2 0 "a.txt", w 2 101 "x", .createFolder 3 0 "T", .softDelete 3,
    .createFile 4 0 "gone", purgeAt 4,
    -- each also breaks every check after its own
    cw 1 0 "a.txt" 101 "x" "bad", cw 101 0 "a.txt" 101 "x" "bad", cw 4 0 "a.txt" 101 "x" "bad",
    cw 5 0 "" 101 "x" "bad", cw 5 0 "a/b" 101 "x" "bad", cw 5 99 "a.txt" 101 "x" "bad",
    cw 5 2 "a.txt" 101 "x" "bad", cw 5 3 "a.txt" 101 "x" "bad", cw 5 0 "a.txt" 101 "x" "bad",
    cw 5 0 "a.txt" 4 "x" "bad", cw 5 0 "a.txt" 105 "x",
    -- the create checks pass: the write checks, in their order
    cw 5 0 "b.txt" 101 "x" "bad", cw 5 0 "b.txt" 5 "x" "bad", cw 5 0 "b.txt" 4 "x" "bad",
    .createFileWithContent 5 0 "b.txt" false 105 "x" "bad" none (some tooLongAuthor) false,
    .createFileWithContent 5 0 "b.txt" false 105 "x" txt none (some tooLongAuthor) false,
    cw 5 3 "b.txt" 105 "x",
    -- nothing was left behind: the same IDs and name work
    cw 5 0 "b.txt" 105 "x", cw 5 0 "c.txt" 106 "x", cw 6 0 "c.txt" 5 "x"]),
  ("create with content: inputs at their limits", defaultChunkSize, [
    cw 1 0 (longName 127 ++ "a") 101 "x", cw 2 0 (longName 128) 102 "x",
    cw 2 0 "m" 102 "x" ("text/" ++ chars 250 'x'), cw 3 0 "n" 103 "x" ("text/" ++ chars 251 'x'),
    .createFileWithContent 3 0 "c" false 103 "x" txt (some (chars 65536 'c')) none false,
    .createFileWithContent 4 0 "d" false 104 "x" txt (some (chars 65537 'c')) none false,
    .createFileWithContent 4 0 "e" false 104 "x" txt none (some (chars 1024 'a')) false,
    .createFileWithContent 5 0 "f" false 105 "x" txt none (some tooLongAuthor) false,
    .createFileWithContent 5 0 "g" false 105 "x" txt (some "") (some "") false]),
  ("create with content is nested at most 255 levels deep", defaultChunkSize, deepChain ++ [
    cw 1000 255 "f" 1001 "x" "bad", cw 1000 254 "f" 1001 "too deep?", cw 1002 255 "f" 1003 "x"]),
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
    s.versionTombstones.map (·.id)).foldl max 0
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
    s.versionTombstones.map (·.id)).foldl max 0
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
    else if r < 40 && !s.versionTombstones.isEmpty then pick (s.versionTombstones.map (·.id)) x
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
    else if kind < 975 then .createFile (maxId + 1) rootId (pick validNames x)
    else .createFileWithContent (maxId + 1) rootId (pick validNames x) false
      (if vid == maxId + 1 then maxId + 2 else vid) content mediaType comment createdBy false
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

def contentCodes : List String :=
  [.notFound, .idTaken, .hardDeleted, .notAFile, .inTrash, .notWritable, .invalidMediaType,
   .invalidText, .versionTooLong, .invalidName, .notAFolder, .nameTaken, .nestedTooDeep, .locked].map Error.code ++
  ["INVALID_RANGE"]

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
    .softDeleteVersion 1 101, .revert 1 101 104 none none, restoreVersionAt 1 101]),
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
  ("a new file keeps only its branch tips", [
    .createFile 1 0 "a.txt", w 1 101 "one", w 1 102 "two", w 1 103 "three", .setHead 1 101,
    .setHead 1 103, .revert 1 101 104 none none, w 1 105 "five"]),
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
    .setKeepCopies 1 (some 0), gcBlobsAt, emptyTrashAt, gcBlobsAt, gcBlobsAt])
]

/-- Random step of the version-trash slice: content and tree operations with
the trash of versions, pruning, emptying the trash and collecting content in
between. -/
def randomHistoryOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  if kind < 450 then return randomContentOp s x
  let files := (s.nodes.filter (·.kind == .file)).map (·.id)
  let maxId := (s.nodes.map (·.id) ++ s.versions.map (·.id) ++ s.tombstones ++
    s.versionTombstones.map (·.id)).foldl max 0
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
    if kind < 650 then .softDeleteVersion file version
    else if kind < 770 then restoreVersionAt file version
    else if kind < 880 then .setKeepCopies file keep
    else if kind < 940 then emptyTrashAt
    else gcBlobsAt
  return (op, x)

def historyCodes : List String :=
  [.notFound, .isRoot, .notAFile, .inTrash, .notInTrash, .notWritable, .isHead].map Error.code

/-! ### Previews -/

def bytesOf (s : String) : List UInt8 := s.toUTF8.toList

/-- Small stand-ins for images: the right magic number, then a few bytes. The
library never decodes them. -/
def png (n : Nat) : List UInt8 := [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] ++ bytesOf s!"IHDR {n}"
def jpeg (n : Nat) : List UInt8 := [0xFF, 0xD8, 0xFF, 0xE0] ++ bytesOf s!"JFIF {n}"
def webp (n : Nat) : List UInt8 := bytesOf "RIFF" ++ [12, 0, 0, 0] ++ bytesOf s!"WEBPVP8 {n}"
def gif : List UInt8 := bytesOf "GIF89a"
def wav : List UInt8 := bytesOf "RIFF" ++ [12, 0, 0, 0] ++ bytesOf "WAVEfmt "

def removePreviewsAt (node : Id) : Time → Op := fun _ => .removePreviews node

def previewScenarios : List (String × List (Time → Op)) := [
  ("previews of a node", [
    .createFile 1 0 "a.txt", .setPreview 1 (png 1) 64, .setPreview 1 (jpeg 1) 256,
    .setPreview 1 (png 2) 64, .setPreview 1 (png 2) 64, .setPreview 1 (webp 1) 1024,
    .setPreview 9 (png 1) 64, .createFolder 2 0 "F", .setPreview 2 (png 3) 64]),
  ("preview sizes and formats", [
    .createFile 1 0 "a", .setPreview 1 (png 1) 15, .setPreview 1 (png 1) 16,
    .setPreview 1 (png 1) 4096, .setPreview 1 (png 1) 4097, .setPreview 1 (png 1) 0,
    .setPreview 1 gif 32, .setPreview 1 [] 32, .setPreview 1 wav 32,
    .setPreview 1 ((png 1).take 7) 32, .setPreview 1 ((png 1).take 8) 32,
    .setPreview 1 ((jpeg 1).take 3) 48, .setPreview 1 ((jpeg 1).take 2) 48,
    .setPreview 1 ((webp 1).take 12) 64, .setPreview 1 ((webp 1).take 11) 64]),
  ("the first failing check wins for previews", [
    .createFile 1 0 "a", .setPreview 9 gif 1, .setPreview 1 gif 1, .setPreview 1 gif 16,
    .useAsContainerPreview 9, .useAsContainerPreview 0, removePreviewsAt 9]),
  ("the container preview", [
    .setPreview 0 (png 1) 128, .createFile 1 0 "main.doc", .setPreview 1 (png 2) 128,
    .setPreview 1 (jpeg 2) 512, .useAsContainerPreview 1, .useAsContainerPreview 1,
    .setPreview 1 (png 3) 128, .useAsContainerPreview 1, .createFile 2 0 "empty",
    .useAsContainerPreview 2, .useAsContainerPreview 2, .setPreview 0 (webp 1) 256]),
  ("previews go with their node", [
    .createFolder 1 0 "F", .createFile 2 1 "a.txt", .createFile 3 0 "b.txt",
    .setPreview 1 (png 1) 64, .setPreview 2 (png 2) 64, .setPreview 3 (png 3) 64, .softDelete 1,
    .setPreview 2 (jpeg 2) 256, .setWritable 3 false, .setPreview 3 (jpeg 3) 256, purgeAt 1,
    .setPreview 2 (png 2) 64, .softDelete 3, .setDeletable 3 false, emptyTrashAt,
    .setDeletable 3 true, emptyTrashAt, .createFile 4 0 "c.txt", .setPreview 4 (png 4) 32,
    .setPreview 4 (png 4) 64, removePreviewsAt 4, removePreviewsAt 4, removePreviewsAt 0,
    .setPreview 0 (png 5) 32, removePreviewsAt 0])
]

def images : List (List UInt8) := [png 1, png 2, jpeg 1, webp 1, gif, []]
def previewSizes : List Nat := [15, 16, 64, 256, 4096, 4097]

/-- Random step of the previews slice: preview operations with tree operations
in between. -/
def randomPreviewOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  if kind < 400 then return randomOp s x
  let ids := s.nodes.map (·.id)
  let maxId := (ids ++ s.tombstones).foldl max 0
  let (r, x1) := roll x; x := x1
  let node := if r < 80 then maxId + 3 else pick ids x
  let (_, x1) := roll x; x := x1
  let image := pick images x
  let (_, x1) := roll x; x := x1
  let size := pick previewSizes x
  let op : Time → Op :=
    if kind < 800 then .setPreview node image size
    else if kind < 900 then .useAsContainerPreview node
    else removePreviewsAt node
  return (op, x)

def previewCodes : List String := [.notFound, .isRoot, .invalidPreview].map Error.code

/-! ### Signatures -/

def verifyAt (sid : Id) : Time → Op := fun _ => .verify sid

/-- Text with every kind of character RFC 8785 treats differently. -/
def awkward : String := "say \"hi\" \\ back\x08\t\n\x0C\r \x01\x1F\x7F / é ✓ 😀"

def signatureScenarios : List (String × List (Time → Op)) := [
  ("sign a version", [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "hello", .write 1 102 "hello, world" md
      (some "Second draft") (some "Jane Doe <jane@example.com>"),
    .signVersion 1 101 201 (some "Jane") (pk 0), .signVersion 1 102 202 none (pk 1), verifyAt 201,
    verifyAt 202, .signVersion 1 102 203 (some "") (pk 2), verifyAt 203, .rename 1 "b.txt",
    w 1 103 "more", verifyAt 201, verifyAt 999]),
  ("payloads are canonical JSON", [
    .createFile 1 0 "a.txt", .write 1 101 awkward txt (some awkward) (some awkward),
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
    .createFile 1 0 "a.txt", w 1 101 "one", .signVersion 1 101 201 none (pk 0), w 1 102 "two",
    w 1 103 "three", verifyAt 201, .setKeepCopies 1 none, .setKeepCopies 1 (some 0),
    .softDeleteVersion 1 101, verifyAt 201, emptyTrashAt, verifyAt 201, w 1 104 "four",
    .signVersion 1 104 202 none (pk 0), purgeAt 1, verifyAt 202]),
  ("scheme cms is reserved: rows another program stored", [
    .createFile 1 0 "a.txt", w 1 101 "hello", .signVersion 1 101 201 (some "Jane") .cms,
    .signContainer 202 none .cms, .signVersion 1 101 203 none (pk 0), verifyAt 201, verifyAt 202,
    verifyAt 203, verifyAt 999, w 1 102 "more", verifyAt 201, purgeAt 1, verifyAt 201, verifyAt 202])
]

/-- Random step of the signatures slice: signing and verifying, with content
and tree operations in between. -/
def randomSignatureOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  if kind < 500 then return randomHistoryOp s x
  let files := (s.nodes.filter (·.kind == .file)).map (·.id)
  let maxId := (s.nodes.map (·.id) ++ s.versions.map (·.id) ++ s.tombstones ++
    s.versionTombstones.map (·.id) ++ s.signatures.map (·.id)).foldl max 0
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
    if kind < 750 then .signVersion file version sid signer key
    else if kind < 850 then .signContainer sid signer key
    else verifyAt toVerify
  return (op, x)

def signatureCodes : List String :=
  [.notFound, .idTaken, .hardDeleted, .invalidText, .notAFile, .inTrash, .unsupportedVersion].map Error.code

/-! ### Encryption -/

/-- The data key and `key_id` the random source gives the tests. -/
def testDataKey : List UInt8 := (List.range 32).map (·.toUInt8)
/-- `testDataKey` as the random source gives it. -/
def testData : DataKey := ⟨testDataKey, by simp [testDataKey]⟩
def testKeyId : Id := 0xa1b2c3d4

def pw (wid : Id) (text : String) (label : Option String := none) : Time → Op :=
  .addKey wid (.password text) label testData testKeyId
def rawKey (n : Nat) : List UInt8 := (List.range 32).map fun i => (255 - i - n).toUInt8
def raw (wid : Id) (key : List UInt8) : Time → Op := .addKey wid (.raw key) none testData testKeyId
def unlockPw (text : String) : Time → Op := fun _ => .unlock (.password text)
def unlockRaw (key : List UInt8) : Time → Op := fun _ => .unlock (.raw key)
def lockAt : Time → Op := fun _ => .lock
def removeKeyAt (wid : Id) : Time → Op := fun _ => .removeKey wid
def sealedFolder (id parent : Id) (name : String) : Time → Op := .createSealed .folder id parent name
def sealedFile (id parent : Id) (name : String) : Time → Op := .createSealed .file id parent name
def ws (file vid : Id) (content : String) (comment createdBy : Option String := none) : Time → Op :=
  .writeSealed file vid content txt comment createdBy

/-- The data key and `key_id` of a new data key (`rekey`). -/
def newDataKey (wid : Id) : DataKey := ⟨(List.range 32).map fun i => (i + wid).toUInt8, by simp⟩
def newKeyId (wid : Id) : Id := 0xb2c3d4e5 + wid

def sealAt (id : Id) : Time → Op := fun _ => .sealNode id
def rekeyPw (wid : Id) (text : String) (label : Option String := none) : Time → Op :=
  .rekey wid (.password text) label (newDataKey wid) (newKeyId wid)

def encryptionScenarios : List (String × List (Time → Op)) := [
  ("passwords and keys", [
    unlockPw "pw", sealedFile 1 0 "s", pw 10 "", pw 10 (chars 1025 'p'),
    raw 10 ((rawKey 0).take 31), pw 10 "pw" (some tooLongAuthor), pw 10 "pw" (some "main password"),
    pw 10 "other", raw 11 (rawKey 0), pw 12 (chars 1024 'p') (some ""), lockAt, pw 13 "x", removeKeyAt 10,
    unlockPw "wrong", unlockRaw (rawKey 1), unlockPw "pw", unlockPw "pw", removeKeyAt 99,
    removeKeyAt 10, removeKeyAt 12, removeKeyAt 11, lockAt, unlockPw "pw", unlockRaw (rawKey 0),
    .createFile 11 0 "x", .createFile 10 0 "x", lockAt, lockAt]),
  ("sealed names", [
    pw 10 "pw", sealedFolder 1 0 "Secret", .createFile 2 0 "Secret", sealedFile 2 0 "Secret",
    sealedFile 3 1 "a.txt", .createFile 4 1 "b.txt", sealedFile 5 1 "b.txt", lockAt,
    .createFile 5 1 "c.txt", .createFile 5 0 "c.txt", sealedFile 5 1 "d", .rename 3 "b",
    .rename 4 "x", .softDelete 3, .restore 3 none, unlockPw "pw", .restore 3 none, .rename 3 "b.txt",
    .rename 3 "e.txt", .rename 3 "e.txt", .move 4 0, sealedFolder 6 0 "Other", sealedFile 7 6 "e.txt",
    lockAt, .move 3 6, .move 7 1, .softDelete 7, .rename 7 "z", .move 7 1, unlockPw "pw",
    .rename 7 "z"]),
  ("move_as with sealed names", [
    pw 10 "pw", sealedFolder 1 0 "S", sealedFile 2 1 "s.txt", sealedFile 8 1 "t.txt",
    .createFolder 3 0 "P", .createFile 4 3 "p.txt", .createFolder 5 0 "Q", .createFile 6 5 "q.txt",
    .createFolder 7 0 "E", .createFolder 9 0 "T", .softDelete 9, lockAt,
    -- a sealed node's new name is sealed: the key even to keep the name, which move does not need
    .moveAs 2 7 "s.txt", .move 2 7, .moveAs 2 1 "s.txt",
    -- a plain name among sealed ones needs the key; among plain ones it does not
    .moveAs 4 1 "x", .moveAs 4 5 "x", .moveAs 4 5 "x2",
    -- the checks before the key
    .moveAs 2 1 "", .moveAs 2 9 "s", .moveAs 1 1 "x",
    -- a soft-deleted sealed node too
    .softDelete 8, .moveAs 8 5 "q.txt", unlockPw "pw", .moveAs 8 5 "q.txt",
    .moveAs 2 5 "q.txt", .moveAs 2 5 "new.txt", .moveAs 2 5 "new.txt", .moveAs 2 1 "new.txt"]),
  ("checks before the key", [
    pw 10 "pw", .createFolder 1 0 "F", .softDelete 1, lockAt, sealedFile 2 0 "", sealedFile 2 9 "a",
    sealedFile 2 1 "a", sealedFile 10 0 "a", sealedFile 2 0 "a", unlockPw "pw", sealedFile 2 0 "a",
    .createFile 3 0 "a", lockAt, .createFile 3 0 "a"]),
  ("sealing needs a key", [
    .createFile 1 0 "a.txt", sealedFile 2 0 "b", ws 1 101 "x", .createFolder 3 0 "F", pw 10 "pw",
    ws 1 101 "secret"]),
  ("sealed content", [
    pw 10 "pw", .createFile 1 0 "a.txt", keepAll 1, .setPreview 1 (png 1) 64,
    ws 1 101 "secret" (some "A comment") (some "Jane"), w 1 102 "plain", .revert 1 101 103 none none,
    .setPreview 1 (png 2) 128, .createFile 2 0 "b.txt", keepAll 2, ws 2 104 "secret", w 2 105 "secret",
    lockAt, .revert 1 101 106 none none, ws 1 106 "more", w 1 106 "plain again",
    .revert 1 102 107 none none, .setPreview 1 (png 3) 64, .setPreview 2 (png 3) 64,
    .signVersion 1 101 201 none (pk 0), .signVersion 1 102 201 none (pk 0),
    .signVersion 2 104 202 none (pk 0), verifyAt 202, unlockPw "pw", .signVersion 1 101 203 none (pk 0),
    lockAt, verifyAt 203, verifyAt 201, .useAsContainerPreview 1, .useAsContainerPreview 2,
    unlockPw "pw", .useAsContainerPreview 1, .useAsContainerPreview 1, verifyAt 203]),
  ("the first failing check wins for sealed content", [
    pw 10 "pw", .createFile 1 0 "a.txt", ws 1 101 "x", lockAt, ws 1 101 "y", ws 1 102 "y" none (some tooLongAuthor),
    ws 9 102 "y", .setWritable 1 false, ws 1 102 "y", .revert 1 101 102 none none,
    .setWritable 1 true, ws 1 102 "y", .softDelete 1, ws 1 102 "y"]),
  ("removing a node keeps the key", [
    pw 10 "pw", sealedFolder 1 0 "S", sealedFile 2 1 "f", ws 2 101 "x", purgeAt 1, gcBlobsAt,
    lockAt, .createFile 3 0 "plain", unlockRaw (rawKey 0), unlockPw "pw", raw 11 (rawKey 0),
    removeKeyAt 10, lockAt, unlockPw "pw", unlockRaw (rawKey 0)]),
  ("sealing what is there", [
    .createFolder 1 0 "F", .createFile 2 1 "a.txt", keepAll 2, .write 2 101 "x" txt (some "c") none,
    w 2 102 "y", .setPreview 2 (png 1) 64, .setPreview 1 (png 2) 32, .createFile 3 0 "b", w 3 103 "x",
    sealAt 1, pw 10 "pw", sealAt 9, sealAt 1, sealAt 1, lockAt, sealAt 1, sealAt 3, unlockPw "pw",
    .signVersion 3 103 201 none (pk 0), sealAt 0, .createFile 4 1 "c", w 4 104 "y", sealAt 4,
    .softDelete 4, .createFile 5 0 "d", w 5 105 "z", .signVersion 5 105 202 none (pk 0), sealAt 1,
    w 2 106 "plain again", .setPreview 2 (png 3) 128, sealAt 2]),
  ("create with content, sealed", [
    .createFileWithContent 1 0 "a" true 101 "x" txt none none false,
    .createFileWithContent 1 0 "a" false 101 "x" txt none none true,
    .createFileWithContent 1 0 "a" false 101 "x" txt none none false, pw 10 "pw",
    .createFileWithContent 2 0 "s" true 102 "secret" txt (some "c") (some "a") true,
    .createFileWithContent 3 0 "n" true 103 "plain" txt none none false,
    .createFolder 4 0 "P", .createFileWithContent 5 4 "c" false 105 "secret" md (some "c") none true,
    .createFileWithContent 6 4 "d" false 106 "secret" txt none none false, lockAt,
    -- the create checks first: the sealed name needs the key, before the name is compared
    .createFileWithContent 7 0 "s" true 107 "x" "bad" none none false,
    .createFileWithContent 7 4 "c" true 107 "x" "bad" none none true,
    -- a plain name among sealed ones needs the key
    .createFileWithContent 7 0 "z" false 107 "x" txt none none false,
    -- among plain names: the name is taken before the content needs the key
    .createFileWithContent 7 4 "c" false 107 "x" txt none none true,
    -- the write checks: the arguments before the key
    .createFileWithContent 7 4 "e" false 107 "x" "bad" none none true,
    .createFileWithContent 7 4 "e" false 107 "x" txt none (some tooLongAuthor) true,
    .createFileWithContent 7 4 "e" false 107 "x" txt none none true,
    .createFileWithContent 7 4 "e" false 107 "plain" txt none none false, unlockPw "pw",
    .createFileWithContent 8 4 "f" true 108 "secret" txt none (some "b") true]),
  ("a new data key", [
    rekeyPw 20 "new", pw 10 "pw", raw 11 (rawKey 0), sealedFile 1 0 "s", ws 1 101 "secret" (some "c"),
    .createFile 2 0 "p", w 2 102 "plain", .signVersion 2 102 201 none (pk 0), lockAt, rekeyPw 20 "new",
    unlockPw "pw", rekeyPw 10 "new", rekeyPw 20 "", rekeyPw 20 "new" (some tooLongAuthor),
      rekeyPw 20 "new" (some (chars 1024 'a')), lockAt, unlockPw "pw", unlockRaw (rawKey 0), unlockPw "new",
    .signVersion 1 101 202 none (pk 0), rekeyPw 21 "newer", verifyAt 202, purgeAt 1, rekeyPw 1 "newer", rekeyPw 21 "newer",
    unlockPw "newer", rekeyPw 21 "again", rekeyPw 22 "again"]),
  ("scheme cms: a sealed version needs the key first", [
    pw 10 "pw", sealedFile 1 0 "s", ws 1 101 "secret" (some "c"), .signVersion 1 101 201 none .cms, lockAt,
    verifyAt 201, unlockPw "pw", verifyAt 201])
]

/-- Scenarios of the encryption slice with their chunk size. The order of the
random draws (conformance/README.md) shows only in the stored bytes, which
`make conformance-cross` compares across the implementations: rows are created
in another order than that of their IDs, content has several chunks, and
nodes and versions several previews, comments and authors. -/
def encryptionChunkScenarios : List (String × Nat × List (Time → Op)) := [
  ("the order of random draws", 4, [
    pw 10 "pw", .createFolder 7 0 "B", .createFolder 5 0 "A", .createFile 9 7 "z", .createFile 3 5 "y",
    .createFile 4 7 "x", keepAll 9, keepAll 3, .write 9 109 "content of nine" txt (some "c9") (some "a9"),
    .write 3 103 "three" txt (some "c3") none, .write 9 108 "nine again" txt none (some "b9"),
    w 4 104 "four", .setPreview 9 (png 1) 128, .setPreview 9 (png 2) 32, .setPreview 3 (png 3) 64,
    .setPreview 7 (png 4) 16, .setPreview 0 (png 5) 256, sealAt 7, sealAt 0, .createFile 2 0 "q",
    .setPreview 2 (png 6) 64, .setPreview 2 (png 7) 16, ws 2 102 "sealed two" (some "c2") (some "a2"),
    sealedFile 1 0 "p", .setPreview 2 (png 8) 32, .revert 9 109 110 (some "rc") (some "ra"),
    .copy 7 0 (some "B2") [20, 21, 121, 22, 122], .useAsContainerPreview 9, .rename 1 "p2",
    .softDelete 1, .restore 1 (some "p3"), rekeyPw 30 "new", raw 31 (rawKey 0), rekeyPw 32 "newer"])
]

def passwords : List Secret := [.password "pw", .password "other", .password "", .raw (rawKey 0), .raw [1, 2]]

/-- Random step of the encryption slice: keys, locking, sealed names and
content, with every other operation in between. -/
def randomEncryptionOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  if kind < 450 then return randomSignatureOp s x
  let maxId := (s.nodes.map (·.id) ++ s.versions.map (·.id) ++ s.tombstones ++
    s.versionTombstones.map (·.id) ++ s.signatures.map (·.id) ++ s.keys.map (·.id)).foldl max 0
  let (r, x1) := roll x; x := x1
  let newId := if r < 50 && !s.keys.isEmpty then pick (s.keys.map (·.id)) x else maxId + 1
  let (_, x1) := roll x; x := x1
  let secret := pick passwords x
  let folders := (s.nodes.filter (·.kind != .file)).map (·.id)
  let files := (s.nodes.filter (·.kind == .file)).map (·.id)
  let (_, x1) := roll x; x := x1
  let parent := pick folders x
  let (_, x1) := roll x; x := x1
  let name := pick (validNames ++ ["", "a/b"]) x
  let (r, x1) := roll x; x := x1
  let file := if files.isEmpty || r < 50 then maxId + 5 else pick files x
  let (_, x1) := roll x; x := x1
  let content := pick contents x
  let (_, x1) := roll x; x := x1
  let note := pick notes x
  let (r, x1) := roll x; x := x1
  let toRemove := if s.keys.isEmpty || r < 100 then maxId + 9 else pick (s.keys.map (·.id)) x
  let op : Time → Op :=
    if kind < 520 then .addKey newId secret none testData testKeyId
    else if kind < 600 then fun _ => .unlock secret
    else if kind < 660 then lockAt
    else if kind < 700 then removeKeyAt toRemove
    else if kind < 780 then .createSealed .folder newId parent name
    else if kind < 820 then .createSealed .file newId parent name
    else if kind < 860 then .createFileWithContent newId parent name (r % 2 == 0) (newId + 1) content txt note note
      (kind % 2 == 0)
    else if kind < 940 then .writeSealed file newId content txt note note
    else if kind < 990 then sealAt (pick (s.nodes.map (·.id)) x)
    else rekeyPw newId (if r < 500 then "pw" else "other")
  return (op, x)

def encryptionCodes : List String :=
  [.notEncrypted, .locked, .wrongKey, .lastKey, .invalidKey, .idTaken, .invalidText, .nameTaken, .notFound,
   .inTrash, .notWritable, .invalidName, .signed, .hardDeleted].map Error.code

/-! ### Copies -/

def copyAt (id parent : Id) (name : Option String) (ids : List Id) : Time → Op := .copy id parent name ids

def copyScenarios : List (String × List (Time → Op)) := [
  ("copy a file", [
    .createFile 1 0 "a.txt", keepAll 1, w 1 101 "one", .write 1 102 "two" txt (some "c") (some "Jane"),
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
    copyAt 1 0 (some "G") [14, 15, 115]])
]

/-- A random copy: of an existing node, usually with exactly the IDs it needs. -/
def randomCopyOp (s : State) (x : Nat) : (Time → Op) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  if kind < 600 then return randomContentOp s x
  let maxId := (s.nodes.map (·.id) ++ s.versions.map (·.id) ++ s.tombstones ++
    s.versionTombstones.map (·.id)).foldl max 0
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

/-! ### Byte ranges and writes in pieces

Reading changes nothing, so a read is a step of the tests but not an `Op`. A
write in pieces is `write` with its content split: the implementations stream
it (SPECIFICATION 3.1), and the result must be the one `write` gives. -/

inductive Step where
  | op (o : Op)
  /-- Bytes `start` up to `stop` (`none`: the end) of the file's current
  version or of `version` (`State.readRange`). -/
  | readRange (file : Id) (version : Option Id) (start : Int) (stop : Option Int)
  /-- `write` (`writeSealed` if `sealed`) of the pieces' concatenation, with
  no comment and no author. -/
  | writePieces (sealed : Bool) (file vid : Id) (pieces : List String) (now : Time)
  /-- `createFileWithContent` of the pieces' concatenation, with no comment
  and no author: the streamed creation. -/
  | createPieces (id parent : Id) (name : String) (nameSealed : Bool) (vid : Id) (pieces : List String)
      (mediaType : String) (sealed : Bool) (now : Time)
  /-- A full-text search (`search`): the hits as a set, by ID. -/
  | search (query : String) (limit : Nat)
  /-- A statement another program runs on the container. Only statements that
  change nothing the dump shows: the search index. -/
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
  | .writePieces sealed file vid pieces now => do
    let content := String.join pieces
    let op := if sealed then Op.writeSealed file vid content txt none none now
      else Op.write file vid content txt none none now
    let r' ← r.step caseName op
    unless r'.errors.length == r.errors.length do
      throw s!"a write in pieces fails in case '{caseName}'"
    let last := Json.mkObj (stepJson r.state op ++
      [("pieces", Json.arr (pieces.map toJson).toArray), ("expect", toJson "ok")])
    return { r' with steps := r'.steps.pop.push last }
  | .createPieces id parent name nameSealed vid pieces mediaType sealed now => do
    -- all checks run before the first piece is read, in the order of
    -- `createFileWithContent`, and none depends on the content: a failing
    -- case fails as `createFileWithContent` does
    let op := Op.createFileWithContent id parent name nameSealed vid (String.join pieces) mediaType none none
      sealed now
    let r' ← r.step caseName op
    let expect := if r'.errors.length == r.errors.length then "ok" else r'.errors.headD ""
    let last := Json.mkObj (stepJson r.state op ++
      [("pieces", Json.arr (pieces.map toJson).toArray), ("expect", toJson expect)])
    return { r' with steps := r'.steps.pop.push last }
  | .readRange file version start stop =>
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
  | .sql stmt =>
    return { r with steps := r.steps.push (Json.mkObj [("op", toJson "sql"), ("sql", toJson stmt),
      ("expect", toJson "ok")]) }

def runSteps (name : String) (steps : List (Time → Step)) (chunkSize := defaultChunkSize) :
    Except String (Json × List String) := do
  let mut r : Run := { state := State.empty created chunkSize }
  let mut now := created
  for step in steps do
    now := now + 1000
    r ← r.runStep name (step now)
  return (caseJson name chunkSize r, r.errors)

def wp (file vid : Id) (pieces : List String) (sealed := false) : Time → Step :=
  .writePieces sealed file vid pieces

def cp (id parent : Id) (name : String) (vid : Id) (pieces : List String) (mediaType := txt)
    (sealed := false) (nameSealed := false) : Time → Step :=
  .createPieces id parent name nameSealed vid pieces mediaType sealed

/-- Byte ranges and writes in pieces, with their chunk size. -/
def rangeScenarios : List (String × Nat × List (Time → Step)) := [
  ("read byte ranges", 4, [
    -- 10 bytes in chunks of 4, 4 and 2
    o (.createFile 1 0 "a.txt"), o (keepAll 1), o (w 1 101 "abcdefghij"),
    rr 1 0 none, rr 1 0 (some 10), rr 1 0 (some 4), rr 1 0 (some 1), rr 1 2 (some 7), rr 1 3 (some 9),
    rr 1 4 (some 8), rr 1 5 (some 6), rr 1 8 (some 10), rr 1 9 none, rr 1 6 none,
    -- length 0: at the start, in the middle, at a chunk boundary, at the end
    rr 1 0 (some 0), rr 1 5 (some 5), rr 1 4 (some 4), rr 1 10 none, rr 1 10 (some 10),
    -- outside the content
    rr 1 11 none, rr 1 11 (some 11), rr 1 0 (some 11), rr 1 10 (some 11), rr 1 5 (some 4),
    rr 1 (-1) none, rr 1 (-1) (some 3), rr 1 0 (some (-1)),
    -- an older version, and a range that splits a character
    o (w 1 102 "äöü ✓"), rr 1 1 (some 3), rr 1 7 none, rr 1 2 (some 6) (some 101), rr 1 0 none (some 102),
    rr 1 10 (some 11) (some 101)]),
  ("read byte ranges: the file and version come first", 4, [
    o (.createFolder 1 0 "F"), o (.createFile 2 1 "a.txt"), o (.createFile 3 0 "b.txt"),
    o (keepAll 2), o (w 2 101 "abcdefghij"), o (w 3 102 "xyz"), o (w 2 103 "second"),
    rr 9 0 none, rr 9 (-1) none, rr 1 0 none, rr 1 (-1) none, rr 0 0 none,
    rr 2 0 none (some 102), rr 2 0 none (some 999), rr 2 (-1) none (some 999),
    -- a file without content reads as empty
    o (.createFile 4 0 "empty"), rr 4 0 none, rr 4 0 (some 0), rr 4 1 none, rr 4 0 (some 1), rr 4 (-1) none,
    rr 4 0 none (some 101),
    -- the trash does not stop reading
    o (.softDeleteVersion 2 101), rr 2 2 (some 5) (some 101), o (.softDelete 1), rr 2 0 none,
    rr 2 4 (some 8) (some 101),
    -- a hard-deleted file or version is gone
    o emptyTrashAt, rr 2 0 none (some 101), o (purgeAt 3), rr 3 0 none, rr 3 0 none (some 102)]),
  ("read byte ranges of sealed content", 4, [
    o (pw 10 "pw"), o (sealedFile 1 0 "s.txt"), o (keepAll 1), o (ws 1 101 "abcdefghij"),
    o (.createFile 2 0 "plain.txt"), o (w 2 102 "abcdefghij"),
    rr 1 0 none, rr 1 2 (some 7), rr 1 4 (some 8), rr 1 10 none, rr 1 11 none,
    o (ws 1 103 "klm"), rr 1 1 none, rr 1 3 (some 9) (some 101),
    o lockAt, rr 1 2 (some 7), rr 1 (-1) none, rr 1 0 none (some 101), rr 1 11 none, rr 2 2 (some 7),
    rr 9 0 none, o (unlockPw "pw"), rr 1 0 (some 3), rr 1 0 (some 4) (some 101),
    -- content sealed later reads the same
    o (sealAt 2), rr 2 3 (some 9), o lockAt, rr 2 3 (some 9)]),
  ("write in pieces", 4, [
    o (.createFile 1 0 "a.txt"), o (keepAll 1),
    wp 1 101 ["ab", "cdefg", "", "hij"], rr 1 0 none, rr 1 3 (some 9),
    wp 1 102 ["abcd", "efgh"], rr 1 0 none,
    wp 1 103 ["a", "b", "c", "d", "e", "f", "g", "h", "i"],
    wp 1 104 ["abcdefghijklmnopq"], rr 1 12 none,
    wp 1 105 [], rr 1 0 none, wp 1 106 ["", ""],
    -- the same content as another version is stored once
    o (.createFile 2 0 "b.txt"), wp 2 107 ["abc", "defghij"], o (w 2 108 "abcdefgh"),
    wp 2 109 ["ä", "öü ✓"], rr 2 0 none]),
  ("write sealed content in pieces", 4, [
    o (pw 10 "pw"), o (.createFile 1 0 "a.txt"), o (keepAll 1),
    wp 1 101 ["ab", "cdefg", "", "hij"] true, rr 1 0 none, rr 1 3 (some 9),
    wp 1 102 ["abcd", "efgh"] true, wp 1 103 [] true, o (w 1 104 "abcdefghij"),
    wp 1 105 ["abcdefghij"] true, o lockAt, rr 1 0 none, rr 1 0 none (some 104)]),
  ("create a file in pieces", 4, [
    cp 1 0 "a.txt" 101 ["ab", "cdefg", "", "hij"], rr 1 0 none, rr 1 3 (some 9),
    cp 2 0 "b.txt" 102 [], rr 2 0 none, cp 3 0 "c.txt" 103 ["abcd", "efgh"],
    -- the same content as another version is stored once
    cp 4 0 "d.txt" 104 ["abcdefghij"], cp 5 0 "e.txt" 105 ["ä", "öü ✓"] md, rr 5 0 none,
    -- the checks of create_file_with_content, in its order; a failure leaves no file
    o (.createFolder 6 0 "F"), o (.softDelete 6), o (purgeAt 3),
    cp 1 9 "" 101 ["a"], cp 3 9 "" 101 ["a"], cp 7 9 "" 101 ["a"], cp 7 9 "x" 101 ["a"],
    cp 7 1 "x" 101 ["a"], cp 7 6 "x" 101 ["a"], cp 7 0 "a.txt" 101 ["a"], cp 7 0 "x" 101 ["a"],
    cp 7 0 "x" 103 ["a"], cp 7 0 "x" 107 ["a"] "bad", cp 7 0 "x" 107 ["a", "b"] txt true,
    cp 7 0 "x" 107 ["a", "b"] txt false true, cp 7 0 "x" 107 ["a", "b"], rr 7 0 none]),
  ("create a sealed file in pieces", 4, [
    o (pw 10 "pw"), cp 1 0 "s.txt" 101 ["ab", "cdefg", "", "hij"] txt true true, rr 1 0 none,
    cp 2 0 "t.txt" 102 ["abcdefghij"] txt true, cp 3 0 "u.txt" 103 [] txt false true,
    o lockAt, rr 1 2 (some 7), cp 4 0 "v.txt" 104 ["x"] txt true, cp 4 0 "v.txt" 104 ["x"] txt false true,
    cp 4 0 "v.txt" 104 ["x"] "bad" true, o (unlockPw "pw"), cp 4 0 "v.txt" 104 ["x", "y"] txt true true])
]

/-! ### Metadata: node properties, the register of extension tables, search

Search is a read, like a byte range: a `search` step lists the hits the
model's reference matcher finds, as a set. The queries are plain ASCII words,
on which FTS5 and the reference agree. -/

def np (id : Id) (key value : String) : Time → Step := fun _ => .op (.setNodeProperty id key value)
def rnp (id : Id) (key : String) : Time → Step := fun _ => .op (.removeNodeProperty id key)
def reg (name purpose : String) (owner : Option String := none) : Time → Step :=
  fun t => .op (.registerExtension name purpose owner t)
def unreg (name : String) : Time → Step := fun _ => .op (.removeExtension name)
def srch (query : String) (limit := defaultSearchLimit) : Time → Step := fun _ => .search query limit
def sqlAt (stmt : String) : Time → Step := fun _ => .sql stmt

/-- The same as operations, for merge cases. -/
def npOp (id : Id) (key value : String) : Time → Op := fun _ => .setNodeProperty id key value
def rnpOp (id : Id) (key : String) : Time → Op := fun _ => .removeNodeProperty id key
def regOp (name purpose : String) (owner : Option String := none) : Time → Op := .registerExtension name purpose owner
def unregOp (name : String) : Time → Op := fun _ => .removeExtension name

/-- `n` bytes of `ä` (two bytes each) and, if `n` is odd, one `a`. -/
def bytesOfUmlauts (n : Nat) : String := longName (n / 2) ++ (if n % 2 == 1 then "a" else "")

/-- An `INSERT` of a row for node `id` into the search index, as a damaged or
foreign index could hold. -/
def ghostRow (id : Id) (name : String) : String :=
  s!"INSERT INTO cache_search (name, node_id) VALUES ('{name}', x'{uuid id}')"

def metadataScenarios : List (String × List (Time → Step)) := [
  ("node properties", [
    o (.createFolder 1 0 "Docs"), o (.createFile 2 1 "a.txt"),
    np 2 "title" "Invoice", np 1 "description" "All documents", np 0 "purpose" "the root may carry properties",
    np 2 "title" "Invoice 2026", np 2 "title" "Invoice 2026", np 2 "Title" "keys are case-sensitive",
    np 2 "tags" "[\"invoice\",\"2026\"]", np 2 "empty" "",
    rnp 2 "title", rnp 2 "title", rnp 2 "missing", rnp 0 "purpose",
    np 9 "title" "x", rnp 9 "title", np 9 "" "x", np 9 "k" (chars 65537 'v')]),
  ("node property limits", [
    o (.createFile 1 0 "a.txt"),
    np 1 "" "x", np 1 (chars 255 'k') "x", np 1 (chars 256 'k') "x",
    np 1 (bytesOfUmlauts 255) "x", np 1 (bytesOfUmlauts 256) "x",
    np 1 "v" (chars 65536 'v'), np 1 "w" (chars 65537 'v'),
    np 1 "u" (bytesOfUmlauts 65536), np 1 "u2" (bytesOfUmlauts 65537),
    np 1 "" (chars 65537 'v'), np 1 (chars 256 'k') (chars 65537 'v')]),
  ("node properties do not change the node", [
    o (.createFolder 1 0 "F"), o (.createFile 2 1 "a.txt"), o (w 2 102 "x"),
    o (.setWritable 2 false), np 2 "title" "read-only files take properties",
    o (.softDelete 1), np 2 "description" "so do nodes in the trash", np 1 "title" "and soft-deleted ones",
    rnp 2 "title", o (.restore 1 none),
    o (pw 10 "pw"), o (sealedFile 3 0 "secret.txt"), np 3 "title" "plain text on a sealed node",
    o lockAt, np 3 "description" "no key needed", rnp 3 "title"]),
  ("hard delete removes node properties", [
    o (.createFolder 1 0 "F"), o (.createFile 2 1 "a.txt"), o (.createFile 3 0 "b.txt"),
    o (.createFile 4 0 "c.txt"),
    np 1 "title" "folder", np 2 "title" "inside", np 3 "title" "kept", np 4 "title" "trashed",
    o (purgeAt 1), np 2 "title" "gone", o (.softDelete 4), o emptyTrashAt, rnp 4 "title"]),
  ("copies take node properties", [
    o (.createFolder 1 0 "F"), o (.createFile 2 1 "a.txt"), o (w 2 102 "x"), o (.createFile 3 1 "b.txt"),
    np 1 "title" "folder", np 2 "title" "file", np 2 "tags" "[\"x\"]",
    o (copyAt 1 0 (some "G") [11, 12, 13, 14]), o (copyAt 2 0 none [21, 22])]),
  ("the register of extension tables", [
    reg "x_acme_invoices" "One row per invoice; node_id is the invoice file." (some "ACME Books 2.1"),
    reg "x_acme_invoices" "One row per invoice; node_id is the invoice file." (some "ACME Books 2.1"),
    reg "x_acme_invoices" "One row per invoice." (some "ACME Books 2.1"),
    reg "x_acme_invoices" "One row per invoice." none,
    reg "x_acme_invoices" "One row per invoice." (some ""),
    reg "cache_thumbnails" "Derived: may be dropped at any time.",
    reg "x_planned" "Registered before the table exists.",
    unreg "x_planned", unreg "x_planned", unreg "x_never", unreg "not a table name",
    reg "x_planned" "Registered again."]),
  ("extension table names", [
    reg "" "p", reg "x_" "p", reg "cache_" "p", reg "X_a" "p", reg "x_A" "p", reg "y_a" "p", reg "x-a" "p",
    reg "x_ä" "p", reg "xa" "p", reg "x_a b" "p", reg "nodes" "p", reg "cache" "p", reg "x_a;" "p",
    reg "x_a" "p", reg "x__" "p", reg "x_0" "p", reg "cache_search" "p",
    reg ("x_" ++ chars 253 'a') "p", reg ("x_" ++ chars 254 'a') "p",
    reg "bad" "", reg "bad" "p" (some (chars 1025 'o'))]),
  ("extension purpose and owner limits", [
    reg "x_a" "", reg "x_a" (chars 65536 'p'), reg "x_b" (chars 65537 'p'),
    reg "x_c" (bytesOfUmlauts 65536), reg "x_d" (bytesOfUmlauts 65537),
    reg "x_e" "p" (some (chars 1024 'o')), reg "x_f" "p" (some (chars 1025 'o')),
    reg "x_g" "p" (some (bytesOfUmlauts 1025)), reg "x_h" "" (some (chars 1025 'o'))]),
  ("search: names, properties and content", [
    o (.createFolder 1 0 "Invoices"), o (.createFile 2 1 "march.txt"), o (w 2 102 "Total due: 300 EUR"),
    o (.createFile 3 0 "notes.md"), o (w 3 103 "meeting notes about the budget" md),
    np 3 "tags" "[\"budget\",\"2026\"]", np 1 "description" "Invoices from suppliers",
    np 2 "title" "March invoice", np 2 "purpose" "Keep for ten years", np 2 "language" "german",
    srch "invoice", srch "invoices", srch "budget", srch "2026", srch "march txt", srch "EUR 300",
    srch "budget invoice", srch "MEETING", srch "notes", srch "md", srch "ten years", srch "german",
    srch "nothing", srch "Invoices march"]),
  ("search: the trash and the root", [
    o (.createFolder 1 0 "Archive"), o (.createFile 2 1 "report.txt"), o (w 2 102 "yearly report"),
    np 0 "title" "root title", srch "root", srch "report",
    o (.softDelete 1), srch "report", srch "archive", o (.restore 1 none), srch "report",
    o (.softDelete 2), srch "yearly", o (.restore 2 none), srch "yearly",
    o (purgeAt 1), srch "report", srch "archive"]),
  ("search: media types", [
    o (cw 1 0 "a" 101 "alpha" "text/plain; charset=utf-8"), o (cw 2 0 "b" 102 "bravo" "application/json"),
    o (cw 3 0 "c" 103 "charlie" "application/ld+json"), o (cw 4 0 "d" 104 "delta" "image/svg+xml"),
    o (cw 5 0 "e" 105 "echo" "application/octet-stream"), o (cw 6 0 "f" 106 "foxtrot" "image/png"),
    o (cw 7 0 "g" 107 "golf" "TEXT/Plain"), o (cw 8 0 "h" 108 "hotel" "application/yaml"),
    o (cw 9 0 "i" 109 "india" "application/toml"), o (cw 10 0 "j" 110 "juliet" "application/javascript"),
    o (cw 11 0 "k" 111 "kilo" "application/xml"), o (cw 12 0 "l" 112 "lima" "text/markdown; charset=utf-8"),
    o (cw 13 0 "m" 113 "mike" "application/jsonx"), o (cw 14 0 "n" 114 "november" "application/vnd.x+json;v=1"),
    srch "alpha", srch "bravo", srch "charlie", srch "delta", srch "echo", srch "foxtrot", srch "golf",
    srch "hotel", srch "india", srch "juliet", srch "kilo", srch "lima", srch "mike", srch "november",
    -- a new version of another type
    o (w 5 115 "echo" txt), srch "echo", o (w 1 116 "alpha" "image/png"), srch "alpha"]),
  ("search: sealed names and content", [
    o (pw 10 "pw"), o (sealedFolder 1 0 "Secret"), o (.createFile 2 1 "visible.txt"), o (w 2 102 "plain words"),
    o (sealedFile 3 0 "hidden.txt"), np 3 "title" "hidden title",
    o (.createFile 4 0 "sealedcontent.txt"), o (ws 4 104 "secret words"),
    srch "hidden", srch "visible", srch "secret", srch "sealedcontent", srch "words",
    o lockAt, srch "visible", srch "secret", srch "words",
    o (unlockPw "pw"), o (.createFile 5 0 "later.txt"), o (w 5 105 "secret words"), o (sealAt 5), srch "secret",
    srch "later"]),
  ("search: changes are found", [
    o (.createFile 1 0 "draft.txt"), o (keepAll 1), o (w 1 101 "first words"), srch "first", srch "draft",
    o (.rename 1 "final.txt"), srch "draft", srch "final",
    np 1 "title" "Quarterly report", srch "quarterly", np 1 "title" "Annual report", srch "quarterly",
    srch "annual", o (w 1 102 "second words"), srch "first", srch "second",
    rnp 1 "title", srch "annual", o (.setHead 1 101), srch "first", srch "second",
    o (.createFolder 2 0 "Box"), o (.move 1 2), srch "final", o (.createFile 3 2 "other.txt"), srch "box"]),
  ("search: queries and limits", [
    o (.createFile 1 0 "one.txt"), o (.createFile 2 0 "two.txt"),
    srch "", srch " ", srch "   ", srch (chars 4096 'a'), srch (chars 4097 'a'),
    srch "\"unclosed", srch "a.b", srch "(a",
    srch "one" 0, srch "one" 1001, srch "one" 1, srch "txt" 1000, srch "one" 1000,
    srch "" 0, srch (chars 4097 'a') 1001]),
  ("search: a damaged index is rebuilt", [
    o (.createFile 1 0 "real.txt"), srch "real",
    sqlAt (ghostRow 99 "ghost"), srch "ghost", srch "real",
    sqlAt "UPDATE cache_search SET name = 'renamed elsewhere'", srch "renamed", srch "real",
    sqlAt "DROP TABLE cache_search", srch "real",
    sqlAt "DROP TABLE cache_search", sqlAt "CREATE TABLE cache_search (name TEXT, node_id BLOB)",
    sqlAt "INSERT INTO cache_search VALUES ('ghost', x'00000000000000000000000000000063')", srch "ghost",
    srch "real",
    sqlAt ("DROP TABLE cache_search"),
    sqlAt ("CREATE VIRTUAL TABLE cache_search USING fts5(name, node_id UNINDEXED)"),
    sqlAt (ghostRow 99 "ghost"), srch "ghost", srch "real"])
]

/-- Queries of the random metadata cases: words that names, properties and
contents of the random steps hold, and some they do not. -/
def randomQueries : List String := ["a", "b", "docs", "notes", "md", "hello", "world", "longer", "bytes",
  "invoice", "draft", "nothing", "hello world", "a b"]
def propertyKeys : List String := ["title", "description", "purpose", "tags", "language", ""]
def propertyValues : List String := ["invoice", "a draft", "hello", "[\"docs\",\"2026\"]", "", "notes for b"]

/-- Random step of the metadata slice: node properties and searches, with
content and tree operations in between. -/
def randomMetadataStep (s : State) (x : Nat) : (Time → Step) × Nat := Id.run do
  let mut x := x
  let (kind, x1) := roll x; x := x1
  if kind < 450 then
    let (op, x') := randomContentOp s x
    return (fun t => .op (op t), x')
  let ids := s.nodes.map (·.id)
  let maxId := (s.nodes.map (·.id) ++ s.versions.map (·.id) ++ s.tombstones ++
    s.versionTombstones.map (·.id)).foldl max 0
  let (r, x1) := roll x; x := x1
  let node := if r < 60 then maxId + 3 else pick ids x
  let (_, x1) := roll x; x := x1
  let key := pick propertyKeys x
  let (_, x1) := roll x; x := x1
  let value := pick propertyValues x
  let (_, x1) := roll x; x := x1
  let query := pick randomQueries x
  let step : Time → Step :=
    if kind < 700 then np node key value
    else if kind < 800 then rnp node key
    else if kind < 820 then reg (pick ["x_a", "cache_b", "x_A"] x) (pick ["p", "q", ""] x)
    else srch query maxSearchLimit
  return (step, x)

def runRandomSteps (name : String) (seed : Nat) (chunkSize := defaultChunkSize) (steps : Nat := 40) :
    Except String (Json × List String) := do
  let mut r : Run := { state := State.empty created chunkSize }
  let mut now := created
  let mut x := nextRand (seed + 1)
  for _ in [0:steps] do
    now := now + 1000
    let (step, x') := randomMetadataStep r.state x
    x := x'
    r ← r.runStep name (step now)
  return (caseJson name chunkSize r, r.errors)

def metadataCodes : List String :=
  [.notFound, .invalidProperty, .invalidTable, .invalidQuery].map Error.code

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

/-! ### Crypto vectors

The cryptographic primitives are not modelled; every implementation checks its
own against these published vectors. -/

/-- RFC 8032, section 7.1, tests 1 to 3: private key (seed), public key,
message, signature, all hex. -/
def ed25519Vectors : List (String × String × String × String × String) := [
  ("RFC 8032, 7.1, TEST 1", (testKeys[0]!).1, (testKeys[0]!).2, "",
   "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"),
  ("RFC 8032, 7.1, TEST 2", (testKeys[1]!).1, (testKeys[1]!).2, "72",
   "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"),
  ("RFC 8032, 7.1, TEST 3", (testKeys[2]!).1, (testKeys[2]!).2, "af82",
   "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a")]

/-- Ed25519 verification edge cases (SPECIFICATION 2.10): source, what the case
tests, public key, message, signature (hex), and whether libsodium's
`crypto_sign_verify_detached` accepts the signature. The first twelve are the
cases of "Taming the many EdDSAs" (Chalkias, Garillot, Nikolaenko, 2020;
github.com/novifinancial/ed25519-speccheck, cases.json); the others were built
with curve25519-dalek. Every expected value was checked with libsodium 1.0.18. -/
def ed25519VerifyVectors : List (String × String × String × String × String × Bool) :=
  let taming (n : Nat) := s!"Taming the many EdDSAs, case {n}"
  let dalek := "built with curve25519-dalek"
  let a := "c8f4cfd7ec9c81e16c77144a4d1ce0dca0339661df313cceb9203113468fb608"
  let r := "4faa93763d0702316ddef05a7921b30b30e81530b44cf9f35773ffee16f68638"
  let ident := "0100000000000000000000000000000000000000000000000000000000000000"
  let identP1 := "eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"
  let zero := "0000000000000000000000000000000000000000000000000000000000000000"
  let hello := "68656c6c6f"
  let mixedA := "cbeae50270abfdffc2a0b63bf8efeb6555905c410c39f0927cbca3dee02484ec"
  [(taming 0, "S = 0, A and R of small order",
    "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa",
    "8c93255d71dcab10e8f379c26200f3c7bd5f09d9bc3068d3ef4edeb4853022b6",
    "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a0000000000000000000000000000000000000000000000000000000000000000", false),
   (taming 1, "A of small order, R of mixed order",
    "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa",
    "9bd9f44f4dcc75bd531b56b2cd280b0bb38fc1cd6d1230e14861d861de092e79",
    "f7badec5b8abeaf699583992219b7b223f1df3fbbea919844e3f7c554a43dd43a5bb704786be79fc476f91d3f3f89b03984d8068dcf1bb7dfc6637b45450ac04", false),
   (taming 2, "A of mixed order, R of small order",
    "f7badec5b8abeaf699583992219b7b223f1df3fbbea919844e3f7c554a43dd43",
    "aebf3f2601a0c8c5d39cc7d8911642f740b78168218da8471772b35f9d35b9ab",
    "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa8c4bd45aecaca5b24fb97bc10ac27ac8751a7dfe1baff8b953ec9f5833ca260e", false),
   (taming 3, "A and R of mixed order; the cofactorless equation holds",
    "cdb267ce40c5cd45306fa5d2f29731459387dbf9eb933b7bd5aed9a765b88d4d",
    "9bd9f44f4dcc75bd531b56b2cd280b0bb38fc1cd6d1230e14861d861de092e79",
    "9046a64750444938de19f227bb80485e92b83fdb4b6506c160484c016cc1852f87909e14428a7a1d62e9f22f3d3ad7802db02eb2e688b6c52fcd6648a98bd009", true),
   (taming 4, "A and R of mixed order; only the cofactored equation holds",
    "cdb267ce40c5cd45306fa5d2f29731459387dbf9eb933b7bd5aed9a765b88d4d",
    "e47d62c63f830dc7a6851a0b1f33ae4bb2f507fb6cffec4011eaccd55b53f56c",
    "160a1cb0dc9c0258cd0a7d23e94d8fa878bcb1925f2c64246b2dee1796bed5125ec6bc982a269b723e0668e540911a9a6a58921d6925e434ab10aa7940551a09", false),
   (taming 5, "A of mixed order, R of order L; the cofactored equation holds only without pre-reducing k",
    "cdb267ce40c5cd45306fa5d2f29731459387dbf9eb933b7bd5aed9a765b88d4d",
    "e47d62c63f830dc7a6851a0b1f33ae4bb2f507fb6cffec4011eaccd55b53f56c",
    "21122a84e0b5fca4052f5b1235c80a537878b38f3142356b2c2384ebad4668b7e40bc836dac0f71076f9abe3a53f9c03c1ceeeddb658d0030494ace586687405", false),
   (taming 6, "S just above L",
    "442aad9f089ad9e14647b1ef9099a1ff4798d78589e66f28eca69c11f582a623",
    "85e241a07d148b41e47d62c63f830dc7a6851a0b1f33ae4bb2f507fb6cffec40",
    "e96f66be976d82e60150baecff9906684aebb1ef181f67a7189ac78ea23b6c0e547f7690a0e2ddcd04d87dbc3490dc19b3b3052f7ff0538cb68afb369ba3a514", false),
   (taming 7, "S far above L",
    "442aad9f089ad9e14647b1ef9099a1ff4798d78589e66f28eca69c11f582a623",
    "85e241a07d148b41e47d62c63f830dc7a6851a0b1f33ae4bb2f507fb6cffec40",
    "8ce5b96c8f26d0ab6c47958c9e68b937104cd36e13c33566acd2fe8d38aa19427e71f98a473474f2f13f06f97c20d58cc3f54b8bd0d272f42b695dd7e89a8c22", false),
   (taming 8, "R a non-canonical encoding of a point of small order, reduced for the hash",
    "f7badec5b8abeaf699583992219b7b223f1df3fbbea919844e3f7c554a43dd43",
    "9bedc267423725d473888631ebf45988bad3db83851ee85c85e241a07d148b41",
    "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff03be9678ac102edcd92b0210bb34d7428d12ffc5df5f37e359941266a4e35f0f", false),
   (taming 9, "R a non-canonical encoding of a point of small order, not reduced for the hash",
    "f7badec5b8abeaf699583992219b7b223f1df3fbbea919844e3f7c554a43dd43",
    "9bedc267423725d473888631ebf45988bad3db83851ee85c85e241a07d148b41",
    "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffca8c5b64cd208982aa38d4936621a4775aa233aa0505711d8fdcfdaa943d4908", false),
   (taming 10, "A a non-canonical encoding of a point of small order, reduced for the hash",
    "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
    "e96b7021eb39c1a163b6da4e3093dcd3f21387da4cc4572be588fafae23c155b",
    "a9d55260f765261eb9b84e106f665e00b867287a761990d7135963ee0a7d59dca5bb704786be79fc476f91d3f3f89b03984d8068dcf1bb7dfc6637b45450ac04", false),
   (taming 11, "A a non-canonical encoding of a point of small order, not reduced for the hash",
    "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
    "39a591f5321bbe07fd5a23dc2f39d025d74526615746727ceefd6e82ae65c06f",
    "a9d55260f765261eb9b84e106f665e00b867287a761990d7135963ee0a7d59dca5bb704786be79fc476f91d3f3f89b03984d8068dcf1bb7dfc6637b45450ac04", false),
   (dalek, "a plain valid signature",
    a, hello, r ++ "b23edbcf847f5e3ab9c3eb762be27deb8d924823d78f74af5f2d6dff6d6c7c04", true),
   (dalek, "the same signature with S + L",
    a, hello, r ++ "9f12d12c9fe270928f60e3190adc5c008e924823d78f74af5f2d6dff6d6c7c14", false),
   (dalek, "the same signature with the top three bits of S set",
    a, hello, r ++ "b23edbcf847f5e3ab9c3eb762be27deb8d924823d78f74af5f2d6dff6d6c7ce4", false),
   (dalek, "A and R the neutral element, S = 0", ident, hello, ident ++ zero, false),
   (dalek, "A a point of order 8 with k A = 0; the equation holds",
    "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05", "6d35",
    r ++ "0909090909090909090909090909090909090909090909090909090909090909", false),
   (dalek, "R the neutral element; the equation holds",
    a, hello, ident ++ "62bfe51fbfd2a436438105fa723c3e920a0cc5c4ba74b3851ada6d756c46b004", false),
   (dalek, "A of mixed order with k a multiple of 8; the cofactorless equation holds",
    mixedA, "7834", r ++ "8b7a527a5ea30a6b9efcba3579188b9d4ef26d8a8202044cc62e582aec28c907", true),
   (dalek, "A of mixed order with k not a multiple of 8; only the cofactored equation holds",
    mixedA, "7830", r ++ "72b474a85e70b18f17ea2d6c4adaafe55c492cafa17070849a564b294715ee09", false),
   (dalek, "A the neutral element encoded as y = p + 1, R the neutral element, S = 0",
    identP1, hello, ident ++ zero, false),
   (dalek, "A the neutral element with the sign bit set, R the neutral element, S = 0",
    "0100000000000000000000000000000000000000000000000000000000000080", hello, ident ++ zero, false),
   (dalek, "R the neutral element encoded as y = p + 1; the equation holds for those bytes",
    a, hello, identP1 ++ "2c068619f3c941653ca1954dd33386b7146cda4c6dd25a6522c54f481426750b", false),
   (dalek, "A not on the curve (y = 2)",
    "0200000000000000000000000000000000000000000000000000000000000000", hello,
    r ++ "b23edbcf847f5e3ab9c3eb762be27deb8d924823d78f74af5f2d6dff6d6c7c04", false),
   (dalek, "A encoded as y = p (the point y = 0, of order 4) with k A = 0; the equation holds",
    "edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f", "7933",
    r ++ "0909090909090909090909090909090909090909090909090909090909090909", false),
   ("RFC 8032, 7.1, TEST 1", "a valid signature of the empty message",
    (testKeys[0]!).2, "",
    "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b", true),
   ("RFC 8032, 7.1, TEST 2", "a valid signature with one bit of the message changed",
    (testKeys[1]!).2, "73",
    "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00", false)]

def unhex (h : String) : ByteArray :=
  let digit (c : Char) : Nat := if c.isDigit then c.toNat - '0'.toNat else c.toNat - 'a'.toNat + 10
  let cs := h.toList.toArray
  ⟨(List.range (cs.size / 2)).toArray.map fun i => (16 * digit cs[2 * i]! + digit cs[2 * i + 1]!).toUInt8⟩

/-- RFC 4231, test cases 1 and 2: key, message, HMAC-SHA-256 (hex). -/
def hmacVectors : List (String × String × String × String) := [
  ("RFC 4231, 4.2, test case 1", "0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b", hexOf "Hi There".toUTF8,
   "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"),
  ("RFC 4231, 4.3, test case 2", hexOf "Jefe".toUTF8, hexOf "what do ya want for nothing?".toUTF8,
   "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")]

/-- RFC 5869, A.1, test case 1: IKM, salt, info, length, OKM. -/
def hkdfVector : String × String × String × String × Nat × String :=
  ("RFC 5869, A.1, test case 1", "0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b", "000102030405060708090a0b0c",
   "f0f1f2f3f4f5f6f7f8f9", 42,
   "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")

def hmacOk : Bool :=
  hmacVectors.all (fun (_, k, m, out) => hexOf (hmacSha256 (unhex k) (unhex m)) == out) &&
  let (_, ikm, salt, info, len, okm) := hkdfVector
  hexOf (hkdfSha256 (unhex salt) (unhex ikm) (unhex info) len) == okm

/-- The XChaCha20-Poly1305 test vector of draft-irtf-cfrg-xchacha-03, A.3.1:
key, nonce, associated data, plaintext, ciphertext with its tag. -/
def xchachaVector : List (String × String) := [
  ("source", "draft-irtf-cfrg-xchacha-03, A.3.1"),
  ("key", "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f"),
  ("nonce", "404142434445464748494a4b4c4d4e4f5051525354555657"),
  ("aad", "50515253c0c1c2c3c4c5c6c7"),
  ("plaintext", hexOf "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.".toUTF8),
  ("ciphertext", "bd6d179d3e83d43b9576579493c0e939572a1700252bfaccbed2902c21396cbb731c7f1b0b4aa6440bf3a82f4eda7e39ae64c6708c54c216cb96b72e1213b4522f8c9ba40db5d945b11b69b982c1bb9e3f3fac2bc369488f76b2383565d3fff921f9664c97637da9768812f615c68b13b52e" ++
    "c0875924c1c7987947deafd8780acf49")]

/-- Argon2id (RFC 9106, version 0x13, one lane, 32 bytes), computed with
golang.org/x/crypto/argon2 and checked with libsodium. -/
def argon2Vectors : List (String × String × Nat × Nat × String) := [
  ("password", "somesaltsomesalt", 8, 1, "05b6ca8f8038b683887ad4916533858b49cb52040126c134f4c6e9d8711b8c09"),
  ("password", "somesaltsomesalt", 65536, 3, "7664ad4ba1a3c999fcdd0991ffc2270f78302d2383233db5e7befc85d1bb1819")]

/-- Amqhora's own constructions with fixed random bytes: the keys HKDF
derives (computed here), a sealed name and a wrapped data key (computed with
golang.org/x/crypto, checked with libsodium). -/
def amqhoraVectors : Json :=
  let nonce := hexOf ⟨((List.range 24).map fun i => (0x40 + i).toUInt8).toArray⟩
  Json.mkObj [
    ("source", toJson "SPECIFICATION 2.11; sealed values computed with golang.org/x/crypto, checked with libsodium"),
    ("data_key", toJson (hexBytes testDataKey)),
    ("key_id", toJson (uuid testKeyId)),
    ("seal_key", toJson (hexOf (derivedKey testDataKey "seal"))),
    ("name_key", toJson (hexOf (derivedKey testDataKey "name"))),
    ("content_key", toJson (hexOf (derivedKey testDataKey "content"))),
    ("name", toJson "Secret"),
    ("name_mac", toJson (nameMac testDataKey "Secret")),
    ("content", toJson "secret"),
    ("content_mac", toJson (contentMac testDataKey "secret")),
    ("sealed_name", Json.mkObj [
      ("node", toJson (uuid 1)), ("nonce", toJson nonce),
      ("context", toJson (hexOf ("nodes.name".toUTF8.push 0 ++ unhex (uuid 1)))),
      ("sealed", toJson ("01000000000000000000000000a1b2c3d4" ++ nonce ++ "37da0d9c3536afda08bac1f0254272cc174850544ef8"))]),
    ("wrapped_key", Json.mkObj [
      ("id", toJson (uuid 10)), ("password", toJson "pw"),
      ("salt", toJson "101112131415161718191a1b1c1d1e1f"), ("memory_kib", toJson 8), ("passes", toJson 1),
      ("kek", toJson "6baca420aadef223f5f33c49ad52e44e678cfc854242e397e31b3700641bf9f4"),
      ("nonce", toJson nonce),
      ("context", toJson (hexOf ("encryption_keys.wrapped_key".toUTF8.push 0 ++ unhex (uuid 10)))),
      ("wrapped", toJson ("01000000000000000000000000a1b2c3d4" ++ nonce ++
        "e84bf594320f811dbda1daf0541f9c0f09de304bff8023a13812ead41324ccfa95cd5a056f93ac371b84469b6ea3a729"))])]

def writeCrypto (dir : String) : IO Unit := do
  let (hs, ikm, salt, info, len, okm) := hkdfVector
  let doc := Json.mkObj [
    ("format", toJson "amqhora-crypto/1"),
    ("generated_by", toJson s!"spec/Vectors.lean, Lean {Lean.versionString}"),
    ("license", toJson "CC0-1.0, except the ed25519_verify cases whose source starts with \"Taming the many EdDSAs\": Apache-2.0, from github.com/novifinancial/ed25519-speccheck"),
    ("ed25519", Json.arr (ed25519Vectors.toArray.map fun (source, seed, pub, msg, sig) =>
      Json.mkObj [("source", toJson source), ("private_key", toJson seed), ("public_key", toJson pub),
                  ("message", toJson msg), ("signature", toJson sig)])),
    ("ed25519_verify", Json.arr (ed25519VerifyVectors.toArray.map fun (source, what, pub, msg, sig, valid) =>
      Json.mkObj [("source", toJson source), ("case", toJson what), ("public_key", toJson pub),
                  ("message", toJson msg), ("signature", toJson sig), ("valid", toJson valid)])),
    ("hmac_sha256", Json.arr (hmacVectors.toArray.map fun (source, k, m, out) =>
      Json.mkObj [("source", toJson source), ("key", toJson k), ("message", toJson m), ("mac", toJson out)])),
    ("hkdf_sha256", Json.arr #[Json.mkObj [("source", toJson hs), ("ikm", toJson ikm), ("salt", toJson salt),
      ("info", toJson info), ("length", toJson len), ("okm", toJson okm)]]),
    ("xchacha20poly1305", Json.arr #[Json.mkObj (xchachaVector.map fun (k, v) => (k, toJson v))]),
    ("argon2id", Json.arr (argon2Vectors.toArray.map fun (pwd, salt, m, t, out) =>
      Json.mkObj [("source", toJson "golang.org/x/crypto/argon2, checked with libsodium"),
                  ("password", toJson pwd), ("salt", toJson (hexOf salt.toUTF8)), ("memory_kib", toJson m),
                  ("passes", toJson t), ("lanes", toJson 1), ("output", toJson out)])),
    ("amqhora", amqhoraVectors)]
  IO.FS.writeFile (dir ++ "/crypto.json") (doc.pretty ++ "\n")
  IO.println s!"crypto.json: {ed25519Vectors.length} Ed25519, {ed25519VerifyVectors.length} Ed25519 verification, {hmacVectors.length} HMAC, 1 HKDF, 1 XChaCha20-Poly1305, {argon2Vectors.length} Argon2id vectors; Amqhora's sealing"

/-- Standard test vectors of SHA-256 (FIPS 180-4 examples). -/
def sha256Ok : Bool :=
  contentHash "abc" == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" &&
  contentHash "" == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" &&
  contentHash "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq" ==
    "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"


/-! ### Merging -/

def conflictJson (c : Conflict) : Json :=
  Json.mkObj [("kind", toJson c.kind), ("id", toJson (uuid c.id))]

/-- The largest ID a state uses anywhere. -/
def Amqhora.State.maxId (s : State) : Id :=
  (s.nodes.map (·.id) ++ s.versions.map (·.id) ++ s.tombstones ++ s.versionTombstones.map (·.id) ++
    s.signatures.map (·.id) ++ s.keys.map (·.id)).foldl max 0

/-- Every ID an operation names, through `f`. -/
def Op.mapIds (f : Id → Id) : Op → Op
  | .createFolder id p n t => .createFolder (f id) (f p) n t
  | .createFile id p n t => .createFile (f id) (f p) n t
  | .rename id n t => .rename (f id) n t
  | .move id p t => .move (f id) (f p) t
  | .softDelete id t => .softDelete (f id) t
  | .restore id n t => .restore (f id) n t
  | .purge id => .purge (f id)
  | .setDeletable id v t => .setDeletable (f id) v t
  | .setWritable id v t => .setWritable (f id) v t
  | .write fl v c m a b t => .write (f fl) (f v) c m a b t
  | .setHead fl v t => .setHead (f fl) (f v) t
  | .revert fl v nv a b t => .revert (f fl) (f v) (f nv) a b t
  | .softDeleteVersion fl v t => .softDeleteVersion (f fl) (f v) t
  | .restoreVersion fl v => .restoreVersion (f fl) (f v)
  | .setKeepCopies fl v t => .setKeepCopies (f fl) v t
  | .setPreview n i px t => .setPreview (f n) i px t
  | .useAsContainerPreview n t => .useAsContainerPreview (f n) t
  | .removePreviews n => .removePreviews (f n)
  | .signVersion fl v sid g k t => .signVersion (f fl) (f v) (f sid) g k t
  | .signContainer sid g k t => .signContainer (f sid) g k t
  | .verify sid => .verify (f sid)
  | .addKey wid sec l d k t => .addKey (f wid) sec l d k t
  | .removeKey wid => .removeKey (f wid)
  | .createSealed k id p n t => .createSealed k (f id) (f p) n t
  | .writeSealed fl v c m a b t => .writeSealed (f fl) (f v) c m a b t
  | .copy id p n ids t => .copy (f id) (f p) n (ids.map f) t
  | .sealNode id => .sealNode (f id)
  | .createFileWithContent id p n ns v c m a b sd t => .createFileWithContent (f id) (f p) n ns (f v) c m a b sd t
  | .rekey wid sec l d k t => .rekey (f wid) sec l d k t
  | .setNodeProperty id k v => .setNodeProperty (f id) k v
  | .removeNodeProperty id k => .removeNodeProperty (f id) k
  | op => op

/-- The other copy's ID offset in the tests. -/
def copyOffset : Nat := 1000000

/-- IDs a copy creates are unique in practice (UUIDv7); in the tests, copy B
adds `offset` to every ID above `top`, the largest ID of the base, and below
`copyOffset`, so the copies never invent the same one; IDs from
`copyOffset` up name what another copy made. -/
def shiftNew (top offset : Nat) (op : Op) (mask : UInt8 := 0x55) : Op :=
  -- data keys are random too: B's first or new data key differs from A's
  let other (d : DataKey) : DataKey := ⟨d.bytes.map (· ^^^ mask), by simp [d.size]⟩
  match Op.mapIds (fun i => if i > top && i < copyOffset then i + offset else i) op with
  | .addKey wid sec l d k t => .addKey wid sec l (other d) (k + offset) t
  | .rekey wid sec l d k t => .rekey wid sec l (other d) (k + offset) t
  | op => op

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
of one copy into another. Then copy A takes `as` and copy B takes `bs`, a
step every second, B half a second after A unless `tie`. Then A and B are
merged both ways, and the result merged again with A, with B and with
itself: the same state, and an empty report. With `other`, B is a
different container. -/
def runMergeCase (name : String) (base as bs : List (Time → Op)) (chunkSize := defaultChunkSize)
    (tie := false) (other := false) (between : List MergeStep := []) : Except String (Json × List String) := do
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
  for st in between do
    match st with
    | .on i op =>
      now := now + 1000
      let one ← ({ state := copies[i]! } : Run).step name (copyShift i (op (now + copyDelay i tie)))
      copies := copies.set! i one.state
      mid := mid.push ((one.steps[0]!).setObjVal! "copy" (toJson (copyName i)))
      midCodes := one.errors ++ midCodes
    | .mergeInto i k =>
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
  match merge ra.state rb.state, merge rb.state ra.state with
  | .ok (m, cs), .ok (m', cs') =>
    unless m.wellFormed do throw s!"invariant broken by the merge in case '{name}'"
    unless dumpOf m == dumpOf m' do throw s!"merge not symmetric in case '{name}'"
    for (label, other) in [("A", ra.state), ("B", rb.state), ("itself", m)] do
      match merge m other with
      | .ok (m2, cs2) =>
        unless dumpOf m2 == dumpOf m do throw s!"merging again with {label} changes the result in case '{name}'"
        unless cs2.isEmpty do throw s!"merging again with {label} reports conflicts in case '{name}'"
      | .error e => throw s!"merging again with {label} fails with {e.code} in case '{name}'"
    return (Json.mkObj (common ++ [("expect", toJson "ok"), ("merged", stateJson m),
      ("conflicts", Json.arr (cs.map conflictJson).toArray),
      ("conflicts_b", Json.arr (cs'.map conflictJson).toArray)]),
      (cs ++ cs').eraseDups.map (s!"conflict {·.kind}") ++ errors)
  | .error e, .error e' =>
    unless e == e' do throw s!"merge errors differ in case '{name}'"
    return (Json.mkObj (common ++ [("expect", toJson e.code)]), e.code :: errors)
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

def mergeScenarios : List (String × List (Time → Op) × List (Time → Op) × List (Time → Op) × Bool × Bool) := [
  ("nothing changed", [.createFolder 1 0 "F", .createFile 2 1 "a", w 2 102 "x"], [], [], false, false),
  ("new files on both sides", [.createFolder 1 0 "F"],
    [.createFile 10 1 "a", w 10 110 "from A"], [.createFile 20 1 "b", w 20 120 "from B"], false, false),
  ("both edit the same file", [.createFile 1 0 "a", keepAll 1, w 1 101 "base"],
    [w 1 102 "A"], [w 1 103 "B", w 1 104 "B again"], false, false),
  ("one edits, the other only reads", [.createFile 1 0 "a", w 1 101 "base"], [w 1 102 "A"], [], false, false),
  ("the later rename wins", [.createFile 1 0 "a"], [.rename 1 "from A"], [.rename 1 "from B"], false, false),
  ("equal times: the data decides", [.createFile 1 0 "a"], [.rename 1 "x"], [.rename 1 "y"], true, false),
  ("two new files with the same name", [.createFolder 1 0 "F"],
    [.createFile 10 1 "notes.md", .createFile 11 1 ".profile"],
    [.createFile 20 1 "notes.md", .createFile 21 1 "notes (2).md", .createFile 22 1 ".profile"], false, false),
  ("a name too long for a suffix", [],
    [.createFile 10 0 (longName 127)], [.createFile 20 0 (longName 127)], false, false),
  ("concurrent moves make a cycle", [.createFolder 1 0 "F", .createFolder 2 0 "G"],
    [.move 1 2], [.move 2 1], false, false),
  ("concurrent moves nest too deep", chainOf 1 100 0 ++ chainOf 201 100 0 ++ chainOf 401 100 0,
    [.move 201 100], [.move 401 300], false, false),
  ("a new file in a folder the other copy purged", [.createFolder 1 0 "F", .createFile 2 1 "x"],
    [.softDelete 1, purgeAt 1], [.createFile 20 1 "new", w 20 120 "keep me", .setDeletable 2 false],
    false, false),
  ("a new file in a folder the other copy soft-deleted", [.createFolder 1 0 "F"],
    [.softDelete 1], [.createFile 20 1 "new"], false, false),
  ("a version string the other copy hard-deleted", [.createFile 1 0 "a", keepAll 1, w 1 101 "1", w 1 102 "2"],
    [w 1 103 "A3", .setHead 1 102, .softDeleteVersion 1 103, emptyTrashOp], [w 1 104 "B3"], false, false),
  ("pruning on one side", [.createFile 1 0 "a", keepAll 1, w 1 101 "1", w 1 102 "2", w 1 103 "3"],
    [.setKeepCopies 1 (some 0)], [w 1 104 "4"], false, false),
  ("both heads in the trash", [.createFile 1 0 "a", keepAll 1, w 1 101 "1", w 1 102 "2"],
    [.setHead 1 101, .softDeleteVersion 1 102], [.softDeleteVersion 1 101], false, false),
  ("read-only on one side, written on the other", [.createFile 1 0 "a", w 1 101 "1"],
    [.setWritable 1 false], [w 1 102 "2"], false, false),
  ("previews and app properties", [.createFile 1 0 "a", setPropertyAt "k" "base"],
    [.setPreview 1 (png 1) 64, setPropertyAt "k" "from A", setPropertyAt "a" "1"],
    [.setPreview 1 (png 2) 64, .setPreview 1 (png 3) 32, setPropertyAt "k" "from B"], false, false),
  ("signatures from both sides", [.createFile 1 0 "a", w 1 101 "x"],
    [.signVersion 1 101 201 none (pk 0)], [.signVersion 1 101 202 none (pk 1), .signContainer 203 none (pk 1)],
    false, false),
  ("sealed on one side, signed on the other", [pw 90 "pw", .createFile 1 0 "a", w 1 101 "x", .createFile 2 0 "b",
      w 2 102 "y"],
    [sealAt 0], [unlockPw "pw", .signVersion 1 101 201 none (pk 0)], false, false),
  ("both sign, one sealed first", [pw 90 "pw", .createFile 1 0 "a", w 1 101 "x"],
    [sealAt 1, .signVersion 1 101 201 none (pk 0)], [unlockPw "pw", .signVersion 1 101 202 none (pk 1)],
    false, false),
  ("sealed on one side, the plain content kept by a hard-deleted version on the other",
    [pw 90 "pw", .createFile 1 0 "a", w 1 101 "x", .createFile 2 0 "b", keepAll 2, w 2 102 "x", w 2 103 "y"],
    [sealAt 1], [unlockPw "pw", .softDeleteVersion 2 102, emptyTrashOp], false, false),
  ("the winning head is in the trash: the other copy's head",
    [.createFile 1 0 "a", keepAll 1, w 1 101 "1", w 1 102 "2"],
    [.softDeleteVersion 1 101], [.setHead 1 101], false, false),
  ("both heads in the trash: the latest live version",
    [.createFile 1 0 "a", keepAll 1, w 1 101 "1", w 1 102 "2", w 1 103 "3"],
    [.setHead 1 101, .softDeleteVersion 1 102], [.setHead 1 102, .softDeleteVersion 1 101], false, false),
  ("both copies add a first password", [.createFile 1 0 "a"], [pw 90 "pw"], [pw 91 "pw"], false, false),
  ("keys and sealed names", [pw 90 "pw", .createFolder 1 0 "F", .createFile 2 1 "n"],
    [sealedFile 10 1 "s", ws 10 110 "secret", raw 91 (rawKey 0), sealAt 2],
    [unlockPw "pw", sealedFile 20 1 "s", .setPreview 2 (png 4) 64, .setDeletable 2 false], false, false),
  ("concurrent moves nest exactly 255 levels", chainOf 1 100 0 ++ chainOf 201 100 0 ++ chainOf 401 55 0,
    [.move 201 100], [.move 401 300], false, false),
  ("concurrent moves nest 256 levels", chainOf 1 100 0 ++ chainOf 201 100 0 ++ chainOf 401 56 0,
    [.move 201 100], [.move 401 300], false, false),
  ("an extension too long for a suffix", [],
    [.createFile 10 0 ("a." ++ chars 252 'x')], [.createFile 20 0 ("a." ++ chars 252 'x')], false, false),
  ("clocks that disagree", [.createFile 1 0 "a", keepAll 1, w 1 101 "1"],
    [fun t => .write 1 102 "late" txt none none (t + 9000), fun t => .write 1 104 "early" txt none none (t - 1500)],
    [w 1 103 "B"], false, false),
  ("long histories on both sides are renumbered", [.createFile 1 0 "a", keepAll 1, w 1 101 "1", w 1 102 "2"],
    [w 1 150 "A3", .setHead 1 102, w 1 151 "A 2.1.1", .setHead 1 150, .softDeleteVersion 1 151, emptyTrashOp] ++
      writes 1 200 30 "A",
    writes 1 300 30 "B" ++ [.setHead 1 102, w 1 330 "B branch", w 1 331 "B branch 2"], false, false),
  ("both copies write a file's first version", [.createFile 1 0 "a", keepAll 1, .createFile 2 0 "b"],
    [w 1 101 "A", w 2 102 "A"], [w 1 103 "B", w 1 104 "B2", w 2 105 "B", .setHead 2 105], false, false),
  ("a renumbered version string of 255 bytes", versionAt251 7,
    [.setHead 1 5099, w 1 6001 "A"], [.setHead 1 5099, w 1 6002 "B"], false, false),
  -- the branch `….10.1` would be 256 bytes: `….102` instead, with the same parent
  ("a renumbered version string of 256 bytes", versionAt251 8,
    [.setHead 1 5099, w 1 6001 "A"], [.setHead 1 5099, w 1 6002 "B"], false, false),
  -- no string from the parent's level fits: `….3` one level up, which becomes the parent
  ("a renumbered version string with no room at its parent's level", versionAt255,
    [w 1 8001 "A"], [w 1 8002 "B"], false, false),
  ("orphans with one name", [.createFile 50 0 "n.md"] ++ (List.range 6).map (fun i => .createFolder (i + 1) 0 s!"F{i}"),
    (List.range 6).map (fun i => purgeAt (i + 1)),
    (List.range 6).map (fun i => .createFile (60 + i) (i + 1) "n.md") ++
      [.createFile 70 0 "n (3).md", .createFile 71 0 "n (2).md", .softDelete 71, .createFile 72 0 "n (6).md",
       .createFile 73 1 "n (2).md"], false, false),
  -- every node changed at the same time: each pass moves the node 2 deep, which has the largest ID
  ("concurrent moves nest too deep, IDs falling with depth",
    fallingChain 1300 100 0 created ++ fallingChain 1200 100 0 created ++ fallingChain 1100 100 0 created,
    [fun _ => .move 1200 1201 created], [fun _ => .move 1100 1101 created], false, false),
  ("a cycle, then a path too deep", chainOf 1 100 0 ++ chainOf 201 100 0 ++ chainOf 401 160 0,
    [.move 1 300], [.move 201 100, .move 401 50], false, false),
  ("pruning after the merge", [.createFile 1 0 "a", .setKeepCopies 1 (some 2), w 1 101 "1", w 1 102 "2",
      w 1 103 "3", w 1 104 "4"],
    [.setHead 1 102, w 1 110 "2.1.1", w 1 111 "2.1.2", w 1 112 "2.1.3", .softDeleteVersion 1 103, w 1 113 "2.1.4"],
    [.signVersion 1 102 130 none (pk 0), w 1 120 "5", w 1 121 "6", .setKeepCopies 1 (some 1)], false, false),
  ("keep copies beyond the version count", [.createFile 1 0 "a", keepAll 1, w 1 101 "1", w 1 102 "2"],
    [.setKeepCopies 1 (some maxKeep), w 1 103 "A"], [w 1 104 "B", w 1 105 "B2", w 1 106 "B3"], false, false),
  ("a locked merge", [pw 90 "pw", lockAt], [], [], false, false),
  ("different data keys", [pw 90 "pw"], [rekeyPw 91 "new"], [], false, false),
  ("another container", [.createFile 1 0 "a"], [], [], false, true),
  ("metadata: node properties from both sides", [.createFile 1 0 "a", npOp 1 "title" "base"],
    [npOp 1 "title" "from A", npOp 1 "description" "only A", npOp 0 "purpose" "a"],
    [npOp 1 "title" "from B", npOp 1 "tags" "[]", npOp 0 "purpose" "b", .createFile 20 0 "b", npOp 20 "title" "new"],
    false, false),
  ("metadata: a removed node property comes back", [.createFile 1 0 "a", npOp 1 "title" "t", npOp 1 "x" "y"],
    [rnpOp 1 "title"], [npOp 1 "x" "z"], false, false),
  ("metadata: properties of a node the other copy purged", [.createFolder 1 0 "F", .createFile 2 1 "x",
      npOp 2 "title" "t"],
    [purgeAt 1], [npOp 2 "description" "d", npOp 1 "title" "f", .createFile 20 0 "y", npOp 20 "title" "kept"],
    false, false),
  ("metadata: the register from both sides", [regOp "x_a" "base purpose"],
    [regOp "x_a" "from A" (some "A app"), regOp "x_only_a" "p", unregOp "x_gone"],
    [regOp "x_a" "from B", regOp "cache_b" "p" (some "B"), regOp "x_gone" "q"], false, false),
  ("metadata: the register at equal times", [regOp "x_a" "base"],
    [regOp "x_a" "aaa" (some "z"), regOp "x_b" "same" (some "a")],
    [regOp "x_a" "bbb", regOp "x_b" "same" (some "b")], true, false),
  ("metadata: a removed entry comes back", [regOp "x_a" "base", regOp "x_b" "base"],
    [unregOp "x_a"], [regOp "x_b" "changed"], false, false)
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

/-- IDs that copies B and C make, as the other copies name them. -/
def ofB (i : Id) : Id := i + copyOffset
def ofC (i : Id) : Id := i + 2 * copyOffset

/-- Merge cases with up to three copies and merges between them, before the
steps of `a` and `b` and the final merge of A and B: name, base, steps
between, `a`, `b`, `tie`. -/
def threeCopyScenarios :
    List (String × List (Time → Op) × List MergeStep × List (Time → Op) × List (Time → Op) × Bool) := [
  ("three copies: A merges B, then C", [.createFile 1 0 "a", keepAll 1, w 1 101 "1"],
    [onB (w 1 (ofB 120) "B"), onC (w 1 (ofC 130) "C"), onC (.rename 1 "c"), .mergeInto 0 1, .mergeInto 0 2, .mergeInto 0 2],
    [w 1 140 "A"], [], false),
  ("three copies: B merges A after A merged C",
    [.createFolder 1 0 "F", .createFile 2 1 "a", keepAll 2, w 2 102 "1"],
    [onC (.createFile (ofC 30) 1 "c.txt"), onC (w (ofC 30) (ofC 131) "c"), onA (w 2 110 "A"), .mergeInto 0 2,
     .mergeInto 1 0, onB (w 2 (ofB 120) "B"), onB (w (ofC 30) (ofB 121) "B on C's file")],
    [w 2 111 "A2"], [.rename 2 "b"], false),
  -- the second merge of a pair reports nothing and changes nothing
  ("three copies: the same pair merged again and again", [.createFile 1 0 "a", keepAll 1, w 1 101 "1"],
    [onA (w 1 110 "A"), onA (.createFile 10 0 "n.md"), onB (w 1 (ofB 120) "B"), onB (.createFile (ofB 20) 0 "n.md"),
     .mergeInto 0 1, .mergeInto 0 1, .mergeInto 1 0, .mergeInto 1 0, .mergeInto 0 1,
     onA (w 1 111 "A2"), .mergeInto 1 0, onB (.rename 1 "x"), .mergeInto 0 1, .mergeInto 0 1],
    [], [], false),
  ("three copies: tombstones travel",
    [.createFolder 1 0 "F", .createFile 2 1 "x", w 2 102 "x", .createFile 3 0 "y", keepAll 3, w 3 103 "1",
     w 3 104 "2", w 3 105 "3"],
    [onC (.softDelete 1), onC (purgeAt 1), onC (.setKeepCopies 3 (some 0)), .mergeInto 0 2,
     onB (w 2 (ofB 120) "B edits a purged file"), onB (.createFile (ofB 21) 1 "new in F"),
     onB (w 3 (ofB 121) "4")],
    [w 3 106 "A"], [], false),
  -- the pruned version has the string 1.1.1 in A (renumbered there) and 2 in B
  ("three copies: a version pruned under two strings", [.createFile 1 0 "a", keepAll 1, w 1 101 "1"],
    [onA (w 1 110 "A"), onB (w 1 (ofB 120) "B"), .mergeInto 0 1, onA (.setKeepCopies 1 (some 0)),
     onA (w 1 111 "A2"), onB (.setKeepCopies 1 (some 0)), onB (w 1 (ofB 121) "B2")],
    [], [], false),
  ("three copies: renamed in two, moved in the third",
    [.createFolder 1 0 "F", .createFolder 2 0 "G", .createFile 3 1 "x"],
    [onA (.rename 3 "y"), onA (.createFile 4 2 "x"), onB (.rename 3 "z"), onC (.move 3 2), .mergeInto 2 0,
     .mergeInto 1 2, onA (.rename 3 "w")],
    [], [], false),
  ("three copies: one version string in each", [.createFile 1 0 "a", keepAll 1, w 1 101 "1"],
    [onA (w 1 110 "A"), onC (w 1 (ofC 130) "C"), onB (w 1 (ofB 120) "B"), .mergeInto 2 1, .mergeInto 0 2],
    [w 1 111 "A2"], [w 1 122 "B2"], false),
  ("three copies: too long after repeated merges", versionEndingIn99,
    [onA (.setHead 1 5098), onA (w 1 6001 "A"), onB (.setHead 1 5098), onB (w 1 (ofB 6002) "B"),
     onC (.setHead 1 5098), onC (w 1 (ofC 6003) "C"), .mergeInto 0 1, .mergeInto 1 2, .mergeInto 0 2, .mergeInto 0 1],
    [], [], false),
  -- each copy's head is hard-deleted in the other: file 1 falls back to the
  -- latest version, in the trash, so restored; file 2 to the latest live one
  ("three copies: both heads hard-deleted",
    [.createFile 1 0 "a", keepAll 1, w 1 101 "1", .createFile 2 0 "b", keepAll 2, w 2 102 "1"],
    [onA (w 1 110 "A"), onA (w 2 111 "A"), onB (w 1 (ofB 120) "B"), onB (w 2 (ofB 121) "B"), .mergeInto 0 1,
     .mergeInto 2 0,
     onA (.setHead 1 110), onA (.setHead 2 111), onA (.softDeleteVersion 1 (ofB 120)),
     onA (.softDeleteVersion 2 (ofB 121)), onA emptyTrashOp, onA (.softDeleteVersion 1 101),
     onC (.setHead 1 (ofB 120)), onC (.setHead 2 (ofB 121)), onC (.softDeleteVersion 1 110),
     onC (.softDeleteVersion 2 111), onC emptyTrashOp, .mergeInto 1 2],
    [], [], false),
  -- every version of the base made at one instant: A takes B's version with a
  -- string at an ancestor's level and that ancestor as its parent; B keeps
  -- the old parent, which is as old, so the larger ID decides between them
  ("three copies: too long, then two parents of the same age", versionAt255.map (atTime (created + 1000)),
    [onA (w 1 8001 "A"), onB (w 1 (ofB 8002) "B"), .mergeInto 0 1], [], [], false),
  ("two copies at the same instant: the rest of the node order",
    [.createFolder 1 0 "G", .createFile 2 0 "d", .createFile 3 0 "p", .createFile 4 0 "del", .createFile 5 0 "wr",
     .createFile 6 0 "k"],
    [onA (atTime sameInstant (.softDelete 2)), onB (atTime sameInstant (.setDeletable 2 false)),
     onA (atTime sameInstant (.move 3 1)), onB (atTime sameInstant (.setDeletable 3 false)),
     onA (atTime sameInstant (.setDeletable 4 false)), onB (atTime sameInstant (.setWritable 4 false)),
     onA (atTime sameInstant (.setWritable 5 false)), onB (atTime sameInstant (.setKeepCopies 5 (some 3))),
     onA (atTime sameInstant (.setKeepCopies 6 (some 3))), onB (atTime sameInstant (.setKeepCopies 6 (some 4)))],
    [], [], false),
  ("two copies write at the same instant", [.createFile 1 0 "a", keepAll 1, w 1 101 "1"],
    [onA (atTime sameInstant (w 1 110 "A")), onB (atTime sameInstant (w 1 (ofB 120) "B")),
     onA (atTime sameInstant (.setPreview 1 (png 1) 64)), onB (atTime sameInstant (.setPreview 1 (png 2) 64))],
    [], [], false)
]

/-- Random steps for one copy: tree, content, history, previews,
signatures, copies, sealing and keys. -/
def randomMergeOp (s : State) (x : Nat) : (Time → Op) × Nat :=
  let (kind, x1) := roll x
  if kind < 550 then randomHistoryOp s x1
  else if kind < 700 then randomCopyOp s x1
  else if kind < 800 then randomPreviewOp s x1
  else if kind < 900 then randomSignatureOp s x1
  else randomEncryptionOp s x1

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
def runRandomMergeCase (name : String) (seed : Nat) (chunkSize : Nat) : Except String (Json × List String) := do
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
  runMergeCase name (fixed ++ more) as bs chunkSize (tie := tie)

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

def main (args : List String) : IO UInt32 := do
  let dir := args.headD "../conformance"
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
  let tree :=
    scenarios.map (fun (name, ops) => (runCase name ops, ops.length)) ++
    (List.range 200).map (fun i => (runRandomCase s!"random {i + 1}" i randomSteps, randomSteps)) ++
    (List.range 50).map fun i =>
      (runRandomCase s!"random move_as {i + 1}" (900 + i) randomSteps randomMoveAsOp, randomSteps)
  let content :=
    contentScenarios.map (fun (name, chunk, ops) => (runCase name ops chunk, ops.length)) ++
    ((List.range 200).map fun i =>
      (runRandomCase s!"random {i + 1}" (1000 + i) randomSteps randomContentOp
        (if i % 2 == 0 then 4 else defaultChunkSize), randomSteps)) ++
    rangeScenarios.map (fun (name, chunk, steps) => (runSteps name steps chunk, steps.length))
  unless ← generate dir "tree" treeCodes tree do return 1
  let history :=
    historyScenarios.map (fun (name, ops) => (runCase name ops, ops.length)) ++
    (List.range 200).map fun i =>
      (runRandomCase s!"random {i + 1}" (2000 + i) randomSteps randomHistoryOp
        (if i % 2 == 0 then 4 else defaultChunkSize), randomSteps)
  unless ← generate dir "content" contentCodes content do return 1
  let previews :=
    previewScenarios.map (fun (name, ops) => (runCase name ops, ops.length)) ++
    (List.range 100).map fun i =>
      (runRandomCase s!"random {i + 1}" (3000 + i) randomSteps randomPreviewOp, randomSteps)
  unless ← generate dir "history" historyCodes history do return 1
  let signatures :=
    signatureScenarios.map (fun (name, ops) => (runCase name ops, ops.length)) ++
    (List.range 100).map fun i =>
      (runRandomCase s!"random {i + 1}" (4000 + i) randomSteps randomSignatureOp, randomSteps)
  unless ← generate dir "previews" previewCodes previews do return 1
  unless ← generate dir "signatures" signatureCodes signatures do return 1
  let encryption :=
    encryptionScenarios.map (fun (name, ops) => (runCase name ops, ops.length)) ++
    encryptionChunkScenarios.map (fun (name, chunk, ops) => (runCase name ops chunk, ops.length)) ++
    (List.range 100).map fun i =>
      (runRandomCase s!"random {i + 1}" (5000 + i) randomSteps randomEncryptionOp
        (if i % 2 == 0 then 4 else defaultChunkSize), randomSteps)
  unless ← generate dir "encryption" encryptionCodes encryption do return 1
  let copies :=
    copyScenarios.map (fun (name, ops) => (runCase name ops, ops.length)) ++
    (List.range 100).map fun i =>
      (runRandomCase s!"random {i + 1}" (6000 + i) randomSteps randomCopyOp
        (if i % 2 == 0 then 4 else defaultChunkSize), randomSteps)
  unless ← generate dir "copy" copyCodes copies do return 1
  let metadata :=
    metadataScenarios.map (fun (name, steps) => (runSteps name steps, steps.length)) ++
    (List.range 100).map fun i =>
      (runRandomSteps s!"random {i + 1}" (8000 + i) (if i % 2 == 0 then 4 else defaultChunkSize) randomSteps,
        randomSteps)
  unless ← generate dir "metadata" metadataCodes metadata do return 1
  let merges :=
    mergeScenarios.map (fun (name, base, as, bs, tie, other) =>
      (runMergeCase name base as bs (tie := tie) (other := other), base.length + as.length + bs.length)) ++
    threeCopyScenarios.map (fun (name, base, between, as, bs, tie) =>
      (runMergeCase name base as bs (tie := tie) (between := between),
        base.length + between.length + as.length + bs.length)) ++
    (List.range 100).map fun i =>
      (runRandomMergeCase s!"random {i + 1}" (7000 + i) (if i % 2 == 0 then 4 else defaultChunkSize), 50)
  unless ← generate dir "merge" mergeCodes merges do return 1
  unless ← ExchangeVectors.generate dir stateJson opJson do return 1
  writeCrypto dir
  return 0
