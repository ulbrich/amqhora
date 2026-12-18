package org.amqhora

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
    /**
     * The check of a write of this content with [key] (`null`: plain), part of the key check: right after the key is
     * required and before `VERSION_TOO_LONG` (SPECIFICATION 3.3).
     */
    fun check(key: DataKey?) {}

    /** The hash of the plain content: keyed with [key]'s content key if it is given (sealed content). */
    fun hash(session: Session, key: DataKey?): ContentHash

    /** Gives the content in chunks of [chunkSize] bytes: each as an array, an offset and a length. */
    fun chunks(session: Session, chunkSize: Int, emit: (ByteArray, Int, Int) -> Unit)
}

/** Content in memory whose SHA-256 is known. */
internal class BytesSource(private val content: ByteArray, private val sum: ByteArray) : ContentSource {
    override fun hash(session: Session, key: DataKey?): ContentHash =
        if (key != null) ContentHash(hmacSha256(key.content, content)) else ContentHash(sum)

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

// Every operation that changes content or versions is a check function, which only reads, and an apply function,
// which only writes, as in Tree.kt.

/** A new version on top of a file's head, checked by [Session.checkWrite] or [Session.checkRevert]. */
internal class VersionPlan(
    val file: Node,
    val vid: Id,
    val label: String,
    val mediaType: String,
    val comment: String,
    val author: String,
    /** The data key that seals the version; `null` for a plain one. */
    val key: DataKey?,
    /** The file's previews that are not sealed yet, which a sealed version seals; none for a plain one. */
    val previews: List<PreviewRow>,
    /** What pruning the file reads, before the new version. */
    val prune: PruneInput,
) {
    val sealed: Boolean get() = key != null
}

/**
 * The checks of `write`, in the order of SPECIFICATION 3.3, [source]'s own with the key check; [file] may be a file
 * that [created] is about to create (`create_file_with_content`), whose lookup and state need no checks.
 */
internal fun Session.checkWrite(
    file: Id,
    vid: Id,
    mediaType: String,
    note: VersionOptions,
    source: ContentSource? = null,
    created: CreatePlan? = null,
): VersionPlan {
    if (created == null) {
        checkNewId(vid) // ID_TAKEN, HARD_DELETED
    } else {
        // the version's ID, also when it is the new file's
        ensure(vid != created.id, Code.ID_TAKEN) { "ID $vid is in use" }
        checkNewId(vid) // ID_TAKEN, HARD_DELETED
    }
    ensure(isValidMediaType(mediaType), Code.INVALID_MEDIA_TYPE) { "invalid media type" }
    note.check() // INVALID_TEXT
    val n = created?.let { newFile(it) } ?: file(file) // NOT_FOUND, NOT_A_FILE
    if (created == null) checkWritable(n) // IN_TRASH, NOT_WRITABLE
    // a new file has no current version
    val sealed = note.sealing.resolve(created == null && headSealed(n))
    val key = if (sealed) requireKey() else null // NOT_ENCRYPTED, LOCKED
    source?.check(key) // LOCKED: the data key changed while the content was staged
    val label = checkedLabel(n) // VERSION_TOO_LONG
    return VersionPlan(n, vid, label, mediaType, note.comment, note.author, key, unsealedPreviews(n, key), pruneOf(n))
}

/** Whether the current version of the file [n] is sealed; `false` for a file without content. */
internal fun Session.headSealed(n: Node): Boolean {
    val head = n.head ?: return false
    return flag(
        "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash " +
            "WHERE v.id = ? AND b.encryption IS NOT NULL)",
        head,
    )
}

/** The previews of [n] that a version sealed with [key] seals: those not sealed yet; none for a plain version. */
private fun Session.unsealedPreviews(n: Node, key: DataKey?): List<PreviewRow> =
    if (key == null) emptyList() else previewRows(n.id).filter { !it.sealed }

/** What pruning the file [n] reads. */
private fun Session.pruneOf(n: Node): PruneInput = pruneInput(n.id, n.keepCopies, n.head)

/**
 * The checks of `create_file_with_content`, in the order of SPECIFICATION 3.3: those of `create_file`, then those of
 * `write` on the new file.
 */
internal fun Session.checkCreateFileWithContent(
    parent: Id,
    name: String,
    mediaType: String,
    nodeOptions: NodeOptions,
    versionOptions: VersionOptions,
    id: Id,
    vid: Id,
    source: ContentSource? = null,
): Pair<CreatePlan, VersionPlan> {
    val file = checkCreate(Kind.FILE, parent, name, nodeOptions.sealedName, id)
    return file to checkWrite(id, vid, mediaType, versionOptions, source, created = file)
}

/** The node [p] creates, as it reads once created. */
private fun newFile(p: CreatePlan): Node = Node(
    id = p.id,
    parent = p.parent,
    kind = Kind.FILE,
    name = p.name,
    nameSealed = p.sealed,
    head = null,
    isWritable = true,
    isDeletable = true,
    keepCopies = DEFAULT_KEEP_COPIES,
    changeCount = 0,
    createdAt = 0,
    updatedAt = 0,
    changedAt = 0,
    deletedAt = null,
)

/** Stores [source] as the content of the version [p], which becomes the file's head, then prunes the file. */
internal fun Session.applyWrite(p: VersionPlan, size: Long, source: ContentSource, now: Long) {
    val hash = source.hash(this, p.key)
    storeBlob(hash, size, source, p.key)
    addVersion(p, hash, now)
    applyPrune(p.file.id, p.prune.withNewHead(p.vid))
}

/**
 * The media type of a new version of [file] under [options]: [VersionOptions.mediaType], else that of the file's
 * current version, else `application/octet-stream` (also for a new file, [file] `null`). It checks nothing: a file
 * that is not there, or a stored media type that cannot be read, is left to the checks of the write.
 */
internal fun Session.newMediaType(file: Id?, options: VersionOptions): String {
    options.mediaType?.let { return it }
    if (file == null) return OCTET_STREAM
    val current =
        try {
            row(
                listOf("v.media_type"),
                "FROM nodes n JOIN versions v ON v.id = n.head_version_id WHERE n.id = ?",
                file,
            ) {
                it.text(0)
            }
        } catch (_: FormatException) {
            null
        }
    return current ?: OCTET_STREAM
}

/** A write inside the caller's write transaction: [checkWrite], then [applyWrite]. */
internal fun Session.writeBody(
    file: Id,
    size: Long,
    mediaType: String,
    note: VersionOptions,
    source: ContentSource,
    vid: Id,
    now: Long,
) {
    applyWrite(checkWrite(file, vid, mediaType, note, source), size, source, now)
}

/** The checks of `set_head`, in the order of SPECIFICATION 3.3; whether it changes the file. */
internal fun Session.checkSetHead(file: Id, to: Id): Boolean {
    val n = file(file) // NOT_FOUND, NOT_A_FILE
    val v = versionOf(n, to) // NOT_FOUND
    checkWritable(n) // IN_TRASH, NOT_WRITABLE
    ensure(!v.isDeleted, Code.IN_TRASH) { "version $to is in the trash" }
    return n.head != to
}

internal fun Session.applySetHead(file: Id, to: Id, now: Long) {
    modify(file, "head_version_id = ?, updated_at = ?", to, now)
}

/**
 * A revert, checked by [checkRevert]: a new version with the content of [old]; [content] is that content when the copy
 * is stored in the other form, plain or sealed.
 */
internal class RevertPlan(val version: VersionPlan, val old: Version, val content: ByteArray?)

/** The checks of `revert`, in the order of SPECIFICATION 3.3. */
internal fun Session.checkRevert(file: Id, to: Id, options: VersionOptions, vid: Id): RevertPlan {
    checkNewId(vid) // ID_TAKEN, HARD_DELETED
    options.check() // INVALID_TEXT
    val n = file(file) // NOT_FOUND, NOT_A_FILE
    val old = versionOf(n, to) // NOT_FOUND
    checkWritable(n) // IN_TRASH, NOT_WRITABLE
    // like the current version: sealed if the head or the old version is
    val sealed = options.sealing.resolve(headSealed(n) || old.sealed)
    val key = if (sealed || old.sealed) requireKey() else null // NOT_ENCRYPTED, LOCKED
    val label = checkedLabel(n) // VERSION_TOO_LONG
    // the content in the other form is stored again, as a write stores it
    val content = if (sealed != old.sealed) readBlob(old) else null
    val versionKey = if (sealed) key else null
    val version =
        VersionPlan(
            n,
            vid,
            label,
            old.mediaType,
            options.comment,
            options.author,
            versionKey,
            unsealedPreviews(n, versionKey),
            pruneOf(n),
        )
    return RevertPlan(version, old, content)
}

internal fun Session.applyRevert(p: RevertPlan, now: Long) {
    val hash =
        if (p.content == null) {
            p.old.hash
        } else {
            val source = BytesSource(p.content, MessageDigest.getInstance("SHA-256").digest(p.content))
            source.hash(this, p.version.key).also { storeBlob(it, p.content.size.toLong(), source, p.version.key) }
        }
    addVersion(p.version, hash, now)
    applyPrune(p.version.file.id, p.version.prune.withNewHead(p.version.vid))
}

/** The first checks of every content operation: the node exists and is a file. */
internal fun Session.file(id: Id): Node {
    val n = need(nodeOrNull(id), Code.NOT_FOUND) { "no node $id" }
    ensure(n.isFile, Code.NOT_A_FILE) { "node $id is not a file" }
    return n
}

/** The version [id] of the file [n], or `NOT_FOUND`. */
internal fun Session.versionOf(n: Node, id: Id): Version {
    val v = need(versionRows("WHERE v.id = ?", id).firstOrNull(), Code.NOT_FOUND) { "no version $id" }.version
    ensure(v.file == n.id, Code.NOT_FOUND) { "no version $id of ${n.id}" }
    return v
}

/** The last checks of every content change: outside the trash and writable. */
internal fun Session.checkWritable(n: Node) {
    ensure(!inTrash(n.id), Code.IN_TRASH) { "the file is in the trash" }
    ensure(n.isWritable, Code.NOT_WRITABLE) { "file ${n.id} is read-only" }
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

/** Adds the version [p] with the content [hash] on top of the file's head and makes it the head. */
internal fun Session.addVersion(p: VersionPlan, hash: ContentHash, now: Long) {
    val comment = sealText(p.key, versionContext("comment", p.vid), p.comment)
    val createdBy = sealText(p.key, versionContext("created_by", p.vid), p.author)
    execute(
        "INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, " +
            "created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
        p.vid,
        p.file.id,
        p.file.head,
        p.label,
        hash,
        p.mediaType,
        comment,
        createdBy,
        now,
    )
    if (p.key != null) sealPreviews(p.file.id, p.previews, p.key)
    modify(p.file.id, "head_version_id = ?, updated_at = ?", p.vid, now)
}

/** The version string of a new version on top of the file's head, or `VERSION_TOO_LONG` past 255 bytes. */
internal fun Session.checkedLabel(file: Node): String {
    val label = nextLabelOf(file)
    ensure(label.toByteArray(Charsets.UTF_8).size <= MAX_VERSION_BYTES, Code.VERSION_TOO_LONG) {
        "version string longer than $MAX_VERSION_BYTES bytes"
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

/** Seals [previews] of [node], read by the check, that are not sealed yet, with [key]. */
private fun Session.sealPreviews(node: Id, previews: List<PreviewRow>, key: DataKey) {
    for (p in previews) {
        if (p.sealed) continue
        val data = sealFor(key, previewContext(node, p.maxPx), p.image)
        execute(
            "UPDATE previews SET data = ?, encryption = ? WHERE node_id = ? AND max_px = ?",
            data,
            CIPHER,
            node,
            p.maxPx,
        )
    }
}
