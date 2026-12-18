/-
Generates `conformance/open.json`: opening damaged and foreign files
(SPECIFICATION 5, rules R8–R10 and R12).

Opening a file is outside the model: it has no bytes, no schema and no
`meta`. So, as with the archives of `ExchangeVectors.lean`, every expected
outcome here is written by hand from SPECIFICATION.md's rules, not computed
by the model. A case builds a container with ordinary steps (whose results
the model gives, and which must all succeed), closes it, damages the file
with SQL on a plain SQLite connection (or replaces or truncates the file),
and opens it again. The expected result of opening is `ok` or an error code;
a container that opens is also checked (`check`: the kinds of problem it
reports), may run more steps, and ends with the model's dump of what the file
still holds, or with the code of a dump that fails because of the damage.

The generator's own checks: every code of opening occurs, every rule has a
case, no name or damage occurs twice, and the setup steps succeed.

`Vectors.lean` calls `generate`.
-/
import Vectors.Metadata

open Lean (Json ToJson toJson)
open Amqhora

namespace OpenVectors

/-- What another program does to the closed file, in order. -/
inductive Damage where
  /-- An SQL statement, run on one plain connection that the runner opens on
  the file for all `sql` items of the case together. -/
  | sql (stmt : String)
  /-- The file's whole content is replaced with these bytes. -/
  | file (bytes : List UInt8)
  /-- The file is cut to this many bytes. -/
  | truncate (size : Nat)

def Damage.json : Damage → Json
  | .sql stmt => Json.mkObj [("sql", toJson stmt)]
  | .file bytes => Json.mkObj [("file", toJson (hexBytes bytes))]
  | .truncate n => Json.mkObj [("truncate", toJson n)]

/-- A step after a successful `open`. -/
inductive After where
  /-- The model gives the expected result. -/
  | model (f : Time → Step)
  /-- The damage decides, which the model cannot see: this code (never `ok`),
  from SPECIFICATION.md. The step changes nothing. -/
  | expect (f : Time → Op) (code : String)

structure Case where
  name : String
  /-- The rule of SPECIFICATION 5 the case is about. -/
  rule : String
  setup : List (Time → Step) := []
  damage : List Damage
  /-- `ok` or the error code of `open`. -/
  expect : String
  /-- For `ok`: the kinds of problem `check` reports, sorted. -/
  check : List String := []
  after : List After := []
  /-- For `ok`: node property values (node, key) the damage made invalid
  UTF-8, as the dump shows them (with U+FFFD, R10). -/
  values : List ((Id × String) × String) := []
  /-- For `ok`: other values the dump shows with U+FFFD for bytes that are not
  UTF-8 (R10), as a change of the model's state. -/
  shown : State → State := id
  /-- For `ok`: `ok`, or the code of the dump at the end, when the damage
  makes it fail (text that is not UTF-8 where the dump reads it strictly,
  R10). Then the case has no final state and no steps after opening. -/
  dump : String := "ok"

/-- `NOT_A_CONTAINER`, which only `open` gives: the model has no `Error` case
for it, as it has no files. -/
def nac : String := "NOT_A_CONTAINER"
/-- The codes `open` must give in some case. -/
def codes : List String := [nac, Error.unsupportedVersion.code, Error.corrupt.code]
/-- The codes steps after `open` must give in some case. -/
def afterCodes : List String := [Error.corrupt.code, Error.wrongKey.code]
/-- The rules every one of which some case is about. -/
def rules : List String := ["R8", "R9", "R10", "R12"]
/-- The kinds of problem `check` reports (`Maintenance.check`). -/
def problemKinds : List String := ["integrity", "foreign_key", "unreachable_node", "orphaned_blob",
  "damaged_content", "missing_index", "missing_extension_table", "unregistered_extension_table",
  "extension_foreign_key", "invalid_text"]
/-- The kinds of problem that some case must expect. -/
def checkedKinds : List String := ["missing_index", "missing_extension_table", "unregistered_extension_table",
  "extension_foreign_key", "invalid_text"]

/-- The SQL literal of an ID's 16 bytes. -/
def idSql (n : Id) : String := s!"x'{uuid n}'"

def sql (stmt : String) : Damage := .sql stmt
def schemaOn : Damage := sql "PRAGMA writable_schema = ON"
def checksOff : Damage := sql "PRAGMA ignore_check_constraints = ON"
def setMeta (key value : String) : Damage := sql s!"UPDATE meta SET value = '{value}' WHERE key = '{key}'"

/-- A file with content: the usual start. -/
def basic : List (Time → Step) :=
  [o (.createFolder 1 0 "Docs"), o (.createFile 2 1 "a.txt"), o (w 2 3 "hello world")]

/-- Two passwords, `pw` (wrapping 10) and `pw2` (wrapping 11), and a sealed file. -/
def sealedSetup : List (Time → Step) :=
  [o (pw 10 "pw"), o (pw 11 "pw2"), o (sealedFile 1 0 "secret.txt"), o (ws 1 2 "sealed words")]

def unlockAt (password : String) : Time → Op := fun _ => .unlock (.password password)

/-- A case whose damage changes `kdf_params` of wrapping 10 with this SQL
expression of the old value; unlocking with `pw` then gives `code`. -/
def kdfCase (name expr code : String) : Case :=
  { name, rule := "R10", setup := sealedSetup,
    damage := [sql s!"UPDATE encryption_keys SET kdf_params = {expr} WHERE id = {idSql 10}"],
    expect := "ok", after := [.expect (unlockAt "pw") code] }

/-- The text SQLite stores for `versions` in files written before the CHECK
constraints on `media_type`, `comment` and `created_by` were added
(schema/amqhora-1.sql before 2026-12-14), comments left out. -/
def oldVersionsTable : String :=
  "CREATE TABLE versions ( id BLOB PRIMARY KEY CHECK (length(id) = 16), " ++
  "node_id BLOB NOT NULL REFERENCES nodes(id) ON DELETE CASCADE, parent_id BLOB REFERENCES versions(id), " ++
  "version TEXT NOT NULL CHECK ( length(version) <= 255 AND version GLOB '[1-9]*' AND version NOT GLOB " ++
  "'*[^0-9.]*' AND version NOT GLOB '*..*' AND version NOT GLOB '*.0*' AND version NOT GLOB '*.'), " ++
  "blob_hash BLOB NOT NULL REFERENCES blobs(hash), media_type TEXT NOT NULL, " ++
  "comment ANY CHECK (comment IS NULL OR typeof(comment) IN ('text', 'blob')), " ++
  "created_by ANY CHECK (created_by IS NULL OR typeof(created_by) IN ('text', 'blob')), " ++
  "created_at INTEGER NOT NULL, deleted_at INTEGER, UNIQUE (node_id, version) ) STRICT"

def notes : Damage := sql "CREATE TABLE x_notes (id INTEGER PRIMARY KEY, title TEXT)"
def fts : Damage := sql "CREATE VIRTUAL TABLE x_fts USING fts5(body)"
def regNotes : Time → Step := o (regOp "x_notes" "Notes of the app")
def regFts : Time → Step := o (regOp "x_fts" "Full-text index of the app's notes")
def brokenCheck : Damage := sql s!"UPDATE nodes SET is_writable = 2 WHERE id = {idSql 2}"

def unsupported : String := Error.unsupportedVersion.code
def corrupt : String := Error.corrupt.code

/-! ### Cases -/

def identification : List Case := [
  { name := "an intact container opens", rule := "R8", setup := basic, damage := [], expect := "ok" },
  { name := "application_id 0 (a plain SQLite file)", rule := "R8", setup := basic,
    damage := [sql "PRAGMA application_id = 0"], expect := nac },
  { name := "application_id of another format", rule := "R8", setup := basic,
    damage := [sql "PRAGMA application_id = 1095586098"], expect := nac },
  { name := "a file that is not SQLite", rule := "R8", setup := basic,
    damage := [.file ("This is not a database, only some text.\n".toUTF8.toList)], expect := nac },
  { name := "an empty file", rule := "R8", damage := [.file []], expect := nac },
  { name := "user_version 2 needs a newer library", rule := "R8", setup := basic,
    damage := [sql "PRAGMA user_version = 2"], expect := unsupported },
  { name := "user_version 0", rule := "R8", setup := basic,
    damage := [sql "PRAGMA user_version = 0"], expect := nac },
  { name := "user_version -1", rule := "R8", setup := basic,
    damage := [sql "PRAGMA user_version = -1"], expect := nac },
  { name := "application_id before user_version", rule := "R8", setup := basic,
    damage := [sql "PRAGMA application_id = 0", sql "PRAGMA user_version = 2"], expect := nac },
  { name := "user_version before the schema", rule := "R8", setup := basic,
    damage := [sql "PRAGMA user_version = 2", sql "CREATE VIEW x_view AS SELECT 1"], expect := unsupported },
  -- meta
  { name := "meta.format of another format", rule := "R8", setup := basic,
    damage := [setMeta "format" "Amqhora"], expect := nac },
  { name := "meta.format missing", rule := "R8", setup := basic,
    damage := [sql "DELETE FROM meta WHERE key = 'format'"], expect := nac },
  { name := "meta.format_version malformed", rule := "R8", setup := basic,
    damage := [setMeta "format_version" "1.x"], expect := nac },
  { name := "meta.format_version missing", rule := "R8", setup := basic,
    damage := [sql "DELETE FROM meta WHERE key = 'format_version'"], expect := nac },
  { name := "a newer format_version that older readers may read", rule := "R8", setup := basic,
    damage := [setMeta "format_version" "1.5"], expect := "ok" },
  { name := "min_reader_version 1.1 needs a newer library", rule := "R8", setup := basic,
    damage := [setMeta "format_version" "1.1", setMeta "min_reader_version" "1.1"], expect := unsupported },
  { name := "min_reader_version 2.0 needs a newer library", rule := "R8", setup := basic,
    damage := [setMeta "min_reader_version" "2.0"], expect := unsupported },
  { name := "min_reader_version 10.0 is newer than 2.0", rule := "R8", setup := basic,
    damage := [setMeta "min_reader_version" "10.0"], expect := unsupported },
  { name := "min_reader_version malformed", rule := "R8", setup := basic,
    damage := [setMeta "min_reader_version" "one"], expect := nac },
  { name := "meta is checked before min_reader_version", rule := "R8", setup := basic,
    damage := [setMeta "min_reader_version" "2.0", setMeta "format" "other"], expect := nac },
  { name := "meta.container_id not an ID", rule := "R8", setup := basic,
    damage := [setMeta "container_id" "not-an-id"], expect := nac },
  { name := "meta.container_id missing", rule := "R8", setup := basic,
    damage := [sql "DELETE FROM meta WHERE key = 'container_id'"], expect := nac },
  { name := "meta.created_at with a plus sign", rule := "R8", setup := basic,
    damage := [setMeta "created_at" "+1700000000000"], expect := nac },
  { name := "meta.created_at with a space", rule := "R8", setup := basic,
    damage := [setMeta "created_at" " 1700000000000"], expect := nac },
  { name := "meta.created_at in hex", rule := "R8", setup := basic,
    damage := [setMeta "created_at" "0x10"], expect := nac },
  { name := "meta.created_at at the largest time", rule := "R8", setup := basic,
    damage := [setMeta "created_at" "8640000000000000"], expect := "ok" },
  { name := "meta.created_at at the smallest time", rule := "R8", setup := basic,
    damage := [setMeta "created_at" "-8640000000000000"], expect := "ok" },
  { name := "meta.created_at after the largest time", rule := "R8", setup := basic,
    damage := [setMeta "created_at" "8640000000000001"], expect := nac },
  { name := "meta.created_at before the smallest time", rule := "R8", setup := basic,
    damage := [setMeta "created_at" "-8640000000000001"], expect := nac },
  { name := "meta.chunk_size 0", rule := "R8", setup := basic,
    damage := [setMeta "chunk_size" "0"], expect := nac },
  { name := "meta.chunk_size 64 MiB", rule := "R8", setup := basic,
    damage := [setMeta "chunk_size" "67108864"], expect := "ok" },
  { name := "meta.chunk_size over 64 MiB", rule := "R8", setup := basic,
    damage := [setMeta "chunk_size" "67108865"], expect := nac },
  { name := "meta.chunk_size with a minus sign", rule := "R8", setup := basic,
    damage := [setMeta "chunk_size" "-4"], expect := nac },
  { name := "meta.chunk_size with a plus sign", rule := "R8", setup := basic,
    damage := [setMeta "chunk_size" "+4194304"], expect := nac },
  { name := "meta.chunk_size missing", rule := "R8", setup := basic,
    damage := [sql "DELETE FROM meta WHERE key = 'chunk_size'"], expect := nac }]

def schema : List Case := [
  { name := "a canonical table missing", rule := "R9", setup := basic,
    damage := [sql "DROP TABLE previews"], expect := nac },
  { name := "extension_tables missing", rule := "R9", setup := basic,
    damage := [sql "DROP TABLE extension_tables"], expect := nac },
  { name := "an index that is not an optimisation missing", rule := "R9", setup := basic,
    damage := [sql "DROP INDEX versions_blob"], expect := nac },
  { name := "a canonical trigger missing", rule := "R9", setup := basic,
    damage := [sql "DROP TRIGGER versions_tombstone"], expect := nac },
  { name := "a canonical view missing", rule := "R9", setup := basic,
    damage := [sql "DROP VIEW trash"], expect := nac },
  { name := "versions without the CHECK constraints of 2026-12-14", rule := "R9", setup := basic,
    damage := [schemaOn, sql s!"UPDATE sqlite_schema SET sql = '{oldVersionsTable.replace "'" "''"}' WHERE name = 'versions'"],
    expect := nac },
  { name := "a canonical table with a column added", rule := "R9", setup := basic,
    damage := [sql "ALTER TABLE nodes ADD COLUMN x_color TEXT"], expect := nac },
  { name := "an optimisation index of another definition", rule := "R9", setup := basic,
    damage := [sql "DROP INDEX nodes_parent", sql "CREATE INDEX nodes_parent ON nodes(parent_id, name)"],
    expect := nac },
  { name := "an extra trigger on a canonical table", rule := "R9", setup := basic,
    damage := [sql "CREATE TRIGGER x_log AFTER INSERT ON nodes BEGIN SELECT 1; END"], expect := nac },
  { name := "an extra trigger on an extension table", rule := "R9", setup := basic,
    damage := [notes, sql "CREATE TRIGGER x_notes_log AFTER INSERT ON x_notes BEGIN SELECT 1; END"],
    expect := nac },
  { name := "an extra view", rule := "R9", setup := basic,
    damage := [sql "CREATE VIEW x_view AS SELECT id FROM nodes"], expect := nac },
  { name := "an extra table without a prefix", rule := "R9", setup := basic,
    damage := [sql "CREATE TABLE notes (id INTEGER PRIMARY KEY)"], expect := nac },
  { name := "a table xa_… is not x_…", rule := "R9", setup := basic,
    damage := [sql "CREATE TABLE xa_notes (id INTEGER PRIMARY KEY)"], expect := nac },
  { name := "a table cachex… is not cache_…", rule := "R9", setup := basic,
    damage := [sql "CREATE TABLE cachex (id INTEGER PRIMARY KEY)"], expect := nac },
  { name := "a table X_… is not x_…", rule := "R9", setup := basic,
    damage := [sql "CREATE TABLE X_notes (id INTEGER PRIMARY KEY)"], expect := nac },
  { name := "an app's index on a canonical table", rule := "R9", setup := basic,
    damage := [sql "CREATE INDEX x_nodes_role ON nodes(role)"], expect := nac },
  { name := "a virtual table without a prefix", rule := "R9", setup := basic,
    damage := [sql "CREATE VIRTUAL TABLE notes USING fts5(body)"], expect := nac },
  { name := "nodes_parent missing", rule := "R9", setup := basic,
    damage := [sql "DROP INDEX nodes_parent"], expect := "ok", check := ["missing_index"] },
  { name := "nodes_head missing", rule := "R9", setup := basic,
    damage := [sql "DROP INDEX nodes_head"], expect := "ok", check := ["missing_index"] },
  { name := "tombstones_version missing", rule := "R9", setup := basic,
    damage := [sql "DROP INDEX tombstones_version"], expect := "ok", check := ["missing_index"] },
  { name := "all three optimisation indexes missing", rule := "R9", setup := basic,
    damage := [sql "DROP INDEX nodes_parent", sql "DROP INDEX nodes_head", sql "DROP INDEX tombstones_version"],
    expect := "ok", check := ["missing_index", "missing_index", "missing_index"] },
  -- R12
  { name := "an extension table with indexes", rule := "R12", setup := basic ++ [regNotes],
    damage := [sql ("CREATE TABLE x_notes (id INTEGER PRIMARY KEY, node_id BLOB REFERENCES nodes(id) " ++
      "ON DELETE CASCADE, title TEXT UNIQUE)"), sql "CREATE INDEX notes_by_node ON x_notes(node_id)"],
    expect := "ok" },
  { name := "an extension table not registered", rule := "R12", setup := basic,
    damage := [notes], expect := "ok", check := ["unregistered_extension_table"] },
  { name := "a registered extension table missing", rule := "R12", setup := basic ++ [regNotes],
    damage := [], expect := "ok", check := ["missing_extension_table"] },
  { name := "an extension table whose foreign key lacks ON DELETE CASCADE", rule := "R12",
    setup := basic ++ [regNotes],
    damage := [sql "CREATE TABLE x_notes (id INTEGER PRIMARY KEY, node_id BLOB REFERENCES nodes(id))"],
    expect := "ok", check := ["extension_foreign_key"] },
  { name := "a derived table", rule := "R12", setup := basic,
    damage := [sql "CREATE TABLE cache_thumbs (node_id BLOB PRIMARY KEY, data BLOB) WITHOUT ROWID",
      sql "CREATE INDEX cache_thumbs_data ON cache_thumbs(data)"], expect := "ok" },
  { name := "an extension table that is a virtual table", rule := "R12", setup := basic ++ [regFts],
    damage := [fts, sql "INSERT INTO x_fts (body) VALUES ('some words')"], expect := "ok" }]

def damaged : List Case := [
  { name := "a broken CHECK constraint", rule := "R10", setup := basic, damage := [checksOff, brokenCheck],
    expect := corrupt },
  { name := "a media type the CHECK of versions refuses", rule := "R10", setup := basic,
    damage := [checksOff, sql ("INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, " ++
      s!"created_at) SELECT {idSql 9}, node_id, id, '2', blob_hash, 'nonsense', created_at FROM versions " ++
      s!"WHERE id = {idSql 3}")],
    expect := corrupt },
  { name := "a chunk of size 0", rule := "R10", setup := basic,
    damage := [checksOff, sql "UPDATE blob_chunks SET size = 0"], expect := corrupt },
  { name := "a broken CHECK constraint, checked table by table", rule := "R10", setup := basic ++ [regFts],
    damage := [fts, checksOff, brokenCheck], expect := corrupt },
  { name := "the schema before quick_check", rule := "R10", setup := basic,
    damage := [checksOff, brokenCheck, sql "CREATE VIEW x_view AS SELECT 1"], expect := nac },
  { name := "quick_check before meta", rule := "R10", setup := basic,
    damage := [checksOff, brokenCheck, setMeta "format" "other"], expect := corrupt },
  { name := "a damaged virtual extension table is not checked", rule := "R10", setup := basic ++ [regFts],
    damage := [fts, sql "INSERT INTO x_fts (body) VALUES ('some words')", sql "DELETE FROM x_fts_data"],
    expect := "ok" },
  { name := "a damaged search index is rebuilt", rule := "R10",
    setup := basic ++ [srch "hello"],
    damage := [sql "DELETE FROM cache_search_data"], expect := "ok",
    after := [.model (srch "hello"), .model (srch "world")] },
  { name := "two tables on one page", rule := "R10", setup := basic ++ [np 2 "title" "Greeting", o fun _ => .setProperty "app" "value"],
    damage := [schemaOn, sql ("UPDATE sqlite_schema SET rootpage = (SELECT rootpage FROM sqlite_schema " ++
      "WHERE name = 'container_properties') WHERE name = 'node_properties'")], expect := corrupt },
  { name := "a truncated file", rule := "R10", setup := basic, damage := [.truncate 8192], expect := corrupt },
  -- text that is not UTF-8
  { name := "the schema's SQL not UTF-8", rule := "R10", setup := basic,
    damage := [notes, schemaOn, sql ("UPDATE sqlite_schema SET sql = 'CREATE TABLE x_notes (id INTEGER " ++
      "PRIMARY KEY, title TEXT /*' || CAST(x'ff' AS TEXT) || '*/)' WHERE name = 'x_notes'")], expect := nac },
  { name := "a table name not UTF-8", rule := "R10", setup := basic,
    damage := [notes, schemaOn, sql ("UPDATE sqlite_schema SET name = 'x_' || CAST(x'ff' AS TEXT), " ++
      "tbl_name = 'x_' || CAST(x'ff' AS TEXT), sql = 'CREATE TABLE \"x_' || CAST(x'ff' AS TEXT) || " ++
      "'\" (id INTEGER PRIMARY KEY, title TEXT)' WHERE name = 'x_notes'")], expect := nac },
  -- a schema entry that is not text (R9, R10): SQLite reads it as text, the
  -- libraries refuse it
  { name := "a canonical table's SQL a BLOB", rule := "R10", setup := basic,
    damage := [schemaOn, sql "UPDATE sqlite_schema SET sql = CAST(sql AS BLOB) WHERE name = 'meta'"],
    expect := nac },
  { name := "an extension table's SQL a BLOB", rule := "R10", setup := basic,
    damage := [notes, schemaOn, sql "UPDATE sqlite_schema SET sql = CAST(sql AS BLOB) WHERE name = 'x_notes'"],
    expect := nac },
  { name := "an extension table's name a BLOB", rule := "R10", setup := basic,
    damage := [notes, schemaOn, sql ("UPDATE sqlite_schema SET name = CAST(name AS BLOB), " ++
      "tbl_name = CAST(tbl_name AS BLOB) WHERE name = 'x_notes'")], expect := nac },
  { name := "an index's table name a BLOB", rule := "R10", setup := basic,
    damage := [notes, sql "CREATE INDEX x_notes_title ON x_notes(title)", schemaOn,
      sql "UPDATE sqlite_schema SET tbl_name = CAST(tbl_name AS BLOB) WHERE name = 'x_notes_title'"],
    expect := nac },
  { name := "a meta value not UTF-8", rule := "R10", setup := basic,
    damage := [sql "UPDATE meta SET value = CAST(x'41ff' AS TEXT) WHERE key = 'created_by'"], expect := nac },
  { name := "a meta key not UTF-8", rule := "R10", setup := basic,
    damage := [sql "INSERT INTO meta (key, value) VALUES (CAST(x'78ff' AS TEXT), 'v')"], expect := nac },
  { name := "a node property not UTF-8 opens", rule := "R10", setup := basic ++ [np 2 "title" "Greeting"],
    damage := [sql "UPDATE node_properties SET value = 'a' || CAST(x'ff' AS TEXT) || 'b' WHERE key = 'title'"],
    expect := "ok", check := ["invalid_text"], values := [((2, "title"), "a\uFFFDb")] },
  -- text that is not UTF-8 opens, and `check` reports each value (2.14)
  { name := "a node name not UTF-8 opens", rule := "R10", setup := basic,
    damage := [sql s!"UPDATE nodes SET name = 'a' || CAST(x'ff' AS TEXT) WHERE id = {idSql 2}"],
    expect := "ok", check := ["invalid_text"], dump := corrupt },
  { name := "a node role not UTF-8 opens", rule := "R10", setup := basic,
    damage := [sql s!"UPDATE nodes SET role = CAST(x'ff' AS TEXT) WHERE id = {idSql 2}"],
    expect := "ok", check := ["invalid_text"] },
  { name := "a version's media type, comment and author not UTF-8 open", rule := "R10", setup := basic,
    damage := [sql ("INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, " ++
      s!"created_by, created_at) SELECT {idSql 9}, node_id, id, '2', blob_hash, 'text/p' || CAST(x'ff' AS TEXT), " ++
      s!"CAST(x'ff' AS TEXT), CAST(x'ff' AS TEXT), created_at FROM versions WHERE id = {idSql 3}")],
    expect := "ok", check := ["invalid_text", "invalid_text", "invalid_text"], dump := corrupt },
  { name := "a container property's key and value not UTF-8 open", rule := "R10",
    setup := basic ++ [o fun _ => .setProperty "app" "value"],
    damage := [sql "UPDATE container_properties SET key = CAST(x'ff' AS TEXT), value = CAST(x'ff' AS TEXT)"],
    expect := "ok", check := ["invalid_text", "invalid_text"], dump := corrupt },
  { name := "a node property key not UTF-8 opens", rule := "R10", setup := basic ++ [np 2 "title" "Greeting"],
    damage := [sql "UPDATE node_properties SET key = 't' || CAST(x'ff' AS TEXT) WHERE key = 'title'"],
    expect := "ok", check := ["invalid_text"],
    shown := fun s => { s with nodeProps := s.nodeProps.map fun p =>
      if p.node == 2 && p.key == "title" then { p with key := "t\uFFFD" } else p } },
  { name := "an extension table's purpose and owner not UTF-8 open", rule := "R10", setup := basic ++ [regNotes],
    damage := [notes, sql "UPDATE extension_tables SET purpose = CAST(x'ff' AS TEXT), owner = CAST(x'ff' AS TEXT)"],
    expect := "ok", check := ["invalid_text", "invalid_text"],
    shown := fun s => { s with extensions := s.extensions.map fun e =>
      { e with purpose := "\uFFFD", owner := some "\uFFFD" } } },
  { name := "a password's label not UTF-8 opens", rule := "R10", setup := sealedSetup,
    damage := [sql s!"UPDATE encryption_keys SET label = CAST(x'ff' AS TEXT) WHERE id = {idSql 10}"],
    expect := "ok", check := ["invalid_text"], dump := corrupt },
  { name := "kdf_params not UTF-8 opens", rule := "R10", setup := sealedSetup,
    damage := [sql ("UPDATE encryption_keys SET kdf_params = substr(kdf_params, 1, length(kdf_params) - 1) || " ++
      s!"',\"note\":\"' || CAST(x'ff' AS TEXT) || '\"}' WHERE id = {idSql 10}")],
    expect := "ok", check := ["invalid_text"], after := [.expect (unlockAt "pw") corrupt] },
  { name := "a signer not UTF-8 opens", rule := "R10",
    setup := basic ++ [o (.signVersion 2 3 201 (some "Jane") (pk 0))],
    damage := [sql s!"UPDATE signatures SET signer = CAST(x'ff' AS TEXT) WHERE id = {idSql 201}"],
    expect := "ok", check := ["invalid_text"], dump := corrupt },
  { name := "a version tombstone not UTF-8 opens", rule := "R10",
    setup := basic ++ [o (.setKeepCopies 2 (some 0)), o (w 2 4 "again"), o fun _ => .gcBlobs],
    damage := [sql s!"UPDATE tombstones SET version = '1' || CAST(x'ff' AS TEXT) WHERE id = {idSql 3}"],
    expect := "ok", check := ["invalid_text"], dump := corrupt },
  -- kdf_params (R10), reported by unlock (SPECIFICATION 2.11)
  { name := "kdf_params not JSON", rule := "R10", setup := sealedSetup,
    damage := [checksOff, sql s!"UPDATE encryption_keys SET kdf_params = 'not json' WHERE id = {idSql 10}"],
    expect := corrupt },
  kdfCase "kdf_params: memory below 8 KiB" "json_set(kdf_params, '$.memory_kib', 7)" corrupt,
  kdfCase "kdf_params: memory above 1 GiB" "json_set(kdf_params, '$.memory_kib', 1048577)" corrupt,
  kdfCase "kdf_params: 0 passes" "json_set(kdf_params, '$.passes', 0)" corrupt,
  kdfCase "kdf_params: 17 passes" "json_set(kdf_params, '$.passes', 17)" corrupt,
  kdfCase "kdf_params: a salt of 15 bytes"
    "json_set(kdf_params, '$.salt', substr(json_extract(kdf_params, '$.salt'), 1, 30))" corrupt,
  kdfCase "kdf_params: a salt not in hex"
    "json_set(kdf_params, '$.salt', 'zz' || substr(json_extract(kdf_params, '$.salt'), 3))" corrupt,
  kdfCase "kdf_params: passes missing" "json_remove(kdf_params, '$.passes')" corrupt,
  kdfCase "kdf_params: memory as text" "json_set(kdf_params, '$.memory_kib', '8')" corrupt,
  kdfCase "kdf_params: 8 KiB and 16 passes are in range"
    "json_set(kdf_params, '$.memory_kib', 8, '$.passes', 16)" Error.wrongKey.code,
  { name := "kdf_params: other members are ignored", rule := "R10", setup := sealedSetup,
    damage := [sql ("UPDATE encryption_keys SET kdf_params = substr(kdf_params, 1, length(kdf_params) - 1) || " ++
      s!"',\"note\":\"\\uD800\",\"memory\":\"none\"}' WHERE id = {idSql 10}")],
    expect := "ok", after := [.model (o (unlockAt "pw"))] },
  { name := "kdf_params: 2 lanes, the first damaged wrapping gives CORRUPT", rule := "R10", setup := sealedSetup,
    damage := [sql s!"UPDATE encryption_keys SET kdf_params = json_set(kdf_params, '$.lanes', 2) WHERE id = {idSql 10}"],
    expect := "ok", after := [.expect (unlockAt "pw2") corrupt, .expect (unlockAt "pw") corrupt] },
  { name := "kdf_params: a damaged wrapping after the one that opens", rule := "R10", setup := sealedSetup,
    damage := [sql s!"UPDATE encryption_keys SET kdf_params = json_set(kdf_params, '$.lanes', 2) WHERE id = {idSql 11}"],
    expect := "ok", after := [.model (o (unlockAt "pw"))] }]

def cases : List Case := identification ++ schema ++ damaged

/-! ### Running -/

def runCase (c : Case) : Except String Json := do
  let mut r : Run := { state := State.empty created defaultChunkSize }
  let mut now := created
  for step in c.setup do
    now := now + 1000
    r ← r.runStep c.name (step now)
  unless r.errors.isEmpty do throw s!"a setup step fails in '{c.name}': {r.errors}"
  let base := [("name", toJson c.name), ("rule", toJson c.rule), ("created_at", toJson created),
    ("chunk_size", toJson defaultChunkSize), ("setup", Json.arr r.steps),
    ("damage", Json.arr (c.damage.map Damage.json).toArray), ("expect", toJson c.expect)]
  if c.expect != "ok" then
    unless c.check.isEmpty && c.after.isEmpty && c.values.isEmpty && c.dump == "ok" do
      throw s!"'{c.name}' fails to open but has steps after it"
    return Json.mkObj base
  -- a file opened anew is locked
  let locked ← match Amqhora.lock r.state with
    | .ok s => pure s
    | .error e => throw s!"lock fails in '{c.name}': {e.code}"
  let shown (p : NodeProp) : NodeProp := match c.values.lookup (p.node, p.key) with
    | some value => { p with value := value }
    | none => p
  let mut a : Run := { state := c.shown { locked with nodeProps := locked.nodeProps.map shown } }
  if c.dump != "ok" then
    unless c.after.isEmpty && c.values.isEmpty do
      throw s!"'{c.name}' has a dump that fails but steps after opening or values it shows"
    unless c.dump == corrupt do throw s!"the dump of '{c.name}' fails with {c.dump}, not {corrupt}"
  for step in c.after do
    now := now + 1000
    match step with
    | .model f => a ← a.runStep c.name (f now)
    | .expect f code =>
      if code == "ok" then throw s!"'{c.name}' expects ok from the damage, which the model decides"
      a := { a with steps := a.steps.push (Json.mkObj (opJson a.state (f now) ++ [("expect", toJson code)])),
                    errors := code :: a.errors }
  unless a.state.wellFormed do throw s!"invariant broken in '{c.name}'"
  unless c.check == c.check.mergeSort (· ≤ ·) do throw s!"the check of '{c.name}' is not sorted"
  for k in c.check do
    unless problemKinds.contains k do throw s!"'{c.name}' expects an unknown kind of problem {k}"
  let final := if c.dump == "ok" then ("final", stateJson a.state) else ("dump", toJson c.dump)
  return Json.mkObj (base ++ [("check", toJson c.check), ("after", Json.arr a.steps), final])

def generate (dir : String) : IO Bool := do
  let mut out : Array Json := #[]
  let mut names : List String := []
  let mut damages : List String := []
  for c in cases do
    if names.contains c.name then
      IO.eprintln s!"open: two cases are called '{c.name}'"
      return false
    names := c.name :: names
    -- the runners close their SQL connection before they touch the file's bytes
    let isSql : Damage → Bool := fun | .sql _ => true | _ => false
    if (c.damage.dropWhile isSql).any isSql then
      IO.eprintln s!"open: '{c.name}' runs SQL after changing the file's bytes"
      return false
    unless rules.contains c.rule do
      IO.eprintln s!"open: '{c.name}' is about an unknown rule {c.rule}"
      return false
    match runCase c with
    | .error msg =>
      IO.eprintln msg
      return false
    | .ok json =>
      -- no two cases damage the same container the same way
      let key := s!"{(json.getObjValD "setup").compress} {(json.getObjValD "damage").compress}"
      if damages.contains key then
        IO.eprintln s!"open: '{c.name}' repeats the setup and damage of another case"
        return false
      damages := key :: damages
      out := out.push json
  let expects := cases.map (·.expect)
  let afters := cases.flatMap fun c => c.after.filterMap fun | .expect _ code => some code | .model _ => none
  let missing := (codes.filter (!expects.contains ·)) ++ (afterCodes.filter (!afters.contains ·)) ++
    (checkedKinds.filter fun k => !cases.any (·.check.contains k)) ++
    (rules.filter fun r => !cases.any (·.rule == r)) ++ (if expects.contains "ok" then [] else ["ok"])
  unless missing.isEmpty do
    IO.eprintln s!"open: no case gives {missing}"
    return false
  let doc := Json.mkObj [
    ("format", toJson "amqhora-conformance/1"),
    ("slice", toJson "open"),
    ("generated_by", toJson s!"spec/OpenVectors.lean, Lean {Lean.versionString}"),
    ("license", toJson "CC0-1.0"),
    ("cases", Json.arr out)]
  IO.FS.createDirAll dir
  IO.FS.writeFile (dir ++ "/open.json") (doc.pretty ++ "\n")
  let count (code : String) := (expects.filter (· == code)).length
  IO.println (s!"open.json: {out.size} cases, {count "ok"} open; " ++
    s!"{", ".intercalate (codes.map fun c => s!"{c} {count c}")}; " ++
    s!"after opening: {", ".intercalate (afterCodes.map fun c => s!"{c} {(afters.filter (· == c)).length}")}")
  return true

end OpenVectors
