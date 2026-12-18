//! A clean copy to share (rule R11).

use std::fs;
use std::path::{Path, PathBuf};

use super::{CleanCopyOptions, random_suffix};
use crate::container::{Inner, remove_database_files, sqlite_uri};
use crate::error::{Db, Error, Result, sqlite};
use crate::groups::Maintenance;

impl Maintenance<'_> {
    /// Writes a copy of the container to `path` without what should not
    /// travel with a shared file (rule R11): the trash, soft-deleted
    /// versions, tombstones, unused content, container signatures and,
    /// unless [`CleanCopyOptions::history`], every version but the current
    /// one of each file, and every derived `cache_` table such as the search
    /// index. The
    /// copy gets a new container ID from the ID source: it was never shared,
    /// so it has nothing to merge with. Deleted content is overwritten and
    /// the copy is vacuumed, so its free pages hold nothing. Sealed values
    /// stay sealed with the same keys.
    ///
    /// It fails with an [`std::io::ErrorKind::AlreadyExists`] error if `path`
    /// exists, without taking an ID. The copy is built under a temporary
    /// name next to `path`, which holds an empty file meanwhile, and renamed
    /// into place at the end. On failure nothing is left behind.
    pub fn clean_copy(&self, path: impl AsRef<Path>, options: CleanCopyOptions) -> Result<()> {
        let path = path.as_ref();
        let inner = self.c.guard()?;
        // the name is ours from now on
        fs::OpenOptions::new().write(true).create_new(true).open(path)?;
        let mut left = Leftovers { placeholder: Some(path), temporary: None };
        let mut temporary = path.as_os_str().to_owned();
        temporary.push(format!(".{}.tmp", random_suffix()?));
        let temporary = PathBuf::from(temporary);
        left.temporary = Some(temporary.clone());
        // a URI, so that no path is read as one
        inner.conn.execute("VACUUM INTO ?", [sqlite_uri(&temporary)?]).db()?;
        // foreign_keys and secure_delete are on, as for every container
        let mut copy = Inner::connect(Some(&temporary), inner.sources())?;
        copy.transaction(true, |c| c.clean(options.history))?;
        copy.conn.flush_prepared_statement_cache();
        copy.conn.execute_batch("VACUUM").db()?;
        copy.conn.close().map_err(|(_, e)| sqlite(e))?;
        fs::rename(&temporary, path)?;
        left.placeholder = None;
        left.temporary = None;
        Ok(())
    }
}

impl Inner {
    /// Removes from a copy what a clean copy leaves out and gives it a new
    /// container ID; the caller runs the transaction.
    fn clean(&self, history: bool) -> Result<()> {
        // the trash goes as a whole, also what was protected inside it
        let protected = self.select_ids("SELECT id FROM nodes WHERE is_deletable = 0", [])?;
        self.conn
            .execute_batch(
                "UPDATE nodes SET is_deletable = 1 WHERE is_deletable = 0;
             DELETE FROM nodes WHERE deleted_at IS NOT NULL;",
            )
            .db()?;
        for id in protected {
            self.conn.execute("UPDATE nodes SET is_deletable = 0 WHERE id = ?", [id.sql()]).db()?;
        }
        for file in self.select_ids("SELECT id FROM nodes WHERE type = 'file'", [])? {
            let gone = self.select_ids(
                "SELECT v.id FROM versions v JOIN nodes n ON n.id = v.node_id \
                 WHERE v.node_id = ? AND (v.deleted_at IS NOT NULL OR (? AND v.id IS NOT n.head_version_id))",
                params![file, !history],
            )?;
            self.remove_versions(file, &gone)?;
        }
        self.conn
            .execute_batch(
                "DELETE FROM signatures WHERE scope = 'container';
             DELETE FROM tombstones;
             DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash);",
            )
            .db()?;
        self.drop_derived_tables()?;
        self.conn
            .execute("UPDATE meta SET value = ? WHERE key = 'container_id'", [self.ids.next_id().to_string()])
            .db()?;
        Ok(())
    }
}

impl Inner {
    /// Drops every `cache_` table, the search index included: derived data
    /// may hold text of what a clean copy leaves out (rule R11). Virtual
    /// tables go first, with their shadow tables.
    fn drop_derived_tables(&self) -> Result<()> {
        loop {
            let name = self.row(
                r"SELECT name FROM sqlite_schema WHERE type = 'table' AND name LIKE 'cache\_%' ESCAPE '\'
                  ORDER BY sql NOT LIKE 'CREATE VIRTUAL%', name LIMIT 1",
                [],
                |r| Ok(r.get_ref(0).db()?.as_bytes().map(<[u8]>::to_vec).unwrap_or_default()),
            )?;
            let Some(name) = name else { return Ok(()) };
            let name = String::from_utf8(name).map_err(|_| Error::Internal("a table name is not UTF-8".into()))?;
            self.conn.execute_batch(&format!("DROP TABLE \"{}\"", name.replace('"', "\"\""))).db()?;
        }
    }
}

/// What a clean copy that fails, also by a panic, leaves behind: removed
/// when dropped.
struct Leftovers<'a> {
    placeholder: Option<&'a Path>,
    temporary: Option<PathBuf>,
}

impl Drop for Leftovers<'_> {
    fn drop(&mut self) {
        if let Some(t) = &self.temporary {
            remove_database_files(t);
        }
        if let Some(p) = self.placeholder {
            let _ = fs::remove_file(p);
        }
    }
}
