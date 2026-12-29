package org.amqhora

import org.sqlite.SQLiteConnection
import java.sql.Connection
import java.sql.PreparedStatement
import java.sql.SQLException
import java.sql.Types

/**
 * The transaction of a write's [VersionOptions.transaction], for what an app writes with a version: its own rows, and
 * settings of the file. Everything commits with the version, or nothing does. It is valid only while the callback that
 * gets it runs, on that thread; afterwards every call throws [IllegalStateException].
 *
 * @property file The file the version belongs to; for [Container.createFile], the new file.
 * @property version The new version's ID.
 */
public class WriteTx internal constructor(
    private val session: Session,
    private val now: Long,
    public val file: Id,
    public val version: Id,
) {
    private var open = true

    /** [Session.rollbacks] when the callback began: once it changes, SQLite rolled back the write's transaction. */
    private val rollbacks = session.rollbacks

    /**
     * The error of the first call of the callback that failed: a statement refused by the guard or failed in SQLite,
     * a [setKeepCopies] whose check failed, or a call of the callback on its container. It fails the write even if the callback catches it or carries
     * on, and every later statement is refused without running: SQLite undoes only the failed statement, so the write
     * would otherwise commit with only part of the callback's rows.
     */
    internal var failure: Throwable? = null
        private set

    /** Records [e] as the reason the write fails, unless one is recorded, and returns it. */
    internal fun <E : Throwable> fail(e: E): E {
        if (failure == null) failure = e
        return e
    }

    /** Ends the transaction for this handle: the callback returned or threw. */
    internal fun end() {
        open = false
    }

    private fun session(): Session {
        check(open) { "the transaction of the write is over" }
        failure?.let {
            throw InvalidArgumentException(
                "the write failed already, at an earlier statement: ${it.message?.removePrefix("amqhora: ")}",
            )
        }
        // what runs now would commit on its own, outside the write
        if (session.rollbacks != rollbacks) {
            throw fail(
                InvalidArgumentException("the transaction of the write is gone: SQLite rolled it back after an error"),
            )
        }
        return session
    }

    /** Runs [body] on the session; its error, refused, of a check or of SQLite, fails the write ([failure]). */
    private inline fun <T> running(body: () -> T): T = try {
        translate(body)
    } catch (e: Throwable) {
        throw fail(e)
    }

    /**
     * Runs one SQL statement in the transaction and returns the number of rows it changed (0 for a query; rows a query
     * or `RETURNING` gives are read and dropped). The statement may read any ordinary table of the `main` database
     * except `cache_search` and its shadow tables `cache_search_…`, and write only the app's own tables, `x_…` and
     * `cache_…` other than those (rule R12). It must not read a view or anything of the `temp` database, use a virtual
     * table at all (an FTS5 table of the app, a pragma table function such as `pragma_table_info`, `cache_search`), a
     * recursive common table expression, a `PRAGMA`, `ATTACH` or `DETACH`, `EXPLAIN` (also `EXPLAIN QUERY PLAN`),
     * `VACUUM`, a change of the schema, a transaction or savepoint statement, and must be one statement: no NUL
     * character, no empty statement before it, nothing after its `;` but comments, spaces, tabs, line feeds, form feeds
     * and carriage returns. Anything else
     * fails with [InvalidArgumentException] before it runs, since it would skip the library's checks or let the
     * search index trust what it did not write. An error of SQLite while it runs (a broken constraint,
     * `RAISE(ABORT)` in a trigger, a full disk) is a [DatabaseException]; one that does not compile (a missing
     * table, a syntax error) is an [InvalidArgumentException]. A statement that fails,
     * refused or in SQLite, fails the whole write, also if the callback catches the error or carries on: the write
     * rolls back and fails with the error of the first statement that failed, and every later statement is refused
     * without running. SQLite undoes only the failed statement, so the write would otherwise commit with part of the
     * callback's rows. A statement whose failure the app expects is written so that it does not fail (`INSERT … ON
     * CONFLICT DO NOTHING`). Parameters are positional: `?` and `?NNN`; a
     * named one (`:a`, `@a`, `$a`) is refused as above. [params], as many as the statement takes (or it is refused as
     * above), fill its parameters in order: `null`, an [Id] (as its 16 bytes), a [ByteArray], a [String], a [Long],
     * [Int], [Short], [Byte], [Double], [Float] or [Boolean]; a value of another type, or a string that is not valid
     * Unicode, is refused as above too.
     */
    public fun execute(sql: String, vararg params: Any?): Int {
        val s = session()
        return running {
            val writes = s.checkAppSql(sql)
            s.conn.prepareStatement(sql).use { st ->
                // too few would bind NULL to the rest; too many has nothing to bind to
                val takes = st.parameterMetaData.parameterCount
                if (params.size != takes) {
                    throw InvalidArgumentException("$sql: takes $takes parameters, given ${params.size}")
                }
                st.bindApp(sql, params)
                // a query, or a change with RETURNING, gives rows: they are read to the end, which runs it all
                if (st.execute()) st.resultSet.use { rs -> while (rs.next()) Unit }
                if (writes) (s.conn as SQLiteConnection).database.changes().toInt() else 0
            }
        }
    }

    /**
     * [Container.setKeepCopies], with its checks, in this transaction. Like a statement of [execute], any error it
     * throws, a failed check (`NOT_FOUND`, `NOT_A_FILE`, a negative count) included, fails the whole write with the
     * first error, also if the callback catches it, and every later call is refused without running.
     */
    public fun setKeepCopies(file: Id, copies: Long?) {
        val s = session()
        running {
            if (copies != null && copies < 0) throw InvalidArgumentException("keep copies $copies is negative")
            s.checkSetKeepCopies(file, copies)?.let { s.applySetKeepCopies(file, copies, now, it) }
        }
    }

    override fun toString(): String = "WriteTx"
}

/** What a write's callback threw, carried out of the write to come out unchanged. */
internal class CallbackException(cause: Throwable) : RuntimeException(cause)

/** Binds the app's [params] of [WriteTx.execute]. */
private fun PreparedStatement.bindApp(sql: String, params: Array<out Any?>) {
    for ((n, p) in params.withIndex()) {
        val i = n + 1
        when (p) {
            null -> setNull(i, Types.NULL)
            is Id -> setBytes(i, p.toBytes())
            is ByteArray -> setBytes(i, p)
            is String -> {
                // sqlite-jdbc would write an unpaired surrogate as "?"
                if (!isValidUnicode(p)) throw InvalidArgumentException("$sql: parameter $i is not valid Unicode")
                setString(i, p)
            }
            is Long -> setLong(i, p)
            is Int -> setLong(i, p.toLong())
            is Short -> setLong(i, p.toLong())
            is Byte -> setLong(i, p.toLong())
            is Double -> setDouble(i, p)
            is Float -> setDouble(i, p.toDouble())
            is Boolean -> setLong(i, if (p) 1 else 0)
            else -> throw InvalidArgumentException("$sql: cannot bind a ${p.javaClass.name} as parameter $i")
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
// may change, and an app can override the sqlite-jdbc dependency. So before its first statement in the process the
// guard classifies a fixed set of probe statements (GUARD_PROBES) on a private database in memory; if it misreads
// one, this SQLite's programs are not the ones it knows, and every statement is refused with the name of that probe.

/**
 * A probe of the guard's self-test: a statement on [GUARD_PROBE_SCHEMA], and `null` if the guard lets it through, else
 * the start of the reason it gives, which names the rule that refuses it.
 */
internal class GuardProbe(val name: String, val sql: String, val refusal: String?)

/** The schema of the database the guard's probes run on: what each of [GUARD_PROBES] needs, named as in a container. */
private val GUARD_PROBE_SCHEMA =
    listOf(
        "CREATE TABLE nodes(id INTEGER PRIMARY KEY, name TEXT)",
        "CREATE TABLE owned(k INTEGER PRIMARY KEY, owner INTEGER REFERENCES x_owner(k) ON DELETE SET NULL)",
        "CREATE TABLE x_a(k INTEGER PRIMARY KEY, v TEXT UNIQUE)",
        "CREATE TABLE x_auto(k INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)",
        "CREATE TABLE x_copy(v TEXT)",
        "CREATE TRIGGER x_copy_auto AFTER INSERT ON x_copy BEGIN INSERT INTO x_auto(v) VALUES (new.v); END",
        "CREATE TABLE x_log(v TEXT)",
        "CREATE TRIGGER x_log_seq AFTER INSERT ON x_log BEGIN " +
            "UPDATE sqlite_sequence SET seq = 0 WHERE name = 'x_auto'; END",
        "CREATE TABLE x_bad(v TEXT)",
        "CREATE TRIGGER x_bad_nodes AFTER INSERT ON x_bad BEGIN DELETE FROM nodes WHERE id = new.v; END",
        "CREATE VIRTUAL TABLE x_fts USING fts5(a)",
        "CREATE TABLE x_fed(v TEXT)",
        "CREATE TRIGGER x_fed_fts AFTER INSERT ON x_fed BEGIN INSERT INTO x_fts VALUES (new.v); END",
        "CREATE VIRTUAL TABLE cache_search USING fts5(content)",
        "CREATE TABLE cache_thumbs(k INTEGER PRIMARY KEY, v BLOB)",
        "CREATE TABLE x_parent(k INTEGER PRIMARY KEY)",
        "CREATE TABLE x_child(k INTEGER PRIMARY KEY, parent INTEGER REFERENCES x_parent(k) ON DELETE CASCADE)",
        "CREATE TABLE x_owner(k INTEGER PRIMARY KEY)",
        "CREATE VIEW x_view AS SELECT v FROM x_a",
        "CREATE TABLE x_viewer(v TEXT)",
        "CREATE TRIGGER x_viewer_view AFTER INSERT ON x_viewer BEGIN INSERT INTO x_a(v) SELECT v FROM x_view; END",
        "CREATE TEMP TABLE x_tmp(v TEXT)",
    )

/**
 * The probes of the guard's self-test. They cover every rule of the guard that reads SQLite's program, and both sides
 * of each: the opcodes of virtual tables, the queue of a recursive CTE, the root pages of tables read and written,
 * the database of a table, the subprograms of triggers and foreign key actions and the Init naming a trigger.
 */
internal val GUARD_PROBES: List<GuardProbe> =
    listOf(
        GuardProbe("read of an app table", "SELECT v FROM x_a WHERE k > 0", null),
        GuardProbe("insert into an app table", "INSERT INTO x_a(v) VALUES ('a') RETURNING k", null),
        GuardProbe("update of an app table", "UPDATE x_a SET v = 'b' WHERE v = 'a'", null),
        GuardProbe("delete from an app table", "DELETE FROM x_a WHERE v = 'b'", null),
        GuardProbe("delete of all rows of an app table", "DELETE FROM x_a", null),
        GuardProbe("write of a cache table", "INSERT OR REPLACE INTO cache_thumbs(k, v) VALUES (1, x'00')", null),
        GuardProbe("insert with AUTOINCREMENT", "INSERT INTO x_auto(v) VALUES ('a')", null),
        GuardProbe("trigger insert with AUTOINCREMENT", "INSERT INTO x_copy(v) VALUES ('a')", null),
        GuardProbe("foreign key action on an app table", "DELETE FROM x_parent WHERE k = 1", null),
        GuardProbe("read of a core table", "SELECT name FROM nodes WHERE id = 1", null),
        GuardProbe("read of sqlite_schema", "SELECT name FROM sqlite_schema WHERE type = 'table'", null),
        GuardProbe(
            "common table expression",
            "WITH c(n) AS (SELECT v FROM x_a) INSERT INTO x_a(v) SELECT n FROM c",
            null,
        ),
        GuardProbe(
            "materialised common table expression",
            "WITH c AS MATERIALIZED (SELECT v FROM x_a) SELECT * FROM c, c AS d ORDER BY 1",
            null,
        ),
        GuardProbe("sorted read", "SELECT v FROM nodes, x_a ORDER BY v DESC, name LIMIT 2", null),
        GuardProbe("window function", "SELECT v, row_number() OVER (ORDER BY v) FROM x_a ORDER BY 2 DESC", null),
        GuardProbe(
            "window frame",
            "SELECT sum(k) OVER (ORDER BY k ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) FROM x_a",
            null,
        ),
        GuardProbe(
            "recursive common table expression",
            "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) SELECT n FROM c",
            "has a recursive",
        ),
        GuardProbe(
            "recursive common table expression without the keyword",
            "WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) INSERT INTO x_a(v) SELECT n FROM c",
            "has a recursive",
        ),
        GuardProbe(
            "recursive common table expression with ORDER BY",
            "INSERT INTO x_a(v) WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c ORDER BY 1 LIMIT 3) SELECT n FROM c",
            "has a recursive",
        ),
        GuardProbe(
            "recursive common table expression with UNION",
            "SELECT (WITH c(n) AS (SELECT 1 UNION SELECT n+1 FROM c WHERE n<3) SELECT max(n) FROM c)",
            "has a recursive",
        ),
        GuardProbe("read of a virtual table", "SELECT * FROM x_fts", "runs V"),
        GuardProbe("match of a virtual table", "SELECT rowid FROM x_fts WHERE x_fts MATCH 'a'", "runs V"),
        GuardProbe("write of a virtual table", "INSERT INTO x_fts VALUES ('a')", "runs V"),
        GuardProbe("command of a virtual table", "INSERT INTO x_fts(x_fts) VALUES ('rebuild')", "runs V"),
        GuardProbe("trigger write of a virtual table", "INSERT INTO x_fed(v) VALUES ('a')", "runs V"),
        GuardProbe("pragma table function", "SELECT * FROM pragma_table_info('nodes')", "runs V"),
        GuardProbe("read of cache_search", "SELECT rowid FROM cache_search WHERE cache_search MATCH 'a'", "runs V"),
        GuardProbe("write of cache_search", "INSERT INTO cache_search VALUES ('a')", "runs V"),
        GuardProbe("read of a shadow table of cache_search", "SELECT * FROM cache_search_data", "reads cache_search_"),
        GuardProbe(
            "write of a shadow table of cache_search",
            "DELETE FROM cache_search_docsize",
            "writes cache_search_",
        ),
        GuardProbe("read of a view", "SELECT * FROM x_view", "reads the view"),
        GuardProbe("trigger read of a view", "INSERT INTO x_viewer(v) VALUES ('a')", "runs the trigger"),
        GuardProbe("read of temp", "SELECT * FROM temp.x_tmp", "reads a table of another database"),
        GuardProbe("write of temp", "INSERT INTO temp.x_tmp(v) VALUES ('a')", "writes a table of another database"),
        GuardProbe(
            "read of the schema of temp",
            "SELECT * FROM temp.sqlite_schema",
            "reads a table of another database",
        ),
        GuardProbe("write of a core table", "UPDATE nodes SET name = 'b' WHERE id = 1", "writes nodes"),
        GuardProbe("delete of all rows of a core table", "DELETE FROM nodes", "writes nodes"),
        GuardProbe("write of sqlite_sequence", "UPDATE sqlite_sequence SET seq = 1000", "writes sqlite_sequence"),
        GuardProbe("trigger write of sqlite_sequence", "INSERT INTO x_log(v) VALUES ('a')", "a trigger writes"),
        GuardProbe("trigger write of a core table", "INSERT INTO x_bad(v) VALUES (1)", "a trigger writes"),
        GuardProbe("foreign key action on a core table", "DELETE FROM x_owner WHERE k = 1", "a trigger writes"),
        GuardProbe("two statements", "SELECT 1; SELECT 2", "more than one statement"),
        GuardProbe("pragma", "PRAGMA user_version", "not a statement"),
        GuardProbe("change of the schema", "CREATE TABLE x_new(a)", "not a statement"),
        GuardProbe("transaction", "BEGIN", "not a statement"),
    )

/** The outcome of the guard's self-test in this process, once run: [failure] is `null` if every probe passed. */
private class GuardSelfTest(val failure: String?) {
    companion object {
        @Volatile
        var outcome: GuardSelfTest? = null
    }
}

/** Why the guard must refuse every statement, from its self-test (run once per process), or `null`. */
private fun guardSelfTest(): String? {
    GuardSelfTest.outcome?.let { return it.failure }
    synchronized(GuardSelfTest) {
        GuardSelfTest.outcome?.let { return it.failure }
        return runGuardSelfTest(null).also { GuardSelfTest.outcome = GuardSelfTest(it) }
    }
}

/**
 * Runs the guard's self-test again, with the probe named [invert] expected the other way if given, and makes the
 * guard use its outcome; returns it (`null`: passed). Call it without [invert] to restore the guard.
 */
internal fun guardSelfTestForTesting(invert: String? = null): String? = synchronized(GuardSelfTest) {
    runGuardSelfTest(invert).also { GuardSelfTest.outcome = GuardSelfTest(it) }
}

/**
 * Classifies each of [GUARD_PROBES] on a new database in memory with [GUARD_PROBE_SCHEMA] and returns why the guard
 * must refuse every statement, naming the first probe it classified otherwise than expected, or `null` if it read
 * them all right. The probe named [invert] is expected the other way.
 */
private fun runGuardSelfTest(invert: String?): String? {
    val conn =
        try {
            openSqlite(null, OpenMode.READ_WRITE)
        } catch (e: Exception) {
            return "the guard of app SQL failed its self-test: no database for its probes (${e.message})"
        }
    return conn.use {
        val version: String
        try {
            version = conn.createStatement().use { st ->
                st.executeQuery("SELECT sqlite_version()").use { rs ->
                    rs.next()
                    rs.getString(1)
                }
            }
            conn.exec("PRAGMA foreign_keys = ON")
            for (statement in GUARD_PROBE_SCHEMA) conn.exec(statement)
        } catch (e: Exception) {
            return@use "the guard of app SQL failed its self-test: its probes could not be set up (${e.message})"
        }
        for (probe in GUARD_PROBES) {
            val refusal =
                try {
                    conn.checkAppStatement(probe.sql)
                    null
                } catch (e: InvalidArgumentException) {
                    e.message.orEmpty().substringAfter("${probe.sql}: ")
                } catch (e: Exception) {
                    return@use "the guard of app SQL failed its self-test on SQLite $version: the probe " +
                        "\"${probe.name}\" (${probe.sql}) failed (${e.message})"
                }
            val expected = probe.refusal
            val passed =
                when {
                    probe.name == invert -> (expected == null) != (refusal == null)
                    expected == null -> refusal == null
                    else -> refusal != null && refusal.startsWith(expected)
                }
            if (!passed) {
                return@use "the guard of app SQL failed its self-test on SQLite $version: the probe " +
                    "\"${probe.name}\" (${probe.sql}) was " + if (refusal == null) "allowed" else "refused ($refusal)"
            }
        }
        null
    }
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
    guardSelfTest()?.let { throw InvalidArgumentException("$sql: $it") }
    return conn.checkAppStatement(sql)
}

/** [checkAppSql] on [this] connection, without the self-test: also how the self-test classifies its probes. */
private fun Connection.checkAppStatement(sql: String): Boolean {
    fun refuse(why: String): Nothing = throw InvalidArgumentException("$sql: $why")
    // SQLite would stop at it and run the text before it alone
    if ('\u0000' in sql) refuse("contains a NUL character")
    val first = firstWord(sql)?.uppercase()
    if (first == null || first !in APP_STATEMENTS) refuse("not a statement that reads or writes rows")
    if (moreThanOneStatement(sql)) refuse("more than one statement")
    // parameters are positional: JDBC would bind a name by its position
    if (namedParameter(sql)) refuse("has a named parameter; only ? and ?NNN are bound")
    val program =
        try {
            explain(sql)
        } catch (e: SQLException) {
            refuse(e.message ?: "does not compile")
        }
    // the tables and indexes of main by root page, each named by its table
    val tables = HashMap<Int, String>()
    prepareStatement("SELECT rootpage, tbl_name FROM main.sqlite_schema WHERE type IN ('table', 'index')").use {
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
private fun Connection.explain(sql: String): List<Step> = prepareStatement("EXPLAIN $sql").use { st ->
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
private fun Connection.checkNoView(sql: String, triggers: Set<String>, refuse: (String) -> Nothing) {
    val views = HashSet<String>()
    for (schema in listOf("main", "temp")) {
        prepareStatement("SELECT name FROM $schema.sqlite_schema WHERE type = 'view'").use {
            it.executeQuery().use { rs -> while (rs.next()) views.add(foldAscii(rs.getString(1))) }
        }
    }
    if (views.isEmpty()) return
    for (token in sqlNames(sql)) {
        if (foldAscii(token.text) !in views) continue
        if (!token.literal) refuse("reads the view ${token.text}")
        // a value, unless it is a name: then the statement does not compile without it
        val other = sql.substring(0, token.start) + "'amqhora guard: no such table'" + sql.substring(token.end)
        val compiles = runCatching { prepareStatement(other).close() }.isSuccess
        if (!compiles) refuse("reads the view ${token.text}")
    }
    for (trigger in triggers) {
        for (schema in listOf("main", "temp")) {
            prepareStatement("SELECT sql FROM $schema.sqlite_schema WHERE type = 'trigger' AND name = ?").use {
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
                // as in SQLite, the comment ends before its line feed, which starts a run of white space
                sql.startsWith("--", i) -> sql.indexOf('\n', i).let { if (it < 0) sql.length else it }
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

/**
 * Whether anything but white space and comments follows the first `;` outside quotes and comments, also a second `;`.
 * White space here is only space, tab, line feed, form feed and carriage return, never a vertical tab.
 */
private fun moreThanOneStatement(sql: String): Boolean {
    var i = 0
    while (i < sql.length) {
        val c = sql[i]
        i =
            when {
                c == '\'' || c == '"' || c == '`' -> sql.indexOf(c, i + 1).let { if (it < 0) sql.length else it + 1 }
                c == '[' -> sql.indexOf(']', i + 1).let { if (it < 0) sql.length else it + 1 }
                c == '-' || c == '/' -> skipSpace(sql, i).let { if (it == i) i + 1 else it }
                c == ';' -> return skipTail(sql, i + 1) < sql.length
                else -> i + 1
            }
    }
    return false
}

/** Where the first character after [from] starts that is neither [TAIL_SPACE] nor part of a comment. */
private fun skipTail(sql: String, from: Int): Int {
    var i = from
    while (i < sql.length) {
        i =
            when {
                sql[i] in TAIL_SPACE -> i + 1
                sql.startsWith("--", i) -> sql.indexOf('\n', i).let { if (it < 0) sql.length else it + 1 }
                sql.startsWith("/*", i) -> sql.indexOf("*/", i + 2).let { if (it < 0) sql.length else it + 2 }
                else -> return i
            }
    }
    return i
}

/** The white space that may follow the statement's `;`. */
private const val TAIL_SPACE = " \t\n\u000c\r"

/**
 * Whether [sql] has a named parameter outside quotes and comments, as SQLite's tokenizer reads one: `:`, `@`, `$` or
 * `#`, then a name, also after `::` (Tcl's `$a::b`, `$::b`); Tcl's `$a(x)` starts with one.
 */
private fun namedParameter(sql: String): Boolean {
    fun idChar(c: Char) = c == '_' || c == '$' || c.code >= 0x80 || c in '0'..'9' || c in 'a'..'z' || c in 'A'..'Z'
    var i = 0
    while (i < sql.length) {
        val c = sql[i]
        i =
            when {
                c == '\'' || c == '"' || c == '`' -> sql.indexOf(c, i + 1).let { if (it < 0) sql.length else it + 1 }
                c == '[' -> sql.indexOf(']', i + 1).let { if (it < 0) sql.length else it + 1 }
                c == '-' || c == '/' -> skipSpace(sql, i).let { if (it == i) i + 1 else it }
                c == ':' || c == '@' || c == '$' || c == '#' -> {
                    var j = i + 1
                    while (j + 1 < sql.length && sql[j] == ':' && sql[j + 1] == ':') j += 2
                    if (j < sql.length && idChar(sql[j])) return true
                    i + 1
                }
                // a word, also with `$` inside it, or a number
                idChar(c) -> {
                    var j = i + 1
                    while (j < sql.length && idChar(sql[j])) j++
                    j
                }
                else -> i + 1
            }
    }
    return false
}
