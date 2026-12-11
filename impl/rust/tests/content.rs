//! Content, versions, the version trash and pruning.

mod common;

use amqhora::{Code, Container, CreateOptions, Error, Id, VersionOptions};
use common::*;

#[test]
fn binary_content_in_chunks() {
    let c = Container::create_in_memory(CreateOptions::new().chunk_size(1000)).unwrap();
    let data: Vec<u8> = (0..2500).map(|i| i as u8).collect();
    let file = c.create_file(Id::ROOT, "data.bin").unwrap();
    assert_eq!(c.read(file).unwrap(), None, "a new file has content");
    let v = c.write(file, &data, "application/octet-stream", VersionOptions::new()).unwrap();
    assert_eq!(c.read(file).unwrap().unwrap(), data);
    let dump = c.maintenance().dump().unwrap();
    assert_eq!(
        dump.blobs,
        [amqhora::DumpBlob {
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
    let file = c.create_file(Id::ROOT, "a.txt").unwrap();
    c.set_keep_copies(file, None).unwrap();
    let v1 = c.write(file, b"one", "text/plain", VersionOptions::new().author("Jane")).unwrap();
    let v2 = c.write(file, b"two", "text/plain", VersionOptions::new().comment("")).unwrap();
    c.set_head(file, v1).unwrap();
    let v3 = c.write(file, b"branch", "text/plain", VersionOptions::new()).unwrap();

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
    let file = c.create_file(Id::ROOT, "a.txt").unwrap();
    assert_eq!(c.node(file).unwrap().keep_copies, Some(0));
    let v1 = c.write(file, b"one", "text/plain", VersionOptions::new()).unwrap();
    c.write(file, b"two", "text/plain", VersionOptions::new()).unwrap();
    assert_eq!(code(c.version(v1)), Code::NotFound, "the first version was not pruned");
    c.set_keep_copies(file, None).unwrap();
    assert_eq!(c.node(file).unwrap().keep_copies, None);
    assert!(matches!(c.set_keep_copies(file, Some(u64::MAX)), Err(Error::InvalidArgument(_))));
}

#[test]
fn version_trash() {
    let (c, _t) = new_container();
    let file = c.create_file(Id::ROOT, "a.txt").unwrap();
    c.set_keep_copies(file, None).unwrap();
    let v1 = c.write(file, b"one", "text/plain", VersionOptions::new()).unwrap();
    let v2 = c.write(file, b"two", "text/plain", VersionOptions::new()).unwrap();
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
    let file = c.create_file(Id::ROOT, "a.txt").unwrap();
    c.write(file, b"hello", "text/plain", VersionOptions::new()).unwrap();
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
    let a = c.create_file(Id::ROOT, "a").unwrap();
    let b = c.create_file(Id::ROOT, "b").unwrap();
    c.write(a, b"A", "text/plain", VersionOptions::new()).unwrap();
    let vb = c.write(b, b"B", "text/plain", VersionOptions::new()).unwrap();
    assert_eq!(code(c.set_head(a, vb)), Code::NotFound);
    assert_eq!(code(c.read_version(a, vb)), Code::NotFound);
    assert_eq!(code(c.revert(a, vb, VersionOptions::new())), Code::NotFound);
}

#[test]
fn read_without_and_with_empty_content() {
    let (c, _t) = new_container();
    let f = c.create_file(Id::ROOT, "f").unwrap();
    assert_eq!(c.read(f).unwrap(), None);
    c.write(f, b"", "text/plain", VersionOptions::new()).unwrap();
    assert_eq!(c.read(f).unwrap(), Some(Vec::new()));
}

#[test]
fn operations_that_change_nothing_count_nothing() {
    let (c, _t) = new_container();
    let dir = c.create_folder(Id::ROOT, "d").unwrap();
    let f = c.create_file(dir, "f").unwrap();
    let v = c.write(f, b"x", "text/plain", VersionOptions::new()).unwrap();
    let before = c.node(f).unwrap();
    c.rename(f, "f").unwrap();
    c.move_node(f, dir).unwrap();
    c.set_deletable(f, true).unwrap();
    c.set_writable(f, true).unwrap();
    c.set_head(f, v).unwrap();
    c.set_keep_copies(f, Some(0)).unwrap();
    assert_eq!(c.node(f).unwrap(), before);
    assert_eq!(code(c.set_writable(dir, false)), Code::NotAFile);
}

#[test]
fn compressed_content_is_unsupported() {
    let t = temp_path("c.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "f").unwrap();
    c.write(f, b"x", "text/plain", VersionOptions::new()).unwrap();
    raw_sql(&t.path, "UPDATE blobs SET compression = 'deflate'");
    assert_eq!(code(c.read(f)), Code::UnsupportedVersion);
}

// The version strings of hard-deleted versions are never used again; with
// many of them, the next string is found without reading them all.
#[test]
fn labels_with_many_tombstones() {
    let (c, _t) = new_container();
    let file = c.create_file(Id::ROOT, "a.txt").unwrap();
    let label = |v: Id| c.version(v).unwrap().label;
    let write = |s: &str| c.write(file, s.as_bytes(), "text/plain", VersionOptions::new()).unwrap();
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
