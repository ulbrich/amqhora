//! Errors: the codes of the format (README 3.2) and everything else.

use std::fmt;

/// Why an operation failed, as the format defines it (README 3.2). The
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
    /// The name breaks the rules of README 2.2.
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
    /// The token a CMS timestamper returned is not one verifying would
    /// accept, or its TSA has no valid path to the TSA anchors.
    InvalidTimestamp,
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
            Code::InvalidTimestamp => "INVALID_TIMESTAMP",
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
/// README 3.2; [`Error::code`] returns it. Everything else comes from SQLite,
/// the file system or a wrong argument.
#[derive(Debug)]
#[non_exhaustive]
pub enum Error {
    /// A rule of the format; `message` never contains a name, which may be sealed.
    Format {
        /// The code, the same in every implementation.
        code: Code,
        /// What happened, for people; free text.
        message: String,
    },
    /// An error of SQLite that is not about the format: a busy or full database, for example.
    Sqlite(rusqlite::Error),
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
    /// A CMS signer or timestamper failed: its own error, as it returned it.
    Signer(crate::cms::ExternalError),
    /// A signature was refused or discarded: a CMS signer that does not fit
    /// the profile, a signature that does not verify with the signer's
    /// certificate, a SignedData over 64 KiB, or a container that changed
    /// while the signer ran (sign again).
    Signing(String),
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
            Error::Format { code, message } if message.is_empty() => write!(f, "amqhora: {code}"),
            Error::Format { code, message } => write!(f, "amqhora: {code}: {message}"),
            Error::Sqlite(e) => write!(f, "amqhora: sqlite: {e}"),
            Error::Io(e) => write!(f, "amqhora: {e}"),
            Error::InvalidArgument(m) => write!(f, "amqhora: {m}"),
            Error::Internal(m) => write!(f, "amqhora: internal error: {m}"),
            Error::ContentChanged => write!(f, "amqhora: the content changed while it was read"),
            Error::DamagedArchive(m) => write!(f, "amqhora: damaged or unsupported archive: {m}"),
            Error::UnportableName(m) => write!(f, "amqhora: not a portable file name: {m}"),
            Error::TooLargeForZip(m) => {
                write!(f, "amqhora: the export is too large for a ZIP file without ZIP64: {m}")
            }
            Error::Signer(e) => write!(f, "amqhora: the signer failed: {e}"),
            Error::Signing(m) => write!(f, "amqhora: signing refused: {m}"),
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

impl From<rusqlite::Error> for Error {
    fn from(e: rusqlite::Error) -> Self {
        Error::Sqlite(e)
    }
}

impl From<std::io::Error> for Error {
    fn from(e: std::io::Error) -> Self {
        Error::Io(e)
    }
}

/// The result of every operation.
pub type Result<T, E = Error> = std::result::Result<T, E>;

/// A broken rule of the format.
pub(crate) fn fail(code: Code, message: impl Into<String>) -> Error {
    Error::Format { code, message: message.into() }
}

impl Error {
    /// An equal error, for a reader that reports the same failure on every
    /// later read: the same variant and code; SQLite and I/O errors keep
    /// their codes and kinds, and their messages as text.
    pub(crate) fn duplicate(&self) -> Error {
        match self {
            Error::Format { code, message } => Error::Format { code: *code, message: message.clone() },
            Error::Sqlite(e) => {
                let code = e.sqlite_error().copied().unwrap_or(rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_ERROR));
                Error::Sqlite(rusqlite::Error::SqliteFailure(code, Some(e.to_string())))
            }
            Error::Io(e) => Error::Io(std::io::Error::new(e.kind(), e.to_string())),
            Error::InvalidArgument(m) => Error::InvalidArgument(m.clone()),
            Error::Internal(m) => Error::Internal(m.clone()),
            Error::ContentChanged => Error::ContentChanged,
            Error::DamagedArchive(m) => Error::DamagedArchive(m.clone()),
            Error::UnportableName(m) => Error::UnportableName(m.clone()),
            Error::TooLargeForZip(m) => Error::TooLargeForZip(m.clone()),
            Error::Signer(e) => Error::Signer(e.to_string().into()),
            Error::Signing(m) => Error::Signing(m.clone()),
        }
    }
}

/// The SQLite error code of `e`, if it is one.
pub(crate) fn sqlite_code(e: &Error) -> Option<rusqlite::ErrorCode> {
    match e {
        Error::Sqlite(e) => e.sqlite_error_code(),
        _ => None,
    }
}
