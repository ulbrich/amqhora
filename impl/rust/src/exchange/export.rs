//! Export as a folder, a ZIP file or an SQLite Archive.

use std::collections::HashSet;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use flate2::write::ZlibEncoder;
use rusqlite::OpenFlags;

use super::{Archive, SQLAR_DIRECTORY, SQLAR_FILE, must_not_exist, random_suffix, rename_no_replace};
use crate::container::{Container, Inner, open_database, remove_database_files};
use crate::content::Version;
use crate::error::{Code, Db, Error, Result, fail, fail_at, sqlite};
use crate::id::Id;
use crate::node::Node;
use crate::validation::{MAX_DEPTH, valid_name};
use crate::zip::{CENTRAL_RECORD, MAX_ENTRIES, MAX_NAME, MAX_SIZE, TIMESTAMP_EXTRA, ZipWriter};

/// One entry of an export, a folder before what is inside it.
struct ExportItem {
    id: Id,
    /// `/` between the parts.
    path: String,
    /// Unix milliseconds.
    modified: i64,
    /// Of the content.
    size: u64,
    content: ExportContent,
}

/// What an [`ExportItem`] is.
enum ExportContent {
    Folder,
    /// A file with its current version; `None` without content.
    File(Option<Box<Version>>),
}

impl ExportItem {
    fn is_file(&self) -> bool {
        matches!(self.content, ExportContent::File(_))
    }

    /// A file's content; empty without a version.
    fn read(&self, i: &Inner) -> Result<Vec<u8>> {
        match &self.content {
            ExportContent::File(Some(v)) => i.read_blob(v),
            _ => Ok(Vec::new()),
        }
    }
}

/// A time in Unix milliseconds as a [`SystemTime`], for a file's
/// modification time. A time the platform cannot hold is set to the nearest
/// one it can. Other systems than Unix hold file times in a narrower range;
/// there the times are first clamped to the years 1678 to 2262 (the
/// nanoseconds an `i64` holds), as the Go library does.
fn system_time(ms: i64) -> SystemTime {
    #[cfg(not(unix))]
    let ms = ms.clamp(-9_223_372_036_854, 9_223_372_036_854);
    nearest(ms.unsigned_abs(), |distance| {
        let d = Duration::from_millis(distance);
        if ms < 0 { UNIX_EPOCH.checked_sub(d) } else { UNIX_EPOCH.checked_add(d) }
    })
}

/// `shift(far)`, or if that does not fit, `shift` of the largest distance
/// below `far` that does: what fits is a range from 0. Checked arithmetic
/// on [`SystemTime`] never panics.
fn nearest(far: u64, shift: impl Fn(u64) -> Option<SystemTime>) -> SystemTime {
    if let Some(t) = shift(far) {
        return t;
    }
    // `near` fits, `far` does not
    let (mut near, mut far) = (0, far);
    while far - near > 1 {
        let mid = near + (far - near) / 2;
        if shift(mid).is_some() {
            near = mid;
        } else {
            far = mid;
        }
    }
    shift(near).unwrap_or(UNIX_EPOCH)
}

impl Container {
    /// Writes the current content of everything in the folder `from`
    /// ([`Id::ROOT`] for all) to `path`: a folder with files and subfolders,
    /// a ZIP file or an SQLite Archive. A file without content becomes an
    /// empty file; times are those of the current versions. Sealed names and
    /// content need the key (`LOCKED`). It returns the number of files
    /// written. A name that is not valid (SPECIFICATION 2.2), which only a damaged
    /// file can hold, is `CORRUPT`: an export never writes outside `path`.
    ///
    /// `from` and what is exported must not be in the trash: `IN_TRASH` if
    /// `from` is, and what is inside a folder in the trash is left out.
    ///
    /// It fails with an [`io::ErrorKind::AlreadyExists`] error if `path`
    /// exists. For a folder it fails with [`Error::UnportableName`], before
    /// anything is written, if a name is not a portable file name (one of
    /// `\ : * ? " < > |`, a dot or space at the end, a name Windows reserves
    /// such as `CON` or `nul.txt`) or two names in one folder are the same
    /// after the simple lowercase mapping of each character (Unicode's
    /// `UnicodeData.txt`, as the Rust standard library has it). Every file
    /// and folder is created only if nothing is there, so a clash the
    /// file system sees and this rule does not fails as well. For a ZIP
    /// file it fails with [`Error::TooLargeForZip`] if the export would need
    /// ZIP64 or a path longer than 65,535 bytes. The folder is filled under
    /// a temporary name next to `path` and renamed at the end; ZIP and
    /// SQLite Archive files are created only if `path` does not exist. On
    /// failure nothing is left at `path`, and nothing that was there before
    /// is touched.
    pub fn export(&self, path: impl AsRef<Path>, format: Archive, from: Id) -> Result<u64> {
        let path = path.as_ref();
        self.view(|i| {
            let folder = i.existing(from)?;
            if folder.is_file() {
                return Err(fail_at(Code::NotAFolder, from, format!("node {from} is a file")));
            }
            if i.in_trash(from)? {
                return Err(fail_at(Code::InTrash, from, format!("node {from} is in the trash")));
            }
            let items = i.export_items(from)?;
            must_not_exist(path)?;
            match format {
                Archive::Folder => export_folder(i, path, &items)?,
                Archive::Zip => export_zip(i, path, &items)?,
                Archive::Sqlar => export_sqlar(i, path, &items)?,
            }
            Ok(items.iter().filter(|item| item.is_file()).count() as u64)
        })
    }
}

impl Inner {
    /// What an export writes of `folder`, a folder before what is inside it,
    /// in the order of [`Container::children`]. It walks with a stack of its
    /// own, not by recursion, and a node more than 255 levels below the
    /// root, which only a damaged file can hold, is `CORRUPT`: that bounds
    /// every path, so a tree of any depth costs neither the stack nor memory
    /// that grows with the square of its depth.
    fn export_items(&self, folder: Id) -> Result<Vec<ExportItem>> {
        let too_deep = |id: Id| fail(Code::Corrupt, format!("node {id} is more than {MAX_DEPTH} levels deep"));
        let top = self.depth(folder)?;
        if top > MAX_DEPTH {
            return Err(too_deep(folder));
        }
        let children = self.sorted_children(folder, " AND deleted_at IS NULL")?;
        if let Some(first) = children.first()
            && top + 1 > MAX_DEPTH
        {
            return Err(too_deep(first.id));
        }
        let mut items = Vec::new();
        // per folder on the way down: its path and the children still to go;
        // the children of the last folder are `stack.len()` levels below
        // `folder`
        let mut stack: Vec<(String, std::vec::IntoIter<Node>)> = vec![(String::new(), children.into_iter())];
        while let Some((prefix, children)) = stack.last_mut() {
            let Some(n) = children.next() else {
                stack.pop();
                continue;
            };
            let Some(name) = n.name.as_deref() else {
                return Err(fail(Code::Locked, "a name is sealed"));
            };
            // names are checked when they are read; this keeps an export
            // inside its target even if one slipped through
            if !valid_name(name) {
                return Err(fail(Code::Corrupt, format!("node {} has an invalid name", n.id)));
            }
            let path = format!("{prefix}{name}");
            let mut item =
                ExportItem { id: n.id, path, modified: n.updated_at, size: 0, content: ExportContent::Folder };
            if let Some(head) = n.head {
                let v = self.version(head)?;
                (item.modified, item.size) = (v.created_at, v.size);
                item.content = ExportContent::File(Some(Box::new(v)));
            } else if n.is_file() {
                item.content = ExportContent::File(None);
            }
            if !n.is_file() {
                let below = self.sorted_children(n.id, " AND deleted_at IS NULL")?;
                // `n` is `top + stack.len()` levels below the root
                if let Some(first) = below.first()
                    && top + stack.len() as i64 + 1 > MAX_DEPTH
                {
                    return Err(too_deep(first.id));
                }
                stack.push((format!("{}/", item.path), below.into_iter()));
            }
            items.push(item);
        }
        Ok(items)
    }
}

/// Names Windows reserves, also with an extension: `CON`, `nul.txt`.
fn reserved_name(name: &str) -> bool {
    let stem = name.split_once('.').map_or(name, |(s, _)| s).to_ascii_lowercase();
    let mut chars = stem.chars();
    let prefix: String = chars.by_ref().take(3).collect();
    let rest: Vec<char> = chars.collect();
    match prefix.as_str() {
        "con" | "prn" | "aux" | "nul" => rest.is_empty(),
        "com" | "lpt" => rest.len() == 1 && (rest[0].is_ascii_digit() || "¹²³".contains(rest[0])),
        _ => false,
    }
}

/// Whether a name can be a file name everywhere, as an export to a folder
/// requires: none of `\ : * ? " < > |`, no dot or space at the end, not a
/// name Windows reserves such as `CON` or `nul.txt`. The rule is the same on
/// every platform. Two names in one folder must also differ in
/// [`portable_name_key`].
pub fn portable_name(name: &str) -> bool {
    !(name.contains(['\\', ':', '*', '?', '"', '<', '>', '|'])
        || name.ends_with('.')
        || name.ends_with(' ')
        || reserved_name(name))
}

/// Removes a temporary folder and everything in it when dropped.
struct TempFolder(PathBuf);

impl Drop for TempFolder {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// Makes a new private folder (0700 on Unix) next to `path`.
fn temp_folder(path: &Path) -> Result<TempFolder> {
    let dir = match path.parent() {
        Some(p) if !p.as_os_str().is_empty() => p.to_path_buf(),
        _ => PathBuf::from("."),
    };
    loop {
        let candidate = dir.join(format!(".amqhora-export-{}", random_suffix()?));
        let mut builder = fs::DirBuilder::new();
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        match builder.create(&candidate) {
            Ok(()) => return Ok(TempFolder(candidate)),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e.into()),
        }
    }
}

/// `name` with every character replaced by its simple lowercase mapping
/// (`UnicodeData.txt`, field 13): one character for one, without the rule
/// for a final sigma, so `İ` (U+0130) becomes `i`. Two names in one folder
/// that map to the same key clash in an export to a folder.
pub fn portable_name_key(name: &str) -> String {
    name.chars()
        .map(|c| {
            let mut lower = c.to_lowercase();
            // only U+0130 maps to more than one character, `i` and a dot above
            match (lower.next(), lower.next()) {
                (Some(l), None) => l,
                _ => 'i',
            }
        })
        .collect()
}

/// Writes items to a new folder at `path`: built in a temporary folder next
/// to it first, then renamed. Only the temporary folder is ever deleted, and
/// it always is.
fn export_folder(i: &Inner, path: &Path, items: &[ExportItem]) -> Result<()> {
    let mut seen = HashSet::new();
    for item in items {
        let name = item.path.rsplit('/').next().unwrap_or_default();
        if !portable_name(name) {
            return Err(Error::UnportableName(format!("the name of node {}", item.id)));
        }
        // the parent's path is checked already, so a clash is between siblings
        if !seen.insert(portable_name_key(&item.path)) {
            return Err(Error::UnportableName(format!(
                "the name of node {} differs from another only in case",
                item.id
            )));
        }
    }
    // the temporary folder is private; the export is built in a folder made
    // as usual inside it, so it gets the usual permissions
    let temporary = temp_folder(path)?;
    let out = temporary.0.join("out");
    fs::create_dir(&out)?;
    for item in items {
        let target = item.path.split('/').fold(out.clone(), |p, part| p.join(part));
        // a file system that folds case or normalises names otherwise;
        // creating only what does not exist stops a clash this misses
        let clash =
            || Error::UnportableName(format!("the name of node {} clashes with another in the file system", item.id));
        if fs::symlink_metadata(&target).is_ok() {
            return Err(clash());
        }
        let exists = |e: io::Error| if e.kind() == io::ErrorKind::AlreadyExists { clash() } else { e.into() };
        if !item.is_file() {
            fs::create_dir(&target).map_err(exists)?;
            continue;
        }
        let content = item.read(i)?;
        let mut f = fs::OpenOptions::new().write(true).create_new(true).open(&target).map_err(exists)?;
        f.write_all(&content)?;
        super::sync_file(&f)?;
        f.set_modified(system_time(item.modified))?;
    }
    rename_no_replace(&out, path)
}

/// Writes a new ZIP file; on failure it removes it. It fails with
/// [`Error::TooLargeForZip`] where a ZIP file would need ZIP64, before
/// anything is written if the entry count or sizes tell.
fn export_zip(i: &Inner, path: &Path, items: &[ExportItem]) -> Result<()> {
    if items.len() >= MAX_ENTRIES {
        return Err(Error::TooLargeForZip(format!("{} entries", items.len())));
    }
    let mut directory: u64 = 0;
    for item in items {
        if item.size >= MAX_SIZE {
            return Err(Error::TooLargeForZip(format!("node {} has {} bytes", item.id, item.size)));
        }
        // a folder's name ends with `/`
        let name = item.path.len() + usize::from(!item.is_file());
        if name > MAX_NAME {
            return Err(Error::TooLargeForZip(format!("the path of node {} has {name} bytes", item.id)));
        }
        directory += CENTRAL_RECORD + name as u64 + TIMESTAMP_EXTRA;
    }
    if directory >= MAX_SIZE {
        return Err(Error::TooLargeForZip("the directory is too large".into()));
    }
    let mut w = ZipWriter::create(path)?;
    let written = items
        .iter()
        .try_for_each(|item| match &item.content {
            ExportContent::Folder => w.add_dir(&item.path, item.modified),
            // content is read chunk by chunk, never whole
            ExportContent::File(None) => w.add_file(&item.path, item.modified, 0, |_| Ok(())),
            ExportContent::File(Some(v)) => w.add_file(&item.path, item.modified, v.size, |f| i.each_chunk(v, f)),
        })
        .and_then(|()| w.finish());
    if written.is_err() {
        let _ = fs::remove_file(path);
    }
    written
}

/// Writes a new SQLite Archive; on failure it removes it.
fn export_sqlar(i: &Inner, path: &Path, items: &[ExportItem]) -> Result<()> {
    fs::OpenOptions::new().write(true).create_new(true).open(path)?;
    let written = (|| -> Result<()> {
        let mut db = open_database(path, OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
        db.execute_batch("CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)").db()?;
        let tx = db.transaction().db()?;
        {
            let mut insert =
                tx.prepare("INSERT INTO sqlar (name, mode, mtime, sz, data) VALUES (?, ?, ?, ?, ?)").db()?;
            for item in items {
                let (mut mode, mut size, mut data) = (SQLAR_DIRECTORY, 0, None);
                if item.is_file() {
                    let content = item.read(i)?;
                    (mode, size) =
                        (SQLAR_FILE, i64::try_from(content.len()).map_err(|_| fail(Code::Corrupt, "too large"))?);
                    // stored as is when compressing does not make it smaller
                    let mut packed = Vec::new();
                    if !content.is_empty() {
                        let mut z = ZlibEncoder::new(Vec::new(), flate2::Compression::default());
                        z.write_all(&content)?;
                        packed = z.finish()?;
                    }
                    data = Some(if !packed.is_empty() && packed.len() < content.len() { packed } else { content });
                }
                insert.execute(params![item.path, mode, item.modified.div_euclid(1000), size, data]).db()?;
            }
        }
        tx.commit().db()?;
        db.close().map_err(|(_, e)| sqlite(e))
    })();
    if written.is_err() {
        remove_database_files(path);
    }
    written
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::CreateOptions;

    #[test]
    fn reserved_names() {
        for (name, want) in [
            ("CON", true),
            ("nul.txt", true),
            ("Com1", true),
            ("lpt¹.x", true),
            ("COM", false),
            ("com10", false),
            ("console", false),
            ("aux.", true),
            ("x.con", false),
        ] {
            assert_eq!(reserved_name(name), want, "{name}");
        }
    }

    // Folder export compares names by the simple lowercase mapping of each
    // character (decision D4).
    #[test]
    fn simple_lowercase_mapping() {
        assert_eq!(portable_name_key("ABC"), "abc");
        assert_eq!(portable_name_key("\u{130}"), "i"); // İ: one character, not two
        assert_eq!(portable_name_key("ΟΔΟΣ"), "οδοσ"); // no final sigma
        assert_eq!(portable_name_key("ς"), "ς");
        assert_eq!(portable_name_key("ẞ"), "ß");
        assert_ne!(portable_name_key("ß"), portable_name_key("ss"));
    }

    // An export that would need ZIP64 fails before anything is written.
    #[test]
    fn export_too_large_for_zip() {
        let c = Container::create_in_memory(CreateOptions::new()).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.zip");
        let item = |path: String, size: u64, content| ExportItem { id: Id::ROOT, path, modified: 0, size, content };
        let many: Vec<ExportItem> = (0..0xffff).map(|k| item(k.to_string(), 0, ExportContent::Folder)).collect();
        let large = [item("a".into(), 0xffff_ffff, ExportContent::File(None))];
        // a folder's name gets a `/`
        let long_folder = [item("a".repeat(MAX_NAME), 0, ExportContent::Folder)];
        let long_file = [item("a".repeat(MAX_NAME + 1), 0, ExportContent::File(None))];
        c.view(|i| {
            for (what, items) in [
                ("65535 entries", &many[..]),
                ("4 GiB entry", &large[..]),
                ("long folder name", &long_folder[..]),
                ("long file name", &long_file[..]),
            ] {
                let err = export_zip(i, &path, items).unwrap_err();
                assert!(matches!(err, Error::TooLargeForZip(_)), "{what}: {err}");
                assert!(fs::symlink_metadata(&path).is_err(), "{what}: the file was written");
            }
            export_zip(i, &path, &many[..0xfffe]).expect("65534 entries");
            fs::remove_file(&path).unwrap();
            export_zip(i, &path, &[item("a".repeat(MAX_NAME), 0, ExportContent::File(None))]).expect("longest name");
            Ok(())
        })
        .unwrap();
    }

    // Any time in milliseconds becomes a file time without a panic: the
    // nearest one the platform holds (Windows panicked on `UNIX_EPOCH ± d`
    // out of its range). Times in range are exact, and the order is kept.
    #[test]
    fn file_times_of_any_millisecond() {
        let ms = |t: SystemTime| match t.duration_since(UNIX_EPOCH) {
            Ok(d) => d.as_millis() as i128,
            Err(e) => -(e.duration().as_millis() as i128),
        };
        for t in [0, 1, -1, 1_700_000_000_123, -62_135_596_800_000, 253_402_300_799_999] {
            assert_eq!(ms(system_time(t)), i128::from(t), "{t}");
        }
        let extremes = [i64::MIN, i64::MIN + 1, -8_640_000_000_000_000, 8_640_000_000_000_000, i64::MAX - 1, i64::MAX];
        let times: Vec<SystemTime> = extremes.iter().map(|&t| system_time(t)).collect();
        assert!(times.windows(2).all(|w| w[0] <= w[1]), "{times:?}");
        #[cfg(unix)]
        for (&t, &got) in extremes.iter().zip(&times) {
            assert_eq!(ms(got), i128::from(t), "{t}");
        }
        // a platform that holds less gets the nearest time it holds
        let limit = 1_000_000_000_000u64;
        let narrow = |d: u64| (d <= limit).then(|| UNIX_EPOCH + Duration::from_millis(d));
        assert_eq!(nearest(u64::MAX, narrow), UNIX_EPOCH + Duration::from_millis(limit));
        assert_eq!(nearest(limit + 1, narrow), UNIX_EPOCH + Duration::from_millis(limit));
        assert_eq!(nearest(5, narrow), UNIX_EPOCH + Duration::from_millis(5));
        // and a file takes them
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("f");
        let f = fs::File::create(&path).unwrap();
        for t in [i64::MIN, i64::MAX] {
            // a file system may refuse a time; it must not panic
            let _ = f.set_modified(system_time(t));
        }
    }
}
