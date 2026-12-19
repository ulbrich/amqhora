package org.amqhora

import java.nio.file.Path
import java.security.MessageDigest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * Merging beyond the conformance tests: what the model does not cover (node_properties, compression, damaged
 * payloads), writing nothing when nothing differs, speed, and the fast tree fix against the model's.
 */
class MergeTest {
    /** Writes a copy of [c] to [path] and opens it. */
    private fun copyOf(c: Container, path: Path, options: OpenOptions = OpenOptions()): Container {
        c.locked { s -> s.execute("VACUUM INTO ?", path.toAbsolutePath().toString()) }
        return Container.open(path, options)
    }

    private fun totalChanges(c: Container): Long = c.locked { it.long("SELECT total_changes()") }

    @Test
    fun mergeWithItselfOrAnIdenticalCopyWritesNothing() {
        val dir = tempDir()
        val c = Container.createInMemory()
        val png =
            byteArrayOf(0x89.toByte(), 'P'.code.toByte(), 'N'.code.toByte(), 'G'.code.toByte(), 13, 10, 26, 10) +
                "0123456789".toByteArray()
        for (i in 0 until 5) {
            val f = c.createFile(Id.ROOT, "f$i")
            for (w in 0 until 4) c.write(f, "$i $w".toByteArray(), VersionOptions(mediaType = "text/plain"))
            c.previews.set(f, png, 16)
        }
        c.trash.purge(c.createFile(Id.ROOT, "gone"))
        c.properties.set("k", "v")
        c.maintenance.collectGarbage() // a merge keeps only content a version uses
        val a = copyOf(c, dir.resolve("a.amqhora"))
        val b = copyOf(c, dir.resolve("b.amqhora"))
        val before = totalChanges(a)
        val dump = a.maintenance.dump()
        assertEquals(emptyList(), a.merge(a), "merging with itself")
        assertEquals(emptyList(), a.merge(b), "merging an identical copy")
        assertEquals(0, totalChanges(a) - before, "rows written")
        assertEquals(dump, a.maintenance.dump(), "the dump changed")
        listOf(a, b, c).forEach { it.close() }
    }

    @Test
    fun mergeEditedCopiesAndReopen() {
        val dir = tempDir()
        val c = Container.create(dir.resolve("base.amqhora"), CreateOptions(open = cheapOpen()))
        c.encryption.addPassword("pw")
        val f = c.createFile(Id.ROOT, "notes.md", FileOptions(sealedName = true))
        c.write(f, "base".toByteArray(), VersionOptions(mediaType = "text/markdown", sealing = Sealing.SEALED))
        val folder = c.createFolder(Id.ROOT, "Plain")
        val x = copyOf(c, dir.resolve("x.amqhora"), cheapOpen())
        val y = copyOf(c, dir.resolve("y.amqhora"), cheapOpen()) // stays locked
        c.close()
        x.encryption.unlock("pw")
        x.write(f, "from X".toByteArray(), VersionOptions(mediaType = "text/markdown", sealing = Sealing.SEALED))
        x.createFile(folder, "a.txt")
        y.createFile(folder, "a.txt")

        val conflicts = y.merge(x)
        assertTrue(
            conflicts.size == 1 && conflicts[0].kind == ConflictKind.RENAMED && conflicts[0].kind.text == "renamed",
            "conflicts: $conflicts",
        )
        assertTrue(y.encryption.isUnlocked, "y did not take the key of x")
        assertContentEquals("from X".toByteArray(), y.read(f))
        val names = y.children(folder).mapNotNull { it.name }.toSet()
        assertEquals(setOf("a.txt", "a (2).txt"), names)
        assertEquals(emptyList(), y.merge(x), "merging again")

        Container.createInMemory().use { other -> assertCode(Code.OTHER_CONTAINER) { y.merge(other) } }
        y.close()
        x.close()
        // the guards the merge set aside are back: the schema check on open passes
        Container.open(dir.resolve("y.amqhora"), cheapOpen()).use { z ->
            z.encryption.unlock("pw")
            assertEquals(emptyList(), z.maintenance.check(CheckOptions(content = true)))
        }
    }

    // The other copy is read in one snapshot: a change to it from another connection while the merge runs (here,
    // its chunks deleted between reading its rows and copying its content) cannot make the merge commit a blob without
    // its chunks.
    @Test
    fun mergeReadsTheOtherCopyInOneSnapshot() {
        val dir = tempDir()
        val c = Container.create(dir.resolve("base.amqhora"))
        val f = c.createFile(Id.ROOT, "f")
        val a = copyOf(c, dir.resolve("a.amqhora"))
        val bPath = dir.resolve("b.amqhora")
        val b = copyOf(c, bPath)
        c.close()
        val content = "only in b, ".repeat(1000).toByteArray()
        b.write(f, content, VersionOptions(mediaType = "text/plain"))
        var changed: Boolean? = null
        a.beforeMergeApply = {
            changed =
                try {
                    rawDb(bPath) { db ->
                        db.createStatement().use { st ->
                            st.executeUpdate("PRAGMA busy_timeout = 0")
                            st.executeUpdate("DELETE FROM blob_chunks")
                        }
                    }
                    true
                } catch (_: java.sql.SQLException) {
                    false // the merge's read transaction holds the file
                }
        }
        a.merge(b)
        a.beforeMergeApply = null
        assertEquals(false, changed, "the other copy changed while the merge read it")
        assertContentEquals(content, a.read(f))
        listOf(a, b).forEach { it.close() }
    }

    // Content of the other copy whose chunks are missing or do not add up to its size is CORRUPT, and nothing is
    // written.
    @Test
    fun mergeRefusesContentWithMissingChunks() {
        val dir = tempDir()
        val c = Container.create(dir.resolve("base.amqhora"), CreateOptions(chunkSize = 1024))
        val f = c.createFile(Id.ROOT, "f")
        val a = copyOf(c, dir.resolve("a.amqhora"))
        c.close()
        val damages =
            listOf(
                "DELETE FROM blob_chunks",
                "DELETE FROM blob_chunks WHERE seq = 1",
                "UPDATE blob_chunks SET data = substr(data, 1, 10) WHERE seq = 1",
                "UPDATE blob_chunks SET seq = seq + 10",
                "UPDATE blob_chunks SET size = size - 1 WHERE seq = 1",
            )
        var applied = false
        a.beforeMergeApply = { applied = true }
        for ((i, damage) in damages.withIndex()) {
            val bPath = dir.resolve("b$i.amqhora")
            a.locked { s -> s.execute("VACUUM INTO ?", bPath.toAbsolutePath().toString()) }
            Container.open(bPath).use {
                it.write(f, ByteArray(3000) { k -> k.toByte() }, VersionOptions(mediaType = "text/plain"))
            }
            rawSql(bPath, damage)
            val dump = a.maintenance.dump()
            Container.open(bPath).use { b -> assertCode(Code.CORRUPT, damage) { a.merge(b) } }
            assertEquals(dump, a.maintenance.dump(), "the failed merge changed something")
            assertFalse(applied, "$damage: the damage came out after the checks")
        }
        a.close()
    }

    @Test
    fun mergeKeyErrors() {
        val dir = tempDir()
        val c = Container.createInMemory(CreateOptions(open = cheapOpen()))
        val a = copyOf(c, dir.resolve("a.amqhora"), cheapOpen())
        val b = copyOf(c, dir.resolve("b.amqhora"), cheapOpen())
        a.encryption.addPassword("pw")
        a.encryption.lock()
        assertCode(Code.LOCKED, "both locked") { b.merge(a) }
        b.encryption.addPassword("pw") // a data key of its own
        assertCode(Code.WRONG_KEY, "two data keys") { b.merge(a) }
        a.encryption.unlock("pw")
        b.encryption.lock()
        assertCode(Code.WRONG_KEY, "two data keys") { b.merge(a) }
        assertFalse(b.encryption.isUnlocked, "a failed merge left b unlocked")
        listOf(a, b, c).forEach { it.close() }
    }

    /**
     * A copy without keys that holds a sealed name (a damaged file) is `LOCKED` for a merge that must seal the name
     * anew, in either direction; nothing changes.
     */
    @Test
    fun mergeOfASealedNameWithoutKeysIsLocked() {
        val dir = tempDir()
        val c = Container.createInMemory()
        c.createFile(Id.ROOT, "f")
        val a = copyOf(c, dir.resolve("a.amqhora"))
        val b = copyOf(c, dir.resolve("b.amqhora"))
        b.sql("UPDATE nodes SET name = x'61', name_mac = zeroblob(32) WHERE parent_id IS NOT NULL")
        val dumpA = a.maintenance.dump()
        val dumpB = b.maintenance.dump()
        assertCode(Code.LOCKED, "a from b") { a.merge(b) }
        assertCode(Code.LOCKED, "b from a") { b.merge(a) }
        assertEquals(dumpA, a.maintenance.dump(), "a failed merge changed a")
        assertEquals(dumpB, b.maintenance.dump(), "a failed merge changed b")
        listOf(a, b, c).forEach { it.close() }
    }

    @Test
    fun mergeNodePropertiesTheSameWayInBothDirections() {
        val dir = tempDir()
        val c = Container.createInMemory()
        val f = c.createFile(Id.ROOT, "f")
        val g = c.createFile(Id.ROOT, "g")
        val a = copyOf(c, dir.resolve("a.amqhora"))
        val b = copyOf(c, dir.resolve("b.amqhora"))

        fun prop(on: Container, n: Id, k: String, v: SqlValue) =
            on.sql("INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)", n, k, v)
        prop(a, f, "k", SqlValue.text("1"))
        prop(a, f, "only-a", SqlValue.text("a"))
        prop(a, f, "n", SqlValue.Integer(7))
        prop(a, f, "mixed", SqlValue.Blob(byteArrayOf(1)))
        prop(a, g, "k", SqlValue.text("a"))
        prop(b, f, "k", SqlValue.text("2"))
        prop(b, f, "only-b", SqlValue.text("b"))
        prop(b, f, "n", SqlValue.Real(6.5))
        prop(b, f, "mixed", SqlValue.text("text"))
        prop(b, g, "k", SqlValue.text("b"))
        b.trash.purge(g)
        val x = copyOf(a, dir.resolve("x.amqhora"))
        val y = copyOf(b, dir.resolve("y.amqhora"))
        x.merge(b)
        y.merge(a)

        fun props(on: Container): List<String> = on.locked { s ->
            s
                .conn.prepareStatement(
                    "SELECT lower(hex(node_id)), key, quote(value) FROM node_properties ORDER BY 1, 2",
                ).executeQuery()
                .use { rs ->
                    val out = ArrayList<String>()
                    while (rs.next()) out.add("${rs.getString(1)} ${rs.getString(2)}=${rs.getString(3)}")
                    out
                }
        }
        val h = f.hex()
        val want = listOf("$h k='2'", "$h mixed=X'01'", "$h n=7", "$h only-a='a'", "$h only-b='b'")
        assertEquals(want, props(x), "x")
        assertEquals(want, props(y), "y")
        listOf(a, b, c, x, y).forEach { it.close() }
    }

    // Decision G1: role, node property values, signer, key label and kdf_params are copied with their exact bytes and
    // type, also when they are not UTF-8 (sqlite-jdbc's setString threw on them), the same in both directions; of
    // two labels of one key row, the larger by bytes wins.
    @Test
    fun mergeCopiesOpaqueValuesByteForByte() {
        val dir = tempDir()
        val (c, _) = testContainer(dir.resolve("c.amqhora"))
        c.encryption.addPassword("pw", "base label")
        val f = c.createFolder(Id.ROOT, "f")
        val file = c.createFile(Id.ROOT, "file")
        val v = c.write(file, "x".toByteArray(), VersionOptions(mediaType = "text/plain"))
        val sig = c.signatures.signVersion(file, v, SigningKey.fromSeed(ByteArray(32) { 3 }), "signer")
        val a = copyOf(c, dir.resolve("a.amqhora"), cheapOpen())
        val b = copyOf(c, dir.resolve("b.amqhora"), cheapOpen())
        a.encryption.unlock("pw")
        b.encryption.unlock("pw")
        b.encryption.addPassword("second", "second")
        a.sql("UPDATE encryption_keys SET label = 'aaa' WHERE label = 'base label'")
        b.sql("UPDATE encryption_keys SET label = CAST(x'ff' AS TEXT) WHERE label = 'second'")
        b.sql("UPDATE encryption_keys SET label = 'zzz' WHERE label = 'base label'")
        b.sql("UPDATE nodes SET role = CAST(x'ff00efbbbf' AS TEXT), changed_at = changed_at + 1 WHERE id = ?", f)
        b.sql("INSERT INTO node_properties (node_id, key, value) VALUES (?, 'k', CAST(x'efbbbf7800ff' AS TEXT))", f)
        b.sql("UPDATE signatures SET signer = CAST(x'ff41' AS TEXT) WHERE id = ?", sig)
        val x = copyOf(a, dir.resolve("x.amqhora"), cheapOpen())
        val y = copyOf(b, dir.resolve("y.amqhora"), cheapOpen())
        x.encryption.unlock("pw")
        y.encryption.unlock("pw")
        x.merge(b)
        y.merge(a)

        fun stored(c: Container): List<String> = c.locked { s ->
            val out = ArrayList<String>()
            for (q in listOf(
                "SELECT typeof(role) || ' ' || hex(role) FROM nodes ORDER BY id",
                "SELECT typeof(value) || ' ' || hex(value) FROM node_properties ORDER BY node_id, key",
                "SELECT typeof(signer) || ' ' || hex(signer) FROM signatures ORDER BY id",
                "SELECT typeof(label) || ' ' || hex(label) || ' ' || hex(kdf_params) FROM encryption_keys ORDER BY id",
            )) {
                s.conn.prepareStatement(q).executeQuery().use { rs -> while (rs.next()) out.add(rs.getString(1)) }
            }
            out
        }
        val merged = stored(x)
        assertEquals(merged, stored(y), "the merge is not symmetric")
        assertTrue("text FF00EFBBBF" in merged, "role: $merged")
        assertTrue("text EFBBBF7800FF" in merged, "node property: $merged")
        assertTrue("text FF41" in merged, "signer: $merged")
        assertTrue(merged.any { it.startsWith("text FF ") }, "the new key's label: $merged")
        assertTrue(merged.any { it.startsWith("text 7A7A7A ") }, "the larger label wins: $merged")
        assertEquals(stored(b).filter { it.startsWith("text FF ") }, merged.filter { it.startsWith("text FF ") })
        // merging again changes nothing
        val before = totalChanges(x)
        x.merge(b)
        y.merge(a)
        assertEquals(0, totalChanges(x) - before, "a second merge wrote rows")
        assertEquals(merged, stored(y))
        listOf(a, b, c, x, y).forEach { it.close() }
    }

    @Test
    fun mergeKeepsCompression() {
        val dir = tempDir()
        val c = Container.createInMemory()
        val f = c.createFile(Id.ROOT, "f")
        val a = copyOf(c, dir.resolve("a.amqhora"))
        val b = copyOf(c, dir.resolve("b.amqhora"))
        b.write(f, "abc".toByteArray(), VersionOptions(mediaType = "text/plain"))
        b.sql("UPDATE blobs SET compression = 'deflate'")
        a.merge(b)
        val compression =
            a.locked { s -> s.row(listOf("compression"), "FROM blobs") { it.text(0) } }
        assertEquals("deflate", compression)
        assertCode(Code.UNSUPPORTED_VERSION, "reading compressed content") { a.read(f) }
        listOf(a, b, c).forEach { it.close() }
    }

    @Test
    fun mergeDropsASignatureWhosePayloadIsNotUtf8() {
        val dir = tempDir()
        val c = Container.createInMemory()
        val f = c.createFile(Id.ROOT, "f")
        val v = c.write(f, "abc".toByteArray(), VersionOptions(mediaType = "text/plain"))
        val a = copyOf(c, dir.resolve("a.amqhora"))
        val b = copyOf(c, dir.resolve("b.amqhora"))
        val sid = b.signatures.signVersion(f, v, SigningKey.fromSeed(ByteArray(32)))
        b.sql("UPDATE signatures SET payload = x'ff'")
        // a never had the signature: nothing to report there; b loses it
        assertEquals(emptyList(), a.merge(b))
        assertTrue(a.signatures.all().isEmpty(), "signatures left")
        assertEquals(listOf(Conflict(ConflictKind.UNSIGNED, sid)), b.merge(a))
        assertTrue(b.signatures.all().isEmpty(), "signatures left")
        listOf(a, b, c).forEach { it.close() }
    }

    @Test
    fun versionStringsWithNumbersOfAnySize() {
        val big = "99999999999999999999" // more than a Long
        assertEquals("100000000000000000000", incrementLabel(big))
        assertEquals("2.1.100000000000000000000", incrementLabel("2.1.$big"))
        for ((parent, v, want) in listOf(
            Triple(big, "100000000000000000000", true),
            Triple("100000000000000000000", big, false),
            Triple(big, "$big.1.1", true),
            Triple("2", "10", true),
            Triple("10", "9", false),
            Triple("2.1.1", "2.1.2", true),
            Triple("2.1.1", "2.2.1", false),
        )) {
            assertEquals(want, descendsFrom(parent, v), "descendsFrom($parent, $v)")
        }
    }

    // Merges two copies of 4,000 files written 20 times each (as pruning leaves them: the current version and 19
    // version tombstones), each copy with a new version of half of the files.
    @Test
    fun mergeSpeed() {
        val files = 4000
        val writes = 20
        val n = writes.toLong()
        val dir = tempDir()
        val c = Container.createInMemory()

        fun id(k: Int) = Id.of(String.format("%016d", k).toByteArray())
        val ids = ArrayList<Id>()
        c.locked { s ->
            s.write { t ->
                for (k in 0 until files) {
                    val f = id(k + 1)
                    ids.add(f)
                    t.execute(
                        "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at, " +
                            "change_count) VALUES (?, ?, 'file', ?, 0, ?, 0, ?)",
                        f,
                        Id.ROOT,
                        "f$k",
                        n,
                        n,
                    )
                    for (w in 1 until writes) {
                        t.execute(
                            "INSERT INTO tombstones VALUES (?, 'version', ?, ?)",
                            id(files + k * writes + w),
                            f,
                            w.toString(),
                        )
                    }
                    val content = "$k $writes".toByteArray()
                    val hash = MessageDigest.getInstance("SHA-256").digest(content)
                    val v = id(files + k * writes + writes)
                    t.execute("INSERT INTO blobs (hash, size) VALUES (?, ?)", hash, content.size)
                    t.execute("INSERT INTO blob_chunks VALUES (?, 0, ?, ?)", hash, content.size, content)
                    t.execute(
                        "INSERT INTO versions (id, node_id, version, blob_hash, media_type, created_at) " +
                            "VALUES (?, ?, ?, ?, 'text/plain', ?)",
                        v,
                        f,
                        writes.toString(),
                        hash,
                        n,
                    )
                    t.execute("UPDATE nodes SET head_version_id = ? WHERE id = ?", v, f)
                }
            }
        }
        val a = copyOf(c, dir.resolve("a.amqhora"))
        val b = copyOf(c, dir.resolve("b.amqhora"))
        for ((k, f) in ids.withIndex()) {
            val side = if (k % 2 == 1) b else a
            side.write(f, "$k new".toByteArray(), VersionOptions(mediaType = "text/plain"))
        }
        val start = System.nanoTime()
        val conflicts = a.merge(b)
        val took = (System.nanoTime() - start) / 1_000_000
        println("$files files, $writes writes each: merged in $took ms")
        assertTrue(conflicts.isEmpty(), "${conflicts.size} conflicts")
        assertTrue(took < 60_000, "merging took $took ms")
        val problems = a.maintenance.check(CheckOptions(content = true))
        assertTrue(problems.isEmpty(), "problems: ${problems.take(3)}")
        listOf(a, b, c).forEach { it.close() }
    }

    // A write after a version string beyond a Long continues it as digits, as in Dart.
    @Test
    fun writeAfterAHugeVersionString() {
        Container.createInMemory().use { c ->
            val f = c.createFile(Id.ROOT, "f")
            c.setKeepCopies(f, null)
            c.write(f, "1".toByteArray(), VersionOptions(mediaType = "text/plain"))
            c.sql("UPDATE versions SET version = '99999999999999999999'")
            c.write(f, "2".toByteArray(), VersionOptions(mediaType = "text/plain"))
            assertEquals("100000000000000000000", c.versions(f).last().label)
        }
    }

    // A merge sets its guard triggers aside and puts them back: if one is missing it fails instead of putting back
    // fewer.
    @Test
    fun mergeWithAGuardMissingFails() {
        val dir = tempDir()
        val c = Container.create(dir.resolve("base.amqhora"))
        val x = copyOf(c, dir.resolve("x.amqhora"))
        c.close()
        x.createFile(Id.ROOT, "a.txt")
        val y = copyOf(x, dir.resolve("y.amqhora"))
        x.createFile(Id.ROOT, "b.txt")
        y.locked { it.conn.exec("DROP TRIGGER ${MERGE_GUARDS.last()}") }
        assertCode(Code.CORRUPT) { y.merge(x) }
        x.close()
        y.close()
    }

    // A signature in both copies with the same ID but different rows: the merge chooses by data, not by side. The
    // row whose payload matches the merged version wins in both directions, and merging again changes nothing.
    @Test
    fun mergeKeepsTheIntactRowOfASignatureInBothCopies() {
        val dir = tempDir()
        val c = Container.createInMemory()
        val f = c.createFile(Id.ROOT, "f")
        val v = c.write(f, "abc".toByteArray(), VersionOptions(mediaType = "text/plain"))
        val sid = c.signatures.signVersion(f, v, SigningKey.fromSeed(ByteArray(32)), "signer")
        val want = c.signatures.all()
        for (intactInto in listOf(true, false)) {
            val intact = copyOf(c, dir.resolve("intact-$intactInto.amqhora"))
            val damaged = copyOf(c, dir.resolve("damaged-$intactInto.amqhora"))
            damaged.sql("UPDATE signatures SET payload = CAST(x'ff' || payload AS BLOB) WHERE id = ?", sid)
            val (into, from) = if (intactInto) intact to damaged else damaged to intact
            assertEquals(emptyList(), into.merge(from), "intact into $intactInto")
            assertEquals(want, into.signatures.all(), "intact into $intactInto: signatures")
            val changes = totalChanges(into)
            assertEquals(emptyList(), into.merge(from), "intact into $intactInto: merging again")
            assertEquals(0, totalChanges(into) - changes, "intact into $intactInto: merging again changed rows")
            intact.close()
            damaged.close()
        }
        c.close()
    }

    @Test
    fun suffixes() {
        assertEquals("notes (2).md", suffixed("notes.md", 2))
        assertEquals(".profile (2)", suffixed(".profile", 2))
        assertEquals("a (10)", suffixed("a", 10))
        val long = "x".repeat(255)
        assertEquals("x".repeat(251) + " (2)", suffixed(long, 2))
        val ext = "a." + "y".repeat(252)
        assertEquals(255, suffixed(ext, 2).length)
    }

    // A copy that pruned a long chain of versions the other keeps: every parent resolves through the whole chain,
    // without recursion per version (decision D9).
    @Test
    fun mergeALongPrunedChain() {
        val dir = tempDir()
        val a = Container.createInMemory()
        val f = a.createFile(Id.ROOT, "f")
        a.setKeepCopies(f, null)
        for (k in 0 until 3000) a.write(f, k.toString().toByteArray(), VersionOptions(mediaType = "text/plain"))
        val b = copyOf(a, dir.resolve("b.amqhora"))
        b.setKeepCopies(f, 0)
        assertEquals(1, b.versions(f).size)
        var conflicts: List<Conflict>? = null
        var failure: Throwable? = null
        val t =
            Thread(null, {
                try {
                    conflicts = a.merge(b)
                } catch (e: Throwable) {
                    failure = e
                }
            }, "merge", 1L shl 20)
        t.start()
        t.join()
        failure?.let { throw it }
        assertEquals(emptyList(), conflicts)
        assertEquals(1, a.versions(f).size)
        a.close()
        b.close()
    }

    // -------------------------------------------------------------------------------------------------------------
    // The tree fix against the model's

    /** The model's `fixCycles` and `fixDepth`, as they read, on a map of parents: the reference the fast one must match. */
    private fun reference(nodes: List<TreeNode>): List<Pair<ConflictKind, Id>> {
        val parent = java.util.TreeMap<Id, Id?>()
        for (n in nodes) parent[n.id] = n.parent
        val changed = nodes.associate { it.id to it.changedAt }
        val count = nodes.size

        fun ancestors(id: Id): List<Id> {
            val out = ArrayList<Id>()
            var p = parent[id]
            var fuel = count
            while (p != null && fuel > 0) {
                fuel--
                out.add(p)
                p = parent[p]
            }
            return out
        }

        fun changedLast(ids: List<Id>): Id {
            var best = ids[0]
            for (y in ids.drop(1)) {
                val cy = changed.getValue(y)
                val cb = changed.getValue(best)
                if (cy > cb || (cy == cb && y > best)) best = y
            }
            return best
        }
        val order = nodes.map { it.id }
        val moves = ArrayList<Pair<ConflictKind, Id>>()
        for (round in 0..count) {
            var found: Id? = null
            var up: List<Id> = emptyList()
            for (id in order) {
                val a = ancestors(id)
                if (id in a) {
                    found = id
                    up = a
                    break
                }
            }
            if (found == null) break
            val cycle = arrayListOf(found)
            cycle.addAll(up.takeWhile { it != found })
            val mover = changedLast(cycle)
            parent[mover] = Id.ROOT
            moves.add(ConflictKind.CYCLE to mover)
        }
        for (round in 0..count) {
            val id = order.firstOrNull { ancestors(it).size > MAX_DEPTH } ?: break
            val path = (listOf(id) + ancestors(id)).filter { ancestors(it).size >= 2 }
            if (path.isEmpty()) break
            val mover = changedLast(path)
            parent[mover] = Id.ROOT
            moves.add(ConflictKind.TOO_DEEP to mover)
        }
        return moves
    }

    private fun id(k: Long): Id = Id.of(0, k)

    /** A small deterministic generator, so that failures repeat. */
    private class Rng(var state: Long) {
        fun next(n: Long): Long {
            state = state * 6364136223846793005L + 1442695040888963407L
            return java.lang.Long.remainderUnsigned(state ushr 33, n)
        }
    }

    private fun nodesOf(parents: List<Long?>, changed: List<Long>): List<TreeNode> =
        listOf(TreeNode(Id.ROOT, null, 0)) +
            parents.mapIndexed { k, p -> TreeNode(id(k + 1L), p?.let(::id), changed[k]) }

    /**
     * A test-only copy of the general depth fix the library had for a damaged root, on a sound one: cycles broken as
     * the model does, then each node too deep found by counting every depth again after each move. The reference the
     * one-walk depth fix must match on trees too large for [reference].
     */
    private fun treeMovesSlowly(nodes: List<TreeNode>): List<Pair<ConflictKind, Id>> {
        val n = nodes.size
        val index = HashMap<Id, Int>()
        for ((k, x) in nodes.withIndex()) index[x.id] = k
        val top = -1
        val missing = -2
        val up = IntArray(n) { k -> nodes[k].parent?.let { index[it] ?: missing } ?: top }
        val root = index.getValue(Id.ROOT)

        fun changedLast(ids: List<Int>): Int = ids.reduce { best, y ->
            val a = nodes[y]
            val b = nodes[best]
            if (a.changedAt > b.changedAt || (a.changedAt == b.changedAt && a.id > b.id)) y else best
        }
        val moves = ArrayList<Pair<ConflictKind, Id>>()
        while (true) {
            var cycle: List<Int>? = null
            for (k in 0 until n) {
                val way = arrayListOf(k)
                var x = up[k]
                while (x >= 0 && x != k && way.size <= n) {
                    way.add(x)
                    x = up[x]
                }
                if (x == k) {
                    cycle = way
                    break
                }
            }
            if (cycle == null) break
            val mover = changedLast(cycle)
            up[mover] = root
            moves.add(ConflictKind.CYCLE to nodes[mover].id)
        }
        while (true) {
            val depth = IntArray(n) { -1 }

            fun depthOf(k: Int): Int {
                val way = ArrayList<Int>()
                var x = k
                var d: Int
                while (true) {
                    if (depth[x] >= 0) {
                        d = depth[x]
                        break
                    }
                    way.add(x)
                    val p = up[x]
                    if (p < 0) {
                        d = if (p == missing) 1 else 0
                        way.removeAt(way.size - 1)
                        depth[x] = d
                        break
                    }
                    x = p
                }
                for (w in way.asReversed()) {
                    d++
                    depth[w] = d
                }
                return depth[k]
            }
            val found = (0 until n).firstOrNull { depthOf(it) > MAX_DEPTH } ?: break
            val path = ArrayList<Int>()
            var x = found
            while (x >= 0) {
                if (depthOf(x) >= 2) path.add(x)
                x = up[x]
            }
            val mover = changedLast(path)
            up[mover] = root
            moves.add(ConflictKind.TOO_DEEP to nodes[mover].id)
        }
        return moves
    }

    // Random trees with cycles, long chains, missing parents and a few nodes with equal times: the moves equal the
    // model's.
    @Test
    fun sameMovesAsTheModel() {
        val rng = Rng(7)
        for (round in 0 until 300) {
            val n = 1 + rng.next(if (round % 10 == 0) 400 else 40).toInt()
            val parents = ArrayList<Long?>(n)
            for (k in 0 until n) {
                val p =
                    when (rng.next(10)) {
                        0L -> 0L // the root
                        1L -> rng.next(n + 3L) // anywhere, or missing
                        else -> if (k > 0) k.toLong() else 0L // a chain: the node before
                    }
                parents.add(p)
            }
            val changed = (0 until n).map { rng.next(4) }
            // merge refuses a damaged root, so the root is always there, without a parent
            val nodes = nodesOf(parents, changed)
            assertEquals(reference(nodes), treeMoves(nodes), "round $round")
        }
    }

    // A chain of 600 folders whose IDs fall with depth, all changed at once: every pass moves the node at depth 2.
    @Test
    fun fallingChain() {
        val n = 600L
        val parents = (1..n).map { k -> if (k == n) 0L else k + 1 }
        val nodes = nodesOf(parents, List(n.toInt()) { 0L })
        val moves = treeMoves(nodes)
        assertEquals((n - MAX_DEPTH).toInt(), moves.size)
        assertEquals(reference(nodes), moves)
    }

    // Larger random trees made of long chains: the one-walk depth fix (Go's) moves the same nodes as the general one.
    @Test
    fun depthFixMatchesTheGeneralOne() {
        val rng = Rng(11)
        var deepRounds = 0
        for (round in 0 until 60) {
            val n = 300 + rng.next(1500).toInt()
            val parents = ArrayList<Long?>(n)
            for (k in 0 until n) {
                val p =
                    when (rng.next(500)) {
                        0L -> 0L
                        1L -> rng.next(n + 3L)
                        2L -> if (k > 0) rng.next(k.toLong()) + 1 else 0L
                        else -> if (k > 0) k.toLong() else 0L
                    }
                parents.add(p)
            }
            val changed = (0 until n).map { rng.next(6) }
            val nodes = nodesOf(parents, changed)
            val moves = treeMoves(nodes)
            if (moves.any { it.first == ConflictKind.TOO_DEEP }) deepRounds++
            assertEquals(treeMovesSlowly(nodes), moves, "round $round")
        }
        assertTrue(deepRounds >= 20, "only $deepRounds rounds had nodes too deep")
    }

    // A chain of 40,000 folders whose IDs fall with depth: every pass moves the node at depth 2, in one walk.
    @Test
    fun chainOf40000IsFast() {
        val n = 40_000L
        val parents = (1..n).map { k -> if (k == n) 0L else k + 1 }
        val nodes = nodesOf(parents, List(n.toInt()) { 5L })
        val start = System.nanoTime()
        val moves = treeMoves(nodes)
        val took = (System.nanoTime() - start) / 1_000_000
        assertTrue(took < 20_000, "took $took ms")
        assertEquals((MAX_DEPTH until n).reversed().map { ConflictKind.TOO_DEEP to id(it) }, moves)
    }

    /**
     * A chain of [depth] folders changed later the deeper they are, plus [leaves] nodes with smaller IDs, one under each
     * of its lowest folders. Each leaf is too deep and moves the folder above it.
     */
    private fun chainWithLeaves(depth: Long, leaves: Long): List<TreeNode> {
        fun chain(k: Long) = id(1_000_000 + k)
        val nodes = arrayListOf(TreeNode(Id.ROOT, null, 0))
        for (j in 0 until leaves) nodes.add(TreeNode(id(j + 1), chain(depth - j), 0))
        for (k in 1..depth) nodes.add(TreeNode(chain(k), if (k == 1L) Id.ROOT else chain(k - 1), k))
        return nodes
    }

    // Walking each leaf's path up to the root took quadratic time.
    @Test
    fun chainWithLeavesIsFast() {
        val depth = 40_000L
        val leaves = 20_000L
        val nodes = chainWithLeaves(depth, leaves)
        val start = System.nanoTime()
        val moves = treeMoves(nodes)
        val took = (System.nanoTime() - start) / 1_000_000
        // one per leaf, then every 255th of the rest of the chain
        assertEquals((leaves + (depth - leaves - 1) / MAX_DEPTH).toInt(), moves.size)
        assertTrue(took < 500, "took $took ms")
    }

    /**
     * The moves with the depth fix this replaced, which walks the whole path of each node too deep: cycles broken as
     * [treeMoves] does, then for each node too deep the moves from one walk up.
     */
    private fun treeMovesByPathWalk(nodes: List<TreeNode>): List<Pair<ConflictKind, Id>> {
        val n = nodes.size
        val index = HashMap<Id, Int>()
        for ((k, x) in nodes.withIndex()) index[x.id] = k
        val top = -1
        val missing = -2
        val up = IntArray(n) { k -> nodes[k].parent?.let { index[it] ?: missing } ?: top }
        val root = index.getValue(Id.ROOT)
        val moves = ArrayList(treeMoves(nodes).filter { it.first == ConflictKind.CYCLE })
        for ((_, mover) in moves) up[index.getValue(mover)] = root

        fun later(x: Int, y: Int): Boolean {
            val a = nodes[x]
            val b = nodes[y]
            return a.changedAt > b.changedAt || (a.changedAt == b.changedAt && a.id > b.id)
        }
        val path = ArrayList<Int>()
        val marks = ArrayList<Int>()
        for (start in 0 until n) {
            path.clear()
            path.add(start)
            var x = up[start]
            while (path.size <= n && x >= 0) {
                path.add(x)
                x = up[x]
            }
            var depth = path.size - 1 + if (x == missing) 1 else 0
            if (depth <= MAX_DEPTH) continue
            marks.clear()
            for (i in 0 until depth - 1) {
                if (marks.isEmpty() || later(path[i], path[marks.last()])) marks.add(i)
            }
            while (depth > MAX_DEPTH) {
                val i = marks.removeAt(marks.size - 1)
                up[path[i]] = root
                moves.add(ConflictKind.TOO_DEEP to nodes[path[i]].id)
                depth = i + 1
            }
        }
        return moves
    }

    // Random trees with cycles, chains deeper than 255 levels and missing parents: the same moves as the depth fix
    // this replaced.
    @Test
    fun sameMovesAsByPathWalk() {
        val rng = Rng(13)
        var deepRounds = 0
        for (round in 0 until 300) {
            val n = 1 + rng.next(1500).toInt()
            val jumps = listOf(1L, 5L, 30L)[rng.next(3).toInt()]
            val parents = ArrayList<Long?>(n)
            for (k in 0 until n) {
                val x = rng.next(1000)
                parents.add(
                    when {
                        x < jumps || k == 0 -> rng.next(n + 1L) // anywhere: a cycle or a branch
                        x < jumps + 3 -> n + 5L // missing
                        x < jumps + 6 -> 0L
                        else -> k.toLong()
                    },
                )
            }
            val changed =
                when (round % 3) {
                    0 -> (0 until n).map { rng.next(5) }
                    1 -> (0 until n).map { it.toLong() }
                    else -> (0 until n).map { -it.toLong() }
                }
            val nodes = nodesOf(parents, changed)
            val moves = treeMoves(nodes)
            if (moves.any { it.first == ConflictKind.TOO_DEEP }) deepRounds++
            assertEquals(treeMovesByPathWalk(nodes), moves, "round $round")
        }
        assertTrue(deepRounds >= 50, "only $deepRounds rounds had nodes too deep")
    }

    // 3,000 versions on top of one, whose strings do not descend from it ("1.k.1" on "5"): each gets a new branch.
    // Finding a free branch looked at every string for every branch number, for each version.
    @Test
    fun manyVersionStringsToFixAreFast() {
        val versions = 3000
        val dir = tempDir()
        val (c, _) = testContainer(dir.resolve("c.amqhora"))
        val f = c.createFile(Id.ROOT, "f")
        c.setKeepCopies(f, null)
        c.locked { s ->
            s.write { t ->
                val first = id(1_000_000L)
                for (k in 0 until versions) {
                    val content = "$k".toByteArray()
                    val hash = MessageDigest.getInstance("SHA-256").digest(content)
                    t.execute("INSERT INTO blobs (hash, size) VALUES (?, ?)", hash, content.size)
                    t.execute("INSERT INTO blob_chunks VALUES (?, 0, ?, ?)", hash, content.size, content)
                    t.execute(
                        "INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, created_at) " +
                            "VALUES (?, ?, ?, ?, ?, 'text/plain', ?)",
                        id(1_000_000L + k),
                        f,
                        if (k == 0) null else first,
                        if (k == 0) "5" else "1.$k.1",
                        hash,
                        k.toLong(),
                    )
                }
                t.execute("UPDATE nodes SET head_version_id = ? WHERE id = ?", id(1_000_000L + versions - 1), f)
            }
        }
        val a = copyOf(c, dir.resolve("a.amqhora"))
        val b = copyOf(c, dir.resolve("b.amqhora"))
        val start = System.nanoTime()
        val conflicts = a.merge(b)
        val took = (System.nanoTime() - start) / 1_000_000
        println("$versions version strings fixed in $took ms")
        assertTrue(took < 60_000, "merging took $took ms")
        assertEquals(
            versions - 1,
            conflicts.count {
                it.kind == ConflictKind.RENUMBERED
            },
            "${conflicts.size} conflicts",
        )
        val labels = a.versions(f).map { it.label }
        assertEquals((listOf("5") + (1 until versions).map { "5.$it.1" }).sorted(), labels.sorted())
        listOf(a, b, c).forEach { it.close() }
    }

    @Test
    fun mergeOnAClosedContainer() {
        val dir = tempDir()
        val c = Container.create(dir.resolve("base.amqhora"))
        val other = copyOf(c, dir.resolve("other.amqhora"))
        c.close()
        assertFailsWith<ContainerClosedException>("with itself") { c.merge(c) }
        assertFailsWith<ContainerClosedException>("into a closed one") { c.merge(other) }
        assertFailsWith<ContainerClosedException>("from a closed one") { other.merge(c) }
        other.close()
    }
}
