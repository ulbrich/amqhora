//! Field encryption: keys, sealed values, sealing what is stored and a new
//! data key.

mod common;

use std::collections::HashMap;

use amqhora::testing::OpenOptionsExt;
use amqhora::{
    Archive, CheckOptions, Code, Container, Content, CreateOptions, Error, FileOptions, Id, ImportOptions, NodeOptions,
    OpenOptions, ReadOptions, SigningKey, VersionOptions,
};
use common::*;

fn sealed_name() -> NodeOptions {
    NodeOptions::new().sealed_name(true)
}

fn sealed() -> VersionOptions<'static> {
    VersionOptions::new().sealing(amqhora::Sealing::Sealed)
}

#[test]
fn sealed_round_trip() {
    let t = temp_path("x.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap(); // the real Argon2id cost, once
    assert_eq!(code(c.create_folder_with(Id::ROOT, "Secret", sealed_name())), Code::NotEncrypted);
    c.encryption().add_password("correct horse", "main").unwrap();
    let app_key = [7u8; 32];
    c.encryption().add_key(&app_key, "keychain").unwrap();
    let folder = c.create_folder_with(Id::ROOT, "secret-folder", sealed_name()).unwrap();
    let file = c.create_file(folder, "plan.txt", FileOptions::new().sealed_name(true)).unwrap();
    c.previews().set(file, &png("thumb"), 64).unwrap();
    let v = c
        .write(
            file,
            b"TOP SECRET CONTENT",
            sealed().comment("hush comment").author("Agent Smith").media_type("text/plain"),
        )
        .unwrap();
    assert_eq!(c.path_of(file).unwrap(), "secret-folder/plan.txt");
    assert_eq!(c.node_at("secret-folder/plan.txt").unwrap().id, file);
    c.close().unwrap();

    let raw = std::fs::read(&t.path).unwrap();
    for secret in ["TOP SECRET CONTENT", "secret-folder", "plan.txt", "hush comment", "Agent Smith", "thumb"] {
        assert!(!contains(&raw, secret.as_bytes()), "the file contains {secret:?} in clear");
    }

    let c = open(&t.path).unwrap();
    assert!(!c.encryption().is_unlocked(), "unlocked after opening");
    let n = c.node(file).unwrap();
    assert!(n.name.is_none() && n.name_sealed, "locked node {n:?}");
    assert_eq!(code(c.read(file)), Code::Locked);
    assert_eq!(code(c.path_of(file)), Code::Locked);
    assert_eq!(code(c.node_at("secret-folder")), Code::Locked);
    assert_eq!(code(c.previews().all(file)), Code::Locked);
    assert_eq!(code(c.encryption().unlock("wrong")), Code::WrongKey);
    c.encryption().unlock_with_key(&app_key).unwrap();
    c.encryption().lock();
    c.encryption().unlock("correct horse").unwrap();
    assert_eq!(c.read(file).unwrap().unwrap(), b"TOP SECRET CONTENT");
    let version = c.version(v).unwrap();
    assert!(version.sealed);
    assert_eq!(version.comment.as_deref(), Some("hush comment"));
    assert_eq!(version.created_by.as_deref(), Some("Agent Smith"));
    let previews = c.previews().all(file).unwrap();
    assert!(previews.len() == 1 && previews[0].sealed && previews[0].image == png("thumb"), "{previews:?}");
    let keys = c.encryption().keys().unwrap();
    assert_eq!(keys.len(), 2);
    assert_eq!((keys[0].kdf.as_str(), keys[1].kdf.as_str()), ("argon2id", "raw"));
    assert_eq!(keys[0].key_id, keys[1].key_id);
    assert_eq!(keys[0].label.as_deref(), Some("main"));
}

#[test]
fn keys_and_their_checks() {
    let c = Container::create_in_memory(cheap(4)).unwrap();
    assert_eq!(code(c.encryption().unlock("pw")), Code::NotEncrypted);
    assert_eq!(code(c.encryption().add_password("", "")), Code::InvalidKey);
    assert_eq!(code(c.encryption().add_password(&"x".repeat(1025), "")), Code::InvalidKey);
    assert_eq!(code(c.encryption().add_key(&[0; 31], "")), Code::InvalidKey);
    assert_eq!(code(c.encryption().add_password("pw", &"x".repeat(1025))), Code::InvalidText);
    let first = c.encryption().add_password(&"x".repeat(1024), &"x".repeat(1024)).unwrap();
    assert!(c.encryption().is_unlocked());
    assert_eq!(code(c.encryption().remove_key(first)), Code::LastKey);
    assert_eq!(code(c.encryption().remove_key(Id::ROOT)), Code::NotFound);
    c.encryption().lock();
    assert_eq!(code(c.encryption().add_key(&[1; 32], "")), Code::Locked);
    assert_eq!(code(c.encryption().remove_key(first)), Code::Locked);
    assert_eq!(code(c.encryption().unlock("")), Code::WrongKey);
    assert_eq!(code(c.encryption().unlock_with_key(&[1; 32])), Code::WrongKey);
    c.encryption().unlock(&"x".repeat(1024)).unwrap();
    let second = c.encryption().add_key(&[1; 32], "").unwrap();
    assert_eq!(c.encryption().keys().unwrap().iter().find(|k| k.id == second).unwrap().label, None);
    c.encryption().remove_key(first).unwrap();
    c.encryption().lock();
    assert_eq!(code(c.encryption().unlock(&"x".repeat(1024))), Code::WrongKey);
    c.encryption().unlock_with_key(&[1; 32]).unwrap();
}

// Sealed values are bound to their place: moved or changed, they do not open.
#[test]
fn sealed_values_are_bound() {
    let t = temp_path("x.amqhora");
    let c = Container::create(&t.path, cheap(4 << 20)).unwrap();
    c.encryption().add_password("pw", "").unwrap();
    let a = c.create_file(Id::ROOT, "a", FileOptions::new().sealed_name(true)).unwrap();
    let b = c.create_file(Id::ROOT, "b", FileOptions::new().sealed_name(true)).unwrap();
    c.write(a, b"content", sealed().media_type("text/plain")).unwrap();
    c.close().unwrap();
    let unlocked = || {
        let c = open_cheap(&t.path);
        c.encryption().unlock("pw").unwrap();
        c
    };
    // always a different last byte: with a random key and nonce it is 0x00 about once in 256 runs
    raw_sql(
        &t.path,
        "UPDATE blob_chunks SET data = CAST(substr(data, 1, length(data) - 1) || \
         CASE WHEN substr(data, -1) = x'00' THEN x'01' ELSE x'00' END AS BLOB)",
    );
    assert_eq!(code(unlocked().read(a)), Code::Corrupt);
    raw_sql(
        &t.path,
        &format!(
            "UPDATE nodes SET name = (SELECT name FROM nodes WHERE id = x'{}') WHERE id = x'{}'",
            b.hex(),
            a.hex()
        ),
    );
    assert_eq!(code(unlocked().node(a)), Code::Corrupt);
}

#[test]
fn untrusted_key_parameters() {
    let t = temp_path("x.amqhora");
    let c = Container::create(&t.path, cheap(4 << 20)).unwrap();
    c.encryption().add_password("pw", "").unwrap();
    c.close().unwrap();
    raw_sql(&t.path, "UPDATE encryption_keys SET kdf_params = json_set(kdf_params, '$.memory_kib', 4194304)");
    assert_eq!(code(open(&t.path).unwrap().encryption().unlock("pw")), Code::Corrupt, "4 GiB of memory");
}

// kdf_params is read strictly: the keys exactly as written (salt, memory_kib,
// passes, lanes), the salt only hex digits, the numbers integers. Anything
// else is damage (CORRUPT), not a wrong password.
#[test]
fn strict_key_parameters() {
    let salt = r#""00112233445566778899aabbccddeeff""#;
    let with = |s: &str, m: &str, p: &str, l: &str| format!(r#"{{"salt":{s},{m}:8,{p}:1,{l}:1}}"#);
    let normal = |m: &str| with(salt, m, r#""passes""#, r#""lanes""#);
    let mk = r#""memory_kib""#;
    for (name, params, want) in [
        ("as written", normal(mk), "WRONG_KEY"),
        ("upper-case hex", with(r#""00112233445566778899AABBCCDDEEFF""#, mk, r#""passes""#, r#""lanes""#), "WRONG_KEY"),
        ("SALT", normal(mk).replace(r#""salt""#, r#""SALT""#), "CORRUPT"),
        ("Memory_KiB", normal(r#""Memory_KiB""#), "CORRUPT"),
        ("Passes", with(salt, mk, r#""Passes""#, r#""lanes""#), "CORRUPT"),
        ("LANES", with(salt, mk, r#""passes""#, r#""LANES""#), "CORRUPT"),
        (
            "a salt with a sign",
            with(r#""+0112233445566778899aabbccddeeff""#, mk, r#""passes""#, r#""lanes""#),
            "CORRUPT",
        ),
        (
            "a salt with a space",
            with(r#"" 0112233445566778899aabbccddeeff""#, mk, r#""passes""#, r#""lanes""#),
            "CORRUPT",
        ),
        ("a short salt", with(r#""00112233445566778899aabbccddee""#, mk, r#""passes""#, r#""lanes""#), "CORRUPT"),
        ("an odd salt", with(r#""00112233445566778899aabbccddeeff0""#, mk, r#""passes""#, r#""lanes""#), "CORRUPT"),
        ("a salt as a number", with("1", mk, r#""passes""#, r#""lanes""#), "CORRUPT"),
        ("memory as text", normal(mk).replace(":8,", r#":"8","#), "CORRUPT"),
        ("memory as a fraction", normal(mk).replace(":8,", ":8.0,"), "CORRUPT"),
        ("no lanes", format!(r#"{{"salt":{salt},"memory_kib":8,"passes":1}}"#), "CORRUPT"),
        ("not an object", "[1]".to_owned(), "CORRUPT"),
    ] {
        let t = temp_path("x.amqhora");
        let c = Container::create(&t.path, cheap(4 << 20)).unwrap();
        c.encryption().add_password("pw", "").unwrap();
        c.close().unwrap();
        raw_sql(&t.path, &format!("UPDATE encryption_keys SET kdf_params = '{params}'"));
        // readable parameters with another salt: the password unlocks nothing
        assert_eq!(code(open(&t.path).unwrap().encryption().unlock("pw")).as_str(), want, "{name}: {params}");
    }
}

#[test]
fn sealing_removes_plain_text_from_the_file() {
    let t = temp_path("c.amqhora");
    let c = Container::create(&t.path, cheap(4)).unwrap();
    let folder = c.create_folder(Id::ROOT, "Plain folder").unwrap();
    let f = c.create_file(folder, "plain-name.txt", FileOptions::new()).unwrap();
    c.write(f, b"PLAIN CONTENT", VersionOptions::new().media_type("text/plain").comment("plain comment")).unwrap();
    assert_eq!(code(c.encryption().seal(folder)), Code::NotEncrypted);
    c.encryption().add_password("pw", "").unwrap();
    let before = c.node(f).unwrap().change_count;
    c.encryption().seal(folder).unwrap();
    let n = c.node(f).unwrap();
    assert!(n.name_sealed, "the name is not sealed");
    assert_eq!(n.change_count, before + 1, "sealing counts one change");
    assert!(!c.root().unwrap().name_sealed, "the root's name");
    assert_eq!(c.read(f).unwrap().unwrap(), b"PLAIN CONTENT");
    let v = c.versions(f).unwrap();
    assert!(v.len() == 1 && v[0].comment.as_deref() == Some("plain comment") && v[0].sealed, "{v:?}");
    // sealing again changes nothing
    let dump = c.maintenance().dump().unwrap();
    c.encryption().seal(folder).unwrap();
    assert_eq!(c.maintenance().dump().unwrap(), dump);
    c.close().unwrap();
    let raw = std::fs::read(&t.path).unwrap();
    for secret in ["PLAIN CONTENT", "Plain folder", "plain-name", "plain comment"] {
        assert!(!contains(&raw, secret.as_bytes()), "the file still contains {secret:?}");
    }
    let c = open_cheap(&t.path);
    c.encryption().unlock("pw").unwrap();
    assert_eq!(c.path_of(f).unwrap(), "Plain folder/plain-name.txt");
}

#[test]
fn a_signed_plain_version_blocks_sealing() {
    let c = Container::create_in_memory(cheap(4)).unwrap();
    c.encryption().add_password("pw", "").unwrap();
    let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    let v = c.write(f, b"plain", VersionOptions::new().media_type("text/plain")).unwrap();
    c.signatures().sign_version(f, v, &SigningKey::from_bytes(&[1; 32]), "").unwrap();
    assert_eq!(code(c.encryption().seal(Id::ROOT)), Code::Signed);
    // a signed sealed version blocks a new data key
    let g = c.create_file(Id::ROOT, "g", FileOptions::new()).unwrap();
    let w = c.write(g, b"sealed", sealed().media_type("text/plain")).unwrap();
    c.encryption().rekey_with_password("pw2", "").unwrap();
    c.signatures().sign_version(g, w, &SigningKey::from_bytes(&[1; 32]), "").unwrap();
    assert_eq!(code(c.encryption().rekey_with_password("pw3", "")), Code::Signed);
}

#[test]
fn new_data_key_locks_out_old_secrets() {
    let c = Container::create_in_memory(cheap(4)).unwrap();
    c.encryption().add_password("old", "").unwrap();
    c.encryption().add_key(&[0; 32], "").unwrap();
    let f = c.create_file(Id::ROOT, "s", FileOptions::new().sealed_name(true)).unwrap();
    c.write(f, b"secret", sealed().comment("c").media_type("text/plain")).unwrap();
    c.previews().set(f, &png("p"), 32).unwrap();
    c.encryption().rekey_with_password("new", "fresh").unwrap();
    let keys = c.encryption().keys().unwrap();
    assert!(keys.len() == 1 && keys[0].label.as_deref() == Some("fresh"), "{keys:?}");
    assert_eq!(c.read(f).unwrap().unwrap(), b"secret");
    c.encryption().lock();
    assert_eq!(code(c.encryption().unlock("old")), Code::WrongKey);
    assert_eq!(code(c.encryption().unlock_with_key(&[0; 32])), Code::WrongKey);
    c.encryption().unlock("new").unwrap();
    assert_eq!(c.path_of(f).unwrap(), "s");
    assert_eq!(c.read(f).unwrap().unwrap(), b"secret");
    assert_eq!(c.versions(f).unwrap()[0].comment.as_deref(), Some("c"));
    assert_eq!(c.previews().all(f).unwrap()[0].image, png("p"));
    assert_eq!(c.maintenance().dump().unwrap().blobs.len(), 1, "the old sealed content stays");
    assert_eq!(c.maintenance().check(CheckOptions::new().content(true)).unwrap(), []);
}

#[test]
fn copy_of_read_only_file() {
    let c = Container::create_in_memory(cheap(4)).unwrap();
    let f = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    c.write(f, b"one", VersionOptions::new().media_type("text/plain")).unwrap();
    c.write(f, b"two", VersionOptions::new().media_type("text/plain").comment("second")).unwrap();
    c.set_writable(f, false).unwrap();
    let cp = c.copy_as(f, Id::ROOT, "b.txt").unwrap();
    let n = c.node(cp).unwrap();
    assert!(n.name_or_empty() == "b.txt" && !n.is_writable, "copy {n:?}");
    let versions = c.versions(cp).unwrap();
    assert!(
        versions.len() == 1 && versions[0].label == "1" && versions[0].comment.as_deref().unwrap_or("").is_empty(),
        "versions {versions:?}"
    );
    assert_eq!(c.read(cp).unwrap().unwrap(), b"two");
    assert_eq!(code(c.copy(f, Id::ROOT)), Code::NameTaken);
}

// Only what a copy copies counts for NESTED_TOO_DEEP: soft-deleted
// descendants stay behind.
#[test]
fn copy_height_ignores_trash() {
    let c = Container::create_in_memory(cheap(4)).unwrap();
    let x = c.create_folder(Id::ROOT, "x").unwrap();
    let y = c.create_folder(Id::ROOT, "y").unwrap();
    let mut parent = x;
    let mut first = None;
    for _ in 0..254 {
        // depths 2..255
        let id = c.create_folder(parent, "d").unwrap();
        first.get_or_insert(id);
        parent = id;
    }
    c.trash().delete(first.unwrap()).unwrap();
    c.copy(x, y).unwrap();
}

#[test]
fn sealed_stream_round_trip() {
    let c = Container::create_in_memory(cheap(4)).unwrap();
    c.encryption().add_password("pw", "").unwrap();
    let f = c.create_file(Id::ROOT, "s", FileOptions::new()).unwrap();
    c.write(f, Content::stream(&b"STAGED SECRET"[..]), sealed().media_type("text/plain")).unwrap();
    assert_eq!(c.read(f).unwrap().unwrap(), b"STAGED SECRET");
    let empty = c.create_file(Id::ROOT, "empty", FileOptions::new()).unwrap();
    assert!(c.open_reader(empty, ReadOptions::new().range(0, 1)).is_err(), "an end past an empty file reads");
}

// Error messages name nodes by ID, never by name: a name may be sealed.
#[test]
fn errors_do_not_show_names() {
    let c = Container::create_in_memory(cheap(4)).unwrap();
    c.encryption().add_password("pw", "").unwrap();
    const SECRET: &str = "TOPSECRET";
    let f = c.create_file(Id::ROOT, &format!("{SECRET}.txt"), FileOptions::new().sealed_name(true)).unwrap();
    let d = c.create_folder_with(Id::ROOT, &format!("{SECRET}-dir"), sealed_name()).unwrap();
    let g = c.create_file(d, &format!("{SECRET}.txt"), FileOptions::new().sealed_name(true)).unwrap();
    let h = c.create_file(Id::ROOT, &format!("{SECRET}-other"), FileOptions::new().sealed_name(true)).unwrap();
    let v = c.write(g, b"x", VersionOptions::new().media_type("text/plain")).unwrap();
    let mut errs: HashMap<&str, amqhora::Error> = HashMap::new();
    let mut add = |what, r: amqhora::Result<()>| {
        errs.insert(what, r.expect_err(what));
    };
    add(
        "create taken",
        c.create_file(Id::ROOT, &format!("{SECRET}.txt"), FileOptions::new().sealed_name(true)).map(drop),
    );
    add("create in file", c.create_folder(f, "y").map(drop));
    add("create invalid", c.create_file(Id::ROOT, &format!("{SECRET}/x"), FileOptions::new()).map(drop));
    add("rename taken", c.rename(h, &format!("{SECRET}.txt")));
    add("rename invalid", c.rename(h, &format!("{SECRET}/x")));
    add("move taken", c.move_node(g, Id::ROOT));
    add("move into file", c.move_node(g, f));
    add("copy taken", c.copy(g, Id::ROOT).map(drop));
    add("copy into file", c.copy(g, f).map(drop));
    add("node at", c.node_at(&format!("{SECRET}-missing")).map(drop));
    add("flags of folder", c.set_writable(d, false));
    add("keep copies of folder", c.set_keep_copies(d, Some(1)));
    add("read folder", c.read(d).map(drop));
    add("version of other", c.read_version(f, v).map(drop));
    c.set_writable(f, false).unwrap();
    add("write read-only", c.write(f, b"x", sealed().media_type("text/plain")).map(drop));
    c.trash().delete(h).unwrap();
    c.create_file(Id::ROOT, &format!("{SECRET}-other"), FileOptions::new()).unwrap();
    add("restore taken", c.trash().restore(h));
    for (what, e) in errs {
        assert!(!e.to_string().contains(SECRET), "{what}: the name in the message: {e}");
    }
}

// Sealing or rekeying content whose stored chunks no longer match the blob's
// hash fails with CORRUPT and changes nothing: it must not store the damaged
// content under a fresh, valid hash.
#[test]
fn resealing_damaged_content_is_corrupt() {
    {
        let t = temp_path("c.amqhora");
        let c = Container::create(&t.path, cheap(4)).unwrap();
        let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        c.write(f, b"good content", VersionOptions::new().media_type("text/plain")).unwrap();
        c.encryption().add_password("pw", "").unwrap();
        c.close().unwrap();
        raw_sql(&t.path, "UPDATE blob_chunks SET data = CAST('EVL!' AS BLOB) WHERE seq = 1");
        let c = open_cheap(&t.path);
        c.encryption().unlock("pw").unwrap();
        let before = db_snapshot(&t.path);
        assert_eq!(code(c.encryption().seal(f)), Code::Corrupt, "plain content changed, then sealed");
        assert_eq!(db_snapshot(&t.path), before, "the failed seal changed the file");
    }
    for (name, damage) in [
        ("a middle chunk", "DELETE FROM blob_chunks WHERE seq = 1; UPDATE blobs SET size = 11"),
        ("the last chunk", "DELETE FROM blob_chunks WHERE seq = 3; UPDATE blobs SET size = 12"),
        ("a true chunk size", "UPDATE blob_chunks SET size = 3 WHERE seq = 0"),
    ] {
        let t = temp_path("c.amqhora");
        let c = Container::create(&t.path, cheap(4)).unwrap();
        c.encryption().add_password("pw", "").unwrap();
        let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        c.write(f, b"pay 1000 to bob", sealed().media_type("text/plain")).unwrap();
        c.close().unwrap();
        raw_sql(&t.path, damage);
        let c = open_cheap(&t.path);
        c.encryption().unlock("pw").unwrap();
        let before = db_snapshot(&t.path);
        assert_eq!(code(c.encryption().rekey_with_password("pw2", "")), Code::Corrupt, "sealed content without {name}");
        assert_eq!(db_snapshot(&t.path), before, "the failed rekey changed the file");
        c.encryption().lock();
        c.encryption().unlock("pw").unwrap();
    }
}

// A leading U+FEFF is part of a text like any other character: names, sealed
// names, comments, signed payloads and property values keep it.
#[test]
fn leading_byte_order_mark_is_kept() {
    const BOM: &str = "\u{feff}";
    let t = temp_path("c.amqhora");
    let c = Container::create(&t.path, cheap(4)).unwrap();
    let marked = c.create_file(Id::ROOT, &format!("{BOM}plain"), FileOptions::new()).unwrap();
    let plain = c.create_file(Id::ROOT, "plain", FileOptions::new()).unwrap();
    for (name, id) in [(format!("{BOM}plain"), marked), ("plain".to_owned(), plain)] {
        let got = c.node_at(&name).unwrap();
        assert!(got.id == id && got.name_or_empty() == name, "node at {name:?}: {got:?}");
    }
    assert_eq!(c.children(Id::ROOT).unwrap().len(), 2);
    c.properties().set(&format!("{BOM}key"), &format!("{BOM}value")).unwrap();
    assert_eq!(c.properties().get(&format!("{BOM}key")).unwrap(), Some(format!("{BOM}value")));

    let v = c
        .write(
            marked,
            format!("{BOM}content").as_bytes(),
            VersionOptions::new().media_type("text/plain").comment(format!("{BOM}comment")),
        )
        .unwrap();
    let sid =
        c.signatures().sign_version(marked, v, &SigningKey::from_bytes(&[0; 32]), &format!("{BOM}signer")).unwrap();
    assert_eq!(c.signatures().verify(sid).unwrap(), amqhora::SignatureStatus::Valid);
    let signature = &c.signatures().all().unwrap()[0];
    let payload = String::from_utf8(signature.payload.clone()).unwrap();
    assert!(payload.contains(&format!(r#""comment":"{BOM}comment""#)), "{payload}");
    assert_eq!(signature.signer.as_deref(), Some(&*format!("{BOM}signer")));
    assert_eq!(c.versions(marked).unwrap()[0].comment.as_deref(), Some(&*format!("{BOM}comment")));

    for format in [Archive::Zip, Archive::Sqlar] {
        let out = tempfile::tempdir().unwrap();
        let out = out.path().join("out");
        c.export(&out, format, Id::ROOT).unwrap();
        let folder = c.create_folder(Id::ROOT, &format!("in-{format}")).unwrap();
        c.import(&out, format, folder, ImportOptions::new()).unwrap();
        let back = c.node_at(&format!("in-{format}/{BOM}plain")).unwrap();
        assert_eq!(c.read(back.id).unwrap().unwrap(), format!("{BOM}content").as_bytes(), "{format}");
    }

    c.encryption().add_password("pw", "").unwrap();
    let secret = c.create_file(Id::ROOT, &format!("{BOM}secret"), FileOptions::new().sealed_name(true)).unwrap();
    c.create_file(Id::ROOT, "secret", FileOptions::new().sealed_name(true)).unwrap();
    c.encryption().rekey_with_password("pw2", "").unwrap();
    c.close().unwrap();
    let c = open_cheap(&t.path);
    c.encryption().unlock("pw2").unwrap();
    let got = c.node_at(&format!("{BOM}secret")).unwrap();
    assert!(got.id == secret && got.name_or_empty() == format!("{BOM}secret"), "sealed name after rekey: {got:?}");
    assert_eq!(c.signatures().verify(sid).unwrap(), amqhora::SignatureStatus::Valid, "verify after reopening");
    assert_eq!(c.maintenance().check(CheckOptions::new().content(true)).unwrap(), []);
}

// Sealing a plain version whose comment or author is already a BLOB opens
// that value first: one that does not open is damage (CORRUPT), and the
// failed seal changes nothing.
#[test]
fn sealing_a_plain_version_with_a_damaged_sealed_text_is_corrupt() {
    for column in ["comment", "created_by"] {
        let t = temp_path("c.amqhora");
        let c = Container::create(&t.path, cheap(4)).unwrap();
        let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        c.write(f, b"plain content", VersionOptions::new().media_type("text/plain")).unwrap();
        c.encryption().add_password("pw", "").unwrap();
        c.close().unwrap();
        raw_sql(
            &t.path,
            &format!(
                "UPDATE versions SET {column} = \
                 x'00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899'"
            ),
        );
        let c = open_cheap(&t.path);
        c.encryption().unlock("pw").unwrap();
        let before = db_snapshot(&t.path);
        assert_eq!(code(c.encryption().seal(f)), Code::Corrupt, "{column}");
        assert_eq!(db_snapshot(&t.path), before, "{column}: the failed seal changed the file");
    }
}

// A plain comment or author that is not UTF-8 is damage (decision F7):
// sealing it is CORRUPT and writes nothing, also not the content or name.
#[test]
fn sealing_a_plain_text_that_is_not_utf8_is_corrupt() {
    for column in ["comment", "created_by"] {
        let t = temp_path("c.amqhora");
        let c = Container::create(&t.path, cheap(4)).unwrap();
        let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        let v = c.write(f, b"plain content", VersionOptions::new().media_type("text/plain").comment("ok")).unwrap();
        c.encryption().add_password("pw", "").unwrap();
        c.close().unwrap();
        // versions are immutable: a second one holds the damaged text
        raw_sql(
            &t.path,
            &format!(
                "INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, created_at, {column}) \
                 SELECT x'7f000000000000000000000000000002', node_id, id, '2', blob_hash, media_type, created_at, \
                 CAST(x'41ff42' AS TEXT) FROM versions WHERE id = x'{}'; \
                 UPDATE nodes SET head_version_id = x'7f000000000000000000000000000002' WHERE id = x'{}'",
                v.hex(),
                f.hex()
            ),
        );
        let c = open_cheap(&t.path);
        c.encryption().unlock("pw").unwrap();
        let before = db_snapshot(&t.path);
        assert_eq!(code(c.encryption().seal(f)), Code::Corrupt, "{column}");
        assert_eq!(code(c.encryption().seal(Id::ROOT)), Code::Corrupt, "{column}");
        assert_eq!(db_snapshot(&t.path), before, "{column}: the failed seal changed the file");
    }
}

// A rekey checks every sealed blob before it seals names and texts again:
// with a sealed name that does not open and compressed sealed content, it
// fails with UNSUPPORTED_VERSION (the blob check) and changes nothing.
#[test]
fn rekey_checks_blobs_before_names() {
    let t = temp_path("c.amqhora");
    let c = Container::create(&t.path, cheap(4)).unwrap();
    c.encryption().add_password("pw", "").unwrap();
    let a = c.create_file(Id::ROOT, "a", FileOptions::new().sealed_name(true)).unwrap();
    let b = c.create_file(Id::ROOT, "b", FileOptions::new().sealed_name(true)).unwrap();
    c.write(b, b"sealed content", sealed().media_type("text/plain")).unwrap();
    c.close().unwrap();
    // a's name sealed for b does not open as a's
    raw_sql(
        &t.path,
        &format!(
            "UPDATE nodes SET name = (SELECT name FROM nodes WHERE id = x'{}') WHERE id = x'{}'",
            b.hex(),
            a.hex()
        ),
    );
    raw_sql(&t.path, "UPDATE blobs SET compression = 'deflate' WHERE encryption IS NOT NULL");
    let c = open_cheap(&t.path);
    c.encryption().unlock("pw").unwrap();
    let before = db_snapshot(&t.path);
    assert_eq!(code(c.encryption().rekey_with_password("pw2", "")), Code::UnsupportedVersion);
    assert_eq!(db_snapshot(&t.path), before, "the failed rekey changed the file");
}

// Opening a container never unlocks it, also with the options of a test.
#[test]
fn opening_leaves_the_container_locked() {
    let t = temp_path("c.amqhora");
    let c = Container::create(&t.path, cheap(4)).unwrap();
    c.encryption().add_password("pw", "").unwrap();
    assert!(c.encryption().is_unlocked());
    c.close().unwrap();
    let c = Container::open(&t.path, OpenOptions::new().argon2(8, 1)).unwrap();
    assert!(!c.encryption().is_unlocked());
}

// The Argon2id cost of new passwords stays within what every reader accepts
// (rule R10, decision D6): anything else is refused when a container is
// created or opened.
#[test]
fn argon2_options_within_reader_limits() {
    let t = temp_path("a.amqhora");
    create_closed(&t.path);
    for (memory_kib, passes, ok) in
        [(8, 1, true), (1 << 20, 16, true), (7, 1, false), ((1 << 20) + 1, 1, false), (8, 0, false), (8, 17, false)]
    {
        let options = OpenOptions::new().argon2(memory_kib, passes);
        let created = Container::create_in_memory(CreateOptions::from(options.clone()));
        let opened = Container::open(&t.path, options);
        for (what, r) in [("create", created.map(drop)), ("open", opened.map(drop))] {
            assert_eq!(r.is_ok(), ok, "{what} with {memory_kib} KiB, {passes} passes");
            assert!(ok || matches!(r, Err(Error::InvalidArgument(_))), "{what}: {r:?}");
        }
    }
}

// JSON allows escapes of lone surrogates; in a member a reader ignores they
// do not make `kdf_params` invalid (decision D8).
#[test]
fn kdf_params_with_a_lone_surrogate_elsewhere() {
    let t = temp_path("s.amqhora");
    let c = Container::create(&t.path, cheap(4 << 20)).unwrap();
    c.encryption().add_password("pw", "").unwrap();
    c.close().unwrap();
    let db = rusqlite::Connection::open(&t.path).unwrap();
    let params: String = db.query_row("SELECT kdf_params FROM encryption_keys", [], |r| r.get(0)).unwrap();
    let params = params.replacen('{', r#"{"note":"\ud800","\udc00":["\ud83d"],"#, 1);
    db.execute("UPDATE encryption_keys SET kdf_params = ?", [&params]).unwrap();
    drop(db);
    open(&t.path).unwrap().encryption().unlock("pw").unwrap();
    // in a member a reader uses, it is no salt
    let db = rusqlite::Connection::open(&t.path).unwrap();
    db.execute("UPDATE encryption_keys SET kdf_params = ?", [params.replacen(r#""salt":""#, r#""salt":"\ud800"#, 1)])
        .unwrap();
    drop(db);
    assert_eq!(code(open(&t.path).unwrap().encryption().unlock("pw")), Code::Corrupt);
}

// An ignored member of `kdf_params` may be nested as deeply as SQLite's
// json_valid allows, 1,000 levels with the object itself (decision F6).
#[test]
fn kdf_params_nested_as_deeply_as_sqlite_allows() {
    let t = temp_path("n.amqhora");
    let c = Container::create(&t.path, cheap(4 << 20)).unwrap();
    c.encryption().add_password("pw", "").unwrap();
    c.close().unwrap();
    let db = rusqlite::Connection::open(&t.path).unwrap();
    let params: String = db.query_row("SELECT kdf_params FROM encryption_keys", [], |r| r.get(0)).unwrap();
    let nested = format!("{}1{}", "[".repeat(999), "]".repeat(999));
    db.execute("UPDATE encryption_keys SET kdf_params = ?", [params.replacen('{', &format!(r#"{{"x":{nested},"#), 1)])
        .unwrap();
    // one level more is not JSON to SQLite
    let deeper = params.replacen('{', &format!(r#"{{"x":[{nested}],"#), 1);
    assert!(db.execute("UPDATE encryption_keys SET kdf_params = ?", [deeper]).is_err());
    drop(db);
    open(&t.path).unwrap().encryption().unlock("pw").unwrap();
}

/// Records, for every draw, whether another connection could start a write
/// then: the salt of a password is drawn just before Argon2id runs.
struct LockProbe {
    path: std::path::PathBuf,
    free: std::sync::Mutex<Vec<bool>>,
}

impl amqhora::RandomSource for LockProbe {
    fn fill(&self, buf: &mut [u8]) -> std::io::Result<()> {
        let db = rusqlite::Connection::open(&self.path).unwrap();
        let free = db.execute_batch("BEGIN IMMEDIATE; ROLLBACK").is_ok();
        self.free.lock().unwrap().push(free);
        amqhora::OsRandom.fill(buf)
    }
}

// Argon2id runs before the write lock: the data key, its key ID and the salt
// are drawn without it; the nonce of the wrapping inside, where the data key
// to wrap is read; rekey then reseals inside.
#[test]
fn argon2id_runs_outside_the_write_lock() {
    let t = temp_path("x.amqhora");
    let probe = std::sync::Arc::new(LockProbe { path: t.path.clone(), free: Default::default() });
    let c = Container::create(&t.path, CreateOptions::from(cheap_open().random(probe.clone()))).unwrap();
    let drawn = || std::mem::take(&mut *probe.free.lock().unwrap());
    c.encryption().add_password("first", "").unwrap();
    assert_eq!(drawn(), [true, true, true, false], "data key, key ID, salt, nonce");
    c.encryption().add_password("second", "").unwrap();
    assert_eq!(drawn(), [true, false], "salt, nonce");
    let f = c.create_file(Id::ROOT, "s", FileOptions::new().sealed_name(true)).unwrap();
    drawn();
    c.encryption().rekey_with_password("third", "").unwrap();
    let d = drawn();
    assert_eq!(d[..3], [true; 3], "data key, key ID, salt");
    assert!(d.len() > 4 && d[3..].iter().all(|free| !free), "the nonce, resealing the name: {d:?}");
    // a failing check draws nothing, before the lock or in it
    assert_eq!(code(c.encryption().add_password("", "")), Code::InvalidKey);
    assert_eq!(code(c.encryption().rekey_with_password("x", &"l".repeat(1025))), Code::InvalidText);
    c.encryption().lock();
    assert_eq!(code(c.encryption().add_password("fourth", "")), Code::Locked);
    assert_eq!(code(c.encryption().rekey_with_password("fourth", "")), Code::Locked);
    assert!(drawn().is_empty());
    c.encryption().unlock("third").unwrap();
    assert_eq!(c.path_of(f).unwrap(), "s");
}

#[test]
fn a_key_another_connection_replaced_is_locked() {
    let t = temp_path("x.amqhora");
    let a = Container::create(&t.path, CreateOptions::from(cheap_open())).unwrap();
    a.encryption().add_password("old", "").unwrap();
    let f = a.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    let hidden = a.create_folder_with(Id::ROOT, "hidden", sealed_name()).unwrap();
    let b = open_cheap(&t.path);
    b.encryption().unlock("old").unwrap();
    b.encryption().rekey_with_password("new", "").unwrap();
    assert!(!a.encryption().is_unlocked(), "is_unlocked does not see the stale key");
    let n = a.node(hidden).unwrap();
    assert!(n.name.is_none() && n.name_sealed, "{n:?}");
    assert!(!a.encryption().is_unlocked(), "the stale key is still held");
    a.encryption().unlock("new").unwrap();
    b.encryption().rekey_with_password("newer", "").unwrap();
    let before = db_snapshot(&t.path);
    assert_eq!(code(a.write(f, b"secret", sealed().media_type("text/plain"))), Code::Locked);
    assert_eq!(db_snapshot(&t.path), before, "a failed write changed the file");
    assert!(!a.encryption().is_unlocked(), "the stale key is still held");
    assert_eq!(code(a.create_folder_with(Id::ROOT, "s", sealed_name())), Code::Locked);
    a.encryption().unlock("newer").unwrap();
    a.write(f, b"secret", sealed().media_type("text/plain")).unwrap();
    drop(a);
    let c = open_cheap(&t.path);
    c.encryption().unlock("newer").unwrap();
    assert_eq!(c.read(f).unwrap().unwrap(), b"secret");
}

#[test]
fn adding_a_password_after_another_connection_rekeyed_is_locked() {
    let t = temp_path("x.amqhora");
    let a = Container::create(&t.path, CreateOptions::from(cheap_open())).unwrap();
    a.encryption().add_password("old", "").unwrap();
    let b = open_cheap(&t.path);
    b.encryption().unlock("old").unwrap();
    b.encryption().rekey_with_password("new", "").unwrap();
    let before = db_snapshot(&t.path);
    assert_eq!(code(a.encryption().add_password("other", "")), Code::Locked);
    assert_eq!(db_snapshot(&t.path), before);
    assert!(!a.encryption().is_unlocked());
    assert_eq!(code(b.encryption().unlock("other")), Code::WrongKey);
}
