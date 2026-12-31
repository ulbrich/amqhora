package org.amqhora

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
    override fun hash(session: Session, key: DataKey?): ContentHash = b.newHash

    override fun chunks(session: Session, chunkSize: Int, emit: (ByteArray, Int, Int) -> Unit) {
        for ((seq, size) in b.chunks) {
            // checked in the same transaction: damage now is a bug, not the container's
            val data =
                try {
                    session.checkedChunk(b, seq, size)
                } catch (e: FormatException) {
                    throw InternalException("checked content ${b.hash} changed within the transaction", e)
                }
            emit(data, 0, data.size)
        }
    }
}

/** A plain version that sealing seals: its ID, its file and its content. */
internal class PlainVersion(val id: Id, val node: Id, val hash: ContentHash)

/** What sealing writes, all of it checked by [Session.checkSeal]. */
internal class SealPlan(
    val key: DataKey,
    /** The plain names to seal, never the root's, by node ID. */
    val names: List<Pair<Id, String>>,
    val versions: List<PlainVersion>,
    /** The plain content of [versions], by hash, in the order first used. */
    val blobs: List<CheckedBlob>,
    /** The stored comment and author of each of [versions]: plain text is sealed, sealed text kept. */
    val texts: List<Pair<SqlValue, SqlValue>>,
    /** The plain previews to seal, by node ID, then size. */
    val previews: List<PreviewRow>,
)

/**
 * The checks of `seal` of the node [id] and everything below it, in the order of SPECIFICATION 3.3, then the damage
 * that sealing would meet (`CORRUPT`, `UNSUPPORTED_VERSION`): plain content that does not match its hash, comments
 * and authors that are not UTF-8 or do not open, sealed names that do not open.
 */
internal fun Session.checkSeal(id: Id): SealPlan {
    need(nodeOrNull(id), Code.NOT_FOUND) { "no node $id" }
    val key = requireKey() // NOT_ENCRYPTED, LOCKED
    // nodes, versions and content by ID or hash, previews by node and size: the order of the random draws
    // (conformance/README.md)
    val sub = subtreeIds(id).sorted()
    val versions = ArrayList<PlainVersion>()
    for (n in sub) {
        versions.addAll(
            rows(
                listOf("v.id", "v.blob_hash"),
                "FROM versions v JOIN blobs b ON b.hash = v.blob_hash WHERE v.node_id = ? AND b.encryption IS NULL",
                n,
            ) { PlainVersion(it.id(0), n, it.hash(1)) },
        )
    }
    versions.sortBy { it.id }
    for (v in versions) {
        ensure(!flag("SELECT EXISTS (SELECT 1 FROM signatures WHERE version_id = ?)", v.id), Code.SIGNED) {
            "version ${v.id} is signed"
        }
    }
    val blobs = versions.map { it.hash }.distinct().sorted().map { checkBlob(it, null, key) } // CORRUPT
    val texts = versions.map { v ->
        val (comment, createdBy) =
            need(
                row(listOf("comment", "created_by"), "FROM versions WHERE id = ?", v.id) {
                    it.value(0) to it.value(1)
                },
                Code.NOT_FOUND,
            ) { "no version ${v.id}" }
        checkTextColumn("comment", v.id, comment) to checkTextColumn("created_by", v.id, createdBy) // CORRUPT
    }
    val names = sub.map { existing(it) }.filter { !it.isRoot && !it.nameSealed }.map { it.id to it.nameOrEmpty }
    val previews = sub.flatMap { n -> previewRows(n).filter { !it.sealed } }
    return SealPlan(key, names, versions, blobs, texts, previews)
}

/**
 * Seals what [checkSeal] planned. The random source gives the nonces of the comments and authors, the names, the
 * content and the previews, in this order. Plain content no version uses any more is deleted; every node with
 * something sealed counts one change.
 */
internal fun Session.applySeal(p: SealPlan) {
    val texts = p.versions.zip(p.texts).map { (v, t) ->
        sealColumn("comment", v.id, t.first, p.key) to
            sealColumn("created_by", v.id, t.second, p.key)
    }
    // one change per node, however much of it is sealed
    val changed = LinkedHashSet<Id>()
    for ((n, name) in p.names) {
        val (value, mac) = storedName(n, name, true)
        execute("UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?", value, mac, n)
        changed.add(n)
    }
    val blobs = p.blobs.associateBy { it.hash }
    for (b in p.blobs) storeResealed(b, p.key)
    for ((v, t) in p.versions.zip(texts)) {
        execute(
            "UPDATE versions SET blob_hash = ?, comment = ?, created_by = ? WHERE id = ?",
            blobs.getValue(v.hash).newHash,
            t.first,
            t.second,
            v.id,
        )
        changed.add(v.node)
    }
    for (b in p.blobs) {
        execute(
            "DELETE FROM blobs WHERE hash = ?1 AND NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = ?1)",
            b.hash,
        )
    }
    for (q in p.previews) {
        execute(
            "UPDATE previews SET data = ?, encryption = ? WHERE node_id = ? AND max_px = ?",
            sealFor(p.key, previewContext(q.node, q.maxPx), q.image),
            CIPHER,
            q.node,
            q.maxPx,
        )
        changed.add(q.node)
    }
    for (n in changed) execute("UPDATE nodes SET $COUNT_CHANGE WHERE id = ?", n)
}

/**
 * A version's comment or author, checked for sealing: plain text must be UTF-8 (decision D1), sealed text must open
 * as text; else it is damage (`CORRUPT`), as when the version is read.
 */
private fun Session.checkTextColumn(column: String, version: Id, value: SqlValue): SqlValue {
    when (value) {
        is SqlValue.Text -> storedText(value.bytes)
        SqlValue.Null -> {}
        is SqlValue.Blob -> openText(versionContext(column, version), value)
        else -> throw fail(Code.CORRUPT, "a text column holds a number")
    }
    return value
}

/** A comment or author checked by [checkTextColumn], sealed with [key] if it is plain text. */
private fun Session.sealColumn(column: String, version: Id, value: SqlValue, key: DataKey): SqlValue =
    if (value is SqlValue.Text) SqlValue.Blob(sealFor(key, versionContext(column, version), value.bytes)) else value

// -----------------------------------------------------------------------------------------------------------------
// Rekeying

/** `SIGNED` if a sealed version is signed: sealing it again would make the signature wrong. */
internal fun Session.checkNoSignedSealed() {
    ensure(
        !flag(
            "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash " +
                "JOIN signatures g ON g.version_id = v.id WHERE b.encryption IS NOT NULL)",
        ),
        Code.SIGNED,
    ) { "a sealed version is signed" }
}

/** Everything sealed with [from], checked by [Session.checkReseal]. */
internal class ResealPlan(
    val blobs: List<CheckedBlob>,
    /** Every sealed name, opened, by node ID. */
    val names: List<Pair<Id, ByteArray>>,
    /** The ID, column and opened text of every sealed comment and author. */
    val texts: List<Triple<Id, String, ByteArray>>,
    /** Every sealed preview, with its image opened. */
    val previews: List<Pair<PreviewRow, ByteArray>>,
    /** The sealed values in the apps' tables. */
    val values: List<StoredValue>,
) {
    /** Overwrites the opened names, texts and images with zeros, once they are sealed again or not needed. */
    fun wipe() {
        for ((_, plain) in names) plain.fill(0)
        for ((_, _, plain) in texts) plain.fill(0)
        for ((_, plain) in previews) plain.fill(0)
    }
}

/**
 * The damage that sealing everything again with a new key would meet, checked before anything is written, as in the
 * other implementations, so that a file with several faults fails with the same error everywhere: every sealed blob
 * ([checkBlob], which also hashes it with [to]'s content key), then every sealed name, comment, author and preview,
 * and every sealed value in the apps' tables, must open (`CORRUPT`).
 */
internal fun Session.checkReseal(from: DataKey, to: DataKey): ResealPlan {
    val hashes = rows(listOf("hash"), "FROM blobs WHERE encryption IS NOT NULL ORDER BY hash") { it.hash(0) }
    val blobs =
        hashes.map {
            checkInterrupted()
            checkBlob(it, from, to) // CORRUPT, UNSUPPORTED_VERSION
        }
    val names = rows(listOf("id", "name"), "FROM nodes WHERE typeof(name) = 'blob' ORDER BY id") {
        it.id(0) to
            it.blob(1)
    }
    // what is opened so far, wiped if a later value is damaged or the thread is interrupted
    val held = ArrayList<ByteArray>()
    try {
        val plainNames = names.map { (id, value) ->
            checkInterrupted()
            val plain = need(openWith(from.seal, from.id, nameContext(id), value), Code.CORRUPT) {
                "a sealed name does not open"
            }
            held.add(plain)
            val name = need(decodeUtf8OrNull(plain), Code.CORRUPT) { "a sealed name does not open" }
            checkOpenedName(name) // CORRUPT
            id to plain
        }
        val texts = ArrayList<Triple<Id, String, ByteArray>>()
        val cols = listOf("id", "comment", "created_by")
        each(cols, "FROM versions WHERE typeof(comment) = 'blob' OR typeof(created_by) = 'blob' ORDER BY id") { r ->
            for ((i, column) in listOf("comment", "created_by").withIndex()) {
                val value = r.value(i + 1)
                if (value is SqlValue.Blob) texts.add(Triple(r.id(0), column, value.bytes))
            }
        }
        val plainTexts = texts.map { (id, column, value) ->
            checkInterrupted()
            Triple(id, column, opened(from, versionContext(column, id), value, true).also(held::add)) // CORRUPT
        }
        val previews =
            previewsWhere("WHERE encryption IS NOT NULL ORDER BY node_id, max_px").map { p ->
                checkInterrupted()
                p to opened(from, previewContext(p.node, p.maxPx), p.image, false).also(held::add) // CORRUPT
            }
        return ResealPlan(blobs, plainNames, plainTexts, previews, checkValues(from))
    } catch (e: Throwable) {
        for (plain in held) plain.fill(0)
        throw e
    }
}

/**
 * Seals everything [checkReseal] found, sealed with [from] now, again with [to]: names, comments and authors,
 * content, previews, the apps' values, in this order of the random draws.
 */
internal fun Session.applyReseal(p: ResealPlan, from: DataKey, to: DataKey) {
    for ((id, plain) in p.names) {
        val place = nameContext(id)
        execute(
            "UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?",
            sealFor(to, place, plain),
            to.nameMac(plain),
            id,
        )
    }
    for ((id, column, plain) in p.texts) {
        execute("UPDATE versions SET $column = ? WHERE id = ?", sealFor(to, versionContext(column, id), plain), id)
    }
    for (b in p.blobs) {
        if (b.newHash == b.hash) continue // the same key again
        storeResealed(b, to)
        execute("UPDATE versions SET blob_hash = ? WHERE blob_hash = ?", b.newHash, b.hash)
        execute("DELETE FROM blobs WHERE hash = ?", b.hash)
    }
    for ((q, plain) in p.previews) {
        val sealed = sealFor(to, previewContext(q.node, q.maxPx), plain)
        execute("UPDATE previews SET data = ? WHERE node_id = ? AND max_px = ?", sealed, q.node, q.maxPx)
    }
    resealValues(p.values, from, to)
}

/** A sealed value opened with [from]; `CORRUPT` if it does not open, or for [text] that is not UTF-8 (E5). */
private fun opened(from: DataKey, place: ByteArray, value: ByteArray, text: Boolean): ByteArray {
    val plain = need(openWith(from.seal, from.id, place, value), Code.CORRUPT) { "a sealed value does not open" }
    if (text && decodeUtf8OrNull(plain) == null) {
        plain.fill(0)
        throw fail(Code.CORRUPT, "sealed text is not valid UTF-8")
    }
    return plain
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
    val cols = listOf("size", "compression")
    val (size, compressed) =
        row(cols, "FROM blobs WHERE hash = ?", hash) { it.long(0) to it.compressed(1) }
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
