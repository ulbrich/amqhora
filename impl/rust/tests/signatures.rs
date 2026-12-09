//! Signing and verifying, and previews.

mod common;

use amqhora::{Code, Container, CreateOptions, Ed25519Signer, Error, Id, SignatureStatus, SigningKey, VersionOptions};
use common::*;

fn key() -> SigningKey {
    let mut seed = [0u8; 32];
    getrandom_seed(&mut seed);
    SigningKey::from_bytes(&seed)
}

/// A seed that differs from run to run.
fn getrandom_seed(seed: &mut [u8; 32]) {
    use amqhora::RandomSource;
    amqhora::OsRandom.fill(seed).unwrap();
}

#[test]
fn sign_and_verify() {
    let key = key();
    let (c, _t) = new_container();
    let file = c.create_file(Id::ROOT, "a.txt").unwrap();
    let v = c.write(file, b"hello", "text/plain", VersionOptions::new()).unwrap();
    let sig = c.sign_version(file, v, &key, "Jane").unwrap();
    let whole = c.sign_container(&key, "").unwrap();
    for id in [sig, whole] {
        assert_eq!(c.verify(id).unwrap(), SignatureStatus::Valid, "{id}");
    }
    let all = c.signatures().unwrap();
    assert_eq!(all.len(), 2);
    assert_eq!(all[0].signer.as_deref(), Some("Jane"));
    assert_eq!((all[1].version, all[1].signer.as_deref()), (None, None));
    assert_eq!(all[0].public_key.as_deref(), Some(&key.public_key()[..]));
    let of_v = c.version_signatures(v).unwrap();
    assert!(of_v.len() == 1 && of_v[0].id == sig, "{of_v:?}");
    assert_eq!(code(c.version_signatures(Id::ROOT)), Code::NotFound);
    c.write(file, b"changed", "text/plain", VersionOptions::new()).unwrap();
    assert_eq!(c.verify(whole).unwrap(), SignatureStatus::Changed);
    assert_eq!(c.verify(sig).unwrap(), SignatureStatus::Valid);
    assert_eq!(c.version(v).unwrap().label, "1", "a signed version is never pruned");
    assert_eq!(code(c.verify(Id::ROOT)), Code::NotFound);
}

#[test]
fn signature_checks() {
    let key = key();
    let (c, _t) = new_container();
    let file = c.create_file(Id::ROOT, "a.txt").unwrap();
    let v = c.write(file, b"hello", "text/plain", VersionOptions::new()).unwrap();
    assert_eq!(code(c.sign_version(file, v, &key, &"x".repeat(1025))), Code::InvalidText);
    assert_eq!(code(c.sign_container(&key, &"x".repeat(1025))), Code::InvalidText);
    assert_eq!(code(c.sign_version(Id::ROOT, v, &key, "")), Code::NotAFile);
    assert_eq!(code(c.sign_version(file, Id::ROOT, &key, "")), Code::NotFound);
    c.set_keep_copies(file, None).unwrap();
    c.write(file, b"two", "text/plain", VersionOptions::new()).unwrap();
    c.soft_delete_version(file, v).unwrap();
    assert_eq!(code(c.sign_version(file, v, &key, "")), Code::InTrash);
    c.sign_version(file, v, &key, &"x".repeat(1024)).map(drop).unwrap_err();
}

/// A key whose signing fails, e.g. a token that was unplugged.
struct Unplugged;

impl Ed25519Signer for Unplugged {
    fn public_key(&self) -> [u8; 32] {
        [0; 32]
    }

    fn sign(&self, _: &[u8]) -> amqhora::Result<[u8; 64]> {
        Err(Error::Io(std::io::Error::other("unplugged")))
    }
}

// The key's error is returned as it is, and nothing is written.
#[test]
fn a_failing_key_writes_nothing() {
    let (c, _t) = new_container();
    let before = c.dump().unwrap();
    let err = c.sign_container(&Unplugged, "").unwrap_err();
    assert!(matches!(err, Error::Io(_)), "{err}");
    assert_eq!(c.dump().unwrap(), before);
}

// A forged signature or payload is invalid. (Version metadata cannot change:
// the schema's triggers forbid it.)
#[test]
fn tampered_signatures() {
    let key = key();
    let t = temp_path("x.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let file = c.create_file(Id::ROOT, "a.txt").unwrap();
    let v = c.write(file, b"hello", "text/plain", VersionOptions::new()).unwrap();
    let sig = c.sign_version(file, v, &key, "").unwrap();
    let whole = c.sign_container(&key, "").unwrap();
    c.close().unwrap();
    raw_sql(&t.path, "UPDATE signatures SET signature = zeroblob(64) WHERE scope = 'container'");
    assert_eq!(open(&t.path).unwrap().verify(whole).unwrap(), SignatureStatus::Invalid, "forged signature");
    raw_sql(
        &t.path,
        "UPDATE signatures SET payload = CAST(replace(CAST(payload AS TEXT), 'text/plain', 'text/html') AS BLOB) \
         WHERE scope = 'version'",
    );
    assert_eq!(open(&t.path).unwrap().verify(sig).unwrap(), SignatureStatus::Invalid, "changed payload");
}

// In the dump, a signature without a public key (scheme cms keeps it in the
// signature) has public_key null; verifying it needs a newer library.
#[test]
fn a_cms_signature() {
    let t = temp_path("c.amqhora");
    create_closed(&t.path);
    raw_sql(
        &t.path,
        "INSERT INTO signatures (id, scope, scheme, payload, signature, created_at) \
         VALUES (x'0190000000007000800000000000000a', 'container', 'cms', x'7b7d', x'00', 0)",
    );
    let c = open(&t.path).unwrap();
    let d = c.dump().unwrap();
    assert_eq!(d.signatures.len(), 1);
    assert_eq!(d.to_json()["signatures"][0]["public_key"], serde_json::Value::Null);
    let id = Id::parse("0190000000007000800000000000000a").unwrap();
    assert_eq!(code(c.verify(id)), Code::UnsupportedVersion);
}

// The payload of a sealed version has MACs of its comment and author, which
// need the key to sign and to verify.
#[test]
fn sealed_versions_sign_macs() {
    let key = key();
    let c = Container::create_in_memory(cheap(4 << 20)).unwrap();
    c.add_password("pw", "").unwrap();
    let f = c.create_file(Id::ROOT, "f").unwrap();
    let v = c.write(f, b"x", "text/plain", VersionOptions::new().sealed(true).comment("secret note")).unwrap();
    let sig = c.sign_version(f, v, &key, "").unwrap();
    let payload = String::from_utf8(c.signatures().unwrap()[0].payload.clone()).unwrap();
    assert!(payload.contains(r#""comment_mac":""#) && !payload.contains("secret note"), "{payload}");
    c.lock();
    assert_eq!(code(c.verify(sig)), Code::Locked);
    assert_eq!(code(c.sign_version(f, v, &key, "")), Code::Locked);
    // without a comment or author, no key is needed
    c.unlock("pw").unwrap();
    let w = c.write(f, b"y", "text/plain", VersionOptions::new().sealed(true)).unwrap();
    c.lock();
    let sig = c.sign_version(f, w, &key, "").unwrap();
    assert_eq!(c.verify(sig).unwrap(), SignatureStatus::Valid);
}

// ---------------------------------------------------------------------------
// Previews

#[test]
fn preview_for_a_size() {
    let (c, _t) = new_container();
    let file = c.create_file(Id::ROOT, "a.txt").unwrap();
    assert_eq!(c.preview(file, 64).unwrap(), None, "a new file has a preview");
    for px in [256u32, 32, 1024] {
        c.set_preview(file, &png(&char::from(b'a' + (px % 26) as u8).to_string()), px).unwrap();
    }
    for (min_px, want) in [(1, 32), (32, 32), (33, 256), (256, 256), (1000, 1024), (4096, 1024)] {
        let p = c.preview(file, min_px).unwrap().unwrap();
        assert_eq!((p.max_px, p.media_type.as_str()), (want, "image/png"), "preview({min_px})");
    }
    let sizes: Vec<u32> = c.previews(file).unwrap().iter().map(|p| p.max_px).collect();
    assert_eq!(sizes, [32, 256, 1024]);
    assert_eq!(code(c.preview(Id::parse("0000000000000000000000000000abcd").unwrap(), 1)), Code::NotFound);
    assert_eq!(code(c.set_preview(file, &png("x"), 15)), Code::InvalidPreview);
    assert_eq!(code(c.set_preview(file, &png("x"), 4097)), Code::InvalidPreview);
    // the same image again changes nothing
    let dump = c.dump().unwrap();
    c.set_preview(file, &png("k"), 1024).unwrap(); // 1024 % 26 = 10: "k"
    assert_eq!(c.dump().unwrap(), dump);
    c.remove_previews(file).unwrap();
    assert!(c.previews(file).unwrap().is_empty());
}

#[test]
fn container_preview() {
    let (c, _t) = new_container();
    c.set_container_preview(&png("cover"), 128).unwrap();
    let p = c.container_preview(512).unwrap().unwrap();
    assert!(p.image == png("cover") && p.node == Id::ROOT, "{p:?}");
    assert_eq!(code(c.set_container_preview(b"GIF89a", 128)), Code::InvalidPreview);
    let f = c.create_file(Id::ROOT, "f").unwrap();
    c.set_preview(f, &[0xFF, 0xD8, 0xFF, 1], 64).unwrap();
    c.use_as_container_preview(f).unwrap();
    let ours = c.previews(Id::ROOT).unwrap();
    assert!(ours.len() == 1 && ours[0].media_type == "image/jpeg" && ours[0].max_px == 64, "{ours:?}");
    assert_eq!(code(c.use_as_container_preview(Id::ROOT)), Code::IsRoot);
}

#[test]
fn sealed_previews_need_the_key() {
    let t = temp_path("x.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    c.set_container_preview(&png("cover"), 128).unwrap();
    c.close().unwrap();
    raw_sql(&t.path, "UPDATE previews SET encryption = 'xchacha20poly1305'");
    assert_eq!(code(open(&t.path).unwrap().container_preview(1)), Code::Locked);
}

// Writing sealed content seals the file's previews, now and later.
#[test]
fn sealed_content_seals_previews() {
    let c = Container::create_in_memory(cheap(4 << 20)).unwrap();
    c.add_password("pw", "").unwrap();
    let f = c.create_file(Id::ROOT, "f").unwrap();
    c.set_preview(f, &png("before"), 64).unwrap();
    assert!(!c.previews(f).unwrap()[0].sealed);
    c.write(f, b"x", "text/plain", VersionOptions::new().sealed(true)).unwrap();
    c.set_preview(f, &png("after"), 128).unwrap();
    let all = c.previews(f).unwrap();
    assert!(all.iter().all(|p| p.sealed), "{all:?}");
    assert_eq!(all[0].image, png("before"));
    c.lock();
    assert_eq!(code(c.set_preview(f, &png("locked"), 32)), Code::Locked);
    assert_eq!(code(c.use_as_container_preview(f)), Code::Locked);
    let dump = c.dump().unwrap();
    assert!(dump.previews.iter().all(|p| p.hash.is_none() && p.size > 0), "{:?}", dump.previews);
}
