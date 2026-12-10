//! Signatures (README 2.10): Ed25519 and CMS signatures of one version or
//! of the whole container. The checks, and their order, follow
//! `spec/Amqhora/Signatures.lean`. Signing runs its checks in a read
//! transaction, signs without a transaction, and runs the same checks again
//! in the write transaction that stores the signature.

use std::collections::BTreeMap;
use std::fmt::{self, Write as _};

use rusqlite::params;
use rusqlite::types::{FromSql, FromSqlError, FromSqlResult, ValueRef};

use crate::cms::{self, Builder, CmsSignOptions, CmsSigner, Verification, VerifyOptions};
use crate::container::{Container, Inner};
use crate::content::Version;
use crate::encryption::mac;
use crate::error::{Code, Error, Result, fail};
use crate::id::{ContentHash, Id, to_hex};
use crate::rows::RowExt;
use crate::validation::MAX_CREATED_BY_BYTES;

/// What [`Container::verify`] finds.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum SignatureStatus {
    /// The signature is correct and its payload is what the version or the
    /// container is now.
    Valid,
    /// A correct signature of the container, which changed since it was
    /// signed.
    Changed,
    /// The signature is wrong, or the version no longer matches it.
    Invalid,
    /// A correct CMS signature without a certification path to one of the
    /// caller's trust anchors, or with one that breaks a rule of the path
    /// (key usage, basic constraints, path length, critical extensions), for
    /// the signer or the timestamp authority.
    Untrusted,
    /// A correct and trusted CMS signature with a certificate whose validity
    /// ended before the time it is validated at.
    Expired,
    /// As [`SignatureStatus::Expired`], for a certificate whose validity
    /// begins after that time.
    NotYetValid,
}

impl SignatureStatus {
    /// `valid`, `changed`, `invalid`, `untrusted`, `expired` or
    /// `not_yet_valid`.
    pub fn as_str(self) -> &'static str {
        match self {
            SignatureStatus::Valid => "valid",
            SignatureStatus::Changed => "changed",
            SignatureStatus::Invalid => "invalid",
            SignatureStatus::Untrusted => "untrusted",
            SignatureStatus::Expired => "expired",
            SignatureStatus::NotYetValid => "not_yet_valid",
        }
    }
}

impl fmt::Display for SignatureStatus {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// How a signature is made.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Scheme {
    /// Ed25519 with a public key of its own.
    Ed25519,
    /// CMS (RFC 5652): a detached SignedData with X.509 certificates.
    Cms,
}

impl Scheme {
    /// `ed25519` or `cms`, as `signatures.scheme` stores it.
    pub fn as_str(self) -> &'static str {
        match self {
            Scheme::Ed25519 => "ed25519",
            Scheme::Cms => "cms",
        }
    }
}

impl fmt::Display for Scheme {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl FromSql for Scheme {
    fn column_result(value: ValueRef<'_>) -> FromSqlResult<Self> {
        match value.as_str()? {
            "ed25519" => Ok(Scheme::Ed25519),
            "cms" => Ok(Scheme::Cms),
            _ => Err(FromSqlError::InvalidType),
        }
    }
}

/// A signature of one version or of the whole container. Whether its key is
/// trusted is the app's decision.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Signature {
    /// The signature's ID.
    pub id: Id,
    /// The signed version; `None` for a signature of the container.
    pub version: Option<Id>,
    /// How it is made.
    pub scheme: Scheme,
    /// A display name; `None` if none.
    pub signer: Option<String>,
    /// The public key; `None` without one (`cms`).
    pub public_key: Option<Vec<u8>>,
    /// The exact signed bytes: RFC 8785 JSON.
    pub payload: Vec<u8>,
    /// The signature bytes.
    pub signature: Vec<u8>,
    /// Unix milliseconds, UTC.
    pub created_at: i64,
}

/// A key that signs with Ed25519, such as [`SigningKey`](crate::SigningKey).
/// Implement it for keys kept elsewhere, e.g. in hardware.
///
/// The container calls [`Ed25519Signer::sign`] between the read transaction
/// that runs the checks of signing and the write transaction that runs them
/// again and stores the signature, so it holds no lock of the file, but it
/// holds the container's own lock: `sign` must not call that container (or
/// one that waits for it), which would deadlock, and a slow signer keeps
/// every other call to the container waiting. [`Ed25519Signer::public_key`]
/// is called before the lock is taken.
pub trait Ed25519Signer {
    /// The 32 bytes of the public key.
    fn public_key(&self) -> [u8; 32];
    /// The 64-byte Ed25519 signature of `message`.
    fn sign(&self, message: &[u8]) -> Result<[u8; 64]>;
}

impl Ed25519Signer for ed25519_dalek::SigningKey {
    fn public_key(&self) -> [u8; 32] {
        self.verifying_key().to_bytes()
    }

    fn sign(&self, message: &[u8]) -> Result<[u8; 64]> {
        Ok(ed25519_dalek::Signer::sign(self, message).to_bytes())
    }
}

impl Container {
    /// Signs one version of a file with an Ed25519 key and returns the
    /// signature's ID. `signer` is a display name (at most 1 KiB,
    /// `INVALID_TEXT`; empty means none). A version in the trash cannot be
    /// signed (`IN_TRASH`); the comment or author of a sealed version is
    /// covered by its MAC, which needs the container unlocked. A signed
    /// version is never pruned.
    pub fn sign_version(&self, file: Id, version: Id, key: &dyn Ed25519Signer, signer: &str) -> Result<Id> {
        let public = key.public_key();
        let mut sign = |payload: &[u8]| key.sign(payload).map(|s| s.to_vec());
        self.sign_version_with(file, version, signer, Scheme::Ed25519, Some(&public), &mut sign)
    }

    /// Signs one version of a file with CMS: it builds a detached SignedData
    /// (README 2.10) whose signature the external signer makes. The checks
    /// and errors are those of [`Container::sign_version`]; with a
    /// timestamper, a bad token is `INVALID_TIMESTAMP`, checked last. A
    /// signer that does not fit the profile, or returns a signature that does
    /// not verify with its certificate, is [`Error::Signing`]; one that
    /// fails, or a timestamper that fails, [`Error::Signer`]. Nothing changes
    /// then.
    pub fn sign_version_cms(
        &self,
        file: Id,
        version: Id,
        cms_signer: &dyn CmsSigner,
        signer: &str,
        options: CmsSignOptions<'_>,
    ) -> Result<Id> {
        let builder = Builder::new(cms_signer, options)?;
        let mut sign = |payload: &[u8]| builder.build(payload);
        self.sign_version_with(file, version, signer, Scheme::Cms, None, &mut sign)
    }

    /// Signs the whole container as it is now with an Ed25519 key: every
    /// file outside the trash that has content, with its current version.
    /// Later changes do not make the signature wrong; [`Container::verify`]
    /// reports them as [`SignatureStatus::Changed`].
    pub fn sign_container(&self, key: &dyn Ed25519Signer, signer: &str) -> Result<Id> {
        let public = key.public_key();
        let mut sign = |payload: &[u8]| key.sign(payload).map(|s| s.to_vec());
        self.sign_container_with(signer, Scheme::Ed25519, Some(&public), &mut sign)
    }

    /// Signs the whole container as it is now with CMS, as
    /// [`Container::sign_container`] does with Ed25519 and with the errors of
    /// [`Container::sign_version_cms`].
    pub fn sign_container_cms(
        &self,
        cms_signer: &dyn CmsSigner,
        signer: &str,
        options: CmsSignOptions<'_>,
    ) -> Result<Id> {
        let builder = Builder::new(cms_signer, options)?;
        let mut sign = |payload: &[u8]| builder.build(payload);
        self.sign_container_with(signer, Scheme::Cms, None, &mut sign)
    }

    /// Stores a SignedData as another program wrote it: of `version` of
    /// `file`, or of the container. It runs the checks of signing but takes
    /// the bytes as they are. For tests.
    #[doc(hidden)]
    pub fn store_cms(&self, file_version: Option<(Id, Id)>, der: &[u8], signer: &str) -> Result<Id> {
        let mut sign = |_: &[u8]| Ok(der.to_vec());
        match file_version {
            Some((file, version)) => self.sign_version_with(file, version, signer, Scheme::Cms, None, &mut sign),
            None => self.sign_container_with(signer, Scheme::Cms, None, &mut sign),
        }
    }

    /// Runs the checks of signing a version and stores what `sign` makes of
    /// its payload.
    fn sign_version_with(
        &self,
        file: Id,
        version: Id,
        signer: &str,
        scheme: Scheme,
        public: Option<&[u8]>,
        sign: &mut dyn FnMut(&[u8]) -> Result<Vec<u8>>,
    ) -> Result<Id> {
        let checks = |i: &Inner, _now: i64| {
            check_signer(signer)?;
            let n = i.file(file)?;
            let v = i.version_of(&n, version)?;
            if v.is_deleted() {
                return Err(fail(Code::InTrash, format!("version {version} is in the trash")));
            }
            if v.sealed && v.has_text {
                i.require_key()?;
            }
            i.version_payload(&v)
        };
        self.sign_twice(Some(version), signer, scheme, public, sign, &checks)
    }

    /// Runs the checks of signing the container and stores what `sign` makes
    /// of its payload.
    fn sign_container_with(
        &self,
        signer: &str,
        scheme: Scheme,
        public: Option<&[u8]>,
        sign: &mut dyn FnMut(&[u8]) -> Result<Vec<u8>>,
    ) -> Result<Id> {
        let container = self.info().container_id;
        let checks = |i: &Inner, now: i64| {
            check_signer(signer)?;
            i.container_payload(container, now)
        };
        self.sign_twice(None, signer, scheme, public, sign, &checks)
    }

    /// Runs the checks of a signing operation (after the new ID's) in a read
    /// transaction, calls `sign` on the payload outside any transaction, so
    /// that a slow signer or timestamper holds no lock of the file, and then
    /// runs the same checks again in the write transaction before storing. A
    /// check that fails there wins, and the signature is discarded; so is one
    /// of a payload that changed in between.
    fn sign_twice(
        &self,
        version: Option<Id>,
        signer: &str,
        scheme: Scheme,
        public: Option<&[u8]>,
        sign: &mut dyn FnMut(&[u8]) -> Result<Vec<u8>>,
        checks: &dyn Fn(&Inner, i64) -> Result<Vec<u8>>,
    ) -> Result<Id> {
        let inner = self.guard();
        let sid = inner.ids.next_id();
        let now = inner.now();
        let pass = |i: &Inner| {
            i.check_new_id(sid)?;
            checks(i, now)
        };
        let payload = inner.transaction(false, pass)?;
        let signature = sign(&payload)?;
        inner.transaction(true, |i| {
            if pass(i)? != payload {
                return Err(Error::Signing("the container changed while signing; sign again".into()));
            }
            i.add_signature(sid, version, scheme, public, &signature, signer, &payload, now)
        })?;
        Ok(sid)
    }

    /// Checks a signature and compares what it covers with the container as
    /// it is now. A signature of a sealed version with a comment or author
    /// needs the container unlocked. Whether an Ed25519 key is trusted is the
    /// app's decision; a CMS signature needs trust anchors and a time
    /// ([`Container::verify_with`]), without them it is at best
    /// [`SignatureStatus::Untrusted`].
    pub fn verify(&self, id: Id) -> Result<SignatureStatus> {
        self.verify_with(id, VerifyOptions::new()).map(|v| v.status)
    }

    /// Checks a signature as [`Container::verify`] does; a CMS signature also
    /// against the trust anchors and at the time of `options` (README 2.10).
    /// A SignedData that does not decode or is over a limit is `CORRUPT`, one
    /// outside the profile `UNSUPPORTED_VERSION`. Anchors without a time are
    /// an [`Error::InvalidArgument`].
    pub fn verify_with(&self, id: Id, options: VerifyOptions) -> Result<Verification> {
        if !options.anchors.is_empty() && options.time.is_none() {
            return Err(Error::InvalidArgument("VerifyOptions with anchors needs a time".into()));
        }
        let container = self.info().container_id;
        self.view(|i| {
            let Some(g) = i.signatures("WHERE id = ?", [id])?.into_iter().next() else {
                return Err(fail(Code::NotFound, format!("no signature {id}")));
            };
            let version = match g.version {
                None => None,
                Some(vid) => {
                    let v = i.version(vid)?;
                    if v.sealed && v.has_text {
                        i.require_key()?;
                    }
                    Some(v)
                }
            };
            let now = || -> Result<SignatureStatus> {
                let (now, otherwise) = match &version {
                    None => (i.container_payload(container, g.created_at)?, SignatureStatus::Changed),
                    Some(v) => (i.version_payload(v)?, SignatureStatus::Invalid),
                };
                Ok(if now == g.payload { SignatureStatus::Valid } else { otherwise })
            };
            match g.scheme {
                Scheme::Ed25519 => {
                    if !ed25519_valid(g.public_key.as_deref(), &g.payload, &g.signature) {
                        return Ok(Verification::of(SignatureStatus::Invalid));
                    }
                    Ok(Verification::of(now()?))
                }
                Scheme::Cms => cms::verify_cms(&g.signature, &g.payload, &options, now),
            }
        })
    }

    /// Every signature, oldest first.
    pub fn signatures(&self) -> Result<Vec<Signature>> {
        self.view(|i| i.signatures("ORDER BY created_at, id", []))
    }

    /// The signatures of one version, oldest first; `NOT_FOUND` for an
    /// unknown version.
    pub fn version_signatures(&self, version: Id) -> Result<Vec<Signature>> {
        self.view(|i| {
            i.version(version)?;
            i.signatures("WHERE version_id = ? ORDER BY created_at, id", [version])
        })
    }
}

fn check_signer(signer: &str) -> Result<()> {
    if signer.len() > MAX_CREATED_BY_BYTES {
        return Err(fail(Code::InvalidText, format!("the signer's name is longer than {MAX_CREATED_BY_BYTES} bytes")));
    }
    Ok(())
}

/// Whether `signature` is a correct Ed25519 signature of `payload` by
/// `public_key`, by the rule of libsodium's `crypto_sign_verify_detached`
/// that every implementation follows: `s` below the group order; the public
/// key a canonical encoding (y < p) of a point that is not of small order;
/// R a point that is not of small order; and the equation without the
/// cofactor, with R compared byte for byte.
pub(crate) fn ed25519_valid(public_key: Option<&[u8]>, payload: &[u8], signature: &[u8]) -> bool {
    let Some(Ok(bytes)) = public_key.map(<&[u8; 32]>::try_from) else {
        return false;
    };
    let (Ok(key), Ok(sig)) =
        (ed25519_dalek::VerifyingKey::from_bytes(bytes), ed25519_dalek::Signature::from_slice(signature))
    else {
        return false;
    };
    // decoding takes y modulo p; only the canonical encoding encodes again the same
    if key.to_edwards().compress().as_bytes() != bytes {
        return false;
    }
    // s < L, R and the key not of small order, R compared as encoded
    key.verify_strict(payload, &sig).is_ok()
}

impl Inner {
    #[allow(clippy::too_many_arguments)]
    fn add_signature(
        &self,
        sid: Id,
        version: Option<Id>,
        scheme: Scheme,
        public: Option<&[u8]>,
        signature: &[u8],
        signer: &str,
        payload: &[u8],
        now: i64,
    ) -> Result<()> {
        let scope = if version.is_some() { "version" } else { "container" };
        let signer = (!signer.is_empty()).then_some(signer);
        self.conn
            .prepare_cached(
                "INSERT INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, \
                 created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            )?
            .execute(params![sid, scope, version, scheme.as_str(), signer, public, payload, signature, now])?;
        Ok(())
    }

    fn signatures(&self, filter: &str, args: impl rusqlite::Params) -> Result<Vec<Signature>> {
        let sql = format!(
            "SELECT id, version_id, scheme, signer, public_key, payload, signature, created_at FROM signatures {filter}"
        );
        self.rows(&sql, args, |r| {
            Ok(Signature {
                id: r.col(0)?,
                version: r.col(1)?,
                scheme: r.col(2)?,
                signer: r.col::<Option<String>>(3)?.filter(|s| !s.is_empty()),
                public_key: r.col(4)?,
                payload: r.col(5)?,
                signature: r.col(6)?,
                created_at: r.col(7)?,
            })
        })
    }

    /// What a signature of `v` covers: of a sealed version's comment and
    /// author only their MACs, which need the key.
    fn version_payload(&self, v: &Version) -> Result<Vec<u8>> {
        version_payload(self.key.as_ref().map(|k| &k.content), v)
    }

    /// What a signature of the container at the time `now` covers: every
    /// file outside the trash that has content, by node ID.
    fn container_payload(&self, container: Id, now: i64) -> Result<Vec<u8>> {
        let candidates = self.rows(
            "SELECT n.id, n.head_version_id, v.blob_hash FROM nodes n \
             JOIN versions v ON v.id = n.head_version_id WHERE n.type = 'file' ORDER BY n.id",
            [],
            |r| Ok((r.col::<Id>(0)?, r.col::<Id>(1)?, r.col::<ContentHash>(2)?)),
        )?;
        let mut files = Vec::new();
        for (node, head, hash) in candidates {
            if self.in_trash(node)? {
                continue;
            }
            files.push(Jcs::Object(BTreeMap::from([
                ("node_id", Jcs::from(node.to_string())),
                ("version_id", Jcs::from(head.to_string())),
                ("blob_hash", Jcs::from(hash.hex())),
            ])));
        }
        let payload = Jcs::Object(BTreeMap::from([
            ("scope", Jcs::from("container")),
            ("container_id", Jcs::from(container.to_string())),
            ("signed_at", Jcs::Int(i128::from(now))),
            ("files", Jcs::Array(files)),
        ]));
        Ok(payload.to_string().into_bytes())
    }
}

/// What a signature of `v` covers: of a sealed version's comment and author
/// only their MACs with `content_key`, the content MAC key; `LOCKED` without
/// it.
pub(crate) fn version_payload(content_key: Option<&[u8; 32]>, v: &Version) -> Result<Vec<u8>> {
    let mut fields = BTreeMap::from([
        ("scope", Jcs::from("version")),
        ("node_id", Jcs::from(v.file.to_string())),
        ("version_id", Jcs::from(v.id.to_string())),
        ("blob_hash", Jcs::from(v.hash.hex())),
        ("size", Jcs::Int(i128::from(v.size))),
        ("media_type", Jcs::from(v.media_type.as_str())),
        ("created_at", Jcs::Int(i128::from(v.created_at))),
    ]);
    for (key, mac_key, value) in
        [("comment", "comment_mac", &v.comment), ("created_by", "created_by_mac", &v.created_by)]
    {
        match value.as_deref() {
            None | Some("") => {}
            Some(text) if v.sealed => {
                let k = content_key.ok_or_else(|| fail(Code::Locked, "the container is locked"))?;
                fields.insert(mac_key, Jcs::from(to_hex(&mac(k, text.as_bytes()))));
            }
            Some(text) => {
                fields.insert(key, Jcs::from(text));
            }
        }
    }
    Ok(Jcs::Object(fields).to_string().into_bytes())
}

/// RFC 8785 canonical JSON for strings, integers, arrays and objects with
/// ASCII keys (whose byte order is their UTF-16 order).
enum Jcs {
    String(String),
    Int(i128),
    Array(Vec<Jcs>),
    Object(BTreeMap<&'static str, Jcs>),
}

impl From<&str> for Jcs {
    fn from(s: &str) -> Jcs {
        Jcs::String(s.to_owned())
    }
}

impl From<String> for Jcs {
    fn from(s: String) -> Jcs {
        Jcs::String(s)
    }
}

impl fmt::Display for Jcs {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Jcs::String(s) => write_jcs_string(f, s),
            Jcs::Int(n) => write!(f, "{n}"),
            Jcs::Array(items) => {
                f.write_char('[')?;
                for (i, item) in items.iter().enumerate() {
                    if i > 0 {
                        f.write_char(',')?;
                    }
                    write!(f, "{item}")?;
                }
                f.write_char(']')
            }
            Jcs::Object(fields) => {
                f.write_char('{')?;
                for (i, (k, v)) in fields.iter().enumerate() {
                    if i > 0 {
                        f.write_char(',')?;
                    }
                    write_jcs_string(f, k)?;
                    write!(f, ":{v}")?;
                }
                f.write_char('}')
            }
        }
    }
}

fn write_jcs_string(f: &mut fmt::Formatter<'_>, s: &str) -> fmt::Result {
    f.write_char('"')?;
    for c in s.chars() {
        match c {
            '"' => f.write_str("\\\"")?,
            '\\' => f.write_str("\\\\")?,
            '\u{8}' => f.write_str("\\b")?,
            '\t' => f.write_str("\\t")?,
            '\n' => f.write_str("\\n")?,
            '\u{c}' => f.write_str("\\f")?,
            '\r' => f.write_str("\\r")?,
            c if c < ' ' => write!(f, "\\u{:04x}", c as u32)?,
            c => f.write_char(c)?,
        }
    }
    f.write_char('"')
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canonical_json() {
        let j = Jcs::Object(BTreeMap::from([
            ("b", Jcs::from("q\"\\\u{8}\t\n\u{c}\r\u{1}\u{7f}é\u{feff}")),
            ("a", Jcs::Array(vec![Jcs::Int(-1), Jcs::Array(vec![])])),
        ]));
        assert_eq!(j.to_string(), "{\"a\":[-1,[]],\"b\":\"q\\\"\\\\\\b\\t\\n\\f\\r\\u0001\u{7f}é\u{feff}\"}");
    }
}
