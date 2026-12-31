package org.amqhora

import java.nio.file.Path
import java.sql.Connection
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertFailsWith

/** Sealed values in the app's own tables, beyond what the conformance tests reach. */
class ValuesTest {
    private val note = listOf("n1".toByteArray())

    /** A container with the password `old` and an app's tables. */
    private fun withTables(test: (Container, Path, Connection) -> Unit) {
        val (c, path) = testContainer()
        c.use {
            c.openAppConnection().use { app ->
                app.createStatement().use { st ->
                    for (sql in listOf(
                        "x_acme_notes (id BLOB PRIMARY KEY, title TEXT, body BLOB) STRICT",
                        """x_acme_log (day TEXT, seq INT, a ANY, "odd ""name?" BLOB, PRIMARY KEY (seq, day)) STRICT""",
                        "x_acme_loose (id INTEGER PRIMARY KEY, body BLOB)",
                        "x_acme_real (id REAL PRIMARY KEY, body BLOB) STRICT",
                        "x_acme_keyless (id INTEGER, body BLOB) STRICT",
                    )) {
                        st.execute("CREATE TABLE $sql")
                    }
                    st.execute("CREATE VIRTUAL TABLE x_acme_find USING fts5(t)")
                }
                c.encryption.addPassword("old")
                test(c, path, app)
            }
        }
    }

    private fun Connection.run(sql: String, vararg args: Any) {
        prepareStatement(sql).use { st ->
            args.forEachIndexed { i, a -> if (a is ByteArray) st.setBytes(i + 1, a) else st.setObject(i + 1, a) }
            st.execute()
        }
    }

    private fun Connection.bytes(sql: String): ByteArray =
        createStatement().use { st -> st.executeQuery(sql).use { it.next() to it.getBytes(1) } }.second

    /** Every implementation must bind a value to the same bytes. */
    @Test
    fun theContextIsTheFormats() {
        val got = valueContext("x_acme_notes", "body", keyParts(listOf(byteArrayOf(7, 8), -2, "é")))
        val want = hex("x_acme_notes.body\u0000".toByteArray()) + "0400000000000000020708" +
            "010000000000000008fffffffffffffffe" + "030000000000000002c3a9"
        assertContentEquals(unhex(want), got)
    }

    @Test
    fun aPlaceThatARekeyCouldNotSearchIsRefused() = withTables { c, _, app ->
        for ((table, column, row) in listOf(
            Triple("x_acme_none", "body", note),
            Triple("x_acme_loose", "body", listOf(1)),
            Triple("x_acme_real", "body", listOf(1)),
            Triple("x_acme_real", "body", listOf(1.5)),
            Triple("x_acme_keyless", "body", listOf(1)),
            Triple("x_acme_find", "t", listOf(1)),
            Triple("x_acme_notes", "title", note),
            Triple("x_acme_notes", "id", note),
            Triple("x_acme_notes", "gone", note),
            Triple("x_acme_notes", "body", listOf(1)),
            Triple("x_acme_notes", "body", emptyList()),
            Triple("x_acme_log", "a", listOf("mon", 1)),
            Triple("x_acme_log", "a", listOf(1, "\uD800")),
        )) {
            assertFailsWith<InvalidArgumentException>("$table.$column $row") {
                c.encryption.sealValue(table, column, row, ByteArray(1))
            }
        }
        // a table the app has just created is usable at once
        app.run("CREATE TABLE x_acme_late (id INTEGER PRIMARY KEY, body BLOB) STRICT")
        c.encryption.sealValue("x_acme_late", "body", listOf(1), ByteArray(1))
    }

    /** Another program, which knows nothing of the tables, replaces the data key. */
    @Test
    fun aRekeySealsTheValuesAgain() = withTables { c, path, app ->
        val e = c.encryption
        val before = e.sealValue("x_acme_notes", "body", note, "one".toByteArray())
        app.run("INSERT INTO x_acme_notes VALUES (?, 't', ?)", note[0], before)
        val odd = listOf(-5L, "\uFEFFa\u0000b")
        app.run(
            "INSERT INTO x_acme_log VALUES (CAST(? AS TEXT), -5, ?, ?)",
            (odd[1] as String).toByteArray(),
            e.sealValue("x_acme_log", "a", odd, ByteArray(0)),
            e.sealValue("x_acme_log", "odd \"name?", odd, "odd".toByteArray()),
        )
        openCheap(path).use { other ->
            other.encryption.unlock("old")
            other.encryption.rekeyWithPassword("new")
        }
        assertCode(Code.LOCKED) { e.openValue("x_acme_notes", "body", note, before) }
        e.unlock("new")
        assertCode(Code.CORRUPT) { e.openValue("x_acme_notes", "body", note, before) }
        val after = app.bytes("SELECT body FROM x_acme_notes")
        assertContentEquals("one".toByteArray(), e.openValue("x_acme_notes", "body", note, after))
        val a = app.bytes("SELECT a FROM x_acme_log")
        assertContentEquals(ByteArray(0), e.openValue("x_acme_log", "a", odd, a))
        val named = app.bytes("SELECT \"odd \"\"name?\" FROM x_acme_log")
        assertContentEquals("odd".toByteArray(), e.openValue("x_acme_log", "odd \"name?", odd, named))
    }

    @Test
    fun aRekeyChangesNothingIfAValueDoesNotOpen() = withTables { c, _, app ->
        val e = c.encryption
        val sealed = e.sealValue("x_acme_notes", "body", note, "one".toByteArray())
        app.run("INSERT INTO x_acme_notes VALUES (?, 't', ?)", note[0], sealed)
        app.run("INSERT INTO x_acme_notes VALUES (?, 't', ?)", "n2".toByteArray(), sealed)
        assertCode(Code.CORRUPT) { e.rekeyWithPassword("new") }
        assertContentEquals(sealed, app.bytes("SELECT body FROM x_acme_notes WHERE id = x'6e31'"))
        e.lock()
        e.unlock("old")
        assertContentEquals("one".toByteArray(), e.openValue("x_acme_notes", "body", note, sealed))
    }

    /** Sealing inside the app's write transaction keeps a rekey out until the value is stored. */
    @Test
    fun aRekeyWaitsForAValueThatIsBeingStored() = withTables { c, path, app ->
        app.run("BEGIN IMMEDIATE")
        val sealed = c.encryption.sealValue("x_acme_notes", "body", note, "one".toByteArray())
        openCheap(path).use { other ->
            other.encryption.unlock("old")
            val rekey = CompletableFuture.runAsync { other.encryption.rekeyWithPassword("new") }
            assertFailsWith<TimeoutException> { rekey.get(200, TimeUnit.MILLISECONDS) }
            app.run("INSERT INTO x_acme_notes VALUES (?, 't', ?)", note[0], sealed)
            app.run("COMMIT")
            rekey.get(30, TimeUnit.SECONDS)
        }
        c.encryption.unlock("new")
        val after = app.bytes("SELECT body FROM x_acme_notes")
        assertContentEquals("one".toByteArray(), c.encryption.openValue("x_acme_notes", "body", note, after))
    }
}
