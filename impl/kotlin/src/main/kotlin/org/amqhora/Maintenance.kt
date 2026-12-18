package org.amqhora

import java.nio.file.Path

// Checking and repairing a container's physical state, and giving space back to the file system.

/** What [Maintenance.check] finds wrong with a container file. [text] is the same in every implementation. */
public enum class ProblemKind(
    /**
     * `integrity`, `foreign_key`, `unreachable_node`, `orphaned_blob`, `damaged_content`, `missing_index`,
     * `missing_extension_table`, `unregistered_extension_table`, `extension_foreign_key` or `invalid_text`.
     */
    public val text: String,
) {
    /** `PRAGMA integrity_check` reports damage of the SQLite file itself. */
    INTEGRITY("integrity"),

    /** A row refers to a row that does not exist (`PRAGMA foreign_key_check`). */
    FOREIGN_KEY("foreign_key"),

    /** A node that cannot be reached from the root; its parents form a cycle or lead nowhere. */
    UNREACHABLE_NODE("unreachable_node"),

    /** Content that no version uses; [Maintenance.collectGarbage] or [Maintenance.repair] removes it. */
    ORPHANED_BLOB("orphaned_blob"),

    /** Chunks missing, of the wrong size, or not matching the content's hash. */
    DAMAGED_CONTENT("damaged_content"),

    /** An index that only makes queries faster is missing; the file is still a container (R9). [Maintenance.repair] creates it. */
    MISSING_INDEX("missing_index"),

    /**
     * The register of extension tables names a table the file does not have. Registering may come before the table
     * (a migration), so [Maintenance.repair] leaves it alone.
     */
    MISSING_EXTENSION_TABLE("missing_extension_table"),

    /**
     * A table `x_…` that the register of extension tables does not name (R12 recommends registering every one);
     * FTS5's own tables of a registered one are not reported.
     */
    UNREGISTERED_EXTENSION_TABLE("unregistered_extension_table"),

    /**
     * A foreign key from an extension table to a core table that does not refer to that table's primary key or lacks
     * `ON DELETE CASCADE` (R12): it could block a delete or a merge.
     */
    EXTENSION_FOREIGN_KEY("extension_foreign_key"),

    /**
     * Text in a core table that is not UTF-8, where the operations that read it fail with `CORRUPT` (R10): a node's
     * name, a property, a version's media type, and so on; one problem per value. [Maintenance.repair] leaves it alone.
     */
    INVALID_TEXT("invalid_text"),
    ;

    override fun toString(): String = text
}

/**
 * One problem [Maintenance.check] found.
 *
 * @property kind What kind of problem.
 * @property detail What is wrong, for people: a table and row, a hash or SQLite's message.
 */
public class Problem internal constructor(public val kind: ProblemKind, public val detail: String) {
    override fun toString(): String = "$kind: $detail"

    private fun parts(): List<Any?> = listOf(kind, detail)

    override fun equals(other: Any?): Boolean = this === other || other is Problem && parts() == other.parts()

    override fun hashCode(): Int = parts().hashCode()
}

/**
 * What [Maintenance.check] and [Maintenance.repair] look at.
 *
 * @property content Also reads every blob's chunks and checks its hash, which reads the whole file. Without it, only
 *   the structure of the file is checked.
 */
public class CheckOptions
    @JvmOverloads
    public constructor(public val content: Boolean = false) {
        private fun parts(): List<Any?> = listOf(content)

        override fun equals(other: Any?): Boolean = this === other || other is CheckOptions && parts() == other.parts()

        override fun hashCode(): Int = parts().hashCode()

        override fun toString(): String = describe("CheckOptions", "content" to content)
    }

/**
 * The tables `x_…` the register does not name, but the shadow tables of an FTS5 table (which R9 allows next to it), as
 * `table <name>`.
 */
private const val UNREGISTERED_SQL =
    "SELECT CAST('table ' || name AS BLOB) FROM sqlite_schema AS t " +
        "WHERE type = 'table' AND substr(name, 1, 2) = 'x_' " +
        "AND name NOT IN (SELECT name FROM extension_tables) " +
        "AND NOT EXISTS (SELECT 1 FROM sqlite_schema AS v WHERE v.type = 'table' AND v.rootpage = 0 " +
        "AND t.name IN (v.name || '_data', v.name || '_idx', v.name || '_content', v.name || '_docsize', " +
        "v.name || '_config')) " +
        "ORDER BY name"

/**
 * The foreign keys from extension tables to other tables that do not refer to the other table's primary key, column
 * by column, or lack `ON DELETE CASCADE` (R12), as `table <name>: foreign key (<columns>) to <table>`, in the order of
 * the table's definition (SQLite numbers them backwards).
 */
private const val EXTENSION_FK_SQL =
    "WITH f AS (" +
        "SELECT t.name AS tbl, k.id, k.seq, k.\"table\" AS parent, " +
        "k.\"from\" AS col, k.\"to\" AS target, k.on_delete " +
        "FROM sqlite_schema AS t, pragma_foreign_key_list(t.name) AS k " +
        "WHERE t.type = 'table' AND t.rootpage <> 0 " +
        "AND (substr(t.name, 1, 2) = 'x_' OR substr(t.name, 1, 6) = 'cache_') " +
        "AND NOT (substr(k.\"table\", 1, 2) = 'x_' OR substr(k.\"table\", 1, 6) = 'cache_')) " +
        "SELECT CAST('table ' || tbl || ': foreign key (' || group_concat(col, ', ') || ') to ' || parent AS BLOB) " +
        "FROM f GROUP BY tbl, id " +
        "HAVING max(on_delete <> 'CASCADE' OR (target IS NOT NULL AND lower(target) IS NOT " +
        "(SELECT lower(name) FROM pragma_table_info(parent) WHERE pk = seq + 1))) " +
        "OR count(*) <> (SELECT count(*) FROM pragma_table_info(parent) WHERE pk > 0) " +
        "ORDER BY tbl, id DESC"

/**
 * Every text value of the core tables that operations read as text, but those of `meta` (which opening checks) and
 * those that CHECK constraints confine to ASCII (which `quick_check` checks): the column, the row (its ID or key in hex,
 * or the name of an extension table) and the bytes. SQLite has no test for UTF-8, so the library does it.
 */
private const val TEXT_SQL =
    "SELECT 'container_properties.key', lower(hex(key)), CAST(key AS BLOB) FROM container_properties " +
        "UNION ALL SELECT 'container_properties.value', lower(hex(key)), CAST(value AS BLOB) " +
        "FROM container_properties " +
        "UNION ALL SELECT 'nodes.name', lower(hex(id)), CAST(name AS BLOB) FROM nodes WHERE typeof(name) = 'text' " +
        "UNION ALL SELECT 'nodes.role', lower(hex(id)), CAST(role AS BLOB) FROM nodes WHERE typeof(role) = 'text' " +
        "UNION ALL SELECT 'versions.media_type', lower(hex(id)), CAST(media_type AS BLOB) FROM versions " +
        "UNION ALL SELECT 'versions.comment', lower(hex(id)), CAST(comment AS BLOB) FROM versions " +
        "WHERE typeof(comment) = 'text' " +
        "UNION ALL SELECT 'versions.created_by', lower(hex(id)), CAST(created_by AS BLOB) FROM versions " +
        "WHERE typeof(created_by) = 'text' " +
        "UNION ALL SELECT 'node_properties.key', lower(hex(node_id)) || ' ' || lower(hex(key)), " +
        "CAST(key AS BLOB) FROM node_properties " +
        "UNION ALL SELECT 'node_properties.value', lower(hex(node_id)) || ' ' || lower(hex(key)), " +
        "CAST(value AS BLOB) FROM node_properties WHERE typeof(value) = 'text' " +
        "UNION ALL SELECT 'extension_tables.purpose', lower(hex(name)), CAST(purpose AS BLOB) FROM extension_tables " +
        "UNION ALL SELECT 'extension_tables.owner', lower(hex(name)), CAST(owner AS BLOB) FROM extension_tables " +
        "WHERE typeof(owner) = 'text' " +
        "UNION ALL SELECT 'encryption_keys.kdf_params', lower(hex(id)), CAST(kdf_params AS BLOB) " +
        "FROM encryption_keys WHERE typeof(kdf_params) = 'text' " +
        "UNION ALL SELECT 'encryption_keys.label', lower(hex(id)), CAST(label AS BLOB) FROM encryption_keys " +
        "WHERE typeof(label) = 'text' " +
        "UNION ALL SELECT 'signatures.signer', lower(hex(id)), CAST(signer AS BLOB) FROM signatures " +
        "WHERE typeof(signer) = 'text' " +
        "UNION ALL SELECT 'tombstones.version', lower(hex(id)), CAST(version AS BLOB) FROM tombstones " +
        "WHERE typeof(version) = 'text'"

/** Every problem of the container's file; the content of blobs only with [content]. */
internal fun Session.problems(content: Boolean): List<Problem> {
    val problems = ArrayList<Problem>()
    // table by table if a virtual table could run its module's check on the file's data
    for (sql in integrityChecks("integrity_check")) {
        conn.createStatement().use { st ->
            st.executeQuery(sql).use { rs ->
                while (rs.next()) {
                    val line = lossy(rs.getBytes(1))
                    if (line != "ok") problems.add(Problem(ProblemKind.INTEGRITY, line))
                }
            }
        }
    }
    // table by table: a foreign key to columns that are not unique makes SQLite refuse to check its table, and only
    // that table
    val tables =
        rows(listOf("name"), "FROM sqlite_schema WHERE type = 'table' AND rootpage <> 0 ORDER BY name") {
            bytesOf(it.value(0))
        }
    for (table in tables) {
        // a statement of its own, as for integrity_check: no cached one, whatever runs it now
        val found =
            try {
                conn.prepareStatement(
                    "SELECT \"table\", typeof(rowid), rowid, parent FROM pragma_foreign_key_check(?)",
                ).use { st ->
                    st.setBytes(1, table)
                    st.executeQuery().use { rs ->
                        buildList {
                            while (rs.next()) {
                                val row = if (rs.getString(2) == "integer") rs.getLong(3).toString() else "null"
                                add("${lossy(rs.getBytes(1))} row $row refers to a missing ${lossy(rs.getBytes(4))}")
                            }
                        }
                    }
                }
            } catch (_: java.sql.SQLException) {
                listOf("${lossy(table)} has a foreign key to columns that are not unique")
            }
        for (detail in found) problems.add(Problem(ProblemKind.FOREIGN_KEY, detail))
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
    val unregistered =
        rows(
            listOf("name"),
            "FROM extension_tables WHERE name NOT IN (SELECT name FROM sqlite_schema WHERE type = 'table') " +
                "ORDER BY name",
        ) { bytesOf(it.value(0)) }
    for (name in unregistered) problems.add(Problem(ProblemKind.MISSING_EXTENSION_TABLE, "table ${lossy(name)}"))
    for ((kind, sql) in listOf(
        ProblemKind.UNREGISTERED_EXTENSION_TABLE to UNREGISTERED_SQL,
        ProblemKind.EXTENSION_FOREIGN_KEY to EXTENSION_FK_SQL,
    )) {
        conn.prepareStatement(sql).use { st ->
            st.executeQuery().use { rs -> while (rs.next()) problems.add(Problem(kind, lossy(rs.getBytes(1)))) }
        }
    }
    // sorted here, not by SQLite: the order of a compound query is not defined
    val invalid = ArrayList<String>()
    conn.prepareStatement(TEXT_SQL).use { st ->
        st.executeQuery().use { rs ->
            while (rs.next()) {
                if (decodeUtf8OrNull(rs.getBytes(3) ?: ByteArray(0)) == null) {
                    invalid.add("${rs.getString(1)} of ${rs.getString(2)} is not UTF-8")
                }
            }
        }
    }
    for (detail in invalid.sorted()) problems.add(Problem(ProblemKind.INVALID_TEXT, detail))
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
    val overhead = if (b.sealed) SEAL_OVERHEAD.toLong() else 0L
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

/** The optimisation indexes [Maintenance.repair] creates, the indexes it rebuilds, and rows that belong to nothing. */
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

/**
 * The upkeep of a container's file, reached through [Container.maintenance]: checking and repairing it, giving space
 * back, clean copies, deleting unused content and the canonical dump. It holds no state of its own.
 */
public class Maintenance internal constructor(private val container: Container) {
    /**
     * Looks for damage of the file's physical state, which the operations always keep valid but a crash of the
     * storage, a bug elsewhere or a hand edit can break. It returns what it finds; empty means healthy. With
     * [CheckOptions.content], every blob's chunks are read and its hash checked, which reads the whole file. Sealed
     * content is checked only while the container is unlocked; locked, only its chunk sizes are.
     */
    @JvmOverloads
    public fun check(options: CheckOptions = CheckOptions()): List<Problem> =
        container.view { it.problems(options.content) }

    /**
     * Fixes what can be fixed without losing anything a user made: it rebuilds the indexes and removes content no
     * version uses and rows that belong to nothing (chunks, properties, previews and signatures whose owner is gone).
     * It returns what [check] still finds afterwards: damaged content and broken nodes or versions need a backup.
     */
    @JvmOverloads
    public fun repair(options: CheckOptions = CheckOptions()): List<Problem> {
        container.change { s, _ -> s.repairRows() }
        return check(options)
    }

    /**
     * Gives the space of deleted data back to the file system (incremental vacuum) and returns how many bytes the
     * file shrank by. Deleted data is overwritten as it is deleted (`secure_delete`), so this is about size, not
     * privacy. It changes nothing a reader sees.
     */
    public fun compact(): Long = container.locked { it.compact() }

    /**
     * Writes a copy of the container to [path] without what should not travel with a shared file (rule R11): the
     * trash, soft-deleted versions, tombstones, unused content, container signatures and, unless
     * [CleanCopyOptions.history], every version but the current one of each file, and every derived `cache_` table
     * such as the search index. The copy gets a new container ID
     * from the ID source: it was never shared, so it has nothing to merge with. Deleted content is overwritten and the
     * copy is vacuumed, so its free pages hold nothing. Sealed values stay sealed with the same keys.
     *
     * It fails with a [StorageException] holding a [java.nio.file.FileAlreadyExistsException] if [path] exists,
     * without taking an ID. The copy is built under a temporary name next to [path], which holds an empty file
     * meanwhile, and renamed into place at the end. On failure nothing is left behind.
     */
    @JvmOverloads
    public fun cleanCopy(path: Path, options: CleanCopyOptions = CleanCopyOptions()): Unit =
        container.writeCleanCopy(path, options)

    /** Deletes the content that no version uses any more, also no version in the trash. */
    public fun collectGarbage(): Unit = container.change { s, _ -> s.gcBlobs() }

    /**
     * The container's state as JSON text, in the canonical form of the conformance tests (I4, `conformance/README.md`):
     * IDs as 32 hex digits, times as Unix milliseconds, every table sorted. Meant for tests and tools that compare
     * containers, also across implementations.
     */
    public fun dumpJson(): String = dump().toJson()

    /** The canonical dump as values, for this library's tests. */
    internal fun dump(): Dump = container.view { it.dump() }
}
