package io.github.ulbrich.amqhora

// Sealing what is already stored, and replacing the data key (SPECIFICATION 2.11). The checks, and their order, follow
// `spec/Amqhora/Encryption.lean`.

/** A blob checked by [Session.checkBlob], ready for [Session.storeResealed]. */
internal class CheckedBlob(
    val hash: ContentHash,
    /** The key it is sealed with now; `null` if it is plain. */
    val from: DataKey?,
    val size: Long,
    /** Sequence number and plain size of every chunk. */
    val chunks: List<Pair<Long, Long>>,
) {
    /** The hash it gets sealed with the new key: the MAC of the plain content. */
    lateinit var newHash: ContentHash

    fun damaged(): FormatException = fail(Code.CORRUPT, "the content $hash does not match its hash")
}

/** The chunks of a checked blob, read and checked again one at a time. */
private class Resealed(private val b: CheckedBlob) : ContentSource {
    override fun hash(session: Session, sealed: Boolean): ContentHash = b.newHash

    override fun chunks(session: Session, chunkSize: Int, emit: (ByteArray, Int, Int) -> Unit) {
        for ((seq, size) in b.chunks) {
            val data = session.checkedChunk(b, seq, size)
            emit(data, 0, data.size)
        }
    }
}

/** A plain version that sealing seals: its ID, its file and its content. */
private class PlainVersion(val id: Id, val node: Id, val hash: ContentHash)

/** What sealing writes, all of it checked before the first write. */
private class SealPlan(
    val versions: List<PlainVersion>,
    /** The plain content of [versions], by hash, in the order first used. */
    val blobs: List<CheckedBlob>,
    /** The sealed comment and author of each of [versions]. */
    val texts: List<Pair<SqlValue, SqlValue>>,
)

/**
 * Seals what is plain in the node [id] and everything below it: names (never the root's), versions with their
 * content, comments and authors, and previews. Every node with something sealed counts one change.
 */
internal fun Session.sealSubtree(id: Id) {
    existing(id)
    val key = requireKey()
    // the order of the random draws (conformance/README.md): nodes, versions and content by ID or hash, previews by
    // node and size
    val sub = subtreeIds(id).sorted()
    val plan = planSeal(sub, key)
    // one change per node, however much of it is sealed
    val changed = LinkedHashSet<Id>()
    changed.addAll(sealNames(sub))
    changed.addAll(sealVersions(plan, key))
    changed.addAll(sealSubtreePreviews(sub))
    for (n in changed) execute("UPDATE nodes SET $COUNT_CHANGE WHERE id = ?", n)
}

/**
 * The checks of sealing the nodes [sub], in the model's order, and what it then writes: the plain versions
 * (`SIGNED` if one is signed), their content checked against its hash, then their comments and authors sealed.
 */
private fun Session.planSeal(sub: List<Id>, key: DataKey): SealPlan {
    val versions = ArrayList<PlainVersion>()
    val cols = listOf("v.id", "v.blob_hash")
    for (n in sub) {
        versions.addAll(
            rows(
                cols,
                "FROM versions v JOIN blobs b ON b.hash = v.blob_hash " +
                    "WHERE v.node_id = ? AND b.encryption IS NULL",
                n,
            ) { PlainVersion(it.id(0), n, it.hash(1)) },
        )
    }
    versions.sortBy { it.id }
    for (v in versions) {
        if (flag("SELECT EXISTS (SELECT 1 FROM signatures WHERE version_id = ?)", v.id)) {
            throw fail(Code.SIGNED, "version ${v.id} is signed")
        }
    }
    val blobs = versions.map { it.hash }.distinct().sorted().map { checkBlob(it, null, key) }
    val texts = ArrayList<Pair<SqlValue, SqlValue>>(versions.size)
    val textCols = listOf("comment", "created_by")
    for (v in versions) {
        val (comment, createdBy) =
            row(textCols, "FROM versions WHERE id = ?", v.id) { it.value(0) to it.value(1) }
                ?: throw fail(Code.NOT_FOUND, "no version ${v.id}")
        texts.add(sealColumn("comment", v.id, comment) to sealColumn("created_by", v.id, createdBy))
    }
    return SealPlan(versions, blobs, texts)
}

/** Seals the plain names of the nodes [sub], never the root's; returns the nodes it changed. */
private fun Session.sealNames(sub: List<Id>): List<Id> {
    val changed = ArrayList<Id>()
    for (n in sub) {
        val node = existing(n)
        if (node.isRoot || node.nameSealed) continue
        val (value, mac) = storedName(n, node.nameOrEmpty, true)
        execute("UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?", value, mac, n)
        changed.add(n)
    }
    return changed
}

/**
 * Stores the planned content sealed and moves the versions to it, with their sealed comments and authors; deletes
 * the plain content no version uses any more. Returns the files it changed.
 */
private fun Session.sealVersions(plan: SealPlan, key: DataKey): List<Id> {
    val blobs = plan.blobs.associateBy { it.hash }
    for (b in plan.blobs) storeResealed(b, key)
    val changed = ArrayList<Id>()
    for ((v, texts) in plan.versions.zip(plan.texts)) {
        val b = blobs.getValue(v.hash)
        execute(
            "UPDATE versions SET blob_hash = ?, comment = ?, created_by = ? WHERE id = ?",
            b.newHash,
            texts.first,
            texts.second,
            v.id,
        )
        changed.add(v.node)
    }
    for (b in plan.blobs) {
        execute(
            "DELETE FROM blobs WHERE hash = ?1 AND NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = ?1)",
            b.hash,
        )
    }
    return changed
}

/** Seals the plain previews of the nodes [sub]; returns the nodes it changed. */
private fun Session.sealSubtreePreviews(sub: List<Id>): List<Id> {
    val changed = ArrayList<Id>()
    for (n in sub) {
        if (flag("SELECT EXISTS (SELECT 1 FROM previews WHERE node_id = ? AND encryption IS NULL)", n)) {
            sealPreviews(n)
            changed.add(n)
        }
    }
    return changed
}

/**
 * Seals a version's comment or author if it is plain text, which must be UTF-8 (decision D1). A value sealed already
 * is kept if it opens as text; else it is damage (`CORRUPT`), as when the version is read.
 */
private fun Session.sealColumn(column: String, version: Id, value: SqlValue): SqlValue {
    val place = versionContext(column, version)
    return when (value) {
        is SqlValue.Text -> {
            storedText(value.bytes)
            SqlValue.Blob(seal(place, value.bytes))
        }
        SqlValue.Null -> SqlValue.Null
        is SqlValue.Blob -> {
            openText(place, value)
            value
        }
        else -> throw fail(Code.CORRUPT, "a text column holds a number")
    }
}

// -----------------------------------------------------------------------------------------------------------------
// Rekeying

/**
 * Replaces the data key [old] with [new]: everything sealed is sealed again, every wrapping removed and [wrapped] (of
 * [new]) stored as the only one. The caller runs the transaction and swaps the keys after the commit.
 */
internal fun Session.rekeyBody(old: DataKey, new: DataKey, wrapped: WrappedKey, label: String, now: Long) {
    resealAll(old, new)
    execute("DELETE FROM encryption_keys")
    insertWrapping(wrapped, label, now)
}

/** `SIGNED` if a sealed version is signed: sealing it again would make the signature wrong. */
internal fun Session.checkNoSignedSealed() {
    if (flag(
            "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash " +
                "JOIN signatures g ON g.version_id = v.id WHERE b.encryption IS NOT NULL)",
        )
    ) {
        throw fail(Code.SIGNED, "a sealed version is signed")
    }
}

/**
 * Opens everything sealed with [from] and seals it again with [to]. Each step reads its rows before it writes. Every
 * sealed blob is checked first, as in the other implementations, so that a file with several faults fails with the
 * same error everywhere.
 */
private fun Session.resealAll(from: DataKey, to: DataKey) {
    val blobs = checkSealedBlobs(from, to)
    resealNames(from, to)
    resealTexts(from, to)
    resealBlobs(blobs, to)
    resealPreviews(from, to)
}

/** Opens a sealed value with [from] and seals it with [to]. Sealed text that is not UTF-8 is `CORRUPT` (E5). */
private fun Session.reseal(from: DataKey, to: DataKey, place: ByteArray, value: ByteArray, text: Boolean): ByteArray {
    val plain = openWith(from.seal, from.id, place, value) ?: throw fail(Code.CORRUPT, "a sealed value does not open")
    if (text && decodeUtf8OrNull(plain) == null) throw fail(Code.CORRUPT, "sealed text is not valid UTF-8")
    return sealFor(to, place, plain)
}

/** Seals the sealed names again, with their new MACs. A name that does not open as a valid name is `CORRUPT`. */
private fun Session.resealNames(from: DataKey, to: DataKey) {
    val cols = listOf("id", "name")
    val names = rows(cols, "FROM nodes WHERE typeof(name) = 'blob' ORDER BY id") { it.id(0) to it.blob(1) }
    for ((id, value) in names) {
        val place = nameContext(id)
        val plain = openWith(from.seal, from.id, place, value)
        val name = plain?.let(::decodeUtf8OrNull) ?: throw fail(Code.CORRUPT, "a sealed name does not open")
        checkOpenedName(name)
        execute(
            "UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?",
            sealFor(to, place, plain),
            to.nameMac(plain),
            id,
        )
    }
}

/** Seals the sealed comments and authors of versions again. */
private fun Session.resealTexts(from: DataKey, to: DataKey) {
    val cols = listOf("id", "comment", "created_by")
    val texts =
        rows(cols, "FROM versions WHERE typeof(comment) = 'blob' OR typeof(created_by) = 'blob' ORDER BY id") {
            Triple(it.id(0), it.value(1), it.value(2))
        }
    for ((id, comment, createdBy) in texts) {
        for ((column, value) in listOf("comment" to comment, "created_by" to createdBy)) {
            if (value !is SqlValue.Blob) continue
            val sealed = reseal(from, to, versionContext(column, id), value.bytes, true)
            execute("UPDATE versions SET $column = ? WHERE id = ?", sealed, id)
        }
    }
}

/** Checks every sealed blob, sealed with [from], as [checkBlob] does. */
private fun Session.checkSealedBlobs(from: DataKey, to: DataKey): List<CheckedBlob> {
    val hashes = rows(listOf("hash"), "FROM blobs WHERE encryption IS NOT NULL ORDER BY hash") { it.hash(0) }
    return hashes.map { checkBlob(it, from, to) }
}

/** Stores checked sealed content again under its new hash and moves the versions to it. */
private fun Session.resealBlobs(blobs: List<CheckedBlob>, to: DataKey) {
    for (b in blobs) {
        if (b.newHash == b.hash) continue // the same key again
        storeResealed(b, to)
        execute("UPDATE versions SET blob_hash = ? WHERE blob_hash = ?", b.newHash, b.hash)
        execute("DELETE FROM blobs WHERE hash = ?", b.hash)
    }
}

/** Seals the sealed previews again. */
private fun Session.resealPreviews(from: DataKey, to: DataKey) {
    for (p in previewsWhere("WHERE encryption IS NOT NULL ORDER BY node_id, max_px")) {
        val sealed = reseal(from, to, previewContext(p.node, p.maxPx), p.image, false)
        execute("UPDATE previews SET data = ? WHERE node_id = ? AND max_px = ?", sealed, p.node, p.maxPx)
    }
}

// -----------------------------------------------------------------------------------------------------------------
// Checked content

/**
 * Checks the content of the blob [hash] and returns it with the hash it gets sealed with [to]: the MAC of the plain
 * content. [from] is the key the blob is sealed with now, `null` if it is plain. It reads one chunk at a time and
 * writes nothing: chunks 0, 1, 2, … without gaps, each as long as its size, together as long as the blob, and the
 * old hash recomputed equal to [hash]; otherwise `CORRUPT`. Compressed content is `UNSUPPORTED_VERSION`.
 */
internal fun Session.checkBlob(hash: ContentHash, from: DataKey?, to: DataKey): CheckedBlob {
    val cols = listOf("size", "compression IS NOT NULL")
    val (size, compressed) =
        row(cols, "FROM blobs WHERE hash = ?", hash) { it.long(0) to it.bool(1) }
            ?: throw fail(Code.CORRUPT, "the content $hash is missing")
    if (compressed) {
        throw fail(Code.UNSUPPORTED_VERSION, "compressed content needs a newer version of this library")
    }
    nonNegative(size, "a content size")
    val chunkCols = listOf("seq", "size")
    val chunks =
        rows(chunkCols, "FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", hash) {
            it.long(0) to it.long(1)
        }
    val b = CheckedBlob(hash, from, size, chunks)
    val old = Hasher(from?.content)
    val new = Hasher(to.content)
    var total = 0L
    for ((i, chunk) in chunks.withIndex()) {
        val (seq, chunkSize) = chunk
        if (seq != i.toLong()) throw b.damaged()
        val data = checkedChunk(b, seq, chunkSize)
        total += data.size
        old.update(data)
        new.update(data)
    }
    if (total != size || old.finish() != hash) throw b.damaged()
    b.newHash = new.finish()
    return b
}

/** The plain content of chunk [seq] of [b], as long as [size]; else `CORRUPT`. */
internal fun Session.checkedChunk(b: CheckedBlob, seq: Long, size: Long): ByteArray {
    val stored = chunkData(b.hash, seq) ?: throw b.damaged()
    val data = openChunk(b.from, b.hash, seq, stored)
    if (data.size.toLong() != size) throw b.damaged()
    return data
}

/** Stores the content of [b], checked by [checkBlob], sealed with [to] under its new hash, in the same chunks. */
private fun Session.storeResealed(b: CheckedBlob, to: DataKey) {
    storeBlob(b.newHash, b.size, Resealed(b), to)
}

/** The stored data of chunk [seq] of the blob [hash]; `null` if there is no such chunk. */
internal fun Session.chunkData(hash: ContentHash, seq: Long): ByteArray? =
    row(listOf("data"), "FROM blob_chunks WHERE blob_hash = ? AND seq = ?", hash, seq) {
        it.blob(0)
    }
