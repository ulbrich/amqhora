//! Packs: container files with only some of a container's nodes. Building
//! one, and checking and merging one a client sent.

use std::collections::BTreeSet;
use std::path::Path;

use amqhora::rusqlite::{self, Connection, params};
use amqhora::{
    CheckOptions, Code, Conflict, Container, CreateOptions, Id, OpenOptions, Problem, ProblemKind, ReadOptions,
};
use http::StatusCode;

use super::Refusal;
use super::state::{Prints, sql};
use crate::locks::{self, Locks};
use crate::store::Bucket;

/// What a pack is to hold.
pub enum Want {
    /// Everything: a copy of the container.
    All,
    Some {
        nodes: BTreeSet<Id>,
        /// Hard-deleted nodes.
        deleted: BTreeSet<Id>,
        /// The hashes of contents the receiver has.
        contents: BTreeSet<[u8; 32]>,
    },
}

/// The rows of a pack, each table from the source `src`; `keep`, `gone` and
/// `have` are the temporary tables [`build`] fills.
const COPY: &str = "
DELETE FROM main.nodes; DELETE FROM main.tombstones; DELETE FROM main.meta;
INSERT INTO main.meta SELECT * FROM src.meta;
INSERT INTO main.container_properties SELECT * FROM src.container_properties;
INSERT INTO main.encryption_keys SELECT * FROM src.encryption_keys;
INSERT INTO main.nodes SELECT * FROM src.nodes WHERE id IN (SELECT id FROM keep);
INSERT INTO main.versions SELECT * FROM src.versions WHERE node_id IN (SELECT id FROM keep);
INSERT INTO main.tombstones SELECT * FROM src.tombstones
  WHERE (kind = 'node' AND id IN (SELECT id FROM gone))
     OR (kind = 'version' AND (node_id IN (SELECT id FROM keep) OR node_id IN (SELECT id FROM gone)));
INSERT INTO main.node_properties SELECT * FROM src.node_properties
  WHERE node_id IN (SELECT id FROM keep) AND key <> 'amqhorad.implicit';
INSERT INTO main.previews SELECT * FROM src.previews WHERE node_id IN (SELECT id FROM keep);
INSERT INTO main.signatures SELECT * FROM src.signatures
  WHERE scope = 'container' OR version_id IN (SELECT id FROM main.versions);
INSERT INTO main.blobs SELECT * FROM src.blobs WHERE hash IN (SELECT blob_hash FROM main.versions);
INSERT INTO main.blob_chunks SELECT * FROM src.blob_chunks
  WHERE blob_hash IN (SELECT hash FROM main.blobs) AND blob_hash NOT IN (SELECT hash FROM have);
";

/// Writes a pack of the container file `from` to the new file `to`, from one
/// snapshot, and gives the `ETag` of that snapshot's state if `to` holds
/// everything. The app's tables stay behind: the pack is a new file, so not
/// even free pages carry them.
pub fn build(from: &Path, to: &Path, want: &Want) -> amqhora::Result<Option<String>> {
    Container::create(to, CreateOptions::new())?.close()?;
    let mut conn = Connection::open(to).map_err(sql)?;
    fill(&mut conn, from, want).map_err(sql)
}

fn fill(conn: &mut Connection, from: &Path, want: &Want) -> rusqlite::Result<Option<String>> {
    conn.busy_timeout(std::time::Duration::from_secs(5))?;
    // the file is thrown away on any failure, so it needs no journal
    conn.execute_batch(
        "PRAGMA trusted_schema = OFF; PRAGMA foreign_keys = OFF; PRAGMA temp_store = MEMORY;
         PRAGMA synchronous = OFF;
         CREATE TEMP TABLE keep (id BLOB PRIMARY KEY); CREATE TEMP TABLE gone (id BLOB PRIMARY KEY);
         CREATE TEMP TABLE have (hash BLOB PRIMARY KEY);",
    )?;
    conn.query_row("PRAGMA journal_mode = OFF", [], |_| Ok(()))?;
    conn.execute("ATTACH ? AS src", [from.to_string_lossy()])?;
    let tx = conn.transaction()?;
    match want {
        Want::All => {
            tx.execute_batch(
                "INSERT INTO keep SELECT id FROM src.nodes;
                 INSERT INTO gone SELECT id FROM src.tombstones WHERE kind = 'node';",
            )?;
        }
        Want::Some { nodes, deleted, contents } => {
            // a node with all folders above it; an unknown ID gives no row
            let mut up = tx.prepare(
                "WITH RECURSIVE up(id, parent_id) AS (
                   SELECT id, parent_id FROM src.nodes WHERE id = ?
                   UNION SELECT n.id, n.parent_id FROM src.nodes n JOIN up ON n.id = up.parent_id)
                 INSERT OR IGNORE INTO keep SELECT id FROM up",
            )?;
            for id in nodes.iter().chain([&Id::ROOT]) {
                up.execute([id.as_bytes()])?;
            }
            let mut gone = tx.prepare("INSERT INTO gone VALUES (?)")?;
            for id in deleted {
                gone.execute([id.as_bytes()])?;
            }
            let mut have = tx.prepare("INSERT INTO have VALUES (?)")?;
            for hash in contents {
                have.execute([hash])?;
            }
        }
    }
    // the triggers guard changes to a tree, not a copy of one: they would
    // refuse a child of a folder in the trash
    let triggers: Vec<(String, String)> = tx
        .prepare("SELECT name, sql FROM main.sqlite_schema WHERE type = 'trigger'")?
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<rusqlite::Result<_>>()?;
    for (name, _) in &triggers {
        tx.execute_batch(&format!("DROP TRIGGER main.{name}"))?;
    }
    tx.execute_batch(COPY)?;
    for (_, create) in &triggers {
        tx.execute_batch(create)?;
    }
    let etag = match want {
        Want::All => Some(Prints::read(&tx, "src")?.etag()),
        Want::Some { .. } => None,
    };
    tx.commit()?;
    Ok(etag)
}

/// What the account that sent a pack may do.
pub struct Rights {
    /// The one author it may write; `None` for any.
    pub author: Option<String>,
    pub purge: bool,
}

/// The versions of the pack that the server lacks and never had.
const NEW_VERSIONS: &str = "FROM pack.versions v WHERE v.id NOT IN (SELECT id FROM main.versions) \
     AND v.id NOT IN (SELECT id FROM main.tombstones) AND v.node_id NOT IN (SELECT id FROM main.tombstones)";

/// The contents of the pack that the server lacks, by hash.
const NEW_CONTENTS: &str = "FROM pack.blobs b WHERE b.hash NOT IN (SELECT hash FROM main.blobs)";

/// The first column of `query` as BLOBs.
fn blobs(conn: &Connection, query: &str) -> Result<Vec<Vec<u8>>, Refusal> {
    let read = || conn.prepare(query)?.query_map([], |r| r.get(0))?.collect::<rusqlite::Result<Vec<Vec<u8>>>>();
    read().map_err(|e| Refusal::from(sql(e)))
}

fn ids(conn: &Connection, query: &str) -> Result<Vec<Id>, Refusal> {
    Ok(blobs(conn, query)?.iter().filter_map(|b| Id::from_slice(b)).collect())
}

/// Refuses with `code` if `found` names anything.
fn refuse(status: StatusCode, code: &str, message: &str, found: &[Id]) -> Result<(), Refusal> {
    if found.is_empty() {
        return Ok(());
    }
    Err(Refusal::new(status, code, message).about(found.iter().map(std::string::ToString::to_string)))
}

/// Opens the file a client sent as a container, which checks its schema and
/// pages (R8 to R10), so that SQL may run on it afterwards.
pub fn open(path: &Path) -> Result<Container, Refusal> {
    Ok(Container::open(path, OpenOptions::new())?)
}

/// Unlocks a client's container for the checks that need it. Its keys must
/// be known to be the bucket's own: their parameters decide how much memory
/// this takes.
fn unlock(pack: &Container, password: Option<&str>) -> Result<(), Refusal> {
    let Some(password) = password else { return Ok(()) };
    if !pack.is_encrypted_and_locked()? {
        return Ok(());
    }
    Ok(pack.encryption().unlock(password)?)
}

/// Whether a container has keys and is not unlocked.
trait Locked {
    fn is_encrypted_and_locked(&self) -> Result<bool, Refusal>;
}

impl Locked for Container {
    fn is_encrypted_and_locked(&self) -> Result<bool, Refusal> {
        Ok(!self.encryption().keys()?.is_empty() && !self.encryption().is_unlocked())
    }
}

/// Reads each of `versions` (file, version, hash) in full, which fails if
/// its bytes do not match the hash.
fn verify(pack: &Container, versions: &[(Id, Id, Vec<u8>)]) -> Result<(), Refusal> {
    for (file, version, hash) in versions {
        let mut reader = pack.open_reader(*file, ReadOptions::new().version(*version))?;
        loop {
            match reader.next_chunk() {
                Ok(Some(_)) => {}
                Ok(None) => break,
                Err(e) if amqhora::Error::from_io(&e).is_some_and(|e| e.code() == Some(Code::Corrupt)) => {
                    let refusal =
                        Refusal::new(StatusCode::UNPROCESSABLE_ENTITY, Code::Corrupt.as_str(), "a content is damaged");
                    return Err(refusal.about([hex::encode(hash)]));
                }
                Err(e) => return Err(e.into()),
            }
        }
    }
    Ok(())
}

/// Checks every version against the one author an account may write.
fn check_author(pack: &Container, author: &str, versions: &[Id]) -> Result<(), Refusal> {
    let mut others = Vec::new();
    for id in versions {
        if pack.version(*id)?.created_by.as_deref() != Some(author) {
            others.push(*id);
        }
    }
    refuse(StatusCode::FORBIDDEN, "AUTHOR", "this account may only add versions of its own author", &others)
}

/// Checks a whole container that is to become a bucket.
pub fn check_whole(path: &Path, rights: &Rights, password: Option<&str>) -> Result<Id, Refusal> {
    let c = open(path)?;
    if c.is_encrypted_and_locked()? && password.is_none() {
        let message = "the container is encrypted: the server's configuration needs a password for this bucket";
        return Err(Refusal::new(StatusCode::UNPROCESSABLE_ENTITY, Code::Locked.as_str(), message));
    }
    unlock(&c, password)?;
    // the new file is written without these, and without the app's tables
    let left_out = |p: &Problem| {
        use ProblemKind::{
            ExtensionForeignKey, MissingExtensionTable, MissingIndex, OrphanedBlob, UnregisteredExtensionTable,
        };
        matches!(
            p.kind,
            OrphanedBlob | MissingIndex | MissingExtensionTable | UnregisteredExtensionTable | ExtensionForeignKey
        )
    };
    if let Some(p) = c.maintenance().check(CheckOptions::new().content(true))?.iter().find(|p| !left_out(p)) {
        return Err(Refusal::new(StatusCode::UNPROCESSABLE_ENTITY, Code::Corrupt.as_str(), &p.to_string()));
    }
    if let Some(author) = &rights.author {
        let conn = c.open_app_connection()?;
        check_author(&c, author, &ids(&conn, "SELECT id FROM versions")?)?;
    }
    Ok(c.info().container_id)
}

/// Checks the pack at `path` against the rules for what a client sends, and
/// merges it into the bucket.
pub fn merge(
    b: &Bucket,
    path: &Path,
    rights: &Rights,
    password: Option<&str>,
    held: &Locks,
) -> Result<Vec<Conflict>, Refusal> {
    // one at a time: a check holds only as long as no other pack comes between
    let _merging = b.sync.merging.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let pack = open(path)?;
    if pack.info().container_id != b.container.info().container_id {
        let message = "the pack is of another container";
        return Err(Refusal::new(StatusCode::UNPROCESSABLE_ENTITY, Code::OtherContainer.as_str(), message));
    }
    let conn = b.container.open_app_connection()?;
    conn.execute("ATTACH ? AS pack", [path.to_string_lossy()]).map_err(sql)?;
    prepare(&conn)?;
    if !rights.purge {
        check_purge(&conn)?;
    }
    if b.sealed {
        check_sealed(&conn)?;
    }
    // what the pack leaves out must be here
    let missing = blobs(
        &conn,
        &format!(
            "SELECT b.hash {NEW_CONTENTS} AND b.size > 0 \
             AND NOT EXISTS (SELECT 1 FROM pack.blob_chunks c WHERE c.blob_hash = b.hash) \
             AND EXISTS (SELECT 1 FROM pack.versions v WHERE v.blob_hash = b.hash \
                         AND v.id NOT IN (SELECT id FROM main.tombstones) \
                         AND v.node_id NOT IN (SELECT id FROM main.tombstones))"
        ),
    )?;
    if !missing.is_empty() {
        let message = "the server lacks contents that the pack leaves out: send it again with them";
        let refusal = Refusal::new(StatusCode::CONFLICT, "MISSING_CONTENT", message);
        return Err(refusal.about(missing.iter().map(hex::encode)));
    }
    unlock(&pack, password.filter(|_| b.sealed))?;
    if let Some(author) = &rights.author {
        check_author(&pack, author, &ids(&conn, &format!("SELECT v.id {NEW_VERSIONS}"))?)?;
    }
    verify(&pack, &sent_contents(&conn).map_err(sql)?)?;
    check_locks(b, &pack, &conn, held)?;
    // the merge writes on the container's own connection
    drop(conn);
    Ok(b.container.merge(&pack)?)
}

/// Checks the pack's keys, and takes out of it what the server ignores.
fn prepare(conn: &Connection) -> Result<(), Refusal> {
    let keys = ids(conn, "SELECT id FROM pack.encryption_keys WHERE id NOT IN (SELECT id FROM main.encryption_keys)")?;
    let message = "a pack cannot add passwords or keys: make a new copy of the container";
    refuse(StatusCode::FORBIDDEN, "KEYS", message, &keys)?;
    let other = ids(
        conn,
        "SELECT p.id FROM pack.encryption_keys p JOIN main.encryption_keys m ON m.id = p.id WHERE m.key_id <> p.key_id",
    )?;
    refuse(StatusCode::UNPROCESSABLE_ENTITY, Code::WrongKey.as_str(), "the pack has another data key", &other)?;
    // of keys with the same ID the server's own rows count; contents of no
    // version would come in unchecked
    conn.execute_batch(
        "DELETE FROM pack.encryption_keys;
         INSERT INTO pack.encryption_keys SELECT * FROM main.encryption_keys;
         DELETE FROM pack.node_properties WHERE key = 'amqhorad.implicit';
         DELETE FROM pack.blob_chunks WHERE blob_hash NOT IN (SELECT blob_hash FROM pack.versions);
         DELETE FROM pack.blobs WHERE hash NOT IN (SELECT blob_hash FROM pack.versions);",
    )
    .map_err(|e| Refusal::from(sql(e)))
}

/// `PURGE`: nothing is deleted for good but the old versions of files that
/// keep only some.
fn check_purge(conn: &Connection) -> Result<(), Refusal> {
    let mut found = ids(conn, "SELECT t.id FROM pack.tombstones t JOIN main.nodes n ON n.id = t.id")?;
    found.extend(ids(
        conn,
        "SELECT t.id FROM pack.tombstones t JOIN main.versions v ON v.id = t.id JOIN main.nodes n ON n.id = v.node_id \
         WHERE n.keep_copies IS NULL AND n.id NOT IN (SELECT id FROM pack.tombstones)",
    )?);
    found.extend(ids(
        conn,
        "SELECT p.id FROM pack.nodes p JOIN main.nodes n ON n.id = p.id \
         WHERE n.keep_copies IS NULL AND p.keep_copies IS NOT NULL",
    )?);
    refuse(StatusCode::FORBIDDEN, "PURGE", "this account may not delete for good", &found)
}

/// `PLAIN`: in an encrypted bucket, everything the server lacks is sealed.
fn check_sealed(conn: &Connection) -> Result<(), Refusal> {
    let mut found = ids(
        conn,
        "SELECT p.id FROM pack.nodes p WHERE p.type <> 'root' AND typeof(p.name) = 'text' \
         AND p.id NOT IN (SELECT id FROM main.tombstones) \
         AND NOT EXISTS (SELECT 1 FROM main.nodes n WHERE n.id = p.id AND n.name IS p.name)",
    )?;
    found.extend(ids(
        conn,
        &format!("SELECT v.id {NEW_VERSIONS} AND (typeof(v.comment) = 'text' OR typeof(v.created_by) = 'text')"),
    )?);
    found.extend(ids(
        conn,
        &format!(
            "SELECT v.id FROM pack.versions v WHERE v.blob_hash IN (SELECT b.hash {NEW_CONTENTS} AND b.encryption IS NULL)"
        ),
    )?);
    found.extend(ids(
        conn,
        "SELECT DISTINCT p.node_id FROM pack.previews p WHERE p.encryption IS NULL AND NOT EXISTS ( \
           SELECT 1 FROM main.previews m WHERE m.node_id = p.node_id AND m.max_px = p.max_px AND m.data = p.data)",
    )?);
    refuse(StatusCode::FORBIDDEN, "PLAIN", "the bucket is encrypted: names and contents must be sealed", &found)
}

/// For each content the pack brings and the server lacks, one version with
/// it: file, version, hash.
fn sent_contents(conn: &Connection) -> rusqlite::Result<Vec<(Id, Id, Vec<u8>)>> {
    conn.prepare(&format!(
        "SELECT v.node_id, min(v.id), b.hash {} GROUP BY b.hash",
        NEW_CONTENTS.replace("pack.blobs b", "pack.blobs b JOIN pack.versions v ON v.blob_hash = b.hash")
            + " AND (b.size = 0 OR EXISTS (SELECT 1 FROM pack.blob_chunks c WHERE c.blob_hash = b.hash))"
    ))?
    .query_map(params![], |r| Ok((Id(r.get(0)?), Id(r.get(1)?), r.get(2)?)))?
    .collect()
}

/// `LOCKED_BY_WEBDAV`: no lock covers a node the pack changes, where it is
/// here or where it is in the pack.
fn check_locks(b: &Bucket, pack: &Container, conn: &Connection, held: &Locks) -> Result<(), Refusal> {
    locks::enforce(held, b);
    if !held.any_in(&b.name) {
        return Ok(());
    }
    let (mine, theirs) = (Prints::read(conn, "main").map_err(sql)?, Prints::read(conn, "pack").map_err(sql)?);
    let changed =
        theirs.nodes.iter().filter(|(id, p)| !id.is_root() && mine.nodes.get(id) != Some(p)).map(|(id, _)| id);
    let deleted = theirs.deleted.iter().filter(|id| mine.nodes.contains_key(id));
    let mut found = Vec::new();
    for id in changed.chain(deleted) {
        for (container, has) in [(&b.container, &mine), (pack, &theirs)] {
            if has.nodes.contains_key(id) && held.locked_with_below(&b.name, &container.path_of(*id)?) {
                found.push(*id);
                break;
            }
        }
    }
    refuse(StatusCode::LOCKED, "LOCKED_BY_WEBDAV", "a WebDAV lock covers what the pack changes", &found)
}
