//! The data folder: one container file per bucket, `<bucket>.amqhora` in
//! whatever case, kept open once used.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant};

use amqhora::rusqlite::Connection;
use amqhora::{Container, CreateOptions, OpenOptions};

/// The file name extension of a bucket's container.
const EXTENSION: &str = "amqhora";

/// Why the store refused.
#[derive(Debug)]
pub enum StoreError {
    /// The name breaks S3's rules for bucket names.
    InvalidName,
    /// No container of that name.
    NoSuchBucket,
    /// A container of that name exists.
    Exists,
    /// The container holds files or folders outside the trash.
    NotEmpty,
    /// The library failed.
    Library(amqhora::Error),
    /// The file system failed.
    Io(io::Error),
}

impl From<amqhora::Error> for StoreError {
    fn from(e: amqhora::Error) -> Self {
        StoreError::Library(e)
    }
}

impl From<io::Error> for StoreError {
    fn from(e: io::Error) -> Self {
        StoreError::Io(e)
    }
}

/// One open bucket: its container and the connection for the server's own
/// table (`x_amqhorad_objects`).
// Fields drop in this order, the container last: the library connection
// that closes last switches the file back from WAL (R6), which it cannot
// while another connection has the file open.
pub struct Bucket {
    pub name: String,
    /// The container's file.
    pub(crate) path: PathBuf,
    /// The state `/sync` compares copies with.
    pub(crate) sync: crate::sync::Watch,
    /// Idle SQL connections, for requests without a stream.
    pub(crate) sql_pool: Mutex<Vec<crate::sql::Guarded>>,
    /// The queue for SQL writes.
    pub(crate) sql_gate: Arc<crate::sql::Gate>,
    /// Group commit of SQL writes.
    pub(crate) sql_group: crate::sql::SqlGroup,
    /// The blocking tasks SQL may run on the bucket at once, so that SQL
    /// never takes all the threads that S3 and WebDAV need too.
    pub(crate) sql_tasks: Arc<tokio::sync::Semaphore>,
    /// More connections for reads, opened in the background after the
    /// bucket opens: each container has one connection behind one lock,
    /// so reads on one would wait for each other.
    readers: Arc<Readers>,
    /// The next reader to use, round robin.
    next: AtomicUsize,
    pub db: Mutex<Connection>,
    /// The keys being written: one write per key at a time, so that two
    /// writes of a new key do not both make it, and a conditional write
    /// checks and writes as one step.
    keys: Mutex<HashSet<String>>,
    freed: Condvar,
    /// Where uploads wait before they go into the container: the data
    /// folder, so that they are on the same disk.
    pub spool: PathBuf,
    /// Whether the container is unlocked with the bucket's password: new
    /// names and content are then sealed.
    pub sealed: bool,
    /// Without the password, whether a new version over sealed content is
    /// written plain ([`Store::allow_plain`]).
    pub allow_plain: bool,
    /// The connection writes go through (and reads until the readers are
    /// open).
    pub container: Container,
}

/// A key being written; dropping it lets the next write of the key go.
pub struct KeyGuard<'a> {
    bucket: &'a Bucket,
    key: String,
}

/// The read connections of a bucket.
struct Readers {
    slots: Vec<OnceLock<Reader>>,
    /// Set when the bucket closes: no more readers are opened.
    closed: AtomicBool,
}

/// One read connection pair: the library's and one for the server's table.
struct Reader {
    db: Mutex<Connection>,
    container: Container,
}

/// The connections one read uses: a reader's, or the bucket's own.
pub struct View<'a> {
    pub container: &'a Container,
    db: &'a Mutex<Connection>,
}

impl View<'_> {
    /// Runs `f` on the connection for the server's table.
    pub fn sql<T>(&self, f: impl FnOnce(&Connection) -> T) -> T {
        f(&self.db.lock().unwrap_or_else(PoisonError::into_inner))
    }
}

impl Drop for Bucket {
    fn drop(&mut self) {
        self.readers.closed.store(true, Ordering::Relaxed);
    }
}

/// Opens the readers of the container at `path` one after the other.
fn open_readers(path: PathBuf, readers: Arc<Readers>, options: OpenOptions, password: Option<String>) {
    for slot in &readers.slots {
        if readers.closed.load(Ordering::Relaxed) {
            return;
        }
        let Ok(container) = Container::open(&path, options.clone()) else { return };
        if let Some(p) = &password
            && container.encryption().unlock(p).is_err()
        {
            return;
        }
        let Ok(mut db) = container.open_app_connection() else { return };
        if tune(&mut db).is_err() {
            return;
        }
        let _ = slot.set(Reader { container, db: Mutex::new(db) });
    }
}

/// How long to sleep before try `count` (from 0) of one wait: 20 µs,
/// doubling to 1 ms.
fn busy_step(count: i32) -> Duration {
    Duration::from_micros((20u64 << count.clamp(0, 6)).min(1000))
}

/// Settings of the server's own connections, as the library's connection
/// has them: plans that do not depend on the values bound (QPSG), so that
/// cached statements are not compiled again for every new value; and waits
/// of up to 5 s for another connection's lock, in short steps: SQLite's
/// handler sleeps 1 to 100 ms at a time, so writes that collide waited
/// milliseconds for locks held for microseconds.
pub fn tune(conn: &mut Connection) -> amqhora::rusqlite::Result<()> {
    conn.set_db_config(amqhora::rusqlite::config::DbConfig::SQLITE_DBCONFIG_ENABLE_QPSG, true)?;
    let limit = Duration::from_secs(5);
    let mut since = Instant::now();
    conn.busy_handler(Some(move |count: i32| {
        if count == 0 {
            since = Instant::now();
        } else if since.elapsed() >= limit {
            return false;
        }
        std::thread::sleep(busy_step(count));
        true
    }))
}

impl Drop for KeyGuard<'_> {
    fn drop(&mut self) {
        let mut keys = self.bucket.keys.lock().unwrap_or_else(PoisonError::into_inner);
        keys.remove(&self.key);
        self.bucket.freed.notify_all();
    }
}

impl Bucket {
    /// The options of a new file or folder: a sealed name in an encrypted
    /// bucket.
    pub fn node_options(&self) -> amqhora::NodeOptions {
        amqhora::NodeOptions::new().sealed_name(self.sealed)
    }

    /// The options of a new file: its name sealed as
    /// [`Bucket::node_options`] seals a folder's.
    pub fn file_options(&self) -> amqhora::FileOptions<'static> {
        amqhora::FileOptions::new().sealed_name(self.sealed)
    }

    /// The options of a new version: sealed content in an encrypted
    /// bucket; otherwise sealed like the file's current version, which
    /// without the password fails with `LOCKED`, or plain if the bucket
    /// allows it.
    pub fn version_options(&self) -> amqhora::VersionOptions<'static> {
        let sealing = match (self.sealed, self.allow_plain) {
            (true, _) => amqhora::Sealing::Sealed,
            (false, true) => amqhora::Sealing::Plain,
            (false, false) => amqhora::Sealing::LikeCurrent,
        };
        amqhora::VersionOptions::new().sealing(sealing)
    }

    /// Waits until no other write holds `key`, then holds it. A key that
    /// names a folder (`dir/`) is the same as `dir`.
    pub fn lock_key(&self, key: &str) -> KeyGuard<'_> {
        let key = key.trim_end_matches('/').to_string();
        let mut keys = self.keys.lock().unwrap_or_else(PoisonError::into_inner);
        while keys.contains(&key) {
            keys = self.freed.wait(keys).unwrap_or_else(PoisonError::into_inner);
        }
        keys.insert(key.clone());
        KeyGuard { bucket: self, key }
    }

    /// [`Bucket::lock_key`] for two keys at once, in byte order, so that two
    /// writes that each need both cannot wait for each other; one guard if
    /// they are the same key.
    pub fn lock_keys(&self, a: &str, b: &str) -> (KeyGuard<'_>, Option<KeyGuard<'_>>) {
        let (a, b) = (a.trim_end_matches('/'), b.trim_end_matches('/'));
        if a == b {
            return (self.lock_key(a), None);
        }
        let (first, second) = if a < b { (a, b) } else { (b, a) };
        let held = self.lock_key(first);
        (held, Some(self.lock_key(second)))
    }

    /// The connections for a read: the next reader that is open, round
    /// robin, else the bucket's own. A read sees every write committed
    /// before it began, whichever connection made it.
    pub fn reader(&self) -> View<'_> {
        let slots = &self.readers.slots;
        if !slots.is_empty() {
            let i = self.next.fetch_add(1, Ordering::Relaxed) % slots.len();
            if let Some(r) = slots[i].get() {
                return View { container: &r.container, db: &r.db };
            }
        }
        View { container: &self.container, db: &self.db }
    }
}

/// The server's own table: the ETag of each version, as S3 clients expect
/// it (the MD5 of the content, or that of a multipart upload).
const OBJECTS_TABLE: &str = "CREATE TABLE IF NOT EXISTS x_amqhorad_objects (
  version_id BLOB PRIMARY KEY REFERENCES versions(id) ON DELETE CASCADE, -- the version
  etag       TEXT NOT NULL                                                -- without quotes, e.g. the MD5 in hex
) STRICT";

const HEADERS_TABLE: &str = "CREATE TABLE IF NOT EXISTS x_amqhorad_headers (
  version_id          BLOB PRIMARY KEY REFERENCES versions(id) ON DELETE CASCADE, -- the version
  cache_control       TEXT,  -- Cache-Control as the client gave it
  content_disposition TEXT,  -- Content-Disposition, e.g. attachment; filename=\"a.pdf\"
  content_encoding    TEXT,  -- Content-Encoding, e.g. gzip
  content_language    TEXT,  -- Content-Language, e.g. de-CH
  expires             TEXT,  -- Expires, an HTTP date
  metadata            TEXT CHECK (metadata IS NULL OR json_valid(metadata))  -- x-amz-meta-*: a JSON object of text, keys without the prefix
) STRICT";

const HEADERS_PURPOSE: &str = "The HTTP headers and S3 user metadata (x-amz-meta-*) that a client gave with each \
                               version amqhorad wrote; a GET returns them. A version without a row has none.";

const OBJECTS_PURPOSE: &str = "The S3 ETag of each version that amqhorad wrote: the MD5 of the content in hex, or for \
                               a multipart upload the MD5 of the parts' MD5s, a dash and their number. A version \
                               without a row gets an ETag from its content hash.";

/// The containers of the data folder.
pub struct Store {
    dir: PathBuf,
    /// Whether each container is in WAL mode while it is open.
    wal: bool,
    /// How many read connections each bucket opens.
    readers: usize,
    /// Whether commits reach the disk itself on macOS ([`OpenOptions::full_sync`]).
    full_sync: bool,
    /// Whether buckets without a password write plain over sealed content.
    allow_plain: bool,
    /// The passwords of encrypted buckets, by name.
    passwords: HashMap<String, String>,
    /// How many blocking tasks SQL may run on a bucket at once.
    sql_tasks: usize,
    open: Mutex<HashMap<String, Arc<Bucket>>>,
    /// Held while a container file becomes a bucket.
    adopting: Mutex<()>,
    /// The buckets being deleted: they no longer open.
    deleting: Mutex<HashSet<String>>,
}

impl Store {
    /// The store of `dir`; with `wal`, containers are in WAL mode while
    /// they are open, so that readers and the one writer do not wait for
    /// each other. Closing a container switches it back (R6).
    pub fn new(dir: impl Into<PathBuf>, wal: bool) -> io::Result<Store> {
        let dir = dir.into();
        std::fs::create_dir_all(&dir)?;
        Ok(Store {
            dir,
            wal,
            readers: 0,
            full_sync: false,
            allow_plain: false,
            passwords: HashMap::new(),
            sql_tasks: 8,
            open: Mutex::new(HashMap::new()),
            adopting: Mutex::new(()),
            deleting: Mutex::new(HashSet::new()),
        })
    }

    /// Each bucket opens `n` more connections for reads.
    pub fn readers(mut self, n: usize) -> Store {
        self.readers = n;
        self
    }

    /// Every connection makes commits reach the disk itself on macOS
    /// ([`OpenOptions::full_sync`]).
    pub fn full_sync(mut self, on: bool) -> Store {
        self.full_sync = on;
        self
    }

    /// A bucket without a password writes a new version over sealed content
    /// plain, with a warning in the log, instead of refusing it with
    /// `LOCKED`: the server cannot seal without the password.
    pub fn allow_plain(mut self, on: bool) -> Store {
        self.allow_plain = on;
        self
    }

    /// SQL runs at most `n` blocking tasks on a bucket at once.
    pub fn sql_tasks(mut self, n: usize) -> Store {
        self.sql_tasks = n.max(1);
        self
    }

    /// The passwords of encrypted buckets, by name: such a bucket is
    /// unlocked when it opens, and is made encrypted when it is created, or
    /// when it opens without a password yet.
    pub fn passwords(mut self, passwords: HashMap<String, String>) -> Store {
        self.passwords = passwords;
        self
    }

    /// Unlocks the container of bucket `name` with its password, if it has
    /// one, adding the password first to a container that has none; whether
    /// it is unlocked.
    fn unlock(&self, name: &str, container: &Container) -> Result<bool, StoreError> {
        let Some(password) = self.passwords.get(name) else { return Ok(false) };
        let unlocked = if container.encryption().keys()?.is_empty() {
            container.encryption().add_password(password, "amqhorad").map(|_| ())
        } else {
            container.encryption().unlock(password)
        };
        if let Err(e) = &unlocked {
            tracing::error!(bucket = name, error = %e, "the bucket's password does not unlock it");
        }
        unlocked?;
        Ok(true)
    }

    fn options(&self) -> OpenOptions {
        OpenOptions::new().full_sync(self.full_sync)
    }

    /// The file a new bucket `name` gets.
    fn path(&self, name: &str) -> PathBuf {
        self.dir.join(format!("{name}.{EXTENSION}"))
    }

    /// The container files by bucket name. The name is the file's in lower
    /// case, so that `Reports.amqhora` is the bucket `reports`. Of several
    /// files with one bucket name, the one spelled like the bucket comes
    /// first, then the others in the order of their names.
    fn files(&self) -> BTreeMap<String, Vec<PathBuf>> {
        let mut files: BTreeMap<String, Vec<PathBuf>> = BTreeMap::new();
        for entry in std::fs::read_dir(&self.dir).into_iter().flatten().flatten() {
            let path = entry.path();
            if path.extension().is_none_or(|e| e != EXTENSION) || !path.is_file() {
                continue;
            }
            let Some(name) = path.file_stem().and_then(|n| n.to_str()).map(str::to_ascii_lowercase) else { continue };
            if valid_bucket_name(&name) {
                files.entry(name).or_default().push(path);
            }
        }
        for (name, paths) in &mut files {
            let exact = self.path(name);
            paths.sort_by_cached_key(|p| (*p != exact, p.clone()));
        }
        files
    }

    /// Whether a file has the bucket name `name`, in whatever case, or
    /// something else is in the place of a new one.
    fn taken(&self, name: &str) -> bool {
        self.path(name).exists() || self.files().contains_key(name)
    }

    /// The buckets, sorted by name: every `<name>.amqhora` whose name in
    /// lower case is a valid bucket name, and that opens as a container.
    pub fn list(&self) -> Vec<Arc<Bucket>> {
        self.files().into_keys().filter_map(|n| self.get(&n).ok()).collect()
    }

    /// The bucket `name` if it is open; never waits for a file.
    pub fn get_open(&self, name: &str) -> Option<Arc<Bucket>> {
        self.open.lock().unwrap_or_else(PoisonError::into_inner).get(name).cloned()
    }

    /// The open bucket `name`, opened now if it is not yet.
    pub fn get(&self, name: &str) -> Result<Arc<Bucket>, StoreError> {
        if !valid_bucket_name(name) {
            return Err(StoreError::NoSuchBucket);
        }
        let mut open = self.open.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(b) = open.get(name) {
            return Ok(b.clone());
        }
        if self.deleting.lock().unwrap_or_else(PoisonError::into_inner).contains(name) {
            return Err(StoreError::NoSuchBucket);
        }
        let mut paths = self.files().remove(name).unwrap_or_default().into_iter();
        let path = paths.next().ok_or(StoreError::NoSuchBucket)?;
        for other in paths {
            let (file, other) = (path.display(), other.display());
            tracing::warn!(bucket = name, %file, %other, "two files have the same bucket name; the other is not served");
        }
        let container = Container::open(&path, self.options()).map_err(|_| StoreError::NoSuchBucket)?;
        let sealed = self.unlock(name, &container)?;
        let bucket = Arc::new(prepare(name, container, &path, self, sealed)?);
        open.insert(name.to_string(), bucket.clone());
        Ok(bucket)
    }

    /// Creates the bucket `name`.
    pub fn create(&self, name: &str) -> Result<Arc<Bucket>, StoreError> {
        if !valid_bucket_name(name) {
            return Err(StoreError::InvalidName);
        }
        let mut open = self.open.lock().unwrap_or_else(PoisonError::into_inner);
        let path = self.path(name);
        let deleting = self.deleting.lock().unwrap_or_else(PoisonError::into_inner).contains(name);
        if open.contains_key(name) || self.taken(name) || deleting {
            return Err(StoreError::Exists);
        }
        let container = Container::create(&path, CreateOptions::from(self.options()).created_by(creator()))?;
        let sealed = match self.unlock(name, &container) {
            Ok(sealed) => sealed,
            Err(e) => {
                drop(container);
                let _ = std::fs::remove_file(&path);
                return Err(e);
            }
        };
        let bucket = Arc::new(prepare(name, container, &path, self, sealed)?);
        open.insert(name.to_string(), bucket.clone());
        Ok(bucket)
    }

    /// Makes the container file `from`, which nothing has open, the bucket
    /// `name`; `Exists` too if another bucket has the container ID `id`,
    /// since copies of one container find their bucket by it.
    pub fn adopt(&self, name: &str, from: &Path, id: amqhora::Id) -> Result<Arc<Bucket>, StoreError> {
        if !valid_bucket_name(name) {
            return Err(StoreError::InvalidName);
        }
        let _adopting = self.adopting.lock().unwrap_or_else(PoisonError::into_inner);
        if self.list().iter().any(|b| b.container.info().container_id == id) {
            return Err(StoreError::Exists);
        }
        let path = self.path(name);
        {
            let open = self.open.lock().unwrap_or_else(PoisonError::into_inner);
            let deleting = self.deleting.lock().unwrap_or_else(PoisonError::into_inner).contains(name);
            if open.contains_key(name) || self.taken(name) || deleting {
                return Err(StoreError::Exists);
            }
            // on the disk before it gets its name: the pack was written
            // without waiting for that
            std::fs::File::options().write(true).open(from)?.sync_all()?;
            std::fs::rename(from, &path)?;
        }
        self.get(name).inspect_err(|_| {
            let _ = std::fs::remove_file(&path);
        })
    }

    /// Closes every open bucket when the server stops, waiting up to `wait`
    /// for each one's requests to end; the last connection to close takes the
    /// file out of WAL mode (R6).
    pub fn close_all(&self, wait: Duration) {
        let open: Vec<(String, Arc<Bucket>)> =
            self.open.lock().unwrap_or_else(PoisonError::into_inner).drain().collect();
        for (name, bucket) in open {
            if !close(bucket, wait) {
                tracing::warn!(bucket = name, "a request still had the bucket open when the server stopped");
            }
        }
    }

    /// Deletes the bucket `name` and its file, the trash with it; only if
    /// it holds nothing outside the trash. Requests still at work on the
    /// bucket get a few seconds to end, so that its connections close and
    /// take the file out of WAL mode; then the file goes, and with it the
    /// `-wal`, `-shm` and `-journal` files that any connection left.
    pub fn delete(&self, name: &str) -> Result<(), StoreError> {
        let bucket = self.get(name)?;
        if !bucket.container.children(amqhora::Id::ROOT)?.is_empty() {
            return Err(StoreError::NotEmpty);
        }
        {
            let mut open = self.open.lock().unwrap_or_else(PoisonError::into_inner);
            open.remove(name);
            self.deleting.lock().unwrap_or_else(PoisonError::into_inner).insert(name.to_string());
        }
        let path = bucket.path.clone();
        let closed = close(bucket, Duration::from_secs(5));
        let removed = std::fs::remove_file(&path);
        for suffix in ["-wal", "-shm", "-journal"] {
            let mut side = path.clone().into_os_string();
            side.push(suffix);
            let _ = std::fs::remove_file(side);
        }
        self.deleting.lock().unwrap_or_else(PoisonError::into_inner).remove(name);
        if !closed {
            tracing::warn!(bucket = name, "a request still had the deleted bucket open");
        }
        Ok(removed?)
    }
}

/// Drops `bucket` once no request holds it any more, and the thread that
/// opens its readers is done, waiting at most `wait`; whether it closed.
fn close(bucket: Arc<Bucket>, wait: Duration) -> bool {
    let started = Instant::now();
    bucket.readers.closed.store(true, Ordering::Relaxed);
    while Arc::strong_count(&bucket.readers) > 1 {
        if started.elapsed() >= wait {
            return false;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    let mut bucket = bucket;
    loop {
        match Arc::try_unwrap(bucket) {
            Ok(b) => {
                drop(b);
                return true;
            }
            Err(b) if started.elapsed() < wait => {
                bucket = b;
                std::thread::sleep(Duration::from_millis(5));
            }
            Err(_) => return false,
        }
    }
}

/// What the containers the server creates name as their creator.
pub fn creator() -> String {
    format!("amqhorad {}", env!("CARGO_PKG_VERSION"))
}

/// Opens the server's own connection on the container and makes its table.
fn prepare(name: &str, container: Container, path: &Path, store: &Store, sealed: bool) -> Result<Bucket, StoreError> {
    let (spool, wal, readers, options) = (store.dir.clone(), store.wal, store.readers, store.options());
    let password = store.passwords.get(name).filter(|_| sealed).cloned();
    let mut db = container.open_app_connection_with(amqhora::AppConnectionOptions::new().wal(wal))?;
    tune(&mut db).map_err(|e| StoreError::Library(amqhora::Error::Internal(e.to_string())))?;
    db.execute_batch(OBJECTS_TABLE).map_err(|e| StoreError::Library(amqhora::Error::Internal(e.to_string())))?;
    if container.extensions().get("x_amqhorad_objects")?.is_none() {
        container.extensions().register("x_amqhorad_objects", OBJECTS_PURPOSE, &creator())?;
    }
    db.execute_batch(HEADERS_TABLE).map_err(|e| StoreError::Library(amqhora::Error::Internal(e.to_string())))?;
    if container.extensions().get("x_amqhorad_headers")?.is_none() {
        container.extensions().register("x_amqhorad_headers", HEADERS_PURPOSE, &creator())?;
    }
    let readers = Arc::new(Readers { slots: (0..readers).map(|_| OnceLock::new()).collect(), closed: false.into() });
    if !readers.slots.is_empty() {
        let (path, readers) = (path.to_path_buf(), readers.clone());
        std::thread::spawn(move || open_readers(path, readers, options, password));
    }
    Ok(Bucket {
        name: name.to_string(),
        path: path.to_path_buf(),
        sync: crate::sync::Watch::default(),
        container,
        db: Mutex::new(db),
        readers,
        next: AtomicUsize::new(0),
        keys: Mutex::new(HashSet::new()),
        freed: Condvar::new(),
        sql_pool: Mutex::new(Vec::new()),
        sql_gate: Arc::default(),
        sql_group: Default::default(),
        sql_tasks: Arc::new(tokio::sync::Semaphore::new(store.sql_tasks)),
        spool,
        sealed,
        allow_plain: store.allow_plain,
    })
}

/// S3's rules: 3 to 63 characters of lowercase letters, digits, dots and
/// hyphens, beginning and ending with a letter or digit, no two dots in a
/// row, and not an IP address. `dav`, `sql`, `sync` and `artefacts` are
/// prefixes of WebDAV, SQL, sync and the artefacts endpoint, so no names.
pub fn valid_bucket_name(name: &str) -> bool {
    let b = name.as_bytes();
    let allowed = |c: &u8| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'.' || *c == b'-';
    let edge = |c: u8| c.is_ascii_lowercase() || c.is_ascii_digit();
    (3..=63).contains(&b.len())
        && b.iter().all(allowed)
        && edge(b[0])
        && edge(b[b.len() - 1])
        && !name.contains("..")
        && name.parse::<std::net::Ipv4Addr>().is_err()
        && name != "dav"
        && name != "sql"
        && name != "artefacts"
        && name != "sync"
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bucket_names() {
        for good in ["abc", "my-bucket", "docs.2026", "a1b", &"x".repeat(63)] {
            assert!(valid_bucket_name(good), "{good}");
        }
        for bad in [
            "ab",
            "",
            "Abc",
            "a_b",
            "-ab",
            "ab-",
            ".ab",
            "ab.",
            "a..b",
            "10.0.0.1",
            &"x".repeat(64),
            "äbc",
            "dav",
            "sql",
            "artefacts",
            "sync",
        ] {
            assert!(!valid_bucket_name(bad), "{bad}");
        }
    }

    #[test]
    fn create_get_delete() {
        let dir = tempfile::tempdir().unwrap();
        let s = Store::new(dir.path(), false).unwrap();
        assert!(matches!(s.get("nope"), Err(StoreError::NoSuchBucket)));
        assert!(matches!(s.create("No"), Err(StoreError::InvalidName)));
        let b = s.create("box").unwrap();
        assert!(matches!(s.create("box"), Err(StoreError::Exists)));
        let f = b.container.create_file(amqhora::Id::ROOT, "a.txt", amqhora::FileOptions::new()).unwrap();
        assert!(matches!(s.delete("box"), Err(StoreError::NotEmpty)));
        b.container.trash().delete(f).unwrap();
        drop(b);
        s.delete("box").unwrap();
        assert!(s.list().is_empty());
    }

    // The case of a file's name does not matter: it is the bucket of that
    // name in lower case, for every operation, and keeps its own name.
    #[test]
    fn files_in_any_case() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("My-Reports.amqhora");
        drop(Container::create(&file, CreateOptions::new()).unwrap());
        drop(Container::create(dir.path().join("No Bucket.amqhora"), CreateOptions::new()).unwrap());
        let s = Store::new(dir.path(), true).unwrap().readers(1);
        let names = |s: &Store| s.list().iter().map(|b| b.name.clone()).collect::<Vec<_>>();
        assert_eq!(names(&s), ["my-reports"]);
        assert_eq!(s.get("my-reports").unwrap().path, file);
        assert!(matches!(s.get("My-Reports"), Err(StoreError::NoSuchBucket)));
        assert!(matches!(s.create("my-reports"), Err(StoreError::Exists)));
        // also before anything opened it
        let fresh = Store::new(dir.path(), true).unwrap();
        assert!(matches!(fresh.create("my-reports"), Err(StoreError::Exists)));
        drop(fresh);
        s.delete("my-reports").unwrap();
        assert!(!file.exists());
        assert!(names(&s).is_empty());
        let left: Vec<_> = std::fs::read_dir(dir.path()).unwrap().map(|e| e.unwrap().file_name()).collect();
        assert_eq!(left, ["No Bucket.amqhora"]);
    }

    // Of two files with one bucket name, the one spelled like the bucket is
    // served, whichever came first. Only where names differ by case.
    #[test]
    fn the_exact_name_wins() {
        let dir = tempfile::tempdir().unwrap();
        let make = |n: &str| Container::create(dir.path().join(n), CreateOptions::new()).map(|c| c.info().container_id);
        make("BOX.amqhora").unwrap();
        if dir.path().join("box.amqhora").exists() {
            return;
        }
        make("Box.amqhora").unwrap();
        let exact = make("box.amqhora").unwrap();
        let s = Store::new(dir.path(), false).unwrap();
        assert_eq!(s.list().len(), 1);
        assert_eq!(s.get("box").unwrap().container.info().container_id, exact);
    }

    fn opened(b: &Bucket) -> usize {
        b.readers.slots.iter().filter(|r| r.get().is_some()).count()
    }

    fn wait_for_readers(b: &Bucket) {
        let started = Instant::now();
        while opened(b) < b.readers.slots.len() {
            assert!(started.elapsed() < Duration::from_secs(10), "readers not opened");
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    // Reads go round the readers once they are open, and see every write
    // the bucket's own connection committed before; until then they use
    // the bucket's own connection.
    #[test]
    fn readers_see_every_write() {
        let dir = tempfile::tempdir().unwrap();
        let s = Store::new(dir.path(), true).unwrap().readers(3);
        let b = s.create("box").unwrap();
        wait_for_readers(&b);
        let mut used = HashSet::new();
        for n in 0..9 {
            let f = b.container.create_file(amqhora::Id::ROOT, &format!("f{n}"), amqhora::FileOptions::new()).unwrap();
            let view = b.reader();
            used.insert(view.container as *const Container);
            assert_eq!(view.container.node(f).unwrap().id, f);
            let tables: i64 = view
                .sql(|db| {
                    db.query_row("SELECT count(*) FROM sqlite_schema WHERE name = 'x_amqhorad_objects'", [], |r| {
                        r.get(0)
                    })
                })
                .unwrap();
            assert_eq!(tables, 1);
        }
        assert_eq!(used.len(), 3);
        assert!(!used.contains(&(&b.container as *const Container)));
        // none asked for: the bucket's own
        let s = Store::new(dir.path().join("other"), false).unwrap();
        let b = s.create("box").unwrap();
        assert!(std::ptr::eq(b.reader().container, &b.container));
    }

    // When the last connection closes, the file is back in DELETE mode
    // (R6), readers included; a bucket that closes while its readers are
    // still opening stops opening more.
    #[test]
    fn closing_leaves_wal() {
        let dir = tempfile::tempdir().unwrap();
        let s = Store::new(dir.path(), true).unwrap().readers(2);
        let b = s.create("box").unwrap();
        wait_for_readers(&b);
        let path = dir.path().join("box.amqhora");
        let mode = |p: &Path| -> String {
            Connection::open(p).unwrap().query_row("PRAGMA journal_mode", [], |r| r.get(0)).unwrap()
        };
        assert_eq!(mode(&path), "wal");
        drop(b);
        drop(s);
        assert_eq!(mode(&path), "delete");
        // closed at once
        let s = Store::new(dir.path(), true).unwrap().readers(64);
        let b = s.get("box").unwrap();
        let readers = b.readers.clone();
        drop(b);
        drop(s);
        let started = Instant::now();
        while Arc::strong_count(&readers) > 1 {
            assert!(started.elapsed() < Duration::from_secs(10), "readers still opening");
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(readers.slots.iter().filter(|r| r.get().is_some()).count() < 64);
        drop(readers);
        assert_eq!(mode(&path), "delete");
    }

    // The bucket's connection waits in short steps for another connection's
    // write lock and fails after 5 s.
    #[test]
    fn short_waits_for_locks() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("w.db");
        let other = Connection::open(&path).unwrap();
        other.busy_timeout(Duration::from_secs(1)).unwrap();
        other.execute_batch("PRAGMA journal_mode = WAL; CREATE TABLE t (x); BEGIN IMMEDIATE").unwrap();
        let mut conn = Connection::open(&path).unwrap();
        tune(&mut conn).unwrap();
        let (go, wait) = std::sync::mpsc::channel::<()>();
        let holder = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(30));
            other.execute_batch("COMMIT").unwrap();
            let released = Instant::now();
            wait.recv().unwrap();
            other.execute_batch("BEGIN IMMEDIATE").unwrap();
            let _ = wait.recv(); // held until the other side gave up
            released
        });
        conn.execute("INSERT INTO t VALUES (1)", []).unwrap();
        let written = Instant::now();
        go.send(()).unwrap();
        std::thread::sleep(Duration::from_millis(50));
        let started = Instant::now();
        assert!(conn.execute("INSERT INTO t VALUES (2)", []).is_err());
        assert!(started.elapsed() >= Duration::from_secs(5));
        drop(go);
        let released = holder.join().unwrap();
        assert!(written >= released);
        let steps: Vec<u128> = (0..10).map(|n| busy_step(n).as_micros()).collect();
        assert_eq!(steps, [20, 40, 80, 160, 320, 640, 1000, 1000, 1000, 1000]);
    }
}
