//! CMS signatures (README 2.10): building a detached SignedData with an
//! external signer, and verifying one against trust anchors and a time the
//! caller gives. A port of the Go reference (`impl/go/cms.go`), check by
//! check: the DER is read strictly ([`crate::der`]), certificates as Go's
//! crypto/x509 reads them ([`crate::x509`]).

use std::fmt;

use p256::ecdsa::signature::hazmat::PrehashSigner;
use rsa::pkcs8::DecodePrivateKey;

use crate::der::{self, Reader};
use crate::error::{Code, Error, Result, fail};
use crate::signatures::SignatureStatus;
use crate::x509::{
    self, Certificate, CmsHash, HASH_OIDS, KEY_USAGE_CERT_SIGN, KEY_USAGE_CONTENT_COMMITMENT,
    KEY_USAGE_DIGITAL_SIGNATURE, OID_MGF1, OID_RSA, OID_RSA_PSS, PublicKey, SigKind,
};

// Limits of a CMS signature (README 2.10 and R13).
pub(crate) const MAX_CMS_BYTES: usize = 65536; // the DER of the SignedData, timestamp included
pub(crate) const MAX_CMS_CERTS: usize = 8; // certificates in a SignedData, and in its timestamp token
pub(crate) const MAX_CHAIN_CERTS: usize = 6; // a certification path, signer and anchor included

// Object identifiers, as content bytes.
const OID_DATA: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x07, 0x01];
const OID_SIGNED_DATA: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x07, 0x02];
const OID_CONTENT_TYPE: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x03];
const OID_MESSAGE_DIGEST: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x04];
const OID_SIGNING_TIME: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x05];
const OID_SIGNING_CERT_V2: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x10, 0x02, 0x2f];
const OID_TIME_STAMP_TOKEN: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x10, 0x02, 0x0e];
const OID_TST_INFO: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x10, 0x01, 0x04];

/// An error of an external signer or timestamper, passed through as
/// [`Error::Signer`].
pub type ExternalError = Box<dyn std::error::Error + Send + Sync + 'static>;

/// A signature algorithm of the CMS profile (README 2.10): the scheme and
/// the hash, which is also the digest algorithm.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum CmsAlgorithm {
    /// `ecdsa-sha256`: ECDSA (P-256 or P-384) with SHA-256.
    EcdsaSha256,
    /// `ecdsa-sha384`.
    EcdsaSha384,
    /// `ecdsa-sha512`.
    EcdsaSha512,
    /// `rsa-pkcs1-sha256`: RSA with PKCS #1 v1.5 and SHA-256.
    RsaPkcs1Sha256,
    /// `rsa-pkcs1-sha384`.
    RsaPkcs1Sha384,
    /// `rsa-pkcs1-sha512`.
    RsaPkcs1Sha512,
    /// `rsa-pss-sha256`: RSA-PSS with SHA-256, MGF1 with SHA-256, a salt as
    /// long as the hash.
    RsaPssSha256,
    /// `rsa-pss-sha384`.
    RsaPssSha384,
    /// `rsa-pss-sha512`.
    RsaPssSha512,
}

impl CmsAlgorithm {
    const ALL: [CmsAlgorithm; 9] = [
        CmsAlgorithm::EcdsaSha256,
        CmsAlgorithm::EcdsaSha384,
        CmsAlgorithm::EcdsaSha512,
        CmsAlgorithm::RsaPkcs1Sha256,
        CmsAlgorithm::RsaPkcs1Sha384,
        CmsAlgorithm::RsaPkcs1Sha512,
        CmsAlgorithm::RsaPssSha256,
        CmsAlgorithm::RsaPssSha384,
        CmsAlgorithm::RsaPssSha512,
    ];

    /// The name, e.g. `ecdsa-sha256`.
    pub fn as_str(self) -> &'static str {
        match self {
            CmsAlgorithm::EcdsaSha256 => "ecdsa-sha256",
            CmsAlgorithm::EcdsaSha384 => "ecdsa-sha384",
            CmsAlgorithm::EcdsaSha512 => "ecdsa-sha512",
            CmsAlgorithm::RsaPkcs1Sha256 => "rsa-pkcs1-sha256",
            CmsAlgorithm::RsaPkcs1Sha384 => "rsa-pkcs1-sha384",
            CmsAlgorithm::RsaPkcs1Sha512 => "rsa-pkcs1-sha512",
            CmsAlgorithm::RsaPssSha256 => "rsa-pss-sha256",
            CmsAlgorithm::RsaPssSha384 => "rsa-pss-sha384",
            CmsAlgorithm::RsaPssSha512 => "rsa-pss-sha512",
        }
    }

    /// The algorithm of a name such as `ecdsa-sha256`.
    pub fn parse(name: &str) -> Option<CmsAlgorithm> {
        CmsAlgorithm::ALL.into_iter().find(|a| a.as_str() == name)
    }

    /// The hash, which is also the digest algorithm of the SignedData.
    pub fn hash(self) -> CmsHash {
        match self {
            CmsAlgorithm::EcdsaSha256 | CmsAlgorithm::RsaPkcs1Sha256 | CmsAlgorithm::RsaPssSha256 => CmsHash::Sha256,
            CmsAlgorithm::EcdsaSha384 | CmsAlgorithm::RsaPkcs1Sha384 | CmsAlgorithm::RsaPssSha384 => CmsHash::Sha384,
            CmsAlgorithm::EcdsaSha512 | CmsAlgorithm::RsaPkcs1Sha512 | CmsAlgorithm::RsaPssSha512 => CmsHash::Sha512,
        }
    }

    fn kind(self) -> SigKind {
        match self {
            CmsAlgorithm::EcdsaSha256 | CmsAlgorithm::EcdsaSha384 | CmsAlgorithm::EcdsaSha512 => SigKind::Ecdsa,
            CmsAlgorithm::RsaPkcs1Sha256 | CmsAlgorithm::RsaPkcs1Sha384 | CmsAlgorithm::RsaPkcs1Sha512 => {
                SigKind::Pkcs1
            }
            _ => SigKind::Pss,
        }
    }
}

impl fmt::Display for CmsAlgorithm {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// An external signer: a smart card, an HSM or a remote signing service.
/// The library builds the SignedData and asks it for one signature.
///
/// [`CmsSigner::sign_cms`] runs while no transaction of the file is open
/// (the checks of signing run before it and again after it), but while the
/// container's lock is held: it must not call that container.
pub trait CmsSigner {
    /// The signer's certificate first, then the intermediates to include (the
    /// root may be left out): 1 to 8, each once.
    fn certificates(&self) -> Vec<Certificate>;
    /// The signature algorithm; it must fit the key of the signer's
    /// certificate.
    fn algorithm(&self) -> CmsAlgorithm;
    /// The signature over `signed_attributes`, the DER of the signed
    /// attributes (a `SET OF`), as the algorithm defines it: the signer
    /// hashes them. ECDSA signatures are DER (`Ecdsa-Sig-Value`).
    fn sign_cms(&self, signed_attributes: &[u8]) -> std::result::Result<Vec<u8>, ExternalError>;
}

/// The timestamper of [`CmsSignOptions::timestamper`]: it gets the message
/// imprint and its hash and returns an RFC 3161 timestamp token.
pub type Timestamper<'a> = Box<dyn Fn(&[u8], CmsHash) -> std::result::Result<Vec<u8>, ExternalError> + 'a>;

/// The optional parts of a CMS signature.
#[derive(Default)]
pub struct CmsSignOptions<'a> {
    signing_time: Option<i64>,
    timestamper: Option<Timestamper<'a>>,
    tsa_anchors: Vec<Certificate>,
    time: Option<i64>,
}

impl<'a> CmsSignOptions<'a> {
    /// No signing time, no timestamp.
    pub fn new() -> Self {
        Self::default()
    }

    /// The `signing-time` attribute (Unix milliseconds, stored in whole
    /// seconds): what the signer claims, not a timestamp. The library adds
    /// none of its own.
    pub fn signing_time(mut self, ms: i64) -> Self {
        self.signing_time = Some(ms);
        self
    }

    /// Makes a CAdES-T signature: `f` gets the message imprint (the hash of
    /// the signature value, with the signature's hash) and returns an RFC
    /// 3161 timestamp token over it, e.g. from a TSA the app asks over the
    /// network. The library checks the token as verifying would
    /// (`INVALID_TIMESTAMP` if it is bad) and stores it as the one unsigned
    /// attribute. An error `f` returns fails the signing
    /// ([`Error::Signer`]).
    pub fn timestamper(
        mut self,
        f: impl Fn(&[u8], CmsHash) -> std::result::Result<Vec<u8>, ExternalError> + 'a,
    ) -> Self {
        self.timestamper = Some(Box::new(f));
        self
    }

    /// The anchors the TSA's certificate must have a path to, valid at
    /// `time` (Unix milliseconds).
    pub fn tsa_anchors(mut self, anchors: Vec<Certificate>, time: i64) -> Self {
        self.tsa_anchors = anchors;
        self.time = Some(time);
        self
    }
}

impl fmt::Debug for CmsSignOptions<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CmsSignOptions")
            .field("signing_time", &self.signing_time)
            .field("timestamper", &self.timestamper.is_some())
            .field("tsa_anchors", &self.tsa_anchors.len())
            .field("time", &self.time)
            .finish()
    }
}

/// What verifying a CMS signature needs from the caller; Ed25519 ignores
/// it.
#[derive(Clone, Debug, Default)]
pub struct VerifyOptions {
    pub(crate) anchors: Vec<Certificate>,
    pub(crate) time: Option<i64>,
}

impl VerifyOptions {
    /// No anchors: a CMS signature is at best [`SignatureStatus::Untrusted`].
    pub fn new() -> Self {
        Self::default()
    }

    /// The trust anchors: of each only the subject and the public key count,
    /// not its validity or extensions.
    pub fn anchors(mut self, anchors: Vec<Certificate>) -> Self {
        self.anchors = anchors;
        self
    }

    /// When the certificates must be valid (Unix milliseconds), unless the
    /// signature has an RFC 3161 timestamp; needed with anchors. The library
    /// has no clock of its own for this.
    pub fn time(mut self, ms: i64) -> Self {
        self.time = Some(ms);
        self
    }
}

/// What [`Container::verify_with`](crate::Container::verify_with) finds.
/// Besides `status`, the fields are set for CMS signatures only, as far as
/// verifying got.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Verification {
    /// The result.
    pub status: SignatureStatus,
    /// The signer's certificate.
    pub signer: Option<Certificate>,
    /// The certification path from the signer to an anchor (signer first,
    /// anchor last), or as far as it was built. Revocation (OCSP, CRL) is the
    /// caller's to check with these.
    pub chain: Vec<Certificate>,
    /// The `signing-time` attribute: what the signer claims, not used for
    /// validation. Unix milliseconds.
    pub signing_time: Option<i64>,
    /// The `genTime` of the RFC 3161 timestamp, if there is one.
    pub timestamp: Option<i64>,
    /// The path of the timestamp authority's certificate.
    pub tsa_chain: Vec<Certificate>,
    /// The time the signer's path was validated at: `timestamp` if there is
    /// one, else the time of the options.
    pub validated_at: Option<i64>,
}

impl Verification {
    pub(crate) fn of(status: SignatureStatus) -> Verification {
        Verification {
            status,
            signer: None,
            chain: Vec::new(),
            signing_time: None,
            timestamp: None,
            tsa_chain: Vec::new(),
            validated_at: None,
        }
    }
}

// ---------------------------------------------------------------------------
// The in-memory signer

/// A private key for [`KeyCmsSigner`]: ECDSA P-256 or P-384, or RSA.
#[derive(Clone)]
pub struct CmsKey(KeyInner);

#[derive(Clone)]
enum KeyInner {
    P256(p256::ecdsa::SigningKey),
    P384(p384::ecdsa::SigningKey),
    Rsa(Box<rsa::PrivateKey>),
}

impl CmsKey {
    /// A key from its PKCS #8 DER: ECDSA P-256 or P-384, or RSA.
    pub fn from_pkcs8_der(der: &[u8]) -> Result<CmsKey> {
        if let Ok(k) = p256::ecdsa::SigningKey::from_pkcs8_der(der) {
            return Ok(CmsKey(KeyInner::P256(k)));
        }
        if let Ok(k) = p384::ecdsa::SigningKey::from_pkcs8_der(der) {
            return Ok(CmsKey(KeyInner::P384(k)));
        }
        if let Ok(k) = rsa::PrivateKey::from_pkcs8_der(der) {
            return Ok(CmsKey(KeyInner::Rsa(Box::new(k))));
        }
        Err(Error::InvalidArgument("the CMS key is not ECDSA P-256, P-384 or RSA in PKCS #8".into()))
    }
}

impl From<p256::ecdsa::SigningKey> for CmsKey {
    fn from(k: p256::ecdsa::SigningKey) -> Self {
        CmsKey(KeyInner::P256(k))
    }
}

impl From<p384::ecdsa::SigningKey> for CmsKey {
    fn from(k: p384::ecdsa::SigningKey) -> Self {
        CmsKey(KeyInner::P384(k))
    }
}

impl From<rsa::PrivateKey> for CmsKey {
    fn from(k: rsa::PrivateKey) -> Self {
        CmsKey(KeyInner::Rsa(Box::new(k)))
    }
}

impl fmt::Debug for CmsKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self.0 {
            KeyInner::P256(_) => "CmsKey(P-256)",
            KeyInner::P384(_) => "CmsKey(P-384)",
            KeyInner::Rsa(_) => "CmsKey(RSA)",
        })
    }
}

/// A [`CmsSigner`] with the private key in memory, for tests and simple use:
/// ECDSA P-256 with SHA-256, P-384 with SHA-384, or RSA-PSS with SHA-256 (a
/// salt as long as the hash).
#[derive(Clone, Debug)]
pub struct KeyCmsSigner {
    key: CmsKey,
    chain: Vec<Certificate>,
    algorithm: CmsAlgorithm,
}

impl KeyCmsSigner {
    /// `chain` is the key's certificate first, then the intermediates.
    pub fn new(key: CmsKey, chain: Vec<Certificate>) -> Result<KeyCmsSigner> {
        let Some(first) = chain.first() else {
            return Err(Error::InvalidArgument("a CMS signer needs a key and its certificate".into()));
        };
        let (algorithm, matches) = match (&key.0, first.public_key()) {
            (KeyInner::P256(k), PublicKey::P256(p)) => (CmsAlgorithm::EcdsaSha256, k.verifying_key() == p),
            (KeyInner::P384(k), PublicKey::P384(p)) => (CmsAlgorithm::EcdsaSha384, k.verifying_key() == p),
            (KeyInner::Rsa(k), PublicKey::Rsa { n, e }) => {
                use rsa::traits::PublicKeyParts;
                let kn = k.n().to_be_bytes_trimmed_vartime();
                let ke = k.e().to_be_bytes_trimmed_vartime();
                let ce = e.to_be_bytes();
                let ce = &ce[ce.iter().position(|&b| b != 0).unwrap_or(7)..];
                (CmsAlgorithm::RsaPssSha256, *kn == **n && *ke == *ce)
            }
            (KeyInner::P256(_) | KeyInner::P384(_) | KeyInner::Rsa(_), _) => (CmsAlgorithm::EcdsaSha256, false),
        };
        if !matches {
            return Err(Error::InvalidArgument("the first certificate is not the key's".into()));
        }
        Ok(KeyCmsSigner { key, chain, algorithm })
    }
}

impl CmsSigner for KeyCmsSigner {
    fn certificates(&self) -> Vec<Certificate> {
        self.chain.clone()
    }

    fn algorithm(&self) -> CmsAlgorithm {
        self.algorithm
    }

    fn sign_cms(&self, signed_attributes: &[u8]) -> std::result::Result<Vec<u8>, ExternalError> {
        let digest = self.algorithm.hash().digest(signed_attributes);
        Ok(match &self.key.0 {
            KeyInner::P256(k) => {
                let sig: p256::ecdsa::Signature = k.sign_prehash(&digest)?;
                let (r, s) = sig.split_bytes();
                ecdsa_der(&r, &s)
            }
            KeyInner::P384(k) => {
                let sig: p384::ecdsa::Signature = k.sign_prehash(&digest)?;
                let (r, s) = sig.split_bytes();
                ecdsa_der(&r, &s)
            }
            KeyInner::Rsa(k) => k.sign_with_rng(&mut getrandom::SysRng, rsa::Pss::<sha2::Sha256>::new(), &digest)?,
        })
    }
}

/// `Ecdsa-Sig-Value` in DER.
fn ecdsa_der(r: &[u8], s: &[u8]) -> Vec<u8> {
    der::seq(&[&der::unsigned_int(r), &der::unsigned_int(s)])
}

// ---------------------------------------------------------------------------
// Building

/// What signs a payload: checked against the profile before the checks of
/// signing run.
pub(crate) struct Builder<'s, 'o> {
    signer: &'s dyn CmsSigner,
    algorithm: CmsAlgorithm,
    certs: Vec<Certificate>,
    options: CmsSignOptions<'o>,
}

/// A refused signature or signer: [`Error::Signing`].
fn refused(message: impl Into<String>) -> Error {
    Error::Signing(message.into())
}

impl<'s, 'o> Builder<'s, 'o> {
    /// Checks the signer against the profile.
    pub(crate) fn new(signer: &'s dyn CmsSigner, options: CmsSignOptions<'o>) -> Result<Self> {
        let algorithm = signer.algorithm();
        let certs = signer.certificates();
        if certs.is_empty() || certs.len() > MAX_CMS_CERTS {
            return Err(refused(format!("a CMS signer needs 1 to {MAX_CMS_CERTS} certificates")));
        }
        for (i, cert) in certs.iter().enumerate() {
            if certs[..i].contains(cert) {
                return Err(refused("a CMS certificate is there twice"));
            }
        }
        if !certs[0].public_key().fits(algorithm.kind()) {
            return Err(refused(format!("{algorithm} does not fit the signer's key")));
        }
        if !options.tsa_anchors.is_empty() && options.time.is_none() {
            return Err(Error::InvalidArgument("CmsSignOptions with TSA anchors needs a time".into()));
        }
        Ok(Builder { signer, algorithm, certs, options })
    }

    /// The DER of the SignedData over `payload` (README 2.10).
    pub(crate) fn build(&self, payload: &[u8]) -> Result<Vec<u8>> {
        let (hash, leaf) = (self.algorithm.hash(), &self.certs[0]);
        let ess_hash = CmsHash::Sha256.digest(leaf.der());
        let mut attrs = vec![
            attribute(OID_CONTENT_TYPE, &der::oid(OID_DATA)),
            attribute(OID_MESSAGE_DIGEST, &der::octets(&hash.digest(payload))),
            attribute(OID_SIGNING_CERT_V2, &der::seq(&[&der::seq(&[&der::seq(&[&der::octets(&ess_hash)])])])),
        ];
        if let Some(ms) = self.options.signing_time {
            let t = der::time(ms.div_euclid(1000) * 1000)
                .ok_or_else(|| Error::InvalidArgument("the signing time is outside the years 0 to 9999".into()))?;
            attrs.push(attribute(OID_SIGNING_TIME, &t));
        }
        let parts: Vec<&[u8]> = attrs.iter().map(Vec::as_slice).collect();
        let signed = der::set_of(&parts);
        let raw = self.signer.sign_cms(&signed).map_err(Error::Signer)?;
        if !leaf.public_key().verify(self.algorithm.kind(), hash, &signed, &raw) {
            return Err(refused("the CMS signer's signature does not verify with its certificate"));
        }
        let serial = der::tlv(der::INTEGER, &[leaf.serial_number()]);
        let mut unsigned = Vec::new();
        if let Some(timestamper) = &self.options.timestamper {
            let token = timestamper(&hash.digest(&raw), hash).map_err(Error::Signer)?;
            check_token(&token, &raw, &self.options)?;
            unsigned = der::tlv(der::context(1), &[&attribute(OID_TIME_STAMP_TOKEN, &token)]);
        }
        let mut signed_implicit = signed.clone();
        signed_implicit[0] = der::context(0);
        let digest_alg = der::seq(&[&der::oid(hash.oid())]);
        let signer_info = der::seq(&[
            &der::int(1),
            &der::seq(&[leaf.issuer(), &serial]),
            &digest_alg,
            &signed_implicit,
            &sig_alg_id(self.algorithm),
            &der::octets(&raw),
            &unsigned,
        ]);
        let raws: Vec<&[u8]> = self.certs.iter().map(Certificate::der).collect();
        let sd = der::seq(&[
            &der::int(1),
            &der::set_of(&[&digest_alg]),
            &der::seq(&[&der::oid(OID_DATA)]),
            &der::tlv(der::context(0), &der::sort_der(&raws)),
            &der::set_of(&[&signer_info]),
        ]);
        let out = der::seq(&[&der::oid(OID_SIGNED_DATA), &der::tlv(der::context(0), &[&sd])]);
        if out.len() > MAX_CMS_BYTES {
            if !unsigned.is_empty() {
                return Err(fail(
                    Code::InvalidTimestamp,
                    format!("with the timestamp the SignedData would be longer than {MAX_CMS_BYTES} bytes"),
                ));
            }
            return Err(refused(format!("the SignedData would be longer than {MAX_CMS_BYTES} bytes")));
        }
        Ok(out)
    }
}

fn attribute(oid: &[u8], value: &[u8]) -> Vec<u8> {
    der::seq(&[&der::oid(oid), &der::set_of(&[value])])
}

/// The signatureAlgorithm of a SignerInfo: ECDSA without parameters (RFC
/// 5758), PKCS #1 v1.5 with NULL, PSS with its parameters spelled out (RFC
/// 4055): the hash, MGF1 with the same hash, a salt as long as the hash.
fn sig_alg_id(a: CmsAlgorithm) -> Vec<u8> {
    let h = a.hash();
    match a.kind() {
        SigKind::Ecdsa => der::seq(&[&der::oid(h.ecdsa_oid())]),
        SigKind::Pkcs1 => der::seq(&[&der::oid(h.rsa_oid()), &der::DER_NULL]),
        SigKind::Pss => {
            let hash = der::seq(&[&der::oid(h.oid()), &der::DER_NULL]);
            let params = der::seq(&[
                &der::tlv(der::context(0), &[&hash]),
                &der::tlv(der::context(1), &[&der::seq(&[&der::oid(OID_MGF1), &hash])]),
                &der::tlv(der::context(2), &[&der::int(h.size() as u64)]),
            ]);
            der::seq(&[&der::oid(OID_RSA_PSS), &params])
        }
    }
}

/// Checks a timestamp token over the signature value `sig` as verifying
/// would: it decodes, holds at most 8 certificates, is in the profile,
/// verifies, and, with TSA anchors, the TSA's path reaches one, keeps the
/// rules and is valid at the options' time.
fn check_token(token: &[u8], sig: &[u8], options: &CmsSignOptions<'_>) -> Result<()> {
    let bad = |why: &str| fail(Code::InvalidTimestamp, format!("the timestamp token {why}"));
    let sd = decode_content_info(token, true).ok_or_else(|| bad("does not decode"))?;
    if sd.n_certs > MAX_CMS_CERTS {
        return Err(bad(&format!("has more than {MAX_CMS_CERTS} certificates")));
    }
    let p = check_profile(&sd, true).ok_or_else(|| bad("is outside the profile"))?;
    let tst = sd.tst.as_ref().expect("checked by the profile");
    if !p.verifies(sd.e_content.unwrap_or_default()) || tst.imprint != p.imprint_hash.digest(sig).as_slice() {
        return Err(bad("does not verify"));
    }
    if !options.tsa_anchors.is_empty() {
        let (path, ok) = build_path(&options.tsa_anchors, &p.certs, &p.leaf);
        let time = options.time.expect("checked with the signer");
        if !ok || !path_allowed(&path, true) || path_time_status(&path, time).is_some() {
            return Err(bad("has no valid path to a TSA anchor"));
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Decoding: what does not decode is CORRUPT

#[derive(Clone, Copy)]
struct AlgorithmId<'a> {
    oid: &'a [u8],
    /// The parameters' whole element; `None` if absent.
    params: Option<&'a [u8]>,
}

struct Attribute<'a> {
    oid: &'a [u8],
    /// Each value's whole element.
    values: Vec<&'a [u8]>,
}

struct SignerInfo<'a> {
    version: i64,
    /// `sid` is issuerAndSerialNumber.
    by_issuer: bool,
    issuer: &'a [u8],
    serial: &'a [u8],
    digest_alg: AlgorithmId<'a>,
    /// The `[0]` signed attributes as stored; `None` if absent.
    signed_raw: Option<&'a [u8]>,
    signed: Vec<Attribute<'a>>,
    sig_alg: AlgorithmId<'a>,
    signature: &'a [u8],
    unsigned: Vec<Attribute<'a>>,
}

struct SignedData<'a> {
    version: i64,
    digest_algs: Vec<AlgorithmId<'a>>,
    e_content_type: &'a [u8],
    e_content: Option<&'a [u8]>,
    has_cert_field: bool,
    certs: Vec<Certificate>,
    /// Certificate choices other than plain certificates.
    other_choices: bool,
    n_certs: usize,
    has_crls: bool,
    signers: Vec<SignerInfo<'a>>,
    /// The timestamp tokens in the first SignerInfo's unsigned attributes.
    tokens: Vec<SignedData<'a>>,
    /// A token's TSTInfo.
    tst: Option<TstInfo<'a>>,
}

struct TstInfo<'a> {
    version: i64,
    imprint_alg: AlgorithmId<'a>,
    imprint: &'a [u8],
    gen_time: i64,
}

fn decode_content_info(input: &[u8], token: bool) -> Option<SignedData<'_>> {
    let mut input = Reader::new(input);
    let mut ci = Reader::new(input.read(der::SEQUENCE)?);
    if !input.is_empty() || ci.read_oid()? != OID_SIGNED_DATA {
        return None;
    }
    let mut content = Reader::new(ci.read(der::context(0))?);
    if !ci.is_empty() {
        return None;
    }
    let mut sd_in = Reader::new(content.read(der::SEQUENCE)?);
    if !content.is_empty() {
        return None;
    }
    let version = sd_in.read_i64()?;
    let mut set = Reader::new(sd_in.read(der::SET)?);
    let mut digest_algs = Vec::new();
    while !set.is_empty() {
        digest_algs.push(read_algorithm(&mut set)?);
    }
    let mut encap = Reader::new(sd_in.read(der::SEQUENCE)?);
    let e_content_type = encap.read_oid()?;
    let mut e_content = None;
    if !encap.is_empty() {
        let mut explicit = Reader::new(encap.read(der::context(0))?);
        let octets = explicit.read(der::OCTET_STRING)?;
        if !explicit.is_empty() || !encap.is_empty() {
            return None;
        }
        e_content = Some(octets);
    }
    let mut sd = SignedData {
        version,
        digest_algs,
        e_content_type,
        e_content,
        has_cert_field: false,
        certs: Vec::new(),
        other_choices: false,
        n_certs: 0,
        has_crls: false,
        signers: Vec::new(),
        tokens: Vec::new(),
        tst: None,
    };
    if sd_in.peek(der::context(0)) {
        let mut certs = Reader::new(sd_in.read(der::context(0))?);
        sd.has_cert_field = true;
        while !certs.is_empty() {
            let (tag, elem, _) = certs.read_any()?;
            sd.n_certs += 1;
            if tag != der::SEQUENCE {
                sd.other_choices = true;
                continue;
            }
            sd.certs.push(Certificate::parse(elem)?);
        }
    }
    if sd_in.peek(der::context(1)) {
        sd_in.read(der::context(1))?;
        sd.has_crls = true;
    }
    let mut infos = Reader::new(sd_in.read(der::SET)?);
    if !sd_in.is_empty() {
        return None;
    }
    while !infos.is_empty() {
        sd.signers.push(decode_signer_info(&mut infos)?);
    }
    if token {
        if let (Some(content), true) = (sd.e_content, sd.e_content_type == OID_TST_INFO) {
            sd.tst = Some(decode_tst_info(content)?);
        }
        return Some(sd);
    }
    // the timestamp tokens of the first SignerInfo
    let mut tokens = Vec::new();
    if let Some(first) = sd.signers.first() {
        for a in first.unsigned.iter().filter(|a| a.oid == OID_TIME_STAMP_TOKEN) {
            for v in &a.values {
                tokens.push(decode_content_info(v, true)?);
            }
        }
    }
    sd.tokens = tokens;
    Some(sd)
}

/// An AlgorithmIdentifier: the OID and at most one parameters element.
fn read_algorithm<'a>(r: &mut Reader<'a>) -> Option<AlgorithmId<'a>> {
    let mut seq = Reader::new(r.read(der::SEQUENCE)?);
    let oid = seq.read_oid()?;
    let mut params = None;
    if !seq.is_empty() {
        let (_, p, _) = seq.read_any()?;
        if !seq.is_empty() {
            return None;
        }
        params = Some(p);
    }
    Some(AlgorithmId { oid, params })
}

fn decode_signer_info<'a>(r: &mut Reader<'a>) -> Option<SignerInfo<'a>> {
    let mut seq = Reader::new(r.read(der::SEQUENCE)?);
    let version = seq.read_i64()?;
    let (mut by_issuer, mut issuer, mut serial): (bool, &[u8], &[u8]) = (false, &[], &[]);
    if seq.peek(der::SEQUENCE) {
        let mut ias = Reader::new(seq.read(der::SEQUENCE)?);
        issuer = ias.read_element(der::SEQUENCE)?;
        serial = ias.read_integer_bytes()?;
        if !ias.is_empty() {
            return None;
        }
        by_issuer = true;
    } else if seq.peek(der::context_primitive(0)) {
        seq.read(der::context_primitive(0))?;
    } else {
        return None;
    }
    let digest_alg = read_algorithm(&mut seq)?;
    let (mut signed_raw, mut signed) = (None, Vec::new());
    if seq.peek(der::context(0)) {
        let raw = seq.read_element(der::context(0))?;
        signed_raw = Some(raw);
        signed = decode_attributes(raw, der::context(0))?;
    }
    let sig_alg = read_algorithm(&mut seq)?;
    let signature = seq.read(der::OCTET_STRING)?;
    let mut unsigned = Vec::new();
    if seq.peek(der::context(1)) {
        let raw = seq.read_element(der::context(1))?;
        unsigned = decode_attributes(raw, der::context(1))?;
    }
    if !seq.is_empty() {
        return None;
    }
    Some(SignerInfo {
        version,
        by_issuer,
        issuer,
        serial,
        digest_alg,
        signed_raw,
        signed,
        sig_alg,
        signature,
        unsigned,
    })
}

fn decode_attributes(raw: &[u8], tag: u8) -> Option<Vec<Attribute<'_>>> {
    let mut set = Reader::new(Reader::new(raw).read(tag)?);
    let mut attrs = Vec::new();
    while !set.is_empty() {
        let mut seq = Reader::new(set.read(der::SEQUENCE)?);
        let oid = seq.read_oid()?;
        let mut values_in = Reader::new(seq.read(der::SET)?);
        if !seq.is_empty() {
            return None;
        }
        let mut values = Vec::new();
        while !values_in.is_empty() {
            let (_, v, _) = values_in.read_any()?;
            values.push(v);
        }
        attrs.push(Attribute { oid, values });
    }
    Some(attrs)
}

fn decode_tst_info(input: &[u8]) -> Option<TstInfo<'_>> {
    let mut input = Reader::new(input);
    let mut seq = Reader::new(input.read(der::SEQUENCE)?);
    if !input.is_empty() {
        return None;
    }
    let version = seq.read_i64()?;
    seq.read_oid()?; // the policy
    let mut imprint = Reader::new(seq.read(der::SEQUENCE)?);
    let imprint_alg = read_algorithm(&mut imprint)?;
    let octets = imprint.read(der::OCTET_STRING)?;
    if !imprint.is_empty() {
        return None;
    }
    seq.read(der::INTEGER)?; // the serial number
    let gen_time = parse_generalized_time(seq.read(der::GENERALIZED_TIME)?)?;
    Some(TstInfo { version, imprint_alg, imprint: octets, gen_time })
}

/// `YYYYMMDDHHMMSS[.f…]Z`, as RFC 3161 allows; the fraction is cut to
/// milliseconds.
fn parse_generalized_time(s: &[u8]) -> Option<i64> {
    if s.len() < 15 || s[s.len() - 1] != b'Z' {
        return None;
    }
    let mut whole = s[..14].to_vec();
    whole.push(b'Z');
    let t = der::parse_time(&whole, 4, true)?;
    let frac = &s[14..s.len() - 1];
    if frac.is_empty() {
        return Some(t);
    }
    if frac.len() < 2 || frac[0] != b'.' || frac[frac.len() - 1] == b'0' {
        return None;
    }
    let digits = &frac[1..];
    if !digits.iter().all(u8::is_ascii_digit) {
        return None;
    }
    let ms = digits.iter().chain(b"00").take(3).fold(0i64, |n, &d| n * 10 + i64::from(d - b'0'));
    Some(t + ms)
}

// ---------------------------------------------------------------------------
// The profile: what is outside it is UNSUPPORTED_VERSION

/// What the profile check finds in a SignedData.
struct Profiled<'a> {
    leaf: Certificate,
    kind: SigKind,
    hash: CmsHash,
    signed_raw: &'a [u8],
    signature: &'a [u8],
    /// The message-digest attribute.
    digest: &'a [u8],
    /// signing-certificate-v2.
    ess_hash: CmsHash,
    ess_cert_hash: &'a [u8],
    signing_time: Option<i64>,
    /// The timestamp token's, with its content and TSTInfo.
    token: Option<Box<Profiled<'a>>>,
    token_content: &'a [u8],
    token_imprint: &'a [u8],
    token_gen_time: i64,
    /// The token's TSTInfo.
    imprint_hash: CmsHash,
    certs: Vec<Certificate>,
}

fn check_profile<'a>(sd: &SignedData<'a>, token: bool) -> Option<Profiled<'a>> {
    let (want_version, want_type) = if token { (3, OID_TST_INFO) } else { (1, OID_DATA) };
    if sd.version != want_version
        || sd.e_content_type != want_type
        || sd.e_content.is_some() != token
        || !sd.has_cert_field
        || sd.other_choices
        || sd.has_crls
        || sd.signers.len() != 1
        || sd.digest_algs.len() != 1
    {
        return None;
    }
    let si = &sd.signers[0];
    let signed_raw = si.signed_raw?;
    if si.version != 1 || !si.by_issuer {
        return None;
    }
    let hash = plain_hash(si.digest_alg)?;
    if sd.digest_algs[0].oid != si.digest_alg.oid || !null_or_absent(sd.digest_algs[0].params) {
        return None;
    }
    let leaf = sd.certs.iter().find(|c| c.issuer() == si.issuer && c.serial_number() == si.serial)?.clone();
    let kind = signature_kind(si.sig_alg, hash)?;
    if !leaf.public_key().fits(kind) {
        return None;
    }
    let mut p = Profiled {
        leaf,
        kind,
        hash,
        signed_raw,
        signature: si.signature,
        digest: &[],
        ess_hash: CmsHash::Sha256,
        ess_cert_hash: &[],
        signing_time: None,
        token: None,
        token_content: &[],
        token_imprint: &[],
        token_gen_time: 0,
        imprint_hash: CmsHash::Sha256,
        certs: sd.certs.clone(),
    };
    // the signed attributes: each type once, with one value
    let (mut has_type, mut has_digest, mut has_ess) = (false, false, false);
    for (i, a) in si.signed.iter().enumerate() {
        if si.signed[..i].iter().any(|b| b.oid == a.oid) {
            return None;
        }
        let one = || if a.values.len() == 1 { Some(Reader::new(a.values[0])) } else { None };
        if a.oid == OID_CONTENT_TYPE {
            let mut v = one()?;
            if v.read_oid()? != want_type || !v.is_empty() {
                return None;
            }
            has_type = true;
        } else if a.oid == OID_MESSAGE_DIGEST {
            let mut v = one()?;
            p.digest = v.read(der::OCTET_STRING)?;
            if !v.is_empty() {
                return None;
            }
            has_digest = true;
        } else if a.oid == OID_SIGNING_CERT_V2 && !token {
            let v = one()?;
            (p.ess_hash, p.ess_cert_hash) = read_ess(v)?;
            has_ess = true;
        } else if a.oid == OID_SIGNING_TIME && !token {
            let mut v = one()?;
            let t = if v.peek(der::UTC_TIME) { v.read_utc_time()? } else { v.read_generalized_time()? };
            if !v.is_empty() {
                return None;
            }
            p.signing_time = Some(t);
        }
    }
    if !has_type || !has_digest || (!token && !has_ess) {
        return None;
    }
    if token {
        let tst = sd.tst.as_ref()?;
        if tst.version != 1 {
            return None;
        }
        p.imprint_hash = plain_hash(tst.imprint_alg)?;
        return Some(p);
    }
    // unsigned attributes: none, or one timestamp token
    if !si.unsigned.is_empty() {
        if si.unsigned.len() != 1 || si.unsigned[0].oid != OID_TIME_STAMP_TOKEN || sd.tokens.len() != 1 {
            return None;
        }
        let data = &sd.tokens[0];
        let t = check_profile(data, true)?;
        let tst = data.tst.as_ref().expect("checked by the profile");
        p.token_content = data.e_content.unwrap_or_default();
        p.token_imprint = tst.imprint;
        p.token_gen_time = tst.gen_time;
        p.token = Some(Box::new(t));
    }
    Some(p)
}

/// signing-certificate-v2: the first ESSCertIDv2's hash algorithm (SHA-256
/// if absent) and hash.
fn read_ess(mut v: Reader<'_>) -> Option<(CmsHash, &[u8])> {
    let mut sc = Reader::new(v.read(der::SEQUENCE)?);
    if !v.is_empty() {
        return None;
    }
    let mut ids = Reader::new(sc.read(der::SEQUENCE)?);
    let mut id = Reader::new(ids.read(der::SEQUENCE)?);
    let mut hash = CmsHash::Sha256;
    if id.peek(der::SEQUENCE) {
        hash = plain_hash(read_algorithm(&mut id)?)?;
    }
    Some((hash, id.read(der::OCTET_STRING)?))
}

/// SHA-256, SHA-384 or SHA-512 with absent or NULL parameters.
fn plain_hash(a: AlgorithmId<'_>) -> Option<CmsHash> {
    let h = CmsHash::from_oid(a.oid, &HASH_OIDS)?;
    null_or_absent(a.params).then_some(h)
}

fn null_or_absent(params: Option<&[u8]>) -> bool {
    params.is_none_or(|p| p == der::DER_NULL)
}

/// Checks a signatureAlgorithm against the digest algorithm `h`.
fn signature_kind(a: AlgorithmId<'_>, h: CmsHash) -> Option<SigKind> {
    if let Some(eh) = CmsHash::from_oid(a.oid, &x509::ECDSA_OIDS) {
        return (eh == h && a.params.is_none()).then_some(SigKind::Ecdsa);
    }
    if let Some(rh) = CmsHash::from_oid(a.oid, &x509::RSA_OIDS) {
        return (rh == h && null_or_absent(a.params)).then_some(SigKind::Pkcs1);
    }
    if a.oid == OID_RSA {
        return null_or_absent(a.params).then_some(SigKind::Pkcs1);
    }
    if a.oid != OID_RSA_PSS {
        return None;
    }
    // RSASSA-PSS-params: the hash, MGF1 with the same hash, a salt as long as
    // the hash, the trailer field 1
    let mut input = Reader::new(a.params?);
    let mut seq = Reader::new(input.read(der::SEQUENCE)?);
    if !input.is_empty() {
        return None;
    }
    let mut e = Reader::new(seq.read(der::context(0))?);
    if plain_hash(read_algorithm(&mut e)?)? != h || !e.is_empty() {
        return None;
    }
    let mut e = Reader::new(seq.read(der::context(1))?);
    let mut mgf = Reader::new(e.read(der::SEQUENCE)?);
    if !e.is_empty() || mgf.read_oid()? != OID_MGF1 {
        return None;
    }
    if plain_hash(read_algorithm(&mut mgf)?)? != h || !mgf.is_empty() {
        return None;
    }
    let mut e = Reader::new(seq.read(der::context(2))?);
    if e.read_i64()? != h.size() as i64 || !e.is_empty() {
        return None;
    }
    if seq.peek(der::context(3)) {
        let mut e = Reader::new(seq.read(der::context(3))?);
        if e.read_i64()? != 1 || !e.is_empty() {
            return None;
        }
    }
    seq.is_empty().then_some(SigKind::Pss)
}

impl Profiled<'_> {
    /// Checks the cryptography over `content`.
    fn verifies(&self, content: &[u8]) -> bool {
        let mut signed = self.signed_raw.to_vec();
        signed[0] = der::SET;
        self.digest == self.hash.digest(content).as_slice()
            && self.leaf.public_key().verify(self.kind, self.hash, &signed, self.signature)
    }
}

// ---------------------------------------------------------------------------
// Certification paths

/// Builds a path greedily, without backtracking: from the last certificate,
/// the first anchor that issued it ends the path; else the first
/// certificate of `pool` that issued it and is not on the path yet comes
/// next. At most 6 certificates with the anchor. The flag is false if no
/// anchor was reached; the path is then as far as it got.
fn build_path(anchors: &[Certificate], pool: &[Certificate], leaf: &Certificate) -> (Vec<Certificate>, bool) {
    let mut path = vec![leaf.clone()];
    while path.len() < MAX_CHAIN_CERTS {
        let last = path.last().expect("not empty").clone();
        if let Some(a) = anchors.iter().find(|a| last.issued_by(a)) {
            path.push(a.clone());
            return (path, true);
        }
        let Some(next) = pool.iter().find(|p| !path.contains(p) && last.issued_by(p)) else {
            return (path, false);
        };
        path.push(next.clone());
    }
    (path, false)
}

/// Checks the constraints of a path, anchor last (of which only name and key
/// count).
fn path_allowed(path: &[Certificate], tsa: bool) -> bool {
    let leaf = &path[0];
    let usage = if tsa {
        leaf.time_stamping()
    } else {
        !leaf.has_key_usage() || leaf.key_usage() & (KEY_USAGE_DIGITAL_SIGNATURE | KEY_USAGE_CONTENT_COMMITMENT) != 0
    };
    if !usage || leaf.unknown_critical() {
        return false;
    }
    for (i, c) in path[1..path.len() - 1].iter().enumerate() {
        let (valid, is_ca, max_path_len) = c.basic_constraints();
        let cert_sign = !c.has_key_usage() || c.key_usage() & KEY_USAGE_CERT_SIGN != 0;
        if !valid || !is_ca || !cert_sign || c.unknown_critical() || (max_path_len >= 0 && i as i64 > max_path_len) {
            return false;
        }
    }
    true
}

/// `None` if every certificate but the anchor is valid at `t` (both ends
/// included, in milliseconds); else, for the first that is not, from the
/// end certificate up, not yet valid or expired by the side `t` falls on.
fn path_time_status(path: &[Certificate], t: i64) -> Option<SignatureStatus> {
    for c in &path[..path.len() - 1] {
        if t < c.not_before() {
            return Some(SignatureStatus::NotYetValid);
        }
        if t > c.not_after() {
            return Some(SignatureStatus::Expired);
        }
    }
    None
}

// ---------------------------------------------------------------------------
// Verifying

/// Verifies a stored SignedData over `payload` in the order of README 2.10
/// (`spec/Amqhora/Signatures.lean`, `State.cmsStatus`). `now` compares the
/// payload with the container, for a signature that is correct.
pub(crate) fn verify_cms(
    der_bytes: &[u8],
    payload: &[u8],
    options: &VerifyOptions,
    now: impl FnOnce() -> Result<SignatureStatus>,
) -> Result<Verification> {
    // 1. CORRUPT: size, decoding, number of certificates
    if der_bytes.len() > MAX_CMS_BYTES {
        return Err(fail(Code::Corrupt, format!("the CMS signature is longer than {MAX_CMS_BYTES} bytes")));
    }
    let sd = decode_content_info(der_bytes, false)
        .ok_or_else(|| fail(Code::Corrupt, "the CMS signature does not decode"))?;
    if sd.n_certs > MAX_CMS_CERTS || sd.tokens.iter().any(|t| t.n_certs > MAX_CMS_CERTS) {
        return Err(fail(Code::Corrupt, format!("the CMS signature has more than {MAX_CMS_CERTS} certificates")));
    }
    // 2. UNSUPPORTED_VERSION: the profile
    let p = check_profile(&sd, false).ok_or_else(|| {
        fail(Code::UnsupportedVersion, "the CMS signature is outside the profile this library supports")
    })?;
    let mut res = Verification::of(SignatureStatus::Invalid);
    res.signer = Some(p.leaf.clone());
    res.signing_time = p.signing_time;
    // 3. invalid: the cryptography, then the payload against the container
    if !p.verifies(payload) || p.ess_cert_hash != p.ess_hash.digest(p.leaf.der()).as_slice() {
        return Ok(res);
    }
    if let Some(t) = &p.token {
        res.timestamp = Some(p.token_gen_time);
        if !t.verifies(p.token_content) || p.token_imprint != t.imprint_hash.digest(p.signature).as_slice() {
            return Ok(res);
        }
    }
    let status = now()?;
    if status == SignatureStatus::Invalid {
        return Ok(res);
    }
    // 4. untrusted: the signer's path, then the TSA's
    res.status = SignatureStatus::Untrusted;
    let (path, ok) = build_path(&options.anchors, &p.certs, &p.leaf);
    res.chain = path.clone();
    if !ok || !path_allowed(&path, false) {
        return Ok(res);
    }
    res.validated_at = options.time;
    if let Some(t) = &p.token {
        let (tsa_path, ok) = build_path(&options.anchors, &t.certs, &t.leaf);
        res.tsa_chain = tsa_path.clone();
        if !ok || !path_allowed(&tsa_path, true) {
            return Ok(res);
        }
        // 5. not_yet_valid or expired: the TSA's path at the caller's time,
        // then the signer's at genTime
        if let Some(st) = path_time_status(&tsa_path, options.time.unwrap_or_default()) {
            res.status = st;
            return Ok(res);
        }
        res.validated_at = res.timestamp;
    }
    res.status = status;
    if let Some(st) = path_time_status(&path, res.validated_at.unwrap_or_default()) {
        res.status = st;
    }
    Ok(res)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generalized_time_of_a_token() {
        let t = parse_generalized_time(b"20240601000000Z").unwrap();
        assert_eq!(parse_generalized_time(b"20240601000000.5Z"), Some(t + 500));
        assert_eq!(parse_generalized_time(b"20240601000000.1239Z"), Some(t + 123));
        for bad in [&b"20240601000000.50Z"[..], b"20240601000000.Z", b"20240601000000", b"20240601000000+0100"] {
            assert_eq!(parse_generalized_time(bad), None, "{}", String::from_utf8_lossy(bad));
        }
    }

    #[test]
    fn algorithms_by_name() {
        for a in CmsAlgorithm::ALL {
            assert_eq!(CmsAlgorithm::parse(a.as_str()), Some(a));
        }
        assert_eq!(CmsAlgorithm::parse("ecdsa-sha1"), None);
    }
}
