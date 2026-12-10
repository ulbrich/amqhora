//! X.509 certificates for CMS signatures (README 2.10): a port of what Go's
//! `crypto/x509.ParseCertificate` accepts, so that a certificate decodes, or
//! does not, the same in every implementation, and the few fields the
//! profile and the path rules need.

use std::fmt;
use std::sync::Arc;

use p256::ecdsa::signature::hazmat::PrehashVerifier;
use rsa::traits::SignatureScheme;
use rsa::{BoxedUint, Pkcs1v15Sign, Pss};
use sha2::{Digest, Sha256, Sha384, Sha512};

use crate::der::{self, Reader};
use crate::error::{Error, Result};

// ---------------------------------------------------------------------------
// Object identifiers, as content bytes

pub(crate) const OID_RSA: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01];
pub(crate) const OID_RSA_PSS: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0a];
pub(crate) const OID_MGF1: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x08];
const OID_EC_PUBLIC_KEY: &[u8] = &[0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01];
const OID_DSA: &[u8] = &[0x2a, 0x86, 0x48, 0xce, 0x38, 0x04, 0x01];
const OID_ED25519: &[u8] = &[0x2b, 0x65, 0x70];
const OID_MLDSA: [&[u8]; 3] = [
    &[0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x11],
    &[0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x12],
    &[0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x13],
];
const MLDSA_KEY_SIZES: [usize; 3] = [1312, 1952, 2592];
const OID_P224: &[u8] = &[0x2b, 0x81, 0x04, 0x00, 0x21];
const OID_P256: &[u8] = &[0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07];
const OID_P384: &[u8] = &[0x2b, 0x81, 0x04, 0x00, 0x22];
const OID_P521: &[u8] = &[0x2b, 0x81, 0x04, 0x00, 0x23];
const OID_TIME_STAMPING: &[u8] = &[0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x08];
const OID_AUTHORITY_INFO_ACCESS: &[u8] = &[0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x01, 0x01];
const OID_COMMON_NAME: &[u8] = &[0x55, 0x04, 0x03];
/// The extensions of the arc 2.5.29 (`id-ce`): the prefix of their OIDs.
const OID_ID_CE: &[u8] = &[0x55, 0x1d];

/// SHA-256, SHA-384, SHA-512.
pub(crate) const HASH_OIDS: [&[u8]; 3] = [
    &[0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01],
    &[0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x02],
    &[0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x03],
];
/// ecdsa-with-SHA256, -SHA384, -SHA512.
pub(crate) const ECDSA_OIDS: [&[u8]; 3] = [
    &[0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02],
    &[0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x03],
    &[0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x04],
];
/// sha256WithRSAEncryption, sha384…, sha512….
pub(crate) const RSA_OIDS: [&[u8]; 3] = [
    &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b],
    &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0c],
    &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0d],
];

/// The extensions a certificate may mark critical (README 2.10): key usage,
/// subject alternative name, basic constraints, certificate policies,
/// extended key usage.
const KNOWN_CRITICAL: [&[u8]; 5] =
    [&[0x55, 0x1d, 0x0f], &[0x55, 0x1d, 0x11], &[0x55, 0x1d, 0x13], &[0x55, 0x1d, 0x20], &[0x55, 0x1d, 0x25]];
const OID_KEY_USAGE: &[u8] = &[0x55, 0x1d, 0x0f];

// ---------------------------------------------------------------------------
// Hashes and signature kinds

/// A hash of the CMS profile.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum CmsHash {
    /// SHA-256.
    Sha256,
    /// SHA-384.
    Sha384,
    /// SHA-512.
    Sha512,
}

impl CmsHash {
    pub(crate) const ALL: [CmsHash; 3] = [CmsHash::Sha256, CmsHash::Sha384, CmsHash::Sha512];

    /// The length of a hash in bytes.
    pub fn size(self) -> usize {
        match self {
            CmsHash::Sha256 => 32,
            CmsHash::Sha384 => 48,
            CmsHash::Sha512 => 64,
        }
    }

    /// The hash of `data`.
    pub fn digest(self, data: &[u8]) -> Vec<u8> {
        match self {
            CmsHash::Sha256 => Sha256::digest(data).to_vec(),
            CmsHash::Sha384 => Sha384::digest(data).to_vec(),
            CmsHash::Sha512 => Sha512::digest(data).to_vec(),
        }
    }

    fn index(self) -> usize {
        match self {
            CmsHash::Sha256 => 0,
            CmsHash::Sha384 => 1,
            CmsHash::Sha512 => 2,
        }
    }

    pub(crate) fn oid(self) -> &'static [u8] {
        HASH_OIDS[self.index()]
    }

    pub(crate) fn ecdsa_oid(self) -> &'static [u8] {
        ECDSA_OIDS[self.index()]
    }

    pub(crate) fn rsa_oid(self) -> &'static [u8] {
        RSA_OIDS[self.index()]
    }

    /// The hash whose OID is in `table` at the same place.
    pub(crate) fn from_oid(oid: &[u8], table: &[&[u8]; 3]) -> Option<CmsHash> {
        table.iter().position(|o| *o == oid).map(|i| CmsHash::ALL[i])
    }
}

/// How a signature is made: ECDSA, RSA with PKCS #1 v1.5 or with PSS.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum SigKind {
    Ecdsa,
    Pkcs1,
    Pss,
}

// ---------------------------------------------------------------------------
// Public keys

/// A certificate's public key, as far as Go parses it.
#[derive(Clone)]
pub(crate) enum PublicKey {
    /// RSA: the modulus (big-endian, no leading zeros) and the exponent.
    Rsa {
        n: Vec<u8>,
        e: i64,
    },
    P256(p256::ecdsa::VerifyingKey),
    P384(p384::ecdsa::VerifyingKey),
    /// Keys Go parses but the profile does not use: P-224, P-521, Ed25519,
    /// ML-DSA, DSA; and algorithms Go does not know.
    Other,
}

impl PublicKey {
    fn rsa_bits(n: &[u8]) -> usize {
        match n.first() {
            None => 0,
            Some(&first) => n.len() * 8 - first.leading_zeros() as usize,
        }
    }

    /// Whether the key is in the profile for `kind`: ECDSA on P-256 or
    /// P-384, RSA of 2,048 to 8,192 bits.
    pub(crate) fn fits(&self, kind: SigKind) -> bool {
        match self {
            PublicKey::P256(_) | PublicKey::P384(_) => kind == SigKind::Ecdsa,
            PublicKey::Rsa { n, .. } => {
                let bits = Self::rsa_bits(n);
                kind != SigKind::Ecdsa && (2048..=8192).contains(&bits)
            }
            PublicKey::Other => false,
        }
    }

    pub(crate) fn is_rsa(&self) -> bool {
        matches!(self, PublicKey::Rsa { .. })
    }

    /// Whether `sig` is a signature of `message` with this key, as Go's
    /// `ecdsa.VerifyASN1`, `rsa.VerifyPKCS1v15` and `rsa.VerifyPSS` (salt
    /// as long as the hash) decide.
    pub(crate) fn verify(&self, kind: SigKind, hash: CmsHash, message: &[u8], sig: &[u8]) -> bool {
        let digest = hash.digest(message);
        match (self, kind) {
            (PublicKey::P256(k), SigKind::Ecdsa) => ecdsa_scalars::<32>(sig).is_some_and(|(r, s)| {
                p256::ecdsa::Signature::from_scalars(r, s).is_ok_and(|sig| k.verify_prehash(&digest, &sig).is_ok())
            }),
            (PublicKey::P384(k), SigKind::Ecdsa) => ecdsa_scalars::<48>(sig).is_some_and(|(r, s)| {
                p384::ecdsa::Signature::from_scalars(r, s).is_ok_and(|sig| k.verify_prehash(&digest, &sig).is_ok())
            }),
            (PublicKey::Rsa { n, e }, SigKind::Pkcs1 | SigKind::Pss) => {
                // Go's crypto/rsa: an odd modulus, an odd exponent of 3 to 2^31 - 1
                if *e < 2 || e & 1 == 0 || *e > (1 << 31) - 1 || n.last().is_none_or(|b| b & 1 == 0) {
                    return false;
                }
                let bits = Self::rsa_bits(n) as u32;
                let Ok(key) = rsa::PublicKey::new_with_size_limits(
                    BoxedUint::from_be_slice(n, bits).expect("fits"),
                    BoxedUint::from(*e as u64),
                    1024..=8192,
                ) else {
                    return false;
                };
                match (kind, hash) {
                    (SigKind::Pkcs1, CmsHash::Sha256) => Pkcs1v15Sign::new::<Sha256>().verify(&key, &digest, sig),
                    (SigKind::Pkcs1, CmsHash::Sha384) => Pkcs1v15Sign::new::<Sha384>().verify(&key, &digest, sig),
                    (SigKind::Pkcs1, CmsHash::Sha512) => Pkcs1v15Sign::new::<Sha512>().verify(&key, &digest, sig),
                    (_, CmsHash::Sha256) => Pss::<Sha256>::new().verify(&key, &digest, sig),
                    (_, CmsHash::Sha384) => Pss::<Sha384>::new().verify(&key, &digest, sig),
                    (_, CmsHash::Sha512) => Pss::<Sha512>::new().verify(&key, &digest, sig),
                }
                .is_ok()
            }
            _ => false,
        }
    }
}

/// The scalars of a DER ECDSA signature (`Ecdsa-Sig-Value`), as Go's
/// `ecdsa.VerifyASN1` reads it, left-padded to `N` bytes; `None` if it does
/// not decode, is negative or is longer.
fn ecdsa_scalars<const N: usize>(sig: &[u8]) -> Option<([u8; N], [u8; N])> {
    let mut input = Reader::new(sig);
    let mut inner = Reader::new(input.read(der::SEQUENCE)?);
    let (r, s) = (inner.read_unsigned_bytes()?, inner.read_unsigned_bytes()?);
    if !input.is_empty() || !inner.is_empty() || r.len() > N || s.len() > N {
        return None;
    }
    let pad = |b: &[u8]| {
        let mut out = [0u8; N];
        out[N - b.len()..].copy_from_slice(b);
        out
    };
    Some((pad(r), pad(s)))
}

// ---------------------------------------------------------------------------
// Certificates

/// An X.509 certificate, decoded as strictly as the Go reference does.
/// Cloning is cheap.
#[derive(Clone)]
pub struct Certificate(Arc<Parsed>);

struct Parsed {
    raw: Vec<u8>,
    tbs: (usize, usize),
    issuer: (usize, usize),
    subject: (usize, usize),
    serial: Vec<u8>,
    /// The signature algorithm of the certificate if it is one the path
    /// rules accept.
    sig_alg: Option<(SigKind, CmsHash)>,
    signature: Vec<u8>,
    public_key: PublicKey,
    not_before: i64,
    not_after: i64,
    /// The extensions: OID content and criticality.
    extensions: Vec<(Vec<u8>, bool)>,
    key_usage: u16,
    basic_constraints_valid: bool,
    is_ca: bool,
    /// -1 without a pathLenConstraint.
    max_path_len: i64,
    time_stamping: bool,
    common_name: Option<String>,
}

/// Key usage bits, as Go numbers them.
pub(crate) const KEY_USAGE_DIGITAL_SIGNATURE: u16 = 1 << 0;
pub(crate) const KEY_USAGE_CONTENT_COMMITMENT: u16 = 1 << 1;
pub(crate) const KEY_USAGE_CERT_SIGN: u16 = 1 << 5;

impl Certificate {
    /// Decodes a certificate (DER). What Go's `x509.ParseCertificate` rejects
    /// is an [`Error::InvalidArgument`] here.
    pub fn from_der(der: &[u8]) -> Result<Certificate> {
        parse(der).map(|p| Certificate(Arc::new(p))).ok_or_else(|| {
            Error::InvalidArgument("not an X.509 certificate this library decodes (strict DER, RFC 5280)".into())
        })
    }

    /// Decodes a certificate inside a SignedData; `None` if it does not.
    pub(crate) fn parse(der: &[u8]) -> Option<Certificate> {
        parse(der).map(|p| Certificate(Arc::new(p)))
    }

    /// The certificate's DER.
    pub fn der(&self) -> &[u8] {
        &self.0.raw
    }

    fn range(&self, r: (usize, usize)) -> &[u8] {
        &self.0.raw[r.0..r.1]
    }

    /// The DER of the subject's name.
    pub fn subject(&self) -> &[u8] {
        self.range(self.0.subject)
    }

    /// The DER of the issuer's name.
    pub fn issuer(&self) -> &[u8] {
        self.range(self.0.issuer)
    }

    pub(crate) fn tbs(&self) -> &[u8] {
        self.range(self.0.tbs)
    }

    /// The serial number: the content of its DER INTEGER (two's complement,
    /// big-endian).
    pub fn serial_number(&self) -> &[u8] {
        &self.0.serial
    }

    /// The subject's common name, if it has one that is a string.
    pub fn common_name(&self) -> Option<&str> {
        self.0.common_name.as_deref()
    }

    /// The start of the validity, Unix milliseconds.
    pub fn not_before(&self) -> i64 {
        self.0.not_before
    }

    /// The end of the validity, Unix milliseconds (included).
    pub fn not_after(&self) -> i64 {
        self.0.not_after
    }

    pub(crate) fn public_key(&self) -> &PublicKey {
        &self.0.public_key
    }

    pub(crate) fn has_extension(&self, oid: &[u8]) -> bool {
        self.0.extensions.iter().any(|(o, _)| o == oid)
    }

    pub(crate) fn has_key_usage(&self) -> bool {
        self.has_extension(OID_KEY_USAGE)
    }

    pub(crate) fn key_usage(&self) -> u16 {
        self.0.key_usage
    }

    pub(crate) fn time_stamping(&self) -> bool {
        self.0.time_stamping
    }

    /// Basic constraints: whether present, `cA`, and the path length (-1 if
    /// none).
    pub(crate) fn basic_constraints(&self) -> (bool, bool, i64) {
        (self.0.basic_constraints_valid, self.0.is_ca, self.0.max_path_len)
    }

    /// A critical extension other than the five of the profile.
    pub(crate) fn unknown_critical(&self) -> bool {
        self.0.extensions.iter().any(|(oid, critical)| *critical && !KNOWN_CRITICAL.contains(&oid.as_slice()))
    }

    /// Whether `parent` issued this certificate: its subject is this one's
    /// issuer, its key is in the profile, and the key verifies this
    /// certificate's signature (ECDSA, RSA PKCS #1 v1.5 or PSS with SHA-2).
    pub(crate) fn issued_by(&self, parent: &Certificate) -> bool {
        let Some((kind, hash)) = self.0.sig_alg else {
            return false;
        };
        if parent.subject() != self.issuer() {
            return false;
        }
        let key = parent.public_key();
        let fit_kind = if key.is_rsa() { SigKind::Pkcs1 } else { SigKind::Ecdsa };
        key.fits(fit_kind) && key.verify(kind, hash, self.tbs(), &self.0.signature)
    }
}

impl PartialEq for Certificate {
    fn eq(&self, other: &Self) -> bool {
        self.der() == other.der()
    }
}

impl Eq for Certificate {}

impl fmt::Debug for Certificate {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Certificate").field("common_name", &self.common_name()).finish_non_exhaustive()
    }
}

/// `parseCertificate` of Go's crypto/x509, check by check.
fn parse(der: &[u8]) -> Option<Parsed> {
    let mut input = Reader::new(der);
    let raw = input.read_element(der::SEQUENCE)?;
    if raw.len() != der.len() {
        return None; // trailing data
    }
    let offset = |part: &[u8]| {
        let start = part.as_ptr() as usize - raw.as_ptr() as usize;
        (start, start + part.len())
    };
    let mut cert = Reader::new(Reader::new(raw).read(der::SEQUENCE)?);
    let tbs_raw = cert.read_element(der::SEQUENCE)?;
    let mut tbs = Reader::new(Reader::new(tbs_raw).read(der::SEQUENCE)?);

    let version = match tbs.read_optional(der::context(0))? {
        None => 0,
        Some(v) => {
            let mut v = Reader::new(v);
            let n = v.read_i64()?;
            if !v.is_empty() {
                return None;
            }
            n
        }
    };
    if !(0..=2).contains(&version) {
        return None;
    }
    let version = version + 1;
    let serial = tbs.read_integer_bytes()?;
    if serial[0] & 0x80 != 0 {
        return None; // negative
    }
    let sig_ai = tbs.read(der::SEQUENCE)?;
    let outer_ai = cert.read(der::SEQUENCE)?;
    if sig_ai != outer_ai {
        return None;
    }
    let sig_alg = certificate_signature_algorithm(sig_ai)?;
    let issuer = tbs.read_element(der::SEQUENCE)?;
    check_name(issuer)?;
    let mut validity = Reader::new(tbs.read(der::SEQUENCE)?);
    let not_before = read_time(&mut validity)?;
    let not_after = read_time(&mut validity)?;
    let subject = tbs.read_element(der::SEQUENCE)?;
    let common_name = check_name(subject)?;
    let mut spki = Reader::new(tbs.read(der::SEQUENCE)?);
    let (pk_oid, pk_params) = parse_ai(spki.read(der::SEQUENCE)?)?;
    let spk = spki.read_bit_string()?;
    let public_key = parse_public_key(pk_oid, pk_params, &spk.right_align())?;

    let mut parsed = Parsed {
        raw: raw.to_vec(),
        tbs: offset(tbs_raw),
        issuer: offset(issuer),
        subject: offset(subject),
        serial: serial.to_vec(),
        sig_alg,
        signature: Vec::new(),
        public_key,
        not_before,
        not_after,
        extensions: Vec::new(),
        key_usage: 0,
        basic_constraints_valid: false,
        is_ca: false,
        max_path_len: -1,
        time_stamping: false,
        common_name,
    };
    if version > 1 {
        if tbs.peek(der::context_primitive(1)) {
            tbs.read(der::context_primitive(1))?;
        }
        if tbs.peek(der::context_primitive(2)) {
            tbs.read(der::context_primitive(2))?;
        }
        if version == 3
            && let Some(exts) = tbs.read_optional(der::context(3))?
        {
            let mut exts = Reader::new(Reader::new(exts).read(der::SEQUENCE)?);
            let mut raw_exts = Vec::new();
            while !exts.is_empty() {
                let mut ext = Reader::new(exts.read(der::SEQUENCE)?);
                let oid = ext.read_oid()?;
                let critical = if ext.peek(der::BOOLEAN) { ext.read_bool()? } else { false };
                let value = ext.read(der::OCTET_STRING)?;
                if raw_exts.iter().any(|(o, _, _): &(&[u8], bool, &[u8])| *o == oid) {
                    return None; // twice
                }
                raw_exts.push((oid, critical, value));
            }
            for &(oid, critical, value) in &raw_exts {
                process_extension(&mut parsed, oid, critical, value)?;
                parsed.extensions.push((oid.to_vec(), critical));
            }
        }
    }
    parsed.signature = cert.read_bit_string()?.right_align();
    Some(parsed)
}

/// An AlgorithmIdentifier's content: the OID and the parameters' whole
/// element, if any (anything after them is ignored, as Go does).
fn parse_ai(content: &[u8]) -> Option<(&[u8], Option<&[u8]>)> {
    let mut r = Reader::new(content);
    let oid = r.read_oid()?;
    if r.is_empty() {
        return Some((oid, None));
    }
    let (_, params, _) = r.read_any()?;
    Some((oid, Some(params)))
}

fn read_time(r: &mut Reader<'_>) -> Option<i64> {
    if r.peek(der::UTC_TIME) {
        r.read_utc_time()
    } else if r.peek(der::GENERALIZED_TIME) {
        r.read_generalized_time()
    } else {
        None
    }
}

/// The signature algorithm of a certificate, as Go's
/// `getSignatureAlgorithmFromAI` maps it, if it is one of the profile; the
/// parameters of the ECDSA and PKCS #1 v1.5 OIDs are not looked at.
fn certificate_signature_algorithm(ai: &[u8]) -> Option<Option<(SigKind, CmsHash)>> {
    let (oid, params) = parse_ai(ai)?;
    if let Some(h) = CmsHash::from_oid(oid, &ECDSA_OIDS) {
        return Some(Some((SigKind::Ecdsa, h)));
    }
    if let Some(h) = CmsHash::from_oid(oid, &RSA_OIDS) {
        return Some(Some((SigKind::Pkcs1, h)));
    }
    if oid != OID_RSA_PSS {
        return Some(None);
    }
    Some(certificate_pss(params.unwrap_or_default()))
}

/// RSASSA-PSS-params as Go's `encoding/asn1` reads them for a certificate:
/// the hash with absent or NULL parameters, MGF1 with the same hash, a salt
/// as long as the hash, the trailer field 1 if present. Elements after
/// those are ignored.
fn certificate_pss(params: &[u8]) -> Option<(SigKind, CmsHash)> {
    let mut seq = Reader::new(Reader::new(params).read(der::SEQUENCE)?);
    let algorithm = |r: &mut Reader<'_>, tag: u8| -> Option<(Vec<u8>, Option<Vec<u8>>)> {
        let mut e = Reader::new(r.read(tag)?);
        let (oid, params) = parse_ai(e.read(der::SEQUENCE)?)?;
        Some((oid.to_vec(), params.map(<[u8]>::to_vec)))
    };
    let null_or_absent = |p: &Option<Vec<u8>>| p.as_deref().is_none_or(|p| p == der::DER_NULL);
    let (hash_oid, hash_params) = algorithm(&mut seq, der::context(0))?;
    let (mgf_oid, mgf_params) = algorithm(&mut seq, der::context(1))?;
    let mut salt = Reader::new(seq.read(der::context(2))?);
    let salt = salt.read_i64()?;
    let trailer = match seq.read_optional(der::context(3))? {
        None => 1,
        Some(t) => Reader::new(t).read_i64()?,
    };
    let (mgf_hash_oid, mgf_hash_params) = {
        let mut r = Reader::new(mgf_params.as_deref()?);
        let (oid, params) = parse_ai(r.read(der::SEQUENCE)?)?;
        (oid.to_vec(), params.map(<[u8]>::to_vec))
    };
    if !null_or_absent(&hash_params)
        || mgf_oid != OID_MGF1
        || mgf_hash_oid != hash_oid
        || !null_or_absent(&mgf_hash_params)
        || trailer != 1
    {
        return None;
    }
    let h = CmsHash::from_oid(&hash_oid, &HASH_OIDS)?;
    (salt == h.size() as i64).then_some((SigKind::Pss, h))
}

/// A Name as Go's `parseName` checks it; returns the subject's common name
/// (the last one that is a string).
fn check_name(name: &[u8]) -> Option<Option<String>> {
    let mut rdns = Reader::new(Reader::new(name).read(der::SEQUENCE)?);
    let mut common_name = None;
    while !rdns.is_empty() {
        let mut set = Reader::new(rdns.read(der::SET)?);
        while !set.is_empty() {
            let mut atv = Reader::new(set.read(der::SEQUENCE)?);
            let oid = atv.read_oid()?;
            let value = read_name_value(&mut atv)?;
            if oid == OID_COMMON_NAME
                && let Some(s) = value
            {
                common_name = Some(s);
            }
        }
    }
    Some(common_name)
}

/// One attribute value of a Name, as Go's `readASN1Any`; a string if it is
/// one.
fn read_name_value(r: &mut Reader<'_>) -> Option<Option<String>> {
    let (tag, full, content) = r.read_any()?;
    let mut el = Reader::new(full);
    match tag {
        0x14 => Some(Some(content.iter().map(|&b| char::from(b)).collect())), // T61String as Latin-1
        0x13 => content.iter().all(|&b| printable(b)).then(|| Some(String::from_utf8_lossy(content).into_owned())),
        0x0c => std::str::from_utf8(content).ok().map(|s| Some(s.to_owned())),
        0x1e => bmp_string(content).map(Some),
        0x16 => content.is_ascii().then(|| Some(String::from_utf8_lossy(content).into_owned())),
        0x12 => content
            .iter()
            .all(|&b| b.is_ascii_digit() || b == b' ')
            .then(|| Some(String::from_utf8_lossy(content).into_owned())),
        der::INTEGER => el.read_i64().map(|_| None),
        der::BIT_STRING => el.read_bit_string().map(|_| None),
        der::OCTET_STRING => Some(None),
        der::OID => el.read_oid().map(|_| None),
        der::UTC_TIME => el.read_utc_time().map(|_| None),
        der::GENERALIZED_TIME => el.read_generalized_time().map(|_| None),
        der::BOOLEAN => el.read_bool().map(|_| None),
        _ => Some(None), // NULL and anything else: taken as it is
    }
}

fn printable(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'\''..=b')' | b'+'..=b'/' | b' ' | b':' | b'=' | b'?' | b'*' | b'&')
}

fn bmp_string(mut b: &[u8]) -> Option<String> {
    if !b.len().is_multiple_of(2) {
        return None;
    }
    if b.len() >= 2 && b[b.len() - 2..] == [0, 0] {
        b = &b[..b.len() - 2];
    }
    let units: Vec<u16> = b.chunks(2).map(|c| u16::from_be_bytes([c[0], c[1]])).collect();
    if units
        .iter()
        .any(|&u| u == 0xfffe || u == 0xffff || (0xfdd0..=0xfdef).contains(&u) || (0xd800..=0xdfff).contains(&u))
    {
        return None;
    }
    Some(String::from_utf16_lossy(&units))
}

/// Go's `parsePublicKey` for the algorithms it knows; others are not parsed.
fn parse_public_key(oid: &[u8], params: Option<&[u8]>, data: &[u8]) -> Option<PublicKey> {
    if oid == OID_RSA {
        if params != Some(&der::DER_NULL[..]) {
            return None;
        }
        let mut r = Reader::new(Reader::new(data).read(der::SEQUENCE)?);
        let n = r.read_integer_bytes()?;
        let e = r.read_i64()?;
        if n[0] & 0x80 != 0 || n.iter().all(|&b| b == 0) || e <= 0 {
            return None;
        }
        let start = n.iter().position(|&b| b != 0).unwrap_or(0);
        return Some(PublicKey::Rsa { n: n[start..].to_vec(), e });
    }
    if oid == OID_EC_PUBLIC_KEY {
        let curve = Reader::new(params.unwrap_or_default()).read_oid()?;
        let len = match curve {
            c if c == OID_P224 => 28,
            c if c == OID_P256 => 32,
            c if c == OID_P384 => 48,
            c if c == OID_P521 => 66,
            _ => return None,
        };
        // uncompressed points only
        if data.len() != 1 + 2 * len || data[0] != 4 {
            return None;
        }
        return match curve {
            c if c == OID_P256 => p256::ecdsa::VerifyingKey::from_sec1_bytes(data).ok().map(PublicKey::P256),
            c if c == OID_P384 => p384::ecdsa::VerifyingKey::from_sec1_bytes(data).ok().map(PublicKey::P384),
            _ => Some(PublicKey::Other),
        };
    }
    if oid == OID_ED25519 {
        return (params.is_none() && data.len() == 32).then_some(PublicKey::Other);
    }
    if let Some(i) = OID_MLDSA.iter().position(|o| *o == oid) {
        return (params.is_none() && data.len() == MLDSA_KEY_SIZES[i]).then_some(PublicKey::Other);
    }
    if oid == OID_DSA {
        let y = Reader::new(data).read_integer_bytes()?;
        let mut p = Reader::new(Reader::new(params.unwrap_or_default()).read(der::SEQUENCE)?);
        let (pp, q, g) = (p.read_integer_bytes()?, p.read_integer_bytes()?, p.read_integer_bytes()?);
        let positive = |b: &[u8]| b[0] & 0x80 == 0 && b.iter().any(|&x| x != 0);
        return [y, pp, q, g].iter().all(|b| positive(b)).then_some(PublicKey::Other);
    }
    Some(PublicKey::Other)
}

/// Go's `processExtensions`: what it parses must decode; key usage, basic
/// constraints and extended key usage are kept.
fn process_extension(out: &mut Parsed, oid: &[u8], critical: bool, value: &[u8]) -> Option<()> {
    let mut v = Reader::new(value);
    if oid == OID_AUTHORITY_INFO_ACCESS {
        if critical {
            return None;
        }
        let mut val = Reader::new(v.read(der::SEQUENCE)?);
        while !val.is_empty() {
            let mut aia = Reader::new(val.read(der::SEQUENCE)?);
            aia.read_oid()?;
            if aia.peek(der::context_primitive(6)) {
                aia.read(der::context_primitive(6))?;
            }
        }
        return Some(());
    }
    if oid.len() != 3 || oid[..2] != *OID_ID_CE {
        return Some(());
    }
    match oid[2] {
        15 => {
            let bits = v.read_bit_string()?;
            out.key_usage = (0..9).filter(|&i| bits.at(i)).fold(0, |u, i| u | 1 << i);
        }
        19 => {
            let mut bc = Reader::new(v.read(der::SEQUENCE)?);
            let is_ca = if bc.peek(der::BOOLEAN) { bc.read_bool()? } else { false };
            let mut max = -1;
            if bc.peek(der::INTEGER) {
                let n = bc.read_u64()?;
                max = i64::try_from(n).ok()?;
            }
            out.basic_constraints_valid = true;
            out.is_ca = is_ca;
            out.max_path_len = max;
        }
        17 => check_san(value)?,
        30 => check_name_constraints(value)?,
        31 => {
            let mut val = Reader::new(v.read(der::SEQUENCE)?);
            while !val.is_empty() {
                let mut dp = Reader::new(val.read(der::SEQUENCE)?);
                let Some(name) = dp.read_optional(der::context(0))? else {
                    continue;
                };
                let mut name = Reader::new(Reader::new(name).read(der::context(0))?);
                while name.peek(der::context_primitive(6)) {
                    name.read(der::context_primitive(6))?;
                }
            }
        }
        35 => {
            if critical {
                return None;
            }
            let mut akid = Reader::new(v.read(der::SEQUENCE)?);
            if akid.peek(der::context_primitive(0)) {
                akid.read(der::context_primitive(0))?;
            }
        }
        36 => {
            let mut val = Reader::new(v.read(der::SEQUENCE)?);
            for tag in [der::context_primitive(0), der::context_primitive(1)] {
                if val.peek(tag) {
                    let content = val.read(tag)?;
                    let int = der::tlv(der::INTEGER, &[content]);
                    Reader::new(&int).read_i64()?;
                }
            }
        }
        37 => {
            let mut val = Reader::new(v.read(der::SEQUENCE)?);
            while !val.is_empty() {
                if val.read_oid()? == OID_TIME_STAMPING {
                    out.time_stamping = true;
                }
            }
        }
        14 => {
            if critical {
                return None;
            }
            v.read(der::OCTET_STRING)?;
        }
        32 => {
            let mut val = Reader::new(v.read(der::SEQUENCE)?);
            let mut seen: Vec<&[u8]> = Vec::new();
            while !val.is_empty() {
                let mut cp = Reader::new(val.read(der::SEQUENCE)?);
                let oid = cp.read(der::OID)?;
                if seen.contains(&oid) || !policy_oid(oid) {
                    return None;
                }
                seen.push(oid);
            }
        }
        33 => {
            let mut val = Reader::new(v.read(der::SEQUENCE)?);
            while !val.is_empty() {
                let mut s = Reader::new(val.read(der::SEQUENCE)?);
                s.read(der::OID)?;
                s.read(der::OID)?;
            }
        }
        54 => {
            v.read_i64()?;
        }
        _ => {}
    }
    Some(())
}

/// Go's `newOIDFromDER` for certificate policies: not empty, minimal arcs,
/// the last byte ends an arc (arcs may be of any size).
fn policy_oid(b: &[u8]) -> bool {
    if b.is_empty() || b[b.len() - 1] & 0x80 != 0 {
        return false;
    }
    let mut start = true;
    for &byte in b {
        if start && byte == 0x80 {
            return false;
        }
        start = byte & 0x80 == 0;
    }
    true
}

fn ia5(b: &[u8]) -> bool {
    b.is_ascii()
}

/// Go's `domainNameValid` as it is today: no trailing dot, printable ASCII,
/// no empty label.
fn domain_name_valid(s: &[u8], constraint: bool) -> bool {
    if s.is_empty() {
        return true;
    }
    if s[s.len() - 1] == b'.' {
        return false;
    }
    let s = if constraint && s[0] == b'.' { &s[1..] } else { s };
    s.iter().all(|&c| (33..=126).contains(&c)) && s.split(|&c| c == b'.').all(|label| !label.is_empty())
}

/// Subject alternative names as Go's `parseSANExtension` checks them. A URI
/// is checked for ASCII, control characters, percent escapes and its host;
/// Go's `url.Parse` has a few more rules this does not repeat.
fn check_san(value: &[u8]) -> Option<()> {
    let mut der = Reader::new(Reader::new(value).read(der::SEQUENCE)?);
    while !der.is_empty() {
        let (tag, _, data) = der.read_any()?;
        match tag ^ 0x80 {
            1 | 2 => {
                if !ia5(data) {
                    return None;
                }
            }
            6 => {
                if !ia5(data) || !uri_valid(data) {
                    return None;
                }
            }
            7 => match data.len() {
                4 => {}
                16 if !(data[..10].iter().all(|&b| b == 0) && data[10] == 0xff && data[11] == 0xff) => {}
                _ => return None,
            },
            _ => {}
        }
    }
    Some(())
}

fn uri_valid(uri: &[u8]) -> bool {
    if uri.iter().any(|&b| b < 0x20 || b == 0x7f) {
        return false;
    }
    // percent escapes are two hex digits
    let mut i = 0;
    while i < uri.len() {
        if uri[i] == b'%' {
            if i + 2 >= uri.len() || !(uri[i + 1].is_ascii_hexdigit() && uri[i + 2].is_ascii_hexdigit()) {
                return false;
            }
            i += 3;
        } else {
            i += 1;
        }
    }
    // the host of scheme://host[:port]/…
    let Some(pos) = uri.windows(3).position(|w| w == b"://") else {
        return true;
    };
    let rest = &uri[pos + 3..];
    let authority = &rest[..rest.iter().position(|&b| matches!(b, b'/' | b'?' | b'#')).unwrap_or(rest.len())];
    let host_port = &authority[authority.iter().rposition(|&b| b == b'@').map_or(0, |p| p + 1)..];
    if host_port.first() == Some(&b'[') {
        return true;
    }
    let host = &host_port[..host_port.iter().position(|&b| b == b':').unwrap_or(host_port.len())];
    domain_name_valid(host, false)
}

/// Name constraints as Go's `parseNameConstraintsExtension` checks them.
/// An rfc822Name constraint with an `@` is checked for a local part and a
/// valid domain; Go's mailbox parser has a few more rules this does not
/// repeat.
fn check_name_constraints(value: &[u8]) -> Option<()> {
    let mut outer = Reader::new(value);
    let mut top = Reader::new(outer.read(der::SEQUENCE)?);
    if !outer.is_empty() {
        return None;
    }
    let permitted = top.read_optional(der::context(0))?;
    let excluded = top.read_optional(der::context(1))?;
    if !top.is_empty() {
        return None;
    }
    if (permitted.is_none() && excluded.is_none())
        || (permitted.unwrap_or_default().is_empty() && excluded.unwrap_or_default().is_empty())
    {
        return None;
    }
    for subtrees in [permitted, excluded].into_iter().flatten() {
        let mut subtrees = Reader::new(subtrees);
        while !subtrees.is_empty() {
            let mut seq = Reader::new(subtrees.read(der::SEQUENCE)?);
            let (tag, _, value) = seq.read_any()?;
            match tag {
                0x82 => {
                    if !ia5(value) || !domain_name_valid(value, true) {
                        return None;
                    }
                }
                0x87 => {
                    let (ip, mask) = match value.len() {
                        8 => value.split_at(4),
                        32 => value.split_at(16),
                        _ => return None,
                    };
                    if !ip_mask_valid(mask)
                        || (ip.len() == 16 && ip[..10].iter().all(|&b| b == 0) && ip[10] == 0xff && ip[11] == 0xff)
                    {
                        return None;
                    }
                }
                0x81 => {
                    if !ia5(value) {
                        return None;
                    }
                    let valid = match value.iter().rposition(|&b| b == b'@') {
                        Some(at) => at > 0 && !value[at + 1..].is_empty() && domain_name_valid(&value[at + 1..], false),
                        None => domain_name_valid(value, true),
                    };
                    if !valid {
                        return None;
                    }
                }
                0x86 => {
                    if !ia5(value) || std::str::from_utf8(value).is_ok_and(|s| s.parse::<std::net::IpAddr>().is_ok()) {
                        return None;
                    }
                    if !domain_name_valid(value, true) {
                        return None;
                    }
                }
                _ => {}
            }
        }
    }
    Some(())
}

fn ip_mask_valid(mask: &[u8]) -> bool {
    let mut seen_zero = false;
    for &b in mask {
        if seen_zero {
            if b != 0 {
                return false;
            }
            continue;
        }
        match b {
            0x00 | 0x80 | 0xc0 | 0xe0 | 0xf0 | 0xf8 | 0xfc | 0xfe => seen_zero = true,
            0xff => {}
            _ => return false,
        }
    }
    true
}
