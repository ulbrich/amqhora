package org.amqhora

import org.sqlite.SQLiteCommitListener
import org.sqlite.SQLiteConnection
import java.sql.Connection
import java.sql.PreparedStatement
import java.sql.SQLException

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
        "b.encryption",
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
internal class Session(
    val conn: Connection,
    sources: Sources,
    /** Whether the connection was opened for reading only ([OpenOptions.readOnly]). */
    val readOnly: Boolean = false,
) {
    val clock: Clock = sources.clock
    val ids: IdSource = sources.ids
    val random: RandomSource = sources.random
    val argon2MemoryKib: Int = sources.argon2MemoryKib
    val argon2Passes: Int = sources.argon2Passes
    val fullSync: Boolean = sources.fullSync

    /** The size of the chunks new content is split into. */
    var chunkSize: Int = 0

    /** The data key; `null` while locked. */
    var key: DataKey? = null

    /** cache_search was made or refreshed on this connection ([refreshSearch]), at [searchDataVersion]. */
    var searchTrusted: Boolean = false

    /** `PRAGMA data_version` when cache_search was last made or refreshed: another connection's commit changes it. */
    var searchDataVersion: Long = 0

    /**
     * On a container opened read-only, the temporary database that holds the search index in place of the file's
     * cache_search; opened by the first search ([refreshSearch]), closed with this session.
     */
    var searchIndex: Session? = null

    /** The prepared statements, by SQL; see [withStatement]. */
    val statements = HashMap<String, PreparedStatement>()

    /** The SQL of the cached statements in use now: a nested use of one of them prepares a statement of its own. */
    val inUse = HashSet<String>()

    /**
     * How many transactions were rolled back as a whole on this connection: by `ROLLBACK`, or by SQLite itself after
     * an error (SQLITE_FULL, IOERR, NOMEM, BUSY, an interrupt, `OR ROLLBACK`), which takes a group's writes with it
     * (`Commit.kt`). A `ROLLBACK TO` a savepoint does not count. SQLite's rollback hook counts them, on the thread that
     * runs the statement, which holds the container's lock.
     */
    var rollbacks: Long = 0
        private set

    init {
        (conn as? SQLiteConnection)?.database?.addCommitListener(
            object : SQLiteCommitListener {
                override fun onCommit() = Unit

                override fun onRollback() {
                    rollbacks++
                }
            },
        )
    }

    /**
     * Runs [body] with a statement of [sql] and [params] bound; stored text among them is bound as its bytes
     * ([withTextCasts]). The statement is the cached one unless that is in use, e.g. by a loop over its rows that
     * calls this again: running a statement again closes its open result set, which would end such a loop early. A
     * nested use gets a new statement, closed at the end.
     *
     * A cached statement that fails is closed and dropped: after most errors (all but BUSY, LOCKED, CONSTRAINT and
     * MISUSE) sqlite-jdbc frees its native statement while `isClosed()` stays false, so that every later use would fail
     * with "statement is not executing".
     */
    inline fun <T> withStatement(sql: String, params: Array<out Any?>, body: (PreparedStatement) -> T): T {
        val text = withTextCasts(sql, params)
        if (!inUse.add(text)) return conn.prepareStatement(text).use { body(it.also { st -> st.bindAll(params) }) }
        try {
            val st = statements[text]?.takeUnless { it.isClosed }
                ?: conn.prepareStatement(text).also { statements[text] = it }
            try {
                st.bindAll(params)
                return body(st)
            } catch (e: SQLException) {
                statements.remove(text)
                runCatching { st.close() }
                throw e
            }
        } finally {
            inUse.remove(text)
        }
    }

    fun now(): Long = clock.nowMillis()

    /** Closes the cached statements and the connection. */
    fun close() {
        for (s in statements.values) runCatching { s.close() }
        statements.clear()
        key?.wipe()
        key = null
        searchIndex?.let { runCatching { it.close() } }
        searchIndex = null
        conn.close()
    }

    // -------------------------------------------------------------------------------------------------------------
    // Queries

    /** Runs a statement that changes rows and returns how many. */
    fun execute(sql: String, vararg params: Any?): Int = withStatement(sql, params) { it.executeUpdate() }

    /** Passes each row of `SELECT` [columns] [rest] to [f], every column with its type. */
    inline fun each(columns: List<String>, rest: String, vararg params: Any?, f: (Row) -> Unit) {
        withStatement(typedQuery(columns, rest), params) { it.eachRow(columns.size, f) }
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
        withStatement(sql, params) { st -> st.executeQuery().use { rs -> if (rs.next()) rs.getLong(1) else 0 } }

    /** The IDs of `SELECT` [column] [rest]. */
    fun selectIds(column: String, rest: String, vararg params: Any?): List<Id> =
        rows(listOf(column), rest, *params) { it.id(0) }

    /** The nodes of `SELECT` every node column [rest], e.g. `FROM nodes WHERE …`, with what only the library needs. */
    fun nodeRows(rest: String, vararg params: Any?): List<NodeRow> = rows(NODE_COLUMNS, rest, *params) { r ->
        val id = r.id(0)
        val kind = Kind.parse(r.text(2))
        val parent = r.idOrNull(1)
        val head = r.idOrNull(4)
        val keep = r.longOrNull(7)
        checkNodeRow(kind, parent, r.value(3), r.value(13), head, keep, r.longOrNull(12))
        val (name, sealed) = openName(id, r.value(3))
        val node =
            Node(
                id = id,
                parent = parent,
                kind = kind,
                name = name,
                nameSealed = sealed,
                head = head,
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
            checkVersionRow(r.text(3), r.text(6), commentValue, createdByValue)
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
                    sealed = r.sealed(11),
                )
            VersionRow(version, commentValue !== SqlValue.Null || createdByValue !== SqlValue.Null)
        }

    /** The versions of [VERSION_FROM] [where]. */
    fun versions(where: String, vararg params: Any?): List<Version> = versionRows(where, *params).map { it.version }

    // -------------------------------------------------------------------------------------------------------------
    // Transactions and new IDs

    /** Runs [body] in a write transaction (`BEGIN IMMEDIATE`); rolls back on any exception. */
    fun <T> write(body: (Session) -> T): T = transaction("BEGIN IMMEDIATE", body)

    /**
     * Runs [body] in a read transaction (`BEGIN DEFERRED`), so that it sees one state of the container; commits at the
     * end, rolls back on any exception.
     */
    fun <T> read(body: (Session) -> T): T = transaction("BEGIN DEFERRED", body)

    private fun <T> transaction(begin: String, body: (Session) -> T): T {
        conn.exec(begin)
        var done = false
        try {
            forgetStaleKey()
            val value = body(this)
            conn.exec("COMMIT")
            done = true
            return value
        } finally {
            if (!done) rollback()
        }
    }

    /**
     * Begins the write transaction of a group of writes (`Commit.kt`), as [write] begins its own, with the stale key
     * forgotten; the group commits it later.
     */
    fun beginGroup() {
        conn.exec("BEGIN IMMEDIATE")
        try {
            forgetStaleKey()
        } catch (e: Throwable) {
            rollback()
            throw e
        }
    }

    /**
     * Whether the last [inSavepoint] could not roll back to its savepoint: the transaction around it is gone or in
     * doubt.
     */
    var savepointLost: Boolean = false
        private set

    /**
     * Runs [body] in a savepoint of the open transaction, a group's: released if [body] returns, rolled back to and
     * released if it throws, so that a failed write leaves the others of its group. If that fails, [savepointLost].
     */
    fun <T> inSavepoint(body: (Session) -> T): T {
        savepointLost = false
        var done = false
        try {
            conn.exec("SAVEPOINT amqhora_write")
            val value = body(this)
            conn.exec("RELEASE amqhora_write")
            done = true
            return value
        } finally {
            if (!done) {
                runCatching {
                    conn.exec("ROLLBACK TO amqhora_write")
                    conn.exec("RELEASE amqhora_write")
                }.onFailure { savepointLost = true }
            }
        }
    }

    /**
     * Forgets the data key, wiped, if no wrapping of it is stored any more: another connection replaced it (rekey).
     * Sealing with it would store what the container's secrets cannot open, so it counts as never unlocked, and every
     * operation that needs it fails with `LOCKED` where the check for the key sits (SPECIFICATION 2.11). Runs at the
     * start of every transaction, so that each operation sees the key that fits the state it reads.
     */
    private fun forgetStaleKey() {
        val k = key ?: return
        if (flag("SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE key_id = ?)", k.id)) return
        k.wipe()
        key = null
    }

    /** Rolls back the open transaction, if SQLite did not already; errors are ignored. */
    fun rollback() {
        runCatching { conn.exec("ROLLBACK") }
    }

    /**
     * Takes a new ID and the time, then runs [body] in a write transaction; [body] checks the ID first (`checkNewId`),
     * as every operation that creates something does.
     */
    fun writeWithNewId(body: (Session, Id, Long) -> Unit): Id {
        val id = ids.nextId()
        val now = now()
        write { body(this, id, now) }
        return id
    }

    /** [writeWithNewId] inside the write transaction the caller runs. */
    fun withNewId(body: (Session, Id, Long) -> Unit): Id {
        val id = ids.nextId()
        val now = now()
        body(this, id, now)
        return id
    }

    /** The first checks of every operation that creates something (SPECIFICATION 3.3, rule 1). */
    fun checkNewId(id: Id) {
        ensure(!idUsed(id), Code.ID_TAKEN) { "ID $id is in use" }
        ensure(!idBuried(id), Code.HARD_DELETED) { "ID $id was hard-deleted" }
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
    fun sources(): Sources = Sources(clock, ids, random, argon2MemoryKib, argon2Passes, fullSync)
}

/** The associated data of a version's sealed comment or author. */
internal fun versionContext(column: String, id: Id): ByteArray = sealContext("versions.$column", id.toBytes())
