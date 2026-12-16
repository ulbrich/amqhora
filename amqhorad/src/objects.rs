//! Objects, independent of the protocol: a key is a `/`-separated path in
//! a bucket's container, an object a file, a write a new version. Folders
//! that a write needs are made on the way and marked, so that they go again
//! when they are empty; a key ending in `/` names a folder itself.

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::rc::Rc;

use amqhora::{Container, Id, Kind, Node, NodeOptions, ReadOptions, WriteTx};
use md5::{Digest, Md5};
use serde::{Deserialize, Serialize};

use crate::conditions::{Conditions, Verdict};
use crate::sealed_spool::SealedFile;
use crate::store::Bucket;

/// The node property that marks a folder a write made on the way.
pub const IMPLICIT: &str = "amqhorad.implicit";

/// The media type of content without a valid one.
pub const DEFAULT_MEDIA_TYPE: &str = "application/octet-stream";

/// The ETag of empty content: the MD5 of no bytes.
pub const EMPTY_ETAG: &str = "d41d8cd98f00b204e9800998ecf8427e";

/// The largest user metadata S3 accepts: keys and values, in bytes.
pub const MAX_METADATA_BYTES: usize = 2048;

/// What S3 keeps with an object besides its content and media type: the
/// headers a GET returns as they were given, and the user metadata
/// (`x-amz-meta-*`, keys without the prefix). Kept per version.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Headers {
    pub cache_control: Option<String>,
    pub content_disposition: Option<String>,
    pub content_encoding: Option<String>,
    pub content_language: Option<String>,
    /// An HTTP date, e.g. `Fri, 15 Jan 2027 08:00:00 GMT`.
    pub expires: Option<String>,
    pub metadata: BTreeMap<String, String>,
}

impl Headers {
    pub fn is_empty(&self) -> bool {
        *self == Headers::default()
    }
}

const STORE_HEADERS: &str = "INSERT OR REPLACE INTO x_amqhorad_headers (version_id, cache_control, \
                             content_disposition, content_encoding, content_language, expires, metadata) \
                             VALUES (?, ?, ?, ?, ?, ?, ?)";

/// The headers stored with `version`; none without a row.
fn headers(b: &Bucket, version: Id) -> Headers {
    b.reader().sql(|db| {
        db.query_row(
            "SELECT cache_control, content_disposition, content_encoding, content_language, expires, metadata \
             FROM x_amqhorad_headers WHERE version_id = ?",
            [&version.as_bytes()[..]],
            |r| {
                let metadata: Option<String> = r.get(5)?;
                Ok(Headers {
                    cache_control: r.get(0)?,
                    content_disposition: r.get(1)?,
                    content_encoding: r.get(2)?,
                    content_language: r.get(3)?,
                    expires: r.get(4)?,
                    metadata: metadata.and_then(|m| serde_json::from_str(&m).ok()).unwrap_or_default(),
                })
            },
        )
        .unwrap_or_default()
    })
}

/// Why an object operation failed.
#[derive(Debug)]
pub enum ObjectError {
    /// The key is not a path the format allows.
    InvalidKey(String),
    /// A file is where a folder must be, or the other way round.
    Conflict(String),
    /// A folder marker with content.
    MarkerWithContent,
    /// No such object.
    NoSuchKey,
    /// No such version of the object.
    NoSuchVersion,
    /// A condition of the request fails.
    PreconditionFailed,
    /// Headers or user metadata for an encrypted bucket, where they would be
    /// stored in plain text.
    HeadersInSealedBucket,
    /// The library failed.
    Library(amqhora::Error),
    /// Reading the content failed.
    Io(io::Error),
}

impl From<amqhora::Error> for ObjectError {
    fn from(e: amqhora::Error) -> Self {
        match e.code() {
            Some(amqhora::Code::NotFound) => ObjectError::NoSuchKey,
            _ => ObjectError::Library(e),
        }
    }
}

/// A key taken apart: the folders, and the file's name unless the key
/// names a folder (it ends in `/`).
#[derive(Debug, PartialEq, Eq)]
pub struct Key<'a> {
    pub folders: Vec<&'a str>,
    pub name: Option<&'a str>,
}

impl Key<'_> {
    /// The path from the root, as the library's `node_at` takes it.
    pub fn path(&self) -> String {
        let mut parts = self.folders.clone();
        parts.extend(self.name);
        parts.join("/")
    }
}

/// Takes a key apart; every part must be a name the format allows, so no
/// empty part (`a//b`, a leading `/`), no `.` or `..`, no control
/// characters, at most 255 bytes each.
pub fn parse_key(key: &str) -> Result<Key<'_>, ObjectError> {
    let invalid = || ObjectError::InvalidKey(format!("not a path the format allows: {key:?}"));
    if key.is_empty() {
        return Err(invalid());
    }
    let (body, folder) = match key.strip_suffix('/') {
        Some(body) => (body, true),
        None => (key, false),
    };
    let mut parts: Vec<&str> = body.split('/').collect();
    if parts.iter().any(|p| !amqhora::valid_name(p)) {
        return Err(invalid());
    }
    let name = if folder { None } else { parts.pop() };
    Ok(Key { folders: parts, name })
}

/// What a client sees of an object.
#[derive(Clone, Debug)]
pub struct ObjectInfo {
    pub node: Id,
    /// The current version; `None` for a folder or a file without content.
    pub version: Option<Id>,
    pub size: u64,
    pub etag: String,
    pub media_type: String,
    /// Unix milliseconds.
    pub modified: i64,
    /// Boxed: most objects have none, and listings hold many.
    pub headers: Box<Headers>,
}

/// The node at `key`, if there is one outside the trash.
pub fn find(c: &Container, key: &Key<'_>) -> Result<Option<Node>, ObjectError> {
    match c.node_at(&key.path()) {
        Ok(n) => Ok(Some(n)),
        Err(e) if e.code() == Some(amqhora::Code::NotFound) => Ok(None),
        Err(e) => Err(ObjectError::Library(e)),
    }
}

/// The folder at `path`, if there is one outside the trash.
pub fn find_folder(c: &Container, path: &str) -> Result<Option<Node>, ObjectError> {
    match c.node_at(path) {
        Ok(n) if n.kind != Kind::File => Ok(Some(n)),
        Ok(_) => Ok(None),
        Err(e) if e.code() == Some(amqhora::Code::NotFound) => Ok(None),
        Err(e) => Err(ObjectError::Library(e)),
    }
}

/// The object at `key`: a file, or a folder for a key ending in `/`.
pub fn lookup(b: &Bucket, key: &str) -> Result<ObjectInfo, ObjectError> {
    let key = parse_key(key)?;
    let node = find(b.reader().container, &key)?.ok_or(ObjectError::NoSuchKey)?;
    match (node.kind, key.name.is_some()) {
        (Kind::File, true) => info(b, &node),
        (Kind::Folder | Kind::Root, false) => Ok(folder_info(&node)),
        _ => Err(ObjectError::NoSuchKey),
    }
}

/// A folder as an empty object.
pub fn folder_info(node: &Node) -> ObjectInfo {
    ObjectInfo {
        node: node.id,
        version: None,
        size: 0,
        etag: EMPTY_ETAG.into(),
        media_type: DEFAULT_MEDIA_TYPE.into(),
        modified: node.changed_at,
        headers: Box::default(),
    }
}

/// The object at `key`, or one version of it: only a file has versions.
pub fn lookup_version(b: &Bucket, key: &str, version: Option<Id>) -> Result<ObjectInfo, ObjectError> {
    let Some(v) = version else { return lookup(b, key) };
    let node = find(b.reader().container, &parse_key(key)?)?.ok_or(ObjectError::NoSuchKey)?;
    if node.kind != Kind::File {
        return Err(ObjectError::NoSuchVersion);
    }
    match version_info(b, node.id, v) {
        Err(ObjectError::NoSuchKey) => Err(ObjectError::NoSuchVersion),
        r => r,
    }
}

/// What a client sees of the file `node`.
pub fn info(b: &Bucket, node: &Node) -> Result<ObjectInfo, ObjectError> {
    let Some(head) = node.head else {
        return Ok(ObjectInfo {
            node: node.id,
            version: None,
            size: 0,
            etag: EMPTY_ETAG.into(),
            media_type: DEFAULT_MEDIA_TYPE.into(),
            modified: node.updated_at,
            headers: Box::default(),
        });
    };
    version_info(b, node.id, head)
}

/// What a client sees of one version of a file.
pub fn version_info(b: &Bucket, node: Id, version: Id) -> Result<ObjectInfo, ObjectError> {
    let v = b.reader().container.version(version)?;
    if v.file != node || v.deleted_at.is_some() {
        return Err(ObjectError::NoSuchKey);
    }
    Ok(ObjectInfo {
        node,
        version: Some(v.id),
        size: v.size,
        etag: etag(b, &v),
        media_type: v.media_type.clone(),
        modified: v.created_at,
        headers: Box::new(headers(b, v.id)),
    })
}

/// The ETag of a version: the one the server stored, else the first half
/// of its content hash in hex.
pub fn etag(b: &Bucket, v: &amqhora::Version) -> String {
    let stored: Option<String> = b.reader().sql(|db| {
        db.query_row("SELECT etag FROM x_amqhorad_objects WHERE version_id = ?", [&v.id.as_bytes()[..]], |r| r.get(0))
            .ok()
    });
    stored.unwrap_or_else(|| if v.size == 0 { EMPTY_ETAG.into() } else { v.hash.to_string()[..32].to_string() })
}

/// The folders of `key`, made where missing (and marked as made on the
/// way); returns the innermost. A file in the way is a conflict. It looks
/// on `read` (a reader's connection, which does not commit the writes of
/// other threads waiting to commit together), and makes folders on `c`.
pub fn ensure_folders(
    c: &Container,
    read: &Container,
    folders: &[&str],
    options: &NodeOptions,
) -> Result<Id, ObjectError> {
    let mut current = Id::ROOT;
    let mut path = String::new();
    for name in folders {
        if !path.is_empty() {
            path.push('/');
        }
        path.push_str(name);
        current = match read.node_at(&path) {
            Ok(n) if n.kind == Kind::File => {
                return Err(ObjectError::Conflict(format!("{path} is an object, so it cannot hold others")));
            }
            Ok(n) => n.id,
            Err(e) if e.code() == Some(amqhora::Code::NotFound) => {
                match c.create_folder_with(current, name, *options) {
                    Ok(id) => {
                        c.node_properties().set(id, IMPLICIT, "1")?;
                        id
                    }
                    // another write made it meanwhile, maybe not yet committed
                    Err(e) if e.code() == Some(amqhora::Code::NameTaken) => match c.node_at(&path)? {
                        n if n.kind == Kind::File => {
                            return Err(ObjectError::Conflict(format!(
                                "{path} is an object, so it cannot hold others"
                            )));
                        }
                        n => n.id,
                    },
                    Err(e) => return Err(e.into()),
                }
            }
            Err(e) => return Err(e.into()),
        };
    }
    Ok(current)
}

/// Stores the ETag of a version.
const STORE_ETAG: &str = "INSERT OR REPLACE INTO x_amqhorad_objects (version_id, etag) VALUES (?, ?)";

/// Hashes what passes through with MD5, for the ETag. [`Md5Reader::sum`]
/// gives the MD5 so far while the reader is lent out.
pub struct Md5Reader<R> {
    inner: R,
    md5: Rc<RefCell<Md5>>,
}

impl<R: Read> Md5Reader<R> {
    pub fn new(inner: R) -> Self {
        Md5Reader { inner, md5: Rc::default() }
    }

    /// A handle on the MD5 of what passed.
    pub fn sum(&self) -> Md5Sum {
        Md5Sum(self.md5.clone())
    }

    pub fn hex(self) -> String {
        self.sum().hex()
    }
}

/// The MD5 of what an [`Md5Reader`] read.
pub struct Md5Sum(Rc<RefCell<Md5>>);

impl Md5Sum {
    /// In hex, as an ETag.
    pub fn hex(&self) -> String {
        hex::encode(self.0.borrow().clone().finalize())
    }
}

impl<R: Read> Read for Md5Reader<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.inner.read(buf)?;
        self.md5.borrow_mut().update(&buf[..n]);
        Ok(n)
    }
}

/// The media type to store: `given` if the format allows it.
pub fn media_type(given: Option<&str>) -> &str {
    given.filter(|t| amqhora::valid_media_type(t)).unwrap_or(DEFAULT_MEDIA_TYPE)
}

/// Writes `content` at `key`: a new file, or a new version of the file
/// there. A key ending in `/` makes the folder, and its content must be
/// empty. `etag` gives the ETag to store; `None` stores the content's MD5.
/// The key is held for the whole write, so the conditions are checked and
/// the content written as one step.
pub fn put(
    b: &Bucket,
    key: &str,
    content: impl Read,
    media_type: &str,
    headers: &Headers,
    etag: Option<String>,
    conditions: &Conditions,
) -> Result<ObjectInfo, ObjectError> {
    let parsed = parse_key(key)?;
    if b.sealed && !headers.is_empty() {
        return Err(ObjectError::HeadersInSealedBucket);
    }
    let _held = b.lock_key(key);
    if conditions.any() {
        let current = match lookup(b, key) {
            Ok(i) => Some(i),
            Err(ObjectError::NoSuchKey) => None,
            Err(e) => return Err(e),
        };
        if current.is_none() && conditions.if_match.is_some() {
            return Err(ObjectError::NoSuchKey);
        }
        if conditions.write(current.as_ref()) != Verdict::Proceed {
            return Err(ObjectError::PreconditionFailed);
        }
    }
    write(b, &parsed, content, media_type, headers, etag)
}

/// [`put`] without conditions.
fn write(
    b: &Bucket,
    key: &Key<'_>,
    content: impl Read,
    media_type: &str,
    headers: &Headers,
    etag: Option<String>,
) -> Result<ObjectInfo, ObjectError> {
    let c = &b.container;
    // reads on a reader's connection: one on `c` would commit the writes of
    // other threads waiting to commit together with the next
    let view = b.reader();
    let Some(name) = key.name else {
        let mut content = content;
        if content.read(&mut [0u8; 1]).map_err(ObjectError::Io)? > 0 {
            return Err(ObjectError::MarkerWithContent);
        }
        let folder = ensure_folders(c, view.container, &key.folders, &b.node_options())?;
        // made on purpose now: it stays when empty
        c.node_properties().remove(folder, IMPLICIT)?;
        return Ok(folder_info(&c.node(folder)?));
    };
    let parent = ensure_folders(c, view.container, &key.folders, &b.node_options())?;
    let reader = Md5Reader::new(content);
    let sum = reader.sum();
    // the ETag commits with the version: one commit per PUT, and never a
    // version without its ETag
    // not in an encrypted bucket: the MD5 of content, kept in plain text,
    // would tell whether it is a file someone knows; its ETag comes from the
    // keyed content hash instead
    let sealed = b.sealed;
    let etag_row = |tx: &WriteTx<'_>, version: Id| {
        if sealed {
            return Ok(());
        }
        let etag = etag.unwrap_or_else(|| sum.hex());
        tx.execute(STORE_ETAG, (&version.as_bytes()[..], etag))?;
        if !headers.is_empty() {
            let h = headers;
            let metadata = (!h.metadata.is_empty()).then(|| serde_json::to_string(&h.metadata).unwrap_or_default());
            tx.execute(
                STORE_HEADERS,
                (
                    &version.as_bytes()[..],
                    &h.cache_control,
                    &h.content_disposition,
                    &h.content_encoding,
                    &h.content_language,
                    &h.expires,
                    metadata,
                ),
            )?;
        }
        Ok(())
    };
    let version = match find(view.container, key)? {
        Some(n) if n.kind != Kind::File => {
            return Err(ObjectError::Conflict(format!("{} is a folder", key.path())));
        }
        Some(n) => c.write_from_with(n.id, reader, media_type, b.version_options(), etag_row)?.0,
        None => {
            let then = |tx: &WriteTx<'_>, file, version| {
                // every version is kept, as S3 keeps them with versioning on
                tx.set_keep_copies(file, None)?;
                etag_row(tx, version)
            };
            let (id, ()) =
                c.create_file_from_with(parent, name, reader, media_type, b.node_options(), b.version_options(), then)?;
            view.container
                .node(id)?
                .head
                .ok_or_else(|| ObjectError::Library(amqhora::Error::Internal("no version".into())))?
        }
    };
    let node = view.container.node(view.container.version(version)?.file)?;
    version_info(b, node.id, version)
}

/// A failed read of content: the library's error inside, if there is one.
pub fn read_error(e: io::Error) -> ObjectError {
    match amqhora::Error::from_io(&e) {
        Some(inner) => ObjectError::Library(amqhora::Error::Internal(inner.to_string())),
        None => ObjectError::Io(e),
    }
}

/// A temporary file of content on its way into a bucket: plain, or in an
/// encrypted bucket sealed under a random key of its own, so that the
/// content is never on the disk in plain text.
pub enum Spooled {
    Plain(std::fs::File),
    Sealed(SealedFile),
}

impl Spooled {
    /// A new, empty spool file for bucket `b`.
    pub fn new(b: &Bucket) -> io::Result<Spooled> {
        Ok(if b.sealed {
            Spooled::Sealed(SealedFile::temp_in(&b.spool)?)
        } else {
            Spooled::Plain(tempfile::tempfile_in(&b.spool)?)
        })
    }

    pub fn write_at(&mut self, pos: u64, data: &[u8]) -> io::Result<()> {
        match self {
            Spooled::Plain(f) => f.seek(SeekFrom::Start(pos)).and_then(|_| f.write_all(data)),
            Spooled::Sealed(f) => f.write_at(pos, data),
        }
    }

    pub fn read_at(&mut self, pos: u64, buf: &mut [u8]) -> io::Result<usize> {
        match self {
            Spooled::Plain(f) => f.seek(SeekFrom::Start(pos)).and_then(|_| f.read(buf)),
            Spooled::Sealed(f) => f.read_at(pos, buf),
        }
    }
}

impl Read for Spooled {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        match self {
            Spooled::Plain(f) => f.read(buf),
            Spooled::Sealed(f) => f.read(buf),
        }
    }
}

impl Write for Spooled {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self {
            Spooled::Plain(f) => f.write(buf),
            Spooled::Sealed(f) => f.write(buf),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match self {
            Spooled::Plain(f) => f.flush(),
            Spooled::Sealed(f) => f.flush(),
        }
    }
}

impl Seek for Spooled {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
        match self {
            Spooled::Plain(f) => f.seek(to),
            Spooled::Sealed(f) => f.seek(to),
        }
    }
}

/// The content of one version of a file (the current one if `None`) in a
/// temporary file, for a copy: the read is over before the write begins.
pub fn spool(b: &Bucket, file: Id, version: Option<Id>) -> Result<Spooled, ObjectError> {
    let mut out = Spooled::new(b).map_err(ObjectError::Io)?;
    let view = b.reader();
    let mut reader = view.container.open_reader(file, read_options(version, None))?;
    io::copy(&mut reader, &mut out).map_err(read_error)?;
    out.rewind().map_err(ObjectError::Io)?;
    Ok(out)
}

/// Moves the object at `key` to the trash, then the folders above it that
/// a write made and that are empty now. Nothing there is not an error. A
/// folder marker (`dir/`) of a folder that holds something only stops the
/// folder from staying when it is empty. Returns the node that went to the
/// trash, if one did.
pub fn delete(b: &Bucket, key: &str) -> Result<Option<Id>, ObjectError> {
    let _held = b.lock_key(key);
    delete_held(b, key)
}

/// [`delete`] with the key held already.
fn delete_held(b: &Bucket, key: &str) -> Result<Option<Id>, ObjectError> {
    let key = parse_key(key)?;
    let c = &b.container;
    let Some(node) = find(c, &key)? else { return Ok(None) };
    match (node.kind, key.name.is_some()) {
        (Kind::File, true) => c.trash().delete(node.id)?,
        (Kind::Folder, false) => {
            if c.children(node.id)?.is_empty() {
                c.trash().delete(node.id)?;
            } else {
                c.node_properties().set(node.id, IMPLICIT, "1")?;
                return Ok(None);
            }
        }
        _ => return Ok(None),
    }
    let mut parent = node.parent;
    while let Some(id) = parent.filter(|p| *p != Id::ROOT) {
        let folder = c.node(id)?;
        if c.node_properties().get(id, IMPLICIT)?.is_none() || !c.children(id)?.is_empty() {
            break;
        }
        c.trash().delete(id)?;
        parent = folder.parent;
    }
    Ok(Some(node.id))
}

/// [`delete`] if the object matches `conditions` (`If-Match`), checked
/// and deleted with the key held.
pub fn delete_if(b: &Bucket, key: &str, conditions: &Conditions) -> Result<Option<Id>, ObjectError> {
    if !conditions.any() {
        return delete(b, key);
    }
    let _held = b.lock_key(key);
    let current = match lookup(b, key) {
        Ok(i) => Some(i),
        Err(ObjectError::NoSuchKey) => return Err(ObjectError::NoSuchKey),
        Err(e) => return Err(e),
    };
    if conditions.write(current.as_ref()) != Verdict::Proceed {
        return Err(ObjectError::PreconditionFailed);
    }
    delete_held(b, key)
}

/// The read options for `version` of a file (the current one if `None`)
/// and a byte range `start..end`.
pub fn read_options(version: Option<Id>, range: Option<(u64, u64)>) -> ReadOptions {
    let mut o = ReadOptions::new();
    if let Some(v) = version {
        o = o.version(v);
    }
    if let Some((start, end)) = range {
        o = o.range(start, end);
    }
    o
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys() {
        assert_eq!(parse_key("a/b/c.txt").unwrap(), Key { folders: vec!["a", "b"], name: Some("c.txt") });
        assert_eq!(parse_key("top").unwrap(), Key { folders: vec![], name: Some("top") });
        assert_eq!(parse_key("dir/").unwrap(), Key { folders: vec!["dir"], name: None });
        assert_eq!(parse_key("a/b/").unwrap().path(), "a/b");
        for bad in ["", "/", "a//b", "/a", "a/./b", "..", "a/../b", "x\u{0}y", "a\u{7f}", "dir//"] {
            assert!(matches!(parse_key(bad), Err(ObjectError::InvalidKey(_))), "{bad:?}");
        }
    }

    #[test]
    fn media_types() {
        assert_eq!(media_type(Some("text/plain")), "text/plain");
        assert_eq!(media_type(Some("nonsense")), DEFAULT_MEDIA_TYPE);
        assert_eq!(media_type(None), DEFAULT_MEDIA_TYPE);
    }

    #[test]
    fn md5_of_what_passes() {
        let mut r = Md5Reader::new(&b"hello"[..]);
        io::copy(&mut r, &mut io::sink()).unwrap();
        assert_eq!(r.hex(), "5d41402abc4b2a76b9719d911017c592");
    }
}
