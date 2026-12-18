package org.amqhora

import org.sqlite.SQLiteConfig
import org.sqlite.SQLiteConnection
import org.sqlite.SQLiteLimits
import org.sqlite.SQLiteOpenMode
import java.nio.file.Files
import java.nio.file.Path
import java.sql.SQLException

// Opening SQLite databases, and creating and checking containers: rules R8 to R10 and R12, and the `meta` table.

/** The largest time, in milliseconds, a container may record. */
private const val MAX_TIME = 8_640_000_000_000_000L

/** The longest value SQLite may hold or return on a container's connection (rule R10). */
internal const val MAX_VALUE_BYTES = 256 shl 20

/** The longest SQL statement, also of the stored schema (rule R10). */
private const val MAX_SQL_BYTES = 1 shl 20

/** SQLite's primary result codes this library tells apart. */
private const val SQLITE_CORRUPT = 11
private const val SQLITE_NOTADB = 26

/**
 * What the format records about a container (the `meta` table). It never changes.
 *
 * @property containerId Identity of this container; copies of it share it.
 * @property formatVersion Specification version it was written for, e.g. `1.0`.
 * @property minReaderVersion Oldest specification version a reader needs.
 * @property createdAt Unix milliseconds, UTC.
 * @property createdBy The app or library that created it, e.g. `ExampleApp 2.3.0`.
 * @property documentType E.g. `application/vnd.example.project`.
 * @property chunkSize Size in bytes of the chunks new content is split into.
 */
public class Info internal constructor(
    public val containerId: Id,
    public val formatVersion: String,
    public val minReaderVersion: String,
    public val createdAt: Long,
    public val createdBy: String,
    public val documentType: String?,
    public val chunkSize: Int,
) {
    private fun parts(): List<Any?> =
        listOf(containerId, formatVersion, minReaderVersion, createdAt, createdBy, documentType, chunkSize)

    override fun equals(other: Any?): Boolean = this === other || other is Info && parts() == other.parts()

    override fun hashCode(): Int = parts().hashCode()

    override fun toString(): String = describe(
        "Info",
        "containerId" to containerId,
        "formatVersion" to formatVersion,
        "minReaderVersion" to minReaderVersion,
        "createdAt" to createdAt,
        "createdBy" to createdBy,
        "documentType" to documentType,
        "chunkSize" to chunkSize,
    )
}

/** Removes an SQLite file and its journals; errors are ignored. */
internal fun removeDatabaseFiles(path: Path) {
    for (suffix in listOf("", "-journal", "-wal", "-shm")) {
        runCatching { Files.deleteIfExists(path.resolveSibling(path.fileName.toString() + suffix)) }
    }
}

/**
 * The `file:` URI of a path, so that SQLite takes every path as the name of a file: a path that begins with `file:`
 * or holds a `?` would otherwise be read as a URI with options. The path is made absolute; every byte other than
 * ASCII letters, digits and `/._~-` is escaped as `%HH`.
 */
internal fun sqliteUri(path: Path): String {
    var s = path.toAbsolutePath().toString()
    if (java.io.File.separatorChar == '\\') {
        s = s.replace('\\', '/')
        // "C:/x" becomes "/C:/x": without the slash, "C:" would be read as an authority
        if (!s.startsWith("/")) s = "/$s"
    }
    val bytes = utf8OrNull(s) ?: throw InvalidArgumentException("the path is not valid Unicode")
    val uri = StringBuilder("file://")
    for (b in bytes) {
        val c = (b.toInt() and 0xff).toChar()
        if (c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9' || c in "/._~-") {
            uri.append(c)
        } else {
            uri.append('%').append(String.format("%02X", b.toInt() and 0xff))
        }
    }
    return uri.toString()
}

/** How [openSqlite] opens a database. */
internal enum class OpenMode {
    /** Read and write an existing file, or create one in memory. */
    READ_WRITE,

    /** Read only, with `query_only` on as well. */
    READ_ONLY,
}

/**
 * Opens the SQLite database at [path] (a new one in memory for `null`), which must exist, with the settings every
 * connection of this library needs (rule R10: bounded, no trusted schema); SQLite does not store them in the file.
 * The path is passed as a `file:` URI ([sqliteUri]).
 *
 * sqlite-jdbc has no call for `SQLITE_DBCONFIG_DEFENSIVE`, and its native library exports no `sqlite3_*` symbol
 * that FFM or JNI of our own could call. DEFENSIVE only disables statements: `PRAGMA writable_schema = ON`,
 * `journal_mode = OFF` and `schema_version = N`, and writes to `sqlite_dbpage` and to shadow tables. This library
 * runs only its own fixed SQL, which contains none of them, gives callers no access to the connection, and a file
 * cannot run any of them either: a trigger or view cannot hold a `PRAGMA`, unknown triggers and views are refused
 * (R9), and with `trusted_schema` off the schema can use only innocuous functions and virtual tables
 * (sqlite-jdbc does not compile in `sqlite_dbpage` at all). What SQLite recommends for untrusted database files is set instead:
 * `trusted_schema` off, `cell_size_check` on, no memory-mapped I/O, and `quick_check` before use.
 *
 * sqlite-jdbc's generated keys are off: with them, every `INSERT` runs `SELECT last_insert_rowid()` and leaves its
 * result open until the statement runs again, and an open statement makes `VACUUM` fail.
 */
internal fun openSqlite(path: Path?, mode: OpenMode): SQLiteConnection {
    val config = SQLiteConfig()
    config.resetOpenMode(SQLiteOpenMode.CREATE)
    if (mode == OpenMode.READ_ONLY) config.setReadOnly(true) else config.setOpenMode(SQLiteOpenMode.READWRITE)
    config.setOpenMode(SQLiteOpenMode.OPEN_URI)
    if (path == null) config.setOpenMode(SQLiteOpenMode.CREATE)
    config.setGetGeneratedKeys(false)
    val url = if (path == null) "jdbc:sqlite::memory:" else "jdbc:sqlite:" + sqliteUri(path)
    val conn = config.createConnection(url) as SQLiteConnection
    try {
        conn.setLimit(SQLiteLimits.SQLITE_LIMIT_LENGTH, MAX_VALUE_BYTES)
        conn.setLimit(SQLiteLimits.SQLITE_LIMIT_SQL_LENGTH, MAX_SQL_BYTES)
        conn.exec("PRAGMA trusted_schema = OFF")
        // In place of SQLITE_DBCONFIG_DEFENSIVE, which sqlite-jdbc cannot set: the further settings SQLite recommends
        // for untrusted database files (sqlite.org/security.html, 1.2).
        conn.exec("PRAGMA cell_size_check = ON")
        conn.exec("PRAGMA mmap_size = 0")
        if (mode == OpenMode.READ_ONLY) conn.exec("PRAGMA query_only = ON")
    } catch (e: Throwable) {
        runCatching { conn.close() }
        throw e
    }
    return conn
}

/**
 * Opens a container's database at [path] (in memory for `null`) as a session: [openSqlite], foreign keys on; for
 * reading only with [readOnly].
 */
internal fun connect(path: Path?, sources: Sources, readOnly: Boolean = false): Session {
    val conn = openSqlite(path, if (readOnly) OpenMode.READ_ONLY else OpenMode.READ_WRITE)
    try {
        conn.exec("PRAGMA foreign_keys = ON")
        conn.exec("PRAGMA secure_delete = ON")
        // wait up to 5 s for another connection's write instead of failing at once
        conn.busyTimeout = 5000
        if (sources.fullSync) setFullSync(conn)
    } catch (e: Throwable) {
        runCatching { conn.close() }
        throw e
    }
    return Session(conn, sources, readOnly)
}

/** Writes the schema, `meta` and the root into a new, empty database. */
internal fun Session.initialize(o: CreateOptions): Info {
    if (long("SELECT count(*) FROM sqlite_schema") != 0L) {
        throw InternalException("a new container needs an empty database")
    }
    val now = now()
    val meta =
        linkedMapOf(
            "format" to "amqhora",
            "format_version" to FORMAT_VERSION,
            "min_reader_version" to FORMAT_VERSION,
            "container_id" to ids.nextId().toString(),
            "created_at" to now.toString(),
            "created_by" to o.createdBy,
            "chunk_size" to o.chunkSize.toString(),
        )
    o.documentType?.let { meta["document_type"] = it }
    // No effect inside a transaction, so before it; the schema repeats it. Create always starts from a new database,
    // where it takes effect.
    conn.exec("PRAGMA auto_vacuum = INCREMENTAL")
    val mode = long("PRAGMA auto_vacuum")
    if (mode != 2L) throw InternalException("auto_vacuum is $mode, not incremental")
    write { s ->
        s.conn.createStatement().use { it.executeUpdate(SCHEMA_SQL) }
        for ((k, v) in meta) s.execute("INSERT INTO meta (key, value) VALUES (?, ?)", k, v)
        s.execute(
            "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) " +
                "VALUES (?, NULL, ?, '', ?, ?, ?)",
            Id.ROOT,
            Kind.ROOT.text,
            now,
            now,
            now,
        )
    }
    val info = readInfo(meta)
    chunkSize = info.chunkSize
    return info
}

/** Checks that the database is a container this library can read (rules R8 to R10, R12) and returns its [Info]. */
internal fun Session.verifyOnOpen(): Info {
    try {
        val appId = long("PRAGMA application_id")
        if (appId != APPLICATION_ID) {
            throw fail(Code.NOT_A_CONTAINER, "wrong application ID ${java.lang.Long.toHexString(appId)}")
        }
        val version = long("PRAGMA user_version")
        if (version > SCHEMA_VERSION) {
            throw fail(Code.UNSUPPORTED_VERSION, "schema version $version is newer than $SCHEMA_VERSION")
        }
        if (version != SCHEMA_VERSION) throw fail(Code.NOT_A_CONTAINER, "unknown schema version $version")
        checkSchema()
        quickCheck()
        val info = readInfo(meta())
        if (compareSpecVersions(info.minReaderVersion, FORMAT_VERSION) > 0) {
            throw fail(
                Code.UNSUPPORTED_VERSION,
                "the container needs a reader for version ${info.minReaderVersion}",
            )
        }
        chunkSize = info.chunkSize
        return info
    } catch (e: SQLException) {
        when (e.errorCode and 0xff) {
            SQLITE_CORRUPT -> throw fail(Code.CORRUPT, e.message ?: "")
            // not a database at all; anything else (busy, I/O) passes through
            SQLITE_NOTADB -> throw fail(Code.NOT_A_CONTAINER, "not a database")
            else -> throw e
        }
    }
}

/** Runs `PRAGMA quick_check`, which also checks CHECK constraints, table by table if needed ([integrityChecks]). */
private fun Session.quickCheck() {
    for (sql in integrityChecks("quick_check")) {
        val integrity =
            conn.createStatement().use { st ->
                st.executeQuery(sql).use { rs -> if (rs.next()) rs.getBytes(1)?.let { decodeUtf8OrNull(it) } else null }
            }
        if (integrity != "ok") throw fail(Code.CORRUPT, "PRAGMA quick_check: $integrity")
    }
}

/**
 * The statements that run [pragma] (`quick_check` or `integrity_check`) over the file. The whole-file pragma would
 * also run the integrity check of every virtual table, which is code of the table's module on data a file controls:
 * FTS5 parses its shadow tables for it. So with a virtual table in the file (cache_search, or an app's `x_` table),
 * every other table is checked on its own instead, the shadow tables included as plain tables (SQLite's b-tree and
 * page checks only); the virtual tables themselves are never read before cache_search is dropped and built again
 * ([Search]).
 */
internal fun Session.integrityChecks(pragma: String): List<String> {
    val virtual =
        flag("SELECT EXISTS (SELECT 1 FROM sqlite_schema WHERE type = 'table' AND sql LIKE 'create virtual%')")
    if (!virtual) return listOf("PRAGMA $pragma")
    val tables =
        rows(
            listOf("name"),
            "FROM sqlite_schema WHERE type = 'table' AND sql NOT LIKE 'create virtual%' ORDER BY name",
        ) {
            it.text(0)
        }
    return listOf("PRAGMA $pragma(sqlite_schema)") + tables.map { "PRAGMA $pragma(\"${it.replace("\"", "\"\"")}\")" }
}

/** The `meta` table; a key or value that is not UTF-8 text means the database is not a container. */
private fun Session.meta(): Map<String, String> {
    val pairs =
        rows(listOf("key", "value"), "FROM meta") { r ->
            try {
                r.text(0) to r.text(1)
            } catch (_: FormatException) {
                throw fail(Code.NOT_A_CONTAINER, "meta has text that is not UTF-8")
            }
        }
    return pairs.toMap()
}

/** Checks and parses the `meta` table; anything missing or malformed means the database is not a container. */
private fun readInfo(meta: Map<String, String>): Info {
    fun broken(key: String) = fail(Code.NOT_A_CONTAINER, "meta.$key is missing or malformed")
    if (meta["format"] != "amqhora") throw broken("format")
    val formatVersion = meta["format_version"] ?: ""
    if (!isSpecVersion(formatVersion)) throw broken("format_version")
    val minReaderVersion = meta["min_reader_version"] ?: formatVersion
    if (!isSpecVersion(minReaderVersion)) throw broken("min_reader_version")
    val containerId =
        try {
            Id.parse(meta["container_id"] ?: "")
        } catch (_: InvalidArgumentException) {
            throw broken("container_id")
        }
    // plain decimal digits only, as in every implementation; the range is what Dart's DateTime covers (±8.64e15 ms)
    val created = meta["created_at"] ?: ""
    if (!isDigits(created.removePrefix("-"))) throw broken("created_at")
    val createdAt = created.toLongOrNull()?.takeIf { it in -MAX_TIME..MAX_TIME } ?: throw broken("created_at")
    val chunk = meta["chunk_size"] ?: ""
    if (!isDigits(chunk)) throw broken("chunk_size")
    val chunkSize = chunk.toLongOrNull()?.takeIf { it in 1..MAX_CHUNK_SIZE }?.toInt() ?: throw broken("chunk_size")
    return Info(
        containerId = containerId,
        formatVersion = formatVersion,
        minReaderVersion = minReaderVersion,
        createdAt = createdAt,
        createdBy = meta["created_by"] ?: "",
        documentType = meta["document_type"],
        chunkSize = chunkSize,
    )
}

/** One or more ASCII digits. */
private fun isDigits(s: String): Boolean = s.isNotEmpty() && s.all { it in '0'..'9' }

/** A specification version like `1.0`: numbers separated by dots. */
private fun isSpecVersion(s: String): Boolean = s.split('.').all(::isDigits)

/**
 * Compares specification versions like `1.0` and `1.2`; numbers of any length compare correctly, and missing parts
 * count as 0.
 */
internal fun compareSpecVersions(a: String, b: String): Int {
    val pa = a.split('.')
    val pb = b.split('.')
    for (i in 0 until maxOf(pa.size, pb.size)) {
        val x = pa.getOrElse(i) { "" }.trimStart('0')
        val y = pb.getOrElse(i) { "" }.trimStart('0')
        val order = if (x.length != y.length) x.length.compareTo(y.length) else x.compareTo(y)
        if (order != 0) return order
    }
    return 0
}

/** [OpenOptions.fullSync] on [conn]. */
internal fun setFullSync(conn: java.sql.Connection) {
    conn.exec("PRAGMA fullfsync = ON")
    conn.exec("PRAGMA checkpoint_fullfsync = ON")
}

/**
 * Opens a connection of the app on the container at [path] ([Container.openAppConnection]): read and write, or read
 * only with [readOnly] (and `query_only` on), never creating the file, foreign keys on, `trusted_schema` off, a busy
 * timeout of 5 s, and [OpenOptions.fullSync] as the container has it.
 */
internal fun openAppSqlite(path: Path, wal: Boolean, fullSync: Boolean, readOnly: Boolean): java.sql.Connection {
    val config = SQLiteConfig()
    config.resetOpenMode(SQLiteOpenMode.CREATE)
    if (readOnly) config.setReadOnly(true) else config.setOpenMode(SQLiteOpenMode.READWRITE)
    config.setOpenMode(SQLiteOpenMode.OPEN_URI)
    config.enforceForeignKeys(true)
    config.setBusyTimeout(5000)
    val conn = config.createConnection("jdbc:sqlite:" + sqliteUri(path))
    try {
        conn.createStatement().use { it.execute("PRAGMA trusted_schema = OFF") }
        if (fullSync) setFullSync(conn)
        if (readOnly) conn.createStatement().use { it.execute("PRAGMA query_only = ON") }
        if (wal) {
            // the switch, then a read: only a read opens the WAL and takes the lock that tells a closing
            // connection this one is here
            conn.createStatement().use { st ->
                val mode = st.executeQuery("PRAGMA journal_mode = WAL").use {
                    it.next()
                    it.getString(1)
                }
                if (!mode.equals("wal", ignoreCase = true)) {
                    throw java.sql.SQLException("the file stays in journal mode $mode")
                }
                st.executeQuery("SELECT count(*) FROM meta").use { it.next() }
            }
        }
    } catch (e: Throwable) {
        runCatching { conn.close() }
        throw e
    }
    return conn
}

/**
 * Switches the file at [path] back from WAL to `journal_mode = DELETE` (rule R6), if no other connection has it
 * open: it never waits, and leaves the file as it is when the switch fails, for the last one to close.
 */
internal fun switchFromWal(path: Path) {
    runCatching {
        val config = SQLiteConfig()
        config.resetOpenMode(SQLiteOpenMode.CREATE)
        config.setOpenMode(SQLiteOpenMode.READWRITE)
        config.setOpenMode(SQLiteOpenMode.OPEN_URI)
        config.setBusyTimeout(0)
        config.createConnection("jdbc:sqlite:" + sqliteUri(path)).use { conn ->
            conn.createStatement().use { st ->
                val mode = st.executeQuery("PRAGMA journal_mode").use { if (it.next()) it.getString(1) else null }
                if (mode.equals("wal", ignoreCase = true)) {
                    st.executeQuery("PRAGMA journal_mode = DELETE").close()
                }
            }
        }
    }
}
