//! Strict DER, as Go's `golang.org/x/crypto/cryptobyte` reads it: one-byte
//! tags, definite and minimal lengths of at most four bytes, minimal
//! integers. CMS signatures (README 2.10) must decode the same in every
//! implementation, so this is a rule-by-rule port of what the Go reference
//! accepts, not a general ASN.1 library.

use std::cmp::Ordering;

pub(crate) const SEQUENCE: u8 = 0x30;
pub(crate) const SET: u8 = 0x31;
pub(crate) const INTEGER: u8 = 0x02;
pub(crate) const BIT_STRING: u8 = 0x03;
pub(crate) const OCTET_STRING: u8 = 0x04;
pub(crate) const NULL: u8 = 0x05;
pub(crate) const OID: u8 = 0x06;
pub(crate) const BOOLEAN: u8 = 0x01;
pub(crate) const UTC_TIME: u8 = 0x17;
pub(crate) const GENERALIZED_TIME: u8 = 0x18;

/// `[n]` constructed, context-specific.
pub(crate) const fn context(n: u8) -> u8 {
    0xa0 | n
}

/// `[n]` primitive, context-specific.
pub(crate) const fn context_primitive(n: u8) -> u8 {
    0x80 | n
}

/// A cursor over DER bytes; every read either succeeds and advances or
/// fails (`None` or `false`), after which the reader must not be used.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Reader<'a>(pub(crate) &'a [u8]);

impl<'a> Reader<'a> {
    pub(crate) fn new(b: &'a [u8]) -> Self {
        Reader(b)
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    pub(crate) fn peek(&self, tag: u8) -> bool {
        self.0.first() == Some(&tag)
    }

    /// Reads any element: its tag, the whole element and its content.
    pub(crate) fn read_any(&mut self) -> Option<(u8, &'a [u8], &'a [u8])> {
        let s = self.0;
        if s.len() < 2 {
            return None;
        }
        let (tag, len_byte) = (s[0], s[1]);
        if tag & 0x1f == 0x1f {
            return None; // high tag numbers are not supported
        }
        let (header, length) = if len_byte & 0x80 == 0 {
            (2usize, usize::from(len_byte))
        } else {
            let n = usize::from(len_byte & 0x7f);
            if n == 0 || n > 4 || s.len() < 2 + n {
                return None;
            }
            let mut len: u32 = 0;
            for &b in &s[2..2 + n] {
                len = (len << 8) | u32::from(b);
            }
            if len < 128 || len >> ((n - 1) * 8) == 0 {
                return None; // not minimal
            }
            (2 + n, usize::try_from(len).ok()?)
        };
        let end = header.checked_add(length)?;
        if s.len() < end {
            return None;
        }
        self.0 = &s[end..];
        Some((tag, &s[..end], &s[header..end]))
    }

    /// Reads an element with this tag and returns its content.
    pub(crate) fn read(&mut self, tag: u8) -> Option<&'a [u8]> {
        let mut r = *self;
        let (t, _, content) = r.read_any()?;
        if t != tag {
            return None;
        }
        *self = r;
        Some(content)
    }

    /// Reads an element with this tag and returns it whole.
    pub(crate) fn read_element(&mut self, tag: u8) -> Option<&'a [u8]> {
        let mut r = *self;
        let (t, full, _) = r.read_any()?;
        if t != tag {
            return None;
        }
        *self = r;
        Some(full)
    }

    /// The content of an element with this tag if it comes next; `Some(None)`
    /// if another comes next, `None` if it does not decode.
    pub(crate) fn read_optional(&mut self, tag: u8) -> Option<Option<&'a [u8]>> {
        if self.peek(tag) { self.read(tag).map(Some) } else { Some(None) }
    }

    /// An OBJECT IDENTIFIER, checked as Go reads one (each arc minimal and
    /// below 2^31); returns its content bytes, which identify it uniquely.
    pub(crate) fn read_oid(&mut self) -> Option<&'a [u8]> {
        let mut r = *self;
        let content = r.read(OID)?;
        if !valid_oid(content) {
            return None;
        }
        *self = r;
        Some(content)
    }

    /// An INTEGER's content, minimal; any size and sign.
    pub(crate) fn read_integer_bytes(&mut self) -> Option<&'a [u8]> {
        let mut r = *self;
        let content = r.read(INTEGER)?;
        if !valid_integer(content) {
            return None;
        }
        *self = r;
        Some(content)
    }

    /// An INTEGER that fits in an i64.
    pub(crate) fn read_i64(&mut self) -> Option<i64> {
        let mut r = *self;
        let n = signed(r.read_integer_bytes()?)?;
        *self = r;
        Some(n)
    }

    /// A non-negative INTEGER that fits in a u64.
    pub(crate) fn read_u64(&mut self) -> Option<u64> {
        let mut r = *self;
        let content = r.read_integer_bytes()?;
        if content[0] & 0x80 != 0 {
            return None;
        }
        let digits = if content[0] == 0 { &content[1..] } else { content };
        if digits.len() > 8 {
            return None;
        }
        *self = r;
        Some(digits.iter().fold(0u64, |n, &b| (n << 8) | u64::from(b)))
    }

    /// A non-negative INTEGER as big-endian bytes without leading zeros
    /// (one zero byte for 0).
    pub(crate) fn read_unsigned_bytes(&mut self) -> Option<&'a [u8]> {
        let mut r = *self;
        let mut content = r.read_integer_bytes()?;
        if content[0] & 0x80 != 0 {
            return None;
        }
        while content.len() > 1 && content[0] == 0 {
            content = &content[1..];
        }
        *self = r;
        Some(content)
    }

    pub(crate) fn read_bool(&mut self) -> Option<bool> {
        let mut r = *self;
        let v = match r.read(BOOLEAN)? {
            [0] => false,
            [0xff] => true,
            _ => return None,
        };
        *self = r;
        Some(v)
    }

    /// A BIT STRING: its bytes and its length in bits; unused bits zero.
    pub(crate) fn read_bit_string(&mut self) -> Option<BitString<'a>> {
        let mut r = *self;
        let content = r.read(BIT_STRING)?;
        let (&padding, bytes) = content.split_first()?;
        if padding > 7
            || (bytes.is_empty() && padding != 0)
            || bytes.last().is_some_and(|&last| last & ((1u8 << padding) - 1) != 0)
        {
            return None;
        }
        *self = r;
        Some(BitString { bytes, bit_length: bytes.len() * 8 - usize::from(padding) })
    }

    /// A UTCTime as Go's cryptobyte reads it, in Unix milliseconds.
    pub(crate) fn read_utc_time(&mut self) -> Option<i64> {
        let mut r = *self;
        let t = parse_utc_time(r.read(UTC_TIME)?)?;
        *self = r;
        Some(t)
    }

    /// A GeneralizedTime as Go's cryptobyte reads it, in Unix milliseconds.
    pub(crate) fn read_generalized_time(&mut self) -> Option<i64> {
        let mut r = *self;
        let t = parse_time(r.read(GENERALIZED_TIME)?, 4, true)?;
        *self = r;
        Some(t)
    }
}

/// A BIT STRING as read.
#[derive(Clone, Copy, Debug)]
pub(crate) struct BitString<'a> {
    pub(crate) bytes: &'a [u8],
    pub(crate) bit_length: usize,
}

impl BitString<'_> {
    /// Bit `i`, counted from the most significant bit of the first byte.
    pub(crate) fn at(&self, i: usize) -> bool {
        i < self.bit_length && self.bytes[i / 8] & (0x80 >> (i % 8)) != 0
    }

    /// The bits shifted right so that the padding is at the start, as Go's
    /// `BitString.RightAlign`.
    pub(crate) fn right_align(&self) -> Vec<u8> {
        let shift = (8 - self.bit_length % 8) % 8;
        if shift == 0 || self.bytes.is_empty() {
            return self.bytes.to_vec();
        }
        let mut out = vec![0u8; self.bytes.len()];
        out[0] = self.bytes[0] >> shift;
        for i in 1..self.bytes.len() {
            out[i] = (self.bytes[i - 1] << (8 - shift)) | (self.bytes[i] >> shift);
        }
        out
    }
}

/// An OID's content as Go reads it: not empty, each arc minimal, at most
/// five bytes and below 2^31.
pub(crate) fn valid_oid(mut b: &[u8]) -> bool {
    if b.is_empty() {
        return false;
    }
    while !b.is_empty() {
        let mut value: u64 = 0;
        let mut i = 0;
        loop {
            if i == 5 || value >= 1 << (31 - 7) || i >= b.len() {
                return false;
            }
            let byte = b[i];
            if i == 0 && byte == 0x80 {
                return false;
            }
            value = (value << 7) | u64::from(byte & 0x7f);
            i += 1;
            if byte & 0x80 == 0 {
                break;
            }
        }
        b = &b[i..];
    }
    true
}

/// An INTEGER's content is at least one byte and minimal.
fn valid_integer(b: &[u8]) -> bool {
    match b {
        [] => false,
        [_] => true,
        [first, second, ..] => !((*first == 0 && second & 0x80 == 0) || (*first == 0xff && second & 0x80 != 0)),
    }
}

/// A two's complement integer of at most 8 bytes.
fn signed(b: &[u8]) -> Option<i64> {
    if b.len() > 8 {
        return None;
    }
    let mut n: i64 = if b[0] & 0x80 != 0 { -1 } else { 0 };
    for &byte in b {
        n = (n << 8) | i64::from(byte);
    }
    Some(n)
}

// ---------------------------------------------------------------------------
// Times, as Go's time.Parse and Format with the layouts cryptobyte uses

/// Days since 1970-01-01 of a date in the proleptic Gregorian calendar.
pub(crate) fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = (m + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// The date and time of Unix milliseconds: year, month, day, hour, minute,
/// second.
pub(crate) fn civil_from_millis(ms: i64) -> (i64, i64, i64, i64, i64, i64) {
    let secs = ms.div_euclid(1000);
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    (y, m, d, rem / 3600, rem % 3600 / 60, rem % 60)
}

fn is_leap(y: i64) -> bool {
    y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
}

fn days_in(m: i64, y: i64) -> i64 {
    match m {
        2 if is_leap(y) => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

fn digits(b: &[u8]) -> Option<i64> {
    if b.is_empty() || !b.iter().all(u8::is_ascii_digit) {
        return None;
    }
    Some(b.iter().fold(0i64, |n, &d| n * 10 + i64::from(d - b'0')))
}

/// A UTCTime: `YYMMDDHHMMSS` or, as Go also accepts, `YYMMDDHHMM`, then `Z`
/// or an offset; the two digits are 1950 to 2049.
fn parse_utc_time(b: &[u8]) -> Option<i64> {
    let mut t = parse_fields(b, 2, true).or_else(|| parse_fields(b, 2, false))?;
    // Go reads 00-68 as 2000-2068 and moves a local year of 2050 or later
    // back by a century (AddDate(-100, 0, 0); leap years stay leap here)
    if t.year >= 2050 {
        t.year -= 100;
    }
    Some(t.millis())
}

/// Go's `time.Parse` with the layout `2006` (four year digits) or `06` (two),
/// then `01021504`, `05` if `seconds`, then `Z0700`, and the check that
/// formatting the result gives the same text again: digits only, every field
/// in range, `Z` or an offset other than zero of the form `+hhmm`.
pub(crate) fn parse_time(b: &[u8], year_digits: usize, seconds: bool) -> Option<i64> {
    parse_fields(b, year_digits, seconds).map(|t| t.millis())
}

/// A local date and time with its offset from UTC in minutes.
struct Fields {
    year: i64,
    month: i64,
    day: i64,
    seconds: i64,
    offset: i64,
}

impl Fields {
    fn millis(&self) -> i64 {
        (days_from_civil(self.year, self.month, self.day) * 86_400 + self.seconds - self.offset * 60) * 1000
    }
}

fn parse_fields(b: &[u8], year_digits: usize, seconds: bool) -> Option<Fields> {
    let fixed = year_digits + if seconds { 10 } else { 8 };
    if b.len() < fixed + 1 {
        return None;
    }
    let field = |at: usize, n: usize| digits(&b[at..at + n]);
    let mut year = field(0, year_digits)?;
    if year_digits == 2 {
        year += if year >= 69 { 1900 } else { 2000 };
    }
    let at = year_digits;
    let (month, day, hour, minute) = (field(at, 2)?, field(at + 2, 2)?, field(at + 4, 2)?, field(at + 6, 2)?);
    let second = if seconds { field(at + 8, 2)? } else { 0 };
    if !(1..=12).contains(&month) || day < 1 || day > days_in(month, year) || hour > 23 || minute > 59 || second > 59 {
        return None;
    }
    let offset = match &b[fixed..] {
        [b'Z'] => 0,
        [sign @ (b'+' | b'-'), rest @ ..] if rest.len() == 4 => {
            let (hh, mm) = (digits(&rest[..2])?, digits(&rest[2..])?);
            // formatting again gives the same digits only for these
            if hh > 24 || mm > 59 || (hh == 0 && mm == 0) {
                return None;
            }
            let minutes = hh * 60 + mm;
            if *sign == b'-' { -minutes } else { minutes }
        }
        _ => return None,
    };
    Some(Fields { year, month, day, seconds: hour * 3600 + minute * 60 + second, offset })
}

// ---------------------------------------------------------------------------
// Writing

pub(crate) const DER_NULL: [u8; 2] = [NULL, 0];

/// An element with this tag around the concatenated parts.
pub(crate) fn tlv(tag: u8, parts: &[&[u8]]) -> Vec<u8> {
    let n: usize = parts.iter().map(|p| p.len()).sum();
    let mut out = Vec::with_capacity(n + 5);
    out.push(tag);
    // lengths below 2^24: the SignedData is at most 64 KiB
    if n < 0x80 {
        out.push(n as u8);
    } else if n < 0x100 {
        out.extend([0x81, n as u8]);
    } else if n < 0x10000 {
        out.extend([0x82, (n >> 8) as u8, n as u8]);
    } else {
        out.extend([0x83, (n >> 16) as u8, (n >> 8) as u8, n as u8]);
    }
    for p in parts {
        out.extend_from_slice(p);
    }
    out
}

pub(crate) fn seq(parts: &[&[u8]]) -> Vec<u8> {
    tlv(SEQUENCE, parts)
}

/// A SET OF, its elements sorted as DER requires (X.690 11.6).
pub(crate) fn set_of(parts: &[&[u8]]) -> Vec<u8> {
    let sorted = sort_der(parts);
    tlv(SET, &sorted)
}

/// Sorts encodings as octet strings, the shorter padded with zero octets;
/// stable.
pub(crate) fn sort_der<'a>(parts: &[&'a [u8]]) -> Vec<&'a [u8]> {
    let mut s = parts.to_vec();
    s.sort_by(|a, b| der_cmp(a, b));
    s
}

fn der_cmp(a: &[u8], b: &[u8]) -> Ordering {
    for i in 0..a.len().max(b.len()) {
        let (x, y) = (a.get(i).copied().unwrap_or(0), b.get(i).copied().unwrap_or(0));
        if x != y {
            return x.cmp(&y);
        }
    }
    a.len().cmp(&b.len())
}

/// An OBJECT IDENTIFIER element from its content bytes.
pub(crate) fn oid(content: &[u8]) -> Vec<u8> {
    tlv(OID, &[content])
}

/// A small non-negative INTEGER.
pub(crate) fn int(n: u64) -> Vec<u8> {
    unsigned_int(&n.to_be_bytes())
}

/// An INTEGER from big-endian unsigned bytes.
pub(crate) fn unsigned_int(b: &[u8]) -> Vec<u8> {
    let start = b.iter().position(|&x| x != 0).unwrap_or(b.len().saturating_sub(1));
    let b = &b[start.min(b.len())..];
    if b.is_empty() {
        return tlv(INTEGER, &[&[0]]);
    }
    if b[0] & 0x80 != 0 { tlv(INTEGER, &[&[0], b]) } else { tlv(INTEGER, &[b]) }
}

pub(crate) fn octets(b: &[u8]) -> Vec<u8> {
    tlv(OCTET_STRING, &[b])
}

/// A time as Go's `encoding/asn1` writes it: UTCTime for 1950 to 2049, else
/// GeneralizedTime; whole seconds, `Z`. `None` outside the years 0 to 9999.
pub(crate) fn time(ms: i64) -> Option<Vec<u8>> {
    let (y, m, d, hh, mm, ss) = civil_from_millis(ms);
    if (1950..2050).contains(&y) {
        let s = format!("{:02}{m:02}{d:02}{hh:02}{mm:02}{ss:02}Z", y % 100);
        Some(tlv(UTC_TIME, &[s.as_bytes()]))
    } else if (0..=9999).contains(&y) {
        let s = format!("{y:04}{m:02}{d:02}{hh:02}{mm:02}{ss:02}Z");
        Some(tlv(GENERALIZED_TIME, &[s.as_bytes()]))
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ms(y: i64, m: i64, d: i64, hh: i64, mm: i64, ss: i64) -> i64 {
        (days_from_civil(y, m, d) * 86_400 + hh * 3600 + mm * 60 + ss) * 1000
    }

    #[test]
    fn lengths_are_minimal() {
        assert!(Reader::new(&[0x04, 0x81, 0x05, 1, 2, 3, 4, 5]).read(OCTET_STRING).is_none());
        assert!(Reader::new(&[0x04, 0x80, 0, 0]).read(OCTET_STRING).is_none());
        assert!(Reader::new(&[0x04, 0x82, 0x00, 0x80]).read(OCTET_STRING).is_none());
        assert!(Reader::new(&[0x1f, 0x01, 0x00]).read_any().is_none());
        let long = tlv(OCTET_STRING, &[&[7u8; 200]]);
        assert_eq!(Reader::new(&long).read(OCTET_STRING).unwrap().len(), 200);
    }

    #[test]
    fn integers() {
        assert!(Reader::new(&[0x02, 0x02, 0x00, 0x7f]).read_i64().is_none());
        assert!(Reader::new(&[0x02, 0x02, 0xff, 0x80]).read_i64().is_none());
        assert_eq!(Reader::new(&[0x02, 0x01, 0xff]).read_i64(), Some(-1));
        assert_eq!(Reader::new(&[0x02, 0x02, 0x00, 0x80]).read_u64(), Some(128));
        assert!(Reader::new(&[0x02, 0x01, 0x80]).read_u64().is_none());
        assert_eq!(int(128), [0x02, 0x02, 0x00, 0x80]);
        assert_eq!(int(0), [0x02, 0x01, 0x00]);
    }

    #[test]
    fn times() {
        let utc = |s: &str| Reader::new(&tlv(UTC_TIME, &[s.as_bytes()])).read_utc_time();
        let generalized = |s: &str| Reader::new(&tlv(GENERALIZED_TIME, &[s.as_bytes()])).read_generalized_time();
        assert_eq!(utc("260101000000Z"), Some(ms(2026, 1, 1, 0, 0, 0)));
        assert_eq!(utc("500101000000Z"), Some(ms(1950, 1, 1, 0, 0, 0)));
        assert_eq!(utc("491231235959Z"), Some(ms(2049, 12, 31, 23, 59, 59)));
        assert_eq!(utc("2601010000Z"), Some(ms(2026, 1, 1, 0, 0, 0)));
        assert_eq!(utc("260101000000+0100"), Some(ms(2025, 12, 31, 23, 0, 0)));
        // the century is the local year's
        assert_eq!(utc("491231233000-0100"), Some(ms(2050, 1, 1, 0, 30, 0)));
        assert_eq!(utc("500101003000+0100"), Some(ms(1949, 12, 31, 23, 30, 0)));
        for bad in
            ["260101000000+0000", "260230000000Z", "260101240000Z", "260101000060Z", "260101000000", "2601010000.5Z"]
        {
            assert_eq!(utc(bad), None, "{bad}");
        }
        assert_eq!(generalized("20500101000000Z"), Some(ms(2050, 1, 1, 0, 0, 0)));
        assert_eq!(generalized("20240229120000Z"), Some(ms(2024, 2, 29, 12, 0, 0)));
        for bad in ["20230229120000Z", "20240101000000.5Z", "202401010000Z", "20240101000000-0000"] {
            assert_eq!(generalized(bad), None, "{bad}");
        }
        assert_eq!(time(ms(2026, 1, 1, 0, 0, 0)).unwrap(), tlv(UTC_TIME, &[b"260101000000Z"]));
        assert_eq!(time(ms(2050, 1, 1, 0, 0, 0)).unwrap(), tlv(GENERALIZED_TIME, &[b"20500101000000Z"]));
        assert_eq!(civil_from_millis(ms(1969, 12, 31, 23, 59, 59)), (1969, 12, 31, 23, 59, 59));
    }

    #[test]
    fn oids() {
        assert!(valid_oid(&[0x2a, 0x86, 0x48]));
        assert!(!valid_oid(&[]));
        assert!(!valid_oid(&[0x2a, 0x80, 0x01]));
        assert!(!valid_oid(&[0x2a, 0x86]));
        assert!(!valid_oid(&[0x88, 0x80, 0x80, 0x80, 0x00]));
    }

    #[test]
    fn sorting() {
        let (a, b, c): (&[u8], &[u8], &[u8]) = (&[1, 0], &[1], &[0, 5]);
        assert_eq!(sort_der(&[a, b, c]), vec![c, b, a]);
    }
}
