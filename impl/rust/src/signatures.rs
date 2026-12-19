//! Signatures (SPECIFICATION 2.10): Ed25519 signatures of one version or of the
//! whole container. The checks, and their order, follow
//! `spec/Amqhora/Signatures.lean`. Signing runs its checks in a read
//! transaction, signs without a transaction, and runs the same checks again
//! in the write transaction that stores the signature.

use std::collections::BTreeMap;
use std::fmt::{self, Write as _};

use rusqlite::types::ValueRef;

use crate::container::{Container, Inner};
use crate::content::Version;
use crate::encryption::mac;
use crate::error::{Code, Db, Error, Result, fail, fail_at};
use crate::groups::Signatures;
use crate::id::{ContentHash, Id, OptionSql, to_hex};
use crate::rows::{Column, RowExt, check_signature};
use crate::validation::MAX_CREATED_BY_BYTES;

/// What [`Signatures::verify`] finds.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum SignatureStatus {
    /// The signature is correct and its payload is what the version or the
    /// container is now.
    Valid,
    /// A correct signature of the container, which changed since it was
    /// signed.
    Changed,
    /// The signature is wrong, or the version no longer matches it.
    Invalid,
}

impl SignatureStatus {
    /// `valid`, `changed` or `invalid`.
    pub fn as_str(self) -> &'static str {
        match self {
            SignatureStatus::Valid => "valid",
            SignatureStatus::Changed => "changed",
            SignatureStatus::Invalid => "invalid",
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
#[non_exhaustive]
pub enum Scheme {
    /// Ed25519 with a public key of its own.
    Ed25519,
    /// CMS (reserved, planned: verifying one is `UNSUPPORTED_VERSION`).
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

impl Column for Scheme {
    fn column(v: ValueRef<'_>) -> Result<Self> {
        match String::column(v)?.as_str() {
            "ed25519" => Ok(Scheme::Ed25519),
            "cms" => Ok(Scheme::Cms),
            other => Err(fail(Code::Corrupt, format!("unknown signature scheme {other:?}"))),
        }
    }
}

/// A signature of one version or of the whole container. Whether its key is
/// trusted is the app's decision.
#[derive(Clone, Debug, PartialEq, Eq)]
#[non_exhaustive]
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

/// A key that signs with Ed25519, such as [`SigningKey`].
/// Implement it for keys kept elsewhere, e.g. in hardware.
///
/// The container calls [`Ed25519Signer::sign`] between the read transaction
/// that runs the checks of signing and the write transaction that runs them
/// again and stores the signature. It holds no lock then, neither of the
/// file nor its own: other calls to the container run meanwhile, also from
/// `sign`. [`Ed25519Signer::public_key`] is called before the lock is taken.
pub trait Ed25519Signer {
    /// The 32 bytes of the public key.
    fn public_key(&self) -> [u8; 32];
    /// The 64-byte Ed25519 signature of `message`. An error, such as a
    /// token that was unplugged, fails the signing operation with
    /// [`Error::Signer`], whose source it is. A signature that does not
    /// verify against [`Ed25519Signer::public_key`] fails it with
    /// [`Error::InvalidArgument`]; nothing is stored then.
    fn sign(&self, message: &[u8]) -> std::result::Result<[u8; 64], SignerError>;
}

/// The error of an [`Ed25519Signer`]: any error, which
/// [`Error::Signer`] carries as its source.
pub type SignerError = Box<dyn std::error::Error + Send + Sync + 'static>;

/// An Ed25519 private key held in memory, which signs as an
/// [`Ed25519Signer`]. It is wiped when dropped.
pub struct SigningKey(ed25519_dalek::SigningKey);

impl SigningKey {
    /// The key of a 32-byte seed (RFC 8032), e.g. one from the system's
    /// keychain.
    pub fn from_bytes(seed: &[u8; 32]) -> SigningKey {
        SigningKey(ed25519_dalek::SigningKey::from_bytes(seed))
    }
}

impl fmt::Debug for SigningKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SigningKey").field("public_key", &to_hex(&self.public_key())).finish_non_exhaustive()
    }
}

impl Ed25519Signer for SigningKey {
    fn public_key(&self) -> [u8; 32] {
        self.0.verifying_key().to_bytes()
    }

    fn sign(&self, message: &[u8]) -> std::result::Result<[u8; 64], SignerError> {
        Ok(ed25519_dalek::Signer::sign(&self.0, message).to_bytes())
    }
}

/// The checks of a signing operation with the signature's ID and the time;
/// returns the payload.
type SignCheck<'a> = dyn Fn(&Inner, Id, i64) -> Result<Vec<u8>> + 'a;

impl Container {
    /// Signs in two passes: `check` runs the checks of a signing operation
    /// in a read transaction and returns the payload, which `key` signs
    /// without any lock, so that a slow signer keeps no other call waiting;
    /// then `check` runs again in the write transaction that stores the
    /// signature. A check that fails there wins, and the signature is
    /// discarded; so is one of a payload that changed in between
    /// ([`Error::Signing`]), and one that does not verify against the key's
    /// own public key ([`Error::InvalidArgument`]), before the lock is taken.
    fn sign_twice(
        &self,
        version: Option<Id>,
        key: &dyn Ed25519Signer,
        signer: &str,
        check: &SignCheck<'_>,
    ) -> Result<Id> {
        let public = key.public_key();
        let (sid, now) = {
            let inner = self.guard()?;
            (inner.ids.next_id(), inner.now())
        };
        let payload = self.view(|i| check(i, sid, now))?;
        let signature = key.sign(&payload).map_err(Error::Signer)?;
        if !ed25519_valid(Some(&public), &payload, &signature) {
            return Err(Error::InvalidArgument(
                "the signer's signature does not verify against its own public key".into(),
            ));
        }
        self.guard()?.transaction(true, |i| {
            if check(i, sid, now)? != payload {
                return Err(Error::Signing("the container changed while signing; sign again".into()));
            }
            i.add_signature(sid, version, &public, &signature, signer, &payload, now)
        })?;
        Ok(sid)
    }
}

impl Signatures<'_> {
    /// Signs one version of a file with an Ed25519 key and returns the
    /// signature's ID. `signer` is a display name (at most 1 KiB,
    /// `INVALID_TEXT`; empty means none). A version in the trash cannot be
    /// signed (`IN_TRASH`); the comment or author of a sealed version is
    /// covered by its MAC, which needs the container unlocked. A signed
    /// version is never pruned.
    pub fn sign_version(&self, file: Id, version: Id, key: &dyn Ed25519Signer, signer: &str) -> Result<Id> {
        let check = |i: &Inner, sid: Id, _now: i64| i.check_sign_version(sid, file, version, signer);
        self.c.sign_twice(Some(version), key, signer, &check)
    }

    /// Signs the whole container as it is now with an Ed25519 key: every
    /// file outside the trash that has content, with its current version.
    /// Later changes do not make the signature wrong; [`Signatures::verify`]
    /// reports them as [`SignatureStatus::Changed`].
    pub fn sign_container(&self, key: &dyn Ed25519Signer, signer: &str) -> Result<Id> {
        let container = self.c.info().container_id;
        let check = |i: &Inner, sid: Id, now: i64| i.check_sign_container(sid, container, signer, now);
        self.c.sign_twice(None, key, signer, &check)
    }

    /// Checks a signature and compares what it covers with the container as
    /// it is now. A signature of a sealed version with a comment or author
    /// needs the container unlocked; a `cms` signature is
    /// `UNSUPPORTED_VERSION`. Whether the key is trusted is the app's
    /// decision.
    pub fn verify(&self, id: Id) -> Result<SignatureStatus> {
        let container = self.c.info().container_id;
        self.c.view(|i| {
            let Some(g) = i.signatures("WHERE id = ?", [id.sql()])?.into_iter().next() else {
                return Err(fail_at(Code::NotFound, id, format!("no signature {id}")));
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
            if g.scheme != Scheme::Ed25519 {
                return Err(fail(
                    Code::UnsupportedVersion,
                    format!("{} signatures need a newer version of this library", g.scheme),
                ));
            }
            if !ed25519_valid(g.public_key.as_deref(), &g.payload, &g.signature) {
                return Ok(SignatureStatus::Invalid);
            }
            let (now, otherwise) = match &version {
                None => (i.container_payload(container, g.created_at)?, SignatureStatus::Changed),
                Some(v) => (i.version_payload(v)?, SignatureStatus::Invalid),
            };
            Ok(if now == g.payload { SignatureStatus::Valid } else { otherwise })
        })
    }

    /// Every signature, oldest first.
    pub fn all(&self) -> Result<Vec<Signature>> {
        self.c.view(|i| i.signatures("ORDER BY created_at, id", []))
    }

    /// The signatures of one version, oldest first; `NOT_FOUND` for an
    /// unknown version.
    pub fn of_version(&self, version: Id) -> Result<Vec<Signature>> {
        self.c.view(|i| {
            i.version(version)?;
            i.signatures("WHERE version_id = ? ORDER BY created_at, id", [version.sql()])
        })
    }
}

/// `INVALID_TEXT` for a signer's name over 1 KiB.
fn check_signer(signer: &str) -> Result<()> {
    ensure!(
        signer.len() <= MAX_CREATED_BY_BYTES,
        Code::InvalidText,
        "the signer's name is longer than {MAX_CREATED_BY_BYTES} bytes"
    );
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
    /// The checks of [`Signatures::sign_version`], in the order of
    /// SPECIFICATION 3.3, `sign_version`; returns the payload to sign.
    fn check_sign_version(&self, sid: Id, file: Id, version: Id, signer: &str) -> Result<Vec<u8>> {
        self.check_new_id(sid)?; // ID_TAKEN, HARD_DELETED
        check_signer(signer)?; // INVALID_TEXT
        let n = need!(self.find(file)?, Code::NotFound, @file, "no node {file}");
        ensure!(n.is_file(), Code::NotAFile, @file, "node {file} is not a file");
        let v = self.find_version(version)?.filter(|v| v.file == file);
        let v = need!(v, Code::NotFound, @version, "no version {version} of {file}");
        ensure!(!v.is_deleted(), Code::InTrash, @version, "version {version} is in the trash");
        if v.sealed && v.has_text {
            self.require_key()?; // NOT_ENCRYPTED, LOCKED
        }
        self.version_payload(&v)
    }

    /// The checks of [`Signatures::sign_container`], in the order of
    /// SPECIFICATION 3.3, `sign_container`; returns the payload to sign.
    fn check_sign_container(&self, sid: Id, container: Id, signer: &str, now: i64) -> Result<Vec<u8>> {
        self.check_new_id(sid)?; // ID_TAKEN, HARD_DELETED
        check_signer(signer)?; // INVALID_TEXT
        self.container_payload(container, now)
    }

    #[allow(clippy::too_many_arguments)]
    fn add_signature(
        &self,
        sid: Id,
        version: Option<Id>,
        public: &[u8; 32],
        signature: &[u8; 64],
        signer: &str,
        payload: &[u8],
        now: i64,
    ) -> Result<()> {
        let scope = if version.is_some() { "version" } else { "container" };
        let signer = (!signer.is_empty()).then_some(signer);
        self.conn
            .prepare_cached(
                "INSERT INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, \
                 created_at) VALUES (?, ?, ?, 'ed25519', ?, ?, ?, ?, ?)",
            )
            .db()?
            .execute(params![sid, scope, version.sql(), signer, &public[..], payload, &signature[..], now])
            .db()?;
        Ok(())
    }

    fn signatures(&self, filter: &str, args: impl rusqlite::Params) -> Result<Vec<Signature>> {
        let sql = format!(
            "SELECT id, version_id, scheme, signer, public_key, payload, signature, created_at, scope FROM signatures \
             {filter}"
        );
        self.rows(&sql, args, |r| {
            let (key, signature): (Option<Vec<u8>>, Vec<u8>) = (r.col(4)?, r.col(6)?);
            let (scope, scheme): (String, String) = (r.col(8)?, r.col(2)?);
            check_signature(&scope, r.col(1)?, &scheme, r.get_ref(3).db()?, key.as_deref(), &signature)?;
            Ok(Signature {
                id: r.col(0)?,
                version: r.col(1)?,
                scheme: r.col(2)?,
                signer: r.col::<Option<String>>(3)?.filter(|s| !s.is_empty()),
                public_key: key,
                payload: r.col(5)?,
                signature,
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
