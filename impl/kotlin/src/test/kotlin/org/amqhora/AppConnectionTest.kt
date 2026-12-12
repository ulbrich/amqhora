package org.amqhora

import java.nio.file.Files
import java.nio.file.Path
import java.sql.Connection
import java.sql.DriverManager
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse

/** The app's own connection on a container's file, and leaving WAL on close (rule R6). */
class AppConnectionTest {
    private fun Connection.single(sql: String): String = createStatement().use { st ->
        st.executeQuery(sql).use {
            it.next()
            it.getString(1)
        }
    }

    @Test
    fun appConnectionSharesTheFile() {
        val path = tempPath("site.amqhora")
        val c = Container.create(path)
        c.openAppConnection().use { db ->
            assertEquals("1", db.single("PRAGMA foreign_keys"))
            assertEquals("5000", db.single("PRAGMA busy_timeout"))
            db.createStatement().use {
                it.execute(
                    """CREATE TABLE x_acme_uploads (
                         node_id BLOB PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE,
                         owner   TEXT NOT NULL
                       ) STRICT""",
                )
            }
            val file = c.createFile(Id.ROOT, "report.pdf")
            db.prepareStatement("INSERT INTO x_acme_uploads VALUES (?, ?)").use {
                it.setBytes(1, file.toBytes())
                it.setString(2, "jane")
                it.executeUpdate()
            }
            c.close()

            // the app's table passes the schema check; purging the file takes its row
            Container.open(path).use { c2 ->
                c2.trash.delete(file)
                c2.trash.purge(file)
            }
            assertEquals("0", db.single("SELECT count(*) FROM x_acme_uploads"))
        }
    }

    @Test
    fun appConnectionNeedsAFile() {
        val c = Container.createInMemory()
        assertFailsWith<InvalidArgumentException> { c.openAppConnection() }
        c.close()
        assertFailsWith<ContainerClosedException> { c.openAppConnection() }
    }

    @Test
    fun closeLeavesWalWhenItIsTheLast() {
        val path = tempPath("wal.amqhora")
        val c = Container.create(path)
        val db = c.openAppConnection()
        assertEquals("wal", db.single("PRAGMA journal_mode = WAL"))
        c.createFile(Id.ROOT, "a.txt")

        // another connection still has the file: closing leaves it as it is
        c.close()
        assertEquals("wal", db.single("PRAGMA journal_mode"))
        db.close()

        // the last one to close switches back
        Container.open(path).close()
        DriverManager.getConnection("jdbc:sqlite:$path").use { probe ->
            assertEquals("delete", probe.single("PRAGMA journal_mode"))
        }
        assertFalse(Files.exists(Path.of("$path-wal")))
    }
}
