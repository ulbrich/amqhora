//! IDs of nodes, versions, signatures and keys, and content hashes.

use std::fmt;
use std::str::FromStr;

use crate::error::{Error, Result};

/// Identifies a node, version, signature or key: a UUID, stored as 16 bytes.
/// New IDs are UUIDv7. The root's is the nil UUID, [`Id::ROOT`].
///
/// IDs order by their bytes, which is also the order of their hex forms.
#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Default)]
pub struct Id(pub [u8; 16]);

impl Id {
    /// The root folder's ID: the nil UUID.
    pub const ROOT: Id = Id([0; 16]);

    /// Parses a UUID with or without dashes, e.g.
    /// `"0190f5e2-7b1c-7d3e-8f00-0123456789ab"`.
    pub fn parse(s: &str) -> Result<Id> {
        let invalid = || Error::InvalidArgument(format!("invalid ID {s:?}"));
        let b = s.as_bytes();
        let digits: Vec<u8> = if b.len() == 36 {
            if [8, 13, 18, 23].iter().any(|&i| b[i] != b'-') {
                return Err(invalid());
            }
            b.iter().enumerate().filter(|(i, _)| ![8, 13, 18, 23].contains(i)).map(|(_, &c)| c).collect()
        } else {
            b.to_vec()
        };
        if digits.len() != 32 {
            return Err(invalid());
        }
        let mut id = [0u8; 16];
        for (i, pair) in digits.chunks(2).enumerate() {
            let (Some(hi), Some(lo)) = (hex_value(pair[0]), hex_value(pair[1])) else {
                return Err(invalid());
            };
            id[i] = hi << 4 | lo;
        }
        Ok(Id(id))
    }

    /// The ID of 16 stored bytes; `None` for any other length.
    pub fn from_slice(b: &[u8]) -> Option<Id> {
        b.try_into().ok().map(Id)
    }

    /// The 16 bytes.
    pub fn as_bytes(&self) -> &[u8; 16] {
        &self.0
    }

    /// 32 lowercase hex digits, the form of the conformance tests.
    pub fn hex(&self) -> String {
        to_hex(&self.0)
    }

    /// Whether this is [`Id::ROOT`].
    pub fn is_root(&self) -> bool {
        *self == Id::ROOT
    }

    /// The UUIDv7 after this one: one more in the random bits, carrying into
    /// the timestamp; the version and variant bits stay.
    pub(crate) fn next_v7(mut self) -> Id {
        for i in (0..16).rev() {
            let free = match i {
                6 => 0x0f,
                8 => 0x3f,
                _ => 0xff,
            };
            if self.0[i] & free != free {
                self.0[i] = (self.0[i] & !free) | ((self.0[i] & free) + 1);
                return self;
            }
            self.0[i] &= !free; // wrapped: zero the free bits and carry on
        }
        self
    }
}

impl fmt::Display for Id {
    /// The usual form with dashes.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let h = self.hex();
        write!(f, "{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..])
    }
}

impl fmt::Debug for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Id({self})")
    }
}

impl FromStr for Id {
    type Err = Error;
    fn from_str(s: &str) -> Result<Id> {
        Id::parse(s)
    }
}

impl Id {
    /// The ID as an SQL parameter: its 16 bytes as a BLOB.
    pub(crate) fn sql(&self) -> &[u8; 16] {
        &self.0
    }
}

/// SHA-256 of a version's content, or its HMAC-SHA-256 if the content is
/// sealed. It displays as 64 lowercase hex digits.
#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct ContentHash(pub [u8; 32]);

impl ContentHash {
    /// The 32 bytes.
    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }

    /// 64 lowercase hex digits.
    pub fn hex(&self) -> String {
        to_hex(&self.0)
    }
}

impl fmt::Display for ContentHash {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.hex())
    }
}

impl fmt::Debug for ContentHash {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "ContentHash({self})")
    }
}

impl ContentHash {
    /// The hash as an SQL parameter: its 32 bytes as a BLOB.
    pub(crate) fn sql(&self) -> &[u8; 32] {
        &self.0
    }
}

/// An optional ID or hash as an SQL parameter: `NULL` for `None`. The
/// conversions are crate-private, so that no trait of SQLite's binding is
/// part of the public API.
pub(crate) trait OptionSql {
    /// The bytes bound as a BLOB.
    type Bytes;
    /// The bytes, or `NULL`.
    fn sql(&self) -> Option<&Self::Bytes>;
}

impl OptionSql for Option<Id> {
    type Bytes = [u8; 16];
    fn sql(&self) -> Option<&[u8; 16]> {
        self.as_ref().map(|id| &id.0)
    }
}

impl OptionSql for Option<ContentHash> {
    type Bytes = [u8; 32];
    fn sql(&self) -> Option<&[u8; 32]> {
        self.as_ref().map(|h| &h.0)
    }
}

fn hex_value(c: u8) -> Option<u8> {
    match c {
        b'0'..=b'9' => Some(c - b'0'),
        b'a'..=b'f' => Some(c - b'a' + 10),
        b'A'..=b'F' => Some(c - b'A' + 10),
        _ => None,
    }
}

/// Lowercase hex digits of `b`.
pub(crate) fn to_hex(b: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(b.len() * 2);
    for &x in b {
        s.push(DIGITS[usize::from(x >> 4)] as char);
        s.push(DIGITS[usize::from(x & 15)] as char);
    }
    s
}

/// The bytes of lowercase or uppercase hex digits; `None` if `s` is not hex.
pub(crate) fn from_hex(s: &str) -> Option<Vec<u8>> {
    let b = s.as_bytes();
    if !b.len().is_multiple_of(2) {
        return None;
    }
    b.chunks(2).map(|p| Some(hex_value(p[0])? << 4 | hex_value(p[1])?)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn next_carries_into_the_timestamp() {
        let id = Id::parse("0000000000017fffbfffffffffffffff").unwrap();
        assert_eq!(id.next_v7().hex(), "00000000000270008000000000000000");
        let id = Id::parse("000000000001700080000000000000ff").unwrap();
        assert_eq!(id.next_v7().hex(), "00000000000170008000000000000100");
    }

    // The last UUIDv7 of a millisecond wraps around: every free bit 0,
    // the version and variant bits as they were.
    #[test]
    fn next_wraps_at_the_end() {
        assert_eq!(Id([0xff; 16]).next_v7().hex(), "000000000000f000c000000000000000");
    }

    // With 36 characters, the dashes must be where a UUID has them.
    #[test]
    fn dashes_only_where_a_uuid_has_them() {
        let id: Id = "0190f5e2-7b1c-7d3e-8f00-0123456789ab".parse().unwrap();
        assert_eq!(format!("{id:?}"), "Id(0190f5e2-7b1c-7d3e-8f00-0123456789ab)");
        assert!(matches!(Id::parse("0190f5e27-b1c-7d3e-8f00-0123456789ab"), Err(Error::InvalidArgument(_))));
    }

    #[test]
    fn shows_hashes_and_binds_them() {
        let h = ContentHash([0xab; 32]);
        assert_eq!((h.as_bytes(), h.to_string()), (&[0xab; 32], "ab".repeat(32)));
        assert_eq!(format!("{h:?}"), format!("ContentHash({})", "ab".repeat(32)));
        assert_eq!(Some(h).sql(), Some(&[0xab; 32]));
        assert_eq!(None::<ContentHash>.sql(), None);
    }

    #[test]
    fn hex_round_trip() {
        assert_eq!(from_hex("00ff10"), Some(vec![0, 255, 16]));
        assert_eq!(from_hex("0"), None);
        assert_eq!(from_hex("zz"), None);
        assert_eq!(to_hex(&[0, 255, 16]), "00ff10");
    }
}
