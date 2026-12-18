//! Reading and writing content chunk by chunk, so that a large file never
//! has to fit in memory.

use std::cell::RefCell;
use std::collections::HashSet;
use std::io::{self, Read};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use chacha20poly1305::{AeadInOut, KeyInit, XChaCha20Poly1305, XNonce};
use zeroize::Zeroizing;

use crate::container::{Container, Inner};
use crate::content::{ContentSource, VersionOptions, open_chunk};
use crate::encryption::{DataKey, Hasher, KEY_ID_SIZE};
use crate::error::{Code, Db, Error, Result, fail};
use crate::exchange::fill;
use crate::id::{ContentHash, Id};
use crate::options::NodeOptions;
use crate::rows::{RowExt, unsigned};
use crate::zip::damaged;

/// Which version, and which part of it, [`Container::open_reader`] reads.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ReadOptions {
    version: Option<Id>,
    start: u64,
    end: Option<u64>,
}

impl ReadOptions {
    /// The whole content of the file's current version.
    pub fn new() -> Self {
        Self::default()
    }

    /// Reads one version of the file instead of its current one.
    pub fn version(mut self, id: Id) -> Self {
        self.version = Some(id);
        self
    }

    /// Reads from byte `start` to the end of the content.
    pub fn start_at(mut self, start: u64) -> Self {
        self.start = start;
        self.end = None;
        self
    }

    /// Reads the bytes from `start` up to, not including, `end`.
    pub fn range(mut self, start: u64, end: u64) -> Self {
        self.start = start;
        self.end = Some(end);
        self
    }
}

impl Container {
    /// The content of a file's current version, or of the version
    /// [`ReadOptions::version`] names, from [`ReadOptions::start_at`] or
    /// within [`ReadOptions::range`], read one chunk at a time. A file
    /// without content reads as empty. Reading everything checks the
    /// content's hash at the end: the last read fails with `CORRUPT` instead
    /// of returning the end if it does not match. Sealed chunks are opened
    /// and checked one by one; like [`Container::read`], sealed content is
    /// `LOCKED` while the container is locked. A start or end outside the
    /// content is [`Error::InvalidArgument`].
    ///
    /// Other operations can run between the reader's reads. If they replace
    /// or remove the content (sealing, a new data key, `gc_blobs`), the
    /// reader fails with [`Error::ContentChanged`]; a chunk missing from
    /// content that is still there is `CORRUPT`. The reader's errors are
    /// [`io::Error`]s; [`Error::from_io`] gives the [`Error`] inside.
    pub fn open_reader(&self, file: Id, options: ReadOptions) -> Result<ContentReader<'_>> {
        let found = self.view(|i| {
            let n = i.file(file)?;
            let Some(id) = options.version.or(n.head) else {
                return Ok(None);
            };
            let v = i.version_of(&n, id)?;
            let sealed = i.blob_of(&v)?;
            let mac_key = if sealed { Some(Zeroizing::new(i.key()?.content)) } else { None };
            let sizes =
                i.rows("SELECT size FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", [v.hash.sql()], |r| {
                    unsigned(r.col(0)?, "a chunk size")
                })?;
            Ok(Some((v.hash, v.size, mac_key, sizes)))
        })?;
        let Some((hash, size, mac_key, sizes)) = found else {
            if options.start != 0 {
                return Err(Error::InvalidArgument(format!(
                    "start {} is not 0 for a file without content",
                    options.start
                )));
            }
            if let Some(end) = options.end.filter(|&e| e != 0) {
                return Err(Error::InvalidArgument(format!("end {end} is not 0 for a file without content")));
            }
            return Ok(ContentReader::empty());
        };
        let start = options.start;
        let stop = options.end.unwrap_or(size);
        if start > size {
            return Err(Error::InvalidArgument(format!("start {start} is not between 0 and {size}")));
        }
        if stop < start || stop > size {
            return Err(Error::InvalidArgument(format!("end {stop} is not between {start} and {size}")));
        }
        let hashing = (start == 0 && stop == size).then(|| Hasher::new(mac_key.as_deref().map(|k| &k[..])));
        Ok(ContentReader {
            c: Some(self),
            sealed: mac_key.is_some(),
            hash,
            size,
            sizes,
            start,
            stop,
            hashing,
            seq: 0,
            offset: 0,
            buf: Vec::new(),
            pos: 0,
            state: State::Reading,
        })
    }

    /// [`Container::write`] with content read from `reader` until its end,
    /// chunk by chunk, so it never has to fit in memory. The checks of
    /// `write` run before the first byte is read and again when the version
    /// is made; until then the content waits in a temporary table of this
    /// container's connection, and other operations can run. Sealed content
    /// waits there sealed with a throw-away key of this call from the
    /// operating system, since temporary tables can reach the disk; the key
    /// and what it seals are never stored, so staging draws nothing from
    /// the container's random source. If the data key changes
    /// meanwhile, sealed content fails with `LOCKED`. An error of `reader` is
    /// returned as [`Error::Io`], unless it holds an [`Error`] of this
    /// library, as the errors of a [`ContentReader`] do: then that error is
    /// returned, with its code. The ID of the version and the time are
    /// drawn once, before the first check.
    pub fn write_from(&self, file: Id, reader: impl Read, media_type: &str, options: VersionOptions) -> Result<Id> {
        self.write_from_with(file, reader, media_type, options, |_, _| Ok(())).map(|(vid, ())| vid)
    }

    /// [`Container::write_from`] that also runs `then` in the transaction
    /// that makes the version, after it, with the version's ID: what `then`
    /// writes commits with the version, or neither does. An error from
    /// `then` rolls the version back and is returned. `then` must not call
    /// the container, whose lock it runs under; [`WriteTx`] offers what it
    /// can do instead. A call on the container from `then`'s thread fails
    /// with [`Error::InvalidArgument`], and so does the write, even if
    /// `then` ignores the error; a call from another thread that `then`
    /// waits for cannot be told apart from any other caller, and waits for
    /// the lock forever.
    pub fn write_from_with<T>(
        &self,
        file: Id,
        reader: impl Read,
        media_type: &str,
        options: VersionOptions,
        then: impl FnOnce(&WriteTx<'_>, Id) -> Result<T>,
    ) -> Result<(Id, T)> {
        let coming = self.groups.coming();
        let (vid, now) = {
            let inner = self.guard_joining()?;
            (inner.ids.next_id(), inner.now())
        };
        // the chunk size the container checked when it was opened
        let (key, chunk_size) = self.view_joining(|i| {
            let plan = i.check_write(vid, file, media_type, &options)?;
            Ok((staging_key(plan.key), i.chunk_size))
        })?;
        let staging = Staging::create(self, key, chunk_size)?;
        let mut source = staging.stage(reader, None).map_err(|e| e.into_error(Error::from))?;
        let size = source.size;
        let written = self.grouped_after(Some(coming), |i| {
            let plan = i.check_write_keyed(vid, file, media_type, &options, |key| staging.check_key(key))?;
            i.apply_write(&plan, size, &mut source, now)?;
            self.run_then(i, now, |tx| then(tx, vid))
        });
        // dropping the table takes the lock, which the transaction released
        drop(staging);
        Ok((vid, written?))
    }

    /// [`Container::create_file_with_content`] with content read from
    /// `reader` until its end, chunk by chunk, as [`Container::write_from`]
    /// reads it. The checks of `create_file_with_content` run, in their
    /// order, before the first byte is read and again when the file is made;
    /// if either fails, or `reader` does, there is no new file. The IDs of
    /// the file and its version, and the time, are drawn once, before the
    /// first check. It returns the file's ID, as `create_file_with_content`
    /// does; the version is the file's head.
    pub fn create_file_from(
        &self,
        parent: Id,
        name: &str,
        reader: impl Read,
        media_type: &str,
        node: NodeOptions,
        version: VersionOptions,
    ) -> Result<Id> {
        self.create_file_from_with(parent, name, reader, media_type, node, version, |_, _, _| Ok(())).map(|(id, ())| id)
    }

    /// [`Container::create_file_from`] that also runs `then` in the
    /// transaction that makes the file, after it, with the IDs of the file
    /// and its version, as [`Container::write_from_with`] does.
    #[allow(clippy::too_many_arguments)]
    pub fn create_file_from_with<T>(
        &self,
        parent: Id,
        name: &str,
        reader: impl Read,
        media_type: &str,
        node: NodeOptions,
        version: VersionOptions,
        then: impl FnOnce(&WriteTx<'_>, Id, Id) -> Result<T>,
    ) -> Result<(Id, T)> {
        let coming = self.groups.coming();
        let (id, vid, now) = {
            let inner = self.guard_joining()?;
            (inner.ids.next_id(), inner.ids.next_id(), inner.now())
        };
        let check = |i: &Inner| {
            i.check_create_file_with_content(id, vid, parent, name, node.sealed_name, media_type, &version)
                .map(|(_, write)| (staging_key(write.key), i.chunk_size))
        };
        let (key, chunk_size) = self.view_joining(check)?;
        let staging = Staging::create(self, key, chunk_size)?;
        let mut source = staging.stage(reader, None).map_err(|e| e.into_error(Error::from))?;
        let size = source.size;
        let created = self.grouped_after(Some(coming), |i| {
            let (create, write) =
                i.check_create_file_with_content(id, vid, parent, name, node.sealed_name, media_type, &version)?;
            staging.check_key(write.key)?;
            i.apply_create(&create, now)?;
            i.apply_write(&write, size, &mut source, now)?;
            self.run_then(i, now, |tx| then(tx, id, vid))
        });
        // dropping the table takes the lock, which the transaction released
        drop(staging);
        Ok((id, created?))
    }
}

/// The transaction of [`Container::write_from_with`] and
/// [`Container::create_file_from_with`], for what an app writes with a
/// version: its own rows, and settings of the file. Everything commits with
/// the version, or nothing does.
pub struct WriteTx<'a> {
    i: &'a Inner,
    now: i64,
    /// The ordinary tables, once `execute` has read them.
    tables: RefCell<Option<Arc<HashSet<String>>>>,
    /// Why the first statement refused was refused; fails the write.
    refused: RefCell<Option<String>>,
    /// The error of a statement after which SQLite had rolled back the
    /// whole transaction; fails the write.
    gone: RefCell<Option<Error>>,
}

impl std::fmt::Debug for WriteTx<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("WriteTx").finish_non_exhaustive()
    }
}

/// Clears [`crate::commit::Groups`]'s record of a running callback, also
/// when it panics.
struct ThenRuns<'a>(&'a Container);

impl Drop for ThenRuns<'_> {
    fn drop(&mut self) {
        self.0.groups.then_thread.store(0, Ordering::SeqCst);
        self.0.groups.then_called.store(false, Ordering::SeqCst);
    }
}

impl Container {
    /// Runs `then` with a [`WriteTx`] of the write transaction, which `i`
    /// holds. A statement refused, a call on the container from `then`, or
    /// a transaction that SQLite rolled back fails the write even if `then`
    /// returns `Ok`.
    fn run_then<T>(&self, i: &Inner, now: i64, then: impl FnOnce(&WriteTx<'_>) -> Result<T>) -> Result<T> {
        let tx = WriteTx { i, now, tables: RefCell::new(None), refused: RefCell::new(None), gone: RefCell::new(None) };
        self.groups.then_thread.store(crate::commit::thread_number(), Ordering::SeqCst);
        let runs = ThenRuns(self);
        let value = then(&tx)?;
        let called = self.groups.then_called.load(Ordering::SeqCst);
        drop(runs);
        if let Some(why) = tx.refused.take() {
            return Err(Error::InvalidArgument(why));
        }
        if called {
            return Err(Error::InvalidArgument(
                "the function of write_from_with or create_file_from_with called its container".into(),
            ));
        }
        if let Some(e) = tx.gone.take() {
            return Err(e);
        }
        Ok(value)
    }
}

/// Turns the guard of [`app_tables_only`](crate::container) off when dropped.
struct GuardOn<'a>(&'a Inner);

impl Drop for GuardOn<'_> {
    fn drop(&mut self) {
        self.0.guard.on.store(false, Ordering::Relaxed);
    }
}

impl WriteTx<'_> {
    /// Runs one SQL statement in the transaction and returns the number of
    /// rows it changed. Every library draws the same line (rule R12): the
    /// statement may read the ordinary tables other than the search index
    /// (`cache_search` and its tables `cache_search_…`), and write only the
    /// app's own tables, named `x_…` or `cache_…` other than those. It must
    /// not use a virtual table (FTS5, or a table-valued function such as
    /// `pragma_table_info`), `WITH RECURSIVE`, `PRAGMA`, `ATTACH` or
    /// `DETACH`, `BEGIN`, `COMMIT`, `SAVEPOINT`, a change to the schema,
    /// `EXPLAIN` (also `EXPLAIN QUERY PLAN`) or `VACUUM`, and `sql` must be
    /// one statement. Anything else fails with
    /// [`Error::InvalidArgument`] before any of it runs, and the write fails
    /// with it even if `then` ignores it: it would skip the library's
    /// checks, or let the library trust a search index it did not write.
    /// SQLite's authorizer enforces most of this while the statement is
    /// compiled. After a statement that made SQLite roll back the whole transaction,
    /// every statement is refused, since it would commit on its own.
    pub fn execute(&self, sql: &str, params: impl rusqlite::Params) -> Result<usize> {
        if self.i.conn.is_autocommit() {
            return Err(self.refuse(format!("{sql}: the transaction is gone")));
        }
        let read = self.tables.borrow().clone();
        let tables = match read {
            Some(t) => t,
            None => {
                let t = Arc::new(ordinary_tables(self.i)?);
                *self.tables.borrow_mut() = Some(t.clone());
                t
            }
        };
        *self.i.guard.tables.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = tables;
        // checked when it is compiled, so not a cached statement; the guard
        // stays on while it runs, in case SQLite compiles it again
        self.i.guard.on.store(true, Ordering::Relaxed);
        let _on = GuardOn(self.i);
        let mut stmt = self.i.conn.prepare(sql).map_err(|e| self.refuse(format!("{sql}: {e}")))?;
        // refused by every library: EXPLAIN lists a program instead of
        // running it, and VACUUM, which SQLite's authorizer is not asked
        // about, cannot run in a transaction
        if stmt.is_explain() != 0 || starts_with_vacuum(sql) {
            return Err(self.refuse(format!("{sql}: EXPLAIN and VACUUM are not allowed")));
        }
        // stepped to its end, so that a SELECT or RETURNING runs too
        let changed = (|| {
            let mut rows = stmt.query(params)?;
            while rows.next()?.is_some() {}
            drop(rows);
            Ok(if stmt.readonly() { 0 } else { usize::try_from(self.i.conn.changes()).unwrap_or(usize::MAX) })
        })()
        .db();
        if let Err(e) = &changed
            && self.i.conn.is_autocommit()
        {
            self.gone.borrow_mut().get_or_insert_with(|| e.duplicate());
        }
        changed
    }

    /// Records `why` as the reason the write fails, unless one is recorded,
    /// and returns the error.
    fn refuse(&self, why: String) -> Error {
        self.refused.borrow_mut().get_or_insert_with(|| why.clone());
        Error::InvalidArgument(why)
    }

    /// [`Container::set_keep_copies`], with its checks, in this transaction.
    /// After SQLite rolled back the whole transaction it is refused, as
    /// [`WriteTx::execute`] is, since it would commit on its own.
    pub fn set_keep_copies(&self, file: Id, copies: Option<u64>) -> Result<()> {
        if self.i.conn.is_autocommit() {
            return Err(self.refuse("set_keep_copies: the transaction is gone".to_string()));
        }
        let value = match copies {
            None => None,
            Some(c) => {
                Some(i64::try_from(c).map_err(|_| Error::InvalidArgument(format!("keep copies {c} is too large")))?)
            }
        };
        self.i.set_keep_copies(file, copies, value, self.now)
    }
}

/// Whether the first word of `sql`, after white space, comments and empty
/// statements, is `VACUUM` in any case: a `VACUUM` statement, which SQLite's
/// authorizer is not asked about.
fn starts_with_vacuum(sql: &str) -> bool {
    let mut rest = sql.as_bytes();
    loop {
        match rest {
            [c, tail @ ..] if c.is_ascii_whitespace() || *c == b';' => rest = tail,
            [b'-', b'-', tail @ ..] => {
                rest = tail.iter().position(|&c| c == b'\n').map_or(&[][..], |n| &tail[n + 1..]);
            }
            [b'/', b'*', tail @ ..] => {
                rest = tail.windows(2).position(|w| w == b"*/").map_or(&[][..], |n| &tail[n + 2..]);
            }
            _ => break,
        }
    }
    let word = rest.iter().take_while(|c| c.is_ascii_alphanumeric() || **c == b'_').count();
    rest[..word].eq_ignore_ascii_case(b"vacuum")
}

/// The names of the tables of the main database that are not virtual, for
/// the guard of [`WriteTx::execute`].
fn ordinary_tables(i: &Inner) -> Result<HashSet<String>> {
    let mut stmt = i
        .conn
        .prepare_cached(
            "SELECT name FROM main.sqlite_schema WHERE type = 'table' AND sql NOT LIKE 'CREATE VIRTUAL TABLE%'",
        )
        .db()?;
    let names = stmt.query_map([], |r| r.get::<_, String>(0)).db()?;
    names.map(|n| n.db()).collect()
}

/// The ID and content key of the data key that staged content is hashed
/// with.
pub(crate) type StagingKey = ([u8; KEY_ID_SIZE], Zeroizing<[u8; 32]>);

/// The [`StagingKey`] of content sealed with `key`.
pub(crate) fn staging_key(key: Option<&DataKey>) -> Option<StagingKey> {
    key.map(|k| (k.id, Zeroizing::new(k.content)))
}

/// The nonce of staged chunk `seq`.
fn nonce(seq: i64) -> XNonce {
    let mut n = [0u8; 24];
    n[16..].copy_from_slice(&seq.to_be_bytes());
    XNonce::from(n)
}

/// Counts the staging tables of this process, for unique names.
static STAGING_TABLES: AtomicU64 = AtomicU64::new(0);

/// A temporary table of the container's connection that holds content
/// read without the container's lock until the version is made, and drops
/// with this value. Its methods take the lock only for a moment; dropping
/// it takes the lock too, so drop it after the write transaction, not
/// inside it.
///
/// Content to be sealed waits in the table sealed with a throw-away key of
/// its own, from the operating system (`getrandom`) and not from the
/// container's [`RandomSource`](crate::RandomSource): the key and what it
/// seals never reach the container (the table is temporary and dropped),
/// so no stored byte depends on it, and drawing it from the injected
/// source would shift the draws that the stored bytes do depend on
/// (`conformance/README.md`, "Random bytes"). Chunks are numbered across
/// the table, so a counter is a safe nonce.
pub(crate) struct Staging<'a> {
    c: &'a Container,
    name: String,
    /// The throw-away key, if the content is to be sealed.
    cipher: Option<XChaCha20Poly1305>,
    /// The data key whose content key hashes the content, if sealed.
    key: Option<StagingKey>,
    chunk_size: usize,
    /// The number of chunks staged so far.
    next: std::cell::Cell<i64>,
}

/// Why staging failed: the reader's error, or another (SQLite's, or the
/// content not as long as declared).
pub(crate) enum StagingError {
    Read(io::Error),
    Other(Error),
}

impl StagingError {
    /// The error, with `read` for an error of the reader.
    pub(crate) fn into_error(self, read: impl FnOnce(io::Error) -> Error) -> Error {
        match self {
            StagingError::Read(e) => read(e),
            StagingError::Other(e) => e,
        }
    }
}

impl From<Error> for StagingError {
    fn from(e: Error) -> Self {
        StagingError::Other(e)
    }
}

impl<'a> Staging<'a> {
    /// A new, empty table for content hashed with `key`'s content key (and
    /// sealed while it waits) if it is given, in chunks of `chunk_size`.
    pub(crate) fn create(c: &'a Container, key: Option<StagingKey>, chunk_size: usize) -> Result<Staging<'a>> {
        let cipher = match key {
            None => None,
            Some(_) => {
                let mut k = Zeroizing::new([0u8; 32]);
                getrandom::fill(k.as_mut()).map_err(io::Error::other)?;
                Some(XChaCha20Poly1305::new(&(*k).into()))
            }
        };
        let name = format!("temp.amqhora_staging_{}", STAGING_TABLES.fetch_add(1, Ordering::Relaxed) + 1);
        c.guard_joining()?
            .conn
            .execute_batch(&format!("CREATE TABLE {name} (seq INTEGER PRIMARY KEY, data BLOB NOT NULL)"))
            .db()?;
        Ok(Staging { c, name, cipher, key, chunk_size, next: std::cell::Cell::new(0) })
    }

    /// Reads `reader` to its end into the table. With `declared`, the
    /// content must be exactly that long: longer fails as soon as it is
    /// read, shorter at the end, with [`Error::DamagedArchive`].
    pub(crate) fn stage(
        &self,
        mut reader: impl Read,
        declared: Option<u64>,
    ) -> std::result::Result<Staged<'_, 'a>, StagingError> {
        let mut hashing = Hasher::new(self.key.as_ref().map(|(_, k)| &k[..]));
        let piece = match declared {
            // one byte more than declared shows content that is too long
            Some(size) => (self.chunk_size as u64).min(size.saturating_add(1)).max(1) as usize,
            None => self.chunk_size,
        };
        let mut buf = vec![0u8; piece];
        let first = self.next.get();
        let mut size = 0u64;
        let wrong_length = || damaged("content changed or is not as long as declared");
        loop {
            let (n, eof) = fill(&mut reader, &mut buf).map_err(StagingError::Read)?;
            size += n as u64;
            if declared.is_some_and(|d| size > d) {
                return Err(wrong_length().into());
            }
            if n > 0 {
                hashing.update(&buf[..n]);
                self.insert(&buf[..n])?;
            }
            if eof || (declared.is_none() && n < buf.len()) {
                break;
            }
        }
        if declared.is_some_and(|d| size != d) {
            return Err(wrong_length().into());
        }
        Ok(Staged { table: self, first, chunks: self.next.get() - first, sum: hashing.finish(), size })
    }

    /// Adds the next chunk.
    fn insert(&self, chunk: &[u8]) -> Result<()> {
        let seq = self.next.get();
        let mut data = chunk.to_vec();
        if let Some(cipher) = &self.cipher {
            cipher
                .encrypt_in_place(&nonce(seq), &[], &mut data)
                .map_err(|_| Error::Internal("a chunk is too long to stage".into()))?;
        }
        // temporary, so it may run inside a group of writes
        let inner = self.c.guard_joining()?;
        inner.conn.execute(&format!("INSERT INTO {} (seq, data) VALUES (?, ?)", self.name), params![seq, data]).db()?;
        self.next.set(seq + 1);
        Ok(())
    }

    /// The check of a staged write in its write transaction, right after
    /// the data key is required (before `VERSION_TOO_LONG`): the content is
    /// to be sealed with the data key it was hashed with, else `LOCKED`.
    pub(crate) fn check_key(&self, key: Option<&DataKey>) -> Result<()> {
        ensure!(self.key.as_ref().map(|(id, _)| *id) == key.map(|k| k.id), Code::Locked, "the data key changed");
        Ok(())
    }
}

impl Drop for Staging<'_> {
    fn drop(&mut self) {
        if let Ok(inner) = self.c.guard_joining() {
            let _ = inner.conn.execute_batch(&format!("DROP TABLE {}", self.name));
        }
    }
}

/// Content of a [`Staging`] table as the source of a new version.
pub(crate) struct Staged<'s, 'a> {
    table: &'s Staging<'a>,
    /// Its first chunk in the table.
    first: i64,
    chunks: i64,
    sum: ContentHash,
    pub(crate) size: u64,
}

impl ContentSource for Staged<'_, '_> {
    fn hash(&mut self, _: Option<&DataKey>) -> Result<ContentHash> {
        Ok(self.sum)
    }

    fn chunks(&mut self, inner: &Inner, _: usize, emit: &mut dyn FnMut(&[u8]) -> Result<()>) -> Result<()> {
        let sql = format!("SELECT data FROM {} WHERE seq = ?", self.table.name);
        for seq in self.first..self.first + self.chunks {
            let mut data: Vec<u8> = inner.conn.query_row(&sql, [seq], |r| r.get(0)).db()?;
            if let Some(cipher) = &self.table.cipher {
                cipher
                    .decrypt_in_place(&nonce(seq), &[], &mut data)
                    .map_err(|_| Error::Internal("a staged chunk does not open".into()))?;
            }
            emit(&data)?;
        }
        Ok(())
    }
}

/// Where a [`ContentReader`] is.
enum State {
    Reading,
    Done,
    /// A read failed; every later read fails with the same error.
    Failed(Error),
}

/// Reads content chunk by chunk; see [`Container::open_reader`]. Once a
/// read fails, every later read fails with the same error.
pub struct ContentReader<'a> {
    c: Option<&'a Container>,
    hash: ContentHash,
    size: u64,
    sealed: bool,
    /// The sizes of the chunks, in order.
    sizes: Vec<u64>,
    start: u64,
    stop: u64,
    /// `None` unless the whole content is read.
    hashing: Option<Hasher>,
    /// The next chunk.
    seq: usize,
    /// Where the next chunk starts.
    offset: u64,
    buf: Vec<u8>,
    pos: usize,
    state: State,
}

impl std::fmt::Debug for ContentReader<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ContentReader").field("size", &self.size).field("offset", &self.offset).finish_non_exhaustive()
    }
}

impl ContentReader<'_> {
    fn empty() -> Self {
        ContentReader {
            c: None,
            hash: ContentHash([0; 32]),
            size: 0,
            sealed: false,
            sizes: Vec::new(),
            start: 0,
            stop: 0,
            hashing: None,
            seq: 0,
            offset: 0,
            buf: Vec::new(),
            pos: 0,
            state: State::Done,
        }
    }

    /// The size of the whole content in bytes, as the version records it.
    pub fn content_size(&self) -> u64 {
        self.size
    }

    /// Takes the hash check out of a reader that reads the whole content and
    /// has not read yet: the reader then returns the end without checking,
    /// and the caller feeds every byte it read to the [`ContentCheck`]
    /// instead, in order. Hashing costs about as much as reading, so a
    /// caller can run it on another thread while it sends the content.
    /// `None` for a range, for empty content, and once the reader has read.
    pub fn take_check(&mut self) -> Option<ContentCheck> {
        if self.seq != 0 || !matches!(self.state, State::Reading) {
            return None;
        }
        let hasher = self.hashing.take()?;
        Some(ContentCheck { hasher, hash: self.hash, size: self.size, seen: 0 })
    }

    /// Fills `buf` with the next part of the range, if any, or ends.
    fn next(&mut self) -> Result<()> {
        if self.seq >= self.sizes.len() || (self.hashing.is_none() && self.offset >= self.stop) {
            return self.finish();
        }
        let (seq, chunk_size) = (self.seq, self.sizes[self.seq]);
        let chunk_end = self.offset.saturating_add(chunk_size);
        if chunk_end > self.start && self.offset < self.stop {
            let mut data = self.chunk(seq, chunk_size)?;
            if let Some(h) = &mut self.hashing {
                h.update(&data);
            }
            // within the chunk, whose length is `chunk_size`; cut in place,
            // since a copy of every chunk costs as much as reading it
            let from = self.start.saturating_sub(self.offset) as usize;
            let to = (self.stop - self.offset).min(chunk_size) as usize;
            data.truncate(to);
            data.drain(..from);
            self.buf = data;
            self.pos = 0;
        }
        self.offset = chunk_end;
        self.seq += 1;
        Ok(())
    }

    /// Reads and opens one chunk, in one read transaction (which forgets a
    /// stale data key first): [`Error::ContentChanged`] if the content is
    /// gone, `CORRUPT` if only the chunk is.
    fn chunk(&self, seq: usize, size: u64) -> Result<Vec<u8>> {
        let mut inner = self.c.ok_or_else(|| Error::Internal("an empty reader reads no chunks".into()))?.guard()?;
        let seq = i64::try_from(seq).map_err(|_| Error::Internal("too many chunks".into()))?;
        inner.transaction(false, |i| {
            let Some(data) = i.chunk_data(&self.hash, seq)? else {
                if !i.flag("SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", [self.hash.sql()])? {
                    return Err(Error::ContentChanged);
                }
                return Err(fail(Code::Corrupt, format!("chunk {seq} of {} is missing", self.hash)));
            };
            let data =
                if self.sealed { open_chunk(Some(i.key()?), &self.hash, seq, &data)?.into_owned() } else { data };
            if data.len() as u64 != size {
                return Err(fail(Code::Corrupt, format!("chunk {seq} of {} is damaged", self.hash)));
            }
            Ok(data)
        })
    }

    /// Checks the hash after a whole read.
    fn finish(&mut self) -> Result<()> {
        if let Some(h) = self.hashing.take()
            && (self.offset != self.size || h.finish() != self.hash)
        {
            return Err(fail(Code::Corrupt, format!("content {} does not match its hash", self.hash)));
        }
        self.state = State::Done;
        Ok(())
    }
}

/// The hash check of a whole read, taken out of a [`ContentReader`] with
/// [`ContentReader::take_check`].
pub struct ContentCheck {
    hasher: Hasher,
    hash: ContentHash,
    size: u64,
    seen: u64,
}

impl std::fmt::Debug for ContentCheck {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ContentCheck").field("size", &self.size).field("seen", &self.seen).finish_non_exhaustive()
    }
}

impl ContentCheck {
    /// Adds the next bytes the reader returned.
    pub fn update(&mut self, data: &[u8]) {
        self.hasher.update(data);
        self.seen = self.seen.saturating_add(data.len() as u64);
    }

    /// `CORRUPT` unless the bytes added are the whole content and match its
    /// hash, as the reader's last read would have reported it.
    pub fn finish(self) -> Result<()> {
        if self.seen != self.size || self.hasher.finish() != self.hash {
            return Err(fail(Code::Corrupt, format!("content {} does not match its hash", self.hash)));
        }
        Ok(())
    }
}

impl ContentReader<'_> {
    /// The next part of the content as one buffer: what is left of the
    /// chunk read last, or the next chunk's part within the range; `None` at
    /// the end. Unlike [`Read::read`], it hands over the buffer the chunk was
    /// read into instead of copying it, so a server can send it as it is.
    /// The two can be mixed; the checks, errors and the hash check at the end
    /// are the same.
    pub fn next_chunk(&mut self) -> io::Result<Option<Vec<u8>>> {
        loop {
            if self.pos < self.buf.len() {
                let mut part = std::mem::take(&mut self.buf);
                part.drain(..self.pos);
                self.pos = 0;
                return Ok(Some(part));
            }
            if !self.advance()? {
                return Ok(None);
            }
        }
    }

    /// Reads the next chunk into `buf` unless the reader is done (`false`)
    /// or failed before (the same error again).
    fn advance(&mut self) -> io::Result<bool> {
        match &self.state {
            State::Done => return Ok(false),
            State::Failed(e) => return Err(into_io(e.duplicate())),
            State::Reading => {}
        }
        if let Err(e) = self.next() {
            let repeat = e.duplicate();
            self.state = State::Failed(repeat);
            return Err(into_io(e));
        }
        Ok(true)
    }
}

impl Read for ContentReader<'_> {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        loop {
            if self.pos < self.buf.len() {
                let n = out.len().min(self.buf.len() - self.pos);
                out[..n].copy_from_slice(&self.buf[self.pos..self.pos + n]);
                self.pos += n;
                return Ok(n);
            }
            if out.is_empty() {
                // the same answers as with room: the end, or the error again
                return match &self.state {
                    State::Failed(e) => Err(into_io(e.duplicate())),
                    _ => Ok(0),
                };
            }
            if !self.advance()? {
                return Ok(0);
            }
        }
    }
}

/// `e` as the error of a read: an I/O error as it is, any other error
/// inside one, for [`Error::from_io`].
fn into_io(e: Error) -> io::Error {
    match e {
        Error::Io(e) => e,
        e => io::Error::other(e),
    }
}
