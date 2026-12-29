//! Creating and opening containers, their metadata, app properties and
//! transactions.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use rusqlite::config::DbConfig;
use rusqlite::limits::Limit;
use rusqlite::{Connection, ErrorCode, OpenFlags};

use crate::commit::{Groups, OpenGroup};
use crate::encryption::DataKey;
use crate::error::{Code, Db, Error, Result, fail, sqlite, sqlite_code};
use crate::groups::Properties;
use crate::id::Id;
use crate::node::Kind;
use crate::options::{AppConnectionOptions, CreateOptions, MAX_CHUNK_SIZE, OpenOptions, Sources};
use crate::rows::{RowExt, check_property_row, collect};
use crate::schema::{SCHEMA_SQL, SCHEMA_VERSION};
use crate::sources::{Clock, IdSource, RandomSource};
use crate::validation::{MAX_CREATED_BY_BYTES, MAX_PROPERTY_KEY_BYTES, MAX_PROPERTY_VALUE_BYTES, valid_media_type};

/// `PRAGMA application_id` of every container: `AMQ1`.
pub const APPLICATION_ID: i64 = 0x414D_5131;

/// The specification version this library implements (`meta.format_version`).
pub const FORMAT_VERSION: &str = "1.0";

/// The largest time, in milliseconds, a container may record.
const MAX_TIME: i64 = 8_640_000_000_000_000;

/// The longest value SQLite may hold or return on a container's connection
/// (rule R10): a sealed chunk of the largest size and much more.
pub(crate) const MAX_VALUE_BYTES: i32 = 256 << 20;

/// The longest SQL statement, also of the stored schema (rule R10).
const MAX_SQL_BYTES: i32 = 1 << 20;

/// What the format records about a container (the `meta` table). It never
/// changes.
#[derive(Clone, Debug, PartialEq, Eq)]
#[non_exhaustive]
pub struct Info {
    /// Identity of this container; copies of it share it.
    pub container_id: Id,
    /// Specification version it was written for, e.g. `1.0`.
    pub format_version: String,
    /// Oldest specification version a reader needs.
    pub min_reader_version: String,
    /// Unix milliseconds, UTC.
    pub created_at: i64,
    /// The app or library that created it, e.g. `ExampleApp 2.3.0`.
    pub created_by: String,
    /// E.g. `application/vnd.example.project`.
    pub document_type: Option<String>,
    /// Size in bytes of the chunks new content is split into.
    pub chunk_size: u64,
}

/// An open Amqhora container. Its operations run one at a time on one SQLite
/// connection, each in its own transaction: one either succeeds completely or
/// changes nothing. A container can be shared between threads.
pub struct Container {
    pub(crate) inner: Mutex<Inner>,
    /// Group commit ([`crate::commit`]).
    pub(crate) groups: Groups,
    info: Info,
    /// The order in which an operation on two containers locks them.
    pub(crate) serial: u64,
    /// [`OpenOptions::read_only`].
    read_only: bool,
}

/// The state behind the container's lock.
pub(crate) struct Inner {
    pub(crate) conn: Connection,
    pub(crate) clock: Arc<dyn Clock>,
    pub(crate) ids: Arc<dyn IdSource>,
    pub(crate) random: Arc<dyn RandomSource>,
    pub(crate) argon2: (u32, u32),
    /// [`OpenOptions::full_sync`].
    pub(crate) full_sync: bool,
    /// [`OpenOptions::read_only`].
    pub(crate) read_only: bool,
    /// While on, holds the statements compiled on `conn` to what a transaction
    /// function of a write may do ([`crate::WriteTx::execute`]).
    pub(crate) guard: Arc<AppGuard>,
    pub(crate) chunk_size: usize,
    /// The data key; `None` while locked.
    pub(crate) key: Option<DataKey>,
    /// Whether the search index was made or refreshed on this connection,
    /// and no other connection had committed then (`search_data_version`,
    /// from `PRAGMA data_version`).
    pub(crate) search_trusted: bool,
    pub(crate) search_data_version: i64,
    /// On a read-only open, the temporary database that holds the search
    /// index in place of the file's `cache_search`; opened by the first
    /// search ([`Inner::refresh_search`]).
    pub(crate) search_private: Option<Connection>,
    /// The group of writes whose transaction is open ([`crate::commit`]).
    pub(crate) group: Option<OpenGroup>,
    /// Declared after `conn`, so it runs once the connection is closed.
    wal: LeaveWal,
}

/// What [`app_tables_only`] needs: whether it is on, and the ordinary tables
/// of the main database, which [`crate::WriteTx::execute`] reads from
/// `sqlite_schema` before it turns it on.
#[derive(Default)]
pub(crate) struct AppGuard {
    pub(crate) on: AtomicBool,
    pub(crate) tables: Mutex<Arc<SchemaNames>>,
}

/// The ordinary tables of main, which are not virtual, and its views.
#[derive(Default)]
pub(crate) struct SchemaNames {
    pub(crate) tables: HashSet<String>,
    /// A callback reads none of them.
    pub(crate) views: HashSet<String>,
}

/// Whether `table` is the search index or one of its tables.
fn search_table(table: &str) -> bool {
    table == "cache_search" || table.starts_with("cache_search_")
}

impl AppGuard {
    /// Whether a callback may read `table` of database `db`: an ordinary
    /// table of main other than the search index (rule R12: the library
    /// reads `cache_search` only if it wrote it, and a write through its own
    /// connection would not show in `PRAGMA data_version`), or the schema.
    /// SQLite names no database for a table whose columns a statement does
    /// not read, as in `SELECT count(*) FROM t`.
    fn readable(&self, names: &SchemaNames, db: Option<&str>, table: &str) -> bool {
        matches!(db, None | Some("main"))
            && !search_table(table)
            && (names.tables.contains(table) || table == "sqlite_master" || table == "sqlite_schema")
    }

    /// Whether a callback may write `table` of database `db`: a readable
    /// table of the app (`x_…` or `cache_…`, rule R12).
    fn writable(&self, names: &SchemaNames, db: Option<&str>, table: &str) -> bool {
        self.readable(names, db, table)
            && names.tables.contains(table)
            && (table.starts_with("x_") || table.starts_with("cache_"))
    }
}

/// SQLite's authorizer for the library's connection: while the guard is on,
/// a statement may read the ordinary tables ([`AppGuard::readable`]) and
/// write only the app's ([`AppGuard::writable`]); no virtual table, not even
/// an eponymous one such as `pragma_table_info`, no recursive query, no
/// `PRAGMA`, `ATTACH`, transaction, savepoint or change to the schema. Every
/// library draws this line. SQLite asks it when it compiles a statement, so
/// it costs nothing per call.
fn app_tables_only(
    guard: Arc<AppGuard>,
) -> impl FnMut(rusqlite::hooks::AuthContext<'_>) -> rusqlite::hooks::Authorization + Send + 'static {
    use rusqlite::hooks::{AuthAction, Authorization};
    move |ctx| {
        if !guard.on.load(Ordering::Relaxed) {
            return Authorization::Allow;
        }
        let tables = guard.tables.lock().unwrap_or_else(PoisonError::into_inner).clone();
        let db = ctx.database_name;
        let allowed = match ctx.action {
            AuthAction::Select | AuthAction::Function { .. } => true,
            // `accessor` names the inner-most trigger or view the read comes
            // from: a statement that reads a view but none of its columns,
            // as `SELECT count(*) FROM v`, shows SQLite's authorizer only the
            // tables below the view
            AuthAction::Read { table_name, .. } => {
                guard.readable(&tables, db, table_name) && !ctx.accessor.is_some_and(|a| tables.views.contains(a))
            }
            AuthAction::Insert { table_name }
            | AuthAction::Update { table_name, .. }
            | AuthAction::Delete { table_name } => guard.writable(&tables, db, table_name),
            _ => false,
        };
        if allowed { Authorization::Allow } else { Authorization::Deny }
    }
}

/// [`OpenOptions::full_sync`] on `conn`.
fn set_full_sync(conn: &Connection) -> Result<()> {
    conn.execute_batch("PRAGMA fullfsync = ON; PRAGMA checkpoint_fullfsync = ON;").db()
}

/// Waits up to `limit` for another connection's lock instead of failing at
/// once, as `busy_timeout` does, but in short steps: SQLite's own handler
/// sleeps 1 to 100 ms at a time, so a write that collides with another
/// connection's waited milliseconds for a lock held for microseconds.
pub(crate) fn wait_when_busy(conn: &mut Connection, limit: Duration) -> rusqlite::Result<()> {
    let mut since = Instant::now();
    conn.busy_handler(Some(move |count: i32| {
        // SQLite counts the calls of one wait from 0
        if count == 0 {
            since = Instant::now();
        } else if since.elapsed() >= limit {
            return false;
        }
        std::thread::sleep(busy_step(count));
        true
    }))
}

/// How long to sleep before try `count` (from 0) of one wait: 20 µs,
/// doubling to 1 ms.
pub(crate) fn busy_step(count: i32) -> Duration {
    Duration::from_micros((20u64 << count.clamp(0, 6)).min(1000))
}

/// Rule R6 on closing: a file that another connection put in WAL mode goes
/// back to `journal_mode = DELETE`, if no connection has it open any more.
/// Armed only for a container that opened, so a failed `open` never writes to
/// a file that is not one.
struct LeaveWal(Option<PathBuf>);

impl Drop for LeaveWal {
    fn drop(&mut self) {
        let Some(path) = self.0.take() else { return };
        let Ok(conn) = open_database(&path, OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX) else {
            return;
        };
        // never wait: with another connection open the switch fails, and the
        // file stays as it is for the last one to close
        if conn.busy_timeout(Duration::ZERO).is_err() {
            return;
        }
        let mode: rusqlite::Result<String> = conn.query_row("PRAGMA journal_mode", [], |r| r.get(0));
        if mode.is_ok_and(|m| m.eq_ignore_ascii_case("wal")) {
            let _ = conn.query_row("PRAGMA journal_mode = DELETE", [], |r| r.get::<_, String>(0));
        }
    }
}

impl std::fmt::Debug for Container {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Container").field("container_id", &self.info.container_id).finish_non_exhaustive()
    }
}

/// Counts the containers this process opened.
static CONTAINERS: AtomicU64 = AtomicU64::new(0);

/// Removes a new container's files unless disarmed: a failed or panicking
/// create leaves nothing behind.
struct RemoveOnFailure(Option<PathBuf>);

impl Drop for RemoveOnFailure {
    fn drop(&mut self) {
        if let Some(path) = self.0.take() {
            remove_database_files(&path);
        }
    }
}

/// Removes an SQLite file and its journals; errors are ignored.
pub(crate) fn remove_database_files(path: &Path) {
    for suffix in ["", "-journal", "-wal", "-shm"] {
        let mut p = path.as_os_str().to_owned();
        p.push(suffix);
        let _ = std::fs::remove_file(p);
    }
}

/// The `file:` URI of a path, so that SQLite takes every path as the name of
/// a file: a path that begins with `file:` would otherwise be read as a URI
/// with options. The path is made absolute; every byte other than ASCII
/// letters, digits and `/._~-` is escaped as `%HH`.
pub(crate) fn sqlite_uri(path: &Path) -> Result<String> {
    let absolute = std::path::absolute(path)?;
    #[cfg(windows)]
    let bytes: Vec<u8> = {
        let s = absolute
            .to_str()
            .ok_or_else(|| Error::InvalidArgument(format!("the path {} is not valid Unicode", absolute.display())))?;
        let s = s.replace('\\', "/");
        // "C:/x" becomes "/C:/x": without the slash, "C:" would be read as an authority
        if s.starts_with('/') { s.into_bytes() } else { format!("/{s}").into_bytes() }
    };
    #[cfg(not(windows))]
    let bytes: Vec<u8> = absolute.as_os_str().as_encoded_bytes().to_vec();
    let mut uri = String::from("file://");
    for b in bytes {
        if b.is_ascii_alphanumeric() || b"/._~-".contains(&b) {
            uri.push(char::from(b));
        } else {
            uri.push_str(&format!("%{b:02X}"));
        }
    }
    Ok(uri)
}

/// Opens the SQLite file at `path`, always as a file (see [`sqlite_uri`]).
pub(crate) fn open_database(path: &Path, flags: OpenFlags) -> Result<Connection> {
    Connection::open_with_flags(sqlite_uri(path)?, flags | OpenFlags::SQLITE_OPEN_URI).db()
}

impl Container {
    /// Makes a new container at `path`, which must not exist; if creating
    /// fails, nothing is left behind. An invalid option is
    /// [`Error::InvalidArgument`].
    pub fn create(path: impl AsRef<Path>, options: CreateOptions) -> Result<Container> {
        Self::create_at(Some(path.as_ref()), options)
    }

    /// Makes a new container that lives in memory only.
    pub fn create_in_memory(options: CreateOptions) -> Result<Container> {
        Self::create_at(None, options)
    }

    fn create_at(path: Option<&Path>, o: CreateOptions) -> Result<Container> {
        let sources = o.open.resolve()?;
        if sources.read_only {
            return Err(Error::InvalidArgument("a new container cannot be read-only".into()));
        }
        if o.chunk_size < 1 || o.chunk_size > MAX_CHUNK_SIZE {
            return Err(Error::InvalidArgument(format!(
                "chunk size {} is not between 1 and {MAX_CHUNK_SIZE}",
                o.chunk_size
            )));
        }
        if o.created_by.len() > MAX_CREATED_BY_BYTES {
            return Err(Error::InvalidArgument(format!("created-by is longer than {MAX_CREATED_BY_BYTES} bytes")));
        }
        if let Some(t) = &o.document_type
            && !valid_media_type(t)
        {
            return Err(Error::InvalidArgument(format!("document type {t:?} is not a media type")));
        }
        // dropped last: after the connection is closed
        let mut guard = RemoveOnFailure(None);
        if let Some(p) = path {
            // fails if the file exists, also when another process creates it now
            std::fs::OpenOptions::new().write(true).create_new(true).open(p)?;
            guard.0 = Some(p.to_path_buf());
        }
        let mut inner = Inner::connect(path, sources)?;
        let info = inner.initialize(&o)?;
        guard.0 = None;
        Ok(Container::new(inner, info))
    }

    /// Opens an existing container at `path`. It fails with `NOT_A_CONTAINER`
    /// if the file is not one (also a directory, or if its schema has unknown triggers or
    /// views or lacks a part), `CORRUPT` if it is damaged, and
    /// `UNSUPPORTED_VERSION` if it needs a newer version of this library.
    pub fn open(path: impl AsRef<Path>, options: OpenOptions) -> Result<Container> {
        let path = path.as_ref();
        let sources = options.resolve()?;
        if std::fs::metadata(path)?.is_dir() {
            // SQLite cannot open it; like any other file that is not a container
            return Err(fail(Code::NotAContainer, format!("{} is a directory", path.display())));
        }
        let inner = Inner::connect(Some(path), sources)?;
        let (inner, info) = inner.check().map_err(|e| match sqlite_code(&e) {
            Some(ErrorCode::DatabaseCorrupt) => fail(Code::Corrupt, e.to_string()),
            // not a database at all; anything else (busy, I/O) passes through
            Some(ErrorCode::NotADatabase) => fail(Code::NotAContainer, "not a database"),
            _ => e,
        })?;
        Ok(Container::new(inner, info))
    }

    fn new(mut inner: Inner, info: Info) -> Container {
        // a read-only container never writes to its file, not even on closing
        let read_only = inner.read_only;
        inner.wal = LeaveWal(inner.database_file().filter(|_| !read_only));
        Container {
            inner: Mutex::new(inner),
            groups: Groups::default(),
            info,
            serial: CONTAINERS.fetch_add(1, Ordering::Relaxed) + 1,
            read_only,
        }
    }

    /// Whether the container was opened read-only ([`OpenOptions::read_only`]).
    pub fn is_read_only(&self) -> bool {
        self.read_only
    }

    /// Opens a new SQLite connection on this container's file, for the app's
    /// own tables (rule R12): `x_<vendor>_<name>`, with foreign keys to the
    /// core tables. The library runs no SQL on them; this connection is the
    /// app's, with what every connection needs: foreign keys on (R3),
    /// `trusted_schema` off (R4) and a busy timeout of 5 s, as the library's.
    ///
    /// It shares this crate's SQLite ([`rusqlite`] is re-exported), so both
    /// may work on the file at the same time in one process; a write waits
    /// for the other's. A file operation and the app's SQL are two
    /// transactions: they cannot commit together. A container in memory has
    /// no file to open ([`Error::InvalidArgument`]). The connection is
    /// read-only, with `PRAGMA query_only`, if the container is
    /// ([`OpenOptions::read_only`]). See the README, "Your own tables and
    /// SQL".
    pub fn open_app_connection(&self) -> Result<Connection> {
        self.open_app_connection_with(AppConnectionOptions::new())
    }

    /// [`open_app_connection`](Self::open_app_connection) with options, such
    /// as WAL mode ([`AppConnectionOptions::wal`]).
    pub fn open_app_connection_with(&self, options: AppConnectionOptions) -> Result<Connection> {
        if options.wal && self.read_only {
            return Err(Error::InvalidArgument("a read-only container cannot put its file in WAL mode".into()));
        }
        let (path, full_sync) = {
            let inner = self.guard()?;
            let path = inner
                .database_file()
                .ok_or_else(|| Error::InvalidArgument("a container in memory has no file to connect to".into()))?;
            (path, inner.full_sync)
        };
        let mode = if self.read_only { OpenFlags::SQLITE_OPEN_READ_ONLY } else { OpenFlags::SQLITE_OPEN_READ_WRITE };
        let conn = open_database(&path, mode | OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
        conn.execute_batch("PRAGMA foreign_keys = ON; PRAGMA trusted_schema = OFF;").db()?;
        if full_sync {
            set_full_sync(&conn)?;
        }
        if self.read_only {
            conn.execute_batch("PRAGMA query_only = ON").db()?;
        }
        conn.busy_timeout(Duration::from_secs(5)).db()?;
        if options.wal {
            // the switch, then a read: only a read opens the WAL and takes
            // the lock that tells a closing connection this one is here
            let mode: String = conn.query_row("PRAGMA journal_mode = WAL", [], |r| r.get(0)).db()?;
            if !mode.eq_ignore_ascii_case("wal") {
                return Err(Error::Internal(format!("the file stays in journal mode {mode}")));
            }
            conn.query_row("SELECT count(*) FROM meta", [], |r| r.get::<_, i64>(0)).db()?;
        }
        Ok(conn)
    }

    /// Closes the container and wipes the data key. It takes the container,
    /// so no call can follow. Dropping it closes it too, without reporting
    /// errors.
    pub fn close(self) -> Result<()> {
        let inner = self.inner.into_inner().unwrap_or_else(PoisonError::into_inner);
        inner.conn.close().map_err(|(_, e)| sqlite(e))
    }

    /// What the format records about this container.
    pub fn info(&self) -> &Info {
        &self.info
    }

    // -----------------------------------------------------------------------
    // The lock and transactions

    /// Runs `body` in a write transaction with the time of the call; writes
    /// of other threads at the same time may share its commit
    /// ([`Container::grouped`]).
    pub(crate) fn change<T>(&self, body: impl FnOnce(&Inner, i64) -> Result<T>) -> Result<T> {
        self.grouped(|i| body(i, i.now()))
    }

    /// Runs `body` in a read transaction, so that it sees one state of the
    /// container.
    pub(crate) fn view<T>(&self, body: impl FnOnce(&Inner) -> Result<T>) -> Result<T> {
        self.guard()?.transaction(false, body)
    }

    /// Runs `body` in a write transaction with a new ID and the time of the
    /// call, and returns the ID. `body` checks the ID first.
    pub(crate) fn insert_new(&self, body: impl FnOnce(&Inner, Id, i64) -> Result<()>) -> Result<Id> {
        self.grouped(|i| {
            let id = i.ids.next_id();
            body(i, id, i.now())?;
            Ok(id)
        })
    }
}

// ---------------------------------------------------------------------------
// App properties

impl Properties<'_> {
    /// The value of one app property; `None` if it is not set.
    pub fn get(&self, key: &str) -> Result<Option<String>> {
        self.c.guard()?.row("SELECT key, value FROM container_properties WHERE key = ?", [key], |r| {
            check_property_row(&r.col::<String>(0)?, r.get_ref(1).db()?)?;
            r.col(1)
        })
    }

    /// The app's own container metadata, sorted by key.
    pub fn all(&self) -> Result<BTreeMap<String, String>> {
        let pairs = self.c.view(|i| {
            i.rows("SELECT key, value FROM container_properties", [], |r| {
                let key = r.col::<String>(0)?;
                check_property_row(&key, r.get_ref(1).db()?)?;
                Ok((key, r.col(1)?))
            })
        })?;
        Ok(pairs.into_iter().collect::<BTreeMap<String, String>>())
    }

    /// Sets an app property. Keys have 1 to 255 bytes, values at most 64 KiB;
    /// otherwise it fails with `INVALID_PROPERTY`.
    pub fn set(&self, key: &str, value: &str) -> Result<()> {
        self.c.change(|i, _| {
            check_set_property(key, value)?;
            i.conn
                .prepare_cached("INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)")
                .db()?
                .execute([key, value])
                .db()?;
            Ok(())
        })
    }

    /// Removes an app property; nothing happens if it is not set.
    pub fn remove(&self, key: &str) -> Result<()> {
        self.c.change(|inner, _| {
            inner.conn.prepare_cached("DELETE FROM container_properties WHERE key = ?").db()?.execute([key]).db()?;
            Ok(())
        })
    }
}

/// The checks of [`Properties::set`]; order: SPECIFICATION 3.3,
/// `set_property`.
fn check_set_property(key: &str, value: &str) -> Result<()> {
    check_property(key, value)
}

/// `INVALID_PROPERTY` unless the key has 1 to 255 bytes and the value at
/// most 64 KiB: the check of a property of the container and of a node.
pub(crate) fn check_property(key: &str, value: &str) -> Result<()> {
    ensure!(
        !key.is_empty() && key.len() <= MAX_PROPERTY_KEY_BYTES,
        Code::InvalidProperty,
        "invalid property key ({} bytes)",
        key.len()
    );
    ensure!(value.len() <= MAX_PROPERTY_VALUE_BYTES, Code::InvalidProperty, "property value of {} bytes", value.len());
    Ok(())
}

/// Rolls a transaction back unless it was committed: on an error and on a
/// panic.
struct Rollback<'a> {
    conn: &'a Connection,
    done: bool,
}

impl Drop for Rollback<'_> {
    fn drop(&mut self) {
        if !self.done && !self.conn.is_autocommit() {
            let _ = self.conn.execute_batch("ROLLBACK");
        }
    }
}

impl Inner {
    pub(crate) fn connect(path: Option<&Path>, s: Sources) -> Result<Inner> {
        let mode = if s.read_only { OpenFlags::SQLITE_OPEN_READ_ONLY } else { OpenFlags::SQLITE_OPEN_READ_WRITE };
        let mut conn = match path {
            None => Connection::open_in_memory().db()?,
            Some(p) => open_database(p, mode | OpenFlags::SQLITE_OPEN_NO_MUTEX)?,
        };
        // Rule R10: defensive, bounded. Settings every connection needs;
        // SQLite does not store them in the file.
        //
        // QPSG: plans that do not depend on the values bound. Without it,
        // SQLite recompiles some cached statements whenever a new value is
        // bound, once they were recompiled for any reason (a schema change,
        // even of a temporary table), so they are compiled on every call,
        // under SQLite's global memory mutex: reads got slower with more
        // connections (amqhorad/bench/README.md, "Where the time goes").
        conn.set_db_config(DbConfig::SQLITE_DBCONFIG_ENABLE_QPSG, true).db()?;
        conn.set_db_config(DbConfig::SQLITE_DBCONFIG_DEFENSIVE, true).db()?;
        conn.set_db_config(DbConfig::SQLITE_DBCONFIG_TRUSTED_SCHEMA, false).db()?;
        conn.set_limit(Limit::SQLITE_LIMIT_LENGTH, MAX_VALUE_BYTES).db()?;
        conn.set_limit(Limit::SQLITE_LIMIT_SQL_LENGTH, MAX_SQL_BYTES).db()?;
        conn.execute_batch("PRAGMA foreign_keys = ON; PRAGMA trusted_schema = OFF; PRAGMA secure_delete = ON;").db()?;
        wait_when_busy(&mut conn, Duration::from_secs(5)).db()?;
        if s.full_sync {
            set_full_sync(&conn)?;
        }
        if s.read_only {
            // also the temporary tables: streamed writes then fail before
            // they read their source
            conn.execute_batch("PRAGMA query_only = ON").db()?;
        }
        let guard = Arc::new(AppGuard::default());
        conn.authorizer(Some(app_tables_only(guard.clone()))).db()?;
        Ok(Inner {
            conn,
            clock: s.clock,
            ids: s.ids,
            random: s.random,
            argon2: (s.argon2_memory_kib, s.argon2_passes),
            full_sync: s.full_sync,
            read_only: s.read_only,
            guard,
            chunk_size: 0,
            key: None,
            search_trusted: false,
            search_data_version: 0,
            search_private: None,
            group: None,
            wal: LeaveWal(None),
        })
    }

    /// The file of the connection, or `None` in memory.
    fn database_file(&self) -> Option<PathBuf> {
        self.conn.path().filter(|p| !p.is_empty()).map(PathBuf::from)
    }

    /// Writes the schema, `meta` and the root into a new, empty database.
    fn initialize(&mut self, o: &CreateOptions) -> Result<Info> {
        let objects: i64 = self.conn.query_row("SELECT count(*) FROM sqlite_schema", [], |r| r.get(0)).db()?;
        if objects != 0 {
            return Err(Error::Internal("a new container needs an empty database".into()));
        }
        let now = self.now();
        let mut meta: HashMap<String, String> = [
            ("format", "amqhora".to_owned()),
            ("format_version", FORMAT_VERSION.to_owned()),
            ("min_reader_version", FORMAT_VERSION.to_owned()),
            ("container_id", self.ids.next_id().to_string()),
            ("created_at", now.to_string()),
            ("created_by", o.created_by.clone()),
            ("chunk_size", o.chunk_size.to_string()),
        ]
        .into_iter()
        .map(|(k, v)| (k.to_owned(), v))
        .collect();
        if let Some(t) = &o.document_type {
            meta.insert("document_type".into(), t.clone());
        }
        // No effect inside a transaction, so before it; the schema repeats
        // it. Create always starts from a new database, where it takes effect.
        self.incremental_vacuum()?;
        self.transaction(true, |i| {
            i.conn.execute_batch(SCHEMA_SQL).db()?;
            for (k, v) in &meta {
                i.conn.execute("INSERT INTO meta (key, value) VALUES (?, ?)", [k, v]).db()?;
            }
            i.conn
                .execute(
                    "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) \
                 VALUES (?, NULL, ?, '', ?, ?, ?)",
                    params![Id::ROOT, Kind::Root.as_str(), now, now, now],
                )
                .db()?;
            Ok(())
        })?;
        let info = read_info(&meta)?;
        self.chunk_size = chunk_size(&info);
        Ok(info)
    }

    fn incremental_vacuum(&self) -> Result<()> {
        self.conn.execute_batch("PRAGMA auto_vacuum = INCREMENTAL").db()?;
        let mode: i64 = self.conn.query_row("PRAGMA auto_vacuum", [], |r| r.get(0)).db()?;
        if mode != 2 {
            return Err(Error::Internal(format!("auto_vacuum is {mode}, not incremental")));
        }
        Ok(())
    }

    /// Checks that the database is a container this library can read (rules
    /// R8–R10, R12) and returns its [`Info`].
    fn check(mut self) -> Result<(Self, Info)> {
        let app_id: i64 = self.conn.query_row("PRAGMA application_id", [], |r| r.get(0)).db()?;
        if app_id != APPLICATION_ID {
            return Err(fail(Code::NotAContainer, format!("wrong application ID {app_id:x}")));
        }
        let version: i64 = self.conn.query_row("PRAGMA user_version", [], |r| r.get(0)).db()?;
        if version > SCHEMA_VERSION {
            return Err(fail(
                Code::UnsupportedVersion,
                format!("schema version {version} is newer than {SCHEMA_VERSION}"),
            ));
        }
        if version != SCHEMA_VERSION {
            return Err(fail(Code::NotAContainer, format!("unknown schema version {version}")));
        }
        self.check_schema()?;
        self.quick_check()?;
        let info = read_info(&self.meta()?)?;
        if compare_versions(&info.min_reader_version, FORMAT_VERSION).is_gt() {
            return Err(fail(
                Code::UnsupportedVersion,
                format!("the container needs a reader for version {}", info.min_reader_version),
            ));
        }
        self.chunk_size = chunk_size(&info);
        Ok((self, info))
    }

    /// Runs `PRAGMA quick_check`, which also checks CHECK constraints, as
    /// [`Inner::integrity_pragmas`] lays it out.
    fn quick_check(&self) -> Result<()> {
        for q in self.integrity_pragmas("quick_check")? {
            let integrity: String = self.conn.query_row(&q, [], |r| r.get(0)).db()?;
            if integrity != "ok" {
                return Err(fail(Code::Corrupt, format!("PRAGMA quick_check: {integrity}")));
            }
        }
        Ok(())
    }

    /// The statements that run `PRAGMA <pragma>` (`quick_check` or
    /// `integrity_check`) over the file. On the whole file, it would also run
    /// the integrity check of every virtual table, which is code of the
    /// table's module on data a file controls: FTS5 parses its shadow tables
    /// for it. So with a virtual table in the file (`cache_search`, or an
    /// app's `x_` table), every other table is checked on its own instead,
    /// the shadow tables included as plain tables; the virtual tables
    /// themselves are never read before `cache_search` is dropped and built
    /// again ([`crate::Search`]).
    pub(crate) fn integrity_pragmas(&self, pragma: &str) -> Result<Vec<String>> {
        let virtual_table: bool = self
            .conn
            .query_row(
                "SELECT EXISTS (SELECT 1 FROM sqlite_schema WHERE type = 'table' AND sql LIKE 'create virtual%')",
                [],
                |r| r.get(0),
            )
            .db()?;
        if !virtual_table {
            return Ok(vec![format!("PRAGMA {pragma}")]);
        }
        let mut checks = vec![format!("PRAGMA {pragma}(sqlite_schema)")];
        let mut stmt = self
            .conn
            .prepare(
                "SELECT name FROM sqlite_schema WHERE type = 'table' AND sql NOT LIKE 'create virtual%' ORDER BY name",
            )
            .db()?;
        let mut rows = stmt.query([]).db()?;
        while let Some(r) = rows.next().db()? {
            let name = match r.get_ref(0).db()? {
                rusqlite::types::ValueRef::Text(b) => String::from_utf8_lossy(b).into_owned(),
                _ => continue,
            };
            checks.push(format!("PRAGMA {pragma}(\"{}\")", name.replace('"', "\"\"")));
        }
        Ok(checks)
    }

    /// The `meta` table; a key or value that is not UTF-8 means the database
    /// is not a container.
    fn meta(&self) -> Result<HashMap<String, String>> {
        let pairs = collect(&mut self.conn.prepare("SELECT key, value FROM meta").db()?, [], |r| {
            let malformed = |_| fail(Code::NotAContainer, "meta has text that is not UTF-8");
            Ok((r.col(0).map_err(malformed)?, r.col(1).map_err(malformed)?))
        })?;
        Ok(pairs.into_iter().collect())
    }

    pub(crate) fn now(&self) -> i64 {
        self.clock.now_millis()
    }

    /// Runs `body` in `BEGIN IMMEDIATE` (write) or a deferred transaction and
    /// rolls back on an error or a panic. A stale data key is forgotten first
    /// ([`Inner::forget_stale_key`]), so that `body` finds the container
    /// locked.
    pub(crate) fn transaction<T>(&mut self, write: bool, body: impl FnOnce(&Inner) -> Result<T>) -> Result<T> {
        self.run_transaction(write, true, body)
    }

    /// [`Inner::transaction`] for a merge, whose copies hold a key that may
    /// be the other copy's: it keeps the key, and the merge's own checks
    /// compare it with the copies' key IDs.
    pub(crate) fn transaction_keeping_key<T>(
        &mut self,
        write: bool,
        body: impl FnOnce(&Inner) -> Result<T>,
    ) -> Result<T> {
        self.run_transaction(write, false, body)
    }

    fn run_transaction<T>(&mut self, write: bool, forget: bool, body: impl FnOnce(&Inner) -> Result<T>) -> Result<T> {
        self.conn.execute_batch(if write { "BEGIN IMMEDIATE" } else { "BEGIN DEFERRED" }).db()?;
        if let Err(e) = if forget { self.forget_stale_key() } else { Ok(()) } {
            let _ = self.conn.execute_batch("ROLLBACK");
            return Err(e);
        }
        let mut guard = Rollback { conn: &self.conn, done: false };
        let value = body(self)?;
        self.conn.execute_batch("COMMIT").db()?;
        guard.done = true;
        Ok(value)
    }

    /// Wipes and forgets the data key if its ID is no longer in
    /// `encryption_keys`: another connection made a new one (SPECIFICATION
    /// 2.11). Whatever then needs the key fails with `LOCKED`.
    pub(crate) fn forget_stale_key(&mut self) -> Result<()> {
        if let Some(k) = &self.key {
            let held = self
                .conn
                .prepare_cached("SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE key_id = ?)")
                .db()?
                .query_row([&k.id[..]], |r| r.get::<_, bool>(0))
                .db()?;
            if !held {
                self.key = None; // dropping wipes it
            }
        }
        Ok(())
    }

    /// The first checks of an operation that makes something new with the
    /// ID `id`: `ID_TAKEN` if a node, version, signature or key wrapping has
    /// it, `HARD_DELETED` if it belonged to a purged node or version.
    pub(crate) fn check_new_id(&self, id: Id) -> Result<()> {
        ensure!(!self.id_used(id)?, Code::IdTaken, @id, "ID {id} is in use");
        ensure!(!self.id_buried(id)?, Code::HardDeleted, @id, "ID {id} was hard-deleted");
        Ok(())
    }

    /// Whether a node, version, signature or key wrapping has the ID.
    pub(crate) fn id_used(&self, id: Id) -> Result<bool> {
        self.flag(
            "SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?1) OR EXISTS (SELECT 1 FROM versions WHERE id = ?1) \
             OR EXISTS (SELECT 1 FROM signatures WHERE id = ?1) OR EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?1)",
            [id.sql()],
        )
    }

    /// Whether the ID belonged to a purged node or version.
    pub(crate) fn id_buried(&self, id: Id) -> Result<bool> {
        self.flag("SELECT EXISTS (SELECT 1 FROM tombstones WHERE id = ?)", [id.sql()])
    }

    /// The clock, IDs, random bytes and Argon2id cost of this container, for
    /// another connection to work with the same.
    pub(crate) fn sources(&self) -> Sources {
        Sources {
            clock: self.clock.clone(),
            ids: self.ids.clone(),
            random: self.random.clone(),
            argon2_memory_kib: self.argon2.0,
            argon2_passes: self.argon2.1,
            full_sync: self.full_sync,
            read_only: false,
        }
    }
}

/// Checks and parses the `meta` table; anything missing or malformed means
/// the database is not a container.
fn read_info(meta: &HashMap<String, String>) -> Result<Info> {
    let broken = |key: &str| fail(Code::NotAContainer, format!("meta.{key} is missing or malformed"));
    let get = |key: &str| meta.get(key).map(String::as_str);
    if get("format") != Some("amqhora") {
        return Err(broken("format"));
    }
    let format_version = get("format_version").unwrap_or_default().to_owned();
    if !is_spec_version(&format_version) {
        return Err(broken("format_version"));
    }
    let min_reader_version = get("min_reader_version").unwrap_or(&format_version).to_owned();
    if !is_spec_version(&min_reader_version) {
        return Err(broken("min_reader_version"));
    }
    let container_id = Id::parse(get("container_id").unwrap_or_default()).map_err(|_| broken("container_id"))?;
    // plain decimal digits only, as in every implementation; the range is
    // what Dart's DateTime covers (±8.64e15 ms)
    let created = get("created_at").unwrap_or_default();
    let digits = created.strip_prefix('-').unwrap_or(created);
    if !is_digits(digits) {
        return Err(broken("created_at"));
    }
    let created_at = created.parse::<i64>().ok().filter(|t| (-MAX_TIME..=MAX_TIME).contains(t));
    let created_at = created_at.ok_or_else(|| broken("created_at"))?;
    let chunk = get("chunk_size").unwrap_or_default();
    if !is_digits(chunk) {
        return Err(broken("chunk_size"));
    }
    let chunk_size = chunk.parse::<u64>().ok().filter(|n| (1..=MAX_CHUNK_SIZE).contains(n));
    let chunk_size = chunk_size.ok_or_else(|| broken("chunk_size"))?;
    Ok(Info {
        container_id,
        format_version,
        min_reader_version,
        created_at,
        created_by: get("created_by").unwrap_or_default().to_owned(),
        document_type: get("document_type").map(str::to_owned),
        chunk_size,
    })
}

/// The chunk size of a container, which [`read_info`] checked.
fn chunk_size(info: &Info) -> usize {
    usize::try_from(info.chunk_size).expect("at most MAX_CHUNK_SIZE")
}

/// One or more ASCII digits.
fn is_digits(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())
}

/// A specification version like `1.0`: numbers separated by dots.
fn is_spec_version(s: &str) -> bool {
    s.split('.').all(is_digits)
}

/// Compares specification versions like `1.0` and `1.2`; numbers of any
/// length compare correctly, and missing parts count as 0.
pub(crate) fn compare_versions(a: &str, b: &str) -> std::cmp::Ordering {
    let (pa, pb): (Vec<&str>, Vec<&str>) = (a.split('.').collect(), b.split('.').collect());
    for i in 0..pa.len().max(pb.len()) {
        let x = pa.get(i).map_or("", |s| s.trim_start_matches('0'));
        let y = pb.get(i).map_or("", |s| s.trim_start_matches('0'));
        let order = x.len().cmp(&y.len()).then_with(|| x.cmp(y));
        if order.is_ne() {
            return order;
        }
    }
    std::cmp::Ordering::Equal
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cmp::Ordering::*;

    #[test]
    fn compares_versions() {
        for (a, b, want) in [
            ("1.0", "1.0", Equal),
            ("1.0", "1", Equal),
            ("1.2", "1.10", Less),
            ("99999999999999999999", "1.0", Greater),
            ("01.0", "1.0", Equal),
        ] {
            assert_eq!(compare_versions(a, b), want, "{a} {b}");
        }
    }
}
