//! Copies of a file or a folder (SPECIFICATION 2.12). The checks, and their order,
//! follow `spec/Amqhora/Copy.lean`.

use std::collections::{HashMap, HashSet};

use rusqlite::params;

use crate::container::{Container, Inner};
use crate::error::{Code, Error, Result, fail};
use crate::id::Id;
use crate::node::Node;
use crate::validation::{MAX_DEPTH, check_name};

/// One node of a copy with its new ID and, for a file with content, its new
/// version's ID.
struct Copied {
    node: Node,
    id: Id,
    version: Option<Id>,
}

impl Container {
    /// Copies a file, or a folder with everything in it, into the folder
    /// `into` under its own name, and returns the copy's ID.
    ///
    /// A copy is new: new IDs and no history. A file's copy has one version,
    /// `1`, with the content and media type of the current version and no
    /// comment or author; a file without content stays without. Flags,
    /// `keep_copies`, the node's role and app properties, sealed names and
    /// previews are copied; older versions, soft-deleted nodes and signatures
    /// are not. Sealed names and previews are sealed again for their copies,
    /// which needs the container unlocked.
    pub fn copy(&self, id: Id, into: Id) -> Result<Id> {
        self.copy_impl(id, into, None)
    }

    /// [`Container::copy`] under a new name.
    pub fn copy_as(&self, id: Id, into: Id, name: &str) -> Result<Id> {
        self.copy_impl(id, into, Some(name))
    }

    fn copy_impl(&self, id: Id, into: Id, name: Option<&str>) -> Result<Id> {
        self.change(|i, now| {
            let plan = i.check_copy(id, into, name)?;
            let new_ids: HashMap<Id, Id> = plan.iter().map(|e| (e.node.id, e.id)).collect();
            for e in &plan {
                let (parent, new_name) = if e.node.id == id {
                    (into, name.unwrap_or(e.node.name_or_empty()))
                } else {
                    let new_parent = e.node.parent.and_then(|old| new_ids.get(&old));
                    let parent = *new_parent.ok_or_else(|| Error::Internal("a copied node lost its parent".into()))?;
                    (parent, e.node.name_or_empty())
                };
                i.copy_node(e, parent, new_name, now)?;
            }
            Ok(plan[0].id)
        })
    }
}

impl Inner {
    /// Runs the checks of a copy of `id` into the folder `into`, in the order
    /// of the specification, and returns its plan with the new IDs.
    fn check_copy(&self, id: Id, into: Id, name: Option<&str>) -> Result<Vec<Copied>> {
        let n = self.existing(id)?;
        if n.is_root() {
            return Err(fail(Code::IsRoot, "the root cannot be copied"));
        }
        let p = self.existing(into)?;
        if p.is_file() {
            return Err(fail(Code::NotAFolder, format!("node {into} is a file")));
        }
        // the order of the specification: a node, then its new version's ID
        let mut plan = Vec::new();
        let mut fresh = Vec::new();
        for m in self.copy_plan(id)? {
            let new = self.ids.next_id();
            fresh.push(new);
            let version = m.head.map(|_| self.ids.next_id());
            fresh.extend(version);
            plan.push(Copied { node: m, id: new, version });
        }
        self.check_fresh(&fresh)?;
        if let Some(name) = name {
            check_name(name)?;
        }
        for t in [id, into] {
            if self.in_trash(t)? {
                return Err(fail(Code::InTrash, "the node or the folder is in the trash"));
            }
        }
        let top = plan[0].id;
        if self.copy_needs_key(&plan)? {
            self.require_key()?;
        }
        self.key_for_name(false, into, n.name_sealed, top)?;
        let (plain, mac) = match name {
            Some(name) => (Some(name.to_owned()), self.name_mac(name)),
            None => self.own_name(&n),
        };
        if self.name_taken(into, plain.as_deref(), mac.as_deref(), top)? {
            return Err(fail(Code::NameTaken, format!("the name exists in {into}")));
        }
        if self.depth(into)? + 1 + plan_height(&plan) > MAX_DEPTH {
            return Err(fail(Code::NestedTooDeep, format!("the copy would be more than {MAX_DEPTH} levels deep")));
        }
        Ok(plan)
    }

    /// Whether a copy plan holds a sealed name or a sealed preview, which are
    /// sealed again for their copies.
    fn copy_needs_key(&self, plan: &[Copied]) -> Result<bool> {
        for e in plan {
            if e.node.name_sealed
                || self.flag(
                    "SELECT EXISTS (SELECT 1 FROM previews WHERE node_id = ? AND encryption IS NOT NULL)",
                    [e.node.id],
                )?
            {
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// Writes the copy of one node of a plan into `parent` as `name`: its
    /// row, its new version, its flags, app properties and previews.
    fn copy_node(&self, e: &Copied, parent: Id, name: &str, now: i64) -> Result<()> {
        let m = &e.node;
        let (value, mac) = self.stored_name(e.id, name, m.name_sealed)?;
        self.conn
            .prepare_cached(
                "INSERT INTO nodes (id, parent_id, type, name, name_mac, role, keep_copies, is_deletable, created_at, \
                 updated_at, changed_at) \
                 SELECT ?, ?, type, ?, ?, role, keep_copies, is_deletable, ?, ?, ? FROM nodes WHERE id = ?",
            )?
            .execute(params![e.id, parent, value, mac, now, now, now, m.id])?;
        if let (Some(version), Some(head)) = (e.version, m.head) {
            self.conn
                .prepare_cached(
                    "INSERT INTO versions (id, node_id, version, blob_hash, media_type, created_at) \
                     SELECT ?, ?, '1', blob_hash, media_type, ? FROM versions WHERE id = ?",
                )?
                .execute(params![version, e.id, now, head])?;
            self.conn.prepare_cached("UPDATE nodes SET head_version_id = ? WHERE id = ?")?.execute([version, e.id])?;
        }
        // after the version: a read-only file takes none
        if !m.is_writable {
            self.conn.prepare_cached("UPDATE nodes SET is_writable = 0 WHERE id = ?")?.execute([e.id])?;
        }
        self.conn
            .prepare_cached(
                "INSERT INTO node_properties (node_id, key, value) SELECT ?, key, value FROM node_properties \
                 WHERE node_id = ?",
            )?
            .execute([e.id, m.id])?;
        for q in self.preview_rows(m.id)? {
            let image = self.preview_image(&q)?;
            self.insert_preview(e.id, q.max_px, &q.media_type, &image, q.sealed, now)?;
        }
        Ok(())
    }

    /// What a copy of `id` copies: the node and everything below it that is
    /// not soft-deleted, a folder before what is inside it, children by ID.
    /// It walks with a stack of its own, not by recursion: a damaged file can
    /// hold a tree of any depth, which the depth check rejects only once the
    /// plan is made. A node reached twice is a cycle (`CORRUPT`).
    fn copy_plan(&self, id: Id) -> Result<Vec<Node>> {
        let mut plan = Vec::new();
        let mut seen = HashSet::new();
        let mut todo = vec![id];
        while let Some(next) = todo.pop() {
            if !seen.insert(next) {
                return Err(fail(Code::Corrupt, format!("node {next} is inside itself")));
            }
            plan.push(self.existing(next)?);
            let children =
                self.select_ids("SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL ORDER BY id", [next])?;
            // the first child on top: the plan lists children by ID
            todo.extend(children.into_iter().rev());
        }
        Ok(plan)
    }

    /// Checks new IDs: `ID_TAKEN` if one is in use or two are the same,
    /// `HARD_DELETED` if one belonged to a purged node or version.
    fn check_fresh(&self, fresh: &[Id]) -> Result<()> {
        let mut seen = HashSet::new();
        for id in fresh {
            if !seen.insert(id) {
                return Err(fail(Code::IdTaken, format!("ID {id} is used twice")));
            }
        }
        for &id in fresh {
            if self.id_used(id)? {
                return Err(fail(Code::IdTaken, format!("ID {id} is in use")));
            }
        }
        for &id in fresh {
            if self.id_buried(id)? {
                return Err(fail(Code::HardDeleted, format!("ID {id} belonged to a purged node or version")));
            }
        }
        Ok(())
    }
}

/// How many levels a copy plan has below its first node: only what is
/// copied counts, soft-deleted nodes below stay behind.
fn plan_height(plan: &[Copied]) -> i64 {
    let mut level: HashMap<Id, i64> = HashMap::from([(plan[0].node.id, 0)]);
    let mut height = 0;
    for e in &plan[1..] {
        let l = e.node.parent.and_then(|p| level.get(&p).copied()).unwrap_or(0) + 1;
        level.insert(e.node.id, l);
        height = height.max(l);
    }
    height
}
