//! The canonical schema and the check of a file's schema against it (rules
//! R9 and R12, SPECIFICATION section 5).

use std::collections::HashMap;
use std::sync::OnceLock;

use rusqlite::Connection;

use crate::container::Inner;
use crate::error::{Code, Error, Result, fail};
use crate::rows::{RowExt, collect};

/// The schema version this library writes and reads (`PRAGMA user_version`).
pub const SCHEMA_VERSION: i64 = 1;

/// A copy of `schema/amqhora-1.sql`, kept in step by `scripts/schema-sync.sh`.
pub(crate) const SCHEMA_SQL: &str = include_str!("../schema.sql");

/// The indexes of the canonical schema that only make queries faster, in
/// the schema's order. A file written before they were added lacks them: it
/// is accepted (R12), [`crate::Maintenance::check`] reports them and
/// [`crate::Maintenance::repair`] creates them.
pub(crate) const OPTIMISATION_INDEXES: [&str; 3] = ["nodes_parent", "nodes_head", "tombstones_version"];

#[derive(Clone, PartialEq, Eq, Debug)]
struct SchemaObject {
    typ: String,
    sql: String,
}

/// The objects [`SCHEMA_SQL`] creates, as SQLite stores them and normalized,
/// from running it on a database in memory once.
fn canonical_schema() -> Result<&'static HashMap<String, SchemaObject>> {
    static CANONICAL: OnceLock<std::result::Result<HashMap<String, SchemaObject>, String>> = OnceLock::new();
    CANONICAL
        .get_or_init(|| {
            let build = || -> Result<HashMap<String, SchemaObject>> {
                let db = Connection::open_in_memory()?;
                db.execute_batch(SCHEMA_SQL)?;
                let mut stmt = db.prepare("SELECT type, name, sql FROM sqlite_schema WHERE sql IS NOT NULL")?;
                let objects = collect(&mut stmt, [], |r| {
                    Ok((r.col(1)?, SchemaObject { typ: r.col(0)?, sql: normalize_sql(&r.col::<String>(2)?) }))
                })?;
                Ok(objects.into_iter().collect())
            };
            build().map_err(|e| e.to_string())
        })
        .as_ref()
        .map_err(|e| Error::Internal(format!("the canonical schema does not build: {e}")))
}

/// The tables SQLite adds on its own: for AUTOINCREMENT (allowed in
/// extension tables) and for ANALYZE, with their fixed SQL, normalized.
const SQLITE_INTERNAL_TABLES: [(&str, &str); 3] = [
    ("sqlite_sequence", "CREATE TABLE sqlite_sequence(name,seq)"),
    ("sqlite_stat1", "CREATE TABLE sqlite_stat1(tbl,idx,stat)"),
    ("sqlite_stat4", "CREATE TABLE sqlite_stat4(tbl,idx,neq,nlt,ndlt,sample)"),
];

/// SQLite's white space; U+00A0 is part of a name to SQLite.
fn is_sql_space(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\x0c' | '\r')
}

/// Drops `--` comments and turns every run of white space into one space, so
/// that comments, line endings and alignment do not count when comparing a
/// file's schema with the canonical one. (The schema has no `--` inside
/// strings.)
pub(crate) fn normalize_sql(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    let mut space = false;
    while let Some(c) = rest.chars().next() {
        if rest.starts_with("--") {
            rest = rest.find('\n').map_or("", |i| &rest[i..]);
            space = true;
            continue;
        }
        rest = &rest[c.len_utf8()..];
        if is_sql_space(c) {
            space = true;
            continue;
        }
        if space && !out.is_empty() {
            out.push(' ');
        }
        space = false;
        out.push(c);
    }
    out
}

/// Whether a table may be added to a container (rule R12): its name starts
/// with `x_` (app data) or `cache_` (derived data).
pub(crate) fn is_extension_table(name: &str) -> bool {
    name.starts_with("x_") || name.starts_with("cache_")
}

impl Inner {
    /// Rules R9 and R12: every object of the canonical schema is there and
    /// unchanged (comments and white space aside), and every other object is
    /// an extension table `x_…` or a derived table `cache_…` (with the shadow
    /// tables of an FTS5 table such as `cache_search`, which share its
    /// prefix), or an index on one.
    pub(crate) fn check_schema(&self) -> Result<()> {
        let canonical = canonical_schema()?;
        let mut stmt = self.conn.prepare("SELECT type, name, tbl_name, sql FROM sqlite_schema")?;
        let mut rows = stmt.query([])?;
        let mut found: HashMap<String, SchemaObject> = HashMap::new();
        let unreadable = |_| fail(Code::NotAContainer, "the schema has text that is not UTF-8");
        while let Some(r) = rows.next()? {
            let typ: String = r.col(0).map_err(unreadable)?;
            let name: String = r.col(1).map_err(unreadable)?;
            let table: String = r.col(2).map_err(unreadable)?;
            let sql: Option<String> = r.col(3).map_err(unreadable)?;
            let known = canonical.contains_key(&name);
            let known_table = canonical.contains_key(&table);
            let internal = SQLITE_INTERNAL_TABLES.iter().find(|(n, _)| *n == name).map(|(_, s)| *s);
            match &sql {
                _ if known => {
                    found.insert(name, SchemaObject { typ, sql: normalize_sql(sql.as_deref().unwrap_or("")) });
                }
                // SQLite's own index for a UNIQUE or PRIMARY KEY constraint
                None if typ == "index" && known_table => {}
                // SQLite's own table for AUTOINCREMENT or ANALYZE
                Some(s) if typ == "table" && internal.is_some_and(|i| i == normalize_sql(s)) => {}
                // an extension or derived table, or an index on one
                _ if (typ == "table" || typ == "index") && is_extension_table(&table) => {}
                _ => return Err(fail(Code::NotAContainer, format!("unknown {typ} {name}"))),
            }
        }
        for (name, want) in canonical {
            // a file written before the optimisation indexes were added
            if OPTIMISATION_INDEXES.contains(&name.as_str()) && !found.contains_key(name) {
                continue;
            }
            if found.get(name) != Some(want) {
                return Err(fail(Code::NotAContainer, format!("schema object {name} is missing or changed")));
            }
        }
        Ok(())
    }
}

impl Inner {
    /// The optimisation indexes the file lacks, in the schema's order.
    pub(crate) fn missing_indexes(&self) -> Result<Vec<&'static str>> {
        let mut missing = Vec::new();
        for name in OPTIMISATION_INDEXES {
            if !self.flag("SELECT EXISTS (SELECT 1 FROM sqlite_schema WHERE type = 'index' AND name = ?)", [name])? {
                missing.push(name);
            }
        }
        Ok(missing)
    }

    /// Creates the optimisation index `name` as the canonical schema has it.
    pub(crate) fn create_index(&self, name: &str) -> Result<()> {
        let sql = canonical_schema()?
            .get(name)
            .filter(|_| OPTIMISATION_INDEXES.contains(&name))
            .ok_or_else(|| Error::Internal(format!("{name} is no optimisation index")))?;
        self.conn.execute_batch(&sql.sql)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_sql() {
        assert_eq!(normalize_sql("CREATE INDEX   a\r\n  ON t(x) -- why; note\r\n"), "CREATE INDEX a ON t(x)");
        assert_eq!(normalize_sql("a\u{a0}b"), "a\u{a0}b");
        assert_eq!(normalize_sql("  a -- x\nb  "), "a b");
    }

    #[test]
    fn canonical_schema_builds() {
        let c = canonical_schema().unwrap();
        assert!(c.contains_key("nodes") && c.contains_key("versions_immutable") && c.contains_key("live_nodes"));
    }
}
