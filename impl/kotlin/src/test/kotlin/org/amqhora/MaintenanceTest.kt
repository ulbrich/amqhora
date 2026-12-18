package org.amqhora

import java.nio.file.Path
import java.sql.DriverManager
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/** Checking, repairing and compacting containers. */
class MaintenanceTest {
    private val withContent = CheckOptions(content = true)

    private fun expectProblems(problems: List<Problem>, vararg want: String) {
        assertEquals(want.toList(), problems.map { it.kind.text }, "problems $problems")
    }

    @Test
    fun healthyContainerHasNoProblems() {
        val (c, _) = testContainer(tempPath("m.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a.txt")
            c.write(f, "hello world".toByteArray(), VersionOptions(mediaType = "text/plain"))
            expectProblems(c.maintenance.check(withContent))
        }
    }

    /** Valid UTF-8, a leading U+FEFF included, is fine; an encoded surrogate is not UTF-8 and is reported once. */
    @Test
    fun textNotUtf8IsFound() {
        val (c, path) = testContainer(tempPath("m.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "\uFEFFé ✓ 😀.txt")
            c.nodeProperties.set(f, "title", "naïve")
            expectProblems(c.maintenance.check(CheckOptions()))
            rawSql(path, "UPDATE node_properties SET value = CAST(x'eda080' AS TEXT)")
            val problems = c.maintenance.check(CheckOptions())
            expectProblems(problems, "invalid_text")
            assertEquals("node_properties.value of ${f.hex()} 7469746c65 is not UTF-8", problems[0].detail)
            expectProblems(c.maintenance.repair(CheckOptions()), "invalid_text")
        }
    }

    @Test
    fun orphansAreFoundAndRepaired() {
        val (c, path) = testContainer(tempPath("m.amqhora"), chunkSize = 4)
        c.use {
            rawSql(
                path,
                "INSERT INTO blobs (hash, size) VALUES " +
                    "(x'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855', 0)",
            )
            rawSql(
                path,
                "INSERT INTO node_properties (node_id, key, value) VALUES (x'0102030405060708090a0b0c0d0e0f10', 'k', 1)",
            )
            val problems = c.maintenance.check(withContent)
            expectProblems(problems, "foreign_key", "orphaned_blob")
            assertEquals("blob e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", problems[1].detail)
            val d = problems[0].detail
            assertTrue(d.startsWith("node_properties row ") && d.endsWith(" refers to a missing nodes"), d)
            expectProblems(c.maintenance.repair(withContent))
            expectProblems(c.maintenance.check(withContent))
        }
    }

    @Test
    fun damagedContentIsFoundAndStays() {
        val (c, path) = testContainer(tempPath("m.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a.txt")
            c.write(f, "hello world".toByteArray(), VersionOptions(mediaType = "text/plain"))
            rawSql(path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0")
            var problems = c.maintenance.check(withContent)
            expectProblems(problems, "damaged_content")
            assertTrue(problems[0].detail.endsWith(": the content does not match its hash"), problems[0].detail)
            expectProblems(c.maintenance.check())
            rawSql(path, "DELETE FROM blob_chunks WHERE seq = 1")
            problems = c.maintenance.repair(withContent)
            expectProblems(problems, "damaged_content")
            assertTrue(problems[0].detail.contains("chunk 1 is missing"), problems[0].detail)
        }
    }

    @Test
    fun nodeOutsideTheTreeIsFound() {
        val (c, path) = testContainer(tempPath("m.amqhora"), chunkSize = 4)
        c.use {
            val a = c.createFolder(Id.ROOT, "a")
            rawDb(path) { db ->
                val trigger =
                    db.createStatement().use { st ->
                        st.executeQuery("SELECT sql FROM sqlite_schema WHERE name = 'nodes_parent_update'").use {
                            it.next()
                            it.getString(1)
                        }
                    }
                db.createStatement().use { it.executeUpdate("DROP TRIGGER nodes_parent_update") }
                db.prepareStatement("UPDATE nodes SET parent_id = id WHERE id = ?").use { st ->
                    st.setBytes(1, a.toBytes())
                    st.executeUpdate()
                }
                db.createStatement().use { it.executeUpdate(trigger) }
            }
            val problems = c.maintenance.check(withContent)
            expectProblems(problems, "unreachable_node")
            assertEquals("node $a", problems[0].detail)
        }
    }

    @Test
    fun compactGivesSpaceBack() {
        val (c, _) = testContainer(tempPath("m.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "big.bin")
            c.write(f, ByteArray(200_000), VersionOptions(mediaType = "application/octet-stream"))
            c.trash.purge(f)
            c.maintenance.collectGarbage()
            val n = c.maintenance.compact()
            assertTrue(n > 100_000, "compact gave back $n bytes")
            assertEquals(0, c.maintenance.compact(), "second compact")
            expectProblems(c.maintenance.check(withContent))
        }
    }

    @Test
    fun sealedContentIsCheckedWhileUnlocked() {
        val (c, path) = testContainer(tempPath("m.amqhora"), chunkSize = 4)
        c.use {
            c.encryption.addPassword("pw")
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, "secret!!".toByteArray(), VersionOptions(mediaType = "text/plain", sealing = Sealing.SEALED))
            expectProblems(c.maintenance.check(withContent))
            // change the last byte of the tag
            rawSql(
                path,
                "UPDATE blob_chunks SET data = CAST(substr(data, 1, length(data) - 1) || " +
                    "CASE WHEN substr(data, -1) = x'00' THEN x'01' ELSE x'00' END AS BLOB) WHERE seq = 0",
            )
            val problems = c.maintenance.check(withContent)
            expectProblems(problems, "damaged_content")
            assertTrue(problems[0].detail.contains("chunk 0 does not open"), problems[0].detail)
            c.encryption.lock()
            expectProblems(c.maintenance.check(withContent))
        }
    }

    /** The objects of the schema of the file at [path], with their SQL. */
    private fun schemaOf(path: Path): Map<String, String?> = rawDb(path) { db ->
        db.createStatement().use { st ->
            st.executeQuery("SELECT name, sql FROM sqlite_schema ORDER BY name").use { rs ->
                val out = LinkedHashMap<String, String?>()
                while (rs.next()) out[rs.getString(1)] = rs.getString(2)
                out
            }
        }
    }

    // A file without the optimisation indexes opens; check reports each one missing, repair creates
    // it as the schema has it, and the file then has the schema of a new one.
    @Test
    fun missingOptimisationIndexesAreAcceptedAndRepaired() {
        val fresh = tempPath("fresh.amqhora")
        createClosed(fresh)
        for (dropped in listOf(listOf("nodes_parent", "nodes_head"), listOf("nodes_parent"), listOf("nodes_head"))) {
            val path = tempPath("old.amqhora")
            Container.create(path).use { c ->
                val a = c.createFolder(Id.ROOT, "a")
                c.trash.delete(c.createFolder(a, "b"))
            }
            rawSql(path, dropped.joinToString("") { "DROP INDEX $it;" })
            open(path).use { c ->
                val a = c.nodeAt("a").id
                c.createFolder(a, "c")
                val problems = c.maintenance.check(withContent)
                expectProblems(problems, *Array(dropped.size) { "missing_index" })
                assertEquals(dropped.map { "index $it" }, problems.map { it.detail }) // in the schema's order
                expectProblems(c.maintenance.repair(withContent))
                expectProblems(c.maintenance.check(withContent))
                // the walks down the tree work with and without the index
                c.trash.delete(a)
                c.trash.purge(a)
            }
            assertEquals(schemaOf(fresh), schemaOf(path), "dropped $dropped")
            open(path).use { expectProblems(it.maintenance.check(withContent)) }
        }
    }

    // Only these two indexes may be missing, and only missing: another index missing, or one of the two changed, is
    // not a container.
    @Test
    fun otherIndexChangesAreRefused() {
        for (sql in listOf(
            "DROP INDEX nodes_trash",
            "DROP INDEX versions_parent",
            "DROP INDEX nodes_parent; CREATE INDEX nodes_parent ON nodes(parent_id, id)",
            "DROP INDEX nodes_head; CREATE INDEX nodes_head ON nodes(head_version_id) WHERE head_version_id IS NOT NULL",
            "DROP INDEX nodes_head; CREATE INDEX nodes_head ON nodes(parent_id)",
        )) {
            val path = tempPath("changed.amqhora")
            createClosed(path)
            rawSql(path, sql)
            assertCode(Code.NOT_A_CONTAINER, sql) { open(path) }
        }
    }

    // The walks down the tree join through nodes_parent, and a lookup by head through nodes_head (EXPLAIN QUERY PLAN).
    @Test
    fun walksUseTheParentIndex() {
        val path = tempPath("plan.amqhora")
        createClosed(path)

        fun plan(sql: String): String = rawDb(path) { db ->
            db.prepareStatement("EXPLAIN QUERY PLAN $sql").use { st ->
                st.setBytes(1, Id.ROOT.toBytes())
                st.executeQuery().use { rs ->
                    val lines = ArrayList<String>()
                    while (rs.next()) lines.add(rs.getString("detail"))
                    lines.joinToString("\n")
                }
            }
        }
        for (sql in listOf(
            "WITH RECURSIVE down(id) AS (SELECT ? UNION SELECT n.id $CHILDREN) SELECT id FROM down",
            "WITH RECURSIVE down(id, depth) AS (SELECT ?, 0 UNION ALL SELECT n.id, down.depth + 1 $CHILDREN " +
                "WHERE down.depth <= 255) SELECT max(depth) FROM down",
        )) {
            val p = plan(sql)
            assertTrue(Regex("SEARCH n USING (COVERING )?INDEX nodes_parent ").containsMatchIn(p), p)
        }
        val p = plan("SELECT 1 FROM nodes WHERE head_version_id = ?")
        assertTrue(Regex("USING (COVERING )?INDEX nodes_head ").containsMatchIn(p), p)
    }
}
