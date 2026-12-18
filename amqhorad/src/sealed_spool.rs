//! Spool files that hold content of an encrypted bucket: the parts of a
//! multipart upload, a WebDAV upload until it is flushed, and the copy a
//! CopyObject reads before it writes. Plain files would leave the content on
//! the disk in plain text, beside a container that keeps it sealed.
//!
//! The content is split into chunks of 64 KiB, each sealed on its own with
//! XChaCha20-Poly1305 under a random nonce, so that a write at any position
//! rewrites only the chunks it touches. A slot holds the nonce, the chunk's
//! length and the ciphertext with its tag; the chunk's number, the length
//! and the file's random ID are its associated data. So a chunk changed,
//! moved within its file, or taken from another file does not open. What
//! is not found: a file cut after a whole chunk (no chunk says it is the
//! last), and a whole file put in another's place, such as two part files
//! of one bucket swapped, since a file is bound neither to its upload nor
//! to its part number. Slots follow a header:
//!
//! ```text
//! "amqspool" (8 bytes) | file ID (16) | slot 0 | slot 1 | …
//! slot: nonce (24) | length, u32 LE (4) | ciphertext (length + 16)
//! ```
//!
//! Every slot but the last is full. The last chunk stays in memory while it
//! grows, so a sequential write seals each chunk once.
//!
//! The key is wiped from memory when it is dropped. The plaintext passing
//! through is not: it also sits in the callers' buffers, so wiping some of
//! its copies here would promise what it cannot keep.

use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;

use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use zeroize::Zeroizing;

const MAGIC: &[u8; 8] = b"amqspool";
const HEADER: u64 = 8 + 16;
/// The plaintext of one chunk, at most.
pub const CHUNK: usize = 64 * 1024;
const NONCE: usize = 24;
const TAG: usize = 16;
const SLOT: u64 = (NONCE + 4 + CHUNK + TAG) as u64;

/// A key for spool files: 32 random or derived bytes, wiped when dropped.
#[derive(Clone)]
pub struct SpoolKey(Zeroizing<[u8; 32]>);

impl SpoolKey {
    pub fn random() -> io::Result<SpoolKey> {
        let mut k = Zeroizing::new([0u8; 32]);
        getrandom::fill(&mut k[..]).map_err(|e| io::Error::other(e.to_string()))?;
        Ok(SpoolKey(k))
    }

    fn cipher(&self) -> XChaCha20Poly1305 {
        let key: &[u8; 32] = &self.0;
        XChaCha20Poly1305::new(key.into())
    }

    pub(crate) fn bytes(&self) -> &[u8; 32] {
        &self.0
    }
}

impl std::fmt::Debug for SpoolKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("SpoolKey(…)")
    }
}

/// The key of an encrypted bucket's lasting spool files (multipart parts),
/// derived from its password with Argon2id and a salt kept beside them, so
/// that a restart with the same password reads them again.
pub fn derive_key(password: &str, salt: &[u8], memory_kib: u32, passes: u32) -> io::Result<SpoolKey> {
    let params = argon2::Params::new(memory_kib, passes, 1, Some(32)).map_err(|e| io::Error::other(e.to_string()))?;
    let argon = argon2::Argon2::new(argon2::Algorithm::Argon2id, argon2::Version::V0x13, params);
    let mut out = Zeroizing::new([0u8; 32]);
    argon.hash_password_into(password.as_bytes(), salt, &mut out[..]).map_err(|e| io::Error::other(e.to_string()))?;
    Ok(SpoolKey(out))
}

/// Whether `file` begins, from where it is, as a sealed spool file does.
pub fn is_sealed(file: &mut impl Read) -> bool {
    let mut magic = [0u8; 8];
    file.read_exact(&mut magic).is_ok() && &magic == MAGIC
}

fn bad(what: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, format!("spool file: {what}"))
}

/// A sealed spool file, read and written at any position.
pub struct SealedFile {
    file: File,
    key: SpoolKey,
    id: [u8; 16],
    /// The plaintext length.
    len: u64,
    /// The last chunk, not sealed yet: its number and bytes.
    tail: Option<(u64, Vec<u8>)>,
    /// The position of `Read`, `Write` and `Seek`.
    pos: u64,
}

impl SealedFile {
    /// A new, empty sealed file on `file`, which must be empty.
    pub fn create(mut file: File, key: SpoolKey) -> io::Result<SealedFile> {
        let mut id = [0u8; 16];
        getrandom::fill(&mut id).map_err(|e| io::Error::other(e.to_string()))?;
        file.write_all(MAGIC)?;
        file.write_all(&id)?;
        Ok(SealedFile { file, key, id, len: 0, tail: None, pos: 0 })
    }

    /// A temporary sealed file in `dir` with a random key of its own: gone
    /// when dropped.
    pub fn temp_in(dir: &Path) -> io::Result<SealedFile> {
        SealedFile::create(tempfile::tempfile_in(dir)?, SpoolKey::random()?)
    }

    /// The sealed file `file` wrote by [`create`](Self::create), with its
    /// key; its last chunk is checked.
    pub fn open(mut file: File, key: SpoolKey) -> io::Result<SealedFile> {
        let mut head = [0u8; HEADER as usize];
        file.seek(SeekFrom::Start(0))?;
        file.read_exact(&mut head).map_err(|_| bad("no header"))?;
        if &head[..8] != MAGIC {
            return Err(bad("not a spool file"));
        }
        let mut id = [0u8; 16];
        id.copy_from_slice(&head[8..]);
        let size = file.metadata()?.len() - HEADER;
        let mut f = SealedFile { file, key, id, len: 0, tail: None, pos: 0 };
        if size > 0 {
            let last = (size - 1) / SLOT;
            let chunk = f.read_chunk(last)?;
            f.len = last * CHUNK as u64 + chunk.len() as u64;
        }
        Ok(f)
    }

    /// The plaintext length.
    pub fn len(&self) -> u64 {
        self.len
    }

    fn chunks(&self) -> u64 {
        self.len.div_ceil(CHUNK as u64)
    }

    fn aad(&self, index: u64, len: u32) -> [u8; 28] {
        let mut a = [0u8; 28];
        a[..16].copy_from_slice(&self.id);
        a[16..24].copy_from_slice(&index.to_le_bytes());
        a[24..].copy_from_slice(&len.to_le_bytes());
        a
    }

    /// Chunk `index` from the disk, decrypted.
    fn read_chunk(&mut self, index: u64) -> io::Result<Vec<u8>> {
        if let Some((i, bytes)) = &self.tail
            && *i == index
        {
            return Ok(bytes.clone());
        }
        let mut head = [0u8; NONCE + 4];
        self.file.seek(SeekFrom::Start(HEADER + index * SLOT))?;
        self.file.read_exact(&mut head).map_err(|_| bad("a chunk is cut short"))?;
        let nonce: [u8; NONCE] = head[..NONCE].try_into().unwrap_or([0; NONCE]);
        let len = u32::from_le_bytes(head[NONCE..].try_into().unwrap_or_default());
        if len as usize > CHUNK {
            return Err(bad("a chunk is too long"));
        }
        let mut sealed = vec![0u8; len as usize + TAG];
        self.file.read_exact(&mut sealed).map_err(|_| bad("a chunk is cut short"))?;
        let aad = self.aad(index, len);
        self.key
            .cipher()
            .decrypt(&XNonce::from(nonce), Payload { msg: &sealed, aad: &aad })
            .map_err(|_| bad("a chunk does not open with this key"))
    }

    /// Seals `bytes` as chunk `index` and writes its slot.
    fn write_chunk(&mut self, index: u64, bytes: Vec<u8>) -> io::Result<()> {
        let mut nonce = [0u8; NONCE];
        getrandom::fill(&mut nonce).map_err(|e| io::Error::other(e.to_string()))?;
        let len = bytes.len() as u32;
        let aad = self.aad(index, len);
        let sealed = self
            .key
            .cipher()
            .encrypt(&XNonce::from(nonce), Payload { msg: &bytes, aad: &aad })
            .map_err(|_| io::Error::other("sealing a chunk failed"))?;
        let mut slot = Vec::with_capacity(NONCE + 4 + sealed.len());
        slot.extend_from_slice(&nonce);
        slot.extend_from_slice(&len.to_le_bytes());
        slot.extend_from_slice(&sealed);
        self.file.seek(SeekFrom::Start(HEADER + index * SLOT))?;
        self.file.write_all(&slot)
    }

    /// Seals the chunk kept in memory.
    fn seal_tail(&mut self) -> io::Result<()> {
        if let Some((index, bytes)) = self.tail.take() {
            self.write_chunk(index, bytes)?;
        }
        Ok(())
    }

    /// Writes `data` at `pos`; a gap after the end reads as zeros.
    pub fn write_at(&mut self, mut pos: u64, mut data: &[u8]) -> io::Result<()> {
        if pos > self.len {
            // fill the gap with zeros, chunk by chunk
            let zeros = vec![0u8; CHUNK];
            while self.len < pos {
                let n = (pos - self.len).min(CHUNK as u64 - self.len % CHUNK as u64) as usize;
                let at = self.len;
                self.write_at(at, &zeros[..n])?;
            }
        }
        while !data.is_empty() {
            let index = pos / CHUNK as u64;
            let offset = (pos % CHUNK as u64) as usize;
            let n = data.len().min(CHUNK - offset);
            let mut chunk = if index < self.chunks() { self.read_chunk(index)? } else { Vec::new() };
            if chunk.len() < offset + n {
                chunk.resize(offset + n, 0);
            }
            chunk[offset..offset + n].copy_from_slice(&data[..n]);
            self.len = self.len.max(pos + n as u64);
            let last = index + 1 == self.chunks();
            if last && chunk.len() < CHUNK {
                // the growing last chunk waits in memory
                if self.tail.as_ref().is_some_and(|(i, _)| *i != index) {
                    self.seal_tail()?;
                }
                self.tail = Some((index, chunk));
            } else {
                if self.tail.as_ref().is_some_and(|(i, _)| *i == index) {
                    self.tail = None;
                }
                self.write_chunk(index, chunk)?;
            }
            pos += n as u64;
            data = &data[n..];
        }
        Ok(())
    }

    /// Reads into `buf` from `pos`; returns how many bytes, 0 at the end.
    pub fn read_at(&mut self, pos: u64, buf: &mut [u8]) -> io::Result<usize> {
        if pos >= self.len || buf.is_empty() {
            return Ok(0);
        }
        let index = pos / CHUNK as u64;
        let offset = (pos % CHUNK as u64) as usize;
        let chunk = self.read_chunk(index)?;
        let n = buf.len().min(chunk.len().saturating_sub(offset));
        buf[..n].copy_from_slice(&chunk[offset..offset + n]);
        Ok(n)
    }

    /// Seals what is in memory and syncs the file to the disk.
    pub fn sync_all(&mut self) -> io::Result<()> {
        self.seal_tail()?;
        self.file.sync_all()
    }
}

impl Read for SealedFile {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.read_at(self.pos, buf)?;
        self.pos += n as u64;
        Ok(n)
    }
}

impl Write for SealedFile {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.write_at(self.pos, buf)?;
        self.pos += buf.len() as u64;
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        self.seal_tail()
    }
}

impl Seek for SealedFile {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
        let new = match to {
            SeekFrom::Start(n) => Some(n),
            SeekFrom::Current(d) => self.pos.checked_add_signed(d),
            SeekFrom::End(d) => self.len.checked_add_signed(d),
        };
        self.pos = new.ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "seek before the start"))?;
        Ok(self.pos)
    }
}

impl Drop for SealedFile {
    fn drop(&mut self) {
        let _ = self.seal_tail();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn content(n: usize) -> Vec<u8> {
        (0..n).map(|i| (i * 7 % 251) as u8).collect()
    }

    fn read_all(f: &mut SealedFile) -> Vec<u8> {
        let mut out = Vec::new();
        f.seek(SeekFrom::Start(0)).unwrap();
        f.read_to_end(&mut out).unwrap();
        out
    }

    #[test]
    fn writes_and_reads_back_sequentially() {
        for n in [0, 1, CHUNK - 1, CHUNK, CHUNK + 1, 3 * CHUNK + 17] {
            let dir = tempfile::tempdir().unwrap();
            let mut f = SealedFile::temp_in(dir.path()).unwrap();
            let data = content(n);
            for piece in data.chunks(5000) {
                f.write_all(piece).unwrap();
            }
            assert_eq!(f.len(), n as u64);
            assert_eq!(read_all(&mut f), data, "{n} bytes");
        }
    }

    #[test]
    fn writes_at_any_position_and_fills_gaps_with_zeros() {
        let dir = tempfile::tempdir().unwrap();
        let mut f = SealedFile::temp_in(dir.path()).unwrap();
        let mut want = content(2 * CHUNK + 10);
        f.write_all(&want).unwrap();
        f.write_at(CHUNK as u64 - 3, b"abcdef").unwrap();
        want[CHUNK - 3..CHUNK + 3].copy_from_slice(b"abcdef");
        f.write_at(5 * CHUNK as u64 + 2, b"end").unwrap();
        want.resize(5 * CHUNK + 2, 0);
        want.extend_from_slice(b"end");
        assert_eq!(f.len(), want.len() as u64);
        assert_eq!(read_all(&mut f), want);
    }

    // A lasting spool file opens again with its key, and only with it; the
    // plain text is nowhere in the file, and a changed byte is found.
    #[test]
    fn reopens_with_its_key_only() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("part");
        let key = derive_key("correct horse", b"0123456789abcdef", 64, 1).unwrap();
        let secret = b"the plans for the summer party".repeat(5000);
        let mut f = SealedFile::create(File::create_new(&path).unwrap(), key.clone()).unwrap();
        f.write_all(&secret).unwrap();
        f.sync_all().unwrap();
        drop(f);

        let disk = std::fs::read(&path).unwrap();
        assert!(!disk.windows(12).any(|w| w == b"summer party"));
        let mut again = SealedFile::open(File::open(&path).unwrap(), key.clone()).unwrap();
        assert_eq!(again.len(), secret.len() as u64);
        assert_eq!(read_all(&mut again), secret);

        let other = derive_key("wrong horse", b"0123456789abcdef", 64, 1).unwrap();
        assert!(SealedFile::open(File::open(&path).unwrap(), other).is_err());

        let mut changed = disk.clone();
        let at = HEADER as usize + NONCE + 4 + 10;
        changed[at] ^= 1;
        std::fs::write(&path, &changed).unwrap();
        let mut broken = SealedFile::open(File::open(&path).unwrap(), key).unwrap();
        let mut buf = [0u8; 16];
        assert_eq!(broken.read(&mut buf).unwrap_err().kind(), io::ErrorKind::InvalidData);
    }
}
