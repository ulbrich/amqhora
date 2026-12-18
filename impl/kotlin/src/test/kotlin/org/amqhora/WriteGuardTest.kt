package org.amqhora

import java.io.ByteArrayInputStream
import java.sql.SQLException
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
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
        )

    /** A container with `x_t`, the FTS5 table `x_f` and `cache_search`, and a file to write; [body] gets them. */
    private fun withTables(body: (Container, Id, java.sql.Connection) -> Unit) {
        val (c, _) = testContainer(tempPath("guard.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, "alpha".toByteArray(), "text/plain")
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
        writeFromWith(f, ByteArrayInputStream("x".toByteArray()), "text/plain") { tx, _ -> then(tx) }.first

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
                    "SELECT 1;  \u000b",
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
     * After SQLite rolled back the whole transaction on its own (`OR ROLLBACK`, `RAISE(ROLLBACK)` in a trigger), the
     * rollback hook tells, and every later statement is refused: it would commit outside the write. The write fails
     * with the statement's error, or with the refusal if the callback went on.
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
                                    keep = runCatching { tx.setKeepCopies(f, 3) }.exceptionOrNull()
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
                        assertEquals(keep, write, rollback)
                    } else {
                        assertEquals(first, write, rollback)
                    }
                    assertEquals(listOf("taken"), app.values(), rollback)
                    assertEquals(versions, c.versions(f).size, rollback)
                    assertEquals(0L, c.node(f).keepCopies, rollback)
                }
            }
            c.write(f, "after".toByteArray(), "text/plain")
        }
    }

    /**
     * The tests here ran on the SQLite of this build, which must be of the series the guard names as verified. An
     * upgrade of sqlite-jdbc to another series fails here until someone has run the guard's tests on it, checked the
     * opcodes it reads against SQLite's release notes, and changed [GUARD_SQLITE_SERIES].
     */
    @Test
    fun theSqliteOfThisBuildIsTheVerifiedSeries() {
        withTables { c, _, _ ->
            val version =
                c.locked { s ->
                    s.conn.createStatement().use { st ->
                        st.executeQuery("SELECT sqlite_version()").use { rs ->
                            rs.next()
                            rs.getString(1)
                        }
                    }
                }
            assertTrue(version.startsWith("$GUARD_SQLITE_SERIES."), "SQLite $version, verified $GUARD_SQLITE_SERIES")
            assertEquals(null, guardSqliteRefusal(version))
        }
    }

    @Test
    fun anotherSqliteSeriesIsRefused() {
        assertEquals(null, guardSqliteRefusal("$GUARD_SQLITE_SERIES.9"))
        assertEquals(null, guardSqliteRefusal(GUARD_SQLITE_SERIES))
        for (other in listOf("3.49.2", "3.51.0", "3.5.0", "${GUARD_SQLITE_SERIES}0.1", "4.0.0")) {
            assertTrue(guardSqliteRefusal(other) != null, other)
        }
        withTables { c, f, app ->
            val head = c.node(f).head
            c.locked { s -> s.sqliteVersion = "3.99.0" }
            val e =
                assertFailsWith<InvalidArgumentException> {
                    c.writeWith(f) { tx -> tx.execute("INSERT INTO x_t(v) VALUES ('new')") }
                }
            assertTrue("3.99.0" in e.message.orEmpty() && GUARD_SQLITE_SERIES in e.message.orEmpty(), e.message)
            assertEquals(head, c.node(f).head, "the write changes nothing")
            assertEquals(emptyList(), app.values())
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
