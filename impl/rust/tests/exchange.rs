//! Clean copies, and export and import as a folder, a ZIP file and an SQLite
//! Archive, also of untrusted archives.

mod common;

use std::collections::BTreeMap;
use std::fs;
use std::io::{self, Write};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::{Duration, UNIX_EPOCH};

use amqhora::testing::OpenOptionsExt;
use amqhora::{
    Archive, CheckOptions, CleanCopyOptions, Code, Container, CreateOptions, Error, FileOptions, Id, IdSource,
    ImportOptions, Node, OpenOptions, Sealing, SystemClock, UuidV7Source, VersionOptions,
};
use common::{FixedClock, code};
use flate2::Compression;
use flate2::write::{DeflateEncoder, ZlibEncoder};

const ARCHIVES: [Archive; 3] = [Archive::Folder, Archive::Zip, Archive::Sqlar];

fn exchange_container(dir: &Path, name: &str, options: OpenOptions) -> Container {
    Container::create(dir.join(name), CreateOptions::from(options.argon2(8, 1)).chunk_size(4)).unwrap()
}

fn options() -> OpenOptions {
    OpenOptions::new()
}

fn io_kind<T: std::fmt::Debug>(r: amqhora::Result<T>) -> io::ErrorKind {
    match r {
        Err(Error::Io(e)) => e.kind(),
        other => panic!("not an I/O error: {other:?}"),
    }
}

fn is_damaged<T: std::fmt::Debug>(r: &amqhora::Result<T>) -> bool {
    matches!(r, Err(Error::DamagedArchive(_)))
}

/// Makes the tree the exchange tests export: folders, an empty folder, a
/// file without content and one in the trash.
fn fill(c: &Container) {
    let docs = c.create_folder(Id::ROOT, "Docs").unwrap();
    c.create_folder(docs, "Empty").unwrap();
    let notes = c.create_file(docs, "notes ✓.md", FileOptions::new()).unwrap();
    c.write(notes, "# Notes\n".repeat(50).as_bytes(), VersionOptions::new().media_type("text/markdown")).unwrap();
    let bin: Vec<u8> = (0..300).map(|i| (i % 256) as u8).collect();
    let a = c.create_file(Id::ROOT, "a.bin", FileOptions::new()).unwrap();
    c.write(a, &bin, VersionOptions::new().media_type("x/y")).unwrap();
    c.create_file(Id::ROOT, "no content", FileOptions::new()).unwrap();
    let gone = c.create_file(Id::ROOT, "gone", FileOptions::new()).unwrap();
    c.write(gone, b"GONEGONE", VersionOptions::new().media_type("text/plain")).unwrap();
    c.trash().delete(gone).unwrap();
}

/// Every path outside the trash with its content; folders end with `/` and
/// map to `<folder>`.
fn tree(c: &Container) -> BTreeMap<String, Vec<u8>> {
    fn walk(c: &Container, folder: Id, prefix: &str, out: &mut BTreeMap<String, Vec<u8>>) {
        for n in c.children(folder).unwrap() {
            let path = format!("{prefix}{}", n.name_or_empty());
            if n.is_file() {
                out.insert(path, c.read(n.id).unwrap().unwrap_or_default());
            } else {
                out.insert(format!("{path}/"), b"<folder>".to_vec());
                walk(c, n.id, &format!("{path}/"), out);
            }
        }
    }
    let mut out = BTreeMap::new();
    walk(c, Id::ROOT, "", &mut out);
    out
}

fn children(c: &Container) -> Vec<Node> {
    c.children(Id::ROOT).unwrap()
}

fn write_files(root: &Path, files: &[(&str, &str)]) -> PathBuf {
    for (name, content) in files {
        let p = root.join(name);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(p, content).unwrap();
    }
    root.to_path_buf()
}

fn list_dir(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> =
        fs::read_dir(dir).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
    names.sort();
    names
}

// ---------------------------------------------------------------------------
// ZIP files byte by byte

/// One entry of [`raw_zip`].
#[derive(Clone, Default)]
struct RawEntry {
    name: Vec<u8>,
    data: Vec<u8>,
    deflate: bool,
    flags: u16,
    /// Sizes and CRC in a data descriptor after the content, as streaming
    /// writers do.
    descriptor: bool,
    local_extra: Vec<u8>,
    central_extra: Vec<u8>,
    /// The bytes stored in place of the deflated data.
    stored: Option<Vec<u8>>,
}

fn entry(name: &str, data: &[u8]) -> RawEntry {
    RawEntry { name: name.as_bytes().to_vec(), data: data.to_vec(), ..Default::default() }
}

/// A ZIP file of the entries; the extra field of a local header may differ
/// from that of its central directory record.
fn raw_zip(entries: &[RawEntry]) -> Vec<u8> {
    let (mut out, mut central) = (Vec::new(), Vec::new());
    let u16le = |v: &mut Vec<u8>, x: u16| v.extend_from_slice(&x.to_le_bytes());
    let u32le = |v: &mut Vec<u8>, x: u32| v.extend_from_slice(&x.to_le_bytes());
    for e in entries {
        let crc = crc32(&e.data);
        let stored = if let Some(s) = &e.stored {
            s.clone()
        } else if e.deflate {
            let mut z = DeflateEncoder::new(Vec::new(), Compression::default());
            z.write_all(&e.data).unwrap();
            z.finish().unwrap()
        } else {
            e.data.clone()
        };
        let flags = e.flags | if e.descriptor { 8 } else { 0 };
        let method = if e.deflate { 8 } else { 0 };
        let offset = out.len() as u32;
        u32le(&mut out, 0x04034b50);
        u16le(&mut out, 20);
        u16le(&mut out, flags);
        u16le(&mut out, method);
        u16le(&mut out, 0);
        u16le(&mut out, 0x21);
        let (local_crc, local_compressed, local_size) =
            if e.descriptor { (0, 0, 0) } else { (crc, stored.len() as u32, e.data.len() as u32) };
        u32le(&mut out, local_crc);
        u32le(&mut out, local_compressed);
        u32le(&mut out, local_size);
        u16le(&mut out, e.name.len() as u16);
        u16le(&mut out, e.local_extra.len() as u16);
        out.extend_from_slice(&e.name);
        out.extend_from_slice(&e.local_extra);
        out.extend_from_slice(&stored);
        if e.descriptor {
            u32le(&mut out, 0x08074b50);
            u32le(&mut out, crc);
            u32le(&mut out, stored.len() as u32);
            u32le(&mut out, e.data.len() as u32);
        }
        u32le(&mut central, 0x02014b50);
        u16le(&mut central, 20);
        u16le(&mut central, 20);
        u16le(&mut central, flags);
        u16le(&mut central, method);
        u16le(&mut central, 0);
        u16le(&mut central, 0x21);
        u32le(&mut central, crc);
        u32le(&mut central, stored.len() as u32);
        u32le(&mut central, e.data.len() as u32);
        u16le(&mut central, e.name.len() as u16);
        u16le(&mut central, e.central_extra.len() as u16);
        central.extend_from_slice(&[0; 10]); // comment, disk, attributes
        u32le(&mut central, offset);
        central.extend_from_slice(&e.name);
        central.extend_from_slice(&e.central_extra);
    }
    let start = out.len() as u32;
    out.extend_from_slice(&central);
    u32le(&mut out, 0x06054b50);
    u32le(&mut out, 0); // disks
    u16le(&mut out, entries.len() as u16);
    u16le(&mut out, entries.len() as u16);
    u32le(&mut out, central.len() as u32);
    u32le(&mut out, start);
    u16le(&mut out, 0);
    out
}

fn crc32(data: &[u8]) -> u32 {
    let mut crc = !0u32;
    for &b in data {
        crc ^= u32::from(b);
        for _ in 0..8 {
            crc = if crc & 1 != 0 { (crc >> 1) ^ 0xedb8_8320 } else { crc >> 1 };
        }
    }
    !crc
}

/// A ZIP file as a streaming writer makes it: deflated entries, sorted by
/// name, sizes in data descriptors.
fn write_zip(path: &Path, entries: &[(&str, &[u8])]) {
    let mut sorted = entries.to_vec();
    sorted.sort();
    let entries: Vec<RawEntry> = sorted
        .iter()
        .map(|(name, data)| RawEntry {
            deflate: true,
            descriptor: true,
            flags: if name.is_ascii() { 0 } else { 0x800 },
            ..entry(name, data)
        })
        .collect();
    fs::write(path, raw_zip(&entries)).unwrap();
}

/// Patches every local header and central record of a ZIP file.
fn patch_zip(path: &Path, f: impl Fn(u32, &mut [u8])) {
    let mut data = fs::read(path).unwrap();
    for i in 0..data.len().saturating_sub(3) {
        let sig = u32::from_le_bytes(data[i..i + 4].try_into().unwrap());
        if sig == 0x04034b50 || sig == 0x02014b50 {
            f(sig, &mut data[i..]);
        }
    }
    fs::write(path, data).unwrap();
}

fn put_u32(b: &mut [u8], at: usize, x: u32) {
    b[at..at + 4].copy_from_slice(&x.to_le_bytes());
}

// ---------------------------------------------------------------------------
// Round trips

#[test]
fn export_import_round_trip() {
    for format in ARCHIVES {
        let dir = tempfile::tempdir().unwrap();
        let c = exchange_container(dir.path(), "c.amqhora", options());
        fill(&c);
        let path = dir.path().join(format!("out.{format}"));
        assert_eq!(c.export(&path, format, Id::ROOT).unwrap(), 3, "{format}: exported");
        assert_eq!(io_kind(c.export(&path, format, Id::ROOT)), io::ErrorKind::AlreadyExists, "{format}");
        let d = exchange_container(dir.path(), "d.amqhora", options());
        let into = d.create_folder(Id::ROOT, "Imported").unwrap();
        let media = ImportOptions::new().media_type_of(|p: &str| {
            if p.ends_with(".md") { "text/markdown".into() } else { "application/octet-stream".into() }
        });
        assert_eq!(d.import(&path, format, into, media).unwrap(), 3, "{format}: imported");
        let mut want: BTreeMap<String, Vec<u8>> = BTreeMap::from([("Imported/".into(), b"<folder>".to_vec())]);
        for (k, v) in tree(&c) {
            want.insert(format!("Imported/{k}"), v);
        }
        assert_eq!(tree(&d), want, "{format}: imported tree");
        let md = d.node_at("Imported/Docs/notes ✓.md").unwrap();
        let vs = d.versions(md.id).unwrap();
        assert!(vs.len() == 1 && vs[0].media_type == "text/markdown", "{format}: versions {vs:?}");
        let bin = d.node_at("Imported/a.bin").unwrap();
        assert_eq!(d.versions(bin.id).unwrap()[0].media_type, "application/octet-stream", "{format}");
        assert!(d.node_at("Imported/no content").unwrap().head.is_some(), "{format}: an empty file gets a version");
        // a second import into the same folder: the folders are reused, the files clash
        assert_eq!(code(d.import(&path, format, into, ImportOptions::new())), Code::NameTaken, "{format}");
        assert_eq!(d.children(into).unwrap().len(), 3, "{format}: children after a failed import");
    }
}

#[test]
fn export_times() {
    let dir = tempfile::tempdir().unwrap();
    let ms = 1_714_979_290_000; // 2024-05-06 07:08:10 UTC
    let c = exchange_container(dir.path(), "c.amqhora", options().clock(Arc::new(FixedClock(ms))));
    let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    c.write(f, b"x", VersionOptions::new().media_type("text/plain")).unwrap();
    c.export(dir.path().join("out"), Archive::Folder, Id::ROOT).unwrap();
    let modified = fs::metadata(dir.path().join("out").join("f")).unwrap().modified().unwrap();
    assert_eq!(modified, UNIX_EPOCH + Duration::from_millis(ms as u64));
    c.export(dir.path().join("out.zip"), Archive::Zip, Id::ROOT).unwrap();
    let data = fs::read(dir.path().join("out.zip")).unwrap();
    let at = (0..data.len()).find(|&i| data[i..].starts_with(&0x02014b50u32.to_le_bytes())).unwrap();
    let u16_at = |i: usize| u16::from_le_bytes([data[i], data[i + 1]]);
    // DOS time and date in UTC
    assert_eq!((u16_at(at + 12), u16_at(at + 14)), ((7 << 11) | (8 << 5) | 5, (44 << 9) | (5 << 5) | 6));
    // the extended timestamp: Unix seconds
    let extra_at = at + 46 + usize::from(u16_at(at + 28));
    assert_eq!(u16_at(extra_at), 0x5455);
    let seconds = u32::from_le_bytes(data[extra_at + 5..extra_at + 9].try_into().unwrap());
    assert_eq!(i64::from(seconds), ms / 1000);
    c.export(dir.path().join("out.sqlar"), Archive::Sqlar, Id::ROOT).unwrap();
    let db = rusqlite::Connection::open(dir.path().join("out.sqlar")).unwrap();
    let row: (i64, i64, i64, Vec<u8>) = db
        .query_row("SELECT mode, mtime, sz, data FROM sqlar WHERE name = 'f'", [], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
        })
        .unwrap();
    assert_eq!(row, (0o100644, ms / 1000, 1, b"x".to_vec()));
}

#[test]
fn import_bad_zip_name() {
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let bad = dir.path().join("bad.zip");
    write_zip(&bad, &[("ok.txt", b"ok"), ("../evil.txt", b"evil")]);
    assert_eq!(code(c.import(&bad, Archive::Zip, Id::ROOT, ImportOptions::new())), Code::InvalidName);
    assert!(children(&c).is_empty(), "imported");
    let broken = dir.path().join("broken.zip");
    fs::write(&broken, [1, 2, 3]).unwrap();
    assert!(is_damaged(&c.import(&broken, Archive::Zip, Id::ROOT, ImportOptions::new())), "not a ZIP");
}

#[test]
fn export_sealed_needs_key() {
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    c.encryption().add_password("pw", "").unwrap();
    let src = write_files(&dir.path().join("src"), &[("s/x.txt", "secret")]);
    c.import(&src, Archive::Folder, Id::ROOT, ImportOptions::new().sealed(true)).unwrap();
    assert!(c.node_at("s/x.txt").unwrap().name_sealed, "the name is not sealed");
    c.encryption().lock();
    let out = dir.path().join("out");
    for format in ARCHIVES {
        assert_eq!(code(c.export(&out, format, Id::ROOT)), Code::Locked, "{format} while locked");
        assert!(fs::symlink_metadata(&out).is_err(), "{format} left something behind");
    }
    c.encryption().unlock("pw").unwrap();
    c.export(&out, Archive::Folder, Id::ROOT).unwrap();
    assert_eq!(fs::read(out.join("s").join("x.txt")).unwrap(), b"secret");
}

#[test]
fn export_clean_copy() {
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    fill(&c);
    let f = c.node_at("a.bin").unwrap().id;
    c.set_keep_copies(f, None).unwrap();
    c.write(f, b"second", VersionOptions::new().media_type("x/y")).unwrap();
    c.set_deletable(f, false).unwrap();
    c.trash().purge(c.create_file(Id::ROOT, "purged", FileOptions::new()).unwrap()).unwrap();
    let clean = dir.path().join("clean.amqhora");
    c.maintenance().clean_copy(&clean, CleanCopyOptions::new()).unwrap();
    assert_eq!(io_kind(c.maintenance().clean_copy(&clean, CleanCopyOptions::new())), io::ErrorKind::AlreadyExists);
    let d = Container::open(&clean, OpenOptions::new()).unwrap();
    assert_ne!(d.info().container_id, c.info().container_id, "the copy keeps the container ID");
    assert_eq!(tree(&d), tree(&c));
    let vs = d.versions(f).unwrap();
    assert!(vs.len() == 1 && vs[0].parent.is_none(), "versions of the copy: {vs:?}");
    assert!(!d.node(f).unwrap().is_deletable, "the copy lost the protection");
    assert_eq!(d.maintenance().check(CheckOptions::new().content(true)).unwrap(), []);
    let raw = fs::read(&clean).unwrap();
    assert!(!raw.windows(4).any(|w| w == b"GONE"), "the copy holds deleted content");
    let history = dir.path().join("history.amqhora");
    c.maintenance().clean_copy(&history, CleanCopyOptions::new().history(true)).unwrap();
    let h = Container::open(&history, OpenOptions::new()).unwrap();
    assert_eq!(h.versions(f).unwrap().len(), 2, "history");
}

/// Counts the IDs it hands out; panics while `panics` is set.
struct CountingIds {
    inner: UuidV7Source,
    count: AtomicUsize,
    panics: AtomicBool,
}

impl IdSource for CountingIds {
    fn next_id(&self) -> Id {
        if self.panics.load(Ordering::SeqCst) {
            panic!("no IDs today");
        }
        self.count.fetch_add(1, Ordering::SeqCst);
        self.inner.next_id()
    }
}

#[test]
fn failed_clean_copy_leaves_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let ids = Arc::new(CountingIds {
        inner: UuidV7Source::new(Arc::new(SystemClock)),
        count: AtomicUsize::new(0),
        panics: AtomicBool::new(false),
    });
    let c = exchange_container(dir.path(), "c.amqhora", options().id_source(ids.clone()));
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, b"a", VersionOptions::new().media_type("text/plain")).unwrap();
    fs::write(dir.path().join("taken"), "mine").unwrap();
    let before = ids.count.load(Ordering::SeqCst);
    assert_eq!(
        io_kind(c.maintenance().clean_copy(dir.path().join("taken"), CleanCopyOptions::new())),
        io::ErrorKind::AlreadyExists
    );
    assert_eq!(ids.count.load(Ordering::SeqCst), before, "a failed check took an ID");
    // fails halfway: the new container ID is taken after the copy is written
    ids.panics.store(true, Ordering::SeqCst);
    let copy = dir.path().join("copy.amqhora");
    let failed = catch_unwind(AssertUnwindSafe(|| c.maintenance().clean_copy(&copy, CleanCopyOptions::new())));
    assert!(failed.is_err(), "a failing clean copy succeeded");
    ids.panics.store(false, Ordering::SeqCst);
    assert_eq!(list_dir(dir.path()), ["c.amqhora", "taken"], "left behind");
    c.maintenance().clean_copy(&copy, CleanCopyOptions::new()).unwrap();
    assert_eq!(list_dir(dir.path()), ["c.amqhora", "copy.amqhora", "taken"]);
    let copy = Container::open(&copy, OpenOptions::new()).unwrap();
    assert_eq!(copy.maintenance().check(CheckOptions::new().content(true)).unwrap(), []);
    assert_eq!(fs::read(dir.path().join("taken")).unwrap(), b"mine", "the existing file changed");
}

// ---------------------------------------------------------------------------
// Untrusted archives and export targets

/// Writes a ZIP file with one deflated entry of `size` zero bytes whose
/// declared size is `declared`.
fn bomb(path: &Path, size: usize, declared: u32) {
    write_zip(path, &[("zeros", &vec![0; size])]);
    patch_zip(path, |sig, b| put_u32(b, if sig == 0x04034b50 { 22 } else { 24 }, declared));
}

#[test]
fn import_zip_larger_than_declared() {
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let path = dir.path().join("bomb.zip");
    bomb(&path, 32 << 20, 1000);
    assert!(is_damaged(&c.import(&path, Archive::Zip, Id::ROOT, ImportOptions::new())), "bomb");
    assert!(children(&c).is_empty(), "imported");
}

#[test]
fn import_zip_data_outside_the_file() {
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let path = dir.path().join("lie.zip");
    write_zip(&path, &[("a", b"hello hello hello")]);
    patch_zip(&path, |sig, b| {
        if sig == 0x02014b50 {
            put_u32(b, 20, 0xf000_0000);
        }
    });
    assert!(is_damaged(&c.import(&path, Archive::Zip, Id::ROOT, ImportOptions::new())), "lie");
    assert!(children(&c).is_empty(), "imported");
}

#[test]
fn import_large_entries_chunk_by_chunk() {
    let dir = tempfile::tempdir().unwrap();
    let c = Container::create(
        dir.path().join("c.amqhora"),
        CreateOptions::from(options().argon2(8, 1)).chunk_size(1 << 16),
    )
    .unwrap();
    let content: Vec<u8> = (0..300_000).map(|i| ((i * 31) % 251) as u8).collect();
    write_zip(&dir.path().join("big.zip"), &[("d/big.bin", &content)]);
    assert_eq!(c.import(dir.path().join("big.zip"), Archive::Zip, Id::ROOT, ImportOptions::new()).unwrap(), 1);
    let big = c.node_at("d/big.bin").unwrap();
    assert!(c.read(big.id).unwrap().unwrap() == content, "content differs");
    // sealed and from a folder
    c.encryption().add_password("pw", "").unwrap();
    let src = dir.path().join("src");
    fs::create_dir_all(src.join("x")).unwrap();
    fs::write(src.join("x").join("big.bin"), &content).unwrap();
    c.import(&src, Archive::Folder, Id::ROOT, ImportOptions::new().sealed(true)).unwrap();
    let sealed = c.node_at("x/big.bin").unwrap();
    assert!(c.read(sealed.id).unwrap().unwrap() == content, "sealed content differs");
    assert_eq!(c.maintenance().check(CheckOptions::new().content(true)).unwrap(), []);
}

// With update_existing and sealing like the current version, content is
// staged before it is known which file is sealed: an update of a file with
// sealed content is sealed, one of a file with plain content and a new file
// plain, each hashed as it is stored, also over many chunks.
#[test]
fn import_updates_sealed_and_plain_files() {
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    c.encryption().add_password("pw", "").unwrap();
    let plain = c.create_file(Id::ROOT, "plain.txt", FileOptions::new()).unwrap();
    c.write(plain, b"old plain", VersionOptions::new()).unwrap();
    let sealed = c.create_file(Id::ROOT, "sealed.txt", FileOptions::new()).unwrap();
    c.write(sealed, b"old sealed", VersionOptions::new().sealing(Sealing::Sealed)).unwrap();
    let src = write_files(
        &dir.path().join("src"),
        &[("plain.txt", "new plain content"), ("sealed.txt", "new sealed content"), ("new.txt", "new file")],
    );
    let options = ImportOptions::new().update_existing(true).comment("sync").author("me");
    assert_eq!(c.import(&src, Archive::Folder, Id::ROOT, options).unwrap(), 3);
    let head = |id: Id| c.versions(id).unwrap().pop().unwrap();
    let new = c.node_at("new.txt").unwrap().id;
    for (id, content, is_sealed) in
        [(plain, "new plain content", false), (sealed, "new sealed content", true), (new, "new file", false)]
    {
        let v = head(id);
        assert_eq!((v.sealed, v.comment.as_deref(), v.created_by.as_deref()), (is_sealed, Some("sync"), Some("me")));
        assert_eq!(c.read(id).unwrap().unwrap(), content.as_bytes());
    }
    assert_eq!(c.versions(sealed).unwrap().len(), 2);
    assert_eq!(c.maintenance().check(CheckOptions::new().content(true)).unwrap(), []);
    // locked, the sealed file fails, and the plain one before it stays as it was
    c.encryption().lock();
    let options = ImportOptions::new().update_existing(true);
    assert_eq!(code(c.import(&src, Archive::Folder, Id::ROOT, options)), Code::Locked);
    assert_eq!(c.versions(plain).unwrap().len(), 2);
    // plain on purpose needs no key, and unseals the file
    let options = ImportOptions::new().update_existing(true).sealing(Sealing::Plain);
    assert_eq!(c.import(&src, Archive::Folder, Id::ROOT, options).unwrap(), 3);
    assert!(!head(sealed).sealed);
}

/// A value of an `sqlar` row.
#[derive(Clone, Debug)]
enum V {
    T(&'static str),
    /// Text with these bytes, which need not be UTF-8.
    Raw(&'static [u8]),
    I(i64),
    B(Vec<u8>),
    Null,
}

impl rusqlite::ToSql for V {
    fn to_sql(&self) -> rusqlite::Result<rusqlite::types::ToSqlOutput<'_>> {
        use rusqlite::types::{ToSqlOutput, ValueRef};
        Ok(ToSqlOutput::Borrowed(match self {
            V::T(s) => ValueRef::Text(s.as_bytes()),
            V::Raw(b) => ValueRef::Text(b),
            V::I(i) => ValueRef::Integer(*i),
            V::B(b) => ValueRef::Blob(b),
            V::Null => ValueRef::Null,
        }))
    }
}

fn new_sqlar(path: &Path, rows: &[[V; 5]]) {
    let db = rusqlite::Connection::open(path).unwrap();
    db.execute_batch("CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)").unwrap();
    for row in rows {
        db.execute("INSERT INTO sqlar VALUES (?, ?, ?, ?, ?)", rusqlite::params_from_iter(row)).unwrap();
    }
}

fn zlib(data: &[u8]) -> Vec<u8> {
    let mut z = ZlibEncoder::new(Vec::new(), Compression::default());
    z.write_all(data).unwrap();
    z.finish().unwrap()
}

#[test]
fn import_sqlar() {
    use V::*;
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let path = dir.path().join("ok.sqlar");
    new_sqlar(
        &path,
        &[
            [T("d"), I(0o40755), I(0), I(0), Null],
            [T("d/raw"), I(0o100644), I(0), I(3), B(b"abc".to_vec())],
            [T("d/packed"), I(0o100644), I(0), I(1000), B(zlib(&[0; 1000]))],
            [T("d/empty"), I(0o100644), I(0), I(0), Null],
            [T("link"), I(0o120777), I(0), I(1), B(b"d".to_vec())],
        ],
    );
    assert_eq!(c.import(&path, Archive::Sqlar, Id::ROOT, ImportOptions::new()).unwrap(), 3);
    let want = BTreeMap::from([
        ("d/".to_owned(), b"<folder>".to_vec()),
        ("d/raw".to_owned(), b"abc".to_vec()),
        ("d/packed".to_owned(), vec![0; 1000]),
        ("d/empty".to_owned(), Vec::new()),
    ]);
    assert_eq!(tree(&c), want);
}

// A crafted `sqlar` whose names compare without case: each entry still
// gets its own row's data, found by rowid, or by the exact name in a table
// without rowid. A column named `rowid` does not get in the way.
#[test]
fn import_sqlar_with_names_that_compare_without_case() {
    let dir = tempfile::tempdir().unwrap();
    for (k, table) in [
        "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB)",
        "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, rowid INT, oid INT)",
        "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, \
         rowid INT, oid INT, _rowid_ INT)",
        "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, \
         k INTEGER PRIMARY KEY) WITHOUT ROWID",
    ]
    .into_iter()
    .enumerate()
    {
        let c = exchange_container(dir.path(), &format!("c{k}.amqhora"), options());
        let path = dir.path().join(format!("nocase{k}.sqlar"));
        let db = rusqlite::Connection::open(&path).unwrap();
        db.execute_batch(table).unwrap();
        for (n, (name, data)) in [("a.txt", "lower"), ("A.TXT", "UPPER"), ("A.txt", "mixed")].into_iter().enumerate() {
            let key = if table.contains("WITHOUT ROWID") { ", k" } else { "" };
            let value = if key.is_empty() { String::new() } else { format!(", {n}") };
            db.execute(
                &format!("INSERT INTO sqlar (name, mode, mtime, sz, data{key}) VALUES (?, 33188, 0, 5, ?{value})"),
                rusqlite::params![name, data.as_bytes()],
            )
            .unwrap();
        }
        // columns named like the rowid hold what would mislead
        let _ = db.execute("UPDATE sqlar SET rowid = 1, oid = 1", []);
        drop(db);
        assert_eq!(c.import(&path, Archive::Sqlar, Id::ROOT, ImportOptions::new()).unwrap(), 3, "{table}");
        let want = BTreeMap::from([
            ("a.txt".to_owned(), b"lower".to_vec()),
            ("A.TXT".to_owned(), b"UPPER".to_vec()),
            ("A.txt".to_owned(), b"mixed".to_vec()),
        ]);
        assert_eq!(tree(&c), want, "{table}");
    }
    // two rows with one name in a table without rowid: a damaged archive
    let c = exchange_container(dir.path(), "twice.amqhora", options());
    let path = dir.path().join("twice.sqlar");
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch(
        "CREATE TABLE sqlar(name TEXT, mode INT, mtime INT, sz INT, data BLOB, k INTEGER PRIMARY KEY) WITHOUT ROWID;
         INSERT INTO sqlar VALUES ('a', 33188, 0, 1, x'41', 1), ('a', 33188, 0, 1, x'42', 2);",
    )
    .unwrap();
    drop(db);
    assert!(is_damaged(&c.import(&path, Archive::Sqlar, Id::ROOT, ImportOptions::new())));
}

#[test]
fn import_sqlar_larger_than_declared() {
    use V::*;
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let path = dir.path().join("bomb.sqlar");
    new_sqlar(&path, &[[T("zeros"), I(0o100644), I(0), I(1000), B(zlib(&vec![0; 32 << 20]))]]);
    assert!(is_damaged(&c.import(&path, Archive::Sqlar, Id::ROOT, ImportOptions::new())), "bomb");
    assert!(children(&c).is_empty(), "imported");
}

#[test]
fn import_sqlar_wrong_shape() {
    use V::*;
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let view = dir.path().join("view.sqlar");
    rusqlite::Connection::open(&view)
        .unwrap()
        .execute_batch("CREATE VIEW sqlar AS SELECT 'a' AS name, 33188 AS mode, 0 AS mtime, 1 AS sz, x'41' AS data")
        .unwrap();
    assert!(is_damaged(&c.import(&view, Archive::Sqlar, Id::ROOT, ImportOptions::new())), "view");
    let rows = [
        [T("a"), T("not a mode"), I(0), I(1), B(vec![0])],
        [B(vec![0]), I(0o100644), I(0), I(1), B(vec![0])],
        [T("a"), I(0o100644), T("noon"), I(1), B(vec![0])],
        [T("a"), I(0o100644), I(0), T("one"), B(vec![0])],
        [T("a"), I(0o100644), I(0), I(1), T("text, not a blob")],
        [T("a"), I(0o100644), I(0), I(-1), B(vec![])],
        [T("a"), I(0o100644), I(1 << 60), I(1), B(vec![0])],
    ];
    for (i, row) in rows.into_iter().enumerate() {
        let path = dir.path().join(format!("bad{i}.sqlar"));
        new_sqlar(&path, std::slice::from_ref(&row));
        let r = c.import(&path, Archive::Sqlar, Id::ROOT, ImportOptions::new());
        assert!(is_damaged(&r), "row {row:?}: {r:?}");
    }
    assert!(children(&c).is_empty(), "imported");
}

/// An archive that cannot be read fails with the same I/O error as a ZIP
/// file and an SQLite Archive; a readable file that is neither is damaged.
#[test]
fn import_unreadable_archives() {
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let import = |path: &Path, archive| c.import(path, archive, Id::ROOT, ImportOptions::new());
    let folder = dir.path().join("folder");
    fs::create_dir(&folder).unwrap();
    let missing = dir.path().join("missing");
    let mut unreadable = vec![(missing, io::ErrorKind::NotFound), (folder, io::ErrorKind::IsADirectory)];
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let locked = dir.path().join("locked");
        new_sqlar(&locked, &[]);
        fs::set_permissions(&locked, fs::Permissions::from_mode(0o000)).unwrap();
        // the superuser reads it anyway
        if fs::read(&locked).is_err() {
            unreadable.push((locked, io::ErrorKind::PermissionDenied));
        }
    }
    for (path, kind) in unreadable {
        for archive in [Archive::Zip, Archive::Sqlar] {
            assert_eq!(io_kind(import(&path, archive)), kind, "{archive:?} from {path:?}");
        }
    }
    let text = dir.path().join("text");
    fs::write(&text, "neither a ZIP file nor an SQLite database, but long enough to be taken for one ".repeat(20))
        .unwrap();
    for archive in [Archive::Zip, Archive::Sqlar] {
        assert!(is_damaged(&import(&text, archive)), "{archive:?}");
    }
    assert!(children(&c).is_empty(), "imported");
}

#[test]
fn export_unportable_names() {
    for name in ["a:b", "a\\b", "what?", "star*", "q\"", "<", ">", "pipe|", "dot.", "space ", "CON", "nul.txt"] {
        let dir = tempfile::tempdir().unwrap();
        let c = exchange_container(dir.path(), "c.amqhora", options());
        let f = c.create_file(Id::ROOT, name, FileOptions::new()).unwrap();
        c.write(f, b"x", VersionOptions::new().media_type("text/plain")).unwrap();
        let r = c.export(dir.path().join("out"), Archive::Folder, Id::ROOT);
        assert!(matches!(r, Err(Error::UnportableName(_))), "{name:?}: {r:?}");
        assert_eq!(list_dir(dir.path()), ["c.amqhora"], "{name:?} left something behind");
        // an archive keeps any name
        c.export(dir.path().join("out.zip"), Archive::Zip, Id::ROOT).unwrap();
    }
}

#[test]
fn export_names_differing_in_case() {
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let d = c.create_folder(Id::ROOT, "Docs").unwrap();
    for name in ["Read.me", "read.ME"] {
        let f = c.create_file(d, name, FileOptions::new()).unwrap();
        c.write(f, name.as_bytes(), VersionOptions::new().media_type("text/plain")).unwrap();
    }
    let r = c.export(dir.path().join("out"), Archive::Folder, Id::ROOT);
    assert!(matches!(r, Err(Error::UnportableName(_))), "case clash: {r:?}");
    assert_eq!(list_dir(dir.path()), ["c.amqhora"], "left behind");
}

#[test]
fn export_target_survives() {
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, b"a", VersionOptions::new().media_type("text/plain")).unwrap();
    let out = write_files(&dir.path().join("out"), &[("keep.txt", "mine")]);
    let taken = dir.path().join("taken.zip");
    fs::write(&taken, "mine").unwrap();
    for format in ARCHIVES {
        for target in [&out, &taken] {
            let kind = io_kind(c.export(target, format, Id::ROOT));
            assert_eq!(kind, io::ErrorKind::AlreadyExists, "{format} to {}", target.display());
        }
        // a path below a file cannot be checked: the file system's error
        let kind = io_kind(c.export(taken.join("x"), format, Id::ROOT));
        assert_eq!(kind, io::ErrorKind::NotADirectory, "{format} below a file");
        assert_eq!(fs::read(out.join("keep.txt")).unwrap(), b"mine", "{format} changed the folder");
        assert_eq!(fs::read(&taken).unwrap(), b"mine", "{format} changed the file");
    }
    assert_eq!(list_dir(dir.path()), ["c.amqhora", "out", "taken.zip"]);
}

#[test]
fn export_from_trash_or_file() {
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let d = c.create_folder(Id::ROOT, "d").unwrap();
    let f = c.create_file(d, "a", FileOptions::new()).unwrap();
    c.write(f, b"a", VersionOptions::new().media_type("text/plain")).unwrap();
    let out = dir.path().join("out");
    assert_eq!(code(c.export(&out, Archive::Folder, f)), Code::NotAFolder, "from a file");
    c.trash().delete(d).unwrap();
    assert_eq!(code(c.export(&out, Archive::Folder, d)), Code::InTrash, "from the trash");
    assert!(fs::symlink_metadata(&out).is_err(), "left behind");
    let kind = io_kind(c.import(&out, Archive::Folder, f, ImportOptions::new()));
    assert_eq!(kind, io::ErrorKind::NotFound, "import from a missing folder");
    let src = write_files(&dir.path().join("src"), &[("x", "x")]);
    assert_eq!(code(c.import(&src, Archive::Folder, f, ImportOptions::new())), Code::NotAFolder, "import into a file");
}

#[cfg(unix)]
#[test]
fn import_skips_symlinks() {
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let src = write_files(&dir.path().join("src"), &[("real.txt", "real")]);
    std::os::unix::fs::symlink(src.join("real.txt"), src.join("link.txt")).unwrap();
    assert_eq!(c.import(&src, Archive::Folder, Id::ROOT, ImportOptions::new()).unwrap(), 1);
}

// An exported folder has the usual permissions, not those of a temporary
// folder (0700), and nothing temporary is left next to it.
#[cfg(unix)]
#[test]
fn exported_folder_has_the_usual_permissions() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    c.create_folder(Id::ROOT, "sub").unwrap();
    c.export(dir.path().join("out"), Archive::Folder, Id::ROOT).unwrap();
    fs::create_dir(dir.path().join("usual")).unwrap();
    let mode = |p: &Path| fs::metadata(p).unwrap().permissions().mode();
    let want = mode(&dir.path().join("usual"));
    for p in ["out", "out/sub"] {
        assert_eq!(mode(&dir.path().join(p)), want, "{p}");
    }
    for name in list_dir(dir.path()) {
        assert!(!name.starts_with(".amqhora-export-"), "left behind: {name}");
    }
}

/// A ZIP file with one stored entry `x` per name.
fn write_raw_zip(path: &Path, entries: &[RawEntry]) {
    let entries: Vec<RawEntry> = entries.iter().map(|e| RawEntry { data: b"x".to_vec(), ..e.clone() }).collect();
    fs::write(path, raw_zip(&entries)).unwrap();
}

// A ZIP entry name without the UTF-8 flag is UTF-8 if it is valid, else
// Latin-1; one with the flag that is not valid UTF-8 is damage.
#[test]
fn import_zip_name_encodings() {
    let dir = tempfile::tempdir().unwrap();
    for (name, flag, want) in [
        (&b"caf\xc3\xa9.txt"[..], false, Some("café.txt")),
        (b"caf\xe9.txt", false, Some("café.txt")),
        (b"caf\xc3\xa9.txt", true, Some("café.txt")),
        (b"caf\xe9.txt", true, None),
    ] {
        let sub = tempfile::tempdir().unwrap();
        let c = exchange_container(sub.path(), "c.amqhora", options());
        let path = dir.path().join("a.zip");
        let flags = if flag { 0x800 } else { 0 };
        write_raw_zip(&path, &[RawEntry { name: name.to_vec(), flags, ..Default::default() }]);
        let r = c.import(&path, Archive::Zip, Id::ROOT, ImportOptions::new());
        match want {
            None => assert!(is_damaged(&r), "{name:?} with the flag: {r:?}"),
            Some(want) => {
                r.unwrap();
                let got = children(&c);
                assert!(got.len() == 1 && got[0].name_or_empty() == want, "{name:?} (flag {flag}): imported {got:?}");
            }
        }
    }
}

// ZIP64 is not supported: an entry with a ZIP64 extra field is refused.
#[test]
fn import_zip64_refused() {
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let path = dir.path().join("a.zip");
    let extra = vec![1, 0, 0, 0];
    write_raw_zip(&path, &[RawEntry { local_extra: extra.clone(), central_extra: extra, ..entry("a.txt", b"") }]);
    assert!(is_damaged(&c.import(&path, Archive::Zip, Id::ROOT, ImportOptions::new())));
}

// An empty media type from `media_type_of` is not replaced by a default: the
// import fails with INVALID_MEDIA_TYPE.
#[test]
fn import_empty_media_type_fails() {
    let dir = tempfile::tempdir().unwrap();
    fs::write(dir.path().join("a"), "x").unwrap();
    let other = tempfile::tempdir().unwrap();
    let c = exchange_container(other.path(), "c.amqhora", options());
    let r =
        c.import(dir.path(), Archive::Folder, Id::ROOT, ImportOptions::new().media_type_of(|_: &str| String::new()));
    assert_eq!(code(r), Code::InvalidMediaType);
}

// The `media_type_of` callback runs before `import` takes the container's
// lock, so it may call the container.
#[test]
fn media_type_of_may_call_the_container() {
    let dir = tempfile::tempdir().unwrap();
    fs::write(dir.path().join("a"), "x").unwrap();
    let other = tempfile::tempdir().unwrap();
    let c = Arc::new(Container::create(other.path().join("c.amqhora"), CreateOptions::from(options())).unwrap());
    let (done, wait) = std::sync::mpsc::channel();
    let (c2, src) = (c.clone(), dir.path().to_path_buf());
    std::thread::spawn(move || {
        let media = ImportOptions::new()
            .media_type_of(|_: &str| if c2.children(Id::ROOT).is_ok() { "text/plain".into() } else { String::new() });
        done.send(c2.import(&src, Archive::Folder, Id::ROOT, media).map_err(|e| e.to_string())).unwrap();
    });
    let r = wait.recv_timeout(Duration::from_secs(5)).expect("deadlock: the callback runs under the container's lock");
    assert_eq!(r, Ok(1));
}

// A ZIP64 extra field only in an entry's local header is refused as well,
// whether the entry comes first or second; nothing is imported. Another extra
// field in the local header is ignored.
#[test]
fn import_zip64_in_local_header_refused() {
    let mut zip64 = vec![1, 0, 16, 0];
    zip64.extend_from_slice(&1u64.to_le_bytes());
    zip64.extend_from_slice(&1u64.to_le_bytes());
    let other = vec![0x75, 0x78, 4, 0, 0, 0, 0, 0];
    let with = |extra: &Vec<u8>| RawEntry { local_extra: extra.clone(), ..entry("f", b"x") };
    for (name, entries, refused) in [
        ("first", vec![with(&zip64)], true),
        ("second", vec![entry("a", b"aa"), with(&zip64)], true),
        ("another extra field", vec![with(&other)], false),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let c = exchange_container(dir.path(), "c.amqhora", options());
        let path = dir.path().join("a.zip");
        fs::write(&path, raw_zip(&entries)).unwrap();
        let r = c.import(&path, Archive::Zip, Id::ROOT, ImportOptions::new());
        let got = children(&c);
        if !refused {
            r.unwrap();
            assert!(got.len() == 1 && c.read(got[0].id).unwrap().unwrap() == b"x", "{name}: imported {got:?}");
            continue;
        }
        assert!(is_damaged(&r) && r.as_ref().unwrap_err().to_string().contains("ZIP64"), "{name}: {r:?}");
        assert!(got.is_empty(), "{name}: imported {got:?}");
    }
}

// One ZIP layout only, as in Dart: data in front of the archive, or an end
// record whose comment does not reach the end of the file, is damaged.
#[test]
fn import_zip_layout() {
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let good = raw_zip(&[entry("a.txt", b"x")]);
    let mut short = good.clone();
    let n = short.len();
    short[n - 2] = 5;
    let mut front = vec![0; 100];
    front.extend_from_slice(&good);
    for (name, data) in [("front.zip", front), ("comment.zip", short)] {
        let path = dir.path().join(name);
        fs::write(&path, data).unwrap();
        let r = c.import(&path, Archive::Zip, Id::ROOT, ImportOptions::new());
        assert!(is_damaged(&r), "{name}: {r:?}");
    }
    let path = dir.path().join("good.zip");
    fs::write(&path, good).unwrap();
    assert_eq!(c.import(&path, Archive::Zip, Id::ROOT, ImportOptions::new()).unwrap(), 1);
}

// ---------------------------------------------------------------------------
// Review round 1: ZIP damage, depth, names

/// The central directory records of a ZIP file: name and flags.
fn central_flags(zip: &[u8]) -> Vec<(String, u16)> {
    let mut found = Vec::new();
    for i in 0..zip.len().saturating_sub(46) {
        if zip[i..i + 4] == 0x02014b50u32.to_le_bytes() {
            let flags = u16::from_le_bytes([zip[i + 8], zip[i + 9]]);
            let length = usize::from(u16::from_le_bytes([zip[i + 28], zip[i + 29]]));
            found.push((String::from_utf8(zip[i + 46..i + 46 + length].to_vec()).unwrap(), flags));
        }
    }
    found
}

// Export sets the UTF-8 flag for names that are not plain ASCII, and only
// for them (decision D10).
#[test]
fn export_zip_utf8_flag() {
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let d = c.create_folder(Id::ROOT, "Dokumente").unwrap();
    for name in ["plain.txt", "Grüße.txt"] {
        c.create_file(d, name, FileOptions::new()).unwrap();
    }
    let path = dir.path().join("out.zip");
    c.export(&path, Archive::Zip, Id::ROOT).unwrap();
    let flags = central_flags(&fs::read(&path).unwrap());
    assert_eq!(
        flags,
        [
            ("Dokumente/".to_owned(), 0),
            ("Dokumente/Grüße.txt".to_owned(), 0x800),
            ("Dokumente/plain.txt".to_owned(), 0)
        ]
    );
}

/// The offset of the `k`-th central directory record of a ZIP file.
fn central_record(zip: &[u8], k: usize) -> usize {
    (0..zip.len() - 4).filter(|&i| zip[i..i + 4] == 0x02014b50u32.to_le_bytes()).nth(k).unwrap()
}

// What the directory of a ZIP file declares wrongly fails an import with
// DamagedArchive, but only after the target is checked (NOT_FOUND,
// NOT_A_FOLDER), and before anything is written.
#[test]
fn import_zip_checks_the_target_first() {
    let dir = tempfile::tempdir().unwrap();
    let good = raw_zip(&[entry("d/", b""), entry("d/a.txt", b"hello"), entry("b.txt", b"world")]);
    let mut damaged: Vec<(&str, Vec<u8>)> = Vec::new();
    // a stored entry whose compressed size is not its size
    let mut z = good.clone();
    let at = central_record(&z, 1);
    z[at + 20..at + 24].copy_from_slice(&4u32.to_le_bytes());
    damaged.push(("stored size", z));
    // data past the directory
    let mut z = good.clone();
    let at = central_record(&z, 2);
    for field in [20, 24] {
        z[at + field..at + field + 4].copy_from_slice(&5000u32.to_le_bytes());
    }
    damaged.push(("past the directory", z));
    // a CRC-32 of 0 for content
    let mut z = good.clone();
    let at = central_record(&z, 2);
    z[at + 16..at + 20].copy_from_slice(&0u32.to_le_bytes());
    damaged.push(("CRC 0", z));
    // two entries share one local header
    let mut z = good.clone();
    let first = u32::from_le_bytes(z[central_record(&z, 1) + 42..][..4].try_into().unwrap());
    let at = central_record(&z, 2);
    z[at + 42..at + 46].copy_from_slice(&first.to_le_bytes());
    damaged.push(("shared local header", z));
    // one entry's data runs into the next entry
    let mut z = raw_zip(&[entry("a", b"hello"), entry("b", b"world")]);
    let at = central_record(&z, 0);
    for field in [20, 24] {
        z[at + field..at + field + 4].copy_from_slice(&10u32.to_le_bytes());
    }
    damaged.push(("overlap", z));
    for (what, zip) in damaged {
        let c = exchange_container(dir.path(), &format!("{what}.amqhora"), options());
        let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        let path = dir.path().join("a.zip");
        fs::write(&path, zip).unwrap();
        let before = c.maintenance().dump().unwrap();
        let import = |into| c.import(&path, Archive::Zip, into, ImportOptions::new());
        assert_eq!(code(import(Id([9; 16]))), Code::NotFound, "{what}");
        assert_eq!(code(import(f)), Code::NotAFolder, "{what}");
        assert!(is_damaged(&import(Id::ROOT)), "{what}");
        assert!(c.maintenance().dump().unwrap() == before, "{what}: the failed import changed something");
    }
    // the data-descriptor flag without a descriptor is damaged (SPECIFICATION 2.13)
    let c = exchange_container(dir.path(), "descriptor.amqhora", options());
    let path = dir.path().join("a.zip");
    fs::write(&path, raw_zip(&[RawEntry { flags: 8, ..entry("a.txt", b"hello") }])).unwrap();
    assert!(is_damaged(&c.import(&path, Archive::Zip, Id::ROOT, ImportOptions::new())));
    // a CRC-32 of 0 for empty content is the right one
    let path = dir.path().join("b.zip");
    fs::write(&path, raw_zip(&[entry("empty.txt", b"")])).unwrap();
    assert_eq!(c.import(&path, Archive::Zip, Id::ROOT, ImportOptions::new()).unwrap(), 1);
}

// A ZIP path of 32,000 levels creates folders from the top down until one
// would be too deep (NESTED_TOO_DEEP), then rolls back; no recursion per
// level (decision D9).
#[test]
fn import_deep_zip_path() {
    let dir = tempfile::tempdir().unwrap();
    let c = Arc::new(exchange_container(dir.path(), "c.amqhora", options()));
    let path = dir.path().join("deep.zip");
    let name = "a/".repeat(32_000) + "f";
    fs::write(&path, raw_zip(&[RawEntry { name: name.into_bytes(), ..Default::default() }])).unwrap();
    let before = c.maintenance().dump().unwrap();
    let importer = c.clone();
    let r = std::thread::Builder::new()
        .stack_size(1 << 20)
        .spawn(move || importer.import(&path, Archive::Zip, Id::ROOT, ImportOptions::new()))
        .unwrap()
        .join()
        .unwrap();
    assert_eq!(code(r), Code::NestedTooDeep);
    assert!(c.maintenance().dump().unwrap() == before, "the failed import changed something");
}

// Folder export compares names by the simple lowercase mapping of each
// character (decision D4): `İ` and `i`, `ẞ` and `ß` clash.
#[test]
fn export_names_differing_in_simple_case() {
    for pair in [["\u{130}", "i"], ["\u{1e9e}", "\u{df}"]] {
        let dir = tempfile::tempdir().unwrap();
        let c = exchange_container(dir.path(), "c.amqhora", options());
        for name in pair {
            c.create_file(Id::ROOT, name, FileOptions::new()).unwrap();
        }
        let r = c.export(dir.path().join("out"), Archive::Folder, Id::ROOT);
        assert!(matches!(r, Err(Error::UnportableName(_))), "{pair:?}: {r:?}");
        assert_eq!(list_dir(dir.path()), ["c.amqhora"], "left behind");
    }
}

// A name that is not UTF-8 is INVALID_NAME at its entry (decision F1): after
// the target is checked (NOT_FOUND, NOT_A_FOLDER) and after the entries
// before it, before those after it. Nothing is written.
#[test]
fn import_name_that_is_not_utf8() {
    use V::*;
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let file = c.create_file(Id::ROOT, "zz", FileOptions::new()).unwrap();
    let missing: Id = "7f000000000000000000000000000009".parse().unwrap();
    let path = dir.path().join("bad.sqlar");
    // in the order of names: "A\xff", "zz" (taken), "\xff"
    new_sqlar(
        &path,
        &[
            [Raw(b"A\xff"), I(0o100644), I(0), I(1), B(b"a".to_vec())],
            [T("zz"), I(0o100644), I(0), I(1), B(b"z".to_vec())],
            [Raw(b"\xff/inner"), I(0o100644), I(0), I(1), B(b"b".to_vec())],
        ],
    );
    let before = c.maintenance().dump().unwrap();
    let import = |path: &Path, format, into| c.import(path, format, into, ImportOptions::new());
    assert_eq!(code(import(&path, Archive::Sqlar, missing)), Code::NotFound);
    assert_eq!(code(import(&path, Archive::Sqlar, file)), Code::NotAFolder);
    assert_eq!(code(import(&path, Archive::Sqlar, Id::ROOT)), Code::InvalidName);
    // without the first entry, the taken name comes first
    let later = dir.path().join("later.sqlar");
    new_sqlar(
        &later,
        &[
            [T("zz"), I(0o100644), I(0), I(1), B(b"z".to_vec())],
            [Raw(b"\xff/inner"), I(0o100644), I(0), I(1), B(b"b".to_vec())],
        ],
    );
    assert_eq!(code(import(&later, Archive::Sqlar, Id::ROOT)), Code::NameTaken);
    // a folder that is not UTF-8, below valid entries
    let only = dir.path().join("only.sqlar");
    new_sqlar(
        &only,
        &[
            [T("a"), I(0o40755), I(0), I(0), Null],
            [Raw(b"a/\xff"), I(0o40755), I(0), I(0), Null],
            [Raw(b"a/\xff/f"), I(0o100644), I(0), I(1), B(b"b".to_vec())],
        ],
    );
    assert_eq!(code(import(&only, Archive::Sqlar, Id::ROOT)), Code::InvalidName);
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        let src = dir.path().join("src");
        fs::create_dir(&src).unwrap();
        // some file systems refuse such names; then there is nothing to test
        if fs::write(src.join(std::ffi::OsStr::from_bytes(b"\xff")), b"x").is_ok() {
            assert_eq!(code(import(&src, Archive::Folder, missing)), Code::NotFound);
            assert_eq!(code(import(&src, Archive::Folder, file)), Code::NotAFolder);
            assert_eq!(code(import(&src, Archive::Folder, Id::ROOT)), Code::InvalidName);
        }
    }
    assert!(c.maintenance().dump().unwrap() == before, "a failed import changed something");
}

// ZIP export streams each file's content; its bytes are those of the export
// that held whole files in memory (the digest of that export), so the
// languages' exports still compare equal.
#[test]
fn zip_export_bytes_are_stable() {
    use sha2::{Digest, Sha256};
    let dir = tempfile::tempdir().unwrap();
    let ms = 1_714_979_290_000;
    let options = CreateOptions::from(options().clock(Arc::new(FixedClock(ms)))).chunk_size(4096);
    let c = Container::create(dir.path().join("c.amqhora"), options).unwrap();
    let mut state: u64 = 0x9e37_79b9_7f4a_7c15;
    let mut noise = |n: usize| -> Vec<u8> {
        (0..n)
            .map(|_| {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                state as u8
            })
            .collect()
    };
    let text: Vec<u8> = (0..20_000).flat_map(|i| format!("line {i} of a long text\n").into_bytes()).collect();
    let docs = c.create_folder(Id::ROOT, "Docs").unwrap();
    c.create_folder(docs, "Empty").unwrap();
    for (parent, name, content) in [
        (Id::ROOT, "empty", Vec::new()),
        (Id::ROOT, "one byte", b"x".to_vec()),
        (docs, "notes ✓.md", "# Notes\n".repeat(50).into_bytes()),
        (docs, "noise.bin", noise(300)),
        (Id::ROOT, "long.txt", text),
        (Id::ROOT, "long noise.bin", noise(300_000)),
    ] {
        let f = c.create_file(parent, name, FileOptions::new()).unwrap();
        c.write(f, &content, VersionOptions::new().media_type("x/y")).unwrap();
    }
    c.create_file(Id::ROOT, "no content", FileOptions::new()).unwrap();
    let out = dir.path().join("out.zip");
    c.export(&out, Archive::Zip, Id::ROOT).unwrap();
    let digest = Sha256::digest(fs::read(&out).unwrap());
    let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(hex, "620da7f6ebfc0a11a4fa1d04819f860996bebb2b2efd1517f1a45f67a0ea3f7a");
}

// Content that does not match its hash shows only after it was streamed into
// the ZIP file: the export is CORRUPT and leaves nothing behind.
#[test]
fn zip_export_of_damaged_content() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("c.amqhora");
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let f = c.create_file(Id::ROOT, "a", FileOptions::new()).unwrap();
    c.write(f, "abcd".repeat(100).as_bytes(), VersionOptions::new().media_type("text/plain")).unwrap();
    c.close().unwrap();
    common::raw_sql(&path, "UPDATE blob_chunks SET data = CAST('abce' AS BLOB) WHERE seq = 99");
    let c = Container::open(&path, options()).unwrap();
    assert_eq!(code(c.export(dir.path().join("out.zip"), Archive::Zip, Id::ROOT)), Code::Corrupt);
    assert_eq!(list_dir(dir.path()), ["c.amqhora"]);
}

// A deflate stream cut before its final block, even one that yields all the
// content with the right CRC-32 and size, and one with bytes after its end
// are damage (SPECIFICATION 2.13), in a ZIP entry and in an SQLite Archive row.
#[test]
fn import_deflate_stream_cut_or_with_trailing_data() {
    use V::*;
    let dir = tempfile::tempdir().unwrap();
    let c = exchange_container(dir.path(), "c.amqhora", options());
    let data = "hello, hello, hello\n".repeat(40).into_bytes();
    let mut deflated = DeflateEncoder::new(Vec::new(), Compression::default());
    deflated.write_all(&data).unwrap();
    let deflated = deflated.finish().unwrap();
    // the last byte holds only the end of the final block: all content is there
    let cut = deflated[..deflated.len() - 1].to_vec();
    let mut inflated = vec![0; data.len() + 1];
    let mut d = flate2::Decompress::new(false);
    let status = d.decompress(&cut, &mut inflated, flate2::FlushDecompress::None).unwrap();
    assert_ne!(status, flate2::Status::StreamEnd);
    assert_eq!(&inflated[..d.total_out() as usize], data, "the cut stream still yields the content");
    let zip = |what: &str, stored: Vec<u8>| {
        let path = dir.path().join(format!("{what}.zip"));
        let e = RawEntry { deflate: true, stored: Some(stored), ..entry("a", &data) };
        fs::write(&path, raw_zip(&[e])).unwrap();
        path
    };
    let whole = exchange_container(dir.path(), "whole.amqhora", options());
    assert_eq!(whole.import(zip("whole", deflated.clone()), Archive::Zip, Id::ROOT, ImportOptions::new()).unwrap(), 1);
    for (what, stored) in [("cut", cut), ("junk", [deflated, b"junk".to_vec()].concat())] {
        let r = c.import(zip(what, stored), Archive::Zip, Id::ROOT, ImportOptions::new());
        assert!(is_damaged(&r), "{what}: {r:?}");
    }
    assert!(children(&c).is_empty(), "imported");
    let packed = zlib(&data);
    let rows = [
        ("cut", packed[..packed.len() - 1].to_vec()),
        ("junk", [packed.clone(), b"junk".to_vec()].concat()),
        ("checksum", [&packed[..packed.len() - 1], &[packed[packed.len() - 1] ^ 1]].concat()),
    ];
    for (what, blob) in rows {
        let path = dir.path().join(format!("{what}.sqlar"));
        new_sqlar(&path, &[[T("a"), I(0o100644), I(0), I(data.len() as i64), B(blob)]]);
        let r = c.import(&path, Archive::Sqlar, Id::ROOT, ImportOptions::new());
        assert!(is_damaged(&r), "{what}: {r:?}");
    }
    assert!(children(&c).is_empty(), "imported");
}
