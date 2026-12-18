//! The versions of a file: `log`, `show`, `diff`, `revert`, `checkout`,
//! and `keep`, how many of them files keep.
//!
//! A version is named by its label (`1.1.2`) or its ID. Labels are unique
//! within a file (SPECIFICATION 2.3), so a label names one version; an ID
//! must be one of the file's versions.

use std::collections::BTreeMap;
use std::io::{self, Write};

use amqhora::{Container, Id, Node, ReadOptions, Version, VersionOptions};
use serde::Serialize;

use crate::args::{CheckoutArgs, DiffArgs, KeepArgs, LogArgs, RevertArgs, ShowArgs};
use crate::output::{ErrorCode, Failure, Report, iso};
use crate::paths;

/// The most a version may hold for `diff`: both are read whole.
const MAX_DIFF: u64 = 16 << 20;

#[derive(Serialize)]
struct VersionReport {
    id: String,
    label: String,
    parent: Option<String>,
    size: u64,
    media_type: String,
    author: Option<String>,
    comment: Option<String>,
    created_at: String,
    hash: String,
    sealed: bool,
    in_trash: bool,
    current: bool,
}

impl VersionReport {
    fn of(v: &Version, head: Option<Id>) -> VersionReport {
        VersionReport {
            id: v.id.to_string(),
            label: v.label.clone(),
            parent: v.parent.map(|p| p.to_string()),
            size: v.size,
            media_type: v.media_type.clone(),
            author: v.created_by.clone(),
            comment: v.comment.clone(),
            created_at: iso(v.created_at),
            hash: v.hash.hex(),
            sealed: v.sealed,
            in_trash: v.is_deleted(),
            current: head == Some(v.id),
        }
    }
}

#[derive(Serialize)]
struct LogReport {
    path: String,
    /// The file itself is in the trash (named by its ID)
    in_trash: bool,
    head: Option<String>,
    versions: Vec<VersionReport>,
}

/// The file at `path`, with its name if it is sealed and can be unlocked.
fn file(c: &Container, path: &str) -> Result<Node, Failure> {
    let n = paths::reveal(c, paths::lookup(c, path)?, false)?;
    is_file(n, path)
}

/// The file that `item` names for reading its history: its path, or its
/// ID, which also names a file in the trash (as `trash list` shows it).
/// A path with a leading `/` is always a path.
fn file_or_trashed(c: &Container, item: &str) -> Result<Node, Failure> {
    let Ok(id) = item.parse::<Id>() else { return file(c, item) };
    let n = c.node(id).map_err(|e| Failure::from(e).at(item))?;
    is_file(paths::reveal(c, n, false)?, item)
}

fn is_file(n: Node, path: &str) -> Result<Node, Failure> {
    if !n.is_file() {
        return Err(Failure::new(amqhora::Code::NotAFile, "not a file").at(path));
    }
    Ok(n)
}

/// The versions of `n`, oldest first, with comments and authors if sealed
/// ones can be unlocked.
fn versions(c: &Container, n: &Node, path: &str) -> Result<Vec<Version>, Failure> {
    let vs = c.versions(n.id).map_err(|e| Failure::from(e).at(path))?;
    if vs.iter().any(|v| v.sealed) && !c.encryption().is_unlocked() && crate::unlock::want(c)? {
        return c.versions(n.id).map_err(|e| Failure::from(e).at(path));
    }
    Ok(vs)
}

/// The version of `n` that `name` names: a label, or the ID of one of its
/// versions.
pub(crate) fn named(c: &Container, n: &Node, path: &str, name: &str) -> Result<Version, Failure> {
    let vs = versions(c, n, path)?;
    if let Some(v) = vs.iter().find(|v| v.label == name) {
        return Ok(v.clone());
    }
    if let Ok(id) = name.parse::<Id>()
        && let Some(v) = vs.iter().find(|v| v.id == id)
    {
        return Ok(v.clone());
    }
    Err(Failure::new(amqhora::Code::NotFound, format!("no version {name}")).at(path))
}

pub fn log(c: &Container, a: LogArgs) -> Result<Report, Failure> {
    let n = file_or_trashed(c, &a.path)?;
    let path = paths::path_of(c, n.id)?;
    let all = versions(c, &n, &a.path)?;
    let shown: Vec<&Version> = all.iter().filter(|v| a.all || !v.is_deleted()).collect();
    // a version's children, oldest first: the first goes on at its depth,
    // the others are branches, one step in
    let mut children: BTreeMap<Option<Id>, Vec<&Version>> = BTreeMap::new();
    let known: std::collections::HashSet<Id> = shown.iter().map(|v| v.id).collect();
    for v in &shown {
        // a parent that is hidden (in the trash) or pruned: a root here
        let parent = v.parent.filter(|p| known.contains(p));
        children.entry(parent).or_default().push(v);
    }
    let mut lines = Vec::new();
    let mut stack: Vec<(&Version, usize)> =
        children.get(&None).map(|r| r.iter().rev().map(|v| (*v, 0)).collect()).unwrap_or_default();
    let width = shown.iter().map(|v| v.label.len()).max().unwrap_or(0);
    while let Some((v, depth)) = stack.pop() {
        let mark = if n.head == Some(v.id) { "*" } else { " " };
        let mut line = format!("{mark} {:indent$}{:<width$}", "", v.label, indent = depth * 2, width = width);
        line.push_str(&format!("  {}  {:>8}", iso(v.created_at), v.size));
        if let Some(author) = &v.created_by {
            line.push_str(&format!("  {author}"));
        }
        if let Some(comment) = &v.comment {
            line.push_str(&format!("  \"{comment}\""));
        }
        if v.is_deleted() {
            line.push_str("  (in trash)");
        }
        lines.push(line);
        if let Some(kids) = children.get(&Some(v.id)) {
            // pushed in reverse, so the first child comes out first; the
            // first child goes on at this depth after its siblings' branches
            for (i, k) in kids.iter().enumerate().rev() {
                stack.push((k, if i == 0 { depth } else { depth + 1 }));
            }
        }
    }
    let report = LogReport {
        path,
        in_trash: n.deleted_at.is_some(),
        head: n.head.map(|h| h.to_string()),
        versions: shown.iter().map(|v| VersionReport::of(v, n.head)).collect(),
    };
    let mut text = lines.join("\n");
    text.push('\n');
    Report::new(text, &report)
}

pub fn show(c: &Container, a: ShowArgs) -> Result<Report, Failure> {
    let n = file_or_trashed(c, &a.path)?;
    let v = named(c, &n, &a.path, &a.version)?;
    if a.content {
        if v.sealed {
            crate::unlock::need(c, "the content is sealed, which needs the key").map_err(|f| f.at(&a.path))?;
        }
        let mut r = c.open_reader(n.id, ReadOptions::new().version(v.id)).map_err(|e| Failure::from(e).at(&a.path))?;
        let mut out = io::stdout().lock();
        return match io::copy(&mut r, &mut out).and_then(|_| out.flush()) {
            Ok(()) => Ok(Report::Streamed),
            Err(e) if amqhora::Error::from_io(&e).is_some() => Err(Failure::from(e).at(&a.path)),
            Err(e) if e.kind() == io::ErrorKind::BrokenPipe => Ok(Report::Streamed),
            Err(e) => Err(Failure::from(e)),
        };
    }
    let report = VersionReport::of(&v, n.head);
    let mut text = String::new();
    let mut line = |k: &str, val: &str| text.push_str(&format!("{:<16}{val}\n", format!("{k}:")));
    line("version", &v.label);
    line("id", &report.id);
    if let Some(p) = &report.parent {
        line("parent", p);
    }
    line("current", if report.current { "yes" } else { "no" });
    line("size", &v.size.to_string());
    line("media type", &v.media_type);
    line("sealed", if v.sealed { "yes" } else { "no" });
    if let Some(author) = &v.created_by {
        line("author", author);
    }
    if let Some(comment) = &v.comment {
        line("comment", comment);
    }
    line("written", &report.created_at);
    line("hash", &report.hash);
    if v.is_deleted() {
        line("in trash", "yes");
    }
    Report::new(text, &report)
}

#[derive(Serialize)]
struct DiffReport {
    path: String,
    from: String,
    to: String,
    same: bool,
    diff: String,
}

/// The content of version `v` as text: UTF-8 without NUL.
fn text_of(c: &Container, n: &Node, v: &Version, path: &str) -> Result<String, Failure> {
    let not_text =
        |why: &str| Failure::new(ErrorCode::NotText, format!("version {} is not text: {why}", v.label)).at(path);
    if v.size > MAX_DIFF {
        return Err(not_text("larger than 16 MiB"));
    }
    if v.sealed {
        crate::unlock::need(c, "the content is sealed, which needs the key").map_err(|f| f.at(path))?;
    }
    let bytes = c.read_version(n.id, v.id).map_err(|e| Failure::from(e).at(path))?;
    if bytes.contains(&0) {
        return Err(not_text("it holds NUL bytes"));
    }
    String::from_utf8(bytes).map_err(|_| not_text("it is not UTF-8"))
}

pub fn diff(c: &Container, a: DiffArgs) -> Result<Report, Failure> {
    let n = file_or_trashed(c, &a.path)?;
    let path = paths::path_of(c, n.id)?;
    let from = named(c, &n, &a.path, &a.from)?;
    let to = match &a.to {
        Some(name) => named(c, &n, &a.path, name)?,
        None => {
            let head = n.head.ok_or_else(|| Failure::new(amqhora::Code::NotFound, "no current version").at(&a.path))?;
            named(c, &n, &a.path, &head.to_string())?
        }
    };
    let (old, new) = (text_of(c, &n, &from, &a.path)?, text_of(c, &n, &to, &a.path)?);
    let same = old == new;
    let diff = if same {
        String::new()
    } else {
        similar::TextDiff::from_lines(&old, &new)
            .unified_diff()
            .context_radius(3)
            .header(&format!("{path} {}", from.label), &format!("{path} {}", to.label))
            .to_string()
    };
    let report = DiffReport { path, from: from.label, to: to.label, same, diff: diff.clone() };
    Report::new(diff, &report)
}

#[derive(Serialize)]
struct ChangedReport {
    path: String,
    from: String,
    id: String,
    label: String,
    changed: bool,
}

pub fn checkout(c: &Container, a: CheckoutArgs) -> Result<Report, Failure> {
    let n = file(c, &a.path)?;
    let path = paths::path_of(c, n.id)?;
    let v = named(c, &n, &a.path, &a.version)?;
    let changed = n.head != Some(v.id);
    c.set_head(n.id, v.id).map_err(|e| Failure::from(e).at(&a.path))?;
    let text = if changed {
        format!("{path}: version {} is the current one\n", v.label)
    } else {
        format!("{path}: version {} is the current one already\n", v.label)
    };
    let report = ChangedReport { path, from: v.label.clone(), id: v.id.to_string(), label: v.label, changed };
    Report::new(text, &report)
}

#[derive(Serialize)]
struct RevertReport {
    path: String,
    from: String,
    id: String,
    label: String,
    changed: bool,
    /// Whether the new version is sealed.
    sealed: bool,
}

/// `revert`: the library's revert, sealed as `cp` seals
/// ([`crate::commands::sealing`]): like the current version, and sealed if
/// the old one is, unless `--seal` or `--allow-plain` says otherwise.
pub fn revert(c: &Container, a: RevertArgs) -> Result<Report, Failure> {
    let n = file(c, &a.path)?;
    let path = paths::path_of(c, n.id)?;
    let v = named(c, &n, &a.path, &a.version)?;
    let current = n.head.map(|h| c.version(h)).transpose()?;
    if let Some(cur) = &current {
        // the content, media type and sealing the file has already: a new
        // version would change nothing, and on a file that keeps few
        // copies it would push a real one out of the history for good
        let sealed = a.seal || (!a.allow_plain && (v.sealed || cur.sealed));
        if v.hash == cur.hash && v.media_type == cur.media_type && sealed == cur.sealed {
            let text = format!("{path}: version {} already has the content of version {}\n", cur.label, v.label);
            let report = RevertReport {
                path,
                from: v.label,
                id: cur.id.to_string(),
                label: cur.label.clone(),
                changed: false,
                sealed: cur.sealed,
            };
            return Report::new(text, &report);
        }
        // emptying a file is rarely what reverting means: an empty first
        // version is often only how a client created the file
        if v.size == 0 && cur.size > 0 && !a.allow_empty {
            return Err(Failure::new(
                ErrorCode::InvalidArgument,
                format!(
                    "version {} is empty and the current version {} has {} bytes; --allow-empty empties the file",
                    v.label, cur.label, cur.size
                ),
            )
            .at(&a.path));
        }
    }
    let sealing = crate::commands::sealing(c, a.seal, a.allow_plain, current.as_ref(), Some(&v), &a.path)?;
    let mut options = VersionOptions::new().sealing(sealing);
    if let Some(m) = &a.message {
        options = options.comment(m);
    }
    if let Some(author) = &a.author {
        options = options.author(author);
    }
    let id = c.revert(n.id, v.id, options).map_err(|e| Failure::from(e).at(&a.path))?;
    let new = c.version(id)?;
    let text = format!("{path}: version {} has the content of version {}\n", new.label, v.label);
    let report =
        RevertReport { path, from: v.label, id: id.to_string(), label: new.label, changed: true, sealed: new.sealed };
    Report::new(text, &report)
}

#[derive(Serialize)]
struct KeepFile {
    path: String,
    keep_copies: Option<u64>,
    /// Whether `keep` changed it; not in what it shows.
    #[serde(skip_serializing_if = "Option::is_none")]
    changed: Option<bool>,
}

#[derive(Serialize)]
struct KeepReport {
    path: String,
    /// The value set; missing when `keep` only shows.
    #[serde(skip_serializing_if = "Option::is_none")]
    keep_copies: Option<Option<u64>>,
    /// How many files changed, and how many versions were deleted for good.
    #[serde(skip_serializing_if = "Option::is_none")]
    changed: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pruned: Option<usize>,
    files: Vec<KeepFile>,
}

/// The value as `keep` prints it.
fn copies(k: Option<u64>) -> String {
    k.map_or("all".to_string(), |k| k.to_string())
}

/// The files at and below `n`, outside the trash, by path. The walk keeps
/// a set of the folders seen: a container may come from anyone.
fn files_below(c: &Container, n: Node) -> Result<Vec<(String, Node)>, Failure> {
    let mut files = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut stack = vec![n];
    while let Some(n) = stack.pop() {
        if n.is_file() {
            files.push((paths::path_of(c, n.id)?, n));
        } else if seen.insert(n.id) {
            for child in c.children(n.id)? {
                stack.push(paths::reveal(c, child, false)?);
            }
        }
    }
    files.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
    Ok(files)
}

pub fn keep(c: &Container, a: KeepArgs) -> Result<Report, Failure> {
    let n = paths::reveal(c, paths::lookup(c, &a.path)?, false)?;
    let path = paths::path_of(c, n.id)?;
    let files = files_below(c, n)?;
    let Some(crate::args::KeepCopies(value)) = a.copies else {
        let text: String = files.iter().map(|(p, f)| format!("{:>4}  {p}\n", copies(f.keep_copies))).collect();
        let files =
            files.into_iter().map(|(path, f)| KeepFile { path, keep_copies: f.keep_copies, changed: None }).collect();
        return Report::new(text, &KeepReport { path, keep_copies: None, changed: None, pruned: None, files });
    };
    // every file is checked before the first changes, so that a refusal
    // changes nothing; the library checks each again
    if let Some((p, _)) = files.iter().find(|(_, f)| !f.is_writable) {
        return Err(Failure::new(amqhora::Code::NotWritable, "read-only file").at(p));
    }
    let (mut changed, mut pruned, mut report) = (0, 0, Vec::with_capacity(files.len()));
    for (p, f) in files {
        let differs = f.keep_copies != value;
        if differs {
            let before = c.versions(f.id).map_err(|e| Failure::from(e).at(&p))?.len();
            c.set_keep_copies(f.id, value).map_err(|e| Failure::from(e).at(&p))?;
            let after = c.versions(f.id).map_err(|e| Failure::from(e).at(&p))?.len();
            changed += 1;
            pruned += before.saturating_sub(after);
        }
        report.push(KeepFile { path: p, keep_copies: value, changed: Some(differs) });
    }
    let kept = match value {
        None => "every version".to_string(),
        Some(1) => "1 earlier version per branch".to_string(),
        Some(k) => format!("{k} earlier versions per branch"),
    };
    let gone = if pruned > 0 { format!("; {pruned} versions deleted") } else { String::new() };
    let text = format!("{path}: {changed} of {} files changed to keep {kept}{gone}\n", report.len());
    Report::new(
        text,
        &KeepReport { path, keep_copies: Some(value), changed: Some(changed), pruned: Some(pruned), files: report },
    )
}
