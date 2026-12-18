//! The version trash, pruning, emptying the trash and unused content. The
//! checks, and their order, follow `spec/Amqhora/Trash.lean` (SPECIFICATION 3.3).

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use crate::chains::{Budgets, SkipWalk};
use crate::container::{Container, Inner};
use crate::error::{Code, Db, Error, Result};
use crate::groups::{Maintenance, Trash};
use crate::id::{Id, OptionSql};
use crate::rows::RowExt;

/// The `keep_copies` of a new file: three previous versions per branch.
/// Folders and the root keep 0. The schema's column default is 0, so a file
/// inserted with plain SQL that leaves `keep_copies` out keeps none.
pub const DEFAULT_KEEP_COPIES: u64 = 3;

impl Container {
    /// Sets how many previous versions per branch a file keeps (`None`: every
    /// version) and prunes the others at once. A new file keeps
    /// [`DEFAULT_KEEP_COPIES`]; 0 keeps only the current version and the tip
    /// of every branch. Every write and revert
    /// prunes too. The current version, the branch tips, signed versions and
    /// versions in the trash are never pruned. Like a content change, it
    /// needs a writable file outside the trash.
    pub fn set_keep_copies(&self, file: Id, copies: Option<u64>) -> Result<()> {
        let value = match copies {
            None => None,
            Some(c) => {
                Some(i64::try_from(c).map_err(|_| Error::InvalidArgument(format!("keep copies {c} is too large")))?)
            }
        };
        self.change(|i, now| i.set_keep_copies(file, copies, value, now))
    }
}

impl Inner {
    /// [`Container::set_keep_copies`] in the transaction of the caller;
    /// `value` is `copies` as SQLite stores it.
    pub(crate) fn set_keep_copies(&self, file: Id, copies: Option<u64>, value: Option<i64>, now: i64) -> Result<()> {
        if !self.check_set_keep_copies(file, copies)? {
            return Ok(());
        }
        self.modify(file, "keep_copies = ?, changed_at = ?", &[&value, &now])?;
        self.prune(file)
    }
}

impl Trash<'_> {
    /// Deletes for good everything in the trash that can be: every
    /// soft-deleted node with everything inside it (unless something inside
    /// was made non-deletable), then every soft-deleted version of a writable
    /// file outside the trash. Their IDs are kept as tombstones. Content stays
    /// until [`Maintenance::collect_garbage`].
    pub fn empty(&self) -> Result<()> {
        self.c.change(|i, _| {
            let plan = i.check_empty_trash()?;
            i.apply_empty_trash(&plan)
        })
    }

    /// Moves one version of a file to the trash. `IN_TRASH` if the version is
    /// there already or the file is in the trash, `NOT_WRITABLE` for a
    /// read-only file, `IS_HEAD` for the current version.
    pub fn delete_version(&self, file: Id, version: Id) -> Result<()> {
        self.c.change(|i, now| {
            i.check_version_trash(file, version, true)?;
            i.conn
                .prepare_cached("UPDATE versions SET deleted_at = ? WHERE id = ?")
                .db()?
                .execute(params![now, version])
                .db()?;
            Ok(())
        })
    }

    /// Takes one version of a file out of the trash. `NOT_IN_TRASH` unless
    /// the version is soft-deleted.
    pub fn restore_version(&self, file: Id, version: Id) -> Result<()> {
        self.c.change(|i, _| {
            i.check_version_trash(file, version, false)?;
            i.conn
                .prepare_cached("UPDATE versions SET deleted_at = NULL WHERE id = ?")
                .db()?
                .execute([version.sql()])
                .db()?;
            Ok(())
        })
    }
}

impl Maintenance<'_> {
    /// Deletes the content that no version uses any more, also no version in
    /// the trash.
    pub fn collect_garbage(&self) -> Result<()> {
        self.c.change(|i, _| {
            i.conn
                .execute("DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)", [])
                .db()?;
            Ok(())
        })
    }
}

/// What pruning needs to know about a version.
#[derive(Clone, Copy)]
struct Link {
    parent: Option<Id>,
    deleted: bool,
}

/// The versions pruning keeps, but the signed ones: the current version
/// and the branch tips, each with up to `keep` versions above it that are
/// not in the trash. The next such version above each one is found once,
/// and the walks stop where an earlier one kept more.
fn kept_versions(links: &BTreeMap<Id, Link>, keep: i64, head: Option<Id>) -> BTreeSet<Id> {
    // the next version from p up that is not in the trash, each version
    // walked once
    let mut skip_deleted = SkipWalk::new(
        |id| links.get(&id).and_then(|l| l.parent),
        |id| links.get(&id).is_some_and(|l| l.deleted),
        links.len(),
    );
    let mut live_above = |p: Option<Id>| -> Option<Id> {
        // a missing version, or a cycle in the trash, ends the walk
        skip_deleted.end(p).filter(|id| links.get(id).is_some_and(|l| !l.deleted))
    };
    let mut up: HashMap<Id, Option<Id>> = HashMap::new();
    for (&id, l) in links {
        if !l.deleted {
            up.insert(id, live_above(l.parent));
        }
    }
    // a version is a tip unless it is the next live version above another live one
    let not_tip: HashSet<Id> = up.values().flatten().copied().collect();
    let mut kept = BTreeSet::new();
    let mut budgets = Budgets::new();
    // no walk is longer than the versions there are, whatever `keep` says
    let steps = usize::try_from(keep).unwrap_or(0).min(links.len());
    for (&id, l) in links {
        if l.deleted || (not_tip.contains(&id) && head != Some(id)) {
            continue;
        }
        kept.insert(id);
        budgets.walk(
            up[&id],
            steps,
            |x| up[&x],
            |x| {
                kept.insert(x);
            },
        );
    }
    kept
}

/// The new parent of each version that stays and whose parent goes: the
/// nearest version above that stays.
fn new_parents(links: &BTreeMap<Id, Link>, removed: &BTreeSet<Id>) -> Vec<(Id, Option<Id>)> {
    let mut surviving =
        SkipWalk::new(|id| links.get(&id).and_then(|l| l.parent), |id| removed.contains(&id), links.len());
    let mut out = Vec::new();
    for (&id, l) in links {
        if let Some(first) = l.parent.filter(|p| !removed.contains(&id) && removed.contains(p)) {
            out.push((id, surviving.end(Some(first))));
        }
    }
    out
}

/// What emptying the trash deletes, as [`Inner::check_empty_trash`] finds it.
struct EmptyTrashPlan {
    /// The soft-deleted nodes to purge with everything inside them.
    nodes: Vec<Id>,
    /// The writable files outside the trash with their soft-deleted versions.
    versions: Vec<(Id, Vec<Id>)>,
}

impl Inner {
    /// What [`Trash::empty`] deletes; it has no checks that fail. A node
    /// with something non-deletable inside stays, and so do the versions of
    /// a read-only file or one in the trash. No file outside the trash is
    /// inside a node to purge, so purging first changes nothing found here.
    fn check_empty_trash(&self) -> Result<EmptyTrashPlan> {
        let mut nodes = Vec::new();
        for id in self.select_ids("SELECT id FROM nodes WHERE deleted_at IS NOT NULL", [])? {
            if !self.subtree_has_non_deletable(id)? {
                nodes.push(id);
            }
        }
        let files = self.select_ids(
            "SELECT DISTINCT v.node_id FROM versions v JOIN nodes n ON n.id = v.node_id \
             WHERE v.deleted_at IS NOT NULL AND n.is_writable = 1",
            [],
        )?;
        let mut versions = Vec::new();
        for file in files {
            if self.in_trash(file)? {
                continue;
            }
            let gone =
                self.select_ids("SELECT id FROM versions WHERE node_id = ? AND deleted_at IS NOT NULL", [file.sql()])?;
            versions.push((file, gone));
        }
        Ok(EmptyTrashPlan { nodes, versions })
    }

    /// Deletes what [`Inner::check_empty_trash`] found.
    fn apply_empty_trash(&self, plan: &EmptyTrashPlan) -> Result<()> {
        for id in &plan.nodes {
            // ON DELETE CASCADE removes the subtree; a node inside that
            // was deleted already is gone, which is fine
            self.conn.prepare_cached("DELETE FROM nodes WHERE id = ?").db()?.execute([id.sql()]).db()?;
        }
        for (file, gone) in &plan.versions {
            self.remove_versions(*file, gone)?;
        }
        Ok(())
    }

    /// The checks of [`Container::set_keep_copies`], in the order of
    /// SPECIFICATION 3.3, `set_keep_copies`; returns whether the value
    /// changes.
    fn check_set_keep_copies(&self, file: Id, copies: Option<u64>) -> Result<bool> {
        let n = need!(self.find(file)?, Code::NotFound, @file, "no node {file}");
        ensure!(!n.is_root(), Code::IsRoot, @file, "the root has no versions");
        ensure!(n.is_file(), Code::NotAFile, @file, "node {file} is not a file");
        ensure!(!self.in_trash(file)?, Code::InTrash, @file, "the file is in the trash");
        ensure!(n.is_writable, Code::NotWritable, @file, "file {file} is read-only");
        Ok(n.keep_copies != copies)
    }

    /// The checks of [`Trash::delete_version`] (`delete`) and
    /// [`Trash::restore_version`], in the order of SPECIFICATION 3.3,
    /// `soft_delete_version` and `restore_version`.
    fn check_version_trash(&self, file: Id, version: Id, delete: bool) -> Result<()> {
        let n = need!(self.find(file)?, Code::NotFound, @file, "no node {file}");
        ensure!(n.is_file(), Code::NotAFile, @file, "node {file} is not a file");
        let v = self.find_version(version)?.filter(|v| v.file == file);
        let v = need!(v, Code::NotFound, @version, "no version {version} of {file}");
        if delete {
            ensure!(!v.is_deleted(), Code::InTrash, @version, "version {version} is in the trash already");
        } else {
            ensure!(v.is_deleted(), Code::NotInTrash, @version, "version {version} is not in the trash");
        }
        ensure!(!self.in_trash(file)?, Code::InTrash, @file, "the file is in the trash");
        ensure!(n.is_writable, Code::NotWritable, @file, "file {file} is read-only");
        ensure!(!delete || n.head != Some(version), Code::IsHead, @version, "version {version} is the current one");
        Ok(())
    }

    /// The parent and trash state of every version of `file`.
    fn links(&self, file: Id) -> Result<BTreeMap<Id, Link>> {
        let links = self.rows(
            "SELECT id, parent_id, deleted_at IS NOT NULL FROM versions WHERE node_id = ?",
            [file.sql()],
            |r| Ok((r.col::<Id>(0)?, Link { parent: r.col(1)?, deleted: r.col(2)? })),
        )?;
        Ok(links.into_iter().collect())
    }

    /// Removes the versions of `file` that its `keep_copies` no longer keeps:
    /// all but the current version, the branch tips and the signed versions,
    /// the current version and the tips each with up to `keep_copies`
    /// versions above it. Versions in the trash neither count nor go.
    ///
    /// It runs in the apply step of an operation and cannot fail with
    /// `CORRUPT`: it reads only `STRICT` columns whose types and lengths the
    /// schema fixes (`keep_copies`, IDs), walks the parents with a bound
    /// that a cycle cannot break, and decides on IDs alone, without opening
    /// anything sealed. Only SQLite can fail.
    pub(crate) fn prune(&self, file: Id) -> Result<()> {
        let found = self.row("SELECT keep_copies, head_version_id FROM nodes WHERE id = ?", [file.sql()], |r| {
            Ok((r.col::<Option<i64>>(0)?, r.col::<Option<Id>>(1)?))
        })?;
        let Some((Some(keep), head)) = found else {
            return Ok(());
        };
        let links = self.links(file)?;
        let mut kept = kept_versions(&links, keep, head);
        let signed = self.select_ids(
            "SELECT DISTINCT s.version_id FROM signatures s JOIN versions v ON v.id = s.version_id WHERE v.node_id = ?",
            [file.sql()],
        )?;
        kept.extend(signed);
        let gone: Vec<Id> =
            links.iter().filter(|(id, l)| !l.deleted && !kept.contains(*id)).map(|(&id, _)| id).collect();
        self.remove_versions(file, &gone)
    }

    /// Deletes versions of `file` for good. Their children move up to the
    /// nearest version above that stays; the tombstones record the IDs and
    /// version strings.
    pub(crate) fn remove_versions(&self, file: Id, gone: &[Id]) -> Result<()> {
        if gone.is_empty() {
            return Ok(());
        }
        let links = self.links(file)?;
        let removed: BTreeSet<Id> = gone.iter().copied().collect();
        let mut set_parent = self.conn.prepare_cached("UPDATE versions SET parent_id = ? WHERE id = ?").db()?;
        for (id, parent) in new_parents(&links, &removed) {
            set_parent.execute(params![parent.sql(), id]).db()?;
        }
        // detach first: a removed version may be the parent of another
        for id in gone {
            set_parent.execute(params![rusqlite::types::Null, id]).db()?;
        }
        let mut delete = self.conn.prepare_cached("DELETE FROM versions WHERE id = ?").db()?;
        for id in gone {
            delete.execute([id.sql()]).db()?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Pruning as it read before the speed-up: the reference.
    fn kept_reference(links: &BTreeMap<Id, Link>, keep: i64, head: Option<Id>) -> BTreeSet<Id> {
        let live_above = |mut p: Option<Id>| -> Option<Id> {
            let mut fuel = links.len();
            while let Some(id) = p {
                if fuel == 0 {
                    return None;
                }
                fuel -= 1;
                let l = links.get(&id)?;
                if !l.deleted {
                    return Some(id);
                }
                p = l.parent;
            }
            None
        };
        let mut not_tip = BTreeSet::new();
        for l in links.values() {
            if !l.deleted
                && let Some(above) = live_above(l.parent)
            {
                not_tip.insert(above);
            }
        }
        let mut kept = BTreeSet::new();
        for (&id, l) in links {
            if l.deleted || (not_tip.contains(&id) && head != Some(id)) {
                continue;
            }
            kept.insert(id);
            let mut p = l.parent;
            let steps = usize::try_from(keep).unwrap_or(0).min(links.len());
            for _ in 0..steps {
                let Some(above) = live_above(p) else {
                    break;
                };
                kept.insert(above);
                p = links[&above].parent;
            }
        }
        kept
    }

    fn parents_reference(links: &BTreeMap<Id, Link>, removed: &BTreeSet<Id>) -> Vec<(Id, Option<Id>)> {
        let mut out = Vec::new();
        for (id, l) in links {
            let Some(first) = l.parent.filter(|p| !removed.contains(id) && removed.contains(p)) else {
                continue;
            };
            let mut p = Some(first);
            let mut fuel = links.len();
            while let Some(x) = p.filter(|x| removed.contains(x) && fuel > 0) {
                p = links.get(&x).and_then(|l| l.parent);
                fuel -= 1;
            }
            out.push((*id, p));
        }
        out
    }

    fn id(k: u64) -> Id {
        let mut b = [0u8; 16];
        b[8..].copy_from_slice(&k.to_be_bytes());
        Id(b)
    }

    struct Rng(u64);
    impl Rng {
        fn next(&mut self, n: u64) -> u64 {
            self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (self.0 >> 33) % n
        }
    }

    // Random version graphs (chains, branches, trash, cycles, missing
    // parents): pruning keeps what it kept before, and parents move up the
    // same way.
    #[test]
    fn pruning_as_before() {
        let mut rng = Rng(29);
        let mut gone = 0;
        for round in 0..1000 {
            let n = 1 + rng.next(if round % 10 == 0 { 300 } else { 40 });
            let links: BTreeMap<Id, Link> = (0..n)
                .map(|k| {
                    let parent = match rng.next(12) {
                        0 => None,
                        1 => Some(id(rng.next(n + 2))),
                        2 if k > 0 => Some(id(rng.next(k))),
                        _ if k > 0 => Some(id(k - 1)),
                        _ => None,
                    };
                    (id(k), Link { parent, deleted: rng.next(3) == 0 })
                })
                .collect();
            let keep = match rng.next(5) {
                0 => i64::MAX,
                1 => -1,
                _ => rng.next(5) as i64,
            };
            let head = (rng.next(4) != 0).then(|| id(rng.next(n + 1)));
            let kept = kept_versions(&links, keep, head);
            assert_eq!(kept, kept_reference(&links, keep, head), "round {round}");
            let removed: BTreeSet<Id> =
                links.iter().filter(|(id, l)| !l.deleted && !kept.contains(*id)).map(|(&id, _)| id).collect();
            gone += removed.len();
            assert_eq!(new_parents(&links, &removed), parents_reference(&links, &removed), "round {round}");
        }
        assert!(gone > 1000, "only {gone} versions removed");
    }

    // K branch tips under a chain of M versions in the trash: 3.9 s at
    // 8,000 when every tip walked the chain again.
    #[test]
    fn many_tips_under_a_long_trash_chain_are_fast() {
        let m = 8_000u64;
        let mut links = BTreeMap::new();
        links.insert(id(0), Link { parent: None, deleted: false });
        for k in 1..=m {
            links.insert(id(k), Link { parent: Some(id(k - 1)), deleted: true });
        }
        for k in 0..m {
            links.insert(id(1_000_000 + k), Link { parent: Some(id(m)), deleted: false });
        }
        let start = std::time::Instant::now();
        let kept = kept_versions(&links, 1, Some(id(1_000_000)));
        assert!(start.elapsed() < std::time::Duration::from_secs(2), "took {:?}", start.elapsed());
        // every tip and the version at the top
        assert_eq!(kept.len(), m as usize + 1);
        assert!(kept.contains(&id(0)));
    }
}
