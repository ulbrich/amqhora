//! Import of a folder, a ZIP file or an SQLite Archive.

use std::collections::BTreeMap;
use std::fs;
use std::io::{self, Read};
use std::path::{Path, PathBuf};

use rusqlite::types::ValueRef;
use rusqlite::{Connection, OpenFlags, params};
use sha2::{Digest, Sha256};

use super::{Archive, ImportOptions, MAX_SQLAR_SECONDS, fill, from_io};
use crate::container::{Container, Inner, open_database};
use crate::content::{Bytes, ContentSource, VersionOptions};
use crate::encryption::Hasher;
use crate::error::{Code, Error, Result, fail};
use crate::id::{ContentHash, Id};
use crate::node::Kind;
use crate::zip::{Inflater, ZipReader, as_damaged, damaged};

impl Container {
    /// Imports a folder of the file system, a ZIP file or an SQLite Archive
    /// into the folder `into` ([`Id::ROOT`] for the root), in one
    /// transaction: all of it or nothing. The target is checked first
    /// (`NOT_FOUND`, `NOT_A_FOLDER`), then what the archive declares, then
    /// the entries are imported in order. Only a source that cannot be read
    /// as the format at all fails before the target is checked: a folder
    /// that is missing, a ZIP file whose directory is damaged or uses what
    /// is not supported, an SQLite Archive that is no database, has no
    /// `sqlar` table or a value of the wrong type in it. Folders that exist
    /// already are reused; a file whose name is taken fails with
    /// `NAME_TAKEN`, a name that breaks the rules (SPECIFICATION 2.2), also one
    /// that is not UTF-8, with `INVALID_NAME` at its entry. Every file gets
    /// one version with its content. Symbolic links are skipped. It returns
    /// the number of files.
    ///
    /// Archives are untrusted: the content of a file in a folder or of a ZIP
    /// entry is read, inflated and stored one piece at a time, so it never
    /// has to fit in memory. An SQLite Archive entry is the exception: its
    /// stored BLOB, compressed or not, is read into memory whole, and only
    /// inflating and storing go piece by piece. A
    /// damaged archive, an entry that inflates to more or less than it
    /// declares, and an SQLite Archive whose `sqlar` is not a table or holds
    /// values of the wrong type fail with [`Error::DamagedArchive`].
    pub fn import(&self, path: impl AsRef<Path>, format: Archive, into: Id, options: ImportOptions<'_>) -> Result<u64> {
        let path = path.as_ref();
        let source: Box<dyn Source> = match format {
            Archive::Folder => Box::new(FolderSource::open(path)?),
            Archive::Zip => Box::new(ZipSource::open(path)?),
            Archive::Sqlar => Box::new(SqlarSource::open(path)?),
        };
        let items = source.items();
        // before the lock: the callback may call the container
        let media_types: Vec<String> = items
            .iter()
            .map(|item| match (&item.size, &options.media_type_of, std::str::from_utf8(&item.path)) {
                (None, _, _) => String::new(),
                // a name that is not UTF-8 fails at its entry, before the
                // media type counts
                (Some(_), _, Err(_)) => String::new(),
                (Some(_), Some(f), Ok(path)) => f(path),
                (Some(_), None, Ok(_)) => "application/octet-stream".to_owned(),
            })
            .collect();
        let sealed = options.sealed;
        let inner = self.guard();
        inner.transaction(true, |i| {
            let top = i.existing(into)?;
            if top.is_file() {
                return Err(fail(Code::NotAFolder, format!("node {into} is a file")));
            }
            // damage the directory declares, before anything is written
            source.check()?;
            let mut folders: BTreeMap<Vec<u8>, Id> = BTreeMap::from([(Vec::new(), top.id)]);
            let mut files = 0;
            for (k, item) in items.iter().enumerate() {
                let Some(size) = item.size else {
                    i.folder_at(&mut folders, &item.path, sealed)?;
                    continue;
                };
                let (above, name) = match item.path.iter().rposition(|&b| b == b'/') {
                    Some(k) => (&item.path[..k], &item.path[k + 1..]),
                    None => (&[][..], &item.path[..]),
                };
                let parent = i.folder_at(&mut folders, above, sealed)?;
                let name = utf8_name(name)?;
                let file = i.insert_new_in(|i, id, now| i.create_body(Kind::File, parent, name, sealed, id, now))?;
                i.write_item(file, size, &|| source.open(k), &media_types[k], sealed)?;
                files += 1;
            }
            Ok(files)
        })
    }
}

impl Inner {
    /// The folder at `path` (`/` between the parts) below the import's
    /// target: found among the folders not in the trash, or created, and
    /// every folder above it too, from the top down. It walks without
    /// recursion: creating a folder too deep fails with `NESTED_TOO_DEEP`
    /// however long the path is. A name that is not UTF-8 is
    /// `INVALID_NAME` where the folder would be created.
    fn folder_at(&self, folders: &mut BTreeMap<Vec<u8>, Id>, path: &[u8], sealed: bool) -> Result<Id> {
        if let Some(&known) = folders.get(path) {
            return Ok(known);
        }
        let mut parent = folders[&[][..]];
        let mut end = 0;
        for name in path.split(|&b| b == b'/') {
            end += name.len();
            let key = &path[..end];
            end += 1; // the `/` after it
            if let Some(&known) = folders.get(key) {
                parent = known;
                continue;
            }
            // no folder of a valid file has such a name, so it is created,
            // and creating checks the name first
            let name = utf8_name(name)?;
            let existing = self.select_ids(
                "SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND type = 'folder' \
                 AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?)",
                params![parent, name, self.name_mac(name)],
            )?;
            parent = match existing.first() {
                Some(&id) => id,
                None => self.insert_new_in(|i, id, now| i.create_body(Kind::Folder, parent, name, sealed, id, now))?,
            };
            folders.insert(key.to_owned(), parent);
        }
        Ok(parent)
    }

    /// [`Container::write`] for an imported file's content, inside the
    /// caller's transaction. Content larger than a chunk is read twice: once
    /// for the hash, once to store it chunk by chunk. The second pass hashes
    /// again and fails with [`Error::DamagedArchive`] unless it read what the
    /// first hashed, which rolls back what it stored.
    pub(crate) fn write_item<'r>(
        &self,
        file: Id,
        size: u64,
        open: &dyn Fn() -> Result<Box<dyn Read + 'r>>,
        media_type: &str,
        sealed: bool,
    ) -> Result<()> {
        let note = VersionOptions::new().sealed(sealed);
        let chunk_size = self.chunk_size;
        if i64::try_from(size).is_err() {
            return Err(damaged("an entry is too large"));
        }
        if size <= chunk_size as u64 {
            let mut content = Vec::new();
            each_piece(open, size, chunk_size, &mut |piece| {
                content.extend_from_slice(piece);
                Ok(())
            })?;
            let mut source = Bytes { sum: Sha256::digest(&content).into(), content: &content };
            self.insert_new_in(|i, vid, now| i.write_body(file, size, media_type, &note, &mut source, vid, now))?;
        } else {
            let mut source = TwoPasses { open, size, sealed, first: ContentHash([0; 32]) };
            self.insert_new_in(|i, vid, now| i.write_body(file, size, media_type, &note, &mut source, vid, now))?;
        }
        Ok(())
    }
}

/// Content read twice: once for the hash, once to store it.
struct TwoPasses<'a, 'b> {
    open: &'a dyn Fn() -> Result<Box<dyn Read + 'b>>,
    size: u64,
    /// Whether the hash is keyed: sealed content.
    sealed: bool,
    first: ContentHash,
}

impl TwoPasses<'_, '_> {
    /// The hash of the pieces that pass to `emit`.
    fn hashed(
        &self,
        inner: &Inner,
        chunk_size: usize,
        emit: &mut dyn FnMut(&[u8]) -> Result<()>,
    ) -> Result<ContentHash> {
        let key = if self.sealed { Some(&inner.key()?.content[..]) } else { None };
        let mut hashing = Hasher::new(key);
        each_piece(self.open, self.size, chunk_size, &mut |piece| {
            hashing.update(piece);
            emit(piece)
        })?;
        Ok(hashing.finish())
    }
}

impl ContentSource for TwoPasses<'_, '_> {
    fn hash(&mut self, inner: &Inner, sealed: bool) -> Result<ContentHash> {
        self.sealed = sealed;
        self.first = self.hashed(inner, inner.chunk_size, &mut |_| Ok(()))?;
        Ok(self.first)
    }

    fn chunks(&mut self, inner: &Inner, chunk_size: usize, emit: &mut dyn FnMut(&[u8]) -> Result<()>) -> Result<()> {
        let second = self.hashed(inner, chunk_size, emit)?;
        if second != self.first {
            return Err(damaged("content changed or is not as long as declared"));
        }
        Ok(())
    }
}

/// Reads content in pieces of `piece_size` bytes (the last may be shorter)
/// and fails once it is longer, or at the end shorter, than `size`.
fn each_piece<'r>(
    open: &dyn Fn() -> Result<Box<dyn Read + 'r>>,
    size: u64,
    piece_size: usize,
    f: &mut dyn FnMut(&[u8]) -> Result<()>,
) -> Result<()> {
    let mut r = open()?;
    let mut buf = vec![0u8; (piece_size as u64).min(size.saturating_add(1)).max(1) as usize];
    let changed = || damaged("content changed or is not as long as declared");
    let mut total: u64 = 0;
    loop {
        let (n, eof) = fill(&mut r, &mut buf).map_err(from_io)?;
        total += n as u64;
        if total > size {
            return Err(changed());
        }
        if n > 0 {
            f(&buf[..n])?;
        }
        if eof {
            break;
        }
    }
    if total != size {
        return Err(changed());
    }
    Ok(())
}

/// A part of an imported path as a name: `INVALID_NAME` unless it is
/// UTF-8. The other rules of names are checked when the node is created.
fn utf8_name(name: &[u8]) -> Result<&str> {
    std::str::from_utf8(name).map_err(|_| fail(Code::InvalidName, "an archive name is not UTF-8"))
}

/// One entry of an import: a folder (`size` is `None`) or a file.
struct ImportItem {
    /// `/` between the parts; the bytes as the archive has them, which
    /// need not be UTF-8: such a name fails at its entry, after the target
    /// and the archive's structure are checked.
    path: Vec<u8>,
    size: Option<u64>,
}

/// What an import reads: its entries, and the content of each file.
trait Source {
    fn items(&self) -> &[ImportItem];
    /// Checks what the source declares of its entries, once the import's
    /// target is checked and before anything is written.
    fn check(&self) -> Result<()> {
        Ok(())
    }
    /// The content of item `k`; each call reads it from the start.
    fn open(&self, k: usize) -> Result<Box<dyn Read + '_>>;
}

/// A folder of the file system, without following links; files are read
/// when they are imported.
struct FolderSource {
    items: Vec<ImportItem>,
    /// Where each file of `items` is and which file it was when it was
    /// listed; `None` for a folder.
    paths: Vec<Option<ListedFile>>,
    /// The folders listed, the root first; a file is opened through them.
    #[cfg_attr(not(any(target_os = "linux", target_os = "macos")), allow(dead_code))]
    folders: Vec<ListedFolder>,
}

/// A file as it was listed.
struct ListedFile {
    path: PathBuf,
    /// Its folder in [`FolderSource::folders`].
    #[cfg_attr(not(any(target_os = "linux", target_os = "macos")), allow(dead_code))]
    folder: usize,
    key: Option<FileKey>,
}

/// A folder as it was listed.
#[cfg_attr(not(any(target_os = "linux", target_os = "macos")), allow(dead_code))]
struct ListedFolder {
    path: PathBuf,
    /// The folder it is in, in [`FolderSource::folders`]; `None` for the root.
    parent: Option<usize>,
    key: Option<FileKey>,
}

/// Which file a path leads to: device and inode on Unix.
type FileKey = (u64, u64);

/// The [`FileKey`] of a file; `None` where the platform has none.
fn file_key(m: &fs::Metadata) -> Option<FileKey> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Some((m.dev(), m.ino()))
    }
    #[cfg(not(unix))]
    {
        let _ = m;
        None
    }
}

impl FolderSource {
    fn open(root: &Path) -> Result<FolderSource> {
        if !fs::metadata(root)?.is_dir() {
            return Err(Error::Io(io::Error::new(
                io::ErrorKind::NotADirectory,
                format!("{} is not a folder", root.display()),
            )));
        }
        // the root itself may be a link
        let base = fs::canonicalize(root)?;
        let (mut items, mut paths) = (Vec::new(), Vec::new());
        let mut folders = vec![ListedFolder { path: base.clone(), parent: None, key: file_key(&fs::metadata(&base)?) }];
        // per folder on the way down: its path, its index in `folders` and
        // the entries still to go, a stack of its own rather than recursion
        let mut stack = vec![(Vec::new(), 0, sorted_entries(&base)?)];
        while let Some((prefix, folder, entries)) = stack.last_mut() {
            let folder = *folder;
            let Some(e) = entries.next() else {
                stack.pop();
                continue;
            };
            let mut path = prefix.clone();
            path.extend_from_slice(e.file_name().as_encoded_bytes());
            let kind = e.file_type()?;
            if kind.is_dir() {
                items.push(ImportItem { path: path.clone(), size: None });
                paths.push(None);
                path.push(b'/');
                // of the entry itself, not of what a link leads to
                folders.push(ListedFolder { path: e.path(), parent: Some(folder), key: file_key(&e.metadata()?) });
                stack.push((path, folders.len() - 1, sorted_entries(&e.path())?));
            } else if kind.is_file() {
                let m = e.metadata()?;
                items.push(ImportItem { path, size: Some(m.len()) });
                paths.push(Some(ListedFile { path: e.path(), folder, key: file_key(&m) }));
            } // links and special files are skipped
        }
        Ok(FolderSource { items, paths, folders })
    }
}

/// The entries of a folder, by name.
fn sorted_entries(dir: &Path) -> Result<std::vec::IntoIter<fs::DirEntry>> {
    let mut entries = fs::read_dir(dir)?.collect::<io::Result<Vec<_>>>()?;
    entries.sort_by_key(|e| e.file_name());
    Ok(entries.into_iter())
}

impl Source for FolderSource {
    fn items(&self) -> &[ImportItem] {
        &self.items
    }

    fn open(&self, k: usize) -> Result<Box<dyn Read + '_>> {
        let file = self.paths[k].as_ref().ok_or_else(|| Error::Internal("a folder has no content".into()))?;
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        {
            self.open_listed(file)
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos")))]
        {
            open_last_part(file)
        }
    }
}

/// A file or folder replaced since the folder was listed.
fn changed() -> Error {
    damaged("a file or folder was replaced since the folder was listed")
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
impl FolderSource {
    /// Opens `file` from the root of the import, part by part: each folder
    /// without following a link and checked to be the folder listed (device
    /// and inode), then the file the same way. A link or another folder put
    /// anywhere on the way since the listing is content that changed.
    fn open_listed(&self, file: &ListedFile) -> Result<Box<dyn Read + '_>> {
        use rustix::fs::{CWD, FileType, Mode, OFlags};
        use rustix::io::Errno;
        let open_error = |path: &Path, e: Errno| -> Error {
            if e == Errno::LOOP || e == Errno::NOTDIR {
                changed()
            } else {
                Error::Io(io::Error::new(io::Error::from(e).kind(), format!("{}: {e}", path.display())))
            }
        };
        let mut chain = Vec::new();
        let mut at = Some(file.folder);
        while let Some(i) = at {
            chain.push(&self.folders[i]);
            at = self.folders[i].parent;
        }
        let dir_flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
        let mut fd: Option<std::os::fd::OwnedFd> = None;
        for f in chain.iter().rev() {
            let next = match &fd {
                None => rustix::fs::openat(CWD, &f.path, dir_flags, Mode::empty()),
                Some(fd) => rustix::fs::openat(fd, last_part(&f.path), dir_flags, Mode::empty()),
            }
            .map_err(|e| open_error(&f.path, e))?;
            let st = rustix::fs::fstat(&next).map_err(io::Error::from)?;
            if FileType::from_raw_mode(st.st_mode) != FileType::Directory
                || f.key.is_some_and(|key| key != (st.st_dev as u64, st.st_ino as u64))
            {
                return Err(changed());
            }
            fd = Some(next);
        }
        let fd = fd.ok_or_else(|| Error::Internal("a file outside every folder".into()))?;
        let f = rustix::fs::openat(
            &fd,
            last_part(&file.path),
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(|e| open_error(&file.path, e))?;
        let f = fs::File::from(f);
        let m = f.metadata()?;
        if !m.is_file() || (file.key.is_some() && file_key(&m) != file.key) {
            return Err(changed());
        }
        Ok(Box::new(f))
    }
}

/// The last part of a listed path.
#[cfg(any(target_os = "linux", target_os = "macos"))]
fn last_part(path: &Path) -> &std::ffi::OsStr {
    path.file_name().unwrap_or(path.as_os_str())
}

/// Opens `file` by its path, checking only its last part: elsewhere than on
/// Linux and macOS.
#[cfg_attr(any(target_os = "linux", target_os = "macos"), allow(dead_code))]
fn open_last_part(file: &ListedFile) -> Result<Box<dyn Read + 'static>> {
    let (path, key) = (&file.path, &file.key);
    let mut options = fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::custom_flags(&mut options, rustix::fs::OFlags::NOFOLLOW.bits() as i32);
    let f = match options.open(path) {
        #[cfg(unix)]
        Err(e) if e.raw_os_error() == Some(rustix::io::Errno::LOOP.raw_os_error()) => return Err(changed()),
        r => r?,
    };
    if key.is_some() && file_key(&f.metadata()?) != *key {
        return Err(changed());
    }
    Ok(Box::new(f))
}

/// A ZIP file; content is checked against its size and CRC-32 while it is
/// read.
struct ZipSource {
    zip: ZipReader,
    items: Vec<ImportItem>,
}

impl ZipSource {
    fn open(path: &Path) -> Result<ZipSource> {
        let zip = ZipReader::open(path)?;
        let items = zip
            .entries
            .iter()
            .map(|e| ImportItem { path: e.name.clone().into_bytes(), size: (!e.is_dir).then_some(e.size) })
            .collect();
        Ok(ZipSource { zip, items })
    }
}

impl Source for ZipSource {
    fn items(&self) -> &[ImportItem] {
        &self.items
    }

    fn check(&self) -> Result<()> {
        self.zip.check()
    }

    fn open(&self, k: usize) -> Result<Box<dyn Read + '_>> {
        self.zip.reader(&self.zip.entries[k])
    }
}

/// The directories and regular files of an SQLite Archive, opened read-only
/// and without trusting its schema; the content of one row is read at a
/// time, inflated piece by piece.
struct SqlarSource {
    db: Connection,
    items: Vec<ImportItem>,
    /// How each item's row is found again.
    rows: Vec<RowKey>,
    /// A name of the rowid that no column of `sqlar` takes; `None` for a
    /// table without rowid.
    rowid: Option<&'static str>,
}

/// How [`SqlarSource::open`] finds an item's row again.
#[derive(Clone, Copy)]
enum RowKey {
    /// By the rowid the listing read: a crafted `name` column that compares
    /// without case (`COLLATE NOCASE`) cannot give one entry another's data.
    Rowid(i64),
    /// By the exact bytes of its name, in a table without rowid; a name two
    /// rows hold is a damaged archive.
    Name,
}

impl SqlarSource {
    fn open(path: &Path) -> Result<SqlarSource> {
        fs::metadata(path)?;
        Self::read(path).map_err(|e| match e {
            Error::DamagedArchive(_) | Error::Format { .. } => e,
            e => damaged(format!("not an SQLite Archive: {e}")),
        })
    }

    fn read(path: &Path) -> Result<SqlarSource> {
        let db = open_database(path, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
        db.set_db_config(rusqlite::config::DbConfig::SQLITE_DBCONFIG_DEFENSIVE, true)?;
        db.set_db_config(rusqlite::config::DbConfig::SQLITE_DBCONFIG_TRUSTED_SCHEMA, false)?;
        db.execute_batch("PRAGMA trusted_schema = OFF")?;
        let kind: Option<Vec<u8>> = db
            .query_row("SELECT type FROM sqlite_schema WHERE name = 'sqlar' COLLATE NOCASE", [], |r| {
                Ok(match r.get_ref(0)? {
                    ValueRef::Text(b) => Some(b.to_vec()),
                    _ => None,
                })
            })
            .or_else(|e| if e == rusqlite::Error::QueryReturnedNoRows { Ok(None) } else { Err(e) })?;
        if kind.as_deref() != Some(b"table") {
            return Err(damaged("not an SQLite Archive: no table sqlar"));
        }
        let rowid = rowid_name(&db)?;
        let (mut items, mut rows) = (Vec::new(), Vec::new());
        {
            let query = format!(
                "SELECT name, mode, mtime, sz, typeof(data), {} FROM sqlar ORDER BY name",
                rowid.unwrap_or("NULL")
            );
            let mut stmt = db.prepare(&query)?;
            let mut found = stmt.query([])?;
            while let Some(r) = found.next()? {
                if let Some(item) = sqlar_item(r)? {
                    items.push(item);
                    rows.push(match r.get_ref(5)? {
                        ValueRef::Integer(k) => RowKey::Rowid(k),
                        _ => RowKey::Name,
                    });
                }
            }
        }
        Ok(SqlarSource { db, items, rows, rowid })
    }
}

/// A name of the rowid of `sqlar` that no column of it takes, or `None`
/// for a table without rowid or with columns of all three names.
fn rowid_name(db: &Connection) -> Result<Option<&'static str>> {
    let without_rowid: bool = db
        .query_row(
            "SELECT wr FROM pragma_table_list WHERE schema = 'main' AND name = 'sqlar' COLLATE NOCASE",
            [],
            |r| r.get(0),
        )
        .or_else(|e| if e == rusqlite::Error::QueryReturnedNoRows { Ok(false) } else { Err(e) })?;
    if without_rowid {
        return Ok(None);
    }
    let mut columns = Vec::new();
    {
        let mut stmt = db.prepare("SELECT name FROM pragma_table_xinfo('sqlar')")?;
        let mut found = stmt.query([])?;
        while let Some(r) = found.next()? {
            if let ValueRef::Text(name) = r.get_ref(0)? {
                columns.push(name.to_ascii_lowercase());
            }
        }
    }
    Ok(["rowid", "_rowid_", "oid"].into_iter().find(|alias| !columns.iter().any(|c| c == alias.as_bytes())))
}

/// One row of `sqlar` as an item; `None` for a link; `DamagedArchive` for a
/// value of the wrong type.
fn sqlar_item(r: &rusqlite::Row<'_>) -> Result<Option<ImportItem>> {
    let wrong = || damaged("an SQLite Archive row has a value of the wrong type");
    let ValueRef::Text(raw) = r.get_ref(0)? else {
        return Err(wrong());
    };
    // checked at the entry, after the target and the whole archive
    let name = raw.to_vec();
    let (ValueRef::Integer(mode), ValueRef::Integer(mtime), ValueRef::Integer(size)) =
        (r.get_ref(1)?, r.get_ref(2)?, r.get_ref(3)?)
    else {
        return Err(wrong());
    };
    if size < 0 {
        return Err(wrong());
    }
    let data_type = r.get_ref(4)?;
    if !matches!(data_type, ValueRef::Text(b"blob" | b"null")) {
        return Err(damaged(format!("the archive entry {:?} is not a BLOB", String::from_utf8_lossy(&name))));
    }
    if !(-MAX_SQLAR_SECONDS..=MAX_SQLAR_SECONDS).contains(&mtime) {
        return Err(damaged(format!("the archive entry {:?} has an invalid time", String::from_utf8_lossy(&name))));
    }
    Ok(match mode & 0xf000 {
        0x4000 => Some(ImportItem { path: name, size: None }),
        0x8000 => Some(ImportItem { path: name, size: Some(size as u64) }),
        _ => None,
    })
}

impl Source for SqlarSource {
    fn items(&self) -> &[ImportItem] {
        &self.items
    }

    fn open(&self, k: usize) -> Result<Box<dyn Read + '_>> {
        let item = &self.items[k];
        // only an entry with a valid name is read
        let name = utf8_name(&item.path)?;
        let not_blob = || damaged(format!("the archive entry {name:?} is not a BLOB"));
        let data = |r: &rusqlite::Row<'_>| -> Result<Option<Vec<u8>>> {
            match r.get_ref(0)? {
                ValueRef::Blob(b) => Ok(Some(b.to_vec())),
                ValueRef::Null => Ok(None),
                _ => Err(not_blob()),
            }
        };
        let mut stored = None;
        match (self.rows[k], self.rowid) {
            (RowKey::Rowid(row), Some(rowid)) => {
                let mut stmt = self.db.prepare(&format!("SELECT data FROM sqlar WHERE {rowid} = ?"))?;
                let mut found = stmt.query([row]).map_err(|e| damaged(e.to_string()))?;
                let r = found.next().map_err(|e| damaged(e.to_string()))?.ok_or_else(not_blob)?;
                stored = data(r)?;
            }
            _ => {
                // the exact bytes, whatever collation the column has
                let mut stmt = self.db.prepare("SELECT data FROM sqlar WHERE name = ?1 COLLATE BINARY")?;
                let mut found = stmt.query([name]).map_err(|e| damaged(e.to_string()))?;
                let mut rows = 0;
                while let Some(r) = found.next().map_err(|e| damaged(e.to_string()))? {
                    rows += 1;
                    if rows > 1 {
                        return Err(damaged(format!("two archive entries are named {name:?}")));
                    }
                    stored = data(r)?;
                }
                if rows == 0 {
                    return Err(not_blob());
                }
            }
        }
        let stored = stored.unwrap_or_default();
        // zlib-compressed unless it is as long as the file
        if Some(stored.len() as u64) == item.size {
            return Ok(Box::new(io::Cursor::new(stored)));
        }
        Ok(Box::new(Damaged(Inflater::new(io::Cursor::new(stored), true))))
    }
}

/// Marks the errors of an archive's content as `DamagedArchive`.
struct Damaged<R>(R);

impl<R: Read> Read for Damaged<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.0.read(buf).map_err(as_damaged)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::CreateOptions;
    use std::cell::Cell;

    // An import entry larger than a chunk that changes between the pass that
    // hashes it and the pass that stores it fails, and nothing is stored
    // under the first pass's hash.
    #[test]
    fn imported_content_that_changes_fails() {
        let c = Container::create_in_memory(CreateOptions::new().chunk_size(4)).unwrap();
        let f = c.create_file(Id::ROOT, "f").unwrap();
        let before = c.maintenance().dump().unwrap();
        let opened = Cell::new(0);
        let open = || -> Result<Box<dyn Read>> {
            opened.set(opened.get() + 1);
            let content: &[u8] = if opened.get() == 1 { b"0123456789" } else { b"abcdefghij" };
            Ok(Box::new(content))
        };
        let err = c.change(|i, _| i.write_item(f, 10, &open, "text/plain", false)).unwrap_err();
        assert!(matches!(err, Error::DamagedArchive(_)), "{err}");
        assert_eq!(c.maintenance().dump().unwrap(), before, "the failed import left changes");
    }

    // A file swapped for a link, or for another file, after the folder was
    // listed is not read: the import fails as for content that changed.
    #[cfg(unix)]
    #[test]
    fn folder_import_reads_only_the_files_it_listed() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("in");
        fs::create_dir(&root).unwrap();
        let elsewhere = dir.path().join("secret");
        fs::write(&elsewhere, "secret").unwrap();
        for name in ["a", "b", "c"] {
            fs::write(root.join(name), "mine").unwrap();
        }
        let source = FolderSource::open(&root).unwrap();
        let names: Vec<&[u8]> = source.items().iter().map(|i| &i.path[..]).collect();
        assert_eq!(names, [b"a", b"b", b"c"]);
        fs::remove_file(root.join("a")).unwrap();
        std::os::unix::fs::symlink(&elsewhere, root.join("a")).unwrap();
        // the old file stays, so that the new one cannot get its inode
        fs::rename(root.join("b"), dir.path().join("old-b")).unwrap();
        fs::write(root.join("b"), "mine").unwrap();
        for k in [0, 1] {
            let err = source.open(k).err().unwrap();
            assert!(matches!(err, Error::DamagedArchive(_)), "{}: {err}", k);
        }
        let mut content = String::new();
        source.open(2).unwrap().read_to_string(&mut content).unwrap();
        assert_eq!(content, "mine");
    }

    // A folder on the way to a listed file swapped after the listing, for a
    // link (even one to the moved original, so that the file at the end is
    // the same file) or for another folder, is not followed: the import fails
    // as for content that changed.
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn folder_import_refuses_a_folder_swapped_after_the_listing() {
        for swap in ["link to the moved folder", "link elsewhere", "other folder"] {
            let dir = tempfile::tempdir().unwrap();
            let root = dir.path().join("in");
            let middle = root.join("a").join("b");
            fs::create_dir_all(&middle).unwrap();
            fs::write(middle.join("f"), "plain").unwrap();
            let outside = dir.path().join("outside").join("b");
            fs::create_dir_all(&outside).unwrap();
            fs::write(outside.join("f"), "secret").unwrap();
            let source = FolderSource::open(&root).unwrap();
            let k = source.items().iter().position(|i| i.path == b"a/b/f").unwrap();
            drop(source.open(k).unwrap());
            let a = root.join("a");
            let moved = dir.path().join("moved");
            fs::rename(&a, &moved).unwrap();
            match swap {
                "link to the moved folder" => std::os::unix::fs::symlink(&moved, &a).unwrap(),
                "link elsewhere" => std::os::unix::fs::symlink(dir.path().join("outside"), &a).unwrap(),
                _ => fs::rename(dir.path().join("outside"), &a).unwrap(),
            }
            match source.open(k) {
                Err(Error::DamagedArchive(_)) => {}
                Err(e) => panic!("{swap}: {e}"),
                Ok(_) => panic!("{swap}: opened"),
            }
        }
    }
}
