//! Creating and opening containers, the tree, IDs and app properties.

mod common;

use std::collections::BTreeMap;
use std::sync::Arc;

use amqhora::testing::OpenOptionsExt;
use amqhora::{
    AppConnectionOptions, Archive, Code, Container, Content, CreateOptions, Error, FORMAT_VERSION, FileOptions, Id,
    IdSource, ImportOptions, OpenOptions, UuidV7Source, valid_name,
};
use common::*;

#[test]
fn reopen_keeps_the_tree() {
    let t = temp_path("notes.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let docs = c.create_folder(Id::ROOT, "Docs").unwrap();
    c.create_file(docs, "readme.md", FileOptions::new()).unwrap();
    c.close().unwrap();

    let c = open(&t.path).unwrap();
    let root = c.children(Id::ROOT).unwrap();
    assert_eq!(root.len(), 1);
    assert_eq!(root[0].name_or_empty(), "Docs");
    let in_docs = c.children(docs).unwrap();
    assert_eq!(in_docs.len(), 1);
    assert_eq!(in_docs[0].name_or_empty(), "readme.md");
    assert_eq!(c.info().format_version, FORMAT_VERSION);
}

#[test]
fn file_header() {
    let t = temp_path("x.amqhora");
    create_closed(&t.path);
    let data = std::fs::read(&t.path).unwrap();
    assert_eq!(&data[68..72], b"AMQ1");
    for suffix in ["-journal", "-wal"] {
        let mut p = t.path.clone().into_os_string();
        p.push(suffix);
        assert!(!std::path::Path::new(&p).exists(), "{suffix} left behind");
    }
}

#[test]
fn create_over_existing_file_fails() {
    let t = temp_path("x.amqhora");
    std::fs::write(&t.path, "hello").unwrap();
    match Container::create(&t.path, CreateOptions::new()) {
        Err(Error::Io(e)) => assert_eq!(e.kind(), std::io::ErrorKind::AlreadyExists),
        other => panic!("got {:?}", other.err()),
    }
    assert_eq!(std::fs::read(&t.path).unwrap(), b"hello");
}

#[test]
fn open_missing_file_fails() {
    let t = temp_path("missing.amqhora");
    match open(&t.path) {
        Err(Error::Io(e)) => assert_eq!(e.kind(), std::io::ErrorKind::NotFound),
        other => panic!("got {:?}", other.err()),
    }
    assert!(!t.path.exists(), "open created the file");
}

#[test]
fn ordinary_database_is_not_a_container() {
    let t = temp_path("other.db");
    raw_sql(&t.path, "CREATE TABLE t (x)");
    assert_eq!(code(open(&t.path)), Code::NotAContainer);
    let text = temp_path("text.amqhora");
    std::fs::write(&text.path, "not a database ".repeat(100)).unwrap();
    assert_eq!(code(open(&text.path)), Code::NotAContainer);
    let empty = temp_path("empty.amqhora");
    std::fs::write(&empty.path, "").unwrap();
    assert_eq!(code(open(&empty.path)), Code::NotAContainer);
}

#[test]
fn directory_is_not_a_container() {
    let t = temp_path("folder.amqhora");
    std::fs::create_dir(&t.path).unwrap();
    assert_eq!(code(open(&t.path)), Code::NotAContainer);
}

#[test]
fn newer_reader_needed() {
    let t = temp_path("future.amqhora");
    create_closed(&t.path);
    raw_sql(&t.path, "UPDATE meta SET value = '2.0' WHERE key = 'min_reader_version'");
    assert_eq!(code(open(&t.path)), Code::UnsupportedVersion);
}

#[test]
fn uuid_v7() {
    let h = UuidV7Source::new(Arc::new(FixedClock(0x0123_4567_89AB))).next_id().hex();
    assert_eq!(&h[..12], "0123456789ab");
    assert_eq!(&h[12..13], "7");
    assert!("89ab".contains(&h[16..17]), "{h}");
}

#[test]
fn monotonic_ids() {
    let src = UuidV7Source::new(Arc::new(FixedClock(1)));
    let mut last = src.next_id();
    for _ in 0..10_000 {
        let id = src.next_id();
        assert!(id > last && id.hex().as_bytes()[12] == b'7', "{id} follows {last}");
        last = id;
    }
}

#[test]
fn id_forms() {
    let id = Id::parse("0123456789abcdef0123456789abcdef").unwrap();
    assert_eq!(id.to_string(), "01234567-89ab-cdef-0123-456789abcdef");
    assert_eq!(Id::parse(&id.to_string()).unwrap(), id);
    assert_eq!("0123456789ABCDEF0123456789ABCDEF".parse::<Id>().unwrap(), id);
    assert!(Id::ROOT.is_root());
    for bad in [
        "",
        "xyz",
        "0123456789abcdef0123456789abcdeg",
        "0123",
        "-0123456789abcdef0123456789abcdef",
        "01-23456789abcdef0123456789abcdef",
        "0123456789abcdef",
        "+123456789abcdef0123456789abcdef",
    ] {
        assert!(Id::parse(bad).is_err(), "{bad:?} parsed");
    }
}

#[test]
fn paths() {
    let (c, _t) = new_container();
    let docs = c.create_folder(Id::ROOT, "Docs").unwrap();
    let readme = c.create_file(docs, "readme.md", FileOptions::new()).unwrap();
    for path in ["Docs/readme.md", "/Docs/readme.md/", "Docs//readme.md"] {
        assert_eq!(c.node_at(path).unwrap().id, readme, "{path}");
    }
    assert!(c.node_at("").unwrap().is_root());
    assert_eq!(code(c.node_at("Docs/missing.md")), Code::NotFound);
    assert_eq!(c.path_of(readme).unwrap(), "Docs/readme.md");
    assert_eq!(c.path_of(Id::ROOT).unwrap(), "");

    c.trash().delete(docs).unwrap();
    assert_eq!(code(c.node_at("Docs/readme.md")), Code::NotFound);
    assert!(c.trash().contains(readme).unwrap());
    let all = c.all_children(Id::ROOT).unwrap();
    assert!(all.len() == 1 && all[0].is_deleted());
    assert!(c.children(Id::ROOT).unwrap().is_empty());
}

#[test]
fn node_fields() {
    let (c, _t) = new_container();
    let n = c.node(c.create_folder(Id::ROOT, "Docs").unwrap()).unwrap();
    assert!(n.is_folder() && !n.is_file() && !n.is_deleted() && n.parent == Some(Id::ROOT));
    assert!(c.root().unwrap().is_root());
    assert_eq!(code(c.node(Id::parse("ffffffffffffffffffffffffffffffff").unwrap())), Code::NotFound);
}

#[test]
fn errors() {
    let (c, _t) = new_container();
    c.create_folder(Id::ROOT, "Docs").unwrap();
    let e = c.create_folder(Id::ROOT, "Docs").unwrap_err();
    assert!(e.is(Code::NameTaken) && !e.is(Code::NotFound));
    assert_eq!(e.code(), Some(Code::NameTaken));
    // nodes by ID, never by name: a name may be sealed
    let message = e.to_string();
    assert!(!message.contains("Docs") && message.contains(&Id::ROOT.to_string()), "{message}");
}

#[test]
fn concurrent_use() {
    let (c, _t) = new_container();
    std::thread::scope(|s| {
        for i in 0..20u8 {
            let c = &c;
            s.spawn(move || c.create_folder(Id::ROOT, &char::from(b'a' + i).to_string()).unwrap());
        }
    });
    assert_eq!(c.children(Id::ROOT).unwrap().len(), 20);
}

#[test]
fn info() {
    let created = 1_796_725_800_000; // 2026-12-08 10:30 UTC
    let c = Container::create_in_memory(
        CreateOptions::from(OpenOptions::new().clock(Arc::new(FixedClock(created))))
            .created_by("ExampleApp 2.3.0")
            .document_type("application/vnd.example.project"),
    )
    .unwrap();
    let info = c.info();
    assert_eq!(
        (
            info.format_version.as_str(),
            info.min_reader_version.as_str(),
            info.created_at,
            info.created_by.as_str(),
            info.document_type.as_deref(),
            info.chunk_size,
        ),
        (
            FORMAT_VERSION,
            FORMAT_VERSION,
            created,
            "ExampleApp 2.3.0",
            Some("application/vnd.example.project"),
            amqhora::DEFAULT_CHUNK_SIZE,
        )
    );
    assert_eq!(&info.container_id.hex()[..12], format!("{created:012x}"), "not a UUIDv7 of the creation time");

    let plain = Container::create_in_memory(CreateOptions::new()).unwrap();
    assert_eq!(plain.info().document_type, None);
    assert_eq!(plain.info().created_by, format!("amqhora-rust {}", amqhora::PACKAGE_VERSION));
    // the empty string is no media type, as in every library
    let t = temp_path("empty-type.amqhora");
    let e = Container::create(&t.path, CreateOptions::new().document_type("")).unwrap_err();
    assert!(matches!(e, Error::InvalidArgument(_)), "{e:?}");
    assert!(!t.path.exists(), "a refused create left a file");
}

#[test]
fn invalid_create_options() {
    for options in [
        CreateOptions::new().chunk_size(0),
        CreateOptions::new().chunk_size(amqhora::MAX_CHUNK_SIZE + 1),
        CreateOptions::new().created_by("x".repeat(1025)),
        CreateOptions::new().document_type("not a media type"),
    ] {
        assert!(matches!(Container::create_in_memory(options), Err(Error::InvalidArgument(_))));
    }
}

#[test]
fn properties() {
    let (c, _t) = new_container();
    c.properties().set("title", "Quarterly report").unwrap();
    c.properties().set("author", "Jane").unwrap();
    c.properties().set("title", "Annual report").unwrap();
    let want: BTreeMap<String, String> =
        [("author", "Jane"), ("title", "Annual report")].map(|(k, v)| (k.into(), v.into())).into();
    assert_eq!(c.properties().all().unwrap(), want);
    assert_eq!(c.properties().get("title").unwrap().as_deref(), Some("Annual report"));
    assert_eq!(c.properties().get("missing").unwrap(), None);
    c.properties().remove("author").unwrap();
    c.properties().remove("missing").unwrap();
    assert_eq!(c.properties().all().unwrap().len(), 1);

    for (k, v) in [("", "x".to_owned()), (&"ä".repeat(128)[..], "x".to_owned()), ("k", "x".repeat(65537))] {
        assert_eq!(code(c.properties().set(k, &v)), Code::InvalidProperty, "{k:?}, {} bytes", v.len());
    }
    c.properties().set(&"ä".repeat(127), &"x".repeat(65536)).unwrap();
}

#[test]
fn valid_names() {
    assert!(valid_name("Ünïcödé ✓") && valid_name("...") && !valid_name("..") && !valid_name("a/b"));
}

// A leading U+FEFF is part of a text like any other character.
#[test]
fn leading_byte_order_mark_is_kept() {
    let (c, _t) = new_container();
    let bom = "\u{feff}";
    let marked = c.create_file(Id::ROOT, &format!("{bom}plain"), FileOptions::new()).unwrap();
    let plain = c.create_file(Id::ROOT, "plain", FileOptions::new()).unwrap();
    assert_eq!(c.node(marked).unwrap().name_or_empty(), format!("{bom}plain"));
    assert_eq!(c.node_at(&format!("{bom}plain")).unwrap().id, marked);
    assert_eq!(c.node_at("plain").unwrap().id, plain);
    assert_eq!(c.path_of(marked).unwrap(), format!("{bom}plain"));
    let names: Vec<String> = c.children(Id::ROOT).unwrap().into_iter().filter_map(|n| n.name).collect();
    assert_eq!(names, ["plain".to_owned(), format!("{bom}plain")]);
    assert_eq!(code(c.rename(plain, &format!("{bom}plain"))), Code::NameTaken);
    c.properties().set(&format!("{bom}key"), &format!("{bom}value")).unwrap();
    assert_eq!(c.properties().get(&format!("{bom}key")).unwrap(), Some(format!("{bom}value")));
    assert_eq!(c.properties().get("key").unwrap(), None);
    let v = c
        .write(
            marked,
            b"x",
            amqhora::VersionOptions::new().media_type("text/plain").comment(format!("{bom}note")).author(bom),
        )
        .unwrap();
    let v = c.version(v).unwrap();
    assert_eq!(v.comment, Some(format!("{bom}note")));
    assert_eq!(v.created_by.as_deref(), Some(bom));
}

// The library takes no URIs: a path with URI characters is a plain path.
#[test]
fn paths_with_uri_characters() {
    let t = temp_path("q?#% a.amqhora");
    create_closed(&t.path);
    open(&t.path).unwrap().close().unwrap();
    assert_eq!(std::fs::read_dir(t.dir.path()).unwrap().count(), 1);
    let uri = temp_path("file:x.amqhora");
    create_closed(&uri.path);
    assert!(uri.path.exists());
}

#[test]
fn ids_are_used_once() {
    struct Same;
    impl IdSource for Same {
        fn next_id(&self) -> Id {
            Id::parse("0190f5e27b1c7d3e8f000123456789ab").unwrap()
        }
    }
    let c = Container::create_in_memory(CreateOptions::from(OpenOptions::new().id_source(Arc::new(Same)))).unwrap();
    // the container's own ID is no node's
    let f = c.create_folder(Id::ROOT, "a").unwrap();
    assert_eq!(code(c.create_folder(Id::ROOT, "b")), Code::IdTaken);
    c.trash().purge(f).unwrap();
    assert_eq!(code(c.create_folder(Id::ROOT, "b")), Code::HardDeleted);
}

#[test]
fn role_reads_the_nodes_role() {
    let (c, t) = new_container();
    let f = c.create_file(Id::ROOT, "main", FileOptions::new()).unwrap();
    assert_eq!(c.role(f).unwrap(), None);
    assert_eq!(c.role(Id::ROOT).unwrap(), None);
    c.close().unwrap();
    raw_sql(&t.path, "UPDATE nodes SET role = 'main-document' WHERE name = 'main'");
    let c = open(&t.path).unwrap();
    assert_eq!(c.role(f).unwrap().as_deref(), Some("main-document"));
    assert_eq!(code(c.role(Id([9; 16]))), Code::NotFound);
    c.close().unwrap();
    // nodes is STRICT: only text or NULL, but the text need not be UTF-8
    raw_sql(&t.path, "UPDATE nodes SET role = CAST(x'ff' AS TEXT) WHERE name = 'main'");
    let c = open(&t.path).unwrap();
    assert_eq!(code(c.role(f)), Code::Corrupt);
    assert_eq!(c.role(Id::ROOT).unwrap(), None);
}

// A broken rule names what it is about where the library knows it, and
// its message starts with the code.
#[test]
fn errors_name_their_subject() {
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    let docs = c.create_folder(Id::ROOT, "Docs").unwrap();
    c.create_file(docs, "a", FileOptions::new()).unwrap();
    let e = c.create_file(docs, "a", FileOptions::new()).unwrap_err();
    assert!(e.is(Code::NameTaken));
    assert_eq!(e.subject(), Some(docs));
    assert!(e.to_string().starts_with("NAME_TAKEN"), "{e}");
    let missing = Id::parse("00000000000000000000000000000042").unwrap();
    let e = c.rename(missing, "b").unwrap_err();
    assert_eq!((e.code(), e.subject()), (Some(Code::NotFound), Some(missing)));
    let e = c.move_node(docs, missing).unwrap_err();
    assert_eq!((e.code(), e.subject()), (Some(Code::NotFound), Some(missing)));
    let e = c.write(docs, b"x", amqhora::VersionOptions::new().media_type("text/plain")).unwrap_err();
    assert_eq!((e.code(), e.subject()), (Some(Code::NotAFile), Some(docs)));
    let e = c.create_file(Id::ROOT, "a/b", FileOptions::new()).unwrap_err();
    assert_eq!((e.code(), e.subject()), (Some(Code::InvalidName), None));
}

#[test]
fn app_connection_shares_the_file() {
    let t = temp_path("site.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let db = c.open_app_connection().unwrap();
    let fk: i64 = db.query_row("PRAGMA foreign_keys", [], |r| r.get(0)).unwrap();
    let busy: i64 = db.query_row("PRAGMA busy_timeout", [], |r| r.get(0)).unwrap();
    assert_eq!((fk, busy), (1, 5000));
    db.execute_batch(
        "CREATE TABLE x_acme_uploads (
           node_id BLOB PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE,
           owner   TEXT NOT NULL
         ) STRICT;",
    )
    .unwrap();
    let file = c.create_file(Id::ROOT, "report.pdf", FileOptions::new()).unwrap();
    db.execute("INSERT INTO x_acme_uploads VALUES (?, ?)", (&file.as_bytes()[..], "jane")).unwrap();
    c.close().unwrap();

    // the app's table passes the schema check; purging the file takes its row
    let c = open(&t.path).unwrap();
    c.trash().delete(file).unwrap();
    c.trash().purge(file).unwrap();
    let rows: i64 = db.query_row("SELECT count(*) FROM x_acme_uploads", [], |r| r.get(0)).unwrap();
    assert_eq!(rows, 0);
}

// The schema's CHECK constraints hold R13's limits also against an app's
// own connection, which nothing else guards.
#[test]
fn app_connection_cannot_break_the_limits_of_core_tables() {
    let t = temp_path("limits.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let f = c
        .create_file(
            Id::ROOT,
            "a.txt",
            FileOptions::new().content(b"a").version(amqhora::VersionOptions::new().media_type("text/plain")),
        )
        .unwrap();
    let hash: Vec<u8> = {
        let db = c.open_app_connection().unwrap();
        db.query_row("SELECT blob_hash FROM versions", [], |r| r.get(0)).unwrap()
    };
    let db = c.open_app_connection().unwrap();
    let version = |media_type: &str, comment: &str, author: &str| {
        db.execute(
            "INSERT INTO versions (id, node_id, version, blob_hash, media_type, comment, created_by, created_at) \
             VALUES (randomblob(16), ?, '9', ?, ?, ?, ?, 0)",
            (&f.as_bytes()[..], &hash, media_type, comment, author),
        )
    };
    let long = |n: usize| "x".repeat(n);
    for (media_type, comment, author) in [
        (format!("text/{}", long(251)), String::new(), String::new()),
        ("plain".to_string(), String::new(), String::new()),
        ("text/plain".to_string(), long(65_537), String::new()),
        ("text/plain".to_string(), String::new(), long(1025)),
    ] {
        let e = version(&media_type, &comment, &author).expect_err("a CHECK constraint");
        assert!(e.to_string().contains("CHECK constraint failed"), "{e}");
    }
    version(&format!("text/{}", long(250)), &long(65_536), &long(1024)).unwrap();
    let e = db
        .execute(
            "INSERT INTO encryption_keys (id, key_id, kdf, wrapped_key, label, created_at) \
             VALUES (randomblob(16), randomblob(16), 'raw', x'00', ?, 0)",
            [long(1025)],
        )
        .expect_err("label");
    assert!(e.to_string().contains("CHECK constraint failed"), "{e}");
    let e = db
        .execute(
            "INSERT INTO signatures (id, scope, scheme, signer, payload, signature, created_at) \
             VALUES (randomblob(16), 'container', 'cms', ?, x'00', x'00', 0)",
            [long(1025)],
        )
        .expect_err("signer");
    assert!(e.to_string().contains("CHECK constraint failed"), "{e}");
}

#[test]
fn app_connection_needs_a_file() {
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    assert!(matches!(c.open_app_connection(), Err(Error::InvalidArgument(_))));
}

/// The journal mode the file's header records, as a new connection sees it.
fn file_journal_mode(path: &std::path::Path) -> String {
    let probe = rusqlite::Connection::open(path).unwrap();
    probe.query_row("PRAGMA journal_mode", [], |r| r.get(0)).unwrap()
}

// An app connection opened in WAL mode holds the WAL from the start: a
// container that closes before the app connection used it leaves the file in
// WAL mode (R6 switches back only for the last connection), and the last
// close switches it back.
#[test]
fn app_connection_in_wal_mode_keeps_it_until_it_closes() {
    let t = temp_path("fresh-wal.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let db = c.open_app_connection_with(AppConnectionOptions::new().wal(true)).unwrap();
    assert_eq!(file_journal_mode(&t.path), "wal");
    c.close().unwrap();
    assert_eq!(file_journal_mode(&t.path), "wal");
    drop(db);
    drop(open(&t.path).unwrap());
    assert_eq!(file_journal_mode(&t.path), "delete");
}

#[test]
fn close_leaves_wal_when_it_is_the_last() {
    let t = temp_path("wal.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let db = c.open_app_connection().unwrap();
    let mode: String = db.query_row("PRAGMA journal_mode = WAL", [], |r| r.get(0)).unwrap();
    assert_eq!(mode, "wal");
    c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();

    // another connection still has the file: closing leaves it as it is
    c.close().unwrap();
    let mode: String = db.query_row("PRAGMA journal_mode", [], |r| r.get(0)).unwrap();
    assert_eq!(mode, "wal");
    drop(db);

    // the last one to close switches back (rule R6), also when dropped
    let c = open(&t.path).unwrap();
    drop(c);
    let probe = rusqlite::Connection::open(&t.path).unwrap();
    let mode: String = probe.query_row("PRAGMA journal_mode", [], |r| r.get(0)).unwrap();
    assert_eq!(mode, "delete");
    drop(probe);
    let mut wal = t.path.clone().into_os_string();
    wal.push("-wal");
    assert!(!std::path::Path::new(&wal).exists());
}

/// Whether `r` failed with SQLite's `SQLITE_READONLY` (8).
fn refused_read_only<T: std::fmt::Debug>(r: amqhora::Result<T>) -> bool {
    matches!(&r, Err(Error::Sqlite(e)) if e.code() == Some(8))
}

// A container opened read-only reads, unlocks and refuses every change with
// SQLite's error; the file stays byte for byte as it was.
#[test]
fn read_only_container_reads_and_refuses_changes() {
    let t = temp_path("r.amqhora");
    let c = Container::create(&t.path, cheap(4)).unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, b"text", amqhora::VersionOptions::new().media_type("text/plain")).unwrap();
    c.encryption().add_password("pw", "").unwrap();
    let s = c.create_file(Id::ROOT, "s", FileOptions::new()).unwrap();
    c.write(
        s,
        b"sealed text",
        amqhora::VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed),
    )
    .unwrap();
    assert!(!c.is_read_only());
    c.close().unwrap();
    let before = std::fs::read(&t.path).unwrap();

    let r = Container::open(&t.path, cheap_open().read_only(true)).unwrap();
    assert!(r.is_read_only());
    assert_eq!(r.read(f).unwrap().unwrap(), b"text");
    assert_eq!(r.children(Id::ROOT).unwrap().len(), 2);
    assert!(refused_read_only(r.rename(f, "b")));
    assert!(refused_read_only(r.create_folder(Id::ROOT, "x")));
    assert!(refused_read_only(r.properties().set("k", "v")));
    assert!(refused_read_only(r.write(f, b"new", amqhora::VersionOptions::new().media_type("text/plain"))));
    r.encryption().unlock("pw").unwrap();
    assert_eq!(r.read(s).unwrap().unwrap(), b"sealed text");
    assert_eq!(r.read(f).unwrap().unwrap(), b"text");
    r.close().unwrap();
    assert_eq!(std::fs::read(&t.path).unwrap(), before);
}

// `PRAGMA quick_check`, which open runs, checks CHECK constraints only on a
// connection that may write: a read-only open does not find a broken one
// (SPECIFICATION R10).
#[test]
fn read_only_open_skips_check_constraints() {
    let t = temp_path("r.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, b"hello", amqhora::VersionOptions::new().media_type("text/plain")).unwrap();
    c.close().unwrap();
    rusqlite::Connection::open(&t.path)
        .unwrap()
        .execute_batch("PRAGMA ignore_check_constraints = 1; UPDATE blobs SET size = -1;")
        .unwrap();
    assert_eq!(Container::open(&t.path, OpenOptions::new()).unwrap_err().code(), Some(Code::Corrupt));
    Container::open(&t.path, OpenOptions::new().read_only(true)).unwrap().close().unwrap();
}

// Streamed writes on a read-only container fail with SQLite's error before
// they read their source, also where their own checks would fail, as
// writes of bytes in memory do.
#[test]
fn read_only_streamed_writes_fail_before_reading() {
    struct Untouched;
    impl std::io::Read for Untouched {
        fn read(&mut self, _: &mut [u8]) -> std::io::Result<usize> {
            panic!("the source was read")
        }
    }
    let t = temp_path("r.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.close().unwrap();
    let r = Container::open(&t.path, OpenOptions::new().read_only(true)).unwrap();
    let options = || amqhora::VersionOptions::new().media_type("text/plain");
    assert!(refused_read_only(r.write(f, Content::stream(Untouched), options())));
    let new = FileOptions::new().content(Content::stream(Untouched)).version(options());
    assert!(refused_read_only(r.create_file(Id::ROOT, "b", new)));
    let missing = Id([9; 16]);
    let bad = || amqhora::VersionOptions::new().media_type("bad");
    for (what, r) in [
        ("write to a missing file", r.write(missing, Content::stream(Untouched), options())),
        ("write with a bad media type", r.write(f, Content::stream(Untouched), bad())),
        ("write of bytes to a missing file", r.write(missing, b"x", options())),
        ("write of bytes with a bad media type", r.write(f, b"x", bad())),
        (
            "create in a missing folder",
            r.create_file(missing, "b", FileOptions::new().content(Content::stream(Untouched)).version(options())),
        ),
        (
            "create with a taken name",
            r.create_file(Id::ROOT, "a", FileOptions::new().content(Content::stream(Untouched))),
        ),
        (
            "create with a bad media type",
            r.create_file(Id::ROOT, "b", FileOptions::new().content(Content::stream(Untouched)).version(bad())),
        ),
        ("create of bytes in a missing folder", r.create_file(missing, "b", FileOptions::new().content(b"x"))),
    ] {
        let shown = format!("{r:?}");
        assert!(refused_read_only(r), "{what}: {shown}");
    }
}

// An import into a read-only container fails with SQLite's error first:
// before its target is checked and before its source is read, so a
// missing source, one of the wrong kind and a valid one fail alike.
#[test]
fn read_only_import_fails_first() {
    let t = temp_path("r.amqhora");
    let c = Container::create(&t.path, cheap(4)).unwrap();
    let f = c.create_file(Id::ROOT, "a", FileOptions::new().content(b"x")).unwrap();
    let dir = t.path.with_extension("sources");
    std::fs::create_dir(&dir).unwrap();
    for (format, name) in [(Archive::Folder, "folder"), (Archive::Zip, "a.zip"), (Archive::Sqlar, "a.sqlar")] {
        c.export(dir.join(name), format, Id::ROOT).unwrap();
    }
    c.close().unwrap();
    let text = dir.join("text");
    std::fs::write(&text, "neither a ZIP file nor an SQLite database").unwrap();
    let r = Container::open(&t.path, OpenOptions::new().read_only(true)).unwrap();
    for (format, valid) in [(Archive::Folder, "folder"), (Archive::Zip, "a.zip"), (Archive::Sqlar, "a.sqlar")] {
        for source in [dir.join(valid), dir.join("missing"), text.clone()] {
            for into in [Id::ROOT, Id([9; 16]), f] {
                let got = r.import(&source, format, into, ImportOptions::new());
                let shown = format!("{got:?}");
                assert!(refused_read_only(got), "{format:?} of {source:?} into {into}: {shown}");
            }
        }
    }
}

// A file in WAL mode stays in WAL mode when a read-only container closes:
// rule R6's switch back would write to it.
#[test]
fn read_only_container_leaves_wal_mode_as_it_is() {
    let t = temp_path("r.amqhora");
    create_closed(&t.path);
    let db = rusqlite::Connection::open(&t.path).unwrap();
    let mode: String = db.query_row("PRAGMA journal_mode = WAL", [], |r| r.get(0)).unwrap();
    assert_eq!(mode, "wal");
    drop(db);
    let before = std::fs::read(&t.path).unwrap();
    // bytes 18 and 19 of the header: 2 for WAL mode
    assert_eq!(before[18..20], [2, 2]);
    let r = Container::open(&t.path, OpenOptions::new().read_only(true)).unwrap();
    assert_eq!(r.children(Id::ROOT).unwrap().len(), 0);
    r.close().unwrap();
    assert_eq!(std::fs::read(&t.path).unwrap(), before);
}

// The app connection of a read-only container is read-only, and cannot put
// the file in WAL mode; a new container cannot be read-only.
#[test]
fn read_only_app_connection() {
    let t = temp_path("r.amqhora");
    create_closed(&t.path);
    let r = Container::open(&t.path, OpenOptions::new().read_only(true)).unwrap();
    let db = r.open_app_connection().unwrap();
    let nodes: i64 = db.query_row("SELECT count(*) FROM nodes", [], |r| r.get(0)).unwrap();
    assert_eq!(nodes, 1);
    let e = db.execute_batch("CREATE TABLE x_acme_t (a INTEGER)").unwrap_err();
    assert_eq!(e.sqlite_error_code(), Some(rusqlite::ErrorCode::ReadOnly), "{e}");
    let wal = r.open_app_connection_with(AppConnectionOptions::new().wal(true));
    assert!(matches!(wal, Err(Error::InvalidArgument(_))), "{wal:?}");

    let other = temp_path("new.amqhora");
    let created = Container::create(&other.path, CreateOptions::from(OpenOptions::new().read_only(true)));
    assert!(matches!(created, Err(Error::InvalidArgument(_))), "{created:?}");
    assert!(!other.path.exists());
    let in_memory = Container::create_in_memory(CreateOptions::from(OpenOptions::new().read_only(true)));
    assert!(matches!(in_memory, Err(Error::InvalidArgument(_))), "{in_memory:?}");
}

// full_sync turns on SQLite's full syncs on the container's connection and
// on every app connection it opens; without it they stay off.
#[test]
fn full_sync_reaches_app_connections() {
    for on in [false, true] {
        let t = temp_path("c.amqhora");
        let c = Container::create(&t.path, CreateOptions::from(cheap_open().full_sync(on))).unwrap();
        let app = c.open_app_connection().unwrap();
        for pragma in ["fullfsync", "checkpoint_fullfsync"] {
            let value: bool = app.query_row(&format!("PRAGMA {pragma}"), [], |r| r.get(0)).unwrap();
            assert_eq!(value, on, "{pragma}");
        }
    }
}

// The options show what is set, never a secret or a callback itself.
#[test]
fn options_show_what_is_set() {
    let options = OpenOptions::new().clock(Arc::new(FixedClock(1))).full_sync(true);
    assert_eq!(
        format!("{options:?}"),
        "OpenOptions { clock: true, id_source: false, random: false, argon2: None, full_sync: true, read_only: false }"
    );
    let import = ImportOptions::new().update_existing(true).author("me").media_type_of(|_| "text/plain".into());
    assert_eq!(
        format!("{import:?}"),
        "ImportOptions { sealed: false, update_existing: true, sealing: LikeCurrent, comment: \"\", \
         created_by: \"me\", media_type_of: true }"
    );
    let ids = UuidV7Source::new(Arc::new(FixedClock(1)));
    assert_eq!(format!("{ids:?}"), "UuidV7Source { .. }");
}
