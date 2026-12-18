//! Reading and changing the tree. The checks, and their order, follow
//! `spec/Amqhora/Tree.lean` (SPECIFICATION 3.3).

use rusqlite::ToSql;

use crate::container::{Container, Inner};
use crate::encryption::DataKey;
use crate::error::{Code, Db, Result, fail, fail_at};
use crate::groups::Trash;
use crate::id::Id;
use crate::node::{Kind, Node};
use crate::options::NodeOptions;
use crate::rows::{COUNT_CHANGE, NODE_SELECT, RowExt};
use crate::trash::DEFAULT_KEEP_COPIES;
use crate::validation::{MAX_DEPTH, valid_name};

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
        self.view(|i| i.existing(id))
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
                            [current.id.sql()],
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
            let mut stmt = i.conn.prepare_cached("SELECT role FROM nodes WHERE id = ?").db()?;
            let mut rows = stmt.query([id.sql()]).db()?;
            let row = rows.next().db()?.ok_or_else(|| fail_at(Code::NotFound, id, format!("no node {id}")))?;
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
        self.insert_new(|i, id, now| {
            let plan = i.check_create(Kind::Folder, id, parent, name, options.sealed_name)?;
            i.apply_create(&plan, now)
        })
    }

    /// Renames a node. A soft-deleted node may take a name that is in use.
    pub fn rename(&self, id: Id, name: &str) -> Result<()> {
        self.change(|i, now| {
            let plan = i.check_rename(id, name)?;
            i.apply_rename(&plan, now)
        })
    }

    /// Moves a node into the folder `into`, which must not be in the trash.
    pub fn move_node(&self, id: Id, into: Id) -> Result<()> {
        self.change(|i, now| {
            let plan = i.check_move(id, into)?;
            i.apply_move(&plan, now)
        })
    }

    /// Moves a node into the folder `into` under a new name, in one step.
    /// Into the node's own folder it is [`Container::rename`]; under the
    /// same plain name, [`Container::move_node`]. A sealed node needs the key
    /// even to keep its name. `into` must not be in the trash unless it is
    /// the node's own folder.
    pub fn move_as(&self, id: Id, into: Id, name: &str) -> Result<()> {
        self.change(|i, now| {
            let plan = i.check_move_as(id, into, name)?;
            i.apply_move_as(&plan, now)
        })
    }

    /// Protects a node against deletion, also through a folder above it, or
    /// lifts the protection.
    pub fn set_deletable(&self, id: Id, deletable: bool) -> Result<()> {
        self.change(|i, now| {
            let n = i.check_set_flag(id, false)?;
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
            let n = i.check_set_flag(id, true)?;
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
            i.check_delete(id)?;
            i.modify(id, "deleted_at = ?, changed_at = ?", &[&now, &now])
        })
    }

    /// Undoes a soft delete under the node's old name. `NOT_IN_TRASH` unless
    /// the node itself is soft-deleted.
    pub fn restore(&self, id: Id) -> Result<()> {
        self.c.change(|i, now| {
            let plan = i.check_restore(id, None)?;
            i.apply_restore(&plan, now)
        })
    }

    /// [`Trash::restore`] under a new name.
    pub fn restore_as(&self, id: Id, name: &str) -> Result<()> {
        self.c.change(|i, now| {
            let plan = i.check_restore(id, Some(name))?;
            i.apply_restore(&plan, now)
        })
    }

    /// Deletes a node, everything inside it and all their versions for good.
    /// Their IDs are kept as tombstones and can never be used again.
    pub fn purge(&self, id: Id) -> Result<()> {
        self.c.change(|i, _| {
            i.check_purge(id)?;
            i.conn.prepare_cached("DELETE FROM nodes WHERE id = ?").db()?.execute([id.sql()]).db()?;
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

/// A new node, as [`Inner::check_create`] accepts it.
pub(crate) struct CreatePlan<'a> {
    pub(crate) kind: Kind,
    pub(crate) id: Id,
    pub(crate) parent: Id,
    pub(crate) name: &'a str,
    /// The data key, if the name is sealed.
    pub(crate) key: Option<&'a DataKey>,
}

/// A rename, or the name part of a move or restore: the new name and the
/// data key if it is sealed.
pub(crate) struct RenamePlan<'a> {
    id: Id,
    name: &'a str,
    key: Option<&'a DataKey>,
    /// The name is the node's own already: nothing changes.
    same: bool,
}

/// A move into `into`; `None` if the node is there already.
pub(crate) struct MovePlan {
    id: Id,
    into: Option<Id>,
}

/// A move under a new name, as [`Inner::check_move_as`] accepts it.
pub(crate) struct MoveAsPlan<'a> {
    rename: RenamePlan<'a>,
    /// The node's own folder: only the name changes.
    stays: bool,
    into: Id,
}

/// A restore, under the node's own name or a new one.
pub(crate) struct RestorePlan<'a> {
    id: Id,
    rename: Option<RenamePlan<'a>>,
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
    /// The checks of creating a node, in the order of SPECIFICATION 3.3,
    /// `create_folder` and `create_file`.
    pub(crate) fn check_create<'a>(
        &'a self,
        kind: Kind,
        id: Id,
        parent: Id,
        name: &'a str,
        sealed: bool,
    ) -> Result<CreatePlan<'a>> {
        self.check_new_id(id)?; // ID_TAKEN, HARD_DELETED
        let key = self.check_place(parent, name, sealed, id)?;
        let taken = self.name_taken(parent, Some(name), self.name_mac(name).as_deref(), id)?;
        ensure!(!taken, Code::NameTaken, @parent, "the name exists in {parent}");
        ensure!(self.depth(parent)? < MAX_DEPTH, Code::NestedTooDeep, @parent, "more than {MAX_DEPTH} levels deep");
        Ok(CreatePlan { kind, id, parent, name, key: key.filter(|_| sealed) })
    }

    /// The checks of creating a node `name` (sealed if `sealed`) in
    /// `parent` that come after its new ID and before its name is compared
    /// with the others (`name.free`): the name, the folder, and the key if
    /// the name is sealed or compared with one of the other kind (other
    /// than `except`'s). Returns the key, if required.
    pub(crate) fn check_place(&self, parent: Id, name: &str, sealed: bool, except: Id) -> Result<Option<&DataKey>> {
        ensure!(valid_name(name), Code::InvalidName, "invalid name ({} UTF-8 bytes)", name.len());
        let p = need!(self.find(parent)?, Code::NotFound, @parent, "no node {parent}");
        ensure!(!p.is_file(), Code::NotAFolder, @parent, "node {parent} is a file");
        ensure!(!self.in_trash(parent)?, Code::InTrash, @parent, "the parent is in the trash");
        if sealed || self.mixed_names(parent, sealed, except)? {
            return Ok(Some(self.require_key()?)); // NOT_ENCRYPTED, LOCKED
        }
        Ok(None)
    }

    /// Writes a node [`Inner::check_create`] accepted: draws the nonce of a
    /// sealed name.
    pub(crate) fn apply_create(&self, p: &CreatePlan<'_>, now: i64) -> Result<()> {
        let (value, mac) = self.stored_name(p.id, p.name, p.key)?;
        // the schema requires 0 for folders
        let keep = if p.kind == Kind::File { DEFAULT_KEEP_COPIES as i64 } else { 0 };
        self.conn
            .prepare_cached(
                "INSERT INTO nodes (id, parent_id, type, name, name_mac, keep_copies, created_at, updated_at, changed_at) \
                 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            )
            .db()?
            .execute(params![p.id, p.parent, p.kind.as_str(), value, mac, keep, now, now, now])
            .db()?;
        Ok(())
    }

    /// The checks of [`Container::rename`], in the order of SPECIFICATION
    /// 3.3, `rename`.
    fn check_rename<'a>(&'a self, id: Id, name: &'a str) -> Result<RenamePlan<'a>> {
        let n = need!(self.find(id)?, Code::NotFound, @id, "no node {id}");
        let parent = need!(n.parent.filter(|_| !n.is_root()), Code::IsRoot, @id, "the root has no name");
        ensure!(valid_name(name), Code::InvalidName, "invalid name ({} UTF-8 bytes)", name.len());
        // a sealed name is sealed again
        let key = if n.name_sealed || (!n.is_deleted() && self.mixed_names(parent, n.name_sealed, id)?) {
            Some(self.require_key()?) // NOT_ENCRYPTED, LOCKED
        } else {
            None
        };
        let taken = !n.is_deleted() && self.name_taken(parent, Some(name), self.name_mac(name).as_deref(), id)?;
        ensure!(!taken, Code::NameTaken, @parent, "the name exists in {parent}");
        let key = key.filter(|_| n.name_sealed);
        Ok(RenamePlan { id, name, key, same: n.name.as_deref() == Some(name) })
    }

    /// Renames as [`Inner::check_rename`] planned: draws the nonce of a
    /// sealed name.
    fn apply_rename(&self, p: &RenamePlan<'_>, now: i64) -> Result<()> {
        if p.same {
            return Ok(());
        }
        let (value, mac) = self.stored_name(p.id, p.name, p.key)?;
        self.modify(p.id, "name = ?, name_mac = ?, changed_at = ?", &[&value, &mac, &now])
    }

    /// The checks of [`Container::move_node`], in the order of SPECIFICATION
    /// 3.3, `move`.
    fn check_move(&self, id: Id, into: Id) -> Result<MovePlan> {
        let n = need!(self.find(id)?, Code::NotFound, @id, "no node {id}");
        let parent = need!(n.parent.filter(|_| !n.is_root()), Code::IsRoot, @id, "the root cannot be moved");
        let target = need!(self.find(into)?, Code::NotFound, @into, "no node {into}");
        ensure!(!target.is_file(), Code::NotAFolder, @into, "node {into} is a file");
        ensure!(!self.is_ancestor_or_self(id, into)?, Code::Cycle, @into, "a folder cannot move into itself");
        ensure!(!self.in_trash(into)?, Code::InTrash, @into, "the target folder is in the trash");
        if !n.is_deleted() {
            if self.mixed_names(into, n.name_sealed, id)? {
                self.require_key()?; // NOT_ENCRYPTED, LOCKED
            }
            let (plain, mac) = self.own_name(&n);
            let taken = self.name_taken(into, plain.as_deref(), mac.as_deref(), id)?;
            ensure!(!taken, Code::NameTaken, @into, "the name of {id} exists in {into}");
        }
        let depth = self.depth(into)? + 1 + self.height(id)?;
        ensure!(depth <= MAX_DEPTH, Code::NestedTooDeep, @into, "the nodes would be more than {MAX_DEPTH} levels deep");
        Ok(MovePlan { id, into: (parent != into).then_some(into) })
    }

    fn apply_move(&self, p: &MovePlan, now: i64) -> Result<()> {
        match p.into {
            None => Ok(()),
            Some(into) => self.modify(p.id, "parent_id = ?, changed_at = ?", &[into.sql(), &now]),
        }
    }

    /// The checks of [`Container::move_as`], in the order of SPECIFICATION
    /// 3.3, `move_as`.
    fn check_move_as<'a>(&'a self, id: Id, into: Id, name: &'a str) -> Result<MoveAsPlan<'a>> {
        let n = need!(self.find(id)?, Code::NotFound, @id, "no node {id}");
        let parent = need!(n.parent.filter(|_| !n.is_root()), Code::IsRoot, @id, "the root cannot be moved");
        let target = need!(self.find(into)?, Code::NotFound, @into, "no node {into}");
        ensure!(!target.is_file(), Code::NotAFolder, @into, "node {into} is a file");
        ensure!(valid_name(name), Code::InvalidName, "invalid name ({} UTF-8 bytes)", name.len());
        ensure!(!self.is_ancestor_or_self(id, into)?, Code::Cycle, @into, "a folder cannot move into itself");
        let stays = parent == into;
        ensure!(stays || !self.in_trash(into)?, Code::InTrash, @into, "the target folder is in the trash");
        // a sealed name is sealed again
        let key = if n.name_sealed || (!n.is_deleted() && self.mixed_names(into, n.name_sealed, id)?) {
            Some(self.require_key()?) // NOT_ENCRYPTED, LOCKED
        } else {
            None
        };
        let taken = !n.is_deleted() && self.name_taken(into, Some(name), self.name_mac(name).as_deref(), id)?;
        ensure!(!taken, Code::NameTaken, @into, "the name exists in {into}");
        let depth = self.depth(into)? + 1 + self.height(id)?;
        ensure!(depth <= MAX_DEPTH, Code::NestedTooDeep, @into, "the nodes would be more than {MAX_DEPTH} levels deep");
        let key = key.filter(|_| n.name_sealed);
        let rename = RenamePlan { id, name, key, same: n.name.as_deref() == Some(name) };
        Ok(MoveAsPlan { rename, stays, into })
    }

    fn apply_move_as(&self, p: &MoveAsPlan<'_>, now: i64) -> Result<()> {
        let id = p.rename.id;
        if p.stays {
            return self.apply_rename(&p.rename, now);
        }
        // the same name keeps its stored form: a sealed one is not sealed anew
        if p.rename.same {
            return self.modify(id, "parent_id = ?, changed_at = ?", &[p.into.sql(), &now]);
        }
        let (value, mac) = self.stored_name(id, p.rename.name, p.rename.key)?;
        // the trigger nodes_parent_update runs whenever parent_id is set,
        // also to the same folder, and refuses one in the trash: so only
        // here, where the folder changes
        self.modify(id, "parent_id = ?, name = ?, name_mac = ?, changed_at = ?", &[p.into.sql(), &value, &mac, &now])
    }

    /// The checks of [`Trash::restore`] and [`Trash::restore_as`], in the
    /// order of SPECIFICATION 3.3, `restore`.
    fn check_restore<'a>(&'a self, id: Id, new_name: Option<&'a str>) -> Result<RestorePlan<'a>> {
        let n = need!(self.find(id)?, Code::NotFound, @id, "no node {id}");
        let parent = need!(n.parent.filter(|_| !n.is_root()), Code::IsRoot, @id, "the root is never in the trash");
        ensure!(n.is_deleted(), Code::NotInTrash, @id, "not soft-deleted");
        // the stored name is valid; a sealed one reads as empty while locked
        if let Some(name) = new_name {
            ensure!(valid_name(name), Code::InvalidName, "invalid name ({} UTF-8 bytes)", name.len());
        }
        // a new name of a sealed node is sealed
        let key = if (new_name.is_some() && n.name_sealed) || self.mixed_names(parent, n.name_sealed, id)? {
            Some(self.require_key()?) // NOT_ENCRYPTED, LOCKED
        } else {
            None
        };
        let (plain, mac) = match new_name {
            Some(name) => (Some(name.to_owned()), self.name_mac(name)),
            None => self.own_name(&n),
        };
        let taken = self.name_taken(parent, plain.as_deref(), mac.as_deref(), id)?;
        ensure!(!taken, Code::NameTaken, @parent, "the name exists in {parent}");
        let key = key.filter(|_| n.name_sealed);
        let rename = new_name.map(|name| RenamePlan { id, name, key, same: false });
        Ok(RestorePlan { id, rename })
    }

    fn apply_restore(&self, p: &RestorePlan<'_>, now: i64) -> Result<()> {
        let Some(r) = &p.rename else {
            return self.modify(p.id, "deleted_at = NULL, changed_at = ?", &[&now]);
        };
        let (value, mac) = self.stored_name(p.id, r.name, r.key)?;
        self.modify(p.id, "name = ?, name_mac = ?, deleted_at = NULL, changed_at = ?", &[&value, &mac, &now])
    }

    /// The checks of [`Container::set_deletable`] and, with `file`,
    /// [`Container::set_writable`], in the order of SPECIFICATION 3.3,
    /// `set_deletable` and `set_writable`; returns the node.
    fn check_set_flag(&self, id: Id, file: bool) -> Result<Node> {
        let n = need!(self.find(id)?, Code::NotFound, @id, "no node {id}");
        ensure!(!n.is_root(), Code::IsRoot, @id, "the root has no flags");
        ensure!(!file || n.is_file(), Code::NotAFile, @id, "node {id} is not a file");
        Ok(n)
    }

    /// The checks of [`Trash::delete`], in the order of SPECIFICATION 3.3,
    /// `soft_delete`.
    fn check_delete(&self, id: Id) -> Result<()> {
        let n = need!(self.find(id)?, Code::NotFound, @id, "no node {id}");
        ensure!(!n.is_root(), Code::IsRoot, @id, "the root cannot be deleted");
        ensure!(!n.is_deleted(), Code::InTrash, @id, "already in the trash");
        let protected = self.subtree_has_non_deletable(id)?;
        ensure!(!protected, Code::NotDeletable, @id, "the node or something inside it is not deletable");
        Ok(())
    }

    /// The checks of [`Trash::purge`], in the order of SPECIFICATION 3.3,
    /// `purge`.
    fn check_purge(&self, id: Id) -> Result<()> {
        let n = need!(self.find(id)?, Code::NotFound, @id, "no node {id}");
        ensure!(!n.is_root(), Code::IsRoot, @id, "the root cannot be deleted");
        let protected = self.subtree_has_non_deletable(id)?;
        ensure!(!protected, Code::NotDeletable, @id, "the node or something inside it is not deletable");
        Ok(())
    }

    /// Changes columns of one node and counts the change.
    pub(crate) fn modify(&self, id: Id, assignments: &str, args: &[&dyn ToSql]) -> Result<()> {
        let sql = format!("UPDATE nodes SET {assignments}, {COUNT_CHANGE} WHERE id = ?");
        let mut all: Vec<&dyn ToSql> = args.to_vec();
        all.push(id.sql());
        self.conn.prepare_cached(&sql).db()?.execute(all.as_slice()).db()?;
        Ok(())
    }

    /// The node with this ID; `None` if there is none.
    pub(crate) fn find(&self, id: Id) -> Result<Option<Node>> {
        Ok(self.nodes(&format!("{NODE_SELECT} WHERE id = ?"), [id.sql()])?.into_iter().next())
    }

    /// The node with this ID, or `NOT_FOUND`.
    pub(crate) fn existing(&self, id: Id) -> Result<Node> {
        Ok(need!(self.find(id)?, Code::NotFound, @id, "no node {id}"))
    }

    /// The children of `parent` that pass `filter`, sorted by name, then ID.
    pub(crate) fn sorted_children(&self, parent: Id, filter: &str) -> Result<Vec<Node>> {
        self.existing(parent)?;
        let mut found = self.nodes(&format!("{NODE_SELECT} WHERE parent_id = ?1{filter}"), [parent.sql()])?;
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

    /// Whether a name that is sealed (or not, `sealed`) is compared with a
    /// name of the other kind in `parent`, which needs the key: one there,
    /// other than `except` and not soft-deleted.
    pub(crate) fn mixed_names(&self, parent: Id, sealed: bool, except: Id) -> Result<bool> {
        self.flag(
            "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? \
             AND (typeof(name) = 'blob') <> ?)",
            params![parent, except, sealed],
        )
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
        let mut stmt = self
            .conn
            .prepare_cached(
                "WITH RECURSIVE up(id, depth) AS (
               SELECT ?, 0
               UNION ALL SELECT n.parent_id, up.depth + 1 FROM nodes n JOIN up ON n.id = up.id
               WHERE n.parent_id IS NOT NULL AND up.depth <= ?
             ) SELECT max(depth) FROM up",
            )
            .db()?;
        stmt.query_row(params![id, MAX_DEPTH], |r| r.get(0)).db()
    }

    /// How many levels the subtree of `id` reaches below it; it stops
    /// counting past [`MAX_DEPTH`].
    pub(crate) fn height(&self, id: Id) -> Result<i64> {
        let mut stmt = self.conn.prepare_cached(HEIGHT_SQL).db()?;
        stmt.query_row(params![id, MAX_DEPTH], |r| r.get(0)).db()
    }

    /// Whether the node or a folder above it is soft-deleted.
    pub(crate) fn in_trash(&self, id: Id) -> Result<bool> {
        self.flag(
            "WITH RECURSIVE up(id) AS (
               SELECT ?
               UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL
             ) SELECT EXISTS (SELECT 1 FROM up JOIN nodes n ON n.id = up.id WHERE n.deleted_at IS NOT NULL)",
            [id.sql()],
        )
    }

    /// Whether the node or something inside it is not deletable.
    pub(crate) fn subtree_has_non_deletable(&self, id: Id) -> Result<bool> {
        self.flag(NON_DELETABLE_SQL, [id.sql()])
    }
}
