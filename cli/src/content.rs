//! Content between the host and the container: `cat`, and `cp` from and to
//! `host:`. Content is streamed in both directions: into the container
//! through the library's `create_file_from` and `write_from`, out through
//! its `open_reader`.

use std::fs;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use amqhora::{Code, Container, Node, NodeOptions, ReadOptions, VersionOptions};
use serde_json::{Value, json};

use crate::args::*;
use crate::output::{Failure, Report, usage};
use crate::paths;

pub fn cat(c: &Container, a: CatArgs) -> Result<Report, Failure> {
    let mut out = io::stdout().lock();
    for path in &a.paths {
        let n = paths::lookup(c, path)?;
        let mut r = c.open_reader(n.id, ReadOptions::new()).map_err(|e| Failure::from(e).at(path))?;
        match io::copy(&mut r, &mut out).and_then(|_| out.flush()) {
            Ok(()) => {}
            // the reader's error: the library's, inside an io::Error
            Err(e) if amqhora::Error::from_io(&e).is_some() => return Err(Failure::from(&e).at(path)),
            // `| head`: whoever reads has seen enough
            Err(e) if e.kind() == io::ErrorKind::BrokenPipe => return Ok(Report::Streamed),
            Err(e) => return Err(Failure::from(e)),
        }
    }
    Ok(Report::Streamed)
}

/// Where `cp` from the host reads from.
enum Source {
    Stdin,
    Local(PathBuf),
}

impl Source {
    fn shown(&self) -> String {
        match self {
            Source::Stdin => "-".to_string(),
            Source::Local(p) => p.display().to_string(),
        }
    }

    /// The local file's name, which becomes the name in the container.
    fn name(&self) -> Result<String, Failure> {
        let Source::Local(p) = self else { usage("cp host:- needs DEST to name a file, not a folder") };
        let name = p
            .file_name()
            .ok_or_else(|| Failure::new("INVALID_ARGUMENT", "has no file name").local(p))?
            .to_str()
            .ok_or_else(|| Failure::new(Code::InvalidName.as_str(), "the name is not UTF-8").local(p))?;
        Ok(name.to_string())
    }

    fn is_dir(&self) -> Result<bool, Failure> {
        match self {
            Source::Stdin => Ok(false),
            Source::Local(p) => Ok(fs::metadata(p).map_err(|e| Failure::from(e).local(p))?.is_dir()),
        }
    }
}

/// What `cp` from the host needs for every file it writes.
struct Put<'a> {
    c: &'a Container,
    a: &'a CpArgs,
    files: Vec<Value>,
    text: String,
}

/// `cp host:SRC... DEST`: local files (`-` for stdin) into the container.
pub fn put(c: &Container, a: &CpArgs, locals: &[&str], dest: &str) -> Result<Report, Failure> {
    let sources: Vec<Source> =
        locals.iter().map(|&l| if l == "-" { Source::Stdin } else { Source::Local(PathBuf::from(l)) }).collect();
    if sources.len() > 1 && sources.iter().any(|s| matches!(s, Source::Stdin)) {
        usage("host:- reads stdin and takes no other SRC");
    }
    let mut p = Put { c, a, files: Vec::new(), text: String::new() };
    let wants_folder = sources.len() > 1 || (dest.ends_with('/') && paths::split(dest).is_some());
    match paths::find(c, dest)? {
        Some(n) if !n.is_file() => {
            for s in &sources {
                p.put_in(&n, s)?;
            }
        }
        Some(n) => {
            if wants_folder {
                return Err(Failure::new(Code::NotAFolder.as_str(), "is a file").at(dest));
            }
            if sources[0].is_dir()? {
                return Err(Failure::new(Code::NotAFolder.as_str(), "is a file; a directory needs a folder").at(dest));
            }
            p.file(&sources[0], n.parent.unwrap_or(amqhora::Id::ROOT), &paths::path_of(c, n.id)?, Some(n))?;
        }
        None if wants_folder => {
            let folder = if a.parents { paths::ensure_folder(c, dest)?.0 } else { paths::lookup(c, dest)? };
            for s in &sources {
                p.put_in(&folder, s)?;
            }
        }
        None => {
            let Some((parent, name)) = paths::split(dest) else { unreachable!("the root exists") };
            let folder = if a.parents { paths::ensure_folder(c, parent)?.0 } else { paths::folder(c, parent)? };
            let path = paths::join(&paths::path_of(c, folder.id)?, name);
            if sources[0].is_dir()? {
                p.directory(&sources[0], &folder, name, &path)?;
            } else {
                p.file(&sources[0], folder.id, &path, None)?;
            }
        }
    }
    Ok(Report::new(p.text, json!({"files": p.files})))
}

impl Put<'_> {
    /// Puts `source` into `folder` under its own name.
    fn put_in(&mut self, folder: &Node, source: &Source) -> Result<(), Failure> {
        let name = source.name()?;
        let path = paths::join(&paths::path_of(self.c, folder.id)?, &name);
        if source.is_dir()? {
            return self.directory(source, folder, &name, &path);
        }
        let existing = paths::find(self.c, &path)?;
        if existing.as_ref().is_some_and(|n| !n.is_file()) {
            return Err(Failure::new(Code::NotAFile.as_str(), "is a folder").at(&path));
        }
        self.file(source, folder.id, &path, existing)
    }

    /// Copies the local directory `source` to the folder `name` in `parent`,
    /// creating it if needed, with everything in it.
    fn directory(&mut self, source: &Source, parent: &Node, name: &str, path: &str) -> Result<(), Failure> {
        let Source::Local(dir) = source else { unreachable!("stdin is no directory") };
        if !self.a.recursive {
            return Err(Failure::new("IS_A_FOLDER", "is a directory; use -r").local(dir));
        }
        let folder = match paths::find(self.c, path)? {
            Some(n) if n.is_file() => return Err(Failure::new(Code::NotAFolder.as_str(), "is a file").at(path)),
            Some(n) => n,
            None => {
                let id = self.c.create_folder(parent.id, name).map_err(|e| Failure::from(e).at(path))?;
                self.c.node(id)?
            }
        };
        let mut entries: Vec<PathBuf> = fs::read_dir(dir)
            .map_err(|e| Failure::from(e).local(dir))?
            .map(|e| e.map(|e| e.path()))
            .collect::<Result<_, _>>()
            .map_err(|e| Failure::from(e).local(dir))?;
        entries.sort();
        for entry in entries {
            let meta = fs::metadata(&entry).map_err(|e| Failure::from(e).local(&entry))?;
            if meta.is_dir() || meta.is_file() {
                self.put_in(&folder, &Source::Local(entry))?;
            } // anything else (sockets, devices, broken links) is skipped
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
        let mut options = VersionOptions::new();
        if let Some(m) = &self.a.message {
            options = options.comment(m.clone());
        }
        if let Some(author) = &self.a.author {
            options = options.author(author.clone());
        }
        let reader: Box<dyn Read> = match source {
            Source::Stdin => Box::new(io::stdin().lock()),
            Source::Local(p) => Box::new(fs::File::open(p).map_err(|e| Failure::from(e).local(p))?),
        };
        let fail = |e: amqhora::Error| match (&e, source) {
            (amqhora::Error::Io(_), Source::Local(p)) => Failure::from(e).local(p),
            _ => Failure::from(e).at(path),
        };
        let (id, version) = match &existing {
            Some(n) => (n.id, c.write_from(n.id, reader, &media_type, options).map_err(fail)?),
            None => {
                let id =
                    c.create_file_from(parent, name, reader, &media_type, NodeOptions::new(), options).map_err(fail)?;
                (id, c.node(id)?.head.expect("a new file with content has a head"))
            }
        };
        let v = c.version(version)?;
        let same = previous.as_ref().filter(|p| p.hash == v.hash);
        let action = if existing.is_some() { "updated" } else { "created" };
        self.text.push_str(&match (&existing, same) {
            (None, _) => format!("created {path} (version {}, {} bytes)\n", v.label, v.size),
            (Some(_), Some(p)) => {
                format!("updated {path}: version {}, {} bytes (same content as version {})\n", v.label, v.size, p.label)
            }
            (Some(_), None) => format!("updated {path}: version {}, {} bytes\n", v.label, v.size),
        });
        self.files.push(json!({
            "local": source.shown(),
            "path": path,
            "id": id.to_string(),
            "action": action,
            "version": v.label,
            "size": v.size,
            "media_type": v.media_type,
            "same_content": same.is_some(),
        }));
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
/// stdout.
pub fn get(c: &Container, a: &CpArgs, sources: &[&str], local: &str) -> Result<Report, Failure> {
    if local == "-" {
        if a.recursive {
            usage("cp -r cannot write folders to host:-; give a directory");
        }
        for path in sources {
            if !paths::lookup(c, path)?.is_file() {
                return Err(Failure::new("IS_A_FOLDER", "is a folder; use -r and a local directory").at(path));
            }
        }
        return cat(c, CatArgs { paths: sources.iter().map(|p| p.to_string()).collect() });
    }
    let local = PathBuf::from(local);
    let into_dir = local.is_dir();
    if sources.len() > 1 && !into_dir {
        return Err(Failure::new(Code::NotAFolder.as_str(), "is not a directory; several SRCs need one").local(&local));
    }
    let mut files = Vec::new();
    for path in sources {
        let n = paths::lookup(c, path)?;
        let target = if into_dir && !n.is_root() { local.join(paths::name(&n)) } else { local.clone() };
        if n.is_file() {
            let size = write_local(c, &n, &target, a.force).map_err(|f| f.at(path))?;
            files.push(json!({"path": paths::path_of(c, n.id)?, "local": target.display().to_string(), "size": size}));
        } else if !a.recursive {
            return Err(Failure::new("IS_A_FOLDER", "is a folder; use -r").at(path));
        } else {
            get_folder(c, &n, &target, a.force, &mut files)?;
        }
    }
    Ok(Report::new("", json!({"files": files})))
}

/// Copies the folder `n` and everything in it to the local directory
/// `target`, which may exist. The depth is at most 255 levels.
fn get_folder(c: &Container, n: &Node, target: &Path, force: bool, files: &mut Vec<Value>) -> Result<(), Failure> {
    match fs::create_dir(target) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists && target.is_dir() => {}
        Err(e) => return Err(Failure::from(e).local(target)),
    }
    for child in c.children(n.id)? {
        let local = target.join(paths::name(&child));
        if child.is_file() {
            let path = paths::path_of(c, child.id)?;
            let size = write_local(c, &child, &local, force).map_err(|f| f.at(&path))?;
            files.push(json!({"path": path, "local": local.display().to_string(), "size": size}));
        } else {
            get_folder(c, &child, &local, force, files)?;
        }
    }
    Ok(())
}

/// Streams the head of `n` to the local file `target`; never overwrites
/// without `force`, and removes what it wrote if it fails.
fn write_local(c: &Container, n: &Node, target: &Path, force: bool) -> Result<u64, Failure> {
    let mut r = c.open_reader(n.id, ReadOptions::new())?;
    let mut options = fs::OpenOptions::new();
    options.write(true);
    if force {
        options.create(true).truncate(true);
    } else {
        options.create_new(true);
    }
    let mut file = options.open(target).map_err(|e| Failure::from(e).local(target))?;
    match io::copy(&mut r, &mut file).and_then(|size| file.sync_all().map(|_| size)) {
        Ok(size) => Ok(size),
        Err(e) => {
            drop(file);
            let _ = fs::remove_file(target);
            Err(if amqhora::Error::from_io(&e).is_some() { Failure::from(&e) } else { Failure::from(e).local(target) })
        }
    }
}
