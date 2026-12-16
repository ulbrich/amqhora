package org.amqhora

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

    /** Ends the transaction for this handle: the callback returned or threw. */
    internal fun end() {
        open = false
    }

    private fun session(): Session {
        check(open) { "the transaction of the write is over" }
        return session
    }

    /**
     * Runs one SQL statement in the transaction and returns the number of rows it changed. It may read any table, but
     * write only the app's own tables, named `x_…` or `cache_…` (rule R12): anything else, and any change to the
     * schema, a `PRAGMA` or a transaction statement, fails with [InvalidArgumentException] before it runs, since it
     * would skip the library's checks. [params] fill its `?` placeholders in order: `null`, an [Id] (as its 16 bytes),
     * a [ByteArray], a [String], a [Long], [Int], [Short], [Byte], [Double], [Float] or [Boolean].
     */
    public fun execute(sql: String, vararg params: Any?): Int {
        val s = session()
        return translate {
            s.checkAppSql(sql)
            s.conn.prepareStatement(sql).use { st ->
                st.bindApp(params)
                st.executeUpdate()
            }
        }
    }

    /** [Container.setKeepCopies], with its checks, in this transaction. */
    public fun setKeepCopies(file: Id, copies: Long?) {
        val s = session()
        if (copies != null && copies < 0) throw InvalidArgumentException("keep copies $copies is negative")
        translate { s.checkSetKeepCopies(file, copies)?.let { s.applySetKeepCopies(file, copies, now, it) } }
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

// The guard of the app's SQL in a write's transaction (rule R12). The Rust library denies everything else with
// SQLite's authorizer while the statement is prepared. sqlite-jdbc has no authorizer API, and its native library
// exports no sqlite3_* symbol that FFM or JNI of our own could call (see openSqlite), so the guard looks at the
// statement before it runs, in two steps:
//
// 1. By its text: only one statement, starting with SELECT, INSERT, REPLACE, UPDATE, DELETE, WITH or VALUES. A
//    PRAGMA takes effect while it is prepared, before its program could be looked at; it, ATTACH, schema and
//    transaction statements start with other words.
// 2. By its program: what SQLite would run, as `EXPLAIN` shows it without running it. Writes to a table or index open
//    its b-tree with OpenWrite (or empty it with Clear) by its root page, which `sqlite_master` names; each must be an
//    app table's. Opcodes that change the schema, the transaction or a virtual table are refused (an FTS5 `cache_…`
//    table cannot be told apart from the library's search index there). A trigger runs as a subprogram that EXPLAIN
//    does not show: the format allows no triggers on the app's tables or on views (R9, R12), so a statement that
//    would run one is refused while such a trigger exists.
//
// The transaction is the library's own write transaction, so the schema cannot change between the check and the run.

/** The first words of the statements [WriteTx.execute] runs. */
private val APP_STATEMENTS = setOf("SELECT", "INSERT", "REPLACE", "UPDATE", "DELETE", "WITH", "VALUES")

/** Opcodes that change the schema, the transaction, a virtual table or the file, which an app statement never runs. */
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
        "VCreate",
        "VDestroy",
        "VRename",
        "VUpdate",
    )

/** One step of a statement's program, as `EXPLAIN` lists it. */
private class Step(val name: String, val p1: Int, val p2: Int, val p3: Int, val p5: Int)

/** OpenWrite's flag for a root page held in a register rather than given. */
private const val OPFLAG_P2ISREG = 0x10

/** Fails with [InvalidArgumentException] unless [sql] is one statement that writes only the app's tables. */
internal fun Session.checkAppSql(sql: String) {
    fun refuse(why: String): Nothing = throw InvalidArgumentException("$sql: $why")
    val first = firstWord(sql)?.uppercase()
    if (first == null || first !in APP_STATEMENTS) refuse("not a statement that reads or writes rows")
    if (moreThanOneStatement(sql)) refuse("more than one statement")
    val program =
        try {
            conn.prepareStatement("EXPLAIN $sql").use { st ->
                for (i in 1..st.parameterMetaData.parameterCount) st.setNull(i, Types.NULL)
                st.executeQuery().use { rs ->
                    val steps = ArrayList<Step>()
                    while (rs.next()) {
                        steps.add(
                            Step(
                                rs.getString("opcode"),
                                rs.getInt("p1"),
                                rs.getInt("p2"),
                                rs.getInt("p3"),
                                rs.getInt("p5"),
                            ),
                        )
                    }
                    steps
                }
            }
        } catch (e: SQLException) {
            refuse(e.message ?: "does not compile")
        }
    // (database: 0 main, 1 temp; root page)
    val writes = ArrayList<Pair<Int, Int>>()
    for (op in program) {
        when (op.name) {
            in REFUSED_OPCODES -> refuse("runs ${op.name}")
            "OpenWrite" -> {
                if ((op.p5 and OPFLAG_P2ISREG) != 0) refuse("writes a table it does not name")
                writes.add(op.p3 to op.p2)
            }
            "Clear" -> writes.add(op.p2 to op.p1)
            "Program" -> if (appTriggers()) refuse("would run a trigger, which the app's tables may not have")
        }
    }
    if (writes.isEmpty()) return
    val tables = HashMap<Pair<Int, Int>, String>()
    for ((db, schema) in listOf(0 to "main.sqlite_master", 1 to "temp.sqlite_master")) {
        conn.prepareStatement("SELECT rootpage, tbl_name FROM $schema WHERE type IN ('table', 'index')").use { st ->
            st.executeQuery().use { rs -> while (rs.next()) tables[db to rs.getInt(1)] = rs.getString(2) }
        }
    }
    val names = writes.map { tables[it] ?: refuse("writes a table that is not the app's") }
    val app = names.any(::isExtensionTable)
    for (name in names) {
        // AUTOINCREMENT counts in sqlite_sequence, which only the app's tables use (the core schema has none)
        if (!isExtensionTable(name) && !(name == "sqlite_sequence" && app)) refuse("writes $name, not an app table")
    }
}

/** Whether a trigger exists that an app statement could run: one on an app table or a view, or a temporary one. */
private fun Session.appTriggers(): Boolean = conn.prepareStatement(
    "SELECT EXISTS (SELECT 1 FROM main.sqlite_master t WHERE t.type = 'trigger' AND " +
        "(substr(t.tbl_name, 1, 2) = 'x_' OR substr(t.tbl_name, 1, 6) = 'cache_' OR " +
        "t.tbl_name IN (SELECT name FROM main.sqlite_master WHERE type = 'view'))) " +
        "OR EXISTS (SELECT 1 FROM temp.sqlite_master WHERE type = 'trigger')",
).use { st -> st.executeQuery().use { it.next() && it.getInt(1) != 0 } }

/** Where the next token of [sql] starts at or after [from]: whitespace and comments skipped. */
private fun skipSpace(sql: String, from: Int): Int {
    var i = from
    while (i < sql.length) {
        i =
            when {
                sql[i].isWhitespace() -> i + 1
                sql.startsWith("--", i) -> sql.indexOf('\n', i).let { if (it < 0) sql.length else it + 1 }
                sql.startsWith("/*", i) -> sql.indexOf("*/", i + 2).let { if (it < 0) sql.length else it + 2 }
                else -> return i
            }
    }
    return i
}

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
