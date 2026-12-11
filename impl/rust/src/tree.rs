//! Reading and changing the tree. The checks, and their order, follow
//! `spec/Amqhora/Tree.lean` (SPECIFICATION 3.3).

use rusqlite::{ToSql, params};

use crate::container::{Container, Inner};
use crate::encryption::seal_context;
use crate::error::{Code, Result, fail};
use crate::groups::Trash;
use crate::id::Id;
use crate::node::{Kind, Node};
use crate::options::NodeOptions;
use crate::rows::{COUNT_CHANGE, NODE_SELECT, RowExt, SqlValue};
use crate::validation::{MAX_DEPTH, check_name};

impl Container {
    // -----------------------------------------------------------------------
    // Reading the tree

    /// The root folder.
    pub fn root(&self) -> Result<Node> {
        self.node(Id::ROOT)
    }

    /// The node with this ID, also if it is in the trash; `NOT_FOUND` for an
    /// unknown ID.
    pub fn node(&self, id: Id) -> Result<Node> {
        self.guard().existing(id)
    }

    /// The nodes directly inside `parent` that are not soft-deleted, sorted by
    /// name (byte order; sealed names read as empty while locked), then ID.
    /// `NOT_FOUND` for an unknown parent.
    pub fn children(&self, parent: Id) -> Result<Vec<Node>> {
        self.view(|i| i.sorted_children(parent, " AND deleted_at IS NULL"))
    }

    /// [`Container::children`] including soft-deleted nodes.
    pub fn all_children(&self, parent: Id) -> Result<Vec<Node>> {
        self.view(|i| i.sorted_children(parent, ""))
    }

    /// The node at a `/`-separated path from the root, e.g.
    /// `Docs/readme.md`. Only nodes outside the trash are found; the empty
    /// path is the root, and empty parts are skipped (`/Docs//readme.md` is
    /// `Docs/readme.md`). `NOT_FOUND` if there is no such node, `LOCKED` if
    /// it could be one with a sealed name.
    pub fn node_at(&self, path: &str) -> Result<Node> {
        self.view(|i| {
            let mut current = i.existing(Id::ROOT)?;
            for name in path.split('/').filter(|n| !n.is_empty()) {
                let found = i.nodes(
                    &format!(
                        "{NODE_SELECT} WHERE parent_id = ? AND deleted_at IS NULL AND \
                         ((typeof(name) = 'text' AND name = ?) OR name_mac = ?)"
                    ),
                    params![current.id, name, i.name_mac(name)],
                )?;
                let Some(next) = found.into_iter().next() else {
                    if i.key.is_none()
                        && i.flag(
                            "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL \
                             AND typeof(name) = 'blob')",
                            [current.id],
                        )?
                    {
                        return Err(fail(Code::Locked, "the container is locked"));
                    }
                    return Err(fail(Code::NotFound, format!("no node of that name in {}", current.id)));
                };
                current = next;
            }
            Ok(current)
        })
    }

    /// The node's role: what it means to the app, such as `main-document`
    /// (the column `nodes.role`, which the format copies but does not
    /// interpret); `None` if it has none. `NOT_FOUND` for an unknown ID,
    /// `CORRUPT` for a role that is not text.
    pub fn role(&self, id: Id) -> Result<Option<String>> {
        self.view(|i| {
            i.existing(id)?;
            let mut stmt = i.conn.prepare_cached("SELECT role FROM nodes WHERE id = ?")?;
            let mut rows = stmt.query([id])?;
            let row = rows.next()?.ok_or_else(|| fail(Code::NotFound, format!("no node {id}")))?;
            row.col(0)
        })
    }

    /// The `/`-separated path of a node from the root, e.g. `Docs/readme.md`;
    /// empty for the root. `NOT_FOUND` for an unknown ID, `LOCKED` for a path
    /// with a sealed name while locked, `CORRUPT` when the chain of parents
    /// does not reach the root within 255 names (a loop or a too-deep chain).
    pub fn path_of(&self, id: Id) -> Result<String> {
        self.view(|i| {
            let mut names = Vec::new();
            let mut n = i.existing(id)?;
            while !n.is_root() {
                // a chain of parents longer than the deepest a node may be is
                // damage, also one that loops
                let parent = match n.parent {
                    Some(p) if (names.len() as i64) < MAX_DEPTH => p,
                    _ => {
                        return Err(fail(Code::Corrupt, format!("node {id} is more than {MAX_DEPTH} levels deep")));
                    }
                };
                if n.name_sealed && i.key.is_none() {
                    return Err(fail(Code::Locked, "the path has a sealed name"));
                }
                names.push(n.name.unwrap_or_default());
                n = i.existing(parent)?;
            }
            names.reverse();
            Ok(names.join("/"))
        })
    }

    // -----------------------------------------------------------------------
    // Changing the tree

    /// Creates a folder in `parent` and returns its ID.
    pub fn create_folder(&self, parent: Id, name: &str) -> Result<Id> {
        self.create_folder_with(parent, name, NodeOptions::default())
    }

    /// [`Container::create_folder`] with options.
    pub fn create_folder_with(&self, parent: Id, name: &str, options: NodeOptions) -> Result<Id> {
        self.insert_new(|i, id, now| i.create_body(Kind::Folder, parent, name, options.sealed_name, id, now))
    }

    /// Creates a file without content in `parent` and returns its ID;
    /// [`Container::write`] adds content.
    pub fn create_file(&self, parent: Id, name: &str) -> Result<Id> {
        self.create_file_with(parent, name, NodeOptions::default())
    }

    /// [`Container::create_file`] with options.
    pub fn create_file_with(&self, parent: Id, name: &str, options: NodeOptions) -> Result<Id> {
        self.insert_new(|i, id, now| i.create_body(Kind::File, parent, name, options.sealed_name, id, now))
    }

    /// Renames a node. A soft-deleted node may take a name that is in use.
    pub fn rename(&self, id: Id, name: &str) -> Result<()> {
        self.change(|i, now| {
            let n = i.existing(id)?;
            let Some(parent) = n.parent.filter(|_| !n.is_root()) else {
                return Err(fail(Code::IsRoot, "the root has no name"));
            };
            check_name(name)?;
            // a sealed name is sealed again
            if n.name_sealed || !n.is_deleted() {
                i.key_for_name(n.name_sealed, parent, n.name_sealed, id)?;
            }
            if !n.is_deleted() && i.name_taken(parent, Some(name), i.name_mac(name).as_deref(), id)? {
                return Err(fail(Code::NameTaken, format!("the name exists in {parent}")));
            }
            if n.name.as_deref() == Some(name) {
                return Ok(());
            }
            let (value, mac) = i.stored_name(id, name, n.name_sealed)?;
            i.modify(id, "name = ?, name_mac = ?, changed_at = ?", &[&value, &mac, &now])
        })
    }

    /// Moves a node into the folder `into`, which must not be in the trash.
    pub fn move_node(&self, id: Id, into: Id) -> Result<()> {
        self.change(|i, now| {
            let n = i.existing(id)?;
            let Some(parent) = n.parent.filter(|_| !n.is_root()) else {
                return Err(fail(Code::IsRoot, "the root cannot be moved"));
            };
            i.folder(into)?;
            if i.is_ancestor_or_self(id, into)? {
                return Err(fail(Code::Cycle, "a folder cannot move into itself"));
            }
            if i.in_trash(into)? {
                return Err(fail(Code::InTrash, "the target folder is in the trash"));
            }
            if !n.is_deleted() {
                i.key_for_name(false, into, n.name_sealed, id)?;
                let (plain, mac) = i.own_name(&n);
                if i.name_taken(into, plain.as_deref(), mac.as_deref(), id)? {
                    return Err(fail(Code::NameTaken, format!("the name of {id} exists in {into}")));
                }
            }
            if i.depth(into)? + 1 + i.height(id)? > MAX_DEPTH {
                return Err(fail(
                    Code::NestedTooDeep,
                    format!("the moved nodes would be more than {MAX_DEPTH} levels deep"),
                ));
            }
            if parent == into {
                return Ok(());
            }
            i.modify(id, "parent_id = ?, changed_at = ?", &[&into, &now])
        })
    }

    /// Moves a node into the folder `into` under a new name, in one step.
    /// Into the node's own folder it is [`Container::rename`]; under the
    /// same plain name, [`Container::move_node`]. A sealed node needs the key
    /// even to keep its name. `into` must not be in the trash unless it is
    /// the node's own folder.
    pub fn move_as(&self, id: Id, into: Id, name: &str) -> Result<()> {
        self.change(|i, now| {
            let n = i.existing(id)?;
            let Some(parent) = n.parent.filter(|_| !n.is_root()) else {
                return Err(fail(Code::IsRoot, "the root cannot be moved"));
            };
            i.folder(into)?;
            check_name(name)?;
            if i.is_ancestor_or_self(id, into)? {
                return Err(fail(Code::Cycle, "a folder cannot move into itself"));
            }
            let stays = parent == into;
            if !stays && i.in_trash(into)? {
                return Err(fail(Code::InTrash, "the target folder is in the trash"));
            }
            // a sealed name is sealed again
            if n.name_sealed || !n.is_deleted() {
                i.key_for_name(n.name_sealed, into, n.name_sealed, id)?;
            }
            if !n.is_deleted() && i.name_taken(into, Some(name), i.name_mac(name).as_deref(), id)? {
                return Err(fail(Code::NameTaken, format!("the name exists in {into}")));
            }
            if i.depth(into)? + 1 + i.height(id)? > MAX_DEPTH {
                return Err(fail(
                    Code::NestedTooDeep,
                    format!("the moved nodes would be more than {MAX_DEPTH} levels deep"),
                ));
            }
            let same_name = n.name.as_deref() == Some(name);
            if stays && same_name {
                return Ok(());
            }
            // the same name keeps its stored form: a sealed one is not sealed anew
            if same_name {
                return i.modify(id, "parent_id = ?, changed_at = ?", &[&into, &now]);
            }
            let (value, mac) = i.stored_name(id, name, n.name_sealed)?;
            // the trigger nodes_parent_update runs whenever parent_id is set,
            // also to the same folder, and refuses one in the trash
            if stays {
                return i.modify(id, "name = ?, name_mac = ?, changed_at = ?", &[&value, &mac, &now]);
            }
            i.modify(id, "parent_id = ?, name = ?, name_mac = ?, changed_at = ?", &[&into, &value, &mac, &now])
        })
    }

    fn restore_impl(&self, id: Id, new_name: Option<&str>) -> Result<()> {
        self.change(|i, now| {
            let n = i.existing(id)?;
            let Some(parent) = n.parent.filter(|_| !n.is_root()) else {
                return Err(fail(Code::IsRoot, "the root is never in the trash"));
            };
            if !n.is_deleted() {
                return Err(fail(Code::NotInTrash, "not soft-deleted"));
            }
            // the stored name is valid; a sealed one reads as empty while locked
            if let Some(name) = new_name {
                check_name(name)?;
            }
            // a new name of a sealed node is sealed
            i.key_for_name(new_name.is_some() && n.name_sealed, parent, n.name_sealed, id)?;
            let (plain, mac) = match new_name {
                Some(name) => (Some(name.to_owned()), i.name_mac(name)),
                None => i.own_name(&n),
            };
            if i.name_taken(parent, plain.as_deref(), mac.as_deref(), id)? {
                return Err(fail(Code::NameTaken, format!("the name exists in {parent}")));
            }
            match new_name {
                None => i.modify(id, "deleted_at = NULL, changed_at = ?", &[&now]),
                Some(name) => {
                    let (value, mac) = i.stored_name(id, name, n.name_sealed)?;
                    i.modify(id, "name = ?, name_mac = ?, deleted_at = NULL, changed_at = ?", &[&value, &mac, &now])
                }
            }
        })
    }

    /// Protects a node against deletion, also through a folder above it, or
    /// lifts the protection.
    pub fn set_deletable(&self, id: Id, deletable: bool) -> Result<()> {
        self.change(|i, now| {
            let n = i.existing(id)?;
            if n.is_root() {
                return Err(fail(Code::IsRoot, "the root has no flags"));
            }
            if n.is_deletable == deletable {
                return Ok(());
            }
            i.modify(id, "is_deletable = ?, changed_at = ?", &[&deletable, &now])
        })
    }

    /// Makes a file's content read-only or writable again. Renaming and
    /// moving stay possible. Folders have no content: `NOT_A_FILE`.
    pub fn set_writable(&self, id: Id, writable: bool) -> Result<()> {
        self.change(|i, now| {
            let n = i.existing(id)?;
            if n.is_root() {
                return Err(fail(Code::IsRoot, "the root has no flags"));
            }
            if !n.is_file() {
                return Err(fail(Code::NotAFile, format!("node {id} is not a file")));
            }
            if n.is_writable == writable {
                return Ok(());
            }
            i.modify(id, "is_writable = ?, changed_at = ?", &[&writable, &now])
        })
    }
}

impl Trash<'_> {
    /// Moves a node to the trash; everything inside it goes with it.
    /// `IN_TRASH` only if the node itself is soft-deleted already.
    pub fn delete(&self, id: Id) -> Result<()> {
        self.c.change(|i, now| {
            let n = i.existing(id)?;
            if n.is_root() {
                return Err(fail(Code::IsRoot, "the root cannot be deleted"));
            }
            if n.is_deleted() {
                return Err(fail(Code::InTrash, "already in the trash"));
            }
            if i.subtree_has_non_deletable(id)? {
                return Err(fail(Code::NotDeletable, "the node or something inside it is not deletable"));
            }
            i.modify(id, "deleted_at = ?, changed_at = ?", &[&now, &now])
        })
    }

    /// Undoes a soft delete under the node's old name. `NOT_IN_TRASH` unless
    /// the node itself is soft-deleted.
    pub fn restore(&self, id: Id) -> Result<()> {
        self.c.restore_impl(id, None)
    }

    /// [`Trash::restore`] under a new name.
    pub fn restore_as(&self, id: Id, name: &str) -> Result<()> {
        self.c.restore_impl(id, Some(name))
    }

    /// Deletes a node, everything inside it and all their versions for good.
    /// Their IDs are kept as tombstones and can never be used again.
    pub fn purge(&self, id: Id) -> Result<()> {
        self.c.change(|i, _| {
            let n = i.existing(id)?;
            if n.is_root() {
                return Err(fail(Code::IsRoot, "the root cannot be deleted"));
            }
            if i.subtree_has_non_deletable(id)? {
                return Err(fail(Code::NotDeletable, "the node or something inside it is not deletable"));
            }
            i.conn.prepare_cached("DELETE FROM nodes WHERE id = ?")?.execute([id])?;
            Ok(())
        })
    }

    /// Whether a node is soft-deleted itself or inside a soft-deleted folder;
    /// `NOT_FOUND` for an unknown ID.
    pub fn contains(&self, id: Id) -> Result<bool> {
        self.c.view(|i| {
            i.existing(id)?;
            i.in_trash(id)
        })
    }
}

/// [`Inner::height`]: the levels below a node, counted to past [`MAX_DEPTH`].
pub(crate) const HEIGHT_SQL: &str = "WITH RECURSIVE down(id, depth) AS (
       SELECT ?1, 0
       UNION ALL SELECT n.id, down.depth + 1 FROM nodes n JOIN down ON n.parent_id = down.id WHERE down.depth <= ?2
     ) SELECT max(depth) FROM down";

/// [`Inner::subtree_has_non_deletable`].
pub(crate) const NON_DELETABLE_SQL: &str = concat!(
    "WITH RECURSIVE down(id) AS (SELECT ?",
    child_step!(),
    // CROSS JOIN: SQLite would scan every node and look each up in `down`
    ") SELECT EXISTS (SELECT 1 FROM down CROSS JOIN nodes n ON n.id = down.id WHERE n.is_deletable = 0)"
);

impl Inner {
    /// What [`Container::create_folder`] and [`Container::create_file`] do
    /// with the new node's ID inside their transaction.
    pub(crate) fn create_body(&self, kind: Kind, parent: Id, name: &str, sealed: bool, id: Id, now: i64) -> Result<()> {
        check_name(name)?;
        self.folder(parent)?;
        if self.in_trash(parent)? {
            return Err(fail(Code::InTrash, "the parent is in the trash"));
        }
        self.key_for_name(sealed, parent, sealed, id)?;
        if self.name_taken(parent, Some(name), self.name_mac(name).as_deref(), id)? {
            return Err(fail(Code::NameTaken, format!("the name exists in {parent}")));
        }
        if self.depth(parent)? + 1 > MAX_DEPTH {
            return Err(fail(Code::NestedTooDeep, format!("more than {MAX_DEPTH} levels deep")));
        }
        let (value, mac) = self.stored_name(id, name, sealed)?;
        self.conn
            .prepare_cached(
                "INSERT INTO nodes (id, parent_id, type, name, name_mac, created_at, updated_at, changed_at) \
                 VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            )?
            .execute(params![id, parent, kind.as_str(), value, mac, now, now, now])?;
        Ok(())
    }

    /// Changes columns of one node and counts the change.
    pub(crate) fn modify(&self, id: Id, assignments: &str, args: &[&dyn ToSql]) -> Result<()> {
        let sql = format!("UPDATE nodes SET {assignments}, {COUNT_CHANGE} WHERE id = ?");
        let mut all: Vec<&dyn ToSql> = args.to_vec();
        all.push(&id);
        self.conn.prepare_cached(&sql)?.execute(all.as_slice())?;
        Ok(())
    }

    /// The node with this ID, or `NOT_FOUND`.
    pub(crate) fn existing(&self, id: Id) -> Result<Node> {
        let found = self.nodes(&format!("{NODE_SELECT} WHERE id = ?"), [id])?;
        found.into_iter().next().ok_or_else(|| fail(Code::NotFound, format!("no node {id}")))
    }

    /// The node with this ID, which must be a folder or the root:
    /// `NOT_FOUND`, `NOT_A_FOLDER` for a file.
    pub(crate) fn folder(&self, id: Id) -> Result<Node> {
        let n = self.existing(id)?;
        if n.is_file() {
            return Err(fail(Code::NotAFolder, format!("node {id} is a file")));
        }
        Ok(n)
    }

    /// The children of `parent` that pass `filter`, sorted by name, then ID.
    pub(crate) fn sorted_children(&self, parent: Id, filter: &str) -> Result<Vec<Node>> {
        self.existing(parent)?;
        let mut found = self.nodes(&format!("{NODE_SELECT} WHERE parent_id = ?1{filter}"), [parent])?;
        found.sort_by(|a, b| a.name.cmp(&b.name).then_with(|| a.id.cmp(&b.id)));
        Ok(found)
    }

    /// Whether a node in `parent` that is not soft-deleted, other than
    /// `except`, has the plain name or, sealed, the MAC. Either may be
    /// `None`: while locked only sealed names compare, by their MACs.
    pub(crate) fn name_taken(&self, parent: Id, plain: Option<&str>, mac: Option<&[u8]>, except: Id) -> Result<bool> {
        self.flag(
            "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? \
             AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?))",
            params![parent, except, plain, mac],
        )
    }

    /// What [`Inner::name_taken`] compares for a node's current name.
    pub(crate) fn own_name(&self, n: &Node) -> (Option<String>, Option<Vec<u8>>) {
        if !n.name_sealed {
            return (n.name.clone(), self.name_mac(n.name_or_empty()));
        }
        if self.key.is_none() {
            return (None, n.name_mac.clone());
        }
        (n.name.clone(), n.name_mac.clone())
    }

    /// Requires the key to seal a name (`seal`), or to compare a name that is
    /// sealed (or not, `sealed`) with the names in `parent`: when one there,
    /// other than `except` and not soft-deleted, is of the other kind.
    pub(crate) fn key_for_name(&self, seal: bool, parent: Id, sealed: bool, except: Id) -> Result<()> {
        if !seal
            && !self.flag(
                "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? \
                 AND (typeof(name) = 'blob') <> ?)",
                params![parent, except, sealed],
            )?
        {
            return Ok(());
        }
        self.require_key().map(drop)
    }

    /// The `name` and `name_mac` columns of a node's name.
    pub(crate) fn stored_name(&self, id: Id, name: &str, sealed: bool) -> Result<(SqlValue, Option<Vec<u8>>)> {
        if !sealed {
            return Ok((SqlValue::text(name), None));
        }
        let value = self.seal(&seal_context("nodes.name", &[&id.0]), name.as_bytes())?;
        Ok((SqlValue::Blob(value), self.name_mac(name)))
    }

    /// Whether `id` is `target` or one of its ancestors.
    pub(crate) fn is_ancestor_or_self(&self, id: Id, target: Id) -> Result<bool> {
        self.flag(
            "WITH RECURSIVE up(id) AS (
               SELECT ?1
               UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL
             ) SELECT EXISTS (SELECT 1 FROM up WHERE id = ?2)",
            params![target, id],
        )
    }

    /// How many ancestors `id` has; it stops counting past [`MAX_DEPTH`].
    pub(crate) fn depth(&self, id: Id) -> Result<i64> {
        let mut stmt = self.conn.prepare_cached(
            "WITH RECURSIVE up(id, depth) AS (
               SELECT ?, 0
               UNION ALL SELECT n.parent_id, up.depth + 1 FROM nodes n JOIN up ON n.id = up.id
               WHERE n.parent_id IS NOT NULL AND up.depth <= ?
             ) SELECT max(depth) FROM up",
        )?;
        Ok(stmt.query_row(params![id, MAX_DEPTH], |r| r.get(0))?)
    }

    /// How many levels the subtree of `id` reaches below it; it stops
    /// counting past [`MAX_DEPTH`].
    pub(crate) fn height(&self, id: Id) -> Result<i64> {
        let mut stmt = self.conn.prepare_cached(HEIGHT_SQL)?;
        Ok(stmt.query_row(params![id, MAX_DEPTH], |r| r.get(0))?)
    }

    /// Whether the node or a folder above it is soft-deleted.
    pub(crate) fn in_trash(&self, id: Id) -> Result<bool> {
        self.flag(
            "WITH RECURSIVE up(id) AS (
               SELECT ?
               UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL
             ) SELECT EXISTS (SELECT 1 FROM up JOIN nodes n ON n.id = up.id WHERE n.deleted_at IS NOT NULL)",
            [id],
        )
    }

    /// Whether the node or something inside it is not deletable.
    pub(crate) fn subtree_has_non_deletable(&self, id: Id) -> Result<bool> {
        self.flag(NON_DELETABLE_SQL, [id])
    }
}
