//! Tests that need the crate's internals: failures inside a transaction,
//! damaged values, the connection's settings.

use rusqlite::params;

use crate::{Code, Container, CreateOptions, Id, OpenOptions, VersionOptions};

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
            i.conn.execute("INSERT INTO container_properties (key, value) VALUES ('k', 'v')", [])?;
            Err::<(), _>(crate::error::fail(Code::Corrupt, "after a change"))
        })
        .unwrap_err();
    assert!(err.is(Code::Corrupt));
    assert_eq!(c.maintenance().dump().unwrap(), before);
    assert!(c.guard().conn.is_autocommit(), "a transaction is still open");
}

#[test]
fn damaged_size_does_not_exhaust_memory() {
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "f").unwrap();
    c.write(f, b"x", "text/plain", VersionOptions::new()).unwrap();
    c.guard().conn.execute("UPDATE blobs SET size = 1 << 50", []).unwrap();
    assert!(c.read(f).unwrap_err().is(Code::Corrupt));
}

#[test]
fn a_missing_blob_is_corrupt() {
    let c = Container::create_in_memory(CreateOptions::new()).unwrap();
    let f = c.create_file(Id::ROOT, "f").unwrap();
    c.write(f, b"x", "text/plain", VersionOptions::new()).unwrap();
    let inner = c.guard();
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
    let inner = c.guard();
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
        c.guard().conn.execute_batch(sql).unwrap();
    };
    let key_id = || c.guard().key.as_ref().map(|k| k.id);

    refuse(true);
    assert!(c.encryption().add_password("pw", "").is_err());
    assert_eq!(key_id(), None, "a failed first add_password unlocked");
    refuse(false);
    c.encryption().add_password("pw", "").unwrap();
    let old = key_id().unwrap();
    let f = c.create_file(Id::ROOT, "f").unwrap();
    c.write(f, b"secret", "text/plain", VersionOptions::new().sealed(true)).unwrap();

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
    let f = c.create_file_with(Id::ROOT, "f", crate::NodeOptions::new().sealed_name(true)).unwrap();
    let bad = {
        let inner = c.guard();
        let bad = inner.seal(&crate::encryption::seal_context("nodes.name", &[&f.0]), b"\xff\xfename").unwrap();
        inner.conn.execute("UPDATE nodes SET name = ? WHERE id = ?", params![bad, f]).unwrap();
        bad
    };
    assert!(c.encryption().rekey_with_password("pw2", "").unwrap_err().is(Code::Corrupt));
    let stored: Vec<u8> = c.guard().conn.query_row("SELECT name FROM nodes WHERE id = ?", [f], |r| r.get(0)).unwrap();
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
        let f = c.create_file(Id::ROOT, "f").unwrap();
        let options = VersionOptions::new().sealed(true).comment("note").author("me");
        let v = c.write(f, b"x", "text/plain", options).unwrap();
        let bad = {
            let inner = c.guard();
            let bad = inner.seal(&crate::rows::version_context(column, v), b"\xff\xfe").unwrap();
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
            .conn
            .query_row(&format!("SELECT {column} FROM versions WHERE id = ?"), [v], |r| r.get(0))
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
        let f = c.create_file_with(Id::ROOT, "x", crate::NodeOptions::new().sealed_name(true)).unwrap();
        c.write(f, b"owned", "text/plain", VersionOptions::new()).unwrap();
        {
            let inner = c.guard();
            let sealed = inner.seal(&crate::encryption::name_context(f), bad.as_bytes()).unwrap();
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
    let f = c.create_file(Id::ROOT, "f").unwrap();
    let v = c.write(f, b"x", "text/plain", VersionOptions::new()).unwrap();
    let key = crate::SigningKey::from_bytes(&[5; 32]);
    let sig = c.signatures().sign_version(f, v, &key, "").unwrap();
    let good = c.maintenance().dump().unwrap().signatures[0].payload.clone();
    assert!(good.starts_with(b"{"), "{good:?}");
    assert_eq!(
        c.maintenance().dump().unwrap().to_json()["signatures"][0]["payload"],
        String::from_utf8(good).unwrap().as_str()
    );
    c.guard().conn.execute("UPDATE signatures SET payload = x'7bff7d' WHERE id = ?", [sig]).unwrap();
    let dump = c.maintenance().dump().unwrap();
    assert_eq!(dump.signatures[0].payload, b"{\xff}");
    assert_eq!(dump.to_json()["signatures"][0]["payload"], "{\u{fffd}}");
    // a truncated sequence is one U+FFFD, a surrogate three
    c.guard().conn.execute("UPDATE signatures SET payload = x'e28241eda080' WHERE id = ?", [sig]).unwrap();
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
        c.create_file_with_content(
            Id::ROOT,
            "a.txt",
            b"x",
            media_type,
            crate::NodeOptions::new(),
            VersionOptions::new().comment("first"),
        )
    };
    let before = c.maintenance().dump().unwrap();
    assert!(create("bad").unwrap_err().is(Code::InvalidMediaType));
    assert_eq!(c.maintenance().dump().unwrap(), before, "the failed write checks left changes");
    c.guard()
        .conn
        .execute_batch("CREATE TEMP TRIGGER fail BEFORE INSERT ON main.versions BEGIN SELECT RAISE(ABORT, 'boom'); END")
        .unwrap();
    assert!(create("text/plain").is_err());
    assert_eq!(c.maintenance().dump().unwrap(), before, "the injected failure left changes");
    c.guard().conn.execute_batch("DROP TRIGGER temp.fail").unwrap();
    let f = create("text/plain").unwrap();
    let v = c.version(c.node(f).unwrap().head.unwrap()).unwrap();
    assert_eq!((v.label.as_str(), v.comment.as_deref()), ("1", Some("first")));
    assert_eq!(c.read(f).unwrap().unwrap(), b"x");
}
