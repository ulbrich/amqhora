//! Damaged and foreign files, failures inside operations, other writers.

mod common;

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use amqhora::testing::OpenOptionsExt;
use amqhora::{Code, Container, CreateOptions, FileOptions, Id, IdSource, OpenOptions, VersionOptions};
use common::*;

#[test]
fn create_turns_on_incremental_auto_vacuum() {
    let t = temp_path("v.amqhora");
    create_closed(&t.path);
    let db = rusqlite::Connection::open(&t.path).unwrap();
    let mode: i64 = db.query_row("PRAGMA auto_vacuum", [], |r| r.get(0)).unwrap();
    assert_eq!(mode, 2, "auto_vacuum is not incremental");
    let journal: String = db.query_row("PRAGMA journal_mode", [], |r| r.get(0)).unwrap();
    assert_eq!(journal, "delete");
}

#[test]
fn failed_create_leaves_nothing() {
    let t = temp_path("bad.amqhora");
    assert!(Container::create(&t.path, CreateOptions::new().chunk_size(0)).is_err());
    // fails after the file exists: the ID source panics while writing meta
    struct Panics;
    impl IdSource for Panics {
        fn next_id(&self) -> Id {
            panic!("no IDs")
        }
    }
    let result = catch_unwind(|| {
        Container::create(&t.path, CreateOptions::from(OpenOptions::new().id_source(Arc::new(Panics))))
    });
    assert!(result.is_err());
    assert_eq!(std::fs::read_dir(t.dir.path()).unwrap().count(), 0, "a failed create left files");
}

#[test]
fn failure_after_a_write_rolls_back() {
    let t = temp_path("r.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    // Write stores the blob first, then the version fails. (Open would refuse
    // the foreign trigger, so it comes after.)
    raw_sql(&t.path, "CREATE TRIGGER fail BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT, 'boom'); END");
    let before = c.maintenance().dump().unwrap();
    let err = c.write(f, b"content", VersionOptions::new().media_type("text/plain")).unwrap_err();
    assert!(err.code().is_none(), "{err}");
    assert_eq!(c.maintenance().dump().unwrap(), before, "a failed write left changes");
    c.create_folder(Id::ROOT, "still works").unwrap();
}

// The clock panics before the transaction starts; the crate's own tests
// panic inside one.
#[test]
fn panic_unlocks() {
    let clock = Arc::new(PanicClock::default());
    clock.ms.store(1, Ordering::SeqCst);
    let c = Container::create_in_memory(CreateOptions::from(OpenOptions::new().clock(clock.clone()))).unwrap();
    clock.panics.store(true, Ordering::SeqCst);
    assert!(catch_unwind(AssertUnwindSafe(|| c.create_folder(Id::ROOT, "x"))).is_err());
    clock.panics.store(false, Ordering::SeqCst);
    c.create_folder(Id::ROOT, "x").unwrap(); // a held lock would hang or fail here
}

#[test]
fn waits_for_another_writer() {
    let t = temp_path("w.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let other = rusqlite::Connection::open(&t.path).unwrap();
    other.execute_batch("BEGIN IMMEDIATE").unwrap();
    let release = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(100));
        other.execute_batch("COMMIT").unwrap();
    });
    c.create_folder(Id::ROOT, "after the lock").unwrap();
    release.join().unwrap();
}

#[test]
fn damaged_meta_is_not_a_container() {
    for sql in [
        "UPDATE meta SET value = 'x' WHERE key = 'chunk_size'",
        "UPDATE meta SET value = '0' WHERE key = 'chunk_size'",
        "UPDATE meta SET value = '+5' WHERE key = 'chunk_size'",
        "UPDATE meta SET value = '67108865' WHERE key = 'chunk_size'",
        "DELETE FROM meta WHERE key = 'container_id'",
        "UPDATE meta SET value = 'soon' WHERE key = 'created_at'",
        "UPDATE meta SET value = '8640000000000001' WHERE key = 'created_at'",
        "UPDATE meta SET value = ' 1' WHERE key = 'created_at'",
        "UPDATE meta SET value = 'one' WHERE key = 'min_reader_version'",
        "UPDATE meta SET value = '1.' WHERE key = 'format_version'",
        "UPDATE meta SET value = 'Amqhora' WHERE key = 'format'",
        "UPDATE meta SET value = CAST(x'ff' AS TEXT) WHERE key = 'created_by'",
        "DROP TABLE meta",
    ] {
        let t = temp_path("m.amqhora");
        create_closed(&t.path);
        raw_sql(&t.path, sql);
        assert_eq!(code(open(&t.path)), Code::NotAContainer, "{sql}");
    }
    // extra keys, also ones that only look like a known key, do not count
    let t = temp_path("m.amqhora");
    create_closed(&t.path);
    raw_sql(&t.path, "INSERT INTO meta (key, value) VALUES ('\u{feff}min_reader_version', '99')");
    open(&t.path).unwrap();
}

#[test]
fn other_headers() {
    for (sql, want) in [
        ("PRAGMA application_id = 1", "NOT_A_CONTAINER"),
        ("PRAGMA user_version = 2", "UNSUPPORTED_VERSION"),
        ("PRAGMA user_version = 0", "NOT_A_CONTAINER"),
    ] {
        let t = temp_path("x.amqhora");
        create_closed(&t.path);
        raw_sql(&t.path, sql);
        assert_eq!(code(open(&t.path)).as_str(), want, "{sql}");
    }
}

#[test]
fn foreign_schema_objects_are_refused() {
    for change in [
        "CREATE TRIGGER evil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END",
        "CREATE VIEW extra AS SELECT 1",
        "DROP TABLE encryption_keys",
        "DROP TRIGGER nodes_tombstone",
        "CREATE TRIGGER sqliteXevil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END",
        "PRAGMA writable_schema = ON; INSERT INTO sqlite_schema VALUES ('trigger', 'sqlite_evil', 'nodes', 0, \
         'CREATE TRIGGER sqlite_evil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END')",
        "ALTER TABLE nodes ADD COLUMN extra TEXT",
        "CREATE INDEX x_nodes_created ON nodes(created_at)",
        "CREATE TABLE app_data (k TEXT)",
        "DROP TABLE extension_tables",
        "CREATE INDEX cache_nodes_created ON nodes(created_at)",
        "DROP TRIGGER nodes_tombstone; CREATE TRIGGER nodes_tombstone AFTER DELETE ON nodes BEGIN SELECT 1; END",
        // U+00A0 instead of a space: one unknown column name to SQLite, so blob_hash is no longer guarded
        "PRAGMA writable_schema = ON; UPDATE sqlite_schema SET sql = replace(sql, 'node_id, blob_hash', \
         'node_id,' || char(160) || 'blob_hash') WHERE name = 'versions_immutable'",
        // names that only look like an extension table or a canonical trigger
        "CREATE TABLE \"\u{feff}x_ext\" (a)",
        "CREATE TABLE x_leak (d); CREATE TRIGGER \"\u{feff}nodes_parent_insert\" BEFORE DELETE ON blob_chunks \
         BEGIN INSERT INTO x_leak VALUES (old.data); END",
        "CREATE TABLE x_t (a); CREATE TRIGGER x_t_trigger AFTER INSERT ON x_t BEGIN SELECT 1; END",
        "CREATE TABLE x_t (a); CREATE VIEW x_v AS SELECT * FROM x_t",
    ] {
        let t = temp_path("s.amqhora");
        create_closed(&t.path);
        raw_sql(&t.path, change);
        assert_eq!(code(open(&t.path)), Code::NotAContainer, "{change}");
    }
    let t = temp_path("ext.amqhora");
    create_closed(&t.path);
    raw_sql(
        &t.path,
        "CREATE TABLE x_app_data (k TEXT); CREATE INDEX x_app_data_k ON x_app_data(k); \
         CREATE TABLE x_app_log (id INTEGER PRIMARY KEY AUTOINCREMENT, t TEXT); INSERT INTO x_app_log (t) VALUES ('x'); \
         ANALYZE; CREATE TABLE cache_thumbs (k TEXT); CREATE INDEX cache_thumbs_k ON cache_thumbs(k); \
         CREATE VIRTUAL TABLE cache_search USING fts5(name, title, description, purpose, tags, content, node_id UNINDEXED, version_id UNINDEXED, tokenize = 'unicode61 remove_diacritics 2'); \
         INSERT INTO cache_search (name) VALUES ('x')",
    );
    open(&t.path).unwrap().close().unwrap();
}

// A file without the two optimisation indexes opens; any
// other change of them is still refused.
#[test]
fn optimisation_indexes_may_be_missing() {
    for drop in ["DROP INDEX nodes_parent", "DROP INDEX nodes_head", "DROP INDEX nodes_parent; DROP INDEX nodes_head"] {
        let t = temp_path("i.amqhora");
        create_closed(&t.path);
        raw_sql(&t.path, drop);
        open(&t.path).unwrap().close().unwrap();
    }
    for change in [
        "DROP INDEX nodes_parent; CREATE INDEX nodes_parent ON nodes(parent_id, name)",
        "DROP INDEX nodes_head; CREATE INDEX nodes_head ON nodes(head_version_id) WHERE head_version_id IS NOT NULL",
        "DROP INDEX nodes_head; CREATE INDEX nodes_head ON versions(id)",
        "DROP INDEX nodes_parent; DROP INDEX tombstones_node",
        "DROP INDEX nodes_parent; CREATE INDEX nodes_parent2 ON nodes(parent_id)",
        "DROP INDEX nodes_head; CREATE INDEX x_nodes_head ON nodes(head_version_id)",
    ] {
        let t = temp_path("i.amqhora");
        create_closed(&t.path);
        raw_sql(&t.path, change);
        assert_eq!(code(open(&t.path)), Code::NotAContainer, "{change}");
    }
}

#[test]
fn damaged_file_is_corrupt() {
    let t = temp_path("d.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    for i in 0..200 {
        c.create_folder(Id::ROOT, &format!("folder {i}")).unwrap();
    }
    c.close().unwrap();
    let mut b = std::fs::read(&t.path).unwrap();
    let page_size = usize::from(b[16]) << 8 | usize::from(b[17]);
    // damage every other page after the schema's, keeping the header and page 1
    let mut page = 2;
    while page * page_size <= b.len() - page_size {
        for x in &mut b[(page - 1) * page_size + 100..page * page_size] {
            *x = 0xAB;
        }
        page += 2;
    }
    std::fs::write(&t.path, b).unwrap();
    assert_eq!(code(open(&t.path)), Code::Corrupt);
}

#[test]
fn broken_check_constraint_is_corrupt() {
    let t = temp_path("c.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let file = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    c.write(file, &[1], VersionOptions::new().media_type("text/plain")).unwrap();
    c.close().unwrap();
    let trigger: String = rusqlite::Connection::open(&t.path)
        .unwrap()
        .query_row("SELECT sql FROM sqlite_schema WHERE name = 'versions_immutable'", [], |r| r.get(0))
        .unwrap();
    // one batch, so that the pragma holds on the connection that updates
    raw_sql(
        &t.path,
        &format!(
            "PRAGMA ignore_check_constraints = ON; DROP TRIGGER versions_immutable; \
             UPDATE versions SET version = '1.0'; {trigger}"
        ),
    );
    assert_eq!(code(open(&t.path)), Code::Corrupt);
}

// Text in the file that is not UTF-8 cannot be a Rust string: the container
// is damaged.
#[test]
fn stored_text_that_is_not_utf8_is_corrupt() {
    let t = temp_path("u.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.close().unwrap();
    raw_sql(&t.path, "UPDATE nodes SET name = CAST(x'ff' AS TEXT) WHERE type = 'file'");
    let c = open(&t.path).unwrap();
    assert_eq!(code(c.node(f)), Code::Corrupt);
    assert_eq!(code(c.children(Id::ROOT)), Code::Corrupt);
    assert_eq!(code(c.maintenance().dump()), Code::Corrupt);
}

#[test]
fn a_sealed_name_reads_as_empty_while_locked() {
    let t = temp_path("s.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.close().unwrap();
    raw_sql(
        &t.path,
        "INSERT INTO encryption_keys (id, key_id, kdf, wrapped_key, created_at) \
         VALUES (randomblob(16), randomblob(16), 'raw', x'00', 0); \
         UPDATE nodes SET name = randomblob(70), name_mac = randomblob(32) WHERE type = 'file'",
    );
    let c = open(&t.path).unwrap();
    let n = c.node(f).unwrap();
    assert!(n.name_sealed && n.name.is_none());
    assert_eq!(code(c.path_of(f)), Code::Locked);
    assert_eq!(code(c.node_at("a")), Code::Locked);
    assert_eq!(code(c.create_file(Id::ROOT, "b", FileOptions::new())), Code::Locked);
    assert_eq!(code(c.rename(f, "b")), Code::Locked);
    let dump = c.maintenance().dump().unwrap();
    assert!(dump.nodes.iter().any(|n| n.name_sealed && n.name.is_none() && n.name_mac.is_some()));
    assert_eq!(dump.keys.len(), 1);
}

// ---------------------------------------------------------------------------
// Untrusted depth and counts (decisions D5, D7, D9)

/// The ID of node `k` of [`deep_tree`].
fn deep_id(k: u32) -> [u8; 16] {
    let mut b = [0u8; 16];
    b[0] = 0x7f;
    b[12..].copy_from_slice(&k.to_be_bytes());
    b
}

/// A container whose tree is `n` folders deep, below the root, as only a
/// damaged file can be; returns the top folder.
fn deep_tree(path: &std::path::Path, n: u32) -> Id {
    create_closed(path);
    deep_chain_into(path, n);
    Id(deep_id(1))
}

/// Adds a chain of `n` folders below the root of the container at `path`:
/// node `k` is `k` levels deep.
fn deep_chain_into(path: &std::path::Path, n: u32) {
    let mut db = rusqlite::Connection::open(path).unwrap();
    db.execute_batch("PRAGMA foreign_keys = OFF").unwrap();
    let tx = db.transaction().unwrap();
    for k in (1..=n).rev() {
        let parent = if k == 1 { [0u8; 16] } else { deep_id(k - 1) };
        tx.execute(
            "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) \
             VALUES (?, ?, 'folder', 'd', 0, 0, 0)",
            rusqlite::params![&deep_id(k)[..], &parent[..]],
        )
        .unwrap();
    }
    tx.commit().unwrap();
}

/// Runs `f` on a thread with a small stack: an operation that recursed per
/// level would overflow it.
fn on_small_stack<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> T {
    std::thread::Builder::new().stack_size(1 << 20).spawn(f).unwrap().join().unwrap()
}

// Copying or exporting a tree 10,000 levels deep fails with an error, never
// by running out of stack: a copy with NESTED_TOO_DEEP, as in the other
// implementations, an export with CORRUPT.
#[test]
fn deep_untrusted_tree() {
    let t = temp_path("deep.amqhora");
    let top = deep_tree(&t.path, 10_000);
    let c = Arc::new(open(&t.path).unwrap());
    let before = c.maintenance().dump().unwrap();
    let copy = c.clone();
    assert_eq!(code(on_small_stack(move || copy.copy_as(top, Id::ROOT, "copy"))), Code::NestedTooDeep);
    for format in [amqhora::Archive::Folder, amqhora::Archive::Zip, amqhora::Archive::Sqlar] {
        let (export, out) = (c.clone(), t.dir.path().join(format!("out.{format}")));
        let target = out.clone();
        assert_eq!(code(on_small_stack(move || export.export(&target, format, Id::ROOT))), Code::Corrupt, "{format}");
        assert!(std::fs::symlink_metadata(&out).is_err(), "{format}: the export left a file");
    }
    assert!(c.maintenance().dump().unwrap() == before, "a failed operation changed something");
}

// A version that is its own parent and a file that keeps "every" previous
// version (the largest count): pruning stops after as many steps as there
// are versions and keeps what keeping every version keeps (decision D5).
#[test]
fn pruning_a_version_that_is_its_own_parent() {
    let mut kept = Vec::new();
    for keep in ["NULL", "9223372036854775807"] {
        let t = temp_path("p.amqhora");
        let c = Container::create(&t.path, CreateOptions::new()).unwrap();
        let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        c.set_keep_copies(f, None).unwrap();
        let mut v = Vec::new();
        for k in 0..4 {
            v.push(c.write(f, format!("v{k}").as_bytes(), VersionOptions::new().media_type("text/plain")).unwrap());
        }
        c.close().unwrap();
        raw_sql(
            &t.path,
            &format!(
                "UPDATE versions SET parent_id = id WHERE id = X'{}'; UPDATE nodes SET keep_copies = {keep} WHERE id = X'{}'",
                v[1].hex(),
                f.hex()
            ),
        );
        let c = open(&t.path).unwrap();
        c.write(f, b"new", VersionOptions::new().media_type("text/plain")).unwrap();
        // which of the four versions stay
        let now: Vec<Id> = c.versions(f).unwrap().into_iter().map(|v| v.id).collect();
        kept.push(v.iter().map(|id| now.contains(id)).collect::<Vec<bool>>());
    }
    assert_eq!(kept[0], kept[1], "a huge keep_copies keeps other versions than keeping all");
}

// A change counted past the largest count wraps around (decision D7).
#[test]
fn change_count_wraps() {
    let t = temp_path("w.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.close().unwrap();
    raw_sql(&t.path, &format!("UPDATE nodes SET change_count = 9223372036854775807 WHERE id = X'{}'", f.hex()));
    let c = open(&t.path).unwrap();
    assert_eq!(c.node(f).unwrap().change_count, i64::MAX);
    c.rename(f, "b").unwrap();
    assert_eq!(c.node(f).unwrap().change_count, i64::MIN);
    let dumped = c.maintenance().dump().unwrap().nodes.into_iter().find(|n| n.id == f.hex()).unwrap();
    assert_eq!(dumped.change_count, i64::MIN);
    c.rename(f, "c").unwrap();
    assert_eq!(c.node(f).unwrap().change_count, i64::MIN + 1);
}

// A chain of parents that does not reach the root within 255 names is
// damage: path_of fails with CORRUPT instead of returning part of a path
// (decision F3). A node 255 levels deep still has its path.
#[test]
fn path_of_a_chain_that_does_not_end() {
    let t = temp_path("deep.amqhora");
    deep_tree(&t.path, 257);
    // a cycle of two folders, away from the root
    raw_sql(
        &t.path,
        "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) VALUES \
         (X'7f0000000000000000000000ffff0001', X'7f0000000000000000000000ffff0002', 'folder', 'a', 0, 0, 0), \
         (X'7f0000000000000000000000ffff0002', X'7f0000000000000000000000ffff0001', 'folder', 'b', 0, 0, 0)",
    );
    let c = open(&t.path).unwrap();
    assert_eq!(c.path_of(Id(deep_id(255))).unwrap().split('/').count(), 255);
    assert_eq!(code(c.path_of(Id(deep_id(256)))), Code::Corrupt);
    assert_eq!(code(c.path_of(Id(deep_id(257)))), Code::Corrupt);
    let cycle: Id = "7f0000000000000000000000ffff0001".parse().unwrap();
    assert_eq!(code(c.path_of(cycle)), Code::Corrupt);
}

// Export measures depth from the root, also from a subfolder: a node more
// than 255 levels below the root is CORRUPT wherever the export starts
// (decision F2), and nothing is written.
#[test]
fn export_depth_is_measured_from_the_root() {
    let t = temp_path("deep.amqhora");
    deep_tree(&t.path, 300);
    let c = open(&t.path).unwrap();
    for (from, what) in [(100, "below a folder 100 deep"), (255, "the folder 255 deep"), (260, "a folder 260 deep")] {
        for format in [amqhora::Archive::Folder, amqhora::Archive::Zip, amqhora::Archive::Sqlar] {
            let out = t.dir.path().join(format!("out-{from}.{format}"));
            assert_eq!(code(c.export(&out, format, Id(deep_id(from)))), Code::Corrupt, "{what}, {format}");
            assert!(std::fs::symlink_metadata(&out).is_err(), "{what}, {format}: the export left a file");
        }
    }
    // 255 levels below the root is allowed, also from a subfolder
    let t = temp_path("ok.amqhora");
    deep_tree(&t.path, 255);
    let c = open(&t.path).unwrap();
    for from in [Id::ROOT, Id(deep_id(100)), Id(deep_id(255))] {
        let out = t.dir.path().join(format!("out-{from}.zip"));
        assert_eq!(c.export(&out, amqhora::Archive::Zip, from).unwrap(), 0);
    }
}

// Merging a copy whose tree is a chain of thousands of folders moves the
// nodes that are too deep to the root in time that grows about with the
// square of the chain, not faster (decision F4): 10,000 folders in a few
// seconds in a release build, a smaller chain in a debug build.
#[test]
fn merge_of_a_deep_chain_is_fast() {
    let (n, limit) = if cfg!(debug_assertions) { (3_000u32, 10) } else { (10_000u32, 5) };
    let dir = tempfile::tempdir().unwrap();
    let (a, b) = (dir.path().join("a.amqhora"), dir.path().join("b.amqhora"));
    create_closed(&a);
    std::fs::copy(&a, &b).unwrap();
    // IDs fall with depth: every pass of the fix moves the node 2 deep;
    // bottom up, so that the triggers find no ancestors to walk
    let mut db = rusqlite::Connection::open(&b).unwrap();
    db.execute_batch("PRAGMA foreign_keys = OFF").unwrap();
    let tx = db.transaction().unwrap();
    for depth in (1..=n).rev() {
        let parent = if depth == 1 { [0u8; 16] } else { deep_id(n + 2 - depth) };
        tx.execute(
            "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) \
             VALUES (?, ?, 'folder', 'd', 0, 0, 0)",
            rusqlite::params![&deep_id(n + 1 - depth)[..], &parent[..]],
        )
        .unwrap();
    }
    tx.commit().unwrap();
    drop(db);
    let (ca, cb) = (open(&a).unwrap(), open(&b).unwrap());
    let start = std::time::Instant::now();
    let conflicts = ca.merge(&cb).unwrap();
    let took = start.elapsed();
    assert!(took < Duration::from_secs(limit), "{n} folders took {took:?}");
    // every move but the first leaves another folder named "d" in the root
    let count = |kind| conflicts.iter().filter(|c| c.kind == kind).count();
    assert_eq!(count(amqhora::ConflictKind::TooDeep), (n - 255) as usize);
    assert_eq!(count(amqhora::ConflictKind::Renamed), (n - 255) as usize);
    assert_eq!(conflicts.len(), 2 * (n - 255) as usize);
    assert_eq!(ca.maintenance().check(amqhora::CheckOptions::new()).unwrap(), []);
    // every folder is at most 255 levels deep now
    assert_eq!(ca.path_of(Id(deep_id(1))).unwrap().split('/').count(), 255);
}

// A copy that holds a tombstone of the root and a chain too deep: the merge
// refuses it as CORRUPT, in both directions, and does not panic.
#[test]
fn merge_with_the_root_tombstoned_and_a_deep_chain() {
    let dir = tempfile::tempdir().unwrap();
    let (a, b) = (dir.path().join("a.amqhora"), dir.path().join("b.amqhora"));
    create_closed(&a);
    std::fs::copy(&a, &b).unwrap();
    deep_chain_into(&b, 300);
    raw_sql(&b, "INSERT INTO tombstones (id, kind) VALUES (zeroblob(16), 'node')");
    let (ca, cb) = (open(&a).unwrap(), open(&b).unwrap());
    let merged = catch_unwind(AssertUnwindSafe(|| ca.merge(&cb))).expect("the merge panicked");
    assert_eq!(code(merged), Code::Corrupt);
    assert_eq!(code(cb.merge(&ca)), Code::Corrupt);
}
