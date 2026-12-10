//! X.509 certificates for CMS signatures, read by the certificate profile of
//! README 2.10 rather than by an X.509 library: a certificate either decodes
//! by those rules or it does not (`CORRUPT`), and one that decodes is in the
//! profile or not (`UNSUPPORTED_VERSION`). Of the extensions only key usage,
//! basic constraints and extended key usage are read; the path rules need no
//! more.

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
const OID_P256: &[u8] = &[0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07];
const OID_P384: &[u8] = &[0x2b, 0x81, 0x04, 0x00, 0x22];
const OID_TIME_STAMPING: &[u8] = &[0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x08];
const OID_COMMON_NAME: &[u8] = &[0x55, 0x04, 0x03];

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

const OID_KEY_USAGE: &[u8] = &[0x55, 0x1d, 0x0f];
const OID_BASIC_CONSTRAINTS: &[u8] = &[0x55, 0x1d, 0x13];
const OID_EXT_KEY_USAGE: &[u8] = &[0x55, 0x1d, 0x25];

/// The extensions a certificate may mark critical (README 2.10): key usage,
/// subject alternative name, basic constraints, certificate policies,
/// extended key usage.
const KNOWN_CRITICAL: [&[u8]; 5] =
    [OID_KEY_USAGE, &[0x55, 0x1d, 0x11], OID_BASIC_CONSTRAINTS, &[0x55, 0x1d, 0x20], OID_EXT_KEY_USAGE];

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

/// The hash of `RSASSA-PSS-params` as the profile accepts them, for a
/// SignerInfo and a certificate alike: the hash (SHA-2, parameters absent or
/// `NULL`), MGF1 with the same hash, a salt as long as the hash, the trailer
/// field 1 if present, nothing else. `params` is the whole element.
pub(crate) fn pss_hash(params: &[u8]) -> Option<CmsHash> {
    let mut input = Reader::new(params);
    let mut seq = Reader::new(input.read(der::SEQUENCE)?);
    if !input.is_empty() {
        return None;
    }
    let mut e = Reader::new(seq.read(der::context(0))?);
    let h = plain_hash(&mut e)?;
    let mut m = Reader::new(seq.read(der::context(1))?);
    let mut mgf = Reader::new(m.read(der::SEQUENCE)?);
    if !e.is_empty()
        || !m.is_empty()
        || read_oid(&mut mgf)? != OID_MGF1
        || plain_hash(&mut mgf)? != h
        || !mgf.is_empty()
    {
        return None;
    }
    let mut s = Reader::new(seq.read(der::context(2))?);
    if s.read_i64()? != h.size() as i64 || !s.is_empty() {
        return None;
    }
    if seq.peek(der::context(3)) {
        let mut t = Reader::new(seq.read(der::context(3))?);
        if t.read_i64()? != 1 || !t.is_empty() {
            return None;
        }
    }
    seq.is_empty().then_some(h)
}

/// An AlgorithmIdentifier of SHA-256, SHA-384 or SHA-512 with absent or
/// `NULL` parameters.
fn plain_hash(r: &mut Reader<'_>) -> Option<CmsHash> {
    let (oid, params) = algorithm(r.read_element(der::SEQUENCE)?)?;
    let h = CmsHash::from_oid(oid, &HASH_OIDS)?;
    params.is_none_or(|p| p == der::DER_NULL).then_some(h)
}

// ---------------------------------------------------------------------------
// Public keys

/// A certificate's public key.
#[derive(Clone)]
pub(crate) enum PublicKey {
    /// RSA: the modulus (big-endian, no leading zeros; odd, 2,048 to 8,192
    /// bits) and the exponent (odd, 3 to 2^31 - 1).
    Rsa {
        n: Vec<u8>,
        e: i64,
    },
    P256(p256::ecdsa::VerifyingKey),
    P384(p384::ecdsa::VerifyingKey),
    /// A key outside the profile: it verifies nothing.
    Other,
}

impl PublicKey {
    /// Whether the key can make signatures of `kind`.
    pub(crate) fn fits(&self, kind: SigKind) -> bool {
        match self {
            PublicKey::P256(_) | PublicKey::P384(_) => kind == SigKind::Ecdsa,
            PublicKey::Rsa { .. } => kind != SigKind::Ecdsa,
            PublicKey::Other => false,
        }
    }

    /// Whether `sig` is a signature of `message` with this key: ECDSA (a DER
    /// `Ecdsa-Sig-Value`), RSA PKCS #1 v1.5 or PSS with a salt as long as
    /// the hash.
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
                let bits = (n.len() * 8) as u32 - n[0].leading_zeros();
                let Ok(key) = rsa::PublicKey::new_with_size_limits(
                    BoxedUint::from_be_slice(n, bits).expect("fits"),
                    BoxedUint::from(*e as u64),
                    2048..=8192,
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

/// The scalars of a DER ECDSA signature (`Ecdsa-Sig-Value`), left-padded to
/// `N` bytes; `None` if it does not decode, is negative or is longer.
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

/// The key of a `subjectPublicKeyInfo` if it is in the profile: EC P-256 or
/// P-384 with an uncompressed point on the curve, or RSA with `NULL`
/// parameters and an `RSAPublicKey` whose modulus is odd and of 2,048 to
/// 8,192 bits and whose exponent is odd, from 3 to 2^31 - 1.
fn profile_key(oid: &[u8], params: Option<&[u8]>, key: &[u8]) -> Option<PublicKey> {
    if oid == OID_EC_PUBLIC_KEY {
        let mut p = Reader::new(params?);
        let curve = read_oid(&mut p)?;
        let (len, p256) = match curve {
            c if c == OID_P256 => (32, true),
            c if c == OID_P384 => (48, false),
            _ => return None,
        };
        if key.len() != 1 + 2 * len || key[0] != 4 {
            return None;
        }
        return if p256 {
            p256::ecdsa::VerifyingKey::from_sec1_bytes(key).ok().map(PublicKey::P256)
        } else {
            p384::ecdsa::VerifyingKey::from_sec1_bytes(key).ok().map(PublicKey::P384)
        };
    }
    if oid != OID_RSA || params != Some(&der::DER_NULL[..]) {
        return None;
    }
    let mut input = Reader::new(key);
    let mut seq = Reader::new(input.read(der::SEQUENCE)?);
    let n = seq.read_unsigned_bytes()?;
    let e = seq.read_unsigned_bytes()?;
    if !input.is_empty() || !seq.is_empty() || e.len() > 4 {
        return None;
    }
    let bits = n.len() * 8 - n[0].leading_zeros() as usize;
    let e = e.iter().fold(0i64, |v, &b| (v << 8) | i64::from(b));
    if !(2048..=8192).contains(&bits) || n[n.len() - 1] & 1 == 0 || e & 1 == 0 || !(3..=(1 << 31) - 1).contains(&e) {
        return None;
    }
    Some(PublicKey::Rsa { n: n.to_vec(), e })
}

// ---------------------------------------------------------------------------
// Certificates

/// An X.509 certificate that decodes by the certificate profile (README
/// 2.10), in the profile or not. Cloning is cheap.
#[derive(Clone)]
pub struct Certificate(Arc<Parsed>);

struct Parsed {
    raw: Vec<u8>,
    tbs: (usize, usize),
    issuer: (usize, usize),
    subject: (usize, usize),
    serial: Vec<u8>,
    /// The signature algorithm if it is in the profile.
    sig_alg: Option<(SigKind, CmsHash)>,
    signature: Vec<u8>,
    /// [`PublicKey::Other`] if the key is outside the profile.
    public_key: PublicKey,
    not_before: i64,
    not_after: i64,
    /// The extensions: OID content and criticality.
    extensions: Vec<(Vec<u8>, bool)>,
    /// The key usage bits, if the extension is there.
    key_usage: Option<u16>,
    /// Basic constraints: `cA` and the pathLenConstraint (-1 if none), if
    /// the extension is there.
    basic_constraints: Option<(bool, i64)>,
    time_stamping: bool,
    common_name: Option<String>,
    in_profile: bool,
}

/// Key usage bits, numbered as in RFC 5280 (bit 0 is digitalSignature).
pub(crate) const KEY_USAGE_DIGITAL_SIGNATURE: u16 = 1 << 0;
pub(crate) const KEY_USAGE_CONTENT_COMMITMENT: u16 = 1 << 1;
pub(crate) const KEY_USAGE_CERT_SIGN: u16 = 1 << 5;

impl Certificate {
    /// Decodes a certificate (DER) by the rules of the certificate profile
    /// (README 2.10). One that does not decode is an
    /// [`Error::InvalidArgument`]; one that decodes but is outside the
    /// profile is returned, with [`Certificate::in_profile`] false. Such a
    /// certificate may serve as a trust anchor, but one whose key is outside
    /// the profile issues nothing.
    pub fn from_der(der: &[u8]) -> Result<Certificate> {
        Certificate::parse(der).ok_or_else(|| {
            Error::InvalidArgument("not an X.509 certificate that decodes (strict DER, README 2.10)".into())
        })
    }

    /// Decodes a certificate; `None` if it does not.
    pub(crate) fn parse(der: &[u8]) -> Option<Certificate> {
        parse(der).map(|p| Certificate(Arc::new(p)))
    }

    /// Whether the certificate is in the certificate profile (README 2.10):
    /// a SignedData with a certificate outside it is `UNSUPPORTED_VERSION`.
    pub fn in_profile(&self) -> bool {
        self.0.in_profile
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

    /// The subject's common name, for display: the last one that is a
    /// string. Best effort; it plays no part in verification.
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

    pub(crate) fn has_key_usage(&self) -> bool {
        self.0.key_usage.is_some()
    }

    pub(crate) fn key_usage(&self) -> u16 {
        self.0.key_usage.unwrap_or(0)
    }

    pub(crate) fn time_stamping(&self) -> bool {
        self.0.time_stamping
    }

    /// Basic constraints: whether present, `cA`, and the path length (-1 if
    /// none).
    pub(crate) fn basic_constraints(&self) -> (bool, bool, i64) {
        match self.0.basic_constraints {
            Some((ca, len)) => (true, ca, len),
            None => (false, false, -1),
        }
    }

    /// A critical extension other than the five of the profile.
    pub(crate) fn unknown_critical(&self) -> bool {
        self.0.extensions.iter().any(|(oid, critical)| *critical && !KNOWN_CRITICAL.contains(&oid.as_slice()))
    }

    /// Whether `parent` issued this certificate: its subject is this one's
    /// issuer and its key, in the profile, verifies this certificate's
    /// signature (ECDSA, RSA PKCS #1 v1.5 or PSS with SHA-2).
    pub(crate) fn issued_by(&self, parent: &Certificate) -> bool {
        let Some((kind, hash)) = self.0.sig_alg else {
            return false;
        };
        parent.subject() == self.issuer() && parent.public_key().verify(kind, hash, self.tbs(), &self.0.signature)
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

/// Decodes a certificate (column "Decodes" of the certificate profile), then
/// checks it against the profile (column "In the profile").
fn parse(der: &[u8]) -> Option<Parsed> {
    let mut input = Reader::new(der);
    let raw = input.read_element(der::SEQUENCE)?;
    if !input.is_empty() {
        return None;
    }
    let offset = |part: &[u8]| {
        let start = part.as_ptr() as usize - raw.as_ptr() as usize;
        (start, start + part.len())
    };
    let mut cert = Reader::new(Reader::new(raw).read(der::SEQUENCE)?);
    let tbs_raw = cert.read_element(der::SEQUENCE)?;
    let outer_ai = cert.read_element(der::SEQUENCE)?;
    algorithm(outer_ai)?;
    let signature = cert.read_bit_string()?;
    if !cert.is_empty() {
        return None;
    }

    let mut tbs = Reader::new(Reader::new(tbs_raw).read(der::SEQUENCE)?);
    let version = match tbs.read_optional(der::context(0))? {
        None => None,
        Some(v) => {
            let mut v = Reader::new(v);
            let n = v.read_integer_bytes()?;
            if !v.is_empty() {
                return None;
            }
            Some(n)
        }
    };
    let serial = tbs.read_integer_bytes()?;
    let sig_ai = tbs.read_element(der::SEQUENCE)?;
    let (sig_oid, sig_params) = algorithm(sig_ai)?;
    let issuer = tbs.read_element(der::SEQUENCE)?;
    check_name(issuer)?;
    let mut validity = Reader::new(tbs.read(der::SEQUENCE)?);
    let not_before = read_time(&mut validity)?;
    let not_after = read_time(&mut validity)?;
    if !validity.is_empty() {
        return None;
    }
    let subject = tbs.read_element(der::SEQUENCE)?;
    let common_name = check_name(subject)?;
    let mut spki = Reader::new(tbs.read(der::SEQUENCE)?);
    let (key_oid, key_params) = algorithm(spki.read_element(der::SEQUENCE)?)?;
    let key = spki.read_bit_string()?;
    if !spki.is_empty() {
        return None;
    }
    let issuer_uid = tbs.read_optional(der::context_primitive(1))?;
    let subject_uid = tbs.read_optional(der::context_primitive(2))?;
    let mut extensions: Vec<(&[u8], bool, &[u8])> = Vec::new();
    if let Some(exts) = tbs.read_optional(der::context(3))? {
        let mut outer = Reader::new(exts);
        let mut seq = Reader::new(outer.read(der::SEQUENCE)?);
        if !outer.is_empty() || seq.is_empty() {
            return None;
        }
        while !seq.is_empty() {
            let mut ext = Reader::new(seq.read(der::SEQUENCE)?);
            let oid = read_oid(&mut ext)?;
            let critical = if ext.peek(der::BOOLEAN) { ext.read_bool()? } else { false };
            let value = ext.read(der::OCTET_STRING)?;
            if !ext.is_empty() {
                return None;
            }
            extensions.push((oid, critical, value));
        }
    }
    if !tbs.is_empty() {
        return None;
    }

    // It decodes; now the profile.
    let sig_alg = signature_algorithm(sig_oid, sig_params);
    let whole_bytes = |bits: &der::BitString<'_>| bits.bit_length == bits.bytes.len() * 8;
    let public_key = if whole_bytes(&key) { profile_key(key_oid, key_params, key.bytes) } else { None };
    let mut parsed = Parsed {
        raw: raw.to_vec(),
        tbs: offset(tbs_raw),
        issuer: offset(issuer),
        subject: offset(subject),
        serial: serial.to_vec(),
        sig_alg,
        signature: signature.bytes.to_vec(),
        in_profile: version == Some(&[2][..])
            && serial[0] & 0x80 == 0
            && serial != [0]
            && serial.len() <= 20
            && sig_alg.is_some()
            && sig_ai == outer_ai
            && whole_bytes(&signature)
            && public_key.is_some()
            && issuer_uid.is_none()
            && subject_uid.is_none(),
        public_key: public_key.unwrap_or(PublicKey::Other),
        not_before,
        not_after,
        extensions: Vec::new(),
        key_usage: None,
        basic_constraints: None,
        time_stamping: false,
        common_name,
    };
    for (i, &(oid, critical, value)) in extensions.iter().enumerate() {
        if extensions[..i].iter().any(|e| e.0 == oid) || read_extension(&mut parsed, oid, value).is_none() {
            parsed.in_profile = false;
        }
        parsed.extensions.push((oid.to_vec(), critical));
    }
    Some(parsed)
}

/// Reads the value of key usage, basic constraints or extended key usage
/// into `out`; `None` if it is outside the profile. Other extensions are not
/// read.
fn read_extension(out: &mut Parsed, oid: &[u8], value: &[u8]) -> Option<()> {
    let mut v = Reader::new(value);
    if oid == OID_KEY_USAGE {
        let bits = v.read_bit_string()?;
        out.key_usage = Some((0..9).filter(|&i| bits.at(i)).fold(0, |u, i| u | 1 << i));
    } else if oid == OID_BASIC_CONSTRAINTS {
        let mut bc = Reader::new(v.read(der::SEQUENCE)?);
        let ca = if bc.peek(der::BOOLEAN) { bc.read_bool()? } else { false };
        let mut len = -1;
        if bc.peek(der::INTEGER) {
            len = i64::try_from(bc.read_u64()?).ok().filter(|&n| n < 1 << 31)?;
        }
        if !bc.is_empty() {
            return None;
        }
        out.basic_constraints = Some((ca, len));
    } else if oid == OID_EXT_KEY_USAGE {
        let mut seq = Reader::new(v.read(der::SEQUENCE)?);
        if seq.is_empty() {
            return None;
        }
        while !seq.is_empty() {
            if read_oid(&mut seq)? == OID_TIME_STAMPING {
                out.time_stamping = true;
            }
        }
    } else {
        return Some(());
    }
    v.is_empty().then_some(())
}

/// The signature algorithm of a certificate if it is in the profile:
/// `ecdsa-with-SHA*` without parameters, `sha*WithRSAEncryption` with `NULL`
/// or none, `id-RSASSA-PSS` with the parameters [`pss_hash`] accepts.
fn signature_algorithm(oid: &[u8], params: Option<&[u8]>) -> Option<(SigKind, CmsHash)> {
    if let Some(h) = CmsHash::from_oid(oid, &ECDSA_OIDS) {
        return params.is_none().then_some((SigKind::Ecdsa, h));
    }
    if let Some(h) = CmsHash::from_oid(oid, &RSA_OIDS) {
        return params.is_none_or(|p| p == der::DER_NULL).then_some((SigKind::Pkcs1, h));
    }
    if oid != OID_RSA_PSS {
        return None;
    }
    pss_hash(params?).map(|h| (SigKind::Pss, h))
}

/// An AlgorithmIdentifier (the whole element): its OID and the whole element
/// of its parameters, if any; at most one.
fn algorithm(element: &[u8]) -> Option<(&[u8], Option<&[u8]>)> {
    let mut r = Reader::new(Reader::new(element).read(der::SEQUENCE)?);
    let oid = read_oid(&mut r)?;
    if r.is_empty() {
        return Some((oid, None));
    }
    let (_, params, _) = r.read_any()?;
    r.is_empty().then_some((oid, Some(params)))
}

/// An OBJECT IDENTIFIER's content: at least one octet, the last below 0x80,
/// no subidentifier starting with 0x80. Compared as bytes, never decoded.
fn read_oid<'a>(r: &mut Reader<'a>) -> Option<&'a [u8]> {
    let mut c = *r;
    let oid = c.read(der::OID)?;
    let starts_ok = oid.iter().enumerate().all(|(i, &b)| b != 0x80 || (i > 0 && oid[i - 1] & 0x80 != 0));
    if oid.last().is_none_or(|&b| b & 0x80 != 0) || !starts_ok {
        return None;
    }
    *r = c;
    Some(oid)
}

/// A Name: a SEQUENCE OF SET OF SEQUENCE of an OID and one element. The
/// values are not interpreted, except that the last common name that is a
/// string is returned for display.
fn check_name(name: &[u8]) -> Option<Option<String>> {
    let mut rdns = Reader::new(Reader::new(name).read(der::SEQUENCE)?);
    let mut common_name = None;
    while !rdns.is_empty() {
        let mut set = Reader::new(rdns.read(der::SET)?);
        while !set.is_empty() {
            let mut atv = Reader::new(set.read(der::SEQUENCE)?);
            let oid = read_oid(&mut atv)?;
            let (tag, _, value) = atv.read_any()?;
            if !atv.is_empty() {
                return None;
            }
            if oid == OID_COMMON_NAME
                && let Some(s) = display_string(tag, value)
            {
                common_name = Some(s);
            }
        }
    }
    Some(common_name)
}

/// A string of a Name for display, best effort: UTF8String, PrintableString,
/// IA5String, TeletexString (as Latin-1) and BMPString.
fn display_string(tag: u8, value: &[u8]) -> Option<String> {
    match tag {
        0x0c | 0x13 | 0x16 => Some(String::from_utf8_lossy(value).into_owned()),
        0x14 => Some(value.iter().map(|&b| char::from(b)).collect()),
        0x1e if value.len().is_multiple_of(2) => {
            let units: Vec<u16> = value.chunks(2).map(|c| u16::from_be_bytes([c[0], c[1]])).collect();
            Some(String::from_utf16_lossy(&units))
        }
        _ => None,
    }
}

/// A validity time in Unix milliseconds: a UTCTime `YYMMDDHHMMSSZ` (`YY`
/// below 50 is 20YY, else 19YY) or a GeneralizedTime `YYYYMMDDHHMMSSZ`, a
/// real date and time.
fn read_time(r: &mut Reader<'_>) -> Option<i64> {
    let (tag, _, t) = r.read_any()?;
    let number = |b: &[u8]| -> Option<i64> {
        b.iter().all(u8::is_ascii_digit).then(|| b.iter().fold(0, |n, &d| n * 10 + i64::from(d - b'0')))
    };
    let (year, rest) = match (tag, t.len()) {
        (der::UTC_TIME, 13) => {
            let yy = number(&t[..2])?;
            (if yy < 50 { 2000 + yy } else { 1900 + yy }, &t[2..])
        }
        (der::GENERALIZED_TIME, 15) => (number(&t[..4])?, &t[4..]),
        _ => return None,
    };
    if rest[10] != b'Z' {
        return None;
    }
    let field = |i: usize| number(&rest[i..i + 2]);
    let (month, day, hour, minute, second) = (field(0)?, field(2)?, field(4)?, field(6)?, field(8)?);
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let days = match month {
        2 if leap => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        1..=12 => 31,
        _ => return None,
    };
    if !(1..=days).contains(&day) || hour > 23 || minute > 59 || second > 59 {
        return None;
    }
    Some((der::days_from_civil(year, month, day) * 86_400 + hour * 3600 + minute * 60 + second) * 1000)
}

#[cfg(test)]
mod tests {
    use super::*;
    use p256::ecdsa::SigningKey;
    use p256::ecdsa::signature::hazmat::PrehashSigner;

    fn key(n: u8) -> SigningKey {
        SigningKey::from_slice(&[n; 32]).unwrap()
    }

    fn name(cn: &str) -> Vec<u8> {
        let atv = der::seq(&[&der::oid(OID_COMMON_NAME), &der::tlv(0x0c, &[cn.as_bytes()])]);
        der::seq(&[&der::set_of(&[&atv])])
    }

    fn ecdsa_sha256() -> Vec<u8> {
        der::seq(&[&der::oid(ECDSA_OIDS[0])])
    }

    fn spki(k: &SigningKey, compress: bool) -> Vec<u8> {
        let point = k.verifying_key().to_sec1_point(compress);
        let ai = der::seq(&[&der::oid(OID_EC_PUBLIC_KEY), &der::oid(OID_P256)]);
        der::seq(&[&ai, &der::tlv(der::BIT_STRING, &[&[0], point.as_bytes()])])
    }

    fn time(tag: u8, s: &str) -> Vec<u8> {
        der::tlv(tag, &[s.as_bytes()])
    }

    fn ext(oid: &[u8], critical: bool, value: &[u8]) -> Vec<u8> {
        let flag = if critical { der::tlv(der::BOOLEAN, &[&[0xff]]) } else { Vec::new() };
        der::seq(&[&der::oid(oid), &flag, &der::octets(value)])
    }

    fn extensions(exts: &[Vec<u8>]) -> Vec<u8> {
        let parts: Vec<&[u8]> = exts.iter().map(Vec::as_slice).collect();
        der::tlv(der::context(3), &[&der::seq(&parts)])
    }

    /// The elements of a CA's tbsCertificate, in the profile: version,
    /// serial, signature, issuer, validity, subject, key, extensions.
    fn tbs(subject: &str, issuer: &str, k: &SigningKey) -> Vec<Vec<u8>> {
        let ca = ext(OID_BASIC_CONSTRAINTS, true, &der::seq(&[&der::tlv(der::BOOLEAN, &[&[0xff]])]));
        vec![
            der::tlv(der::context(0), &[&der::int(2)]),
            der::int(1),
            ecdsa_sha256(),
            name(issuer),
            der::seq(&[&time(der::UTC_TIME, "250101000000Z"), &time(der::GENERALIZED_TIME, "20500101000000Z")]),
            name(subject),
            spki(k, false),
            extensions(&[ca]),
        ]
    }

    /// The certificate of `parts` signed by `signer`, with `outer` as its
    /// signatureAlgorithm.
    fn sign_with(parts: &[Vec<u8>], signer: &SigningKey, outer: &[u8]) -> Vec<u8> {
        let parts: Vec<&[u8]> = parts.iter().map(Vec::as_slice).collect();
        let tbs = der::seq(&parts);
        let sig: p256::ecdsa::Signature = signer.sign_prehash(&Sha256::digest(&tbs)).unwrap();
        let (r, s) = sig.split_bytes();
        let value = der::seq(&[&der::unsigned_int(&r), &der::unsigned_int(&s)]);
        der::seq(&[&tbs, outer, &der::tlv(der::BIT_STRING, &[&[0], &value])])
    }

    fn sign(parts: &[Vec<u8>], signer: &SigningKey) -> Vec<u8> {
        sign_with(parts, signer, &ecdsa_sha256())
    }

    fn changed(i: usize, part: Vec<u8>) -> Vec<u8> {
        let mut parts = tbs("Root", "Root", &key(1));
        parts[i] = part;
        sign(&parts, &key(1))
    }

    #[test]
    fn in_the_profile() {
        let root = Certificate::from_der(&sign(&tbs("Root", "Root", &key(1)), &key(1))).unwrap();
        assert!(root.in_profile());
        assert!(root.issued_by(&root));
        assert_eq!(root.common_name(), Some("Root"));
        assert_eq!(root.basic_constraints(), (true, true, -1));
        assert_eq!(root.not_before(), 1_735_689_600_000);
        assert_eq!(root.not_after(), 2_524_608_000_000);
        // values of extensions that are not read: any bytes
        let mut parts = tbs("Root", "Root", &key(1));
        let san = ext(&[0x55, 0x1d, 0x11], false, &[0xff, 0x00]);
        let nc = ext(&[0x55, 0x1d, 0x1e], true, b"not DER");
        let ca = ext(OID_BASIC_CONSTRAINTS, true, &der::seq(&[&der::tlv(der::BOOLEAN, &[&[0xff]]), &der::int(0)]));
        parts[7] = extensions(&[san, nc, ca]);
        let c = Certificate::from_der(&sign(&parts, &key(1))).unwrap();
        assert!(c.in_profile());
        assert!(c.unknown_critical(), "name constraints are not known");
        assert_eq!(c.basic_constraints(), (true, true, 0));
    }

    #[test]
    fn times() {
        let at = |nb: Vec<u8>| {
            let validity = der::seq(&[&nb, &time(der::GENERALIZED_TIME, "20500101000000Z")]);
            Certificate::parse(&changed(4, validity)).map(|c| c.not_before())
        };
        let ms = |y, m, d| der::days_from_civil(y, m, d) * 86_400_000;
        assert_eq!(at(time(der::UTC_TIME, "491231235959Z")), Some(ms(2050, 1, 1) - 1000));
        assert_eq!(at(time(der::UTC_TIME, "500101000000Z")), Some(ms(1950, 1, 1)));
        assert_eq!(at(time(der::UTC_TIME, "240229000000Z")), Some(ms(2024, 2, 29)));
        assert_eq!(at(time(der::GENERALIZED_TIME, "20000229120000Z")), Some(ms(2000, 2, 29) + 43_200_000));
        for bad in [
            time(der::UTC_TIME, "230229000000Z"),
            time(der::UTC_TIME, "210229000000Z"),
            time(der::GENERALIZED_TIME, "21000229000000Z"),
            time(der::UTC_TIME, "250431000000Z"),
            time(der::UTC_TIME, "251301000000Z"),
            time(der::UTC_TIME, "250100000000Z"),
            time(der::UTC_TIME, "250101240000Z"),
            time(der::UTC_TIME, "250101006000Z"),
            time(der::UTC_TIME, "250101000060Z"),
            time(der::UTC_TIME, "2501010000Z"),
            time(der::UTC_TIME, "250101000000+0100"),
            time(der::UTC_TIME, "20250101000000Z"),
            time(der::GENERALIZED_TIME, "20250101000000.5Z"),
            time(der::GENERALIZED_TIME, "250101000000Z"),
            time(der::GENERALIZED_TIME, "2025010100000 Z"),
            time(der::OCTET_STRING, "250101000000Z"),
        ] {
            assert_eq!(at(bad.clone()), None, "{}", String::from_utf8_lossy(&bad));
        }
    }

    #[test]
    fn does_not_decode() {
        let good = sign(&tbs("Root", "Root", &key(1)), &key(1));
        let mut trailing = good.clone();
        trailing.push(0);
        let two_params = der::seq(&[&der::oid(ECDSA_OIDS[0]), &der::DER_NULL, &der::DER_NULL]);
        let atv = der::seq(&[&der::oid(OID_COMMON_NAME), &der::tlv(0x0c, &[b"a"]), &der::tlv(0x0c, &[b"b"])]);
        let bad_oid =
            der::seq(&[&der::set_of(&[&der::seq(&[&der::tlv(der::OID, &[&[0x55, 0x80, 0x03]]), b"\x05\x00"])])]);
        let bad_ext = extensions(&[der::seq(&[&der::oid(OID_KEY_USAGE), &der::octets(&[3, 1, 0]), &der::int(0)])]);
        let mut short_tbs = tbs("Root", "Root", &key(1));
        short_tbs.remove(6);
        for (what, der) in [
            ("trailing data", trailing),
            ("two parameters", changed(2, two_params)),
            ("an attribute with two values", changed(5, der::seq(&[&der::set_of(&[&atv])]))),
            ("an OID with 0x80", changed(3, bad_oid)),
            ("no extension in [3]", changed(7, der::tlv(der::context(3), &[&der::seq(&[])]))),
            ("an element after an extension's value", changed(7, bad_ext)),
            ("a version that is not an INTEGER", changed(0, der::tlv(der::context(0), &[&der::DER_NULL]))),
            ("no key", sign(&short_tbs, &key(1))),
        ] {
            assert!(Certificate::from_der(&der).is_err(), "{what}");
        }
    }

    #[test]
    fn outside_the_profile() {
        let mut v1 = tbs("Root", "Root", &key(1));
        v1.remove(0);
        let ku = |value: &[u8]| extensions(&[ext(OID_KEY_USAGE, true, value)]);
        let bc = |content: &[&[u8]]| extensions(&[ext(OID_BASIC_CONSTRAINTS, true, &der::seq(content))]);
        let eku = |content: &[&[u8]]| extensions(&[ext(OID_EXT_KEY_USAGE, false, &der::seq(content))]);
        let twice = extensions(&[ext(OID_KEY_USAGE, true, &[3, 1, 0]), ext(OID_KEY_USAGE, true, &[3, 1, 0])]);
        let pss_ai = der::seq(&[&der::oid(OID_RSA_PSS)]);
        for (what, der) in [
            ("explicit version 0", changed(0, der::tlv(der::context(0), &[&der::int(0)]))),
            ("version 4", changed(0, der::tlv(der::context(0), &[&der::int(3)]))),
            ("v1", sign(&v1, &key(1))),
            ("serial 0", changed(1, der::int(0))),
            ("serial -1", changed(1, der::tlv(der::INTEGER, &[&[0xff]]))),
            ("serial of 21 octets", changed(1, der::tlv(der::INTEGER, &[&[0x01; 21]]))),
            ("ECDSA with NULL", changed(2, der::seq(&[&der::oid(ECDSA_OIDS[0]), &der::DER_NULL]))),
            ("PSS without parameters", changed(2, pss_ai)),
            ("compressed point", changed(6, spki(&key(1), true))),
            ("issuer unique ID", {
                let mut p = tbs("Root", "Root", &key(1));
                p.insert(7, der::tlv(der::context_primitive(1), &[&[0, 1]]));
                sign(&p, &key(1))
            }),
            ("extension twice", changed(7, twice)),
            ("key usage not a BIT STRING", changed(7, ku(&der::octets(&[1])))),
            ("key usage with an element after", changed(7, ku(&[3, 1, 0, 5, 0]))),
            ("path length 2^31", changed(7, bc(&[&der::tlv(der::BOOLEAN, &[&[0xff]]), &der::int(1 << 31)]))),
            ("path length -1", changed(7, bc(&[&der::tlv(der::INTEGER, &[&[0xff]])]))),
            ("basic constraints with more", changed(7, bc(&[&der::int(1), &der::int(1)]))),
            ("empty extended key usage", changed(7, eku(&[]))),
            ("extended key usage not OIDs", changed(7, eku(&[&der::int(1)]))),
        ] {
            let c = Certificate::from_der(&der).unwrap_or_else(|_| panic!("{what} decodes"));
            assert!(!c.in_profile(), "{what}");
        }
        let parts = tbs("Root", "Root", &key(1));
        let with_null = der::seq(&[&der::oid(ECDSA_OIDS[0]), &der::DER_NULL]);
        let c = Certificate::from_der(&sign_with(&parts, &key(1), &with_null)).unwrap();
        assert!(!c.in_profile(), "signatureAlgorithm other than the signature");
        let serial_20 = changed(1, der::tlv(der::INTEGER, &[&[0x01; 20]]));
        assert!(Certificate::from_der(&serial_20).unwrap().in_profile());
    }

    #[test]
    fn anchors_outside_the_profile() {
        let child = Certificate::from_der(&sign(&tbs("Child", "Root", &key(2)), &key(1))).unwrap();
        // v1 with a key in the profile: subject and key are all that count
        let mut v1 = tbs("Root", "Root", &key(1));
        v1.remove(0);
        let v1 = Certificate::from_der(&sign(&v1, &key(1))).unwrap();
        assert!(!v1.in_profile());
        assert!(child.issued_by(&v1));
        // the same key, but as a compressed point: outside the profile, it
        // issues nothing
        let compressed = Certificate::from_der(&changed(6, spki(&key(1), true))).unwrap();
        assert!(!child.issued_by(&compressed));
        let in_profile = Certificate::from_der(&changed(6, spki(&key(1), false))).unwrap();
        assert!(child.issued_by(&in_profile));
    }
}
