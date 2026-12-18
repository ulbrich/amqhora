//! Options of operations. Every one is a builder: `new()` gives the
//! defaults, each setter takes and returns it by value, and an operation
//! takes it as its last argument.

use std::fmt;
use std::sync::Arc;

use crate::error::{Error, Result};
use crate::sources::{Clock, IdSource, OsRandom, RandomSource, SystemClock, UuidV7Source};

/// The default size of the chunks content is stored in: 4 MiB.
pub const DEFAULT_CHUNK_SIZE: u64 = 4 << 20;
/// The largest allowed chunk size: 64 MiB.
pub const MAX_CHUNK_SIZE: u64 = 64 << 20;
/// The default memory cost of new passwords, in KiB (Argon2id).
pub const DEFAULT_ARGON2_MEMORY_KIB: u32 = 64 << 10;
/// The default number of passes of new passwords (Argon2id).
pub const DEFAULT_ARGON2_PASSES: u32 = 3;

/// The Argon2id costs a reader accepts from a file (rules R10 and R13), and
/// so the only ones a new password may get.
pub(crate) const MIN_ARGON2_MEMORY_KIB: u32 = 8;
pub(crate) const MAX_ARGON2_MEMORY_KIB: u32 = 1 << 20;
pub(crate) const MAX_ARGON2_PASSES: u32 = 16;

/// Options of [`Container::open`](crate::Container::open); also part of
/// [`CreateOptions`].
#[derive(Clone, Default)]
pub struct OpenOptions {
    pub(crate) clock: Option<Arc<dyn Clock>>,
    pub(crate) ids: Option<Arc<dyn IdSource>>,
    pub(crate) random: Option<Arc<dyn RandomSource>>,
    pub(crate) argon2: Option<(u32, u32)>,
    pub(crate) full_sync: bool,
    pub(crate) read_only: bool,
}

impl fmt::Debug for OpenOptions {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OpenOptions")
            .field("clock", &self.clock.is_some())
            .field("id_source", &self.ids.is_some())
            .field("random", &self.random.is_some())
            .field("argon2", &self.argon2)
            .field("full_sync", &self.full_sync)
            .field("read_only", &self.read_only)
            .finish()
    }
}

impl OpenOptions {
    /// The defaults: the system clock, UUIDv7 IDs, the system's random numbers.
    pub fn new() -> Self {
        Self::default()
    }

    /// Sets the clock (default: [`SystemClock`]).
    pub fn clock(mut self, clock: Arc<dyn Clock>) -> Self {
        self.clock = Some(clock);
        self
    }

    /// Sets the source of new IDs (default: [`UuidV7Source`] with the
    /// container's clock). Creating a container takes its first ID for the
    /// container's.
    pub fn id_source(mut self, ids: Arc<dyn IdSource>) -> Self {
        self.ids = Some(ids);
        self
    }

    /// Sets the source of random bytes: data keys, salts and nonces (default:
    /// [`OsRandom`]).
    pub fn random(mut self, random: Arc<dyn RandomSource>) -> Self {
        self.random = Some(random);
        self
    }

    /// Sets the cost of new passwords: memory in KiB (8 to 1,048,576) and
    /// passes (1 to 16), the range every reader accepts (rule R10). Lower it
    /// only for tests; the cost is stored with each password, so any reader
    /// can unlock. A value out of range makes creating or opening fail with
    /// [`Error::InvalidArgument`].
    pub fn argon2(mut self, memory_kib: u32, passes: u32) -> Self {
        self.argon2 = Some((memory_kib, passes));
        self
    }

    /// Makes every commit reach the disk itself on macOS and iOS, not only
    /// the drive's cache (`PRAGMA fullfsync` and `checkpoint_fullfsync`): there
    /// a plain `fsync` leaves the data in the drive's cache, where a power
    /// failure loses it. A full sync takes milliseconds instead of
    /// microseconds. Other systems flush with every `fsync` already and
    /// ignore it. Default: off, as in SQLite. Connections from
    /// [`Container::open_app_connection`](crate::Container::open_app_connection)
    /// get the same setting.
    pub fn full_sync(mut self, on: bool) -> Self {
        self.full_sync = on;
        self
    }

    /// Opens the file for reading only (default: off). Everything that
    /// would change it fails with SQLite's error ([`Error::Sqlite`], code 8,
    /// `SQLITE_READONLY`), and the file is never written: SQLite opens it
    /// read-only, with `PRAGMA query_only`, and closing does not switch a
    /// file in WAL mode back to `DELETE` (rule R6). Streamed writes fail
    /// before they read their source. Unlocking works, so sealed content
    /// can be read. Connections from
    /// [`Container::open_app_connection`](crate::Container::open_app_connection)
    /// are read-only too. [`Container::create`](crate::Container::create)
    /// refuses the option with [`Error::InvalidArgument`].
    pub fn read_only(mut self, on: bool) -> Self {
        self.read_only = on;
        self
    }

    pub(crate) fn resolve(&self) -> Result<Sources> {
        let (argon2_memory_kib, argon2_passes) =
            self.argon2.unwrap_or((DEFAULT_ARGON2_MEMORY_KIB, DEFAULT_ARGON2_PASSES));
        if !(MIN_ARGON2_MEMORY_KIB..=MAX_ARGON2_MEMORY_KIB).contains(&argon2_memory_kib) {
            return Err(Error::InvalidArgument(format!(
                "an Argon2id memory cost of {argon2_memory_kib} KiB is not between {MIN_ARGON2_MEMORY_KIB} and \
                 {MAX_ARGON2_MEMORY_KIB}"
            )));
        }
        if !(1..=MAX_ARGON2_PASSES).contains(&argon2_passes) {
            return Err(Error::InvalidArgument(format!(
                "{argon2_passes} Argon2id passes are not between 1 and {MAX_ARGON2_PASSES}"
            )));
        }
        let clock = self.clock.clone().unwrap_or_else(|| Arc::new(SystemClock));
        let ids = self.ids.clone().unwrap_or_else(|| Arc::new(UuidV7Source::new(clock.clone())));
        let random = self.random.clone().unwrap_or_else(|| Arc::new(OsRandom));
        Ok(Sources {
            clock,
            ids,
            random,
            argon2_memory_kib,
            argon2_passes,
            full_sync: self.full_sync,
            read_only: self.read_only,
        })
    }
}

/// Options of [`Container::create`](crate::Container::create): those of
/// [`OpenOptions`], which [`CreateOptions::from`] takes, and what is fixed
/// when a container is made.
#[derive(Clone, Debug)]
pub struct CreateOptions {
    pub(crate) open: OpenOptions,
    pub(crate) created_by: String,
    pub(crate) document_type: Option<String>,
    pub(crate) chunk_size: u64,
}

impl Default for CreateOptions {
    fn default() -> Self {
        OpenOptions::default().into()
    }
}

impl From<OpenOptions> for CreateOptions {
    /// The defaults with the clock, sources and Argon2id cost of `open`.
    fn from(open: OpenOptions) -> Self {
        CreateOptions {
            open,
            created_by: format!("amqhora-rust {}", crate::PACKAGE_VERSION),
            document_type: None,
            chunk_size: DEFAULT_CHUNK_SIZE,
        }
    }
}

impl CreateOptions {
    /// The defaults: see the setters and [`OpenOptions::new`].
    pub fn new() -> Self {
        Self::default()
    }

    /// Sets `meta.created_by`, at most 1 KiB (default: `amqhora-rust <version>`).
    pub fn created_by(mut self, s: impl Into<String>) -> Self {
        self.created_by = s.into();
        self
    }

    /// Sets `meta.document_type`: which kind of app document this is, e.g.
    /// `application/vnd.example.project`. The empty string means none, the
    /// default.
    pub fn document_type(mut self, s: impl Into<String>) -> Self {
        self.document_type = Some(s.into()).filter(|s: &String| !s.is_empty());
        self
    }

    /// Sets `meta.chunk_size`: the size in bytes of the chunks content is
    /// stored in, 1 byte to [`MAX_CHUNK_SIZE`] (default [`DEFAULT_CHUNK_SIZE`]).
    pub fn chunk_size(mut self, n: u64) -> Self {
        self.chunk_size = n;
        self
    }
}

/// How [`Container::create_folder_with`](crate::Container::create_folder_with)
/// and [`Container::create_file_with`](crate::Container::create_file_with)
/// create a node.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct NodeOptions {
    pub(crate) sealed_name: bool,
}

impl NodeOptions {
    /// A plain name.
    pub fn new() -> Self {
        Self::default()
    }

    /// Seals the new node's name, and every later one: it needs the
    /// container unlocked (`NOT_ENCRYPTED` without any key, `LOCKED`).
    pub fn sealed_name(mut self, sealed: bool) -> Self {
        self.sealed_name = sealed;
        self
    }
}

/// How [`Container::open_app_connection_with`](crate::Container::open_app_connection_with)
/// opens the app's connection.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct AppConnectionOptions {
    pub(crate) wal: bool,
}

impl AppConnectionOptions {
    /// The file's journal mode as it is.
    pub fn new() -> Self {
        Self::default()
    }

    /// Puts the file in WAL mode, so that readers and the one writer do not
    /// wait for each other, and opens the WAL at once. A connection that only
    /// switched holds no lock until its first read, so a container closing in
    /// between would see no other connection and switch the file back to
    /// `DELETE` (rule R6). Opened this way, the file stays in WAL mode until
    /// the last connection closes.
    pub fn wal(mut self, on: bool) -> Self {
        self.wal = on;
        self
    }
}

/// The resolved sources of a container.
pub(crate) struct Sources {
    pub(crate) clock: Arc<dyn Clock>,
    pub(crate) ids: Arc<dyn IdSource>,
    pub(crate) random: Arc<dyn RandomSource>,
    pub(crate) argon2_memory_kib: u32,
    pub(crate) argon2_passes: u32,
    pub(crate) full_sync: bool,
    /// [`OpenOptions::read_only`].
    pub(crate) read_only: bool,
}
