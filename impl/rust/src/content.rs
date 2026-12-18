//! Content and versions. The checks, and their order, follow
//! `spec/Amqhora/Content.lean` (SPECIFICATION 3.3).

use std::borrow::Cow;

use sha2::{Digest, Sha256};

use crate::container::{Container, Inner};
use crate::encryption::{CIPHER, DataKey, Hasher, mac, open_with, seal_context};
use crate::error::{Code, Db, Error, Result, fail};
use crate::id::{ContentHash, Id, OptionSql};
use crate::node::{Kind, Node};
use crate::options::{MAX_CHUNK_SIZE, NodeOptions};
use crate::rows::{RowExt, VERSION_SELECT, blob, version_context};
use crate::tree::CreatePlan;
use crate::validation::{MAX_COMMENT_BYTES, MAX_CREATED_BY_BYTES, MAX_VERSION_BYTES, valid_media_type};

/// One version of a file. Once written, only `deleted_at` (and, when
/// pruning, `parent`) can change. Times are Unix milliseconds, UTC.
#[derive(Clone, Debug, PartialEq, Eq)]
#[non_exhaustive]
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

    /// Whether the comment and author fit their limits.
    fn valid_text(&self) -> bool {
        self.comment.len() <= MAX_COMMENT_BYTES && self.created_by.len() <= MAX_CREATED_BY_BYTES
    }
}

/// Where the content of a new version comes from: its hash, taken after the
/// checks, and its chunks, read only if the content is not stored yet.
pub(crate) trait ContentSource {
    /// The hash of the plain content: keyed with `key`'s content key if the
    /// content is to be sealed with it.
    fn hash(&mut self, key: Option<&DataKey>) -> Result<ContentHash>;
    /// Gives the content in chunks of `chunk_size` bytes.
    fn chunks(&mut self, inner: &Inner, chunk_size: usize, emit: &mut dyn FnMut(&[u8]) -> Result<()>) -> Result<()>;
}

/// Content in memory whose SHA-256 is known. The SHA-256 is taken before
/// the lock; the hash of content to be sealed is its HMAC with the data
/// key's content key, which only the transaction knows, so [`Bytes::hash`]
/// computes that one under the lock, and `sum` goes unused.
pub(crate) struct Bytes<'a> {
    pub(crate) content: &'a [u8],
    pub(crate) sum: [u8; 32],
}

impl ContentSource for Bytes<'_> {
    fn hash(&mut self, key: Option<&DataKey>) -> Result<ContentHash> {
        Ok(ContentHash(match key {
            Some(k) => mac(&k.content, self.content),
            None => self.sum,
        }))
    }

    fn chunks(&mut self, _: &Inner, chunk_size: usize, emit: &mut dyn FnMut(&[u8]) -> Result<()>) -> Result<()> {
        self.content.chunks(chunk_size).try_for_each(emit)
    }
}

/// A new version, as [`Inner::check_write`] accepts it: everything the
/// writes need.
pub(crate) struct WritePlan<'a> {
    pub(crate) file: Id,
    /// The file's current version, the new one's parent.
    head: Option<Id>,
    pub(crate) vid: Id,
    label: String,
    media_type: Cow<'a, str>,
    comment: &'a str,
    created_by: &'a str,
    /// The data key, if the version is sealed.
    pub(crate) key: Option<&'a DataKey>,
}

impl Container {
    /// Stores new content as a new version on top of the file's current one,
    /// which it becomes, and returns the new version's ID.
    pub fn write(&self, file: Id, content: &[u8], media_type: &str, options: VersionOptions) -> Result<Id> {
        // outside the lock: hashing takes time (sealed content is hashed with its key under the lock)
        let sum: [u8; 32] = Sha256::digest(content).into();
        let mut source = Bytes { content, sum };
        self.insert_new(|i, vid, now| {
            let plan = i.check_write(vid, file, media_type, &options)?;
            i.apply_write(&plan, content.len() as u64, &mut source, now)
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
        // outside the lock: hashing takes time (sealed content is hashed with its key under the lock)
        let sum: [u8; 32] = Sha256::digest(content).into();
        let mut source = Bytes { content, sum };
        let mut inner = self.guard()?;
        let (id, vid, now) = (inner.ids.next_id(), inner.ids.next_id(), inner.now());
        inner.transaction(true, |i| {
            let (create, write) =
                i.check_create_file_with_content(id, vid, parent, name, node.sealed_name, media_type, &version)?;
            i.apply_create(&create, now)?;
            i.apply_write(&write, content.len() as u64, &mut source, now)
        })?;
        Ok(id)
    }

    /// Makes an older version the current one; the next write starts a
    /// branch from it. A version in the trash cannot become the current one
    /// (`IN_TRASH`). Nothing changes if it already is the current one.
    pub fn set_head(&self, file: Id, to: Id) -> Result<()> {
        self.change(|i, now| {
            if i.check_set_head(file, to)? {
                i.modify(file, "head_version_id = ?, updated_at = ?", &[to.sql(), &now])?;
            }
            Ok(())
        })
    }

    /// Writes the content and media type of the old version `to` again, as a
    /// new version on top of the current one, and returns the new version's
    /// ID. The old version may be in the trash. The copy of a sealed version
    /// is sealed, which needs the container unlocked.
    pub fn revert(&self, file: Id, to: Id, options: VersionOptions) -> Result<Id> {
        self.insert_new(|i, vid, now| {
            let (plan, hash) = i.check_revert(vid, file, to, &options)?;
            i.add_version(&plan, &hash, now)?;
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
        self.view(|i| i.version(id))
    }

    /// All versions of a file, oldest first; versions made in the same
    /// millisecond in the order of their IDs.
    pub fn versions(&self, file: Id) -> Result<Vec<Version>> {
        self.view(|i| {
            i.file(file)?;
            i.versions(&format!("{VERSION_SELECT} WHERE v.node_id = ? ORDER BY v.created_at, v.id"), [file.sql()])
        })
    }
}

impl Inner {
    /// The checks of [`Container::write`], in the order of SPECIFICATION
    /// 3.3, `write`.
    pub(crate) fn check_write<'a>(
        &'a self,
        vid: Id,
        file: Id,
        media_type: &'a str,
        note: &'a VersionOptions,
    ) -> Result<WritePlan<'a>> {
        self.check_write_keyed(vid, file, media_type, note, |_| Ok(()))
    }

    /// [`Inner::check_write`] with `check_key`, a further check of the data
    /// key the content is to be sealed with (`LOCKED`), where SPECIFICATION
    /// 3.3 puts it: right after the key is required, before
    /// `VERSION_TOO_LONG`.
    pub(crate) fn check_write_keyed<'a>(
        &'a self,
        vid: Id,
        file: Id,
        media_type: &'a str,
        note: &'a VersionOptions,
        check_key: impl FnOnce(Option<&DataKey>) -> Result<()>,
    ) -> Result<WritePlan<'a>> {
        self.check_new_id(vid)?; // ID_TAKEN, HARD_DELETED
        ensure!(valid_media_type(media_type), Code::InvalidMediaType, "invalid media type");
        ensure!(note.valid_text(), Code::InvalidText, "comment or author too long");
        let n = self.file(file)?; // NOT_FOUND, NOT_A_FILE
        self.check_file_writable(&n)?; // IN_TRASH, NOT_WRITABLE
        let key = if note.sealed { Some(self.require_key()?) } else { None }; // NOT_ENCRYPTED, LOCKED
        check_key(key)?; // LOCKED
        let label = self.check_next_label(&n)?; // VERSION_TOO_LONG
        Ok(WritePlan {
            file,
            head: n.head,
            vid,
            label,
            media_type: Cow::Borrowed(media_type),
            comment: &note.comment,
            created_by: &note.created_by,
            key,
        })
    }

    /// The checks of [`Container::create_file_with_content`]: those of
    /// creating the file, then those of writing it, in the order of
    /// SPECIFICATION 3.3, `create_file_with_content`. Of the checks of the
    /// file itself, none can fail: it is new, a file, writable, and its
    /// folder is not in the trash.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn check_create_file_with_content<'a>(
        &'a self,
        id: Id,
        vid: Id,
        parent: Id,
        name: &'a str,
        sealed_name: bool,
        media_type: &'a str,
        note: &'a VersionOptions,
    ) -> Result<(CreatePlan<'a>, WritePlan<'a>)> {
        let create = self.check_create(Kind::File, id, parent, name, sealed_name)?;
        ensure!(vid != id, Code::IdTaken, @vid, "ID {vid} is the new file's");
        self.check_new_id(vid)?; // ID_TAKEN, HARD_DELETED
        ensure!(valid_media_type(media_type), Code::InvalidMediaType, "invalid media type");
        ensure!(note.valid_text(), Code::InvalidText, "comment or author too long");
        let key = if note.sealed { Some(self.require_key()?) } else { None }; // NOT_ENCRYPTED, LOCKED
        let write = WritePlan {
            file: id,
            head: None,
            vid,
            label: "1".into(),
            media_type: Cow::Borrowed(media_type),
            comment: &note.comment,
            created_by: &note.created_by,
            key,
        };
        Ok((create, write))
    }

    /// Writes a version [`Inner::check_write`] accepted: stores the content
    /// (sealed: draws the nonces of its chunks), adds the version and prunes.
    pub(crate) fn apply_write(
        &self,
        p: &WritePlan<'_>,
        size: u64,
        source: &mut dyn ContentSource,
        now: i64,
    ) -> Result<()> {
        let hash = source.hash(p.key)?;
        self.store_blob(&hash, size, source, p.key)?;
        self.add_version(p, &hash, now)?;
        self.prune(p.file)
    }

    /// The checks of [`Container::set_head`], in the order of SPECIFICATION
    /// 3.3, `set_head`; returns whether the head changes.
    fn check_set_head(&self, file: Id, to: Id) -> Result<bool> {
        let n = self.file(file)?; // NOT_FOUND, NOT_A_FILE
        let v =
            need!(self.find_version(to)?.filter(|v| v.file == file), Code::NotFound, @to, "no version {to} of {file}");
        self.check_file_writable(&n)?; // IN_TRASH, NOT_WRITABLE
        ensure!(!v.is_deleted(), Code::InTrash, @to, "version {to} is in the trash");
        Ok(n.head != Some(to))
    }

    /// The checks of [`Container::revert`], in the order of SPECIFICATION
    /// 3.3, `revert`; returns the new version and the content it takes.
    fn check_revert<'a>(
        &'a self,
        vid: Id,
        file: Id,
        to: Id,
        note: &'a VersionOptions,
    ) -> Result<(WritePlan<'a>, ContentHash)> {
        self.check_new_id(vid)?; // ID_TAKEN, HARD_DELETED
        ensure!(note.valid_text(), Code::InvalidText, "comment or author too long");
        let n = self.file(file)?; // NOT_FOUND, NOT_A_FILE
        let old =
            need!(self.find_version(to)?.filter(|v| v.file == file), Code::NotFound, @to, "no version {to} of {file}");
        self.check_file_writable(&n)?; // IN_TRASH, NOT_WRITABLE
        let key = if old.sealed { Some(self.require_key()?) } else { None }; // NOT_ENCRYPTED, LOCKED
        let label = self.check_next_label(&n)?; // VERSION_TOO_LONG
        let plan = WritePlan {
            file,
            head: n.head,
            vid,
            label,
            media_type: Cow::Owned(old.media_type),
            comment: &note.comment,
            created_by: &note.created_by,
            key,
        };
        Ok((plan, old.hash))
    }

    /// The checks of a change of the file `n`'s content: outside the trash
    /// (`IN_TRASH`) and writable (`NOT_WRITABLE`).
    fn check_file_writable(&self, n: &Node) -> Result<()> {
        let file = n.id;
        ensure!(!self.in_trash(file)?, Code::InTrash, @file, "the file is in the trash");
        ensure!(n.is_writable, Code::NotWritable, @file, "file {file} is read-only");
        Ok(())
    }

    /// The string of a new version on top of the file `n`'s current one:
    /// `VERSION_TOO_LONG` over 255 bytes.
    fn check_next_label(&self, n: &Node) -> Result<String> {
        let label = self.next_label(n)?;
        let too_long = label.len() > MAX_VERSION_BYTES;
        let file = n.id;
        ensure!(!too_long, Code::VersionTooLong, @file, "version string longer than {MAX_VERSION_BYTES} bytes");
        Ok(label)
    }

    /// The node `id`, which must be a file: `NOT_FOUND`, `NOT_A_FILE`. The
    /// first checks of reading content.
    pub(crate) fn file(&self, id: Id) -> Result<Node> {
        let n = self.existing(id)?;
        ensure!(n.is_file(), Code::NotAFile, @id, "node {id} is not a file");
        Ok(n)
    }

    /// The version `id` of the file `n`, or `NOT_FOUND`.
    pub(crate) fn version_of(&self, n: &Node, id: Id) -> Result<Version> {
        Ok(need!(self.find_version(id)?.filter(|v| v.file == n.id), Code::NotFound, @id, "no version {id} of {}", n.id))
    }

    /// One version; `None` if there is none.
    pub(crate) fn find_version(&self, id: Id) -> Result<Option<Version>> {
        Ok(self.versions(&format!("{VERSION_SELECT} WHERE v.id = ?"), [id.sql()])?.into_iter().next())
    }

    /// One version, or `NOT_FOUND`.
    pub(crate) fn version(&self, id: Id) -> Result<Version> {
        Ok(need!(self.find_version(id)?, Code::NotFound, @id, "no version {id}"))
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
        if self.flag("SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", [hash.sql()])? {
            return Ok(());
        }
        let encryption = key.is_some().then_some(CIPHER);
        let stored_size = i64::try_from(size).map_err(|_| Error::InvalidArgument("the content is too large".into()))?;
        self.conn
            .prepare_cached("INSERT INTO blobs (hash, size, encryption) VALUES (?, ?, ?)")
            .db()?
            .execute(params![hash, stored_size, encryption])
            .db()?;
        let mut insert = self
            .conn
            .prepare_cached("INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)")
            .db()?;
        let mut seq: i64 = 0;
        source.chunks(self, self.chunk_size, &mut |chunk| {
            let data = match key {
                Some(k) => self.seal_for(k, &chunk_context(hash, seq), chunk)?,
                None => chunk.to_vec(),
            };
            insert.execute(params![hash, seq, chunk.len() as i64, data]).db()?;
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
            .prepare_cached("SELECT compression IS NOT NULL, encryption IS NOT NULL FROM blobs WHERE hash = ?")
            .db()?
            .query_row([v.hash.sql()], |r| Ok((r.get(0)?, r.get(1)?)))
            .db()?;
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
            Ok(blob(r.get_ref(0).db()?)?.to_vec())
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
        let mut stmt = self
            .conn
            .prepare_cached("SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq")
            .db()?;
        let mut rows = stmt.query([v.hash.sql()]).db()?;
        let mut got = Hasher::new(key.map(|k| &k.content[..]));
        let (mut i, mut total): (i64, u64) = (0, 0);
        while let Some(r) = rows.next().db()? {
            let (seq, size): (i64, i64) = (r.col(0)?, r.col(1)?);
            let data = open_chunk(key, &v.hash, seq, blob(r.get_ref(2).db()?)?)?;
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

    /// Adds the planned version on top of the file's head, with the content
    /// `hash`, and makes it the head. A sealed version's comment and author
    /// are sealed (drawing their nonces), and the file's previews too.
    pub(crate) fn add_version(&self, p: &WritePlan<'_>, hash: &ContentHash, now: i64) -> Result<()> {
        let comment = self.seal_text(p.key, &version_context("comment", p.vid), p.comment)?;
        let created_by = self.seal_text(p.key, &version_context("created_by", p.vid), p.created_by)?;
        self.conn
            .prepare_cached(
                "INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, \
                 created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            )
            .db()?
            .execute(params![
                p.vid,
                p.file,
                p.head.sql(),
                p.label,
                hash,
                p.media_type.as_ref(),
                comment,
                created_by,
                now
            ])
            .db()?;
        if let Some(key) = p.key {
            self.seal_previews(p.file, key)?;
        }
        self.modify(p.file, "head_version_id = ?, updated_at = ?", &[p.vid.sql(), &now])
    }

    /// The version string of a new version on top of the file's head: the
    /// head's string with its last number incremented if that was never
    /// used and the head has no child yet, else a new branch `head.b.1` with
    /// the smallest `b` no string starts with, counting the strings of
    /// hard-deleted versions too.
    pub(crate) fn next_label(&self, file: &Node) -> Result<String> {
        let Some(head) = file.head else {
            return Ok("1".into());
        };
        // looks up only the strings that could collide, in SQLite: reading
        // every version and tombstone of the file slowed down each write.
        // The versions' strings are indexed; the tombstones' are not, so
        // SQLite still steps through the file's tombstones.
        let parent_label: String = self
            .row("SELECT version FROM versions WHERE id = ? AND node_id = ?", [head.sql(), file.id.sql()], |r| {
                r.col(0)
            })?
            .unwrap_or_default();
        let has_child = self.flag(
            "SELECT EXISTS (SELECT 1 FROM versions WHERE parent_id = ? AND node_id = ?)",
            [head.sql(), file.id.sql()],
        )?;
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
