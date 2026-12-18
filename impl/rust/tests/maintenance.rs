//! Checking, repairing and compacting containers.

mod common;

use amqhora::testing::OpenOptionsExt;
use amqhora::{CheckOptions, Container, CreateOptions, FileOptions, Id, OpenOptions, Problem, VersionOptions};
use common::{TempPath, raw_sql, temp_path};

fn new_maintenance_container(options: CreateOptions) -> (Container, TempPath) {
    let t = temp_path("m.amqhora");
    let c = Container::create(&t.path, options.chunk_size(4)).unwrap();
    (c, t)
}

fn kinds(problems: &[Problem]) -> Vec<&'static str> {
    problems.iter().map(|p| p.kind.as_str()).collect()
}

fn expect_problems(problems: &[Problem], want: &[&str]) {
    assert_eq!(kinds(problems), want, "problems {problems:?}");
}

#[test]
fn healthy_container_has_no_problems() {
    let (c, _t) = new_maintenance_container(CreateOptions::new());
    let f = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    c.write(f, b"hello world", VersionOptions::new().media_type("text/plain")).unwrap();
    expect_problems(&c.maintenance().check(CheckOptions::new().content(true)).unwrap(), &[]);
}

// Valid UTF-8, a leading U+FEFF included, is fine; an encoded surrogate is
// not UTF-8 and is reported once, and repair leaves it.
#[test]
fn text_not_utf8_is_found() {
    let (c, t) = new_maintenance_container(CreateOptions::new());
    let f = c.create_file(Id::ROOT, "\u{FEFF}é ✓ 😀.txt", FileOptions::new()).unwrap();
    c.node_properties().set(f, "title", "naïve").unwrap();
    expect_problems(&c.maintenance().check(CheckOptions::new()).unwrap(), &[]);
    raw_sql(&t.path, "UPDATE node_properties SET value = CAST(x'eda080' AS TEXT)");
    let problems = c.maintenance().check(CheckOptions::new()).unwrap();
    expect_problems(&problems, &["invalid_text"]);
    assert_eq!(problems[0].detail, format!("node_properties.value of {} 7469746c65 is not UTF-8", f.hex()));
    expect_problems(&c.maintenance().repair(CheckOptions::new()).unwrap(), &["invalid_text"]);
}

#[test]
fn orphans_are_found_and_repaired() {
    let (c, t) = new_maintenance_container(CreateOptions::new());
    raw_sql(
        &t.path,
        "INSERT INTO blobs (hash, size) VALUES (x'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855', 0)",
    );
    raw_sql(
        &t.path,
        "INSERT INTO node_properties (node_id, key, value) VALUES (x'0102030405060708090a0b0c0d0e0f10', 'k', 1)",
    );
    let problems = c.maintenance().check(CheckOptions::new().content(true)).unwrap();
    expect_problems(&problems, &["foreign_key", "orphaned_blob"]);
    assert_eq!(problems[1].detail, "blob e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    let d = &problems[0].detail;
    assert!(d.starts_with("node_properties row ") && d.ends_with(" refers to a missing nodes"), "detail {d:?}");
    expect_problems(&c.maintenance().repair(CheckOptions::new().content(true)).unwrap(), &[]);
    expect_problems(&c.maintenance().check(CheckOptions::new().content(true)).unwrap(), &[]);
}

// A file without the optimisation indexes: check reports them, repair
// creates them as the schema has them, and the subtree walks work before and
// after.
#[test]
fn missing_indexes_are_found_and_created() {
    for dropped in [&["nodes_parent"][..], &["nodes_head"], &["nodes_parent", "nodes_head"]] {
        let t = temp_path("i.amqhora");
        Container::create(&t.path, CreateOptions::new()).unwrap().close().unwrap();
        for name in dropped {
            raw_sql(&t.path, &format!("DROP INDEX {name}"));
        }
        let c = Container::open(&t.path, OpenOptions::new()).unwrap();
        let folder = c.create_folder(Id::ROOT, "a").unwrap();
        c.create_folder(folder, "b").unwrap();
        let problems = c.maintenance().check(CheckOptions::new()).unwrap();
        let want: Vec<String> = dropped.iter().map(|n| format!("missing_index: index {n}")).collect();
        assert_eq!(problems.iter().map(ToString::to_string).collect::<Vec<_>>(), want);
        expect_problems(&c.maintenance().repair(CheckOptions::new()).unwrap(), &[]);
        expect_problems(&c.maintenance().check(CheckOptions::new()).unwrap(), &[]);
        c.trash().delete(folder).unwrap();
        c.trash().empty().unwrap();
        assert!(c.children(Id::ROOT).unwrap().is_empty());
        c.close().unwrap();
        // as a new file has them, so the file opens again
        let db = rusqlite::Connection::open(&t.path).unwrap();
        let indexes: Vec<(String, String)> = db
            .prepare("SELECT name, sql FROM sqlite_schema WHERE name IN ('nodes_parent', 'nodes_head') ORDER BY name")
            .unwrap()
            // white space aside, which the schema comparison ignores
            .query_map([], |r| Ok((r.get(0)?, r.get::<_, String>(1)?.split_whitespace().collect::<Vec<_>>().join(" "))))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        drop(db);
        assert_eq!(
            indexes,
            [
                ("nodes_head".to_owned(), "CREATE INDEX nodes_head ON nodes(head_version_id)".to_owned()),
                ("nodes_parent".to_owned(), "CREATE INDEX nodes_parent ON nodes(parent_id)".to_owned()),
            ]
        );
        Container::open(&t.path, OpenOptions::new()).unwrap().close().unwrap();
    }
}

#[test]
fn damaged_content_is_found_and_stays() {
    let (c, t) = new_maintenance_container(CreateOptions::new());
    let f = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    c.write(f, b"hello world", VersionOptions::new().media_type("text/plain")).unwrap();
    raw_sql(&t.path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0");
    let problems = c.maintenance().check(CheckOptions::new().content(true)).unwrap();
    expect_problems(&problems, &["damaged_content"]);
    assert!(problems[0].detail.ends_with(": the content does not match its hash"), "{:?}", problems[0].detail);
    expect_problems(&c.maintenance().check(CheckOptions::new()).unwrap(), &[]);
    raw_sql(&t.path, "DELETE FROM blob_chunks WHERE seq = 1");
    let problems = c.maintenance().repair(CheckOptions::new().content(true)).unwrap();
    expect_problems(&problems, &["damaged_content"]);
    assert!(problems[0].detail.contains("chunk 1 is missing"), "{:?}", problems[0].detail);
}

#[test]
fn node_outside_the_tree_is_found() {
    let (c, t) = new_maintenance_container(CreateOptions::new());
    let a = c.create_folder(Id::ROOT, "a").unwrap();
    let db = rusqlite::Connection::open(&t.path).unwrap();
    let trigger: String =
        db.query_row("SELECT sql FROM sqlite_schema WHERE name = 'nodes_parent_update'", [], |r| r.get(0)).unwrap();
    db.execute_batch("DROP TRIGGER nodes_parent_update").unwrap();
    db.execute("UPDATE nodes SET parent_id = id WHERE id = ?", [&a.as_bytes()[..]]).unwrap();
    db.execute_batch(&trigger).unwrap();
    db.close().unwrap();
    let problems = c.maintenance().check(CheckOptions::new().content(true)).unwrap();
    expect_problems(&problems, &["unreachable_node"]);
    assert_eq!(problems[0].detail, format!("node {a}"));
}

#[test]
fn compact_gives_space_back() {
    let (c, _t) = new_maintenance_container(CreateOptions::new());
    let f = c.create_file(Id::ROOT, "big.bin", FileOptions::new()).unwrap();
    c.write(f, &vec![0u8; 200_000], VersionOptions::new().media_type("application/octet-stream")).unwrap();
    c.trash().purge(f).unwrap();
    c.maintenance().collect_garbage().unwrap();
    let n = c.maintenance().compact().unwrap();
    assert!(n > 100_000, "compact gave back {n} bytes");
    assert_eq!(c.maintenance().compact().unwrap(), 0, "second compact");
    expect_problems(&c.maintenance().check(CheckOptions::new().content(true)).unwrap(), &[]);
}

#[test]
fn sealed_content_is_checked_while_unlocked() {
    let (c, t) = new_maintenance_container(CreateOptions::from(OpenOptions::new().argon2(8, 1)));
    c.encryption().add_password("pw", "").unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, b"secret!!", VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed)).unwrap();
    expect_problems(&c.maintenance().check(CheckOptions::new().content(true)).unwrap(), &[]);
    // change the last byte of the tag
    raw_sql(
        &t.path,
        "UPDATE blob_chunks SET data = CAST(substr(data, 1, length(data) - 1) || \
         CASE WHEN substr(data, -1) = x'00' THEN x'01' ELSE x'00' END AS BLOB) WHERE seq = 0",
    );
    let problems = c.maintenance().check(CheckOptions::new().content(true)).unwrap();
    expect_problems(&problems, &["damaged_content"]);
    assert!(problems[0].detail.contains("chunk 0 does not open"), "{:?}", problems[0].detail);
    c.encryption().lock();
    expect_problems(&c.maintenance().check(CheckOptions::new().content(true)).unwrap(), &[]);
}
