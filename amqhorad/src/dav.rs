//! The WebDAV personality, under `/dav/`: `/dav/` lists the buckets,
//! `/dav/<bucket>/` is the root folder of the bucket's container. A PUT
//! writes a new version; a DELETE moves to the trash. Dead properties
//! (PROPPATCH) are node properties ([`crate::deadprops`]).

use std::io::{self, Read, SeekFrom};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use amqhora::{Id, Kind, Node};
use bytes::{Buf, Bytes};
use dav_server::davpath::DavPath;
use dav_server::fs::{
    DavDirEntry, DavFile, DavFileSystem, DavMetaData, DavProp, FsError, FsFuture, FsResult, FsStream, OpenOptions,
    ReadDirMeta,
};
use futures::future::BoxFuture;
use futures::{FutureExt, StreamExt};
use http::StatusCode;

use crate::access::Who;
use crate::conditions::{Conditions, Tag};
use crate::copies::{self, Replace};
use crate::deadprops;
use crate::locks;
use crate::objects::{self, Headers, ObjectError, Parents, Spooled};
use crate::store::{Bucket, KeyGuard, Store, StoreError};
use crate::streams;

/// The containers of a store as one file system.
#[derive(Clone)]
pub struct AmqhoraFs {
    pub(crate) store: Arc<Store>,
    /// Who makes the request: it sees only the buckets it may use.
    pub(crate) who: Who,
    /// What dav-server does not hand over of the request.
    pub(crate) request: Arc<Request>,
}

/// What the file system needs of a request that dav-server does not pass
/// on to it.
#[derive(Debug, Default)]
pub struct Request {
    /// A COPY's source and destination.
    pub copying: Option<Copying>,
    /// A PUT's `Content-Type`.
    pub content_type: Option<String>,
    /// A PUT's `If-Match` and `If-None-Match`: dav-server checks them before
    /// the upload, and the write checks them again with the key held, so
    /// that a write between the two cannot slip through.
    pub conditions: Conditions,
    /// Set when that second check fails: the answer is 412.
    pub precondition_failed: AtomicBool,
    /// Set when a COPY or MOVE would read sealed content or a sealed name
    /// without the bucket's password: the answer is 403 for the whole
    /// request, not a multistatus that names the destination.
    pub sealed: AtomicBool,
}

impl Request {
    /// `e` as WebDAV reports it, noting a refusal of what is sealed.
    fn copy_error(&self, e: ObjectError) -> FsError {
        if matches!(e, ObjectError::Sealed(_)) {
            self.sealed.store(true, Ordering::Relaxed);
        }
        e.into()
    }
}

/// A COPY: dav-server makes each folder and copies each file itself; the
/// server copies a folder whole when dav-server makes it, with what
/// dav-server does not carry (properties, flags, the server's rows), and
/// takes the calls for what lies inside as done.
#[derive(Debug)]
pub struct Copying {
    pub from: DavPath,
    pub to: DavPath,
    /// Whether the copy goes deep (`Depth: infinity`, the default).
    pub deep: bool,
    /// The destinations copied whole so far, trimmed of slashes.
    done: Mutex<Vec<Vec<u8>>>,
}

/// `p` without slashes at either end.
fn trim(p: &[u8]) -> Vec<u8> {
    let start = p.iter().position(|&c| c != b'/').unwrap_or(p.len());
    let end = p.iter().rposition(|&c| c != b'/').map_or(start, |i| i + 1);
    p[start..end.max(start)].to_vec()
}

/// Whether `path` is `top` or below it; both trimmed.
fn under(path: &[u8], top: &[u8]) -> bool {
    path.strip_prefix(top).is_some_and(|rest| rest.is_empty() || rest[0] == b'/')
}

impl Copying {
    pub fn new(from: DavPath, to: DavPath, deep: bool) -> Copying {
        Copying { from, to, deep, done: Mutex::new(Vec::new()) }
    }

    /// Whether `path` lies in a destination copied whole.
    fn covered(&self, path: &DavPath) -> bool {
        let path = trim(path.as_bytes());
        self.done.lock().unwrap_or_else(|e| e.into_inner()).iter().any(|d| under(&path, d))
    }

    fn mark_done(&self, path: &DavPath) {
        self.done.lock().unwrap_or_else(|e| e.into_inner()).push(trim(path.as_bytes()));
    }
}

/// Where a path leads.
enum Place {
    /// `/`: the buckets.
    Top,
    /// The root folder of a bucket, or a path in it.
    In(Arc<Bucket>, String),
}

/// Runs blocking library calls off the async runtime.
async fn blocking<T: Send + 'static>(f: impl FnOnce() -> FsResult<T> + Send + 'static) -> FsResult<T> {
    tokio::task::spawn_blocking(f).await.map_err(|_| FsError::GeneralFailure)?
}

fn time(ms: i64) -> SystemTime {
    UNIX_EPOCH + Duration::from_millis(ms.max(0) as u64)
}

impl From<ObjectError> for FsError {
    fn from(e: ObjectError) -> FsError {
        match e {
            ObjectError::NoSuchKey | ObjectError::NoSuchVersion => FsError::NotFound,
            ObjectError::InvalidKey(_) | ObjectError::MarkerWithContent => FsError::Forbidden,
            ObjectError::Conflict(_) => FsError::Exists,
            ObjectError::PreconditionFailed => FsError::Exists,
            ObjectError::Library(e) => library_error(&e),
            ObjectError::Io(e) => io_error(&e),
            // WebDAV sends no headers to keep
            ObjectError::HeadersInSealedBucket => FsError::Forbidden,
            ObjectError::Sealed(_) => FsError::Forbidden,
            ObjectError::TooDeep => code_error(Some(amqhora::Code::NestedTooDeep)),
        }
    }
}

/// An I/O error of the server: 507 for a full disk, else 500.
fn io_error(e: &io::Error) -> FsError {
    if e.kind() == io::ErrorKind::StorageFull { FsError::InsufficientStorage } else { FsError::GeneralFailure }
}

impl From<StoreError> for FsError {
    fn from(e: StoreError) -> FsError {
        match e {
            StoreError::InvalidName => FsError::Forbidden,
            StoreError::NoSuchBucket => FsError::NotFound,
            StoreError::Exists => FsError::Exists,
            StoreError::NotEmpty => FsError::Forbidden,
            StoreError::Library(e) => library_error(&e),
            StoreError::Io(e) => io_error(&e),
        }
    }
}

fn library_error(e: &amqhora::Error) -> FsError {
    if let amqhora::Error::Io(io) = e {
        return io_error(io);
    }
    code_error(e.code())
}

/// A broken rule of the format with `code` as WebDAV reports it; `None`
/// for an error of the library that is not one. `Exists` is 409 for the
/// destination of PUT, MKCOL, COPY and MOVE (dav-server's mapping).
fn code_error(code: Option<amqhora::Code>) -> FsError {
    use amqhora::Code;
    match code {
        // a path through a file leads nowhere
        Some(Code::NotFound | Code::NotAFolder) => FsError::NotFound,
        Some(Code::NameTaken) => FsError::Exists,
        // a path deeper than the format allows: a name it refuses
        Some(Code::InvalidName | Code::NestedTooDeep) => FsError::Forbidden,
        Some(Code::NotWritable | Code::NotDeletable | Code::Locked) => FsError::Forbidden,
        Some(Code::Cycle) => FsError::Forbidden,
        // another request changed the node meanwhile: a conflict
        Some(Code::InTrash | Code::IsHead) => FsError::Exists,
        _ => FsError::GeneralFailure,
    }
}

impl AmqhoraFs {
    /// The place of `path`; a path that is not UTF-8 leads nowhere.
    fn place(&self, path: &DavPath) -> FsResult<Place> {
        self.place_of(path.as_bytes())
    }

    fn place_of(&self, path: &[u8]) -> FsResult<Place> {
        let text = std::str::from_utf8(path).map_err(|_| FsError::NotFound)?;
        let text = text.trim_matches('/');
        if text.is_empty() {
            return Ok(Place::Top);
        }
        let (bucket, rest) = text.split_once('/').unwrap_or((text, ""));
        if !self.who.may_use(bucket) {
            return Err(FsError::NotFound);
        }
        let bucket = self.store.get(bucket)?;
        Ok(Place::In(bucket, rest.to_string()))
    }

    /// The longest a lock on `path` may last: the maximum of its bucket
    /// ([`locks::max_lock`]). A lock on the root, which would cover every
    /// bucket, is refused (`Forbidden`), and so is one outside a bucket the
    /// account may use (`NotFound`, as for every other request).
    pub async fn lock_max(&self, path: &DavPath) -> FsResult<Duration> {
        let Place::In(bucket, _) = self.place(path)? else { return Err(FsError::Forbidden) };
        blocking(move || Ok(locks::bucket_max(&bucket))).await
    }

    /// The source of `path` if it is the destination of the COPY being
    /// made, or lies under it: the folder it copies.
    fn copy_source(&self, path: &DavPath) -> Option<(Arc<Bucket>, String)> {
        let Copying { from, to, .. } = self.request.copying.as_ref()?;
        let (path, to) = (trim(path.as_bytes()), trim(to.as_bytes()));
        let rest = path.strip_prefix(to.as_slice())?;
        if !rest.is_empty() && rest[0] != b'/' {
            return None;
        }
        let source = [trim(from.as_bytes()).as_slice(), rest].concat();
        match self.place_of(&source).ok()? {
            Place::In(b, key) => Some((b, key)),
            Place::Top => None,
        }
    }

    /// The bucket name of a path that names a bucket itself, if it does.
    fn bucket_name(path: &DavPath) -> Option<String> {
        let text = std::str::from_utf8(path.as_bytes()).ok()?.trim_matches('/');
        (!text.is_empty() && !text.contains('/')).then(|| text.to_string())
    }
}

/// Holds `ak` of `a` and `bk` of `b`, in the order of bucket name and key,
/// so that two requests that each need both cannot wait for each other.
fn hold_both<'a>(a: &'a Bucket, ak: &str, b: &'a Bucket, bk: &str) -> (KeyGuard<'a>, Option<KeyGuard<'a>>) {
    if std::ptr::eq(a, b) {
        return a.lock_keys(ak, bk);
    }
    if (a.name.as_str(), ak) < (b.name.as_str(), bk) {
        let first = a.lock_key(ak);
        (first, Some(b.lock_key(bk)))
    } else {
        let first = b.lock_key(bk);
        (first, Some(a.lock_key(ak)))
    }
}

/// The node at `path` in a bucket ("" is its root folder).
fn node_at(b: &Bucket, path: &str) -> FsResult<Node> {
    if path.is_empty() {
        return b.reader().container.node(Id::ROOT).map_err(|e| library_error(&e));
    }
    objects::parse_key(path)?;
    b.reader().container.node_at(path).map_err(|e| library_error(&e))
}

/// What WebDAV sees of a file or folder.
#[derive(Debug, Clone)]
struct Meta {
    len: u64,
    modified: SystemTime,
    created: SystemTime,
    dir: bool,
    etag: Option<String>,
}

impl Meta {
    fn dir(modified: SystemTime) -> Meta {
        Meta { len: 0, modified, created: modified, dir: true, etag: None }
    }

    fn of(b: &Bucket, node: &Node) -> FsResult<Meta> {
        if node.kind != Kind::File {
            return Ok(Meta::dir(time(node.changed_at.max(node.updated_at))));
        }
        let info = objects::info(b, node)?;
        Ok(Meta {
            len: info.size,
            modified: time(info.modified),
            created: time(node.created_at),
            dir: false,
            etag: Some(info.etag),
        })
    }
}

impl DavMetaData for Meta {
    fn len(&self) -> u64 {
        self.len
    }
    fn modified(&self) -> FsResult<SystemTime> {
        Ok(self.modified)
    }
    fn created(&self) -> FsResult<SystemTime> {
        Ok(self.created)
    }
    fn is_dir(&self) -> bool {
        self.dir
    }
    fn is_symlink(&self) -> bool {
        false
    }
    fn etag(&self) -> Option<String> {
        self.etag.clone()
    }
}

struct Entry {
    name: String,
    meta: Meta,
}

impl DavDirEntry for Entry {
    fn name(&self) -> Vec<u8> {
        self.name.as_bytes().to_vec()
    }
    fn metadata(&self) -> FsFuture<'_, Box<dyn DavMetaData>> {
        let meta = self.meta.clone();
        async move { Ok(Box::new(meta) as Box<dyn DavMetaData>) }.boxed()
    }
}

/// An open file. Reads read the container at the position; writes go to a
/// temporary file that becomes a new version when it is flushed.
struct File {
    bucket: Arc<Bucket>,
    path: String,
    /// The file and version read; `None` for a file being made.
    read: Option<(Id, Option<Id>)>,
    meta: Meta,
    pos: u64,
    write: Option<Spool>,
    /// The chunk read last and where it starts: dav-server reads in small
    /// pieces, and each would otherwise read its whole chunk again.
    chunk: Option<(u64, Bytes)>,
    /// A read of the whole content from its start, which checks the content
    /// against its hash as it goes, as an S3 GET does.
    download: Option<Whole>,
    request: Arc<Request>,
}

/// A whole read: the download, what of its last piece is left, and where
/// that begins.
struct Whole {
    stream: streams::Download,
    pending: Bytes,
    at: u64,
}

/// The spool, whatever a panic left in its lock.
fn lock(f: &std::sync::Mutex<Spooled>) -> std::sync::MutexGuard<'_, Spooled> {
    f.lock().unwrap_or_else(|e| e.into_inner())
}

/// Reads a spool from the start, for the write that flushes it.
struct SpoolReader {
    file: Arc<std::sync::Mutex<Spooled>>,
    pos: u64,
}

impl Read for SpoolReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = lock(&self.file).read_at(self.pos, buf)?;
        self.pos += n as u64;
        Ok(n)
    }
}

struct Spool {
    /// Sealed in an encrypted bucket; shared with the blocking tasks.
    file: Arc<std::sync::Mutex<Spooled>>,
    dirty: bool,
    /// The media type the client gave; else the write chooses one.
    media_type: Option<String>,
    /// Every write goes to the end, wherever the position is.
    append: bool,
}

impl std::fmt::Debug for File {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("File").field("path", &self.path).field("pos", &self.pos).finish_non_exhaustive()
    }
}

impl File {
    async fn write_all(&mut self, data: Bytes) -> FsResult<()> {
        let Some(spool) = self.write.as_mut() else { return Err(FsError::Forbidden) };
        if spool.append {
            self.pos = self.meta.len;
        }
        let pos = self.pos;
        let f = spool.file.clone();
        let n = data.len() as u64;
        blocking(move || lock(&f).write_at(pos, &data).map_err(|_| FsError::GeneralFailure)).await?;
        spool.dirty = true;
        self.pos += n;
        self.meta.len = self.meta.len.max(self.pos);
        Ok(())
    }
}

impl DavFile for File {
    fn metadata(&mut self) -> FsFuture<'_, Box<dyn DavMetaData>> {
        let meta = self.meta.clone();
        async move { Ok(Box::new(meta) as Box<dyn DavMetaData>) }.boxed()
    }

    fn write_buf(&mut self, mut buf: Box<dyn Buf + Send>) -> FsFuture<'_, ()> {
        let data = buf.copy_to_bytes(buf.remaining());
        self.write_all(data).boxed()
    }

    fn write_bytes(&mut self, buf: Bytes) -> FsFuture<'_, ()> {
        self.write_all(buf).boxed()
    }

    fn read_bytes(&mut self, count: usize) -> FsFuture<'_, Bytes> {
        async move {
            if let Some(spool) = &self.write {
                let f = spool.file.clone();
                let pos = self.pos;
                let data = blocking(move || {
                    let mut buf = vec![0; count];
                    let n = lock(&f).read_at(pos, &mut buf).map_err(|_| FsError::GeneralFailure)?;
                    buf.truncate(n);
                    Ok(buf)
                })
                .await?;
                self.pos += data.len() as u64;
                return Ok(Bytes::from(data));
            }
            let Some((file, version)) = self.read else { return Ok(Bytes::new()) };
            let (start, end) = (self.pos.min(self.meta.len), self.pos.saturating_add(count as u64).min(self.meta.len));
            if start >= end {
                return Ok(Bytes::new());
            }
            // a read from the start goes on as one download, checked
            if start == 0 && self.download.is_none() && self.chunk.is_none() {
                let stream = streams::download(self.bucket.clone(), file, version, None);
                self.download = Some(Whole { stream, pending: Bytes::new(), at: 0 });
            }
            if let Some(w) = &mut self.download {
                if w.at == start {
                    while w.pending.is_empty() {
                        match w.stream.next().await {
                            Some(Ok(piece)) => w.pending = piece,
                            Some(Err(e)) => {
                                tracing::error!(path = %self.path, error = %e, "the content does not read whole");
                                self.download = None;
                                return Err(FsError::GeneralFailure);
                            }
                            None => return Ok(Bytes::new()),
                        }
                    }
                    let data = w.pending.split_to(w.pending.len().min((end - start) as usize));
                    w.at += data.len() as u64;
                    self.pos = w.at;
                    return Ok(data);
                }
                // a seek: chunk by chunk from here on
                self.download = None;
            }
            // from the chunk read last; a read across its end stops there,
            // and dav-server asks for the rest
            if let Some((at, chunk)) = &self.chunk
                && *at <= start
                && start < at + chunk.len() as u64
            {
                let from = (start - at) as usize;
                let data = chunk.slice(from..chunk.len().min(from + (end - start) as usize));
                self.pos = start + data.len() as u64;
                return Ok(data);
            }
            // the rest of the chunk that holds `start`, kept for the reads after
            let bucket = self.bucket.clone();
            let size = self.meta.len;
            let chunk = blocking(move || {
                let view = bucket.reader();
                let mut reader = view
                    .container
                    .open_reader(file, objects::read_options(version, Some((start, size))))
                    .map_err(|e| library_error(&e))?;
                let data = reader.next_chunk().map_err(|_| FsError::GeneralFailure)?;
                Ok(Bytes::from(data.unwrap_or_default()))
            })
            .await?;
            let n = chunk.len().min((end - start) as usize);
            let data = chunk.slice(..n);
            self.chunk = Some((start, chunk));
            self.pos = start + n as u64;
            Ok(data)
        }
        .boxed()
    }

    fn seek(&mut self, pos: SeekFrom) -> FsFuture<'_, u64> {
        async move {
            let new = match pos {
                SeekFrom::Start(n) => Some(n),
                SeekFrom::Current(d) => self.pos.checked_add_signed(d),
                SeekFrom::End(d) => self.meta.len.checked_add_signed(d),
            };
            self.pos = new.ok_or(FsError::GeneralFailure)?;
            Ok(self.pos)
        }
        .boxed()
    }

    fn flush(&mut self) -> FsFuture<'_, ()> {
        async move {
            let Some(spool) = self.write.as_mut() else { return Ok(()) };
            if !spool.dirty && self.read.is_some() {
                return Ok(());
            }
            let content = SpoolReader { file: spool.file.clone(), pos: 0 };
            let (bucket, path, media_type) = (self.bucket.clone(), self.path.clone(), spool.media_type.clone());
            let request = self.request.clone();
            let info = blocking(move || {
                let conditions = &request.conditions;
                match objects::put(
                    &bucket,
                    &path,
                    content,
                    media_type.as_deref(),
                    &Headers::default(),
                    None,
                    conditions,
                ) {
                    Ok(info) => Ok(info),
                    Err(ObjectError::PreconditionFailed | ObjectError::NoSuchKey) if conditions.any() => {
                        request.precondition_failed.store(true, Ordering::Relaxed);
                        Err(FsError::Exists)
                    }
                    Err(e) => Err(e.into()),
                }
            })
            .await?;
            spool.dirty = false;
            self.read = Some((info.node, info.version));
            self.meta.etag = Some(info.etag);
            self.meta.modified = time(info.modified);
            Ok(())
        }
        .boxed()
    }
}

impl DavFileSystem for AmqhoraFs {
    fn open<'a>(&'a self, path: &'a DavPath, options: OpenOptions) -> FsFuture<'a, Box<dyn DavFile>> {
        async move {
            let Place::In(bucket, key) = self.place(path)? else { return Err(FsError::Forbidden) };
            if key.is_empty() {
                return Err(FsError::Forbidden);
            }
            let b = bucket.clone();
            let k = key.clone();
            let writing = options.write || options.append;
            // content that is sealed in a bucket the server cannot unlock:
            // refused before the answer begins
            let reads = !writing || !options.truncate;
            let existing = blocking(move || match node_at(&b, &k) {
                Ok(n) if n.kind == Kind::File => {
                    let sealed = match n.head {
                        Some(v) => b.reader().container.version(v).map_err(|e| library_error(&e))?.sealed,
                        None => false,
                    };
                    if sealed && reads && !b.sealed {
                        return Err(FsError::Forbidden);
                    }
                    Ok(Some((n.id, n.head, Meta::of(&b, &n)?)))
                }
                // PUT onto a folder: 409, as for a file where a folder must be
                Ok(_) if writing => Err(FsError::Exists),
                Ok(_) => Err(FsError::Forbidden),
                Err(FsError::NotFound) => Ok(None),
                Err(e) => Err(e),
            })
            .await?;
            if writing && existing.is_none() {
                // WebDAV makes no folders on the way, unlike S3
                let b = bucket.clone();
                let parent = objects::parse_key(&key)?.folders.join("/");
                let folder = blocking(move || node_at(&b, &parent)).await;
                if !matches!(folder, Ok(ref n) if n.kind != Kind::File) {
                    return Err(FsError::NotFound);
                }
            }
            match (&existing, writing) {
                (None, false) => return Err(FsError::NotFound),
                (None, true) if !options.create && !options.create_new => return Err(FsError::NotFound),
                (Some(_), true) if options.create_new => return Err(FsError::Exists),
                _ => {}
            }
            let now = SystemTime::now();
            let (read, meta) = match existing {
                Some((id, head, meta)) => (Some((id, head)), meta),
                None => (None, Meta { len: 0, modified: now, created: now, dir: false, etag: None }),
            };
            let request = self.request.clone();
            let mut file =
                File { bucket, path: key, read, meta, pos: 0, write: None, chunk: None, download: None, request };
            if writing {
                let spool = Spooled::new(&file.bucket).map_err(|e| io_error(&e))?;
                let spool = Arc::new(std::sync::Mutex::new(spool));
                let media_type = self.request.content_type.clone();
                file.write = Some(Spool { file: spool.clone(), dirty: false, media_type, append: options.append });
                if let (Some((id, version)), false) = (file.read, options.truncate) {
                    // a partial write keeps the rest of the content
                    let b = file.bucket.clone();
                    blocking(move || {
                        let mut r = b
                            .container
                            .open_reader(id, objects::read_options(version, None))
                            .map_err(|e| library_error(&e))?;
                        io::copy(&mut r, &mut *lock(&spool)).map(|_| ()).map_err(|_| FsError::GeneralFailure)
                    })
                    .await?;
                } else {
                    file.meta.len = 0;
                }
            }
            Ok(Box::new(file) as Box<dyn DavFile>)
        }
        .boxed()
    }

    fn read_dir<'a>(&'a self, path: &'a DavPath, _meta: ReadDirMeta) -> FsFuture<'a, FsStream<Box<dyn DavDirEntry>>> {
        async move {
            let entries: Vec<Box<dyn DavDirEntry>> = match self.place(path)? {
                Place::Top => {
                    let (store, who) = (self.store.clone(), self.who.clone());
                    blocking(move || {
                        Ok(store
                            .list()
                            .into_iter()
                            .filter(|b| who.may_use(&b.name))
                            .map(|b| {
                                let meta = Meta::dir(time(b.container.info().created_at));
                                Box::new(Entry { name: b.name.clone(), meta }) as Box<dyn DavDirEntry>
                            })
                            .collect())
                    })
                    .await?
                }
                Place::In(b, key) => {
                    blocking(move || {
                        let folder = node_at(&b, &key)?;
                        if folder.kind == Kind::File {
                            return Err(FsError::Forbidden);
                        }
                        let mut out = Vec::new();
                        let view = b.reader();
                        for child in view.container.children(folder.id).map_err(|e| library_error(&e))? {
                            let Some(name) = child.name.clone() else { continue };
                            let meta = Meta::of(&b, &child)?;
                            out.push(Box::new(Entry { name, meta }) as Box<dyn DavDirEntry>);
                        }
                        Ok(out)
                    })
                    .await?
                }
            };
            Ok(Box::pin(futures::stream::iter(entries.into_iter().map(Ok))) as FsStream<Box<dyn DavDirEntry>>)
        }
        .boxed()
    }

    fn metadata<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, Box<dyn DavMetaData>> {
        async move {
            let meta = match self.place(path)? {
                Place::Top => Meta::dir(SystemTime::now()),
                Place::In(b, key) => blocking(move || Meta::of(&b, &node_at(&b, &key)?)).await?,
            };
            Ok(Box::new(meta) as Box<dyn DavMetaData>)
        }
        .boxed()
    }

    fn symlink_metadata<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, Box<dyn DavMetaData>> {
        self.metadata(path)
    }

    fn create_dir<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, ()> {
        async move {
            let copying = self.request.copying.as_ref();
            if copying.is_some_and(|c| c.covered(path)) {
                return Ok(()); // copied whole with a folder above
            }
            let source = self.copy_source(path);
            let deep = copying.is_some_and(|c| c.deep);
            if let Some(name) = Self::bucket_name(path) {
                if !self.who.may_write(&name) {
                    return Err(FsError::Forbidden);
                }
                let store = self.store.clone();
                let request = self.request.clone();
                let path = path.clone();
                return blocking(move || {
                    // a copy that cannot be made makes no bucket either
                    let folder = match &source {
                        Some((src, from)) => {
                            let folder = node_at(src, from)?;
                            if deep {
                                copies::readable(src, &folder).map_err(|e| request.copy_error(e))?;
                            }
                            Some(folder)
                        }
                        None => None,
                    };
                    let made = store.create(&name)?;
                    if let (Some((src, _)), Some(folder)) = (source, folder) {
                        copies::carry(&src, &folder, &made, Id::ROOT)?;
                        if deep {
                            for child in src.reader().container.children(folder.id).map_err(|e| library_error(&e))? {
                                let name = child.name.clone().ok_or(FsError::Forbidden)?;
                                copies::copy_node(&src, &child, &made, Id::ROOT, &name)
                                    .map_err(|e| request.copy_error(e))?;
                            }
                            if let Some(c) = &request.copying {
                                c.mark_done(&path);
                            }
                        }
                    }
                    Ok(())
                })
                .await;
            }
            let Place::In(b, key) = self.place(path)? else { return Err(FsError::Exists) };
            let request = self.request.clone();
            let path = path.clone();
            blocking(move || {
                let parsed = objects::parse_key(&key)?;
                let name = parsed.name.ok_or(FsError::Forbidden)?;
                // a file where a folder must be: 409, as for a missing folder
                let parent = node_at(&b, &parsed.folders.join("/"))?;
                if parent.kind == Kind::File {
                    return Err(FsError::NotFound);
                }
                let _held = b.lock_key(&key);
                if let (Some((src, from)), true) = (&source, deep) {
                    // the whole folder, as one copy within a bucket
                    let folder = node_at(src, from)?;
                    copies::copy_node(src, &folder, &b, parent.id, name).map_err(|e| request.copy_error(e))?;
                    if let Some(c) = &request.copying {
                        c.mark_done(&path);
                    }
                    return Ok(());
                }
                let made =
                    b.container.create_folder_with(parent.id, name, b.node_options()).map_err(|e| library_error(&e));
                match (made, source) {
                    (Ok(id), Some((src, from))) => copies::carry(&src, &node_at(&src, &from)?, &b, id)?,
                    // a COPY of depth 0 onto a folder copies only its dead properties
                    (Err(FsError::Exists), Some((src, from))) => {
                        deadprops::copy(&src, node_at(&src, &from)?.id, &b, node_at(&b, &key)?.id)?
                    }
                    (made, _) => return made.map(|_| ()),
                }
                Ok(())
            })
            .await
        }
        .boxed()
    }

    fn remove_dir<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, ()> {
        async move {
            // a bucket goes only by S3's DeleteBucket, which keeps the trash
            let Place::In(b, key) = self.place(path)? else { return Err(FsError::Forbidden) };
            if key.is_empty() {
                return Err(FsError::Forbidden);
            }
            blocking(move || {
                let node = node_at(&b, &key)?;
                if node.kind == Kind::File {
                    return Err(FsError::Forbidden);
                }
                let _held = b.lock_key(&key);
                b.container.trash().delete(node.id).map_err(|e| library_error(&e))?;
                Ok(objects::settle(&b.container, node.parent, &Parents::Keep)?)
            })
            .await
        }
        .boxed()
    }

    fn remove_file<'a>(&'a self, path: &'a DavPath) -> FsFuture<'a, ()> {
        async move {
            let Place::In(b, key) = self.place(path)? else { return Err(FsError::Forbidden) };
            blocking(move || {
                if node_at(&b, &key)?.kind != Kind::File {
                    return Err(FsError::Forbidden);
                }
                objects::delete(&b, &key, &Parents::Keep).map(|_| ()).map_err(FsError::from)
            })
            .await
        }
        .boxed()
    }

    fn rename<'a>(&'a self, from: &'a DavPath, to: &'a DavPath) -> FsFuture<'a, ()> {
        async move {
            let (Place::In(src, from_key), Place::In(dst, to_key)) = (self.place(from)?, self.place(to)?) else {
                return Err(FsError::Forbidden);
            };
            if from_key.is_empty() || to_key.is_empty() {
                return Err(FsError::Forbidden);
            }
            let request = self.request.clone();
            blocking(move || {
                let parsed = objects::parse_key(&to_key)?;
                let name = parsed.name.ok_or(FsError::Forbidden)?;
                let _held = hold_both(&src, &from_key, &dst, &to_key);
                let node = node_at(&src, &from_key)?;
                let parent = node_at(&dst, &parsed.folders.join("/"))?;
                if !Arc::ptr_eq(&src, &dst) {
                    // across containers: a copy, then the source to the trash
                    copies::move_across(&src, &node, &dst, parent.id, name).map_err(|e| request.copy_error(e))?;
                    return Ok(());
                }
                src.container.move_as(node.id, parent.id, name).map_err(|e| library_error(&e))?;
                Ok(objects::settle(&src.container, node.parent, &Parents::Keep)?)
            })
            .await
        }
        .boxed()
    }

    fn copy<'a>(&'a self, from: &'a DavPath, to: &'a DavPath) -> FsFuture<'a, ()> {
        async move {
            if self.request.copying.as_ref().is_some_and(|c| c.covered(to)) {
                return Ok(()); // copied whole with a folder above
            }
            let (Place::In(src, from_key), Place::In(dst, to_key)) = (self.place(from)?, self.place(to)?) else {
                return Err(FsError::Forbidden);
            };
            let request = self.request.clone();
            blocking(move || {
                let node = node_at(&src, &from_key)?;
                if node.kind != Kind::File {
                    return Err(FsError::Forbidden);
                }
                copies::copy_file(&src, &node, None, &dst, &to_key, &Replace::default(), &Conditions::default())
                    .map_err(|e| request.copy_error(e))?;
                Ok(())
            })
            .await
        }
        .boxed()
    }

    fn get_quota(&self) -> FsFuture<'_, (u64, Option<u64>)> {
        async move { Err(FsError::NotImplemented) }.boxed()
    }

    /// Dead properties everywhere in a bucket, except an encrypted one.
    fn have_props<'a>(&'a self, path: &'a DavPath) -> BoxFuture<'a, bool> {
        async move { matches!(self.place(path), Ok(Place::In(b, _)) if !b.sealed) }.boxed()
    }

    /// Sets and removes dead properties, all or none: when one cannot be
    /// changed, nothing is, and the others report 424 (Failed Dependency).
    /// An encrypted bucket, or an account that may not write, refuses each
    /// with 403; a key or value beyond the limits of node properties is 507
    /// (Insufficient Storage), as RFC 4918 9.2.1 has it.
    fn patch_props<'a>(
        &'a self,
        path: &'a DavPath,
        patch: Vec<(bool, DavProp)>,
    ) -> FsFuture<'a, Vec<(StatusCode, DavProp)>> {
        async move {
            let Place::In(b, key) = self.place(path)? else { return Err(FsError::Forbidden) };
            let writable = !b.sealed && self.who.may_write(&b.name);
            blocking(move || {
                let node = node_at(&b, &key)?;
                let mut changes = Vec::new();
                let mut out = Vec::new();
                for (set, prop) in patch {
                    let k = deadprops::key(prop.namespace.as_deref(), &prop.name);
                    let value = if set { prop.xml.as_deref().and_then(deadprops::content) } else { None };
                    let status = if !writable {
                        StatusCode::FORBIDDEN
                    } else if k.len() > deadprops::MAX_KEY_BYTES {
                        StatusCode::INSUFFICIENT_STORAGE
                    } else if set && value.is_none() {
                        StatusCode::CONFLICT
                    } else if value.as_ref().is_some_and(|v| v.len() > deadprops::MAX_VALUE_BYTES) {
                        StatusCode::INSUFFICIENT_STORAGE
                    } else {
                        changes.push((k, value));
                        StatusCode::OK
                    };
                    out.push((status, DavProp { xml: None, ..prop }));
                }
                if out.iter().any(|(s, _)| *s != StatusCode::OK) {
                    for (s, _) in &mut out {
                        if *s == StatusCode::OK {
                            *s = StatusCode::FAILED_DEPENDENCY;
                        }
                    }
                    return Ok(out);
                }
                let _held = b.lock_key(&key);
                deadprops::apply(&b, node.id, &changes).map_err(|e| library_error(&e))?;
                Ok(out)
            })
            .await
        }
        .boxed()
    }

    fn get_props<'a>(&'a self, path: &'a DavPath, do_content: bool) -> FsFuture<'a, Vec<DavProp>> {
        async move {
            let Place::In(b, key) = self.place(path)? else { return Ok(Vec::new()) };
            blocking(move || deadprops::list(&b, node_at(&b, &key)?.id, do_content)).await
        }
        .boxed()
    }

    fn get_prop<'a>(&'a self, path: &'a DavPath, prop: DavProp) -> FsFuture<'a, Vec<u8>> {
        async move {
            let Place::In(b, key) = self.place(path)? else { return Err(FsError::NotFound) };
            blocking(move || deadprops::get(&b, node_at(&b, &key)?.id, prop.namespace.as_deref(), &prop.name)).await
        }
        .boxed()
    }
}

/// The path of a request under `prefix`, as dav-server reads it.
pub fn request_path(req: &http::Request<axum::body::Body>, prefix: &str) -> Option<DavPath> {
    let mut path = DavPath::new(req.uri().path()).ok()?;
    path.set_prefix(prefix).ok()?;
    Some(path)
}

/// The destination of a COPY or MOVE request under `prefix`.
pub fn destination(req: &http::Request<axum::body::Body>, prefix: &str) -> Option<DavPath> {
    let destination = req.headers().get("destination")?.to_str().ok()?.parse::<http::Uri>().ok()?;
    let mut to = DavPath::new(destination.path()).ok()?;
    to.set_prefix(prefix).ok()?;
    Some(to)
}

/// What the file system needs of `req` that dav-server does not pass on.
pub fn request(req: &http::Request<axum::body::Body>, prefix: &str) -> Request {
    let header = |name: &str| req.headers().get(name).and_then(|v| v.to_str().ok());
    let mut r = Request::default();
    match req.method().as_str() {
        "COPY" => {
            let deep = header("depth").is_none_or(|d| !d.trim().eq_ignore_ascii_case("0"));
            r.copying =
                request_path(req, prefix).zip(destination(req, prefix)).map(|(from, to)| Copying::new(from, to, deep));
        }
        "PUT" => {
            r.content_type = header("content-type").map(String::from);
            r.conditions.if_match = header("if-match").map(|h| Tag::parse(h, true));
            r.conditions.if_none_match = header("if-none-match").map(|h| Tag::parse(h, false));
        }
        _ => {}
    }
    r
}

/// The bucket names of the request's path and destination, for which the
/// locks are cut to their buckets' maxima before dav-server looks at them.
pub fn buckets(req: &http::Request<axum::body::Body>, prefix: &str) -> Vec<String> {
    let first = |p: DavPath| -> Option<String> {
        let text = std::str::from_utf8(p.as_bytes()).ok()?.trim_matches('/');
        let name = text.split('/').next()?;
        (!name.is_empty()).then(|| name.to_string())
    };
    let mut out: Vec<String> =
        [request_path(req, prefix), destination(req, prefix)].into_iter().flatten().filter_map(first).collect();
    out.dedup();
    out
}

impl AmqhoraFs {
    /// Cuts the locks of `bucket` to its maximum ([`locks::enforce`]), if
    /// the account may use it.
    pub async fn cut_locks(&self, locks: &locks::Locks, bucket: &str) {
        if !self.who.may_use(bucket) || !locks.any_in(bucket) {
            return;
        }
        let (store, locks, name) = (self.store.clone(), locks.clone(), bucket.to_string());
        let _ = tokio::task::spawn_blocking(move || {
            if let Ok(b) = store.get(&name) {
                locks::enforce(&locks, &b);
            }
        })
        .await;
    }
}

/// An empty answer with status `code`.
pub fn status(code: http::StatusCode) -> http::Response<axum::body::Body> {
    http::Response::builder().status(code).body(axum::body::Body::empty()).unwrap_or_default()
}

/// The status of a failed file system call.
pub fn fs_status(e: FsError) -> http::StatusCode {
    match e {
        FsError::NotFound => http::StatusCode::NOT_FOUND,
        FsError::Forbidden | FsError::NotImplemented => http::StatusCode::FORBIDDEN,
        FsError::Exists => http::StatusCode::PRECONDITION_FAILED,
        FsError::InsufficientStorage => http::StatusCode::INSUFFICIENT_STORAGE,
        _ => http::StatusCode::INTERNAL_SERVER_ERROR,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn paths_under() {
        assert!(under(b"a/b", b"a"));
        assert!(under(b"a", b"a"));
        assert!(!under(b"ab", b"a"));
        assert_eq!(trim(b"/a/b/"), b"a/b");
        assert_eq!(trim(b"//"), b"");
    }

    // A race (a node gone to the trash, a version become the current one)
    // is a conflict as for S3; a folder too deep is refused as a name the
    // format refuses.
    #[test]
    fn codes_as_webdav_reports_them() {
        use amqhora::Code;
        assert_eq!(code_error(Some(Code::InTrash)), FsError::Exists);
        assert_eq!(code_error(Some(Code::IsHead)), FsError::Exists);
        assert_eq!(code_error(Some(Code::NestedTooDeep)), FsError::Forbidden);
        assert_eq!(code_error(Some(Code::InvalidName)), FsError::Forbidden);
        assert_eq!(code_error(None), FsError::GeneralFailure);
        assert_eq!(FsError::from(ObjectError::TooDeep), FsError::Forbidden);
        assert_eq!(FsError::from(ObjectError::Sealed("a".into())), FsError::Forbidden);
    }
}
