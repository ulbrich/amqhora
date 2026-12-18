//! Checking and repairing a container's physical state, and giving space
//! back to the file system.

use std::fmt;

use rusqlite::types::ValueRef;

use crate::container::Inner;
use crate::content::open_chunk;
use crate::encryption::{Hasher, SEALED_OVERHEAD};
use crate::error::{Db, Result};
use crate::groups::Maintenance;
use crate::id::{ContentHash, Id, to_hex};
use crate::rows::{RowExt, SqlValue};

/// What [`Maintenance::check`] finds wrong with a container file. The names of
/// [`ProblemKind::as_str`] are the same in every implementation.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum ProblemKind {
    /// `PRAGMA integrity_check` reports damage of the SQLite file itself.
    Integrity,
    /// A row refers to a row that does not exist (`PRAGMA foreign_key_check`).
    ForeignKey,
    /// A node that cannot be reached from the root; its parents form a cycle
    /// or lead nowhere.
    UnreachableNode,
    /// Content that no version uses; [`Maintenance::collect_garbage`] or
    /// [`Maintenance::repair`] removes it.
    OrphanedBlob,
    /// Chunks missing, of the wrong size, or not matching the content's hash.
    DamagedContent,
    /// An index that only makes queries faster is missing; the file is still
    /// a container (R9). [`Maintenance::repair`] creates it.
    MissingIndex,
    /// The register of extension tables names a table the file does not
    /// have, as when an app registers it before a migration makes it;
    /// [`Maintenance::repair`] leaves it alone.
    MissingExtensionTable,
    /// A table `x_…` that the register of extension tables does not name
    /// (R12 recommends registering every one); FTS5's own tables of a
    /// registered one are not reported.
    UnregisteredExtensionTable,
    /// A foreign key from an extension table to a core table that does not
    /// refer to that table's primary key or lacks `ON DELETE CASCADE` (R12):
    /// it could block a delete or a merge.
    ExtensionForeignKey,
    /// Text in a core table that is not UTF-8, where the operations that
    /// read it fail with `CORRUPT` (R10): a node's name, a property, a
    /// version's media type, and so on; one problem per value.
    /// [`Maintenance::repair`] leaves it alone.
    InvalidText,
}

impl ProblemKind {
    /// `integrity`, `foreign_key`, `unreachable_node`, `orphaned_blob`,
    /// `damaged_content`, `missing_index`, `missing_extension_table`,
    /// `unregistered_extension_table`, `extension_foreign_key` or
    /// `invalid_text`.
    pub fn as_str(self) -> &'static str {
        match self {
            ProblemKind::Integrity => "integrity",
            ProblemKind::ForeignKey => "foreign_key",
            ProblemKind::UnreachableNode => "unreachable_node",
            ProblemKind::OrphanedBlob => "orphaned_blob",
            ProblemKind::DamagedContent => "damaged_content",
            ProblemKind::MissingIndex => "missing_index",
            ProblemKind::MissingExtensionTable => "missing_extension_table",
            ProblemKind::UnregisteredExtensionTable => "unregistered_extension_table",
            ProblemKind::ExtensionForeignKey => "extension_foreign_key",
            ProblemKind::InvalidText => "invalid_text",
        }
    }
}

impl fmt::Display for ProblemKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// One problem [`Maintenance::check`] found.
#[derive(Clone, Debug, PartialEq, Eq)]
#[non_exhaustive]
pub struct Problem {
    /// What kind of problem.
    pub kind: ProblemKind,
    /// What is wrong, for people: a table and row, a hash or SQLite's message.
    pub detail: String,
}

impl fmt::Display for Problem {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.kind, self.detail)
    }
}

/// What [`Maintenance::check`] and [`Maintenance::repair`] look at.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CheckOptions {
    content: bool,
}

impl CheckOptions {
    /// The structure of the file, without reading every blob's content.
    pub fn new() -> Self {
        Self::default()
    }

    /// Also reads every blob's chunks and checks its hash, which reads the
    /// whole file.
    pub fn content(mut self, content: bool) -> Self {
        self.content = content;
        self
    }
}

impl Maintenance<'_> {
    /// Looks for damage of the file's physical state, which the operations
    /// always keep valid but a crash of the storage, a bug elsewhere or a hand
    /// edit can break. It returns what it finds; empty means healthy. With
    /// [`CheckOptions::content`], every blob's chunks are read and its hash
    /// checked, which reads the whole file. Sealed content is checked only
    /// while the container is unlocked; locked, only its chunk sizes are.
    pub fn check(&self, options: CheckOptions) -> Result<Vec<Problem>> {
        self.c.view(|i| i.problems(options.content))
    }

    /// Fixes what can be fixed without losing anything a user made: it
    /// creates missing optimisation indexes, rebuilds the indexes and removes content no version uses and rows that
    /// belong to nothing (chunks, properties, previews and signatures whose
    /// owner is gone). It returns what [`Maintenance::check`] still finds
    /// afterwards: damaged content and broken nodes or versions need a backup.
    pub fn repair(&self, options: CheckOptions) -> Result<Vec<Problem>> {
        self.c.change(|i, _| {
            for name in i.missing_indexes()? {
                i.create_index(name)?;
            }
            i.conn
                .execute_batch(
                    "REINDEX;
                 DELETE FROM blob_chunks WHERE blob_hash NOT IN (SELECT hash FROM blobs);
                 DELETE FROM node_properties WHERE node_id NOT IN (SELECT id FROM nodes);
                 DELETE FROM previews WHERE node_id NOT IN (SELECT id FROM nodes);
                 DELETE FROM signatures WHERE version_id IS NOT NULL AND version_id NOT IN (SELECT id FROM versions);
                 DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash);",
                )
                .db()?;
            Ok(())
        })?;
        self.check(options)
    }

    /// Gives the space of deleted data back to the file system (incremental
    /// vacuum) and returns how many bytes the file shrank by. Deleted data is
    /// overwritten as it is deleted (`secure_delete`), so this is about size,
    /// not privacy. It changes nothing a reader sees.
    pub fn compact(&self) -> Result<u64> {
        let inner = self.c.guard()?;
        let pragma =
            |name: &str| -> Result<i64> { inner.conn.query_row(&format!("PRAGMA {name}"), [], |r| r.get(0)).db() };
        let page_size = pragma("page_size")?;
        let before = pragma("page_count")?;
        // it frees one page per step: every row must be read
        let mut stmt = inner.conn.prepare("PRAGMA incremental_vacuum").db()?;
        let mut rows = stmt.query([]).db()?;
        while rows.next().db()?.is_some() {}
        drop(rows);
        drop(stmt);
        let after = pragma("page_count")?;
        Ok(u64::try_from(before.saturating_sub(after).saturating_mul(page_size)).unwrap_or(0))
    }
}

/// The nodes that cannot be reached from the root.
pub(crate) const UNREACHABLE_SQL: &str = concat!(
    "WITH RECURSIVE down(id) AS (SELECT id FROM nodes WHERE parent_id IS NULL",
    child_step!(),
    ") SELECT id FROM nodes WHERE id NOT IN (SELECT id FROM down) ORDER BY id"
);

/// The tables `x_…` the register does not name, but the shadow tables of an
/// FTS5 table (which R9 allows next to it); as `table <name>`.
const UNREGISTERED_SQL: &str = "\
SELECT CAST('table ' || name AS BLOB) FROM sqlite_schema AS t \
WHERE type = 'table' AND substr(name, 1, 2) = 'x_' \
  AND name NOT IN (SELECT name FROM extension_tables) \
  AND NOT EXISTS (SELECT 1 FROM sqlite_schema AS v WHERE v.type = 'table' AND v.rootpage = 0 \
    AND t.name IN (v.name || '_data', v.name || '_idx', v.name || '_content', v.name || '_docsize', \
      v.name || '_config')) \
ORDER BY name";

/// The foreign keys from extension tables to other tables that do not refer
/// to the other table's primary key, column by column, or lack `ON DELETE
/// CASCADE` (R12); as `table <name>: foreign key (<columns>) to <table>`, in
/// the order of the table's definition (SQLite numbers them backwards).
const EXTENSION_FK_SQL: &str = "\
WITH f AS ( \
  SELECT t.name AS tbl, k.id, k.seq, k.\"table\" AS parent, k.\"from\" AS col, k.\"to\" AS target, k.on_delete \
  FROM sqlite_schema AS t, pragma_foreign_key_list(t.name) AS k \
  WHERE t.type = 'table' AND t.rootpage <> 0 \
    AND (substr(t.name, 1, 2) = 'x_' OR substr(t.name, 1, 6) = 'cache_') \
    AND NOT (substr(k.\"table\", 1, 2) = 'x_' OR substr(k.\"table\", 1, 6) = 'cache_')) \
SELECT CAST('table ' || tbl || ': foreign key (' || group_concat(col, ', ') || ') to ' || parent AS BLOB) \
FROM f GROUP BY tbl, id \
HAVING max(on_delete <> 'CASCADE' OR (target IS NOT NULL AND lower(target) IS NOT \
    (SELECT lower(name) FROM pragma_table_info(parent) WHERE pk = seq + 1))) \
  OR count(*) <> (SELECT count(*) FROM pragma_table_info(parent) WHERE pk > 0) \
ORDER BY tbl, id DESC";

/// Every text value of the core tables that operations read as text, but
/// those of `meta` (which `open` checks) and those that CHECK constraints
/// confine to ASCII (which `quick_check` checks): the column, the row (its
/// ID or key in hex, or the name of an extension table) and the bytes.
/// SQLite has no test for UTF-8, so the library does it.
const TEXT_SQL: &str = "\
SELECT 'container_properties.key', lower(hex(key)), CAST(key AS BLOB) FROM container_properties \
UNION ALL SELECT 'container_properties.value', lower(hex(key)), CAST(value AS BLOB) FROM container_properties \
UNION ALL SELECT 'nodes.name', lower(hex(id)), CAST(name AS BLOB) FROM nodes WHERE typeof(name) = 'text' \
UNION ALL SELECT 'nodes.role', lower(hex(id)), CAST(role AS BLOB) FROM nodes WHERE typeof(role) = 'text' \
UNION ALL SELECT 'versions.media_type', lower(hex(id)), CAST(media_type AS BLOB) FROM versions \
UNION ALL SELECT 'versions.comment', lower(hex(id)), CAST(comment AS BLOB) FROM versions \
  WHERE typeof(comment) = 'text' \
UNION ALL SELECT 'versions.created_by', lower(hex(id)), CAST(created_by AS BLOB) FROM versions \
  WHERE typeof(created_by) = 'text' \
UNION ALL SELECT 'node_properties.key', lower(hex(node_id)) || ' ' || lower(hex(key)), CAST(key AS BLOB) \
  FROM node_properties \
UNION ALL SELECT 'node_properties.value', lower(hex(node_id)) || ' ' || lower(hex(key)), CAST(value AS BLOB) \
  FROM node_properties WHERE typeof(value) = 'text' \
UNION ALL SELECT 'extension_tables.purpose', lower(hex(name)), CAST(purpose AS BLOB) FROM extension_tables \
UNION ALL SELECT 'extension_tables.owner', lower(hex(name)), CAST(owner AS BLOB) FROM extension_tables \
  WHERE typeof(owner) = 'text' \
UNION ALL SELECT 'encryption_keys.kdf_params', lower(hex(id)), CAST(kdf_params AS BLOB) FROM encryption_keys \
  WHERE typeof(kdf_params) = 'text' \
UNION ALL SELECT 'encryption_keys.label', lower(hex(id)), CAST(label AS BLOB) FROM encryption_keys \
  WHERE typeof(label) = 'text' \
UNION ALL SELECT 'signatures.signer', lower(hex(id)), CAST(signer AS BLOB) FROM signatures \
  WHERE typeof(signer) = 'text' \
UNION ALL SELECT 'tombstones.version', lower(hex(id)), CAST(version AS BLOB) FROM tombstones \
  WHERE typeof(version) = 'text'";

impl Inner {
    fn problems(&self, content: bool) -> Result<Vec<Problem>> {
        let mut problems = Vec::new();
        let mut add = |kind, detail: String| problems.push(Problem { kind, detail });
        // table by table with a virtual table in the file: never FTS5's own
        // checks on an index the library did not build
        for q in self.integrity_pragmas("integrity_check")? {
            let mut stmt = self.conn.prepare(&q).db()?;
            let mut rows = stmt.query([]).db()?;
            while let Some(r) = rows.next().db()? {
                let line = lossy(r.get_ref(0).db()?);
                if line != "ok" {
                    add(ProblemKind::Integrity, line);
                }
            }
        }
        // table by table: a foreign key to columns that are not unique makes
        // SQLite refuse to check its table, and only that table
        let tables = self.rows(
            "SELECT name FROM sqlite_schema WHERE type = 'table' AND rootpage <> 0 ORDER BY name",
            [],
            |r| Ok(bytes(r.get_ref(0).db()?)),
        )?;
        for table in tables {
            let mut stmt =
                self.conn.prepare("SELECT \"table\", rowid, parent FROM pragma_foreign_key_check(?)").db()?;
            let checked = (|| -> rusqlite::Result<Vec<String>> {
                let mut rows = stmt.query([&table])?;
                let mut found = Vec::new();
                while let Some(r) = rows.next()? {
                    let row = match r.get_ref(1)? {
                        ValueRef::Integer(n) => n.to_string(),
                        _ => "null".to_owned(),
                    };
                    let (table, parent) = (lossy(r.get_ref(0)?), lossy(r.get_ref(2)?));
                    found.push(format!("{table} row {row} refers to a missing {parent}"));
                }
                Ok(found)
            })();
            match checked {
                Ok(found) => found.into_iter().for_each(|d| add(ProblemKind::ForeignKey, d)),
                Err(_) => add(
                    ProblemKind::ForeignKey,
                    format!("{} has a foreign key to columns that are not unique", String::from_utf8_lossy(&table)),
                ),
            }
        }
        {
            let mut stmt = self.conn.prepare(UNREACHABLE_SQL).db()?;
            let mut rows = stmt.query([]).db()?;
            while let Some(r) = rows.next().db()? {
                let raw = bytes(r.get_ref(0).db()?);
                match Id::from_slice(&raw) {
                    Some(id) => add(ProblemKind::UnreachableNode, format!("node {id}")),
                    None => add(ProblemKind::UnreachableNode, format!("node {}", to_hex(&raw))),
                }
            }
        }
        {
            let mut stmt = self
                .conn
                .prepare(
                    "SELECT hash FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash) \
                 ORDER BY hash",
                )
                .db()?;
            let mut rows = stmt.query([]).db()?;
            while let Some(r) = rows.next().db()? {
                add(ProblemKind::OrphanedBlob, format!("blob {}", to_hex(&bytes(r.get_ref(0).db()?))));
            }
        }
        for name in self.missing_indexes()? {
            add(ProblemKind::MissingIndex, format!("index {name}"));
        }
        {
            let mut stmt = self
                .conn
                .prepare(
                    "SELECT name FROM extension_tables WHERE name NOT IN \
                 (SELECT name FROM sqlite_schema WHERE type = 'table') ORDER BY name",
                )
                .db()?;
            let mut rows = stmt.query([]).db()?;
            while let Some(r) = rows.next().db()? {
                add(ProblemKind::MissingExtensionTable, format!("table {}", lossy(r.get_ref(0).db()?)));
            }
        }
        for (kind, sql) in [
            (ProblemKind::UnregisteredExtensionTable, UNREGISTERED_SQL),
            (ProblemKind::ExtensionForeignKey, EXTENSION_FK_SQL),
        ] {
            let mut stmt = self.conn.prepare(sql).db()?;
            let mut rows = stmt.query([]).db()?;
            while let Some(r) = rows.next().db()? {
                add(kind, lossy(r.get_ref(0).db()?));
            }
        }
        {
            // sorted here, not by SQLite: the order of a compound query is
            // not defined
            let mut found = Vec::new();
            let mut stmt = self.conn.prepare(TEXT_SQL).db()?;
            let mut rows = stmt.query([]).db()?;
            while let Some(r) = rows.next().db()? {
                if std::str::from_utf8(&bytes(r.get_ref(2).db()?)).is_err() {
                    found.push(format!("{} of {} is not UTF-8", lossy(r.get_ref(0).db()?), lossy(r.get_ref(1).db()?)));
                }
            }
            found.sort();
            found.into_iter().for_each(|d| add(ProblemKind::InvalidText, d));
        }
        if !content {
            return Ok(problems);
        }
        let blobs = self.rows(
            "SELECT hash, size, encryption IS NOT NULL, compression IS NOT NULL FROM blobs ORDER BY hash",
            [],
            |r| Ok((bytes(r.get_ref(0).db()?), r.col::<i64>(1)?, r.col::<bool>(2)?, r.col::<bool>(3)?)),
        )?;
        for (hash, size, sealed, compressed) in blobs {
            if let Some(damage) = self.blob_damage(&hash, size, sealed, compressed)? {
                add(ProblemKind::DamagedContent, format!("blob {}: {damage}", to_hex(&hash)));
            }
        }
        Ok(problems)
    }

    /// Why a blob's chunks do not make up its content; `None` if they do.
    fn blob_damage(&self, hash: &[u8], size: i64, sealed: bool, compressed: bool) -> Result<Option<String>> {
        if compressed {
            return Ok(None); // a newer format version; reading reports it
        }
        let Ok(hash) = <[u8; 32]>::try_from(hash).map(ContentHash) else {
            return Ok(Some("the hash is not 32 bytes long".into()));
        };
        let key = if sealed { self.key.as_ref() } else { None };
        let mut hashing = Hasher::new(key.map(|k| &k.content[..]));
        let overhead = if sealed { SEALED_OVERHEAD as i64 } else { 0 };
        let mut total: i64 = 0;
        let mut stmt =
            self.conn.prepare("SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq").db()?;
        let mut rows = stmt.query([hash.sql()]).db()?;
        let mut i: i64 = 0;
        while let Some(r) = rows.next().db()? {
            let (seq, chunk_size): (i64, i64) = (r.col(0)?, r.col(1)?);
            let data = bytes(r.get_ref(2).db()?);
            if seq != i {
                return Ok(Some(format!("chunk {i} is missing")));
            }
            if data.len() as i64 != chunk_size.saturating_add(overhead) {
                return Ok(Some(format!("chunk {i} has the wrong size")));
            }
            let Ok(plain) = open_chunk(key, &hash, seq, &data) else {
                return Ok(Some(format!("chunk {i} does not open")));
            };
            hashing.update(&plain);
            total = total.saturating_add(chunk_size);
            i += 1;
        }
        if total != size {
            return Ok(Some(format!("the chunks hold {total} bytes, not {size}")));
        }
        if sealed && key.is_none() {
            return Ok(None);
        }
        if hashing.finish() != hash {
            return Ok(Some("the content does not match its hash".into()));
        }
        Ok(None)
    }
}

/// The bytes of a text or blob value; empty for anything else.
fn bytes(v: ValueRef<'_>) -> Vec<u8> {
    SqlValue::from(v).bytes().map(<[u8]>::to_vec).unwrap_or_default()
}

/// Text from SQLite for people; damaged bytes shown as U+FFFD.
fn lossy(v: ValueRef<'_>) -> String {
    match v {
        ValueRef::Null => "null".into(),
        ValueRef::Integer(n) => n.to_string(),
        ValueRef::Real(x) => x.to_string(),
        ValueRef::Text(b) | ValueRef::Blob(b) => String::from_utf8_lossy(b).into_owned(),
    }
}
