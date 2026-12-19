//! The trash: what is in it, and restoring, purging and emptying.
//!
//! The library offers no list of the trash, so `trash list` walks the tree
//! down from the root with `all_children`. Each node has one parent, so a
//! walk down from the root meets every node at most once, also in a damaged
//! file. A node in the trash is listed by the path it had; what is inside a
//! folder in the trash is not listed, since it comes back with the folder.
//! Names are not unique in the trash (a file can go there, a new one take
//! its name and go there too), so a path that names two asks for an ID.
//! A sealed name shows as `?<ID>` unless a secret is given to unlock with,
//! as in `ls`.

use amqhora::{Code, Container, Id, Node};
use serde::Serialize;

use crate::args::{TrashArgs, TrashCmd, TrashItemArgs, TrashRestoreArgs, YesArgs};
use crate::output::{ErrorCode, Failure, Report, iso};
use crate::{history, paths, secret, unlock};

#[derive(Serialize)]
struct TrashedNode {
    id: String,
    path: String,
    #[serde(rename = "type")]
    kind: &'static str,
    deleted_at: String,
}

#[derive(Serialize)]
struct TrashedVersion {
    path: String,
    file: String,
    id: String,
    label: String,
    deleted_at: String,
}

#[derive(Serialize)]
struct ListReport {
    nodes: Vec<TrashedNode>,
    versions: Vec<TrashedVersion>,
}

/// `path` as the list writes it: `/`-separated from the root, without
/// empty parts.
fn normal(path: &str) -> String {
    let parts: Vec<&str> = path.split('/').filter(|p| !p.is_empty()).collect();
    format!("/{}", parts.join("/"))
}

/// What is in the trash: the nodes, each with the path it had, and the
/// versions of the files outside it, both by path.
struct Found {
    nodes: Vec<(Node, String)>,
    versions: Vec<TrashedVersion>,
}

/// Finds what is in the trash.
fn walk(c: &Container) -> Result<Found, Failure> {
    let (mut nodes, mut versions) = (Vec::new(), Vec::new());
    let mut stack = vec![(Id::ROOT, String::new())];
    while let Some((id, path)) = stack.pop() {
        for child in c.all_children(id)? {
            // a sealed name shows with a secret given, as in `ls`
            let child = paths::reveal(c, child, false)?;
            let child_path = format!("{path}/{}", paths::name(&child));
            if child.deleted_at.is_some() {
                nodes.push((child, child_path));
            } else if child.is_file() {
                for v in c.versions(child.id)?.into_iter().filter(|v| v.is_deleted()) {
                    versions.push(TrashedVersion {
                        path: child_path.clone(),
                        file: child.id.to_string(),
                        id: v.id.to_string(),
                        label: v.label,
                        deleted_at: iso(v.deleted_at.unwrap_or_default()),
                    });
                }
            } else {
                stack.push((child.id, child_path));
            }
        }
    }
    nodes.sort_by(|a, b| (&a.1, a.0.deleted_at, a.0.id).cmp(&(&b.1, b.0.deleted_at, b.0.id)));
    versions.sort_by(|a, b| (&a.path, &a.deleted_at, &a.id).cmp(&(&b.path, &b.deleted_at, &b.id)));
    Ok(Found { nodes, versions })
}

/// The node in the trash that `item` names: its ID, or the path it had.
/// A path that names a live node and none in the trash gives the live one,
/// so that the library reports `NOT_IN_TRASH`.
fn item(c: &Container, item: &str) -> Result<Node, Failure> {
    if let Ok(id) = item.parse::<Id>() {
        return c.node(id).map_err(|e| Failure::from(e).at(item));
    }
    let wanted = normal(item);
    let nodes = walk(c)?.nodes;
    let mut found: Vec<Node> = nodes.into_iter().filter(|(_, p)| *p == wanted).map(|(n, _)| n).collect();
    match found.len() {
        1 => Ok(found.remove(0)),
        0 => paths::lookup(c, item),
        n => Err(Failure::new(
            ErrorCode::Ambiguous,
            format!("{n} nodes in the trash had this path; give the ID from `amqhora trash list`"),
        )
        .at(item)),
    }
}

pub fn trash(c: &Container, a: TrashArgs) -> Result<Report, Failure> {
    match a.command {
        None | Some(TrashCmd::List) => list(c),
        Some(TrashCmd::Restore(a)) => restore(c, a),
        Some(TrashCmd::Purge(a)) => purge(c, a),
        Some(TrashCmd::Empty(a)) => empty(c, a),
    }
}

fn list(c: &Container) -> Result<Report, Failure> {
    let Found { nodes, versions } = walk(c)?;
    let mut text = String::new();
    for (n, path) in &nodes {
        let slash = if n.is_file() { "" } else { "/" };
        // the ID tells apart nodes that had the same path, for `restore`
        text.push_str(&format!("{path}{slash}  {}  {}\n", iso(n.deleted_at.unwrap_or_default()), n.id));
    }
    for v in &versions {
        text.push_str(&format!("{} {}  {}  {}\n", v.path, v.label, v.deleted_at, v.id));
    }
    let report = ListReport {
        nodes: nodes
            .into_iter()
            .map(|(n, path)| TrashedNode {
                id: n.id.to_string(),
                path,
                kind: n.kind.as_str(),
                deleted_at: iso(n.deleted_at.unwrap_or_default()),
            })
            .collect(),
        versions,
    };
    Report::new(text, &report)
}

#[derive(Serialize)]
struct RestoredReport {
    restored: String,
    id: String,
    version: Option<String>,
}

fn restore(c: &Container, a: TrashRestoreArgs) -> Result<Report, Failure> {
    if let Some(version) = &a.version {
        if a.name.is_some() {
            return Err(Failure::usage("--as restores a node, not a version"));
        }
        let n = paths::lookup(c, &a.item)?;
        let v = history::named(c, &n, &a.item, version)?;
        c.trash().restore_version(n.id, v.id).map_err(|e| Failure::from(e).at(&a.item))?;
        let path = paths::path_of(c, n.id)?;
        let text = format!("{path}: version {} is back\n", v.label);
        return Report::new(text, &RestoredReport { restored: path, id: n.id.to_string(), version: Some(v.label) });
    }
    let n = item(c, &a.item)?;
    // back in its folder, the name is compared with the others there, which
    // needs the key if some are sealed (as mv does)
    unlock::retry(c, paths::SEALED_IN_FOLDER, || match &a.name {
        Some(name) => c.trash().restore_as(n.id, name),
        None => c.trash().restore(n.id),
    })
    .map_err(|f| f.at(&a.item))?;
    let path = paths::path_of(c, n.id)?;
    Report::new(format!("{path}: restored\n"), &RestoredReport { restored: path, id: n.id.to_string(), version: None })
}

/// Asks before something that cannot be undone, unless `--yes`.
fn confirmed(yes: &YesArgs, question: &str, what: &str) -> Result<(), Failure> {
    if yes.yes {
        return Ok(());
    }
    match secret::confirm(question)? {
        Some(true) => Ok(()),
        Some(false) => Err(Failure::usage(format!("{what} not confirmed; nothing changed"))),
        None => Err(Failure::usage(format!("{what} deletes for good: give --yes to confirm"))),
    }
}

#[derive(Serialize)]
struct PurgedReport {
    purged: String,
    id: String,
}

fn purge(c: &Container, a: TrashItemArgs) -> Result<Report, Failure> {
    let n = item(c, &a.item)?;
    if n.deleted_at.is_none() {
        return Err(Failure::new(Code::NotInTrash, "only what is in the trash can be purged").at(&a.item));
    }
    let shown = normal(&a.item);
    confirmed(&a.yes, &format!("Delete {shown} and everything in it for good?"), "purge")?;
    c.trash().purge(n.id).map_err(|e| Failure::from(e).at(&a.item))?;
    Report::new(format!("{shown}: deleted for good\n"), &PurgedReport { purged: shown, id: n.id.to_string() })
}

#[derive(Serialize)]
struct EmptiedReport {
    nodes: usize,
    versions: usize,
}

fn empty(c: &Container, a: YesArgs) -> Result<Report, Failure> {
    let Found { nodes, versions } = walk(c)?;
    if nodes.is_empty() && versions.is_empty() {
        return Report::new("the trash is empty\n", &EmptiedReport { nodes: 0, versions: 0 });
    }
    confirmed(
        &a,
        &format!("Delete {} nodes and {} versions in the trash for good?", nodes.len(), versions.len()),
        "empty",
    )?;
    c.trash().empty()?;
    // what empty skips (SPECIFICATION 2.5) stays in the trash
    let left = walk(c)?;
    let report = EmptiedReport {
        nodes: nodes.len().saturating_sub(left.nodes.len()),
        versions: versions.len().saturating_sub(left.versions.len()),
    };
    let text = format!("deleted {} nodes and {} versions for good\n", report.nodes, report.versions);
    Report::new(text, &report)
}
