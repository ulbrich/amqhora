//! One copy as a merge sees it: its rows, with plain text where it is
//! sealed and every other value as it is stored.

use std::collections::{BTreeMap, BTreeSet};

use crate::content::Version;
use crate::id::{ContentHash, Id};
use crate::rows::SqlValue;

/// Which copy a row came from: this one (A) or the other (B).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Side {
    A,
    B,
}

/// One node, with what its stored row holds.
#[derive(Clone, Debug)]
pub(super) struct MNode {
    pub(super) id: Id,
    pub(super) parent: Option<Id>,
    pub(super) kind: String,
    /// Plain text, also where it is sealed.
    pub(super) name: String,
    pub(super) sealed: bool,
    pub(super) head: Option<Id>,
    pub(super) writable: bool,
    pub(super) deletable: bool,
    /// `None`: keep every version.
    pub(super) keep: Option<i64>,
    /// As stored: a count that wrapped is negative.
    pub(super) change_count: i64,
    pub(super) created_at: i64,
    pub(super) updated_at: i64,
    pub(super) changed_at: i64,
    pub(super) deleted_at: Option<i64>,
    pub(super) stored_name: SqlValue,
    pub(super) stored_mac: Option<Vec<u8>>,
    pub(super) role: SqlValue,
}

impl MNode {
    pub(super) fn is_root(&self) -> bool {
        self.kind == "root"
    }

    pub(super) fn is_file(&self) -> bool {
        self.kind == "file"
    }

    /// Whether `x`, this node in the copy merged into, already holds what
    /// this one holds.
    pub(super) fn same_row(&self, x: &MNode) -> bool {
        x.parent == self.parent
            && x.name == self.name
            && x.sealed == self.sealed
            && x.role.sqlite_cmp(&self.role).is_eq()
            && x.keep == self.keep
            && x.writable == self.writable
            && x.deletable == self.deletable
            && x.change_count == self.change_count
            && x.created_at == self.created_at
            && x.updated_at == self.updated_at
            && x.changed_at == self.changed_at
            && x.deleted_at == self.deleted_at
    }
}

/// One version, with what its stored row holds.
#[derive(Clone, Debug)]
pub(super) struct MVersion {
    pub(super) id: Id,
    pub(super) node: Id,
    pub(super) parent: Option<Id>,
    pub(super) version: String,
    pub(super) hash: ContentHash,
    pub(super) size: u64,
    pub(super) media_type: String,
    /// Plain text.
    pub(super) comment: String,
    pub(super) created_by: String,
    /// As stored: text, sealed (a BLOB) or NULL.
    pub(super) raw_comment: SqlValue,
    pub(super) raw_created_by: SqlValue,
    pub(super) created_at: i64,
    pub(super) deleted_at: Option<i64>,
    pub(super) sealed: bool,
}

impl MVersion {
    pub(super) fn same_row(&self, x: &MVersion) -> bool {
        x.parent == self.parent
            && x.version == self.version
            && x.hash == self.hash
            && x.deleted_at == self.deleted_at
            && x.raw_comment.sqlite_cmp(&self.raw_comment).is_eq()
            && x.raw_created_by.sqlite_cmp(&self.raw_created_by).is_eq()
    }

    pub(super) fn public(&self) -> Version {
        Version {
            id: self.id,
            file: self.node,
            parent: self.parent,
            label: self.version.clone(),
            hash: self.hash,
            size: self.size,
            media_type: self.media_type.clone(),
            comment: Some(self.comment.clone()),
            created_by: Some(self.created_by.clone()),
            created_at: self.created_at,
            deleted_at: self.deleted_at,
            sealed: self.sealed,
            has_text: false,
        }
    }
}

/// A hard-deleted node (`node` is `None`) or version.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct MTombstone {
    pub(super) id: Id,
    pub(super) node: Option<Id>,
    pub(super) version: String,
}

#[derive(Clone, Debug)]
pub(super) struct MPreview {
    pub(super) node: Id,
    pub(super) max_px: u32,
    pub(super) media_type: String,
    /// Plain.
    pub(super) image: Vec<u8>,
    pub(super) created_at: i64,
    pub(super) sealed: bool,
    /// The copy of the stored row it came from, and what that row holds.
    pub(super) side: Side,
    pub(super) raw_data: Vec<u8>,
    pub(super) raw_sealed: bool,
}

/// A signature; `payload` is `None` if it is not UTF-8, so it matches
/// nothing.
#[derive(Clone, Debug)]
pub(super) struct MSignature {
    pub(super) version: Option<Id>,
    pub(super) payload: Option<Vec<u8>>,
    pub(super) scope: String,
    pub(super) scheme: String,
    pub(super) signer: SqlValue,
    pub(super) public_key: SqlValue,
    pub(super) raw_payload: Vec<u8>,
    pub(super) signature: Vec<u8>,
    pub(super) created_at: i64,
    pub(super) side: Side,
}

/// A key wrapping, as stored.
#[derive(Clone, Debug)]
pub(super) struct MKey {
    pub(super) id: SqlValue,
    pub(super) key_id: SqlValue,
    pub(super) kdf: SqlValue,
    pub(super) kdf_params: SqlValue,
    pub(super) wrapped: SqlValue,
    pub(super) label: SqlValue,
    pub(super) created_at: SqlValue,
}

#[derive(Clone, Debug)]
pub(super) struct MBlob {
    pub(super) size: u64,
    pub(super) compression: SqlValue,
    pub(super) sealed: bool,
}

/// Everything of one copy a merge needs, plain text where it is sealed.
#[derive(Default)]
pub(super) struct MergeCopy {
    pub(super) nodes: BTreeMap<Id, MNode>,
    pub(super) versions: BTreeMap<Id, MVersion>,
    pub(super) node_tombstones: BTreeSet<Id>,
    pub(super) version_tombstones: BTreeMap<Id, MTombstone>,
    pub(super) blobs: BTreeMap<ContentHash, MBlob>,
    pub(super) previews: BTreeMap<(Id, u32), MPreview>,
    pub(super) signatures: BTreeMap<Id, MSignature>,
    pub(super) properties: BTreeMap<String, String>,
    pub(super) node_properties: BTreeMap<(Id, String), SqlValue>,
    pub(super) extensions: BTreeMap<String, MExtension>,
    pub(super) keys: BTreeMap<Id, MKey>,
}

/// One entry of the register of extension tables. The derived order is the
/// order in which entries win: the later change, then the larger purpose,
/// then the larger owner (none first).
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(super) struct MExtension {
    pub(super) changed_at: i64,
    pub(super) purpose: String,
    pub(super) owner: Option<String>,
}
