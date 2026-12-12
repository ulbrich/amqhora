//! Copies of a file or a folder (SPECIFICATION 2.12). The checks, and their order,
//! follow `spec/Amqhora/Copy.lean`.

use std::collections::{HashMap, HashSet};

use crate::container::{Container, Inner};
use crate::encryption::{DataKey, key_if};
use crate::error::{Code, Db, Error, Result, fail};
use crate::id::Id;
use crate::node::Node;
use crate::previews::Preview;
use crate::validation::{MAX_DEPTH, valid_name};

/// One node of a copy with its new ID and, for a file with content, its new
/// version's ID, and its previews' plain images.
struct Copied {
    node: Node,
    id: Id,
    version: Option<Id>,
    previews: Vec<(Preview, Vec<u8>)>,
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
            let nodes = i.check_copy_source(id, into)?;
            // the new IDs, as many as the copy needs: a node, then its new
            // version's
            let mut fresh = Vec::new();
            for m in &nodes {
                fresh.push(i.ids.next_id());
                if m.head.is_some() {
                    fresh.push(i.ids.next_id());
                }
            }
            let (plan, key) = i.check_copy(nodes, &fresh, into, name)?;
            i.apply_copy(&plan, key, into, name, now)
        })
    }
}

impl Inner {
    /// The first checks of a copy of `id` into the folder `into`, in the
    /// order of SPECIFICATION 3.3, `copy`; returns what is copied, which
    /// says how many new IDs the copy needs. [`Inner::check_copy`] has the
    /// rest.
    fn check_copy_source(&self, id: Id, into: Id) -> Result<Vec<Node>> {
        let n = need!(self.find(id)?, Code::NotFound, @id, "no node {id}");
        ensure!(!n.is_root(), Code::IsRoot, @id, "the root cannot be copied");
        let p = need!(self.find(into)?, Code::NotFound, @into, "no node {into}");
        ensure!(!p.is_file(), Code::NotAFolder, @into, "node {into} is a file");
        self.copy_plan(id) // CORRUPT
    }

    /// The other checks of a copy, after [`Inner::check_copy_source`], with
    /// the new IDs `fresh` (a node, then its new version's), in the order of
    /// SPECIFICATION 3.3, `copy`; returns the plan with the new IDs, and the
    /// data key if the copy seals anything.
    fn check_copy(
        &self,
        nodes: Vec<Node>,
        fresh: &[Id],
        into: Id,
        name: Option<&str>,
    ) -> Result<(Vec<Copied>, Option<&DataKey>)> {
        let mut ids = fresh.iter().copied();
        let mut plan = Vec::new();
        for m in nodes {
            let id = ids.next().ok_or_else(|| Error::Internal("too few new IDs".into()))?;
            let version = m.head.and_then(|_| ids.next());
            plan.push(Copied { node: m, id, version, previews: Vec::new() });
        }
        let mut seen = HashSet::new();
        for &new in fresh {
            ensure!(seen.insert(new), Code::IdTaken, @new, "ID {new} is used twice");
        }
        for &new in fresh {
            ensure!(!self.id_used(new)?, Code::IdTaken, @new, "ID {new} is in use");
        }
        for &new in fresh {
            ensure!(!self.id_buried(new)?, Code::HardDeleted, @new, "ID {new} belonged to a purged node or version");
        }
        let n = &plan[0].node;
        if let Some(name) = name {
            ensure!(valid_name(name), Code::InvalidName, "invalid name ({} UTF-8 bytes)", name.len());
        }
        ensure!(!self.in_trash(n.id)?, Code::InTrash, @n.id, "the node is in the trash");
        ensure!(!self.in_trash(into)?, Code::InTrash, @into, "the folder is in the trash");
        let top = plan[0].id;
        let key = if self.copy_needs_key(&plan)? || self.mixed_names(into, n.name_sealed, top)? {
            Some(self.require_key()?) // NOT_ENCRYPTED, LOCKED
        } else {
            None
        };
        let (plain, mac) = match name {
            Some(name) => (Some(name.to_owned()), self.name_mac(name)),
            None => self.own_name(n),
        };
        let taken = self.name_taken(into, plain.as_deref(), mac.as_deref(), top)?;
        ensure!(!taken, Code::NameTaken, @into, "the name exists in {into}");
        let depth = self.depth(into)? + 1 + plan_height(&plan);
        ensure!(depth <= MAX_DEPTH, Code::NestedTooDeep, @into, "the copy would be more than {MAX_DEPTH} levels deep");
        // the previews, opened: a sealed one that does not open is CORRUPT
        for e in &mut plan {
            for q in self.preview_rows(e.node.id)? {
                let image = self.preview_image(&q)?;
                e.previews.push((q, image));
            }
        }
        Ok((plan, key))
    }

    /// Whether a copy plan holds a sealed name or a sealed preview, which are
    /// sealed again for their copies.
    fn copy_needs_key(&self, plan: &[Copied]) -> Result<bool> {
        for e in plan {
            if e.node.name_sealed
                || self.flag(
                    "SELECT EXISTS (SELECT 1 FROM previews WHERE node_id = ? AND encryption IS NOT NULL)",
                    [e.node.id.sql()],
                )?
            {
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// Writes a copy [`Inner::check_copy`] planned, node by node, and
    /// returns the copy's ID.
    fn apply_copy(&self, plan: &[Copied], key: Option<&DataKey>, into: Id, name: Option<&str>, now: i64) -> Result<Id> {
        let new_ids: HashMap<Id, Id> = plan.iter().map(|e| (e.node.id, e.id)).collect();
        for (k, e) in plan.iter().enumerate() {
            let (parent, new_name) = if k == 0 {
                (into, name.unwrap_or(e.node.name_or_empty()))
            } else {
                let new_parent = e.node.parent.and_then(|old| new_ids.get(&old));
                let parent = *new_parent.ok_or_else(|| Error::Internal("a copied node lost its parent".into()))?;
                (parent, e.node.name_or_empty())
            };
            self.copy_node(e, key, parent, new_name, now)?;
        }
        Ok(plan[0].id)
    }

    /// Writes the copy of one node of a plan into `parent` as `name`: its
    /// row, its new version, its flags, app properties and previews. Draws
    /// the nonces of a sealed name, then of sealed previews.
    fn copy_node(&self, e: &Copied, key: Option<&DataKey>, parent: Id, name: &str, now: i64) -> Result<()> {
        let m = &e.node;
        let (value, mac) = self.stored_name(e.id, name, key_if(key, m.name_sealed)?)?;
        self.conn
            .prepare_cached(
                "INSERT INTO nodes (id, parent_id, type, name, name_mac, role, keep_copies, is_deletable, created_at, \
                 updated_at, changed_at) \
                 SELECT ?, ?, type, ?, ?, role, keep_copies, is_deletable, ?, ?, ? FROM nodes WHERE id = ?",
            )
            .db()?
            .execute(params![e.id, parent, value, mac, now, now, now, m.id])
            .db()?;
        if let (Some(version), Some(head)) = (e.version, m.head) {
            self.conn
                .prepare_cached(
                    "INSERT INTO versions (id, node_id, version, blob_hash, media_type, created_at) \
                     SELECT ?, ?, '1', blob_hash, media_type, ? FROM versions WHERE id = ?",
                )
                .db()?
                .execute(params![version, e.id, now, head])
                .db()?;
            self.conn
                .prepare_cached("UPDATE nodes SET head_version_id = ? WHERE id = ?")
                .db()?
                .execute([version.sql(), e.id.sql()])
                .db()?;
        }
        // after the version: a read-only file takes none
        if !m.is_writable {
            self.conn
                .prepare_cached("UPDATE nodes SET is_writable = 0 WHERE id = ?")
                .db()?
                .execute([e.id.sql()])
                .db()?;
        }
        self.conn
            .prepare_cached(
                "INSERT INTO node_properties (node_id, key, value) SELECT ?, key, value FROM node_properties \
                 WHERE node_id = ?",
            )
            .db()?
            .execute([e.id.sql(), m.id.sql()])
            .db()?;
        for (q, image) in &e.previews {
            self.insert_preview(e.id, q.max_px, &q.media_type, image, key_if(key, q.sealed)?, now)?;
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
            let children = self.select_ids(
                "SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL ORDER BY id",
                [next.sql()],
            )?;
            // the first child on top: the plan lists children by ID
            todo.extend(children.into_iter().rev());
        }
        Ok(plan)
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
