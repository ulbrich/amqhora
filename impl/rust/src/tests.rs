//! Tests that need the crate's internals: failures inside a transaction,
//! damaged values, the connection's settings.

use crate::error::Db;
use crate::testing::OpenOptionsExt;
use crate::{Code, Container, Content, CreateOptions, FileOptions, Id, OpenOptions, VersionOptions};

// A panic inside a transaction, after a change: everything rolls back and the
// container stays usable.
#[test]
fn panic_inside_a_transaction_rolls_back() {
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    let before = c.maintenance().dump().unwrap();
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _ = c.change::<()>(|i, _| {
            i.conn
                .execute(
                    "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) \
                     VALUES (x'00000000000000000000000000000001', ?, 'folder', 'x', 0, 0, 0)",
                    params![Id::ROOT],
                )
                .unwrap();
            panic!("inside")
        });
    }));
    assert!(result.is_err(), "no panic");
    assert_eq!(c.maintenance().dump().unwrap(), before, "the panic left changes");
    c.create_folder(Id::ROOT, "x").unwrap();
}

// An error after a change rolls back, too.
#[test]
fn error_inside_a_transaction_rolls_back() {
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    let before = c.maintenance().dump().unwrap();
    let err = c
        .change(|i, _| {
            i.conn.execute("INSERT INTO container_properties (key, value) VALUES ('k', 'v')", []).db()?;
            Err::<(), _>(crate::error::fail(Code::Corrupt, "after a change"))
        })
        .unwrap_err();
    assert!(err.is(Code::Corrupt));
    assert_eq!(c.maintenance().dump().unwrap(), before);
    assert!(c.guard().unwrap().conn.is_autocommit(), "a transaction is still open");
}

#[test]
fn damaged_size_does_not_exhaust_memory() {
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    c.write(f, b"x", VersionOptions::new().media_type("text/plain")).unwrap();
    c.guard().unwrap().conn.execute("UPDATE blobs SET size = 1 << 50", []).unwrap();
    assert!(c.read(f).unwrap_err().is(Code::Corrupt));
}

#[test]
fn a_missing_blob_is_corrupt() {
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    c.write(f, b"x", VersionOptions::new().media_type("text/plain")).unwrap();
    let inner = c.guard().unwrap();
    inner.conn.execute_batch("PRAGMA foreign_keys = OFF; DELETE FROM blobs; PRAGMA foreign_keys = ON").unwrap();
    drop(inner);
    assert!(c.versions(f).unwrap_err().is(Code::Corrupt));
}

// The walks down the tree find the children of each node through the index
// `nodes_parent`, without scanning the nodes; a merge's delete of a version
// checks the foreign key of `head_version_id` through `nodes_head`.
#[test]
fn subtree_walks_use_the_optimisation_indexes() {
    let db = rusqlite::Connection::open_in_memory().unwrap();
    db.execute_batch(crate::schema::SCHEMA_SQL).unwrap();
    let plan = |sql: &str| -> String {
        let mut stmt = db.prepare(&format!("EXPLAIN QUERY PLAN {sql}")).unwrap();
        let args = vec![rusqlite::types::Value::Null; stmt.parameter_count()];
        let rows = stmt.query_map(rusqlite::params_from_iter(args), |r| r.get::<_, String>(3)).unwrap();
        rows.collect::<rusqlite::Result<Vec<_>>>().unwrap().join("\n")
    };
    for sql in [
        crate::tree::HEIGHT_SQL,
        crate::tree::NON_DELETABLE_SQL,
        crate::sealing::SUBTREE_SQL,
        crate::maintenance::UNREACHABLE_SQL,
        "SELECT id FROM nodes WHERE parent_id = ?1",
    ] {
        let p = plan(sql);
        assert!(
            p.contains("USING INDEX nodes_parent") || p.contains("USING COVERING INDEX nodes_parent"),
            "{sql}\n{p}"
        );
        assert!(!p.contains("SCAN n\n") && !p.ends_with("SCAN n"), "{sql}\n{p}");
    }
    let p = plan("SELECT 1 FROM nodes WHERE head_version_id = ?");
    assert!(p.contains("USING COVERING INDEX nodes_head"), "{p}");
}

// Rule R10: the connection is defensive and bounded.
#[test]
fn connection_settings() {
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    let inner = c.guard().unwrap();
    let on = |pragma: &str| -> i64 { inner.conn.query_row(&format!("PRAGMA {pragma}"), [], |r| r.get(0)).unwrap() };
    assert_eq!((on("foreign_keys"), on("trusted_schema"), on("secure_delete")), (1, 0, 1));
    // defensive: the schema cannot be written directly
    inner.conn.execute_batch("PRAGMA writable_schema = ON").unwrap();
    assert!(inner.conn.execute("UPDATE sqlite_schema SET sql = sql WHERE name = 'nodes'", []).is_err());
    let too_long: rusqlite::Result<i64> =
        inner
            .conn
            .query_row("SELECT length(zeroblob(?))", [i64::from(crate::container::MAX_VALUE_BYTES) + 1], |r| r.get(0));
    assert!(too_long.is_err());
}

// QPSG: a cached statement is not compiled again for every new value bound,
// also after a schema change (here of a temporary table, as streamed writes
// make one), which expires it once.
#[test]
fn cached_statements_stay_compiled() {
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    let mut versions = Vec::new();
    for k in 0..10 {
        let f = c.create_file(Id::ROOT, &format!("f{k}"), FileOptions::new()).unwrap();
        versions.push(
            c.write(f, format!("content {k}").as_bytes(), VersionOptions::new().media_type("text/plain")).unwrap(),
        );
    }
    let sql = format!("{} WHERE v.id = ?", crate::rows::VERSION_SELECT);
    let inner = c.guard().unwrap();
    inner.conn.execute_batch("CREATE TABLE temp.t (x); DROP TABLE temp.t").unwrap();
    for v in &versions {
        let mut stmt = inner.conn.prepare_cached(&sql).unwrap();
        assert!(stmt.query([v.sql()]).unwrap().next().unwrap().is_some());
    }
    let stmt = inner.conn.prepare_cached(&sql).unwrap();
    assert!(stmt.get_status(rusqlite::StatementStatus::RePrepare) <= 1, "compiled again for new values");
}

// A write that meets another connection's write lock waits for it, in steps
// of at most 1 ms (SQLite's own handler sleeps up to 100 ms at a time, so a
// write went on tens of milliseconds after the lock was free); a lock held
// past the limit fails the wait.
#[test]
fn waits_for_another_connection_in_short_steps() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("w.amqhora");
    let c = Container::create(&path, CreateOptions::new()).unwrap();
    let other = c.open_app_connection().unwrap();
    other.execute_batch("BEGIN IMMEDIATE").unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    let holder = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(30));
        other.execute_batch("COMMIT").unwrap();
        tx.send(std::time::Instant::now()).unwrap();
    });
    c.create_file(Id::ROOT, "x", FileOptions::new()).unwrap();
    let written = std::time::Instant::now();
    let released = rx.recv().unwrap();
    holder.join().unwrap();
    assert!(written >= released);
    let steps: Vec<u128> = (0..10).map(|n| crate::container::busy_step(n).as_micros()).collect();
    assert_eq!(steps, [20, 40, 80, 160, 320, 640, 1000, 1000, 1000, 1000]);
    assert_eq!(crate::container::busy_step(-1).as_micros(), 20);
    // past the limit: busy
    let mut conn = rusqlite::Connection::open(&path).unwrap();
    crate::container::wait_when_busy(&mut conn, std::time::Duration::from_millis(50)).unwrap();
    let other = c.open_app_connection().unwrap();
    other.execute_batch("BEGIN IMMEDIATE").unwrap();
    let started = std::time::Instant::now();
    assert!(conn.execute_batch("BEGIN IMMEDIATE").is_err());
    assert!(started.elapsed() >= std::time::Duration::from_millis(50));
}

// ---------------------------------------------------------------------------
// Cryptography

fn unhex(s: &str) -> Vec<u8> {
    crate::id::from_hex(s).expect("hex")
}

/// Gives the bytes it was made with, once.
struct FixedRandom(std::sync::Mutex<Vec<u8>>);

impl crate::RandomSource for FixedRandom {
    fn fill(&self, buf: &mut [u8]) -> std::io::Result<()> {
        let mut b = self.0.lock().unwrap();
        assert_eq!(b.len(), buf.len());
        buf.copy_from_slice(&b);
        b.clear();
        Ok(())
    }
}

// The primitives and Amqhora's sealing against conformance/crypto.json.
#[test]
fn crypto_vectors() {
    use crate::encryption::{Argon2Params, DataKey, mac, open_with, seal_context, seal_with};
    use chacha20poly1305::{AeadInOut, KeyInit, XChaCha20Poly1305, XNonce};
    use ed25519_dalek::Signer;

    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../conformance/crypto.json");
    let v: serde_json::Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    assert_eq!(v["format"], "amqhora-crypto/1");
    let h = |x: &serde_json::Value| unhex(x.as_str().expect("a hex string"));
    let list = |key: &str| {
        let l = v[key].as_array().unwrap().clone();
        assert!(!l.is_empty(), "no {key} vectors");
        l
    };
    for c in list("ed25519") {
        let key = ed25519_dalek::SigningKey::from_bytes(&h(&c["private_key"]).try_into().unwrap());
        assert_eq!(key.verifying_key().to_bytes().to_vec(), h(&c["public_key"]), "{}", c["source"]);
        assert_eq!(key.sign(&h(&c["message"])).to_bytes().to_vec(), h(&c["signature"]), "{}", c["source"]);
    }
    // the verification rule of libsodium (decision D3), at its edges; the
    // list is optional, as older files of the conformance tests lack it
    for c in v["ed25519_verify"].as_array().into_iter().flatten() {
        let valid =
            crate::signatures::ed25519_valid(Some(&h(&c["public_key"])), &h(&c["message"]), &h(&c["signature"]));
        assert_eq!(serde_json::Value::Bool(valid), c["valid"], "{}: {}", c["source"], c["case"]);
    }
    for c in list("hmac_sha256") {
        assert_eq!(mac(&h(&c["key"]), &h(&c["message"])).to_vec(), h(&c["mac"]), "{}", c["source"]);
    }
    for c in list("hkdf_sha256") {
        let mut okm = vec![0u8; c["length"].as_u64().unwrap() as usize];
        hkdf::Hkdf::<sha2::Sha256>::new(Some(&h(&c["salt"])), &h(&c["ikm"])).expand(&h(&c["info"]), &mut okm).unwrap();
        assert_eq!(okm, h(&c["okm"]), "{}", c["source"]);
    }
    for c in list("xchacha20poly1305") {
        let key: [u8; 32] = h(&c["key"]).try_into().unwrap();
        let nonce: [u8; 24] = h(&c["nonce"]).try_into().unwrap();
        let mut data = h(&c["plaintext"]);
        XChaCha20Poly1305::new(&key.into()).encrypt_in_place(&XNonce::from(nonce), &h(&c["aad"]), &mut data).unwrap();
        assert_eq!(data, h(&c["ciphertext"]), "{}", c["source"]);
    }
    for c in list("argon2id") {
        assert_eq!(c["lanes"], 1);
        let p = Argon2Params {
            memory_kib: c["memory_kib"].as_u64().unwrap() as u32,
            passes: c["passes"].as_u64().unwrap() as u32,
        };
        let out = p.derive(c["password"].as_str().unwrap().as_bytes(), &h(&c["salt"])).unwrap();
        assert_eq!(out.to_vec(), h(&c["output"]), "Argon2id {p:?}");
    }

    let a = &v["amqhora"];
    let key_id: [u8; 16] = h(&a["key_id"]).try_into().unwrap();
    let key = DataKey::new(key_id, &h(&a["data_key"]).try_into().unwrap());
    assert_eq!(key.seal.to_vec(), h(&a["seal_key"]));
    assert_eq!(key.name.to_vec(), h(&a["name_key"]));
    assert_eq!(key.content.to_vec(), h(&a["content_key"]));
    let name = a["name"].as_str().unwrap();
    assert_eq!(key.name_mac(name.as_bytes()), h(&a["name_mac"]));
    assert_eq!(mac(&key.content, a["content"].as_str().unwrap().as_bytes()).to_vec(), h(&a["content_mac"]));

    let sn = &a["sealed_name"];
    let context = seal_context("nodes.name", &[&h(&sn["node"])]);
    assert_eq!(context, h(&sn["context"]));
    let random = FixedRandom(std::sync::Mutex::new(h(&sn["nonce"])));
    let sealed = seal_with(&random, &key.seal, &key_id, &context, name.as_bytes()).unwrap();
    assert_eq!(sealed, h(&sn["sealed"]));
    assert_eq!(open_with(&key.seal, &key_id, &context, &sealed).as_deref(), Some(name.as_bytes()));
    let elsewhere = seal_context("nodes.name", &[&[0u8; 16]]);
    assert_eq!(open_with(&key.seal, &key_id, &elsewhere, &sealed), None, "a sealed name opens for another node");

    let w = &a["wrapped_key"];
    let p = Argon2Params {
        memory_kib: w["memory_kib"].as_u64().unwrap() as u32,
        passes: w["passes"].as_u64().unwrap() as u32,
    };
    let kek = p.derive(w["password"].as_str().unwrap().as_bytes(), &h(&w["salt"])).unwrap();
    assert_eq!(kek.to_vec(), h(&w["kek"]));
    let context = seal_context("encryption_keys.wrapped_key", &[&h(&w["id"])]);
    assert_eq!(context, h(&w["context"]));
    let random = FixedRandom(std::sync::Mutex::new(h(&w["nonce"])));
    let data_key: [u8; 32] = h(&a["data_key"]).try_into().unwrap();
    assert_eq!(seal_with(&random, &kek, &key_id, &context, &data_key).unwrap(), h(&w["wrapped"]));
}

#[test]
fn data_keys_are_wiped() {
    let mut k = crate::encryption::DataKey::new([1; 16], &[2; 32]);
    assert_ne!(k.seal, [0; 32]);
    k.wipe();
    assert_eq!((k.seal, k.name, k.content), ([0; 32], [0; 32], [0; 32]));
}

fn test_options() -> CreateOptions {
    CreateOptions::from(OpenOptions::new().argon2(8, 1))
}

// A failed add_password or rekey keeps the old key and drops (and so wipes)
// the new one.
#[test]
fn failed_key_change_keeps_the_old_key() {
    let c = Container::create_in_memory(test_options()).unwrap();
    let refuse = |on: bool| {
        let sql = if on {
            "CREATE TEMP TRIGGER refuse BEFORE INSERT ON main.encryption_keys BEGIN SELECT RAISE(ABORT, 'refused'); END"
        } else {
            "DROP TRIGGER IF EXISTS temp.refuse"
        };
        c.guard().unwrap().conn.execute_batch(sql).unwrap();
    };
    let key_id = || c.guard().unwrap().key.as_ref().map(|k| k.id);

    refuse(true);
    assert!(c.encryption().add_password("pw", "").is_err());
    assert_eq!(key_id(), None, "a failed first add_password unlocked");
    refuse(false);
    c.encryption().add_password("pw", "").unwrap();
    let old = key_id().unwrap();
    let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    c.write(f, b"secret", VersionOptions::new().media_type("text/plain").sealing(crate::Sealing::Sealed)).unwrap();

    refuse(true);
    assert!(c.encryption().rekey_with_password("new", "").is_err());
    assert_eq!(key_id(), Some(old), "a failed rekey changed the key");
    assert_eq!(c.read(f).unwrap().unwrap(), b"secret");
    refuse(false);
    c.encryption().rekey_with_password("new", "").unwrap();
    assert_ne!(key_id(), Some(old));
    assert_eq!(c.read(f).unwrap().unwrap(), b"secret");
}

// A sealed name that opens but is not UTF-8 is damaged: a rekey fails with
// CORRUPT and keeps the old key and the stored name.
#[test]
fn rekey_rejects_a_sealed_name_that_is_not_utf8() {
    let c = Container::create_in_memory(test_options()).unwrap();
    c.encryption().add_password("pw", "").unwrap();
    let f = c.create_file(Id::ROOT, "f", FileOptions::new().sealed_name(true)).unwrap();
    let bad = {
        let inner = c.guard().unwrap();
        let bad = inner
            .seal_for(inner.key().unwrap(), &crate::encryption::seal_context("nodes.name", &[&f.0]), b"\xff\xfename")
            .unwrap();
        inner.conn.execute("UPDATE nodes SET name = ? WHERE id = ?", params![bad, f]).unwrap();
        bad
    };
    assert!(c.encryption().rekey_with_password("pw2", "").unwrap_err().is(Code::Corrupt));
    let stored: Vec<u8> =
        c.guard().unwrap().conn.query_row("SELECT name FROM nodes WHERE id = ?", [f.sql()], |r| r.get(0)).unwrap();
    assert_eq!(stored, bad, "the failed rekey changed the name");
    c.encryption().lock();
    c.encryption().unlock("pw").unwrap();
}

// A sealed comment or author that opens but is not UTF-8 is damaged
// (decision E5): a rekey fails with CORRUPT and keeps the old key and the
// stored value.
#[test]
fn rekey_rejects_sealed_text_that_is_not_utf8() {
    for column in ["comment", "created_by"] {
        let c = Container::create_in_memory(test_options()).unwrap();
        c.encryption().add_password("pw", "").unwrap();
        let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        let options = VersionOptions::new().sealing(crate::Sealing::Sealed).comment("note").author("me");
        let v = c.write(f, b"x", options.media_type("text/plain")).unwrap();
        let bad = {
            let inner = c.guard().unwrap();
            let bad =
                inner.seal_for(inner.key().unwrap(), &crate::rows::version_context(column, v), b"\xff\xfe").unwrap();
            inner.conn.execute(&format!("UPDATE versions SET {column} = ? WHERE id = ?"), params![bad, v]).unwrap();
            bad
        };
        // unlocked, the dump reads the text and fails as well
        assert!(c.maintenance().dump().unwrap_err().is(Code::Corrupt), "{column}");
        c.encryption().lock();
        let before = c.maintenance().dump().unwrap();
        c.encryption().unlock("pw").unwrap();
        assert!(c.encryption().rekey_with_password("pw2", "").unwrap_err().is(Code::Corrupt), "{column}");
        c.encryption().lock();
        assert_eq!(c.maintenance().dump().unwrap(), before, "{column}: the failed rekey left changes");
        c.encryption().unlock("pw").unwrap();
        let stored: Vec<u8> = c
            .guard()
            .unwrap()
            .conn
            .query_row(&format!("SELECT {column} FROM versions WHERE id = ?"), [v.sql()], |r| r.get(0))
            .unwrap();
        assert_eq!(stored, bad, "{column}: the failed rekey changed the value");
        c.encryption().lock();
        c.encryption().unlock("pw").unwrap();
    }
}

// A sealed name that opens to something that is not a valid name, such as
// `../../x`, is damage (decision D2): reading the node, a folder export and
// a rekey fail with CORRUPT, and nothing is written outside the export's
// target.
#[test]
fn sealed_name_that_is_not_a_valid_name() {
    for bad in ["../../pwned", "a/b", "..", ".", ""] {
        let dir = tempfile::tempdir().unwrap();
        let c = Container::create(dir.path().join("c.amqhora"), test_options()).unwrap();
        c.encryption().add_key(&[7; 32], "").unwrap();
        let f = c.create_file(Id::ROOT, "x", FileOptions::new().sealed_name(true)).unwrap();
        c.write(f, b"owned", VersionOptions::new().media_type("text/plain")).unwrap();
        {
            let inner = c.guard().unwrap();
            let sealed =
                inner.seal_for(inner.key().unwrap(), &crate::encryption::name_context(f), bad.as_bytes()).unwrap();
            inner.conn.execute("UPDATE nodes SET name = ? WHERE id = ?", params![sealed, f]).unwrap();
        }
        assert!(c.node(f).unwrap_err().is(Code::Corrupt), "{bad:?}");
        assert!(c.path_of(f).unwrap_err().is(Code::Corrupt), "{bad:?}");
        let sub = dir.path().join("a").join("b");
        std::fs::create_dir_all(&sub).unwrap();
        let r = c.export(sub.join("out"), crate::Archive::Folder, Id::ROOT);
        assert!(r.unwrap_err().is(Code::Corrupt), "{bad:?}");
        assert!(!dir.path().join("pwned").exists(), "{bad:?}: the export wrote outside its target");
        assert!(c.encryption().rekey_with_key(&[8; 32], "").unwrap_err().is(Code::Corrupt), "{bad:?}");
        // locked, the name is not read
        c.encryption().lock();
        assert_eq!(c.node(f).unwrap().name, None);
    }
}

// The dump keeps a signature's payload as its exact bytes; its JSON shows a
// damaged one that is not UTF-8 with U+FFFD for each invalid sequence
// (maximal subparts, as Dart decodes).
#[test]
fn dump_keeps_a_payload_that_is_not_utf8() {
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    let v = c.write(f, b"x", VersionOptions::new().media_type("text/plain")).unwrap();
    let key = crate::SigningKey::from_bytes(&[5; 32]);
    let sig = c.signatures().sign_version(f, v, &key, "").unwrap();
    let good = c.maintenance().dump().unwrap().signatures[0].payload.clone();
    assert!(good.starts_with(b"{"), "{good:?}");
    assert_eq!(
        c.maintenance().dump().unwrap().to_json()["signatures"][0]["payload"],
        String::from_utf8(good).unwrap().as_str()
    );
    c.guard().unwrap().conn.execute("UPDATE signatures SET payload = x'7bff7d' WHERE id = ?", [sig.sql()]).unwrap();
    let dump = c.maintenance().dump().unwrap();
    assert_eq!(dump.signatures[0].payload, b"{\xff}");
    assert_eq!(dump.to_json()["signatures"][0]["payload"], "{\u{fffd}}");
    // a truncated sequence is one U+FFFD, a surrogate three
    c.guard()
        .unwrap()
        .conn
        .execute("UPDATE signatures SET payload = x'e28241eda080' WHERE id = ?", [sig.sql()])
        .unwrap();
    let dump = c.maintenance().dump().unwrap();
    assert_eq!(dump.signatures[0].payload, b"\xe2\x82A\xed\xa0\x80");
    assert_eq!(dump.to_json()["signatures"][0]["payload"], "\u{fffd}A\u{fffd}\u{fffd}\u{fffd}");
}

// A failed create_file_with_content leaves no file behind: neither when the
// write checks fail after the node is inserted, nor on a failure injected
// after the node and the blob are stored.
#[test]
fn failed_create_file_with_content_leaves_nothing() {
    let c = Container::create_in_memory(test_options()).unwrap();
    let create = |media_type: &str| {
        c.create_file(
            Id::ROOT,
            "a.txt",
            FileOptions::new().content(b"x").version(VersionOptions::new().media_type(media_type).comment("first")),
        )
    };
    let before = c.maintenance().dump().unwrap();
    assert!(create("bad").unwrap_err().is(Code::InvalidMediaType));
    assert_eq!(c.maintenance().dump().unwrap(), before, "the failed write checks left changes");
    c.guard()
        .unwrap()
        .conn
        .execute_batch("CREATE TEMP TRIGGER fail BEFORE INSERT ON main.versions BEGIN SELECT RAISE(ABORT, 'boom'); END")
        .unwrap();
    assert!(create("text/plain").is_err());
    assert_eq!(c.maintenance().dump().unwrap(), before, "the injected failure left changes");
    c.guard().unwrap().conn.execute_batch("DROP TRIGGER temp.fail").unwrap();
    let f = create("text/plain").unwrap();
    let v = c.version(c.node(f).unwrap().head.unwrap()).unwrap();
    assert_eq!((v.label.as_str(), v.comment.as_deref()), ("1", Some("first")));
    assert_eq!(c.read(f).unwrap().unwrap(), b"x");
}

/// The nonces of every value sealed with the data key: names, comments,
/// authors, content chunks and previews.
fn sealed_nonces(c: &Container) -> Vec<Vec<u8>> {
    let inner = c.guard().unwrap();
    let mut out = Vec::new();
    for sql in [
        "SELECT name FROM nodes WHERE typeof(name) = 'blob'",
        "SELECT comment FROM versions WHERE typeof(comment) = 'blob'",
        "SELECT created_by FROM versions WHERE typeof(created_by) = 'blob'",
        "SELECT c.data FROM blob_chunks c JOIN blobs b ON b.hash = c.blob_hash WHERE b.encryption IS NOT NULL",
        "SELECT data FROM previews WHERE encryption IS NOT NULL",
    ] {
        let mut stmt = inner.conn.prepare(sql).unwrap();
        let rows = stmt.query_map([], |r| r.get::<_, Vec<u8>>(0)).unwrap();
        out.extend(rows.map(|v| v.unwrap()[17..41].to_vec()));
    }
    out
}

/// A random source, or an ID source, that panics while `panic` is set.
#[derive(Default)]
struct Panicking {
    panic: std::sync::atomic::AtomicBool,
}

impl Panicking {
    fn check(&self) {
        if self.panic.load(std::sync::atomic::Ordering::SeqCst) {
            panic!("a source panicked");
        }
    }

    fn set(&self, on: bool) {
        self.panic.store(on, std::sync::atomic::Ordering::SeqCst);
    }
}

impl crate::RandomSource for Panicking {
    fn fill(&self, buf: &mut [u8]) -> std::io::Result<()> {
        self.check();
        crate::OsRandom.fill(buf)
    }
}

impl crate::IdSource for Panicking {
    fn next_id(&self) -> Id {
        self.check();
        crate::UuidV7Source::default().next_id()
    }
}

/// A reader that panics after its first bytes.
struct PanickingReader(bool);

impl std::io::Read for PanickingReader {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if std::mem::replace(&mut self.0, true) {
            panic!("a reader panicked");
        }
        buf[0] = b'x';
        Ok(1)
    }
}

/// A signer that panics.
struct PanickingSigner;

impl crate::Ed25519Signer for PanickingSigner {
    fn public_key(&self) -> [u8; 32] {
        [0; 32]
    }

    fn sign(&self, _: &[u8]) -> Result<[u8; 64], crate::SignerError> {
        panic!("a signer panicked")
    }
}

// A panic anywhere, in a source, a reader or a signer the container calls,
// inside a transaction or outside, leaves no state behind that changes
// later writes: every value sealed afterwards has a random nonce.
#[test]
fn no_zero_nonce_after_a_panic() {
    let random = std::sync::Arc::new(Panicking::default());
    let ids = std::sync::Arc::new(Panicking::default());
    let c = Container::create_in_memory(CreateOptions::from(
        OpenOptions::new().argon2(8, 1).random(random.clone()).id_source(ids.clone()),
    ))
    .unwrap();
    c.encryption().add_password("pw", "").unwrap();
    let sealed = || VersionOptions::new().sealing(crate::Sealing::Sealed).comment("c").author("a");
    let sealed_name = || crate::NodeOptions::new().sealed_name(true);
    let f = c.create_file(Id::ROOT, "f", FileOptions::new().sealed_name(true)).unwrap();
    c.write(f, b"v1", VersionOptions::new().media_type("text/plain")).unwrap();
    let expect_panic = |what: &str, f: &dyn Fn()| {
        let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(f));
        assert!(r.is_err(), "{what} did not panic");
    };
    // in the random source, while sealing in a write transaction
    random.set(true);
    expect_panic("seal", &|| drop(c.write(f, b"v2", sealed().media_type("text/plain"))));
    expect_panic("seal a container", &|| drop(c.encryption().seal(Id::ROOT)));
    random.set(false);
    // in the ID source, with the lock held
    ids.set(true);
    expect_panic("ids", &|| drop(c.create_folder_with(Id::ROOT, "d", sealed_name())));
    ids.set(false);
    // in a reader while content is staged, after the first checks
    expect_panic("create_file_from", &|| {
        drop(
            c.create_file(
                Id::ROOT,
                "g",
                FileOptions::new()
                    .sealed_name(true)
                    .content(Content::stream(PanickingReader(false)))
                    .version(sealed().media_type("text/plain")),
            ),
        )
    });
    expect_panic("write_from", &|| {
        drop(c.write(f, Content::stream(PanickingReader(false)), sealed().media_type("text/plain")))
    });
    // in a signer
    let v = c.node(f).unwrap().head.unwrap();
    expect_panic("sign", &|| drop(c.signatures().sign_version(f, v, &PanickingSigner, "")));

    let g = c.create_file(Id::ROOT, "g", FileOptions::new().sealed_name(true)).unwrap();
    c.write(g, b"content", sealed().media_type("text/plain")).unwrap();
    c.write(f, Content::stream(&b"streamed"[..]), sealed().media_type("text/plain")).unwrap();
    c.create_file(
        Id::ROOT,
        "h",
        FileOptions::new()
            .sealed_name(true)
            .content(Content::stream(&b"streamed"[..]))
            .version(sealed().media_type("text/plain")),
    )
    .unwrap();
    c.previews().set(g, b"\x89PNG\r\n\x1a\nimage", 64).unwrap();
    c.copy_as(g, Id::ROOT, "g2").unwrap();
    c.encryption().seal(Id::ROOT).unwrap();
    let nonces = sealed_nonces(&c);
    assert!(nonces.len() >= 12, "only {} sealed values", nonces.len());
    for n in nonces {
        assert_ne!(n, vec![0u8; 24], "a value was sealed with a zero nonce");
    }
    c.encryption().rekey_with_password("new", "").unwrap();
    for n in sealed_nonces(&c) {
        assert_ne!(n, vec![0u8; 24], "a value was sealed again with a zero nonce");
    }
}

// Argon2id runs without the container's lock: while unlock, add_password
// and rekey_with_password derive a key, other calls to the container go on.
#[test]
fn key_derivation_runs_without_the_lock() {
    let c = Container::create_in_memory(CreateOptions::from(OpenOptions::new().argon2(64 << 10, 4))).unwrap();
    type Step<'a> = &'a (dyn Fn(&Container) + Sync);
    let steps: [(&str, Step); 3] = [
        ("add_password", &|c| {
            c.encryption().add_password("pw", "").unwrap();
        }),
        ("unlock", &|c| c.encryption().unlock("pw").unwrap()),
        ("rekey_with_password", &|c| {
            c.encryption().rekey_with_password("pw", "").unwrap();
        }),
    ];
    for (what, step) in steps {
        let done = std::sync::atomic::AtomicBool::new(false);
        std::thread::scope(|s| {
            s.spawn(|| {
                step(&c);
                done.store(true, std::sync::atomic::Ordering::SeqCst);
            });
            // the lock is free most of the time Argon2id runs
            let start = std::time::Instant::now();
            let (mut free, mut tries) = (0, 0);
            while !done.load(std::sync::atomic::Ordering::SeqCst) {
                tries += 1;
                if c.inner.try_lock().is_ok() {
                    free += 1;
                }
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
            assert!(tries >= 20, "{what} took only {:?}; raise the Argon2id cost", start.elapsed());
            assert!(free * 2 > tries, "{what}: the lock was free {free} of {tries} times");
        });
    }
}

/// An archive of two files whose content checks, as it is read, that the
/// container's lock is free.
struct LockFreeSource<'c> {
    c: &'c Container,
    items: Vec<crate::exchange::ImportItem>,
}

impl crate::exchange::Source for LockFreeSource<'_> {
    fn items(&self) -> &[crate::exchange::ImportItem] {
        &self.items
    }

    fn open(&self, k: usize) -> crate::Result<Box<dyn std::io::Read + '_>> {
        assert!(self.c.inner.try_lock().is_ok(), "an import reads its archive while it holds the container's lock");
        Ok(Box::new(std::io::Cursor::new(vec![b'a' + k as u8; 3])))
    }
}

// An import reads and inflates its archive without the container's lock, as
// a streamed write reads its reader; then it checks and writes in one write
// transaction.
#[test]
fn import_reads_without_the_lock() {
    use crate::exchange::ImportItem;
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    let items = vec![
        ImportItem { path: b"d".to_vec(), size: None },
        ImportItem { path: b"d/a.txt".to_vec(), size: Some(3) },
        ImportItem { path: b"b.txt".to_vec(), size: Some(3) },
    ];
    let source = LockFreeSource { c: &c, items };
    let files = c.import_source(&source, Id::ROOT, crate::ImportOptions::new()).unwrap();
    assert_eq!(files, 2);
    let b = c.node_at("b.txt").unwrap();
    assert_eq!(c.read(b.id).unwrap().as_deref(), Some(&b"ccc"[..]));
}

/// A random source that, while the container's lock is free (a wrapping
/// made without the lock), gives the container a new data key from
/// another thread's point of view: every such draw rekeys it.
struct Rekeying {
    c: std::sync::OnceLock<std::sync::Weak<Container>>,
    inside: std::sync::atomic::AtomicBool,
    rekeys: std::sync::atomic::AtomicUsize,
}

impl crate::RandomSource for Rekeying {
    fn fill(&self, buf: &mut [u8]) -> std::io::Result<()> {
        use std::sync::atomic::Ordering::SeqCst;
        crate::OsRandom.fill(buf)?;
        let Some(c) = self.c.get().and_then(std::sync::Weak::upgrade) else {
            return Ok(());
        };
        if c.inner.try_lock().is_ok() && !self.inside.swap(true, SeqCst) {
            c.encryption().rekey_with_key(&[7; 32], "").unwrap();
            self.rekeys.fetch_add(1, SeqCst);
            self.inside.store(false, SeqCst);
        }
        Ok(())
    }
}

// Adding a password derives once, without the lock, however often the data
// key changes meanwhile: the key-encryption key depends only on the password
// and the salt, and the data key to wrap is read in the write transaction.
// Adding a key draws nothing without the lock.
#[test]
fn adding_a_secret_wraps_the_current_data_key() {
    use std::sync::Arc;
    use std::sync::atomic::Ordering::SeqCst;
    let random = Arc::new(Rekeying { c: std::sync::OnceLock::new(), inside: false.into(), rekeys: 0.into() });
    let options = OpenOptions::new().random(random.clone()).argon2(8, 1);
    let c = Arc::new(Container::create_in_memory(CreateOptions::from(options)).unwrap());
    c.encryption().add_key(&[1; 32], "").unwrap();
    random.c.set(Arc::downgrade(&c)).unwrap();
    c.encryption().add_key(&[2; 32], "").unwrap();
    assert_eq!(random.rekeys.load(SeqCst), 0, "draws without the lock for a key");
    c.encryption().add_password("pw", "").unwrap();
    assert_eq!(random.rekeys.load(SeqCst), 1, "draws without the lock for a password: the salt");
    let key = c.guard().unwrap().key.as_ref().unwrap().id;
    c.encryption().lock();
    c.encryption().unlock("pw").unwrap();
    assert_eq!(c.guard().unwrap().key.as_ref().unwrap().id, key, "the new password unwraps the current data key");
}

// Unlocking installs a key only if the wrapping that unwrapped it is still
// there: when another connection replaces it meanwhile, it derives again,
// twice in all without the lock, then once in a read transaction.
#[test]
fn unlock_derives_again_when_the_wrapping_changes() {
    use std::cell::Cell;
    use std::rc::Rc;
    for rekeys in 0..=3 {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("c.amqhora");
        let options = || OpenOptions::new().argon2(8, 1);
        let c = Container::create(&path, CreateOptions::from(options())).unwrap();
        c.encryption().add_password("pw", "").unwrap();
        c.encryption().lock();
        let other = Rc::new(Container::open(&path, options()).unwrap());
        other.encryption().unlock("pw").unwrap();
        let derived = Rc::new(Cell::new(0));
        let (o, d) = (other.clone(), derived.clone());
        crate::encryption::AFTER_DERIVE.with(|h| {
            *h.borrow_mut() = Some(Box::new(move || {
                d.set(d.get() + 1);
                if d.get() <= rekeys {
                    o.encryption().rekey_with_password("pw", "").unwrap();
                }
            }))
        });
        let result = c.encryption().unlock("pw");
        crate::encryption::AFTER_DERIVE.with(|h| h.borrow_mut().take());
        result.unwrap();
        assert_eq!(derived.get(), (rekeys + 1).min(2), "{rekeys} rekeys: derivations without the lock");
        let key = c.guard().unwrap().key.as_ref().unwrap().id;
        assert_eq!(
            Some(key),
            other.guard().unwrap().key.as_ref().map(|k| k.id),
            "{rekeys} rekeys: not the current key"
        );
    }
}

/// An archive whose files count how often they are opened.
struct CountingSource {
    items: Vec<crate::exchange::ImportItem>,
    opened: std::cell::Cell<usize>,
}

impl crate::exchange::Source for CountingSource {
    fn items(&self) -> &[crate::exchange::ImportItem] {
        &self.items
    }

    fn open(&self, _: usize) -> crate::Result<Box<dyn std::io::Read + '_>> {
        self.opened.set(self.opened.get() + 1);
        Ok(Box::new(std::io::Cursor::new(vec![b'a'; 3])))
    }
}

// A sealed import while the container is locked fails at its first file
// with LOCKED; it reads no file after the first.
#[test]
fn a_sealed_import_while_locked_reads_only_the_first_file() {
    use crate::exchange::ImportItem;
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    c.encryption().add_key(&[1; 32], "").unwrap();
    c.encryption().lock();
    let items = (0..3).map(|k| ImportItem { path: format!("f{k}").into_bytes(), size: Some(3) }).collect();
    let source = CountingSource { items, opened: 0.into() };
    let r = c.import_source(&source, Id::ROOT, crate::ImportOptions::new().sealed(true));
    assert_eq!(r.unwrap_err().code(), Some(Code::Locked));
    assert_eq!(source.opened.get(), 1, "files read");
    assert!(c.children(Id::ROOT).unwrap().is_empty());
}

/// A container in a temporary file with an app table `x_t` holding one row,
/// and a flag that interrupts every statement of its connection while set.
fn interruptible() -> (Container, tempfile::TempDir, std::sync::Arc<std::sync::atomic::AtomicBool>) {
    let dir = tempfile::tempdir().unwrap();
    let c = Container::create(dir.path().join("i.amqhora"), CreateOptions::new()).unwrap();
    c.guard().unwrap().conn.execute_batch("CREATE TABLE x_t (v TEXT); INSERT INTO x_t VALUES ('a');").unwrap();
    let interrupt = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let flag = interrupt.clone();
    c.guard().unwrap().conn.progress_handler(1, Some(move || flag.load(std::sync::atomic::Ordering::SeqCst))).unwrap();
    (c, dir, interrupt)
}

/// A statement of a callback that SQLite interrupts, and an UPDATE answers
/// that by rolling back the whole transaction.
fn interrupted_update(tx: &crate::WriteTx<'_>, interrupt: &std::sync::atomic::AtomicBool) -> crate::Result<usize> {
    // the first statement reads the names of the tables
    tx.execute("SELECT count(*) FROM x_t", []).unwrap();
    interrupt.store(true, std::sync::atomic::Ordering::SeqCst);
    let r = tx.execute("UPDATE x_t SET v = v || 'y'", []);
    interrupt.store(false, std::sync::atomic::Ordering::SeqCst);
    r
}

// When SQLite rolls back the transaction of a group, the group fails at
// once: a later write neither commits on its own nor fails although
// committed.
#[test]
fn a_group_whose_transaction_sqlite_rolled_back_fails_at_once() {
    use std::thread;
    use std::time::Duration;
    let (c, _dir, interrupt) = interruptible();
    let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    let g = c.create_file(Id::ROOT, "g", FileOptions::new()).unwrap();
    // the first write waits as long as it can for its group's commit, so
    // that the third takes the lock after the second, before the first
    c.assume_commits_take(Duration::from_secs(1));
    let (first, interrupted, after) = thread::scope(|s| {
        let (c, interrupt) = (&c, &interrupt);
        let mut second = None;
        let options = VersionOptions::new().media_type("text/plain").transaction(|_| {
            second = Some(s.spawn(move || {
                let mut third = None;
                let options = VersionOptions::new().media_type("text/plain").transaction(|tx| {
                    third = Some(s.spawn(move || c.create_folder(Id::ROOT, "d")));
                    // the third now waits for the lock, and the first does
                    // not yet: it waits up to 10 ms for its group's commit
                    thread::sleep(Duration::from_millis(2));
                    interrupted_update(tx, interrupt).map(drop)
                });
                let interrupted = c.write(g, Content::stream(&b"y"[..]), options);
                (interrupted, third.unwrap())
            }));
            // the second now waits for the lock
            thread::sleep(Duration::from_millis(30));
            Ok(())
        });
        let first = c.write(f, Content::stream(&b"x"[..]), options);
        let (interrupted, third) = second.unwrap().join().unwrap();
        (first, interrupted, third.join().unwrap())
    });
    assert!(interrupted.is_err(), "{interrupted:?}");
    // every write that returned is there, and only those
    assert_eq!(first.is_ok(), c.node(f).unwrap().head.is_some(), "the first write: {first:?}");
    assert_eq!(after.is_ok(), c.node_at("/d").is_ok(), "the write after: {after:?}");
    assert!(after.is_ok(), "{after:?}");
    assert_eq!(c.node(g).unwrap().head, None);
    assert!(c.guard().unwrap().conn.is_autocommit());
}

// After SQLite rolled back the whole transaction, a statement of the
// callback would commit on its own: it is refused.
#[test]
fn no_statement_after_the_transaction_is_gone() {
    let (c, _dir, interrupt) = interruptible();
    let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    let mut after = None;
    let options = VersionOptions::new().media_type("text/plain").transaction(|tx| {
        assert!(interrupted_update(tx, &interrupt).is_err());
        after = Some(tx.execute("INSERT INTO x_t VALUES ('z')", []));
        Ok(())
    });
    let written = c.write(f, Content::stream(&b"x"[..]), options);
    assert!(matches!(after, Some(Err(crate::Error::InvalidArgument(_)))), "{after:?}");
    assert!(written.is_err());
    let z: i64 = c.guard().unwrap().conn.query_row("SELECT count(*) FROM x_t WHERE v = 'z'", [], |r| r.get(0)).unwrap();
    assert_eq!(z, 0, "the statement after the rollback committed alone");
    assert_eq!(c.node(f).unwrap().head, None);
    c.write(f, b"after", VersionOptions::new().media_type("text/plain")).unwrap();
}
