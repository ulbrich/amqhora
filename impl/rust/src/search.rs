//! Full-text search over names, the node properties title, description,
//! purpose and tags, and the content of text files (README, "The search
//! index").

use std::collections::BTreeMap;

use rusqlite::types::ValueRef;
use rusqlite::{Connection, ErrorCode};

use crate::container::Inner;
use crate::error::{Code, Db, Error, Result, fail, sqlite};
use crate::groups::Search;
use crate::id::Id;
use crate::metadata::{PROPERTY_DESCRIPTION, PROPERTY_PURPOSE, PROPERTY_TAGS, PROPERTY_TITLE};
use crate::rows::{RowExt, collect};

/// The number of hits apps ask for when they have no reason to ask for
/// another.
pub const DEFAULT_SEARCH_LIMIT: usize = 50;
/// The most hits one query returns.
pub const MAX_SEARCH_LIMIT: usize = 1000;
/// The longest query, in bytes.
const MAX_QUERY_BYTES: usize = 4096;
/// The largest content that is indexed.
const MAX_INDEXED_CONTENT: u64 = 16 << 20;

/// Defines `cache_search`, exactly; a table of that name with other SQL is
/// dropped and built again.
pub(crate) const SEARCH_DDL: &str = "CREATE VIRTUAL TABLE cache_search USING fts5(name, title, description, purpose, \
     tags, content, node_id UNINDEXED, version_id UNINDEXED, tokenize = 'unicode61 remove_diacritics 2')";

/// The tables FTS5 keeps for `cache_search`.
const SEARCH_SHADOW_TABLES: [&str; 5] =
    ["cache_search_data", "cache_search_idx", "cache_search_content", "cache_search_docsize", "cache_search_config"];

/// One node a search found.
#[derive(Clone, Debug, PartialEq, Eq)]
#[non_exhaustive]
pub struct SearchHit {
    /// The node.
    pub node: Id,
    /// The file's current version; `None` for folders and files without
    /// content.
    pub version: Option<Id>,
    /// As in the view `live_nodes`: names from the root, a sealed name as
    /// `{32 hex digits}`.
    pub path: String,
    /// The best-matching part of a column, the match in `[` and `]`.
    pub snippet: String,
}

impl Search<'_> {
    /// The nodes that match `query`, FTS5's MATCH syntax (terms, "phrases",
    /// AND, OR, NOT, prefix*, column filters), best first (FTS5's rank, then
    /// node ID), at most `limit` (1 to [`MAX_SEARCH_LIMIT`]) of them. It
    /// first brings the index up to date. `INVALID_QUERY` for an empty query
    /// (or only spaces), one over 4,096 bytes, a limit out of range, or a
    /// query FTS5 refuses.
    pub fn query(&self, query: &str, limit: usize) -> Result<Vec<SearchHit>> {
        if query.trim_matches(' ').is_empty() || query.len() > MAX_QUERY_BYTES {
            return Err(fail(Code::InvalidQuery, format!("a query has 1 to {MAX_QUERY_BYTES} bytes and is not blank")));
        }
        if !(1..=MAX_SEARCH_LIMIT).contains(&limit) {
            return Err(fail(Code::InvalidQuery, format!("the limit {limit} is not between 1 and {MAX_SEARCH_LIMIT}")));
        }
        // the refresh and the query in one transaction: no other connection
        // can change the container or the index between them, and a refused
        // query rolls the refresh back too
        self.c.guard()?.refresh_search(|i, index| {
            let mut stmt = index
                .prepare_cached(
                    "SELECT node_id, version_id, snippet(cache_search, -1, '[', ']', '…', 10) FROM cache_search \
                     WHERE cache_search MATCH ? ORDER BY rank, node_id LIMIT ?",
                )
                .db()?;
            let mut rows = stmt.query(params![query, limit as i64]).map_err(query_error)?;
            let mut hits = Vec::new();
            while let Some(r) = rows.next().map_err(query_error)? {
                let node: Id = r.col(0)?;
                let Some(path) =
                    i.row("SELECT path FROM live_nodes WHERE id = ?", [node.sql()], |p| Ok(lossy(p.get_ref(0).db()?)))?
                else {
                    continue;
                };
                hits.push(SearchHit { node, version: r.col(1)?, path, snippet: lossy(r.get_ref(2).db()?) });
            }
            Ok(hits)
        })
    }

    /// Brings the index up to date, creating it if needed.
    /// [`Search::query`] does this by itself; this lets an app do it at a
    /// time of its choosing.
    pub fn refresh(&self) -> Result<()> {
        self.c.guard()?.refresh_search(|_, _| Ok(()))
    }

    /// Removes the index from the file; the next search builds it again. On
    /// a container opened read-only it fails as every write does.
    pub fn drop(&self) -> Result<()> {
        let mut inner = self.c.guard()?;
        inner.search_trusted = false;
        let result = inner.transaction(true, Inner::drop_search);
        inner.conn.flush_prepared_statement_cache();
        result
    }
}

/// SQLite's error about a query (FTS5's syntax errors, an unknown column) as
/// `INVALID_QUERY`.
fn query_error(e: rusqlite::Error) -> Error {
    match e.sqlite_error_code() {
        Some(ErrorCode::Unknown) => fail(Code::InvalidQuery, e.to_string()),
        _ => sqlite(e),
    }
}

/// Text from SQLite for people; damaged bytes shown as U+FFFD, `NULL` empty.
fn lossy(v: ValueRef<'_>) -> String {
    match v {
        ValueRef::Text(b) | ValueRef::Blob(b) => String::from_utf8_lossy(b).into_owned(),
        _ => String::new(),
    }
}

/// A property's text; empty if it is not set or not UTF-8.
fn valid_or_empty(v: ValueRef<'_>) -> String {
    match v {
        ValueRef::Text(b) => std::str::from_utf8(b).map(str::to_owned).unwrap_or_default(),
        _ => String::new(),
    }
}

/// One row of `cache_search`, without its content.
#[derive(Default)]
struct SearchDoc {
    version: Option<Vec<u8>>,
    name: String,
    title: String,
    description: String,
    purpose: String,
    tags: String,
}

impl SearchDoc {
    fn same_row(&self, e: &SearchDoc) -> bool {
        self.version == e.version
            && self.name == e.name
            && self.title == e.title
            && self.description == e.description
            && self.purpose == e.purpose
            && self.tags == e.tags
    }
}

impl Inner {
    /// Brings the search index up to date and runs `then` with the
    /// connection that holds it, in the same transaction.
    ///
    /// On a container that may be written, the index is `cache_search` in
    /// the file, brought up to date in one write transaction. An index the
    /// library did not make or refresh on this connection, or that another
    /// connection may have written since (`PRAGMA data_version`), is not
    /// trusted: it is dropped and built from scratch, so a damaged table in
    /// someone else's file is never read. `PRAGMA data_version` and the
    /// stored DDL are read inside the transaction (`BEGIN IMMEDIATE`), so no
    /// other connection writes between the check and the refresh.
    ///
    /// On a container opened read-only, the index is `cache_search` in a
    /// temporary database of its own ([`Inner::search_private`]), so the
    /// file is never written and its own `cache_search` never read. It is
    /// brought up to date in a read transaction of the container whenever
    /// `PRAGMA data_version` shows that another connection committed.
    pub(crate) fn refresh_search<T>(&mut self, then: impl FnOnce(&Inner, &Connection) -> Result<T>) -> Result<T> {
        if self.read_only {
            return self.refresh_private_search(then);
        }
        let was_trusted = self.search_trusted.then_some(self.search_data_version);
        self.search_trusted = false;
        let mut rebuilt = false;
        let result = self.transaction(true, |i| {
            let version: i64 = i.conn.query_row("PRAGMA data_version", [], |r| r.get(0)).db()?;
            let same_ddl = i.row("SELECT sql FROM sqlite_schema WHERE name = 'cache_search'", [], |r| {
                Ok(matches!(r.get_ref(0).db()?, ValueRef::Text(b) if b == SEARCH_DDL.as_bytes()))
            })?;
            let trusted = was_trusted == Some(version) && same_ddl == Some(true);
            if !trusted {
                rebuilt = true;
                i.drop_search()?;
                i.conn.execute_batch(SEARCH_DDL).db()?;
                i.conn.flush_prepared_statement_cache();
            }
            i.update_search(&i.conn, trusted)?;
            Ok((version, then(i, &i.conn)?))
        });
        if rebuilt {
            self.conn.flush_prepared_statement_cache();
        }
        // this connection's own commit leaves data_version as it was
        let (version, value) = result?;
        self.search_trusted = true;
        self.search_data_version = version;
        Ok(value)
    }

    /// [`Inner::refresh_search`] on a container opened read-only.
    fn refresh_private_search<T>(&mut self, then: impl FnOnce(&Inner, &Connection) -> Result<T>) -> Result<T> {
        if self.search_private.is_none() {
            // an empty name: a temporary database that SQLite keeps in
            // memory and spills to a temporary file of its own
            let index = Connection::open("").db()?;
            index.execute_batch(SEARCH_DDL).db()?;
            self.search_private = Some(index);
            self.search_trusted = false;
        }
        let was_current = self.search_trusted.then_some(self.search_data_version);
        let (version, value) = self.transaction(false, |i| {
            let version: i64 = i.conn.query_row("PRAGMA data_version", [], |r| r.get(0)).db()?;
            let Some(index) = &i.search_private else { unreachable!("opened above") };
            index.execute_batch("BEGIN").db()?;
            let result = (|| {
                // nothing else writes this index, so it is brought up to date
                // row by row also after another connection committed
                if was_current != Some(version) {
                    i.update_search(index, true)?;
                }
                then(i, index)
            })();
            index.execute_batch(if result.is_ok() { "COMMIT" } else { "ROLLBACK" }).db()?;
            Ok((version, result?))
        })?;
        self.search_trusted = true;
        self.search_data_version = version;
        Ok(value)
    }

    /// Drops `cache_search` and any of its shadow tables left behind.
    fn drop_search(&self) -> Result<()> {
        self.conn.execute_batch("DROP TABLE IF EXISTS cache_search").db()?;
        for t in SEARCH_SHADOW_TABLES {
            self.conn.execute_batch(&format!("DROP TABLE IF EXISTS {t}")).db()?;
        }
        Ok(())
    }

    /// Writes the rows of `cache_search` in `index` that differ from what
    /// should be indexed; with `incremental` false the table is empty.
    fn update_search(&self, index: &Connection, incremental: bool) -> Result<()> {
        let want = self.search_docs()?;
        let mut have: BTreeMap<Id, (i64, SearchDoc)> = BTreeMap::new();
        let mut extra = Vec::new();
        if incremental {
            let rows = collect(
                &mut *index
                    .prepare_cached(
                        "SELECT rowid, node_id, version_id, name, title, description, purpose, tags FROM cache_search",
                    )
                    .db()?,
                [],
                |r| {
                    let rowid: i64 = r.col(0)?;
                    let node = match r.get_ref(1).db()? {
                        ValueRef::Blob(b) => Id::from_slice(b),
                        _ => None,
                    };
                    let version = match r.get_ref(2).db()? {
                        ValueRef::Blob(b) => Some(b.to_vec()),
                        _ => None,
                    };
                    let doc = SearchDoc {
                        version,
                        name: valid_or_empty(r.get_ref(3).db()?),
                        title: valid_or_empty(r.get_ref(4).db()?),
                        description: valid_or_empty(r.get_ref(5).db()?),
                        purpose: valid_or_empty(r.get_ref(6).db()?),
                        tags: valid_or_empty(r.get_ref(7).db()?),
                    };
                    Ok((rowid, node, doc))
                },
            )?;
            for (rowid, node, doc) in rows {
                match node {
                    Some(id) if want.contains_key(&id) && !have.contains_key(&id) => {
                        have.insert(id, (rowid, doc));
                    }
                    _ => extra.push(rowid),
                }
            }
        }
        for rowid in extra {
            index.prepare_cached("DELETE FROM cache_search WHERE rowid = ?").db()?.execute([rowid]).db()?;
        }
        for (id, d) in &want {
            let old = have.get(id);
            if let Some((_, o)) = old
                && o.same_row(d)
            {
                continue;
            }
            if let Some((rowid, o)) = old
                && o.version == d.version
            {
                index
                    .prepare_cached(
                        "UPDATE cache_search SET name = ?, title = ?, description = ?, purpose = ?, tags = ? \
                         WHERE rowid = ?",
                    )
                    .db()?
                    .execute(params![d.name, d.title, d.description, d.purpose, d.tags, rowid])
                    .db()?;
                continue;
            }
            let content = self.search_content(d.version.as_deref())?;
            match old {
                Some((rowid, _)) => {
                    index
                        .prepare_cached(
                            "UPDATE cache_search SET name = ?, title = ?, description = ?, purpose = ?, tags = ?, \
                             content = ?, version_id = ? WHERE rowid = ?",
                        )
                        .db()?
                        .execute(params![d.name, d.title, d.description, d.purpose, d.tags, content, d.version, rowid])
                        .db()?;
                }
                None => {
                    index
                        .prepare_cached(
                            "INSERT INTO cache_search (name, title, description, purpose, tags, content, node_id, \
                             version_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                        )
                        .db()?
                        .execute(params![d.name, d.title, d.description, d.purpose, d.tags, content, id, d.version])
                        .db()?;
                }
            }
        }
        Ok(())
    }

    /// What should be indexed, without content: every node that is not in
    /// the trash, not the root and has a plain name.
    fn search_docs(&self) -> Result<BTreeMap<Id, SearchDoc>> {
        let prop = |key: &str| {
            format!(
                "(SELECT value FROM node_properties WHERE node_id = l.id AND key = '{key}' \
                 AND typeof(value) = 'text')"
            )
        };
        let sql = format!(
            "SELECT l.id, l.name, l.head_version_id, {}, {}, {}, {} FROM live_nodes l \
             WHERE l.type <> 'root' AND typeof(l.name) = 'text'",
            prop(PROPERTY_TITLE),
            prop(PROPERTY_DESCRIPTION),
            prop(PROPERTY_PURPOSE),
            prop(PROPERTY_TAGS)
        );
        let docs = self.rows(&sql, [], |r| {
            let doc = SearchDoc {
                version: r.col::<Option<Id>>(2)?.map(|v| v.as_bytes().to_vec()),
                name: r.col(1)?,
                title: valid_or_empty(r.get_ref(3).db()?),
                description: valid_or_empty(r.get_ref(4).db()?),
                purpose: valid_or_empty(r.get_ref(5).db()?),
                tags: valid_or_empty(r.get_ref(6).db()?),
            };
            Ok((r.col::<Id>(0)?, doc))
        })?;
        Ok(docs.into_iter().collect())
    }

    /// The indexed content of a version: its content if it is plain text of
    /// at most 16 MiB in valid UTF-8 with a textual media type, else empty.
    fn search_content(&self, version: Option<&[u8]>) -> Result<String> {
        let Some(id) = version.and_then(Id::from_slice) else {
            return Ok(String::new());
        };
        let v = self.version(id)?;
        if v.sealed || v.size > MAX_INDEXED_CONTENT || !textual_media_type(&v.media_type) {
            return Ok(String::new());
        }
        Ok(String::from_utf8(self.read_blob(&v)?).unwrap_or_default())
    }
}

/// Whether content of this media type is indexed: `text/*`, JSON, XML,
/// YAML, JavaScript, TOML, or a `+json` or `+xml` type.
fn textual_media_type(media_type: &str) -> bool {
    let t = media_type.split(';').next().unwrap_or("").trim_matches([' ', '\t']).to_ascii_lowercase();
    matches!(
        t.as_str(),
        "application/json" | "application/xml" | "application/yaml" | "application/javascript" | "application/toml"
    ) || t.starts_with("text/")
        || t.ends_with("+json")
        || t.ends_with("+xml")
}

#[cfg(test)]
mod tests {
    use crate::{Container, CreateOptions, FileOptions, Id, VersionOptions};

    // The search index works on the library's own connection, which has the
    // settings of rule R10: defensive (shadow tables cannot be written with
    // SQL) and trusted_schema off.
    #[test]
    fn search_under_the_r10_settings() {
        let c = Container::create_in_memory(CreateOptions::new()).unwrap();
        let f = c.create_file(Id::ROOT, "a.txt", FileOptions::new()).unwrap();
        c.write(f, b"hello world", VersionOptions::new().media_type("text/plain")).unwrap();
        let trusted: i64 = c.guard().unwrap().conn.query_row("PRAGMA trusted_schema", [], |r| r.get(0)).unwrap();
        assert_eq!(trusted, 0);
        let hits = c.search().query("world", super::DEFAULT_SEARCH_LIMIT).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].node, f);
        let err = c.guard().unwrap().conn.execute_batch("UPDATE cache_search_data SET block = x'00'").unwrap_err();
        assert!(err.to_string().contains("may not be modified"), "a shadow table could be written: {err}");
    }

    #[test]
    fn textual_media_types() {
        for (t, ok) in [
            ("text/plain", true),
            ("TEXT/Markdown; charset=utf-8", true),
            ("application/ld+json", true),
            ("image/svg+xml", true),
            ("application/toml", true),
            ("application/octet-stream", false),
            ("image/png", false),
        ] {
            assert_eq!(super::textual_media_type(t), ok, "{t}");
        }
    }
}
