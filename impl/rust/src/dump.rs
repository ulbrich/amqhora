//! The canonical dump of a container's state (I4, `conformance/README.md`),
//! behind the cargo feature `testing`.

use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::container::Inner;
use crate::encryption::SEALED_OVERHEAD;
use crate::error::Result;
use crate::groups::Maintenance;
use crate::id::{Id, to_hex};
use crate::rows::{NODE_SELECT, RowExt, VERSION_SELECT, unsigned};

/// A container's state in the canonical form of the conformance tests;
/// [`Dump::to_json`] gives exactly that form. IDs are 32 hex digits, times
/// Unix milliseconds.
#[doc(hidden)]
#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct Dump {
    /// Sorted by ID.
    pub nodes: Vec<DumpNode>,
    /// Sorted by ID.
    pub versions: Vec<DumpVersion>,
    /// Sorted by hash.
    pub blobs: Vec<DumpBlob>,
    /// Sorted by ID.
    pub tombstones: Vec<DumpTombstone>,
    /// Sorted by key (bytes).
    pub properties: Vec<DumpProperty>,
    /// Sorted by node, then key (bytes).
    pub node_properties: Vec<DumpNodeProperty>,
    /// Sorted by name (bytes).
    pub extension_tables: Vec<DumpExtension>,
    /// Sorted by node and size.
    pub previews: Vec<DumpPreview>,
    /// Sorted by ID.
    pub signatures: Vec<DumpSignature>,
    /// Sorted by ID.
    pub keys: Vec<DumpKey>,
    /// Whether this connection holds the data key.
    pub unlocked: bool,
}

/// One row of the `nodes` table.
#[doc(hidden)]
#[derive(Clone, Debug, PartialEq, Eq)]
#[allow(missing_docs)]
pub struct DumpNode {
    pub id: String,
    pub parent: Option<String>,
    pub kind: String,
    /// `None` for a sealed name while locked.
    pub name: Option<String>,
    pub name_sealed: bool,
    pub name_mac: Option<String>,
    pub head: Option<String>,
    pub is_writable: bool,
    pub is_deletable: bool,
    /// `None`: keep every version.
    pub keep_copies: Option<u64>,
    pub change_count: i64,
    pub created_at: i64,
    pub updated_at: i64,
    pub changed_at: i64,
    pub deleted_at: Option<i64>,
}

/// One row of the `versions` table.
#[doc(hidden)]
#[derive(Clone, Debug, PartialEq, Eq)]
#[allow(missing_docs)]
pub struct DumpVersion {
    pub id: String,
    pub node: String,
    pub parent: Option<String>,
    pub version: String,
    pub blob: String,
    pub media_type: String,
    pub comment: Option<String>,
    pub created_by: Option<String>,
    pub created_at: i64,
    pub deleted_at: Option<i64>,
    pub sealed: bool,
}

/// One stored content with the plain sizes of its chunks in order.
#[doc(hidden)]
#[derive(Clone, Debug, PartialEq, Eq)]
#[allow(missing_docs)]
pub struct DumpBlob {
    pub hash: String,
    pub size: u64,
    pub chunks: Vec<u64>,
    pub sealed: bool,
}

/// One hard-deleted ID. A version's tombstone also names its file and
/// version string.
#[doc(hidden)]
#[derive(Clone, Debug, PartialEq, Eq)]
#[allow(missing_docs)]
pub struct DumpTombstone {
    pub id: String,
    pub kind: String,
    pub node: Option<String>,
    pub version: Option<String>,
}

/// One app property.
#[doc(hidden)]
#[derive(Clone, Debug, PartialEq, Eq)]
#[allow(missing_docs)]
pub struct DumpProperty {
    pub key: String,
    pub value: String,
}

/// One row of `node_properties`; a value that is not text is `None`.
#[doc(hidden)]
#[derive(Clone, Debug, PartialEq, Eq)]
#[allow(missing_docs)]
pub struct DumpNodeProperty {
    pub node: String,
    pub key: String,
    pub value: Option<String>,
}

/// One row of `extension_tables`.
#[doc(hidden)]
#[derive(Clone, Debug, PartialEq, Eq)]
#[allow(missing_docs)]
pub struct DumpExtension {
    pub name: String,
    pub purpose: String,
    pub owner: Option<String>,
    pub changed_at: i64,
}

/// One preview: the SHA-256 and length of its plain image.
#[doc(hidden)]
#[derive(Clone, Debug, PartialEq, Eq)]
#[allow(missing_docs)]
pub struct DumpPreview {
    pub node: String,
    pub max_px: u32,
    pub media_type: String,
    /// `None` for a sealed preview while locked.
    pub hash: Option<String>,
    pub size: u64,
    pub created_at: i64,
    pub sealed: bool,
}

/// One signature without its signature bytes.
#[doc(hidden)]
#[derive(Clone, Debug, PartialEq, Eq)]
#[allow(missing_docs)]
pub struct DumpSignature {
    pub id: String,
    pub scope: String,
    pub version: Option<String>,
    pub scheme: String,
    pub signer: Option<String>,
    /// Hex; `None` without one (CMS).
    pub public_key: Option<String>,
    /// The signed bytes as stored: JSON text in a valid file, but kept
    /// exactly, so that a damaged payload compares as it is.
    pub payload: Vec<u8>,
    pub created_at: i64,
}

/// One wrapping of the data key, without the wrapped key.
#[doc(hidden)]
#[derive(Clone, Debug, PartialEq, Eq)]
#[allow(missing_docs)]
pub struct DumpKey {
    pub id: String,
    pub key_id: String,
    pub kdf: String,
    pub label: Option<String>,
    pub created_at: i64,
}

/// A signature's payload in the JSON of a dump: its text, with U+FFFD for
/// each invalid sequence of bytes that are not UTF-8, which only a damaged
/// file holds (SPECIFICATION R10).
fn payload_json(payload: &[u8]) -> Value {
    Value::String(String::from_utf8_lossy(payload).into_owned())
}

impl Dump {
    /// The dump as JSON, in the form of `conformance/README.md`.
    pub fn to_json(&self) -> Value {
        json!({
            "nodes": self.nodes.iter().map(|n| json!({
                "id": n.id, "parent": n.parent, "type": n.kind, "name": n.name, "name_sealed": n.name_sealed,
                "name_mac": n.name_mac, "head": n.head, "is_writable": n.is_writable,
                "is_deletable": n.is_deletable, "keep_copies": n.keep_copies, "change_count": n.change_count,
                "created_at": n.created_at, "updated_at": n.updated_at, "changed_at": n.changed_at,
                "deleted_at": n.deleted_at,
            })).collect::<Vec<_>>(),
            "versions": self.versions.iter().map(|v| json!({
                "id": v.id, "node": v.node, "parent": v.parent, "version": v.version, "blob": v.blob,
                "media_type": v.media_type, "comment": v.comment, "created_by": v.created_by,
                "created_at": v.created_at, "deleted_at": v.deleted_at, "sealed": v.sealed,
            })).collect::<Vec<_>>(),
            "blobs": self.blobs.iter().map(|b| json!({
                "hash": b.hash, "size": b.size, "chunks": b.chunks, "sealed": b.sealed,
            })).collect::<Vec<_>>(),
            "tombstones": self.tombstones.iter().map(|t| json!({
                "id": t.id, "kind": t.kind, "node": t.node, "version": t.version,
            })).collect::<Vec<_>>(),
            "properties": self.properties.iter().map(|p| json!({ "key": p.key, "value": p.value }))
                .collect::<Vec<_>>(),
            "node_properties": self.node_properties.iter()
                .map(|p| json!({ "node": p.node, "key": p.key, "value": p.value }))
                .collect::<Vec<_>>(),
            "extension_tables": self.extension_tables.iter().map(|e| json!({
                "name": e.name, "purpose": e.purpose, "owner": e.owner, "changed_at": e.changed_at,
            })).collect::<Vec<_>>(),
            "previews": self.previews.iter().map(|p| json!({
                "node": p.node, "max_px": p.max_px, "media_type": p.media_type, "hash": p.hash,
                "size": p.size, "created_at": p.created_at, "sealed": p.sealed,
            })).collect::<Vec<_>>(),
            "signatures": self.signatures.iter().map(|g| json!({
                "id": g.id, "scope": g.scope, "version": g.version, "scheme": g.scheme, "signer": g.signer,
                "public_key": g.public_key, "payload": payload_json(&g.payload), "created_at": g.created_at,
            })).collect::<Vec<_>>(),
            "keys": self.keys.iter().map(|k| json!({
                "id": k.id, "key_id": k.key_id, "kdf": k.kdf, "label": k.label, "created_at": k.created_at,
            })).collect::<Vec<_>>(),
            "unlocked": self.unlocked,
        })
    }
}

impl Maintenance<'_> {
    /// The container's state in canonical form.
    pub fn dump(&self) -> Result<Dump> {
        self.c.view(Inner::dump)
    }
}

fn hex_id(id: Option<Id>) -> Option<String> {
    id.map(|i| i.hex())
}

impl Inner {
    pub(crate) fn dump(&self) -> Result<Dump> {
        let mut d = Dump { unlocked: self.key.is_some(), ..Dump::default() };
        for n in self.nodes(&format!("{NODE_SELECT} ORDER BY id"), [])? {
            d.nodes.push(DumpNode {
                id: n.id.hex(),
                parent: hex_id(n.parent),
                kind: n.kind.as_str().to_owned(),
                name: n.name.clone(),
                name_sealed: n.name_sealed,
                name_mac: n.name_mac.as_deref().map(to_hex),
                head: hex_id(n.head),
                is_writable: n.is_writable,
                is_deletable: n.is_deletable,
                keep_copies: n.keep_copies,
                // as stored: a count that wrapped is negative
                change_count: n.change_count,
                created_at: n.created_at,
                updated_at: n.updated_at,
                changed_at: n.changed_at,
                deleted_at: n.deleted_at,
            });
        }
        for v in self.versions(&format!("{VERSION_SELECT} ORDER BY v.id"), [])? {
            d.versions.push(DumpVersion {
                id: v.id.hex(),
                node: v.file.hex(),
                parent: hex_id(v.parent),
                version: v.label,
                blob: v.hash.hex(),
                media_type: v.media_type,
                comment: v.comment.filter(|s| !s.is_empty()),
                created_by: v.created_by.filter(|s| !s.is_empty()),
                created_at: v.created_at,
                deleted_at: v.deleted_at,
                sealed: v.sealed,
            });
        }
        d.blobs = self.dump_blobs()?;
        d.tombstones = self.dump_tombstones()?;
        d.properties = self.dump_properties()?;
        d.node_properties = self.dump_node_properties()?;
        d.extension_tables = self.dump_extension_tables()?;
        d.previews = self.dump_previews()?;
        d.signatures = self.dump_signatures()?;
        d.keys = self.dump_keys()?;
        Ok(d)
    }

    fn dump_blobs(&self) -> Result<Vec<DumpBlob>> {
        let rows = self.rows(
            "SELECT b.hash, b.size, b.encryption IS NOT NULL, c.size FROM blobs b \
             LEFT JOIN blob_chunks c ON c.blob_hash = b.hash ORDER BY b.hash, c.seq",
            [],
            |r| {
                let blob = DumpBlob {
                    hash: to_hex(&r.col::<Vec<u8>>(0)?),
                    size: unsigned(r.col(1)?, "a content size")?,
                    chunks: Vec::new(),
                    sealed: r.col(2)?,
                };
                let chunk = r.col::<Option<i64>>(3)?.map(|s| unsigned(s, "a chunk size")).transpose()?;
                Ok((blob, chunk))
            },
        )?;
        let mut blobs: Vec<DumpBlob> = Vec::new();
        for (blob, chunk) in rows {
            if blobs.last().is_none_or(|b| b.hash != blob.hash) {
                blobs.push(blob);
            }
            if let (Some(size), Some(last)) = (chunk, blobs.last_mut()) {
                last.chunks.push(size);
            }
        }
        Ok(blobs)
    }

    fn dump_tombstones(&self) -> Result<Vec<DumpTombstone>> {
        self.rows("SELECT id, kind, node_id, version FROM tombstones ORDER BY id", [], |r| {
            Ok(DumpTombstone {
                id: r.col::<Id>(0)?.hex(),
                kind: r.col(1)?,
                node: r.col::<Option<Vec<u8>>>(2)?.as_deref().map(to_hex),
                version: r.col(3)?,
            })
        })
    }

    fn dump_properties(&self) -> Result<Vec<DumpProperty>> {
        self.rows("SELECT key, value FROM container_properties ORDER BY key", [], |r| {
            Ok(DumpProperty { key: r.col(0)?, value: r.col(1)? })
        })
    }

    /// Node properties; text that is not UTF-8 shows U+FFFD (R10), a value of
    /// another type `None`.
    fn dump_node_properties(&self) -> Result<Vec<DumpNodeProperty>> {
        self.rows(
            "SELECT node_id, CAST(key AS BLOB), CASE typeof(value) WHEN 'text' THEN CAST(value AS BLOB) END \
             FROM node_properties ORDER BY node_id, CAST(key AS BLOB)",
            [],
            |r| {
                Ok(DumpNodeProperty {
                    node: to_hex(&r.col::<Vec<u8>>(0)?),
                    key: lossy(r.col::<Vec<u8>>(1)?),
                    value: r.col::<Option<Vec<u8>>>(2)?.map(lossy),
                })
            },
        )
    }

    /// The register of extension tables, text as in `dump_node_properties`.
    fn dump_extension_tables(&self) -> Result<Vec<DumpExtension>> {
        self.rows(
            "SELECT CAST(name AS BLOB), CAST(purpose AS BLOB), CAST(owner AS BLOB), changed_at \
             FROM extension_tables ORDER BY CAST(name AS BLOB)",
            [],
            |r| {
                Ok(DumpExtension {
                    name: lossy(r.col::<Vec<u8>>(0)?),
                    purpose: lossy(r.col::<Vec<u8>>(1)?),
                    owner: r.col::<Option<Vec<u8>>>(2)?.map(lossy),
                    changed_at: r.col(3)?,
                })
            },
        )
    }

    /// The previews; a sealed one's hash only while unlocked.
    fn dump_previews(&self) -> Result<Vec<DumpPreview>> {
        let mut found = Vec::new();
        for p in self.previews_where("ORDER BY node_id, max_px", [])? {
            let size = (p.image.len() - if p.sealed { SEALED_OVERHEAD.min(p.image.len()) } else { 0 }) as u64;
            let hash = if !p.sealed || self.key.is_some() {
                Some(to_hex(&Sha256::digest(self.preview_image(&p)?)))
            } else {
                None
            };
            found.push(DumpPreview {
                node: p.node.hex(),
                max_px: p.max_px,
                media_type: p.media_type,
                hash,
                size,
                created_at: p.created_at,
                sealed: p.sealed,
            });
        }
        Ok(found)
    }

    fn dump_signatures(&self) -> Result<Vec<DumpSignature>> {
        self.rows(
            "SELECT id, scope, version_id, scheme, signer, public_key, payload, created_at FROM signatures ORDER BY id",
            [],
            |r| {
                let payload = r.col::<Option<Vec<u8>>>(6)?.unwrap_or_default();
                Ok(DumpSignature {
                    id: r.col::<Id>(0)?.hex(),
                    scope: r.col(1)?,
                    version: hex_id(r.col(2)?),
                    scheme: r.col(3)?,
                    signer: r.col::<Option<String>>(4)?.filter(|s| !s.is_empty()),
                    public_key: r.col::<Option<Vec<u8>>>(5)?.as_deref().map(to_hex),
                    payload,
                    created_at: r.col(7)?,
                })
            },
        )
    }

    fn dump_keys(&self) -> Result<Vec<DumpKey>> {
        self.rows("SELECT id, key_id, kdf, label, created_at FROM encryption_keys ORDER BY id", [], |r| {
            Ok(DumpKey {
                id: to_hex(&r.col::<Vec<u8>>(0)?),
                key_id: to_hex(&r.col::<Vec<u8>>(1)?),
                kdf: r.col(2)?,
                label: r.col(3)?,
                created_at: r.col(4)?,
            })
        })
    }
}

fn lossy(bytes: Vec<u8>) -> String {
    String::from_utf8_lossy(&bytes).into_owned()
}
