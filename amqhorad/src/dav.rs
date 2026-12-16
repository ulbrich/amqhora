//! The WebDAV personality, under `/dav/`: `/dav/` lists the buckets,
//! `/dav/<bucket>/` is the root folder of the bucket's container. A PUT
//! writes a new version; a DELETE moves to the trash.

use std::io::{self, Read, SeekFrom};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use amqhora::{Id, Kind, Node};
use bytes::{Buf, Bytes};
use dav_server::davpath::DavPath;
use dav_server::fs::{
    DavDirEntry, DavFile, DavFileSystem, DavMetaData, FsError, FsFuture, FsResult, FsStream, OpenOptions, ReadDirMeta,
};
use dav_server::ls::DavLockSystem;
use futures::FutureExt;

use crate::access::Who;
use crate::conditions::Conditions;
use crate::objects::{self, Headers, ObjectError, Spooled};
use crate::store::{Bucket, Store, StoreError};

/// The containers of a store as one file system.
#[derive(Clone)]
pub struct AmqhoraFs {
    pub(crate) store: Arc<Store>,
    /// Who makes the request: it sees only the buckets it may use.
    pub(crate) who: Who,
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
            ObjectError::Io(_) => FsError::GeneralFailure,
            // WebDAV sends no headers to keep
            ObjectError::HeadersInSealedBucket => FsError::NotImplemented,
        }
    }
}

impl From<StoreError> for FsError {
    fn from(e: StoreError) -> FsError {
        match e {
            StoreError::InvalidName => FsError::Forbidden,
            StoreError::NoSuchBucket => FsError::NotFound,
            StoreError::Exists => FsError::Exists,
            StoreError::NotEmpty => FsError::Forbidden,
            StoreError::Library(e) => library_error(&e),
            StoreError::Io(_) => FsError::GeneralFailure,
        }
    }
}

fn library_error(e: &amqhora::Error) -> FsError {
    use amqhora::Code;
    match e.code() {
        // a path through a file leads nowhere
        Some(Code::NotFound | Code::NotAFolder) => FsError::NotFound,
        Some(Code::NameTaken) => FsError::Exists,
        Some(Code::InvalidName | Code::NotWritable | Code::NotDeletable | Code::Locked) => FsError::Forbidden,
        Some(Code::NestedTooDeep) => FsError::PathTooLong,
        Some(Code::Cycle) => FsError::Forbidden,
        _ => FsError::GeneralFailure,
    }
}

impl AmqhoraFs {
    /// The place of `path`; a path that is not UTF-8 leads nowhere.
    fn place(&self, path: &DavPath) -> FsResult<Place> {
        let text = std::str::from_utf8(path.as_bytes()).map_err(|_| FsError::NotFound)?;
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

    /// The bucket name of a path that names a bucket itself, if it does.
    fn bucket_name(path: &DavPath) -> Option<String> {
        let text = std::str::from_utf8(path.as_bytes()).ok()?.trim_matches('/');
        (!text.is_empty() && !text.contains('/')).then(|| text.to_string())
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
    media_type: String,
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
            let info = blocking(move || {
                Ok(objects::put(
                    &bucket,
                    &path,
                    content,
                    &media_type,
                    &Headers::default(),
                    None,
                    &Conditions::default(),
                )?)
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

/// The media type of a new file, from the extension of its name.
fn guess(path: &str) -> String {
    mime_guess::from_path(path)
        .first()
        .map(|m| m.essence_str().to_string())
        .filter(|t| amqhora::valid_media_type(t))
        .unwrap_or_else(|| objects::DEFAULT_MEDIA_TYPE.to_string())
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
            let existing = blocking(move || match node_at(&b, &k) {
                Ok(n) if n.kind == Kind::File => {
                    let meta = Meta::of(&b, &n)?;
                    let media_type = match n.head {
                        Some(v) => b.container.version(v).map(|v| v.media_type).unwrap_or_default(),
                        None => guess(&k),
                    };
                    Ok(Some((n.id, n.head, meta, media_type)))
                }
                Ok(_) => Err(FsError::Forbidden),
                Err(FsError::NotFound) => Ok(None),
                Err(e) => Err(e),
            })
            .await?;
            let writing = options.write || options.append;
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
            let (read, meta, media_type) = match existing {
                Some((id, head, meta, media_type)) => (Some((id, head)), meta, media_type),
                None => (None, Meta { len: 0, modified: now, created: now, dir: false, etag: None }, guess(&key)),
            };
            let mut file = File { bucket, path: key, read, meta, pos: 0, write: None, chunk: None };
            if writing {
                let spool = Spooled::new(&file.bucket).map_err(|_| FsError::GeneralFailure)?;
                let spool = Arc::new(std::sync::Mutex::new(spool));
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
            if let Some(name) = Self::bucket_name(path) {
                if !self.who.may_write(&name) {
                    return Err(FsError::Forbidden);
                }
                let store = self.store.clone();
                return blocking(move || store.create(&name).map(|_| ()).map_err(FsError::from)).await;
            }
            let Place::In(b, key) = self.place(path)? else { return Err(FsError::Exists) };
            blocking(move || {
                let parsed = objects::parse_key(&key)?;
                let name = parsed.name.ok_or(FsError::Forbidden)?;
                let parent = node_at(&b, &parsed.folders.join("/")).map_err(|e| match e {
                    FsError::NotFound => FsError::NotFound,
                    e => e,
                })?;
                if parent.kind == Kind::File {
                    return Err(FsError::Forbidden);
                }
                let _held = b.lock_key(&key);
                b.container
                    .create_folder_with(parent.id, name, b.node_options())
                    .map(|_| ())
                    .map_err(|e| library_error(&e))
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
                b.container.trash().delete(node.id).map_err(|e| library_error(&e))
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
                objects::delete(&b, &key).map(|_| ()).map_err(FsError::from)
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
            if !Arc::ptr_eq(&src, &dst) {
                // across containers: a copy, then a delete
                self.copy(from, to).await?;
                return blocking(move || objects::delete(&src, &from_key).map(|_| ()).map_err(FsError::from)).await;
            }
            blocking(move || {
                let node = node_at(&src, &from_key)?;
                let parsed = objects::parse_key(&to_key)?;
                let name = parsed.name.ok_or(FsError::Forbidden)?;
                let parent = node_at(&src, &parsed.folders.join("/"))?;
                let (_a, _b) = (src.lock_key(&from_key), src.lock_key(&to_key));
                src.container.move_as(node.id, parent.id, name).map_err(|e| library_error(&e))
            })
            .await
        }
        .boxed()
    }

    fn copy<'a>(&'a self, from: &'a DavPath, to: &'a DavPath) -> FsFuture<'a, ()> {
        async move {
            let (Place::In(src, from_key), Place::In(dst, to_key)) = (self.place(from)?, self.place(to)?) else {
                return Err(FsError::Forbidden);
            };
            blocking(move || {
                let node = node_at(&src, &from_key)?;
                if node.kind != Kind::File {
                    return Err(FsError::Forbidden);
                }
                let media_type = match node.head {
                    Some(v) => src.container.version(v).map_err(|e| library_error(&e))?.media_type,
                    None => objects::DEFAULT_MEDIA_TYPE.to_string(),
                };
                let content = objects::spool(&src, node.id, None)?;
                objects::put(&dst, &to_key, content, &media_type, &Headers::default(), None, &Conditions::default())?;
                Ok(())
            })
            .await
        }
        .boxed()
    }

    fn get_quota(&self) -> FsFuture<'_, (u64, Option<u64>)> {
        async move { Err(FsError::NotImplemented) }.boxed()
    }
}

/// The lock tokens an `If` header submits: every `<…>` in it that is not a
/// URL of a resource.
fn submitted_tokens(req: &http::Request<axum::body::Body>) -> Vec<String> {
    let Some(h) = req.headers().get("if").and_then(|v| v.to_str().ok()) else { return Vec::new() };
    h.split('<')
        .skip(1)
        .filter_map(|s| s.split('>').next())
        .filter(|t| !t.starts_with("http://") && !t.starts_with("https://") && !t.starts_with('/'))
        .map(String::from)
        .collect()
}

fn status(code: http::StatusCode) -> http::Response<axum::body::Body> {
    http::Response::builder().status(code).body(axum::body::Body::empty()).unwrap_or_default()
}

/// What [`overwrite`] needs of a MOVE or COPY with `Overwrite: T`: whether
/// it moves, its source and destination, and the lock tokens it submits.
/// `None` for every other request.
pub struct Overwrite {
    moves: bool,
    from: DavPath,
    to: DavPath,
    tokens: Vec<String>,
}

pub fn overwrite_request(req: &http::Request<axum::body::Body>, prefix: &str) -> Option<Overwrite> {
    let method = req.method().as_str();
    if method != "MOVE" && method != "COPY" {
        return None;
    }
    if req.headers().get("overwrite").is_some_and(|v| v.as_bytes().eq_ignore_ascii_case(b"F")) {
        return None;
    }
    let dest = req.headers().get("destination")?.to_str().ok()?;
    let dest = dest.parse::<http::Uri>().ok()?.path().to_string();
    let path = |p: &str| {
        let mut d = DavPath::new(p).ok()?;
        d.set_prefix(prefix).ok()?;
        Some(d)
    };
    let (from, to) = (path(req.uri().path())?, path(&dest)?);
    if from == to {
        return None;
    }
    Some(Overwrite { moves: method == "MOVE", from, to, tokens: submitted_tokens(req) })
}

/// A MOVE or COPY from a file onto an existing file, with `Overwrite: T`:
/// the source's content becomes a new version of the destination, which
/// keeps its history (dav-server would move it to the trash first); a MOVE
/// then moves the source to the trash. Locks are checked as dav-server
/// checks them, and the destination keeps its own. `None` when source or
/// destination is not a file: dav-server handles that.
pub async fn overwrite(
    fs: &AmqhoraFs,
    locks: &dyn DavLockSystem,
    o: Overwrite,
) -> Option<http::Response<axum::body::Body>> {
    let Overwrite { moves, from, to, tokens } = o;
    let is_file = |m: FsResult<Box<dyn DavMetaData>>| m.is_ok_and(|m| !m.is_dir());
    if !is_file(fs.metadata(&from).await) || !is_file(fs.metadata(&to).await) {
        return None;
    }
    if moves && locks.check(&from, None, false, true, &tokens).await.is_err() {
        return Some(status(http::StatusCode::LOCKED));
    }
    if locks.check(&to, None, false, false, &tokens).await.is_err() {
        return Some(status(http::StatusCode::LOCKED));
    }
    if let Err(e) = fs.copy(&from, &to).await {
        return Some(status(fs_status(e)));
    }
    if moves {
        if let Err(e) = fs.remove_file(&from).await {
            return Some(status(fs_status(e)));
        }
        let _ = locks.delete(&from).await;
    }
    Some(status(http::StatusCode::NO_CONTENT))
}

/// The status of a failed file system call.
fn fs_status(e: FsError) -> http::StatusCode {
    match e {
        FsError::NotFound => http::StatusCode::NOT_FOUND,
        FsError::Forbidden | FsError::NotImplemented => http::StatusCode::FORBIDDEN,
        FsError::Exists => http::StatusCode::PRECONDITION_FAILED,
        FsError::InsufficientStorage => http::StatusCode::INSUFFICIENT_STORAGE,
        _ => http::StatusCode::INTERNAL_SERVER_ERROR,
    }
}

/// Bytes of a successful empty answer, for tests of the module.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn media_types_by_extension() {
        assert_eq!(guess("a/b.txt"), "text/plain");
        assert_eq!(guess("x.pdf"), "application/pdf");
        assert_eq!(guess("noext"), objects::DEFAULT_MEDIA_TYPE);
    }
}
