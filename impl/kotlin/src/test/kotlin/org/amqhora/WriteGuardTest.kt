package org.amqhora

import java.io.ByteArrayInputStream
import java.sql.SQLException
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertSame
import kotlin.test.assertTrue

/**
 * The guard of the app's SQL in a write's transaction ([WriteTx.execute]): the same line in all four libraries. A
 * statement may read any ordinary table but `cache_search` and its shadow tables, write only `x_…` and `cache_…`
 * tables other than those, use no virtual table, no recursive CTE, no `PRAGMA`, `ATTACH`, schema or transaction
 * statement, and be one statement.
 */
class WriteGuardTest {
    /** The statements the guard lets through, with their parameters, in the order they run. */
    private val allowed: List<Pair<String, List<Any?>>> =
        listOf(
            "INSERT INTO x_t(v) VALUES (?)" to listOf("a"),
            "UPDATE x_t SET v=? WHERE v=?" to listOf("b", "a"),
            "DELETE FROM x_t WHERE v=?" to listOf("b"),
            "INSERT INTO x_t(v) SELECT name FROM nodes WHERE name IS NOT NULL LIMIT 1" to listOf(),
            "SELECT count(*) FROM versions" to listOf(),
            "WITH a(n) AS (SELECT 'w') INSERT INTO x_t(v) SELECT n FROM a" to listOf(),
            "INSERT INTO x_t(v) VALUES ('r') RETURNING k" to listOf(),
        )

    /** The statements the guard refuses before they run. */
    private val refused: List<String> =
        listOf(
            "DELETE FROM nodes",
            "WITH a(n) AS (SELECT 1) DELETE FROM nodes",
            "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) INSERT INTO x_t(v) SELECT n FROM c",
            "SELECT * FROM cache_search_data",
            "DELETE FROM cache_search_docsize",
            "SELECT rowid FROM cache_search WHERE cache_search MATCH 'a'",
            "INSERT INTO x_f(x_f) VALUES ('rebuild')",
            "INSERT INTO x_f VALUES ('a')",
            "SELECT * FROM x_f",
            "SELECT * FROM pragma_table_info('nodes')",
            "PRAGMA user_version",
            "INSERT INTO x_t(v) VALUES ('a'); INSERT INTO x_t(v) VALUES ('b')",
            "ATTACH ':memory:' AS m",
            "BEGIN",
            "SAVEPOINT s",
            "CREATE TABLE x_new(a)",
            "EXPLAIN SELECT 1",
            "explain query plan SELECT * FROM x_t",
            " /* first */ -- line\n Explain SELECT 1",
            "VACUUM",
            "vacuum main",
            // SQLite's white space: a run that starts with a space may go on with a vertical tab
            " \u000bEXPLAIN SELECT 1",
            " \u000bVACUUM",
        )

    /** A container with `x_t`, the FTS5 table `x_f` and `cache_search`, and a file to write; [body] gets them. */
    private fun withTables(body: (Container, Id, java.sql.Connection) -> Unit) {
        val (c, _) = testContainer(tempPath("guard.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, "alpha".toByteArray(), VersionOptions(mediaType = "text/plain"))
            c.openAppConnection().use { app ->
                app.createStatement().use {
                    it.execute("CREATE TABLE x_t(k INTEGER PRIMARY KEY, v TEXT UNIQUE)")
                    it.execute("CREATE VIRTUAL TABLE x_f USING fts5(a)")
                }
                c.search.query("alpha")
                assertTrue(
                    c.locked { s ->
                        s.flag("SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE name = 'cache_search')")
                    },
                )
                body(c, f, app)
            }
        }
    }

    private fun java.sql.Connection.values(): List<String> = createStatement().use { st ->
        st.executeQuery("SELECT v FROM x_t ORDER BY k").use { rs ->
            buildList { while (rs.next()) add(rs.getString(1)) }
        }
    }

    private fun Container.writeWith(f: Id, then: (WriteTx) -> Unit): Id =
        write(f, ByteArrayInputStream("x".toByteArray()), VersionOptions(mediaType = "text/plain") { tx -> then(tx) })

    @Test
    fun theGuardLine() {
        withTables { c, f, app ->
            val name =
                app.createStatement().use { st ->
                    st.executeQuery("SELECT name FROM nodes WHERE name IS NOT NULL LIMIT 1").use {
                        it.next()
                        it.getString(1)
                    }
                }
            for ((sql, params) in allowed) {
                val v = c.writeWith(f) { tx -> tx.execute(sql, *params.toTypedArray()) }
                assertEquals(v, c.node(f).head, sql)
            }
            assertEquals(listOf(name, "w", "r"), app.values())
            for (sql in refused) {
                val head = c.node(f).head
                assertFailsWith<InvalidArgumentException>(sql) { c.writeWith(f) { tx -> tx.execute(sql) } }
                assertEquals(head, c.node(f).head, "$sql: the whole write changes nothing")
                // a refusal fails the write also if the callback catches it
                val e =
                    assertFailsWith<InvalidArgumentException>("$sql, caught") {
                        c.writeWith(f) { tx ->
                            tx.execute("INSERT INTO x_t(v) VALUES ('caught')")
                            assertFailsWith<InvalidArgumentException> { tx.execute(sql) }
                            // a later refusal does not replace the first
                            assertFailsWith<InvalidArgumentException> { tx.execute("PRAGMA later") }
                        }
                    }
                assertTrue(sql in e.message.orEmpty(), "${e.message}")
                assertEquals(head, c.node(f).head, "$sql, caught: the whole write changes nothing")
            }
            assertEquals(listOf(name, "w", "r"), app.values(), "nothing inserted")
        }
    }

    @Test
    fun recursionWithoutTheKeyword() {
        withTables { c, f, app ->
            for (sql in listOf(
                "WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) INSERT INTO x_t(v) SELECT n FROM c",
                "INSERT INTO x_t(v) WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c ORDER BY 1 LIMIT 3) SELECT n FROM c",
                "SELECT (WITH /* recursive */ c(n) AS (SELECT 1 UNION SELECT n+1 FROM c WHERE n<3) SELECT max(n) FROM c)",
            )) {
                val e = assertFailsWith<InvalidArgumentException>(sql) { c.writeWith(f) { tx -> tx.execute(sql) } }
                assertTrue("recursive" in e.message.orEmpty(), e.message)
            }
            // sorting, window functions and subqueries are no recursion
            c.writeWith(f) { tx ->
                tx.execute(
                    "INSERT INTO x_t(v) SELECT name FROM nodes WHERE name IS NOT NULL ORDER BY name DESC LIMIT 1",
                )
                tx.execute("SELECT v, row_number() OVER (ORDER BY v) FROM x_t ORDER BY 2 DESC")
                tx.execute("SELECT sum(k) OVER (ORDER BY k ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) FROM x_t")
            }
            assertEquals(listOf("a"), app.values())
        }
    }

    @Test
    fun triggerSubprogramsAreChecked() {
        withTables { c, f, app ->
            app.createStatement().use {
                it.execute("CREATE TABLE x_u(v TEXT)")
                it.execute("CREATE TRIGGER x_t_fts AFTER INSERT ON x_t BEGIN INSERT INTO x_f VALUES (new.v); END")
                it.execute("CREATE TRIGGER x_u_nodes AFTER INSERT ON x_u BEGIN DELETE FROM nodes WHERE 0; END")
            }
            val head = c.node(f).head
            for (sql in listOf("INSERT INTO x_t(v) VALUES ('t')", "INSERT INTO x_u VALUES ('u')")) {
                assertFailsWith<InvalidArgumentException>(sql) { c.writeWith(f) { tx -> tx.execute(sql) } }
            }
            assertEquals(head, c.node(f).head)
            app.createStatement().use {
                it.execute("DROP TRIGGER x_t_fts")
                it.execute("DROP TRIGGER x_u_nodes")
                // a trigger that writes only app tables is fine
                it.execute("CREATE TRIGGER x_t_copy AFTER INSERT ON x_t BEGIN INSERT INTO x_u VALUES (new.v); END")
            }
            c.writeWith(f) { tx -> tx.execute("INSERT INTO x_t(v) VALUES ('t')") }
            assertEquals(listOf("t"), app.values())
        }
    }

    @Test
    fun aCallbackMayNotCallTheContainer() {
        withTables { c, f, app ->
            val head = c.node(f).head
            assertFailsWith<InvalidArgumentException> {
                c.writeWith(f) { tx ->
                    tx.execute("INSERT INTO x_t(v) VALUES ('in')")
                    c.createFolder(Id.ROOT, "inside")
                }
            }
            assertEquals(head, c.node(f).head)
            assertEquals(emptyList(), app.values())
            assertEquals(listOf("a"), c.children(Id.ROOT).map { it.name })
            // a callback that catches the error does not save its write: the call fails it
            var caught: Throwable? = null
            val e =
                assertFailsWith<InvalidArgumentException> {
                    c.writeWith(f) { tx ->
                        tx.execute("INSERT INTO x_t(v) VALUES ('in')")
                        caught = runCatching { c.node(f) }.exceptionOrNull()
                    }
                }
            assertTrue(caught is InvalidArgumentException, "$caught")
            assertEquals(caught, e)
            assertEquals(head, c.node(f).head)
            assertEquals(emptyList(), app.values())
            // and the container works on
            c.writeWith(f) { tx -> tx.execute("INSERT INTO x_t(v) VALUES ('after')") }
            assertEquals(listOf("after"), app.values())
        }
    }

    /**
     * Views, the `temp` database and `sqlite_sequence` (other than SQLite's own count of an app table's AUTOINCREMENT
     * key) are refused, as Go's and Rust's authorizer refuses them; so is SQL after the statement that SQLite does not
     * take as white space.
     */
    @Test
    fun viewsTempSqliteSequenceAndWhiteSpace() {
        withTables { c, f, app ->
            app.createStatement().use {
                it.execute("CREATE TABLE x_a (k INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)")
                it.execute("CREATE TABLE x_b (k INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)")
            }
            val allowed =
                listOf(
                    "INSERT INTO x_a(v) VALUES ('a')",
                    "SELECT seq FROM sqlite_sequence",
                    // a value with a view's name is no view
                    "INSERT INTO x_t(v) VALUES ('trash')",
                    "SELECT k FROM x_t WHERE v = 'live_nodes' OR v = 'it''s trash'",
                    // SQLite's white space: a run of space, tab, line feed, form feed or return, then also vertical tabs
                    "SELECT 1; \t\r\n\u000c",
                    " \u000bSELECT 1",
                )
            for (sql in allowed) c.writeWith(f) { tx -> tx.execute(sql) }
            val refused =
                listOf(
                    "SELECT * FROM trash",
                    "SELECT * FROM 'trash'",
                    "SELECT * FROM main.\"Trash\"",
                    "SELECT count(*) FROM [live_nodes]",
                    "SELECT * FROM x_t JOIN 'Live_Nodes'",
                    "INSERT INTO x_t(v) SELECT name FROM live_nodes",
                    "SELECT * FROM temp.sqlite_schema",
                    "SELECT * FROM temp.sqlite_master",
                    "UPDATE sqlite_sequence SET seq = 100",
                    "DELETE FROM sqlite_sequence",
                    "INSERT INTO sqlite_sequence VALUES ('x_b', 7)",
                    "SELECT 1;\u00a0",
                    "SELECT 1;\u000b",
                    // after the statement's `;`, a vertical tab is never white space
                    "SELECT 1;  \u000b",
                    "\u000bSELECT 1",
                    "\u00a0SELECT 1",
                )
            for (sql in refused) {
                for (ignore in listOf(false, true)) {
                    assertFailsWith<InvalidArgumentException>("$sql (caught: $ignore)") {
                        c.writeWith(f) { tx -> if (ignore) runCatching { tx.execute(sql) } else tx.execute(sql) }
                    }
                }
            }
            // a trigger that writes sqlite_sequence itself, or reads a view; one that inserts into an app table with
            // an AUTOINCREMENT key is fine
            val triggers =
                listOf(
                    "CREATE TRIGGER x_a_seq AFTER INSERT ON x_a BEGIN UPDATE sqlite_sequence SET seq = 1000; END" to
                        false,
                    "CREATE TRIGGER x_a_view AFTER INSERT ON x_a BEGIN INSERT INTO x_b(v) SELECT 1 FROM trash; END" to
                        false,
                    "CREATE TRIGGER x_a_copy AFTER INSERT ON x_a BEGIN INSERT INTO x_b(v) VALUES (new.v); END" to true,
                )
            for ((trigger, fine) in triggers) {
                app.createStatement().use { it.execute(trigger) }
                val run = runCatching { c.writeWith(f) { tx -> tx.execute("INSERT INTO x_a(v) VALUES ('t')") } }
                assertEquals(fine, run.isSuccess, "$trigger: $run")
                if (!fine) assertIs<InvalidArgumentException>(run.exceptionOrNull())
                app.createStatement().use { it.execute("DROP TRIGGER ${trigger.split(' ')[2]}") }
            }
            val seq =
                app.createStatement().use { st ->
                    st.executeQuery("SELECT name, seq FROM sqlite_sequence ORDER BY name").use { rs ->
                        buildList { while (rs.next()) add(rs.getString(1) to rs.getLong(2)) }
                    }
                }
            assertEquals(listOf("x_a" to 2L, "x_b" to 1L), seq)
        }
    }

    /**
     * Exactly one statement: no NUL character, no empty statement before it, nothing after its `;` but white space
     * and comments, and as many parameters as it takes. Each is a refusal, which fails the write also when the
     * callback catches it, and nothing after the statement is compiled (a `PRAGMA` would act then).
     */
    @Test
    fun oneStatementWithItsParameters() {
        withTables { c, f, app ->
            val userVersion = {
                app.createStatement().use { st ->
                    st.executeQuery("PRAGMA user_version").use { it.getInt(1) }
                }
            }
            val before = userVersion()
            val allowed =
                listOf(
                    "INSERT INTO x_t(v) VALUES ('a'); -- done" to listOf<Any?>(),
                    "INSERT INTO x_t(v) VALUES (?) ; /* done */ \n" to listOf<Any?>("b"),
                    "INSERT INTO x_t(v) VALUES (?1), (?1 || 'x')" to listOf<Any?>("c"),
                    // what looks like a named parameter in a quote, a name or a comment is none
                    "INSERT INTO x_t(v) VALUES (':a @b \$c #d') -- :e" to listOf<Any?>(),
                    "INSERT INTO x_t(v) SELECT \"x:y\" || [\$z] || ?2 FROM (SELECT ?1 AS \"x:y\", 'q' AS [\$z])" to
                        listOf<Any?>("p", "s"),
                    "SELECT 1 AS a\$b /* @c */" to listOf<Any?>(),
                    // ?NNN with leading zeros is parameter NNN, as SQLite reads it
                    "INSERT INTO x_t(v) VALUES (?01)" to listOf<Any?>("l"),
                    "INSERT INTO x_t(v) VALUES (?002 || ?1 || ?02)" to listOf<Any?>("m", "n"),
                    // a double-quoted string, as SQLite's default build reads it
                    "INSERT INTO x_t(v) VALUES (\"o\")" to listOf<Any?>(),
                )
            for ((sql, params) in allowed) c.writeWith(f) { tx -> tx.execute(sql, *params.toTypedArray()) }
            val refused =
                listOf(
                    "INSERT INTO x_t(v) VALUES ('nul')\u0000; PRAGMA user_version = 7" to listOf<Any?>(),
                    "INSERT INTO x_t(v) VALUES ('nul')\u0000" to listOf<Any?>(),
                    "INSERT INTO x_t(v) VALUES ('nul'); --\u0000" to listOf<Any?>(),
                    ";INSERT INTO x_t(v) VALUES ('empty')" to listOf<Any?>(),
                    "  ; SELECT 1" to listOf<Any?>(),
                    "INSERT INTO x_t(v) VALUES ('two');;" to listOf<Any?>(),
                    "INSERT INTO x_t(v) VALUES ('two'); ;" to listOf<Any?>(),
                    "INSERT INTO x_t(v) VALUES ('tail'); PRAGMA user_version = 7" to listOf<Any?>(),
                    "INSERT INTO x_t(v) VALUES ('tail'); x" to listOf<Any?>(),
                    "INSERT INTO x_t(v) VALUES (?)" to listOf<Any?>(),
                    "INSERT INTO x_t(v) VALUES (?), (?)" to listOf<Any?>("few"),
                    "INSERT INTO x_t(v) VALUES (?)" to listOf<Any?>("many", "more"),
                    "INSERT INTO x_t(v) VALUES ('none')" to listOf<Any?>("many"),
                    // parameters are positional only: JDBC would bind a name by its position
                    "INSERT INTO x_t(v) VALUES (:a)" to listOf<Any?>("named"),
                    "INSERT INTO x_t(v) VALUES (@a)" to listOf<Any?>("named"),
                    "INSERT INTO x_t(v) VALUES (\$a)" to listOf<Any?>("named"),
                    "INSERT INTO x_t(v) VALUES (#a)" to listOf<Any?>("named"),
                    "INSERT INTO x_t(v) VALUES (\$a(x))" to listOf<Any?>("named"),
                    "INSERT INTO x_t(v) VALUES (\$a::b)" to listOf<Any?>("named"),
                    "INSERT INTO x_t(v) VALUES (\$::b)" to listOf<Any?>("named"),
                    "INSERT INTO x_t(v) VALUES (?1), (:a)" to listOf<Any?>("named", "too"),
                    // a value that does not bind
                    "INSERT INTO x_t(v) VALUES (?)" to listOf<Any?>(Any()),
                    "INSERT INTO x_t(v) VALUES (?)" to listOf<Any?>("\ud800"),
                )
            for ((sql, params) in refused) {
                for (caught in listOf(false, true)) {
                    val head = c.node(f).head
                    val e =
                        assertFailsWith<InvalidArgumentException>("$sql $params (caught: $caught)") {
                            c.writeWith(f) { tx ->
                                if (caught) {
                                    assertFailsWith<InvalidArgumentException> {
                                        tx.execute(sql, *params.toTypedArray())
                                    }
                                } else {
                                    tx.execute(sql, *params.toTypedArray())
                                }
                            }
                        }
                    assertTrue(sql in e.message.orEmpty(), "${e.message}")
                    assertEquals(head, c.node(f).head, "$sql $params: the whole write changes nothing")
                }
            }
            assertEquals(
                listOf("a", "b", "c", "cx", ":a @b \$c #d", "pqs", "l", "nmn", "o"),
                app.values(),
                "nothing of a refused statement ran",
            )
            assertEquals(before, userVersion(), "no tail was compiled")
        }
    }

    /**
     * After SQLite rolled back the whole transaction on its own (`OR ROLLBACK`, `RAISE(ROLLBACK)` in a trigger), the
     * rollback hook tells, and every later statement is refused: it would commit outside the write. The write fails
     * with the statement's error, also if the callback went on.
     */
    @Test
    fun statementsAfterSqliteRolledBackAreRefused() {
        withTables { c, f, app ->
            app.createStatement().use {
                it.execute("CREATE TABLE x_r (v TEXT)")
                it.execute("INSERT INTO x_t(v) VALUES ('taken')")
                // a trigger only an app's own connection could add; open refuses it (R9)
                it.execute("CREATE TRIGGER x_r_rollback BEFORE INSERT ON x_r BEGIN SELECT RAISE(ROLLBACK, 'no'); END")
            }
            val versions = c.versions(f).size
            for (rollback in listOf(
                "INSERT OR ROLLBACK INTO x_t(v) VALUES ('taken')",
                "INSERT INTO x_r VALUES ('a')",
            )) {
                for (goOn in listOf(false, true)) {
                    var first: Throwable? = null
                    var keep: Throwable? = null
                    var later: Throwable? = null
                    val write =
                        runCatching {
                            c.writeWith(f) { tx ->
                                first = runCatching { tx.execute(rollback) }.exceptionOrNull()
                                if (goOn) {
                                    keep = runCatching { tx.setKeepCopies(f, 5) }.exceptionOrNull()
                                    later =
                                        runCatching { tx.execute("INSERT INTO x_t(v) VALUES ('after')") }
                                            .exceptionOrNull()
                                }
                            }
                        }.exceptionOrNull()
                    assertIs<DatabaseException>(first, rollback)
                    if (goOn) {
                        assertIs<InvalidArgumentException>(keep, rollback)
                        assertIs<InvalidArgumentException>(later, rollback)
                    }
                    // the first error, not a later refusal
                    assertEquals(first, write, rollback)
                    assertEquals(listOf("taken"), app.values(), rollback)
                    assertEquals(versions, c.versions(f).size, rollback)
                    assertEquals(DEFAULT_KEEP_COPIES, c.node(f).keepCopies, rollback)
                }
            }
            c.write(f, "after".toByteArray(), VersionOptions(mediaType = "text/plain"))
        }
    }

    /**
     * The guard reads SQLite's compiled programs, whose opcodes are SQLite internals; before its first statement it
     * checks with probe statements that it reads this SQLite's programs right.
     */
    @Test
    fun theGuardsProbesPassOnTheSqliteOfThisBuild() {
        assertTrue(GUARD_PROBES.isNotEmpty())
        assertEquals(null, guardSelfTestForTesting())
    }

    @Test
    fun aProbeTheGuardMisreadsRefusesEveryStatement() {
        try {
            for (probe in GUARD_PROBES) {
                val failure = guardSelfTestForTesting(invert = probe.name).orEmpty()
                assertTrue(probe.name in failure && "self-test" in failure, "${probe.name}: $failure")
            }
            val probe = GUARD_PROBES.last().name
            assertTrue(guardSelfTestForTesting(invert = probe) != null)
            withTables { c, f, app ->
                val head = c.node(f).head
                val e =
                    assertFailsWith<InvalidArgumentException> {
                        c.writeWith(f) { tx -> tx.execute("INSERT INTO x_t(v) VALUES ('new')") }
                    }
                assertTrue(probe in e.message.orEmpty(), e.message)
                assertEquals(head, c.node(f).head, "the write changes nothing")
                assertEquals(emptyList(), app.values())
                assertEquals(null, guardSelfTestForTesting())
                c.writeWith(f) { tx -> tx.execute("INSERT INTO x_t(v) VALUES ('new')") }
                assertEquals(listOf("new"), app.values())
            }
        } finally {
            guardSelfTestForTesting()
        }
    }

    /** The four ways a write runs a callback: [Container.write] and [Container.createFile], with bytes or a stream. */
    private fun Container.eachWay(f: Id): List<Pair<String, ((WriteTx) -> Unit) -> Id>> {
        fun bytes() = "x".toByteArray()

        fun stream() = ByteArrayInputStream(bytes())
        return listOf(
            "write, bytes" to { cb -> write(f, bytes(), VersionOptions(mediaType = "text/plain", transaction = cb)) },
            "write, stream" to { cb -> write(f, stream(), VersionOptions(mediaType = "text/plain", transaction = cb)) },
            "createFile, bytes" to { cb ->
                createFile(
                    Id.ROOT,
                    "new",
                    FileOptions(content = Content.of(bytes()), version = VersionOptions(transaction = cb)),
                )
            },
            "createFile, stream" to { cb ->
                createFile(
                    Id.ROOT,
                    "new",
                    FileOptions(content = Content.of(stream()), version = VersionOptions(transaction = cb)),
                )
            },
        )
    }

    /**
     * A statement that fails in SQLite fails the whole write, also if the callback catches the error and returns: the
     * write fails with that error, and every later statement of the callback is refused without running.
     */
    @Test
    fun aCaughtErrorOfSqliteFailsTheWrite() {
        withTables { c, f, app ->
            app.createStatement().use { it.execute("INSERT INTO x_t(v) VALUES ('taken')") }
            for ((way, run) in c.eachWay(f)) {
                val before = c.maintenance.dump()
                var first: Throwable? = null
                var later: Throwable? = null
                var keep: Throwable? = null
                val e =
                    assertFailsWith<DatabaseException>(way) {
                        run { tx ->
                            tx.execute("INSERT INTO x_t(v) VALUES ('mine')")
                            first = runCatching { tx.execute("INSERT INTO x_t(v) VALUES ('taken')") }.exceptionOrNull()
                            later = runCatching { tx.execute("INSERT INTO x_t(v) VALUES ('later')") }.exceptionOrNull()
                            keep = runCatching { tx.setKeepCopies(tx.file, 5) }.exceptionOrNull()
                        }
                    }
                assertIs<DatabaseException>(first, way)
                assertTrue(e.cause is SQLException, way)
                assertSame(first, e, "$way: the write fails with the first error")
                assertIs<InvalidArgumentException>(later, way)
                assertIs<InvalidArgumentException>(keep, way)
                assertEquals(before, c.maintenance.dump(), "$way: the write changes nothing")
                assertEquals(listOf("taken"), app.values(), way)
            }
        }
    }

    /** Also an exception the callback throws after a failed statement gives way to the statement's error. */
    @Test
    fun theFirstFailedStatementWinsOverWhatTheCallbackThrows() {
        withTables { c, f, app ->
            app.createStatement().use { it.execute("INSERT INTO x_t(v) VALUES ('taken')") }
            for ((way, run) in c.eachWay(f)) {
                val before = c.maintenance.dump()
                var first: Throwable? = null
                val e =
                    assertFailsWith<DatabaseException>(way) {
                        run { tx ->
                            first = runCatching { tx.execute("INSERT INTO x_t(v) VALUES ('taken')") }.exceptionOrNull()
                            throw IllegalStateException("the callback's own")
                        }
                    }
                assertSame(first, e, way)
                assertEquals(before, c.maintenance.dump(), way)
            }
        }
    }

    /** A statement on a table that does not exist fails the write, also if the callback catches its error. */
    @Test
    fun aCaughtReadOfAMissingTableFailsTheWrite() {
        withTables { c, f, app ->
            for ((way, run) in c.eachWay(f)) {
                val before = c.maintenance.dump()
                var first: Throwable? = null
                val e =
                    assertFailsWith<AmqhoraException>(way) {
                        run { tx ->
                            tx.execute("INSERT INTO x_t(v) VALUES ('mine')")
                            first = runCatching { tx.execute("SELECT * FROM x_missing") }.exceptionOrNull()
                        }
                    }
                assertSame(first, e, way)
                assertTrue("x_missing" in e.message.orEmpty(), "$way: ${e.message}")
                assertEquals(before, c.maintenance.dump(), way)
                assertEquals(emptyList(), app.values(), way)
            }
        }
    }

    /**
     * A failed check of [WriteTx.setKeepCopies] fails the whole write as a failed statement does, also if the callback
     * catches it; later calls are refused.
     */
    @Test
    fun aCaughtCheckOfSetKeepCopiesFailsTheWrite() {
        withTables { c, f, app ->
            val missing = Id.of(ByteArray(16) { 9 })
            for ((way, run) in c.eachWay(f)) {
                val before = c.maintenance.dump()
                var first: Throwable? = null
                var later: Throwable? = null
                val e =
                    assertFailsWith<FormatException>(way) {
                        run { tx ->
                            tx.execute("INSERT INTO x_t(v) VALUES ('mine')")
                            first = runCatching { tx.setKeepCopies(missing, 5) }.exceptionOrNull()
                            later = runCatching { tx.setKeepCopies(tx.file, 5) }.exceptionOrNull()
                        }
                    }
                assertEquals(Code.NOT_FOUND, e.formatCode, way)
                assertSame(first, e, way)
                assertIs<InvalidArgumentException>(later, way)
                assertEquals(before, c.maintenance.dump(), way)
                assertEquals(emptyList(), app.values(), way)
            }
            // a negative count too
            val e =
                assertFailsWith<InvalidArgumentException> {
                    c.write(
                        f,
                        "x".toByteArray(),
                        VersionOptions { tx -> runCatching { tx.setKeepCopies(f, -1) } },
                    )
                }
            assertTrue("negative" in e.message.orEmpty(), e.message)
        }
    }

    /** A conflict the app expects is written not to fail: `ON CONFLICT DO NOTHING` commits with the version. */
    @Test
    fun onConflictDoNothingCommits() {
        withTables { c, f, app ->
            app.createStatement().use { it.execute("INSERT INTO x_t(v) VALUES ('taken')") }
            for ((way, run) in c.eachWay(f)) {
                var changed = -1
                val v =
                    run { tx ->
                        changed = tx.execute("INSERT INTO x_t(v) VALUES ('taken') ON CONFLICT DO NOTHING")
                        tx.execute("INSERT INTO x_t(v) VALUES (?)", way)
                    }
                assertEquals(0, changed, way)
                if (way.startsWith("write")) {
                    assertEquals(v, c.node(f).head, way)
                } else {
                    assertTrue(c.node(v).head != null, way)
                    c.rename(v, way)
                }
            }
            assertEquals(
                listOf("taken", "write, bytes", "write, stream", "createFile, bytes", "createFile, stream"),
                app.values(),
            )
        }
    }

    /** SQLite's own error of a statement that runs, e.g. a broken constraint, is no refusal. */
    @Test
    fun anErrorOfSqliteIsNoRefusal() {
        withTables { c, f, _ ->
            c.writeWith(f) { tx -> tx.execute("INSERT INTO x_t(v) VALUES ('same')") }
            val head = c.node(f).head
            val e = assertFailsWith<DatabaseException> {
                c.writeWith(f) { tx -> tx.execute("INSERT INTO x_t(v) VALUES ('same')") }
            }
            assertTrue(e.cause is SQLException)
            assertEquals(head, c.node(f).head)
        }
    }
}
