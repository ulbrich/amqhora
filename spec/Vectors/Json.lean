/-
The JSON of the conformance tests: IDs as UUIDs, the state dump, every
operation's fields (`opJson`), and the test keys.
-/
import Amqhora
import Lean.Data.Json

open Lean (Json ToJson toJson)
open Amqhora

/-- ID `n` as the UUID whose last bytes hold `n` (32 lowercase hex digits). -/
def uuid (n : Id) : String := idHex n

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
def hexBytes (bytes : List UInt8) : String := hexOf ⟨bytes.toArray⟩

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

/-- The key pair of an Ed25519 signing step. -/
def keyJson' (publicKey : PublicKey) : List (String × Json) :=
  [("private_key", toJson (seedOf publicKey.hex)), ("public_key", toJson publicKey.hex)]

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

/-- How a step that adds a version seals it (`Sealing`). -/
def sealingJson : Sealing → Json
  | .likeCurrent => toJson "like_current"
  | .sealed => toJson "sealed"
  | .plain => toJson "plain"

/-! ### Tables for sealed values -/

/-- The extension tables that hold sealed values in the tests: their name, the
columns of their primary key in its order, and what creates them. -/
def valueTables : List (String × List String × String) := [
  ("x_acme_notes", ["id"],
    "CREATE TABLE x_acme_notes (id BLOB PRIMARY KEY, title TEXT, body BLOB, extra ANY) STRICT"),
  ("x_acme_log", ["seq", "day"],
    "CREATE TABLE x_acme_log (day TEXT, entry BLOB, seq INT, PRIMARY KEY (seq, day)) STRICT, WITHOUT ROWID"),
  ("x_other", ["id"], "CREATE TABLE x_other (id INTEGER PRIMARY KEY, a BLOB, \"b \"\"c\"\"\" BLOB) STRICT"),
  ("cache_acme", ["n"], "CREATE TABLE cache_acme (n INT PRIMARY KEY, v BLOB) STRICT")]

def valueTablesSql : String := "; ".intercalate (valueTables.map (·.2.2))

def Amqhora.KeyPart.toJson' : KeyPart → Json
  | .integer i => Json.mkObj [("integer", toJson (toString i))]
  | .text t => Json.mkObj [("text", toJson t)]
  | .blob b => Json.mkObj [("blob", toJson (hexBytes b))]

/-- A key's column as an SQL literal. -/
def Amqhora.KeyPart.sql : KeyPart → String
  | .integer i => toString i
  | .text t => s!"CAST(x'{hexBytes t.toUTF8.toList}' AS TEXT)"
  | .blob b => s!"x'{hexBytes b}'"

def quotedName (name : String) : String := "\"" ++ name.replace "\"" "\"\"" ++ "\""

def placeJson (p : Place) : List (String × Json) :=
  [("table", toJson p.table), ("column", toJson p.column), ("row", Json.arr (p.row.map KeyPart.toJson').toArray)]

/-- The statement that stores a sealed value, its only parameter, at a place;
empty for a table the tests do not have, where sealing fails. -/
def storeSql (p : Place) : String :=
  match valueTables.find? (·.1 == p.table) with
  | some (_, key, _) =>
    let keys := ", ".intercalate key
    let c := quotedName p.column
    s!"INSERT INTO {p.table} ({keys}, {c}) VALUES ({", ".intercalate (p.row.map KeyPart.sql)}, ?) " ++
      s!"ON CONFLICT ({keys}) DO UPDATE SET {c} = excluded.{c}"
  | none => ""

/-- The query that gives the value stored at a place; without one, bytes that nothing sealed. -/
def loadSql : Option Place → String
  | some p =>
    let key := ((valueTables.find? (·.1 == p.table)).map (·.2.1)).getD []
    s!"SELECT {quotedName p.column} FROM {p.table} WHERE " ++
      " AND ".intercalate ((key.zip p.row).map fun (k, v) => s!"{k} = {v.sql}")
  | none => "SELECT zeroblob(60)"

/-- A step's fields, in state `s`. `data_key` and `key_id` only where the step
would create the data key: the random source must then give exactly these
bytes first. A signature of scheme `cms` is not a library operation: it
becomes an `sql` step. No wildcard: a new constructor must say here how the
tests write it. -/
def opJson (s : State) : Op → List (String × Json)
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
  | .write file vid content mediaType comment createdBy sealing now =>
    [("op", toJson "write"), ("id", toJson (uuid file)), ("new_version_id", toJson (uuid vid)),
     ("content", toJson content), ("media_type", toJson mediaType),
     ("comment", optStr comment), ("created_by", optStr createdBy), ("sealing", sealingJson sealing),
     ("now", toJson now)]
  | .setHead file version now =>
    [("op", toJson "set_head"), ("id", toJson (uuid file)), ("version_id", toJson (uuid version)),
     ("now", toJson now)]
  | .revert file version vid comment createdBy sealing now =>
    [("op", toJson "revert"), ("id", toJson (uuid file)), ("version_id", toJson (uuid version)),
     ("new_version_id", toJson (uuid vid)), ("comment", optStr comment),
     ("created_by", optStr createdBy), ("sealing", sealingJson sealing), ("now", toJson now)]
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
  | .signVersion file version sid signer (.ed25519 key) now =>
    [("op", toJson "sign_version"), ("id", toJson (uuid file)), ("version_id", toJson (uuid version)),
     ("new_signature_id", toJson (uuid sid))] ++ keyJson' key ++ [("signer", optStr signer), ("now", toJson now)]
  | .signVersion _ version sid signer .cms now =>
    cmsRowSql sid (some version) signer (((s.findVersion? version).map s.versionPayload).getD "") now
  | .signContainer sid signer (.ed25519 key) now =>
    [("op", toJson "sign_container"), ("new_signature_id", toJson (uuid sid))] ++ keyJson' key ++
    [("signer", optStr signer), ("now", toJson now)]
  | .signContainer sid signer .cms now => cmsRowSql sid none signer (s.containerPayload now) now
  | .verify sid => [("op", toJson "verify"), ("id", toJson (uuid sid))]
  | .addKey wid secret label dataKey keyId now =>
    secretJson "add_" secret ++ [("id", toJson (uuid wid)), ("label", optStr label)] ++
    (if s.keys.isEmpty then [("data_key", toJson (hexBytes dataKey.bytes)), ("key_id", toJson (uuid keyId))]
     else []) ++ [("now", toJson now)]
  | .unlock secret => secretJson "" secret |>.map fun (k, v) => if k == "op" then (k, toJson "unlock") else (k, v)
  | .lock => [("op", toJson "lock")]
  | .removeKey wid => [("op", toJson "remove_key"), ("id", toJson (uuid wid))]
  | .createSealed kind id parent name now =>
    [("op", toJson (if kind == .file then "create_file" else "create_folder")), ("id", toJson (uuid id)),
     ("parent", toJson (uuid parent)), ("name", toJson name), ("sealed", toJson true), ("now", toJson now)]
  | .copy id parent name ids now =>
    [("op", toJson "copy"), ("id", toJson (uuid id)), ("parent", toJson (uuid parent)),
     ("name", optStr name), ("new_ids", Json.arr (ids.map (toJson ∘ uuid)).toArray), ("now", toJson now)]
  | .sealNode id => [("op", toJson "seal"), ("id", toJson (uuid id))]
  | .createFileWithContent id parent name nameSealed vid content mediaType comment createdBy sealing now =>
    [("op", toJson "create_file_with_content"), ("id", toJson (uuid id)), ("parent", toJson (uuid parent)),
     ("name", toJson name), ("new_version_id", toJson (uuid vid)), ("content", toJson content),
     ("media_type", toJson mediaType), ("comment", optStr comment), ("created_by", optStr createdBy)] ++
    (if nameSealed then [("sealed_name", toJson true)] else []) ++
    [("sealing", sealingJson sealing), ("now", toJson now)]
  | .setNodeProperty id key value =>
    [("op", toJson "set_node_property"), ("id", toJson (uuid id)), ("key", toJson key), ("value", toJson value)]
  | .removeNodeProperty id key =>
    [("op", toJson "remove_node_property"), ("id", toJson (uuid id)), ("key", toJson key)]
  | .registerExtension name purpose owner now =>
    [("op", toJson "register_extension"), ("name", toJson name), ("purpose", toJson purpose),
     ("owner", optStr owner), ("now", toJson now)]
  | .removeExtension name => [("op", toJson "remove_extension"), ("name", toJson name)]
  | .sealValue p plain =>
    [("op", toJson "seal_value")] ++ placeJson p ++ [("plain", toJson plain), ("sql", toJson (storeSql p))]
  | .rekey wid secret label dataKey keyId now =>
    [("op", toJson "rekey")] ++ (secretJson "" secret).filter (·.1 != "op") ++
    [("id", toJson (uuid wid)), ("label", optStr label), ("data_key", toJson (hexBytes dataKey.bytes)),
     ("key_id", toJson (uuid keyId)), ("now", toJson now)]

/-- Media types the scenarios use. -/
def txt : String := "text/plain"
def md : String := "text/markdown; charset=utf-8"

/-- The data key and `key_id` the random source gives the tests. -/
def testDataKey : List UInt8 := (List.range 32).map (·.toUInt8)
/-- `testDataKey` as the random source gives it. -/
def testData : DataKey := ⟨testDataKey, by simp [testDataKey]⟩
def testKeyId : Id := 0xa1b2c3d4

/-- The largest ID a state uses: of nodes and versions, also hard-deleted ones,
and unless told not to of signatures and keys. (The random steps of the older
slices leave signatures and keys out, which keeps their tests as they were.) -/
def Amqhora.State.maxId (s : State) (signatures keys : Bool := true) : Id :=
  (s.nodes.map (·.id) ++ s.versions.map (·.id) ++ s.tombstones ++ s.versionTombstones.map (·.id) ++
    (if signatures then s.signatures.map (·.id) else []) ++ (if keys then s.keys.map (·.id) else [])).foldl max 0
