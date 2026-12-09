package io.github.ulbrich.amqhora

// Checking and repairing a container's physical state, and giving space back to the file system.

/** What [Container.check] finds wrong with a container file. [text] is the same in every implementation. */
public enum class ProblemKind(
    /** `integrity`, `foreign_key`, `unreachable_node`, `orphaned_blob`, `damaged_content` or `missing_index`. */
    public val text: String,
) {
    /** `PRAGMA integrity_check` reports damage of the SQLite file itself. */
    INTEGRITY("integrity"),

    /** A row refers to a row that does not exist (`PRAGMA foreign_key_check`). */
    FOREIGN_KEY("foreign_key"),

    /** A node that cannot be reached from the root; its parents form a cycle or lead nowhere. */
    UNREACHABLE_NODE("unreachable_node"),

    /** Content that no version uses; [Container.gcBlobs] or [Container.repair] removes it. */
    ORPHANED_BLOB("orphaned_blob"),

    /** Chunks missing, of the wrong size, or not matching the content's hash. */
    DAMAGED_CONTENT("damaged_content"),

    /** An index that only makes queries faster is missing (a file written before it was added); [Container.repair] creates it. */
    MISSING_INDEX("missing_index"),
    ;

    override fun toString(): String = text
}

/**
 * One problem [Container.check] found.
 *
 * @property kind What kind of problem.
 * @property detail What is wrong, for people: a table and row, a hash or SQLite's message.
 */
public data class Problem(val kind: ProblemKind, val detail: String) {
    override fun toString(): String = "$kind: $detail"
}

/**
 * What [Container.check] and [Container.repair] look at.
 *
 * @property content Also reads every blob's chunks and checks its hash, which reads the whole file. Without it, only
 *   the structure of the file is checked.
 */
public data class CheckOptions(val content: Boolean = false)

/** Every problem of the container's file; the content of blobs only with [content]. */
internal fun Session.problems(content: Boolean): List<Problem> {
    val problems = ArrayList<Problem>()
    prepare("PRAGMA integrity_check").executeQuery().use { rs ->
        while (rs.next()) {
            val line = lossy(rs.getBytes(1))
            if (line != "ok") problems.add(Problem(ProblemKind.INTEGRITY, line))
        }
    }
    prepare("SELECT \"table\", typeof(rowid), rowid, parent FROM pragma_foreign_key_check").executeQuery().use { rs ->
        while (rs.next()) {
            val row = if (rs.getString(2) == "integer") rs.getLong(3).toString() else "null"
            val table = lossy(rs.getBytes(1))
            val parent = lossy(rs.getBytes(4))
            problems.add(Problem(ProblemKind.FOREIGN_KEY, "$table row $row refers to a missing $parent"))
        }
    }
    val unreachable =
        rows(
            listOf("id"),
            "FROM nodes WHERE id NOT IN (" +
                "WITH RECURSIVE down(id) AS (SELECT id FROM nodes WHERE parent_id IS NULL " +
                "UNION SELECT n.id $CHILDREN) SELECT id FROM down) ORDER BY id",
        ) { bytesOf(it.value(0)) }
    for (raw in unreachable) {
        val id = Id.fromBytesOrNull(raw)
        problems.add(Problem(ProblemKind.UNREACHABLE_NODE, "node ${id?.toString() ?: toHex(raw)}"))
    }
    val orphaned =
        rows(
            listOf("hash"),
            "FROM blobs " +
                "WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash) ORDER BY hash",
        ) { bytesOf(it.value(0)) }
    for (hash in orphaned) problems.add(Problem(ProblemKind.ORPHANED_BLOB, "blob ${toHex(hash)}"))
    for (name in missingIndexes()) problems.add(Problem(ProblemKind.MISSING_INDEX, "index $name"))
    if (!content) return problems
    val cols = listOf("hash", "size", "encryption IS NOT NULL", "compression IS NOT NULL")
    val blobs =
        rows(cols, "FROM blobs ORDER BY hash") { r ->
            BlobRow(bytesOf(r.value(0)), r.long(1), r.bool(2), r.bool(3))
        }
    for (b in blobs) {
        blobDamage(b)?.let { problems.add(Problem(ProblemKind.DAMAGED_CONTENT, "blob ${toHex(b.hash)}: $it")) }
    }
    return problems
}

private class BlobRow(val hash: ByteArray, val size: Long, val sealed: Boolean, val compressed: Boolean)

/** Why a blob's chunks do not make up its content; `null` if they do. */
private fun Session.blobDamage(b: BlobRow): String? {
    if (b.compressed) return null // a newer format version; reading reports it
    if (b.hash.size != 32) return "the hash is not 32 bytes long"
    val hash = ContentHash(b.hash)
    val key = if (b.sealed) key else null
    val hashing = Hasher(key?.content)
    val overhead = if (b.sealed) SEALED_OVERHEAD.toLong() else 0L
    var total = 0L
    var i = 0L
    each(CHUNK_COLUMNS, "FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", hash) { r ->
        val seq = r.long(0)
        val chunkSize = r.long(1)
        val data = bytesOf(r.value(2))
        if (seq != i) return "chunk $i is missing"
        if (data.size.toLong() != saturatingAdd(chunkSize, overhead)) return "chunk $i has the wrong size"
        val plain =
            try {
                openChunk(key, hash, seq, data)
            } catch (_: FormatException) {
                return "chunk $i does not open"
            }
        hashing.update(plain)
        total = saturatingAdd(total, chunkSize)
        i++
    }
    if (total != b.size) return "the chunks hold $total bytes, not ${b.size}"
    if (b.sealed && key == null) return null
    if (hashing.finish() != hash) return "the content does not match its hash"
    return null
}

/** The optimisation indexes [Container.repair] creates, the indexes it rebuilds, and rows that belong to nothing. */
internal fun Session.repairRows() {
    for (name in missingIndexes()) createIndex(name)
    for (sql in listOf(
        "REINDEX",
        "DELETE FROM blob_chunks WHERE blob_hash NOT IN (SELECT hash FROM blobs)",
        "DELETE FROM node_properties WHERE node_id NOT IN (SELECT id FROM nodes)",
        "DELETE FROM previews WHERE node_id NOT IN (SELECT id FROM nodes)",
        "DELETE FROM signatures WHERE version_id IS NOT NULL AND version_id NOT IN (SELECT id FROM versions)",
        "DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)",
    )) {
        conn.exec(sql)
    }
}

/** Gives free pages back to the file system and returns how many bytes the file shrank by. */
internal fun Session.compact(): Long {
    val pageSize = long("PRAGMA page_size")
    val before = long("PRAGMA page_count")
    // each run frees at least one page; JDBC may not step through all of them at once
    var free = long("PRAGMA freelist_count")
    while (free > 0) {
        conn.exec("PRAGMA incremental_vacuum")
        val now = long("PRAGMA freelist_count")
        if (now >= free) break
        free = now
    }
    val after = long("PRAGMA page_count")
    return maxOf(0L, before - after) * pageSize
}

private fun saturatingAdd(a: Long, b: Long): Long {
    val r = a + b
    // overflow only if both have the sign the result lacks
    if (((a xor r) and (b xor r)) < 0) return if (a < 0) Long.MIN_VALUE else Long.MAX_VALUE
    return r
}

/** The bytes of a text or BLOB value; empty for anything else. */
internal fun bytesOf(v: SqlValue): ByteArray = when (v) {
    is SqlValue.Text -> v.bytes
    is SqlValue.Blob -> v.bytes
    else -> ByteArray(0)
}

/** Text from SQLite for people; damaged bytes shown as U+FFFD. */
private fun lossy(b: ByteArray?): String = if (b == null) "null" else decodeUtf8Lossy(b)
