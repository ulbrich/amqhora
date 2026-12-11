//! Content and versions. The checks, and their order, follow
//! `spec/Amqhora/Content.lean` (SPECIFICATION 3.3).

use std::borrow::Cow;

use rusqlite::params;
use sha2::{Digest, Sha256};

use crate::container::{Container, Inner};
use crate::encryption::{CIPHER, DataKey, Hasher, open_with, seal_context};
use crate::error::{Code, Result, fail};
use crate::id::{ContentHash, Id};
use crate::node::{Kind, Node};
use crate::options::{MAX_CHUNK_SIZE, NodeOptions};
use crate::rows::{RowExt, VERSION_SELECT, blob, version_context};
use crate::validation::{MAX_COMMENT_BYTES, MAX_CREATED_BY_BYTES, MAX_VERSION_BYTES, valid_media_type};

/// One version of a file. Once written, only `deleted_at` (and, when
/// pruning, `parent`) can change. Times are Unix milliseconds, UTC.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Version {
    /// The version's ID.
    pub id: Id,
    /// The file it belongs to.
    pub file: Id,
    /// The version this one was written on top of; `None` for the first.
    pub parent: Option<Id>,
    /// Generated, like RCS: `1`, `2`, `2.1.1`, …
    pub label: String,
    /// SHA-256 of the content; HMAC-SHA-256 if sealed.
    pub hash: ContentHash,
    /// Size of the content in bytes.
    pub size: u64,
    /// E.g. `text/plain; charset=utf-8`.
    pub media_type: String,
    /// The comment; `None` if none, or if sealed while locked.
    pub comment: Option<String>,
    /// Who wrote it, e.g. `Jane Doe <jane@example.com>`; `None` if none, or
    /// if sealed while locked.
    pub created_by: Option<String>,
    /// When it was written.
    pub created_at: i64,
    /// Set only if the version is in the trash.
    pub deleted_at: Option<i64>,
    /// Content, comment and author are encrypted; `hash` is then an HMAC.
    pub sealed: bool,

    /// A comment or author is stored, also while locked.
    pub(crate) has_text: bool,
}

impl Version {
    /// Whether the version is in the trash.
    pub fn is_deleted(&self) -> bool {
        self.deleted_at.is_some()
    }
}

/// Optional fields of a new version.
#[derive(Clone, Debug, Default)]
pub struct VersionOptions {
    pub(crate) comment: String,
    pub(crate) created_by: String,
    pub(crate) sealed: bool,
}

impl VersionOptions {
    /// No comment, no author, not sealed.
    pub fn new() -> Self {
        Self::default()
    }

    /// The new version's comment, at most 64 KiB; empty means none.
    pub fn comment(mut self, s: impl Into<String>) -> Self {
        self.comment = s.into();
        self
    }

    /// Who wrote the new version, at most 1 KiB, e.g. `Jane Doe
    /// <jane@example.com>`; empty means none.
    pub fn author(mut self, s: impl Into<String>) -> Self {
        self.created_by = s.into();
        self
    }

    /// Seals the new version's content, comment and author, and the file's
    /// previews (SPECIFICATION 2.11). It needs the container unlocked:
    /// `NOT_ENCRYPTED` without any key, `LOCKED`. Only for
    /// [`Container::write`]: [`Container::revert`] copies whether the old
    /// version is sealed.
    pub fn sealed(mut self, sealed: bool) -> Self {
        self.sealed = sealed;
        self
    }

    fn check(&self) -> Result<()> {
        if self.comment.len() > MAX_COMMENT_BYTES || self.created_by.len() > MAX_CREATED_BY_BYTES {
            return Err(fail(Code::InvalidText, "comment or author too long"));
        }
        Ok(())
    }
}

/// Where the content of a new version comes from: its hash, taken after the
/// checks, and its chunks, read only if the content is not stored yet.
pub(crate) trait ContentSource {
    /// The hash of the plain content (keyed if sealed).
    fn hash(&mut self, inner: &Inner, sealed: bool) -> Result<ContentHash>;
    /// Gives the content in chunks of `chunk_size` bytes.
    fn chunks(&mut self, inner: &Inner, chunk_size: usize, emit: &mut dyn FnMut(&[u8]) -> Result<()>) -> Result<()>;
}

/// Content in memory whose SHA-256 is known.
pub(crate) struct Bytes<'a> {
    pub(crate) content: &'a [u8],
    pub(crate) sum: [u8; 32],
}

impl ContentSource for Bytes<'_> {
    fn hash(&mut self, inner: &Inner, sealed: bool) -> Result<ContentHash> {
        if sealed {
            return inner.content_mac(self.content);
        }
        Ok(ContentHash(self.sum))
    }

    fn chunks(&mut self, _: &Inner, chunk_size: usize, emit: &mut dyn FnMut(&[u8]) -> Result<()>) -> Result<()> {
        self.content.chunks(chunk_size).try_for_each(emit)
    }
}

impl Container {
    /// Stores new content as a new version on top of the file's current one,
    /// which it becomes, and returns the new version's ID.
    pub fn write(&self, file: Id, content: &[u8], media_type: &str, options: VersionOptions) -> Result<Id> {
        let sum: [u8; 32] = Sha256::digest(content).into(); // outside the lock: hashing takes time
        let mut source = Bytes { content, sum };
        self.insert_new(|i, vid, now| {
            i.write_body(file, content.len() as u64, media_type, &options, &mut source, vid, now)
        })
    }

    /// Creates a file in `parent` with `content` as its first version, in
    /// one transaction, and returns the file's ID. It creates and writes as
    /// [`Container::create_file_with`] and [`Container::write`] would, at the
    /// same time, with their checks in that order: if either fails, nothing
    /// changes.
    pub fn create_file_with_content(
        &self,
        parent: Id,
        name: &str,
        content: &[u8],
        media_type: &str,
        node: NodeOptions,
        version: VersionOptions,
    ) -> Result<Id> {
        let sum: [u8; 32] = Sha256::digest(content).into(); // outside the lock: hashing takes time
        let mut source = Bytes { content, sum };
        let inner = self.guard();
        let id = inner.ids.next_id();
        let vid = inner.ids.next_id();
        let now = inner.now();
        inner.transaction(true, |i| {
            i.check_new_id(id)?;
            i.create_body(Kind::File, parent, name, node.sealed_name, id, now)?;
            i.check_new_id(vid)?;
            i.write_body(id, content.len() as u64, media_type, &version, &mut source, vid, now)
        })?;
        Ok(id)
    }

    /// Makes an older version the current one; the next write starts a
    /// branch from it. A version in the trash cannot become the current one
    /// (`IN_TRASH`). Nothing changes if it already is the current one.
    pub fn set_head(&self, file: Id, to: Id) -> Result<()> {
        self.change(|i, now| {
            let n = i.file(file)?;
            let v = i.version_of(&n, to)?;
            i.check_writable(&n)?;
            if v.is_deleted() {
                return Err(fail(Code::InTrash, format!("version {to} is in the trash")));
            }
            if n.head == Some(to) {
                return Ok(());
            }
            i.modify(file, "head_version_id = ?, updated_at = ?", &[&to, &now])
        })
    }

    /// Writes the content and media type of the old version `to` again, as a
    /// new version on top of the current one, and returns the new version's
    /// ID. The old version may be in the trash. The copy of a sealed version
    /// is sealed, which needs the container unlocked.
    pub fn revert(&self, file: Id, to: Id, options: VersionOptions) -> Result<Id> {
        let mut note = options;
        self.insert_new(|i, vid, now| {
            note.check()?;
            let n = i.file(file)?;
            let old = i.version_of(&n, to)?;
            i.check_writable(&n)?;
            note.sealed = old.sealed;
            if old.sealed {
                i.require_key()?;
            }
            let label = i.next_label(&n)?;
            i.add_version(&n, vid, &label, &old.hash, &old.media_type, &note, now)?;
            i.prune(file)
        })
    }

    /// The content of a file's current version; `None` if the file has no
    /// content yet.
    pub fn read(&self, file: Id) -> Result<Option<Vec<u8>>> {
        self.view(|i| {
            let n = i.file(file)?;
            let Some(head) = n.head else {
                return Ok(None);
            };
            let v = i.version_of(&n, head)?;
            i.read_blob(&v).map(Some)
        })
    }

    /// The content of one version of a file.
    pub fn read_version(&self, file: Id, version: Id) -> Result<Vec<u8>> {
        self.view(|i| {
            let n = i.file(file)?;
            let v = i.version_of(&n, version)?;
            i.read_blob(&v)
        })
    }

    /// One version, or `NOT_FOUND`.
    pub fn version(&self, id: Id) -> Result<Version> {
        self.guard().version(id)
    }

    /// All versions of a file, oldest first; versions made in the same
    /// millisecond in the order of their IDs.
    pub fn versions(&self, file: Id) -> Result<Vec<Version>> {
        self.view(|i| {
            i.file(file)?;
            i.versions(&format!("{VERSION_SELECT} WHERE v.node_id = ? ORDER BY v.created_at, v.id"), [file])
        })
    }
}

impl Inner {
    /// What [`Container::write`] does with the new version's ID inside its
    /// transaction.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn write_body(
        &self,
        file: Id,
        size: u64,
        media_type: &str,
        note: &VersionOptions,
        source: &mut dyn ContentSource,
        vid: Id,
        now: i64,
    ) -> Result<()> {
        let n = self.check_write(file, media_type, note)?;
        let label = self.next_label(&n)?;
        let hash = source.hash(self, note.sealed)?;
        let key = if note.sealed { Some(self.key()?) } else { None };
        self.store_blob(&hash, size, source, key)?;
        self.add_version(&n, vid, &label, &hash, media_type, note, now)?;
        self.prune(file)
    }

    /// The checks of a write after the new ID's; returns the file.
    pub(crate) fn check_write(&self, file: Id, media_type: &str, note: &VersionOptions) -> Result<Node> {
        if !valid_media_type(media_type) {
            return Err(fail(Code::InvalidMediaType, "invalid media type"));
        }
        note.check()?;
        let n = self.file(file)?;
        self.check_writable(&n)?;
        if note.sealed {
            self.require_key()?;
        }
        Ok(n)
    }

    /// The first checks of every content operation: the node exists and is a
    /// file.
    pub(crate) fn file(&self, id: Id) -> Result<Node> {
        let n = self.existing(id)?;
        if !n.is_file() {
            return Err(fail(Code::NotAFile, format!("node {id} is not a file")));
        }
        Ok(n)
    }

    /// The version `id` of the file `n`, or `NOT_FOUND`.
    pub(crate) fn version_of(&self, n: &Node, id: Id) -> Result<Version> {
        let v = self.version(id)?;
        if v.file != n.id {
            return Err(fail(Code::NotFound, format!("no version {id} of {}", n.id)));
        }
        Ok(v)
    }

    /// The last checks of every content change: outside the trash and
    /// writable.
    pub(crate) fn check_writable(&self, n: &Node) -> Result<()> {
        if self.in_trash(n.id)? {
            return Err(fail(Code::InTrash, "the file is in the trash"));
        }
        if !n.is_writable {
            return Err(fail(Code::NotWritable, format!("file {} is read-only", n.id)));
        }
        Ok(())
    }

    /// One version, or `NOT_FOUND`.
    pub(crate) fn version(&self, id: Id) -> Result<Version> {
        let found = self.versions(&format!("{VERSION_SELECT} WHERE v.id = ?"), [id])?;
        found.into_iter().next().ok_or_else(|| fail(Code::NotFound, format!("no version {id}")))
    }

    /// Stores content of `size` bytes once per hash, in chunks of the
    /// container's chunk size, each sealed on its own with `key` if given.
    pub(crate) fn store_blob(
        &self,
        hash: &ContentHash,
        size: u64,
        source: &mut dyn ContentSource,
        key: Option<&DataKey>,
    ) -> Result<()> {
        if self.flag("SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", [hash])? {
            return Ok(());
        }
        let encryption = key.is_some().then_some(CIPHER);
        let stored_size = i64::try_from(size).map_err(|_| fail(Code::Corrupt, "the content is too large"))?;
        self.conn.prepare_cached("INSERT INTO blobs (hash, size, encryption) VALUES (?, ?, ?)")?.execute(params![
            hash,
            stored_size,
            encryption
        ])?;
        let mut insert =
            self.conn.prepare_cached("INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)")?;
        let mut seq: i64 = 0;
        source.chunks(self, self.chunk_size, &mut |chunk| {
            let data = match key {
                Some(k) => self.seal_for(k, &chunk_context(hash, seq), chunk)?,
                None => chunk.to_vec(),
            };
            insert.execute(params![hash, seq, chunk.len() as i64, data])?;
            seq += 1;
            Ok(())
        })
    }

    /// The checks of every read of `v`'s content; returns whether it is
    /// sealed: content this library can read (`UNSUPPORTED_VERSION`), and the
    /// key for sealed content (`LOCKED`).
    pub(crate) fn blob_of(&self, v: &Version) -> Result<bool> {
        let (compressed, sealed): (bool, bool) = self
            .conn
            .prepare_cached("SELECT compression IS NOT NULL, encryption IS NOT NULL FROM blobs WHERE hash = ?")?
            .query_row([v.hash], |r| Ok((r.get(0)?, r.get(1)?)))?;
        if compressed {
            return Err(fail(Code::UnsupportedVersion, "compressed content needs a newer version of this library"));
        }
        if sealed && self.key.is_none() {
            return Err(fail(Code::Locked, "the content is sealed and the container locked"));
        }
        Ok(sealed)
    }

    /// The stored data of chunk `seq` of the blob `hash`; `None` if there is
    /// no such chunk.
    pub(crate) fn chunk_data(&self, hash: &ContentHash, seq: i64) -> Result<Option<Vec<u8>>> {
        self.row("SELECT data FROM blob_chunks WHERE blob_hash = ? AND seq = ?", params![hash, seq], |r| {
            Ok(blob(r.get_ref(0)?)?.to_vec())
        })
    }

    /// Reads the content of `v` and checks it against its size and hash.
    pub(crate) fn read_blob(&self, v: &Version) -> Result<Vec<u8>> {
        // Reserve at most one maximal chunk up front: the stored size may be damaged.
        let mut out = Vec::with_capacity(v.size.min(MAX_CHUNK_SIZE) as usize);
        self.each_chunk(v, |data| {
            out.extend_from_slice(data);
            Ok(())
        })?;
        Ok(out)
    }

    /// Hands the content of `v` to `f` chunk by chunk and then checks it
    /// against its size and hash: `CORRUPT` after `f` saw what does not
    /// match, so a caller that keeps what it saw must drop it on an error.
    pub(crate) fn each_chunk(&self, v: &Version, mut f: impl FnMut(&[u8]) -> Result<()>) -> Result<()> {
        let sealed = self.blob_of(v)?;
        let key = if sealed { Some(self.key()?) } else { None };
        let mut stmt =
            self.conn.prepare_cached("SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq")?;
        let mut rows = stmt.query([v.hash])?;
        let mut got = Hasher::new(key.map(|k| &k.content[..]));
        let (mut i, mut total): (i64, u64) = (0, 0);
        while let Some(r) = rows.next()? {
            let (seq, size): (i64, i64) = (r.col(0)?, r.col(1)?);
            let data = open_chunk(key, &v.hash, seq, blob(r.get_ref(2)?)?)?;
            if seq != i || i64::try_from(data.len()) != Ok(size) {
                return Err(fail(Code::Corrupt, format!("chunk {i} of {} is damaged", v.hash)));
            }
            got.update(&data);
            total += data.len() as u64;
            f(&data)?;
            i += 1;
        }
        if total != v.size || got.finish() != v.hash {
            return Err(fail(Code::Corrupt, format!("content {} does not match its hash", v.hash)));
        }
        Ok(())
    }

    /// Adds the version `label` on top of the file's head and makes it the head.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn add_version(
        &self,
        file: &Node,
        vid: Id,
        label: &str,
        hash: &ContentHash,
        media_type: &str,
        note: &VersionOptions,
        now: i64,
    ) -> Result<()> {
        let comment = self.seal_text(note.sealed, &version_context("comment", vid), &note.comment)?;
        let created_by = self.seal_text(note.sealed, &version_context("created_by", vid), &note.created_by)?;
        self.conn
            .prepare_cached(
                "INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, \
                 created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            )?
            .execute(params![vid, file.id, file.head, label, hash, media_type, comment, created_by, now])?;
        if note.sealed {
            self.seal_previews(file.id)?;
        }
        self.modify(file.id, "head_version_id = ?, updated_at = ?", &[&vid, &now])
    }

    /// The version string of a new version on top of the file's head, or
    /// `VERSION_TOO_LONG` if it would not fit in 255 bytes.
    pub(crate) fn next_label(&self, file: &Node) -> Result<String> {
        let label = self.next_label_of(file)?;
        if label.len() > MAX_VERSION_BYTES {
            return Err(fail(Code::VersionTooLong, format!("version string longer than {MAX_VERSION_BYTES} bytes")));
        }
        Ok(label)
    }

    /// The head's string with its last number incremented if that was never
    /// used and the head has no child yet, else a new branch `head.b.1` with
    /// the smallest `b` no string starts with, counting the strings of
    /// hard-deleted versions too.
    fn next_label_of(&self, file: &Node) -> Result<String> {
        let Some(head) = file.head else {
            return Ok("1".into());
        };
        // looks up only the strings that could collide, in SQLite: reading
        // every version and tombstone of the file slowed down each write.
        // The versions' strings are indexed; the tombstones' are not, so
        // SQLite still steps through the file's tombstones.
        let parent_label: String = self
            .row("SELECT version FROM versions WHERE id = ? AND node_id = ?", [head, file.id], |r| r.col(0))?
            .unwrap_or_default();
        let has_child =
            self.flag("SELECT EXISTS (SELECT 1 FROM versions WHERE parent_id = ? AND node_id = ?)", [head, file.id])?;
        // as digits: the schema allows numbers beyond 64 bits
        let next = increment_label(&parent_label);
        // only `next` itself sorts from it to it with a NUL appended
        if !has_child && !self.label_used(file.id, &next, &format!("{next}\0"))? {
            return Ok(next);
        }
        for b in 1u64.. {
            // the strings that start with `prefix` sort from it to the same
            // with '/', the byte after '.', in its place
            let prefix = format!("{parent_label}.{b}.");
            if !self.label_used(file.id, &prefix, &format!("{parent_label}.{b}/"))? {
                return Ok(prefix + "1");
            }
        }
        unreachable!("there are fewer versions than numbers")
    }

    /// Whether a version of `file`, or a hard-deleted one (whose strings are
    /// never used again), has a string from `from` up to, not including,
    /// `to`, compared byte by byte.
    fn label_used(&self, file: Id, from: &str, to: &str) -> Result<bool> {
        self.flag(
            "SELECT EXISTS (SELECT 1 FROM versions WHERE node_id = ?1 AND version >= ?2 AND version < ?3) \
             OR EXISTS (SELECT 1 FROM tombstones WHERE node_id = ?1 AND version >= ?2 AND version < ?3)",
            params![file, from, to],
        )
    }
}

/// The content of chunk `seq` of the blob `hash` from its stored data: as
/// it is for plain content (`key` is `None`), else opened with `key`;
/// `CORRUPT` if it does not open.
pub(crate) fn open_chunk<'a>(
    key: Option<&DataKey>,
    hash: &ContentHash,
    seq: i64,
    data: &'a [u8],
) -> Result<Cow<'a, [u8]>> {
    let Some(k) = key else {
        return Ok(Cow::Borrowed(data));
    };
    open_with(&k.seal, &k.id, &chunk_context(hash, seq), data)
        .map(Cow::Owned)
        .ok_or_else(|| fail(Code::Corrupt, format!("chunk {seq} of {hash} does not open")))
}

/// The associated data of sealed chunk `seq` of the blob `hash`.
pub(crate) fn chunk_context(hash: &ContentHash, seq: i64) -> Vec<u8> {
    seal_context("blob_chunks.data", &[&hash.0, &seq.to_be_bytes()])
}

/// Adds one to the last number of a version string, as digits.
pub(crate) fn increment_label(label: &str) -> String {
    let start = label.rfind('.').map_or(0, |i| i + 1);
    let mut digits = label.as_bytes()[start..].to_vec();
    let mut i = digits.len();
    loop {
        if i == 0 {
            digits.insert(0, b'1');
            break;
        }
        i -= 1;
        if digits[i] == b'9' {
            digits[i] = b'0';
        } else {
            digits[i] += 1;
            break;
        }
    }
    format!("{}{}", &label[..start], String::from_utf8_lossy(&digits))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn increments_labels() {
        for (a, b) in
            [("1", "2"), ("9", "10"), ("1.2.99", "1.2.100"), ("99999999999999999999", "100000000000000000000")]
        {
            assert_eq!(increment_label(a), b);
        }
    }
}
