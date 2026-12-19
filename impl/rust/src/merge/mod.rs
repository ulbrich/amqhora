//! Merging two copies of a container (SPECIFICATION section 6,
//! `spec/Amqhora/Merge.lean`): a pure computation of the merged state from
//! the rows of both copies, then one transaction that writes only what
//! differs.
//!
//! The steps live in their own modules: [`values`] holds the rows of one
//! copy as a merge sees them, [`load`] reads them, [`compute`] computes the
//! merged state and [`apply`] writes it.

use std::fmt;
use std::panic::AssertUnwindSafe;

use zeroize::Zeroizing;

use crate::container::{Container, Inner};
use crate::error::{Code, Db, Result, fail, is_check_failure};
use crate::id::Id;
use crate::rows::SqlValue;

mod apply;
mod compute;
mod load;
mod tree_fix;
mod values;

use compute::MergeResult;
use values::MergeCopy;

/// What a merge fixed. [`ConflictKind::as_str`] gives the name every
/// implementation uses, e.g. `too_deep`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
#[non_exhaustive]
pub enum ConflictKind {
    /// A file was changed in both copies. The head is one copy's version;
    /// the other's stays a branch tip.
    Branch,
    /// A node got a suffix such as ` (2)`.
    Renamed,
    /// A node moved to the root, as it closed a cycle.
    Cycle,
    /// A node moved to the root, as it was too deep.
    TooDeep,
    /// A node moved to the root, as its folder is gone.
    Orphaned,
    /// A version got a new version string.
    Renumbered,
    /// A version got a new version string, but the branch rule gave one
    /// longer than 255 bytes: it took the next free number at its parent's
    /// level or higher up, and may have a new parent.
    TooLong,
    /// A head came back from the trash.
    Restored,
    /// A signature no longer matched and was removed.
    Unsigned,
}

impl ConflictKind {
    /// `branch`, `renamed`, `cycle`, `too_deep`, `orphaned`, `renumbered`,
    /// `too_long`, `restored` or `unsigned`.
    pub fn as_str(self) -> &'static str {
        match self {
            ConflictKind::Branch => "branch",
            ConflictKind::Renamed => "renamed",
            ConflictKind::Cycle => "cycle",
            ConflictKind::TooDeep => "too_deep",
            ConflictKind::Orphaned => "orphaned",
            ConflictKind::Renumbered => "renumbered",
            ConflictKind::TooLong => "too_long",
            ConflictKind::Restored => "restored",
            ConflictKind::Unsigned => "unsigned",
        }
    }
}

impl fmt::Display for ConflictKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// A conflict that [`Container::merge`] fixed: what happened, and to which
/// node, version or signature.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct Conflict {
    /// What happened.
    pub kind: ConflictKind,
    /// The node, version or signature.
    pub id: Id,
}

impl fmt::Display for Conflict {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{} {}", self.kind, self.id)
    }
}

impl Container {
    /// Merges `other`, another copy of this container, into this one, in one
    /// transaction, and returns the conflicts it fixed that changed this copy,
    /// sorted by kind name and ID. `other` does not change. The result does
    /// not depend on which copy merges which: `a.merge(&b)` leaves `a` as
    /// `b.merge(&a)` leaves `b`, and merging again changes nothing and reports
    /// nothing. Only what differs is written.
    ///
    /// It fails with `OTHER_CONTAINER` for a copy of another container,
    /// `CORRUPT` if the root of either copy is damaged (missing, with a
    /// tombstone, not of type root, or with a parent), `WRONG_KEY` if the copies have different data keys, and `LOCKED` if
    /// either has keys but neither is unlocked. Afterwards this container is
    /// unlocked if either was: it takes the other's key if needed.
    ///
    /// Everything it reads from `other` comes from one read transaction
    /// there, so a change to `other` through another connection meanwhile
    /// is not seen at all (or waits for the merge).
    pub fn merge(&self, other: &Container) -> Result<Vec<Conflict>> {
        if std::ptr::eq(self, other) {
            return Ok(Vec::new());
        }
        // a fixed order, so that a.merge(b) and b.merge(a) at once cannot deadlock
        let (mut mine, mut theirs) = if other.serial < self.serial {
            let theirs = other.guard()?;
            (self.guard()?, theirs)
        } else {
            let mine = self.guard()?;
            (mine, other.guard()?)
        };
        // a key another connection replaced is forgotten (and the checks
        // find a key that goes stale from here on)
        mine.forget_stale_key()?;
        theirs.forget_stale_key()?;
        #[cfg(test)]
        BEFORE_CHECK.with(|h| h.borrow().as_ref().map(|h| h()));
        // the merged copy works with this copy's key, else the other's; on
        // failure it is locked again
        let took_key = mine.key.is_none() && theirs.key.is_some();
        if took_key {
            mine.key = theirs.key.as_ref().map(|k| k.duplicate());
        }
        let same_container = self.info().container_id == other.info().container_id;
        // what is sealed in either copy opens with the merged copy's key
        let own = std::mem::replace(&mut theirs.key, mine.key.as_ref().map(|k| k.duplicate()));
        // everything read from the other copy (the checks, its rows, the
        // chunks copied) comes from one read transaction there: one snapshot,
        // which ends before this copy commits. A panic, too, gives both
        // copies their own keys back (the keys dropped on the way are wiped).
        let mut stale = false;
        let result = std::panic::catch_unwind(AssertUnwindSafe(|| {
            mine.transaction_keeping_key(true, |i| {
                theirs.transaction_keeping_key(false, |t| {
                    check_merge(i, t, same_container, &mut stale)?;
                    let a = i.load_merge_copy()?;
                    let b = t.load_merge_copy().map(MergeCopy::into_other)?;
                    #[cfg(test)]
                    AFTER_LOAD.with(|h| h.borrow().as_ref().map(|h| h()));
                    let mut m = MergeResult::new(&a, &b, i.key.as_ref().map(|k| Zeroizing::new(k.content)));
                    m.run()?;
                    i.check_merge_writes(&m, &a, &b, t)?;
                    // this copy passed its CHECK constraints when it was
                    // opened to write, so a value that fails one came from
                    // the other copy, which a read-only open let through (R10)
                    i.apply_merge(&m, &a, &b, t, i.key.as_ref()).map_err(|e| {
                        if is_check_failure(&e) {
                            fail(Code::Corrupt, "the other copy has a row that breaks the schema")
                        } else {
                            e
                        }
                    })?;
                    Ok(m.conflicts)
                })
            })
        }));
        // a key the checks found stale is wiped, in both copies
        let stale_id = mine.key.as_ref().filter(|_| stale).map(|k| k.id);
        theirs.key = own.filter(|k| stale_id != Some(k.id));
        if !matches!(result, Ok(Ok(_))) && (took_key || stale) {
            mine.key = None;
        }
        result.unwrap_or_else(|panic| std::panic::resume_unwind(panic))
    }
}

#[cfg(test)]
thread_local! {
    /// Runs in a merge after the stale keys are forgotten, before its
    /// transactions begin: a test makes a new data key there.
    static BEFORE_CHECK: std::cell::RefCell<Option<Box<dyn Fn()>>> = const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
thread_local! {
    /// Runs in a merge after both copies are loaded, before the content is
    /// copied: a test changes the other copy there.
    static AFTER_LOAD: std::cell::RefCell<Option<Box<dyn Fn()>>> = const { std::cell::RefCell::new(None) };
}

/// The first checks of [`Container::merge`] of the copy `theirs` into
/// `mine`, in the order of SPECIFICATION 3.3, `merge`.
/// `stale` is set if the key the merge works with is no longer the copies'.
fn check_merge(mine: &Inner, theirs: &Inner, same_container: bool, stale: &mut bool) -> Result<()> {
    ensure!(same_container, Code::OtherContainer, "the copies belong to different containers");
    ensure!(root_sound(mine)? && root_sound(theirs)?, Code::Corrupt, "the root of a copy is damaged");
    let ours = merge_key_id(mine)?;
    let other_key = merge_key_id(theirs)?;
    let same_key = match (&ours, &other_key) {
        (Some(x), Some(y)) => x == y,
        _ => true,
    };
    ensure!(same_key, Code::WrongKey, "the copies have different data keys");
    // the key the merge works with must still be the copies' (another
    // connection may have made a new one)
    let held = match ours.as_ref().or(other_key.as_ref()) {
        None => true,
        Some(id) => mine.key.as_ref().is_some_and(|k| k.id[..] == id[..]),
    };
    *stale = !held && mine.key.is_some();
    ensure!(held, Code::Locked, "both copies are locked");
    Ok(())
}

/// Whether the node with the root's ID is there, has no tombstone, is of
/// type root and has no parent (`State.rootSound`). Operations keep this;
/// a damaged file may not.
fn root_sound(i: &Inner) -> Result<bool> {
    let sound = i.row(
        "SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?1 AND type = 'root' AND parent_id IS NULL) \
         AND NOT EXISTS (SELECT 1 FROM tombstones WHERE id = ?1 AND kind = 'node')",
        [Id::ROOT.sql()],
        |r| r.get::<_, bool>(0).db(),
    )?;
    Ok(sound == Some(true))
}

/// The ID of the data key of a copy; `None` without one.
fn merge_key_id(i: &Inner) -> Result<Option<Vec<u8>>> {
    let found = i.row("SELECT key_id FROM encryption_keys LIMIT 1", [], |r| Ok(SqlValue::from(r.get_ref(0).db()?)))?;
    Ok(match found {
        None | Some(SqlValue::Null) => None,
        Some(v) => Some(v.bytes().unwrap_or_default().to_vec()),
    })
}

#[cfg(test)]
mod tests {
    use super::apply::MERGE_GUARDS;
    use super::compute::{descends_from, suffixed};
    use super::*;
    use crate::content::increment_label;
    use crate::rows::RowExt;
    use crate::testing::OpenOptionsExt;
    use crate::{CheckOptions, CreateOptions, FileOptions, OpenOptions, SigningKey, VersionOptions};
    use std::collections::BTreeSet;
    use std::path::Path;
    use std::time::Instant;

    // Merging beyond the conformance tests: what the model does not cover
    // (node_properties, compression, damaged payloads), writing nothing when
    // nothing differs, and speed.

    /// Writes a copy of `c` to `path` and opens it.
    fn copy_of(c: &Container, path: &Path, options: OpenOptions) -> Container {
        c.guard().unwrap().conn.execute("VACUUM INTO ?", [path.to_str().unwrap()]).unwrap();
        Container::open(path, options).unwrap()
    }

    fn total_changes(c: &Container) -> u64 {
        c.guard().unwrap().conn.total_changes()
    }

    /// Every row of every table, as stored.
    fn stored_rows(c: &Container) -> Vec<Vec<SqlValue>> {
        let g = c.guard().unwrap();
        let tables: Vec<String> = crate::rows::collect(
            &mut g.conn.prepare("SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name").unwrap(),
            [],
            |r| r.col(0),
        )
        .unwrap();
        let mut rows = Vec::new();
        for t in tables {
            let mut stmt = g.conn.prepare(&format!("SELECT * FROM \"{t}\" ORDER BY 1")).unwrap();
            let n = stmt.column_count();
            rows.extend(
                crate::rows::collect(&mut stmt, [], |r| (0..n).map(|i| r.col::<SqlValue>(i)).collect()).unwrap(),
            );
        }
        rows
    }

    fn sql(c: &Container, query: &str, args: impl rusqlite::Params) {
        c.guard().unwrap().conn.execute(query, args).unwrap();
    }

    fn cheap() -> OpenOptions {
        OpenOptions::new().argon2(8, 1)
    }

    fn code<T: fmt::Debug>(r: Result<T>) -> Code {
        r.expect_err("an error").code().expect("a format error")
    }

    #[test]
    fn merge_with_itself_or_an_identical_copy_writes_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let c = Container::create_in_memory(CreateOptions::new()).unwrap();
        let png = b"\x89PNG\r\n\x1a\n0123456789";
        for i in 0..5 {
            let f = c.create_file(Id::ROOT, &format!("f{i}"), FileOptions::new()).unwrap();
            for w in 0..4 {
                c.write(f, format!("{i} {w}").as_bytes(), VersionOptions::new().media_type("text/plain")).unwrap();
            }
            c.previews().set(f, png, 16).unwrap();
        }
        c.trash().purge(c.create_file(Id::ROOT, "gone", FileOptions::new()).unwrap()).unwrap();
        c.properties().set("k", "v").unwrap();
        c.maintenance().collect_garbage().unwrap(); // a merge keeps only content a version uses
        let a = copy_of(&c, &dir.path().join("a.amqhora"), OpenOptions::new());
        let b = copy_of(&c, &dir.path().join("b.amqhora"), OpenOptions::new());
        let before = total_changes(&a);
        let dump = a.maintenance().dump().unwrap();
        assert_eq!(a.merge(&a).unwrap(), [], "merging with itself");
        assert_eq!(a.merge(&b).unwrap(), [], "merging an identical copy");
        assert_eq!(total_changes(&a) - before, 0, "rows written");
        assert!(a.maintenance().dump().unwrap() == dump, "the dump changed");
    }

    #[test]
    fn merge_edited_copies_and_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let at = |name: &str| dir.path().join(name);
        let c = Container::create(at("base.amqhora"), CreateOptions::from(cheap())).unwrap();
        c.encryption().add_password("pw", "").unwrap();
        let f = c.create_file(Id::ROOT, "notes.md", FileOptions::new().sealed_name(true)).unwrap();
        c.write(f, b"base", VersionOptions::new().media_type("text/markdown").sealing(crate::Sealing::Sealed)).unwrap();
        let folder = c.create_folder(Id::ROOT, "Plain").unwrap();
        let x = copy_of(&c, &at("x.amqhora"), cheap());
        let y = copy_of(&c, &at("y.amqhora"), cheap()); // stays locked
        c.close().unwrap();
        x.encryption().unlock("pw").unwrap();
        x.write(f, b"from X", VersionOptions::new().media_type("text/markdown").sealing(crate::Sealing::Sealed))
            .unwrap();
        x.create_file(folder, "a.txt", FileOptions::new()).unwrap();
        y.create_file(folder, "a.txt", FileOptions::new()).unwrap();

        let conflicts = y.merge(&x).unwrap();
        assert!(
            conflicts.len() == 1
                && conflicts[0].kind == ConflictKind::Renamed
                && conflicts[0].kind.as_str() == "renamed",
            "conflicts: {conflicts:?}"
        );
        assert!(y.encryption().is_unlocked(), "y did not take the key of x");
        assert_eq!(y.read(f).unwrap().unwrap(), b"from X");
        let names: BTreeSet<String> = y.children(folder).unwrap().into_iter().filter_map(|n| n.name).collect();
        assert_eq!(names, BTreeSet::from(["a.txt".to_owned(), "a (2).txt".to_owned()]));
        assert_eq!(y.merge(&x).unwrap(), [], "merging again");

        let other = Container::create_in_memory(CreateOptions::new()).unwrap();
        assert_eq!(code(y.merge(&other)), Code::OtherContainer);
        y.close().unwrap();
        // the guards the merge set aside are back: the schema check on open passes
        let z = Container::open(at("y.amqhora"), cheap()).unwrap();
        z.encryption().unlock("pw").unwrap();
        assert_eq!(z.maintenance().check(CheckOptions::new().content(true)).unwrap(), []);
    }

    // Everything a merge reads from the other copy comes from one snapshot:
    // a change to the other file from another connection while the merge
    // runs (here: all its chunks deleted, after the copies are loaded) never
    // makes this copy commit content without its chunks.
    #[test]
    fn merge_reads_the_other_copy_in_one_snapshot() {
        let dir = tempfile::tempdir().unwrap();
        let c = Container::create_in_memory(CreateOptions::new()).unwrap();
        let a = copy_of(&c, &dir.path().join("a.amqhora"), OpenOptions::new());
        let b_path = dir.path().join("b.amqhora");
        let b = copy_of(&c, &b_path, OpenOptions::new());
        let f = b.create_file(
            Id::ROOT,
            "f",
            FileOptions::new().content(b"only in b").version(VersionOptions::new().media_type("text/plain")),
        );
        let f = f.unwrap();
        AFTER_LOAD.with(|h| {
            *h.borrow_mut() = Some(Box::new(move || {
                let other = rusqlite::Connection::open(&b_path).unwrap();
                other.busy_timeout(std::time::Duration::ZERO).unwrap();
                // refused while the merge holds its snapshot of b
                let _ = other.execute("DELETE FROM blob_chunks", []);
            }))
        });
        let merged = a.merge(&b);
        AFTER_LOAD.with(|h| h.borrow_mut().take());
        merged.unwrap();
        assert_eq!(a.read(f).unwrap().unwrap(), b"only in b");
        assert_eq!(a.maintenance().check(CheckOptions::new().content(true)).unwrap(), []);
    }

    #[test]
    fn merge_key_errors() {
        let dir = tempfile::tempdir().unwrap();
        let c = Container::create_in_memory(CreateOptions::from(cheap())).unwrap();
        let a = copy_of(&c, &dir.path().join("a.amqhora"), cheap());
        let b = copy_of(&c, &dir.path().join("b.amqhora"), cheap());
        a.encryption().add_password("pw", "").unwrap();
        a.encryption().lock();
        assert_eq!(code(b.merge(&a)), Code::Locked, "both locked");
        b.encryption().add_password("pw", "").unwrap(); // a data key of its own
        assert_eq!(code(b.merge(&a)), Code::WrongKey, "two data keys");
        a.encryption().unlock("pw").unwrap();
        b.encryption().lock();
        assert_eq!(code(b.merge(&a)), Code::WrongKey, "two data keys");
        assert!(!b.encryption().is_unlocked(), "a failed merge left b unlocked");
    }

    // A key that goes stale after the merge forgot stale keys (other
    // connections changed the copies' key ID) is found by the merge's key check:
    // LOCKED, and the key is wiped and forgotten, whichever copy held it.
    #[test]
    fn a_merge_forgets_a_key_found_stale() {
        let dir = tempfile::tempdir().unwrap();
        let c = Container::create_in_memory(CreateOptions::from(cheap())).unwrap();
        c.encryption().add_password("pw", "").unwrap();
        for (n, holds) in [(true, false), (false, true), (true, true)].into_iter().enumerate() {
            let a_path = dir.path().join(format!("a{n}.amqhora"));
            let b_path = dir.path().join(format!("b{n}.amqhora"));
            let a = copy_of(&c, &a_path, cheap());
            let b = copy_of(&c, &b_path, cheap());
            for (holder, unlocked) in [(&a, holds.0), (&b, holds.1)] {
                if unlocked {
                    holder.encryption().unlock("pw").unwrap();
                }
            }
            // both copies get another key ID, the same, from other connections
            BEFORE_CHECK.with(|h| {
                *h.borrow_mut() = Some(Box::new(move || {
                    for path in [&a_path, &b_path] {
                        let other = rusqlite::Connection::open(path).unwrap();
                        other.execute("UPDATE encryption_keys SET key_id = zeroblob(16)", []).unwrap();
                    }
                }))
            });
            let merged = a.merge(&b);
            BEFORE_CHECK.with(|h| h.borrow_mut().take());
            assert_eq!(code(merged), Code::Locked, "{holds:?}");
            assert!(
                a.guard().unwrap().key.is_none() && b.guard().unwrap().key.is_none(),
                "{holds:?}: a stale key is held"
            );
        }
    }

    // A panic in a merge leaves both copies with the keys they had: the
    // locked one stays locked, in either direction.
    #[test]
    fn a_panic_in_a_merge_restores_both_keys() {
        let dir = tempfile::tempdir().unwrap();
        let c = Container::create_in_memory(CreateOptions::from(cheap())).unwrap();
        c.encryption().add_password("pw", "").unwrap();
        let a = copy_of(&c, &dir.path().join("a.amqhora"), cheap());
        let b = copy_of(&c, &dir.path().join("b.amqhora"), cheap());
        a.encryption().unlock("pw").unwrap();
        AFTER_LOAD.with(|h| *h.borrow_mut() = Some(Box::new(|| panic!("in the merge"))));
        for (x, y) in [(&a, &b), (&b, &a)] {
            let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| x.merge(y)));
            assert!(r.is_err(), "no panic");
            assert!(a.encryption().is_unlocked(), "a lost its key");
            assert!(!b.encryption().is_unlocked(), "b kept a key it did not have");
        }
        AFTER_LOAD.with(|h| h.borrow_mut().take());
        b.merge(&a).unwrap();
        assert!(b.encryption().is_unlocked());
    }

    // A copy without keys that holds a sealed name (a damaged file) is
    // LOCKED for a merge that must seal the name anew, in either direction;
    // nothing changes.
    #[test]
    fn merge_of_a_sealed_name_without_keys_is_locked() {
        let dir = tempfile::tempdir().unwrap();
        let c = Container::create_in_memory(CreateOptions::new()).unwrap();
        c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        let a = copy_of(&c, &dir.path().join("a.amqhora"), OpenOptions::new());
        let b = copy_of(&c, &dir.path().join("b.amqhora"), OpenOptions::new());
        b.guard()
            .unwrap()
            .conn
            .execute("UPDATE nodes SET name = x'61', name_mac = zeroblob(32) WHERE parent_id IS NOT NULL", [])
            .unwrap();
        let (dump_a, dump_b) = (a.maintenance().dump().unwrap(), b.maintenance().dump().unwrap());
        assert_eq!(code(a.merge(&b)), Code::Locked);
        assert_eq!(code(b.merge(&a)), Code::Locked);
        assert!(a.maintenance().dump().unwrap() == dump_a && b.maintenance().dump().unwrap() == dump_b);
    }

    /// Runs `stmts` on `c` without the checks that would stop them.
    fn damage(c: &Container, stmts: &str) {
        let g = c.guard().unwrap();
        let trigger: String = g
            .conn
            .query_row("SELECT sql FROM sqlite_schema WHERE name = 'nodes_parent_update'", [], |r| r.get(0))
            .unwrap();
        g.conn
            .execute_batch(&format!(
                "PRAGMA foreign_keys = 0; PRAGMA ignore_check_constraints = 1; DROP TRIGGER nodes_parent_update; \
                 {stmts}; {trigger}; PRAGMA ignore_check_constraints = 0; PRAGMA foreign_keys = 1;"
            ))
            .unwrap();
    }

    // A copy whose node with the root's ID is missing, has a tombstone, is
    // not the root or has a parent is CORRUPT for a merge, in either
    // direction, after OTHER_CONTAINER and before WRONG_KEY; nothing changes.
    #[test]
    fn merge_refuses_a_damaged_root() {
        let dir = tempfile::tempdir().unwrap();
        let up = "x'01000000000000000000000000000001'";
        let cases = [
            ("tombstone", "INSERT INTO tombstones (id, kind) VALUES (zeroblob(16), 'node')".to_owned()),
            ("missing", "UPDATE nodes SET id = x'01000000000000000000000000000099' WHERE id = zeroblob(16)".to_owned()),
            ("not root", format!("UPDATE nodes SET type = 'folder', parent_id = {up} WHERE id = zeroblob(16)")),
            ("parent", format!("UPDATE nodes SET parent_id = {up} WHERE id = zeroblob(16)")),
        ];
        for (n, (name, stmt)) in cases.iter().enumerate() {
            let c = Container::create_in_memory(CreateOptions::from(cheap())).unwrap();
            let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
            c.write(f, b"x", VersionOptions::new().media_type("text/plain")).unwrap();
            // a folder for the root to hang from
            sql(
                &c,
                &format!(
                    "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) \
                     VALUES ({up}, zeroblob(16), 'folder', 'up', 1, 1, 1)"
                ),
                [],
            );
            let a = copy_of(&c, &dir.path().join(format!("a{n}.amqhora")), cheap());
            let b = copy_of(&c, &dir.path().join(format!("b{n}.amqhora")), cheap());
            damage(&b, stmt);
            // as stored: the dump refuses a damaged root
            let (rows_a, rows_b) = (stored_rows(&a), stored_rows(&b));
            assert_eq!(code(a.merge(&b)), Code::Corrupt, "{name}: a merges b");
            assert_eq!(code(b.merge(&a)), Code::Corrupt, "{name}: b merges a");
            assert!(stored_rows(&a) == rows_a && stored_rows(&b) == rows_b, "{name}: a failed merge changed a copy");
            // another container comes first
            let other = Container::create_in_memory(CreateOptions::from(cheap())).unwrap();
            assert_eq!(code(b.merge(&other)), Code::OtherContainer, "{name}: another container");
            // two data keys come after
            a.encryption().add_password("pw", "").unwrap();
            b.encryption().add_password("pw", "").unwrap();
            assert_eq!(code(a.merge(&b)), Code::Corrupt, "{name} with two data keys: a merges b");
            assert_eq!(code(b.merge(&a)), Code::Corrupt, "{name} with two data keys: b merges a");
        }
    }

    #[test]
    fn merge_node_properties_the_same_way_in_both_directions() {
        let dir = tempfile::tempdir().unwrap();
        let at = |name: &str| dir.path().join(name);
        let c = Container::create_in_memory(CreateOptions::new()).unwrap();
        let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        let g = c.create_file(Id::ROOT, "g", FileOptions::new()).unwrap();
        let a = copy_of(&c, &at("a.amqhora"), OpenOptions::new());
        let b = copy_of(&c, &at("b.amqhora"), OpenOptions::new());
        let prop = |c: &Container, n: Id, k: &str, v: SqlValue| {
            sql(c, "INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)", params![n, k, v]);
        };
        prop(&a, f, "k", SqlValue::Text(b"1".to_vec()));
        prop(&a, f, "only-a", SqlValue::Text(b"a".to_vec()));
        prop(&a, f, "n", SqlValue::Integer(7));
        prop(&a, f, "mixed", SqlValue::Blob(vec![1]));
        prop(&a, g, "k", SqlValue::Text(b"a".to_vec()));
        prop(&b, f, "k", SqlValue::Text(b"2".to_vec()));
        prop(&b, f, "only-b", SqlValue::Text(b"b".to_vec()));
        prop(&b, f, "n", SqlValue::Real(6.5));
        prop(&b, f, "mixed", SqlValue::Text(b"text".to_vec()));
        prop(&b, g, "k", SqlValue::Text(b"b".to_vec()));
        b.trash().purge(g).unwrap();
        let x = copy_of(&a, &at("x.amqhora"), OpenOptions::new());
        let y = copy_of(&b, &at("y.amqhora"), OpenOptions::new());
        x.merge(&b).unwrap();
        y.merge(&a).unwrap();
        let props = |c: &Container| -> Vec<String> {
            let inner = c.guard().unwrap();
            let mut stmt = inner
                .conn
                .prepare("SELECT lower(hex(node_id)), key, quote(value) FROM node_properties ORDER BY 1, 2")
                .unwrap();
            stmt.query_map([], |r| {
                Ok(format!("{} {}={}", r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?))
            })
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap()
        };
        let h = f.hex();
        let want = [
            format!("{h} k='2'"),
            format!("{h} mixed=X'01'"),
            format!("{h} n=7"),
            format!("{h} only-a='a'"),
            format!("{h} only-b='b'"),
        ];
        assert_eq!(props(&x), want, "x");
        assert_eq!(props(&y), want, "y");
    }

    #[test]
    fn merge_keeps_compression() {
        let dir = tempfile::tempdir().unwrap();
        let c = Container::create_in_memory(CreateOptions::new()).unwrap();
        let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        let a = copy_of(&c, &dir.path().join("a.amqhora"), OpenOptions::new());
        let b = copy_of(&c, &dir.path().join("b.amqhora"), OpenOptions::new());
        b.write(f, b"abc", VersionOptions::new().media_type("text/plain")).unwrap();
        sql(&b, "UPDATE blobs SET compression = 'deflate'", []);
        a.merge(&b).unwrap();
        let compression: String =
            a.guard().unwrap().conn.query_row("SELECT compression FROM blobs", [], |r| r.get(0)).unwrap();
        assert_eq!(compression, "deflate");
        assert_eq!(code(a.read(f)), Code::UnsupportedVersion, "reading compressed content");
    }

    // The same key row with different labels: the larger label by bytes
    // wins in both directions (no label is smallest), copied byte for byte.
    #[test]
    fn merge_keeps_the_larger_key_label_in_both_directions() {
        let label = |c: &Container| -> SqlValue {
            c.guard()
                .unwrap()
                .conn
                .query_row("SELECT label FROM encryption_keys", [], |r| Ok(SqlValue::from(r.get_ref(0)?)))
                .unwrap()
        };
        let cases: [(&str, &str, SqlValue); 4] = [
            ("'a'", "'b'", SqlValue::text("b")),
            ("'b'", "'ab'", SqlValue::text("b")),
            ("NULL", "''", SqlValue::text("")),
            ("CAST(x'ff' AS TEXT)", "'z'", SqlValue::Text(vec![0xff])),
        ];
        for (x, y, want) in cases {
            for flip in [false, true] {
                let dir = tempfile::tempdir().unwrap();
                let c = Container::create_in_memory(CreateOptions::from(cheap())).unwrap();
                c.encryption().add_password("pw", "").unwrap();
                let a = copy_of(&c, &dir.path().join("a.amqhora"), cheap());
                let b = copy_of(&c, &dir.path().join("b.amqhora"), cheap());
                a.encryption().unlock("pw").unwrap();
                b.encryption().unlock("pw").unwrap();
                let (lx, ly) = if flip { (y, x) } else { (x, y) };
                sql(&a, &format!("UPDATE encryption_keys SET label = {lx}"), []);
                sql(&b, &format!("UPDATE encryption_keys SET label = {ly}"), []);
                a.merge(&b).unwrap();
                assert_eq!(label(&a), want, "{x} {y} flip {flip}");
                let changes = total_changes(&a);
                a.merge(&b).unwrap();
                assert_eq!(total_changes(&a), changes, "{x} {y} flip {flip}: merging again wrote");
            }
        }
    }

    #[test]
    fn merge_drops_a_signature_whose_payload_is_not_utf8() {
        let dir = tempfile::tempdir().unwrap();
        let c = Container::create_in_memory(CreateOptions::new()).unwrap();
        let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        let v = c.write(f, b"abc", VersionOptions::new().media_type("text/plain")).unwrap();
        let a = copy_of(&c, &dir.path().join("a.amqhora"), OpenOptions::new());
        let b = copy_of(&c, &dir.path().join("b.amqhora"), OpenOptions::new());
        let sid = b.signatures().sign_version(f, v, &SigningKey::from_bytes(&[0; 32]), "").unwrap();
        sql(&b, "UPDATE signatures SET payload = x'ff'", []);
        // a never had the signature: nothing to report there; b loses it
        assert_eq!(a.merge(&b).unwrap(), []);
        assert!(a.signatures().all().unwrap().is_empty(), "signatures left");
        assert_eq!(b.merge(&a).unwrap(), [Conflict { kind: ConflictKind::Unsigned, id: sid }]);
        assert!(b.signatures().all().unwrap().is_empty(), "signatures left");
    }

    #[test]
    fn version_strings_with_numbers_of_any_size() {
        let big = "99999999999999999999"; // more than i64
        assert_eq!(increment_label(big), "100000000000000000000");
        assert_eq!(increment_label(&format!("2.1.{big}")), "2.1.100000000000000000000");
        for (parent, v, want) in [
            (big, "100000000000000000000", true),
            ("100000000000000000000", big, false),
            (big, &format!("{big}.1.1")[..], true),
            ("2", "10", true),
            ("10", "9", false),
            ("2.1.1", "2.1.2", true),
            ("2.1.1", "2.2.1", false),
        ] {
            assert_eq!(descends_from(Some(parent), v), want, "descends_from({parent}, {v})");
        }
    }

    // Merges two copies of 4,000 files written 20 times each (as pruning
    // leaves them: the current version and 19 version tombstones), each copy
    // with a new version of half of the files.
    #[test]
    fn merge_speed() {
        const FILES: usize = 4000;
        const WRITES: usize = 20;
        use sha2::Digest;
        let n = WRITES as i64;
        let dir = tempfile::tempdir().unwrap();
        let c = Container::create_in_memory(CreateOptions::new()).unwrap();
        let id = |n: usize| format!("{n:016}").into_bytes();
        let mut ids = Vec::new();
        c.guard().unwrap()
            .transaction(true, |i| {
                for k in 0..FILES {
                    let f = Id(id(k + 1).try_into().unwrap());
                    ids.push(f);
                    i.conn.execute(
                        "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at, change_count) \
                         VALUES (?, ?, 'file', ?, 0, ?, 0, ?)",
                        params![f, Id::ROOT, format!("f{k}"), n, n],
                    ).db()?;
                    for w in 1..WRITES {
                        i.conn.execute(
                            "INSERT INTO tombstones VALUES (?, 'version', ?, ?)",
                            params![id(FILES + k * WRITES + w), f, w.to_string()],
                        ).db()?;
                    }
                    let content = format!("{k} {WRITES}").into_bytes();
                    let hash = sha2::Sha256::digest(&content).to_vec();
                    let v = id(FILES + k * WRITES + WRITES);
                    i.conn.execute("INSERT INTO blobs (hash, size) VALUES (?, ?)", params![hash, content.len() as i64]).db()?;
                    i.conn.execute("INSERT INTO blob_chunks VALUES (?, 0, ?, ?)", params![hash, content.len() as i64, content]).db()?;
                    i.conn.execute(
                        "INSERT INTO versions (id, node_id, version, blob_hash, media_type, created_at) \
                         VALUES (?, ?, ?, ?, 'text/plain', ?)",
                        params![v, f, WRITES.to_string(), hash, n],
                    ).db()?;
                    i.conn.execute("UPDATE nodes SET head_version_id = ? WHERE id = ?", params![v, f]).db()?;
                }
                Ok(())
            })
            .unwrap();
        let a = copy_of(&c, &dir.path().join("a.amqhora"), OpenOptions::new());
        let b = copy_of(&c, &dir.path().join("b.amqhora"), OpenOptions::new());
        for (k, &f) in ids.iter().enumerate() {
            let side = if k % 2 == 1 { &b } else { &a };
            side.write(f, format!("{k} new").as_bytes(), VersionOptions::new().media_type("text/plain")).unwrap();
        }
        let start = Instant::now();
        let conflicts = a.merge(&b).unwrap();
        let took = start.elapsed();
        println!("{FILES} files, {WRITES} writes each: merged in {took:?}");
        assert!(conflicts.is_empty(), "{} conflicts", conflicts.len());
        // an unoptimised build is several times slower
        let limit = if cfg!(debug_assertions) { 60 } else { 10 };
        assert!(took.as_secs() < limit, "merging took {took:?}");
        let problems = a.maintenance().check(CheckOptions::new().content(true)).unwrap();
        assert!(problems.is_empty(), "problems: {:?}", &problems[..problems.len().min(3)]);
    }

    // A write after a version string beyond i64 continues it as digits, as in
    // Dart.
    #[test]
    fn write_after_a_huge_version_string() {
        let c = Container::create_in_memory(CreateOptions::new()).unwrap();
        let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        c.set_keep_copies(f, None).unwrap();
        c.write(f, b"1", VersionOptions::new().media_type("text/plain")).unwrap();
        sql(&c, "UPDATE versions SET version = '99999999999999999999'", []);
        c.write(f, b"2", VersionOptions::new().media_type("text/plain")).unwrap();
        let vs = c.versions(f).unwrap();
        assert_eq!(vs.last().unwrap().label, "100000000000000000000");
    }

    // A merge sets its guard triggers aside and puts them back: if one is
    // missing it fails instead of putting back fewer.
    #[test]
    fn merge_with_a_guard_missing_fails() {
        let dir = tempfile::tempdir().unwrap();
        let at = |name: &str| dir.path().join(name);
        let c = Container::create(at("base.amqhora"), CreateOptions::new()).unwrap();
        let x = copy_of(&c, &at("x.amqhora"), OpenOptions::new());
        c.close().unwrap();
        x.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
        let y = copy_of(&x, &at("y.amqhora"), OpenOptions::new());
        x.create_file(Id::ROOT, "b.txt", FileOptions::new()).unwrap();
        y.guard()
            .unwrap()
            .conn
            .execute_batch(&format!("DROP TRIGGER {}", MERGE_GUARDS[MERGE_GUARDS.len() - 1]))
            .unwrap();
        assert_eq!(code(y.merge(&x)), Code::Corrupt);
    }

    // Content only the other copy has is copied chunk by chunk; the check
    // step finds every damage of its chunks first: a gap, a missing last
    // chunk, a chunk whose data is not as long as its size, sizes that do not
    // add up to the blob's. CORRUPT, and nothing changes.
    #[test]
    fn merge_checks_the_other_copys_chunks() {
        let dir = tempfile::tempdir().unwrap();
        let at = |name: &str| dir.path().join(name);
        let c = Container::create(at("base.amqhora"), CreateOptions::new().chunk_size(4)).unwrap();
        let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        let x = copy_of(&c, &at("x.amqhora"), OpenOptions::new());
        c.write(f, b"abcdefghij", VersionOptions::new().media_type("text/plain")).unwrap();
        let cases = [
            "DELETE FROM blob_chunks WHERE seq = 1",
            "DELETE FROM blob_chunks WHERE seq = 2",
            "DELETE FROM blob_chunks WHERE seq = 0",
            "UPDATE blob_chunks SET seq = seq + 10",
            "UPDATE blob_chunks SET size = 3 WHERE seq = 0",
            "UPDATE blob_chunks SET data = x'01' WHERE seq = 2",
            "UPDATE blobs SET size = 11",
            "UPDATE blobs SET size = 9",
        ];
        for (n, stmts) in cases.iter().enumerate() {
            let y = copy_of(&c, &at(&format!("y{n}.amqhora")), OpenOptions::new());
            damage(&y, stmts);
            let before = total_changes(&x);
            assert_eq!(x.merge(&y).map_err(|e| e.code()).err(), Some(Some(Code::Corrupt)), "{stmts}");
            assert_eq!(total_changes(&x), before, "{stmts}");
        }
        let y = copy_of(&c, &at("y.amqhora"), OpenOptions::new());
        x.merge(&y).unwrap();
        assert_eq!(x.read(f).unwrap().unwrap(), b"abcdefghij");
    }

    // A sealed chunk stored uncompressed is its size plus the sealing's
    // overhead long; a sealed chunk of another length is CORRUPT for a merge.
    #[test]
    fn merge_checks_the_length_of_sealed_chunks() {
        let dir = tempfile::tempdir().unwrap();
        let at = |name: &str| dir.path().join(name);
        let c = Container::create(at("base.amqhora"), CreateOptions::from(cheap()).chunk_size(4)).unwrap();
        c.encryption().add_password("pw", "").unwrap();
        let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        let x = copy_of(&c, &at("x.amqhora"), cheap());
        x.encryption().unlock("pw").unwrap();
        c.write(f, b"abcdefghij", VersionOptions::new().media_type("text/plain").sealing(crate::Sealing::Sealed))
            .unwrap();
        for (n, stmts) in ["UPDATE blob_chunks SET data = substr(data, 2) WHERE seq = 1"].iter().enumerate() {
            let y = copy_of(&c, &at(&format!("y{n}.amqhora")), cheap());
            damage(&y, stmts);
            let before = total_changes(&x);
            assert_eq!(x.merge(&y).map_err(|e| e.code()).err(), Some(Some(Code::Corrupt)), "{stmts}");
            assert_eq!(total_changes(&x), before, "{stmts}");
        }
        let y = copy_of(&c, &at("y.amqhora"), cheap());
        x.merge(&y).unwrap();
        assert_eq!(x.read(f).unwrap().unwrap(), b"abcdefghij");
    }

    // A signature in both copies with the same ID but different rows: the
    // merge chooses by data, not by side. The row whose payload matches the
    // merged version wins in both directions, and merging again changes
    // nothing.
    #[test]
    fn merge_keeps_the_intact_row_of_a_signature_in_both_copies() {
        let dir = tempfile::tempdir().unwrap();
        let c = Container::create_in_memory(CreateOptions::new()).unwrap();
        let f = c.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        let v = c.write(f, b"abc", VersionOptions::new().media_type("text/plain")).unwrap();
        let sid = c.signatures().sign_version(f, v, &SigningKey::from_bytes(&[0; 32]), "signer").unwrap();
        let want = c.signatures().all().unwrap();
        for intact_into in [true, false] {
            let intact = copy_of(&c, &dir.path().join(format!("intact-{intact_into}.amqhora")), OpenOptions::new());
            let damaged = copy_of(&c, &dir.path().join(format!("damaged-{intact_into}.amqhora")), OpenOptions::new());
            sql(&damaged, "UPDATE signatures SET payload = CAST(x'ff' || payload AS BLOB) WHERE id = ?", [sid.sql()]);
            let (into, from) = if intact_into { (&intact, &damaged) } else { (&damaged, &intact) };
            assert_eq!(into.merge(from).unwrap(), [], "intact into {intact_into}");
            assert!(into.signatures().all().unwrap() == want, "intact into {intact_into}: signatures");
            let changes = total_changes(into);
            assert_eq!(into.merge(from).unwrap(), [], "intact into {intact_into}: merging again");
            assert_eq!(total_changes(into) - changes, 0, "intact into {intact_into}: merging again changed rows");
        }
    }

    #[test]
    fn suffixes() {
        assert_eq!(suffixed("notes.md", 2), "notes (2).md");
        assert_eq!(suffixed(".profile", 2), ".profile (2)");
        assert_eq!(suffixed("a", 10), "a (10)");
        let long = "x".repeat(255);
        assert_eq!(suffixed(&long, 2), format!("{} (2)", "x".repeat(251)));
        let ext = format!("a.{}", "y".repeat(252));
        assert_eq!(suffixed(&ext, 2).len(), 255);
    }

    // A copy that pruned a long chain of versions the other keeps: every
    // parent resolves through the whole chain, without recursion per version
    // (decision D9).
    #[test]
    fn merge_a_long_pruned_chain() {
        let dir = tempfile::tempdir().unwrap();
        let a = Container::create_in_memory(CreateOptions::new()).unwrap();
        let f = a.create_file(Id::ROOT, "f", FileOptions::new()).unwrap();
        a.set_keep_copies(f, None).unwrap();
        for k in 0..3000 {
            a.write(f, k.to_string().as_bytes(), VersionOptions::new().media_type("text/plain")).unwrap();
        }
        let b = copy_of(&a, &dir.path().join("b.amqhora"), OpenOptions::new());
        b.set_keep_copies(f, Some(0)).unwrap();
        assert_eq!(b.versions(f).unwrap().len(), 1);
        let merged = std::thread::Builder::new()
            .stack_size(1 << 20)
            .spawn(move || a.merge(&b).map(|conflicts| (conflicts, a.versions(f).map(|v| v.len()))))
            .unwrap()
            .join()
            .unwrap()
            .unwrap();
        assert!(merged.0.is_empty(), "{:?}", merged.0);
        assert_eq!(merged.1.unwrap(), 1);
    }
}
