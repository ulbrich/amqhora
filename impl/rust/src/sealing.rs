//! Sealing what is already stored, and replacing the data key (SPECIFICATION 2.11).
//! The checks, and their order, follow `spec/Amqhora/Encryption.lean`.

use std::collections::{HashMap, HashSet};

use rusqlite::types::ValueRef;

use crate::container::{Container, Inner};
use crate::content::{ContentSource, open_chunk};
use crate::encryption::{DataKey, Hasher, Secret, check_opened_name, name_context, open_with};
use crate::error::{Code, Db, Error, Result, fail};
use crate::groups::Encryption;
use crate::id::{ContentHash, Id};
use crate::previews::preview_context;
use crate::rows::{COUNT_CHANGE, RowExt, SqlValue, version_context};
use crate::values::ValuePlan;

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

/// The chunks of a checked blob as the source of its resealed copy: each
/// read and opened once more with the key the plan carries, since the plan
/// keeps only their sizes and hashes, not the plain content. The hash is the
/// one the check computed. The check found every chunk sound in this
/// transaction, so a failure here is a bug, not damage: never `CORRUPT`.
struct Resealed<'a, 'k>(&'a CheckedBlob<'k>);

impl ContentSource for Resealed<'_, '_> {
    fn hash(&mut self, _: Option<&DataKey>) -> Result<ContentHash> {
        Ok(self.0.new_hash)
    }

    fn chunks(&mut self, inner: &Inner, _: usize, emit: &mut dyn FnMut(&[u8]) -> Result<()>) -> Result<()> {
        for &(seq, size) in &self.0.chunks {
            let data = inner.checked_chunk(self.0, seq, size).map_err(|e| match e {
                Error::Format { .. } => Error::Internal(format!("checked content changed: {e}")),
                e => e,
            })?;
            emit(&data)?;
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

/// A comment or author of a version that sealing seals: the plain text to
/// seal, or the value to keep (`NULL`, or sealed already).
enum TextPlan {
    Seal(Vec<u8>),
    Keep(SqlValue),
}

/// What sealing writes, all of it checked by [`Inner::check_seal`].
struct SealPlan<'k> {
    key: &'k DataKey,
    versions: Vec<PlainVersion>,
    /// The plain content of `versions`, by hash, in the order first used.
    blobs: Vec<CheckedBlob<'k>>,
    /// The comment and author of each of `versions`.
    texts: Vec<(TextPlan, TextPlan)>,
    /// The plain names to seal, by node ID; never the root's.
    names: Vec<(Id, String)>,
    /// The nodes with plain previews, by ID.
    previews: Vec<Id>,
}

/// What a rekey writes, all of it checked and opened by
/// [`Inner::check_reseal`]: every sealed value in plain, by ID (previews
/// by node and size), to seal again with the new key.
struct ResealPlan<'k> {
    blobs: Vec<CheckedBlob<'k>>,
    names: Vec<(Id, String)>,
    /// A version, the column (`comment` or `created_by`) and the text.
    texts: Vec<(Id, &'static str, Vec<u8>)>,
    /// A node, the size and the image.
    previews: Vec<(Id, u32, Vec<u8>)>,
    /// Where the apps' tables hold sealed values.
    values: ValuePlan,
}

impl Container {
    /// Replaces the data key in two passes: the checks in a read
    /// transaction; the new data key and the key-encryption key (for a
    /// password: the salt and Argon2id) without the lock; then the checks
    /// again, those of the stored values, the wrapping (drawing its nonce)
    /// and the writes, in one write transaction. The key-encryption key
    /// depends only on the secret and the salt, so it is derived once.
    fn rekey(&self, secret: Option<Secret<'_>>, label: &str) -> Result<Id> {
        let (wid, now, wrapper) = {
            let inner = self.guard()?;
            (inner.ids.next_id(), inner.now(), inner.wrapper())
        };
        let checked = self.view(|i| i.check_rekey(wid, secret, label).map(|(s, _)| s))?;
        let new = wrapper.new_data_key()?;
        let kek = wrapper.kek(checked)?;
        // the lock is held across the transaction and the key swap: no other
        // call sees the new key before the commit, or the old one after it
        let mut inner = self.guard()?;
        inner.transaction(true, |i| {
            let (_, old) = i.check_rekey(wid, secret, label)?;
            let plan = i.check_reseal(old, &new)?;
            let w = i.wrap_with(wid, &new, &kek)?;
            i.apply_reseal(&plan, old, &new)?;
            i.conn.execute("DELETE FROM encryption_keys", []).db()?;
            i.insert_wrapping(&w, label, now)
        })?;
        // the old key is dropped, and so wiped; a new key that was not
        // committed is wiped when it goes out of scope
        inner.key = Some(new);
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
            let plan = i.check_seal(id)?;
            i.apply_seal(&plan)
        })
    }

    /// Replaces the data key with a new one, wrapped only with `password`,
    /// and returns the ID of the new wrapping: every other password and key
    /// is removed, since it wraps the old data key. Everything sealed is
    /// sealed again, also the values of [`Encryption::seal_value`] in the
    /// tables of any app, so whoever had the old data key cannot read what is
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
    /// The checks of [`Encryption::rekey_with_password`], in the order of
    /// SPECIFICATION 3.3, `rekey`; returns the secret and the current data
    /// key. [`Inner::check_reseal`] checks the stored values.
    fn check_rekey<'a>(&self, wid: Id, secret: Option<Secret<'a>>, label: &str) -> Result<(Secret<'a>, &DataKey)> {
        let secret = self.check_new_wrapping(wid, secret, label)?; // ID_TAKEN, HARD_DELETED, INVALID_KEY, INVALID_TEXT
        let old = self.require_key()?; // NOT_ENCRYPTED, LOCKED
        let signed = self.flag(
            "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash \
             JOIN signatures g ON g.version_id = v.id WHERE b.encryption IS NOT NULL)",
            [],
        )?;
        ensure!(!signed, Code::Signed, "a sealed version is signed");
        Ok((secret, old))
    }
}

/// [`Inner::subtree_ids`].
pub(crate) const SUBTREE_SQL: &str =
    concat!("WITH RECURSIVE down(id) AS (SELECT ?", child_step!(), ") SELECT id FROM down");

impl Inner {
    // -----------------------------------------------------------------------
    // Sealing

    /// The checks of [`Encryption::seal`], in the order of SPECIFICATION
    /// 3.3, `seal`, and what it then writes: the plain versions (`SIGNED`
    /// if one is signed), their content checked against its hash, their
    /// comments and authors, then the names, every stored value checked as
    /// when it is read (`CORRUPT`).
    fn check_seal(&self, id: Id) -> Result<SealPlan<'_>> {
        need!(self.find(id)?, Code::NotFound, @id, "no node {id}");
        let key = self.require_key()?; // NOT_ENCRYPTED, LOCKED
        // the order of the random draws (conformance/README.md): nodes,
        // versions and content by ID or hash, previews by node and size
        let mut sub = self.subtree_ids(id)?;
        sub.sort_unstable();
        let mut versions = Vec::new();
        for &n in &sub {
            versions.extend(self.rows(
                "SELECT v.id, v.blob_hash FROM versions v JOIN blobs b ON b.hash = v.blob_hash \
                 WHERE v.node_id = ? AND b.encryption IS NULL",
                [n.sql()],
                |r| Ok(PlainVersion { id: r.col(0)?, node: n, hash: r.col(1)? }),
            )?);
        }
        versions.sort_unstable_by_key(|v| v.id);
        for v in &versions {
            let signed = self.flag("SELECT EXISTS (SELECT 1 FROM signatures WHERE version_id = ?)", [v.id.sql()])?;
            ensure!(!signed, Code::Signed, @v.id, "version {} is signed", v.id);
        }
        let mut hashes: Vec<ContentHash> = versions.iter().map(|v| v.hash).collect();
        hashes.sort_unstable();
        hashes.dedup();
        let blobs = hashes.iter().map(|h| self.check_blob(h, None, key)).collect::<Result<Vec<_>>>()?; // CORRUPT
        let mut texts = Vec::with_capacity(versions.len());
        for v in &versions {
            let (comment, created_by): (SqlValue, SqlValue) = self
                .row("SELECT comment, created_by FROM versions WHERE id = ?", [v.id.sql()], |r| {
                    Ok((r.col(0)?, r.col(1)?))
                })?
                .ok_or_else(|| Error::Internal(format!("version {} went", v.id)))?;
            texts.push((self.text_plan("comment", v.id, comment)?, self.text_plan("created_by", v.id, created_by)?));
        }
        let mut names = Vec::new();
        for &n in &sub {
            let node = self.existing(n)?; // CORRUPT for a sealed name that does not open
            if !node.is_root() && !node.name_sealed {
                names.push((n, node.name.unwrap_or_default()));
            }
        }
        let mut previews = Vec::new();
        for &n in &sub {
            if self
                .flag("SELECT EXISTS (SELECT 1 FROM previews WHERE node_id = ? AND encryption IS NULL)", [n.sql()])?
            {
                previews.push(n);
            }
        }
        Ok(SealPlan { key, versions, blobs, texts, names, previews })
    }

    /// A version's comment or author as sealing plans it. Plain text that
    /// is not UTF-8, or a value sealed already that does not open as text,
    /// is damage (`CORRUPT`), as when the version is read.
    fn text_plan(&self, column: &str, version: Id, value: SqlValue) -> Result<TextPlan> {
        match value {
            SqlValue::Text(text) => {
                let utf8 = std::str::from_utf8(&text).is_ok();
                ensure!(utf8, Code::Corrupt, @version, "the {column} of version {version} is not valid UTF-8");
                Ok(TextPlan::Seal(text))
            }
            SqlValue::Null => Ok(TextPlan::Keep(SqlValue::Null)),
            SqlValue::Blob(b) => {
                self.open_text(&version_context(column, version), ValueRef::Blob(&b))?;
                Ok(TextPlan::Keep(SqlValue::Blob(b)))
            }
            SqlValue::Integer(_) | SqlValue::Real(_) => Err(fail(Code::Corrupt, "a text column holds a number")),
        }
    }

    /// Seals as [`Inner::check_seal`] planned, drawing nonces in this
    /// order: the comments and authors, the names, the content, the
    /// previews. Every node with something sealed counts one change.
    fn apply_seal(&self, plan: &SealPlan<'_>) -> Result<()> {
        let key = plan.key;
        let mut texts = Vec::with_capacity(plan.texts.len());
        for (v, (comment, created_by)) in plan.versions.iter().zip(&plan.texts) {
            let mut sealed = [SqlValue::Null, SqlValue::Null];
            for (out, (column, text)) in sealed.iter_mut().zip([("comment", comment), ("created_by", created_by)]) {
                *out = match text {
                    TextPlan::Seal(plain) => {
                        SqlValue::Blob(self.seal_for(key, &version_context(column, v.id), plain)?)
                    }
                    TextPlan::Keep(value) => value.clone(),
                };
            }
            texts.push(sealed);
        }
        let mut changed: HashSet<Id> = HashSet::new();
        for (n, name) in &plan.names {
            let (value, mac) = self.stored_name(*n, name, Some(key))?;
            self.conn
                .prepare_cached("UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?")
                .db()?
                .execute(params![value, mac, n])
                .db()?;
            changed.insert(*n);
        }
        let blobs: HashMap<ContentHash, &CheckedBlob<'_>> = plan.blobs.iter().map(|b| (b.hash, b)).collect();
        for b in &plan.blobs {
            self.store_resealed(b, key)?;
        }
        for (v, [comment, created_by]) in plan.versions.iter().zip(&texts) {
            let b = blobs[&v.hash];
            self.conn
                .prepare_cached("UPDATE versions SET blob_hash = ?, comment = ?, created_by = ? WHERE id = ?")
                .db()?
                .execute(params![b.new_hash, comment, created_by, v.id])
                .db()?;
            changed.insert(v.node);
        }
        for b in &plan.blobs {
            self.conn
                .prepare_cached(
                    "DELETE FROM blobs WHERE hash = ?1 AND NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = ?1)",
                )
                .db()?
                .execute([b.hash.sql()])
                .db()?;
        }
        for &n in &plan.previews {
            self.seal_previews(n, key)?;
            changed.insert(n);
        }
        for n in changed {
            self.conn
                .prepare_cached(&format!("UPDATE nodes SET {COUNT_CHANGE} WHERE id = ?"))
                .db()?
                .execute([n.sql()])
                .db()?;
        }
        Ok(())
    }

    // -----------------------------------------------------------------------
    // Rekeying

    /// The checks of a rekey on the stored values, after
    /// [`Inner::check_rekey`]: every sealed value opens with `from` (else
    /// `CORRUPT`), in this order: the content (checked against its hash),
    /// the names (each a valid name), the comments and authors (UTF-8), the
    /// previews, the values in the apps' tables. Every sealed blob is checked first, as in the other
    /// implementations, so that a file with several faults fails with the
    /// same error everywhere. `to` is the new key, which gives the content
    /// its new hashes.
    fn check_reseal<'k>(&self, from: &'k DataKey, to: &DataKey) -> Result<ResealPlan<'k>> {
        let hashes = self.rows("SELECT hash FROM blobs WHERE encryption IS NOT NULL ORDER BY hash", [], |r| {
            r.col::<ContentHash>(0)
        })?;
        let blobs = hashes.iter().map(|h| self.check_blob(h, Some(from), to)).collect::<Result<Vec<_>>>()?;
        let mut names = Vec::new();
        let stored = self.rows("SELECT id, name FROM nodes WHERE typeof(name) = 'blob' ORDER BY id", [], |r| {
            Ok((r.col::<Id>(0)?, r.col::<Vec<u8>>(1)?))
        })?;
        for (id, value) in stored {
            let name =
                open_with(&from.seal, &from.id, &name_context(id), &value).and_then(|n| String::from_utf8(n).ok());
            let name = need!(name, Code::Corrupt, @id, "a sealed name does not open");
            check_opened_name(&name)?; // CORRUPT
            names.push((id, name));
        }
        let mut texts = Vec::new();
        let stored = self.rows(
            "SELECT id, comment, created_by FROM versions \
             WHERE typeof(comment) = 'blob' OR typeof(created_by) = 'blob' ORDER BY id",
            [],
            |r| Ok((r.col::<Id>(0)?, r.col::<SqlValue>(1)?, r.col::<SqlValue>(2)?)),
        )?;
        for (id, comment, created_by) in stored {
            for (column, value) in [("comment", comment), ("created_by", created_by)] {
                let SqlValue::Blob(value) = value else {
                    continue;
                };
                let plain = open_with(&from.seal, &from.id, &version_context(column, id), &value);
                let plain = need!(plain, Code::Corrupt, @id, "a sealed value does not open");
                ensure!(std::str::from_utf8(&plain).is_ok(), Code::Corrupt, @id, "sealed text is not valid UTF-8");
                texts.push((id, column, plain));
            }
        }
        let mut previews = Vec::new();
        for p in self.previews_where("WHERE encryption IS NOT NULL ORDER BY node_id, max_px", [])? {
            let plain = open_with(&from.seal, &from.id, &preview_context(p.node, p.max_px), &p.image);
            let plain = need!(plain, Code::Corrupt, @p.node, "a sealed value does not open");
            previews.push((p.node, p.max_px, plain));
        }
        let values = self.check_values(from)?;
        Ok(ResealPlan { blobs, names, texts, previews, values })
    }

    /// Seals everything again with `to`, as [`Inner::check_reseal`]
    /// planned, drawing nonces in this order: the names, the comments and
    /// authors, the content, the previews, the values in the apps' tables.
    fn apply_reseal(&self, plan: &ResealPlan<'_>, from: &DataKey, to: &DataKey) -> Result<()> {
        for (id, name) in &plan.names {
            let sealed = self.seal_for(to, &name_context(*id), name.as_bytes())?;
            self.conn
                .prepare_cached("UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?")
                .db()?
                .execute(params![sealed, to.name_mac(name.as_bytes()), id])
                .db()?;
        }
        for (id, column, plain) in &plan.texts {
            let sealed = self.seal_for(to, &version_context(column, *id), plain)?;
            self.conn
                .prepare_cached(&format!("UPDATE versions SET {column} = ? WHERE id = ?"))
                .db()?
                .execute(params![sealed, id])
                .db()?;
        }
        for b in &plan.blobs {
            if b.new_hash == b.hash {
                continue; // the same key again
            }
            self.store_resealed(b, to)?;
            self.conn
                .prepare_cached("UPDATE versions SET blob_hash = ? WHERE blob_hash = ?")
                .db()?
                .execute(params![b.new_hash, b.hash])
                .db()?;
            self.conn.prepare_cached("DELETE FROM blobs WHERE hash = ?").db()?.execute([b.hash.sql()]).db()?;
        }
        for (node, max_px, plain) in &plan.previews {
            let sealed = self.seal_for(to, &preview_context(*node, *max_px), plain)?;
            self.conn
                .prepare_cached("UPDATE previews SET data = ? WHERE node_id = ? AND max_px = ?")
                .db()?
                .execute(params![sealed, node, max_px])
                .db()?;
        }
        self.reseal_values(&plan.values, from, to)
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
            .row("SELECT size, compression IS NOT NULL FROM blobs WHERE hash = ?", [hash.sql()], |r| {
                Ok((r.col(0)?, r.col(1)?))
            })?
            .ok_or_else(|| fail(Code::Corrupt, format!("the content {hash} is missing")))?;
        if compressed {
            return Err(fail(Code::UnsupportedVersion, "compressed content needs a newer version of this library"));
        }
        let size = crate::rows::unsigned(size, "a content size")?;
        let chunks =
            self.rows("SELECT seq, size FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", [hash.sql()], |r| {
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
        let mut source = Resealed(b);
        let hash = source.hash(Some(to))?;
        self.store_blob(&hash, b.size, &mut source, Some(to))
    }

    /// The node and everything below it, also what is in the trash.
    pub(crate) fn subtree_ids(&self, id: Id) -> Result<Vec<Id>> {
        self.select_ids(SUBTREE_SQL, [id.sql()])
    }
}
