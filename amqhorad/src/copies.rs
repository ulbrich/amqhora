//! Copies of objects and folders, within a bucket and between buckets, for
//! S3's CopyObject and WebDAV's COPY and MOVE.
//!
//! A copy carries what the command line's `cp` carries within a container,
//! the library's copy: the content and media type of the current version
//! (or of the version asked for), the flags, `keep_copies`, the node
//! properties (dead properties included) and the previews, with new IDs
//! and no history; and the server's own rows of each version, its ETag and
//! its S3 headers. Not carried: older versions, signatures, the mark of a
//! folder made on the way ([`IMPLICIT`]); between buckets also the node's
//! role, which the library sets only in its own copy.
//!
//! Within a bucket the library copies, in one transaction. Between buckets
//! the server copies node by node; if a step fails, what it made goes again
//! (to the trash and purged), so a copy is whole or not there.
//!
//! A copy is written as its bucket writes: an encrypted bucket seals its
//! names and content, and keeps no headers (they would be plain text), so a
//! copy into it drops the source's headers. Content that is sealed is read
//! only with the source bucket's password: without it, a copy of sealed
//! content, or of a folder with sealed content or a sealed name anywhere in
//! it, is refused ([`ObjectError::Sealed`]), within a bucket too, where the
//! library could copy what it cannot read.

use amqhora::{Container, Content, Id, Kind, Node, WriteTx};

use crate::conditions::Conditions;
use crate::deadprops;
use crate::objects::{self, Headers, IMPLICIT, ObjectError, ObjectInfo, Parents, parse_key};
use crate::store::Bucket;

/// What a copy changes from its source (S3's `MetadataDirective: REPLACE`).
#[derive(Debug, Default)]
pub struct Replace {
    /// The media type of the copy instead of the source's.
    pub media_type: Option<String>,
    /// The headers of the copy instead of the source's.
    pub headers: Option<Headers>,
}

/// The headers a copy into `dst` keeps: those given instead of the
/// source's, else the source's; none in an encrypted bucket, where a copy
/// drops the source's and refuses those given.
fn copied_headers(src: &Bucket, version: Option<Id>, dst: &Bucket, replace: &Replace) -> Result<Headers, ObjectError> {
    match (&replace.headers, dst.sealed) {
        (Some(h), true) if !h.is_empty() => Err(ObjectError::HeadersInSealedBucket),
        (_, true) => Ok(Headers::default()),
        (Some(h), false) => Ok(h.clone()),
        (None, false) => Ok(version.map(|v| objects::headers(src, v)).unwrap_or_default()),
    }
}

/// Copies the file `node` of `src` (its `version`, else the current one) to
/// `key` of `dst`, with the key held and `conditions` checked against what
/// is there. Onto an existing file the content becomes a new version of it,
/// which keeps its own properties and history (as the command line's `cp`
/// onto a file does); else a new file is made, and with it the folders of
/// the key that are missing.
pub fn copy_file(
    src: &Bucket,
    node: &Node,
    version: Option<Id>,
    dst: &Bucket,
    key: &str,
    replace: &Replace,
    conditions: &Conditions,
) -> Result<ObjectInfo, ObjectError> {
    let parsed = parse_key(key)?;
    let Some(name) = parsed.name else {
        return Err(ObjectError::Conflict(format!("{key} names a folder: a copy is a file")));
    };
    if node.kind != Kind::File {
        return Err(ObjectError::Conflict("only objects are copied, not folder markers".into()));
    }
    let version = version.or(node.head);
    let source = match version {
        Some(v) => Some(src.reader().container.version(v)?),
        None => None,
    };
    if source.as_ref().is_some_and(|v| v.sealed) && !src.sealed {
        return Err(ObjectError::Sealed(format!("the content of {}", node.name.as_deref().unwrap_or("the file"))));
    }
    let headers = copied_headers(src, version, dst, replace)?;
    let media_type = replace.media_type.clone().or_else(|| source.as_ref().map(|v| v.media_type.clone()));
    let _held = dst.lock_key(key);
    objects::check(dst, key, conditions)?;
    let view = dst.reader();
    if let Some(target) = objects::find(view.container, &parsed)? {
        if target.kind != Kind::File {
            return Err(ObjectError::Conflict(format!("{} is a folder", parsed.path())));
        }
        let content = objects::spool(src, node.id, version, dst.sealed)?;
        let etag = source.as_ref().map(|v| objects::etag(src, v));
        return objects::write(dst, &parsed, content, media_type.as_deref(), &headers, etag);
    }
    let c = &dst.container;
    let parent = objects::ensure_folders(c, view.container, &parsed.folders, &dst.node_options())?;
    let same_type = replace.media_type.is_none() || media_type == source.as_ref().map(|v| v.media_type.clone());
    let id = if std::ptr::eq(src, dst) && version == node.head && same_type {
        let id = c.copy_as(node.id, parent, name)?;
        undone(c, id, finish(dst, node.id, id, replace.headers.as_ref().map(|_| &headers)))?;
        id
    } else {
        let top = Top { version, media_type: media_type.as_deref(), headers: &headers };
        copy_across(src, node, dst, parent, name, &top)?
    };
    let made = view.container.node(id)?;
    objects::info(dst, &made)
}

/// Copies the file or folder `node` of `src` into the folder `parent` of
/// `dst` as `name`, all of it: the library's copy within a bucket, the
/// server's between buckets. Returns the copy's ID.
pub fn copy_node(src: &Bucket, node: &Node, dst: &Bucket, parent: Id, name: &str) -> Result<Id, ObjectError> {
    readable(src, node)?;
    if std::ptr::eq(src, dst) {
        let c = &dst.container;
        let id = c.copy_as(node.id, parent, name)?;
        undone(c, id, finish(dst, node.id, id, None))?;
        return Ok(id);
    }
    let headers =
        if dst.sealed { Headers::default() } else { node.head.map(|v| objects::headers(src, v)).unwrap_or_default() };
    let top = Top { version: node.head, media_type: None, headers: &headers };
    copy_across(src, node, dst, parent, name, &top)
}

/// Refuses a copy of `node` of `src` and all in it (`Sealed`) if `src` has
/// not its password and anything in it is sealed: the current version of a
/// file, or a name. With the password it reads nothing.
pub fn readable(src: &Bucket, node: &Node) -> Result<(), ObjectError> {
    if src.sealed {
        return Ok(());
    }
    survey(src, node, true).map(|_| ())
}

/// What [`survey`] finds in a node and all in it.
#[derive(Debug, Default)]
pub struct Survey {
    /// How many levels lie below the node.
    pub height: usize,
    /// Whether the node or anything in it is protected against deletion.
    pub protected: bool,
}

/// Walks `node` of `src` and all in it. With `reads` it refuses as
/// [`readable`] does what a copy could not read.
pub fn survey(src: &Bucket, node: &Node, reads: bool) -> Result<Survey, ObjectError> {
    let reads = reads && !src.sealed;
    let view = src.reader();
    let c = view.container;
    let mut found = Survey::default();
    let mut nodes = vec![(node.clone(), 0)];
    while let Some((n, depth)) = nodes.pop() {
        if depth > MAX_DEPTH {
            return Err(ObjectError::TooDeep);
        }
        found.height = found.height.max(depth);
        found.protected |= !n.is_deletable;
        if n.kind == Kind::File {
            if let Some(head) = n.head
                && reads
                && c.version(head)?.sealed
            {
                let name = n.name.as_deref().unwrap_or("a file");
                return Err(ObjectError::Sealed(format!("the content of {name}")));
            }
            continue;
        }
        for child in c.children(n.id)? {
            if reads && child.name.is_none() {
                return Err(ObjectError::Sealed("a name in the folder".into()));
            }
            nodes.push((child, depth + 1));
        }
    }
    Ok(found)
}

/// Moves the file or folder `node` of `src` into the folder `parent` of
/// another bucket `dst` as `name`: a copy ([`copy_node`]), then the source
/// to the trash, where its history stays. If the source cannot go, the copy
/// goes again.
pub fn move_across(src: &Bucket, node: &Node, dst: &Bucket, parent: Id, name: &str) -> Result<Id, ObjectError> {
    let id = copy_node(src, node, dst, parent, name)?;
    let gone = src.container.trash().delete(node.id).map_err(ObjectError::from);
    let gone = gone.and_then(|()| objects::settle(&src.container, node.parent, &Parents::Keep));
    undone(&dst.container, id, gone)?;
    Ok(id)
}

/// The rest of a copy the library made within `b`, of `from` as `to`: the
/// server's rows of each file's version, the mark of folders made on the
/// way removed, and in an encrypted bucket what the copy holds plain sealed.
/// `headers` replaces the headers of a file copied alone.
fn finish(b: &Bucket, from: Id, to: Id, headers: Option<&Headers>) -> Result<(), ObjectError> {
    let c = &b.container;
    let mut versions = Vec::new();
    let mut folders = Vec::new();
    pairs(c, &c.node(from)?, &c.node(to)?, &mut versions, &mut folders, 0)?;
    for f in folders {
        c.node_properties().remove(f, IMPLICIT)?;
    }
    if b.sealed {
        // the copy of what was plain before the bucket had a password
        c.encryption().seal(to)?;
        return Ok(());
    }
    let sql = |e: amqhora::rusqlite::Error| ObjectError::Library(amqhora::Error::Internal(e.to_string()));
    let mut db = b.db.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let tx = db.transaction().map_err(sql)?;
    for (old, new) in &versions {
        let (old, new) = (&old.as_bytes()[..], &new.as_bytes()[..]);
        tx.execute(
            "INSERT OR REPLACE INTO x_amqhorad_objects (version_id, etag) \
             SELECT ?, etag FROM x_amqhorad_objects WHERE version_id = ?",
            (new, old),
        )
        .map_err(sql)?;
        if headers.is_none() {
            tx.execute(
                "INSERT OR REPLACE INTO x_amqhorad_headers (version_id, cache_control, content_disposition, \
                 content_encoding, content_language, expires, metadata) SELECT ?, cache_control, \
                 content_disposition, content_encoding, content_language, expires, metadata \
                 FROM x_amqhorad_headers WHERE version_id = ?",
                (new, old),
            )
            .map_err(sql)?;
        }
    }
    if let (Some(h), Some((_, new))) = (headers.filter(|h| !h.is_empty()), versions.first()) {
        tx.execute(objects::STORE_HEADERS, objects::header_row(*new, h)).map_err(sql)?;
    }
    tx.commit().map_err(sql)
}

/// The deepest a node may be (SPECIFICATION R13): walks stop there.
pub const MAX_DEPTH: usize = 255;

/// The versions of the files of `from` and of its copy `to`, matched by
/// name, and the folders of the copy.
fn pairs(
    c: &Container,
    from: &Node,
    to: &Node,
    versions: &mut Vec<(Id, Id)>,
    folders: &mut Vec<Id>,
    depth: usize,
) -> Result<(), ObjectError> {
    if depth > MAX_DEPTH {
        return Ok(());
    }
    if to.kind == Kind::File {
        if let (Some(a), Some(b)) = (from.head, to.head) {
            versions.push((a, b));
        }
        return Ok(());
    }
    folders.push(to.id);
    let theirs = c.children(from.id)?;
    for ours in c.children(to.id)? {
        if let Some(t) = theirs.iter().find(|t| t.name == ours.name && t.kind == ours.kind) {
            pairs(c, t, &ours, versions, folders, depth + 1)?;
        }
    }
    Ok(())
}

/// `result`, after the copy `id` went again if it is an error.
fn undone<T>(c: &Container, id: Id, result: Result<T, ObjectError>) -> Result<T, ObjectError> {
    if result.is_err() {
        remove(c, id);
    }
    result
}

/// Removes a copy that failed half-way: to the trash and purged. The
/// protection against deletion it took from its source goes first.
fn remove(c: &Container, id: Id) {
    let mut nodes = vec![(id, 0)];
    while let Some((n, depth)) = nodes.pop() {
        let _ = c.set_deletable(n, true);
        if depth < MAX_DEPTH {
            nodes.extend(c.children(n).unwrap_or_default().into_iter().map(|child| (child.id, depth + 1)));
        }
    }
    if let Err(e) = c.trash().delete(id).and_then(|()| c.trash().purge(id)) {
        tracing::error!(node = %id, error = %e, "a failed copy cannot be removed");
    }
}

/// What the top of a copy between buckets takes besides its source.
struct Top<'a> {
    /// The version to copy; `None` for the current one.
    version: Option<Id>,
    /// The media type instead of the version's.
    media_type: Option<&'a str>,
    /// The headers of the top file's copy.
    headers: &'a Headers,
}

/// A flag to set once everything is copied: protection against deletion
/// would keep a failed copy from going again.
struct Flags {
    id: Id,
    writable: bool,
    deletable: bool,
}

/// [`copy_node`] between buckets, node by node: the top as `top` says, the
/// rest with their current versions and headers. On failure, what was made
/// goes again.
fn copy_across(
    src: &Bucket,
    node: &Node,
    dst: &Bucket,
    parent: Id,
    name: &str,
    top: &Top<'_>,
) -> Result<Id, ObjectError> {
    let mut flags = Vec::new();
    let mut made = None;
    let copied = copy_one(src, node, dst, parent, name, Some(top), &mut flags, &mut made, 0);
    let result = copied.and_then(|id| {
        for f in flags.iter().rev() {
            if !f.writable {
                dst.container.set_writable(f.id, false)?;
            }
            if !f.deletable {
                dst.container.set_deletable(f.id, false)?;
            }
        }
        Ok(id)
    });
    match (result, made) {
        (Ok(id), _) => Ok(id),
        (Err(e), Some(id)) => {
            remove(&dst.container, id);
            Err(e)
        }
        (Err(e), None) => Err(e),
    }
}

/// Copies one node and what is inside it; `made` is set to the top copy
/// as soon as it exists.
#[allow(clippy::too_many_arguments)]
fn copy_one(
    src: &Bucket,
    node: &Node,
    dst: &Bucket,
    parent: Id,
    name: &str,
    top: Option<&Top<'_>>,
    flags: &mut Vec<Flags>,
    made: &mut Option<Id>,
    depth: usize,
) -> Result<Id, ObjectError> {
    if depth > MAX_DEPTH {
        return Err(ObjectError::TooDeep);
    }
    let c = &dst.container;
    let id = match node.kind {
        Kind::File => {
            let version = top.and_then(|t| t.version).or(node.head);
            let keep = node.keep_copies;
            match version {
                None => {
                    let id = c.create_file(parent, name, dst.file_options())?;
                    made.get_or_insert(id);
                    c.set_keep_copies(id, keep)?;
                    id
                }
                Some(v) => {
                    let source = src.reader().container.version(v)?;
                    let media_type = top.and_then(|t| t.media_type).unwrap_or(&source.media_type).to_string();
                    let headers = match top {
                        Some(t) => t.headers.clone(),
                        None if dst.sealed => Headers::default(),
                        None => objects::headers(src, v),
                    };
                    let content = objects::spool(src, node.id, Some(v), dst.sealed)?;
                    let etag = objects::etag(src, &source);
                    let sealed = dst.sealed;
                    let then = |tx: &WriteTx<'_>| {
                        let version = tx.version();
                        tx.set_keep_copies(tx.file(), keep)?;
                        if !sealed {
                            tx.execute(objects::STORE_ETAG, (&version.as_bytes()[..], &etag))?;
                            if !headers.is_empty() {
                                tx.execute(objects::STORE_HEADERS, objects::header_row(version, &headers))?;
                            }
                        }
                        Ok(())
                    };
                    let version = dst.version_options().media_type(media_type).transaction(then);
                    let options = dst.file_options().content(Content::stream(content)).version(version);
                    let id = c.create_file(parent, name, options)?;
                    made.get_or_insert(id);
                    id
                }
            }
        }
        Kind::Folder | Kind::Root => {
            let id = c.create_folder_with(parent, name, dst.node_options())?;
            made.get_or_insert(id);
            id
        }
    };
    carry(src, node, dst, id)?;
    flags.push(Flags { id, writable: node.is_writable || node.kind != Kind::File, deletable: node.is_deletable });
    if node.kind != Kind::File {
        for child in src.reader().container.children(node.id)? {
            let Some(child_name) = child.name.clone() else {
                return Err(ObjectError::Sealed("a name in the folder".into()));
            };
            copy_one(src, &child, dst, id, &child_name, None, flags, made, depth + 1)?;
        }
    }
    Ok(id)
}

/// Gives the node `to` of `dst` the node properties and previews of `from`
/// of `src`: every property but the mark of a folder made on the way, and
/// into an encrypted bucket none of the dead properties, which it does not
/// keep.
pub fn carry(src: &Bucket, from: &Node, dst: &Bucket, to: Id) -> Result<(), ObjectError> {
    let view = src.reader();
    for (key, value) in view.container.node_properties().all(from.id)? {
        if key == IMPLICIT || (dst.sealed && key.starts_with(deadprops::PREFIX)) {
            continue;
        }
        dst.container.node_properties().set(to, &key, &value)?;
    }
    for p in view.container.previews().all(from.id)? {
        dst.container.previews().set(to, &p.image, p.max_px)?;
    }
    Ok(())
}
