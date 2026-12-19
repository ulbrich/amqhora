//! Errors: the codes of the format (SPECIFICATION 3.2) and everything else.

use std::fmt;

use crate::id::Id;

/// Why an operation failed, as the format defines it (SPECIFICATION 3.2). The
/// strings of [`Code::as_str`] are the same in every implementation.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum Code {
    /// No node, version, signature or key has this ID, or the version belongs to another file.
    NotFound,
    /// A node, version, signature or key already has this ID.
    IdTaken,
    /// The ID belonged to something purged; it can never be used again.
    HardDeleted,
    /// The name breaks the rules of SPECIFICATION 2.2.
    InvalidName,
    /// The parent, move target or copy target is a file.
    NotAFolder,
    /// Not allowed on the root.
    IsRoot,
    /// Another node in the folder has the name.
    NameTaken,
    /// The move would put a folder inside itself.
    Cycle,
    /// The parent, target, file or version is in the trash.
    InTrash,
    /// The node or version to restore is not soft-deleted itself.
    NotInTrash,
    /// The node or something inside it is protected.
    NotDeletable,
    /// The operation needs a file.
    NotAFile,
    /// A node would be more than 255 levels below the root.
    NestedTooDeep,
    /// The file is read-only.
    NotWritable,
    /// The current version cannot go to the trash.
    IsHead,
    /// A preview size or image the format does not accept.
    InvalidPreview,
    /// Not a media type such as `text/plain; charset=utf-8`.
    InvalidMediaType,
    /// A comment, author, signer or key label too long, or not valid Unicode.
    InvalidText,
    /// The new version string would exceed 255 bytes.
    VersionTooLong,
    /// A property key outside 1–255 bytes or a value over 64 KiB.
    InvalidProperty,
    /// Not an Amqhora container, or its schema was changed.
    NotAContainer,
    /// Sealing, or unlocking, needs a password or key first.
    NotEncrypted,
    /// The data key is needed: unlock first.
    Locked,
    /// The password or key unlocks nothing, or the copy to merge has another data key.
    WrongKey,
    /// The last password or key cannot be removed.
    LastKey,
    /// A password outside 1–1,024 bytes, or a key that is not 32 bytes.
    InvalidKey,
    /// The copy to merge belongs to another container.
    OtherContainer,
    /// A signed version cannot be sealed, or sealed again.
    Signed,
    /// The file or its content is damaged.
    Corrupt,
    /// Needs a newer version of this library.
    UnsupportedVersion,
    /// Not a name for an extension table: `x_` or `cache_`, then `[a-z0-9_]`, at most 255 bytes.
    InvalidTable,
    /// A search query that is empty, too long or refused by FTS5, or a limit outside 1–1,000.
    InvalidQuery,
}

impl Code {
    /// The code as the format writes it, e.g. `"NAME_TAKEN"`.
    pub fn as_str(self) -> &'static str {
        match self {
            Code::NotFound => "NOT_FOUND",
            Code::IdTaken => "ID_TAKEN",
            Code::HardDeleted => "HARD_DELETED",
            Code::InvalidName => "INVALID_NAME",
            Code::NotAFolder => "NOT_A_FOLDER",
            Code::IsRoot => "IS_ROOT",
            Code::NameTaken => "NAME_TAKEN",
            Code::Cycle => "CYCLE",
            Code::InTrash => "IN_TRASH",
            Code::NotInTrash => "NOT_IN_TRASH",
            Code::NotDeletable => "NOT_DELETABLE",
            Code::NotAFile => "NOT_A_FILE",
            Code::NestedTooDeep => "NESTED_TOO_DEEP",
            Code::NotWritable => "NOT_WRITABLE",
            Code::IsHead => "IS_HEAD",
            Code::InvalidPreview => "INVALID_PREVIEW",
            Code::InvalidMediaType => "INVALID_MEDIA_TYPE",
            Code::InvalidText => "INVALID_TEXT",
            Code::VersionTooLong => "VERSION_TOO_LONG",
            Code::InvalidProperty => "INVALID_PROPERTY",
            Code::NotAContainer => "NOT_A_CONTAINER",
            Code::NotEncrypted => "NOT_ENCRYPTED",
            Code::Locked => "LOCKED",
            Code::WrongKey => "WRONG_KEY",
            Code::LastKey => "LAST_KEY",
            Code::InvalidKey => "INVALID_KEY",
            Code::OtherContainer => "OTHER_CONTAINER",
            Code::Signed => "SIGNED",
            Code::Corrupt => "CORRUPT",
            Code::UnsupportedVersion => "UNSUPPORTED_VERSION",
            Code::InvalidTable => "INVALID_TABLE",
            Code::InvalidQuery => "INVALID_QUERY",
        }
    }
}

impl fmt::Display for Code {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// A failed operation. The container is unchanged.
///
/// [`Error::Format`] is a broken rule of the format, with one of the codes of
/// SPECIFICATION 3.2; [`Error::code`] returns it. Everything else comes from SQLite,
/// the file system or a wrong argument.
#[derive(Debug)]
#[non_exhaustive]
pub enum Error {
    /// A rule of the format; `message` never contains a name, which may be sealed.
    #[non_exhaustive]
    Format {
        /// The code, the same in every implementation.
        code: Code,
        /// What happened, for people; free text.
        message: String,
        /// The node, version, signature or key wrapping the check was
        /// about, where the library knows it: for `NOT_FOUND` the missing
        /// ID, for `NAME_TAKEN` the folder that has the name, for `IN_TRASH`
        /// or `NOT_WRITABLE` the node or version. [`Error::subject`]
        /// returns it.
        subject: Option<Id>,
    },
    /// An error of SQLite that is not about the format: a busy or full database, for example.
    Sqlite(SqliteError),
    /// An error of the file system.
    Io(std::io::Error),
    /// A wrong argument or option that the format does not cover, such as a chunk size of 0.
    InvalidArgument(String),
    /// A bug of this library or an environment it does not support: an
    /// invariant that should always hold did not.
    Internal(String),
    /// The content a [`ContentReader`](crate::ContentReader) reads went while
    /// it read: sealing, a new data key or `gc_blobs` after a change replaced
    /// or removed it. The container is fine; open a new reader to read what
    /// is there now.
    ContentChanged,
    /// An archive to import is damaged or not supported: an entry that
    /// inflates to more or less than it declares, a ZIP file this library
    /// cannot read (encrypted or ZIP64 entries, a name with the UTF-8 flag
    /// that is not UTF-8, another layout than the one allowed), an SQLite
    /// Archive whose `sqlar` is not a table or holds values of the wrong type.
    DamagedArchive(String),
    /// A name cannot be exported to a folder: it is not a portable file
    /// name, or two names in one folder differ only in case.
    UnportableName(String),
    /// An export to a ZIP file would need ZIP64, which this library does not
    /// write: 65,535 entries or more, an entry of 4 GiB or more, or a file
    /// that grows beyond 4 GiB.
    TooLargeForZip(String),
    /// A signature was discarded: the container changed while the signer
    /// ran, so that what it signed is out of date (sign again).
    Signing(String),
    /// The [`Ed25519Signer`](crate::Ed25519Signer) failed, e.g. a token
    /// that was unplugged; its error is the
    /// [`source`](std::error::Error::source). Nothing was stored.
    Signer(crate::SignerError),
}

/// An error of SQLite: its message, and the error SQLite's binding gave as
/// [`std::error::Error::source`].
pub struct SqliteError(pub(crate) rusqlite::Error);

impl SqliteError {
    /// SQLite's primary result code, e.g. 5 for `SQLITE_BUSY`; `None` for an
    /// error of the binding that SQLite did not report.
    pub fn code(&self) -> Option<i32> {
        self.0.sqlite_error().map(|e| e.extended_code & 0xff)
    }
}

impl fmt::Debug for SqliteError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(&self.0, f)
    }
}

impl fmt::Display for SqliteError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(&self.0, f)
    }
}

impl std::error::Error for SqliteError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        Some(&self.0)
    }
}

impl Error {
    /// The [`Code`] of a broken rule of the format; `None` for other errors.
    /// [`Code::as_str`] gives the string every implementation uses, e.g.
    /// `"NAME_TAKEN"`.
    pub fn code(&self) -> Option<Code> {
        match self {
            Error::Format { code, .. } => Some(*code),
            _ => None,
        }
    }

    /// The ID a broken rule of the format is about, where the library knows
    /// it (see [`Error::Format`]); `None` otherwise.
    pub fn subject(&self) -> Option<Id> {
        match self {
            Error::Format { subject, .. } => *subject,
            _ => None,
        }
    }

    /// Whether this is a broken rule of the format with this code.
    pub fn is(&self, code: Code) -> bool {
        self.code() == Some(code)
    }

    /// The error inside an [`std::io::Error`] of a
    /// [`ContentReader`](crate::ContentReader); `None` for any other.
    pub fn from_io(e: &std::io::Error) -> Option<&Error> {
        e.get_ref()?.downcast_ref::<Error>()
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Format { code, message, .. } if message.is_empty() => write!(f, "{code}"),
            Error::Format { code, message, .. } => write!(f, "{code}: {message}"),
            Error::Sqlite(e) => write!(f, "sqlite: {e}"),
            Error::Io(e) => write!(f, "{e}"),
            Error::InvalidArgument(m) => write!(f, "{m}"),
            Error::Internal(m) => write!(f, "internal error: {m}"),
            Error::ContentChanged => write!(f, "the content changed while it was read"),
            Error::DamagedArchive(m) => write!(f, "damaged or unsupported archive: {m}"),
            Error::UnportableName(m) => write!(f, "not a portable file name: {m}"),
            Error::TooLargeForZip(m) => write!(f, "the export is too large for a ZIP file without ZIP64: {m}"),
            Error::Signing(m) => write!(f, "signature discarded: {m}"),
            Error::Signer(e) => write!(f, "the signer failed: {e}"),
        }
    }
}

impl std::error::Error for Error {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Error::Sqlite(e) => Some(e),
            Error::Io(e) => Some(e),
            Error::Signer(e) => Some(e.as_ref()),
            _ => None,
        }
    }
}

/// The library's error for an error of SQLite's binding. A function, not a
/// `From`, so that no type of the binding is part of the public API.
pub(crate) fn sqlite(e: rusqlite::Error) -> Error {
    Error::Sqlite(SqliteError(e))
}

/// `?` for a result of SQLite's binding: `.db()?`.
pub(crate) trait Db<T> {
    /// The result with the library's error.
    fn db(self) -> Result<T>;
}

impl<T> Db<T> for rusqlite::Result<T> {
    fn db(self) -> Result<T> {
        self.map_err(sqlite)
    }
}

/// An I/O error as it is, or the [`Error`] inside one: the error of a read
/// of a [`ContentReader`](crate::ContentReader) converts back into the
/// library's error.
impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        if e.get_ref().is_some_and(|inner| inner.is::<Error>()) {
            match e.into_inner().map(|inner| inner.downcast::<Error>()) {
                Some(Ok(inner)) => return *inner,
                _ => unreachable!("checked to hold an Error"),
            }
        }
        Error::Io(e)
    }
}

/// The result of every operation.
pub type Result<T, E = Error> = std::result::Result<T, E>;

/// A broken rule of the format.
pub(crate) fn fail(code: Code, message: impl Into<String>) -> Error {
    Error::Format { code, message: message.into(), subject: None }
}

/// A broken rule of the format about `subject`.
pub(crate) fn fail_at(code: Code, subject: Id, message: impl Into<String>) -> Error {
    Error::Format { code, message: message.into(), subject: Some(subject) }
}

impl Error {
    /// An equal error, for a reader that reports the same failure on every
    /// later read: the same variant and code; SQLite and I/O errors keep
    /// their codes and kinds, and their messages as text.
    pub(crate) fn duplicate(&self) -> Error {
        match self {
            Error::Format { code, message, subject } => {
                Error::Format { code: *code, message: message.clone(), subject: *subject }
            }
            Error::Sqlite(SqliteError(e)) => {
                let code = e.sqlite_error().copied().unwrap_or(rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_ERROR));
                sqlite(rusqlite::Error::SqliteFailure(code, Some(e.to_string())))
            }
            Error::Io(e) => Error::Io(std::io::Error::new(e.kind(), e.to_string())),
            Error::InvalidArgument(m) => Error::InvalidArgument(m.clone()),
            Error::Internal(m) => Error::Internal(m.clone()),
            Error::ContentChanged => Error::ContentChanged,
            Error::DamagedArchive(m) => Error::DamagedArchive(m.clone()),
            Error::UnportableName(m) => Error::UnportableName(m.clone()),
            Error::TooLargeForZip(m) => Error::TooLargeForZip(m.clone()),
            Error::Signing(m) => Error::Signing(m.clone()),
            Error::Signer(e) => Error::Signer(e.to_string().into()),
        }
    }
}

/// The SQLite error code of `e`, if it is one.
pub(crate) fn sqlite_code(e: &Error) -> Option<rusqlite::ErrorCode> {
    match e {
        Error::Sqlite(e) => e.0.sqlite_error_code(),
        _ => None,
    }
}

/// Whether `e` is a failed CHECK constraint (`SQLITE_CONSTRAINT_CHECK`).
pub(crate) fn is_check_failure(e: &Error) -> bool {
    match e {
        Error::Sqlite(e) => {
            e.0.sqlite_error().is_some_and(|x| x.extended_code == rusqlite::ffi::SQLITE_CONSTRAINT_CHECK)
        }
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use std::error::Error as _;

    use super::*;

    fn every_kind() -> Vec<Error> {
        let busy = rusqlite::Error::SqliteFailure(rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_BUSY), None);
        vec![
            fail_at(Code::NameTaken, Id::ROOT, "the name exists"),
            fail(Code::Locked, ""),
            sqlite(busy),
            Error::Io(std::io::Error::new(std::io::ErrorKind::NotFound, "gone")),
            Error::InvalidArgument("a chunk size of 0".into()),
            Error::Internal("a bug".into()),
            Error::ContentChanged,
            Error::DamagedArchive("bad CRC".into()),
            Error::UnportableName("CON".into()),
            Error::TooLargeForZip("too many entries".into()),
            Error::Signing("out of date".into()),
            Error::Signer("unplugged".into()),
        ]
    }

    // Every error says what it is; the errors of SQLite, the file system
    // and a signer carry the original as their source.
    #[test]
    fn errors_display_and_source() {
        let shown: Vec<String> = every_kind().iter().map(ToString::to_string).collect();
        assert_eq!(
            shown,
            [
                "NAME_TAKEN: the name exists",
                "LOCKED",
                "sqlite: Error code 5: database is locked",
                "gone",
                "a chunk size of 0",
                "internal error: a bug",
                "the content changed while it was read",
                "damaged or unsupported archive: bad CRC",
                "not a portable file name: CON",
                "the export is too large for a ZIP file without ZIP64: too many entries",
                "signature discarded: out of date",
                "the signer failed: unplugged",
            ]
        );
        let sources: Vec<bool> = every_kind().iter().map(|e| e.source().is_some()).collect();
        assert_eq!(sources, [false, false, true, true, false, false, false, false, false, false, false, true]);
        let Error::Sqlite(e) = &every_kind()[2] else { unreachable!() };
        assert_eq!(
            (e.code(), e.source().map(ToString::to_string)),
            (Some(5), Some("Error code 5: database is locked".into()))
        );
        assert_eq!(fail(Code::Locked, "").subject(), None);
        assert_eq!(Error::ContentChanged.subject(), None);
    }

    // A duplicate is the same error for a caller: the same variant, code,
    // subject, SQLite code, I/O kind and message.
    #[test]
    fn duplicates_keep_what_callers_test() {
        for e in every_kind() {
            let d = e.duplicate();
            assert_eq!(std::mem::discriminant(&d), std::mem::discriminant(&e), "{e}");
            assert_eq!((d.code(), d.subject()), (e.code(), e.subject()), "{e}");
            match (&d, &e) {
                (Error::Sqlite(a), Error::Sqlite(b)) => assert_eq!(a.code(), b.code()),
                (Error::Io(a), Error::Io(b)) => assert_eq!(a.kind(), b.kind()),
                _ => {}
            }
            assert_eq!(d.to_string(), e.to_string());
        }
    }
}
