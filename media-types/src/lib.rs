//! The media type that the `amqhora` command line and the server
//! `amqhorad` give a new file whose type nobody named, guessed from the
//! extension of its name. Both use this one guess, so that a file gets the
//! same type whichever of them writes it.
//!
//! The guess takes the extension of the name's last part, ignoring case,
//! and looks in [`TABLE`] first, then in the larger table of `mime_guess`.
//! A type the format refuses ([`amqhora::valid_media_type`]) counts as no
//! guess; without one the type is [`OCTET_STREAM`].

/// The media type of content nothing is known about.
pub const OCTET_STREAM: &str = "application/octet-stream";

/// The extensions whose type is chosen here rather than by `mime_guess`:
/// common ones, and those where `mime_guess` names an older or unregistered
/// type (`text/xml`, `text/x-yaml`, `text/x-toml`, none for SQLite). The
/// choices follow the IANA registry: `application/xml` (RFC 7303),
/// `application/yaml` (RFC 9512), `application/toml`,
/// `application/vnd.sqlite3`.
pub const TABLE: &[(&str, &str)] = &[
    ("txt", "text/plain"),
    ("text", "text/plain"),
    ("log", "text/plain"),
    ("md", "text/markdown"),
    ("markdown", "text/markdown"),
    ("html", "text/html"),
    ("htm", "text/html"),
    ("css", "text/css"),
    ("csv", "text/csv"),
    ("tsv", "text/tab-separated-values"),
    ("js", "text/javascript"),
    ("mjs", "text/javascript"),
    ("json", "application/json"),
    ("xml", "application/xml"),
    ("yaml", "application/yaml"),
    ("yml", "application/yaml"),
    ("toml", "application/toml"),
    ("pdf", "application/pdf"),
    ("zip", "application/zip"),
    ("gz", "application/gzip"),
    ("tar", "application/x-tar"),
    ("sqlite", "application/vnd.sqlite3"),
    ("db", "application/vnd.sqlite3"),
    ("png", "image/png"),
    ("jpg", "image/jpeg"),
    ("jpeg", "image/jpeg"),
    ("gif", "image/gif"),
    ("webp", "image/webp"),
    ("svg", "image/svg+xml"),
    ("mp3", "audio/mpeg"),
    ("wav", "audio/wav"),
    ("mp4", "video/mp4"),
];

/// The media type of a new file named `name` (a name or a path with `/`
/// between its parts), from its extension; [`OCTET_STREAM`] if none is
/// known.
pub fn guess(name: &str) -> &'static str {
    let Some(ext) = extension(name) else { return OCTET_STREAM };
    let ext = ext.to_ascii_lowercase();
    TABLE
        .iter()
        .find(|(e, _)| *e == ext)
        .map(|(_, t)| *t)
        .or_else(|| mime_guess::from_ext(&ext).first_raw())
        .filter(|t| amqhora::valid_media_type(t))
        .unwrap_or(OCTET_STREAM)
}

/// What follows the last `.` of the last part of `name`, unless that part
/// starts with its only `.` (`.profile` has none) or ends with it.
fn extension(name: &str) -> Option<&str> {
    let last = name.rsplit('/').next().unwrap_or(name);
    match last.rsplit_once('.') {
        Some((stem, ext)) if !stem.is_empty() && !ext.is_empty() => Some(ext),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_table_comes_first() {
        assert_eq!(guess("a.xml"), "application/xml");
        assert_eq!(guess("a.yaml"), "application/yaml");
        assert_eq!(guess("a.yml"), "application/yaml");
        assert_eq!(guess("a.toml"), "application/toml");
        assert_eq!(guess("a.db"), "application/vnd.sqlite3");
        assert_eq!(guess("a.sqlite"), "application/vnd.sqlite3");
        assert_eq!(guess("notes.md"), "text/markdown");
        assert_eq!(guess("a.js"), "text/javascript");
    }

    #[test]
    fn then_mime_guess() {
        assert_eq!(guess("a.docx"), "application/vnd.openxmlformats-officedocument.wordprocessingml.document");
        assert_eq!(guess("a.wasm"), "application/wasm");
        assert_eq!(guess("a.tiff"), "image/tiff");
    }

    #[test]
    fn case_and_paths() {
        assert_eq!(guess("REPORT.PDF"), "application/pdf");
        assert_eq!(guess("a/b.c/d.Png"), "image/png");
        assert_eq!(guess("archive.tar.gz"), "application/gzip");
    }

    #[test]
    fn nothing_known() {
        for name in ["", "noext", "a.", ".profile", "a.d/noext", "a.no-such-extension", "dir/.hidden"] {
            assert_eq!(guess(name), OCTET_STREAM, "{name:?}");
        }
    }

    #[test]
    fn every_type_is_valid() {
        assert!(amqhora::valid_media_type(OCTET_STREAM));
        for (ext, t) in TABLE {
            assert!(amqhora::valid_media_type(t), "{ext}: {t}");
            assert_eq!(*ext, ext.to_ascii_lowercase(), "extensions are lower case");
        }
    }
}
