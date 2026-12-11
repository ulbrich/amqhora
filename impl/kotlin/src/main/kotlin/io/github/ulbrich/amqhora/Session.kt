package io.github.ulbrich.amqhora

import java.sql.Connection
import java.sql.PreparedStatement

/** The columns of a node, in the order [Session.nodes] reads them. */
internal val NODE_COLUMNS =
    listOf(
        "id",
        "parent_id",
        "type",
        "name",
        "head_version_id",
        "is_writable",
        "is_deletable",
        "keep_copies",
        "change_count",
        "created_at",
        "updated_at",
        "changed_at",
        "deleted_at",
        "name_mac",
    )

/** The columns of a version, in the order [Session.versions] reads them. */
internal val VERSION_COLUMNS =
    listOf(
        "v.id",
        "v.node_id",
        "v.parent_id",
        "v.version",
        "v.blob_hash",
        "b.size",
        "v.media_type",
        "v.comment",
        "v.created_by",
        "v.created_at",
        "v.deleted_at",
        "b.encryption IS NOT NULL",
    )

/** The tables [VERSION_COLUMNS] are read from: blobs with LEFT JOIN, so that a missing blob shows as `CORRUPT`. */
internal const val VERSION_FROM = "FROM versions v LEFT JOIN blobs b ON b.hash = v.blob_hash"

/** A node with the keyed hash of its sealed name, as stored; what only the library needs. */
internal class NodeRow(val node: Node, val nameMac: ByteArray?)

/** A version with whether a comment or author is stored, which is known also while locked. */
internal class VersionRow(val version: Version, val hasText: Boolean)

/**
 * The SQL that counts one change of a node: `change_count` wraps around past the largest integer (two's complement),
 * as in every implementation (decisions D7, E1).
 */
internal const val COUNT_CHANGE =
    "change_count = CASE change_count WHEN 9223372036854775807 THEN -9223372036854775807 - 1 " +
        "ELSE change_count + 1 END"

/**
 * The state behind a container's lock: its connection, sources and the data key. Every function here runs while the
 * caller holds the lock.
 */
internal class Session(val conn: Connection, sources: Sources) {
    val clock: Clock = sources.clock
    val ids: IdSource = sources.ids
    val random: RandomSource = sources.random
    val argon2MemoryKib: Int = sources.argon2MemoryKib
    val argon2Passes: Int = sources.argon2Passes

    /** The size of the chunks new content is split into. */
    var chunkSize: Int = 0

    /** Checks only, in a transaction that is rolled back: sealing draws nothing from [random] ([dryRun]). */
    var dryRun: Boolean = false

    /** The data key; `null` while locked. */
    var key: DataKey? = null

    /** cache_search was made or refreshed on this connection ([refreshSearch]), at [searchDataVersion]. */
    var searchTrusted: Boolean = false

    /** `PRAGMA data_version` when cache_search was last made or refreshed: another connection's commit changes it. */
    var searchDataVersion: Long = 0

    private val statements = HashMap<String, PreparedStatement>()

    /** A prepared statement, cached; every caller reads its rows completely or closes them before the next use. */
    fun prepare(sql: String): PreparedStatement =
        statements[sql]?.takeUnless { it.isClosed } ?: conn.prepareStatement(sql).also { statements[sql] = it }

    /** [prepare] for [sql] with [params] bound; stored text among them is bound as its bytes ([withTextCasts]). */
    fun bound(sql: String, params: Array<out Any?>): PreparedStatement =
        prepare(withTextCasts(sql, params)).also { it.bindAll(params) }

    fun now(): Long = clock.nowMillis()

    /** Closes the cached statements and the connection. */
    fun close() {
        for (s in statements.values) runCatching { s.close() }
        statements.clear()
        key?.wipe()
        key = null
        conn.close()
    }

    // -------------------------------------------------------------------------------------------------------------
    // Queries

    /** Runs a statement that changes rows and returns how many. */
    fun execute(sql: String, vararg params: Any?): Int = bound(sql, params).executeUpdate()

    /** Passes each row of `SELECT` [columns] [rest] to [f], every column with its type. */
    inline fun each(columns: List<String>, rest: String, vararg params: Any?, f: (Row) -> Unit) {
        bound(typedQuery(columns, rest), params).eachRow(columns.size, f)
    }

    /** The rows of `SELECT` [columns] [rest], each turned into a value. */
    fun <T> rows(columns: List<String>, rest: String, vararg params: Any?, f: (Row) -> T): List<T> {
        val found = ArrayList<T>()
        each(columns, rest, *params) { found.add(f(it)) }
        return found
    }

    /** The first row of `SELECT` [columns] [rest], turned into a value; `null` without rows. */
    fun <T> row(columns: List<String>, rest: String, vararg params: Any?, f: (Row) -> T): T? {
        each(columns, rest, *params) { return f(it) }
        return null
    }

    /** Whether a query that selects one integer gives anything but 0 (for `EXISTS`). */
    fun flag(sql: String, vararg params: Any?): Boolean = long(sql, *params) != 0L

    /** The integer the first row of a query selects (`count`, `max`, `EXISTS`); 0 for `NULL` or no rows. */
    fun long(sql: String, vararg params: Any?): Long =
        bound(sql, params).executeQuery().use { rs -> if (rs.next()) rs.getLong(1) else 0 }

    /** The IDs of `SELECT` [column] [rest]. */
    fun selectIds(column: String, rest: String, vararg params: Any?): List<Id> =
        rows(listOf(column), rest, *params) { it.id(0) }

    /** The nodes of `SELECT` every node column [rest], e.g. `FROM nodes WHERE …`, with what only the library needs. */
    fun nodeRows(rest: String, vararg params: Any?): List<NodeRow> = rows(NODE_COLUMNS, rest, *params) { r ->
        val id = r.id(0)
        val kind = Kind.parse(r.text(2))
        val (name, sealed) = openName(id, r.value(3))
        val keep = r.longOrNull(7)
        if (keep != null && keep < 0) throw fail(Code.CORRUPT, "keep_copies is negative")
        val node =
            Node(
                id = id,
                parent = r.idOrNull(1),
                kind = kind,
                name = name,
                nameSealed = sealed,
                head = r.idOrNull(4),
                isWritable = r.bool(5),
                isDeletable = r.bool(6),
                keepCopies = keep,
                changeCount = r.long(8),
                createdAt = r.long(9),
                updatedAt = r.long(10),
                changedAt = r.long(11),
                deletedAt = r.longOrNull(12),
            )
        NodeRow(node, r.blobOrNull(13))
    }

    /** The nodes of `FROM nodes` [where]. */
    fun nodes(where: String, vararg params: Any?): List<Node> = nodeRows("FROM nodes $where", *params).map { it.node }

    /** The versions of [VERSION_FROM] [where], with what only the library needs. */
    fun versionRows(where: String, vararg params: Any?): List<VersionRow> =
        rows(VERSION_COLUMNS, "$VERSION_FROM $where", *params) { r ->
            val id = r.id(0)
            val size = r.longOrNull(5) ?: throw fail(Code.CORRUPT, "the content of version $id is missing")
            if (size < 0) throw fail(Code.CORRUPT, "a content size is negative")
            val commentValue = r.value(7)
            val createdByValue = r.value(8)
            val version =
                Version(
                    id = id,
                    file = r.id(1),
                    parent = r.idOrNull(2),
                    label = r.text(3),
                    hash = r.hash(4),
                    size = size,
                    mediaType = r.text(6),
                    comment = openText(versionContext("comment", id), commentValue).first,
                    createdBy = openText(versionContext("created_by", id), createdByValue).first,
                    createdAt = r.long(9),
                    deletedAt = r.longOrNull(10),
                    sealed = r.bool(11),
                )
            VersionRow(version, commentValue !== SqlValue.Null || createdByValue !== SqlValue.Null)
        }

    /** The versions of [VERSION_FROM] [where]. */
    fun versions(where: String, vararg params: Any?): List<Version> = versionRows(where, *params).map { it.version }

    // -------------------------------------------------------------------------------------------------------------
    // Transactions and new IDs

    /** Runs [body] in a write transaction (`BEGIN IMMEDIATE`); rolls back on any exception. */
    fun <T> write(body: (Session) -> T): T = transaction("BEGIN IMMEDIATE", body)

    /** Runs [body] in a read transaction, so that it sees one state of the container; rolls back at the end. */
    fun <T> read(body: (Session) -> T): T = transaction("BEGIN DEFERRED", body)

    private fun <T> transaction(begin: String, body: (Session) -> T): T {
        conn.exec(begin)
        var done = false
        try {
            val value = body(this)
            conn.exec("COMMIT")
            done = true
            return value
        } finally {
            if (!done) rollback()
        }
    }

    /**
     * Runs [body] in a write transaction that is always rolled back, with [dryRun] set: the checks of an operation
     * without its effects, and without drawing from [random].
     */
    fun <T> dryRun(body: (Session) -> T): T {
        conn.exec("BEGIN IMMEDIATE")
        dryRun = true
        try {
            return body(this)
        } finally {
            dryRun = false
            rollback()
        }
    }

    /** Rolls back the open transaction, if SQLite did not already; errors are ignored. */
    fun rollback() {
        runCatching { conn.exec("ROLLBACK") }
    }

    /** Takes a new ID and the time, then runs [body] in a write transaction after checking that the ID is unused. */
    fun writeWithNewId(body: (Session, Id, Long) -> Unit): Id {
        val id = ids.nextId()
        val now = now()
        write {
            checkNewId(id)
            body(this, id, now)
        }
        return id
    }

    /** [writeWithNewId] inside the write transaction the caller runs. */
    fun withNewId(body: (Session, Id, Long) -> Unit): Id {
        val id = ids.nextId()
        val now = now()
        checkNewId(id)
        body(this, id, now)
        return id
    }

    /** `ID_TAKEN` if a node, version, signature or key wrapping has the ID, `HARD_DELETED` if it was purged. */
    fun checkNewId(id: Id) {
        if (idUsed(id)) throw fail(Code.ID_TAKEN, "ID $id is in use")
        if (idBuried(id)) throw fail(Code.HARD_DELETED, "ID $id was hard-deleted")
    }

    /** Whether a node, version, signature or key wrapping has the ID. */
    fun idUsed(id: Id): Boolean = flag(
        "SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?1) OR EXISTS (SELECT 1 FROM versions WHERE id = ?1) " +
            "OR EXISTS (SELECT 1 FROM signatures WHERE id = ?1) " +
            "OR EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?1)",
        id,
    )

    /** Whether the ID belonged to a purged node or version. */
    fun idBuried(id: Id): Boolean = flag("SELECT EXISTS (SELECT 1 FROM tombstones WHERE id = ?)", id)

    /** The sources of this container, for another connection to work with the same. */
    fun sources(): Sources = Sources(clock, ids, random, argon2MemoryKib, argon2Passes)
}

/** The associated data of a version's sealed comment or author. */
internal fun versionContext(column: String, id: Id): ByteArray = sealContext("versions.$column", id.toBytes())
