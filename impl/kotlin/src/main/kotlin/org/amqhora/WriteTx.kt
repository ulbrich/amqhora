package org.amqhora

import org.sqlite.SQLiteConnection
import java.sql.PreparedStatement
import java.sql.SQLException
import java.sql.Types

/**
 * The transaction of [Container.writeFromWith] and [Container.createFileFromWith], for what an app writes with a
 * version: its own rows, and settings of the file. Everything commits with the version, or nothing does. It is valid
 * only while the callback that gets it runs, on that thread; afterwards every call throws [IllegalStateException].
 */
public class WriteTx internal constructor(private val session: Session, private val now: Long) {
    private var open = true

    /** [Session.rollbacks] when the callback began: once it changes, SQLite rolled back the write's transaction. */
    private val rollbacks = session.rollbacks

    /**
     * The first statement the guard refused, or call of the callback on its container: it fails the write even if
     * the callback catches it.
     */
    internal var refused: InvalidArgumentException? = null
        private set

    /** The error of the statement after which SQLite had rolled back the whole transaction: it fails the write. */
    internal var gone: AmqhoraException? = null
        private set

    /** Records [e] as the reason the write fails, unless one is recorded, and returns it. */
    internal fun refuse(e: InvalidArgumentException): InvalidArgumentException {
        if (refused == null) refused = e
        return e
    }

    /** Ends the transaction for this handle: the callback returned or threw. */
    internal fun end() {
        open = false
    }

    private fun session(): Session {
        check(open) { "the transaction of the write is over" }
        // what runs now would commit on its own, outside the write
        if (session.rollbacks != rollbacks) {
            throw refuse(
                InvalidArgumentException("the transaction of the write is gone: SQLite rolled it back after an error"),
            )
        }
        return session
    }

    /** Runs [body] on the session; an error after which SQLite rolled back the whole transaction is [gone]. */
    private inline fun <T> running(s: Session, body: () -> T): T = try {
        translate(body)
    } catch (e: AmqhoraException) {
        if (gone == null && s.rollbacks != rollbacks) gone = e
        throw e
    }

    /**
     * Runs one SQL statement in the transaction and returns the number of rows it changed (0 for a query; rows a query
     * or `RETURNING` gives are read and dropped). The statement may read any ordinary table of the `main` database
     * except `cache_search` and its shadow tables `cache_search_…`, and write only the app's own tables, `x_…` and
     * `cache_…` other than those (rule R12). It must not read a view or anything of the `temp` database, use a virtual
     * table at all (an FTS5 table of the app, a pragma table function such as `pragma_table_info`, `cache_search`), a
     * recursive common table expression, a `PRAGMA`, `ATTACH` or `DETACH`, `EXPLAIN` (also `EXPLAIN QUERY PLAN`),
     * `VACUUM`, a change of the schema, a transaction or savepoint statement, and must be one statement. Anything else
     * fails with [InvalidArgumentException] before it runs, since it would skip the library's checks or let the
     * search index trust what it did not write; the write then fails with it, also if the callback catches it. An
     * error of SQLite while it runs (a broken constraint) is a [DatabaseException]. If SQLite rolled back the whole
     * transaction for it (`OR ROLLBACK`, `RAISE(ROLLBACK)`, a full disk), the write fails with that error, and every
     * later statement is refused, since it would commit on its own. [params] fill its `?` placeholders in order:
     * `null`, an [Id] (as its 16 bytes), a [ByteArray], a [String], a [Long], [Int], [Short], [Byte], [Double],
     * [Float] or [Boolean].
     */
    public fun execute(sql: String, vararg params: Any?): Int {
        val s = session()
        return running(s) {
            val writes =
                try {
                    s.checkAppSql(sql)
                } catch (e: InvalidArgumentException) {
                    throw refuse(e)
                }
            s.conn.prepareStatement(sql).use { st ->
                st.bindApp(params)
                // a query, or a change with RETURNING, gives rows: they are read to the end, which runs it all
                if (st.execute()) st.resultSet.use { rs -> while (rs.next()) Unit }
                if (writes) (s.conn as SQLiteConnection).database.changes().toInt() else 0
            }
        }
    }

    /** [Container.setKeepCopies], with its checks, in this transaction. */
    public fun setKeepCopies(file: Id, copies: Long?) {
        val s = session()
        if (copies != null && copies < 0) throw InvalidArgumentException("keep copies $copies is negative")
        running(s) { s.checkSetKeepCopies(file, copies)?.let { s.applySetKeepCopies(file, copies, now, it) } }
    }

    override fun toString(): String = "WriteTx"
}

/** What a write's callback threw, carried out of the write to come out unchanged. */
internal class CallbackException(cause: Throwable) : RuntimeException(cause)

/** Binds the app's [params] of [WriteTx.execute]. */
private fun PreparedStatement.bindApp(params: Array<out Any?>) {
    for ((n, p) in params.withIndex()) {
        val i = n + 1
        when (p) {
            null -> setNull(i, Types.NULL)
            is Id -> setBytes(i, p.toBytes())
            is ByteArray -> setBytes(i, p)
            is String -> {
                // sqlite-jdbc would write an unpaired surrogate as "?"
                if (!isValidUnicode(p)) throw InvalidArgumentException("parameter $i is not valid Unicode")
                setString(i, p)
            }
            is Long -> setLong(i, p)
            is Int -> setLong(i, p.toLong())
            is Short -> setLong(i, p.toLong())
            is Byte -> setLong(i, p.toLong())
            is Double -> setDouble(i, p)
            is Float -> setDouble(i, p.toDouble())
            is Boolean -> setLong(i, if (p) 1 else 0)
            else -> throw InvalidArgumentException("cannot bind a ${p.javaClass.name} as parameter $i")
        }
    }
}

// The guard of the app's SQL in a write's transaction (rule R12), the same line in all four libraries. A statement may
// read any ordinary table of main except cache_search and its shadow tables cache_search_…, write only x_… tables and
// cache_… tables other than those, read no view and nothing of temp (where the library stages content), use no
// virtual table at all (an app's FTS5 table, a pragma table function such as pragma_table_info, cache_search), no
// recursive CTE, and be one statement. Writes on the library's own connection do not change `PRAGMA data_version`,
// so a search refresh would trust a cache_search changed here (R12).
//
// The Go and Rust libraries draw the line with SQLite's authorizer while the statement is prepared. sqlite-jdbc has no
// authorizer API, and its native library exports no sqlite3_* symbol that FFM or JNI of our own could call (see
// openSqlite), so the guard looks at the statement before it runs, in three steps:
//
// 1. By its text: only one statement, starting with SELECT, INSERT, REPLACE, UPDATE, DELETE, WITH or VALUES. A
//    PRAGMA takes effect while it is prepared, before its program could be looked at; it, ATTACH, DETACH, EXPLAIN,
//    VACUUM, schema and transaction statements start with other words. White space is SQLite's: a run of space, tab,
//    line feed, form feed or carriage return, then also vertical tabs; any other character after the statement is
//    another one.
// 2. By its program: what SQLite would run, as `EXPLAIN` lists it without running it, with the subprograms of the
//    triggers and foreign key actions it would run after the main program. Each table or index it opens (OpenRead,
//    ReopenIdx, OpenWrite) or empties (Clear) must be one of main, found by its root page in main.sqlite_schema (root
//    page 1, sqlite_schema itself, only to read); it must not be one of cache_search's, and one it writes must be an
//    app table's. sqlite_sequence is written only by the main program, for the AUTOINCREMENT key of an app table it
//    inserts into (SQLite keeps that count there also for the inserts of triggers); a trigger's own write of
//    sqlite_sequence is one of a subprogram, and refused. Every opcode of a virtual table (VOpen, VFilter, VColumn,
//    VUpdate, …) is refused, as are opcodes that change the schema or the transaction. A recursive CTE shows as its
//    queue: an ephemeral table whose rows are moved, one at a time, into a pseudo-table (RowData or Column into the
//    pseudo-table's register) and deleted; the RECURSIVE keyword is optional in SQLite, so the text cannot tell.
// 3. By its names: a view leaves no trace in the program, as SQLite opens the tables it reads. So no name in the
//    statement, or in the text of a trigger its program runs (named in the Init of the trigger's subprogram), may be a
//    view's: a column or alias with a view's name is refused too. SQLite also takes a string literal as a table name
//    where a name is expected (`FROM 'trash'`); a literal of the statement that holds a view's name is replaced by
//    one that names nothing, and the statement is refused if it then no longer compiles. In a trigger's text such a
//    literal is refused as it is.
//
// The transaction is the library's own write transaction, so the schema cannot change between the check and the run.
//
// Opcode names, the OPFLAG_P2ISREG bit and the shape of a recursive CTE's queue are SQLite internals, which a release
// may change. The guard therefore runs only on the release series its tests passed on (GUARD_SQLITE_SERIES) and
// refuses every statement on another; an app can override the sqlite-jdbc dependency, so this is checked at run time.

/**
 * The SQLite release series (major.minor) the guard was verified on: [WriteGuardTest] passed on it. Patch releases of
 * the series pass; any other version refuses every statement of a callback. After upgrading sqlite-jdbc to another
 * series, run the guard's tests on it, check the opcodes above against SQLite's release notes, then change this.
 */
internal const val GUARD_SQLITE_SERIES = "3.50"

/** Why the guard refuses to run on SQLite [version], or `null` if [version] is of [GUARD_SQLITE_SERIES]. */
internal fun guardSqliteRefusal(version: String): String? =
    if (version == GUARD_SQLITE_SERIES || version.startsWith("$GUARD_SQLITE_SERIES.")) {
        null
    } else {
        "the guard of app SQL was verified on SQLite $GUARD_SQLITE_SERIES.x only, this connection runs SQLite $version"
    }

/** The first words of the statements [WriteTx.execute] runs. */
private val APP_STATEMENTS = setOf("SELECT", "INSERT", "REPLACE", "UPDATE", "DELETE", "WITH", "VALUES")

/** Opcodes that change the schema, the transaction or the file, or use a virtual table: an app statement runs none. */
private val REFUSED_OPCODES =
    setOf(
        "AutoCommit",
        "Savepoint",
        "CreateBtree",
        "Destroy",
        "DropTable",
        "DropIndex",
        "DropTrigger",
        "ParseSchema",
        "SetCookie",
        "SqlExec",
        "Vacuum",
        "IncrVacuum",
        "JournalMode",
        "Expire",
        "LoadAnalysis",
        "VBegin",
        "VCheck",
        "VColumn",
        "VCreate",
        "VDestroy",
        "VFilter",
        "VInitIn",
        "VNext",
        "VOpen",
        "VRename",
        "VUpdate",
    )

/** One step of a statement's program, as `EXPLAIN` lists it. */
private class Step(val addr: Int, val name: String, val p1: Int, val p2: Int, val p3: Int, val p4: String?, val p5: Int)

/** OpenRead's and OpenWrite's flag for a root page held in a register rather than given. */
private const val OPFLAG_P2ISREG = 0x10

/** How `EXPLAIN` shows the start of a trigger's subprogram: the Init's P4, then the trigger's name. */
private const val TRIGGER_PREFIX = "-- TRIGGER "

/** Whether [name] is cache_search or one of its shadow tables, which no app statement may touch. */
internal fun isSearchTable(name: String): Boolean = name == "cache_search" || name.startsWith("cache_search_")

/**
 * Fails with [InvalidArgumentException] unless [sql] is one statement on the guard's line (above); returns whether it
 * writes rows.
 */
internal fun Session.checkAppSql(sql: String): Boolean {
    fun refuse(why: String): Nothing = throw InvalidArgumentException("$sql: $why")
    val version =
        sqliteVersion ?: conn.createStatement().use { st ->
            st.executeQuery("SELECT sqlite_version()").use { rs ->
                rs.next()
                rs.getString(1)
            }
        }
    sqliteVersion = version
    guardSqliteRefusal(version)?.let(::refuse)
    val first = firstWord(sql)?.uppercase()
    if (first == null || first !in APP_STATEMENTS) refuse("not a statement that reads or writes rows")
    if (moreThanOneStatement(sql)) refuse("more than one statement")
    val program =
        try {
            explain(sql)
        } catch (e: SQLException) {
            refuse(e.message ?: "does not compile")
        }
    // the tables and indexes of main by root page, each named by its table
    val tables = HashMap<Int, String>()
    conn.prepareStatement("SELECT rootpage, tbl_name FROM main.sqlite_schema WHERE type IN ('table', 'index')").use {
        it.executeQuery().use { rs -> while (rs.next()) tables[rs.getInt(1)] = rs.getString(2) }
    }
    val reads = HashSet<String>()
    // what the main program writes, and what the subprograms write
    val writtenByMain = HashSet<String>()
    val writtenBySub = HashSet<String>()
    val triggers = HashSet<String>()
    var part = -1
    for (op in program) {
        if (op.addr == 0) part++
        val written = if (part == 0) writtenByMain else writtenBySub
        when (op.name) {
            in REFUSED_OPCODES -> refuse("runs ${op.name}")
            "Init" -> op.p4?.takeIf {
                it.startsWith(TRIGGER_PREFIX)
            }?.let { triggers.add(it.substring(TRIGGER_PREFIX.length)) }
            "OpenRead", "ReopenIdx" -> {
                if ((op.p5 and OPFLAG_P2ISREG) != 0) refuse("opens a table it does not name")
                if (op.p3 != 0) refuse("reads a table of another database than main")
                // root page 1 is sqlite_schema, which has no row of its own
                if (op.p2 != 1) reads.add(tables[op.p2] ?: refuse("reads a table that is not in the schema"))
            }
            "OpenWrite" -> {
                if ((op.p5 and OPFLAG_P2ISREG) != 0) refuse("opens a table it does not name")
                if (op.p3 != 0) refuse("writes a table of another database than main")
                written.add(tables[op.p2] ?: refuse("writes a table that is not the app's"))
            }
            "Clear" -> {
                if (op.p2 != 0) refuse("empties a table of another database than main")
                written.add(tables[op.p1] ?: refuse("empties a table that is not the app's"))
            }
        }
    }
    if (recursive(program)) refuse("has a recursive common table expression")
    for (name in reads) if (isSearchTable(name)) refuse("reads $name, the library's search index")
    for (name in writtenByMain) {
        // the AUTOINCREMENT key of an app table the statement or its triggers insert into
        if (name == "sqlite_sequence" && writtenByMain.any(::isExtensionTable)) continue
        if (isSearchTable(name) || !isExtensionTable(name)) refuse("writes $name, not an app table")
    }
    for (name in writtenBySub) {
        if (isSearchTable(name) || !isExtensionTable(name)) refuse("a trigger writes $name, not an app table")
    }
    checkNoView(sql, triggers, ::refuse)
    return writtenByMain.isNotEmpty() || writtenBySub.isNotEmpty()
}

/** The program of [sql] as `EXPLAIN` lists it, its parameters bound as `NULL`. */
private fun Session.explain(sql: String): List<Step> = conn.prepareStatement("EXPLAIN $sql").use { st ->
    for (i in 1..st.parameterMetaData.parameterCount) st.setNull(i, Types.NULL)
    st.executeQuery().use { rs ->
        val steps = ArrayList<Step>()
        while (rs.next()) {
            steps.add(
                Step(
                    rs.getInt("addr"),
                    rs.getString("opcode"),
                    rs.getInt("p1"),
                    rs.getInt("p2"),
                    rs.getInt("p3"),
                    rs.getString("p4"),
                    rs.getInt("p5"),
                ),
            )
        }
        steps
    }
}

/**
 * Calls [refuse] if [sql], or the text of one of the [triggers] its program runs, reads a view of main or temp: step
 * 3 of the guard (above).
 */
private fun Session.checkNoView(sql: String, triggers: Set<String>, refuse: (String) -> Nothing) {
    val views = HashSet<String>()
    for (schema in listOf("main", "temp")) {
        conn.prepareStatement("SELECT name FROM $schema.sqlite_schema WHERE type = 'view'").use {
            it.executeQuery().use { rs -> while (rs.next()) views.add(foldAscii(rs.getString(1))) }
        }
    }
    if (views.isEmpty()) return
    for (token in sqlNames(sql)) {
        if (foldAscii(token.text) !in views) continue
        if (!token.literal) refuse("reads the view ${token.text}")
        // a value, unless it is a name: then the statement does not compile without it
        val other = sql.substring(0, token.start) + "'amqhora guard: no such table'" + sql.substring(token.end)
        val compiles = runCatching { conn.prepareStatement(other).close() }.isSuccess
        if (!compiles) refuse("reads the view ${token.text}")
    }
    for (trigger in triggers) {
        for (schema in listOf("main", "temp")) {
            conn.prepareStatement("SELECT sql FROM $schema.sqlite_schema WHERE type = 'trigger' AND name = ?").use {
                it.setString(1, trigger)
                it.executeQuery().use { rs ->
                    while (rs.next()) {
                        for (token in sqlNames(rs.getString(1) ?: "")) {
                            if (foldAscii(token.text) in views) refuse("runs the trigger $trigger, which reads a view")
                        }
                    }
                }
            }
        }
    }
}

/** [name] with ASCII letters in lower case, as SQLite compares names. */
private fun foldAscii(name: String): String =
    buildString(name.length) { for (c in name) append(if (c in 'A'..'Z') c + 32 else c) }

/**
 * A name in SQL text: a word, a quoted name (`"…"`, `[…]`, `` `…` ``) or a string literal (`'…'`, [literal]), unquoted;
 * [start] and [end] are where its text, quotes included, starts and ends.
 */
private class SqlName(val text: String, val literal: Boolean, val start: Int, val end: Int)

/** The names in the SQL text [sql], outside comments; keywords count as words. */
private fun sqlNames(sql: String): List<SqlName> {
    fun wordChar(c: Char) = c == '_' || c == '$' || c.code >= 0x80 || c in '0'..'9' || c in 'a'..'z' || c in 'A'..'Z'
    val names = ArrayList<SqlName>()
    var i = 0
    while (i < sql.length) {
        val c = sql[i]
        when {
            sql.startsWith("--", i) -> i = sql.indexOf('\n', i).let { if (it < 0) sql.length else it + 1 }
            sql.startsWith("/*", i) -> i = sql.indexOf("*/", i + 2).let { if (it < 0) sql.length else it + 2 }
            c == '\'' || c == '"' || c == '`' || c == '[' -> {
                // '…', "…" and `…` double their quote inside; […] cannot hold ]
                val closing = if (c == '[') ']' else c
                val text = StringBuilder()
                var j = i + 1
                while (j < sql.length) {
                    if (sql[j] == closing) {
                        if (c != '[' && j + 1 < sql.length && sql[j + 1] == closing) {
                            text.append(closing)
                            j += 2
                            continue
                        }
                        break
                    }
                    text.append(sql[j])
                    j++
                }
                val end = minOf(j + 1, sql.length)
                names.add(SqlName(text.toString(), c == '\'', i, end))
                i = end
            }
            wordChar(c) -> {
                var j = i + 1
                while (j < sql.length && wordChar(sql[j])) j++
                names.add(SqlName(sql.substring(i, j), false, i, j))
                i = j
            }
            else -> i++
        }
    }
    return names
}

/**
 * Whether [program] (the main program and the subprograms after it, each from address 0) runs a recursive CTE: its
 * queue, an ephemeral table from which a row is copied into a pseudo-table's register (RowData, or Column with an
 * ORDER BY) and then deleted. A sorter fills its pseudo-table with SorterData; window functions delete from
 * duplicates of their ephemeral table (OpenDup), not from the table itself.
 */
private fun recursive(program: List<Step>): Boolean {
    var start = 0
    while (start < program.size) {
        var end = start + 1
        while (end < program.size && program[end].addr != 0) end++
        val part = program.subList(start, end)
        val ephemeral = part.filter { it.name == "OpenEphemeral" }.map { it.p1 }.toSet()
        val pseudo = part.filter { it.name == "OpenPseudo" }.map { it.p2 }.toSet()
        val deleted = part.filter { it.name == "Delete" && it.p1 in ephemeral }.map { it.p1 }.toSet()
        if (part.any {
                (it.name == "RowData" && it.p2 in pseudo || it.name == "Column" && it.p3 in pseudo) && it.p1 in deleted
            }
        ) {
            return true
        }
        start = end
    }
    return false
}

/**
 * Where the next token of [sql] starts at or after [from]: white space and comments skipped. White space is what
 * SQLite's tokenizer takes as such: a run that starts with a space, tab, line feed, form feed or carriage return and
 * may go on with those and vertical tabs; any other character, also other Unicode white space, starts a token.
 */
private fun skipSpace(sql: String, from: Int): Int {
    var i = from
    while (i < sql.length) {
        i =
            when {
                sql[i] in SQL_SPACE_START -> {
                    var j = i + 1
                    while (j < sql.length && sql[j] in SQL_SPACE) j++
                    j
                }
                sql.startsWith("--", i) -> sql.indexOf('\n', i).let { if (it < 0) sql.length else it + 1 }
                sql.startsWith("/*", i) -> sql.indexOf("*/", i + 2).let { if (it < 0) sql.length else it + 2 }
                else -> return i
            }
    }
    return i
}

/** The characters that start a run of SQLite's white space. */
private const val SQL_SPACE_START = " \t\n\u000c\r"

/** The characters of a run of SQLite's white space after its first. */
private const val SQL_SPACE = " \t\n\u000b\u000c\r"

/** The first word of [sql], after whitespace and comments; `null` if it does not start with a letter. */
private fun firstWord(sql: String): String? {
    val start = skipSpace(sql, 0)
    var end = start
    while (end < sql.length && (sql[end] in 'a'..'z' || sql[end] in 'A'..'Z')) end++
    return if (end > start) sql.substring(start, end) else null
}

/** Whether anything but whitespace, comments and semicolons follows the first `;` outside quotes and comments. */
private fun moreThanOneStatement(sql: String): Boolean {
    var i = 0
    while (i < sql.length) {
        val c = sql[i]
        i =
            when {
                c == '\'' || c == '"' || c == '`' -> sql.indexOf(c, i + 1).let { if (it < 0) sql.length else it + 1 }
                c == '[' -> sql.indexOf(']', i + 1).let { if (it < 0) sql.length else it + 1 }
                c == '-' || c == '/' -> skipSpace(sql, i).let { if (it == i) i + 1 else it }
                c == ';' -> {
                    var j = i + 1
                    while (true) {
                        j = skipSpace(sql, j)
                        if (j < sql.length && sql[j] == ';') j++ else break
                    }
                    return j < sql.length
                }
                else -> i + 1
            }
    }
    return false
}
