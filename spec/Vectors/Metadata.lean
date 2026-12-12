/-
The metadata slice (`metadata.json`): node properties, the register of
extension tables, search.
-/
import Vectors.Ranges

open Lean (Json ToJson toJson)
open Amqhora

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
  let maxId := s.maxId (signatures := false) (keys := false)
  let (r, x1) := roll x; x := x1
  let node := if r < 60 then maxId + 3 else pick ids x
  let (_, x1) := roll x; x := x1
  let key := pick propertyKeys x
  let (_, x1) := roll x; x := x1
  let value := pick propertyValues x
  let (_, x1) := roll x; x := x1
  let query := pick randomQueries x
  let step : Time → Step :=
    weighted kind [
      (700, np node key value),
      (100, rnp node key),
      (20, reg (pick ["x_a", "cache_b", "x_A"] x) (pick ["p", "q", ""] x))]
      (srch query maxSearchLimit)
  return (step, x)

def metadataCodes : List String :=
  [.notFound, .invalidProperty, .invalidTable, .invalidQuery].map Error.code
