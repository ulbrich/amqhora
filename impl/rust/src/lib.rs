//! Reads and writes Amqhora containers: one SQLite database that holds a
//! tree of folders and versioned files (see the repository's `README.md`).
//!
//! Every operation runs in its own transaction and either succeeds
//! completely or changes nothing. An operation that would change nothing,
//! such as renaming a node to its own name, succeeds without counting a
//! change.
//!
//! A broken rule of the format is an [`Error::Format`] with one of the codes
//! of SPECIFICATION 3.2; [`Error::code`] returns it. The checks, and their order,
//! follow the specification (`spec/Amqhora/*.lean`), so the codes are the
//! same in every implementation. Any other error comes from SQLite, the file
//! system or a wrong argument.
//!
//! Options are builders: a type such as [`VersionOptions`] or
//! [`OpenOptions`] starts with `new()`, each setter takes and returns it,
//! and an operation takes it by value as its last argument. Content is
//! written with two methods: [`Container::create_file`], whose
//! [`FileOptions`] may carry the first content and the options of the first
//! version, and [`Container::write`], which adds a version. Both take the
//! content as bytes or as a [`Content::stream`] of a reader, and the
//! version's [`VersionOptions`]: media type, comment, author, sealing, and
//! a function that runs in the version's transaction. Only creating a
//! folder, whose options are seldom needed, comes in two forms:
//! [`Container::create_folder`] with the defaults and
//! [`Container::create_folder_with`] with [`NodeOptions`].
//!
//! ```
//! use amqhora::{Code, Container, CreateOptions, FileOptions, Id, VersionOptions};
//!
//! let c = Container::create_in_memory(CreateOptions::new())?;
//! let docs = c.create_folder(Id::ROOT, "Docs")?;
//! let readme = c.create_file(docs, "readme.md", FileOptions::new())?;
//! c.write(readme, b"# Notes", VersionOptions::new().media_type("text/markdown").comment("First draft"))?;
//! assert_eq!(c.path_of(readme)?, "Docs/readme.md");
//! assert!(c.create_folder(Id::ROOT, "Docs").unwrap_err().is(Code::NameTaken));
//! # Ok::<(), amqhora::Error>(())
//! ```
//!
//! A [`Container`] can be shared between threads; its operations run one at
//! a time. The sources it may call while it holds its lock, [`Clock`],
//! [`IdSource`] and [`RandomSource`], must not call that container.
//! [`Ed25519Signer::sign`], the reader of a streamed write and Argon2id run
//! without the lock: other calls go on meanwhile.
//!
//! Every operation that changes the container first runs its checks, in
//! the order of SPECIFICATION 3.3, reading only; then it writes, which
//! cannot fail with a code of the format. Long work (staging a stream,
//! signing, deriving a key from a password) runs between a first pass of
//! the checks in a read transaction and a second in the write transaction.

#![warn(missing_docs)]

/// The recursive step of a walk down the tree in a CTE `down(id)`: the
/// children of every node in `down`, live or in the trash, through the index
/// `nodes_parent`. `UNION` keeps a damaged file with a cycle from looping.
macro_rules! child_step {
    () => {
        " UNION SELECT n.id FROM nodes n JOIN down ON n.parent_id = down.id "
    };
}

/// One check of an operation: returns the broken rule `code` (with the
/// message, formatted only then) unless `cond` holds. `@ id` names the ID the
/// check is about, which [`Error::subject`] returns.
macro_rules! ensure {
    ($cond:expr, $code:expr, @ $subject:expr, $($msg:tt)+) => {
        if !$cond {
            return Err($crate::error::fail_at($code, $subject, std::fmt::format(format_args!($($msg)+))));
        }
    };
    ($cond:expr, $code:expr, $($msg:tt)+) => {
        if !$cond {
            return Err($crate::error::fail($code, std::fmt::format(format_args!($($msg)+))));
        }
    };
}

/// One check of an operation that finds something: the value inside
/// `option`, else the broken rule `code`, as [`ensure!`] makes it.
macro_rules! need {
    ($option:expr, $code:expr, @ $subject:expr, $($msg:tt)+) => {
        match $option {
            Some(v) => v,
            None => return Err($crate::error::fail_at($code, $subject, std::fmt::format(format_args!($($msg)+)))),
        }
    };
    ($option:expr, $code:expr, $($msg:tt)+) => {
        match $option {
            Some(v) => v,
            None => return Err($crate::error::fail($code, std::fmt::format(format_args!($($msg)+)))),
        }
    };
}

/// The parameters of a statement, as rusqlite's `params!` takes them; IDs
/// and hashes, which implement no trait of rusqlite (the public API has none),
/// bind as their bytes through [`rows::Param`].
macro_rules! params {
    ($($param:expr),+ $(,)?) => {
        &[$($crate::rows::Param::param(&$param)),+] as &[&dyn rusqlite::ToSql]
    };
}

mod chains;
mod commit;
mod container;
mod content;
mod copy;
#[cfg(any(test, feature = "testing"))]
mod dump;
mod encryption;
mod error;
mod exchange;
mod groups;
mod id;
mod maintenance;
mod merge;
mod metadata;
mod node;
mod options;
mod previews;
mod rows;
mod schema;
mod sealing;
mod search;
mod signatures;
mod sources;
mod streaming;
#[cfg(any(test, feature = "testing"))]
pub mod testing;
mod trash;
mod tree;
mod validation;
mod values;
mod zip;

#[cfg(test)]
mod tests;

pub use container::{APPLICATION_ID, Container, FORMAT_VERSION, Info};
pub use content::{Content, FileOptions, Sealing, Version, VersionOptions};
pub use encryption::{DATA_KEY_SIZE, Kdf, KeyInfo, MAX_PASSWORD_BYTES};
pub use error::{Code, Error, Result, SqliteError};
pub use exchange::{Archive, CleanCopyOptions, ImportOptions, portable_name, portable_name_key};
pub use groups::{
    Encryption, Extensions, Maintenance, NodeProperties, Previews, Properties, Search, Signatures, Trash,
};
pub use id::{ContentHash, Id};
pub use maintenance::{CheckOptions, Problem, ProblemKind};
pub use merge::{Conflict, ConflictKind};
pub use metadata::{
    Extension, PROPERTY_DESCRIPTION, PROPERTY_LANGUAGE, PROPERTY_LICENSE, PROPERTY_PURPOSE, PROPERTY_SOURCE,
    PROPERTY_TAGS, PROPERTY_TITLE, valid_extension_name,
};
pub use node::{Kind, Node};
pub use options::{
    AppConnectionOptions, CreateOptions, DEFAULT_ARGON2_MEMORY_KIB, DEFAULT_ARGON2_PASSES, DEFAULT_CHUNK_SIZE,
    MAX_CHUNK_SIZE, NodeOptions, OpenOptions,
};
pub use previews::{MAX_PREVIEW_PX, MIN_PREVIEW_PX, Preview, preview_media_type};
/// The SQLite binding of this crate, for [`Container::open_app_connection`]:
/// use it instead of a `rusqlite` of your own, so that the versions match.
pub use rusqlite;
pub use schema::SCHEMA_VERSION;
pub use search::{DEFAULT_SEARCH_LIMIT, MAX_SEARCH_LIMIT, SearchHit};
pub use signatures::{Ed25519Signer, Scheme, Signature, SignatureStatus, SignerError, SigningKey};
pub use sources::{Clock, IdSource, OsRandom, RandomSource, SystemClock, UuidV7Source};
pub use streaming::{ContentCheck, ContentReader, ReadOptions, Values, WriteTx};
pub use trash::DEFAULT_KEEP_COPIES;
pub use validation::{valid_media_type, valid_name};
pub use values::KeyPart;

/// The version of this library, written to `meta.created_by` by default.
pub const PACKAGE_VERSION: &str = env!("CARGO_PKG_VERSION");
