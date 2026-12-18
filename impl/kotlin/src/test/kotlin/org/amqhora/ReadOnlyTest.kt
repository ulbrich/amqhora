package org.amqhora

import java.nio.file.Files
import java.nio.file.Path
import java.sql.DriverManager
import java.sql.SQLException
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** A container opened read-only ([OpenOptions.readOnly]): it reads, refuses every change, and never writes the file. */
class ReadOnlyTest {
    private val readOnly = OpenOptions(readOnly = true)

    private fun journalMode(path: Path): String = DriverManager.getConnection("jdbc:sqlite:$path").use { conn ->
        conn.createStatement().use { st ->
            st.executeQuery("PRAGMA journal_mode").use {
                it.next()
                it.getString(1)
            }
        }
    }

    @Test
    fun aReadOnlyContainerReadsAndRefusesEveryChange() {
        val (c, path) = testContainer(tempPath("r.amqhora"), chunkSize = 4)
        val f = c.use {
            it.createFile(
                Id.ROOT,
                "a",
                FileOptions(
                    content = Content.of("text".toByteArray()),
                    version = VersionOptions(mediaType = "text/plain"),
                ),
            )
        }
        val before = Files.readAllBytes(path)
        Container.open(path, readOnly).use { r ->
            assertTrue(r.isReadOnly)
            assertContentEquals("text".toByteArray(), r.read(f))
            assertEquals(listOf("a"), r.children(Id.ROOT).map { it.name })
            assertFailsWith<DatabaseException> { r.rename(f, "b") }
            assertFailsWith<DatabaseException> { r.createFolder(Id.ROOT, "x") }
            assertFailsWith<DatabaseException> {
                r.write(f, "new".toByteArray(), VersionOptions(mediaType = "text/plain"))
            }
            assertFailsWith<DatabaseException> { r.properties.set("k", "v") }
            assertContentEquals("text".toByteArray(), r.read(f))
            assertEquals(r.maintenance.dump(), r.maintenance.dump())
        }
        assertContentEquals(before, Files.readAllBytes(path), "the file changed")
        Container.open(path).use { assertFalse(it.isReadOnly) }
    }

    @Test
    fun aNewContainerCannotBeReadOnly() {
        assertFailsWith<InvalidArgumentException> { Container.create(tempPath("n.amqhora"), CreateOptions(readOnly)) }
        assertFailsWith<InvalidArgumentException> { Container.createInMemory(CreateOptions(readOnly)) }
    }

    // Closing a read-only container leaves the file in WAL mode, where a writable one switches it back (rule R6).
    @Test
    fun closingLeavesTheJournalModeAsItIs() {
        val (c, path) = testContainer(tempPath("w.amqhora"))
        // the container closes while the app's connection holds the file, so it stays in WAL mode
        val app = c.openAppConnection(wal = true)
        c.close()
        app.close()
        assertEquals("wal", journalMode(path).lowercase())
        Container.open(path, readOnly).use { r -> r.root() }
        assertEquals("wal", journalMode(path).lowercase(), "a read-only container switched the file back")
        Container.open(path).use { it.root() }
        assertEquals("delete", journalMode(path).lowercase())
    }

    @Test
    fun appConnectionsOfAReadOnlyContainerAreReadOnly() {
        val (c, path) = testContainer(tempPath("a.amqhora"))
        c.close()
        Container.open(path, readOnly).use { r ->
            r.openAppConnection().use { app ->
                app.createStatement().use { st ->
                    st.executeQuery("SELECT count(*) FROM nodes").use { assertTrue(it.next()) }
                    assertFailsWith<SQLException> { st.execute("CREATE TABLE x_acme_t (a INTEGER)") }
                }
            }
            assertFailsWith<InvalidArgumentException> { r.openAppConnection(wal = true) }
        }
    }
}
