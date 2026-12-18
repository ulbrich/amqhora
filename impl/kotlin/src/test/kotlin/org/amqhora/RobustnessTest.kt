package org.amqhora

import org.amqhora.testing.withSources
import org.sqlite.ProgressHandler
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.sql.DriverManager
import java.sql.SQLException
import kotlin.concurrent.thread
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Damaged and hostile files, rollback, connection settings, limits and the speed of untrusted input. */
class RobustnessTest {
    // sqlite-jdbc's generated keys ran `SELECT last_insert_rowid()` after every INSERT and left it open, so VACUUM
    // failed with "SQL statements in progress" (clean copies closed every cached statement to get around it). The
    // connections of this library turn them off.
    @Test
    fun vacuumRunsRightAfterAnInsert() {
        val (c, path) = testContainer()
        c.use {
            val f = c.createFile(Id.ROOT, "f")
            c.write(f, "x".toByteArray(), VersionOptions(mediaType = "text/plain"))
            c.locked { s ->
                s.execute("INSERT INTO container_properties (key, value) VALUES (?, ?)", "k", "v")
                s.conn.exec("VACUUM")
            }
            c.maintenance.cleanCopy(path.resolveSibling("clean.amqhora"))
        }
        openSqlite(path, OpenMode.READ_WRITE).use { db ->
            db.prepareStatement("INSERT INTO container_properties (key, value) VALUES ('k2', 'v')").use {
                it.executeUpdate()
            }
            db.exec("VACUUM")
        }
    }

    @Test
    fun createTurnsOnIncrementalAutoVacuum() {
        val path = tempPath("v.amqhora")
        createClosed(path)
        assertEquals("2", rawQuery(path, "PRAGMA auto_vacuum"), "auto_vacuum is not incremental")
        assertEquals("delete", rawQuery(path, "PRAGMA journal_mode"))
    }

    @Test
    fun failedCreateLeavesNothing() {
        val path = tempPath("bad.amqhora")
        assertFailsWith<InvalidArgumentException> { Container.create(path, CreateOptions(chunkSize = 0)) }
        // fails after the file exists: the ID source throws while writing meta
        val throws = IdSource { throw IllegalStateException("no IDs") }
        assertFailsWith<IllegalStateException> {
            Container.create(path, CreateOptions(open = OpenOptions().withSources(idSource = throws)))
        }
        Files.list(path.parent).use { assertEquals(0, it.count(), "a failed create left files") }
    }

    @Test
    fun failureAfterAWriteRollsBack() {
        val path = tempPath("r.amqhora")
        Container.create(path).use { c ->
            val f = c.createFile(Id.ROOT, "f")
            // Write stores the blob first, then the version fails. (Open would refuse the foreign trigger.)
            rawSql(path, "CREATE TRIGGER fail BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT, 'boom'); END")
            val before = c.maintenance.dump()
            val e =
                assertFailsWith<DatabaseException> {
                    c.write(f, "content".toByteArray(), VersionOptions(mediaType = "text/plain"))
                }
            assertNull(e.code)
            assertEquals(before, c.maintenance.dump(), "a failed write left changes")
            c.createFolder(Id.ROOT, "still works")
        }
    }

    // The clock throws before the transaction starts.
    @Test
    fun anExceptionUnlocks() {
        var throws = false
        val clock = Clock { if (throws) throw IllegalStateException("clock") else 1L }
        val c = Container.createInMemory(CreateOptions(open = OpenOptions().withSources(clock = clock)))
        throws = true
        assertFailsWith<IllegalStateException> { c.createFolder(Id.ROOT, "x") }
        throws = false
        c.createFolder(Id.ROOT, "x") // a held lock would hang or fail here
    }

    // An exception inside a transaction, after a change: everything rolls back and the container stays usable.
    @Test
    fun anExceptionInsideATransactionRollsBack() {
        val c = Container.createInMemory()
        val before = c.maintenance.dump()
        assertFailsWith<IllegalStateException> {
            c.change { s, _ ->
                s.execute(
                    "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) " +
                        "VALUES (x'00000000000000000000000000000001', ?, 'folder', 'x', 0, 0, 0)",
                    Id.ROOT,
                )
                throw IllegalStateException("inside")
            }
        }
        assertEquals(before, c.maintenance.dump(), "the exception left changes")
        c.createFolder(Id.ROOT, "x")
    }

    @Test
    fun anErrorInsideATransactionRollsBack() {
        val c = Container.createInMemory()
        val before = c.maintenance.dump()
        assertCode(Code.CORRUPT) {
            c.change { s, _ ->
                s.execute("INSERT INTO container_properties (key, value) VALUES ('k', 'v')")
                throw fail(Code.CORRUPT, "after a change")
            }
        }
        assertEquals(before, c.maintenance.dump())
        // no transaction is left open: a new one can begin
        c.locked { s -> s.write { } }
    }

    @Test
    fun damagedSizeDoesNotExhaustMemory() {
        val c = Container.createInMemory()
        val f = c.createFile(Id.ROOT, "f")
        c.write(f, "x".toByteArray(), VersionOptions(mediaType = "text/plain"))
        c.locked { it.execute("UPDATE blobs SET size = 1 << 50") }
        assertCode(Code.CORRUPT) { c.read(f) }
        c.locked { it.execute("UPDATE blobs SET size = 1 << 20") }
        assertCode(Code.CORRUPT) { c.read(f) }
    }

    @Test
    fun aMissingBlobIsCorrupt() {
        val c = Container.createInMemory()
        val f = c.createFile(Id.ROOT, "f")
        c.write(f, "x".toByteArray(), VersionOptions(mediaType = "text/plain"))
        c.locked {
            it.conn.exec("PRAGMA foreign_keys = OFF")
            it.conn.exec("DELETE FROM blobs")
            it.conn.exec("PRAGMA foreign_keys = ON")
        }
        assertCode(Code.CORRUPT) { c.versions(f) }
    }

    // Rule R10: the connection is bounded and does not trust the schema. sqlite-jdbc cannot set
    // SQLITE_DBCONFIG_DEFENSIVE; every connection has the settings SQLite recommends for untrusted database files
    // instead (sqlite.org/security.html, 1.2): no trusted schema, cell_size_check on, no memory-mapped I/O.
    @Test
    fun connectionSettings() {
        val path = tempPath("r10.amqhora")
        Container.create(path).close()
        for (c in listOf(Container.createInMemory(), open(path))) {
            c.use {
                c.locked { s ->
                    assertEquals(1, s.long("PRAGMA foreign_keys"))
                    assertEquals(0, s.long("PRAGMA trusted_schema"))
                    assertEquals(1, s.long("PRAGMA secure_delete"))
                    assertEquals(1, s.long("PRAGMA cell_size_check"))
                    assertEquals(0, s.long("PRAGMA mmap_size"))
                    assertFailsWith<java.sql.SQLException> {
                        s.long("SELECT length(zeroblob(?))", MAX_VALUE_BYTES + 1L)
                    }
                }
            }
        }
        // the connection that reads an SQLite Archive, which is not checked against a schema
        openSqlite(path, OpenMode.READ_ONLY).use { db ->
            val one = { sql: String -> db.createStatement().use { st -> st.executeQuery(sql).use { it.getLong(1) } } }
            assertEquals(0, one("PRAGMA trusted_schema"))
            assertEquals(1, one("PRAGMA cell_size_check"))
            assertEquals(0, one("PRAGMA mmap_size"))
            assertEquals(1, one("PRAGMA query_only"))
        }
    }

    @Test
    fun waitsForAnotherWriter() {
        val path = tempPath("w.amqhora")
        Container.create(path).use { c ->
            val other = DriverManager.getConnection("jdbc:sqlite:" + path.toAbsolutePath())
            other.exec("BEGIN IMMEDIATE")
            val release =
                thread {
                    Thread.sleep(100)
                    other.exec("COMMIT")
                    other.close()
                }
            c.createFolder(Id.ROOT, "after the lock")
            release.join()
        }
    }

    // Reads leave no statement open: another connection can write right after them, without waiting.
    @Test
    fun readsHoldNoLock() {
        val path = tempPath("l.amqhora")
        Container.create(path).use { c ->
            val f = c.createFile(Id.ROOT, "f")
            c.write(f, "x".toByteArray(), VersionOptions(mediaType = "text/plain"))
            c.properties.set("k", "v")
            c.node(f)
            c.version(c.node(f).head!!)
            c.properties.get("k")
            c.read(f)
            c.maintenance.dump()
            rawDb(path) { other ->
                other.exec("PRAGMA busy_timeout = 0")
                other.exec("BEGIN IMMEDIATE")
                other.exec("INSERT INTO container_properties (key, value) VALUES ('other', 'x')")
                other.exec("COMMIT")
            }
            assertEquals("x", c.properties.get("other"))
        }
    }

    @Test
    fun damagedMetaIsNotAContainer() {
        for (sql in listOf(
            "UPDATE meta SET value = 'x' WHERE key = 'chunk_size'",
            "UPDATE meta SET value = '0' WHERE key = 'chunk_size'",
            "UPDATE meta SET value = '+5' WHERE key = 'chunk_size'",
            "UPDATE meta SET value = '67108865' WHERE key = 'chunk_size'",
            "UPDATE meta SET value = '99999999999999999999' WHERE key = 'chunk_size'",
            "DELETE FROM meta WHERE key = 'container_id'",
            "UPDATE meta SET value = 'soon' WHERE key = 'created_at'",
            "UPDATE meta SET value = '8640000000000001' WHERE key = 'created_at'",
            "UPDATE meta SET value = ' 1' WHERE key = 'created_at'",
            "UPDATE meta SET value = '--1' WHERE key = 'created_at'",
            "UPDATE meta SET value = 'one' WHERE key = 'min_reader_version'",
            "UPDATE meta SET value = '1.' WHERE key = 'format_version'",
            "UPDATE meta SET value = 'Amqhora' WHERE key = 'format'",
            "UPDATE meta SET value = CAST(x'ff' AS TEXT) WHERE key = 'created_by'",
            "UPDATE meta SET value = CAST(x'c0af' AS TEXT) WHERE key = 'created_by'",
            "DROP TABLE meta",
        )) {
            val path = tempPath("m.amqhora")
            createClosed(path)
            rawSql(path, sql)
            assertCode(Code.NOT_A_CONTAINER, sql) { open(path) }
        }
        // extra keys, also ones that only look like a known key, do not count
        val path = tempPath("m.amqhora")
        createClosed(path)
        rawSql(path, "INSERT INTO meta (key, value) VALUES ('\uFEFFmin_reader_version', '99')")
        open(path).close()
    }

    @Test
    fun otherHeaders() {
        for ((sql, want) in listOf(
            "PRAGMA application_id = 1" to Code.NOT_A_CONTAINER,
            "PRAGMA user_version = 2" to Code.UNSUPPORTED_VERSION,
            "PRAGMA user_version = 0" to Code.NOT_A_CONTAINER,
        )) {
            val path = tempPath("x.amqhora")
            createClosed(path)
            rawSql(path, sql)
            assertCode(want, sql) { open(path) }
        }
    }

    @Test
    fun foreignSchemaObjectsAreRefused() {
        for (change in listOf(
            "CREATE TRIGGER evil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END",
            "CREATE VIEW extra AS SELECT 1",
            "DROP TABLE encryption_keys",
            "DROP TRIGGER nodes_tombstone",
            "CREATE TRIGGER sqliteXevil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END",
            "PRAGMA writable_schema = ON; INSERT INTO sqlite_schema VALUES ('trigger', 'sqlite_evil', 'nodes', 0, " +
                "'CREATE TRIGGER sqlite_evil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END')",
            "ALTER TABLE nodes ADD COLUMN extra TEXT",
            "CREATE INDEX x_nodes_created ON nodes(created_at)",
            "CREATE TABLE app_data (k TEXT)",
            "DROP TABLE extension_tables",
            "CREATE INDEX cache_nodes_created ON nodes(created_at)",
            "DROP TRIGGER nodes_tombstone; CREATE TRIGGER nodes_tombstone AFTER DELETE ON nodes BEGIN SELECT 1; END",
            // U+00A0 instead of a space: one unknown column name to SQLite, so blob_hash is no longer guarded
            "PRAGMA writable_schema = ON; UPDATE sqlite_schema SET sql = replace(sql, 'node_id, blob_hash', " +
                "'node_id,' || char(160) || 'blob_hash') WHERE name = 'versions_immutable'",
            // names that only look like an extension table or a canonical trigger
            "CREATE TABLE \"\uFEFFx_ext\" (a)",
            "CREATE TABLE x_leak (d); CREATE TRIGGER \"\uFEFFnodes_parent_insert\" BEFORE DELETE ON blob_chunks " +
                "BEGIN INSERT INTO x_leak VALUES (old.data); END",
            "CREATE TABLE x_t (a); CREATE TRIGGER x_t_trigger AFTER INSERT ON x_t BEGIN SELECT 1; END",
            "CREATE TABLE x_t (a); CREATE VIEW x_v AS SELECT * FROM x_t",
            // stored SQL that is not UTF-8, in a comment of an extension table
            "CREATE TABLE x_t (a); PRAGMA writable_schema = ON; " +
                "UPDATE sqlite_schema SET sql = CAST(CAST(sql AS BLOB) || x'0a2d2dff' AS TEXT) WHERE name = 'x_t'",
        )) {
            val path = tempPath("s.amqhora")
            createClosed(path)
            rawSql(path, change)
            assertCode(Code.NOT_A_CONTAINER, change) { open(path) }
        }
        val path = tempPath("ext.amqhora")
        createClosed(path)
        rawSql(
            path,
            "CREATE TABLE x_app_data (k TEXT); CREATE INDEX x_app_data_k ON x_app_data(k); " +
                "CREATE TABLE x_app_log (id INTEGER PRIMARY KEY AUTOINCREMENT, t TEXT); " +
                "INSERT INTO x_app_log (t) VALUES ('x'); ANALYZE; " +
                "CREATE TABLE cache_thumbs (k TEXT); CREATE INDEX cache_thumbs_k ON cache_thumbs(k); " +
                "CREATE VIRTUAL TABLE cache_search USING fts5(name, title, description, purpose, tags, content, " +
                "node_id UNINDEXED, version_id UNINDEXED, tokenize = 'unicode61 remove_diacritics 2'); " +
                "INSERT INTO cache_search (name) VALUES ('x')",
        )
        open(path).close()
    }

    @Test
    fun damagedFileIsCorrupt() {
        val path = tempPath("d.amqhora")
        Container.create(path).use { c ->
            for (i in 0 until 200) c.createFolder(Id.ROOT, "folder $i")
        }
        val b = Files.readAllBytes(path)
        val pageSize = (b[16].toInt() and 0xff) shl 8 or (b[17].toInt() and 0xff)
        // damage every other page after the schema's, keeping the header and page 1
        var page = 2
        while (page * pageSize <= b.size - pageSize) {
            for (i in (page - 1) * pageSize + 100 until page * pageSize) b[i] = 0xAB.toByte()
            page += 2
        }
        Files.write(path, b)
        assertCode(Code.CORRUPT) { open(path) }
    }

    @Test
    fun brokenCheckConstraintIsCorrupt() {
        val path = tempPath("c.amqhora")
        Container.create(path).use { c ->
            val file = c.createFile(Id.ROOT, "a.txt")
            c.write(file, byteArrayOf(1), VersionOptions(mediaType = "text/plain"))
        }
        val trigger = rawQuery(path, "SELECT sql FROM sqlite_schema WHERE name = 'versions_immutable'")
        // one batch, so that the pragma holds on the connection that updates
        rawSql(
            path,
            "PRAGMA ignore_check_constraints = ON; DROP TRIGGER versions_immutable; " +
                "UPDATE versions SET version = '1.0'; $trigger",
        )
        assertCode(Code.CORRUPT) { open(path) }
    }

    // Text in the file that is not UTF-8 is damage (decision D1).
    @Test
    fun storedTextThatIsNotUtf8IsCorrupt() {
        val path = tempPath("u.amqhora")
        val f = Container.create(path).use { c -> c.createFile(Id.ROOT, "a") }
        rawSql(path, "UPDATE nodes SET name = CAST(x'ff' AS TEXT) WHERE type = 'file'")
        open(path).use { c ->
            assertCode(Code.CORRUPT) { c.node(f) }
            assertCode(Code.CORRUPT) { c.children(Id.ROOT) }
            assertCode(Code.CORRUPT) { c.maintenance.dump() }
        }
        // also an encoded surrogate, which lenient decoders accept
        rawSql(path, "UPDATE nodes SET name = CAST(x'eda080' AS TEXT) WHERE type = 'file'")
        open(path).use { c -> assertCode(Code.CORRUPT) { c.node(f) } }
    }

    // sqlite-jdbc frees a statement's native handle after most errors (all but BUSY, LOCKED, CONSTRAINT and MISUSE),
    // while isClosed() stays false: a cached statement kept after such an error failed forever after with "statement
    // is not executing", here the stale-key check at the start of every transaction.
    @Test
    fun aCachedStatementThatFailedIsPreparedAgain() {
        Container.create(tempPath("i.amqhora"), cheap(DEFAULT_CHUNK_SIZE)).use { c ->
            c.encryption.addKey(ByteArray(32) { 7 }, "k")
            c.createFile(Id.ROOT, "before")
            c.locked { s ->
                val staleKey = "SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE key_id = ?)"
                assertTrue(s.flag(staleKey, s.key!!.id), "the cached statement runs")
                ProgressHandler.setHandler(
                    s.conn,
                    1,
                    object : ProgressHandler() {
                        override fun progress(): Int = 1
                    },
                )
                try {
                    val e = assertFailsWith<SQLException> { s.flag(staleKey, s.key!!.id) }
                    assertTrue("INTERRUPT" in e.message.orEmpty(), e.message)
                } finally {
                    ProgressHandler.clearHandler(s.conn)
                }
            }
            val f = c.createFile(Id.ROOT, "after", FileOptions(sealedName = true))
            assertEquals("after", c.node(f).name)
        }
    }

    @Test
    fun storedValuesOfTheWrongTypeAreCorrupt() {
        for (sql in listOf(
            "UPDATE nodes SET change_count = 1.5 WHERE type = 'file'",
            "UPDATE nodes SET name = 7 WHERE type = 'file'",
            "UPDATE nodes SET created_at = 'one' WHERE type = 'file'",
            "UPDATE nodes SET parent_id = 'root' WHERE type = 'file'",
            "UPDATE nodes SET keep_copies = -1 WHERE type = 'file'",
        )) {
            val path = tempPath("t.amqhora")
            val f = Container.create(path).use { c -> c.createFile(Id.ROOT, "a") }
            // without the STRICT tables' type checks: as a damaged file could hold it
            rawSql(
                path,
                "PRAGMA writable_schema = ON; UPDATE sqlite_schema SET sql = replace(sql, ') STRICT', ')') " +
                    "WHERE name = 'nodes'; PRAGMA writable_schema = OFF",
            )
            rawSql(path, "PRAGMA ignore_check_constraints = ON; $sql")
            // open refuses the changed schema; read the damage through a connection of the library instead
            val session = connect(path, OpenOptions().resolve())
            try {
                assertCode(Code.CORRUPT, sql) { translate { session.existing(f) } }
            } finally {
                session.close()
            }
        }
    }

    @Test
    fun aSealedNameReadsAsEmptyWhileLocked() {
        val path = tempPath("s.amqhora")
        val f = Container.create(path).use { c -> c.createFile(Id.ROOT, "a") }
        rawSql(
            path,
            "INSERT INTO encryption_keys (id, key_id, kdf, wrapped_key, created_at) " +
                "VALUES (randomblob(16), randomblob(16), 'raw', x'00', 0); " +
                "UPDATE nodes SET name = randomblob(70), name_mac = randomblob(32) WHERE type = 'file'",
        )
        open(path).use { c ->
            val n = c.node(f)
            assertTrue(n.nameSealed && n.name == null)
            assertCode(Code.LOCKED) { c.pathOf(f) }
            assertCode(Code.LOCKED) { c.nodeAt("a") }
            assertCode(Code.LOCKED) { c.createFile(Id.ROOT, "b") }
            assertCode(Code.LOCKED) { c.rename(f, "b") }
            assertCode(Code.LOCKED) { c.createFile(Id.ROOT, "c", FileOptions(sealedName = true)) }
            val dump = c.maintenance.dump()
            assertTrue(dump.nodes.any { it.nameSealed && it.name == null && it.nameMac != null })
            assertEquals(1, dump.keys.size)
        }
    }

    @Test
    fun sealingWithoutAKeyIsNotEncrypted() {
        val c = Container.createInMemory()
        assertCode(Code.NOT_ENCRYPTED) { c.createFolder(Id.ROOT, "a", NodeOptions(sealedName = true)) }
        val f = c.createFile(Id.ROOT, "f")
        assertCode(Code.NOT_ENCRYPTED) {
            c.write(f, byteArrayOf(1), VersionOptions(mediaType = "text/plain", sealing = Sealing.SEALED))
        }
    }

    // -------------------------------------------------------------------------------------------------------------
    // Untrusted depth and counts (decisions D5, D7, F3)

    /** The ID of node [k] of a deep chain. */
    private fun deepId(k: Int): Id = Id.of(0x7f00000000000000L, k.toLong())

    /** Adds a chain of [n] folders below the root of the container at [path]: node `k` is `k` levels deep. */
    private fun deepChainInto(path: Path, n: Int) {
        val sql = StringBuilder("BEGIN;")
        for (k in n downTo 1) {
            val parent = if (k == 1) Id.ROOT else deepId(k - 1)
            sql.append(
                "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) " +
                    "VALUES (X'${deepId(k).hex()}', X'${parent.hex()}', 'folder', 'd', 0, 0, 0);",
            )
        }
        rawSql(path, sql.append("COMMIT;").toString())
    }

    // A version that is its own parent and a file that keeps "every" previous version (the largest count): pruning
    // stops after as many steps as there are versions and keeps what keeping every version keeps (decision D5).
    @Test
    fun pruningAVersionThatIsItsOwnParent() {
        val kept = ArrayList<List<Boolean>>()
        for (keep in listOf("NULL", "9223372036854775807")) {
            val path = tempPath("p.amqhora")
            val (f, v) =
                Container.create(path).use { c ->
                    val f = c.createFile(Id.ROOT, "f")
                    c.setKeepCopies(f, null)
                    f to
                        (0 until 4).map { k ->
                            c.write(f, "v$k".toByteArray(), VersionOptions(mediaType = "text/plain"))
                        }
                }
            rawSql(
                path,
                "UPDATE versions SET parent_id = id WHERE id = X'${v[1].hex()}'; " +
                    "UPDATE nodes SET keep_copies = $keep WHERE id = X'${f.hex()}'",
            )
            open(path).use { c ->
                c.write(f, "new".toByteArray(), VersionOptions(mediaType = "text/plain"))
                val now = c.versions(f).map { it.id }
                kept.add(v.map { it in now })
            }
        }
        assertEquals(kept[0], kept[1], "a huge keep_copies keeps other versions than keeping all")
    }

    // A change counted past the largest count wraps around (decisions D7, E1).
    @Test
    fun changeCountWraps() {
        val path = tempPath("w.amqhora")
        val f = Container.create(path).use { c -> c.createFile(Id.ROOT, "a") }
        rawSql(path, "UPDATE nodes SET change_count = 9223372036854775807 WHERE id = X'${f.hex()}'")
        open(path).use { c ->
            assertEquals(Long.MAX_VALUE, c.node(f).changeCount)
            c.rename(f, "b")
            assertEquals(Long.MIN_VALUE, c.node(f).changeCount)
            assertEquals(
                Long.MIN_VALUE,
                c
                    .maintenance.dump()
                    .nodes
                    .first { it.id == f.hex() }
                    .changeCount,
            )
            c.rename(f, "c")
            assertEquals(Long.MIN_VALUE + 1, c.node(f).changeCount)
        }
    }

    // A chain of parents that does not reach the root within 255 names is damage: pathOf fails with CORRUPT
    // (decision F3). A node 255 levels deep still has its path.
    @Test
    fun pathOfAChainThatDoesNotEnd() {
        val path = tempPath("deep.amqhora")
        createClosed(path)
        deepChainInto(path, 257)
        // a cycle of two folders, away from the root
        rawSql(
            path,
            "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) VALUES " +
                "(X'7f0000000000000000000000ffff0001', X'7f0000000000000000000000ffff0002', 'folder', 'a', 0, 0, 0), " +
                "(X'7f0000000000000000000000ffff0002', X'7f0000000000000000000000ffff0001', 'folder', 'b', 0, 0, 0)",
        )
        open(path).use { c ->
            assertEquals(255, c.pathOf(deepId(255)).split('/').size)
            assertCode(Code.CORRUPT) { c.pathOf(deepId(256)) }
            assertCode(Code.CORRUPT) { c.pathOf(deepId(257)) }
            assertCode(Code.CORRUPT) { c.pathOf(Id.parse("7f0000000000000000000000ffff0001")) }
            // creating below the deepest allowed folder is too deep, also through a damaged chain
            assertCode(Code.NESTED_TOO_DEEP) { c.createFolder(deepId(255), "x") }
            assertCode(Code.NESTED_TOO_DEEP) { c.createFolder(Id.parse("7f0000000000000000000000ffff0001"), "x") }
        }
    }

    // check walks down the tree through the trash too: only a cycle away from the root, with one of its folders in the
    // trash, is unreachable
    @Test
    fun reachabilityThroughTheTrash() {
        val path = tempPath("trash.amqhora")
        val cycle = listOf("7f0000000000000000000000ffff0001", "7f0000000000000000000000ffff0002")
        Container.create(path).use { c ->
            val a = c.createFolder(Id.ROOT, "a")
            val b = c.createFolder(a, "b")
            val d = c.createFolder(b, "d")
            c.createFolder(d, "e")
            c.trash.delete(b)
            c.trash.delete(c.createFolder(a, "x"))
            assertEquals(3, c.height(a))
        }
        rawSql(
            path,
            "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at, deleted_at) VALUES " +
                "(X'${cycle[0]}', X'${cycle[1]}', 'folder', 'a', 0, 0, 0, NULL), " +
                "(X'${cycle[1]}', X'${cycle[0]}', 'folder', 'b', 0, 0, 0, 5)",
        )
        open(path).use { c ->
            assertEquals(
                cycle.map { Problem(ProblemKind.UNREACHABLE_NODE, "node ${Id.parse(it)}") },
                c.maintenance.check().filter { it.kind == ProblemKind.UNREACHABLE_NODE },
            )
        }
    }

    private fun Container.height(id: Id): Long = view { it.height(id) }

    /** A container at [path] whose tree is [n] folders deep below the root, as only a damaged file can be. */
    private fun deepTree(path: Path, n: Int) {
        createClosed(path)
        deepChainInto(path, n)
    }

    /** Runs [f] on a thread with a small stack: an operation that recursed per level would overflow it. */
    private fun <T> onSmallStack(f: () -> T): T {
        var result: Result<T>? = null
        val t = Thread(null, { result = runCatching(f) }, "small stack", 1L shl 20)
        t.start()
        t.join()
        return result!!.getOrThrow()
    }

    // Copying or exporting a tree 10,000 levels deep fails with an error, never by running out of stack: a copy with
    // NESTED_TOO_DEEP, as in the other implementations, an export with CORRUPT.
    @Test
    fun deepUntrustedTree() {
        val path = tempPath("deep.amqhora")
        deepTree(path, 10_000)
        open(path).use { c ->
            val before = c.maintenance.dump()
            assertEquals(Code.NESTED_TOO_DEEP, onSmallStack { code { c.copy(deepId(1), Id.ROOT, "copy") } })
            for (format in Archive.entries) {
                val out = path.resolveSibling("out.$format")
                assertEquals(Code.CORRUPT, onSmallStack { code { c.export(out, format) } }, "$format")
                assertFalse(Files.exists(out, LinkOption.NOFOLLOW_LINKS), "$format: the export left a file")
            }
            assertEquals(before, c.maintenance.dump(), "a failed operation changed something")
        }
    }

    // Export measures depth from the root, also from a subfolder: a node more than 255 levels below the root is
    // CORRUPT wherever the export starts (decision F2), and nothing is written.
    @Test
    fun exportDepthIsMeasuredFromTheRoot() {
        val path = tempPath("deep.amqhora")
        deepTree(path, 300)
        open(path).use { c ->
            for ((from, what) in listOf(
                100 to "below a folder 100 deep",
                255 to "the folder 255 deep",
                260 to "a folder 260 deep",
            )) {
                for (format in Archive.entries) {
                    val out = path.resolveSibling("out-$from.$format")
                    assertCode(Code.CORRUPT, "$what, $format") { c.export(out, format, deepId(from)) }
                    assertFalse(Files.exists(out, LinkOption.NOFOLLOW_LINKS), "$what, $format: the export left a file")
                }
            }
        }
        // 255 levels below the root is allowed, also from a subfolder
        val ok = tempPath("ok.amqhora")
        deepTree(ok, 255)
        open(ok).use { c ->
            for (from in listOf(Id.ROOT, deepId(100), deepId(255))) {
                val out = ok.resolveSibling("out-${from.hex()}.zip")
                assertEquals(0, c.export(out, Archive.ZIP, from))
            }
        }
    }

    // Merging a copy whose tree is a chain of 10,000 folders moves the nodes that are too deep to the root in time
    // that grows about with the square of the chain, not faster (decision F4).
    @Test
    fun mergeOfADeepChainIsFast() {
        val n = 10_000
        val dir = tempDir()
        val a = dir.resolve("a.amqhora")
        val b = dir.resolve("b.amqhora")
        createClosed(a)
        Files.copy(a, b)
        // IDs fall with depth: every pass of the fix moves the node 2 deep; bottom up, so that the triggers find no
        // ancestors to walk
        val sql = StringBuilder("BEGIN;")
        for (depth in n downTo 1) {
            val parent = if (depth == 1) Id.ROOT else deepId(n + 2 - depth)
            sql.append(
                "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) " +
                    "VALUES (X'${deepId(n + 1 - depth).hex()}', X'${parent.hex()}', 'folder', 'd', 0, 0, 0);",
            )
        }
        rawSql(b, sql.append("COMMIT;").toString())
        open(a).use { ca ->
            open(b).use { cb ->
                val start = System.nanoTime()
                val conflicts = onSmallStack { ca.merge(cb) }
                val took = (System.nanoTime() - start) / 1_000_000
                assertTrue(took < 30_000, "$n folders took $took ms")
                // every move but the first leaves another folder named "d" in the root
                assertEquals(n - 255, conflicts.count { it.kind == ConflictKind.TOO_DEEP })
                assertEquals(n - 255, conflicts.count { it.kind == ConflictKind.RENAMED })
                assertEquals(2 * (n - 255), conflicts.size)
                assertEquals(emptyList(), ca.maintenance.check())
                // every folder is at most 255 levels deep now
                assertEquals(255, ca.pathOf(deepId(1)).split('/').size)
            }
        }
    }

    // Merge refuses a copy whose node with the root's ID has a tombstone, is missing, or is not the root (the root
    // under another ID): CORRUPT in either direction, and nothing changes. Another container is reported first; two
    // data keys and keys that neither copy has unlocked after it.
    @Test
    fun mergeRefusesADamagedRoot() {
        val moved = "7f0000000000000000000000ffff0099"
        val damages =
            mapOf(
                "a tombstone of the root" to "INSERT INTO tombstones (id, kind) VALUES (zeroblob(16), 'node')",
                "no root" to "DELETE FROM nodes WHERE id = zeroblob(16)",
                "the root under another ID" to
                    "UPDATE nodes SET id = X'$moved' WHERE id = zeroblob(16); " +
                    "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) " +
                    "VALUES (zeroblob(16), X'$moved', 'folder', 'r', 0, 0, 0)",
            )
        for ((what, sql) in damages) {
            val dir = tempDir()
            val a = dir.resolve("a.amqhora")
            val b = dir.resolve("b.amqhora")
            Container.create(a, cheap(DEFAULT_CHUNK_SIZE)).use { it.createFolder(Id.ROOT, "x") }
            Files.copy(a, b)
            deepChainInto(b, 300)
            rawSql(b, sql)
            Container.open(a, cheapOpen()).use { ca ->
                Container.open(b, cheapOpen()).use { cb ->
                    val dumps = listOf(ca.maintenance.dump().toJson(), cb.maintenance.dump().toJson())
                    assertCode(Code.CORRUPT, what) { ca.merge(cb) }
                    assertCode(Code.CORRUPT, what) { cb.merge(ca) }
                    assertEquals(dumps, listOf(ca.maintenance.dump().toJson(), cb.maintenance.dump().toJson()), what)
                    Container.createInMemory().use { other ->
                        assertCode(Code.OTHER_CONTAINER, what) { cb.merge(other) }
                        assertCode(Code.OTHER_CONTAINER, what) { other.merge(cb) }
                    }
                    // a data key in one copy, locked: CORRUPT comes before LOCKED
                    ca.encryption.addPassword("pw")
                    ca.encryption.lock()
                    assertCode(Code.CORRUPT, what) { cb.merge(ca) }
                    assertCode(Code.CORRUPT, what) { ca.merge(cb) }
                    // two different data keys: CORRUPT comes before WRONG_KEY
                    cb.encryption.addPassword("pw")
                    assertCode(Code.CORRUPT, what) { cb.merge(ca) }
                    assertCode(Code.CORRUPT, what) { ca.merge(cb) }
                }
            }
        }
    }

    // A failed createFileWithContent leaves no file behind: neither when the write checks fail after the node is
    // inserted, nor on a failure injected after the node and the blob are stored.
    @Test
    fun failedCreateFileWithContentLeavesNothing() {
        val c = Container.createInMemory()
        c.use {
            val create = { mediaType: String ->
                c.createFile(
                    Id.ROOT,
                    "a.txt",
                    FileOptions(
                        content = Content.of("x".toByteArray()),
                        version = VersionOptions(mediaType = mediaType, comment = "first"),
                    ),
                )
            }
            val before = c.maintenance.dump()
            assertCode(Code.INVALID_MEDIA_TYPE) { create("bad") }
            assertEquals(before, c.maintenance.dump(), "the failed write checks left changes")
            c.locked {
                it.conn.exec(
                    "CREATE TEMP TRIGGER fail BEFORE INSERT ON main.versions BEGIN SELECT RAISE(ABORT, 'boom'); END",
                )
            }
            assertFailsWith<DatabaseException> { create("text/plain") }
            assertEquals(before, c.maintenance.dump(), "the injected failure left changes")
            c.locked { it.conn.exec("DROP TRIGGER temp.fail") }
            val f = create("text/plain")
            val v = c.version(c.node(f).head!!)
            assertEquals("1" to "first", v.label to v.comment)
            assertEquals("x", c.read(f)!!.decodeToString())
        }
    }

    // Statements are cached by their SQL. A query with the same SQL inside a loop over its rows must not close the
    // loop's result set, which would end the loop early without an error.
    @Test
    fun nestedUseOfACachedStatementKeepsTheOuterLoop() {
        Container.createInMemory().use { c ->
            for (i in 1..3) c.createFolder(Id.ROOT, "f$i")
            val cols = listOf("id")
            val rest = "FROM nodes WHERE parent_id IS NOT NULL ORDER BY id"
            val seen = ArrayList<Id>()
            var inner = 0
            c.locked { s ->
                s.each(cols, rest) { r ->
                    seen.add(r.id(0))
                    inner += s.rows(cols, rest) { it.id(0) }.size
                    assertEquals(3L, s.long("SELECT count(*) FROM nodes WHERE parent_id IS NOT NULL"))
                }
            }
            assertEquals(3, seen.size, "the outer loop ended early")
            assertEquals(9, inner)
        }
    }
}
