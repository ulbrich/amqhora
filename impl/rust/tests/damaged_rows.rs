//! A read-only open does not check CHECK constraints (SPECIFICATION R10), so
//! a row whose values lie outside the schema's domain reaches the reads. Each
//! read that touches such a value gives CORRUPT; no read panics, fails with a
//! driver's error or hands the value on as if it were valid. Every library
//! runs the same table.

mod common;

use std::io::Read;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;

use amqhora::{
    Archive, CheckOptions, Code, Container, Error, FileOptions, Id, OpenOptions, ReadOptions, SigningKey,
    VersionOptions,
};
use common::*;

struct Case {
    name: &'static str,
    damage: &'static [&'static str],
    /// The node the damage is in: "f" (default), "d" or "root".
    target: &'static str,
    /// The reads that give CORRUPT.
    corrupt: &'static [&'static str],
    /// The reads that succeed.
    ok: &'static [&'static str],
}

const NODE: &[&str] = &["node", "children", "export", "merge"];
const ROOT: &[&str] = &["node", "export", "merge"];
const VERSION: &[&str] = &["versions", "merge"];
const CONTENT: &[&str] = &["read", "stream", "export", "merge"];
const SIG: &[&str] = &["sigs", "verify", "merge"];
const KEY: &[&str] = &["keys", "unlock", "merge"];

const fn case(name: &'static str, damage: &'static [&'static str], corrupt: &'static [&'static str]) -> Case {
    Case { name, damage, target: "", corrupt, ok: &[] }
}

const fn on(target: &'static str, mut c: Case) -> Case {
    c.target = target;
    c
}

const CASES: &[Case] = &[
    // nodes
    case("a type outside the domain", &["UPDATE nodes SET type = 'weird' WHERE name = 'f'"], NODE),
    case("is_writable 2", &["UPDATE nodes SET is_writable = 2 WHERE name = 'f'"], NODE),
    case("is_writable -1", &["UPDATE nodes SET is_writable = -1 WHERE name = 'f'"], NODE),
    case("is_deletable 2", &["UPDATE nodes SET is_deletable = 2 WHERE name = 'f'"], NODE),
    case("keep_copies -1", &["UPDATE nodes SET keep_copies = -1 WHERE name = 'f'"], NODE),
    case("a name that is a number", &["UPDATE nodes SET name = 5 WHERE name = 'f'"], NODE),
    case("a name that is a real", &["UPDATE nodes SET name = 1.5 WHERE name = 'f'"], NODE),
    case("an empty name", &["UPDATE nodes SET name = '' WHERE name = 'f'"], NODE),
    case("a name with a slash", &["UPDATE nodes SET name = 'a/b' WHERE name = 'f'"], NODE),
    case("the name ..", &["UPDATE nodes SET name = '..' WHERE name = 'f'"], NODE),
    case("a name with a line feed", &["UPDATE nodes SET name = 'a' || char(10) || 'b' WHERE name = 'f'"], NODE),
    case("a name of 256 bytes", &["UPDATE nodes SET name = printf('%.256c', 'n') WHERE name = 'f'"], NODE),
    case("a sealed name without name_mac", &["UPDATE nodes SET name = x'0102' WHERE name = 'f'"], NODE),
    case(
        "a sealed name with a name_mac of 1 byte",
        &["UPDATE nodes SET name = x'0102', name_mac = x'01' WHERE name = 'f'"],
        NODE,
    ),
    case("a plain name with a name_mac", &["UPDATE nodes SET name_mac = zeroblob(32) WHERE name = 'f'"], NODE),
    case("a node ID of 1 byte", &["UPDATE nodes SET id = x'01' WHERE name = 'f'"], &["children", "export", "merge"]),
    on(
        "d",
        case("a folder without a parent", &["UPDATE nodes SET parent_id = NULL WHERE name = 'd'"], &["node", "merge"]),
    ),
    on(
        "d",
        case(
            "a folder with a head",
            &[
                "UPDATE nodes SET head_version_id = (SELECT head_version_id FROM nodes WHERE name = 'f') WHERE name = 'd'",
            ],
            NODE,
        ),
    ),
    on("d", case("a folder with keep_copies 5", &["UPDATE nodes SET keep_copies = 5 WHERE name = 'd'"], NODE)),
    on("root", case("a root in the trash", &["UPDATE nodes SET deleted_at = 1 WHERE type = 'root'"], ROOT)),
    on("root", case("a root with a name", &["UPDATE nodes SET name = 'r' WHERE type = 'root'"], ROOT)),
    Case {
        name: "times at the limits of 64 bits",
        damage: &[
            "UPDATE nodes SET created_at = 9223372036854775807, updated_at = -9223372036854775808, \
             changed_at = 9223372036854775807, deleted_at = -9223372036854775808 WHERE name = 'g2'",
            "UPDATE nodes SET created_at = -9223372036854775808, updated_at = 9223372036854775807, \
             changed_at = -9223372036854775808 WHERE name = 'f'",
            "UPDATE versions SET created_at = 9223372036854775807, deleted_at = -9223372036854775808 \
             WHERE parent_id IS NULL",
        ],
        target: "",
        corrupt: &[],
        ok: &["node", "children", "versions", "read", "merge"],
    },
    // versions
    case("a version 1.0", &["UPDATE versions SET version = '1.0' WHERE parent_id IS NULL"], VERSION),
    case("a version x", &["UPDATE versions SET version = 'x' WHERE parent_id IS NULL"], VERSION),
    case("a media type without a slash", &["UPDATE versions SET media_type = 'text'"], VERSION),
    case("a comment that is a number", &["UPDATE versions SET comment = 5"], VERSION),
    case("a comment of 64 KiB + 1", &["UPDATE versions SET comment = printf('%.65537c', 'c')"], VERSION),
    case("an author that is a number", &["UPDATE versions SET created_by = 5"], VERSION),
    case("an author of 1 KiB + 1", &["UPDATE versions SET created_by = printf('%.1025c', 'a')"], VERSION),
    // blobs and chunks
    case("a blob of size -1", &["UPDATE blobs SET size = -1"], &["versions", "read", "stream", "export", "merge"]),
    case(
        "a hash of 1 byte",
        &[
            "UPDATE blob_chunks SET blob_hash = x'01' WHERE blob_hash = (SELECT blob_hash FROM versions WHERE parent_id IS NULL)",
            "UPDATE blobs SET hash = x'01' WHERE hash = (SELECT blob_hash FROM versions WHERE parent_id IS NULL)",
            "UPDATE versions SET blob_hash = x'01' WHERE parent_id IS NULL",
        ],
        VERSION,
    ),
    case("a compression outside the domain", &["UPDATE blobs SET compression = 'gzip'"], CONTENT),
    case(
        "an encryption outside the domain",
        &["UPDATE blobs SET encryption = 'rot13'"],
        &["versions", "read", "stream", "export", "merge"],
    ),
    case("a chunk with seq -1", &["UPDATE blob_chunks SET seq = -1"], CONTENT),
    case("a chunk of size 0", &["UPDATE blob_chunks SET size = 0"], CONTENT),
    case("a chunk of size -1", &["UPDATE blob_chunks SET size = -1"], CONTENT),
    case("a chunk of 64 MiB + 1", &["UPDATE blob_chunks SET size = 67108865"], CONTENT),
    // properties
    case("an empty node property key", &["UPDATE node_properties SET key = ''"], &["props", "merge"]),
    case(
        "a node property key of 256 bytes",
        &["UPDATE node_properties SET key = printf('%.256c', 'k')"],
        &["props", "merge"],
    ),
    case(
        "a node property of 64 KiB + 1",
        &["UPDATE node_properties SET value = printf('%.65537c', 'v')"],
        &["props", "merge"],
    ),
    case("an empty container property key", &["UPDATE container_properties SET key = ''"], &["cprops", "merge"]),
    case(
        "a container property of 64 KiB + 1",
        &["UPDATE container_properties SET value = printf('%.65537c', 'v')"],
        &["cprops", "merge"],
    ),
    // previews
    case("a preview of 8 px", &["UPDATE previews SET max_px = 8"], &["previews", "merge"]),
    case("a preview as GIF", &["UPDATE previews SET media_type = 'image/gif'"], &["previews", "merge"]),
    case(
        "a preview's encryption outside the domain",
        &["UPDATE previews SET encryption = 'rot13'"],
        &["previews", "merge"],
    ),
    // signatures
    case("a signature's scope outside the domain", &["UPDATE signatures SET scope = 'file'"], SIG),
    case("a signature's scheme outside the domain", &["UPDATE signatures SET scheme = 'rsa'"], SIG),
    case("a container signature with a version", &["UPDATE signatures SET scope = 'container'"], SIG),
    case("an ed25519 public key of 31 bytes", &["UPDATE signatures SET public_key = substr(public_key, 2)"], SIG),
    case("an ed25519 signature of 63 bytes", &["UPDATE signatures SET signature = substr(signature, 2)"], SIG),
    case("a signer of 1 KiB + 1", &["UPDATE signatures SET signer = printf('%.1025c', 's')"], SIG),
    // tombstones
    case("a tombstone's kind outside the domain", &["UPDATE tombstones SET kind = 'file'"], &["merge"]),
    case("a version tombstone without a file", &["UPDATE tombstones SET kind = 'version'"], &["merge"]),
    case("a node tombstone with a file", &["UPDATE tombstones SET node_id = id"], &["merge"]),
    case("a tombstone ID of 1 byte", &["UPDATE tombstones SET id = x'01'"], &["merge"]),
    // extension tables
    case(
        "an extension table name outside the domain",
        &["UPDATE extension_tables SET name = 'Notes'"],
        &["ext", "merge"],
    ),
    case("an empty extension purpose", &["UPDATE extension_tables SET purpose = ''"], &["ext", "merge"]),
    case("an empty extension owner", &["UPDATE extension_tables SET owner = ''"], &["ext", "merge"]),
    // encryption keys
    case("a kdf outside the domain", &["UPDATE encryption_keys SET kdf = 'scrypt'"], KEY),
    case("argon2id without kdf_params", &["UPDATE encryption_keys SET kdf = 'argon2id'"], KEY),
    case("raw with kdf_params", &["UPDATE encryption_keys SET kdf_params = '{}'"], KEY),
    case("a wrapping ID of 1 byte", &["UPDATE encryption_keys SET id = x'01'"], KEY),
    case("a key ID of 1 byte", &["UPDATE encryption_keys SET key_id = x'01'"], KEY),
    case("a key label of 1 KiB + 1", &["UPDATE encryption_keys SET label = printf('%.1025c', 'l')"], KEY),
];

/// The reads of each case; a read the case does not name may succeed or
/// fail with any of the format's codes.
const READS: &[&str] = &[
    "node", "children", "versions", "read", "stream", "export", "merge", "check", "dump", "props", "cprops",
    "previews", "sigs", "verify", "keys", "unlock", "ext",
];

const KEY_BYTES: [u8; 32] = [0; 32];

/// The outcome of a read: "ok", a code, "ERR(…)" for another error or
/// "PANIC(…)".
fn outcome<T>(read: impl FnOnce() -> amqhora::Result<T>) -> String {
    match catch_unwind(AssertUnwindSafe(read)) {
        Err(p) => format!(
            "PANIC({:?})",
            p.downcast_ref::<String>().cloned().or(p.downcast_ref::<&str>().map(|s| s.to_string()))
        ),
        Ok(Ok(_)) => "ok".into(),
        Ok(Err(e)) => match e.code() {
            Some(code) => code.as_str().into(),
            None => format!("ERR({e})"),
        },
    }
}

fn read_only(path: &Path) -> Container {
    Container::open(path, OpenOptions::new().read_only(true)).unwrap()
}

/// Runs `damage` with CHECK constraints, foreign keys and the triggers set
/// aside, then puts the triggers back.
fn damage_rows(path: &Path, damage: &[&str]) {
    let db = rusqlite::Connection::open(path).unwrap();
    let triggers: Vec<(String, String)> = db
        .prepare("SELECT name, sql FROM sqlite_schema WHERE type = 'trigger'")
        .unwrap()
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    db.execute_batch("PRAGMA foreign_keys = 0; PRAGMA ignore_check_constraints = 1").unwrap();
    for (name, _) in &triggers {
        db.execute_batch(&format!("DROP TRIGGER {name}")).unwrap();
    }
    for s in damage {
        db.execute_batch(s).unwrap_or_else(|e| panic!("{s}: {e}"));
    }
    for (_, sql) in &triggers {
        db.execute_batch(sql).unwrap();
    }
}

#[test]
fn damaged_rows_opened_read_only() {
    let t = temp_path("base.amqhora");
    let (base, empty) = (t.path.clone(), t.dir.path().join("empty.amqhora"));
    create_closed(&base);
    std::fs::copy(&base, &empty).unwrap(); // the same container, for merges that read every row
    let c = open(&base).unwrap();
    let d = c.create_folder(Id::ROOT, "d").unwrap();
    let f = c.create_file(d, "f", FileOptions::new()).unwrap();
    c.write(f, b"one", VersionOptions::new().media_type("text/plain").comment("c").author("a")).unwrap();
    let head = c.write(f, b"two", VersionOptions::new()).unwrap();
    c.node_properties().set(f, "k", "v").unwrap();
    c.properties().set("ck", "cv").unwrap();
    c.previews().set(f, b"\x89PNG\r\n\x1a\nt", 64).unwrap();
    let sig = c.signatures().sign_version(f, head, &SigningKey::from_bytes(&[0; 32]), "s").unwrap();
    c.extensions().register("x_notes", "notes", "app").unwrap();
    let g = c.create_file(Id::ROOT, "g", FileOptions::new()).unwrap();
    c.trash().delete(g).unwrap();
    c.trash().purge(g).unwrap();
    let g2 = c.create_file(Id::ROOT, "g2", FileOptions::new()).unwrap();
    c.trash().delete(g2).unwrap();
    c.encryption().add_key(&KEY_BYTES, "app").unwrap();
    c.close().unwrap();

    let mut failures = Vec::new();
    for (i, case) in CASES.iter().enumerate() {
        let path = t.dir.path().join(format!("damaged-{i}.amqhora"));
        std::fs::copy(&base, &path).unwrap();
        damage_rows(&path, case.damage);
        let (target, parent) = match case.target {
            "d" => (d, Id::ROOT),
            "root" => (Id::ROOT, Id::ROOT),
            _ => (f, d),
        };
        let r = read_only(&path);
        for &read in READS {
            let got = match read {
                "node" => outcome(|| r.node(target)),
                "children" => outcome(|| r.children(parent)),
                "versions" => outcome(|| r.versions(f)),
                "read" => outcome(|| r.read(f)),
                "stream" => outcome(|| {
                    let mut reader = r.open_reader(f, ReadOptions::new())?;
                    let mut out = Vec::new();
                    reader.read_to_end(&mut out).map_err(Error::from)
                }),
                "export" => outcome(|| {
                    let out = t.dir.path().join(format!("export-{i}.zip"));
                    let result = r.export(&out, Archive::Zip, Id::ROOT);
                    let _ = std::fs::remove_file(&out);
                    result
                }),
                // into a copy that holds only the root, so that the merge reads every row
                "merge" => outcome(|| {
                    let from = read_only(&path);
                    from.encryption().unlock_with_key(&KEY_BYTES)?;
                    let into = t.dir.path().join(format!("into-{i}.amqhora"));
                    std::fs::copy(&empty, &into).unwrap();
                    let w = open(&into).unwrap();
                    w.merge(&from)
                }),
                "check" => outcome(|| r.maintenance().check(CheckOptions::new().content(true))),
                "dump" => outcome(|| r.maintenance().dump()),
                "props" => outcome(|| r.node_properties().all(f)),
                "cprops" => outcome(|| r.properties().all()),
                "previews" => outcome(|| r.previews().all(f)),
                "sigs" => outcome(|| r.signatures().all()),
                "verify" => outcome(|| r.signatures().verify(sig)),
                "keys" => outcome(|| r.encryption().keys()),
                "unlock" => outcome(|| r.encryption().unlock_with_key(&KEY_BYTES)),
                "ext" => outcome(|| r.extensions().all()),
                _ => unreachable!(),
            };
            let bad = if case.corrupt.contains(&read) {
                got != Code::Corrupt.as_str()
            } else if case.ok.contains(&read) {
                got != "ok"
            } else {
                got.starts_with("PANIC") || got.starts_with("ERR")
            };
            if bad {
                failures.push(format!("{}: {read}: {got}", case.name));
            }
        }
        r.close().unwrap();
    }
    assert!(failures.is_empty(), "\n{}", failures.join("\n"));
}
