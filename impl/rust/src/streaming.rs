//! Reading and writing content chunk by chunk, so that a large file never
//! has to fit in memory.

use std::io::{self, Read};
use std::sync::atomic::{AtomicU64, Ordering};

use chacha20poly1305::{AeadInOut, KeyInit, XChaCha20Poly1305, XNonce};
use zeroize::Zeroizing;

use crate::container::{Container, Inner};
use crate::content::{ContentSource, VersionOptions, open_chunk};
use crate::encryption::{Hasher, KEY_ID_SIZE};
use crate::error::{Code, Error, Result, fail};
use crate::exchange::fill;
use crate::id::{ContentHash, Id};
use crate::node::Kind;
use crate::options::NodeOptions;
use crate::rows::{RowExt, unsigned};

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
            let sizes = i.rows("SELECT size FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", [v.hash], |r| {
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
    /// waits there sealed with a throw-away key of this call, since temporary
    /// tables can reach the disk; staging draws nothing from the container's
    /// random source. If the data key changes meanwhile, sealed content fails
    /// with `LOCKED`. An error of `reader` is returned as [`Error::Io`].
    pub fn write_from(&self, file: Id, reader: impl Read, media_type: &str, options: VersionOptions) -> Result<Id> {
        // the chunk size the container checked when it was opened
        let (key, chunk_size) = self.view(|i| {
            i.check_write(file, media_type, &options)?;
            Ok((staging_key(i, &options)?, i.chunk_size))
        })?;
        let mut source = Staged::read(self, reader, key, chunk_size)?;
        let size = source.size;
        self.insert_new(|i, vid, now| i.write_body(file, size, media_type, &options, &mut source, vid, now))
    }

    /// [`Container::create_file_with_content`] with content read from
    /// `reader` until its end, chunk by chunk, as [`Container::write_from`]
    /// reads it. The checks of `create_file_with_content` run, in their
    /// order, before the first byte is read and again when the file is made;
    /// if either fails, or `reader` does, there is no new file. The IDs of
    /// the file and its version, and the time, are drawn once, before the
    /// first check.
    pub fn create_file_from(
        &self,
        parent: Id,
        name: &str,
        reader: impl Read,
        media_type: &str,
        node: NodeOptions,
        version: VersionOptions,
    ) -> Result<Id> {
        let (id, vid, now, key, chunk_size) = {
            let inner = self.guard();
            let (id, vid, now) = (inner.ids.next_id(), inner.ids.next_id(), inner.now());
            let key = inner.dry_run(|i| {
                i.check_new_id(id)?;
                i.create_body(Kind::File, parent, name, node.sealed_name, id, now)?;
                i.check_new_id(vid)?;
                i.check_write(id, media_type, &version)?;
                staging_key(i, &version)
            })?;
            (id, vid, now, key, inner.chunk_size)
        };
        let mut source = Staged::read(self, reader, key, chunk_size)?;
        let size = source.size;
        self.guard().transaction(true, |i| {
            i.check_new_id(id)?;
            i.create_body(Kind::File, parent, name, node.sealed_name, id, now)?;
            i.check_new_id(vid)?;
            i.write_body(id, size, media_type, &version, &mut source, vid, now)
        })?;
        Ok(id)
    }
}

/// The ID and content key of the data key that staged content is hashed
/// with.
type StagingKey = ([u8; KEY_ID_SIZE], Zeroizing<[u8; 32]>);

/// The [`StagingKey`] if the content is to be sealed.
fn staging_key(i: &Inner, options: &VersionOptions) -> Result<Option<StagingKey>> {
    if !options.sealed {
        return Ok(None);
    }
    let k = i.key()?;
    Ok(Some((k.id, Zeroizing::new(k.content))))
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
/// until the version is made; dropped with this value.
struct Staging<'a> {
    c: &'a Container,
    name: String,
}

impl<'a> Staging<'a> {
    fn create(c: &'a Container) -> Result<Staging<'a>> {
        let name = format!("temp.amqhora_staging_{}", STAGING_TABLES.fetch_add(1, Ordering::Relaxed) + 1);
        c.guard().conn.execute_batch(&format!("CREATE TABLE {name} (seq INTEGER PRIMARY KEY, data BLOB NOT NULL)"))?;
        Ok(Staging { c, name })
    }

    fn insert(&self, seq: i64, data: &[u8]) -> Result<()> {
        let inner = self.c.guard();
        inner
            .conn
            .execute(&format!("INSERT INTO {} (seq, data) VALUES (?, ?)", self.name), rusqlite::params![seq, data])?;
        Ok(())
    }
}

impl Drop for Staging<'_> {
    fn drop(&mut self) {
        let _ = self.c.guard().conn.execute_batch(&format!("DROP TABLE {}", self.name));
    }
}

/// Staged content as the source of a new version. Dropping it drops its
/// table, which takes the container's lock: drop it after the transaction.
struct Staged<'a> {
    table: Staging<'a>,
    staging: Option<XChaCha20Poly1305>,
    /// The data key the content was hashed with, if sealed.
    key_id: Option<[u8; KEY_ID_SIZE]>,
    sum: ContentHash,
    chunks: i64,
    size: u64,
}

impl<'a> Staged<'a> {
    /// Reads `reader` to its end into a new staging table, sealed with a
    /// throw-away key if `key` is given.
    fn read(c: &'a Container, mut reader: impl Read, key: Option<StagingKey>, chunk_size: usize) -> Result<Staged<'a>> {
        // The staging key never reaches the file and seals for this call
        // only, so a counter is a safe nonce.
        let staging = match key {
            None => None,
            Some(_) => {
                let mut k = Zeroizing::new([0u8; 32]);
                getrandom::fill(k.as_mut()).map_err(io::Error::other)?;
                Some(XChaCha20Poly1305::new(&(*k).into()))
            }
        };
        let table = Staging::create(c)?;
        let mut hashing = Hasher::new(key.as_ref().map(|(_, k)| &k[..]));
        let mut buf = vec![0u8; chunk_size];
        let (mut chunks, mut size) = (0i64, 0u64);
        loop {
            let (n, _) = fill(&mut reader, &mut buf).map_err(Error::Io)?;
            if n == 0 {
                break;
            }
            hashing.update(&buf[..n]);
            let mut data = buf[..n].to_vec();
            if let Some(s) = &staging {
                s.encrypt_in_place(&nonce(chunks), &[], &mut data)
                    .map_err(|_| Error::Internal("a chunk is too long to stage".into()))?;
            }
            table.insert(chunks, &data)?;
            chunks += 1;
            size += n as u64;
            if n < buf.len() {
                break;
            }
        }
        Ok(Staged { table, staging, key_id: key.map(|(id, _)| id), sum: hashing.finish(), chunks, size })
    }
}

impl ContentSource for Staged<'_> {
    fn hash(&mut self, inner: &Inner, _: bool) -> Result<ContentHash> {
        if let Some(id) = self.key_id
            && inner.key()?.id != id
        {
            return Err(fail(Code::Locked, "the data key changed"));
        }
        Ok(self.sum)
    }

    fn chunks(&mut self, inner: &Inner, _: usize, emit: &mut dyn FnMut(&[u8]) -> Result<()>) -> Result<()> {
        let sql = format!("SELECT data FROM {} WHERE seq = ?", self.table.name);
        for seq in 0..self.chunks {
            let mut data: Vec<u8> = inner.conn.query_row(&sql, [seq], |r| r.get(0))?;
            if let Some(s) = &self.staging {
                s.decrypt_in_place(&nonce(seq), &[], &mut data)
                    .map_err(|_| fail(Code::Corrupt, "a staged chunk does not open"))?;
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

    /// Fills `buf` with the next part of the range, if any, or ends.
    fn next(&mut self) -> Result<()> {
        if self.seq >= self.sizes.len() || (self.hashing.is_none() && self.offset >= self.stop) {
            return self.finish();
        }
        let (seq, chunk_size) = (self.seq, self.sizes[self.seq]);
        let chunk_end = self.offset.saturating_add(chunk_size);
        if chunk_end > self.start && self.offset < self.stop {
            let data = self.chunk(seq, chunk_size)?;
            if let Some(h) = &mut self.hashing {
                h.update(&data);
            }
            // within the chunk, whose length is `chunk_size`
            let from = self.start.saturating_sub(self.offset) as usize;
            let to = (self.stop - self.offset).min(chunk_size) as usize;
            self.buf = data[from..to].to_vec();
            self.pos = 0;
        }
        self.offset = chunk_end;
        self.seq += 1;
        Ok(())
    }

    /// Reads and opens one chunk: [`Error::ContentChanged`] if the content
    /// is gone, `CORRUPT` if only the chunk is.
    fn chunk(&self, seq: usize, size: u64) -> Result<Vec<u8>> {
        let inner = self.c.ok_or_else(|| Error::Internal("an empty reader reads no chunks".into()))?.guard();
        let seq = i64::try_from(seq).map_err(|_| Error::Internal("too many chunks".into()))?;
        let Some(data) = inner.chunk_data(&self.hash, seq)? else {
            if !inner.flag("SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", [self.hash])? {
                return Err(Error::ContentChanged);
            }
            return Err(fail(Code::Corrupt, format!("chunk {seq} of {} is missing", self.hash)));
        };
        let key = if self.sealed { Some(inner.key()?) } else { None };
        let data = open_chunk(key, &self.hash, seq, &data)?.into_owned();
        if data.len() as u64 != size {
            return Err(fail(Code::Corrupt, format!("chunk {seq} of {} is damaged", self.hash)));
        }
        Ok(data)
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

impl Read for ContentReader<'_> {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        loop {
            if self.pos < self.buf.len() {
                let n = out.len().min(self.buf.len() - self.pos);
                out[..n].copy_from_slice(&self.buf[self.pos..self.pos + n]);
                self.pos += n;
                return Ok(n);
            }
            match &self.state {
                State::Done => return Ok(0),
                State::Failed(e) => return Err(into_io(e.duplicate())),
                State::Reading => {}
            }
            if out.is_empty() {
                return Ok(0);
            }
            if let Err(e) = self.next() {
                let repeat = e.duplicate();
                self.state = State::Failed(repeat);
                return Err(into_io(e));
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
