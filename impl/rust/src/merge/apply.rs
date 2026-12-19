//! Writing the merged state over this copy, only what differs.

use std::collections::{HashMap, HashSet};

use crate::container::Inner;
use crate::encryption::{CIPHER, DataKey, SEALED_OVERHEAD, key_if, name_context, open_with};
use crate::error::{Code, Db, Error, Result};
use crate::id::{ContentHash, Id, OptionSql};
use crate::previews::preview_context;
use crate::rows::{RowExt, SqlValue, check_chunk};

use super::compute::{MergeResult, compare_keys};
use super::values::{MBlob, MNode, MVersion, MergeCopy, Side};

/// The triggers that do not hold halfway through a merge (a new file in a
/// folder in the trash, a version for a read-only file); they come back,
/// unchanged, before the transaction ends.
pub(crate) const MERGE_GUARDS: [&str; 8] = [
    "nodes_parent_insert",
    "nodes_parent_update",
    "versions_insert_check",
    "versions_immutable",
    "versions_soft_delete",
    "nodes_head_check",
    "nodes_soft_delete",
    "nodes_hard_delete",
];

impl Inner {
    /// Writes `m` over this copy (`a`), only what differs; new content comes
    /// from `other` (`b`).
    /// The last checks of a merge, after the copies are loaded and `m` is
    /// computed: every trigger a merge suspends is there (the schema check
    /// on open makes sure of it), and the content only `b` has, which is
    /// copied, has the data of every chunk (`CORRUPT`).
    pub(super) fn check_merge_writes(
        &self,
        m: &MergeResult<'_>,
        a: &MergeCopy,
        b: &MergeCopy,
        other: &Inner,
    ) -> Result<()> {
        let guards = self.merge_guards()?.len();
        let all = MERGE_GUARDS.len();
        ensure!(guards == all, Code::Corrupt, "{} of the {all} triggers a merge suspends are missing", all - guards);
        for (hash, blob) in &b.blobs {
            if a.blobs.contains_key(hash) || m.dropped_blobs.contains(hash) {
                continue;
            }
            other.check_chunks_to_copy(hash, blob)?;
        }
        Ok(())
    }

    /// `CORRUPT` unless the chunks of `blob` in this copy can be copied as
    /// they are: numbered from 0 without gaps, each with its data, the data
    /// of an uncompressed chunk as long as its size (plus the sealing's
    /// overhead if sealed), and the sizes adding up to the blob's.
    fn check_chunks_to_copy(&self, hash: &ContentHash, blob: &MBlob) -> Result<()> {
        // what an uncompressed chunk adds to its size; compressed ones are not checked
        let overhead = match (&blob.compression, blob.sealed) {
            (SqlValue::Null, false) => Some(0),
            (SqlValue::Null, true) => Some(SEALED_OVERHEAD as i64),
            _ => None,
        };
        let chunks = self.rows(
            "SELECT seq, size, typeof(data) IN ('blob', 'text'), length(data) FROM blob_chunks \
             WHERE blob_hash = ? ORDER BY seq",
            [hash.sql()],
            |r| Ok((r.col::<i64>(0)?, r.col::<i64>(1)?, r.col::<bool>(2)?, r.col::<Option<i64>>(3)?)),
        )?;
        let mut total: u64 = 0;
        for (expected, (seq, size, has_data, length)) in (0_i64..).zip(chunks) {
            check_chunk(seq, size)?;
            ensure!(seq == expected, Code::Corrupt, "chunk {expected} of {hash} is missing in the other copy");
            ensure!(has_data, Code::Corrupt, "chunk {seq} of {hash} is missing in the other copy");
            let fits = overhead.is_none_or(|o| length == size.checked_add(o));
            ensure!(fits, Code::Corrupt, "chunk {seq} of {hash} is damaged in the other copy");
            total = total.saturating_add(u64::try_from(size).unwrap_or(u64::MAX));
        }
        ensure!(total == blob.size, Code::Corrupt, "the chunks of {hash} in the other copy do not add up to its size");
        Ok(())
    }

    /// The SQL of the triggers a merge suspends.
    fn merge_guards(&self) -> Result<Vec<String>> {
        let placeholders = vec!["?"; MERGE_GUARDS.len()].join(", ");
        self.rows(
            &format!("SELECT sql FROM sqlite_schema WHERE type = 'trigger' AND name IN ({placeholders})"),
            rusqlite::params_from_iter(MERGE_GUARDS),
            |r| r.col::<String>(0),
        )
    }

    /// `key` is the data key the merge works with, if either copy is unlocked.
    pub(super) fn apply_merge(
        &self,
        m: &MergeResult<'_>,
        a: &MergeCopy,
        b: &MergeCopy,
        other: &Inner,
        key: Option<&DataKey>,
    ) -> Result<()> {
        let saved = self.merge_guards()?;
        for g in MERGE_GUARDS {
            self.conn.execute_batch(&format!("DROP TRIGGER IF EXISTS {g}")).db()?;
        }
        self.merge_content(m, a, b, other)?; // first: versions refer to it
        self.merge_node_rows(m, a, key)?;
        for (k, v) in &m.node_properties {
            if a.node_properties.get(k).is_some_and(|x| x.sqlite_cmp(v).is_eq()) {
                continue;
            }
            self.conn
                .prepare_cached("INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)")
                .db()?
                .execute(params![k.0, k.1, v])
                .db()?;
        }
        self.merge_version_rows(m, a)?;
        for hash in &m.dropped_blobs {
            if a.blobs.contains_key(hash) {
                self.conn.prepare_cached("DELETE FROM blobs WHERE hash = ?").db()?.execute([hash.sql()]).db()?;
            }
        }
        self.merge_preview_rows(m, a, key)?;
        self.merge_signature_rows(m, a)?;
        for (k, v) in &m.properties {
            if a.properties.get(k) == Some(v) {
                continue;
            }
            self.conn
                .prepare_cached("INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)")
                .db()?
                .execute([k, v])
                .db()?;
        }
        for (name, e) in &m.extensions {
            if a.extensions.get(name) == Some(e) {
                continue;
            }
            self.conn
                .prepare_cached(
                    "INSERT OR REPLACE INTO extension_tables (name, purpose, owner, changed_at) VALUES (?, ?, ?, ?)",
                )
                .db()?
                .execute(params![name, e.purpose, e.owner, e.changed_at])
                .db()?;
        }
        for (id, k) in &b.keys {
            if let Some(mine) = a.keys.get(id) {
                // the same wrapping: the larger label by bytes wins, so the
                // result is the same in both directions
                if label_order(&k.label, &mine.label) == std::cmp::Ordering::Greater {
                    self.conn
                        .prepare_cached("UPDATE encryption_keys SET label = ? WHERE id = ?")
                        .db()?
                        .execute(params![k.label, k.id])
                        .db()?;
                }
                continue;
            }
            self.conn
                .prepare_cached(
                    "INSERT INTO encryption_keys (id, key_id, kdf, kdf_params, wrapped_key, label, created_at) \
                     VALUES (?, ?, ?, ?, ?, ?, ?)",
                )
                .db()?
                .execute(params![k.id, k.key_id, k.kdf, k.kdf_params, k.wrapped, k.label, k.created_at])
                .db()?;
        }
        self.merge_tombstone_rows(m, a)?;
        for s in saved {
            self.conn.execute_batch(&s).db()?;
        }
        Ok(())
    }

    /// Step 9, content: what only `b` has, copied one chunk at a time and as
    /// stored (sealed, and with its compression).
    fn merge_content(&self, m: &MergeResult<'_>, a: &MergeCopy, b: &MergeCopy, other: &Inner) -> Result<()> {
        for (hash, blob) in &b.blobs {
            if a.blobs.contains_key(hash) || m.dropped_blobs.contains(hash) {
                continue;
            }
            let encryption = blob.sealed.then_some(CIPHER);
            // read as stored, so it fits
            let size = blob.size as i64;
            self.conn
                .prepare_cached("INSERT INTO blobs (hash, size, compression, encryption) VALUES (?, ?, ?, ?)")
                .db()?
                .execute(params![hash, size, blob.compression, encryption])
                .db()?;
            let mut insert = self
                .conn
                .prepare_cached("INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)")
                .db()?;
            let mut stmt = other
                .conn
                .prepare_cached("SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq")
                .db()?;
            let mut rows = stmt.query([hash.sql()]).db()?;
            while let Some(r) = rows.next().db()? {
                let (seq, size): (i64, i64) = (r.col(0)?, r.col(1)?);
                let data: SqlValue = r.col(2)?;
                let Some(data) = data.bytes() else {
                    return Err(Error::Internal(format!("chunk {seq} of {hash} went in the other copy")));
                };
                insert.execute(params![hash, seq, size, data]).db()?;
            }
        }
        Ok(())
    }

    /// Writes steps 3 and 4: nodes. What moves, is renamed, changes its
    /// trash state or goes is first taken out of the unique names
    /// (`deleted_at` -1, with the guards off), so no step trips over them.
    fn merge_node_rows(&self, m: &MergeResult<'_>, a: &MergeCopy, key: Option<&DataKey>) -> Result<()> {
        for n in a.nodes.values() {
            if n.is_root() {
                continue;
            }
            let moves = match m.nodes.get(&n.id) {
                None => true,
                Some(f) => {
                    f.parent != n.parent || f.name != n.name || f.deleted_at != n.deleted_at || f.sealed != n.sealed
                }
            };
            if moves {
                // out of the unique names until its final row is written
                self.conn
                    .prepare_cached("UPDATE nodes SET deleted_at = -1 WHERE id = ?")
                    .db()?
                    .execute([n.id.sql()])
                    .db()?;
            }
        }
        let mut depth: HashMap<Id, usize> = HashMap::new();
        let mut added: Vec<&MNode> = m.nodes.values().filter(|n| !a.nodes.contains_key(&n.id)).collect();
        added.sort_by_cached_key(|n| depth_of(m, &mut depth, n.id));
        for n in added {
            self.conn
                .prepare_cached(
                    "INSERT INTO nodes (id, parent_id, type, name, role, created_at, updated_at, changed_at, deleted_at) \
                     VALUES (?, ?, ?, 'merge', ?, ?, ?, ?, -1)",
                ).db()?
                .execute(params![
                    n.id,
                    n.parent.sql(),
                    n.kind,
                    n.role,
                    n.created_at,
                    n.updated_at,
                    n.changed_at
                ]).db()?;
        }
        for (id, n) in &m.nodes {
            if a.nodes.get(id).is_some_and(|x| n.same_row(x)) {
                continue;
            }
            let (name, mac) = self.stored_merge_name(n, key)?;
            self.conn
                .prepare_cached(
                    "UPDATE nodes SET parent_id = ?, name = ?, name_mac = ?, role = ?, keep_copies = ?, \
                     is_writable = ?, is_deletable = ?, change_count = ?, created_at = ?, updated_at = ?, \
                     changed_at = ?, deleted_at = ? WHERE id = ?",
                )
                .db()?
                .execute(params![
                    n.parent.sql(),
                    name,
                    mac,
                    n.role,
                    n.keep,
                    n.writable,
                    n.deletable,
                    n.change_count,
                    n.created_at,
                    n.updated_at,
                    n.changed_at,
                    n.deleted_at,
                    id
                ])
                .db()?;
        }
        for id in a.nodes.keys() {
            if !m.nodes.contains_key(id) {
                self.conn.prepare_cached("DELETE FROM nodes WHERE id = ?").db()?.execute([id.sql()]).db()?;
            }
        }
        Ok(())
    }

    /// The `name` and `name_mac` to store: the row's own if the name did not
    /// change, else sealed anew or plain; `LOCKED` if it must be sealed anew
    /// without the data key.
    fn stored_merge_name(&self, n: &MNode, key: Option<&DataKey>) -> Result<(SqlValue, Option<Vec<u8>>)> {
        let same = match (&n.stored_name, key) {
            (SqlValue::Text(s), _) => !n.sealed && *s == n.name.as_bytes(),
            (SqlValue::Blob(b), Some(k)) if n.sealed => {
                open_with(&k.seal, &k.id, &name_context(n.id), b).is_some_and(|plain| plain == n.name.as_bytes())
            }
            _ => false,
        };
        if same {
            return Ok((n.stored_name.clone(), n.stored_mac.clone()));
        }
        // a damaged copy: sealed names in a container without keys
        ensure!(key.is_some() || !n.sealed, Code::Locked, "the container is locked");
        self.stored_name(n.id, &n.name, key_if(key, n.sealed)?)
    }

    /// Writes steps 5 to 8: versions and heads. A version string that
    /// changes or goes first becomes one no final string can be (two
    /// numbers), so the unique strings hold; then new versions, parents
    /// first; then the changes; then what goes.
    fn merge_version_rows(&self, m: &MergeResult<'_>, a: &MergeCopy) -> Result<()> {
        // two-part strings are never generated, but a damaged copy may hold some
        let stored: HashSet<&str> =
            a.versions.values().chain(m.versions.values()).map(|v| v.version.as_str()).collect();
        let mut temporary = 0;
        for v in a.versions.values() {
            if m.versions.get(&v.id).is_none_or(|f| f.version != v.version) {
                temporary += 1;
                while stored.contains(format!("1.{temporary}").as_str()) {
                    temporary += 1;
                }
                self.conn
                    .prepare_cached("UPDATE versions SET version = ? WHERE id = ?")
                    .db()?
                    .execute(params![format!("1.{temporary}"), v.id])
                    .db()?;
            }
        }
        let mut added: Vec<&MVersion> = m.versions.values().filter(|v| !a.versions.contains_key(&v.id)).collect();
        added.sort_by(|x, y| compare_keys(x.created_at, x.id, y.created_at, y.id));
        for v in added {
            self.conn
                .prepare_cached(
                    "INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, \
                     created_at, deleted_at) VALUES (?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)",
                ).db()?
                .execute(params![
                    v.id,
                    v.node,
                    v.version,
                    v.hash,
                    v.media_type,
                    v.raw_comment,
                    v.raw_created_by,
                    v.created_at,
                    v.deleted_at
                ]).db()?;
        }
        for (id, v) in &m.versions {
            if a.versions.get(id).is_some_and(|x| v.same_row(x)) {
                continue;
            }
            self.conn
                .prepare_cached(
                    "UPDATE versions SET parent_id = ?, version = ?, blob_hash = ?, comment = ?, created_by = ?, \
                     deleted_at = ? WHERE id = ?",
                )
                .db()?
                .execute(params![v.parent.sql(), v.version, v.hash, v.raw_comment, v.raw_created_by, v.deleted_at, id])
                .db()?;
        }
        for (id, n) in &m.nodes {
            let old = a.nodes.get(id).and_then(|x| x.head);
            if n.is_file() && n.head != old {
                self.conn
                    .prepare_cached("UPDATE nodes SET head_version_id = ? WHERE id = ?")
                    .db()?
                    .execute(params![n.head.sql(), id])
                    .db()?;
            }
        }
        let gone: Vec<Id> = a.versions.keys().filter(|id| !m.versions.contains_key(id)).copied().collect();
        for id in &gone {
            self.conn
                .prepare_cached("UPDATE versions SET parent_id = NULL WHERE id = ?")
                .db()?
                .execute([id.sql()])
                .db()?;
        }
        for id in &gone {
            self.conn.prepare_cached("DELETE FROM versions WHERE id = ?").db()?.execute([id.sql()]).db()?;
        }
        Ok(())
    }

    /// Writes step 9, previews: what differs from this copy's; previews of
    /// sealed content are sealed.
    fn merge_preview_rows(&self, m: &MergeResult<'_>, a: &MergeCopy, key: Option<&DataKey>) -> Result<()> {
        let mut keep = HashSet::new();
        for p in &m.previews {
            let k = (p.node, p.max_px);
            keep.insert(k);
            if a.previews.contains_key(&k) && p.side == Side::A && p.sealed == p.raw_sealed {
                continue;
            }
            let mut data = p.raw_data.clone();
            let mut encryption = None;
            if p.sealed {
                encryption = Some(CIPHER);
                if !p.raw_sealed {
                    let key =
                        key.ok_or_else(|| Error::Internal("a sealed preview was planned without the key".into()))?;
                    data = self.seal_for(key, &preview_context(p.node, p.max_px), &p.image)?;
                }
            }
            self.conn
                .prepare_cached(
                    "INSERT OR REPLACE INTO previews (node_id, max_px, media_type, encryption, data, created_at) \
                     VALUES (?, ?, ?, ?, ?, ?)",
                )
                .db()?
                .execute(params![p.node, p.max_px, p.media_type, encryption, data, p.created_at])
                .db()?;
        }
        for k in a.previews.keys() {
            if !keep.contains(k) {
                self.conn
                    .prepare_cached("DELETE FROM previews WHERE node_id = ? AND max_px = ?")
                    .db()?
                    .execute(params![k.0, k.1])
                    .db()?;
            }
        }
        Ok(())
    }

    fn merge_signature_rows(&self, m: &MergeResult<'_>, a: &MergeCopy) -> Result<()> {
        for id in a.signatures.keys() {
            if !m.signatures.contains_key(id) {
                self.conn.prepare_cached("DELETE FROM signatures WHERE id = ?").db()?.execute([id.sql()]).db()?;
            }
        }
        for (id, g) in &m.signatures {
            if g.side == Side::A {
                continue;
            }
            if a.signatures.contains_key(id) {
                // this copy's row of the same signature
                self.conn.prepare_cached("DELETE FROM signatures WHERE id = ?").db()?.execute([id.sql()]).db()?;
            }
            self.conn
                .prepare_cached(
                    "INSERT INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, \
                     created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                )
                .db()?
                .execute(params![
                    id,
                    g.scope,
                    g.version.sql(),
                    g.scheme,
                    g.signer,
                    g.public_key,
                    g.raw_payload,
                    g.signature,
                    g.created_at
                ])
                .db()?;
        }
        Ok(())
    }

    /// Writes step 2, tombstones: those this copy does not have as they are.
    /// Removing nodes and versions above wrote tombstones too (a trigger),
    /// possibly with a temporary version string; those are written again
    /// here.
    fn merge_tombstone_rows(&self, m: &MergeResult<'_>, a: &MergeCopy) -> Result<()> {
        for t in &m.tombstones {
            match t.node {
                None if a.node_tombstones.contains(&t.id) => continue,
                Some(_) if a.version_tombstones.get(&t.id) == Some(t) => continue,
                _ => {}
            }
            let (kind, version) = match t.node {
                None => ("node", None),
                Some(_) => ("version", Some(t.version.as_str())),
            };
            self.conn
                .prepare_cached("INSERT OR REPLACE INTO tombstones (id, kind, node_id, version) VALUES (?, ?, ?, ?)")
                .db()?
                .execute(params![t.id, kind, t.node.sql(), version])
                .db()?;
        }
        Ok(())
    }
}

/// The depth of a merged node: 0 for the root, a parent that is gone counts
/// as one level. It climbs with a loop, not by recursion, and remembers
/// every depth it finds; the merged tree has no cycles and no node deeper
/// than the limit, but a loop costs nothing.
fn depth_of(m: &MergeResult<'_>, depth: &mut HashMap<Id, usize>, id: Id) -> usize {
    let mut chain = Vec::new();
    let mut at = id;
    let mut d = loop {
        if let Some(&d) = depth.get(&at) {
            break d;
        }
        chain.push(at);
        match m.nodes.get(&at).and_then(|n| n.parent) {
            Some(p) if m.nodes.contains_key(&p) && chain.len() <= m.nodes.len() => at = p,
            Some(_) => break 0, // its parent is gone: the top counts as level 1
            None => {
                chain.pop();
                depth.insert(at, 0);
                break 0;
            }
        }
    };
    for &x in chain.iter().rev() {
        d += 1;
        depth.insert(x, d);
    }
    depth.get(&id).copied().unwrap_or(d)
}

/// The order of two key labels: no label first, then text by its bytes.
fn label_order(x: &SqlValue, y: &SqlValue) -> std::cmp::Ordering {
    x.bytes().cmp(&y.bytes())
}
