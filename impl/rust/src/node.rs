//! Nodes of the tree.

use std::fmt;

use crate::id::Id;

/// What a node is.
///
/// Exhaustive on purpose: these are the only values of `nodes.type` that
/// the schema allows, and another would need a new version of the format.
/// A `match` on it needs no wildcard.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Kind {
    /// The root folder; exactly one per container.
    Root,
    /// A folder.
    Folder,
    /// A file.
    File,
}

impl Kind {
    /// The value of `nodes.type`: `root`, `folder` or `file`.
    pub fn as_str(self) -> &'static str {
        match self {
            Kind::Root => "root",
            Kind::Folder => "folder",
            Kind::File => "file",
        }
    }

    pub(crate) fn parse(s: &str) -> Option<Kind> {
        match s {
            "root" => Some(Kind::Root),
            "folder" => Some(Kind::Folder),
            "file" => Some(Kind::File),
            _ => None,
        }
    }
}

impl fmt::Display for Kind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// One entry of the tree: the root, a folder or a file. Times are Unix
/// milliseconds, UTC.
#[derive(Clone, Debug, PartialEq, Eq)]
#[non_exhaustive]
pub struct Node {
    /// The node's ID.
    pub id: Id,
    /// The folder it is in; `None` only for the root.
    pub parent: Option<Id>,
    /// Root, folder or file.
    pub kind: Kind,
    /// The name; empty for the root. `None` only for a sealed name while the
    /// container is locked.
    pub name: Option<String>,
    /// Whether the name is sealed (stored encrypted).
    pub name_sealed: bool,
    /// Files only: the current version; `None` while the file has no content.
    pub head: Option<Id>,
    /// Whether the content may change; renaming and moving are always allowed.
    pub is_writable: bool,
    /// Whether the node may be deleted, also through a folder above it.
    pub is_deletable: bool,
    /// Files only: previous versions kept per branch when pruning; `None` keeps every version.
    pub keep_copies: Option<u64>,
    /// Counts every change to this node, as the file stores it: a signed
    /// 64-bit integer that wraps around from `i64::MAX` to `i64::MIN`.
    pub change_count: i64,
    /// When the node was created.
    pub created_at: i64,
    /// The last content change (the head moved).
    pub updated_at: i64,
    /// The last change of name, parent, flags or trash state.
    pub changed_at: i64,
    /// Set only if the node itself is in the trash.
    pub deleted_at: Option<i64>,

    pub(crate) name_mac: Option<Vec<u8>>,
}

impl Node {
    /// Whether this is the root folder.
    pub fn is_root(&self) -> bool {
        self.kind == Kind::Root
    }

    /// Whether this is a folder other than the root.
    pub fn is_folder(&self) -> bool {
        self.kind == Kind::Folder
    }

    /// Whether this is a file.
    pub fn is_file(&self) -> bool {
        self.kind == Kind::File
    }

    /// The name, or `""` for a sealed name while the container is locked.
    pub fn name_or_empty(&self) -> &str {
        self.name.as_deref().unwrap_or_default()
    }

    /// Whether the node itself is soft-deleted; see
    /// [`Trash::contains`](crate::Trash::contains) for nodes
    /// inside a soft-deleted folder.
    pub fn is_deleted(&self) -> bool {
        self.deleted_at.is_some()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // The stored types and their text are the same strings; nothing else
    // is a kind.
    #[test]
    fn kinds_round_trip() {
        for kind in [Kind::Root, Kind::Folder, Kind::File] {
            assert_eq!(Kind::parse(&kind.to_string()), Some(kind));
        }
        assert_eq!(Kind::parse("link"), None);
    }
}
