//! Content between the host and the container: `cat`, and `cp` from and to
//! `host:`. Content is streamed in both directions: into the container
//! through the library's `create_file_from` and `write_from`, out through
//! its `open_reader`.

use std::collections::HashSet;
use std::fs;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use amqhora::{Code, Container, Node, NodeOptions, ReadOptions};
use serde::Serialize;

use crate::args::*;
use crate::commands::{seal_version, version_options};
use crate::output::{ErrorCode, Failure, Report};
use crate::paths;

pub fn cat(c: &Container, a: CatArgs) -> Result<Report, Failure> {
    let mut out = io::stdout().lock();
    for path in &a.paths {
        let n = paths::lookup(c, path)?;
        paths::readable(c, &n, path)?;
        let mut r = c.open_reader(n.id, ReadOptions::new()).map_err(|e| Failure::from(e).at(path))?;
        match io::copy(&mut r, &mut out).and_then(|_| out.flush()) {
            Ok(()) => {}
            // the reader's error: the library's, inside an io::Error
            Err(e) if amqhora::Error::from_io(&e).is_some() => return Err(Failure::from(e).at(path)),
            // `| head`: whoever reads has seen enough
            Err(e) if e.kind() == io::ErrorKind::BrokenPipe => return Ok(Report::Streamed),
            Err(e) => return Err(Failure::from(e)),
        }
    }
    Ok(Report::Streamed)
}

/// Where `cp` from the host reads from: stdin, a local file, or a local
/// directory with what is in it, read before anything is written.
enum Source {
    Stdin,
    Local(PathBuf),
    Dir(PathBuf, Vec<Source>),
}

impl Source {
    fn shown(&self) -> String {
        match self {
            Source::Stdin => "-".to_string(),
            Source::Local(p) | Source::Dir(p, _) => p.display().to_string(),
        }
    }

    /// The local file or directory `p` given on the command line (a link
    /// there is followed); a directory needs `-r` and is read whole.
    fn given(p: PathBuf, recursive: bool) -> Result<Source, Failure> {
        if !fs::metadata(&p).map_err(|e| Failure::from(e).local(&p))?.is_dir() {
            return Ok(Source::Local(p));
        }
        if !recursive {
            return Err(Failure::new(ErrorCode::IsAFolder, "is a directory; use -r").local(&p));
        }
        let entries = read_local_dir(&p)?;
        Ok(Source::Dir(p, entries))
    }

    /// The local file's name, which becomes the name in the container: a
    /// valid name (`INVALID_NAME`).
    fn name(&self) -> Result<String, Failure> {
        let (Source::Local(p) | Source::Dir(p, _)) = self else {
            return Err(Failure::usage("cp host:- needs DEST to name a file, not a folder"));
        };
        let name = p
            .file_name()
            .ok_or_else(|| Failure::new(ErrorCode::InvalidArgument, "has no file name").local(p))?
            .to_str()
            .ok_or_else(|| Failure::new(Code::InvalidName, "the name is not UTF-8").local(p))?;
        if !amqhora::valid_name(name) {
            return Err(Failure::new(Code::InvalidName, "is not a valid name").local(p));
        }
        Ok(name.to_string())
    }

    fn is_dir(&self) -> bool {
        matches!(self, Source::Dir(..))
    }
}

/// What is in the local directory `dir`, by name, every name checked
/// (`INVALID_NAME`). Links are not followed (a link to a directory could
/// lead back up), and links and anything else that is neither a file nor a
/// directory are skipped.
fn read_local_dir(dir: &Path) -> Result<Vec<Source>, Failure> {
    let mut paths: Vec<PathBuf> = fs::read_dir(dir)
        .map_err(|e| Failure::from(e).local(dir))?
        .map(|e| e.map(|e| e.path()))
        .collect::<Result<_, _>>()
        .map_err(|e| Failure::from(e).local(dir))?;
    paths.sort();
    let mut entries = Vec::with_capacity(paths.len());
    for path in paths {
        let meta = fs::symlink_metadata(&path).map_err(|e| Failure::from(e).local(&path))?;
        if !meta.is_dir() && !meta.is_file() {
            continue;
        }
        let entry = Source::Local(path);
        entry.name()?;
        entries.push(match entry {
            Source::Local(path) if meta.is_dir() => {
                let inner = read_local_dir(&path)?;
                Source::Dir(path, inner)
            }
            file => file,
        });
    }
    Ok(entries)
}

/// What `cp` from the host needs for every file it writes.
struct Put<'a> {
    c: &'a Container,
    a: &'a CpArgs,
    files: Vec<PutFile>,
    text: String,
}

/// What `cp` from the host reports.
#[derive(Serialize)]
struct PutReport {
    files: Vec<PutFile>,
}

/// One file `cp` from the host created or updated.
#[derive(Serialize)]
struct PutFile {
    local: String,
    path: String,
    id: String,
    action: &'static str,
    version: String,
    size: u64,
    media_type: String,
    same_content: bool,
    /// Whether the new version is sealed.
    sealed: bool,
    /// Whether it is plain though the version before is sealed: no key was
    /// at hand.
    unsealed: bool,
}

/// What `cp` to the host reports.
#[derive(Serialize)]
struct GetReport {
    files: Vec<GotFile>,
}

/// One file `cp` to the host wrote.
#[derive(Serialize)]
struct GotFile {
    path: String,
    local: String,
    size: u64,
}

/// `cp host:SRC... DEST`: local files (`-` for stdin) into the container.
/// `file`, the container's own file, is never a source, also not inside a
/// directory (`SAME_FILE`).
pub fn put(c: &Container, file: &Path, a: &CpArgs, locals: &[&str], dest: &str) -> Result<Report, Failure> {
    if locals.len() > 1 && locals.contains(&"-") {
        return Err(Failure::usage("host:- reads stdin and takes no other SRC"));
    }
    // every local directory is read, and its names checked, before the first write
    let sources: Vec<Source> = locals
        .iter()
        .map(|&l| if l == "-" { Ok(Source::Stdin) } else { Source::given(PathBuf::from(l), a.recursive) })
        .collect::<Result<_, _>>()?;
    for s in &sources {
        refuse_container(s, file)?;
    }
    let mut p = Put { c, a, files: Vec::new(), text: String::new() };
    let wants_folder = sources.len() > 1 || (dest.ends_with('/') && paths::split(dest).is_some());
    match paths::find(c, dest)? {
        Some(n) if !n.is_file() => {
            let path = paths::path_of(c, n.id)?;
            check_into(c, &path, true, &sources)?;
            for s in &sources {
                p.put_in(&n, s)?;
            }
        }
        Some(n) => {
            if wants_folder {
                return Err(Failure::new(Code::NotAFolder, "is a file").at(dest));
            }
            if sources[0].is_dir() {
                return Err(Failure::new(Code::NotAFolder, "is a file; a directory needs a folder").at(dest));
            }
            p.file(&sources[0], n.parent.unwrap_or(amqhora::Id::ROOT), &paths::path_of(c, n.id)?, Some(n))?;
        }
        None if wants_folder => {
            check_into(c, dest, false, &sources)?;
            let folder = if a.parents { paths::ensure_folder(c, dest, a.seal)?.0 } else { paths::lookup(c, dest)? };
            for s in &sources {
                p.put_in(&folder, s)?;
            }
        }
        None => {
            let Some((parent, name)) = paths::split(dest) else { unreachable!("the root exists") };
            check_tree(c, &paths::join(parent, name), false, &sources[0])?;
            let folder = if a.parents { paths::ensure_folder(c, parent, a.seal)?.0 } else { paths::folder(c, parent)? };
            let path = paths::join(&paths::path_of(c, folder.id)?, name);
            if sources[0].is_dir() {
                p.directory(&sources[0], &folder, name, &path)?;
            } else {
                p.file(&sources[0], folder.id, &path, None)?;
            }
        }
    }
    Report::new(p.text, &PutReport { files: p.files })
}

/// Before the first write: `source` is not the container's own `file`, nor
/// holds it (`SAME_FILE`); reading it while writing to it would copy a file
/// that changes underneath.
fn refuse_container(source: &Source, file: &Path) -> Result<(), Failure> {
    match source {
        Source::Stdin => Ok(()),
        Source::Local(p) if same_file(p, file) => {
            Err(Failure::new(ErrorCode::SameFile, "is the container itself; nothing copied").local(p))
        }
        Source::Local(_) => Ok(()),
        Source::Dir(_, entries) => entries.iter().try_for_each(|e| refuse_container(e, file)),
    }
}

/// Before the first write, `sources` going into the folder `folder` under
/// their own names (`exists`: the folder exists): valid names, no name
/// twice (`INVALID_ARGUMENT`), and [`check_tree`] for each.
fn check_into(c: &Container, folder: &str, exists: bool, sources: &[Source]) -> Result<(), Failure> {
    let mut names = HashSet::new();
    for s in sources {
        let name = s.name()?;
        let path = paths::join(folder, &name);
        if !names.insert(name) {
            return Err(Failure::new(ErrorCode::InvalidArgument, "is the target of two sources").at(&path));
        }
    }
    for s in sources {
        let path = paths::join(folder, &s.name()?);
        check_tree(c, &path, exists, s)?;
    }
    Ok(())
}

/// Before the first write, what is cheaply known to fail when `source` is
/// written to `path` (`exists`: its folder exists), in the order of the
/// writes: deeper than the format allows (`NESTED_TOO_DEEP`), a local
/// directory meeting a file (`NOT_A_FOLDER`), a local file meeting a folder
/// (`NOT_A_FILE`).
fn check_tree(c: &Container, path: &str, exists: bool, source: &Source) -> Result<(), Failure> {
    if path.split('/').filter(|n| !n.is_empty()).count() > paths::MAX_DEPTH {
        return Err(
            Failure::new(Code::NestedTooDeep, format!("would be more than {} levels deep", paths::MAX_DEPTH)).at(path)
        );
    }
    let existing = if exists { paths::find(c, path)? } else { None };
    match (source, &existing) {
        (Source::Dir(_, entries), _) => {
            if existing.as_ref().is_some_and(|n| n.is_file()) {
                return Err(Failure::new(Code::NotAFolder, "is a file").at(path));
            }
            for entry in entries {
                check_tree(c, &paths::join(path, &entry.name()?), existing.is_some(), entry)?;
            }
        }
        (_, Some(n)) if !n.is_file() => return Err(Failure::new(Code::NotAFile, "is a folder").at(path)),
        _ => {}
    }
    Ok(())
}

impl Put<'_> {
    /// Puts `source` into `folder` under its own name.
    fn put_in(&mut self, folder: &Node, source: &Source) -> Result<(), Failure> {
        let name = source.name()?;
        let path = paths::join(&paths::path_of(self.c, folder.id)?, &name);
        if source.is_dir() {
            return self.directory(source, folder, &name, &path);
        }
        let existing = paths::find(self.c, &path)?;
        if existing.as_ref().is_some_and(|n| !n.is_file()) {
            return Err(Failure::new(Code::NotAFile, "is a folder").at(&path));
        }
        self.file(source, folder.id, &path, existing)
    }

    /// Copies the local directory `source` to the folder `name` in `parent`,
    /// creating it if needed, with everything in it.
    fn directory(&mut self, source: &Source, parent: &Node, name: &str, path: &str) -> Result<(), Failure> {
        let Source::Dir(_, entries) = source else { unreachable!("only a directory") };
        let folder = match paths::find(self.c, path)? {
            Some(n) if n.is_file() => return Err(Failure::new(Code::NotAFolder, "is a file").at(path)),
            Some(n) => n,
            None => {
                let id = paths::create_folder(self.c, parent.id, name, self.a.seal, path)?;
                self.c.node(id)?
            }
        };
        // read by `read_local_dir`: in name order, without links
        for entry in entries {
            self.put_in(&folder, entry)?;
        }
        Ok(())
    }

    /// Writes `source` as a new file at `path` in `parent`, or as a new
    /// version of `existing`.
    fn file(
        &mut self,
        source: &Source,
        parent: amqhora::Id,
        path: &str,
        existing: Option<Node>,
    ) -> Result<(), Failure> {
        let c = self.c;
        let previous = match existing.as_ref().and_then(|n| n.head) {
            Some(h) => Some(c.version(h).map_err(|e| Failure::from(e).at(path))?),
            None => None,
        };
        let name = paths::split(path).map_or("", |(_, n)| n);
        let media_type = match (&self.a.media_type, &previous) {
            (Some(t), _) => t.clone(),
            (None, Some(v)) => v.media_type.clone(),
            (None, None) => guess_media_type(name).to_string(),
        };
        let sealing = seal_version(c, self.a, previous.as_ref(), None, path)?;
        let seal_name = existing.is_none() && self.a.seal;
        if seal_name {
            crate::unlock::need(c, "sealing a name needs the key").map_err(|f| f.at(path))?;
        }
        let options = version_options(self.a, sealing.sealed);
        let reader: Box<dyn Read> = match source {
            Source::Stdin => Box::new(io::stdin().lock()),
            Source::Local(p) | Source::Dir(p, _) => Box::new(fs::File::open(p).map_err(|e| Failure::from(e).local(p))?),
        };
        let fail = |e: amqhora::Error| match (&e, source) {
            (amqhora::Error::Io(_), Source::Local(p) | Source::Dir(p, _)) => Failure::from(e).local(p),
            _ => Failure::from(e).at(path),
        };
        let (id, version) = match &existing {
            Some(n) => (n.id, Some(c.write_from(n.id, reader, &media_type, options).map_err(fail)?)),
            None => (
                c.create_file_from(
                    parent,
                    name,
                    reader,
                    &media_type,
                    NodeOptions::new().sealed_name(seal_name),
                    options,
                )
                .map_err(fail)?,
                None,
            ),
        };
        // a new file's only version is its head
        let version = match version {
            Some(v) => v,
            None => c
                .node(id)
                .map_err(|e| Failure::from(e).at(path))?
                .head
                .ok_or_else(|| Failure::new(ErrorCode::Internal, "the new file has no version").at(path))?,
        };
        let v = c.version(version).map_err(|e| Failure::from(e).at(path))?;
        let same = previous.as_ref().filter(|p| p.hash == v.hash);
        let action = if existing.is_some() { "updated" } else { "created" };
        self.text.push_str(&match (&existing, same) {
            (None, _) => format!("created {path} (version {}, {} bytes)\n", v.label, v.size),
            (Some(_), Some(p)) => {
                format!("updated {path}: version {}, {} bytes (same content as version {})\n", v.label, v.size, p.label)
            }
            (Some(_), None) => format!("updated {path}: version {}, {} bytes\n", v.label, v.size),
        });
        if sealing.unsealed {
            // the line above ends in a newline: the note goes before it
            self.text.insert_str(self.text.len() - 1, " (not sealed)");
        }
        self.files.push(PutFile {
            local: source.shown(),
            path: path.to_string(),
            id: id.to_string(),
            action,
            version: v.label.clone(),
            size: v.size,
            media_type: v.media_type.clone(),
            same_content: same.is_some(),
            sealed: v.sealed,
            unsealed: sealing.unsealed,
        });
        Ok(())
    }
}

/// The media type of a name by its extension, from a small table;
/// `application/octet-stream` for anything else.
pub fn guess_media_type(name: &str) -> &'static str {
    let ext = name.rsplit_once('.').map(|(_, e)| e.to_ascii_lowercase()).unwrap_or_default();
    match ext.as_str() {
        "txt" | "text" | "log" => "text/plain",
        "md" | "markdown" => "text/markdown",
        "html" | "htm" => "text/html",
        "css" => "text/css",
        "csv" => "text/csv",
        "tsv" => "text/tab-separated-values",
        "js" | "mjs" => "text/javascript",
        "json" => "application/json",
        "xml" => "application/xml",
        "yaml" | "yml" => "application/yaml",
        "toml" => "application/toml",
        "pdf" => "application/pdf",
        "zip" => "application/zip",
        "gz" => "application/gzip",
        "tar" => "application/x-tar",
        "sqlite" | "db" => "application/vnd.sqlite3",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "svg" => "image/svg+xml",
        "mp3" => "audio/mpeg",
        "wav" => "audio/wav",
        "mp4" => "video/mp4",
        _ => "application/octet-stream",
    }
}

/// `cp SRC... host:DEST`: files and folders out of the container; `-` is
/// stdout. `file`, the container's own file, is never a target.
pub fn get(c: &Container, file: &Path, a: &CpArgs, sources: &[&str], local: &str) -> Result<Report, Failure> {
    if local == "-" {
        if a.recursive {
            return Err(Failure::usage("cp -r cannot write folders to host:-; give a directory"));
        }
        for path in sources {
            if !paths::lookup(c, path)?.is_file() {
                return Err(Failure::new(ErrorCode::IsAFolder, "is a folder; use -r and a local directory").at(path));
            }
        }
        return cat(c, CatArgs { paths: sources.iter().map(|p| p.to_string()).collect() });
    }
    let local = PathBuf::from(local);
    let into_dir = local.is_dir();
    if sources.len() > 1 && !into_dir {
        return Err(Failure::new(Code::NotAFolder, "is not a directory; several SRCs need one").local(&local));
    }
    // everything is planned and checked before the first write
    let mut plan = Plan::default();
    let mut top = HashSet::new();
    for path in sources {
        let n = paths::lookup(c, path)?;
        if !n.is_file() && !a.recursive {
            return Err(Failure::new(ErrorCode::IsAFolder, "is a folder; use -r").at(path));
        }
        let target = if into_dir && !n.is_root() {
            local.join(portable(&n, &mut top).map_err(|f| f.at(path))?)
        } else {
            local.clone()
        };
        if n.is_file() {
            plan.files.push((n, target));
        } else {
            plan.folder(c, &n, path, target)?;
        }
    }
    plan.check(file, a.force)?;
    // sealed content needs the key: unlock before the first write
    for (n, _) in &plan.files {
        paths::readable(c, n, &paths::path_of(c, n.id)?)?;
    }
    let mut files = Vec::new();
    for dir in &plan.dirs {
        match fs::create_dir(dir) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists && dir.is_dir() => {}
            Err(e) => return Err(Failure::from(e).local(dir)),
        }
    }
    for (n, target) in plan.files {
        let path = paths::path_of(c, n.id)?;
        let size = write_local(c, &n, &target, a.force).map_err(|f| f.at(&path))?;
        files.push(GotFile { path, local: target.display().to_string(), size });
    }
    Report::new("", &GetReport { files })
}

/// The name the node at `path` gets in a directory it is copied into, as
/// [`get`] names it: `None` for the root, whose content goes into the
/// directory itself.
pub fn local_name(c: &Container, path: &str) -> Result<Option<String>, Failure> {
    let n = paths::lookup(c, path)?;
    if n.is_root() {
        return Ok(None);
    }
    portable(&n, &mut HashSet::new()).map(Some).map_err(|f| f.at(path))
}

/// The local name of `n`: its name if it is a portable file name by the
/// rules of an export to a folder (on every platform), and differs from the
/// names in `taken` (its siblings) in more than case; else
/// `UNPORTABLE_NAME`. A sealed name shown as `?<ID>` is not portable.
fn portable(n: &Node, taken: &mut HashSet<String>) -> Result<String, Failure> {
    let name = paths::name(n);
    if !amqhora::portable_name(&name) {
        return Err(Failure::new(ErrorCode::UnportableName, "is not a portable file name"));
    }
    if !taken.insert(amqhora::portable_name_key(&name)) {
        return Err(Failure::new(ErrorCode::UnportableName, "differs from another name only in case"));
    }
    Ok(name)
}

/// What `cp … host:` writes: the local directories to make, in order, and
/// the files, each with its local path.
#[derive(Default)]
struct Plan {
    dirs: Vec<PathBuf>,
    files: Vec<(Node, PathBuf)>,
}

impl Plan {
    /// Before the first write: no local path is planned twice (also not
    /// in names that differ only in case), no planned file is the
    /// container's own `file` or its journal, WAL or shared-memory file
    /// (`SAME_FILE`; SQLite would read a stray journal as one to roll
    /// back), a planned directory is not a local file, and without `force`
    /// no planned file exists (`EXISTS`).
    fn check(&self, file: &Path, force: bool) -> Result<(), Failure> {
        let mut seen = HashSet::new();
        let targets = self.dirs.iter().map(|d| (d, true)).chain(self.files.iter().map(|(_, f)| (f, false)));
        for (target, is_dir) in targets {
            let key: Vec<String> =
                target.components().map(|c| amqhora::portable_name_key(&c.as_os_str().to_string_lossy())).collect();
            if !seen.insert(key) {
                return Err(Failure::new(ErrorCode::InvalidArgument, "is the target of two sources").local(target));
            }
            if !is_dir && same_file(target, file) {
                return Err(Failure::new(ErrorCode::SameFile, "is the container itself; nothing copied").local(target));
            }
            if !is_dir && side_file(target, file) {
                return Err(
                    Failure::new(ErrorCode::SameFile, "is a file of the container's own; nothing copied").local(target)
                );
            }
            let exists = match fs::symlink_metadata(target) {
                Ok(meta) => !(is_dir && meta.is_dir()) && !(force && !is_dir && !meta.is_dir()),
                Err(_) => false,
            };
            if exists {
                return Err(Failure::new(ErrorCode::Exists, "exists").local(target));
            }
        }
        Ok(())
    }

    /// The folder `n` and everything in it, to the local directory
    /// `target`, which may exist; `path` names it in messages. The depth is
    /// at most 255 levels.
    fn folder(&mut self, c: &Container, n: &Node, path: &str, target: PathBuf) -> Result<(), Failure> {
        self.dirs.push(target.clone());
        let mut taken = HashSet::new();
        for child in c.children(n.id)? {
            // a local name needs the sealed one
            let shown = paths::join(path, &paths::name(&child));
            let child = paths::reveal(c, child, true).map_err(|f| f.at(&shown))?;
            let child_path = paths::join(path, &paths::name(&child));
            let local = target.join(portable(&child, &mut taken).map_err(|f| f.at(&child_path))?);
            if child.is_file() {
                self.files.push((child, local));
            } else {
                self.folder(c, &child, &child_path, local)?;
            }
        }
        Ok(())
    }
}

/// Whether the local paths `a` and `b` are one existing file: the same
/// canonical path, or on Unix the same device and inode (a hard link).
pub fn same_file(a: &Path, b: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if let (Ok(x), Ok(y)) = (fs::metadata(a), fs::metadata(b))
            && (x.dev(), x.ino()) == (y.dev(), y.ino())
        {
            return true;
        }
    }
    matches!((fs::canonicalize(a), fs::canonicalize(b)), (Ok(x), Ok(y)) if x == y)
}

/// Whether the local path `target` is the journal, WAL or shared-memory file
/// of the container `file` (which SQLite names by appending `-journal`,
/// `-wal` or `-shm`), whether it exists or not: in the same directory, under
/// that name or as that existing file. SQLite names them after the path it
/// opens, and a link at `file` may lead to the real file, so both the side
/// files next to `file` and those next to the file it resolves to count. On
/// file systems that usually ignore case (macOS, Windows) names are compared
/// without ASCII case.
pub fn side_file(target: &Path, file: &Path) -> bool {
    let folder =
        |p: &Path| fs::canonicalize(p.parent().filter(|d| !d.as_os_str().is_empty()).unwrap_or(Path::new(".")));
    let (Some(target_name), Ok(target_dir)) = (target.file_name(), folder(target)) else { return false };
    // the container as given (its folder resolved), and the file it resolves to
    let given = file.file_name().and_then(|name| Some((folder(file).ok()?, name.to_os_string())));
    let real =
        fs::canonicalize(file).ok().and_then(|p| Some((p.parent()?.to_path_buf(), p.file_name()?.to_os_string())));
    given.into_iter().chain(real).any(|(dir, name)| {
        ["-journal", "-wal", "-shm"].iter().any(|suffix| {
            let mut side = name.clone();
            side.push(suffix);
            (dir == target_dir && same_name(target_name, &side)) || same_file(target, &dir.join(&side))
        })
    })
}

/// Whether two file names are the same to the file system: byte for byte,
/// or on macOS and Windows, whose file systems usually ignore case, without
/// ASCII case.
fn same_name(a: &std::ffi::OsStr, b: &std::ffi::OsStr) -> bool {
    #[cfg(any(target_os = "macos", windows))]
    {
        a.eq_ignore_ascii_case(b)
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        a == b
    }
}

/// Streams the head of `n` to the local file `target`. Without `force` it
/// never overwrites, and if the copy fails it removes the file it began;
/// files and directories an earlier call of the same `cp` made stay. With
/// `force` it writes a temporary file next to `target` and renames it over
/// `target` only once the copy is complete, so a failed copy leaves
/// `target` as it was and removes the temporary file; only a failure to
/// sync the folder after the rename reports an error with `target` already
/// replaced. The rename replaces `target` itself: a symbolic link there is
/// replaced by the file, and what it pointed to stays as it was. The new
/// file takes the permission bits of the one it replaces (on Unix), not its
/// owner, and a hard link to the old file keeps the old content.
fn write_local(c: &Container, n: &Node, target: &Path, force: bool) -> Result<u64, Failure> {
    let mut r = c.open_reader(n.id, ReadOptions::new())?;
    let (mut file, written) = if force {
        temporary_next_to(target)?
    } else {
        let file = fs::OpenOptions::new().write(true).create_new(true).open(target);
        (file.map_err(|e| Failure::from(e).local(target))?, target.to_path_buf())
    };
    let copied = io::copy(&mut r, &mut file).and_then(|size| file.sync_all().map(|_| size));
    drop(file);
    let result = copied.and_then(|size| {
        if force {
            keep_mode(target, &written)?;
            fs::rename(&written, target)?;
            sync_folder_of(target)?;
        }
        Ok(size)
    });
    result.map_err(|e| {
        let _ = fs::remove_file(&written);
        if amqhora::Error::from_io(&e).is_some() { Failure::from(e) } else { Failure::from(e).local(target) }
    })
}

/// Gives `written` the permission bits of `target` if it exists (on Unix).
fn keep_mode(target: &Path, written: &Path) -> io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        match fs::metadata(target) {
            Ok(meta) => fs::set_permissions(written, fs::Permissions::from_mode(meta.permissions().mode() & 0o777))?,
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
    }
    #[cfg(not(unix))]
    let _ = (target, written);
    Ok(())
}

/// Makes a rename into the folder of `target` durable (on Unix; elsewhere
/// a folder cannot be opened to sync it).
pub fn sync_folder_of(target: &Path) -> io::Result<()> {
    #[cfg(unix)]
    {
        let folder = target.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new("."));
        fs::File::open(folder)?.sync_all()?;
    }
    #[cfg(not(unix))]
    let _ = target;
    Ok(())
}

/// A new file in the folder of `target`, under a short name no other file
/// has (`.amq-` and 8 hex digits), so that it fits wherever `target` does.
pub fn temporary_next_to(target: &Path) -> Result<(fs::File, PathBuf), Failure> {
    let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_nanos());
    let mut state = (stamp as u64) ^ (u64::from(std::process::id()) << 32);
    for _ in 0..100u32 {
        // splitmix64: a different name on every attempt
        state = state.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = state;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^= z >> 31;
        let candidate = target.with_file_name(format!(".amq-{:08x}", z as u32));
        match fs::OpenOptions::new().write(true).create_new(true).open(&candidate) {
            Ok(file) => return Ok((file, candidate)),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(Failure::from(e).local(target)),
        }
    }
    Err(Failure::from(io::Error::new(io::ErrorKind::AlreadyExists, "no free temporary name")).local(target))
}
