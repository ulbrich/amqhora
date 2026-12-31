//! Field encryption (SPECIFICATION 2.11): one random data key per container, stored
//! only wrapped, once per password or app key that unlocks it.

use std::fmt;
use std::sync::Arc;

use argon2::{Algorithm, Argon2, Params};
use chacha20poly1305::{AeadInOut, KeyInit, XChaCha20Poly1305, XNonce};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use rusqlite::types::ValueRef;
use serde::de::{Deserializer, Visitor};
use serde_json::Value;
use sha2::{Digest, Sha256};
use zeroize::{Zeroize, Zeroizing};

use crate::container::{Container, Inner};
use crate::error::{Code, Db, Error, Result, fail};
use crate::groups::Encryption;
use crate::id::{ContentHash, Id, from_hex, to_hex};
use crate::options::{MAX_ARGON2_MEMORY_KIB, MAX_ARGON2_PASSES, MIN_ARGON2_MEMORY_KIB};
use crate::rows::{Column, RowExt, SqlValue, check_wrapping, utf8};
use crate::sources::RandomSource;
use crate::validation::{MAX_CREATED_BY_BYTES, valid_name};

/// The size of the data key and of raw app keys: 256 bits.
pub const DATA_KEY_SIZE: usize = 32;
/// The longest password, in bytes of UTF-8.
pub const MAX_PASSWORD_BYTES: usize = 1024;

const SEALED_VERSION: u8 = 0x01;
pub(crate) const KEY_ID_SIZE: usize = 16;
const NONCE_SIZE: usize = 24;
const TAG_SIZE: usize = 16;
/// Version byte, key ID, nonce and tag: 57 bytes.
pub(crate) const SEALED_OVERHEAD: usize = 1 + KEY_ID_SIZE + NONCE_SIZE + TAG_SIZE;
const HEADER_SIZE: usize = 1 + KEY_ID_SIZE;
const SALT_SIZE: usize = 16;

/// The encryption of sealed content and previews.
pub(crate) const CIPHER: &str = "xchacha20poly1305";

/// How a wrapping of the data key is unlocked.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum Kdf {
    /// With a password, through Argon2id.
    Argon2id,
    /// With a 256-bit key from the app.
    Raw,
}

impl Kdf {
    /// `argon2id` or `raw`, as `encryption_keys.kdf` stores it.
    pub fn as_str(self) -> &'static str {
        match self {
            Kdf::Argon2id => "argon2id",
            Kdf::Raw => "raw",
        }
    }
}

impl fmt::Display for Kdf {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl Column for Kdf {
    fn column(v: ValueRef<'_>) -> Result<Self> {
        match String::column(v)?.as_str() {
            "argon2id" => Ok(Kdf::Argon2id),
            "raw" => Ok(Kdf::Raw),
            other => Err(fail(Code::Corrupt, format!("unknown kdf {other:?}"))),
        }
    }
}

/// One way of unlocking the data key, without any secret.
#[derive(Clone, Debug, PartialEq, Eq)]
#[non_exhaustive]
pub struct KeyInfo {
    /// The wrapping's ID.
    pub id: Id,
    /// The data key it unlocks.
    pub key_id: Id,
    /// A password or a key from the app.
    pub kdf: Kdf,
    /// What it is, e.g. `recovery key`; `None` if none.
    pub label: Option<String>,
    /// Unix milliseconds, UTC.
    pub created_at: i64,
}

/// The unlocked data key with the keys HKDF derives from it. It is wiped when
/// dropped.
pub(crate) struct DataKey {
    pub(crate) id: [u8; KEY_ID_SIZE],
    key: [u8; DATA_KEY_SIZE],
    pub(crate) seal: [u8; 32],
    pub(crate) name: [u8; 32],
    pub(crate) content: [u8; 32],
}

impl Drop for DataKey {
    fn drop(&mut self) {
        self.wipe();
    }
}

impl DataKey {
    /// The data key `key` with the ID `id` and its derived keys:
    /// HKDF-SHA-256 with an empty salt and the info `amqhora/1 <purpose>`.
    pub(crate) fn new(id: [u8; KEY_ID_SIZE], key: &[u8; DATA_KEY_SIZE]) -> DataKey {
        let mut k = DataKey { id, key: *key, seal: [0; 32], name: [0; 32], content: [0; 32] };
        let hkdf = Hkdf::<Sha256>::new(None, key);
        for (out, purpose) in [(&mut k.seal, "seal"), (&mut k.name, "name"), (&mut k.content, "content")] {
            hkdf.expand(format!("amqhora/1 {purpose}").as_bytes(), out).expect("32 bytes are a valid HKDF length");
        }
        k
    }

    /// A second copy of this key, wiped when it is dropped.
    pub(crate) fn duplicate(&self) -> DataKey {
        DataKey::new(self.id, &self.key)
    }

    /// Overwrites the key and the derived keys with zeros.
    pub(crate) fn wipe(&mut self) {
        self.key.zeroize();
        self.seal.zeroize();
        self.name.zeroize();
        self.content.zeroize();
    }

    /// The MAC of a name with the name MAC key.
    pub(crate) fn name_mac(&self, name: &[u8]) -> Vec<u8> {
        mac(&self.name, name).to_vec()
    }
}

/// HMAC-SHA-256.
pub(crate) fn mac(key: &[u8], data: &[u8]) -> [u8; 32] {
    let mut h = <Hmac<Sha256> as KeyInit>::new_from_slice(key).expect("HMAC takes keys of any length");
    h.update(data);
    h.finalize().into_bytes().into()
}

/// SHA-256 of plain content, or HMAC-SHA-256 of sealed content.
pub(crate) enum Hasher {
    Plain(Sha256),
    Keyed(Box<Hmac<Sha256>>),
}

impl Hasher {
    /// SHA-256, or HMAC-SHA-256 with `key`.
    pub(crate) fn new(key: Option<&[u8]>) -> Hasher {
        match key {
            None => Hasher::Plain(Sha256::new()),
            Some(k) => Hasher::Keyed(Box::new(
                <Hmac<Sha256> as KeyInit>::new_from_slice(k).expect("HMAC takes keys of any length"),
            )),
        }
    }

    pub(crate) fn update(&mut self, data: &[u8]) {
        match self {
            Hasher::Plain(h) => Digest::update(h, data),
            Hasher::Keyed(h) => Mac::update(h.as_mut(), data),
        }
    }

    pub(crate) fn finish(self) -> ContentHash {
        ContentHash(match self {
            Hasher::Plain(h) => h.finalize().into(),
            Hasher::Keyed(h) => h.finalize().into_bytes().into(),
        })
    }
}

/// The associated data that binds a sealed value to its place:
/// `table.column`, a zero byte, then the row's key.
pub(crate) fn seal_context(column: &str, row: &[&[u8]]) -> Vec<u8> {
    let mut out = column.as_bytes().to_vec();
    out.push(0);
    for r in row {
        out.extend_from_slice(r);
    }
    out
}

/// Seals `plain`: version byte, key ID, nonce, then the ciphertext with its
/// tag. The header and `context` are the associated data.
pub(crate) fn seal_with(
    random: &dyn RandomSource,
    key: &[u8; 32],
    key_id: &[u8; KEY_ID_SIZE],
    context: &[u8],
    plain: &[u8],
) -> Result<Vec<u8>> {
    let mut nonce = [0u8; NONCE_SIZE];
    random.fill(&mut nonce)?;
    let mut out = Vec::with_capacity(SEALED_OVERHEAD + plain.len());
    out.push(SEALED_VERSION);
    out.extend_from_slice(key_id);
    out.extend_from_slice(&nonce);
    let mut aad = out[..HEADER_SIZE].to_vec();
    aad.extend_from_slice(context);
    let mut body = plain.to_vec();
    XChaCha20Poly1305::new(key.into())
        .encrypt_in_place(&XNonce::from(nonce), &aad, &mut body)
        .map_err(|_| Error::Internal("a value is too long to seal".into()))?;
    out.extend_from_slice(&body);
    Ok(out)
}

/// The first bytes of every value sealed with `key`: the version byte and
/// the key's ID.
pub(crate) fn sealed_header(key: &DataKey) -> [u8; HEADER_SIZE] {
    let mut out = [SEALED_VERSION; HEADER_SIZE];
    out[1..].copy_from_slice(&key.id);
    out
}

/// Opens a sealed value; `None` if it is damaged, sealed with another key or
/// for another place.
pub(crate) fn open_with(key: &[u8; 32], key_id: &[u8; KEY_ID_SIZE], context: &[u8], sealed: &[u8]) -> Option<Vec<u8>> {
    if sealed.len() < SEALED_OVERHEAD || sealed[0] != SEALED_VERSION || sealed[1..HEADER_SIZE] != key_id[..] {
        return None;
    }
    let nonce: [u8; NONCE_SIZE] = sealed[HEADER_SIZE..HEADER_SIZE + NONCE_SIZE].try_into().ok()?;
    let mut aad = sealed[..HEADER_SIZE].to_vec();
    aad.extend_from_slice(context);
    let mut body = sealed[HEADER_SIZE + NONCE_SIZE..].to_vec();
    XChaCha20Poly1305::new(key.into()).decrypt_in_place(&XNonce::from(nonce), &aad, &mut body).ok()?;
    Some(body)
}

/// A row of `encryption_keys` without its label and time, from
/// [`Inner::wrap_with`].
pub(crate) struct WrappedKey {
    wid: Id,
    key_id: [u8; KEY_ID_SIZE],
    kdf: Kdf,
    params: Option<String>,
    wrapped: Vec<u8>,
}

/// A password or a raw key.
#[derive(Clone, Copy)]
pub(crate) enum Secret<'a> {
    Password(&'a [u8]),
    Raw(&'a [u8; DATA_KEY_SIZE]),
}

impl<'a> Secret<'a> {
    /// A password of 1 to 1,024 bytes, as a new one must be.
    pub(crate) fn password(p: &'a str) -> Option<Secret<'a>> {
        (!p.is_empty() && p.len() <= MAX_PASSWORD_BYTES).then_some(Secret::Password(p.as_bytes()))
    }

    /// A key of 32 bytes.
    pub(crate) fn raw(k: &'a [u8]) -> Option<Secret<'a>> {
        k.try_into().ok().map(Secret::Raw)
    }

    fn kdf(self) -> Kdf {
        match self {
            Secret::Password(_) => Kdf::Argon2id,
            Secret::Raw(_) => Kdf::Raw,
        }
    }
}

/// `encryption_keys.kdf_params` of a password.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Argon2Params {
    pub(crate) memory_kib: u32,
    pub(crate) passes: u32,
}

impl Argon2Params {
    /// The key-encryption key of `password`: Argon2id, version 0x13, one lane.
    pub(crate) fn derive(&self, password: &[u8], salt: &[u8]) -> Result<Zeroizing<[u8; 32]>> {
        let params = Params::new(self.memory_kib, self.passes, 1, Some(32))
            .map_err(|e| Error::Internal(format!("Argon2id: {e}")))?;
        let mut out = Zeroizing::new([0u8; 32]);
        Argon2::new(Algorithm::Argon2id, argon2::Version::V0x13, params)
            .hash_password_into(password, salt, out.as_mut())
            .map_err(|e| Error::Internal(format!("Argon2id: {e}")))?;
        Ok(out)
    }
}

/// Reads `kdf_params` from a file, which is untrusted (rule R10): a JSON
/// object (RFC 8259) whose member names are compared exactly, after their
/// escapes; the salt hex digits only, the numbers integers within their
/// limits; else `CORRUPT`. Text that is not UTF-8 is `CORRUPT` too. Other
/// members are ignored, also if they hold escapes of lone surrogates, which
/// JSON allows, or are nested deeply (SQLite's `json_valid` accepts 1,000
/// levels): they are checked without recursion. Of a member given twice
/// the last counts.
pub(crate) fn parse_argon2_params(text: &[u8]) -> Result<(Argon2Params, Vec<u8>)> {
    let invalid = || fail(Code::Corrupt, "invalid kdf_params");
    let text = std::str::from_utf8(text).map_err(|_| invalid())?;
    let known = known_members(text).ok_or_else(invalid)?;
    let salt = known.salt.as_ref().and_then(Value::as_str).ok_or_else(invalid)?;
    let number = |v: &Option<Value>| v.as_ref().and_then(Value::as_i64).ok_or_else(invalid);
    let (memory, passes, lanes) = (number(&known.memory_kib)?, number(&known.passes)?, number(&known.lanes)?);
    let salt = from_hex(salt).filter(|s| s.len() == SALT_SIZE);
    match salt {
        Some(salt)
            if lanes == 1
                && (i64::from(MIN_ARGON2_MEMORY_KIB)..=i64::from(MAX_ARGON2_MEMORY_KIB)).contains(&memory)
                && (1..=i64::from(MAX_ARGON2_PASSES)).contains(&passes) =>
        {
            Ok((Argon2Params { memory_kib: memory as u32, passes: passes as u32 }, salt))
        }
        _ => Err(fail(Code::Corrupt, "kdf_params out of range")),
    }
}

/// The members of `kdf_params` a reader uses, each the last one given.
#[derive(Default)]
struct KnownMembers {
    salt: Option<Value>,
    memory_kib: Option<Value>,
    passes: Option<Value>,
    lanes: Option<Value>,
}

/// The known members of a JSON text that is one object; `None` if it is
/// not. Each member is found by [`json::skip_value`]; the names, and the
/// values of known members, are then decoded by `serde_json`.
fn known_members(text: &str) -> Option<KnownMembers> {
    let s = text.as_bytes();
    let mut known = KnownMembers::default();
    let mut i = json::space(s, 0);
    if s.get(i) != Some(&b'{') {
        return None;
    }
    i = json::space(s, i + 1);
    if s.get(i) == Some(&b'}') {
        i += 1;
    } else {
        loop {
            let name_end = json::skip_string(s, i)?;
            let name = member_name(&text[i..name_end])?;
            i = json::space(s, name_end);
            if s.get(i) != Some(&b':') {
                return None;
            }
            let start = json::space(s, i + 1);
            let end = json::skip_value(s, start)?;
            let slot = match &name.0[..] {
                b"salt" => Some(&mut known.salt),
                b"memory_kib" => Some(&mut known.memory_kib),
                b"passes" => Some(&mut known.passes),
                b"lanes" => Some(&mut known.lanes),
                _ => None,
            };
            if let Some(slot) = slot {
                *slot = Some(serde_json::from_str(&text[start..end]).ok()?);
            }
            i = json::space(s, end);
            match s.get(i) {
                Some(b',') => i = json::space(s, i + 1),
                Some(b'}') => {
                    i += 1;
                    break;
                }
                _ => return None,
            }
        }
    }
    (json::space(s, i) == s.len()).then_some(known)
}

/// A member name, a JSON string, as bytes after its escapes: an escaped
/// lone surrogate in a name is no error.
fn member_name(string: &str) -> Option<MemberName> {
    let mut de = serde_json::Deserializer::from_str(string);
    let name = serde::Deserialize::deserialize(&mut de).ok()?;
    de.end().ok()?;
    Some(name)
}

/// A JSON checker (RFC 8259) that keeps its nesting on the heap, so that no
/// input can exhaust the stack. Each function takes the bytes and the index
/// a token starts at and returns the index after it, or `None` if the text
/// is not JSON there.
mod json {
    /// The index of the first byte from `i` on that is not white space.
    pub(super) fn space(s: &[u8], mut i: usize) -> usize {
        while matches!(s.get(i), Some(b' ' | b'\t' | b'\n' | b'\r')) {
            i += 1;
        }
        i
    }

    /// A string, with its quotes. The text is UTF-8 already.
    pub(super) fn skip_string(s: &[u8], mut i: usize) -> Option<usize> {
        if s.get(i) != Some(&b'"') {
            return None;
        }
        i += 1;
        loop {
            match *s.get(i)? {
                b'"' => return Some(i + 1),
                b'\\' => {
                    i += 1;
                    match *s.get(i)? {
                        b'"' | b'\\' | b'/' | b'b' | b'f' | b'n' | b'r' | b't' => i += 1,
                        b'u' => {
                            let hex = s.get(i + 1..i + 5)?;
                            if !hex.iter().all(u8::is_ascii_hexdigit) {
                                return None;
                            }
                            i += 5;
                        }
                        _ => return None,
                    }
                }
                0..0x20 => return None,
                _ => i += 1,
            }
        }
    }

    /// One or more digits.
    fn digits(s: &[u8], i: usize) -> Option<usize> {
        let n = s[i.min(s.len())..].iter().take_while(|c| c.is_ascii_digit()).count();
        (n > 0).then_some(i + n)
    }

    /// A number: `-`, an integer without leading zeros, a fraction, an exponent.
    fn skip_number(s: &[u8], mut i: usize) -> Option<usize> {
        if s.get(i) == Some(&b'-') {
            i += 1;
        }
        i = match s.get(i)? {
            b'0' => i + 1,
            b'1'..=b'9' => digits(s, i)?,
            _ => return None,
        };
        if s.get(i) == Some(&b'.') {
            i = digits(s, i + 1)?;
        }
        if matches!(s.get(i), Some(b'e' | b'E')) {
            i += 1;
            if matches!(s.get(i), Some(b'+' | b'-')) {
                i += 1;
            }
            i = digits(s, i)?;
        }
        Some(i)
    }

    /// Any value, nested to any depth; `i` is at its first byte.
    pub(super) fn skip_value(s: &[u8], mut i: usize) -> Option<usize> {
        // the closing bracket of every array and object that is open
        let mut open: Vec<u8> = Vec::new();
        loop {
            // a value starts here
            i = space(s, i);
            match *s.get(i)? {
                b'{' => {
                    i = space(s, i + 1);
                    if s.get(i) == Some(&b'}') {
                        i += 1;
                    } else {
                        open.push(b'}');
                        i = member_start(s, i)?;
                        continue;
                    }
                }
                b'[' => {
                    i = space(s, i + 1);
                    if s.get(i) == Some(&b']') {
                        i += 1;
                    } else {
                        open.push(b']');
                        continue;
                    }
                }
                b'"' => i = skip_string(s, i)?,
                b'-' | b'0'..=b'9' => i = skip_number(s, i)?,
                b't' => i = literal(s, i, b"true")?,
                b'f' => i = literal(s, i, b"false")?,
                b'n' => i = literal(s, i, b"null")?,
                _ => return None,
            }
            // after a value: close what ends here, then the next element
            loop {
                let Some(&close) = open.last() else {
                    return Some(i);
                };
                i = space(s, i);
                match *s.get(i)? {
                    b',' => {
                        i += 1;
                        if close == b'}' {
                            i = member_start(s, space(s, i))?;
                        }
                        break;
                    }
                    c if c == close => {
                        open.pop();
                        i += 1;
                    }
                    _ => return None,
                }
            }
        }
    }

    /// A member's name and colon; returns the index after the colon.
    fn member_start(s: &[u8], i: usize) -> Option<usize> {
        let i = space(s, skip_string(s, i)?);
        (s.get(i) == Some(&b':')).then_some(i + 1)
    }

    fn literal(s: &[u8], i: usize, word: &[u8]) -> Option<usize> {
        s[i..].starts_with(word).then_some(i + word.len())
    }
}

/// A member name of a JSON object as bytes, after its escapes.
struct MemberName(Vec<u8>);

impl<'de> serde::Deserialize<'de> for MemberName {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        struct Bytes;
        impl Visitor<'_> for Bytes {
            type Value = MemberName;
            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a member name")
            }
            fn visit_bytes<E>(self, v: &[u8]) -> std::result::Result<MemberName, E> {
                Ok(MemberName(v.to_vec()))
            }
            fn visit_str<E>(self, v: &str) -> std::result::Result<MemberName, E> {
                Ok(MemberName(v.as_bytes().to_vec()))
            }
        }
        d.deserialize_bytes(Bytes)
    }
}

impl Inner {
    /// Sealing, or comparing a sealed with a plain name, needs the data key:
    /// `NOT_ENCRYPTED` without any key, `LOCKED` while locked.
    pub(crate) fn require_key(&self) -> Result<&DataKey> {
        let no_key = "the container has no key; add a password or key first";
        ensure!(self.key.is_some() || self.encrypted()?, Code::NotEncrypted, "{no_key}");
        Ok(need!(self.key.as_ref(), Code::Locked, "the container is locked"))
    }

    /// Whether the container has a password or key.
    pub(crate) fn encrypted(&self) -> Result<bool> {
        self.flag("SELECT EXISTS (SELECT 1 FROM encryption_keys)", [])
    }

    /// The data key, or `LOCKED`.
    pub(crate) fn key(&self) -> Result<&DataKey> {
        self.key.as_ref().ok_or_else(|| fail(Code::Locked, "the container is locked"))
    }

    /// The MAC of a name, or `None` while locked.
    pub(crate) fn name_mac(&self, name: &str) -> Option<Vec<u8>> {
        self.key.as_ref().map(|k| k.name_mac(name.as_bytes()))
    }

    /// Seals a value with `key`.
    pub(crate) fn seal_for(&self, key: &DataKey, context: &[u8], plain: &[u8]) -> Result<Vec<u8>> {
        seal_with(self.random.as_ref(), &key.seal, &key.id, context, plain)
    }

    /// Opens a value sealed with the data key: `LOCKED` without it, `CORRUPT`
    /// if it does not open.
    pub(crate) fn open(&self, context: &[u8], sealed: &[u8]) -> Result<Vec<u8>> {
        let k = self.key()?;
        open_with(&k.seal, &k.id, context, sealed).ok_or_else(|| fail(Code::Corrupt, "a sealed value does not open"))
    }

    /// Text that may be sealed: plain text as it is, a sealed value opened,
    /// or `None` while locked; and whether it is sealed. `NULL` is `None`.
    pub(crate) fn open_text(&self, context: &[u8], value: ValueRef<'_>) -> Result<(Option<String>, bool)> {
        match value {
            ValueRef::Null => Ok((None, false)),
            ValueRef::Text(b) => Ok((Some(utf8(b)?), false)),
            ValueRef::Blob(b) => {
                if self.key.is_none() {
                    return Ok((None, true));
                }
                let plain = self.open(context, b)?;
                let s = String::from_utf8(plain).map_err(|_| fail(Code::Corrupt, "sealed text is not valid UTF-8"))?;
                Ok((Some(s), true))
            }
            _ => Err(fail(Code::Corrupt, "a text column holds a number")),
        }
    }

    /// The name of the node `id` from its stored value, as
    /// [`Inner::open_text`] gives it. A sealed name must be a valid name
    /// once opened (SPECIFICATION 2.2), else `CORRUPT`: the schema's checks cannot
    /// see inside it, and a name like `../x` must never reach an export.
    pub(crate) fn open_name(&self, id: Id, value: ValueRef<'_>) -> Result<(Option<String>, bool)> {
        let (name, sealed) = self.open_text(&name_context(id), value)?;
        if sealed && let Some(n) = &name {
            check_opened_name(n)?;
        }
        Ok((name, sealed))
    }

    /// The stored value of a text column: `None` for empty text, sealed
    /// with `key` if it is given.
    pub(crate) fn seal_text(&self, key: Option<&DataKey>, context: &[u8], text: &str) -> Result<Option<SqlValue>> {
        if text.is_empty() {
            return Ok(None);
        }
        match key {
            None => Ok(Some(SqlValue::text(text))),
            Some(key) => Ok(Some(SqlValue::Blob(self.seal_for(key, context, text.as_bytes())?))),
        }
    }

    /// The `name` and `name_mac` columns of a node's name, sealed with
    /// `key` if it is given.
    pub(crate) fn stored_name(&self, id: Id, name: &str, key: Option<&DataKey>) -> Result<(SqlValue, Option<Vec<u8>>)> {
        let Some(key) = key else {
            return Ok((SqlValue::text(name), None));
        };
        let value = self.seal_for(key, &name_context(id), name.as_bytes())?;
        Ok((SqlValue::Blob(value), Some(key.name_mac(name.as_bytes()))))
    }

    /// What wraps keys for this container, to use without its lock.
    pub(crate) fn wrapper(&self) -> Wrapper {
        Wrapper { random: self.random.clone(), argon2: self.argon2 }
    }

    /// The checks of [`Encryption::add_password`] and
    /// [`Encryption::add_key`], in the order of SPECIFICATION 3.3,
    /// `add_password`; returns the secret and whether a new data key is
    /// made.
    fn check_add_key<'a>(&self, wid: Id, secret: Option<Secret<'a>>, label: &str) -> Result<(Secret<'a>, bool)> {
        let secret = self.check_new_wrapping(wid, secret, label)?; // ID_TAKEN, HARD_DELETED, INVALID_KEY, INVALID_TEXT
        let create = self.key.is_none();
        ensure!(!create || !self.encrypted()?, Code::Locked, "the container is locked");
        Ok((secret, create))
    }

    /// The first checks of a new key wrapping, of adding a password or key
    /// and of a rekey: its ID (`ID_TAKEN`, `HARD_DELETED`), the password or
    /// key (`INVALID_KEY`), the label (`INVALID_TEXT`).
    pub(crate) fn check_new_wrapping<'a>(
        &self,
        wid: Id,
        secret: Option<Secret<'a>>,
        label: &str,
    ) -> Result<Secret<'a>> {
        self.check_new_id(wid)?; // ID_TAKEN, HARD_DELETED
        let secret =
            need!(secret, Code::InvalidKey, "a password has 1 to {MAX_PASSWORD_BYTES} bytes, a key {DATA_KEY_SIZE}");
        ensure!(
            label.len() <= MAX_CREATED_BY_BYTES,
            Code::InvalidText,
            "the label is longer than {MAX_CREATED_BY_BYTES} bytes"
        );
        Ok(secret)
    }

    /// The checks of [`Encryption::remove_key`], in the order of
    /// SPECIFICATION 3.3, `remove_key`.
    fn check_remove_key(&self, id: Id) -> Result<()> {
        let count: i64 = self.conn.query_row("SELECT count(*) FROM encryption_keys", [], |r| r.get(0)).db()?;
        let found = self.flag("SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?)", [id.sql()])?;
        ensure!(found, Code::NotFound, @id, "no key {id}");
        ensure!(self.key.is_some(), Code::Locked, "the container is locked");
        ensure!(count != 1, Code::LastKey, @id, "the last password or key cannot be removed");
        Ok(())
    }

    /// Stores a key wrapping made by [`Inner::wrap_with`].
    pub(crate) fn insert_wrapping(&self, w: &WrappedKey, label: &str, now: i64) -> Result<()> {
        let label = (!label.is_empty()).then_some(label);
        self.conn
            .prepare_cached(
                "INSERT INTO encryption_keys (id, key_id, kdf, kdf_params, wrapped_key, label, created_at) \
                 VALUES (?, ?, ?, ?, ?, ?, ?)",
            )
            .db()?
            .execute(params![w.wid, &w.key_id[..], w.kdf.as_str(), w.params, w.wrapped, label, now])
            .db()?;
        Ok(())
    }

    /// Every key wrapping, by ID, as unlocking reads it: `NOT_ENCRYPTED` if
    /// there is none.
    fn wrappings(&self) -> Result<Vec<Wrapping>> {
        let all = self.rows(&format!("{WRAPPING_SELECT} ORDER BY id"), [], wrapping_row)?;
        ensure!(!all.is_empty(), Code::NotEncrypted, "the container has no key");
        Ok(all)
    }

    /// The key wrapping `id`, as unlocking reads it; `None` if it is gone.
    fn wrapping(&self, id: Id) -> Result<Option<Wrapping>> {
        self.row(&format!("{WRAPPING_SELECT} WHERE id = ?"), [id.sql()], wrapping_row)
    }
}

/// What wraps the data key: the container's random source and Argon2id
/// cost. Wrapping with a password runs Argon2id, which takes long, so it
/// runs without the container's lock.
pub(crate) struct Wrapper {
    random: Arc<dyn RandomSource>,
    argon2: (u32, u32),
}

impl Wrapper {
    /// Draws a new data key from the random source: the key, then its key ID.
    pub(crate) fn new_data_key(&self) -> Result<DataKey> {
        let mut secret = Zeroizing::new([0u8; DATA_KEY_SIZE]);
        let mut id = [0u8; KEY_ID_SIZE];
        self.random.fill(secret.as_mut())?;
        self.random.fill(&mut id)?;
        Ok(DataKey::new(id, &secret))
    }

    /// The key-encryption key of `secret`: a raw key as it is; for a
    /// password, a salt from the random source and Argon2id. It depends on
    /// nothing stored, so it is made once, without the container's lock.
    pub(crate) fn kek(&self, secret: Secret<'_>) -> Result<Kek> {
        match secret {
            Secret::Raw(k) => Ok(Kek { kdf: Kdf::Raw, params: None, key: Zeroizing::new(*k) }),
            Secret::Password(password) => {
                let mut salt = [0u8; SALT_SIZE];
                self.random.fill(&mut salt)?;
                let p = Argon2Params { memory_kib: self.argon2.0, passes: self.argon2.1 };
                let params = format!(
                    r#"{{"salt":"{}","memory_kib":{},"passes":{},"lanes":1}}"#,
                    to_hex(&salt),
                    p.memory_kib,
                    p.passes
                );
                Ok(Kek { kdf: Kdf::Argon2id, params: Some(params), key: p.derive(password, &salt)? })
            }
        }
    }
}

/// A key-encryption key made by [`Wrapper::kek`], with what a wrapping
/// stores of it; wiped when dropped.
pub(crate) struct Kek {
    kdf: Kdf,
    params: Option<String>,
    key: Zeroizing<[u8; 32]>,
}

impl Inner {
    /// Wraps `key` with `kek` for the key wrapping `wid`, drawing the nonce
    /// from the random source.
    pub(crate) fn wrap_with(&self, wid: Id, key: &DataKey, kek: &Kek) -> Result<WrappedKey> {
        let context = seal_context("encryption_keys.wrapped_key", &[&wid.0]);
        let wrapped = seal_with(self.random.as_ref(), &kek.key, &key.id, &context, &key.key)?;
        Ok(WrappedKey { wid, key_id: key.id, kdf: kek.kdf, params: kek.params.clone(), wrapped })
    }
}

/// The columns of `encryption_keys` that unlocking reads.
const WRAPPING_SELECT: &str = "SELECT id, key_id, kdf, kdf_params, wrapped_key, label FROM encryption_keys";

/// A row of [`WRAPPING_SELECT`].
fn wrapping_row(r: &rusqlite::Row<'_>) -> Result<Wrapping> {
    // as bytes: only a password reads the parameters
    let params = match r.get_ref(3).db()? {
        ValueRef::Null => None,
        v => Some(v.as_bytes().map_err(|_| fail(Code::Corrupt, "kdf_params is not text"))?.to_vec()),
    };
    check_wrapping(&r.col::<String>(2)?, params.is_some(), r.get_ref(5).db()?)?;
    Ok(Wrapping { id: r.col(0)?, key_id: r.col(1)?, kdf: r.col(2)?, params, wrapped: r.col(4)? })
}

/// A row of `encryption_keys` as unlocking reads it.
struct Wrapping {
    id: Id,
    key_id: [u8; KEY_ID_SIZE],
    kdf: Kdf,
    params: Option<Vec<u8>>,
    wrapped: Vec<u8>,
}

/// Finds the data key that `secret` unwraps among `all`, in their order,
/// and the wrapping that unwraps it.
/// A password of the wrong length unlocks nothing, after the parameters of
/// every password were checked as for any other (`CORRUPT`). Runs
/// Argon2id: call it without the container's lock.
fn find_key<'w>(all: &'w [Wrapping], secret: Secret<'_>) -> Result<(DataKey, &'w Wrapping)> {
    for w in all {
        if w.kdf != secret.kdf() {
            continue;
        }
        let kek: Zeroizing<[u8; 32]> = match secret {
            Secret::Password(password) => {
                let (p, salt) = parse_argon2_params(w.params.as_deref().unwrap_or_default())?;
                if password.is_empty() || password.len() > MAX_PASSWORD_BYTES {
                    continue;
                }
                p.derive(password, &salt)?
            }
            Secret::Raw(k) => Zeroizing::new(*k),
        };
        let context = seal_context("encryption_keys.wrapped_key", &[&w.id.0]);
        let Some(key) = open_with(&kek, &w.key_id, &context, &w.wrapped).map(Zeroizing::new) else {
            continue;
        };
        let key: &[u8; DATA_KEY_SIZE] =
            key[..].try_into().map_err(|_| fail(Code::Corrupt, format!("the data key has {} bytes", key.len())))?;
        return Ok((DataKey::new(w.key_id, key), w));
    }
    Err(fail(Code::WrongKey, "the password or key unlocks nothing"))
}

/// The key to seal a value with: `key` if `sealed`, else none. The plan's
/// checks required the key for whatever is sealed, so a sealed value without
/// one is a bug.
pub(crate) fn key_if(key: Option<&DataKey>, sealed: bool) -> Result<Option<&DataKey>> {
    match (sealed, key) {
        (false, _) => Ok(None),
        (true, Some(key)) => Ok(Some(key)),
        (true, None) => Err(Error::Internal("a sealed value was planned without the data key".into())),
    }
}

/// The associated data of a node's sealed name.
pub(crate) fn name_context(id: Id) -> Vec<u8> {
    seal_context("nodes.name", &[&id.0])
}

/// `CORRUPT` unless an opened sealed name is a valid name.
pub(crate) fn check_opened_name(name: &str) -> Result<()> {
    if valid_name(name) {
        return Ok(());
    }
    Err(fail(Code::Corrupt, "a sealed name is not a valid name"))
}

impl Container {
    /// Adds a password or key in two passes: the checks in a read
    /// transaction, then without the lock the new data key (if there is none
    /// yet) and the key-encryption key (for a password: the salt and
    /// Argon2id); then the checks again, the wrapping of the data key the
    /// container has then (drawing its nonce) and the write, in one write
    /// transaction. The key-encryption key depends only on the secret and
    /// the salt, so it is derived once, never under the lock.
    fn add_secret(&self, secret: Option<Secret<'_>>, label: &str) -> Result<Id> {
        let (wid, now, wrapper) = {
            let inner = self.guard()?;
            (inner.ids.next_id(), inner.now(), inner.wrapper())
        };
        let (checked, create) = self.view(|i| i.check_add_key(wid, secret, label))?;
        let fresh = if create { Some(wrapper.new_data_key()?) } else { None };
        let kek = wrapper.kek(checked)?;
        let mut inner = self.guard()?;
        let install = inner.transaction(true, |i| {
            let (_, create) = i.check_add_key(wid, secret, label)?;
            // the container's key, else the new one; either may differ from
            // what the first pass saw
            let key = match (create, &i.key, &fresh) {
                (false, Some(key), _) | (true, _, Some(key)) => key,
                _ => return Err(Error::Internal("no data key to wrap".into())),
            };
            let w = i.wrap_with(wid, key, &kek)?;
            i.insert_wrapping(&w, label, now)?;
            Ok(create)
        })?;
        // a new key that is not installed is dropped, and so wiped
        if install {
            inner.key = fresh;
        }
        Ok(wid)
    }

    /// Unlocks in two passes: reads the wrappings in a read transaction,
    /// derives and unwraps without the lock, and installs the key if the
    /// wrapping that unwrapped it is still the same (its ID, key ID and
    /// wrapped key, all the result depends on); else it tries again: at most
    /// [`LOCK_FREE_DERIVATIONS`] times in all without the lock, then a last
    /// time inside one read transaction, where nothing can change.
    fn unlock_secret(&self, secret: Secret<'_>) -> Result<()> {
        for _ in 0..LOCK_FREE_DERIVATIONS {
            let all = self.view(Inner::wrappings)?;
            let (found, matched) = find_key(&all, secret)?;
            #[cfg(test)]
            AFTER_DERIVE.with(|h| h.borrow().as_ref().map(|h| h()));
            let mut inner = self.guard()?;
            let now = inner.transaction(false, |i| i.wrapping(matched.id))?;
            if now.is_some_and(|w| w.key_id == matched.key_id && w.wrapped == matched.wrapped) {
                inner.key = Some(found);
                return Ok(());
            }
        }
        let mut inner = self.guard()?;
        let found = inner.transaction(false, |i| find_key(&i.wrappings()?, secret).map(|(key, _)| key))?;
        inner.key = Some(found);
        Ok(())
    }
}

/// How often unlocking derives (Argon2id) without the container's lock when
/// the wrapping it opened changes meanwhile; the next time derives inside
/// the transaction, so that the call ends with its result or a format error
/// code.
const LOCK_FREE_DERIVATIONS: usize = 2;

#[cfg(test)]
thread_local! {
    /// Runs in an unlock after each derivation without the lock, before the
    /// wrapping is read again: a test replaces the wrapping there.
    pub(crate) static AFTER_DERIVE: std::cell::RefCell<Option<Box<dyn Fn()>>> = const { std::cell::RefCell::new(None) };
}

impl Encryption<'_> {
    /// Adds a password that unlocks the container and returns the ID of its
    /// wrapping. The first password or key creates the data key and unlocks
    /// the container; every later one needs it unlocked (`LOCKED`). A
    /// password has 1 to 1,024 bytes (`INVALID_KEY`); `label`, at most 1 KiB
    /// (`INVALID_TEXT`), says what it is; empty means none.
    ///
    /// Argon2id runs once, without the container's lock: it depends only on
    /// the password and a new salt. The data key it wraps is the one the
    /// container has in the write transaction, so a change meanwhile does
    /// not make it derive again.
    pub fn add_password(&self, password: &str, label: &str) -> Result<Id> {
        self.c.add_secret(Secret::password(password), label)
    }

    /// [`Encryption::add_password`] for a 256-bit key from the app, e.g. one
    /// kept in the system's keychain; any other length is `INVALID_KEY`.
    /// It wraps the data key the container has in the write transaction.
    pub fn add_key(&self, key: &[u8], label: &str) -> Result<Id> {
        self.c.add_secret(Secret::raw(key), label)
    }

    /// Removes one password or key; it needs the container unlocked
    /// (`LOCKED`). The last one stays (`LAST_KEY`): removing it would make
    /// everything sealed unreadable. Whoever had the data key keeps access to
    /// existing copies.
    pub fn remove_key(&self, id: Id) -> Result<()> {
        self.c.change(|i, _| {
            i.check_remove_key(id)?;
            i.conn.prepare_cached("DELETE FROM encryption_keys WHERE id = ?").db()?.execute([id.sql()]).db()?;
            Ok(())
        })
    }

    /// The passwords and keys that unlock the container, by ID.
    pub fn keys(&self) -> Result<Vec<KeyInfo>> {
        self.c.view(|i| {
            i.rows("SELECT id, key_id, kdf, label, created_at, kdf_params FROM encryption_keys ORDER BY id", [], |r| {
                let has_params = r.get_ref(5).db()? != ValueRef::Null;
                check_wrapping(&r.col::<String>(2)?, has_params, r.get_ref(3).db()?)?;
                Ok(KeyInfo {
                    id: r.col(0)?,
                    key_id: r.col(1)?,
                    kdf: r.col(2)?,
                    label: r.col(3)?,
                    created_at: r.col(4)?,
                })
            })
        })
    }

    /// Unlocks the container with a password: `NOT_ENCRYPTED` if it has
    /// none, `WRONG_KEY` if the password unlocks nothing, `CORRUPT` if a
    /// password's stored parameters are damaged or out of bounds (rule R10).
    ///
    /// Argon2id runs without the container's lock. If the wrapping that
    /// matched changes meanwhile, it runs again; it can hold the lock for
    /// one derivation when keys change concurrently (the third time).
    pub fn unlock(&self, password: &str) -> Result<()> {
        self.c.unlock_secret(Secret::Password(password.as_bytes()))
    }

    /// Unlocks the container with a key added by [`Encryption::add_key`]. A
    /// key that is not 32 bytes long unlocks nothing (`WRONG_KEY`).
    pub fn unlock_with_key(&self, key: &[u8]) -> Result<()> {
        match Secret::raw(key) {
            Some(secret) => self.c.unlock_secret(secret),
            None => self.c.view(|i| match i.encrypted()? {
                false => Err(fail(Code::NotEncrypted, "the container has no key")),
                true => Err(fail(Code::WrongKey, "the password or key unlocks nothing")),
            }),
        }
    }

    /// Forgets the data key, which is wiped. Sealed names, comments and
    /// authors read as empty until the next unlock; reading sealed content
    /// fails with `LOCKED`.
    /// Called from the transaction function of a write, it does nothing,
    /// and the write fails.
    pub fn lock(&self) {
        if let Ok(mut inner) = self.c.guard() {
            inner.key = None;
        }
    }

    /// Whether this connection holds the data key, and its ID is still the
    /// container's: a key another connection replaced (`rekey_*`) is wiped
    /// and forgotten here, and the container reads as locked. If the file
    /// cannot be read, it answers from the key held. Called from the
    /// transaction function of a write, it returns false, and the write
    /// fails.
    pub fn is_unlocked(&self) -> bool {
        let Ok(mut inner) = self.c.guard() else { return false };
        let _ = inner.transaction(false, |_| Ok(())); // forgets a stale key
        inner.key.is_some()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strict_params() {
        let salt = r#""00112233445566778899aabbccddeeff""#;
        for (params, ok) in [
            (format!(r#"{{"salt":{salt},"memory_kib":8,"passes":1,"lanes":1}}"#), true),
            (r#"{"salt":"00112233445566778899AABBCCDDEEFF","memory_kib":8,"passes":1,"lanes":1}"#.into(), true),
            (format!(r#"{{"salt":{salt},"memory_kib":8,"passes":1,"lanes":1,"lanes":1}}"#), true),
            (format!(r#"{{"salt":{salt},"memory_kib":8,"passes":1,"lanes":2,"lanes":1}}"#), true),
            (format!(r#"{{"salt":{salt},"memory_kib":8,"passes":1,"lanes":1,"x":[]}}"#), true),
            (format!(r#"{{"SALT":{salt},"memory_kib":8,"passes":1,"lanes":1}}"#), false),
            (format!(r#"{{"salt":{salt},"memory_kib":8.0,"passes":1,"lanes":1}}"#), false),
            (format!(r#"{{"salt":{salt},"memory_kib":"8","passes":1,"lanes":1}}"#), false),
            (format!(r#"{{"salt":{salt},"memory_kib":null,"passes":1,"lanes":1}}"#), false),
            (format!(r#"{{"salt":{salt},"memory_kib":7,"passes":1,"lanes":1}}"#), false),
            (format!(r#"{{"salt":{salt},"memory_kib":1048577,"passes":1,"lanes":1}}"#), false),
            (format!(r#"{{"salt":{salt},"memory_kib":8,"passes":17,"lanes":1}}"#), false),
            (format!(r#"{{"salt":{salt},"memory_kib":8,"passes":0,"lanes":1}}"#), false),
            (format!(r#"{{"salt":{salt},"memory_kib":8,"passes":1,"lanes":1}} x"#), false),
            ("null".into(), false),
            ("".into(), false),
            // RFC 8259 allows escapes of lone surrogates; ignored members may hold them
            (format!(r#"{{"salt":{salt},"memory_kib":8,"passes":1,"lanes":1,"x":"\ud800"}}"#), true),
            (
                format!(r#"{{"\udc00":["\ud800",{{"\ud800":1}}],"salt":{salt},"memory_kib":8,"passes":1,"lanes":1}}"#),
                true,
            ),
            (format!(r#"{{"salt":{salt},"memory_kib":8,"passes":1,"lanes":1}}"#), true),
            (r#"{"salt":"\ud800","memory_kib":8,"passes":1,"lanes":1}"#.into(), false),
            (format!(r#"{{"salt":{salt},"memory_kib":8,"passes":1,"lanes":1,"lanes":"\ud800"}}"#), false),
            (format!(r#"[{{"salt":{salt},"memory_kib":8,"passes":1,"lanes":1}}]"#), false),
        ] {
            assert_eq!(parse_argon2_params(params.as_bytes()).is_ok(), ok, "{params}");
            if let Err(e) = parse_argon2_params(params.as_bytes()) {
                assert!(e.is(Code::Corrupt));
            }
        }
    }

    fn valid_params(extra: &str) -> String {
        format!(r#"{{"salt":"00112233445566778899aabbccddeeff","memory_kib":8,{extra}"passes":1,"lanes":1}}"#)
    }

    // Ignored members nested as deeply as SQLite's json_valid allows (1,000
    // levels) parse (decision F6); much deeper ones do not overflow the
    // stack, even a small one.
    #[test]
    fn deeply_nested_ignored_members() {
        let nested = |depth: usize| {
            let mut v = String::new();
            for k in 0..depth {
                v.push_str(if k % 2 == 0 { "[" } else { r#"{"a":"# });
            }
            v.push_str(r#""\ud800""#);
            for k in (0..depth).rev() {
                v.push(if k % 2 == 0 { ']' } else { '}' });
            }
            v
        };
        let params = valid_params(&format!(r#""x":{},"#, nested(999)));
        assert!(parse_argon2_params(params.as_bytes()).is_ok());
        let deep = valid_params(&format!(r#""x":{},"#, nested(100_000)));
        let broken = deep.replacen(r#"[{"a":"#, r#"[}{"a":"#, 1);
        let r = std::thread::Builder::new()
            .stack_size(64 << 10)
            .spawn(move || (parse_argon2_params(deep.as_bytes()).is_ok(), parse_argon2_params(broken.as_bytes())))
            .unwrap()
            .join()
            .unwrap();
        assert!(r.0);
        assert!(r.1.unwrap_err().is(Code::Corrupt));
    }

    // The checker accepts exactly the JSON serde_json accepts, on random
    // texts made of JSON's pieces.
    #[test]
    fn json_checker_agrees_with_serde_json() {
        const PIECES: &[&str] = &[
            "{",
            "}",
            "[",
            "]",
            ",",
            ":",
            " ",
            "\n",
            r#""a""#,
            r#""\u00e9""#,
            r#""\ud800""#,
            r#""\x""#,
            r#""\u12""#,
            "\"",
            "0",
            "-1",
            "01",
            "1.5",
            "1.",
            "1e5",
            "1E+2",
            "1e",
            "-",
            ".5",
            "true",
            "false",
            "null",
            "nul",
            "tru",
            "\u{1}",
            "\t",
        ];
        let mut state = 41u64;
        let mut next = |n: usize| {
            state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (state >> 33) as usize % n
        };
        let mut valid = 0;
        for _ in 0..200_000 {
            let len = 1 + next(12);
            let text: String = (0..len).map(|_| PIECES[next(PIECES.len())]).collect();
            let s = text.as_bytes();
            let ours = json::skip_value(s, json::space(s, 0)).is_some_and(|end| json::space(s, end) == s.len());
            let theirs = serde_json::from_str::<serde::de::IgnoredAny>(&text).is_ok();
            assert_eq!(ours, theirs, "{text:?}");
            valid += usize::from(ours);
        }
        assert!(valid > 1000, "only {valid} valid texts");
    }

    // HMAC states hold the key, mixed in: the two SHA-256 states inside
    // are wiped when dropped, which needs `sha2`'s `zeroize` feature.
    #[test]
    fn hmac_states_are_wiped() {
        fn wiped<T: zeroize::ZeroizeOnDrop>() {}
        wiped::<Sha256>();
        // what `Hmac<Sha256>` holds twice
        wiped::<<Sha256 as sha2::digest::block_api::CoreProxy>::Core>();
    }
}
