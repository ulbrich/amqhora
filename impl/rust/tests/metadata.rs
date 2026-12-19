//! Node properties, the register of extension tables and search: what the
//! conformance tests cannot reach.

mod common;

use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::atomic::Ordering;

use amqhora::testing::OpenOptionsExt;
use amqhora::{
    CheckOptions, CleanCopyOptions, Code, Container, CreateOptions, DEFAULT_SEARCH_LIMIT, FileOptions, Id,
    MAX_SEARCH_LIMIT, OpenOptions, PROPERTY_PURPOSE, PROPERTY_TAGS, PROPERTY_TITLE, VersionOptions,
};
use common::{ScriptedClock, code, new_container, open, raw_sql, temp_path};

fn write(c: &Container, file: Id, content: &[u8], media_type: &str) -> Id {
    c.write(file, content, VersionOptions::new().media_type(media_type)).unwrap()
}

/// The paths of a query's hits.
fn search_paths(c: &Container, query: &str) -> Vec<String> {
    c.search().query(query, DEFAULT_SEARCH_LIMIT).unwrap().into_iter().map(|h| h.path).collect()
}

fn sorted(mut v: Vec<String>) -> Vec<String> {
    v.sort();
    v
}

#[test]
fn node_properties_change_no_node() {
    let (c, _t) = new_container();
    let props = c.node_properties();
    let f = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    let before = c.node(f).unwrap();
    props.set(f, PROPERTY_TITLE, "A title").unwrap();
    props.set(f, PROPERTY_TAGS, r#"["invoice","2026"]"#).unwrap();
    assert_eq!(c.node(f).unwrap(), before, "setting a property changed the node");
    assert_eq!(props.get(f, PROPERTY_TITLE).unwrap().as_deref(), Some("A title"));
    assert_eq!(props.get(f, "missing").unwrap(), None);
    let all = props.all(f).unwrap();
    assert_eq!(all.len(), 2);
    assert_eq!(all["tags"], r#"["invoice","2026"]"#);
    props.remove(f, PROPERTY_TITLE).unwrap();
    props.remove(f, "never set").unwrap();
    assert_eq!(props.all(f).unwrap().len(), 1);
    // the root, a read-only file and a node in the trash carry properties too
    props.set(Id::ROOT, "k", "root").unwrap();
    c.set_writable(f, false).unwrap();
    props.set(f, "k", "read-only").unwrap();
    c.trash().delete(f).unwrap();
    props.set(f, "k", "in the trash").unwrap();
    // a copy copies them, a hard delete removes them
    c.trash().restore(f).unwrap();
    let copy = c.copy_as(f, Id::ROOT, "b.txt").unwrap();
    assert_eq!(props.all(copy).unwrap()["k"], "in the trash");
    c.trash().purge(f).unwrap();
    let d = c.maintenance().dump().unwrap();
    assert!(d.node_properties.iter().all(|p| p.node != f.hex()), "a purged node keeps its properties");
}

#[test]
fn node_property_checks() {
    let (c, _t) = new_container();
    let props = c.node_properties();
    let f = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    let missing = Id::parse("0000000000000000000000000000ffff").unwrap();
    let (k255, k256) = ("k".repeat(255), "k".repeat(256));
    let (v64k, v64k1) = ("v".repeat(65536), "v".repeat(65537));
    for (node, key, value, want) in [
        (missing, "", v64k1.as_str(), Some(Code::NotFound)),
        (f, "", v64k1.as_str(), Some(Code::InvalidProperty)),
        (f, k256.as_str(), "x", Some(Code::InvalidProperty)),
        (f, k255.as_str(), v64k.as_str(), None),
        (f, "k", v64k1.as_str(), Some(Code::InvalidProperty)),
    ] {
        match want {
            None => props.set(node, key, value).unwrap(),
            Some(want) => assert_eq!(code(props.set(node, key, value)), want, "{node} {:.10}", key),
        }
    }
    assert_eq!(code(props.remove(missing, "k")), Code::NotFound);
    assert_eq!(code(props.get(missing, "k")), Code::NotFound);
    assert_eq!(code(props.all(missing)), Code::NotFound);
}

// Values that are not text, which another program may store, read as not
// set and dump as null; text that is not UTF-8 is damage.
#[test]
fn node_properties_that_are_not_text() {
    let t = temp_path("p.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    c.close().unwrap();
    let n = f.hex();
    raw_sql(
        &t.path,
        &format!(
            "INSERT INTO node_properties VALUES (x'{n}', 'n', 42), (x'{n}', 'b', x'00ff'), (x'{n}', 'z', NULL), \
             (x'{n}', 't', 'text')"
        ),
    );
    let c = open(&t.path).unwrap();
    assert_eq!(c.node_properties().get(f, "n").unwrap(), None);
    assert_eq!(c.node_properties().all(f).unwrap(), BTreeMap::from([("t".to_owned(), "text".to_owned())]));
    let d = c.maintenance().dump().unwrap();
    let values: Vec<_> = d.node_properties.iter().map(|p| (p.key.as_str(), p.value.as_deref())).collect();
    assert_eq!(values, [("b", None), ("n", None), ("t", Some("text")), ("z", None)]);
    // setting a key replaces the value, whatever it was
    c.node_properties().set(f, "b", "now text").unwrap();
    assert_eq!(c.node_properties().get(f, "b").unwrap().as_deref(), Some("now text"));
    c.close().unwrap();
    raw_sql(&t.path, "UPDATE node_properties SET value = CAST(x'61ff' AS TEXT) WHERE key = 't'");
    let c = open(&t.path).unwrap();
    assert_eq!(code(c.node_properties().get(f, "t")), Code::Corrupt);
    assert_eq!(code(c.node_properties().all(f)), Code::Corrupt);
}

fn clocked(clock: &Arc<ScriptedClock>) -> CreateOptions {
    CreateOptions::from(OpenOptions::new().clock(clock.clone()))
}

#[test]
fn extension_register() {
    let clock = Arc::new(ScriptedClock::default());
    clock.0.store(1000, Ordering::SeqCst);
    let c = Container::create_in_memory(clocked(&clock)).unwrap();
    let ext = c.extensions();
    let (o1024, o1025, p64k, p64k1) = ("o".repeat(1024), "o".repeat(1025), "p".repeat(65536), "p".repeat(65537));
    let (n255, n256) = (format!("x_{}", "a".repeat(253)), format!("x_{}", "a".repeat(254)));
    for (name, purpose, owner, want) in [
        ("", "", o1025.as_str(), Some(Code::InvalidTable)),
        ("x_", "p", "", Some(Code::InvalidTable)),
        ("cache_", "p", "", Some(Code::InvalidTable)),
        ("X_app", "p", "", Some(Code::InvalidTable)),
        ("x_app-data", "p", "", Some(Code::InvalidTable)),
        ("app", "p", "", Some(Code::InvalidTable)),
        (n256.as_str(), "p", "", Some(Code::InvalidTable)),
        ("x_app", "", o1025.as_str(), Some(Code::InvalidProperty)),
        ("x_app", p64k1.as_str(), "", Some(Code::InvalidProperty)),
        ("x_app", "p", o1025.as_str(), Some(Code::InvalidProperty)),
        (n255.as_str(), p64k.as_str(), o1024.as_str(), None),
        ("cache_thumbs", "Thumbnails", "", None),
        ("x_acme_log", "One row per change", "ACME Notes 2.1", None),
    ] {
        match want {
            None => ext.register(name, purpose, owner).unwrap(),
            Some(want) => assert_eq!(code(ext.register(name, purpose, owner)), want, "{name:.12}"),
        }
    }
    let e = ext.get("x_acme_log").unwrap().unwrap();
    assert_eq!(
        (e.purpose.as_str(), e.owner.as_deref(), e.changed_at),
        ("One row per change", Some("ACME Notes 2.1"), 1000)
    );
    // the same again changes nothing; another owner replaces it
    clock.0.store(2000, Ordering::SeqCst);
    ext.register("x_acme_log", "One row per change", "ACME Notes 2.1").unwrap();
    assert_eq!(ext.get("x_acme_log").unwrap().unwrap().changed_at, 1000, "registering again changed it");
    ext.register("x_acme_log", "One row per change", "").unwrap();
    let e = ext.get("x_acme_log").unwrap().unwrap();
    assert_eq!((e.changed_at, e.owner), (2000, None));
    let all = ext.all().unwrap();
    assert_eq!(all.len(), 3);
    assert_eq!((all[0].name.as_str(), all[2].name.as_str()), ("cache_thumbs", "x_acme_log"));
    ext.remove("x_acme_log").unwrap();
    ext.remove("x_never").unwrap();
    ext.remove("not valid").unwrap();
    assert_eq!(ext.get("x_acme_log").unwrap(), None);
}

#[test]
fn check_reports_a_missing_extension_table() {
    let (c, _t) = new_container();
    c.extensions().register("x_later", "Comes with the next migration", "").unwrap();
    c.extensions().register("x_now", "Made below", "").unwrap();
    let problems = c.maintenance().check(CheckOptions::new()).unwrap();
    assert_eq!(problems.len(), 2, "{problems:?}");
    assert_eq!(problems[0].kind.as_str(), "missing_extension_table");
    assert_eq!(problems[0].detail, "table x_later");
    assert_eq!(c.maintenance().repair(CheckOptions::new()).unwrap().len(), 2, "repair changed the register");
}

#[test]
fn check_reports_unregistered_tables_and_bad_foreign_keys() {
    let (c, _t) = new_container();
    c.extensions().register("x_tasks", "One row per task", "").unwrap();
    c.extensions().register("x_find", "Full-text search over the tasks", "").unwrap();
    let app = c.open_app_connection().unwrap();
    app.execute_batch(APP_TABLES).unwrap();
    let problems: Vec<String> =
        c.maintenance().check(CheckOptions::new()).unwrap().iter().map(ToString::to_string).collect();
    assert_eq!(problems, CHECK_FINDS);
    let repaired: Vec<String> =
        c.maintenance().repair(CheckOptions::new()).unwrap().iter().map(ToString::to_string).collect();
    assert_eq!(repaired, CHECK_FINDS, "repair changed them");
}

/// App tables with one table missing from the register and two foreign keys
/// that break R12; the same in every implementation's tests.
const APP_TABLES: &str = "
    CREATE TABLE x_tasks (id INTEGER PRIMARY KEY, node BLOB REFERENCES nodes(id) ON DELETE CASCADE, title TEXT);
    CREATE TABLE x_notes (
      node BLOB REFERENCES nodes ON DELETE CASCADE,
      parent BLOB REFERENCES nodes(parent_id) ON DELETE CASCADE,
      version BLOB REFERENCES versions(id),
      task INTEGER REFERENCES x_tasks);
    CREATE VIRTUAL TABLE x_find USING fts5(text);";

const CHECK_FINDS: [&str; 4] = [
    "foreign_key: x_notes has a foreign key to columns that are not unique",
    "unregistered_extension_table: table x_notes",
    "extension_foreign_key: table x_notes: foreign key (parent) to nodes",
    "extension_foreign_key: table x_notes: foreign key (version) to versions",
];

#[test]
fn search() {
    let (c, _t) = new_container();
    let docs = c.create_folder(Id::ROOT, "Docs").unwrap();
    let f = c.create_file(docs, "notes.md", FileOptions::new()).unwrap();
    let v = write(&c, f, b"Meeting about the invoice", "text/markdown; charset=utf-8");
    c.node_properties().set(docs, PROPERTY_PURPOSE, "Where Café Über keeps its papers").unwrap();
    let hits = c.search().query("invoice", 10).unwrap();
    assert_eq!(hits.len(), 1, "{hits:?}");
    assert_eq!((hits[0].node, hits[0].version, hits[0].path.as_str()), (f, Some(v), "Docs/notes.md"));
    assert!(hits[0].snippet.contains("[invoice]"), "{hits:?}");
    assert_eq!(search_paths(&c, "cafe uber"), ["Docs"], "diacritics");
    // a rename, a new version and the trash show at once
    c.rename(f, "minutes.md").unwrap();
    write(&c, f, b"nothing to pay", "text/plain");
    assert!(search_paths(&c, "invoice").is_empty(), "old content found");
    assert_eq!(search_paths(&c, "minutes pay"), ["Docs/minutes.md"]);
    c.trash().delete(docs).unwrap();
    assert!(search_paths(&c, "pay").is_empty(), "the trash is found");
    let long = "a".repeat(4097);
    for (query, limit) in [
        ("", 1),
        ("   ", 1),
        (long.as_str(), 1),
        ("\"unclosed", 1),
        ("a.b", 1),
        ("(a", 1),
        ("a:b", 1),
        ("a", 0),
        ("a", 1001),
    ] {
        assert_eq!(code(c.search().query(query, limit)), Code::InvalidQuery, "{query:.12} {limit}");
    }
    for query in ["a".repeat(4096).as_str(), "\"a phrase\"", "a OR b", "pre*"] {
        c.search().query(query, MAX_SEARCH_LIMIT).unwrap();
    }
    c.search().drop().unwrap();
    c.search().drop().unwrap();
    assert!(search_paths(&c, "nothing").is_empty());
}

// Media types, invalid UTF-8 and the 16 MiB boundary.
#[test]
fn search_indexes_only_plain_text_content() {
    let (c, _t) = new_container();
    let add = |name: &str, media_type: &str, content: &[u8]| {
        let f = c.create_file(Id::ROOT, name, FileOptions::new()).unwrap();
        write(&c, f, content, media_type);
    };
    add("json", "application/ld+json", br#"{"word": "needle"}"#);
    add("toml", "Application/TOML", br#"word = "needle""#);
    add("binary", "application/octet-stream", b"needle");
    add("bad utf-8", "text/plain", b"needle \xff");
    let limit = b"x ".repeat(8 << 20);
    add("16 MiB", "text/plain", &[&limit[..limit.len() - 7], b" needle"].concat());
    add("16 MiB + 1", "text/plain", &[&limit[..limit.len() - 6], b" needle"].concat());
    assert_eq!(sorted(search_paths(&c, "needle")), ["16 MiB", "json", "toml"]);
}

// A search index another program wrote, damaged in its shadow tables, is
// dropped and built again before the first search: the library never reads
// a cache_search it did not make on its own connection.
#[test]
fn damaged_search_index_is_rebuilt() {
    let t = temp_path("s.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "report.txt", FileOptions::new()).unwrap();
    write(&c, f, b"quarterly figures", "text/plain");
    assert_eq!(search_paths(&c, "figures").len(), 1);
    c.close().unwrap();
    for damage in [
        "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1",
        "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead')",
        "UPDATE cache_search_content SET c0 = 'ghost'",
        "DROP TABLE cache_search; CREATE TABLE cache_search (name TEXT, ghost TEXT)",
        "DROP TABLE cache_search; CREATE VIRTUAL TABLE cache_search USING fts5(name, ghost)",
        "DROP TABLE cache_search; CREATE TABLE cache_search_data (ghost)",
    ] {
        raw_sql(&t.path, damage);
        let c = open(&t.path).unwrap();
        assert_eq!(search_paths(&c, "figures"), ["report.txt"], "{damage}");
        assert!(search_paths(&c, "ghost").is_empty(), "{damage}");
        c.close().unwrap();
    }
}

// Another connection's commit (PRAGMA data_version) makes the next search
// build the index again.
#[test]
fn search_index_written_by_another_connection_is_rebuilt() {
    let (c, t) = new_container();
    c.create_file(Id::ROOT, "report.txt", FileOptions::new()).unwrap();
    c.search().refresh().unwrap();
    raw_sql(&t.path, "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead')");
    assert!(search_paths(&c, "ghost").is_empty());
    assert_eq!(search_paths(&c, "report").len(), 1);
}

// A container opened read-only searches an index of its own in a temporary
// database: the same hits in the same order as a read-write open, the file
// unchanged, the file's own cache_search (forged and damaged here) never
// read, and a change by another connection found by the next search.
#[test]
fn read_only_search() {
    let t = temp_path("s.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let docs = c.create_folder(Id::ROOT, "Docs").unwrap();
    c.node_properties().set(docs, PROPERTY_TITLE, "Quarterly papers").unwrap();
    let f = c.create_file(docs, "report.txt", FileOptions::new()).unwrap();
    write(&c, f, b"quarterly figures", "text/plain");
    let g = c.create_file(docs, "notes.md", FileOptions::new()).unwrap();
    write(&c, g, b"figures, more figures and a report", "text/markdown");
    let queries = ["figures", "quarterly", "report OR papers", "fig*", "title: papers"];
    let expected: Vec<_> = queries.iter().map(|q| c.search().query(q, DEFAULT_SEARCH_LIMIT).unwrap()).collect();
    c.close().unwrap();
    raw_sql(
        &t.path,
        "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead'); \
         UPDATE cache_search SET name = 'ghost' WHERE name = 'report.txt'; \
         UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1",
    );
    let before = std::fs::read(&t.path).unwrap();

    let r = Container::open(&t.path, OpenOptions::new().read_only(true)).unwrap();
    for (q, want) in queries.iter().zip(&expected) {
        assert_eq!(&r.search().query(q, DEFAULT_SEARCH_LIMIT).unwrap(), want, "{q}");
    }
    assert!(search_paths(&r, "ghost").is_empty());
    r.search().refresh().unwrap();
    assert!(matches!(r.search().drop(), Err(amqhora::Error::Sqlite(e)) if e.code() == Some(8)));
    assert_eq!(sorted(search_paths(&r, "quarterly")), ["Docs", "Docs/report.txt"]);
    r.close().unwrap();
    assert_eq!(std::fs::read(&t.path).unwrap(), before, "a read-only search wrote the file");

    let r = Container::open(&t.path, OpenOptions::new().read_only(true)).unwrap();
    assert_eq!(sorted(search_paths(&r, "figures")), ["Docs/notes.md", "Docs/report.txt"]);
    let w = open(&t.path).unwrap();
    w.rename(f, "summary.txt").unwrap();
    write(&w, g, b"nothing left", "text/plain");
    w.trash().delete(docs).unwrap();
    let h = w.create_file(Id::ROOT, "new.txt", FileOptions::new()).unwrap();
    write(&w, h, b"fresh figures", "text/plain");
    w.close().unwrap();
    assert_eq!(search_paths(&r, "figures"), ["new.txt"]);
    assert!(search_paths(&r, "summary").is_empty());
    r.close().unwrap();
}

#[test]
fn clean_copy_leaves_the_search_index_out() {
    let (c, t) = new_container();
    let f = c.create_file(Id::ROOT, "secret.txt", FileOptions::new()).unwrap();
    write(&c, f, b"password hunter2", "text/plain");
    c.search().refresh().unwrap();
    raw_sql(&t.path, "CREATE TABLE cache_thumbs (k TEXT); CREATE INDEX cache_thumbs_k ON cache_thumbs(k)");
    let path = t.dir.path().join("clean.amqhora");
    c.maintenance().clean_copy(&path, CleanCopyOptions::new()).unwrap();
    let db = rusqlite::Connection::open(&path).unwrap();
    let n: i64 = db.query_row("SELECT count(*) FROM sqlite_schema WHERE name LIKE 'cache%'", [], |r| r.get(0)).unwrap();
    assert_eq!(n, 0, "the clean copy has cache tables");
    drop(db);
    let copy = open(&path).unwrap();
    assert_eq!(search_paths(&copy, "hunter2").len(), 1);
}

// With a virtual table in the file, quick_check runs table by table without
// it, and still finds a broken CHECK constraint.
#[test]
fn quick_check_with_a_virtual_table_still_finds_damage() {
    let t = temp_path("s.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    c.search().refresh().unwrap();
    c.close().unwrap();
    raw_sql(&t.path, "PRAGMA ignore_check_constraints = ON; UPDATE nodes SET is_writable = 5 WHERE type = 'file'");
    assert_eq!(code(open(&t.path)), Code::Corrupt);
}

// Merging the register: per name the later entry wins; a removal is not
// merged.
#[test]
fn merge_the_extension_register() {
    let dir = tempfile::tempdir().unwrap();
    let clock = Arc::new(ScriptedClock::default());
    clock.0.store(1000, Ordering::SeqCst);
    let a_path = dir.path().join("a.amqhora");
    let a = Container::create(&a_path, clocked(&clock)).unwrap();
    a.extensions().register("x_both", "base", "").unwrap();
    a.extensions().register("x_gone", "removed in a", "").unwrap();
    let b_path = dir.path().join("b.amqhora");
    raw_sql(&a_path, &format!("VACUUM INTO '{}'", b_path.display()));
    let b = Container::open(&b_path, OpenOptions::new().clock(clock.clone())).unwrap();
    clock.0.store(2000, Ordering::SeqCst);
    a.extensions().register("x_both", "from a", "A").unwrap();
    a.extensions().remove("x_gone").unwrap();
    clock.0.store(3000, Ordering::SeqCst);
    b.extensions().register("x_both", "from b", "").unwrap();
    b.extensions().register("cache_b", "only b", "B").unwrap();
    a.merge(&b).unwrap();
    let got = a.extensions().all().unwrap();
    let names: Vec<_> = got.iter().map(|e| e.name.as_str()).collect();
    assert_eq!(names, ["cache_b", "x_both", "x_gone"]);
    assert_eq!((got[1].purpose.as_str(), got[1].owner.as_deref()), ("from b", None));
    b.merge(&a).unwrap();
    assert_eq!(b.extensions().all().unwrap(), got, "the other way");
}

// Another connection damages the index's data blocks while the container
// is open: the next search rebuilds it instead of failing with
// SQLITE_CORRUPT_VTAB, and a check does not read it.
#[test]
fn search_index_damaged_by_another_connection_is_rebuilt() {
    let (c, t) = new_container();
    let f = c.create_file(Id::ROOT, "report.txt", FileOptions::new()).unwrap();
    write(&c, f, b"quarterly figures", "text/plain");
    assert_eq!(search_paths(&c, "figures"), ["report.txt"]);
    raw_sql(&t.path, "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1");
    assert_eq!(c.maintenance().check(CheckOptions::new()).unwrap(), [], "check read the index");
    assert_eq!(search_paths(&c, "figures"), ["report.txt"]);
    // a refused query rolls the refresh back, and the next search still works
    raw_sql(&t.path, "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1");
    assert_eq!(code(c.search().query("(a", 1)), Code::InvalidQuery);
    assert_eq!(search_paths(&c, "quarterly"), ["report.txt"]);
}

// A check of a reopened file with a damaged index reports nothing and does
// not fail: it never runs FTS5's own checks.
#[test]
fn check_does_not_read_an_untrusted_index() {
    let t = temp_path("s.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "report.txt", FileOptions::new()).unwrap();
    write(&c, f, b"quarterly figures", "text/plain");
    c.search().refresh().unwrap();
    c.close().unwrap();
    raw_sql(&t.path, "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1");
    let c = open(&t.path).unwrap();
    assert_eq!(c.maintenance().check(CheckOptions::new().content(true)).unwrap(), []);
    assert_eq!(search_paths(&c, "figures"), ["report.txt"]);
}
