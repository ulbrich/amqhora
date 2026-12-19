//! Content and versions. The checks, and their order, follow
//! `spec/Amqhora/Content.lean` (SPECIFICATION 3.3).

use std::borrow::Cow;
use std::io::Read;

use sha2::{Digest, Sha256};

use crate::container::{Container, Inner};
use crate::encryption::{CIPHER, DataKey, Hasher, mac, open_with, seal_context};
use crate::error::{Code, Db, Error, Result, fail};
use crate::id::{ContentHash, Id, OptionSql};
use crate::node::{Kind, Node};
use crate::options::MAX_CHUNK_SIZE;
use crate::rows::{RowExt, VERSION_SELECT, blob, compressed_col, sealed_col, version_context};
use crate::streaming::WriteTx;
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

/// Whether a new version's content, comment and author are sealed
/// (SPECIFICATION 2.11). Sealing is sticky: by default a new version is
/// sealed like the file's current version, so writing over sealed content
/// needs the key instead of storing the new content plain.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Sealing {
    /// Sealed if the file's current version is; plain for a file without
    /// content. [`Container::revert`] also seals the copy of a sealed
    /// version.
    #[default]
    LikeCurrent,
    /// Always sealed, and so are the file's previews.
    Sealed,
    /// Always plain, also over sealed content: the way to unseal a file.
    Plain,
}

impl Sealing {
    /// Whether a version is sealed, given whether the version it is like
    /// is.
    pub(crate) fn resolve(self, current: bool) -> bool {
        match self {
            Sealing::LikeCurrent => current,
            Sealing::Sealed => true,
            Sealing::Plain => false,
        }
    }

    /// The explicit choice of a resolved one.
    pub(crate) fn of(sealed: bool) -> Self {
        if sealed { Sealing::Sealed } else { Sealing::Plain }
    }
}

/// The media type of a new version when [`VersionOptions::media_type`] gives
/// none and the file has no current version.
pub(crate) const DEFAULT_MEDIA_TYPE: &str = "application/octet-stream";

/// The content of a new version: bytes in memory, or a reader that is read
/// to its end, chunk by chunk, so that the content never has to fit in
/// memory. `&[u8]`, `&Vec<u8>` and `&[u8; N]` convert into it;
/// [`Content::stream`] wraps a reader.
pub enum Content<'a> {
    /// Content in memory.
    Bytes(&'a [u8]),
    /// Content read from a reader until its end.
    Stream(Box<dyn Read + 'a>),
}

impl<'a> Content<'a> {
    /// Content read from `reader` until its end.
    pub fn stream(reader: impl Read + 'a) -> Self {
        Content::Stream(Box::new(reader))
    }
}

impl std::fmt::Debug for Content<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Content::Bytes(b) => f.debug_tuple("Bytes").field(&b.len()).finish(),
            Content::Stream(_) => f.debug_tuple("Stream").finish_non_exhaustive(),
        }
    }
}

impl<'a> From<&'a [u8]> for Content<'a> {
    fn from(b: &'a [u8]) -> Self {
        Content::Bytes(b)
    }
}

impl<'a> From<&'a Vec<u8>> for Content<'a> {
    fn from(b: &'a Vec<u8>) -> Self {
        Content::Bytes(b)
    }
}

impl<'a, const N: usize> From<&'a [u8; N]> for Content<'a> {
    fn from(b: &'a [u8; N]) -> Self {
        Content::Bytes(b)
    }
}

/// The function [`VersionOptions::transaction`] runs.
pub(crate) type Transaction<'a> = Box<dyn FnOnce(&WriteTx<'_>) -> Result<()> + 'a>;

/// Optional fields of a new version, and what runs in its transaction.
#[derive(Default)]
pub struct VersionOptions<'a> {
    pub(crate) media_type: Option<String>,
    pub(crate) comment: String,
    pub(crate) created_by: String,
    pub(crate) sealing: Sealing,
    pub(crate) transaction: Option<Transaction<'a>>,
}

impl std::fmt::Debug for VersionOptions<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("VersionOptions")
            .field("media_type", &self.media_type)
            .field("comment", &self.comment)
            .field("created_by", &self.created_by)
            .field("sealing", &self.sealing)
            .field("transaction", &self.transaction.is_some())
            .finish()
    }
}

impl<'a> VersionOptions<'a> {
    /// The media type of the file's current version, no comment, no
    /// author, sealed like the current version, nothing else in the
    /// transaction.
    pub fn new() -> Self {
        Self::default()
    }

    /// The new version's media type, e.g. `text/plain; charset=utf-8`
    /// (`INVALID_MEDIA_TYPE` if it is not a valid one). Without it, the new
    /// version takes the media type of the file's current version when it
    /// is made, and `application/octet-stream` for a file without content.
    pub fn media_type(mut self, s: impl Into<String>) -> Self {
        self.media_type = Some(s.into());
        self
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

    /// How the new version is sealed; [`Sealing::LikeCurrent`] by default.
    /// A sealed version needs the container unlocked: `NOT_ENCRYPTED`
    /// without any key, `LOCKED`.
    pub fn sealing(mut self, sealing: Sealing) -> Self {
        self.sealing = sealing;
        self
    }

    /// Runs `f` in the transaction that makes the version, after it: what
    /// `f` writes through its [`WriteTx`] commits with the version, or
    /// neither does. [`WriteTx::file`] and [`WriteTx::version`] give the
    /// IDs of the file and the new version. An error from `f` rolls the
    /// version back (and a new file with it) and is returned; get a value
    /// out through what `f` captures. A call of its [`WriteTx`] that fails
    /// fails the write with its error even if `f` catches it
    /// ([`WriteTx::execute`]). `f` must not call the container,
    /// whose lock it runs under; [`WriteTx`] offers what it can do instead.
    /// A call on the container from `f`'s thread fails with
    /// [`Error::InvalidArgument`], and so does the write, even if `f`
    /// ignores the error; a call from another thread that `f` waits for
    /// cannot be told apart from any other caller, and waits for the lock
    /// forever.
    pub fn transaction(mut self, f: impl FnOnce(&WriteTx<'_>) -> Result<()> + 'a) -> Self {
        self.transaction = Some(Box::new(f));
        self
    }

    /// Whether the comment and author fit their limits.
    fn valid_text(&self) -> bool {
        self.comment.len() <= MAX_COMMENT_BYTES && self.created_by.len() <= MAX_CREATED_BY_BYTES
    }
}

/// How [`Container::create_file`] creates a file: whether its name is
/// sealed, and optionally its first content with the options of the first
/// version.
#[derive(Debug, Default)]
pub struct FileOptions<'a> {
    pub(crate) sealed_name: bool,
    pub(crate) content: Option<Content<'a>>,
    pub(crate) version: Option<VersionOptions<'a>>,
}

impl<'a> FileOptions<'a> {
    /// A plain name, no content.
    pub fn new() -> Self {
        Self::default()
    }

    /// Seals the new file's name, and every later one: it needs the
    /// container unlocked (`NOT_ENCRYPTED` without any key, `LOCKED`).
    pub fn sealed_name(mut self, sealed: bool) -> Self {
        self.sealed_name = sealed;
        self
    }

    /// The file's first content, which becomes its first version and its
    /// current one: bytes, or a [`Content::stream`].
    pub fn content(mut self, content: impl Into<Content<'a>>) -> Self {
        self.content = Some(content.into());
        self
    }

    /// The options of the first version, which need [`FileOptions::content`]:
    /// without content, [`Container::create_file`] refuses them with
    /// [`Error::InvalidArgument`]. Without a media type, the first version
    /// is `application/octet-stream`.
    pub fn version(mut self, options: VersionOptions<'a>) -> Self {
        self.version = Some(options);
        self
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

/// The content of a revert: the old version's blob, or its content to be
/// stored again in the other form.
enum Reverted {
    Stored(ContentHash),
    Again(Vec<u8>),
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
    /// Creates a file in `parent` and returns its ID. Without
    /// [`FileOptions::content`] the file has no content and no version yet;
    /// [`Container::write`] adds content. With content, the file and its
    /// first version are made in one transaction, which also runs the first
    /// version's [`VersionOptions::transaction`]: the checks of creating the
    /// file, then those of writing it, in that order (SPECIFICATION 3.3,
    /// `create_file_with_content`); if any fails, there is no new file. The
    /// first version is the file's current one.
    ///
    /// Content from a [`Content::stream`] is read as [`Container::write`]
    /// reads it: the checks run before the first byte is read and again
    /// when the file is made, and an error of the reader leaves no file.
    /// The IDs of the file and its version, and the time, are drawn once,
    /// before the first check.
    ///
    /// [`FileOptions::version`] without content is
    /// [`Error::InvalidArgument`], so that its transaction is never
    /// skipped.
    pub fn create_file(&self, parent: Id, name: &str, options: FileOptions<'_>) -> Result<Id> {
        let FileOptions { sealed_name, content, version } = options;
        match content {
            None => {
                if version.is_some() {
                    return Err(Error::InvalidArgument("version options for a file without content".into()));
                }
                self.insert_new(|i, id, now| {
                    let plan = i.check_create(Kind::File, id, parent, name, sealed_name)?;
                    i.apply_create(&plan, now)
                })
            }
            Some(Content::Bytes(content)) => {
                self.create_file_with_bytes(parent, name, sealed_name, content, version.unwrap_or_default())
            }
            Some(Content::Stream(reader)) => {
                self.create_file_from(parent, name, sealed_name, reader, version.unwrap_or_default())
            }
        }
    }

    /// Stores new content as a new version on top of the file's current one,
    /// which it becomes, and returns the new version's ID. The version's
    /// [`VersionOptions::transaction`] runs in the transaction that makes
    /// it.
    ///
    /// Content from a [`Content::stream`] is read until its end, chunk by
    /// chunk, so it never has to fit in memory. The checks run before the
    /// first byte is read and again when the version is made; until then
    /// the content waits in a temporary table of this container's
    /// connection, and other operations can run. Sealed content waits there
    /// sealed with a throw-away key of this call from the operating system,
    /// since temporary tables can reach the disk; the key and what it seals
    /// are never stored, so staging draws nothing from the container's
    /// random source. Whether it is sealed is decided by the first run of
    /// the checks: with [`Sealing::LikeCurrent`], like the version that is
    /// current then. The media type, if [`VersionOptions::media_type`]
    /// gives none, is decided when the version is made. If the data key
    /// changes meanwhile, sealed content fails with `LOCKED`. An error of
    /// the reader is returned as [`Error::Io`], unless it holds an
    /// [`Error`] of this library, as the errors of a
    /// [`ContentReader`](crate::ContentReader) do: then that error is
    /// returned, with its code. The ID of the version and the time are
    /// drawn once, before the first check.
    pub fn write<'c>(&self, file: Id, content: impl Into<Content<'c>>, options: VersionOptions<'_>) -> Result<Id> {
        match content.into() {
            Content::Bytes(content) => self.write_bytes(file, content, options),
            Content::Stream(reader) => self.write_from(file, reader, options),
        }
    }

    /// [`Container::write`] of content in memory.
    fn write_bytes(&self, file: Id, content: &[u8], mut options: VersionOptions<'_>) -> Result<Id> {
        let then = options.transaction.take();
        // outside the lock: hashing takes time (sealed content is hashed with its key under the lock)
        let sum: [u8; 32] = Sha256::digest(content).into();
        let mut source = Bytes { content, sum };
        self.insert_new(|i, vid, now| {
            let plan = i.check_write(vid, file, options.media_type.as_deref(), &options)?;
            i.apply_write(&plan, content.len() as u64, &mut source, now)?;
            self.run_then(i, now, file, vid, then)
        })
    }

    /// [`Container::create_file`] with content in memory.
    fn create_file_with_bytes(
        &self,
        parent: Id,
        name: &str,
        sealed_name: bool,
        content: &[u8],
        mut version: VersionOptions<'_>,
    ) -> Result<Id> {
        let then = version.transaction.take();
        // outside the lock: hashing takes time (sealed content is hashed with its key under the lock)
        let sum: [u8; 32] = Sha256::digest(content).into();
        let mut source = Bytes { content, sum };
        let mut inner = self.guard()?;
        let (id, vid, now) = (inner.ids.next_id(), inner.ids.next_id(), inner.now());
        inner.transaction(true, |i| {
            let (create, write) = i.check_create_file_with_content(id, vid, parent, name, sealed_name, &version)?;
            i.apply_create(&create, now)?;
            i.apply_write(&write, content.len() as u64, &mut source, now)?;
            self.run_then(i, now, id, vid, then)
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
    /// ID. The old version may be in the trash. With
    /// [`Sealing::LikeCurrent`], the default, the copy is sealed if the
    /// current or the old version is. Reading a sealed version and sealing
    /// the copy need the container unlocked. A copy in the other form than
    /// the old version's stores its content again, plain or sealed.
    ///
    /// The copy's media type is the old version's: options with a
    /// [`VersionOptions::media_type`] or a [`VersionOptions::transaction`]
    /// are [`Error::InvalidArgument`].
    pub fn revert(&self, file: Id, to: Id, options: VersionOptions<'_>) -> Result<Id> {
        if options.media_type.is_some() || options.transaction.is_some() {
            return Err(Error::InvalidArgument("revert takes no media type and no transaction".into()));
        }
        self.insert_new(|i, vid, now| match i.check_revert(vid, file, to, &options)? {
            (plan, Reverted::Stored(hash)) => {
                i.add_version(&plan, &hash, now)?;
                i.prune(file)
            }
            (plan, Reverted::Again(content)) => {
                let sum: [u8; 32] = Sha256::digest(&content).into();
                let mut source = Bytes { content: &content, sum };
                i.apply_write(&plan, content.len() as u64, &mut source, now)
            }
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
        media_type: Option<&'a str>,
        note: &'a VersionOptions<'_>,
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
        media_type: Option<&'a str>,
        note: &'a VersionOptions<'_>,
        check_key: impl FnOnce(Option<&DataKey>) -> Result<()>,
    ) -> Result<WritePlan<'a>> {
        self.check_new_id(vid)?; // ID_TAKEN, HARD_DELETED
        if let Some(m) = media_type {
            ensure!(valid_media_type(m), Code::InvalidMediaType, "invalid media type");
        }
        ensure!(note.valid_text(), Code::InvalidText, "comment or author too long");
        let n = self.file(file)?; // NOT_FOUND, NOT_A_FILE
        self.check_file_writable(&n)?; // IN_TRASH, NOT_WRITABLE
        let sealed = note.sealing.resolve(self.head_sealed(&n)?);
        let key = if sealed { Some(self.require_key()?) } else { None }; // NOT_ENCRYPTED, LOCKED
        check_key(key)?; // LOCKED
        let label = self.check_next_label(&n)?; // VERSION_TOO_LONG
        let media_type = match media_type {
            Some(m) => Cow::Borrowed(m),
            None => Cow::Owned(self.head_media_type(&n)?),
        };
        Ok(WritePlan {
            file,
            head: n.head,
            vid,
            label,
            media_type,
            comment: &note.comment,
            created_by: &note.created_by,
            key,
        })
    }

    /// The checks of [`Container::create_file`] with content: those of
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
        note: &'a VersionOptions<'_>,
    ) -> Result<(CreatePlan<'a>, WritePlan<'a>)> {
        let create = self.check_create(Kind::File, id, parent, name, sealed_name)?;
        ensure!(vid != id, Code::IdTaken, @vid, "ID {vid} is the new file's");
        self.check_new_id(vid)?; // ID_TAKEN, HARD_DELETED
        let media_type = note.media_type.as_deref().unwrap_or(DEFAULT_MEDIA_TYPE);
        ensure!(valid_media_type(media_type), Code::InvalidMediaType, "invalid media type");
        ensure!(note.valid_text(), Code::InvalidText, "comment or author too long");
        // a new file has no current version: like it is plain
        let key = if note.sealing.resolve(false) { Some(self.require_key()?) } else { None }; // NOT_ENCRYPTED, LOCKED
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

    /// The media type of the file `n`'s current version;
    /// `application/octet-stream` for a file without content.
    fn head_media_type(&self, n: &Node) -> Result<String> {
        let Some(head) = n.head else { return Ok(DEFAULT_MEDIA_TYPE.into()) };
        let found = self.row("SELECT media_type FROM versions WHERE id = ?", [head.sql()], |r| r.col(0))?;
        Ok(found.unwrap_or_else(|| DEFAULT_MEDIA_TYPE.into()))
    }

    /// Whether the current version of the file `n` is sealed; `false` for
    /// a file without content.
    fn head_sealed(&self, n: &Node) -> Result<bool> {
        let Some(head) = n.head else { return Ok(false) };
        self.flag(
            "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash \
             WHERE v.id = ? AND b.encryption IS NOT NULL)",
            [head.sql()],
        )
    }

    /// The checks of [`Container::revert`], in the order of SPECIFICATION
    /// 3.3, `revert`; returns the new version and the content it takes.
    fn check_revert<'a>(
        &'a self,
        vid: Id,
        file: Id,
        to: Id,
        note: &'a VersionOptions<'_>,
    ) -> Result<(WritePlan<'a>, Reverted)> {
        self.check_new_id(vid)?; // ID_TAKEN, HARD_DELETED
        ensure!(note.valid_text(), Code::InvalidText, "comment or author too long");
        let n = self.file(file)?; // NOT_FOUND, NOT_A_FILE
        let old =
            need!(self.find_version(to)?.filter(|v| v.file == file), Code::NotFound, @to, "no version {to} of {file}");
        self.check_file_writable(&n)?; // IN_TRASH, NOT_WRITABLE
        let sealed = note.sealing.resolve(self.head_sealed(&n)? || old.sealed);
        let key = if old.sealed || sealed { Some(self.require_key()?) } else { None }; // NOT_ENCRYPTED, LOCKED
        let label = self.check_next_label(&n)?; // VERSION_TOO_LONG
        // the content in the other form is stored again, as a write stores it
        let content =
            if sealed == old.sealed { Reverted::Stored(old.hash) } else { Reverted::Again(self.read_blob(&old)?) };
        let key = if sealed { key } else { None };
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
        Ok((plan, content))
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
        let (compressed, sealed) = self
            .row("SELECT compression, encryption FROM blobs WHERE hash = ?", [v.hash.sql()], |r| {
                Ok((compressed_col(r, 0)?, sealed_col(r, 1)?))
            })?
            .ok_or_else(|| fail(Code::Corrupt, format!("the content of version {} is missing", v.id)))?;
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
