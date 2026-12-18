//! Signing and verifying, and previews.

mod common;

use amqhora::{
    Code, Container, CreateOptions, Ed25519Signer, Error, FileOptions, Id, SignatureStatus, SignerError, SigningKey,
    VersionOptions,
};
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
    let file = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    let v = c.write(file, b"hello", VersionOptions::new().media_type("text/plain")).unwrap();
    let sig = c.signatures().sign_version(file, v, &key, "Jane").unwrap();
    let whole = c.signatures().sign_container(&key, "").unwrap();
    for id in [sig, whole] {
        assert_eq!(c.signatures().verify(id).unwrap(), SignatureStatus::Valid, "{id}");
    }
    let all = c.signatures().all().unwrap();
    assert_eq!(all.len(), 2);
    assert_eq!(all[0].signer.as_deref(), Some("Jane"));
    assert_eq!((all[1].version, all[1].signer.as_deref()), (None, None));
    assert_eq!(all[0].public_key.as_deref(), Some(&key.public_key()[..]));
    let of_v = c.signatures().of_version(v).unwrap();
    assert!(of_v.len() == 1 && of_v[0].id == sig, "{of_v:?}");
    assert_eq!(code(c.signatures().of_version(Id::ROOT)), Code::NotFound);
    c.write(file, b"changed", VersionOptions::new().media_type("text/plain")).unwrap();
    assert_eq!(c.signatures().verify(whole).unwrap(), SignatureStatus::Changed);
    assert_eq!(c.signatures().verify(sig).unwrap(), SignatureStatus::Valid);
    assert_eq!(c.version(v).unwrap().label, "1", "a signed version is never pruned");
    assert_eq!(code(c.signatures().verify(Id::ROOT)), Code::NotFound);
}

#[test]
fn signature_checks() {
    let key = key();
    let (c, _t) = new_container();
    let file = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    let v = c.write(file, b"hello", VersionOptions::new().media_type("text/plain")).unwrap();
    assert_eq!(code(c.signatures().sign_version(file, v, &key, &"x".repeat(1025))), Code::InvalidText);
    assert_eq!(code(c.signatures().sign_container(&key, &"x".repeat(1025))), Code::InvalidText);
    assert_eq!(code(c.signatures().sign_version(Id::ROOT, v, &key, "")), Code::NotAFile);
    assert_eq!(code(c.signatures().sign_version(file, Id::ROOT, &key, "")), Code::NotFound);
    c.set_keep_copies(file, None).unwrap();
    c.write(file, b"two", VersionOptions::new().media_type("text/plain")).unwrap();
    c.trash().delete_version(file, v).unwrap();
    assert_eq!(code(c.signatures().sign_version(file, v, &key, "")), Code::InTrash);
    c.signatures().sign_version(file, v, &key, &"x".repeat(1024)).map(drop).unwrap_err();
}

/// A key whose signing fails, e.g. a token that was unplugged.
struct Unplugged;

impl Ed25519Signer for Unplugged {
    fn public_key(&self) -> [u8; 32] {
        [0; 32]
    }

    fn sign(&self, _: &[u8]) -> Result<[u8; 64], SignerError> {
        Err(Box::new(std::io::Error::other("unplugged")))
    }
}

// The key's error comes back as the source of `Error::Signer`, and nothing
// is written.
#[test]
fn a_failing_key_writes_nothing() {
    let (c, _t) = new_container();
    let before = c.maintenance().dump().unwrap();
    let err = c.signatures().sign_container(&Unplugged, "").unwrap_err();
    assert!(matches!(err, Error::Signer(_)), "{err}");
    let source = std::error::Error::source(&err).expect("the signer's error is the source");
    assert_eq!(source.downcast_ref::<std::io::Error>().map(ToString::to_string).as_deref(), Some("unplugged"));
    assert_eq!(c.maintenance().dump().unwrap(), before);
}

/// A key that signs with another key than the public key it names.
struct Mismatched {
    named: SigningKey,
    signing: SigningKey,
}

impl Ed25519Signer for Mismatched {
    fn public_key(&self) -> [u8; 32] {
        self.named.public_key()
    }

    fn sign(&self, message: &[u8]) -> Result<[u8; 64], SignerError> {
        self.signing.sign(message)
    }
}

/// A key whose signature is not 64 bytes of any valid signature.
struct Garbage;

impl Ed25519Signer for Garbage {
    fn public_key(&self) -> [u8; 32] {
        key().public_key()
    }

    fn sign(&self, _: &[u8]) -> Result<[u8; 64], SignerError> {
        Ok([0xff; 64])
    }
}

// A signature that does not verify against the signer's own public key is
// refused before anything is stored, as an invalid argument.
#[test]
fn a_signature_that_does_not_verify_is_refused() {
    let (c, _t) = new_container();
    let file = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    let v = c.write(file, b"hello", VersionOptions::new().media_type("text/plain")).unwrap();
    let before = c.maintenance().dump().unwrap();
    let wrong = Mismatched { named: key(), signing: key() };
    for err in [
        c.signatures().sign_version(file, v, &wrong, "").unwrap_err(),
        c.signatures().sign_container(&wrong, "").unwrap_err(),
        c.signatures().sign_version(file, v, &Garbage, "").unwrap_err(),
        c.signatures().sign_container(&Garbage, "").unwrap_err(),
    ] {
        assert!(matches!(err, Error::InvalidArgument(_)), "{err}");
    }
    assert_eq!(c.maintenance().dump().unwrap(), before);
}

/// A signer that runs `during` before it signs, as a slow card or a remote
/// service would.
struct Blocking<'a> {
    inner: SigningKey,
    during: &'a dyn Fn(),
}

impl Ed25519Signer for Blocking<'_> {
    fn public_key(&self) -> [u8; 32] {
        self.inner.public_key()
    }

    fn sign(&self, message: &[u8]) -> Result<[u8; 64], SignerError> {
        (self.during)();
        self.inner.sign(message)
    }
}

// The signer runs without the write lock: another connection can write
// meanwhile. A change in between that fails a check of signing fails it,
// and a container signature whose payload changed in between is discarded.
#[test]
fn signer_runs_without_write_lock() {
    let t = temp_path("c.amqhora");
    let c = Container::create(&t.path, cheap(1 << 20)).unwrap();
    let file = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    let version = c.write(file, b"hello", VersionOptions::new().media_type("text/plain")).unwrap();
    c.set_keep_copies(file, None).unwrap();
    let other = open_cheap(&t.path);
    let set_property = || other.properties().set("k", "v").expect("another connection writes while the signer runs");
    let s = Blocking { inner: key(), during: &set_property };
    let sid = c.signatures().sign_version(file, version, &s, "").unwrap();
    assert_eq!(c.signatures().verify(sid).unwrap(), SignatureStatus::Valid);
    // the version goes to the trash while the signer runs: the second pass fails
    let trash = || {
        other.write(file, b"newer", VersionOptions::new().media_type("text/plain")).unwrap();
        other.trash().delete_version(file, version).unwrap();
    };
    let before = c.signatures().all().unwrap().len();
    let s = Blocking { inner: key(), during: &trash };
    assert_eq!(code(c.signatures().sign_version(file, version, &s, "")), Code::InTrash);
    assert_eq!(c.signatures().all().unwrap().len(), before, "the signature was stored");
    let write = || {
        other.write(file, b"newest", VersionOptions::new().media_type("text/plain")).unwrap();
    };
    let s = Blocking { inner: key(), during: &write };
    let e = c.signatures().sign_container(&s, "").unwrap_err();
    assert!(matches!(e, Error::Signing(_)), "{e}");
    assert_eq!(c.signatures().all().unwrap().len(), before);
}

// A forged signature or payload is invalid. (Version metadata cannot change:
// the schema's triggers forbid it.)
#[test]
fn tampered_signatures() {
    let key = key();
    let t = temp_path("x.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    let file = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    let v = c.write(file, b"hello", VersionOptions::new().media_type("text/plain")).unwrap();
    let sig = c.signatures().sign_version(file, v, &key, "").unwrap();
    let whole = c.signatures().sign_container(&key, "").unwrap();
    c.close().unwrap();
    raw_sql(&t.path, "UPDATE signatures SET signature = zeroblob(64) WHERE scope = 'container'");
    assert_eq!(
        open(&t.path).unwrap().signatures().verify(whole).unwrap(),
        SignatureStatus::Invalid,
        "forged signature"
    );
    raw_sql(
        &t.path,
        "UPDATE signatures SET payload = CAST(replace(CAST(payload AS TEXT), 'text/plain', 'text/html') AS BLOB) \
         WHERE scope = 'version'",
    );
    assert_eq!(open(&t.path).unwrap().signatures().verify(sig).unwrap(), SignatureStatus::Invalid, "changed payload");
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
    let d = c.maintenance().dump().unwrap();
    assert_eq!(d.signatures.len(), 1);
    assert_eq!(d.to_json()["signatures"][0]["public_key"], serde_json::Value::Null);
    let id = Id::parse("0190000000007000800000000000000a").unwrap();
    assert_eq!(code(c.signatures().verify(id)), Code::UnsupportedVersion);
}

// The payload of a sealed version has MACs of its comment and author, which
// need the key to sign and to verify.
#[test]
fn sealed_versions_sign_macs() {
    let key = key();
    let c = Container::create_in_memory(cheap(4 << 20)).unwrap();
    c.encryption().add_password("pw", "").unwrap();
    let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    let v = c
        .write(
            f,
            b"x",
            VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed).comment("secret note"),
        )
        .unwrap();
    let sig = c.signatures().sign_version(f, v, &key, "").unwrap();
    let payload = String::from_utf8(c.signatures().all().unwrap()[0].payload.clone()).unwrap();
    assert!(payload.contains(r#""comment_mac":""#) && !payload.contains("secret note"), "{payload}");
    c.encryption().lock();
    assert_eq!(code(c.signatures().verify(sig)), Code::Locked);
    assert_eq!(code(c.signatures().sign_version(f, v, &key, "")), Code::Locked);
    // without a comment or author, no key is needed
    c.encryption().unlock("pw").unwrap();
    let w = c.write(f, b"y", VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed)).unwrap();
    c.encryption().lock();
    let sig = c.signatures().sign_version(f, w, &key, "").unwrap();
    assert_eq!(c.signatures().verify(sig).unwrap(), SignatureStatus::Valid);
}

// ---------------------------------------------------------------------------
// Previews

#[test]
fn preview_for_a_size() {
    let (c, _t) = new_container();
    let file = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
    assert_eq!(c.previews().get(file, 64).unwrap(), None, "a new file has a preview");
    for px in [256u32, 32, 1024] {
        c.previews().set(file, &png(&char::from(b'a' + (px % 26) as u8).to_string()), px).unwrap();
    }
    for (min_px, want) in [(1, 32), (32, 32), (33, 256), (256, 256), (1000, 1024), (4096, 1024)] {
        let p = c.previews().get(file, min_px).unwrap().unwrap();
        assert_eq!((p.max_px, p.media_type.as_str()), (want, "image/png"), "preview({min_px})");
    }
    let sizes: Vec<u32> = c.previews().all(file).unwrap().iter().map(|p| p.max_px).collect();
    assert_eq!(sizes, [32, 256, 1024]);
    assert_eq!(code(c.previews().get(Id::parse("0000000000000000000000000000abcd").unwrap(), 1)), Code::NotFound);
    assert_eq!(code(c.previews().set(file, &png("x"), 15)), Code::InvalidPreview);
    assert_eq!(code(c.previews().set(file, &png("x"), 4097)), Code::InvalidPreview);
    // the same image again changes nothing
    let dump = c.maintenance().dump().unwrap();
    c.previews().set(file, &png("k"), 1024).unwrap(); // 1024 % 26 = 10: "k"
    assert_eq!(c.maintenance().dump().unwrap(), dump);
    c.previews().remove(file).unwrap();
    assert!(c.previews().all(file).unwrap().is_empty());
}

#[test]
fn container_preview() {
    let (c, _t) = new_container();
    c.previews().set_container(&png("cover"), 128).unwrap();
    let p = c.previews().container(512).unwrap().unwrap();
    assert!(p.image == png("cover") && p.node == Id::ROOT, "{p:?}");
    assert_eq!(code(c.previews().set_container(b"GIF89a", 128)), Code::InvalidPreview);
    let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    c.previews().set(f, &[0xFF, 0xD8, 0xFF, 1], 64).unwrap();
    c.previews().use_as_container(f).unwrap();
    let ours = c.previews().all(Id::ROOT).unwrap();
    assert!(ours.len() == 1 && ours[0].media_type == "image/jpeg" && ours[0].max_px == 64, "{ours:?}");
    assert_eq!(code(c.previews().use_as_container(Id::ROOT)), Code::IsRoot);
}

#[test]
fn sealed_previews_need_the_key() {
    let t = temp_path("x.amqhora");
    let c = Container::create(&t.path, CreateOptions::new()).unwrap();
    c.previews().set_container(&png("cover"), 128).unwrap();
    c.close().unwrap();
    raw_sql(&t.path, "UPDATE previews SET encryption = 'xchacha20poly1305'");
    assert_eq!(code(open(&t.path).unwrap().previews().container(1)), Code::Locked);
}

// Writing sealed content seals the file's previews, now and later.
#[test]
fn sealed_content_seals_previews() {
    let c = Container::create_in_memory(cheap(4 << 20)).unwrap();
    c.encryption().add_password("pw", "").unwrap();
    let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
    c.previews().set(f, &png("before"), 64).unwrap();
    assert!(!c.previews().all(f).unwrap()[0].sealed);
    c.write(f, b"x", VersionOptions::new().media_type("text/plain").sealing(amqhora::Sealing::Sealed)).unwrap();
    c.previews().set(f, &png("after"), 128).unwrap();
    let all = c.previews().all(f).unwrap();
    assert!(all.iter().all(|p| p.sealed), "{all:?}");
    assert_eq!(all[0].image, png("before"));
    c.encryption().lock();
    assert_eq!(code(c.previews().set(f, &png("locked"), 32)), Code::Locked);
    assert_eq!(code(c.previews().use_as_container(f)), Code::Locked);
    let dump = c.maintenance().dump().unwrap();
    assert!(dump.previews.iter().all(|p| p.hash.is_none() && p.size > 0), "{:?}", dump.previews);
}
