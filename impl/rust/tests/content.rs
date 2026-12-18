//! Content, versions, the version trash and pruning.

mod common;

use amqhora::{Code, Container, CreateOptions, DEFAULT_KEEP_COPIES, Error, FileOptions, Id, VersionOptions};
use common::*;

#[test]
fn binary_content_in_chunks() {
    let c = Container::create_in_memory(CreateOptions::new().chunk_size(1000)).unwrap();
    let data: Vec<u8> = (0..2500).map(|i| i as u8).collect();
    let file = c.create_file(Id::ROOT, "data.bin", FileOptions::new()).unwrap();
    assert_eq!(c.read(file).unwrap(), None, "a new file has content");
    let v = c.write(file, &data, VersionOptions::new().media_type("application/octet-stream")).unwrap();
    assert_eq!(c.read(file).unwrap().unwrap(), data);
    let dump = c.maintenance().dump().unwrap();
    assert_eq!(
        dump.blobs,
        [amqhora::testing::DumpBlob {
            hash: c.version(v).unwrap().hash.hex(),
            size: 2500,
            chunks: vec![1000, 1000, 500],
            sealed: false
        }]
    );
}

#[test]
fn versions() {
    let (c, _t) = new_container();
    let file = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    c.set_keep_copies(file, None).unwrap();
    let v1 = c.write(file, b"one", VersionOptions::new().media_type("text/plain").author("Jane")).unwrap();
    let v2 = c.write(file, b"two", VersionOptions::new().media_type("text/plain").comment("")).unwrap();
    c.set_head(file, v1).unwrap();
    let v3 = c.write(file, b"branch", VersionOptions::new().media_type("text/plain")).unwrap();

    let labels: Vec<String> = c.versions(file).unwrap().into_iter().map(|v| v.label).collect();
    assert_eq!(labels, ["1", "2", "1.1.1"]);
    assert_eq!(c.node(file).unwrap().head, Some(v3));
    assert_eq!(c.read_version(file, v2).unwrap(), b"two");
    let first = c.version(v1).unwrap();
    assert_eq!((first.created_by.as_deref(), first.parent), (Some("Jane"), None));
    assert_eq!(c.version(v2).unwrap().comment, None, "an empty comment is none");
    let v4 = c.revert(file, v2, VersionOptions::new().comment("Back to two")).unwrap();
    assert_eq!(c.read(file).unwrap().unwrap(), b"two");
    let reverted = c.version(v4).unwrap();
    assert_eq!((reverted.parent, reverted.comment.as_deref()), (Some(v3), Some("Back to two")));
}

#[test]
fn keep_copies() {
    let (c, _t) = new_container();
    let file = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    assert_eq!(c.node(file).unwrap().keep_copies, Some(DEFAULT_KEEP_COPIES));
    let folder = c.create_folder(Id::ROOT, "F").unwrap();
    assert_eq!(c.node(folder).unwrap().keep_copies, Some(0));
    // the head and three previous versions stay; the fifth write prunes the first
    let ids: Vec<Id> = ["one", "two", "three", "four"]
        .iter()
        .map(|s| c.write(file, s.as_bytes(), VersionOptions::new().media_type("text/plain")).unwrap())
        .collect();
    assert!(c.version(ids[0]).is_ok(), "four versions: the first was pruned");
    c.write(file, b"five", VersionOptions::new().media_type("text/plain")).unwrap();
    assert_eq!(code(c.version(ids[0])), Code::NotFound, "five versions: the first was not pruned");
    c.set_keep_copies(file, Some(0)).unwrap();
    assert_eq!(code(c.version(ids[3])), Code::NotFound, "keeping 0: the fourth was not pruned");
    c.set_keep_copies(file, None).unwrap();
    assert_eq!(c.node(file).unwrap().keep_copies, None);
    assert!(matches!(c.set_keep_copies(file, Some(u64::MAX)), Err(Error::InvalidArgument(_))));
}

#[test]
fn version_trash() {
    let (c, _t) = new_container();
    let file = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    c.set_keep_copies(file, None).unwrap();
    let v1 = c.write(file, b"one", VersionOptions::new().media_type("text/plain")).unwrap();
    let v2 = c.write(file, b"two", VersionOptions::new().media_type("text/plain")).unwrap();
    assert_eq!(code(c.trash().delete_version(file, v2)), Code::IsHead);
    c.trash().delete_version(file, v1).unwrap();
    assert!(c.version(v1).unwrap().is_deleted());
    // a version in the trash can still be read
    assert_eq!(c.read_version(file, v1).unwrap(), b"one");
    c.trash().empty().unwrap();
    assert_eq!(c.version(v2).unwrap().parent, None, "the child of a hard-deleted version keeps its parent");
    c.maintenance().collect_garbage().unwrap();
    assert_eq!(c.maintenance().dump().unwrap().blobs.len(), 1);
}

#[test]
fn damaged_content() {
    let t = temp_path("x.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let file = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    c.write(file, b"hello", VersionOptions::new().media_type("text/plain")).unwrap();
    c.close().unwrap();
    raw_sql(&t.path, "UPDATE blob_chunks SET data = CAST('jello' AS BLOB)");
    let c = open(&t.path).unwrap();
    assert_eq!(code(c.read(file)), Code::Corrupt);
}

#[test]
fn content_needs_a_file() {
    let (c, _t) = new_container();
    let folder = c.create_folder(Id::ROOT, "F").unwrap();
    assert_eq!(code(c.read(folder)), Code::NotAFile);
}

#[test]
fn version_of_another_file() {
    let (c, _t) = new_container();
    let a = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    let b = c.create_file(Id::ROOT, "b", FileOptions::new()).unwrap();
    c.write(a, b"A", VersionOptions::new().media_type("text/plain")).unwrap();
    let vb = c.write(b, b"B", VersionOptions::new().media_type("text/plain")).unwrap();
    assert_eq!(code(c.set_head(a, vb)), Code::NotFound);
    assert_eq!(code(c.read_version(a, vb)), Code::NotFound);
    assert_eq!(code(c.revert(a, vb, VersionOptions::new())), Code::NotFound);
}

#[test]
fn read_without_and_with_empty_content() {
    let (c, _t) = new_container();
    let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    assert_eq!(c.read(f).unwrap(), None);
    c.write(f, b"", VersionOptions::new().media_type("text/plain")).unwrap();
    assert_eq!(c.read(f).unwrap(), Some(Vec::new()));
}

#[test]
fn operations_that_change_nothing_count_nothing() {
    let (c, _t) = new_container();
    let dir = c.create_folder(Id::ROOT, "d").unwrap();
    let f = c.create_file(dir, "f", FileOptions::new()).unwrap();
    let v = c.write(f, b"x", VersionOptions::new().media_type("text/plain")).unwrap();
    let before = c.node(f).unwrap();
    c.rename(f, "f").unwrap();
    c.move_node(f, dir).unwrap();
    c.set_deletable(f, true).unwrap();
    c.set_writable(f, true).unwrap();
    c.set_head(f, v).unwrap();
    c.set_keep_copies(f, Some(DEFAULT_KEEP_COPIES)).unwrap();
    assert_eq!(c.node(f).unwrap(), before);
    assert_eq!(code(c.set_writable(dir, false)), Code::NotAFile);
}

#[test]
fn compressed_content_is_unsupported() {
    let t = temp_path("c.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    c.write(f, b"x", VersionOptions::new().media_type("text/plain")).unwrap();
    raw_sql(&t.path, "UPDATE blobs SET compression = 'deflate'");
    assert_eq!(code(c.read(f)), Code::UnsupportedVersion);
}

// The version strings of hard-deleted versions are never used again; with
// many of them, the next string is found without reading them all.
#[test]
fn labels_with_many_tombstones() {
    let (c, _t) = new_container();
    let file = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    let label = |v: Id| c.version(v).unwrap().label;
    let write = |s: &str| c.write(file, s.as_bytes(), VersionOptions::new().media_type("text/plain")).unwrap();
    c.set_keep_copies(file, Some(0)).unwrap();
    let mut head = write("0");
    // keep_copies 0: every write leaves a tombstone of the version before
    for i in 2..=3000 {
        head = write(&i.to_string());
        assert_eq!(label(head), i.to_string());
    }
    assert_eq!(c.maintenance().dump().unwrap().tombstones.len(), 2999);
    c.set_keep_copies(file, None).unwrap();
    let next = write("next");
    assert_eq!(label(next), "3001");
    c.set_head(file, head).unwrap();
    let b1 = write("b1");
    c.set_head(file, head).unwrap();
    let b2 = write("b2");
    assert_eq!((label(b1), label(b2)), ("3000.1.1".into(), "3000.2.1".into()));
    c.set_head(file, head).unwrap();
    c.trash().delete_version(file, b1).unwrap();
    c.trash().delete_version(file, b2).unwrap();
    c.trash().empty().unwrap();
    assert_eq!(label(write("b3")), "3000.3.1", "branches of hard-deleted versions count");
    // the incremented string of a head without a child, but hard-deleted
    c.set_head(file, next).unwrap();
    let after = write("after");
    assert_eq!(label(after), "3002");
    c.set_head(file, next).unwrap();
    c.trash().delete_version(file, after).unwrap();
    c.trash().empty().unwrap();
    let branch = write("branch");
    assert_eq!(label(branch), "3001.1.1");
    assert_eq!(label(write("on")), "3001.1.2");
    // a head with a child branches below it
    c.set_head(file, branch).unwrap();
    assert_eq!(label(write("again")), "3001.1.1.1.1");
}

// Without a media type, a new version takes the current version's, and the
// first one `application/octet-stream`.
#[test]
fn media_type_defaults_to_the_current_versions() {
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    let media = |v: Id| c.version(v).unwrap().media_type;
    let f = c.create_file(Id::ROOT, "a", FileOptions::new().content(b"x")).unwrap();
    assert_eq!(media(c.node(f).unwrap().head.unwrap()), "application/octet-stream");
    let v = c.write(f, b"y", VersionOptions::new().media_type("text/plain")).unwrap();
    assert_eq!(media(v), "text/plain");
    assert_eq!(media(c.write(f, b"z", VersionOptions::new()).unwrap()), "text/plain");
    let streamed = c.write(f, amqhora::Content::stream(&b"s"[..]), VersionOptions::new()).unwrap();
    assert_eq!(media(streamed), "text/plain");
    let g = c.create_file(Id::ROOT, "g", FileOptions::new()).unwrap();
    assert_eq!(media(c.write(g, b"x", VersionOptions::new()).unwrap()), "application/octet-stream");
    // an explicit one is checked as before
    assert_eq!(code(c.write(g, b"x", VersionOptions::new().media_type("nope"))), Code::InvalidMediaType);
}

#[test]
fn the_transaction_runs_with_content_in_memory_too() {
    let (c, _t) = new_container();
    let app = c.open_app_connection().unwrap();
    app.execute_batch("CREATE TABLE x_log (file BLOB, version BLOB)").unwrap();
    let log = |tx: &amqhora::WriteTx<'_>| {
        tx.execute("INSERT INTO x_log VALUES (?, ?)", [tx.file().as_bytes().to_vec(), tx.version().as_bytes().to_vec()])
            .map(drop)
    };
    let first = VersionOptions::new().transaction(log);
    let f = c.create_file(Id::ROOT, "a", FileOptions::new().content(b"x").version(first)).unwrap();
    let v = c.write(f, b"y", VersionOptions::new().transaction(log)).unwrap();
    let rows: Vec<(Vec<u8>, Vec<u8>)> = app
        .prepare("SELECT file, version FROM x_log ORDER BY rowid")
        .unwrap()
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .unwrap()
        .map(Result::unwrap)
        .collect();
    let versions = c.versions(f).unwrap();
    assert_eq!(versions[1].id, v);
    let expected: Vec<_> = versions.iter().map(|v| (f.as_bytes().to_vec(), v.id.as_bytes().to_vec())).collect();
    assert_eq!(rows, expected);
    // an error rolls back the new file
    let failing = VersionOptions::new().transaction(|_| Err(Error::InvalidArgument("no".into())));
    let r = c.create_file(Id::ROOT, "b", FileOptions::new().content(b"x").version(failing));
    assert!(matches!(r, Err(Error::InvalidArgument(_))), "{r:?}");
    assert_eq!(code(c.node_at("/b")), Code::NotFound);
}

// Options that would be ignored are refused instead.
#[test]
fn options_that_cannot_apply_are_refused() {
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    let r = c.create_file(Id::ROOT, "a", FileOptions::new().version(VersionOptions::new()));
    assert!(matches!(r, Err(Error::InvalidArgument(_))), "{r:?}");
    assert!(c.children(Id::ROOT).unwrap().is_empty());
    let f = c.create_file(Id::ROOT, "a", FileOptions::new().content(b"x")).unwrap();
    let v = c.node(f).unwrap().head.unwrap();
    for options in [VersionOptions::new().media_type("text/plain"), VersionOptions::new().transaction(|_| Ok(()))] {
        let r = c.revert(f, v, options);
        assert!(matches!(r, Err(Error::InvalidArgument(_))), "{r:?}");
    }
    assert_eq!(c.versions(f).unwrap().len(), 1);
}
