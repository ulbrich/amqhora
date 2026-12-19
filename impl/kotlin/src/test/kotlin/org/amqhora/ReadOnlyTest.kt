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
            // also with nothing to give back, as every write that changes nothing
            assertFailsWith<DatabaseException> { r.maintenance.compact() }
            assertContentEquals("text".toByteArray(), r.read(f))
            assertEquals(r.maintenance.dump(), r.maintenance.dump())
        }
        assertContentEquals(before, Files.readAllBytes(path), "the file changed")
        Container.open(path).use { assertFalse(it.isReadOnly) }
    }

    private fun paths(c: Container, query: String): List<String> = c.search.query(query).map { it.path }

    /**
     * A container opened read-only searches an index of its own in a temporary database: the same hits in the same
     * order as a read-write open, the file unchanged, the file's own cache_search (forged and damaged here) never read,
     * and a change by another connection found by the next search.
     */
    @Test
    fun aReadOnlyContainerSearchesAnIndexOfItsOwn() {
        val (c, path) = testContainer(tempPath("s.amqhora"))
        val queries = listOf("figures", "quarterly", "report OR papers", "fig*", "title: papers")
        val text = VersionOptions(mediaType = "text/plain")
        lateinit var docs: Id
        lateinit var f: Id
        lateinit var g: Id
        val expected =
            c.use {
                docs = c.createFolder(Id.ROOT, "Docs")
                c.nodeProperties.set(docs, PROPERTY_TITLE, "Quarterly papers")
                f = c.createFile(docs, "report.txt")
                c.write(f, "quarterly figures".toByteArray(), text)
                g = c.createFile(docs, "notes.md")
                c.write(
                    g,
                    "figures, more figures and a report".toByteArray(),
                    VersionOptions(mediaType = "text/markdown"),
                )
                queries.map { c.search.query(it) }
            }
        rawSql(path, "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead')")
        rawSql(path, "UPDATE cache_search SET name = 'ghost' WHERE name = 'report.txt'")
        rawSql(path, "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1")
        val before = Files.readAllBytes(path)

        Container.open(path, readOnly).use { r ->
            for ((q, want) in queries.zip(expected)) assertEquals(want, r.search.query(q), q)
            assertEquals(emptyList(), paths(r, "ghost"))
            r.search.refresh()
            assertFailsWith<DatabaseException> { r.search.drop() }
            assertEquals(listOf("Docs", "Docs/report.txt"), paths(r, "quarterly").sorted())
        }
        assertContentEquals(before, Files.readAllBytes(path), "a read-only search wrote the file")

        Container.open(path, readOnly).use { r ->
            assertEquals(listOf("Docs/notes.md", "Docs/report.txt"), paths(r, "figures").sorted())
            open(path).use { w ->
                w.rename(f, "summary.txt")
                w.write(g, "nothing left".toByteArray(), text)
                w.trash.delete(docs)
                val h = w.createFile(Id.ROOT, "new.txt")
                w.write(h, "fresh figures".toByteArray(), text)
            }
            assertEquals(listOf("new.txt"), paths(r, "figures"))
            assertEquals(emptyList(), paths(r, "summary"))
        }
    }

    /**
     * `PRAGMA quick_check`, which open runs, checks CHECK constraints only on a connection that may write: a
     * read-only open does not find a broken one (SPECIFICATION R10).
     */
    @Test
    fun aReadOnlyOpenSkipsCheckConstraints() {
        val path = tempPath("r.amqhora")
        Container.create(path).use { c ->
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, "hello".toByteArray(), VersionOptions(mediaType = "text/plain"))
        }
        DriverManager.getConnection("jdbc:sqlite:$path").use { conn ->
            conn.createStatement().use { st ->
                st.execute("PRAGMA ignore_check_constraints = 1")
                st.execute("UPDATE blobs SET size = -1")
            }
        }
        assertCode(Code.CORRUPT) { Container.open(path) }
        Container.open(path, readOnly).close()
    }

    /**
     * An import into a read-only container fails with SQLite's read-only error first: before the target is checked
     * and before the archive or folder is read, so a missing source, one that is no archive and a valid one fail
     * alike.
     */
    @Test
    fun importFailsReadOnlyFirst() {
        val dir = tempDir()
        val (c, path) = testContainer(dir.resolve("i.amqhora"), chunkSize = 4)
        val f =
            c.use {
                val f = it.createFile(Id.ROOT, "a", FileOptions(content = Content.of("text".toByteArray())))
                it.export(dir.resolve("a.zip"), Archive.ZIP)
                it.export(dir.resolve("a.sqlar"), Archive.SQLAR)
                it.export(dir.resolve("folder"), Archive.FOLDER)
                f
            }
        val text = Files.write(dir.resolve("text"), "not an archive".toByteArray())
        val sources =
            mapOf(
                Archive.ZIP to dir.resolve("a.zip"),
                Archive.SQLAR to dir.resolve("a.sqlar"),
                Archive.FOLDER to dir.resolve("folder"),
            )
        val before = Files.readAllBytes(path)
        Container.open(path, readOnly).use { r ->
            for ((format, valid) in sources) {
                for (source in listOf(valid, dir.resolve("missing"), text)) {
                    // the root, a file and a node that does not exist as the target
                    for (into in listOf(Id.ROOT, f, Id.of(7, 7))) {
                        assertFailsWith<DatabaseException>("$format $source into $into") {
                            r.import(source, format, into)
                        }
                    }
                }
            }
            assertEquals(listOf("a"), r.children(Id.ROOT).map { it.name })
        }
        assertContentEquals(before, Files.readAllBytes(path), "the file changed")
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
