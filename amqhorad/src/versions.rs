//! Versions as S3 sees them. A write is a version of the file. A file in
//! the trash, or in a folder in the trash, is a delete marker whose version
//! ID is the file's node ID; deleting the marker takes the file out of the
//! trash. Versions in the trash are not listed.

use std::collections::HashMap;

use amqhora::{Container, Id, Kind};

use crate::objects::{self, IMPLICIT, ObjectError, ObjectInfo, Parents, folder_info, parse_key, version_info};
use crate::store::Bucket;

/// One entry of a version listing.
#[derive(Debug)]
pub enum VersionEntry {
    Version { key: String, info: ObjectInfo, latest: bool },
    Marker { key: String, node: Id, deleted_at: i64, latest: bool },
}

impl VersionEntry {
    pub fn key(&self) -> &str {
        match self {
            VersionEntry::Version { key, .. } | VersionEntry::Marker { key, .. } => key,
        }
    }

    /// The version ID S3 shows: a version's ID (`null` for none), or for a
    /// delete marker the file's ID.
    pub fn version_id(&self) -> String {
        match self {
            VersionEntry::Version { info, .. } => info.version.map_or_else(|| "null".to_string(), |v| v.to_string()),
            VersionEntry::Marker { node, .. } => node.to_string(),
        }
    }
}

/// The deepest a node may be (SPECIFICATION R13).
const MAX_DEPTH: usize = 255;

/// A node as the listing sees it: names through the library, so that a
/// sealed name reads unsealed in an unlocked bucket.
struct Row {
    parent: Option<Id>,
    kind: Kind,
    /// `None` for a sealed name while the bucket is locked.
    name: Option<String>,
    deleted_at: Option<i64>,
    /// Folders only: whether a write made it on the way.
    implicit: bool,
}

/// The files of one key: the live one, and those in the trash with when
/// they went there.
#[derive(Default)]
struct Files {
    live: Option<Id>,
    trashed: Vec<(i64, Id)>,
}

/// Every node of the container below the root, the trash included, read
/// through the library folder by folder. The walk goes down from the root
/// only, so a file that loops cannot keep it going, and it stops at the
/// deepest a node may be.
fn rows(c: &Container) -> Result<HashMap<Id, Row>, ObjectError> {
    let mut out = HashMap::new();
    let mut level = vec![Id::ROOT];
    for _ in 0..=MAX_DEPTH {
        let mut next = Vec::new();
        for folder in level {
            for n in c.all_children(folder)? {
                if n.kind != Kind::File {
                    next.push(n.id);
                }
                let implicit = n.kind == Kind::Folder && c.node_properties().get(n.id, IMPLICIT)?.is_some();
                out.insert(
                    n.id,
                    Row { parent: n.parent, kind: n.kind, name: n.name, deleted_at: n.deleted_at, implicit },
                );
            }
        }
        if next.is_empty() {
            break;
        }
        level = next;
    }
    Ok(out)
}

/// The key of `id` and whether it or a folder above it is in the trash;
/// `None` for a sealed name on the way.
fn path_of(rows: &HashMap<Id, Row>, id: Id) -> Option<(String, bool)> {
    let mut parts = Vec::new();
    let mut trashed = false;
    let mut current = rows.get(&id)?;
    loop {
        parts.push(current.name.clone()?);
        trashed |= current.deleted_at.is_some();
        match current.parent {
            Some(Id::ROOT) | None => break,
            Some(parent) => current = rows.get(&parent)?,
        }
    }
    parts.reverse();
    Some((parts.join("/"), trashed))
}

/// The versions and delete markers of the keys that start with `prefix`:
/// by key, then the live file's versions newest first, then the markers of
/// files in the trash, the latest deleted first, each with its versions. A
/// folder that is not one a write made on the way is its marker, `dir/`,
/// one version with the ID `null`, as ListObjects lists it.
pub fn list(b: &Bucket, prefix: &str) -> Result<Vec<VersionEntry>, ObjectError> {
    let view = b.reader();
    let c = view.container;
    let rows = rows(c)?;
    let mut by_key: HashMap<String, Files> = HashMap::new();
    let mut markers = Vec::new();
    for (id, row) in &rows {
        let Some((key, trashed)) = path_of(&rows, *id) else { continue };
        match row.kind {
            Kind::File if key.starts_with(prefix) => {
                let entry = by_key.entry(key).or_default();
                if trashed {
                    entry.trashed.push((row.deleted_at.unwrap_or(0), *id));
                } else {
                    entry.live = Some(*id);
                }
            }
            Kind::Folder if !trashed && !row.implicit => {
                let key = format!("{key}/");
                if key.starts_with(prefix) {
                    markers.push((key, *id));
                }
            }
            _ => {}
        }
    }
    let mut keys: Vec<(String, Option<Files>)> = by_key.into_iter().map(|(k, f)| (k, Some(f))).collect();
    let folders: HashMap<String, Id> = markers.into_iter().collect();
    keys.extend(folders.keys().map(|k| (k.clone(), None)));
    keys.sort_by(|a, b| a.0.cmp(&b.0));
    let mut out = Vec::new();
    for (key, files) in keys {
        let Some(Files { live, mut trashed }) = files else {
            let info = folder_info(&c.node(folders[&key])?);
            out.push(VersionEntry::Version { key, info, latest: true });
            continue;
        };
        if let Some(file) = live {
            let head = c.node(file)?.head;
            for v in c.versions(file)?.into_iter().rev().filter(|v| v.deleted_at.is_none()) {
                let info = version_info(b, file, v.id)?;
                out.push(VersionEntry::Version { key: key.clone(), info, latest: Some(v.id) == head });
            }
        }
        trashed.sort_by(|a, b| b.cmp(a));
        for (i, (deleted_at, file)) in trashed.into_iter().enumerate() {
            let latest = live.is_none() && i == 0;
            out.push(VersionEntry::Marker { key: key.clone(), node: file, deleted_at, latest });
            for v in c.versions(file)?.into_iter().rev().filter(|v| v.deleted_at.is_none()) {
                let info = version_info(b, file, v.id)?;
                out.push(VersionEntry::Version { key: key.clone(), info, latest: false });
            }
        }
    }
    Ok(out)
}

/// What deleting a version did.
#[derive(Debug, PartialEq, Eq)]
pub enum Deleted {
    /// A version went to the trash.
    Version,
    /// The file's last version: the file went to the trash.
    Object,
    /// A delete marker went: the file came out of the trash.
    Marker,
}

/// Deletes version `version` of `key`: a version of the file there, or a
/// delete marker of a file in the trash at that key.
pub fn delete(b: &Bucket, key: &str, version: Id, parents: &Parents<'_>) -> Result<Deleted, ObjectError> {
    let parsed = parse_key(key)?;
    let held = b.lock_key(key);
    let c = &b.container;
    if let Some(node) = objects::find(c, &parsed)?.filter(|n| n.kind == Kind::File) {
        let versions = c.versions(node.id)?;
        if let Some(v) = versions.iter().find(|v| v.id == version && v.deleted_at.is_none()) {
            if node.head != Some(v.id) {
                c.trash().delete_version(node.id, v.id)?;
                return Ok(Deleted::Version);
            }
            let before = versions.iter().rev().find(|o| o.id != v.id && o.deleted_at.is_none());
            match before {
                Some(before) => {
                    c.set_head(node.id, before.id)?;
                    c.trash().delete_version(node.id, v.id)?;
                    return Ok(Deleted::Version);
                }
                None => {
                    drop(held);
                    objects::delete(b, key, parents)?;
                    return Ok(Deleted::Object);
                }
            }
        }
    }
    let rows = rows(c)?;
    let marker = rows.get(&version).filter(|r| r.kind == Kind::File).and_then(|_| path_of(&rows, version));
    match marker {
        Some((path, true)) if path == parsed.path() => {
            restore(b, version, &rows)?;
            Ok(Deleted::Marker)
        }
        _ => Err(ObjectError::NoSuchVersion),
    }
}

/// Takes `file` out of the trash. If a folder above it is in the trash
/// too, the file moves into folders made again at its old path, so that
/// nothing else comes back with it.
fn restore(b: &Bucket, file: Id, rows: &HashMap<Id, Row>) -> Result<(), ObjectError> {
    let c = &b.container;
    let row = &rows[&file];
    let name = row.name.clone().unwrap_or_default();
    let mut folders = Vec::new();
    let mut folder_trashed = false;
    let mut current = row.parent;
    while let Some(id) = current.filter(|p| *p != Id::ROOT) {
        let r = &rows[&id];
        folders.push(r.name.clone().unwrap_or_default());
        folder_trashed |= r.deleted_at.is_some();
        current = r.parent;
    }
    folders.reverse();
    let conflict = |e: amqhora::Error| match e.code() {
        Some(amqhora::Code::NameTaken) => ObjectError::Conflict("an object of that key exists".into()),
        _ => ObjectError::Library(e),
    };
    if folder_trashed {
        let names: Vec<&str> = folders.iter().map(String::as_str).collect();
        let key = format!("{}{name}", names.iter().map(|n| format!("{n}/")).collect::<String>());
        if objects::find(c, &parse_key(&key)?)?.is_some() {
            return Err(ObjectError::Conflict("an object of that key exists".into()));
        }
        let parent = objects::ensure_folders(c, c, &names, &b.node_options())?;
        if row.deleted_at.is_some() {
            c.trash().restore(file).map_err(conflict)?;
        }
        c.move_as(file, parent, &name).map_err(conflict)?;
    } else {
        c.trash().restore(file).map_err(conflict)?;
    }
    Ok(())
}
