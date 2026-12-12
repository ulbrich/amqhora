//! Reading one copy for a merge, inside a transaction the caller runs.

use crate::container::Inner;
use crate::error::{Db, Result};
use crate::id::Id;
use crate::previews::preview_context;
use crate::rows::{RowExt, SqlValue, blob, unsigned, version_context};

use super::values::{MBlob, MExtension, MKey, MNode, MPreview, MSignature, MTombstone, MVersion, MergeCopy, Side};

impl Inner {
    /// Reads this copy with its key, inside a transaction the caller runs.
    pub(super) fn load_merge_copy(&self) -> Result<MergeCopy> {
        let mut m = MergeCopy::default();
        self.load_nodes(&mut m)?;
        self.load_versions(&mut m)?;
        self.load_tombstones(&mut m)?;
        self.load_blobs(&mut m)?;
        self.load_previews(&mut m)?;
        self.load_signatures(&mut m)?;
        self.load_properties(&mut m)?;
        Ok(m)
    }

    fn load_nodes(&self, m: &mut MergeCopy) -> Result<()> {
        let nodes = self.rows(
            "SELECT id, parent_id, type, name, name_mac, role, head_version_id, is_writable, is_deletable, \
             keep_copies, change_count, created_at, updated_at, changed_at, deleted_at FROM nodes",
            [],
            |r| {
                let id: Id = r.col(0)?;
                let (name, sealed) = self.open_name(id, r.get_ref(3).db()?)?;
                Ok(MNode {
                    id,
                    parent: r.col(1)?,
                    kind: r.col(2)?,
                    name: name.unwrap_or_default(),
                    sealed,
                    head: r.col(6)?,
                    writable: r.col(7)?,
                    deletable: r.col(8)?,
                    keep: r.col(9)?,
                    change_count: r.col(10)?,
                    created_at: r.col(11)?,
                    updated_at: r.col(12)?,
                    changed_at: r.col(13)?,
                    deleted_at: r.col(14)?,
                    stored_name: r.col(3)?,
                    stored_mac: r.col::<SqlValue>(4)?.bytes().map(<[u8]>::to_vec),
                    role: r.col(5)?,
                })
            },
        )?;
        m.nodes.extend(nodes.into_iter().map(|n| (n.id, n)));
        Ok(())
    }

    fn load_versions(&self, m: &mut MergeCopy) -> Result<()> {
        let versions = self.rows(
            "SELECT v.id, v.node_id, v.parent_id, v.version, v.blob_hash, v.media_type, v.comment, v.created_by, \
             v.created_at, v.deleted_at, b.size, b.encryption IS NOT NULL \
             FROM versions v JOIN blobs b ON b.hash = v.blob_hash",
            [],
            |r| {
                let id: Id = r.col(0)?;
                let (comment, _) = self.open_text(&version_context("comment", id), r.get_ref(6).db()?)?;
                let (created_by, _) = self.open_text(&version_context("created_by", id), r.get_ref(7).db()?)?;
                Ok(MVersion {
                    id,
                    node: r.col(1)?,
                    parent: r.col(2)?,
                    version: r.col(3)?,
                    hash: r.col(4)?,
                    size: unsigned(r.col(10)?, "a content size")?,
                    media_type: r.col(5)?,
                    comment: comment.unwrap_or_default(),
                    created_by: created_by.unwrap_or_default(),
                    raw_comment: r.col(6)?,
                    raw_created_by: r.col(7)?,
                    created_at: r.col(8)?,
                    deleted_at: r.col(9)?,
                    sealed: r.col(11)?,
                })
            },
        )?;
        m.versions.extend(versions.into_iter().map(|v| (v.id, v)));
        Ok(())
    }

    fn load_tombstones(&self, m: &mut MergeCopy) -> Result<()> {
        let tombstones = self.rows("SELECT id, kind, node_id, version FROM tombstones", [], |r| {
            Ok((r.col::<Id>(0)?, r.col::<String>(1)?, r.col::<Option<Id>>(2)?, r.col::<Option<String>>(3)?))
        })?;
        for (id, kind, node, version) in tombstones {
            if kind == "node" {
                m.node_tombstones.insert(id);
                continue;
            }
            m.version_tombstones.insert(id, MTombstone { id, node, version: version.unwrap_or_default() });
        }
        Ok(())
    }

    fn load_blobs(&self, m: &mut MergeCopy) -> Result<()> {
        let blobs = self.rows("SELECT hash, size, compression, encryption IS NOT NULL FROM blobs", [], |r| {
            let blob =
                MBlob { size: unsigned(r.col(1)?, "a content size")?, compression: r.col(2)?, sealed: r.col(3)? };
            Ok((r.col(0)?, blob))
        })?;
        m.blobs.extend(blobs);
        Ok(())
    }

    fn load_previews(&self, m: &mut MergeCopy) -> Result<()> {
        let previews = self.rows(
            "SELECT node_id, max_px, media_type, encryption IS NOT NULL, data, created_at FROM previews",
            [],
            |r| {
                let (node, max_px, sealed): (Id, u32, bool) = (r.col(0)?, r.col(1)?, r.col(3)?);
                let raw_data = blob(r.get_ref(4).db()?)?.to_vec();
                let image =
                    if sealed { self.open(&preview_context(node, max_px), &raw_data)? } else { raw_data.clone() };
                Ok(MPreview {
                    node,
                    max_px,
                    media_type: r.col(2)?,
                    image,
                    created_at: r.col(5)?,
                    sealed,
                    side: Side::A,
                    raw_data,
                    raw_sealed: sealed,
                })
            },
        )?;
        m.previews.extend(previews.into_iter().map(|p| ((p.node, p.max_px), p)));
        Ok(())
    }

    fn load_signatures(&self, m: &mut MergeCopy) -> Result<()> {
        let signatures = self.rows(
            "SELECT id, scope, version_id, scheme, signer, public_key, payload, signature, created_at FROM signatures",
            [],
            |r| {
                let raw_payload: Vec<u8> = r.col::<SqlValue>(6)?.bytes().unwrap_or_default().to_vec();
                // otherwise it matches no version: the merge removes it (unsigned)
                let payload = std::str::from_utf8(&raw_payload).is_ok().then(|| raw_payload.clone());
                let signature = MSignature {
                    version: r.col(2)?,
                    payload,
                    scope: r.col(1)?,
                    scheme: r.col(3)?,
                    signer: r.col(4)?,
                    public_key: r.col(5)?,
                    raw_payload,
                    signature: r.col::<SqlValue>(7)?.bytes().unwrap_or_default().to_vec(),
                    created_at: r.col(8)?,
                    side: Side::A,
                };
                Ok((r.col::<Id>(0)?, signature))
            },
        )?;
        m.signatures.extend(signatures);
        Ok(())
    }

    /// The app properties of the container and of nodes, and the key wrappings.
    fn load_properties(&self, m: &mut MergeCopy) -> Result<()> {
        let properties = self.rows("SELECT key, value FROM container_properties", [], |r| {
            Ok((r.col::<String>(0)?, r.col::<String>(1)?))
        })?;
        m.properties.extend(properties);
        let node_properties = self.rows("SELECT node_id, key, value FROM node_properties", [], |r| {
            Ok(((r.col::<Id>(0)?, r.col::<String>(1)?), r.col::<SqlValue>(2)?))
        })?;
        m.node_properties.extend(node_properties);
        let extensions = self.rows("SELECT name, purpose, owner, changed_at FROM extension_tables", [], |r| {
            Ok((r.col::<String>(0)?, MExtension { purpose: r.col(1)?, owner: r.col(2)?, changed_at: r.col(3)? }))
        })?;
        m.extensions.extend(extensions);
        let keys = self.rows(
            "SELECT id, key_id, kdf, kdf_params, wrapped_key, label, created_at FROM encryption_keys",
            [],
            |r| {
                let key = MKey {
                    id: r.col(0)?,
                    key_id: r.col(1)?,
                    kdf: r.col(2)?,
                    kdf_params: r.col(3)?,
                    wrapped: r.col(4)?,
                    label: r.col(5)?,
                    created_at: r.col(6)?,
                };
                Ok((r.col::<Id>(0)?, key))
            },
        )?;
        m.keys.extend(keys);
        Ok(())
    }
}

impl MergeCopy {
    /// Marks the rows that carry their copy as coming from the other copy.
    pub(super) fn into_other(mut self) -> MergeCopy {
        for p in self.previews.values_mut() {
            p.side = Side::B;
        }
        for g in self.signatures.values_mut() {
            g.side = Side::B;
        }
        self
    }
}
