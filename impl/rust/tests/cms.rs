//! CMS signatures (README 2.10) beyond the conformance tests: the in-memory
//! signer, signers and timestampers that fail, damaged SignedData, limits,
//! and signing without the write lock. The test PKI is spec/fixtures/cms
//! (scripts/cms-fixtures/main.go).

mod common;

use std::cell::RefCell;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::Ordering;

use amqhora::{
    Certificate, CmsAlgorithm, CmsHash, CmsKey, CmsSignOptions, CmsSigner, Code, Container, CreateOptions,
    Ed25519Signer, Error, ExternalError, Id, KeyCmsSigner, OpenOptions, SignatureStatus, SigningKey, VerifyOptions,
    VersionOptions,
};
use common::*;

fn fixture(path: &str) -> Vec<u8> {
    let p = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../spec/fixtures/cms").join(path);
    std::fs::read(&p).unwrap_or_else(|e| panic!("{}: {e}", p.display()))
}

fn cert(name: &str) -> Certificate {
    Certificate::from_der(&fixture(&format!("certs/{name}.der"))).unwrap()
}

fn key(name: &str) -> CmsKey {
    CmsKey::from_pkcs8_der(&fixture(&format!("keys/{name}.pk8"))).unwrap()
}

/// When the fixtures' signer certificates are valid: 2026-01-01.
const FIXTURE_TIME: i64 = 1_767_225_600_000;

fn id(n: u128) -> Id {
    Id::parse(&format!("{n:032x}")).unwrap()
}

/// A container with the version the fixtures sign: file 1, version 0x65,
/// "hello", as in conformance/cms.json; signatures get the IDs 0xc9, ….
fn cms_container() -> (Container, Id, Id) {
    let clock = Arc::new(ScriptedClock::default());
    clock.0.store(1_700_000_000_000, Ordering::SeqCst);
    let ids = Arc::new(ScriptedIds::default());
    let (file, version) = (id(1), id(0x65));
    ids.push(Id::parse("ffffffffffffffffffffffffffffffff").unwrap());
    ids.push(file);
    ids.push(version);
    for i in 0..1000 {
        ids.push(id(0xc9 + i));
    }
    let c = Container::create_in_memory(CreateOptions::from(OpenOptions::new().clock(clock.clone()).id_source(ids)))
        .unwrap();
    clock.0.fetch_add(1000, Ordering::SeqCst);
    c.create_file(Id::ROOT, "a.txt").unwrap();
    clock.0.fetch_add(1000, Ordering::SeqCst);
    c.write(file, b"hello", "text/plain", VersionOptions::new()).unwrap();
    (c, file, version)
}

fn anchors() -> VerifyOptions {
    VerifyOptions::new().anchors(vec![cert("root"), cert("tsa-root")]).time(FIXTURE_TIME)
}

#[test]
fn key_signer() {
    for (name, algorithm) in [("signer-p256", CmsAlgorithm::EcdsaSha256), ("signer-rsa", CmsAlgorithm::RsaPssSha256)] {
        let (c, file, version) = cms_container();
        let (leaf, inter, root) = (cert(name), cert("intermediate"), cert("root"));
        let s = KeyCmsSigner::new(key(name), vec![leaf.clone(), inter.clone()]).unwrap();
        assert_eq!(s.algorithm(), algorithm, "{name}");
        let options = CmsSignOptions::new().signing_time(FIXTURE_TIME + 999);
        let sid = c.sign_version_cms(file, version, &s, "Jane", options).unwrap();
        let got = c.verify_with(sid, VerifyOptions::new().anchors(vec![root.clone()]).time(FIXTURE_TIME)).unwrap();
        assert_eq!(got.status, SignatureStatus::Valid, "{name}");
        assert_eq!(got.signer.as_ref(), Some(&leaf));
        assert_eq!(got.chain, vec![leaf, inter, root], "{name}");
        // whole seconds
        assert_eq!((got.signing_time, got.timestamp, got.validated_at), (Some(FIXTURE_TIME), None, Some(FIXTURE_TIME)));
        // without anchors nothing is trusted
        assert_eq!(c.verify(sid).unwrap(), SignatureStatus::Untrusted);
        let g = c.signatures().unwrap();
        assert!(g.len() == 1 && g[0].scheme.as_str() == "cms" && g[0].public_key.is_none(), "{g:?}");
        // the container too
        let whole = c.sign_container_cms(&s, "", CmsSignOptions::new()).unwrap();
        assert_eq!(c.verify_with(whole, anchors()).unwrap().status, SignatureStatus::Valid);
    }
    // a key that is not the certificate's
    let e = KeyCmsSigner::new(key("signer-p256"), vec![cert("signer-rsa")]).unwrap_err();
    assert!(matches!(e, Error::InvalidArgument(_)), "{e}");
    assert!(matches!(KeyCmsSigner::new(key("signer-p256"), vec![]), Err(Error::InvalidArgument(_))));
}

/// An external signer that fails or returns a wrong signature.
struct FailingSigner {
    certs: Vec<Certificate>,
    algorithm: CmsAlgorithm,
    raw: Vec<u8>,
    fails: bool,
}

#[derive(Debug)]
struct CardRemoved;

impl std::fmt::Display for CardRemoved {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the card was removed")
    }
}

impl std::error::Error for CardRemoved {}

impl CmsSigner for FailingSigner {
    fn certificates(&self) -> Vec<Certificate> {
        self.certs.clone()
    }

    fn algorithm(&self) -> CmsAlgorithm {
        self.algorithm
    }

    fn sign_cms(&self, _: &[u8]) -> Result<Vec<u8>, ExternalError> {
        if self.fails { Err(Box::new(CardRemoved)) } else { Ok(self.raw.clone()) }
    }
}

// A signer that fails, returns a wrong signature, or does not fit the
// profile leaves the container as it was, with an error of the language.
#[test]
fn signer_failure_changes_nothing() {
    let (c, file, version) = cms_container();
    let (leaf, inter) = (cert("signer-p256"), cert("intermediate"));
    let pair = vec![leaf.clone(), inter.clone()];
    let nine: Vec<Certificate> =
        ["signer-p256", "intermediate", "root", "tsa", "tsa-root", "long-1", "long-2", "long-3", "long-4"]
            .into_iter()
            .map(cert)
            .collect();
    let signer = |certs: Vec<Certificate>, algorithm, raw: &[u8], fails| FailingSigner {
        certs,
        algorithm,
        raw: raw.to_vec(),
        fails,
    };
    let before = c.dump().unwrap();
    for (name, s) in [
        ("signer fails", signer(pair.clone(), CmsAlgorithm::EcdsaSha256, &[], true)),
        ("wrong signature", signer(pair.clone(), CmsAlgorithm::EcdsaSha256, &[0x30, 6, 2, 1, 1, 2, 1, 1], false)),
        ("no certificates", signer(vec![], CmsAlgorithm::EcdsaSha256, &[1], false)),
        ("RSA algorithm for EC", signer(pair.clone(), CmsAlgorithm::RsaPssSha256, &[1], false)),
        ("9 certificates", signer(nine.clone(), CmsAlgorithm::EcdsaSha256, &[1], false)),
        (
            "a certificate twice",
            signer(vec![leaf.clone(), inter.clone(), inter.clone()], CmsAlgorithm::EcdsaSha256, &[1], false),
        ),
        (
            "a certificate outside the profile",
            signer(vec![leaf.clone(), inter.clone(), cert("other-p521")], CmsAlgorithm::EcdsaSha256, &[1], false),
        ),
        (
            "a v1 signer certificate",
            signer(vec![cert("signer-v1"), inter.clone()], CmsAlgorithm::EcdsaSha256, &[1], false),
        ),
    ] {
        let e = c.sign_version_cms(file, version, &s, "", CmsSignOptions::new()).unwrap_err();
        assert_eq!(e.code(), None, "{name}: a format error {e}");
        if name == "signer fails" {
            let Error::Signer(inner) = &e else { panic!("{name}: {e}") };
            assert!(inner.downcast_ref::<CardRemoved>().is_some(), "{name}: {e}");
        } else {
            assert!(matches!(e, Error::Signing(_)), "{name}: {e}");
        }
        if name.contains("outside the profile") || name.contains("v1") {
            assert!(e.to_string().contains("outside the certificate profile"), "{name}: {e}");
        }
        assert!(c.sign_container_cms(&s, "", CmsSignOptions::new()).is_err(), "{name}");
    }
    assert_eq!(c.dump().unwrap(), before, "a failed signing changed the container");
}

// A timestamper that fails fails the signing, and nothing changes; one that
// returns a bad token gives INVALID_TIMESTAMP.
#[test]
fn timestamper_failure_changes_nothing() {
    let (c, file, version) = cms_container();
    let s = KeyCmsSigner::new(key("signer-p256"), vec![cert("signer-p256"), cert("intermediate")]).unwrap();
    let asked = RefCell::new(Vec::new());
    let options = CmsSignOptions::new().timestamper(|imprint, hash| {
        assert_eq!(hash, CmsHash::Sha256);
        *asked.borrow_mut() = imprint.to_vec();
        Err("the TSA is down".into())
    });
    let before = c.dump().unwrap();
    let e = c.sign_version_cms(file, version, &s, "", options).unwrap_err();
    assert!(matches!(&e, Error::Signer(inner) if inner.to_string() == "the TSA is down"), "{e}");
    assert_eq!(asked.borrow().len(), 32);
    let garbage = CmsSignOptions::new().timestamper(|_, _| Ok(b"not a token".to_vec()));
    assert_eq!(code(c.sign_version_cms(file, version, &s, "", garbage)), Code::InvalidTimestamp);
    assert_eq!(c.dump().unwrap(), before, "a failed timestamp changed the container");
}

// A SignedData another program wrote: limits and damage give codes, never a
// panic; a timestamp shows in the result.
#[test]
fn verify_stored() {
    let (c, file, version) = cms_container();
    let store = |der: &[u8]| c.store_cms(Some((file, version)), der, "").unwrap();
    let ts = store(&fixture("signatures/timestamped.der"));
    let got = c.verify_with(ts, anchors()).unwrap();
    let gen_time = 1_717_200_000_000; // 2024-06-01
    assert_eq!(got.status, SignatureStatus::Valid);
    assert_eq!((got.timestamp, got.validated_at), (Some(gen_time), Some(gen_time)));
    assert_eq!(got.tsa_chain.len(), 2);
    assert_eq!(got.tsa_chain[0].common_name(), Some("Amqhora Test tsa"));
    // anchors without a time are the caller's mistake, not a code
    let e = c.verify_with(ts, VerifyOptions::new().anchors(vec![cert("root")])).unwrap_err();
    assert!(matches!(e, Error::InvalidArgument(_)), "{e}");
    let p256 = fixture("signatures/p256.der");
    let mut trailing = p256.clone();
    trailing.push(0);
    for (name, der) in [
        ("empty", vec![]),
        ("one byte", vec![0x30]),
        ("garbage", b"not DER at all".to_vec()),
        ("trailing bytes", trailing),
        ("65537 zeros", vec![0; 65537]),
        ("a cut length", p256[..4].to_vec()),
    ] {
        assert_eq!(code(c.verify_with(store(&der), anchors())), Code::Corrupt, "{name}");
    }
    // every prefix of a valid SignedData is damaged
    for n in (0..p256.len()).step_by(7) {
        assert_eq!(code(c.verify_with(store(&p256[..n]), anchors())), Code::Corrupt, "prefix of {n} bytes");
    }
    assert_eq!(c.verify_with(store(&p256), anchors()).unwrap().status, SignatureStatus::Valid);
}

// The limits: 64 KiB of DER, 8 certificates in a SignedData and its token,
// a path of 6.
#[test]
fn limits() {
    let (c, file, version) = cms_container();
    let verify = |name: &str| c.verify_with(c.store_cms(Some((file, version)), &fixture(name), "").unwrap(), anchors());
    assert_eq!(verify("signatures/size-65536.der").unwrap().status, SignatureStatus::Valid);
    assert_eq!(code(verify("signatures/size-65537.der")), Code::Corrupt);
    assert_eq!(verify("signatures/certs-8.der").unwrap().status, SignatureStatus::Valid);
    assert_eq!(code(verify("signatures/certs-9.der")), Code::Corrupt);
    assert_eq!(verify("signatures/chain-6.der").unwrap().status, SignatureStatus::Valid);
    let seven = verify("signatures/chain-7.der").unwrap();
    assert_eq!((seven.status, seven.chain.len()), (SignatureStatus::Untrusted, 6));
    // a token with 9 certificates is no token signing accepts
    let s = KeyCmsSigner::new(key("signer-p256"), vec![cert("signer-p256"), cert("intermediate")]).unwrap();
    let doc: serde_json::Value = serde_json::from_slice(&fixture("manifest.json")).unwrap();
    let token = doc["signatures"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["name"] == "timestamp-built-certs-9")
        .map(|s| unhex(s["build"]["timestamp_token"].as_str().unwrap()))
        .unwrap();
    let options = CmsSignOptions::new().timestamper(move |_, _| Ok(token.clone()));
    assert_eq!(code(c.sign_version_cms(file, version, &s, "", options)), Code::InvalidTimestamp);
}

/// A signer that runs `during` before it signs, as a slow card or a remote
/// service would.
struct Blocking<'a, S> {
    inner: S,
    during: &'a dyn Fn(),
}

impl<S: CmsSigner> CmsSigner for Blocking<'_, S> {
    fn certificates(&self) -> Vec<Certificate> {
        self.inner.certificates()
    }

    fn algorithm(&self) -> CmsAlgorithm {
        self.inner.algorithm()
    }

    fn sign_cms(&self, attrs: &[u8]) -> Result<Vec<u8>, ExternalError> {
        (self.during)();
        self.inner.sign_cms(attrs)
    }
}

impl<S: Ed25519Signer> Ed25519Signer for Blocking<'_, S> {
    fn public_key(&self) -> [u8; 32] {
        self.inner.public_key()
    }

    fn sign(&self, message: &[u8]) -> amqhora::Result<[u8; 64]> {
        (self.during)();
        self.inner.sign(message)
    }
}

// The signer runs without the write lock: another connection can write
// meanwhile. A change in between that fails a check of signing fails it.
#[test]
fn signer_runs_without_write_lock() {
    let t = temp_path("c.amqhora");
    let c = Container::create(&t.path, cheap(1 << 20)).unwrap();
    let file = c.create_file(Id::ROOT, "a.txt").unwrap();
    let version = c.write(file, b"hello", "text/plain", VersionOptions::new()).unwrap();
    c.set_keep_copies(file, None).unwrap();
    let other = open_cheap(&t.path);
    let key = KeyCmsSigner::new(key("signer-p256"), vec![cert("signer-p256"), cert("intermediate")]).unwrap();
    let set_property = || other.set_property("k", "v").expect("another connection writes while the signer runs");
    let s = Blocking { inner: key.clone(), during: &set_property };
    c.sign_version_cms(file, version, &s, "", CmsSignOptions::new()).unwrap();
    // Ed25519 too
    let ed = Blocking { inner: SigningKey::from_bytes(&[7; 32]), during: &set_property };
    let sid = c.sign_version(file, version, &ed, "").unwrap();
    assert_eq!(c.verify(sid).unwrap(), SignatureStatus::Valid);
    // the version goes to the trash while the signer runs: the second pass fails
    let trash = || {
        other.write(file, b"newer", "text/plain", VersionOptions::new()).unwrap();
        other.soft_delete_version(file, version).unwrap();
    };
    let before = c.signatures().unwrap().len();
    let s = Blocking { inner: key, during: &trash };
    assert_eq!(code(c.sign_version_cms(file, version, &s, "", CmsSignOptions::new())), Code::InTrash);
    assert_eq!(c.signatures().unwrap().len(), before, "the signature was stored");
    // a container signature whose payload changed in between is discarded
    let write = || {
        other.write(file, b"newest", "text/plain", VersionOptions::new()).unwrap();
    };
    let ed = Blocking { inner: SigningKey::from_bytes(&[7; 32]), during: &write };
    let e = c.sign_container(&ed, "").unwrap_err();
    assert!(matches!(e, Error::Signing(_)), "{e}");
    assert_eq!(c.signatures().unwrap().len(), before);
}
