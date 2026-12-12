//! Exchange with the rest of the world (SPECIFICATION 2.13): a clean copy to share
//! ([`clean_copy`]), and export ([`export`]) and import ([`import`]) as a
//! folder, a ZIP file or an SQLite Archive.

mod clean_copy;
mod export;
mod import;

pub use export::{portable_name, portable_name_key};
#[cfg(test)]
pub(crate) use import::{ImportItem, Source};

use std::fmt;
use std::fs;
use std::io::{self, Read};
use std::path::Path;

#[cfg(doc)]
use crate::container::Container;
use crate::error::{Error, Result};
use crate::id::to_hex;

/// A format of [`Container::export`] and [`Container::import`].
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum Archive {
    /// A folder of the file system.
    Folder,
    /// A ZIP file: stored or deflated entries, UTF-8 names, without ZIP64.
    /// Export sets the UTF-8 flag for every name that is not plain ASCII. On
    /// import a name without the flag is UTF-8 if it is valid, else
    /// Latin-1; a name with the flag that is not valid UTF-8 is damage.
    Zip,
    /// An SQLite Archive (`sqlar`), as `sqlite3 -A` reads and writes it.
    Sqlar,
}

impl Archive {
    /// `folder`, `zip` or `sqlar`.
    pub fn as_str(self) -> &'static str {
        match self {
            Archive::Folder => "folder",
            Archive::Zip => "zip",
            Archive::Sqlar => "sqlar",
        }
    }
}

impl fmt::Display for Archive {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Options of [`Container::import`].
#[derive(Default)]
pub struct ImportOptions<'a> {
    sealed: bool,
    media_type_of: Option<MediaTypeOf<'a>>,
}

/// The callback of [`ImportOptions::media_type_of`].
type MediaTypeOf<'a> = Box<dyn Fn(&str) -> String + 'a>;

impl fmt::Debug for ImportOptions<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ImportOptions")
            .field("sealed", &self.sealed)
            .field("media_type_of", &self.media_type_of.is_some())
            .finish()
    }
}

impl<'a> ImportOptions<'a> {
    /// Plain names and content; every file `application/octet-stream`.
    pub fn new() -> Self {
        Self::default()
    }

    /// Seals the names and content of everything the import creates; it
    /// needs the container unlocked.
    pub fn sealed(mut self, sealed: bool) -> Self {
        self.sealed = sealed;
        self
    }

    /// Sets the media type of each imported file from its path inside the
    /// archive (`/` between the parts). The result is used as it is: an
    /// empty or otherwise invalid media type fails the import with
    /// `INVALID_MEDIA_TYPE`. The import calls `f` for every file before it
    /// takes the container's lock and starts its transaction, so `f` may
    /// call the container but sees it as it was before the import.
    pub fn media_type_of(mut self, f: impl Fn(&str) -> String + 'a) -> Self {
        self.media_type_of = Some(Box::new(f));
        self
    }
}

/// Options of [`crate::Maintenance::clean_copy`].
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CleanCopyOptions {
    history: bool,
}

impl CleanCopyOptions {
    /// Only the current version of each file.
    pub fn new() -> Self {
        Self::default()
    }

    /// Keeps every version that is not in the trash, not only the current
    /// one of each file.
    pub fn history(mut self, history: bool) -> Self {
        self.history = history;
        self
    }
}

/// The Unix modes `sqlite3 -A` writes for directories and files.
const SQLAR_DIRECTORY: i64 = 0o40755;
const SQLAR_FILE: i64 = 0o100644;

/// The range of times the Dart implementation can hold: ±8.64e15 ms.
const MAX_SQLAR_SECONDS: i64 = 8_640_000_000_000;

/// `AlreadyExists` if anything is at `path`, also a dangling link.
fn must_not_exist(path: &Path) -> Result<()> {
    match fs::symlink_metadata(path) {
        Ok(_) => Err(Error::Io(io::Error::new(io::ErrorKind::AlreadyExists, format!("{} exists", path.display())))),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e.into()),
    }
}

/// Renames `from` to `to` unless something is at `to` (`AlreadyExists`):
/// in one step where the system can (`renameat2` with `RENAME_NOREPLACE` on
/// Linux, `renamex_np` with `RENAME_EXCL` on macOS), else, also where the
/// file system does not support it, checked first, which leaves a gap in
/// which an empty folder made at `to` is replaced.
fn rename_no_replace(from: &Path, to: &Path) -> Result<()> {
    #[cfg(any(target_os = "linux", target_os = "android", target_vendor = "apple"))]
    {
        use rustix::fs::{CWD, RenameFlags, renameat_with};
        use rustix::io::Errno;
        match renameat_with(CWD, from, CWD, to, RenameFlags::NOREPLACE) {
            Ok(()) => return Ok(()),
            // the kernel or the file system cannot do it
            Err(Errno::NOSYS | Errno::INVAL | Errno::NOTSUP) => {}
            Err(e) => return Err(io::Error::from(e).into()),
        }
    }
    must_not_exist(to)?;
    fs::rename(from, to)?;
    Ok(())
}

/// 16 random hex digits for a temporary name.
fn random_suffix() -> Result<String> {
    let mut b = [0u8; 8];
    getrandom::fill(&mut b).map_err(io::Error::other)?;
    Ok(to_hex(&b))
}

/// Reads until `buf` is full or `r` ends (`true`); returns how many bytes
/// were read. It retries a read that was interrupted.
pub(crate) fn fill(r: &mut dyn Read, buf: &mut [u8]) -> io::Result<(usize, bool)> {
    let mut n = 0;
    while n < buf.len() {
        match r.read(&mut buf[n..]) {
            Ok(0) => return Ok((n, true)),
            Ok(m) => n += m,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    Ok((n, false))
}

/// The [`Error`] inside an I/O error of a reader, or the I/O error.
fn from_io(e: io::Error) -> Error {
    if Error::from_io(&e).is_none() {
        return Error::Io(e);
    }
    let kind = e.kind();
    match e.into_inner().map(|inner| inner.downcast::<Error>()) {
        Some(Ok(inner)) => *inner,
        _ => Error::Io(io::Error::from(kind)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Renaming never replaces what is at the target, not even an empty
    // folder made after the check.
    #[test]
    fn rename_does_not_replace() {
        let dir = tempfile::tempdir().unwrap();
        let (from, to) = (dir.path().join("from"), dir.path().join("to"));
        fs::create_dir(&from).unwrap();
        fs::write(from.join("f"), "new").unwrap();
        fs::create_dir(&to).unwrap();
        match rename_no_replace(&from, &to) {
            Err(Error::Io(e)) => assert_eq!(e.kind(), io::ErrorKind::AlreadyExists),
            other => panic!("{other:?}"),
        }
        assert!(from.join("f").exists() && fs::read_dir(&to).unwrap().next().is_none());
        // here the system refuses by itself, without the check
        #[cfg(target_os = "linux")]
        assert_eq!(
            rustix::fs::renameat_with(rustix::fs::CWD, &from, rustix::fs::CWD, &to, rustix::fs::RenameFlags::NOREPLACE),
            Err(rustix::io::Errno::EXIST)
        );
        fs::remove_dir(&to).unwrap();
        rename_no_replace(&from, &to).unwrap();
        assert_eq!(fs::read(to.join("f")).unwrap(), b"new");
    }
}
