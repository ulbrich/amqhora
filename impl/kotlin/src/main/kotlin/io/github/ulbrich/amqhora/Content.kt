package io.github.ulbrich.amqhora

import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

// Content and versions. The checks, and their order, follow `spec/Amqhora/Content.lean` (SPECIFICATION 3.3).

/**
 * Where the content of a new version comes from: its hash, taken after the checks, and its chunks, read only if the
 * content is not stored yet. Streaming writes and resealing give their own.
 */
internal interface ContentSource {
    /** The hash of the plain content (keyed if [sealed]). */
    fun hash(session: Session, sealed: Boolean): ContentHash

    /** Gives the content in chunks of [chunkSize] bytes: each as an array, an offset and a length. */
    fun chunks(session: Session, chunkSize: Int, emit: (ByteArray, Int, Int) -> Unit)
}

/** Content in memory whose SHA-256 is known. */
internal class BytesSource(private val content: ByteArray, private val sum: ByteArray) : ContentSource {
    override fun hash(session: Session, sealed: Boolean): ContentHash =
        if (sealed) session.contentMac(content) else ContentHash(sum)

    override fun chunks(session: Session, chunkSize: Int, emit: (ByteArray, Int, Int) -> Unit) {
        var offset = 0
        while (offset < content.size) {
            val n = minOf(chunkSize, content.size - offset)
            emit(content, offset, n)
            offset += n
        }
    }
}

/** SHA-256 of plain content, or HMAC-SHA-256 with a key for sealed content. */
internal class Hasher(key: ByteArray?) {
    private val digest: MessageDigest? = if (key == null) MessageDigest.getInstance("SHA-256") else null
    private val mac: Mac? =
        key?.let { k -> Mac.getInstance("HmacSHA256").also { it.init(SecretKeySpec(k, "HmacSHA256")) } }

    fun update(data: ByteArray, offset: Int = 0, length: Int = data.size) {
        digest?.update(data, offset, length)
        mac?.update(data, offset, length)
    }

    fun finish(): ContentHash = ContentHash(digest?.digest() ?: mac!!.doFinal())
}

/** What a write does with the new version's ID inside its transaction. */
internal fun Session.writeBody(
    file: Id,
    size: Long,
    mediaType: String,
    note: VersionOptions,
    source: ContentSource,
    vid: Id,
    now: Long,
) {
    val n = checkWrite(file, mediaType, note)
    val label = nextLabel(n)
    val hash = source.hash(this, note.sealed)
    val key = if (note.sealed) key() else null
    storeBlob(hash, size, source, key)
    addVersion(n, vid, label, hash, mediaType, note, now)
    prune(file)
}

/** The checks of a write after the new ID's; returns the file. */
internal fun Session.checkWrite(file: Id, mediaType: String, note: VersionOptions): Node {
    if (!isValidMediaType(mediaType)) throw fail(Code.INVALID_MEDIA_TYPE, "invalid media type")
    note.check()
    val n = file(file)
    checkWritable(n)
    if (note.sealed) requireKey()
    return n
}

internal fun Session.setHead(file: Id, to: Id, now: Long) {
    val n = file(file)
    val v = versionOf(n, to)
    checkWritable(n)
    if (v.isDeleted) throw fail(Code.IN_TRASH, "version $to is in the trash")
    if (n.head == to) return
    modify(file, "head_version_id = ?, updated_at = ?", to, now)
}

internal fun Session.revert(file: Id, to: Id, options: VersionOptions, vid: Id, now: Long) {
    options.check()
    val n = file(file)
    val old = versionOf(n, to)
    checkWritable(n)
    val note = options.copy(sealed = old.sealed)
    if (old.sealed) requireKey()
    val label = nextLabel(n)
    addVersion(n, vid, label, old.hash, old.mediaType, note, now)
    prune(file)
}

/** The first checks of every content operation: the node exists and is a file. */
internal fun Session.file(id: Id): Node {
    val n = existing(id)
    if (!n.isFile) throw fail(Code.NOT_A_FILE, "node $id is not a file")
    return n
}

/** The version [id] of the file [n], or `NOT_FOUND`. */
internal fun Session.versionOf(n: Node, id: Id): Version {
    val v = version(id)
    if (v.file != n.id) throw fail(Code.NOT_FOUND, "no version $id of ${n.id}")
    return v
}

/** The last checks of every content change: outside the trash and writable. */
internal fun Session.checkWritable(n: Node) {
    if (inTrash(n.id)) throw fail(Code.IN_TRASH, "the file is in the trash")
    if (!n.isWritable) throw fail(Code.NOT_WRITABLE, "file ${n.id} is read-only")
}

/** One version, or `NOT_FOUND`. */
internal fun Session.version(id: Id): Version = versionRow(id).version

/** One version with what only the library needs, or `NOT_FOUND`. */
internal fun Session.versionRow(id: Id): VersionRow =
    versionRows("WHERE v.id = ?", id).firstOrNull() ?: throw fail(Code.NOT_FOUND, "no version $id")

/**
 * Stores content of [size] bytes once per hash, in chunks of the container's chunk size, each sealed on its own with
 * [key] if given.
 */
internal fun Session.storeBlob(hash: ContentHash, size: Long, source: ContentSource, key: DataKey?) {
    if (flag("SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", hash)) return
    execute(
        "INSERT INTO blobs (hash, size, encryption) VALUES (?, ?, ?)",
        hash,
        size,
        if (key != null) CIPHER else null,
    )
    var seq = 0L
    source.chunks(this, chunkSize) { buf, offset, length ->
        val data =
            if (key != null) {
                sealFor(key, chunkContext(hash, seq), buf.copyOfRange(offset, offset + length))
            } else if (offset == 0 && length == buf.size) {
                buf
            } else {
                buf.copyOfRange(offset, offset + length)
            }
        execute(
            "INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)",
            hash,
            seq,
            length.toLong(),
            data,
        )
        seq++
    }
}

/**
 * The checks of every read of [v]'s content; returns whether it is sealed: content this library can read
 * (`UNSUPPORTED_VERSION`), and the key for sealed content (`LOCKED`).
 */
internal fun Session.blobOf(v: Version): Boolean {
    val cols = listOf("compression IS NOT NULL", "encryption IS NOT NULL")
    val (compressed, sealed) =
        row(cols, "FROM blobs WHERE hash = ?", v.hash) { it.bool(0) to it.bool(1) }
            ?: throw fail(Code.CORRUPT, "the content of version ${v.id} is missing")
    if (compressed) {
        throw fail(Code.UNSUPPORTED_VERSION, "compressed content needs a newer version of this library")
    }
    if (sealed && key == null) throw fail(Code.LOCKED, "the content is sealed and the container locked")
    return sealed
}

/** The columns of a chunk: its number, plain size and stored data. */
internal val CHUNK_COLUMNS = listOf("seq", "size", "data")

/** Reads the content of [v] and checks it against its size and hash. */
internal fun Session.readBlob(v: Version): ByteArray {
    // reserve at most one maximal chunk up front: the stored size may be damaged
    val out = ByteArrayOutputStream(minOf(v.size, MAX_CHUNK_SIZE.toLong()).toInt())
    eachBlobPiece(v) { data ->
        if (out.size().toLong() + data.size > Int.MAX_VALUE - 8) {
            throw InvalidArgumentException("content of ${v.size} bytes is too large for one array")
        }
        out.write(data)
    }
    return out.toByteArray()
}

/**
 * Passes the content of [v] to [f] chunk by chunk, checking each against its number and size. At the end, the whole
 * is checked against its size and hash (`CORRUPT`): what [f] got is good only if this returns.
 */
internal fun Session.eachBlobPiece(v: Version, f: (ByteArray) -> Unit) {
    val sealed = blobOf(v)
    val key = if (sealed) key() else null
    val hasher = Hasher(key?.content)
    var i = 0L
    var total = 0L
    each(CHUNK_COLUMNS, "FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", v.hash) { r ->
        val seq = r.long(0)
        val size = r.long(1)
        val data = openChunk(key, v.hash, seq, r.blob(2))
        if (seq != i || data.size.toLong() != size || total + data.size > v.size) {
            throw fail(Code.CORRUPT, "chunk $i of ${v.hash} is damaged")
        }
        f(data)
        hasher.update(data)
        total += data.size
        i++
    }
    if (total != v.size || hasher.finish() != v.hash) {
        throw fail(Code.CORRUPT, "content ${v.hash} does not match its hash")
    }
}

/**
 * The content of chunk [seq] of the blob [hash] from its stored data: as it is for plain content ([key] is `null`),
 * else opened with [key]; `CORRUPT` if it does not open.
 */
internal fun openChunk(key: DataKey?, hash: ContentHash, seq: Long, data: ByteArray): ByteArray {
    if (key == null) return data
    return openWith(key.seal, key.id, chunkContext(hash, seq), data)
        ?: throw fail(Code.CORRUPT, "chunk $seq of $hash does not open")
}

/** The associated data of sealed chunk [seq] of the blob [hash]. */
internal fun chunkContext(hash: ContentHash, seq: Long): ByteArray = sealContext(
    "blob_chunks.data",
    hash.bytes,
    java.nio.ByteBuffer
        .allocate(8)
        .putLong(seq)
        .array(),
)

/** Adds the version [label] on top of the file's head and makes it the head. */
internal fun Session.addVersion(
    file: Node,
    vid: Id,
    label: String,
    hash: ContentHash,
    mediaType: String,
    note: VersionOptions,
    now: Long,
) {
    val comment = sealText(note.sealed, versionContext("comment", vid), note.comment)
    val createdBy = sealText(note.sealed, versionContext("created_by", vid), note.author)
    execute(
        "INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, " +
            "created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
        vid,
        file.id,
        file.head,
        label,
        hash,
        mediaType,
        comment,
        createdBy,
        now,
    )
    if (note.sealed) sealPreviews(file.id)
    modify(file.id, "head_version_id = ?, updated_at = ?", vid, now)
}

/** The version string of a new version on top of the file's head, or `VERSION_TOO_LONG` past 255 bytes. */
internal fun Session.nextLabel(file: Node): String {
    val label = nextLabelOf(file)
    if (label.toByteArray(Charsets.UTF_8).size > MAX_VERSION_BYTES) {
        throw fail(Code.VERSION_TOO_LONG, "version string longer than $MAX_VERSION_BYTES bytes")
    }
    return label
}

/**
 * The head's string with its last number incremented if that was never used and the head has no child yet, else a
 * new branch `head.b.1` with the smallest `b` no string starts with, counting the strings of hard-deleted versions
 * too. It reads only the strings that can collide: the incremented one, and those that start with `head.`, each
 * through an index on the file (a file may have many versions and tombstones).
 */
private fun Session.nextLabelOf(file: Node): String {
    val head = file.head ?: return "1"
    val parentLabel =
        row(listOf("version"), "FROM versions WHERE id = ? AND node_id = ?", head, file.id) { it.text(0) } ?: ""
    val hasChild = flag("SELECT EXISTS (SELECT 1 FROM versions WHERE parent_id = ? AND node_id = ?)", head, file.id)
    // as digits: the schema allows numbers beyond 64 bits
    val next = incrementLabel(parentLabel)
    if (!hasChild && !labelUsed(file.id, next, "$next\u0000")) return next
    // the smallest b no string starts with `head.b.`: in byte order, those strings sort from `head.b.` up to
    // `head.b/` ('/' follows '.'). SQLite compares them byte by byte, so a damaged string of a hard-deleted version
    // (which no CHECK constrains) is never decoded, as in every implementation. Each b in use has a row of its own,
    // so the loop ends.
    var b = 1L
    while (labelUsed(file.id, "$parentLabel.$b.", "$parentLabel.$b/")) b++
    return "$parentLabel.$b.1"
}

/**
 * Whether a version of [file], or a hard-deleted one (whose strings are never used again), has a string from [from] up
 * to, not including, [to], compared byte by byte.
 */
private fun Session.labelUsed(file: Id, from: String, to: String): Boolean = flag(
    "SELECT EXISTS (SELECT 1 FROM versions WHERE node_id = ?1 AND version >= ?2 AND version < ?3) " +
        "OR EXISTS (SELECT 1 FROM tombstones WHERE node_id = ?1 AND version >= ?2 AND version < ?3)",
    file,
    from,
    to,
)

/** Adds one to the last number of a version string, as digits. */
internal fun incrementLabel(label: String): String {
    val start = label.lastIndexOf('.') + 1
    val digits = StringBuilder(label.substring(start))
    var i = digits.length
    while (true) {
        if (i == 0) {
            digits.insert(0, '1')
            break
        }
        i--
        if (digits[i] == '9') {
            digits.setCharAt(i, '0')
        } else {
            digits.setCharAt(i, digits[i] + 1)
            break
        }
    }
    return label.substring(0, start) + digits
}

/** Seals the previews of a node that are not sealed yet. */
internal fun Session.sealPreviews(node: Id) {
    for (p in previewsWhere("WHERE node_id = ? ORDER BY max_px", node)) {
        if (p.sealed) continue
        val data = seal(previewContext(node, p.maxPx), p.image)
        execute(
            "UPDATE previews SET data = ?, encryption = ? WHERE node_id = ? AND max_px = ?",
            data,
            CIPHER,
            node,
            p.maxPx,
        )
    }
}
