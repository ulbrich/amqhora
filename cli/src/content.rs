//! Content between the host and the container: `cat`, and `cp` from and to
//! `host:`. Content is streamed in both directions: into the container
//! through the library's `create_file` and `write` with a
//! `Content::stream`, or its `import` of a directory, out through its
//! `open_reader`.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use amqhora::{Archive, Code, Container, Content, FileOptions, ImportOptions, Node, ReadOptions, Sealing, Version};
use serde::Serialize;

use crate::args::*;
use crate::commands::{author, seal_version, version_options};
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

/// One file `cp` from the host writes, planned before any content is read.
struct Planned<'s> {
    source: &'s Source,
    /// Its names below the folder the copy goes into.
    rel: Vec<String>,
    /// Its path in the container, for messages and the report.
    path: String,
    /// The file it gives a new version, and that file's current version.
    existing: Option<Node>,
    previous: Option<Version>,
    /// How its new version is sealed, decided before anything is written.
    sealing: Sealing,
}

/// `cp host:SRC... DEST`: local files (`-` for stdin) into the container,
/// all or nothing. `file`, the container's own file, is never a source,
/// also not inside a directory (`SAME_FILE`). Everything that can be
/// checked without reading content is checked first: the names, the
/// targets, whether each file to update is writable, and how each new
/// version is sealed (which unlocks, or fails with `LOCKED`). A single file
/// is one write; anything more is one import of the library, which writes
/// every file in one transaction, so a failure at any file (an unreadable
/// one, a full disk) leaves the container as it was.
pub fn put(c: &Container, file: &Path, a: &CpArgs, locals: &[&str], dest: &str) -> Result<Report, Failure> {
    if locals.len() > 1 && locals.contains(&"-") {
        return Err(Failure::usage("host:- reads stdin and takes no other SRC"));
    }
    // every local directory is read, and its names checked, before anything is written
    let sources: Vec<Source> = locals
        .iter()
        .map(|&l| if l == "-" { Ok(Source::Stdin) } else { Source::given(PathBuf::from(l), a.recursive) })
        .collect::<Result<_, _>>()?;
    for s in &sources {
        refuse_container(s, file)?;
    }
    let wants_folder = sources.len() > 1 || paths::names_folder(dest);
    // the folder the copy goes into, which exists, and below it the names
    // each source goes to, after the folders -p makes
    let (root, tops): (Node, Vec<Vec<String>>) = match paths::find(c, dest)? {
        Some(n) if !n.is_file() => {
            check_into(c, &paths::path_of(c, n.id)?, true, &sources)?;
            let tops = sources.iter().map(|s| s.name().map(|name| vec![name])).collect::<Result<_, _>>()?;
            (n, tops)
        }
        Some(n) => {
            if wants_folder {
                return Err(Failure::new(Code::NotAFolder, "is a file").at(dest));
            }
            if sources[0].is_dir() {
                return Err(Failure::new(Code::NotAFolder, "is a file; a directory needs a folder").at(dest));
            }
            (c.node(n.parent.unwrap_or(amqhora::Id::ROOT))?, vec![vec![paths::name(&n)]])
        }
        None if wants_folder => {
            check_into(c, dest, false, &sources)?;
            if !a.parents {
                // NOT_FOUND
                paths::lookup(c, dest)?;
            }
            let (root, missing) = existing_part(c, dest)?;
            let tops = sources
                .iter()
                .map(|s| s.name().map(|name| missing.iter().cloned().chain([name]).collect()))
                .collect::<Result<_, _>>()?;
            (root, tops)
        }
        None => {
            let Some((parent, name)) = paths::split(dest) else { unreachable!("the root exists") };
            check_tree(c, &paths::join(parent, name), false, &sources[0])?;
            let (root, mut top) =
                if a.parents { existing_part(c, parent)? } else { (paths::folder(c, parent)?, Vec::new()) };
            top.push(name.to_string());
            (root, vec![top])
        }
    };
    let root_path = paths::path_of(c, root.id)?;
    let mut files = Vec::new();
    let mut found = Vec::new();
    for (s, top) in sources.iter().zip(&tops) {
        let path = top.iter().fold(root_path.clone(), |p, name| paths::join(&p, name));
        // below the folders -p makes nothing exists yet
        found.push(plan(c, &mut files, top.clone(), path, top.len() == 1, s)?);
    }
    preflight(c, a, &mut files)?;
    match (sources.as_slice(), found.as_slice()) {
        // one file: one write, atomic as it is
        ([Source::Stdin | Source::Local(_)], _) if tops[0].len() == 1 => write_one(c, a, root.id, &files[0])?,
        // one directory whose folder exists: imported into it as it is
        ([Source::Dir(dir, _)], [Some(folder)]) => import(c, a, folder.id, dir, 1, &files, Vec::new(), None)?,
        _ => {
            let staged = Staged::new(file)?;
            let shown = staged.lay_out(&sources, &tops, &root_path)?;
            let at = staged.path.clone();
            import(c, a, root.id, &at, 0, &files, shown, Some(staged))?
        }
    }
    put_report(c, root.id, &files)
}

/// Before anything is written: `source` is not the container's own `file`, nor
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

/// Before anything is written, `sources` going into the folder `folder` under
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

/// Before anything is written, what is cheaply known to fail when `source`
/// is written to `path` (`exists`: its folder exists), in the order of the
/// files: deeper than the format allows (`NESTED_TOO_DEEP`), a local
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

/// The deepest folder on `path` that exists, and the names of the folders
/// below it that do not (`mkdir -p` would make them): valid names
/// (`INVALID_NAME`), no file on the way (`NOT_A_FOLDER`).
fn existing_part(c: &Container, path: &str) -> Result<(Node, Vec<String>), Failure> {
    let names: Vec<&str> = path.split('/').filter(|n| !n.is_empty()).collect();
    let mut current = c.root()?;
    let mut prefix = String::new();
    for (k, name) in names.iter().enumerate() {
        prefix = format!("{prefix}/{name}");
        match paths::find(c, &prefix)? {
            Some(n) if n.is_file() => return Err(Failure::new(Code::NotAFolder, "is a file").at(&prefix)),
            Some(n) => current = n,
            None => {
                let missing: Vec<String> = names[k..].iter().map(|n| n.to_string()).collect();
                let mut at = prefix.clone();
                for (i, name) in missing.iter().enumerate() {
                    if i > 0 {
                        at = paths::join(&at, name);
                    }
                    if !amqhora::valid_name(name) {
                        return Err(Failure::new(Code::InvalidName, "is not a valid name").at(&at));
                    }
                }
                return Ok((current, missing));
            }
        }
    }
    Ok((current, Vec::new()))
}

/// Plans `source` at `path`, `rel` below the folder the copy goes into
/// (`exists`: its folder exists, so `path` may too), and returns what is at
/// `path`. [`check_tree`] has checked what the plan meets.
fn plan<'s>(
    c: &Container,
    files: &mut Vec<Planned<'s>>,
    rel: Vec<String>,
    path: String,
    exists: bool,
    source: &'s Source,
) -> Result<Option<Node>, Failure> {
    let existing = if exists { paths::find(c, &path)? } else { None };
    let Source::Dir(_, entries) = source else {
        let sealing = Sealing::LikeCurrent;
        files.push(Planned { source, rel, path, existing: existing.clone(), previous: None, sealing });
        return Ok(existing);
    };
    // read by `read_local_dir`: in name order, without links
    for entry in entries {
        let name = entry.name()?;
        let inner = rel.iter().cloned().chain([name.clone()]).collect();
        plan(c, files, inner, paths::join(&path, &name), existing.is_some(), entry)?;
    }
    Ok(existing)
}

/// Before any content is read, for each file of the plan in order: a file
/// to update is writable (`NOT_WRITABLE`), its current version is looked
/// up, and how its new version is sealed, which unlocks the container if
/// that needs the key (else `LOCKED`). With `--seal` the names of new
/// folders need the key too.
fn preflight(c: &Container, a: &CpArgs, files: &mut [Planned]) -> Result<(), Failure> {
    for f in files {
        if let Some(n) = &f.existing {
            if !n.is_writable {
                return Err(Failure::new(Code::NotWritable, "is read-only").at(&f.path));
            }
            if let Some(h) = n.head {
                f.previous = Some(c.version(h).map_err(|e| Failure::from(e).at(&f.path))?);
            }
        }
        f.sealing = seal_version(c, a, f.previous.as_ref(), None, &f.path)?;
    }
    if a.seal {
        crate::unlock::need(c, "sealing a name needs the key")?;
    }
    Ok(())
}

/// The media type of a planned file's new version: `--type`, else the
/// current version's, else a guess from its name.
fn media_type(a: &CpArgs, f: &Planned) -> String {
    match (&a.media_type, &f.previous) {
        (Some(t), _) => t.clone(),
        (None, Some(v)) => v.media_type.clone(),
        (None, None) => guess_media_type(f.rel.last().map_or("", String::as_str)).to_string(),
    }
}

/// A single file: one write of its source as a new version of the planned
/// file, or as a new file in `folder`.
fn write_one(c: &Container, a: &CpArgs, folder: amqhora::Id, f: &Planned) -> Result<(), Failure> {
    let media_type = media_type(a, f);
    let options = version_options(a, f.sealing).media_type(&media_type);
    let source = f.source;
    let reader: Box<dyn Read> = match source {
        Source::Local(p) | Source::Dir(p, _) => Box::new(fs::File::open(p).map_err(|e| Failure::from(e).local(p))?),
        Source::Stdin => Box::new(io::stdin().lock()),
    };
    let fail = |e: amqhora::Error| match (&e, source) {
        (amqhora::Error::Io(_), Source::Local(p) | Source::Dir(p, _)) => Failure::from(e).local(p),
        _ => Failure::from(e).at(&f.path),
    };
    match &f.existing {
        Some(n) => c.write(n.id, Content::stream(reader), options).map(|_| ()).map_err(fail),
        None => {
            let name = f.rel.last().map_or("", String::as_str);
            let options = FileOptions::new().sealed_name(a.seal).content(Content::stream(reader)).version(options);
            c.create_file(folder, name, options).map(|_| ()).map_err(fail)
        }
    }
}

/// One import of the library into the folder `into` of the local
/// directory `at`, which gives files that exist a new version; `skip`: how
/// many names of each planned file's `rel` lie above `at`. `shown` maps
/// the staged paths in messages back to what they stand for; `staged`, the
/// temporary directory `at` is in (if it is), is removed in every case.
#[allow(clippy::too_many_arguments)]
fn import(
    c: &Container,
    a: &CpArgs,
    into: amqhora::Id,
    at: &Path,
    skip: usize,
    files: &[Planned],
    mut shown: Vec<(String, String)>,
    staged: Option<Staged>,
) -> Result<(), Failure> {
    if staged.is_none() {
        // the import names the files of a directory by its real path
        let real = fs::canonicalize(at).map_err(|e| Failure::from(e).local(at))?;
        shown.push((real.display().to_string(), at.display().to_string()));
    }
    // by the path inside what is imported
    let types: HashMap<String, String> = files.iter().map(|f| (f.rel[skip..].join("/"), media_type(a, f))).collect();
    let author = author(a.author.as_deref());
    let options = || {
        let types = &types;
        let mut o = ImportOptions::new().update_existing(true).media_type_of(move |p| match types.get(p) {
            Some(t) => t.clone(),
            // appeared since the directory was read
            None => guess_media_type(p.rsplit('/').next().unwrap_or(p)).to_string(),
        });
        o = match (a.seal, a.seal_content, a.allow_plain) {
            (true, _, _) => o.sealed(true),
            (_, true, _) => o.sealing(Sealing::Sealed),
            (_, _, true) => o.sealing(Sealing::Plain),
            _ => o,
        };
        if let Some(m) = &a.message {
            o = o.comment(m.clone());
        }
        if let Some(author) = &author {
            o = o.author(author.clone());
        }
        o
    };
    let imported = crate::unlock::retry(c, paths::SEALED_IN_FOLDER, || c.import(at, Archive::Folder, into, options()));
    drop(staged);
    imported.map(|_| ()).map_err(|f| unstaged(f, &shown))
}

/// The failure with each staged local path in its message replaced by the
/// path it stands for, the longest first.
fn unstaged(mut f: Failure, shown: &[(String, String)]) -> Failure {
    let mut by_length: Vec<&(String, String)> = shown.iter().collect();
    by_length.sort_by_key(|(staged, _)| std::cmp::Reverse(staged.len()));
    for (staged, original) in by_length {
        if f.message.contains(staged.as_str()) {
            f.message = f.message.replace(staged.as_str(), original);
            break;
        }
    }
    f
}

/// A private temporary directory for what `cp` from the host imports, next
/// to the container (where hard links to its sources are most likely to
/// work, and copies land on the disk the container fills anyway), else in
/// the system's temporary directory. Removed when dropped.
struct Staged {
    path: PathBuf,
}

impl Drop for Staged {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

impl Staged {
    fn new(file: &Path) -> Result<Staged, Failure> {
        let create = |p: &Path| {
            let mut builder = fs::DirBuilder::new();
            // only this user reads what is staged
            #[cfg(unix)]
            std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
            builder.create(p)
        };
        let path = temporary_next_to(file, create)
            .or_else(|_| temporary_next_to(&std::env::temp_dir().join("amqhora"), create))?;
        Ok(Staged { path })
    }

    /// Lays `sources` out at `tops` below this directory, the folders -p
    /// makes included. Returns each source's place here (as the import's
    /// messages name it) with the local path it stands for.
    fn lay_out(&self, sources: &[Source], tops: &[Vec<String>], root: &str) -> Result<Vec<(String, String)>, Failure> {
        let real = fs::canonicalize(&self.path).map_err(|e| Failure::from(e).local(&self.path))?;
        let mut shown = Vec::new();
        for (s, top) in sources.iter().zip(tops) {
            let Some((name, above)) = top.split_last() else { continue };
            let mut at = self.path.clone();
            let mut path = root.to_string();
            for folder in above {
                at.push(folder);
                path = paths::join(&path, folder);
                // the sources share the folders -p makes
                match fs::create_dir(&at) {
                    Err(e) if e.kind() != io::ErrorKind::AlreadyExists => return Err(stage_failed(e, &path)),
                    _ => {}
                }
            }
            stage(s, &at.join(name), &paths::join(&path, name))?;
            shown.push((top.iter().fold(real.clone(), |p, n| p.join(n)).display().to_string(), s.shown()));
        }
        Ok(shown)
    }
}

/// Puts `source` at `at` in the staged directory; `path` names its place
/// in the container in messages.
fn stage(source: &Source, at: &Path, path: &str) -> Result<(), Failure> {
    match source {
        Source::Stdin => {
            let mut to =
                fs::OpenOptions::new().write(true).create_new(true).open(at).map_err(|e| stage_failed(e, path))?;
            io::copy(&mut io::stdin().lock(), &mut to).map_err(Failure::from)?;
        }
        Source::Local(p) => {
            // a link given is followed: the file it leads to, linked if it
            // is a plain file on the same file system
            let linked = fs::metadata(p).is_ok_and(|m| m.is_file())
                && fs::canonicalize(p).is_ok_and(|real| fs::hard_link(real, at).is_ok());
            if !linked {
                let mut from = fs::File::open(p).map_err(|e| Failure::from(e).local(p))?;
                let mut to =
                    fs::OpenOptions::new().write(true).create_new(true).open(at).map_err(|e| stage_failed(e, path))?;
                io::copy(&mut from, &mut to).map_err(|e| Failure::from(e).local(p))?;
            }
        }
        Source::Dir(_, entries) => {
            fs::create_dir(at).map_err(|e| stage_failed(e, path))?;
            for entry in entries {
                let name = entry.name()?;
                stage(entry, &at.join(&name), &paths::join(path, &name))?;
            }
        }
    }
    Ok(())
}

/// A failure to make a staged file or directory: two sources whose names
/// the local file system does not tell apart (as one that ignores case),
/// else the file system's error.
fn stage_failed(e: io::Error, path: &str) -> Failure {
    if e.kind() == io::ErrorKind::AlreadyExists {
        return Failure::new(
            ErrorCode::InvalidArgument,
            "is the target of two sources whose names the local file system does not tell apart; copy them one \
             at a time",
        )
        .at(path);
    }
    Failure::from(e).at(path)
}

/// What `cp` from the host reports once everything is written: each
/// planned file, found below the folder `root` it went into.
fn put_report(c: &Container, root: amqhora::Id, files: &[Planned]) -> Result<Report, Failure> {
    let mut children: HashMap<amqhora::Id, Vec<Node>> = HashMap::new();
    let mut text = String::new();
    let mut report = Vec::with_capacity(files.len());
    for f in files {
        let id = match &f.existing {
            Some(n) => n.id,
            None => below(c, root, &f.rel, &mut children).map_err(|e| e.at(&f.path))?,
        };
        let head = c.node(id).map_err(|e| Failure::from(e).at(&f.path))?.head;
        let head = head.ok_or_else(|| Failure::new(ErrorCode::Internal, "the file has no version").at(&f.path))?;
        let v = c.version(head).map_err(|e| Failure::from(e).at(&f.path))?;
        let same = f.previous.as_ref().filter(|p| p.hash == v.hash);
        let path = &f.path;
        text.push_str(&match (&f.existing, same) {
            (None, _) => format!("created {path} (version {}, {} bytes)\n", v.label, v.size),
            (Some(_), Some(p)) => {
                format!("updated {path}: version {}, {} bytes (same content as version {})\n", v.label, v.size, p.label)
            }
            (Some(_), None) => format!("updated {path}: version {}, {} bytes\n", v.label, v.size),
        });
        report.push(PutFile {
            local: f.source.shown(),
            path: path.clone(),
            id: id.to_string(),
            action: if f.existing.is_some() { "updated" } else { "created" },
            version: v.label,
            size: v.size,
            media_type: v.media_type,
            same_content: same.is_some(),
            sealed: v.sealed,
        });
    }
    Report::new(text, &PutReport { files: report })
}

/// The node at the names `rel` below the folder `root`, each folder's
/// children listed once.
fn below(
    c: &Container,
    root: amqhora::Id,
    rel: &[String],
    children: &mut HashMap<amqhora::Id, Vec<Node>>,
) -> Result<amqhora::Id, Failure> {
    let mut at = root;
    for name in rel {
        let listed = match children.entry(at) {
            std::collections::hash_map::Entry::Occupied(e) => e.into_mut(),
            std::collections::hash_map::Entry::Vacant(e) => e.insert(c.children(at)?),
        };
        at = listed
            .iter()
            .find(|n| n.name.as_deref() == Some(name.as_str()))
            .ok_or_else(|| Failure::new(ErrorCode::Internal, "is not where it was written"))?
            .id;
    }
    Ok(at)
}

/// The media type of a new file by its name's extension, or
/// `application/octet-stream`: the guess the command line shares with
/// amqhorad.
pub use amqhora_media_types::guess as guess_media_type;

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
    // a trailing separator names a directory, which must exist
    let named_dir = local.len() > 1 && local.ends_with(std::path::is_separator);
    let local = PathBuf::from(local);
    let into_dir = local.is_dir();
    if named_dir && !into_dir {
        let bare = local.components().collect::<PathBuf>();
        return Err(match fs::symlink_metadata(&bare) {
            Ok(_) => Failure::new(Code::NotAFolder, "is not a directory").local(&local),
            Err(_) => Failure::new(Code::NotFound, "no such directory").local(&local),
        });
    }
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
    let files = plan.write(c, a.force)?;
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

impl Plan {
    /// Writes the plan, so that a failure leaves nothing behind: every
    /// file is written under a temporary name first (`.amq-` and 8 hex
    /// digits) and every new directory is filled as a hidden temporary
    /// directory next to where it goes. Only once every file is complete
    /// does each go into place by a rename. Without `force` nothing is
    /// overwritten (`EXISTS`, if something appeared meanwhile); with it a
    /// file takes the permission bits of the one it replaces (on Unix). If
    /// a rename fails, the files and directories already put in place that
    /// were new are removed again; a file replaced with `force` stays
    /// replaced.
    fn write(self, c: &Container, force: bool) -> Result<Vec<GotFile>, Failure> {
        let mut w = Writing { placing: Vec::new(), placed: Vec::new() };
        let result = w.stage(c, self).and_then(|files| w.place(force).map(|()| files));
        if result.is_err() {
            w.discard();
        }
        result
    }
}

/// What [`Plan::write`] has staged, and put in place so far.
struct Writing {
    /// Each temporary file or directory, where it goes, and whether it is
    /// a directory.
    placing: Vec<(PathBuf, PathBuf, bool)>,
    /// The targets put in place that were new, and whether each is a
    /// directory.
    placed: Vec<(PathBuf, bool)>,
}

impl Writing {
    /// Writes every file of `plan` under a temporary name.
    fn stage(&mut self, c: &Container, plan: Plan) -> Result<Vec<GotFile>, Failure> {
        // each new directory, and where it is built
        let mut staged: std::collections::HashMap<PathBuf, PathBuf> = std::collections::HashMap::new();
        let inside = |staged: &std::collections::HashMap<PathBuf, PathBuf>, target: &Path| {
            let (parent, name) = (target.parent()?, target.file_name()?);
            staged.get(parent).map(|d| d.join(name))
        };
        for dir in &plan.dirs {
            if let Some(at) = inside(&staged, dir) {
                fs::create_dir(&at).map_err(|e| Failure::from(e).local(dir))?;
                staged.insert(dir.clone(), at);
            } else if !dir.is_dir() {
                let at = temporary_next_to(dir, |p| fs::create_dir(p))?;
                self.placing.push((at.clone(), dir.clone(), true));
                staged.insert(dir.clone(), at);
            }
        }
        let mut files = Vec::with_capacity(plan.files.len());
        for (n, target) in plan.files {
            let path = paths::path_of(c, n.id)?;
            let at = match inside(&staged, &target) {
                Some(at) => at,
                None => {
                    let at =
                        temporary_next_to(&target, |p| fs::OpenOptions::new().write(true).create_new(true).open(p))?;
                    self.placing.push((at.clone(), target.clone(), false));
                    at
                }
            };
            let size = write_local(c, &n, &at).map_err(|f| f.at(&path))?;
            files.push(GotFile { path, local: target.display().to_string(), size });
        }
        Ok(files)
    }

    /// Puts everything staged in place, then syncs the directories it went
    /// into.
    fn place(&mut self, force: bool) -> Result<(), Failure> {
        let mut folders = Vec::new();
        for (at, target, is_dir) in std::mem::take(&mut self.placing) {
            let fail = |e: io::Error| Failure::from(e).local(&target);
            let exists = fs::symlink_metadata(&target).is_ok();
            if exists && (is_dir || !force) {
                self.placing.push((at, target.clone(), is_dir));
                return Err(Failure::new(ErrorCode::Exists, "exists").local(&target));
            }
            let moved = if exists {
                keep_mode(&target, &at).and_then(|()| fs::rename(&at, &target))
            } else if is_dir {
                fs::rename(&at, &target)
            } else {
                // a link fails if something appeared meanwhile; where the
                // file system has none, a rename
                match fs::hard_link(&at, &target) {
                    Ok(()) => fs::remove_file(&at),
                    Err(e) if e.kind() == io::ErrorKind::AlreadyExists => Err(e),
                    Err(_) => fs::rename(&at, &target),
                }
            };
            if let Err(e) = moved {
                self.placing.push((at, target.clone(), is_dir));
                return Err(fail(e));
            }
            if !exists {
                self.placed.push((target.clone(), is_dir));
            }
            folders.push(target);
        }
        for target in &folders {
            sync_folder_of(target).map_err(|e| Failure::from(e).local(target))?;
        }
        Ok(())
    }

    /// Removes what is staged, and what was put in place new.
    fn discard(&mut self) {
        let remove = |p: &Path, is_dir: bool| {
            let _ = if is_dir { fs::remove_dir_all(p) } else { fs::remove_file(p) };
        };
        for (at, _, is_dir) in self.placing.drain(..) {
            remove(&at, is_dir);
        }
        for (target, is_dir) in self.placed.drain(..) {
            remove(&target, is_dir);
        }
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

/// Streams the head of `n` to the local file `at`, a temporary name of
/// this copy's own, and syncs it.
fn write_local(c: &Container, n: &Node, at: &Path) -> Result<u64, Failure> {
    let mut r = c.open_reader(n.id, ReadOptions::new())?;
    let file = fs::OpenOptions::new().write(true).create(true).truncate(true).open(at);
    let mut file = file.map_err(|e| Failure::from(e).local(at))?;
    let copied = io::copy(&mut r, &mut file).and_then(|size| file.sync_all().map(|_| size));
    copied
        .map_err(|e| if amqhora::Error::from_io(&e).is_some() { Failure::from(e) } else { Failure::from(e).local(at) })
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
/// has (`.amq-` and 8 hex digits), so that it fits wherever `target` does;
/// `create` makes it (a file or a directory) and fails if it exists.
pub fn temporary_next_to<T>(target: &Path, create: impl Fn(&Path) -> io::Result<T>) -> Result<PathBuf, Failure> {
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
        match create(&candidate) {
            Ok(_) => return Ok(candidate),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(Failure::from(e).local(target)),
        }
    }
    Err(Failure::from(io::Error::new(io::ErrorKind::AlreadyExists, "no free temporary name")).local(target))
}
