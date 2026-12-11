//! Sealing what is already stored, and replacing the data key (SPECIFICATION 2.11).
//! The checks, and their order, follow `spec/Amqhora/Encryption.lean`.

use std::collections::{HashMap, HashSet};

use rusqlite::params;
use rusqlite::types::ValueRef;

use crate::container::{Container, Inner};
use crate::content::{ContentSource, open_chunk};
use crate::encryption::{DataKey, Hasher, Secret, check_opened_name, check_secret, name_context, open_with};
use crate::error::{Code, Result, fail};
use crate::groups::Encryption;
use crate::id::{ContentHash, Id};
use crate::previews::preview_context;
use crate::rows::{COUNT_CHANGE, RowExt, SqlValue, version_context};

/// A blob checked by [`Inner::check_blob`], ready for
/// [`Inner::store_resealed`].
pub(crate) struct CheckedBlob<'k> {
    hash: ContentHash,
    new_hash: ContentHash,
    size: u64,
    /// The key it is sealed with now; `None` if it is plain.
    from: Option<&'k DataKey>,
    /// Sequence number and plain size of every chunk.
    chunks: Vec<(i64, i64)>,
}

impl CheckedBlob<'_> {
    fn damaged(&self) -> crate::Error {
        fail(Code::Corrupt, format!("the content {} does not match its hash", self.hash))
    }
}

/// The chunks of a checked blob, read and checked again one at a time.
struct Resealed<'a, 'k>(&'a CheckedBlob<'k>);

impl ContentSource for Resealed<'_, '_> {
    fn hash(&mut self, _: &Inner, _: bool) -> Result<ContentHash> {
        Ok(self.0.new_hash)
    }

    fn chunks(&mut self, inner: &Inner, _: usize, emit: &mut dyn FnMut(&[u8]) -> Result<()>) -> Result<()> {
        for &(seq, size) in &self.0.chunks {
            emit(&inner.checked_chunk(self.0, seq, size)?)?;
        }
        Ok(())
    }
}

/// A plain version that sealing seals: its ID, its file and its content.
struct PlainVersion {
    id: Id,
    node: Id,
    hash: ContentHash,
}

/// What sealing writes, all of it checked before the first write.
struct SealPlan<'k> {
    versions: Vec<PlainVersion>,
    /// The plain content of `versions`, by hash, in the order first used.
    blobs: Vec<CheckedBlob<'k>>,
    /// The sealed comment and author of each of `versions`.
    texts: Vec<(SqlValue, SqlValue)>,
}

impl Container {
    fn rekey(&self, secret: Option<Secret<'_>>, label: &str) -> Result<Id> {
        // the lock is held across the transaction and the key swap: no other
        // call sees the new key before the commit, or the old one after it
        let mut inner = self.guard();
        let (wid, now) = (inner.ids.next_id(), inner.now());
        // Argon2id takes long: if the checks pass now, draw the new key and
        // wrap it before the write lock; the transaction checks again. The
        // wrapping does not depend on the file.
        let mut early = match inner.transaction(false, |i| i.rekey_checks(wid, secret, label).map(|(s, _)| s)) {
            Ok(secret) => Some(inner.new_wrapped_key(wid, secret)?),
            Err(_) => None,
        };
        let mut fresh: Option<DataKey> = None;
        inner.transaction(true, |i| {
            let (secret, old) = i.rekey_checks(wid, secret, label)?;
            let (new, w) = match early.take() {
                Some(e) => e,
                None => i.new_wrapped_key(wid, secret)?,
            };
            i.reseal_all(old, &new)?;
            i.conn.execute("DELETE FROM encryption_keys", [])?;
            i.insert_wrapping(&w, label, now)?;
            fresh = Some(new);
            Ok(())
        })?;
        // the old key is dropped, and so wiped; a new key that was not
        // committed is wiped when `fresh` goes
        inner.key = fresh;
        Ok(wid)
    }
}

impl Encryption<'_> {
    /// Seals what is plain in a node and everything below it, also in the
    /// trash: names (never the root's), the content, comment and author of
    /// every version, and previews. Sealing the root seals the whole
    /// container. It needs the container unlocked (`NOT_ENCRYPTED`,
    /// `LOCKED`); a signed version cannot be sealed (`SIGNED`). Content is
    /// checked against its hash first (`CORRUPT`). Plain content no version
    /// needs any more is deleted at once; `secure_delete` overwrites it.
    /// Every node with something sealed counts a change; no time changes.
    pub fn seal(&self, id: Id) -> Result<()> {
        self.c.change(|i, _| {
            i.existing(id)?;
            let key = i.require_key()?;
            // the order of the random draws (conformance/README.md): nodes,
            // versions and content by ID or hash, previews by node and size
            let mut sub = i.subtree_ids(id)?;
            sub.sort_unstable();
            let plan = i.plan_seal(&sub, key)?;
            // one change per node, however much of it is sealed
            let mut changed: HashSet<Id> = i.seal_names(&sub)?.into_iter().collect();
            changed.extend(i.seal_versions(&plan, key)?);
            changed.extend(i.seal_subtree_previews(&sub)?);
            for n in changed {
                i.conn.prepare_cached(&format!("UPDATE nodes SET {COUNT_CHANGE} WHERE id = ?"))?.execute([n])?;
            }
            Ok(())
        })
    }

    /// Replaces the data key with a new one, wrapped only with `password`,
    /// and returns the ID of the new wrapping: every other password and key
    /// is removed, since it wraps the old data key. Everything sealed is
    /// sealed again, so whoever had the old data key cannot read what is
    /// sealed from now on. The checks are those of
    /// [`Encryption::add_password`]; then it needs the container unlocked
    /// (`NOT_ENCRYPTED`, `LOCKED`), and a signed sealed version cannot be
    /// sealed again (`SIGNED`). Damaged sealed content is `CORRUPT`.
    pub fn rekey_with_password(&self, password: &str, label: &str) -> Result<Id> {
        self.c.rekey(Secret::password(password), label)
    }

    /// [`Encryption::rekey_with_password`] with a 256-bit key from the app.
    pub fn rekey_with_key(&self, key: &[u8], label: &str) -> Result<Id> {
        self.c.rekey(Secret::raw(key), label)
    }
}

impl Inner {
    /// The checks of [`Encryption::rekey_with_password`] in the model's
    /// order; returns the secret and the current data key.
    fn rekey_checks<'a>(&self, wid: Id, secret: Option<Secret<'a>>, label: &str) -> Result<(Secret<'a>, &DataKey)> {
        self.check_new_id(wid)?;
        let secret = check_secret(secret, label)?;
        let old = self.require_key()?;
        if self.flag(
            "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash \
             JOIN signatures g ON g.version_id = v.id WHERE b.encryption IS NOT NULL)",
            [],
        )? {
            return Err(fail(Code::Signed, "a sealed version is signed"));
        }
        Ok((secret, old))
    }
}

/// [`Inner::subtree_ids`].
pub(crate) const SUBTREE_SQL: &str =
    concat!("WITH RECURSIVE down(id) AS (SELECT ?", child_step!(), ") SELECT id FROM down");

impl Inner {
    // -----------------------------------------------------------------------
    // Sealing: the steps of `seal`

    /// The checks of sealing the nodes `sub`, in the model's order, and what
    /// it then writes: the plain versions (`SIGNED` if one is signed), their
    /// content checked against its hash, then their comments and authors
    /// sealed.
    fn plan_seal<'k>(&self, sub: &[Id], key: &'k DataKey) -> Result<SealPlan<'k>> {
        let mut versions = Vec::new();
        for &n in sub {
            versions.extend(self.rows(
                "SELECT v.id, v.blob_hash FROM versions v JOIN blobs b ON b.hash = v.blob_hash \
                 WHERE v.node_id = ? AND b.encryption IS NULL",
                [n],
                |r| Ok(PlainVersion { id: r.col(0)?, node: n, hash: r.col(1)? }),
            )?);
        }
        versions.sort_unstable_by_key(|v| v.id);
        for v in &versions {
            if self.flag("SELECT EXISTS (SELECT 1 FROM signatures WHERE version_id = ?)", [v.id])? {
                return Err(fail(Code::Signed, format!("version {} is signed", v.id)));
            }
        }
        let mut hashes: Vec<ContentHash> = versions.iter().map(|v| v.hash).collect();
        hashes.sort_unstable();
        hashes.dedup();
        let blobs = hashes.iter().map(|h| self.check_blob(h, None, key)).collect::<Result<Vec<_>>>()?;
        let mut texts = Vec::with_capacity(versions.len());
        for v in &versions {
            let (comment, created_by): (SqlValue, SqlValue) = self
                .row("SELECT comment, created_by FROM versions WHERE id = ?", [v.id], |r| Ok((r.col(0)?, r.col(1)?)))?
                .ok_or_else(|| fail(Code::NotFound, format!("no version {}", v.id)))?;
            texts
                .push((self.seal_column("comment", v.id, comment)?, self.seal_column("created_by", v.id, created_by)?));
        }
        Ok(SealPlan { versions, blobs, texts })
    }

    /// Seals the plain names of the nodes `sub`, never the root's; returns
    /// the nodes it changed.
    fn seal_names(&self, sub: &[Id]) -> Result<Vec<Id>> {
        let mut changed = Vec::new();
        for &n in sub {
            let node = self.existing(n)?;
            if node.is_root() || node.name_sealed {
                continue;
            }
            let (value, mac) = self.stored_name(n, node.name_or_empty(), true)?;
            self.conn
                .prepare_cached("UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?")?
                .execute(params![value, mac, n])?;
            changed.push(n);
        }
        Ok(changed)
    }

    /// Stores the planned content sealed and moves the versions to it, with
    /// their sealed comments and authors; deletes the plain content no
    /// version uses any more. Returns the files it changed.
    fn seal_versions(&self, plan: &SealPlan<'_>, key: &DataKey) -> Result<Vec<Id>> {
        let blobs: HashMap<ContentHash, &CheckedBlob<'_>> = plan.blobs.iter().map(|b| (b.hash, b)).collect();
        for b in &plan.blobs {
            self.store_resealed(b, key)?;
        }
        let mut changed = Vec::new();
        for (v, (comment, created_by)) in plan.versions.iter().zip(&plan.texts) {
            let b = blobs[&v.hash];
            self.conn
                .prepare_cached("UPDATE versions SET blob_hash = ?, comment = ?, created_by = ? WHERE id = ?")?
                .execute(params![b.new_hash, comment, created_by, v.id])?;
            changed.push(v.node);
        }
        for b in &plan.blobs {
            self.conn
                .prepare_cached(
                    "DELETE FROM blobs WHERE hash = ?1 AND NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = ?1)",
                )?
                .execute([b.hash])?;
        }
        Ok(changed)
    }

    /// Seals the plain previews of the nodes `sub`; returns the nodes it
    /// changed.
    fn seal_subtree_previews(&self, sub: &[Id]) -> Result<Vec<Id>> {
        let mut changed = Vec::new();
        for &n in sub {
            if self.flag("SELECT EXISTS (SELECT 1 FROM previews WHERE node_id = ? AND encryption IS NULL)", [n])? {
                self.seal_previews(n)?;
                changed.push(n);
            }
        }
        Ok(changed)
    }

    /// Seals a version's comment or author if it is plain text. Plain text
    /// that is not UTF-8, or a value sealed already that does not open as
    /// text, is damage (`CORRUPT`), as when the version is read.
    fn seal_column(&self, column: &str, version: Id, value: SqlValue) -> Result<SqlValue> {
        let place = version_context(column, version);
        match value {
            SqlValue::Text(text) => {
                if std::str::from_utf8(&text).is_err() {
                    return Err(fail(Code::Corrupt, format!("the {column} of version {version} is not valid UTF-8")));
                }
                Ok(SqlValue::Blob(self.seal(&place, &text)?))
            }
            SqlValue::Null => Ok(SqlValue::Null),
            SqlValue::Blob(b) => {
                self.open_text(&place, ValueRef::Blob(&b))?;
                Ok(SqlValue::Blob(b))
            }
            SqlValue::Integer(_) | SqlValue::Real(_) => Err(fail(Code::Corrupt, "a text column holds a number")),
        }
    }

    // -----------------------------------------------------------------------
    // Rekeying: the steps of `rekey`

    /// Opens everything sealed with `from` and seals it again with `to`, in
    /// the steps of a rekey; the caller runs the transaction. Each step reads
    /// its rows before it writes. Every sealed blob is checked first, as in
    /// the other implementations, so that a file with several faults fails
    /// with the same error everywhere.
    fn reseal_all(&self, from: &DataKey, to: &DataKey) -> Result<()> {
        let blobs = self.check_sealed_blobs(from, to)?;
        self.reseal_names(from, to)?;
        self.reseal_texts(from, to)?;
        self.reseal_blobs(&blobs, to)?;
        self.reseal_previews(from, to)
    }

    /// Opens a sealed value with `from` and seals it with `to`. Sealed
    /// text that does not open as UTF-8 is `CORRUPT`, as it is when read.
    fn reseal(&self, from: &DataKey, to: &DataKey, place: &[u8], value: &[u8], text: bool) -> Result<Vec<u8>> {
        let plain = open_with(&from.seal, &from.id, place, value)
            .ok_or_else(|| fail(Code::Corrupt, "a sealed value does not open"))?;
        if text && std::str::from_utf8(&plain).is_err() {
            return Err(fail(Code::Corrupt, "sealed text is not valid UTF-8"));
        }
        self.seal_for(to, place, &plain)
    }

    /// Seals the sealed names again, with their new MACs. A name that does
    /// not open as a valid name is `CORRUPT`.
    fn reseal_names(&self, from: &DataKey, to: &DataKey) -> Result<()> {
        let names = self.rows("SELECT id, name FROM nodes WHERE typeof(name) = 'blob' ORDER BY id", [], |r| {
            Ok((r.col::<Id>(0)?, r.col::<Vec<u8>>(1)?))
        })?;
        for (id, value) in names {
            let place = name_context(id);
            let name = open_with(&from.seal, &from.id, &place, &value)
                .and_then(|n| String::from_utf8(n).ok())
                .ok_or_else(|| fail(Code::Corrupt, "a sealed name does not open"))?;
            check_opened_name(&name)?;
            let sealed = self.seal_for(to, &place, name.as_bytes())?;
            self.conn.prepare_cached("UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?")?.execute(params![
                sealed,
                to.name_mac(name.as_bytes()),
                id
            ])?;
        }
        Ok(())
    }

    /// Seals the sealed comments and authors of versions again.
    fn reseal_texts(&self, from: &DataKey, to: &DataKey) -> Result<()> {
        let texts = self.rows(
            "SELECT id, comment, created_by FROM versions WHERE typeof(comment) = 'blob' OR typeof(created_by) = 'blob' \
             ORDER BY id",
            [],
            |r| Ok((r.col::<Id>(0)?, r.col::<SqlValue>(1)?, r.col::<SqlValue>(2)?)),
        )?;
        for (id, comment, created_by) in texts {
            for (column, value) in [("comment", comment), ("created_by", created_by)] {
                let SqlValue::Blob(value) = value else {
                    continue;
                };
                let sealed = self.reseal(from, to, &version_context(column, id), &value, true)?;
                self.conn
                    .prepare_cached(&format!("UPDATE versions SET {column} = ? WHERE id = ?"))?
                    .execute(params![sealed, id])?;
            }
        }
        Ok(())
    }

    /// Checks every sealed blob, sealed with `from`, as
    /// [`Inner::check_blob`] does.
    fn check_sealed_blobs<'k>(&self, from: &'k DataKey, to: &DataKey) -> Result<Vec<CheckedBlob<'k>>> {
        let hashes = self.rows("SELECT hash FROM blobs WHERE encryption IS NOT NULL ORDER BY hash", [], |r| {
            r.col::<ContentHash>(0)
        })?;
        hashes.iter().map(|h| self.check_blob(h, Some(from), to)).collect()
    }

    /// Stores checked sealed content again under its new hash and moves the
    /// versions to it.
    fn reseal_blobs(&self, blobs: &[CheckedBlob<'_>], to: &DataKey) -> Result<()> {
        for b in blobs {
            if b.new_hash == b.hash {
                continue; // the same key again
            }
            self.store_resealed(b, to)?;
            self.conn
                .prepare_cached("UPDATE versions SET blob_hash = ? WHERE blob_hash = ?")?
                .execute(params![b.new_hash, b.hash])?;
            self.conn.prepare_cached("DELETE FROM blobs WHERE hash = ?")?.execute([b.hash])?;
        }
        Ok(())
    }

    /// Seals the sealed previews again.
    fn reseal_previews(&self, from: &DataKey, to: &DataKey) -> Result<()> {
        for p in self.previews_where("WHERE encryption IS NOT NULL ORDER BY node_id, max_px", [])? {
            let sealed = self.reseal(from, to, &preview_context(p.node, p.max_px), &p.image, false)?;
            self.conn
                .prepare_cached("UPDATE previews SET data = ? WHERE node_id = ? AND max_px = ?")?
                .execute(params![sealed, p.node, p.max_px])?;
        }
        Ok(())
    }

    // -----------------------------------------------------------------------
    // Checked content

    /// Checks the content of the blob `hash` and returns the hash it gets
    /// sealed with `to`: the MAC of the plain content. `from` is the key the
    /// blob is sealed with now, `None` if it is plain. It reads one chunk at a
    /// time and writes nothing: chunks 0, 1, 2, … without gaps, each as long
    /// as its size, together as long as the blob, and the old hash
    /// recomputed equal to `hash`; otherwise `CORRUPT`. Compressed content
    /// is `UNSUPPORTED_VERSION`.
    pub(crate) fn check_blob<'k>(
        &self,
        hash: &ContentHash,
        from: Option<&'k DataKey>,
        to: &DataKey,
    ) -> Result<CheckedBlob<'k>> {
        let (size, compressed): (i64, bool) = self
            .row("SELECT size, compression IS NOT NULL FROM blobs WHERE hash = ?", [hash], |r| {
                Ok((r.col(0)?, r.col(1)?))
            })?
            .ok_or_else(|| fail(Code::Corrupt, format!("the content {hash} is missing")))?;
        if compressed {
            return Err(fail(Code::UnsupportedVersion, "compressed content needs a newer version of this library"));
        }
        let size = crate::rows::unsigned(size, "a content size")?;
        let chunks = self.rows("SELECT seq, size FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", [hash], |r| {
            Ok((r.col(0)?, r.col(1)?))
        })?;
        let mut b = CheckedBlob { hash: *hash, new_hash: ContentHash([0; 32]), size, from, chunks };
        let mut old = Hasher::new(from.map(|k| &k.content[..]));
        let mut new = Hasher::new(Some(&to.content));
        let mut total: u64 = 0;
        for (i, &(seq, size)) in b.chunks.iter().enumerate() {
            if usize::try_from(seq) != Ok(i) {
                return Err(b.damaged());
            }
            let data = self.checked_chunk(&b, seq, size)?;
            total = total.saturating_add(data.len() as u64);
            old.update(&data);
            new.update(&data);
        }
        if total != b.size || old.finish() != *hash {
            return Err(b.damaged());
        }
        b.new_hash = new.finish();
        Ok(b)
    }

    /// The plain content of chunk `seq` of `b`, as long as `size`; else
    /// `CORRUPT`.
    fn checked_chunk(&self, b: &CheckedBlob<'_>, seq: i64, size: i64) -> Result<Vec<u8>> {
        let data = self.chunk_data(&b.hash, seq)?.ok_or_else(|| b.damaged())?;
        let data = open_chunk(b.from, &b.hash, seq, &data)?.into_owned();
        if i64::try_from(data.len()) != Ok(size) {
            return Err(b.damaged());
        }
        Ok(data)
    }

    /// Stores the content of `b`, checked by [`Inner::check_blob`], sealed
    /// with `to` under its new hash, in the same chunks.
    fn store_resealed(&self, b: &CheckedBlob<'_>, to: &DataKey) -> Result<()> {
        self.store_blob(&b.new_hash, b.size, &mut Resealed(b), Some(to))
    }

    /// The node and everything below it, also what is in the trash.
    pub(crate) fn subtree_ids(&self, id: Id) -> Result<Vec<Id>> {
        self.select_ids(SUBTREE_SQL, [id])
    }
}
