//! Reading and writing content chunk by chunk, so that a large file never
//! has to fit in memory.

use std::cell::RefCell;
use std::io::{self, Read};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use chacha20poly1305::{AeadInOut, KeyInit, XChaCha20Poly1305, XNonce};
use zeroize::Zeroizing;

use crate::container::{Container, Inner};
use crate::content::{ContentSource, Sealing, Transaction, VersionOptions, open_chunk};
use crate::encryption::{DataKey, Hasher, KEY_ID_SIZE};
use crate::error::{Code, Db, Error, Result, fail};
use crate::exchange::fill;
use crate::id::{ContentHash, Id};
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

    /// SQLite's error for a write on a container opened read-only, which a
    /// write of bytes in memory gets when it begins its transaction: a
    /// streamed write and an import return it before their checks and before
    /// they read their source, as SPECIFICATION 3.1 says of every write.
    pub(crate) fn refuse_if_read_only(&self) -> Result<()> {
        if !self.is_read_only() {
            return Ok(());
        }
        let code = rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_READONLY);
        Err(crate::error::sqlite(rusqlite::Error::SqliteFailure(
            code,
            Some("attempt to write a readonly database".into()),
        )))
    }

    /// [`Container::write`] with content read from `reader`.
    pub(crate) fn write_from(
        &self,
        file: Id,
        reader: Box<dyn Read + '_>,
        mut options: VersionOptions<'_>,
    ) -> Result<Id> {
        self.refuse_if_read_only()?;
        let then = options.transaction.take();
        let coming = self.groups.coming();
        let (vid, now) = {
            let inner = self.guard_joining()?;
            (inner.ids.next_id(), inner.now())
        };
        // the chunk size the container checked when it was opened
        let (key, sealed, chunk_size) = self.view_joining(|i| {
            let plan = i.check_write(vid, file, options.media_type.as_deref(), &options)?;
            Ok((staging_key(plan.key), plan.key.is_some(), i.chunk_size))
        })?;
        // the content is staged in the form the first checks chose
        let options = options.sealing(Sealing::of(sealed));
        let staging = Staging::create(self, key, chunk_size)?;
        let mut source = staging.stage(reader, None).map_err(|e| e.into_error(Error::from))?;
        let size = source.size;
        let written = self.grouped_after(Some(coming), |i| {
            let plan =
                i.check_write_keyed(vid, file, options.media_type.as_deref(), &options, |key| staging.check_key(key))?;
            i.apply_write(&plan, size, &mut source, now)?;
            self.run_then(i, now, file, vid, then)
        });
        // dropping the table takes the lock, which the transaction released
        drop(staging);
        written.map(|()| vid)
    }

    /// [`Container::create_file`] with content read from `reader`.
    pub(crate) fn create_file_from(
        &self,
        parent: Id,
        name: &str,
        sealed_name: bool,
        reader: Box<dyn Read + '_>,
        mut version: VersionOptions<'_>,
    ) -> Result<Id> {
        self.refuse_if_read_only()?;
        let then = version.transaction.take();
        let coming = self.groups.coming();
        let (id, vid, now) = {
            let inner = self.guard_joining()?;
            (inner.ids.next_id(), inner.ids.next_id(), inner.now())
        };
        let check = |i: &Inner| {
            i.check_create_file_with_content(id, vid, parent, name, sealed_name, &version)
                .map(|(_, write)| (staging_key(write.key), i.chunk_size))
        };
        // a new file: whether it is sealed does not depend on the container
        let (key, chunk_size) = self.view_joining(check)?;
        let staging = Staging::create(self, key, chunk_size)?;
        let mut source = staging.stage(reader, None).map_err(|e| e.into_error(Error::from))?;
        let size = source.size;
        let created = self.grouped_after(Some(coming), |i| {
            let (create, write) = i.check_create_file_with_content(id, vid, parent, name, sealed_name, &version)?;
            staging.check_key(write.key)?;
            i.apply_create(&create, now)?;
            i.apply_write(&write, size, &mut source, now)?;
            self.run_then(i, now, id, vid, then)
        });
        // dropping the table takes the lock, which the transaction released
        drop(staging);
        created.map(|()| id)
    }
}

/// The transaction of a new version, which
/// [`VersionOptions::transaction`] gives its function, for what an app
/// writes with the version: its own rows, and settings of the file.
/// Everything commits with the version, or nothing does.
pub struct WriteTx<'a> {
    i: &'a Inner,
    now: i64,
    file: Id,
    version: Id,
    /// The ordinary tables, once `execute` has read them.
    tables: RefCell<Option<Arc<crate::container::SchemaNames>>>,
    /// The error of the first call that failed: a statement refused or
    /// failed in SQLite, or `set_keep_copies`. It fails the write, and every
    /// later call is refused.
    failed: RefCell<Option<Error>>,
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
    /// Runs `then`, if given, with a [`WriteTx`] of the write transaction,
    /// which `i` holds, for the new version `version` of `file`. A statement
    /// that failed, refused or failed in SQLite, or a failed
    /// [`WriteTx::set_keep_copies`], fails the write with its error,
    /// whatever `then` returns; so does a call on the container from
    /// `then`, with [`Error::InvalidArgument`].
    pub(crate) fn run_then(
        &self,
        i: &Inner,
        now: i64,
        file: Id,
        version: Id,
        then: Option<Transaction<'_>>,
    ) -> Result<()> {
        let Some(then) = then else { return Ok(()) };
        let tx = WriteTx { i, now, file, version, tables: RefCell::new(None), failed: RefCell::new(None) };
        self.groups.then_thread.store(crate::commit::thread_number(), Ordering::SeqCst);
        let runs = ThenRuns(self);
        let returned = then(&tx);
        let called = self.groups.then_called.load(Ordering::SeqCst);
        drop(runs);
        // SQLite undid only the failed statement: what the callback did
        // after it would commit the version with part of its rows
        if let Some(e) = tx.failed.take() {
            return Err(e);
        }
        if called {
            return Err(Error::InvalidArgument("the transaction function of a write called its container".into()));
        }
        returned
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
    /// The ID of the file the new version belongs to; for
    /// [`Container::create_file`], the new file's.
    pub fn file(&self) -> Id {
        self.file
    }

    /// The ID of the new version.
    pub fn version(&self) -> Id {
        self.version
    }

    /// Runs one SQL statement in the transaction and returns the number of
    /// rows it changed. Every library draws the same line (rule R12): the
    /// statement may read the ordinary tables other than the search index
    /// (`cache_search` and its tables `cache_search_…`), and write only the
    /// app's own tables, named `x_…` or `cache_…` other than those. It must
    /// not use a virtual table (FTS5, or a table-valued function such as
    /// `pragma_table_info`), `WITH RECURSIVE`, `PRAGMA`, `ATTACH` or
    /// `DETACH`, `BEGIN`, `COMMIT`, `SAVEPOINT`, a change to the schema,
    /// `EXPLAIN` (also `EXPLAIN QUERY PLAN`) or `VACUUM`. `sql` must be
    /// exactly one statement: no NUL character, no empty statement (`;`)
    /// before it, and nothing but white space and comments after its `;`.
    /// White space before it is read as SQLite reads it: a run that starts
    /// with a space, tab, line feed, form feed or carriage return, and may
    /// go on with a vertical tab too; after its `;` a vertical tab is not
    /// white space. Its parameters are positional only, `?` and `?NNN`; a
    /// named one (`:a`, `@a`, `$a`, `#a`) is refused. `params` must give exactly
    /// as many values as the statement takes, in order (see [`Values`]); a
    /// value that cannot be bound is refused too. Anything else fails with
    /// [`Error::InvalidArgument`] before any of it runs, and the write fails
    /// with it even if the function ignores it: it would skip the library's
    /// checks, or let the library trust a search index it did not write.
    /// SQLite's authorizer enforces most of this while the statement is
    /// compiled; what follows the first statement is never compiled.
    ///
    /// A statement that fails, refused or failed in SQLite (a broken
    /// constraint, `RAISE(ABORT)` in a trigger, a full disk), returns its
    /// error and fails the whole write with it, even if the function catches
    /// it and returns `Ok`: SQLite undoes only the failed statement, so the
    /// version would otherwise commit with part of its rows. Every later
    /// statement is refused without running, and the write fails with the
    /// error of the first. Write a statement whose failure you expect so
    /// that it cannot fail: `INSERT … ON CONFLICT DO NOTHING`.
    pub fn execute(&self, sql: &str, params: impl Values) -> Result<usize> {
        if self.failed.borrow().is_some() {
            return Err(Error::InvalidArgument(format!("{sql}: an earlier statement of the write failed")));
        }
        let r = self.run(sql, params);
        if let Err(e) = &r {
            *self.failed.borrow_mut() = Some(e.duplicate());
        }
        r
    }

    /// [`WriteTx::execute`] after the check for an earlier failure.
    fn run(&self, sql: &str, params: impl Values) -> Result<usize> {
        // SQLite rolled back the whole transaction, which a failed statement
        // already records; a statement now would commit on its own
        if self.i.conn.is_autocommit() {
            return Err(Error::InvalidArgument(format!("{sql}: the transaction is gone")));
        }
        let text = sql.as_bytes();
        // SQLite would end the text at a NUL and run what comes before it
        if text.contains(&0) {
            return Err(Error::InvalidArgument(format!("{sql:?}: a NUL character")));
        }
        // SQLite would skip an empty statement and run the next one
        let start = skip_leading_gaps(text);
        if text.get(start) == Some(&b';') {
            return Err(Error::InvalidArgument(format!("{sql}: an empty statement first")));
        }
        // found by SQLite's rules for tokens, so that the rest is never
        // compiled: compiling some statements already has an effect
        let end = first_statement_end(text, start);
        if skip_gaps(text, end) != text.len() {
            return Err(Error::InvalidArgument(format!("{sql}: more than one statement")));
        }
        let sql = &sql[..end];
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
        let mut stmt = self.i.conn.prepare(sql).map_err(|e| Error::InvalidArgument(format!("{sql}: {e}")))?;
        // refused by every library: EXPLAIN lists a program instead of
        // running it, and VACUUM, which SQLite's authorizer is not asked
        // about, cannot run in a transaction
        if stmt.is_explain() != 0 || is_vacuum(&text[start..end]) {
            return Err(Error::InvalidArgument(format!("{sql}: EXPLAIN and VACUUM are not allowed")));
        }
        // SQLite names `?NNN` parameters "?NNN" and leaves `?` unnamed
        let count = stmt.parameter_count();
        if let Some(name) = (1..=count).filter_map(|k| stmt.parameter_name(k)).find(|n| !n.starts_with('?')) {
            return Err(Error::InvalidArgument(format!(
                "{sql}: the named parameter {name}; only ? and ?NNN are allowed"
            )));
        }
        let Some(values) = params.values() else {
            return Err(Error::InvalidArgument(format!("{sql}: values by name; give them in order")));
        };
        if values.len() != count {
            return Err(Error::InvalidArgument(format!("{sql}: {} values for {count} parameters", values.len())));
        }
        // text that is not UTF-8 would be stored as it is, as the other
        // libraries cannot store it; a ToSql of the app's can give it
        for (k, v) in values.iter().enumerate() {
            if let Ok(rusqlite::types::ToSqlOutput::Borrowed(rusqlite::types::ValueRef::Text(t))) = v.to_sql()
                && std::str::from_utf8(t).is_err()
            {
                return Err(Error::InvalidArgument(format!("{sql}: value {} is text that is not UTF-8", k + 1)));
            }
        }
        // a value that cannot be bound is refused; binding runs nothing
        let mut rows = stmt
            .query(rusqlite::params_from_iter(values))
            .map_err(|e| Error::InvalidArgument(format!("{sql}: {e}")))?;
        // stepped to its end, so that a SELECT or RETURNING runs too
        let stepped = (|| {
            while rows.next()?.is_some() {}
            Ok(())
        })();
        drop(rows);
        stepped
            .map(|()| if stmt.readonly() { 0 } else { usize::try_from(self.i.conn.changes()).unwrap_or(usize::MAX) })
            .db()
    }

    /// [`Container::set_keep_copies`], with its checks, in this transaction.
    /// It follows the rule of [`WriteTx::execute`]: any error it returns, a
    /// failed check (`NOT_FOUND`, `NOT_A_FILE`, a value too large) included,
    /// fails the whole write with the error of the first call that failed,
    /// even if the function ignores it; after a failed call it is refused.
    pub fn set_keep_copies(&self, file: Id, copies: Option<u64>) -> Result<()> {
        if self.failed.borrow().is_some() || self.i.conn.is_autocommit() {
            return Err(Error::InvalidArgument("set_keep_copies: an earlier statement of the write failed".into()));
        }
        let r = (|| {
            let value = match copies {
                None => None,
                Some(c) => Some(
                    i64::try_from(c).map_err(|_| Error::InvalidArgument(format!("keep copies {c} is too large")))?,
                ),
            };
            self.i.set_keep_copies(file, copies, value, self.now)
        })();
        if let Err(e) = &r {
            *self.failed.borrow_mut() = Some(e.duplicate());
        }
        r
    }
}

/// The values for the parameters of [`WriteTx::execute`], in order: `()`,
/// a tuple of up to 16 values, an array of up to 32 values (`[]` for none),
/// a reference to an array of references, or a slice of references
/// (`rusqlite::params![…]`, `&[&str]`). Each value is a
/// [`rusqlite::ToSql`]. Values by name (`rusqlite::named_params!{…}`, a
/// slice of pairs) are accepted here only to be refused when the statement
/// runs, since a value left out would be bound as `NULL`.
pub trait Values: values::Sealed {}

mod values {
    use rusqlite::ToSql;

    /// The part of [`super::Values`] that only this crate implements.
    pub trait Sealed {
        /// The values in order, or `None` for values given by name.
        fn values(&self) -> Option<Vec<&dyn ToSql>>;
    }

    impl<T: Sealed + ?Sized> super::Values for T {}

    impl Sealed for () {
        fn values(&self) -> Option<Vec<&dyn ToSql>> {
            Some(Vec::new())
        }
    }

    macro_rules! tuple {
        ($($field:tt $ty:ident),+) => {
            impl<$($ty: ToSql),+> Sealed for ($($ty,)+) {
                fn values(&self) -> Option<Vec<&dyn ToSql>> {
                    Some(vec![$(&self.$field as &dyn ToSql),+])
                }
            }
        };
    }
    tuple!(0 A);
    tuple!(0 A, 1 B);
    tuple!(0 A, 1 B, 2 C);
    tuple!(0 A, 1 B, 2 C, 3 D);
    tuple!(0 A, 1 B, 2 C, 3 D, 4 E);
    tuple!(0 A, 1 B, 2 C, 3 D, 4 E, 5 F);
    tuple!(0 A, 1 B, 2 C, 3 D, 4 E, 5 F, 6 G);
    tuple!(0 A, 1 B, 2 C, 3 D, 4 E, 5 F, 6 G, 7 H);
    tuple!(0 A, 1 B, 2 C, 3 D, 4 E, 5 F, 6 G, 7 H, 8 I);
    tuple!(0 A, 1 B, 2 C, 3 D, 4 E, 5 F, 6 G, 7 H, 8 I, 9 J);
    tuple!(0 A, 1 B, 2 C, 3 D, 4 E, 5 F, 6 G, 7 H, 8 I, 9 J, 10 K);
    tuple!(0 A, 1 B, 2 C, 3 D, 4 E, 5 F, 6 G, 7 H, 8 I, 9 J, 10 K, 11 L);
    tuple!(0 A, 1 B, 2 C, 3 D, 4 E, 5 F, 6 G, 7 H, 8 I, 9 J, 10 K, 11 L, 12 M);
    tuple!(0 A, 1 B, 2 C, 3 D, 4 E, 5 F, 6 G, 7 H, 8 I, 9 J, 10 K, 11 L, 12 M, 13 N);
    tuple!(0 A, 1 B, 2 C, 3 D, 4 E, 5 F, 6 G, 7 H, 8 I, 9 J, 10 K, 11 L, 12 M, 13 N, 14 O);
    tuple!(0 A, 1 B, 2 C, 3 D, 4 E, 5 F, 6 G, 7 H, 8 I, 9 J, 10 K, 11 L, 12 M, 13 N, 14 O, 15 P);

    // `[]` for no values, as in rusqlite: an impl for every other length,
    // so that the type of an empty array is found
    impl Sealed for [&(dyn ToSql + Send + Sync); 0] {
        fn values(&self) -> Option<Vec<&dyn ToSql>> {
            Some(Vec::new())
        }
    }

    macro_rules! arrays {
        ($($n:literal)+) => {$(
            impl<T: ToSql> Sealed for [T; $n] {
                fn values(&self) -> Option<Vec<&dyn ToSql>> {
                    Some(self.iter().map(|v| v as &dyn ToSql).collect())
                }
            }
            impl<T: ToSql + ?Sized> Sealed for &[&T; $n] {
                fn values(&self) -> Option<Vec<&dyn ToSql>> {
                    Some(self.iter().map(|v| v as &dyn ToSql).collect())
                }
            }
            impl<S, T: ?Sized> Sealed for &[(S, &T); $n] {
                fn values(&self) -> Option<Vec<&dyn ToSql>> {
                    None
                }
            }
        )+};
    }
    arrays!(1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32);

    impl<T: ToSql + ?Sized> Sealed for &[&T] {
        fn values(&self) -> Option<Vec<&dyn ToSql>> {
            Some(self.iter().map(|v| v as &dyn ToSql).collect())
        }
    }

    impl<S, T> Sealed for &[(S, T)] {
        fn values(&self) -> Option<Vec<&dyn ToSql>> {
            None
        }
    }
}

/// Whether `c` is white space between SQLite's tokens: space, tab, line
/// feed, form feed and carriage return; not a vertical tab.
fn is_space(c: u8) -> bool {
    matches!(c, b' ' | b'\t' | b'\n' | b'\x0c' | b'\r')
}

/// The position in `sql` after the white space and comments it starts
/// with, read as SQLite's tokenizer reads them: a run of white space starts
/// with a character of [`is_space`] and may go on with a vertical tab too.
fn skip_leading_gaps(sql: &[u8]) -> usize {
    let mut at = 0;
    loop {
        at = skip_gaps(sql, at);
        // a run that began with white space goes on with a vertical tab
        if at == 0 || !is_space(sql[at - 1]) || sql.get(at) != Some(&b'\x0b') {
            return at;
        }
        at += sql[at..].iter().take_while(|&&c| is_space(c) || c == b'\x0b').count();
    }
}

/// The position in `sql` after the white space and comments from `at` on.
/// A block comment without its end runs to the end of the text, as in
/// SQLite.
fn skip_gaps(sql: &[u8], mut at: usize) -> usize {
    loop {
        match &sql[at..] {
            [c, ..] if is_space(*c) => at += 1,
            [b'-', b'-', rest @ ..] => at += 2 + rest.iter().position(|&c| c == b'\n').unwrap_or(rest.len()),
            [b'/', b'*', rest @ ..] => {
                at += 2 + rest.windows(2).position(|w| w == b"*/").map_or(rest.len(), |n| n + 2);
            }
            _ => return at,
        }
    }
}

/// Whether `c` may be part of an identifier or keyword in SQLite: an ASCII
/// letter or digit, `_`, `$` or any byte of a character beyond ASCII.
fn is_id_char(c: u8) -> bool {
    c.is_ascii_alphanumeric() || c == b'_' || c == b'$' || c >= 0x80
}

/// The position in `sql` just after the `;` that ends the statement
/// starting at `at`, or the end of the text if none does. It reads the
/// tokens as SQLite's tokenizer does where a `;` may hide: strings,
/// quoted names, comments and variables such as `$a(…)`. A `;` inside a
/// `CREATE TRIGGER` ends the statement here, which only refuses what the
/// authorizer refuses anyway.
fn first_statement_end(sql: &[u8], mut at: usize) -> usize {
    while at < sql.len() {
        let rest = &sql[at..];
        at += match rest {
            [b';', ..] => return at + 1,
            [b'-', b'-', ..] | [b'/', b'*', ..] => skip_gaps(rest, 0),
            // a doubled quote inside reads as two quoted parts in a row; an
            // open quote runs to the end, where SQLite refuses it
            [q @ (b'\'' | b'"' | b'`' | b'['), tail @ ..] => {
                let close = if *q == b'[' { b']' } else { *q };
                tail.iter().position(|&c| c == close).map_or(rest.len(), |n| n + 2)
            }
            [b'$' | b'@' | b':' | b'#', ..] => variable_length(rest),
            [c, ..] if is_id_char(*c) => rest.iter().take_while(|&&c| is_id_char(c)).count(),
            _ => 1,
        };
    }
    sql.len()
}

/// The length of the variable at the start of `sql` (`$`, `@`, `:` or `#`
/// and a name), as SQLite's tokenizer reads it: the name may hold `::`, and
/// end in a part in parentheses that runs to the next `)` or white space.
fn variable_length(sql: &[u8]) -> usize {
    let mut i = 1;
    let mut name = 0;
    while i < sql.len() {
        let c = sql[i];
        if is_id_char(c) {
            name += 1;
        } else if c == b'(' && name > 0 {
            i += 1;
            while i < sql.len() && !sql[i].is_ascii_whitespace() && sql[i] != b'\x0b' && sql[i] != b')' {
                i += 1;
            }
            return if i < sql.len() && sql[i] == b')' { i + 1 } else { i };
        } else if c == b':' && sql.get(i + 1) == Some(&b':') {
            i += 1;
        } else {
            break;
        }
        i += 1;
    }
    i
}

/// Whether the statement `sql`, which starts with its first token, is a
/// `VACUUM` statement, which SQLite's authorizer is not asked about.
fn is_vacuum(sql: &[u8]) -> bool {
    let word = sql.iter().take_while(|&&c| is_id_char(c)).count();
    sql[..word].eq_ignore_ascii_case(b"vacuum")
}

/// The tables of the main database that are not virtual, and its views, for
/// the guard of [`WriteTx::execute`].
fn ordinary_tables(i: &Inner) -> Result<crate::container::SchemaNames> {
    let mut stmt = i
        .conn
        .prepare_cached(
            "SELECT name, type = 'view' FROM main.sqlite_schema \
             WHERE type = 'view' OR (type = 'table' AND sql NOT LIKE 'CREATE VIRTUAL TABLE%')",
        )
        .db()?;
    let mut names = crate::container::SchemaNames::default();
    for row in stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, bool>(1)?))).db()? {
        let (name, view) = row.db()?;
        if view {
            names.views.insert(name)
        } else {
            names.tables.insert(name)
        };
    }
    Ok(names)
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
    /// Whether the content may also be stored plain: it is hashed both
    /// ways, with `key` and without.
    either: bool,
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
        Ok(Staging { c, name, cipher, key, either: false, chunk_size, next: std::cell::Cell::new(0) })
    }

    /// Lets the content of this table be stored plain too, though it is
    /// hashed with a key: each piece is hashed without the key as well, so
    /// that the write transaction can choose, as an import with
    /// [`Sealing::LikeCurrent`] does file by file.
    pub(crate) fn either(mut self) -> Self {
        self.either = self.key.is_some();
        self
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
        let mut plain = self.either.then(|| Hasher::new(None));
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
                if let Some(h) = &mut plain {
                    h.update(&buf[..n]);
                }
                self.insert(&buf[..n])?;
            }
            if eof || (declared.is_none() && n < buf.len()) {
                break;
            }
        }
        if declared.is_some_and(|d| size != d) {
            return Err(wrong_length().into());
        }
        let plain = plain.map(Hasher::finish);
        Ok(Staged { table: self, first, chunks: self.next.get() - first, sum: hashing.finish(), plain, size })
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
    /// Content that may be stored [`Staging::either`] way may also be plain.
    pub(crate) fn check_key(&self, key: Option<&DataKey>) -> Result<()> {
        if self.either && key.is_none() {
            return Ok(());
        }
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
    /// The hash without a key, of content that may be stored either way.
    plain: Option<ContentHash>,
    pub(crate) size: u64,
}

impl ContentSource for Staged<'_, '_> {
    fn hash(&mut self, key: Option<&DataKey>) -> Result<ContentHash> {
        Ok(match (key, self.plain) {
            (None, Some(plain)) => plain,
            _ => self.sum,
        })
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
    /// `None` for a range, for a file without content, and once the reader
    /// has read; empty content has a check like any other.
    /// For streaming to a server or a hasher of its own; an ordinary read
    /// keeps the check in the reader.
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
    /// are the same. For streaming to a server; an ordinary read uses
    /// [`Read`].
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
