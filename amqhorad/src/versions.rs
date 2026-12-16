//! Versions as S3 sees them. A write is a version of the file. A file in
//! the trash, or in a folder in the trash, is a delete marker whose version
//! ID is the file's node ID; deleting the marker takes the file out of the
//! trash. Versions in the trash are not listed.

use std::collections::HashMap;

use amqhora::{Id, Kind};

use crate::objects::{self, ObjectError, ObjectInfo, parse_key, version_info};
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

/// A node as the listing reads it from the table.
struct Row {
    parent: Option<Id>,
    file: bool,
    name: Option<String>,
    deleted_at: Option<i64>,
}

/// The files of one key: the live one, and those in the trash with when
/// they went there.
#[derive(Default)]
struct Files {
    live: Option<Id>,
    trashed: Vec<(i64, Id)>,
}

/// Every node of the container, the trash included.
fn rows(b: &Bucket) -> Result<HashMap<Id, Row>, ObjectError> {
    let sql = "SELECT id, parent_id, type, CASE typeof(name) WHEN 'text' THEN name END, deleted_at FROM nodes";
    b.reader()
        .sql(|db| {
            let mut stmt = db.prepare_cached(sql)?;
            let rows = stmt.query_map([], |r| {
                let id: Vec<u8> = r.get(0)?;
                let parent: Option<Vec<u8>> = r.get(1)?;
                let kind: String = r.get(2)?;
                Ok((id, parent, kind, r.get::<_, Option<String>>(3)?, r.get::<_, Option<i64>>(4)?))
            })?;
            let mut out = HashMap::new();
            for row in rows {
                let (id, parent, kind, name, deleted_at) = row?;
                let id = Id::from_slice(&id).unwrap_or(Id::ROOT);
                let parent = parent.and_then(|p| Id::from_slice(&p));
                out.insert(id, Row { parent, file: kind == "file", name, deleted_at });
            }
            Ok(out)
        })
        .map_err(|e: amqhora::rusqlite::Error| ObjectError::Library(amqhora::Error::Internal(e.to_string())))
}

/// The key of `id` and whether it or a folder above it is in the trash;
/// `None` for a sealed name on the way.
fn path_of(rows: &HashMap<Id, Row>, id: Id) -> Option<(String, bool)> {
    let mut parts = Vec::new();
    let mut trashed = false;
    let mut current = rows.get(&id)?;
    while let Some(parent) = current.parent {
        parts.push(current.name.clone()?);
        trashed |= current.deleted_at.is_some();
        current = rows.get(&parent)?;
    }
    parts.reverse();
    Some((parts.join("/"), trashed))
}

/// The versions and delete markers of the keys that start with `prefix`:
/// by key, then the live file's versions newest first, then the markers of
/// files in the trash, the latest deleted first, each with its versions.
pub fn list(b: &Bucket, prefix: &str) -> Result<Vec<VersionEntry>, ObjectError> {
    let rows = rows(b)?;
    let mut by_key: HashMap<String, Files> = HashMap::new();
    for (id, row) in &rows {
        if !row.file {
            continue;
        }
        let Some((key, trashed)) = path_of(&rows, *id) else { continue };
        if !key.starts_with(prefix) {
            continue;
        }
        let entry = by_key.entry(key).or_default();
        if trashed {
            entry.trashed.push((row.deleted_at.unwrap_or(0), *id));
        } else {
            entry.live = Some(*id);
        }
    }
    let mut keys: Vec<_> = by_key.into_iter().collect();
    keys.sort_by(|a, b| a.0.cmp(&b.0));
    let view = b.reader();
    let c = view.container;
    let mut out = Vec::new();
    for (key, Files { live, mut trashed }) in keys {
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
            let marker_time = rows.get(&file).and_then(|r| r.deleted_at).unwrap_or(deleted_at);
            out.push(VersionEntry::Marker { key: key.clone(), node: file, deleted_at: marker_time, latest });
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
pub fn delete(b: &Bucket, key: &str, version: Id) -> Result<Deleted, ObjectError> {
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
                    objects::delete(b, key)?;
                    return Ok(Deleted::Object);
                }
            }
        }
    }
    let rows = rows(b)?;
    let marker = rows.get(&version).filter(|r| r.file).and_then(|_| path_of(&rows, version));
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
    while let Some(id) = current {
        let r = &rows[&id];
        if r.parent.is_some() {
            folders.push(r.name.clone().unwrap_or_default());
        }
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
