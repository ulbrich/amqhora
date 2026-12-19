//! The commands on the tree: init, info, ls, tree, stat, cp, mv, mkdir,
//! rmdir and rm.

use std::collections::BTreeMap;
use std::path::Path;

use amqhora::{Code, Container, Content, CreateOptions, Id, Info, Node, Version, VersionOptions};
use serde::Serialize;

use crate::args::*;
use crate::content;
use crate::output::{ErrorCode, Failure, Report, iso};
use crate::paths;

/// The creator `init` writes by default.
pub fn creator() -> String {
    format!("amqhora-cli {}", env!("CARGO_PKG_VERSION"))
}

pub fn init(file: &Path, a: InitArgs) -> Result<Report, Failure> {
    let mut o = CreateOptions::new().created_by(a.created_by.unwrap_or_else(creator));
    if let Some(n) = a.chunk_size {
        o = o.chunk_size(n);
    }
    if let Some(t) = a.document_type {
        o = o.document_type(t);
    }
    let c = Container::create(file, o).map_err(|e| Failure::from(e).local(file))?;
    let report = InitReport { info: InfoReport::of(&c)?, file: file.display().to_string() };
    let text = format!("created {} (container {})", file.display(), c.info().container_id);
    c.close()?;
    Report::new(text, &report)
}

/// What `init` reports: what `info` reports, and the file.
#[derive(Serialize)]
struct InitReport {
    #[serde(flatten)]
    info: InfoReport,
    file: String,
}

/// What `info` reports.
#[derive(Serialize)]
struct InfoReport {
    container_id: String,
    format_version: String,
    min_reader_version: String,
    created_at: String,
    created_by: String,
    document_type: Option<String>,
    chunk_size: u64,
    title: Option<String>,
    purpose: Option<String>,
    /// The number of passwords and unlock keys; 0 if nothing can be sealed.
    keys: usize,
}

impl InfoReport {
    fn of(c: &Container) -> Result<InfoReport, Failure> {
        let i: &Info = c.info();
        Ok(InfoReport {
            container_id: i.container_id.to_string(),
            format_version: i.format_version.clone(),
            min_reader_version: i.min_reader_version.clone(),
            created_at: iso(i.created_at),
            created_by: i.created_by.clone(),
            document_type: i.document_type.clone(),
            chunk_size: i.chunk_size,
            title: c.properties().get("title")?,
            purpose: c.properties().get("purpose")?,
            keys: c.encryption().keys()?.len(),
        })
    }

    /// One line per field that has a value.
    fn text(&self) -> String {
        let chunk_size = self.chunk_size.to_string();
        let keys = if self.keys == 0 { "none".to_string() } else { self.keys.to_string() };
        let lines = [
            ("container id", Some(&self.container_id)),
            ("format version", Some(&self.format_version)),
            ("min reader version", Some(&self.min_reader_version)),
            ("created at", Some(&self.created_at)),
            ("created by", Some(&self.created_by)),
            ("document type", self.document_type.as_ref()),
            ("chunk size", Some(&chunk_size)),
            ("title", self.title.as_ref()),
            ("purpose", self.purpose.as_ref()),
            ("keys", Some(&keys)),
        ];
        // every value one space after the longest label
        let width = lines.iter().map(|(k, _)| k.len() + 2).max().unwrap_or(0);
        lines.into_iter().filter_map(|(k, v)| v.map(|v| format!("{:<width$}{v}\n", format!("{k}:")))).collect()
    }
}

pub fn info(c: &Container) -> Result<Report, Failure> {
    let report = InfoReport::of(c)?;
    Report::new(report.text(), &report)
}

/// What `ls` reports.
#[derive(Serialize)]
struct LsReport {
    path: String,
    entries: Vec<EntryReport>,
}

/// One node of [`LsReport`].
#[derive(Serialize)]
struct EntryReport {
    name: Option<String>,
    path: String,
    id: String,
    #[serde(rename = "type")]
    kind: &'static str,
    size: Option<u64>,
    version: Option<String>,
    media_type: Option<String>,
    modified: String,
    read_only: bool,
    protected: bool,
    sealed: bool,
    in_trash: bool,
}

/// One node as `ls` shows it.
struct Entry {
    node: Node,
    path: String,
    head: Option<Version>,
}

impl Entry {
    fn new(c: &Container, node: Node, path: String) -> Result<Entry, Failure> {
        let node = paths::reveal(c, node, false)?;
        let head = match node.head {
            Some(h) => Some(c.version(h).map_err(|e| Failure::from(e).at(&path))?),
            None => None,
        };
        Ok(Entry { node, path, head })
    }

    fn sealed(&self) -> bool {
        self.node.name_sealed || self.head.as_ref().is_some_and(|v| v.sealed)
    }

    fn report(&self) -> EntryReport {
        let n = &self.node;
        EntryReport {
            name: n.name.clone(),
            path: self.path.clone(),
            id: n.id.to_string(),
            kind: n.kind.as_str(),
            size: self.head.as_ref().map(|v| v.size),
            version: self.head.as_ref().map(|v| v.label.clone()),
            media_type: self.head.as_ref().map(|v| v.media_type.clone()),
            modified: iso(n.updated_at),
            read_only: !n.is_writable,
            protected: !n.is_deletable,
            sealed: self.sealed(),
            in_trash: n.is_deleted(),
        }
    }

    /// The name, with `/` after a folder's.
    fn shown_name(&self) -> String {
        let name = paths::name(&self.node);
        if self.node.is_file() { name } else { format!("{name}/") }
    }

    fn short(&self) -> String {
        let trash = if self.node.is_deleted() { " (in trash)" } else { "" };
        format!("{}{trash}", self.shown_name())
    }

    fn long(&self) -> String {
        let n = &self.node;
        let flag = |on: bool, c: char| if on { c } else { '-' };
        let flags: String = [
            flag(!n.is_writable, 'r'),
            flag(!n.is_deletable, 'p'),
            flag(self.sealed(), 's'),
            flag(n.is_deleted(), 't'),
        ]
        .into_iter()
        .collect();
        let size = self.head.as_ref().map_or("-".to_string(), |v| v.size.to_string());
        let version = self.head.as_ref().map_or("-".to_string(), |v| v.label.clone());
        format!("{:<6} {size:>12} {version:<8} {} {flags} {}", n.kind.as_str(), iso(n.updated_at), self.shown_name())
    }
}

pub fn ls(c: &Container, a: LsArgs) -> Result<Report, Failure> {
    let n = paths::lookup(c, &a.path)?;
    let path = paths::path_of(c, n.id)?;
    let entries = if n.is_file() {
        vec![Entry::new(c, n, path.clone())?]
    } else {
        let children = if a.all { c.all_children(n.id)? } else { c.children(n.id)? };
        children
            .into_iter()
            .map(|child| {
                let child = paths::reveal(c, child, false)?;
                let p = paths::join(&path, &paths::name(&child));
                Entry::new(c, child, p)
            })
            .collect::<Result<Vec<_>, _>>()?
    };
    let text: String = entries.iter().map(|e| format!("{}\n", if a.long { e.long() } else { e.short() })).collect();
    Report::new(text, &LsReport { path, entries: entries.iter().map(Entry::report).collect() })
}

/// What `tree` reports: a node with everything in it; the top one has its
/// path, a folder its children.
#[derive(Serialize)]
struct TreeReport {
    name: Option<String>,
    #[serde(rename = "type")]
    kind: &'static str,
    id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    children: Option<Vec<TreeReport>>,
}

pub fn tree(c: &Container, a: TreeArgs) -> Result<Report, Failure> {
    let n = paths::reveal(c, paths::lookup(c, &a.path)?, false)?;
    let path = paths::path_of(c, n.id)?;
    let mut text = format!("{path}\n");
    let mut report = tree_report(c, &n, "", &mut text)?;
    report.path = Some(path);
    Report::new(text, &report)
}

/// The report of `n` and everything in it; appends the lines below `n` to
/// `text`. The depth is at most 255 levels, as the format allows.
fn tree_report(c: &Container, n: &Node, indent: &str, text: &mut String) -> Result<TreeReport, Failure> {
    let mut v =
        TreeReport { name: n.name.clone(), kind: n.kind.as_str(), id: n.id.to_string(), path: None, children: None };
    if n.is_file() {
        return Ok(v);
    }
    let children =
        c.children(n.id)?.into_iter().map(|child| paths::reveal(c, child, false)).collect::<Result<Vec<_>, _>>()?;
    let mut list = Vec::with_capacity(children.len());
    for (i, child) in children.iter().enumerate() {
        let last = i + 1 == children.len();
        let slash = if child.is_file() { "" } else { "/" };
        text.push_str(&format!("{indent}{}{}{slash}\n", if last { "└── " } else { "├── " }, paths::name(child)));
        let deeper = format!("{indent}{}", if last { "    " } else { "│   " });
        list.push(tree_report(c, child, &deeper, text)?);
    }
    v.children = Some(list);
    Ok(v)
}

/// What `stat` reports.
#[derive(Serialize)]
struct StatReport {
    id: String,
    #[serde(rename = "type")]
    kind: &'static str,
    name: Option<String>,
    path: String,
    role: Option<String>,
    read_only: bool,
    protected: bool,
    sealed_name: bool,
    in_trash: bool,
    keep_copies: Option<u64>,
    change_count: i64,
    created_at: String,
    updated_at: String,
    changed_at: String,
    versions: usize,
    head: Option<HeadReport>,
    properties: BTreeMap<String, String>,
}

/// The current version in [`StatReport`].
#[derive(Serialize)]
struct HeadReport {
    id: String,
    label: String,
    size: u64,
    media_type: String,
    author: Option<String>,
    comment: Option<String>,
    created_at: String,
    sealed: bool,
    hash: String,
}

pub fn stat(c: &Container, a: StatArgs) -> Result<Report, Failure> {
    let n = paths::reveal(c, paths::lookup(c, &a.path)?, false)?;
    let path = paths::path_of(c, n.id)?;
    let head = match n.head {
        Some(h) => Some(paths::reveal_version(c, c.version(h)?)?),
        None => None,
    };
    let versions = if n.is_file() { c.versions(n.id)?.len() } else { 0 };
    let properties = c.node_properties().all(n.id)?;
    let report = StatReport {
        id: n.id.to_string(),
        kind: n.kind.as_str(),
        name: n.name.clone(),
        path: path.clone(),
        role: c.role(n.id)?,
        read_only: !n.is_writable,
        protected: !n.is_deletable,
        sealed_name: n.name_sealed,
        in_trash: c.trash().contains(n.id)?,
        keep_copies: n.keep_copies,
        change_count: n.change_count,
        created_at: iso(n.created_at),
        updated_at: iso(n.updated_at),
        changed_at: iso(n.changed_at),
        versions,
        head: head.as_ref().map(|v| HeadReport {
            id: v.id.to_string(),
            label: v.label.clone(),
            size: v.size,
            media_type: v.media_type.clone(),
            author: v.created_by.clone(),
            comment: v.comment.clone(),
            created_at: iso(v.created_at),
            sealed: v.sealed,
            hash: v.hash.hex(),
        }),
        properties,
    };
    let mut text = String::new();
    let mut line = |k: &str, v: &str| text.push_str(&format!("{:<16}{v}\n", format!("{k}:")));
    line("path", &path);
    line("id", &n.id.to_string());
    line("type", n.kind.as_str());
    if let Some(role) = &report.role {
        line("role", role);
    }
    let yes_no = |b: bool| if b { "yes" } else { "no" };
    line("read-only", yes_no(!n.is_writable));
    line("protected", yes_no(!n.is_deletable));
    line("sealed name", yes_no(n.name_sealed));
    line("created", &iso(n.created_at));
    line("modified", &iso(n.updated_at));
    line("changed", &iso(n.changed_at));
    if n.is_file() {
        line("versions", &versions.to_string());
        line("keep copies", &n.keep_copies.map_or("all".to_string(), |k| k.to_string()));
    }
    if let Some(v) = &head {
        line("version", &v.label);
        line("size", &v.size.to_string());
        line("media type", &v.media_type);
        line("sealed", yes_no(v.sealed));
        if let Some(author) = &v.created_by {
            line("author", author);
        }
        if let Some(comment) = &v.comment {
            line("comment", comment);
        }
        line("written", &iso(v.created_at));
    }
    for (k, v) in &report.properties {
        line(&format!("property {k}"), v);
    }
    Report::new(text, &report)
}

/// A node a command made, moved or put in the trash.
#[derive(Serialize)]
struct NodeReport {
    path: String,
    id: String,
}

/// What `mkdir` reports.
#[derive(Serialize)]
struct MkdirReport {
    created: Vec<NodeReport>,
}

pub fn mkdir(c: &Container, a: MkdirArgs) -> Result<Report, Failure> {
    let mut created = Vec::new();
    for path in &a.paths {
        if a.parents {
            created.extend(paths::ensure_folder(c, path, a.seal)?.1);
            continue;
        }
        let Some((parent, name)) = paths::split(path) else {
            return Err(Failure::new(Code::IsRoot, "the root exists").at(path));
        };
        let p = paths::folder(c, parent)?;
        let id = paths::create_folder(c, p.id, name, a.seal, path)?;
        created.push((paths::path_of(c, id)?, id));
    }
    let created = created.into_iter().map(|(path, id)| NodeReport { path, id: id.to_string() }).collect();
    Report::new("", &MkdirReport { created })
}

/// Where `cp` and `mv` put SRC: into DEST under SRC's name if DEST is an
/// existing folder, otherwise into DEST's parent under DEST's name. A DEST
/// that ends with `/` is a folder that must exist (`NOT_FOUND`, or
/// `NOT_A_FOLDER` for a file).
fn destination(c: &Container, dest: &str) -> Result<(Node, Option<String>), Failure> {
    match paths::find(c, dest)? {
        Some(n) if !n.is_file() => return Ok((n, None)),
        Some(_) if paths::names_folder(dest) => return Err(Failure::new(Code::NotAFolder, "is a file").at(dest)),
        None if paths::names_folder(dest) => return Err(Failure::new(Code::NotFound, "no such folder").at(dest)),
        _ => {}
    }
    let Some((parent, name)) = paths::split(dest) else { unreachable!("the root is a folder") };
    Ok((paths::folder(c, parent)?, Some(name.to_string())))
}

/// Where a copy named `name` in `folder` would be, as a path.
fn shown_dest(c: &Container, folder: Id, name: Option<&String>) -> Result<String, Failure> {
    let parent = paths::path_of(c, folder)?;
    Ok(paths::join(&parent, name.map_or("", String::as_str)))
}

/// What `mv` reports.
#[derive(Serialize)]
struct MovedReport {
    source: String,
    path: String,
    id: String,
}

fn moved(c: &Container, source: String, id: Id) -> Result<Report, Failure> {
    Report::new("", &MovedReport { source, path: paths::path_of(c, id)?, id: id.to_string() })
}

/// The options of a new version: the comment and author from `-m` and
/// `--author` (else `AMQHORA_AUTHOR`), sealed as `sealing` says.
pub fn version_options(a: &CpArgs, sealing: amqhora::Sealing) -> VersionOptions<'static> {
    let mut options = VersionOptions::new().sealing(sealing);
    if let Some(m) = &a.message {
        options = options.comment(m.clone());
    }
    if let Some(author) = author(a.author.as_deref()) {
        options = options.author(author);
    }
    options
}

/// The author of a new version: `given` (`--author`), else the variable
/// `AMQHORA_AUTHOR` if it is set and not empty. `cp` reads the variable
/// itself, so that it does not count as `--author` where that is refused
/// (`cp … host:`).
pub fn author(given: Option<&str>) -> Option<String> {
    given.map(str::to_string).or_else(|| std::env::var("AMQHORA_AUTHOR").ok().filter(|a| !a.is_empty()))
}

/// `cp SRC... DEST`, with the locations of its arguments, the last DEST;
/// `file` is the container's own file, which `cp … host:` never writes.
pub fn cp(c: &Container, file: &Path, a: CpArgs, locations: Vec<paths::Location>) -> Result<Report, Failure> {
    use paths::Location;
    if !locations.iter().any(|l| matches!(l, Location::Ssh(_))) {
        return cp_located(c, file, a, locations);
    }
    let Some((dest, sources)) = locations.split_last() else {
        return Err(Failure::usage("cp needs SRC and DEST"));
    };
    let outside = || Failure::usage("use ssh, scp or your shell to copy between places outside the container");
    // ssh: is host: with a staged copy (remote.rs); `shown` turns the
    // staged paths in the report back into what was given. A copy into the
    // container is staged next to it if it can be, so that the import
    // links what it stages rather than copying it once more.
    let near = file.parent().filter(|d| !d.as_os_str().is_empty()).unwrap_or(Path::new("."));
    let stage = match dest {
        Location::Container(_) => tempdir_in(near).or_else(|_| tempdir_in(&std::env::temp_dir()))?,
        _ => tempdir_in(&std::env::temp_dir())?,
    };
    let mut shown: Vec<(String, String)> = Vec::new();
    let force = a.force;
    let report = match dest {
        Location::Ssh(r) => {
            if sources.iter().any(|s| !matches!(s, Location::Container(_))) {
                return Err(outside());
            }
            // staged here as `cp` to host: writes it, every name checked;
            // one source under a name of its own, so that it can go onto
            // DEST or into it, several into a directory
            let staged = stage.path.join(if sources.len() == 1 { "one" } else { "all" });
            if sources.len() > 1 {
                std::fs::create_dir(&staged).map_err(Failure::from)?;
            }
            let mut located = sources.to_vec();
            located.push(Location::Host(staged.display().to_string()));
            let report = cp_located(c, file, a, located)?;
            let units = match sources {
                [Location::Container(p)] => vec![(staged.clone(), content::local_name(c, p)?)],
                _ => {
                    let mut names: Vec<_> = std::fs::read_dir(&staged)
                        .and_then(|d| d.map(|e| e.map(|e| e.file_name())).collect::<Result<_, _>>())
                        .map_err(Failure::from)?;
                    names.sort();
                    names.into_iter().map(|n| (staged.join(&n), Some(n.to_string_lossy().into_owned()))).collect()
                }
            };
            let targets = send_to_ssh(r, &units, sources.len() > 1, force)?;
            for ((here, _), there) in units.iter().zip(targets) {
                shown.push((here.display().to_string(), there.shown()));
            }
            report
        }
        Location::Host(_) => return Err(outside()),
        Location::Container(_) => {
            let mut located = Vec::new();
            for (i, s) in sources.iter().enumerate() {
                let Location::Ssh(r) = s else {
                    located.push(s.clone());
                    continue;
                };
                let name = r.base().ok_or_else(|| Failure::usage(format!("{}: no name to copy", r.shown())))?;
                let dir = stage.path.join(i.to_string());
                std::fs::create_dir(&dir).map_err(Failure::from)?;
                let staged = dir.join(name);
                // a folder only with -r, as on the host: without, it is IS_A_FOLDER
                if a.recursive && r.is_dir()? {
                    r.fetch_dir(&staged)?
                } else {
                    r.fetch(&staged)?
                }
                shown.push((staged.display().to_string(), r.shown()));
                located.push(Location::Host(staged.display().to_string()));
            }
            located.push(dest.clone());
            cp_located(c, file, a, located)?
        }
    };
    Ok(restaged(report, &shown))
}

/// What `cp … ssh:DEST` writes there, staged here in `units`: each a file
/// or directory here, and its name in DEST if DEST is a directory (`None`
/// for the root's content, which goes into DEST itself). As `cp` to `host:`
/// decides it: into DEST if it is a directory there, else onto DEST, which
/// takes only one source (`several`). Everything is checked before the
/// first write, with one listing there: nothing is overwritten without
/// `force` (`EXISTS`), a directory never by a file, and a file or link
/// never by a directory. Returns where each unit went.
fn send_to_ssh(
    r: &crate::remote::Remote,
    units: &[(std::path::PathBuf, Option<String>)],
    several: bool,
    force: bool,
) -> Result<Vec<crate::remote::Remote>, Failure> {
    use crate::remote::Kind;
    // the paths each unit writes there, directories first, from `top`
    let plan = |top: &crate::remote::Remote, here: &Path| -> Result<Vec<(String, bool)>, Failure> {
        let mut dirs = Vec::new();
        let mut files = Vec::new();
        let mut walk = vec![(here.to_path_buf(), top.path.clone())];
        while let Some((local, there)) = walk.pop() {
            if !local.is_dir() {
                files.push((there, false));
                continue;
            }
            dirs.push((there.clone(), true));
            let mut names: Vec<_> = std::fs::read_dir(&local)
                .and_then(|d| d.map(|e| e.map(|e| e.file_name())).collect::<Result<_, _>>())
                .map_err(Failure::from)?;
            names.sort();
            for name in names.into_iter().rev() {
                let child = top.at(there.clone()).join(&name.to_string_lossy());
                walk.push((local.join(&name), child.path));
            }
        }
        dirs.extend(files);
        Ok(dirs)
    };
    // a trailing `/` names a directory, which must exist
    if r.path.len() > 1 && r.path.ends_with('/') {
        let bare = r.path.trim_end_matches('/').to_string();
        let (is_dir, kinds) = r.probe(&[], std::slice::from_ref(&bare))?;
        if !is_dir {
            return Err(match kinds.first() {
                Some(Kind::Nothing) | None => Failure::new(Code::NotFound, format!("{}: no such directory", r.shown())),
                Some(_) => Failure::new(Code::NotAFolder, format!("{}: is not a directory", r.shown())),
            });
        }
    }
    let into: Vec<crate::remote::Remote> =
        units.iter().map(|(_, name)| name.as_ref().map_or_else(|| r.clone(), |n| r.join(n))).collect();
    let mut into_paths = Vec::new();
    for ((here, _), top) in units.iter().zip(&into) {
        into_paths.extend(plan(top, here)?);
    }
    let onto_paths = match units {
        [(here, _)] => plan(r, here)?,
        _ => Vec::new(),
    };
    let names = |paths: &[(String, bool)]| paths.iter().map(|(p, _)| p.clone()).collect::<Vec<_>>();
    let (is_dir, kinds) = r.probe(&names(&into_paths), &names(&onto_paths))?;
    if !is_dir && several {
        return Err(Failure::new(
            Code::NotAFolder,
            format!("{}: is not a directory; several SRCs need one", r.shown()),
        ));
    }
    let (targets, planned) = if is_dir { (into, into_paths) } else { (vec![r.clone()], onto_paths) };
    for ((path, dir), kind) in planned.iter().zip(&kinds) {
        let exists = match kind {
            Kind::Nothing => false,
            Kind::Dir => !dir,
            Kind::Link | Kind::Other => !(force && !dir),
        };
        if exists {
            return Err(Failure::new(ErrorCode::Exists, format!("{}: exists", r.at(path.clone()).shown())));
        }
    }
    for ((here, _), there) in units.iter().zip(&targets) {
        if here.is_dir() { there.send_dir(here, force)? } else { there.send(here, force)? }
    }
    Ok(targets)
}

/// A temporary directory, removed again when dropped.
struct Staging {
    path: std::path::PathBuf,
}

impl Drop for Staging {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

/// A new private directory in `dir` for staged copies.
fn tempdir_in(dir: &Path) -> Result<Staging, Failure> {
    let mut random = [0u8; 8];
    getrandom::fill(&mut random).map_err(|e| Failure::new(ErrorCode::Io, e.to_string()))?;
    let name: String = random.iter().map(|b| format!("{b:02x}")).collect();
    let path = dir.join(format!(".amqhora-ssh-{name}"));
    let mut builder = std::fs::DirBuilder::new();
    // only this user reads what is staged
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(&path).map_err(Failure::from)?;
    Ok(Staging { path })
}

/// The report with each staged path replaced by what it stands for: a
/// string of the JSON document that is a staged path, or starts with one
/// and `/`; in the text, every occurrence.
fn restaged(report: Report, shown: &[(String, String)]) -> Report {
    let Report::Done { mut text, mut json } = report else { return report };
    fn swap(v: &mut serde_json::Value, shown: &[(String, String)]) {
        match v {
            serde_json::Value::String(s) => {
                for (staged, original) in shown {
                    for from in [format!("host:{staged}"), staged.clone()] {
                        if let Some(rest) = s.strip_prefix(from.as_str())
                            && (rest.is_empty() || rest.starts_with('/'))
                        {
                            *s = format!("{original}{rest}");
                            return;
                        }
                    }
                }
            }
            serde_json::Value::Array(a) => a.iter_mut().for_each(|v| swap(v, shown)),
            serde_json::Value::Object(o) => o.values_mut().for_each(|v| swap(v, shown)),
            _ => {}
        }
    }
    swap(&mut json, shown);
    // the longest first: one staged path may start another
    let mut by_length: Vec<&(String, String)> = shown.iter().collect();
    by_length.sort_by_key(|(staged, _)| std::cmp::Reverse(staged.len()));
    for (staged, original) in by_length {
        for from in [format!("host:{staged}"), staged.clone()] {
            text = text.replace(&from, original);
        }
    }
    Report::Done { text, json }
}

/// `cp` between the container and `host:`.
fn cp_located(c: &Container, file: &Path, a: CpArgs, locations: Vec<paths::Location>) -> Result<Report, Failure> {
    use paths::Location;
    let Some((dest, sources)) = locations.split_last() else {
        return Err(Failure::usage("cp needs SRC and DEST"));
    };
    let hosts: Vec<&str> = sources
        .iter()
        .filter_map(|s| match s {
            Location::Host(p) => Some(p.as_str()),
            Location::Container(_) | Location::Ssh(_) => None,
        })
        .collect();
    if !hosts.is_empty() && hosts.len() != sources.len() {
        return Err(Failure::usage("the sources of one cp must all be in the container or all on host:"));
    }
    let from_host = !hosts.is_empty();
    match (from_host, dest) {
        (true, Location::Host(_) | Location::Ssh(_)) => {
            Err(Failure::usage("use your shell to copy between host paths"))
        }
        (true, Location::Container(dest)) => {
            if a.force {
                return Err(Failure::usage("-f/--force applies only when copying to host:"));
            }
            content::put(c, file, &a, &hosts, dest)
        }
        (false, dest) => {
            if a.media_type.is_some() || a.parents {
                return Err(Failure::usage("--type and -p apply only when copying from host:"));
            }
            if a.seal || a.seal_content {
                return Err(Failure::usage(
                    "--seal and --seal-content apply only when copying from host:; use amqhora seal PATH",
                ));
            }
            let sources: Vec<&str> = sources
                .iter()
                .filter_map(|s| match s {
                    Location::Container(p) | Location::Host(p) => Some(p.as_str()),
                    Location::Ssh(_) => None,
                })
                .collect();
            match dest {
                Location::Host(local) => {
                    if a.message.is_some() || a.author.is_some() || a.allow_plain {
                        return Err(Failure::usage(
                            "-m, --author and --allow-plain apply only when copying into the container",
                        ));
                    }
                    content::get(c, file, &a, &sources, local)
                }
                Location::Container(dest) => {
                    if a.force {
                        return Err(Failure::usage("-f/--force applies only when copying to host:"));
                    }
                    copy(c, &a, &sources, dest)
                }
                Location::Ssh(_) => Err(Failure::usage("cp over ssh: is staged in cp")),
            }
        }
    }
}

/// What `cp` within the container reports.
#[derive(Serialize)]
struct CopyReport {
    files: Vec<Copied>,
}

/// What `cp` within the container did with one source.
#[derive(Serialize)]
struct Copied {
    source: String,
    path: String,
    id: String,
    #[serde(flatten)]
    action: CopyAction,
}

/// A copy, a new version of the file that was there, or nothing: a file
/// without content onto a file without content.
#[derive(Serialize)]
#[serde(tag = "action", rename_all = "lowercase")]
enum CopyAction {
    Copied,
    Updated { version: String, size: u64, media_type: String, same_content: bool, sealed: bool },
    Unchanged,
}

impl Copied {
    /// The line text mode prints: a plain copy says nothing.
    fn text(&self) -> Option<String> {
        match &self.action {
            CopyAction::Copied => None,
            CopyAction::Updated { version, size, same_content, .. } => {
                let same = if *same_content { " (same content as before)" } else { "" };
                Some(format!("updated {}: version {version}, {size} bytes{same}\n", self.path))
            }
            CopyAction::Unchanged => Some(format!("unchanged {}: neither file has content\n", self.path)),
        }
    }
}

/// `cp` within the container: the library's copy. Before the first write,
/// every source that replaces a file gets its sealing decided, so that a
/// new version over sealed content without the key fails with `LOCKED`
/// before anything is copied.
fn copy(c: &Container, a: &CpArgs, sources: &[&str], dest: &str) -> Result<Report, Failure> {
    for src_path in sources {
        let src = paths::lookup(c, src_path)?;
        let (folder, name) = if sources.len() > 1 { (paths::folder(c, dest)?, None) } else { destination(c, dest)? };
        let Some(target) = name.as_ref().or(src.name.as_ref()) else { continue };
        let target_path = shown_dest(c, folder.id, Some(target))?;
        if let Some(existing) = paths::find(c, &target_path)?
            && existing.is_file()
            && src.is_file()
            && existing.id != src.id
        {
            let version = |n: &Node, path: &str| match n.head {
                Some(h) => c.version(h).map(Some).map_err(|e| Failure::from(e).at(path)),
                None => Ok(None),
            };
            let (from, previous) = (version(&src, src_path)?, version(&existing, &target_path)?);
            if from.is_some() || previous.is_some() {
                seal_version(c, a, previous.as_ref(), from.as_ref(), &target_path)?;
            }
        }
    }
    let mut files = Vec::new();
    for src_path in sources {
        let src = paths::lookup(c, src_path)?;
        if !src.is_file() && !a.recursive {
            return Err(Failure::new(ErrorCode::IsAFolder, "is a folder; use -r").at(src_path));
        }
        let source = paths::path_of(c, src.id)?;
        let (folder, name) = if sources.len() > 1 { (paths::folder(c, dest)?, None) } else { destination(c, dest)? };
        // the copy would take the source's own place: say so rather than NAME_TAKEN
        let target = name.as_ref().or(src.name.as_ref());
        if src.parent == Some(folder.id) && target.is_some() && target == src.name.as_ref() {
            return Err(Failure::new(
                ErrorCode::SameFile,
                format!("{source} and {} are the same; nothing copied", shown_dest(c, folder.id, target)?),
            ));
        }
        // a file of that name is there already: replacing it writes a new version
        let target_path = shown_dest(c, folder.id, target)?;
        if target.is_some()
            && let Some(existing) = paths::find(c, &target_path)?
        {
            if !(existing.is_file() && src.is_file()) {
                // a folder cannot go onto a file; anything else takes a
                // name in the folder that another node has
                let code = if existing.is_file() { Code::NotAFolder } else { Code::NameTaken };
                let what = if existing.is_file() { "a file" } else { "a folder" };
                return Err(Failure::new(code, format!("{target_path} is {what}; cannot copy {source} onto it")));
            }
            files.push(replace(c, a, &src, &source, &existing, &target_path)?);
            continue;
        }
        let reason = "the copy has sealed names, or goes among them, which needs the key";
        let id = crate::unlock::retry(c, reason, || match &name {
            None => c.copy(src.id, folder.id),
            Some(name) => c.copy_as(src.id, folder.id, name),
        })
        .map_err(|f| f.at(dest))?;
        let path = paths::path_of(c, id)?;
        files.push(Copied { source, path, id: id.to_string(), action: CopyAction::Copied });
    }
    let text: String = files.iter().filter_map(Copied::text).collect();
    Report::new(text, &CopyReport { files })
}

/// `cp` of a file onto an existing file: the source's current content,
/// streamed, becomes a new version of the target, with the source's media
/// type. The target keeps its ID and history. A source without content
/// gives the target an empty version with the target's media type; if the
/// target has no content either, nothing changes.
fn replace(c: &Container, a: &CpArgs, src: &Node, source: &str, target: &Node, path: &str) -> Result<Copied, Failure> {
    let from = match src.head {
        Some(h) => Some(c.version(h).map_err(|e| Failure::from(e).at(source))?),
        None => None,
    };
    let previous = match target.head {
        Some(h) => Some(c.version(h).map_err(|e| Failure::from(e).at(path))?),
        None => None,
    };
    let copied =
        |action| Copied { source: source.to_string(), path: path.to_string(), id: target.id.to_string(), action };
    let media_type = match (&from, &previous) {
        (Some(f), _) => f.media_type.clone(),
        (None, Some(p)) => p.media_type.clone(),
        (None, None) => return Ok(copied(CopyAction::Unchanged)),
    };
    let sealing = seal_version(c, a, previous.as_ref(), from.as_ref(), path)?;
    let options = version_options(a, sealing);
    // without a head the reader is empty
    let reader = c.open_reader(src.id, amqhora::ReadOptions::new()).map_err(|e| Failure::from(e).at(source))?;
    let version = c
        .write(target.id, Content::stream(reader), options.media_type(&media_type))
        .map_err(|e| Failure::from(e).at(path))?;
    let v = c.version(version)?;
    let same_content = previous.as_ref().is_some_and(|p| p.hash == v.hash);
    Ok(copied(CopyAction::Updated {
        version: v.label,
        size: v.size,
        media_type: v.media_type,
        same_content,
        sealed: v.sealed,
    }))
}

/// How `cp` seals a new version: [`sealing`] with `--seal` or
/// `--seal-content` and `--allow-plain`.
pub fn seal_version(
    c: &Container,
    a: &CpArgs,
    previous: Option<&Version>,
    from: Option<&Version>,
    path: &str,
) -> Result<amqhora::Sealing, Failure> {
    sealing(c, a.seal || a.seal_content, a.allow_plain, previous, from, path)
}

/// How a new version is sealed (SPECIFICATION 2.11; sealing is sticky):
/// with `seal` always, which needs the key; with `allow_plain` never; else
/// if the content it copies (`from`) is sealed, and otherwise like the
/// version it follows (`previous`). Reading sealed content (`from`) and
/// sealing need the key: unlocked here as [`crate::unlock::need`] does, so
/// that a sealed current version without a way to unlock fails with
/// `LOCKED` before anything is read. `path` names the file in messages.
pub fn sealing(
    c: &Container,
    seal: bool,
    allow_plain: bool,
    previous: Option<&Version>,
    from: Option<&Version>,
    path: &str,
) -> Result<amqhora::Sealing, Failure> {
    use amqhora::Sealing;
    let need = |reason| crate::unlock::need(c, reason).map_err(|f| f.at(path));
    if from.is_some_and(|v| v.sealed) {
        need("the content to copy is sealed, which needs the key")?;
    }
    if seal {
        need("sealing needs the key")?;
        return Ok(Sealing::Sealed);
    }
    if allow_plain {
        return Ok(Sealing::Plain);
    }
    if from.is_some_and(|v| v.sealed) {
        return Ok(Sealing::Sealed);
    }
    if previous.is_some_and(|v| v.sealed) {
        need(SEALED_CURRENT)?;
    }
    Ok(Sealing::LikeCurrent)
}

/// Why a new version of sealed content needs the key.
pub const SEALED_CURRENT: &str = "the current version is sealed, and so is a new one, which needs the key \
                                  (--allow-plain writes it plain)";

pub fn mv(c: &Container, file: &Path, a: MvArgs) -> Result<Report, Failure> {
    use paths::Location;
    let (from, to) = (paths::locate(&a.src)?, paths::locate(&a.dest)?);
    match (&from, &to) {
        (Location::Container(_), Location::Container(_)) => {}
        (Location::Container(_), _) | (_, Location::Container(_)) => return mv_across(c, file, &a, from, to),
        _ => return Err(Failure::usage("mv moves into or out of the container; use your shell between other places")),
    }
    let src = paths::lookup(c, &a.src)?;
    let source = paths::path_of(c, src.id)?;
    let (folder, name) = destination(c, &a.dest)?;
    crate::unlock::retry(c, paths::SEALED_IN_FOLDER, || match &name {
        None => c.move_node(src.id, folder.id),
        // a new name, in the same folder or another, is one change
        Some(name) => c.move_as(src.id, folder.id, name),
    })
    .map_err(|f| f.at(&a.dest))?;
    moved(c, source, src.id)
}

/// What `mv` between the container and elsewhere reports.
#[derive(Serialize)]
struct MovedAcross {
    copied: serde_json::Value,
    removed: String,
    /// Whether the source folder is still there: it holds what `cp` does
    /// not copy (links, special files).
    kept: bool,
}

/// `mv` into or out of the container: `cp` (with `-r` for a folder), then,
/// once the copy is complete, the source goes: from the container to the
/// trash, as `rm` does; on the host or over ssh for good, as `mv` does.
/// Of a folder on the host or over ssh only what was copied goes: the files
/// the copy reports, then the folders that are empty now. Links and special
/// files, which `cp` skips, stay, and so do the folders that hold them.
fn mv_across(
    c: &Container,
    file: &Path,
    a: &MvArgs,
    from: paths::Location,
    to: paths::Location,
) -> Result<Report, Failure> {
    use paths::Location;
    let node = match &from {
        Location::Container(p) => Some(paths::lookup(c, p)?),
        _ => None,
    };
    let recursive = match (&from, &node) {
        (_, Some(n)) => !n.is_file(),
        (Location::Host(p), _) => {
            if p == "-" {
                return Err(Failure::usage("mv cannot move stdin; use cp host:-"));
            }
            Path::new(p).is_dir()
        }
        (Location::Ssh(r), _) => r.is_dir()?,
        (Location::Container(_), None) => false,
    };
    if matches!(to, Location::Host(ref p) if p == "-") {
        return Err(Failure::usage("mv cannot move to stdout; use cp"));
    }
    let args = CpArgs {
        args: vec![a.src.clone(), a.dest.clone()],
        recursive,
        force: false,
        message: None,
        author: None,
        media_type: None,
        parents: false,
        seal: false,
        seal_content: false,
        allow_plain: false,
    };
    let (text, copied) = match cp(c, file, args, vec![from.clone(), to])? {
        Report::Done { text, json } => (text, json),
        // a copy that did not go through whole leaves the source
        other => return Ok(other),
    };
    let kept = match (&from, node) {
        (_, Some(n)) => {
            trashed(c, &n, &a.src)?;
            false
        }
        (Location::Host(p), _) if recursive => remove_copied(Path::new(p), &copied_files(&copied, p))?,
        (Location::Host(p), _) => {
            std::fs::remove_file(p).map_err(Failure::from)?;
            false
        }
        (Location::Ssh(r), _) if recursive => r.remove_copied(&copied_files(&copied, &r.shown()))?,
        (Location::Ssh(r), _) => {
            r.remove()?;
            false
        }
        (Location::Container(_), None) => unreachable!("a container source is looked up"),
    };
    let removed = match (&from, kept) {
        (Location::Container(_), _) => format!("{}: moved to the trash\n", a.src),
        (_, false) => format!("{}: removed\n", a.src),
        (_, true) => format!(
            "{}: removed what was copied; kept the folder, which still holds what cp does not copy (links, special \
             files)\n",
            a.src
        ),
    };
    Report::new(format!("{text}{removed}"), &MovedAcross { copied, removed: a.src.clone(), kept })
}

/// The files a copy from the folder `top` (as given) reports, relative to
/// it.
fn copied_files(report: &serde_json::Value, top: &str) -> Vec<String> {
    let top = top.trim_end_matches('/');
    let files = report["files"].as_array().map(Vec::as_slice).unwrap_or_default();
    files
        .iter()
        .filter_map(|f| f["local"].as_str()?.strip_prefix(top)?.strip_prefix('/'))
        .map(|rel| rel.trim_start_matches('/').to_string())
        .filter(|rel| !rel.is_empty())
        .collect()
}

/// Deletes what a copy took from the local directory `dir`: the `files`
/// (relative to it), then every directory in it that is empty now, and
/// `dir` itself if it is empty too. Returns whether `dir` is kept.
fn remove_copied(dir: &Path, files: &[String]) -> Result<bool, Failure> {
    for f in files {
        match std::fs::remove_file(dir.join(f)) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(Failure::from(e).local(&dir.join(f))),
            _ => {}
        }
    }
    remove_empty_dirs(dir);
    Ok(std::fs::symlink_metadata(dir).is_ok())
}

/// Removes the directories under `dir` that are empty, deepest first, then
/// `dir` if it is empty. Links are not followed; a directory that still
/// holds something stays.
fn remove_empty_dirs(dir: &Path) {
    if let Ok(entries) = std::fs::read_dir(dir) {
        for entry in entries.flatten() {
            if entry.file_type().is_ok_and(|t| t.is_dir()) {
                remove_empty_dirs(&entry.path());
            }
        }
    }
    // fails for a directory that is not empty: it stays
    let _ = std::fs::remove_dir(dir);
}

/// What `rmdir` and `rm` report; `missing` only for `rm`.
#[derive(Serialize)]
struct TrashedReport {
    trashed: Vec<NodeReport>,
    #[serde(skip_serializing_if = "Option::is_none")]
    missing: Option<Vec<String>>,
}

fn trashed(c: &Container, n: &Node, path: &str) -> Result<NodeReport, Failure> {
    let shown = paths::path_of(c, n.id)?;
    c.trash().delete(n.id).map_err(|e| Failure::from(e).at(path))?;
    Ok(NodeReport { path: shown, id: n.id.to_string() })
}

pub fn rmdir(c: &Container, a: RmdirArgs) -> Result<Report, Failure> {
    let mut done = Vec::new();
    for path in &a.paths {
        let n = paths::folder(c, path)?;
        if n.is_root() {
            return Err(Failure::new(Code::IsRoot, "the root cannot be deleted").at(path));
        }
        if !c.children(n.id)?.is_empty() {
            return Err(Failure::new(ErrorCode::NotEmpty, "the folder is not empty").at(path));
        }
        done.push(trashed(c, &n, path)?);
    }
    Report::new("", &TrashedReport { trashed: done, missing: None })
}

#[derive(Serialize)]
struct VersionTrashedReport {
    path: String,
    version: String,
    id: String,
}

pub fn rm(c: &Container, a: RmArgs) -> Result<Report, Failure> {
    if let Some(version) = &a.version {
        let [path] = a.paths.as_slice() else {
            return Err(Failure::usage("rm --version takes one file"));
        };
        let n = paths::lookup(c, path)?;
        let v = crate::history::named(c, &n, path, version)?;
        c.trash().delete_version(n.id, v.id).map_err(|e| Failure::from(e).at(path))?;
        let shown = paths::path_of(c, n.id)?;
        let text = format!("{shown}: version {} is in the trash\n", v.label);
        return Report::new(text, &VersionTrashedReport { path: shown, version: v.label, id: v.id.to_string() });
    }
    let (mut done, mut missing) = (Vec::new(), Vec::new());
    for path in &a.paths {
        let n = match paths::find(c, path)? {
            Some(n) => n,
            None if a.force => {
                missing.push(crate::output::shown(path));
                continue;
            }
            None => paths::lookup(c, path)?, // the library's NOT_FOUND
        };
        if !n.is_file() && !a.recursive {
            return Err(Failure::new(ErrorCode::IsAFolder, "is a folder; use -r").at(path));
        }
        done.push(trashed(c, &n, path)?);
    }
    Report::new("", &TrashedReport { trashed: done, missing: Some(missing) })
}
