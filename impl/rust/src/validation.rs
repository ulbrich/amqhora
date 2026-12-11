//! The format's limits and the checks of names, media types and text.

use crate::error::{Code, Result, fail};

/// Longest name, in bytes of UTF-8.
pub(crate) const MAX_NAME_BYTES: usize = 255;
/// Longest media type, in bytes.
pub(crate) const MAX_MEDIA_TYPE_BYTES: usize = 255;
/// Longest version comment, in bytes of UTF-8.
pub(crate) const MAX_COMMENT_BYTES: usize = 64 << 10;
/// Longest author, signer or key label, in bytes of UTF-8.
pub(crate) const MAX_CREATED_BY_BYTES: usize = 1 << 10;
/// Longest app property key, in bytes of UTF-8.
pub(crate) const MAX_PROPERTY_KEY_BYTES: usize = 255;
/// Longest app property value, in bytes of UTF-8.
pub(crate) const MAX_PROPERTY_VALUE_BYTES: usize = 64 << 10;
/// Longest version string; the schema's CHECK constraint enforces it too.
pub(crate) const MAX_VERSION_BYTES: usize = 255;
/// The deepest a node may be: the root has depth 0, a node in the root 1.
pub(crate) const MAX_DEPTH: i64 = 255;

/// Whether a name is allowed (SPECIFICATION 2.2): 1 to 255 bytes of UTF-8, not `.`
/// or `..`, no `/`, no C0 control characters or DEL. Names are stored and
/// compared exactly as given; pass them in Unicode NFC.
pub fn valid_name(name: &str) -> bool {
    !(name.is_empty() || name.len() > MAX_NAME_BYTES || name == "." || name == "..")
        && !name.bytes().any(|b| b == b'/' || b < 0x20 || b == 0x7f)
}

/// Whether `s` is `type/subtype`, optionally followed by `;` and parameters
/// in printable ASCII, at most 255 bytes.
pub fn valid_media_type(s: &str) -> bool {
    if s.len() > MAX_MEDIA_TYPE_BYTES {
        return false;
    }
    let (main, params) = s.split_once(';').unwrap_or((s, ""));
    let Some((typ, sub)) = main.split_once('/') else {
        return false;
    };
    media_type_name(typ) && media_type_name(sub) && params.bytes().all(|b| (0x20..=0x7e).contains(&b))
}

fn media_type_name(s: &str) -> bool {
    let b = s.as_bytes();
    !b.is_empty()
        && b[0].is_ascii_alphanumeric()
        && b.iter().all(|&c| c.is_ascii_alphanumeric() || b"!#$&^_.+-".contains(&c))
}

pub(crate) fn check_name(name: &str) -> Result<()> {
    if valid_name(name) {
        Ok(())
    } else {
        Err(fail(Code::InvalidName, format!("invalid name ({} UTF-8 bytes)", name.len())))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names() {
        for (name, want) in [
            ("Ünïcödé ✓", true),
            (&"ä".repeat(127)[..], true),
            (&"ä".repeat(128)[..], false),
            ("a/b", false),
            ("tab\there", false),
            ("del\x7f", false),
            ("nul\0x", false),
            ("..", false),
            (".", false),
            ("...", true),
            ("", false),
            ("\u{feff}", true),
        ] {
            assert_eq!(valid_name(name), want, "{name:?}");
        }
    }

    #[test]
    fn media_types() {
        for (s, want) in [
            ("text/plain", true),
            ("text/plain; charset=utf-8", true),
            ("application/vnd.example+json", true),
            ("", false),
            ("text", false),
            ("text/", false),
            ("text/pl ain", false),
            ("text/plain; ä=1", false),
            ("a/b/c", false),
        ] {
            assert_eq!(valid_media_type(s), want, "{s:?}");
        }
    }
}
