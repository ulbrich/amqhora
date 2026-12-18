package org.amqhora

import org.amqhora.testing.withSources
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Node properties, the register of extension tables and search, beyond what the conformance tests reach. */
class MetadataTest {
    @Test
    fun nodePropertiesChangeNoNode() {
        val (c, _) = testContainer()
        c.use {
            val props = c.nodeProperties
            val f = c.createFile(Id.ROOT, "a.txt")
            val before = c.node(f)
            props.set(f, PROPERTY_TITLE, "A title")
            props.set(f, PROPERTY_TAGS, """["invoice","2026"]""")
            assertEquals(before, c.node(f), "setting a property changed the node")
            assertEquals("A title", props.get(f, PROPERTY_TITLE))
            assertNull(props.get(f, "missing"))
            assertEquals(mapOf(PROPERTY_TAGS to """["invoice","2026"]""", PROPERTY_TITLE to "A title"), props.all(f))
            props.remove(f, PROPERTY_TITLE)
            props.remove(f, "never set")
            assertEquals(1, props.all(f).size)
            // the root, a read-only file and a node in the trash carry properties too
            props.set(Id.ROOT, "k", "root")
            c.setWritable(f, false)
            props.set(f, "k", "read-only")
            c.trash.delete(f)
            props.set(f, "k", "in the trash")
            // a copy copies them, a hard delete removes them
            c.trash.restore(f)
            val cp = c.copy(f, Id.ROOT, "b.txt")
            assertEquals("in the trash", props.all(cp)["k"])
            c.trash.purge(f)
            assertTrue(c.maintenance.dump().nodeProperties.none { it.node == f.hex() })
        }
    }

    @Test
    fun nodePropertyChecks() {
        val (c, _) = testContainer()
        c.use {
            val props = c.nodeProperties
            val f = c.createFile(Id.ROOT, "a.txt")
            val missing = Id.parse("0000000000000000000000000000ffff")
            assertCode(Code.NOT_FOUND) { props.set(missing, "", "v".repeat(65537)) }
            assertCode(Code.INVALID_PROPERTY) { props.set(f, "", "v".repeat(65537)) }
            assertCode(Code.INVALID_PROPERTY) { props.set(f, "k".repeat(256), "x") }
            props.set(f, "k".repeat(255), "v".repeat(65536))
            assertCode(Code.INVALID_PROPERTY) { props.set(f, "k", "v".repeat(65537)) }
            assertCode(Code.INVALID_PROPERTY) { props.set(f, "k", "\uD800") }
            assertCode(Code.NOT_FOUND) { props.remove(missing, "k") }
            assertCode(Code.NOT_FOUND) { props.get(missing, "k") }
            assertCode(Code.NOT_FOUND) { props.all(missing) }
        }
    }

    /** Values that are not text, which another program may store, read as not set and dump as null. */
    @Test
    fun nodePropertiesThatAreNotText() {
        val (c0, path) = testContainer()
        val f = c0.use { it.createFile(Id.ROOT, "a.txt") }
        val x = "x'${f.hex()}'"
        rawSql(
            path,
            "INSERT INTO node_properties VALUES ($x, 'n', 42), ($x, 'b', x'00ff'), ($x, 'z', NULL), ($x, 't', 'text')",
        )
        open(path).use { c ->
            assertNull(c.nodeProperties.get(f, "n"))
            assertEquals(mapOf("t" to "text"), c.nodeProperties.all(f))
            val d = c.maintenance.dump().nodeProperties
            assertEquals(listOf("b", "n", "t", "z"), d.map { it.key })
            assertEquals(listOf(null, null, "text", null), d.map { it.value })
            // setting a key replaces the value, whatever it was
            c.nodeProperties.set(f, "b", "now text")
            assertEquals("now text", c.nodeProperties.get(f, "b"))
        }
    }

    @Test
    fun extensionRegister() {
        val clock = ScriptedClock(1000)
        val (c, _) = testContainer(open = OpenOptions().withSources(clock = clock))
        c.use {
            val ext = c.extensions
            val cases =
                listOf(
                    Triple("", "", "o".repeat(1025)) to Code.INVALID_TABLE,
                    Triple("x_", "p", "") to Code.INVALID_TABLE,
                    Triple("cache_", "p", "") to Code.INVALID_TABLE,
                    Triple("X_app", "p", "") to Code.INVALID_TABLE,
                    Triple("x_app-data", "p", "") to Code.INVALID_TABLE,
                    Triple("app", "p", "") to Code.INVALID_TABLE,
                    Triple("x_" + "a".repeat(254), "p", "") to Code.INVALID_TABLE,
                    Triple("x_app", "", "o".repeat(1025)) to Code.INVALID_PROPERTY,
                    Triple("x_app", "p".repeat(65537), "") to Code.INVALID_PROPERTY,
                    Triple("x_app", "p", "o".repeat(1025)) to Code.INVALID_PROPERTY,
                    Triple("x_app", "\uDC00", "") to Code.INVALID_PROPERTY,
                    Triple("x_" + "a".repeat(253), "p".repeat(65536), "o".repeat(1024)) to null,
                    Triple("cache_thumbs", "Thumbnails", "") to null,
                    Triple("x_acme_log", "One row per change", "ACME Notes 2.1") to null,
                )
            for ((args, want) in cases) {
                val (name, purpose, owner) = args
                if (want == null) {
                    ext.register(name, purpose, owner)
                } else {
                    assertCode(want, name.take(12)) { ext.register(name, purpose, owner) }
                }
            }
            assertEquals(Extension("x_acme_log", "One row per change", "ACME Notes 2.1", 1000), ext.get("x_acme_log"))
            // the same again changes nothing; another owner replaces it
            clock.now = 2000
            ext.register("x_acme_log", "One row per change", "ACME Notes 2.1")
            assertEquals(1000, ext.get("x_acme_log")?.changedAt)
            ext.register("x_acme_log", "One row per change")
            assertEquals(Extension("x_acme_log", "One row per change", null, 2000), ext.get("x_acme_log"))
            val all = ext.all()
            assertEquals(3, all.size)
            assertEquals("cache_thumbs", all[0].name)
            assertEquals("x_acme_log", all[2].name)
            ext.remove("x_acme_log")
            ext.remove("x_never")
            ext.remove("not valid")
            assertNull(ext.get("x_acme_log"))
        }
    }

    @Test
    fun checkReportsAMissingExtensionTable() {
        val (c, _) = testContainer()
        c.use {
            c.extensions.register("x_later", "Comes with the next migration")
            c.extensions.register("x_now", "Made below")
            c.sql("CREATE TABLE x_now (id INTEGER PRIMARY KEY)")
            val want = listOf(Problem(ProblemKind.MISSING_EXTENSION_TABLE, "table x_later"))
            assertEquals(want, c.maintenance.check())
            assertEquals(want, c.maintenance.repair(), "repair changed the register")
        }
    }

    @Test
    fun checkReportsUnregisteredTablesAndBadForeignKeys() {
        val (c, _) = testContainer()
        c.use {
            c.extensions.register("x_tasks", "One row per task")
            c.extensions.register("x_find", "Full-text search over the tasks")
            c.openAppConnection().use { db -> db.createStatement().use { st -> APP_TABLES.forEach(st::execute) } }
            assertEquals(CHECK_FINDS, c.maintenance.check().map { it.toString() })
            assertEquals(CHECK_FINDS, c.maintenance.repair().map { it.toString() }, "repair changed them")
        }
    }

    private fun paths(c: Container, query: String): List<String> = c.search.query(query).map { it.path }

    @Test
    fun search() {
        val (c, _) = testContainer()
        c.use {
            val docs = c.createFolder(Id.ROOT, "Docs")
            val f = c.createFile(docs, "notes.md")
            val v = c.write(
                f,
                "Meeting about the invoice".toByteArray(),
                VersionOptions(mediaType = "text/markdown; charset=utf-8"),
            )
            c.nodeProperties.set(docs, PROPERTY_PURPOSE, "Where Café Über keeps its papers")
            val hits = c.search.query("invoice", 10)
            assertEquals(1, hits.size)
            assertEquals(SearchHit(f, v, "Docs/notes.md", hits[0].snippet), hits[0])
            assertTrue("[invoice]" in hits[0].snippet, hits[0].snippet)
            assertEquals(listOf("Docs"), paths(c, "cafe uber"), "diacritics")
            // a rename, a new version and the trash show at once
            c.rename(f, "minutes.md")
            c.write(f, "nothing to pay".toByteArray(), VersionOptions(mediaType = "text/plain"))
            assertEquals(emptyList(), paths(c, "invoice"))
            assertEquals(listOf("Docs/minutes.md"), paths(c, "minutes pay"))
            c.trash.delete(docs)
            assertEquals(emptyList(), paths(c, "pay"))
            val invalid =
                listOf(
                    "" to 1,
                    "   " to 1,
                    "a".repeat(4097) to 1,
                    "\"unclosed" to 1,
                    "a.b" to 1,
                    "(a" to 1,
                    "a:b" to 1,
                    "\uD800" to 1,
                    "a" to 0,
                    "a" to 1001,
                )
            for ((q, limit) in invalid) {
                assertCode(Code.INVALID_QUERY, "${q.take(12)} $limit") {
                    c.search.query(q, limit)
                }
            }
            for (q in listOf("a".repeat(4096), "\"a phrase\"", "a OR b", "pre*")) c.search.query(q, MAX_SEARCH_LIMIT)
            c.search.drop()
            c.search.drop()
            assertEquals(emptyList(), paths(c, "nothing"))
        }
    }

    @Test
    fun searchIndexesOnlyPlainTextContent() {
        val (c, path) = testContainer()
        c.use {
            fun write(name: String, mediaType: String, content: ByteArray) {
                c.write(c.createFile(Id.ROOT, name), content, VersionOptions(mediaType = mediaType))
            }
            write("json", "application/ld+json", """{"word": "needle"}""".toByteArray())
            write("toml", "Application/TOML", """word = "needle"""".toByteArray())
            write("binary", "application/octet-stream", "needle".toByteArray())
            write("bad utf-8", "text/plain", "needle ".toByteArray() + byteArrayOf(0xff.toByte()))
            val limit = "x ".repeat(8 shl 20).toByteArray()
            write("16 MiB", "text/plain", limit.copyOf(limit.size - 7) + " needle".toByteArray())
            write("16 MiB + 1", "text/plain", limit.copyOf(limit.size - 6) + " needle".toByteArray())
            // a property that is not UTF-8, written behind the library's back, is left out
            val bad = c.createFile(Id.ROOT, "bad property")
            c.sql(
                "INSERT INTO node_properties (node_id, key, value) VALUES (?, 'title', CAST(? AS TEXT))",
                bad,
                "needle ".toByteArray() + byteArrayOf(0xc3.toByte()),
            )
            assertEquals(setOf("16 MiB", "json", "toml"), paths(c, "needle").toSet())
        }
        assertTrue(path.toFile().exists())
    }

    /**
     * A search index another program wrote, damaged in its shadow tables, is dropped and built again before the first
     * search: the library never reads a cache_search it did not make on its own connection.
     */
    @Test
    fun damagedSearchIndexIsRebuilt() {
        val (c0, path) = testContainer()
        c0.use { c ->
            val f = c.createFile(Id.ROOT, "report.txt")
            c.write(f, "quarterly figures".toByteArray(), VersionOptions(mediaType = "text/plain"))
            assertEquals(listOf("report.txt"), paths(c, "figures"))
        }
        for (damage in listOf(
            "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1",
            "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead')",
            "UPDATE cache_search_content SET c0 = 'ghost'",
            "DROP TABLE cache_search; CREATE TABLE cache_search (name TEXT, ghost TEXT)",
            "DROP TABLE cache_search; CREATE VIRTUAL TABLE cache_search USING fts5(name, ghost)",
            "DROP TABLE cache_search; CREATE TABLE cache_search_data (ghost)",
        )) {
            rawDb(path) { db -> db.createStatement().use { st -> damage.split("; ").forEach { st.execute(it) } } }
            open(path).use { c ->
                assertEquals(listOf("report.txt"), paths(c, "figures"), damage)
                assertEquals(emptyList(), paths(c, "ghost"), damage)
            }
        }
    }

    /**
     * Another connection's commit (`PRAGMA data_version`) makes the next search build the index again. sqlite-jdbc
     * cannot set DEFENSIVE, so shadow tables can be written; this rule is what keeps a damaged index from being read.
     */
    @Test
    fun searchIndexWrittenByAnotherConnectionIsRebuilt() {
        val (c, path) = testContainer()
        c.use {
            c.createFile(Id.ROOT, "report.txt")
            c.search.refresh()
            rawSql(
                path,
                "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead')",
            )
            assertEquals(emptyList(), paths(c, "ghost"))
            assertEquals(listOf("report.txt"), paths(c, "report"))
            rawSql(path, "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1")
            assertEquals(listOf("report.txt"), paths(c, "report"))
        }
    }

    @Test
    fun searchUnderTheR10Settings() {
        val (c, _) = testContainer()
        c.use {
            val f = c.createFile(Id.ROOT, "a.txt")
            c.write(f, "hello world".toByteArray(), VersionOptions(mediaType = "text/plain"))
            assertEquals(0L, c.locked { it.long("PRAGMA trusted_schema") })
            assertEquals(listOf(f), c.search.query("world").map { it.node })
        }
    }

    @Test
    fun cleanCopyLeavesTheSearchIndexOut() {
        val (c, _) = testContainer()
        c.use {
            val f = c.createFile(Id.ROOT, "secret.txt")
            c.write(f, "password hunter2".toByteArray(), VersionOptions(mediaType = "text/plain"))
            c.search.refresh()
            c.sql("CREATE TABLE cache_thumbs (x)")
            val path = tempPath("clean.amqhora")
            c.maintenance.cleanCopy(path)
            assertEquals("0", rawQuery(path, "SELECT count(*) FROM sqlite_schema WHERE name LIKE 'cache%'"))
            open(path).use { cp -> assertEquals(1, paths(cp, "hunter2").size) }
        }
    }

    /** With a virtual table in the file, quick_check runs table by table without it, and still finds damage. */
    @Test
    fun quickCheckWithAVirtualTableStillFindsDamage() {
        val (c, path) = testContainer()
        c.use {
            c.createFile(Id.ROOT, "a.txt")
            c.search.refresh()
        }
        open(path).close()
        rawSql(path, "PRAGMA ignore_check_constraints = ON; UPDATE nodes SET is_writable = 5 WHERE type = 'file'")
        val e = assertFailsWith<FormatException> { open(path) }
        assertEquals(Code.CORRUPT, e.formatCode)
    }

    /**
     * Check on a file whose cache_search is damaged neither fails with CORRUPT nor runs FTS5's own check (which a
     * whole-file integrity_check would): it checks the shadow tables as plain tables and reports nothing, and the
     * next search rebuilds the index.
     */
    @Test
    fun checkDoesNotReachADamagedSearchIndex() {
        val (c0, path) = testContainer()
        c0.use { c ->
            val f = c.createFile(Id.ROOT, "report.txt")
            c.write(f, "quarterly figures".toByteArray(), VersionOptions(mediaType = "text/plain"))
            c.search.refresh()
        }
        rawSql(path, "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1")
        // what FTS5's check says about it
        val fts5 = runCatching { rawQuery(path, "PRAGMA integrity_check") }.getOrElse { it.message }
        assertTrue(fts5 != "ok", "the damage is not visible to FTS5's check")
        open(path).use { c ->
            assertEquals(emptyList(), c.maintenance.check(CheckOptions(content = true)))
            assertEquals(listOf("report.txt"), paths(c, "figures"))
        }
    }

    /** Merging the register: per name the later entry wins; a removal is not merged. */
    @Test
    fun mergeTheExtensionRegister() {
        val clock = ScriptedClock(1000)
        val (a, aPath) = testContainer(open = OpenOptions().withSources(clock = clock))
        a.use {
            a.extensions.register("x_both", "base")
            a.extensions.register("x_gone", "removed in a")
            val bPath = tempPath("b.amqhora")
            rawSql(aPath, "VACUUM INTO '$bPath'")
            Container.open(bPath, OpenOptions().withSources(clock = clock)).use { b ->
                clock.now = 2000
                a.extensions.register("x_both", "from a", "A")
                a.extensions.remove("x_gone")
                clock.now = 3000
                b.extensions.register("x_both", "from b")
                b.extensions.register("cache_b", "only b", "B")
                a.merge(b)
                val got = a.extensions.all()
                assertEquals(listOf("cache_b", "x_both", "x_gone"), got.map { it.name })
                assertEquals(Extension("x_both", "from b", null, 3000), got[1])
                b.merge(a)
                assertEquals(got, b.extensions.all())
            }
        }
    }
}

/** App tables with one table missing from the register and two foreign keys that break R12; the same in every
 * implementation's tests. */
private val APP_TABLES =
    listOf(
        "CREATE TABLE x_tasks (id INTEGER PRIMARY KEY, node BLOB REFERENCES nodes(id) ON DELETE CASCADE, title TEXT)",
        """CREATE TABLE x_notes (
             node BLOB REFERENCES nodes ON DELETE CASCADE,
             parent BLOB REFERENCES nodes(parent_id) ON DELETE CASCADE,
             version BLOB REFERENCES versions(id),
             task INTEGER REFERENCES x_tasks)""",
        "CREATE VIRTUAL TABLE x_find USING fts5(text)",
    )

private val CHECK_FINDS =
    listOf(
        "foreign_key: x_notes has a foreign key to columns that are not unique",
        "unregistered_extension_table: table x_notes",
        "extension_foreign_key: table x_notes: foreign key (parent) to nodes",
        "extension_foreign_key: table x_notes: foreign key (version) to versions",
    )
