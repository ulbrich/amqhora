//! A small ZIP reader and writer for export and import: stored and deflated
//! entries, UTF-8 names, no ZIP64 and no encryption. Archives are untrusted
//! (rule R8): one layout only, every size checked before anything is read,
//! and content inflated piece by piece, never beyond what an entry declares.

use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;

use flate2::Crc;
use flate2::write::DeflateEncoder;
use flate2::{Decompress, FlushDecompress, Status};

use crate::error::{Error, Result};

const LOCAL_HEADER: u32 = 0x0403_4b50;
const CENTRAL_HEADER: u32 = 0x0201_4b50;
const END: u32 = 0x0605_4b50;
const UTF8_FLAG: u16 = 1 << 11;
const STORED: u16 = 0;
const DEFLATED: u16 = 8;

/// The ZIP64 markers: without ZIP64, sizes and offsets stay below
/// `MAX_SIZE`; an export writes fewer entries than `MAX_ENTRIES`.
pub(crate) const MAX_SIZE: u64 = 0xffff_ffff;
pub(crate) const MAX_ENTRIES: usize = 0xffff;

/// The longest name an entry can have: its length is a 16-bit field.
pub(crate) const MAX_NAME: usize = 0xffff;

/// The fixed part of a central directory record.
pub(crate) const CENTRAL_RECORD: u64 = 46;
/// The fixed part of a local header.
const LOCAL_RECORD: u64 = 30;
/// The "extended timestamp" extra field every entry gets.
pub(crate) const TIMESTAMP_EXTRA: u64 = 9;

pub(crate) fn damaged(what: impl Into<String>) -> Error {
    Error::DamagedArchive(what.into())
}

fn too_large(what: impl Into<String>) -> Error {
    Error::TooLargeForZip(what.into())
}

// ---------------------------------------------------------------------------
// Writing

/// Writes a new ZIP file entry by entry; the caller removes the file if
/// writing fails.
pub(crate) struct ZipWriter {
    file: File,
    offset: u64,
    central: Vec<u8>,
    count: u16,
}

impl ZipWriter {
    /// Creates the file at `path`; fails if it exists.
    pub(crate) fn create(path: &Path) -> io::Result<ZipWriter> {
        let file = std::fs::OpenOptions::new().write(true).create_new(true).open(path)?;
        Ok(ZipWriter { file, offset: 0, central: Vec::new(), count: 0 })
    }

    /// Adds a directory. `modified` is in Unix milliseconds.
    pub(crate) fn add_dir(&mut self, name: &str, modified: i64) -> Result<()> {
        let entry = self.entry(&format!("{name}/"), modified, 0, true)?;
        self.file.write_all(&entry.header(false, STORED, 0, 0))?;
        self.done(entry, STORED, 0, 0)
    }

    /// Adds a file of `size` bytes, deflated when that makes it smaller.
    /// `content` hands the content to its argument piece by piece, each
    /// time it is called: once, or twice if deflating does not make it
    /// smaller. Neither the content nor its deflated copy is held in memory:
    /// the deflated copy goes to the file, and the local header, written
    /// first, is filled in at the end. `modified` is in Unix milliseconds.
    /// Whatever a field cannot hold is [`Error::TooLargeForZip`]; nothing is
    /// cut off.
    pub(crate) fn add_file(
        &mut self,
        name: &str,
        modified: i64,
        size: u64,
        mut content: impl FnMut(&mut dyn FnMut(&[u8]) -> Result<()>) -> Result<()>,
    ) -> Result<()> {
        let entry = self.entry(name, modified, size, false)?;
        let start = self.offset;
        let local = entry.header(false, STORED, 0, 0);
        self.file.write_all(&local)?;
        let data_start = start + local.len() as u64;
        // deflated into the file unless it is empty; if the deflated copy is
        // not smaller, the content is written over it, stored
        let mut crc = Crc::new();
        let deflated = {
            let file = &mut self.file;
            let mut deflater =
                (size > 0).then(|| DeflateEncoder::new(Counting(file, 0), flate2::Compression::default()));
            content(&mut |piece| {
                crc.update(piece);
                if let Some(d) = &mut deflater {
                    d.write_all(piece)?;
                }
                Ok(())
            })?;
            match deflater {
                Some(d) => Some(d.finish()?.1).filter(|&n| n < size),
                None => None,
            }
        };
        if u64::from(crc.amount()) != size {
            return Err(Error::Internal(format!("an entry of {size} bytes gave {} bytes", crc.amount())));
        }
        let (method, data_size) = match deflated {
            Some(n) => (DEFLATED, n),
            None => {
                self.file.seek(SeekFrom::Start(data_start))?;
                let mut again = Crc::new();
                let file = &mut self.file;
                content(&mut |piece| {
                    again.update(piece);
                    file.write_all(piece)?;
                    Ok(())
                })?;
                if again.sum() != crc.sum() || again.amount() != crc.amount() {
                    return Err(Error::Internal("an entry's content changed while it was written".into()));
                }
                self.file.set_len(data_start + size)?;
                (STORED, size)
            }
        };
        // deflating only ever makes it smaller
        let stored = u32::try_from(data_size).map_err(|_| too_large("an entry grows beyond 4 GiB"))?;
        self.file.seek(SeekFrom::Start(start))?;
        self.file.write_all(&entry.header(false, method, crc.sum(), stored))?;
        self.file.seek(SeekFrom::Start(data_start + data_size))?;
        self.done(entry, method, crc.sum(), stored)
    }

    /// Checks what an entry's fields must hold, before anything of it is
    /// written.
    fn entry(&self, name: &str, modified: i64, size: u64, dir: bool) -> Result<Entry> {
        let offset = u32::try_from(self.offset)
            .ok()
            .filter(|&o| u64::from(o) < MAX_SIZE)
            .ok_or_else(|| too_large("the file grows beyond 4 GiB"))?;
        let count = self
            .count
            .checked_add(1)
            .filter(|&c| usize::from(c) < MAX_ENTRIES)
            .ok_or_else(|| too_large(format!("{} entries", usize::from(self.count) + 1)))?;
        let size = u32::try_from(size)
            .ok()
            .filter(|&s| u64::from(s) < MAX_SIZE)
            .ok_or_else(|| too_large(format!("an entry of {size} bytes")))?;
        let name_length =
            u16::try_from(name.len()).map_err(|_| too_large(format!("a name of {} bytes", name.len())))?;
        Ok(Entry { name: name.to_owned(), name_length, modified, size, offset, count, dir })
    }

    /// Records a written entry in the central directory.
    fn done(&mut self, entry: Entry, method: u16, crc: u32, stored: u32) -> Result<()> {
        self.central.extend_from_slice(&entry.header(true, method, crc, stored));
        let local = LOCAL_RECORD + u64::from(entry.name_length) + TIMESTAMP_EXTRA;
        self.offset += local + u64::from(stored);
        self.count = entry.count;
        Ok(())
    }

    /// Writes the central directory and the end record, and syncs the file.
    pub(crate) fn finish(mut self) -> Result<()> {
        let fits = |n: u64| u32::try_from(n).ok().filter(|&n| u64::from(n) < MAX_SIZE);
        let (Some(start), Some(size)) = (fits(self.offset), fits(self.central.len() as u64)) else {
            return Err(too_large("the file grows beyond 4 GiB"));
        };
        let mut end = Vec::with_capacity(22);
        end.extend_from_slice(&END.to_le_bytes());
        end.extend_from_slice(&[0; 4]); // disks
        end.extend_from_slice(&self.count.to_le_bytes());
        end.extend_from_slice(&self.count.to_le_bytes());
        end.extend_from_slice(&size.to_le_bytes());
        end.extend_from_slice(&start.to_le_bytes());
        end.extend_from_slice(&[0; 2]); // comment
        self.file.write_all(&self.central)?;
        self.file.write_all(&end)?;
        self.file.sync_all()?;
        Ok(())
    }
}

/// The fields of an entry that [`ZipWriter::entry`] checked.
struct Entry {
    /// A directory's ends with `/`.
    name: String,
    name_length: u16,
    modified: i64,
    size: u32,
    offset: u32,
    /// The entry count with this one.
    count: u16,
    dir: bool,
}

impl Entry {
    /// The local header or the central directory record.
    fn header(&self, central: bool, method: u16, crc: u32, stored: u32) -> Vec<u8> {
        let (date, time) = dos_time(self.modified);
        // the flag says the name is UTF-8; plain ASCII needs none
        let flags = if self.name.is_ascii() { 0 } else { UTF8_FLAG };
        let mut b = Vec::with_capacity(64 + self.name.len());
        b.extend_from_slice(&if central { CENTRAL_HEADER } else { LOCAL_HEADER }.to_le_bytes());
        if central {
            b.extend_from_slice(&0x031e_u16.to_le_bytes()); // made by: Unix, ZIP 3.0
        }
        for v in [20, flags, method, time, date] {
            b.extend_from_slice(&v.to_le_bytes());
        }
        for v in [crc, stored, self.size] {
            b.extend_from_slice(&v.to_le_bytes());
        }
        b.extend_from_slice(&self.name_length.to_le_bytes());
        b.extend_from_slice(&(TIMESTAMP_EXTRA as u16).to_le_bytes());
        if central {
            b.extend_from_slice(&[0; 6]); // comment, disk, internal attributes
            // Unix mode drwxr-xr-x (and the MS-DOS directory bit) or -rw-r--r--
            let attributes: u32 = if self.dir { 0o40755 << 16 | 0x10 } else { 0o100644 << 16 };
            b.extend_from_slice(&attributes.to_le_bytes());
            b.extend_from_slice(&self.offset.to_le_bytes());
        }
        b.extend_from_slice(self.name.as_bytes());
        b.extend_from_slice(&timestamp_extra(self.modified));
        b
    }
}

/// Writes to a file and counts the bytes.
struct Counting<'f>(&'f mut File, u64);

impl Write for Counting<'_> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let n = self.0.write(buf)?;
        self.1 += n as u64;
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.0.flush()
    }
}

/// The days since 1970-01-01 as a date of the proleptic Gregorian calendar.
fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let month = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (yoe + era * 400 + i64::from(month <= 2), month, day)
}

/// The MS-DOS date and time of Unix milliseconds in UTC; MS-DOS holds the
/// years 1980 to 2107 only, so earlier times are its first moment and later
/// ones its last.
pub(crate) fn dos_time(ms: i64) -> (u16, u16) {
    let secs = ms.div_euclid(1000);
    let (year, month, day) = civil_from_days(secs.div_euclid(86_400));
    if year < 1980 {
        return (1 << 5 | 1, 0);
    }
    if year > 2107 {
        return (127 << 9 | 12 << 5 | 31, 23 << 11 | 59 << 5 | 29);
    }
    let s = secs.rem_euclid(86_400);
    let (hour, minute, second) = (s / 3600, s / 60 % 60, s % 60);
    let date = ((year - 1980) << 9) as u16 | (month << 5) as u16 | day as u16;
    let time = ((hour << 11) | (minute << 5) | (second / 2)) as u16;
    (date, time)
}

/// The "extended timestamp" extra field (0x5455) with the Unix time. The
/// field holds 32 bits: a time outside them keeps its low 32 bits, as other
/// ZIP writers do; the MS-DOS time is the one readers fall back on.
fn timestamp_extra(ms: i64) -> [u8; 9] {
    let mut b = [0x55, 0x54, 5, 0, 1, 0, 0, 0, 0];
    b[5..].copy_from_slice(&(ms.div_euclid(1000) as u32).to_le_bytes());
    b
}

// ---------------------------------------------------------------------------
// Reading

/// One entry of a ZIP file as its directory declares it.
pub(crate) struct ZipEntry {
    /// The path inside the archive, with `/` between the parts; without the
    /// `/` at the end of a directory.
    pub(crate) name: String,
    pub(crate) is_dir: bool,
    /// The size of the content, as declared.
    pub(crate) size: u64,
    method: u16,
    crc: u32,
    compressed: u64,
    offset: u64,
    /// The flags and name bytes of the directory, which the local header
    /// must repeat.
    flags: u16,
    raw_name: Vec<u8>,
}

impl ZipEntry {
    /// Where the extra field of the local header starts, and where the
    /// entry's data starts and ends; `DamagedArchive` if the local header is
    /// not there.
    fn data_range(&self, file: &File) -> Result<(u64, u64, u64)> {
        let header = read_at(file, self.offset, LOCAL_RECORD as usize)?;
        let mut h = Cursor { data: &header, at: 0 };
        let missing = || damaged("the local header of a ZIP entry was not found");
        if h.u32() != Some(LOCAL_HEADER) {
            return Err(missing());
        }
        h.at = 26;
        let name_length = u64::from(h.u16().ok_or_else(missing)?);
        let extra_length = u64::from(h.u16().ok_or_else(missing)?);
        let extra = self.offset + LOCAL_RECORD + name_length;
        let start = extra + extra_length;
        Ok((extra, start, start + self.compressed))
    }

    /// Where the entry ends: its local header, data and data descriptor.
    /// `DamagedArchive` unless the local header repeats what the directory
    /// says (name, method, the flags of `SAME_FLAGS` and, without a data
    /// descriptor, CRC-32 and sizes), and so does the data descriptor, with
    /// or without its signature. Reads no further than `limit`.
    fn local_end(&self, file: &File, limit: u64) -> Result<u64> {
        let differs = || damaged(format!("the local header of the ZIP entry {:?} differs", self.name));
        let header = read_at(file, self.offset, LOCAL_RECORD as usize)?;
        let mut h = Cursor { data: &header, at: 0 };
        if h.u32() != Some(LOCAL_HEADER) {
            return Err(damaged("the local header of a ZIP entry was not found"));
        }
        let fields = (|| {
            h.bytes(2)?;
            let (flags, method) = (h.u16()?, h.u16()?);
            h.bytes(4)?;
            let (crc, compressed, size) = (h.u32()?, h.u32()?, h.u32()?);
            Some((flags, method, crc, u64::from(compressed), u64::from(size), h.u16()?, h.u16()?))
        })();
        let Some((flags, method, crc, compressed, size, name_length, extra_length)) = fields else {
            return Err(differs());
        };
        if flags & SAME_FLAGS != self.flags & SAME_FLAGS || method != self.method {
            return Err(differs());
        }
        if read_at(file, self.offset + LOCAL_RECORD, usize::from(name_length))? != self.raw_name {
            return Err(differs());
        }
        let end = self.offset + LOCAL_RECORD + u64::from(name_length) + u64::from(extra_length) + self.compressed;
        if flags & DESCRIPTOR_FLAG == 0 {
            if crc != self.crc || compressed != self.compressed || size != self.size {
                return Err(differs());
            }
            return Ok(end);
        }
        // the descriptor, with or without its signature, repeats the directory
        if end >= limit {
            return Err(differs());
        }
        let d = read_at(file, end, (limit - end).min(16) as usize)?;
        let repeats = |at: usize| {
            let mut c = Cursor { data: &d, at };
            c.u32() == Some(self.crc)
                && c.u32().map(u64::from) == Some(self.compressed)
                && c.u32().map(u64::from) == Some(self.size)
        };
        if d.len() >= 16 && d[..4] == DESCRIPTOR.to_le_bytes() && repeats(4) {
            return Ok(end + 16);
        }
        if repeats(0) {
            return Ok(end + 12);
        }
        Err(differs())
    }
}

/// The signature of a data descriptor, which may precede it.
const DESCRIPTOR: u32 = 0x0807_4b50;
/// The flag of a data descriptor after the data.
const DESCRIPTOR_FLAG: u16 = 8;
/// The flags a local header must repeat: encrypted, data descriptor, UTF-8.
const SAME_FLAGS: u16 = 1 | DESCRIPTOR_FLAG | UTF8_FLAG;

/// Reads a ZIP file: the directory at once, the content of each entry on
/// demand and piece by piece.
pub(crate) struct ZipReader {
    file: File,
    /// Where the central directory starts: every entry's data ends before it.
    directory: u64,
    /// The entries, in the order of the directory.
    pub(crate) entries: Vec<ZipEntry>,
}

/// Bounds-checked little-endian reads; `None` past the end.
struct Cursor<'a> {
    data: &'a [u8],
    at: usize,
}

impl<'a> Cursor<'a> {
    fn bytes(&mut self, n: usize) -> Option<&'a [u8]> {
        let b = self.data.get(self.at..self.at.checked_add(n)?)?;
        self.at += n;
        Some(b)
    }
    fn u16(&mut self) -> Option<u16> {
        self.bytes(2).map(|b| u16::from_le_bytes([b[0], b[1]]))
    }
    fn u32(&mut self) -> Option<u32> {
        self.bytes(4).map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
    }
}

/// Whether an extra field holds a ZIP64 record (tag 0x0001).
fn has_zip64(extra: &[u8]) -> bool {
    let mut c = Cursor { data: extra, at: 0 };
    while let (Some(tag), Some(size)) = (c.u16(), c.u16()) {
        if tag == 0x0001 {
            return true;
        }
        if c.bytes(usize::from(size)).is_none() {
            break;
        }
    }
    false
}

fn read_at(file: &File, offset: u64, n: usize) -> io::Result<Vec<u8>> {
    let mut f = file;
    f.seek(SeekFrom::Start(offset))?;
    let mut buf = Vec::with_capacity(n);
    f.take(n as u64).read_to_end(&mut buf)?;
    Ok(buf)
}

impl ZipReader {
    /// Opens a ZIP file and reads its directory: `DamagedArchive` for a file
    /// that uses what this reader does not support, or whose directory or
    /// end record is damaged. The damage [`ZipReader::check`] finds is left
    /// to it.
    pub(crate) fn open(path: &Path) -> Result<ZipReader> {
        let file = File::open(path)?;
        let length = file.metadata()?.len();
        // the end record is in the last 22 bytes plus a comment of up to 64 KiB
        let tail_length = length.min(22 + 0xffff);
        let tail = read_at(&file, length - tail_length, tail_length as usize)?;
        let Some(end) = (0..tail.len().saturating_sub(21)).rev().find(|&i| tail[i..i + 4] == END.to_le_bytes()) else {
            return Err(damaged("not a ZIP file"));
        };
        let mut e = Cursor { data: &tail, at: end + 10 };
        let broken = || damaged("damaged ZIP end record");
        let count = e.u16().ok_or_else(broken)?;
        let size = u64::from(e.u32().ok_or_else(broken)?);
        let start = u64::from(e.u32().ok_or_else(broken)?);
        let comment = usize::from(e.u16().ok_or_else(broken)?);
        // a count of 65,535 may also mean "see ZIP64"; taken as the count, a
        // ZIP64 file fails below, as its ZIP64 records lie between the
        // directory and the end record
        if size == MAX_SIZE || start == MAX_SIZE {
            return Err(damaged("ZIP64 is not supported"));
        }
        // one layout only, so that every reader sees the same entries: the
        // end record's comment reaches the end of the file, the directory
        // ends where the end record starts, and (below) the first entry
        // starts the file
        if end + 22 + comment != tail.len() {
            return Err(broken());
        }
        if start + size != length - tail_length + end as u64 {
            return Err(damaged("the ZIP directory is out of range"));
        }
        let directory = read_at(&file, start, size as usize)?;
        let mut c = Cursor { data: &directory, at: 0 };
        let mut entries = Vec::with_capacity(usize::from(count));
        let mut first = start; // the smallest offset of a local header
        for _ in 0..count {
            let entry = read_central(&mut c)?.ok_or_else(|| damaged("damaged ZIP directory"))?;
            first = first.min(entry.offset);
            entries.push(entry);
        }
        // the directory holds exactly the entries the end record counts: a
        // reader that goes by the directory would see other entries
        if c.at != directory.len() {
            return Err(damaged("the ZIP directory holds more than its entries"));
        }
        // nothing in front of the first entry: no prepended data whose
        // offsets other readers would shift
        if count > 0 && first != 0 {
            return Err(damaged("the ZIP file has data before its first entry"));
        }
        Ok(ZipReader { file, directory: start, entries })
    }

    /// Checks what the directory declares of each entry, before an import
    /// writes anything and after it checked its target: a stored entry as
    /// long as its content, data inside the file and before the directory,
    /// a CRC-32 of 0 only for empty content (no other CRC-32 is 0 so
    /// rarely), local headers and data descriptors that repeat the
    /// directory, and no entry (its local header, data and data descriptor)
    /// reaching into the next entry. `DamagedArchive` otherwise.
    pub(crate) fn check(&self) -> Result<()> {
        for e in self.entries.iter().filter(|e| !e.is_dir) {
            if e.method == STORED && e.compressed != e.size {
                return Err(damaged(format!("the ZIP entry {:?} is damaged", e.name)));
            }
            if e.offset + LOCAL_RECORD + e.compressed > self.directory {
                return Err(damaged(format!("the ZIP entry {:?} is out of range", e.name)));
            }
            if e.crc == 0 && e.size > 0 {
                return Err(damaged(format!("the ZIP entry {:?} has no CRC-32", e.name)));
            }
        }
        // every entry, its local header and data, ends before the next starts
        let mut order: Vec<&ZipEntry> = self.entries.iter().collect();
        order.sort_by_key(|e| e.offset);
        for (k, e) in order.iter().enumerate() {
            let next = order.get(k + 1).map_or(self.directory, |n| n.offset);
            if e.local_end(&self.file, next)? > next {
                return Err(damaged(format!("the ZIP entry {:?} overlaps another", e.name)));
            }
        }
        Ok(())
    }

    /// The content of a file entry, read piece by piece. A read fails with
    /// `DamagedArchive` as soon as the content would be longer than the
    /// entry declares, and at the end if it is shorter or its CRC-32 does
    /// not match.
    pub(crate) fn reader(&self, e: &ZipEntry) -> Result<Box<dyn Read + '_>> {
        let (extra_start, start, end) = e.data_range(&self.file)?;
        // at most 64 KiB
        let extra = read_at(&self.file, extra_start, (start - extra_start) as usize)?;
        if extra.len() as u64 != start - extra_start {
            return Err(damaged("the local header of a ZIP entry was not found"));
        }
        if has_zip64(&extra) {
            return Err(damaged("ZIP64 is not supported"));
        }
        if end > self.directory {
            return Err(damaged(format!("the ZIP entry {:?} is out of range", e.name)));
        }
        let section = Section { file: &self.file, at: start, left: e.compressed };
        let inner: Box<dyn Read + '_> =
            if e.method == DEFLATED { Box::new(Inflater::new(section, false)) } else { Box::new(section) };
        Ok(Box::new(Checked { inner, name: e.name.clone(), size: e.size, crc: e.crc, total: 0, sum: Crc::new() }))
    }
}

/// One central directory record; `None` if it is cut off or not one.
fn read_central(c: &mut Cursor<'_>) -> Result<Option<ZipEntry>> {
    let Some(fields) = (|| {
        if c.u32()? != CENTRAL_HEADER {
            return None;
        }
        c.bytes(4)?;
        let flags = c.u16()?;
        let method = c.u16()?;
        c.bytes(4)?; // time, date
        let crc = c.u32()?;
        let compressed = u64::from(c.u32()?);
        let uncompressed = u64::from(c.u32()?);
        let (name_length, extra_length, comment_length) = (c.u16()?, c.u16()?, c.u16()?);
        c.bytes(8)?;
        let offset = u64::from(c.u32()?);
        let name = c.bytes(usize::from(name_length))?;
        let extra = c.bytes(usize::from(extra_length))?;
        c.bytes(usize::from(comment_length))?;
        Some((flags, method, crc, compressed, uncompressed, offset, name, extra))
    })() else {
        return Ok(None);
    };
    let (flags, method, crc, compressed, uncompressed, offset, raw_name, extra) = fields;
    if flags & 1 != 0 {
        return Err(damaged("encrypted ZIP entries are not supported"));
    }
    if compressed == MAX_SIZE || uncompressed == MAX_SIZE || offset == MAX_SIZE || has_zip64(extra) {
        return Err(damaged("ZIP64 is not supported"));
    }
    let name = match std::str::from_utf8(raw_name) {
        Ok(s) => s.to_owned(),
        Err(_) if flags & UTF8_FLAG != 0 => {
            return Err(damaged("a ZIP entry name is not valid UTF-8 despite its flag"));
        }
        // without the flag: UTF-8 if it is valid (many tools omit the flag), else Latin-1
        Err(_) => raw_name.iter().map(|&b| char::from(b)).collect(),
    };
    if let Some(dir) = name.strip_suffix('/') {
        // a folder holds no data, and no reader may see a method it lacks
        if method != STORED && method != DEFLATED || compressed != 0 || uncompressed != 0 {
            return Err(damaged("a ZIP folder entry has data"));
        }
        return Ok(Some(ZipEntry {
            name: dir.to_owned(),
            is_dir: true,
            size: 0,
            method,
            crc,
            compressed: 0,
            offset,
            flags,
            raw_name: raw_name.to_vec(),
        }));
    }
    // what the entry declares is checked before anything is read; its
    // sizes by `check`
    if method != STORED && method != DEFLATED {
        return Err(damaged(format!("ZIP compression method {method} is not supported")));
    }
    Ok(Some(ZipEntry {
        name,
        is_dir: false,
        size: uncompressed,
        method,
        crc,
        compressed,
        offset,
        flags,
        raw_name: raw_name.to_vec(),
    }))
}

/// `left` bytes of a file from `at`.
struct Section<'a> {
    file: &'a File,
    at: u64,
    left: u64,
}

impl Read for Section<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.left == 0 || buf.is_empty() {
            return Ok(0);
        }
        let n = buf.len().min(usize::try_from(self.left).unwrap_or(usize::MAX)).min(64 << 10);
        let mut f = self.file;
        f.seek(SeekFrom::Start(self.at))?;
        let got = f.read(&mut buf[..n])?;
        if got == 0 {
            return Err(io::Error::other(damaged("a ZIP entry is cut off")));
        }
        self.at += got as u64;
        self.left -= got as u64;
        Ok(got)
    }
}

/// Checks content against its declared size and CRC-32 while it is read;
/// every error is `DamagedArchive`.
struct Checked<'a> {
    inner: Box<dyn Read + 'a>,
    name: String,
    size: u64,
    crc: u32,
    total: u64,
    sum: Crc,
}

impl Read for Checked<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = loop {
            match self.inner.read(buf) {
                Ok(n) => break n,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(e) => return Err(as_damaged(e)),
            }
        };
        self.total += n as u64;
        if self.total > self.size {
            return Err(io::Error::other(damaged(format!("the ZIP entry {:?} is longer than it declares", self.name))));
        }
        self.sum.update(&buf[..n]);
        if n == 0 && !buf.is_empty() && (self.total != self.size || self.sum.sum() != self.crc) {
            return Err(io::Error::other(damaged(format!("the ZIP entry {:?} is damaged", self.name))));
        }
        Ok(n)
    }
}

/// Inflates a raw deflate stream (ZIP) or a zlib stream (SQLite Archive)
/// and refuses, as damage (SPECIFICATION 2.13), a stream that ends before its
/// final block (and, for zlib, its checksum) and any byte after its end.
pub(crate) struct Inflater<R> {
    source: R,
    state: Decompress,
    input: Box<[u8]>,
    pos: usize,
    len: usize,
    /// The source has nothing more.
    eof: bool,
    /// The stream ended, and nothing came after it.
    done: bool,
}

impl<R: Read> Inflater<R> {
    pub(crate) fn new(source: R, zlib: bool) -> Self {
        let input = vec![0; 32 << 10].into_boxed_slice();
        Inflater { source, state: Decompress::new(zlib), input, pos: 0, len: 0, eof: false, done: false }
    }

    fn broken(what: &str) -> io::Error {
        io::Error::other(damaged(format!("a deflate stream {what}")))
    }

    /// Fills the input buffer once it is used up; `false` at the end.
    fn refill(&mut self) -> io::Result<bool> {
        if self.pos < self.len {
            return Ok(true);
        }
        loop {
            match self.source.read(&mut self.input) {
                Ok(n) => {
                    (self.pos, self.len) = (0, n);
                    return Ok(n > 0);
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(e) => return Err(e),
            }
        }
    }
}

impl<R: Read> Read for Inflater<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.done || buf.is_empty() {
            return Ok(0);
        }
        loop {
            if !self.eof && !self.refill()? {
                self.eof = true;
            }
            let flush = if self.eof { FlushDecompress::Finish } else { FlushDecompress::None };
            let (before_in, before_out) = (self.state.total_in(), self.state.total_out());
            let status = self
                .state
                .decompress(&self.input[self.pos..self.len], buf, flush)
                .map_err(|e| Self::broken(&format!("is damaged: {e}")))?;
            self.pos += (self.state.total_in() - before_in) as usize;
            let produced = (self.state.total_out() - before_out) as usize;
            if status == Status::StreamEnd {
                // nothing may follow, in the buffer or the source
                if self.pos < self.len || (!self.eof && self.refill()?) {
                    return Err(Self::broken("has data after its end"));
                }
                self.done = true;
                return Ok(produced);
            }
            if produced > 0 {
                return Ok(produced);
            }
            if self.eof {
                return Err(Self::broken("ends early"));
            }
            if self.pos < self.len && self.state.total_in() == before_in {
                return Err(Self::broken("does not progress"));
            }
        }
    }
}

/// An error of reading an archive's content as `DamagedArchive`.
pub(crate) fn as_damaged(e: io::Error) -> io::Error {
    match Error::from_io(&e) {
        Some(Error::DamagedArchive(_)) => e,
        _ => io::Error::other(damaged(e.to_string())),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dos_times() {
        // 2024-05-06 07:08:10 UTC
        assert_eq!(dos_time(1_714_979_290_000), ((44 << 9) | (5 << 5) | 6, (7 << 11) | (8 << 5) | 5));
        assert_eq!(dos_time(0), (1 << 5 | 1, 0));
        assert_eq!(dos_time(-1), (1 << 5 | 1, 0));
        // 2107-12-31 23:59:58 is the last time MS-DOS holds
        let last = (127 << 9 | 12 << 5 | 31, 23 << 11 | 59 << 5 | 29);
        assert_eq!(dos_time(4_354_819_198_000), last);
        assert_eq!(dos_time(4_354_819_200_000), last);
        assert_eq!(dos_time(i64::MAX), last);
        assert_eq!(civil_from_days(0), (1970, 1, 1));
        assert_eq!(civil_from_days(-1), (1969, 12, 31));
        assert_eq!(civil_from_days(11_016), (2000, 2, 29));
    }

    /// A ZIP file of `count` empty stored entries named by number, and
    /// `between` the directory and the end record.
    fn many_entries(count: usize, between: &[u8]) -> Vec<u8> {
        let (mut out, mut directory) = (Vec::new(), Vec::new());
        for i in 0..count {
            let name = i.to_string();
            let offset = out.len() as u32;
            out.extend(0x04034b50u32.to_le_bytes());
            out.extend([20, 0, 0, 0, 0, 0, 0, 0, 0x21, 0]);
            out.extend([0; 12]);
            out.extend((name.len() as u16).to_le_bytes());
            out.extend([0, 0]);
            out.extend(name.as_bytes());
            directory.extend(0x02014b50u32.to_le_bytes());
            directory.extend([20, 3, 20, 0, 0, 0, 0, 0, 0, 0, 0x21, 0]);
            directory.extend([0; 12]);
            directory.extend((name.len() as u16).to_le_bytes());
            directory.extend([0; 8]);
            directory.extend((0o100644u32 << 16).to_le_bytes());
            directory.extend(offset.to_le_bytes());
            directory.extend(name.as_bytes());
        }
        let start = out.len() as u32;
        out.extend(&directory);
        out.extend(between);
        out.extend(END.to_le_bytes());
        out.extend([0, 0, 0, 0]);
        out.extend((count as u16).to_le_bytes());
        out.extend((count as u16).to_le_bytes());
        out.extend((directory.len() as u32).to_le_bytes());
        out.extend(start.to_le_bytes());
        out.extend([0, 0]);
        out
    }

    // An end record that counts 65,535 entries holds that many when no ZIP64
    // records come before it; with them, the file is refused.
    #[test]
    fn sixty_five_thousand_five_hundred_thirty_five_entries() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.zip");
        std::fs::write(&path, many_entries(MAX_ENTRIES, &[])).unwrap();
        let r = ZipReader::open(&path).unwrap();
        assert_eq!(r.entries.len(), MAX_ENTRIES);
        r.check().unwrap();
        let mut zip64 = 0x06064b50u32.to_le_bytes().to_vec();
        zip64.extend([0; 52]);
        zip64.extend(0x07064b50u32.to_le_bytes());
        zip64.extend([0; 16]);
        std::fs::write(&path, many_entries(MAX_ENTRIES, &zip64)).unwrap();
        assert!(matches!(ZipReader::open(&path), Err(Error::DamagedArchive(_))));
    }

    #[test]
    fn zip64_extra() {
        assert!(has_zip64(&[1, 0, 0, 0]));
        assert!(!has_zip64(&[0x75, 0x78, 4, 0, 0, 0, 0, 0]));
        assert!(has_zip64(&[0x75, 0x78, 0, 0, 1, 0, 0, 0]));
        assert!(!has_zip64(&[1]));
    }
}
