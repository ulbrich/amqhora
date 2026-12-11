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
//! and an operation takes it by value as its last argument. Only creating a
//! node, whose options are seldom needed, comes in two forms:
//! [`Container::create_file`] and [`Container::create_folder`] with the
//! defaults, [`Container::create_file_with`] and
//! [`Container::create_folder_with`] with [`NodeOptions`].
//!
//! ```
//! use amqhora::{Code, Container, CreateOptions, Id, VersionOptions};
//!
//! let c = Container::create_in_memory(CreateOptions::new())?;
//! let docs = c.create_folder(Id::ROOT, "Docs")?;
//! let readme = c.create_file(docs, "readme.md")?;
//! c.write(readme, b"# Notes", "text/markdown", VersionOptions::new().comment("First draft"))?;
//! assert_eq!(c.path_of(readme)?, "Docs/readme.md");
//! assert!(c.create_folder(Id::ROOT, "Docs").unwrap_err().is(Code::NameTaken));
//! # Ok::<(), amqhora::Error>(())
//! ```
//!
//! A [`Container`] can be shared between threads; its operations run one at
//! a time. The callbacks it calls while it holds its lock, [`Clock`],
//! [`IdSource`], [`RandomSource`] and [`Ed25519Signer::sign`], must not
//! call that container.

#![warn(missing_docs)]

/// The recursive step of a walk down the tree in a CTE `down(id)`: the
/// children of every node in `down`, live or in the trash, through the index
/// `nodes_parent`. `UNION` keeps a damaged file with a cycle from looping.
macro_rules! child_step {
    () => {
        " UNION SELECT n.id FROM nodes n JOIN down ON n.parent_id = down.id "
    };
}

mod chains;
mod container;
mod content;
mod copy;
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
mod trash;
mod tree;
mod validation;
mod zip;

#[cfg(test)]
mod tests;

pub use container::{APPLICATION_ID, Container, FORMAT_VERSION, Info};
pub use content::{Version, VersionOptions};
pub use dump::{
    Dump, DumpBlob, DumpExtension, DumpKey, DumpNode, DumpNodeProperty, DumpPreview, DumpProperty, DumpSignature,
    DumpTombstone, DumpVersion,
};
pub use ed25519_dalek::SigningKey;
pub use encryption::{DATA_KEY_SIZE, Kdf, KeyInfo, MAX_PASSWORD_BYTES};
pub use error::{Code, Error, Result};
pub use exchange::{Archive, CleanCopyOptions, ImportOptions};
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
    CreateOptions, DEFAULT_ARGON2_MEMORY_KIB, DEFAULT_ARGON2_PASSES, DEFAULT_CHUNK_SIZE, MAX_CHUNK_SIZE, NodeOptions,
    OpenOptions,
};
pub use previews::{MAX_PREVIEW_PX, MIN_PREVIEW_PX, Preview, preview_media_type};
pub use schema::SCHEMA_VERSION;
pub use search::{DEFAULT_SEARCH_LIMIT, MAX_SEARCH_LIMIT, SearchHit};
pub use signatures::{Ed25519Signer, Scheme, Signature, SignatureStatus};
pub use sources::{Clock, IdSource, OsRandom, RandomSource, SystemClock, UuidV7Source};
pub use streaming::{ContentReader, ReadOptions};
pub use validation::{valid_media_type, valid_name};

/// The version of this library, written to `meta.created_by` by default.
pub const PACKAGE_VERSION: &str = env!("CARGO_PKG_VERSION");
