//! The commands on the tree: init, info, ls, tree, stat, cp, mv, mkdir,
//! rmdir and rm.

use std::path::Path;

use amqhora::{Code, Container, CreateOptions, Id, Info, Node, Version};
use serde_json::{Value, json};

use crate::args::*;
use crate::content;
use crate::output::{self, Failure, Report, iso};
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
    let c = Container::create(file, o).map_err(|e| Failure::from(e).at(&file.display().to_string()))?;
    let mut v = info_json(&c)?;
    v["file"] = json!(file.display().to_string());
    let text = format!("created {} (container {})", file.display(), c.info().container_id);
    c.close()?;
    Ok(Report::new(text, v))
}

fn info_json(c: &Container) -> Result<Value, Failure> {
    let i: &Info = c.info();
    Ok(json!({
        "container_id": i.container_id.to_string(),
        "format_version": i.format_version,
        "min_reader_version": i.min_reader_version,
        "created_at": iso(i.created_at),
        "created_by": i.created_by,
        "document_type": i.document_type,
        "chunk_size": i.chunk_size,
        "title": c.properties().get("title")?,
        "purpose": c.properties().get("purpose")?,
    }))
}

pub fn info(c: &Container) -> Result<Report, Failure> {
    let v = info_json(c)?;
    let mut text = String::new();
    for key in [
        "container_id",
        "format_version",
        "min_reader_version",
        "created_at",
        "created_by",
        "document_type",
        "chunk_size",
        "title",
        "purpose",
    ] {
        let value = match &v[key] {
            Value::Null => continue,
            Value::String(s) => s.clone(),
            other => other.to_string(),
        };
        text.push_str(&format!("{:<19}{value}\n", format!("{}:", key.replace('_', " "))));
    }
    Ok(Report::new(text, v))
}

/// One node as `ls` shows it.
struct Entry {
    node: Node,
    path: String,
    head: Option<Version>,
}

impl Entry {
    fn new(c: &Container, node: Node, path: String) -> Result<Entry, Failure> {
        let head = match node.head {
            Some(h) => Some(c.version(h).map_err(|e| Failure::from(e).at(&path))?),
            None => None,
        };
        Ok(Entry { node, path, head })
    }

    fn sealed(&self) -> bool {
        self.node.name_sealed || self.head.as_ref().is_some_and(|v| v.sealed)
    }

    fn json(&self) -> Value {
        let n = &self.node;
        json!({
            "name": n.name,
            "path": self.path,
            "id": n.id.to_string(),
            "type": n.kind.as_str(),
            "size": self.head.as_ref().map(|v| v.size),
            "version": self.head.as_ref().map(|v| v.label.clone()),
            "media_type": self.head.as_ref().map(|v| v.media_type.clone()),
            "modified": iso(n.updated_at),
            "read_only": !n.is_writable,
            "protected": !n.is_deletable,
            "sealed": self.sealed(),
            "in_trash": n.is_deleted(),
        })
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
                let p = paths::join(&path, &paths::name(&child));
                Entry::new(c, child, p)
            })
            .collect::<Result<Vec<_>, _>>()?
    };
    let text: String = entries.iter().map(|e| format!("{}\n", if a.long { e.long() } else { e.short() })).collect();
    let json = json!({"path": path, "entries": entries.iter().map(Entry::json).collect::<Vec<_>>()});
    Ok(Report::new(text, json))
}

pub fn tree(c: &Container, a: TreeArgs) -> Result<Report, Failure> {
    let n = paths::lookup(c, &a.path)?;
    let path = paths::path_of(c, n.id)?;
    let mut text = format!("{path}\n");
    let mut json = tree_json(c, &n, "", &mut text)?;
    json["path"] = json!(path);
    Ok(Report::new(text, json))
}

/// The JSON of `n` and everything in it; appends the lines below `n` to
/// `text`. The depth is at most 255 levels, as the format allows.
fn tree_json(c: &Container, n: &Node, indent: &str, text: &mut String) -> Result<Value, Failure> {
    let mut v = json!({"name": n.name, "type": n.kind.as_str(), "id": n.id.to_string()});
    if n.is_file() {
        return Ok(v);
    }
    let children = c.children(n.id)?;
    let mut list = Vec::with_capacity(children.len());
    for (i, child) in children.iter().enumerate() {
        let last = i + 1 == children.len();
        let slash = if child.is_file() { "" } else { "/" };
        text.push_str(&format!("{indent}{}{}{slash}\n", if last { "└── " } else { "├── " }, paths::name(child)));
        let deeper = format!("{indent}{}", if last { "    " } else { "│   " });
        list.push(tree_json(c, child, &deeper, text)?);
    }
    v["children"] = Value::Array(list);
    Ok(v)
}

pub fn stat(c: &Container, a: StatArgs) -> Result<Report, Failure> {
    let n = paths::lookup(c, &a.path)?;
    let path = paths::path_of(c, n.id)?;
    let head = match n.head {
        Some(h) => Some(c.version(h)?),
        None => None,
    };
    let versions = if n.is_file() { c.versions(n.id)?.len() } else { 0 };
    let properties = c.node_properties().all(n.id)?;
    let json = json!({
        "id": n.id.to_string(),
        "type": n.kind.as_str(),
        "name": n.name,
        "path": path,
        "role": c.role(n.id)?,
        "read_only": !n.is_writable,
        "protected": !n.is_deletable,
        "sealed_name": n.name_sealed,
        "in_trash": c.trash().contains(n.id)?,
        "keep_copies": n.keep_copies,
        "change_count": n.change_count,
        "created_at": iso(n.created_at),
        "updated_at": iso(n.updated_at),
        "changed_at": iso(n.changed_at),
        "versions": versions,
        "head": head.as_ref().map(|v| json!({
            "id": v.id.to_string(),
            "label": v.label,
            "size": v.size,
            "media_type": v.media_type,
            "author": v.created_by,
            "comment": v.comment,
            "created_at": iso(v.created_at),
            "sealed": v.sealed,
            "hash": v.hash.hex(),
        })),
        "properties": properties,
    });
    let mut text = String::new();
    let mut line = |k: &str, v: &str| text.push_str(&format!("{:<16}{v}\n", format!("{k}:")));
    line("path", &path);
    line("id", &n.id.to_string());
    line("type", n.kind.as_str());
    if let Ok(Some(role)) = c.role(n.id) {
        line("role", &role);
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
    for (k, v) in &properties {
        line(&format!("property {k}"), v);
    }
    Ok(Report::new(text, json))
}

pub fn mkdir(c: &Container, a: MkdirArgs) -> Result<Report, Failure> {
    let mut created = Vec::new();
    for path in &a.paths {
        if a.parents {
            created.extend(paths::ensure_folder(c, path)?.1);
            continue;
        }
        let Some((parent, name)) = paths::split(path) else {
            return Err(Failure::new(Code::IsRoot.as_str(), "the root exists").at(path));
        };
        let p = paths::folder(c, parent)?;
        let id = c.create_folder(p.id, name).map_err(|e| Failure::from(e).at(path))?;
        created.push((paths::path_of(c, id)?, id));
    }
    let list: Vec<Value> = created.iter().map(|(p, id)| json!({"path": p, "id": id.to_string()})).collect();
    Ok(Report::new("", json!({"created": list})))
}

/// Where `cp` and `mv` put SRC: into DEST under SRC's name if DEST is an
/// existing folder, otherwise into DEST's parent under DEST's name.
fn destination(c: &Container, dest: &str) -> Result<(Node, Option<String>), Failure> {
    if let Some(n) = paths::find(c, dest)?
        && !n.is_file()
    {
        return Ok((n, None));
    }
    let Some((parent, name)) = paths::split(dest) else { unreachable!("the root is a folder") };
    Ok((paths::folder(c, parent)?, Some(name.to_string())))
}

/// Where a copy named `name` in `folder` would be, as a path.
fn shown_dest(c: &Container, folder: Id, name: Option<&String>) -> Result<String, Failure> {
    let parent = paths::path_of(c, folder)?;
    Ok(paths::join(&parent, name.map_or("", String::as_str)))
}

fn moved(c: &Container, source: String, id: Id) -> Result<Report, Failure> {
    Ok(Report::new("", json!({"source": source, "path": paths::path_of(c, id)?, "id": id.to_string()})))
}

pub fn cp(c: &Container, a: CpArgs) -> Result<Report, Failure> {
    use paths::{Location, locate};
    let (dest, sources) = a.args.split_last().expect("clap requires two arguments");
    let hosts: Vec<&str> = sources
        .iter()
        .filter_map(|s| match locate(s) {
            Location::Host(p) => Some(p),
            Location::Container(_) => None,
        })
        .collect();
    if !hosts.is_empty() && hosts.len() != sources.len() {
        output::usage("the sources of one cp must all be in the container or all on host:");
    }
    let from_host = !hosts.is_empty();
    match (from_host, locate(dest)) {
        (true, Location::Host(_)) => output::usage("use your shell to copy between host paths"),
        (true, Location::Container(dest)) => {
            if a.force {
                output::usage("-f/--force applies only when copying to host:");
            }
            content::put(c, &a, &hosts, dest)
        }
        (false, dest) => {
            if a.media_type.is_some() || a.parents {
                output::usage("--type and -p apply only when copying from host:");
            }
            let sources: Vec<&str> = sources.iter().map(String::as_str).collect();
            match dest {
                Location::Host(local) => {
                    if a.message.is_some() || a.author.is_some() {
                        output::usage("-m and --author apply only when copying into the container");
                    }
                    content::get(c, &a, &sources, local)
                }
                Location::Container(dest) => {
                    if a.force {
                        output::usage("-f/--force applies only when copying to host:");
                    }
                    copy(c, &a, &sources, dest)
                }
            }
        }
    }
}

/// `cp` within the container: the library's copy.
fn copy(c: &Container, a: &CpArgs, sources: &[&str], dest: &str) -> Result<Report, Failure> {
    let mut files = Vec::new();
    for src_path in sources {
        let src = paths::lookup(c, src_path)?;
        if !src.is_file() && !a.recursive {
            return Err(Failure::new("IS_A_FOLDER", "is a folder; use -r").at(src_path));
        }
        let source = paths::path_of(c, src.id)?;
        let (folder, name) = if sources.len() > 1 { (paths::folder(c, dest)?, None) } else { destination(c, dest)? };
        // the copy would take the source's own place: say so rather than NAME_TAKEN
        let target = name.as_ref().or(src.name.as_ref());
        if src.parent == Some(folder.id) && target.is_some() && target == src.name.as_ref() {
            return Err(Failure::new(
                "SAME_FILE",
                format!("{source} and {} are the same; nothing copied", shown_dest(c, folder.id, target)?),
            ));
        }
        // a file of that name is there already: replacing it writes a new version
        let target_path = shown_dest(c, folder.id, target)?;
        if target.is_some()
            && let Some(existing) = paths::find(c, &target_path)?
        {
            if !(existing.is_file() && src.is_file()) {
                let what = if existing.is_file() { "a file" } else { "a folder" };
                return Err(Failure::new(
                    "NOT_A_FOLDER",
                    format!("{target_path} is {what}; cannot copy {source} onto it"),
                ));
            }
            files.push(replace(c, a, &src, &source, &existing, &target_path)?);
            continue;
        }
        let id = match &name {
            None => c.copy(src.id, folder.id),
            Some(name) => c.copy_as(src.id, folder.id, name),
        }
        .map_err(|e| Failure::from(e).at(dest))?;
        files.push(json!({"source": source, "path": paths::path_of(c, id)?, "id": id.to_string(), "action": "copied"}));
    }
    let mut text = String::new();
    for f in files.iter().filter(|f| f["action"] == "updated") {
        let same = if f["same_content"] == true { " (same content as before)" } else { "" };
        text.push_str(&format!(
            "updated {}: version {}, {} bytes{same}\n",
            f["path"].as_str().unwrap_or(""),
            f["version"].as_str().unwrap_or(""),
            f["size"]
        ));
    }
    Ok(Report::new(&text, json!({"files": files})))
}

/// `cp` of a file onto an existing file: the source's current content,
/// streamed, becomes a new version of the target, with the source's media
/// type. The target keeps its ID and history.
fn replace(c: &Container, a: &CpArgs, src: &Node, source: &str, target: &Node, path: &str) -> Result<Value, Failure> {
    let Some(head) = src.head else {
        return Err(Failure::new("NOT_FOUND", format!("{source} has no content; nothing copied")));
    };
    let from = c.version(head).map_err(|e| Failure::from(e).at(source))?;
    let previous = match target.head {
        Some(h) => Some(c.version(h).map_err(|e| Failure::from(e).at(path))?),
        None => None,
    };
    let mut options = amqhora::VersionOptions::new();
    if let Some(m) = &a.message {
        options = options.comment(m.clone());
    }
    if let Some(author) = &a.author {
        options = options.author(author.clone());
    }
    let reader = c.open_reader(src.id, amqhora::ReadOptions::new()).map_err(|e| Failure::from(e).at(source))?;
    let version = c.write_from(target.id, reader, &from.media_type, options).map_err(|e| Failure::from(e).at(path))?;
    let v = c.version(version)?;
    let same = previous.as_ref().is_some_and(|p| p.hash == v.hash);
    Ok(json!({
        "source": source, "path": path, "id": target.id.to_string(), "action": "updated",
        "version": v.label, "size": v.size, "media_type": v.media_type, "same_content": same,
    }))
}

pub fn mv(c: &Container, a: MvArgs) -> Result<Report, Failure> {
    let src = paths::lookup(c, &a.src)?;
    let source = paths::path_of(c, src.id)?;
    let (folder, name) = destination(c, &a.dest)?;
    match name {
        None => c.move_node(src.id, folder.id),
        // a new name, in the same folder or another, is one change
        Some(name) => c.move_as(src.id, folder.id, &name),
    }
    .map_err(|e| Failure::from(e).at(&a.dest))?;
    moved(c, source, src.id)
}

fn trashed(c: &Container, n: &Node, path: &str) -> Result<Value, Failure> {
    let shown = paths::path_of(c, n.id)?;
    c.trash().delete(n.id).map_err(|e| Failure::from(e).at(path))?;
    Ok(json!({"path": shown, "id": n.id.to_string()}))
}

pub fn rmdir(c: &Container, a: RmdirArgs) -> Result<Report, Failure> {
    let mut done = Vec::new();
    for path in &a.paths {
        let n = paths::folder(c, path)?;
        if n.is_root() {
            return Err(Failure::new(Code::IsRoot.as_str(), "the root cannot be deleted").at(path));
        }
        if !c.children(n.id)?.is_empty() {
            return Err(Failure::new("NOT_EMPTY", "the folder is not empty").at(path));
        }
        done.push(trashed(c, &n, path)?);
    }
    Ok(Report::new("", json!({"trashed": done})))
}

pub fn rm(c: &Container, a: RmArgs) -> Result<Report, Failure> {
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
            return Err(Failure::new("IS_A_FOLDER", "is a folder; use -r").at(path));
        }
        done.push(trashed(c, &n, path)?);
    }
    Ok(Report::new("", json!({"trashed": done, "missing": missing})))
}
