//! The state of a container for `/sync`: a fingerprint of every node and
//! the IDs of the hard-deleted ones, with what changed since earlier states.

use std::collections::{BTreeMap, BTreeSet, HashMap, VecDeque};
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, Instant};

use amqhora::rusqlite::types::ValueRef;
use amqhora::rusqlite::{self, Connection, Row};
use amqhora::{Container, Id};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

/// The first half of a SHA-256.
pub type Print = [u8; 16];

/// How many earlier states a bucket remembers: only their ETags, so many
/// are cheap.
const REMEMBERED: usize = 4096;

/// The fingerprints of one container.
#[derive(Debug, PartialEq, Eq)]
pub struct Prints {
    pub container_id: String,
    /// Of what belongs to no node: properties, signatures and keys.
    pub container: Print,
    pub nodes: BTreeMap<Id, Print>,
    /// The hard-deleted nodes.
    pub deleted: BTreeSet<Id>,
}

/// The text a fingerprint is made of: serde_json writes arrays, strings and
/// integers as RFC 8785 does.
fn print(value: &Value) -> Print {
    let digest = Sha256::digest(value.to_string().as_bytes());
    let mut half = [0; 16];
    half.copy_from_slice(&digest[..16]);
    half
}

/// A column as JSON: BLOBs, IDs among them, in hex.
fn column(row: &Row<'_>, i: usize) -> rusqlite::Result<Value> {
    Ok(match row.get_ref(i)? {
        ValueRef::Null => Value::Null,
        ValueRef::Integer(n) => json!(n),
        ValueRef::Real(n) => json!(n),
        ValueRef::Text(t) => json!(String::from_utf8_lossy(t)),
        ValueRef::Blob(b) => json!(hex::encode(b)),
    })
}

/// The columns from `from` on as one array.
fn columns(row: &Row<'_>, from: usize) -> rusqlite::Result<Value> {
    (from..row.as_ref().column_count()).map(|i| column(row, i)).collect::<rusqlite::Result<Vec<_>>>().map(Value::Array)
}

/// The parts of a node's array after its own columns, in order; each query
/// gives the node's ID, then the columns of one entry. A sealed name or
/// content is represented by its keyed hash, never by the sealed bytes: two
/// copies may seal the same with other random values.
const PARTS: [&str; 5] = [
    "SELECT node_id, id, parent_id, version, blob_hash, deleted_at FROM S.versions ORDER BY id",
    "SELECT node_id, id, version FROM S.tombstones WHERE kind = 'version' ORDER BY id",
    "SELECT node_id, key, CASE typeof(value) WHEN 'text' THEN value END, \
            CASE typeof(value) WHEN 'text' THEN NULL ELSE quote(value) END \
     FROM S.node_properties WHERE key <> 'amqhorad.implicit' ORDER BY node_id, key",
    "SELECT v.node_id, s.id FROM S.signatures s JOIN S.versions v ON v.id = s.version_id ORDER BY s.id",
    "SELECT node_id, max_px, media_type, encryption, length(data), created_at FROM S.previews ORDER BY node_id, max_px",
];

impl Prints {
    /// Reads the container that is `schema` (`main` or an attached one) of
    /// `conn`. The caller has a read transaction open.
    pub fn read(conn: &Connection, schema: &str) -> rusqlite::Result<Prints> {
        let sql = |q: &str| q.replace("S.", &format!("{schema}."));
        let id = |row: &Row<'_>| row.get::<_, [u8; 16]>(0).map(Id);
        let mut nodes: BTreeMap<Id, Vec<Value>> = BTreeMap::new();
        let mut stmt = conn.prepare(&sql(
            "SELECT id, parent_id, type, name, role, head_version_id, keep_copies, is_writable, is_deletable, \
                    change_count, created_at, updated_at, changed_at, deleted_at, name_mac FROM S.nodes",
        ))?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let mut own = (0..14).map(|i| column(row, i)).collect::<rusqlite::Result<Vec<_>>>()?;
            if let ValueRef::Blob(_) = row.get_ref(3)? {
                own[3] = json!({ "mac": column(row, 14)? });
            }
            let mut parts = vec![Value::Array(own)];
            parts.resize(1 + PARTS.len(), Value::Array(Vec::new()));
            nodes.insert(id(row)?, parts);
        }
        for (i, part) in PARTS.iter().enumerate() {
            let mut stmt = conn.prepare(&sql(part))?;
            let mut rows = stmt.query([])?;
            while let Some(row) = rows.next()? {
                // tombstones may be of files that are gone themselves
                let Some(parts) = nodes.get_mut(&id(row)?) else { continue };
                let entry = match i {
                    3 => column(row, 1)?,
                    2 if row.get_ref(3)? != ValueRef::Null => json!([column(row, 1)?, { "sql": column(row, 3)? }]),
                    2 => json!([column(row, 1)?, column(row, 2)?]),
                    _ => columns(row, 1)?,
                };
                if let Value::Array(entries) = &mut parts[1 + i] {
                    entries.push(entry);
                }
            }
        }
        let list = |q: &str| -> rusqlite::Result<Value> {
            let mut stmt = conn.prepare(&sql(q))?;
            let entries = stmt.query_map([], |r| columns(r, 0))?.collect::<rusqlite::Result<Vec<_>>>()?;
            Ok(Value::Array(entries))
        };
        let container = json!([
            list("SELECT key, value FROM S.container_properties ORDER BY key")?,
            list("SELECT id FROM S.signatures WHERE scope = 'container' ORDER BY id")?,
            list("SELECT id, key_id, label FROM S.encryption_keys ORDER BY id")?,
        ]);
        let mut stmt = conn.prepare(&sql("SELECT id FROM S.tombstones WHERE kind = 'node'"))?;
        let deleted = stmt.query_map([], id)?.collect::<rusqlite::Result<BTreeSet<_>>>()?;
        let named: String =
            conn.query_row(&sql("SELECT value FROM S.meta WHERE key = 'container_id'"), [], |r| r.get(0))?;
        Ok(Prints {
            // with dashes, whichever form the file has
            container_id: Id::parse(&named).map(|id| id.to_string()).unwrap_or(named),
            container: print(&container),
            nodes: nodes.into_iter().map(|(id, parts)| (id, print(&Value::Array(parts)))).collect(),
            deleted,
        })
    }

    /// [`Prints::read`] of a container, on a connection of its own.
    pub fn of(container: &Container) -> amqhora::Result<Prints> {
        let mut conn = container.open_app_connection()?;
        let tx = conn.transaction().map_err(sql)?;
        Prints::read(&tx, "main").map_err(sql)
    }

    /// The name of this state, with the quotes of an `ETag`.
    pub fn etag(&self) -> String {
        let mut h = Sha256::new();
        h.update(self.container_id.as_bytes());
        h.update(self.container);
        h.update((self.nodes.len() as u64).to_be_bytes());
        for (id, print) in &self.nodes {
            h.update(id.as_bytes());
            h.update(print);
        }
        for id in &self.deleted {
            h.update(id.as_bytes());
        }
        format!("\"{}\"", hex::encode(&h.finalize()[..16]))
    }
}

/// A bucket's latest state, and when each part of it changed last.
struct Latest {
    etag: String,
    prints: Prints,
    /// Counts the states seen since the bucket opened.
    count: u64,
    /// The count at which a node, live or hard-deleted, got what it has now;
    /// none for what was there from the first state on.
    changed: HashMap<Id, u64>,
    /// The states seen, oldest first.
    seen: VecDeque<(String, u64)>,
}

impl Latest {
    fn first(prints: Prints) -> Latest {
        let etag = prints.etag();
        Latest { seen: [(etag.clone(), 0)].into(), etag, prints, count: 0, changed: HashMap::new() }
    }

    fn follow(&mut self, next: Prints) {
        let etag = next.etag();
        if etag == self.etag {
            return;
        }
        // a node or tombstone that went without a trace (another program
        // took it out) cannot be told as a change
        let lost = self.prints.nodes.keys().any(|id| !next.nodes.contains_key(id) && !next.deleted.contains(id))
            || self.prints.deleted.iter().any(|id| !next.deleted.contains(id));
        if lost || next.container_id != self.prints.container_id {
            *self = Latest::first(next);
            return;
        }
        self.count += 1;
        let nodes = next.nodes.iter().filter(|(id, p)| self.prints.nodes.get(id) != Some(p)).map(|(id, _)| *id);
        let deleted = next.deleted.difference(&self.prints.deleted).copied();
        for id in nodes.chain(deleted) {
            self.changed.insert(id, self.count);
        }
        self.seen.push_back((etag.clone(), self.count));
        if self.seen.len() > REMEMBERED {
            self.seen.pop_front();
        }
        self.etag = etag;
        self.prints = next;
    }

    /// The state as JSON: whole, or what changed after the state `since`
    /// if it is remembered.
    fn json(&self, since: Option<&str>) -> Value {
        // the latest of that name: a state may come back
        let from = since.and_then(|s| self.seen.iter().rev().find(|(etag, _)| etag == s).map(|(_, n)| *n));
        let sent = |id: &Id| from.is_none_or(|n| self.changed.get(id).is_some_and(|c| *c > n));
        let nodes: serde_json::Map<String, Value> = self
            .prints
            .nodes
            .iter()
            .filter(|(id, _)| sent(id))
            .map(|(id, p)| (id.to_string(), json!(hex::encode(p))))
            .collect();
        let deleted: Vec<String> =
            self.prints.deleted.iter().filter(|id| sent(id)).map(std::string::ToString::to_string).collect();
        let mut state = json!({
            "container_id": self.prints.container_id,
            "container": hex::encode(self.prints.container),
            "nodes": nodes,
            "deleted": deleted,
        });
        if from.is_some() {
            state["since"] = json!(since);
        }
        state
    }
}

/// Follows the state of one bucket, on a connection of its own: SQLite's
/// `data_version` tells whether another connection committed since, so that
/// asking for a state that did not change costs nothing.
#[derive(Default)]
pub struct Watch {
    inner: Mutex<Watched>,
    /// Held while a pack is checked and merged.
    pub merging: Mutex<()>,
}

#[derive(Default)]
struct Watched {
    /// Opened when `/sync` first asks for the bucket.
    conn: Option<Connection>,
    /// The `data_version` of `latest`.
    version: i64,
    latest: Option<Latest>,
    /// How long reading the state took last.
    cost: Duration,
}

/// An answer about a bucket's state.
pub struct Seen {
    pub etag: String,
    /// `None` if the caller has this state already.
    pub state: Option<Value>,
    pub cost: Duration,
}

impl Watch {
    /// The state of `container` now; without its content if `known` says
    /// that the caller has it.
    pub fn look(
        &self,
        container: &Container,
        since: Option<&str>,
        known: impl FnOnce(&str) -> bool,
    ) -> amqhora::Result<Seen> {
        let mut inner = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let inner = &mut *inner;
        let conn = match &mut inner.conn {
            Some(conn) => conn,
            none => none.insert(container.open_app_connection()?),
        };
        let started = Instant::now();
        let tx = conn.transaction().map_err(sql)?;
        // the first read opens the snapshot that everything below sees
        tx.query_row("SELECT count(*) FROM meta", [], |_| Ok(())).map_err(sql)?;
        let version: i64 = tx.query_row("PRAGMA data_version", [], |r| r.get(0)).map_err(sql)?;
        let latest = match &mut inner.latest {
            Some(latest) if inner.version == version => latest,
            latest => {
                let prints = Prints::read(&tx, "main").map_err(sql)?;
                inner.cost = started.elapsed();
                inner.version = version;
                match latest {
                    Some(l) => {
                        l.follow(prints);
                        l
                    }
                    none => none.insert(Latest::first(prints)),
                }
            }
        };
        let state = (!known(&latest.etag)).then(|| latest.json(since));
        Ok(Seen { etag: latest.etag.clone(), state, cost: inner.cost })
    }
}

/// An error of SQL on the server's own connection.
pub(super) fn sql(e: rusqlite::Error) -> amqhora::Error {
    amqhora::Error::Io(std::io::Error::other(e))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn id(n: u8) -> Id {
        Id([n; 16])
    }

    fn state(nodes: &[(u8, u8)], deleted: &[u8]) -> Prints {
        Prints {
            container_id: "c".into(),
            container: [0; 16],
            nodes: nodes.iter().map(|(n, p)| (id(*n), [*p; 16])).collect(),
            deleted: deleted.iter().map(|n| id(*n)).collect(),
        }
    }

    fn keys(v: &Value) -> Vec<String> {
        v["nodes"].as_object().unwrap().keys().cloned().collect()
    }

    #[test]
    fn what_changed_since() {
        let mut l = Latest::first(state(&[(1, 1), (2, 1)], &[]));
        let first = l.etag.clone();
        l.follow(state(&[(1, 2), (2, 1), (3, 1)], &[]));
        let second = l.etag.clone();
        l.follow(state(&[(1, 2), (3, 1)], &[2]));
        let v = l.json(Some(&first));
        assert_eq!(keys(&v), [id(1).to_string(), id(3).to_string()]);
        assert_eq!((&v["deleted"], &v["since"]), (&json!([id(2).to_string()]), &json!(first)));
        let v = l.json(Some(&second));
        assert_eq!((keys(&v).len(), &v["deleted"]), (0, &json!([id(2).to_string()])));
        let v = l.json(Some("\"unknown\""));
        assert!(keys(&v).len() == 2 && v.get("since").is_none(), "the whole state: {v}");
        assert!(l.json(None).get("since").is_none());
    }

    #[test]
    fn a_state_that_comes_back_and_one_that_lost_a_node() {
        let mut l = Latest::first(state(&[(1, 1)], &[]));
        let first = l.etag.clone();
        l.follow(state(&[(1, 2)], &[]));
        let second = l.etag.clone();
        l.follow(state(&[(1, 1)], &[]));
        assert_eq!(l.etag, first);
        assert!(keys(&l.json(Some(&first))).is_empty());
        assert_eq!(keys(&l.json(Some(&second))).len(), 1);
        l.follow(state(&[], &[]));
        assert!(l.json(Some(&second)).get("since").is_none(), "a node gone without a tombstone needs the whole state");
    }
}
