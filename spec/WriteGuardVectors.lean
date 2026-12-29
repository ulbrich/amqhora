/-
Generates `conformance/write_guard.json`: the statements of the callback of a
write (SPECIFICATION 5.6, "Rows that belong to a new version"), each with
what every library must do with it.

Which statements a callback may run is outside the model: it is SQLite's
tokenizer and compiler, and a line each library draws with SQLite's
authorizer or with the compiled program. So, as in `OpenVectors.lean`, every
expected outcome here is written by hand from SPECIFICATION.md's rules:
`ok`, the statement runs and the write commits, or `INVALID_ARGUMENT`, the
statement is refused and the write fails and changes nothing. The final rows
were computed by running the statements that run, in order, on SQLite.

What one language binds and another cannot (a boolean, an integer beyond 64
bits, text that is not Unicode, values by name), and how a callback that
catches an error or calls its container fails, stay in each library's own
tests.

The generator's own checks: no two cases have the same name or the same
statement and values.

`Vectors.lean` calls `generate`.
-/
import Vectors.Json

open Lean (Json ToJson toJson)

namespace WriteGuardVectors

structure Case where
  name : String
  sql : String
  values : List String
  /-- `ok` or `INVALID_ARGUMENT`. -/
  expect : String

/-- The statements the runner runs on the app connection first, in order. -/
def setup : List String := [
  "CREATE TABLE x_t (k INTEGER PRIMARY KEY, v TEXT)",
  "CREATE TABLE x_u (v TEXT)",
  "CREATE TABLE x_a (k INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)",
  "CREATE VIRTUAL TABLE x_f USING fts5(a)",
  "CREATE VIEW x_v AS SELECT v FROM x_t",
  "CREATE VIEW \"x odd\" AS SELECT v FROM x_t",
  "CREATE TABLE x_trig_ok (v TEXT)",
  "CREATE TRIGGER x_trig_ok_copy AFTER INSERT ON x_trig_ok BEGIN INSERT INTO x_u VALUES (new.v); END",
  "CREATE TABLE x_trig_auto (v TEXT)",
  "CREATE TRIGGER x_trig_auto_copy AFTER INSERT ON x_trig_auto BEGIN INSERT INTO x_a(v) VALUES (new.v); END",
  "CREATE TABLE x_trig_nodes (v TEXT)",
  "CREATE TRIGGER x_trig_nodes_delete AFTER INSERT ON x_trig_nodes BEGIN DELETE FROM nodes WHERE 0; END",
  "CREATE TABLE x_trig_seq (v TEXT)",
  "CREATE TRIGGER x_trig_seq_set AFTER INSERT ON x_trig_seq BEGIN UPDATE sqlite_sequence SET seq = 1000; END",
  "CREATE TABLE x_trig_view (v TEXT)",
  "CREATE TRIGGER x_trig_view_read AFTER INSERT ON x_trig_view BEGIN INSERT INTO x_u SELECT v FROM x_v; END",
  "CREATE TABLE x_trig_trash (v TEXT)",
  "CREATE TRIGGER x_trig_trash_read AFTER INSERT ON x_trig_trash BEGIN INSERT INTO x_u SELECT name FROM trash; END",
  "CREATE TABLE x_trig_fts (v TEXT)",
  "CREATE TRIGGER x_trig_fts_write AFTER INSERT ON x_trig_fts BEGIN INSERT INTO x_f VALUES (new.v); END"]

/-- Each statement with its values and what the callback's write must do. -/
def cases : List Case := [
  ⟨"an insert with a value", "INSERT INTO x_t(v) VALUES (?)", ["p"], "ok"⟩,
  ⟨"an update", "UPDATE x_t SET v=? WHERE v=?", ["q", "p"], "ok"⟩,
  ⟨"a delete", "DELETE FROM x_t WHERE v=?", ["q"], "ok"⟩,
  ⟨"an insert that reads the format's tables", "INSERT INTO x_t(v) SELECT name FROM nodes WHERE name IS NOT NULL ORDER BY name DESC LIMIT 1", [], "ok"⟩,
  ⟨"a read", "SELECT count(*) FROM versions", [], "ok"⟩,
  ⟨"a read of two of the format's tables", "SELECT count(*) FROM main.nodes JOIN versions ON versions.node_id = nodes.id", [], "ok"⟩,
  ⟨"a read of the schema table", "SELECT name FROM sqlite_schema", [], "ok"⟩,
  ⟨"white space with a vertical tab before the statement", " \x0bSELECT count(*) FROM versions", [], "ok"⟩,
  ⟨"a common table expression that is not recursive", "WITH a(n) AS (SELECT 'w') INSERT INTO x_t(v) SELECT n FROM a", [], "ok"⟩,
  ⟨"RETURNING", "INSERT INTO x_t(v) VALUES ('r') RETURNING k", [], "ok"⟩,
  ⟨"a semicolon at the end", "INSERT INTO x_t(v) VALUES ('a');", [], "ok"⟩,
  ⟨"white space and comments after the semicolon", "INSERT INTO x_t(v) VALUES ('b') ; -- done\n /* really; */ \t\x0c\r\n", [], "ok"⟩,
  ⟨"a semicolon in a string", "INSERT INTO x_t(v) VALUES (';')", [], "ok"⟩,
  ⟨"a semicolon in a comment at the end", "INSERT INTO \"x_t\"(v) VALUES ('c') -- a comment; with a semicolon", [], "ok"⟩,
  ⟨"an unterminated comment at the end", "INSERT INTO [x_t](v) VALUES ('d'); /* a comment to the end", [], "ok"⟩,
  ⟨"?2 before ?1", "INSERT INTO x_t(v) VALUES (?2 || ?1)", ["g", "f"], "ok"⟩,
  ⟨"?1 twice", "INSERT INTO x_t(v) VALUES (?1 || ?1)", ["h"], "ok"⟩,
  ⟨"? after ?3 is ?4", "INSERT INTO x_t(v) VALUES (?3 || CAST(x'3b3b' AS TEXT) || ?) ;", ["x", "y", "i", "z"], "ok"⟩,
  ⟨"vertical tabs inside white space that starts with a space", " \x0b\t\x0bINSERT INTO x_t(v) VALUES ('j')", [], "ok"⟩,
  ⟨"a vertical tab after a comment and a line feed", " -- comment\n\x0b INSERT INTO x_t(v) VALUES ('k')", [], "ok"⟩,
  ⟨"?01 is ?1", "INSERT INTO x_t(v) VALUES (?01)", ["l"], "ok"⟩,
  ⟨"?002 and ?02 are ?2", "INSERT INTO x_t(v) VALUES (?002 || ?1 || ?02)", ["m", "n"], "ok"⟩,
  ⟨"a double-quoted word that names no column is a string", "INSERT INTO x_t(v) VALUES (\"o\")", [], "ok"⟩,
  ⟨"parameter characters in a string and a comment", "INSERT INTO x_t(v) VALUES (':a @b $c #d' || ?) -- :e", ["!"], "ok"⟩,
  ⟨"parameter characters in identifiers", "SELECT 1 AS a$b, 2 AS \"$c\", 3 AS [:d], 4 AS `@e` /* $f */", [], "ok"⟩,
  ⟨"parameter characters in quoted column names", "INSERT INTO x_t(v) SELECT \"x:y\" || [$z] || ?2 FROM (SELECT ?1 AS \"x:y\", 'q' AS [$z])", ["s", "t"], "ok"⟩,
  ⟨"?1 in two rows", "INSERT INTO x_t(v) VALUES (?1), (?1 || 'x')", ["u"], "ok"⟩,
  ⟨"a window function", "SELECT v, row_number() OVER (ORDER BY v) FROM x_t ORDER BY 2 DESC", [], "ok"⟩,
  ⟨"view names in strings and a comment", "SELECT k FROM x_t WHERE v = 'live_nodes' OR v = 'it''s trash' -- x_v", [], "ok"⟩,
  ⟨"a view's name as a value", "INSERT INTO x_u VALUES ('x_v') -- x_v", [], "ok"⟩,
  ⟨"AUTOINCREMENT updates sqlite_sequence", "INSERT INTO x_a(v) VALUES ('a')", [], "ok"⟩,
  ⟨"a read of sqlite_sequence", "SELECT seq FROM sqlite_sequence", [], "ok"⟩,
  ⟨"a trigger that writes an x_ table", "INSERT INTO x_trig_ok VALUES ('tok')", [], "ok"⟩,
  ⟨"a trigger whose insert updates sqlite_sequence", "INSERT INTO x_trig_auto VALUES ('tauto')", [], "ok"⟩,
  ⟨"a write to the format's tables", "DELETE FROM nodes", [], "INVALID_ARGUMENT"⟩,
  ⟨"a write to the format's tables after a common table expression", "WITH a(n) AS (SELECT 1) DELETE FROM nodes", [], "INVALID_ARGUMENT"⟩,
  ⟨"an update of the format's tables", "UPDATE nodes SET name = 'b'", [], "INVALID_ARGUMENT"⟩,
  ⟨"a delete of versions", "DELETE FROM versions", [], "INVALID_ARGUMENT"⟩,
  ⟨"an insert into container_properties", "INSERT INTO container_properties VALUES ('k', 'v')", [], "INVALID_ARGUMENT"⟩,
  ⟨"an update of blob_chunks", "UPDATE blob_chunks SET data = X'00' WHERE seq = 0", [], "INVALID_ARGUMENT"⟩,
  ⟨"a read of the search index", "SELECT * FROM cache_search_data", [], "INVALID_ARGUMENT"⟩,
  ⟨"a write to the search index", "DELETE FROM cache_search_docsize", [], "INVALID_ARGUMENT"⟩,
  ⟨"a query of the search index", "SELECT rowid FROM cache_search WHERE cache_search MATCH 'a'", [], "INVALID_ARGUMENT"⟩,
  ⟨"a command to a virtual table", "INSERT INTO x_f(x_f) VALUES ('rebuild')", [], "INVALID_ARGUMENT"⟩,
  ⟨"a write to a virtual table", "INSERT INTO x_f VALUES ('a')", [], "INVALID_ARGUMENT"⟩,
  ⟨"a read of a virtual table", "SELECT * FROM x_f", [], "INVALID_ARGUMENT"⟩,
  ⟨"a pragma function", "SELECT * FROM pragma_table_info('nodes')", [], "INVALID_ARGUMENT"⟩,
  ⟨"a table-valued function", "SELECT * FROM json_each('[1]')", [], "INVALID_ARGUMENT"⟩,
  ⟨"a read of the view trash", "SELECT * FROM trash", [], "INVALID_ARGUMENT"⟩,
  ⟨"a read of the view live_nodes", "SELECT * FROM live_nodes", [], "INVALID_ARGUMENT"⟩,
  ⟨"a view's name in single quotes", "SELECT * FROM 'trash'", [], "INVALID_ARGUMENT"⟩,
  ⟨"a view's name in double quotes and another case", "SELECT * FROM main.\"Trash\"", [], "INVALID_ARGUMENT"⟩,
  ⟨"a view's name in another case", "SELECT * FROM main.Version_Tips", [], "INVALID_ARGUMENT"⟩,
  ⟨"a view's name in double quotes", "SELECT id FROM \"live_nodes\"", [], "INVALID_ARGUMENT"⟩,
  ⟨"a view's name in brackets", "SELECT count(*) FROM [live_nodes]", [], "INVALID_ARGUMENT"⟩,
  ⟨"a view in a join", "SELECT * FROM x_t JOIN 'Live_Nodes'", [], "INVALID_ARGUMENT"⟩,
  ⟨"an app's view", "SELECT * FROM x_v", [], "INVALID_ARGUMENT"⟩,
  ⟨"an app's view with a space in its name", "SELECT * FROM \"x odd\"", [], "INVALID_ARGUMENT"⟩,
  ⟨"an app's view with a space in brackets", "SELECT * FROM [x odd]", [], "INVALID_ARGUMENT"⟩,
  ⟨"an app's view in single quotes", "SELECT * FROM 'x_v'", [], "INVALID_ARGUMENT"⟩,
  ⟨"an app's view in another case", "SELECT * FROM main.X_V", [], "INVALID_ARGUMENT"⟩,
  ⟨"an app's view in backticks in a subquery", "SELECT (SELECT count(*) FROM `x_v`)", [], "INVALID_ARGUMENT"⟩,
  ⟨"count(*) of an app's view", "SELECT count(*) FROM x_v", [], "INVALID_ARGUMENT"⟩,
  ⟨"count(*) of the view trash", "SELECT count(*) FROM trash", [], "INVALID_ARGUMENT"⟩,
  ⟨"count(*) of the search index", "SELECT count(*) FROM cache_search_data", [], "INVALID_ARGUMENT"⟩,
  ⟨"an app's view in EXISTS", "SELECT EXISTS (SELECT 1 FROM x_v)", [], "INVALID_ARGUMENT"⟩,
  ⟨"an insert that reads a view", "INSERT INTO x_u SELECT v FROM x_v", [], "INVALID_ARGUMENT"⟩,
  ⟨"an insert that reads a view in quotes and another case", "INSERT INTO x_u SELECT v FROM 'X_V'", [], "INVALID_ARGUMENT"⟩,
  ⟨"the temporary schema", "SELECT * FROM temp.sqlite_schema", [], "INVALID_ARGUMENT"⟩,
  ⟨"the temporary schema by its old name", "SELECT * FROM temp.sqlite_master", [], "INVALID_ARGUMENT"⟩,
  ⟨"the temporary schema by its other name", "SELECT * FROM sqlite_temp_schema", [], "INVALID_ARGUMENT"⟩,
  ⟨"an update of sqlite_sequence", "UPDATE sqlite_sequence SET seq = 100", [], "INVALID_ARGUMENT"⟩,
  ⟨"a delete of sqlite_sequence", "DELETE FROM sqlite_sequence", [], "INVALID_ARGUMENT"⟩,
  ⟨"an insert into sqlite_sequence", "INSERT INTO sqlite_sequence VALUES ('x_u', 7)", [], "INVALID_ARGUMENT"⟩,
  ⟨"a missing table", "SELECT * FROM x_missing", [], "INVALID_ARGUMENT"⟩,
  ⟨"a syntax error", "create", [], "INVALID_ARGUMENT"⟩,
  ⟨"WITH RECURSIVE", "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) INSERT INTO x_t(v) SELECT n FROM c", [], "INVALID_ARGUMENT"⟩,
  ⟨"a recursive common table expression without RECURSIVE", "WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) INSERT INTO x_t(v) SELECT n FROM c", [], "INVALID_ARGUMENT"⟩,
  ⟨"a recursive common table expression in a subquery", "SELECT (WITH /* recursive */ c(n) AS (SELECT 1 UNION SELECT n+1 FROM c WHERE n<3) SELECT max(n) FROM c)", [], "INVALID_ARGUMENT"⟩,
  ⟨"a recursive common table expression with LIMIT", "INSERT INTO x_t(v) WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c ORDER BY 1 LIMIT 3) SELECT n FROM c", [], "INVALID_ARGUMENT"⟩,
  ⟨"a trigger that writes the format's tables", "INSERT INTO x_trig_nodes VALUES ('t')", [], "INVALID_ARGUMENT"⟩,
  ⟨"a trigger that writes sqlite_sequence", "INSERT INTO x_trig_seq VALUES ('t')", [], "INVALID_ARGUMENT"⟩,
  ⟨"a trigger that reads an app's view", "INSERT INTO x_trig_view VALUES ('t')", [], "INVALID_ARGUMENT"⟩,
  ⟨"a trigger that reads the view trash", "INSERT INTO x_trig_trash VALUES ('t')", [], "INVALID_ARGUMENT"⟩,
  ⟨"a trigger that writes a virtual table", "INSERT INTO x_trig_fts VALUES ('t')", [], "INVALID_ARGUMENT"⟩,
  ⟨"PRAGMA", "PRAGMA user_version", [], "INVALID_ARGUMENT"⟩,
  ⟨"PRAGMA that sets", "PRAGMA foreign_keys = OFF", [], "INVALID_ARGUMENT"⟩,
  ⟨"PRAGMA with a named parameter", "PRAGMA $name", [], "INVALID_ARGUMENT"⟩,
  ⟨"ATTACH", "ATTACH ':memory:' AS m", [], "INVALID_ARGUMENT"⟩,
  ⟨"DETACH", "DETACH m", [], "INVALID_ARGUMENT"⟩,
  ⟨"BEGIN", "BEGIN", [], "INVALID_ARGUMENT"⟩,
  ⟨"SAVEPOINT", "SAVEPOINT s", [], "INVALID_ARGUMENT"⟩,
  ⟨"CREATE TABLE", "CREATE TABLE x_new(a)", [], "INVALID_ARGUMENT"⟩,
  ⟨"CREATE TEMP TABLE", "CREATE TEMP TABLE x_tmp(a)", [], "INVALID_ARGUMENT"⟩,
  ⟨"CREATE INDEX", "CREATE INDEX x_t_v2 ON x_t(v)", [], "INVALID_ARGUMENT"⟩,
  ⟨"ALTER TABLE", "ALTER TABLE x_t ADD COLUMN w", [], "INVALID_ARGUMENT"⟩,
  ⟨"DROP TABLE", "DROP TABLE x_u", [], "INVALID_ARGUMENT"⟩,
  ⟨"ANALYZE", "ANALYZE", [], "INVALID_ARGUMENT"⟩,
  ⟨"REINDEX", "REINDEX", [], "INVALID_ARGUMENT"⟩,
  ⟨"EXPLAIN", "EXPLAIN INSERT INTO x_t(v) VALUES ('e')", [], "INVALID_ARGUMENT"⟩,
  ⟨"EXPLAIN of a read", "EXPLAIN SELECT * FROM x_t", [], "INVALID_ARGUMENT"⟩,
  ⟨"EXPLAIN QUERY PLAN", "explain query plan SELECT * FROM x_t", [], "INVALID_ARGUMENT"⟩,
  ⟨"VACUUM", "VACUUM", [], "INVALID_ARGUMENT"⟩,
  ⟨"VACUUM in lowercase with a schema", "vacuum main", [], "INVALID_ARGUMENT"⟩,
  ⟨"VACUUM INTO", "VACUUM INTO 'x.db'", [], "INVALID_ARGUMENT"⟩,
  ⟨"VACUUM after an empty statement", " -- a comment\n/* another */ ;vacuum main", [], "INVALID_ARGUMENT"⟩,
  ⟨"VACUUM after a vertical tab", " \x0bVACUUM", [], "INVALID_ARGUMENT"⟩,
  ⟨"VACUUM after a tab and a vertical tab", "\t\x0b vacuum main", [], "INVALID_ARGUMENT"⟩,
  ⟨"EXPLAIN after a vertical tab", " \x0bEXPLAIN SELECT * FROM x_t", [], "INVALID_ARGUMENT"⟩,
  ⟨"EXPLAIN QUERY PLAN after a vertical tab", "\n\x0bEXPLAIN QUERY PLAN SELECT * FROM x_t", [], "INVALID_ARGUMENT"⟩,
  ⟨"EXPLAIN after comments and vertical tabs", "\t\x0b\x0b /* c */ \n\x0bexplain SELECT 1", [], "INVALID_ARGUMENT"⟩,
  ⟨"EXPLAIN in mixed case after comments", " /* first */ -- line\n Explain SELECT 1", [], "INVALID_ARGUMENT"⟩,
  ⟨"an empty statement first", ";INSERT INTO x_t(v) VALUES ('semi')", [], "INVALID_ARGUMENT"⟩,
  ⟨"white space and an empty statement first", "  ; SELECT 1", [], "INVALID_ARGUMENT"⟩,
  ⟨"comments and an empty statement first", "/* first */ -- then\n;INSERT INTO x_t(v) VALUES ('semi')", [], "INVALID_ARGUMENT"⟩,
  ⟨"only a semicolon", ";", [], "INVALID_ARGUMENT"⟩,
  ⟨"nothing", "", [], "INVALID_ARGUMENT"⟩,
  ⟨"only a comment", " -- nothing\n", [], "INVALID_ARGUMENT"⟩,
  ⟨"NUL at the end", "INSERT INTO x_t(v) VALUES ('nul')\x00", [], "INVALID_ARGUMENT"⟩,
  ⟨"NUL after the semicolon", "INSERT INTO x_t(v) VALUES ('nul');\x00", [], "INVALID_ARGUMENT"⟩,
  ⟨"NUL before a second statement", "INSERT INTO x_t(v) VALUES ('nul')\x00; DELETE FROM x_t", [], "INVALID_ARGUMENT"⟩,
  ⟨"NUL in a string", "INSERT INTO x_t(v) VALUES ('nul\x00')", [], "INVALID_ARGUMENT"⟩,
  ⟨"NUL first", "\x00SELECT 1", [], "INVALID_ARGUMENT"⟩,
  ⟨"NUL in a comment at the end", "INSERT INTO x_t(v) VALUES ('nul'); --\x00", [], "INVALID_ARGUMENT"⟩,
  ⟨"two statements", "INSERT INTO x_t(v) VALUES ('one'); INSERT INTO x_t(v) VALUES ('two')", [], "INVALID_ARGUMENT"⟩,
  ⟨"two semicolons", "INSERT INTO x_t(v) VALUES ('one');;", [], "INVALID_ARGUMENT"⟩,
  ⟨"a semicolon, white space and a semicolon", "INSERT INTO x_t(v) VALUES ('one'); ;", [], "INVALID_ARGUMENT"⟩,
  ⟨"a word after the semicolon", "INSERT INTO x_t(v) VALUES ('one'); x", [], "INVALID_ARGUMENT"⟩,
  ⟨"a vertical tab right after the semicolon", "INSERT INTO x_t(v) VALUES ('one');\x0b", [], "INVALID_ARGUMENT"⟩,
  ⟨"a vertical tab after the semicolon and a space", "INSERT INTO x_t(v) VALUES ('one'); \x0b", [], "INVALID_ARGUMENT"⟩,
  ⟨"a vertical tab before the semicolon", "INSERT INTO x_t(v) VALUES ('one')\x0b;", [], "INVALID_ARGUMENT"⟩,
  ⟨"a no-break space after the semicolon", "SELECT 1;\u00a0", [], "INVALID_ARGUMENT"⟩,
  ⟨"a PRAGMA after the semicolon", "SELECT 1; PRAGMA query_only = 1", [], "INVALID_ARGUMENT"⟩,
  ⟨"a PRAGMA after a comment", "SELECT 1 /* a */; -- b\nPRAGMA query_only = 1", [], "INVALID_ARGUMENT"⟩,
  ⟨"a missing table after the semicolon", "INSERT INTO x_t(v) VALUES ('one'); SELECT * FROM x_missing", [], "INVALID_ARGUMENT"⟩,
  ⟨"a syntax error after the semicolon", "INSERT INTO x_t(v) VALUES ('one'); (", [], "INVALID_ARGUMENT"⟩,
  ⟨"a semicolon inside a named parameter", "INSERT INTO x_t(v) VALUES ($a(;)); x", ["one"], "INVALID_ARGUMENT"⟩,
  ⟨"a vertical tab first", "\x0bINSERT INTO x_t(v) VALUES ('one')", [], "INVALID_ARGUMENT"⟩,
  ⟨"a vertical tab after a comment", "/* a */\x0bINSERT INTO x_t(v) VALUES ('one')", [], "INVALID_ARGUMENT"⟩,
  ⟨"an empty statement after a vertical tab", " \x0b; INSERT INTO x_t(v) VALUES ('one')", [], "INVALID_ARGUMENT"⟩,
  ⟨"a no-break space first", "\u00a0SELECT 1", [], "INVALID_ARGUMENT"⟩,
  ⟨"one parameter and no value", "INSERT INTO x_t(v) VALUES (?)", [], "INVALID_ARGUMENT"⟩,
  ⟨"one parameter and two values", "INSERT INTO x_t(v) VALUES (?)", ["one", "two"], "INVALID_ARGUMENT"⟩,
  ⟨"no parameter and one value", "INSERT INTO x_t(v) VALUES ('one')", ["one"], "INVALID_ARGUMENT"⟩,
  ⟨"?2 and one value", "INSERT INTO x_t(v) VALUES (?2)", ["one"], "INVALID_ARGUMENT"⟩,
  ⟨"two parameters and one value", "INSERT INTO x_t(v) VALUES (?1 || ?2)", ["one"], "INVALID_ARGUMENT"⟩,
  ⟨":a", "INSERT INTO x_t(v) VALUES (:a)", ["one"], "INVALID_ARGUMENT"⟩,
  ⟨"@a", "INSERT INTO x_t(v) VALUES (@a)", ["one"], "INVALID_ARGUMENT"⟩,
  ⟨"$a", "INSERT INTO x_t(v) VALUES ($a)", ["one"], "INVALID_ARGUMENT"⟩,
  ⟨"#a", "INSERT INTO x_t(v) VALUES (#a)", ["one"], "INVALID_ARGUMENT"⟩,
  ⟨"$a::b", "INSERT INTO x_t(v) VALUES ($a::b)", ["one"], "INVALID_ARGUMENT"⟩,
  ⟨"$a(x)", "INSERT INTO x_t(v) VALUES ($a(x))", ["one"], "INVALID_ARGUMENT"⟩,
  ⟨"$a(;)", "INSERT INTO x_t(v) VALUES ($a(;) || ';')", ["one"], "INVALID_ARGUMENT"⟩,
  ⟨"$::b", "INSERT INTO x_t(v) VALUES ($::b)", ["one"], "INVALID_ARGUMENT"⟩,
  ⟨"$1", "INSERT INTO x_t(v) VALUES ($1)", ["one"], "INVALID_ARGUMENT"⟩,
  ⟨"#1", "INSERT INTO x_t(v) VALUES (#1)", ["one"], "INVALID_ARGUMENT"⟩,
  ⟨"?1 and :a", "INSERT INTO x_t(v) VALUES (?1 || :a)", ["one", "two"], "INVALID_ARGUMENT"⟩,
  ⟨"?1 and :a in two rows", "INSERT INTO x_t(v) VALUES (?1), (:a)", ["one", "two"], "INVALID_ARGUMENT"⟩,
  ⟨"a named parameter after a comment that names one", "INSERT INTO x_t(v) VALUES (/* ? */ :a)", ["one"], "INVALID_ARGUMENT"⟩]

/-- After the last case: each query on the app connection and the text it returns. -/
def final : List (String × String) := [
  ("SELECT group_concat(v, ',') FROM (SELECT v FROM x_t ORDER BY k)", "a,w,r,a,b,;,c,d,fg,hh,i;;z,j,k,l,nmn,o,:a @b $c #d!,sqt,u,ux"),
  ("SELECT group_concat(v, ',') FROM (SELECT v FROM x_u ORDER BY rowid)", "x_v,tok"),
  ("SELECT group_concat(v, ',') FROM (SELECT v FROM x_a ORDER BY k)", "a,tauto"),
  ("SELECT CAST(seq AS TEXT) FROM sqlite_sequence WHERE name = 'x_a'", "2"),
  ("SELECT CAST(count(*) AS TEXT) FROM versions", "34")]

def Case.json (c : Case) : Json :=
  Json.mkObj [("name", toJson c.name), ("sql", toJson c.sql), ("values", toJson c.values),
              ("expect", toJson c.expect)]

/-- Writes `write_guard.json` into `dir`; false, with a message, if a check fails. -/
def generate (dir : String) : IO Bool := do
  let names := cases.map (·.name)
  if names.eraseDups.length != names.length then
    IO.eprintln "write_guard: two cases have the same name"
    return false
  let keys := cases.map fun c => (c.sql, c.values)
  if keys.eraseDups.length != keys.length then
    IO.eprintln "write_guard: two cases have the same statement and values"
    return false
  unless cases.all (fun c => c.expect == "ok" || c.expect == "INVALID_ARGUMENT") do
    IO.eprintln "write_guard: an expectation other than ok and INVALID_ARGUMENT"
    return false
  let json := Json.mkObj [
    ("format", toJson "amqhora-conformance/1"), ("slice", toJson "write_guard"),
    ("license", toJson "CC0-1.0"), ("generated_by", toJson s!"spec/WriteGuardVectors.lean, Lean {Lean.versionString}"),
    ("setup", toJson setup),
    ("cases", Json.arr (cases.map Case.json).toArray),
    ("final", Json.arr (final.map fun (q, v) => Json.mkObj [("sql", toJson q), ("value", toJson v)]).toArray)]
  IO.FS.writeFile (dir ++ "/write_guard.json") (json.pretty ++ "\n")
  let run := (cases.filter (·.expect == "ok")).length
  IO.println s!"write_guard.json: {cases.length} statements, {run} run, {cases.length - run} refused"
  return true

end WriteGuardVectors
