package org.amqhora

import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Content, versions, the version trash and pruning. */
class ContentTest {
    private fun text(s: String) = s.toByteArray()

    @Test
    fun binaryContentInChunks() {
        val c = Container.createInMemory(CreateOptions(chunkSize = 1000))
        val data = ByteArray(2500) { it.toByte() }
        val file = c.createFile(Id.ROOT, "data.bin")
        assertNull(c.read(file), "a new file has content")
        val v = c.write(file, data, VersionOptions(mediaType = "application/octet-stream"))
        assertContentEquals(data, c.read(file))
        assertEquals(
            listOf(DumpBlob(c.version(v).hash.hex(), 2500, listOf(1000, 1000, 500), false)),
            c.maintenance.dump().blobs,
        )
    }

    @Test
    fun versions() {
        val (c, _) = testContainer()
        c.use {
            val file = c.createFile(Id.ROOT, "a.txt")
            c.setKeepCopies(file, null)
            val v1 = c.write(file, text("one"), VersionOptions(mediaType = "text/plain", author = "Jane"))
            val v2 = c.write(file, text("two"), VersionOptions(mediaType = "text/plain", comment = ""))
            c.setHead(file, v1)
            val v3 = c.write(file, text("branch"), VersionOptions(mediaType = "text/plain"))

            assertEquals(listOf("1", "2", "1.1.1"), c.versions(file).map { it.label })
            assertEquals(v3, c.node(file).head)
            assertContentEquals(text("two"), c.readVersion(file, v2))
            val first = c.version(v1)
            assertEquals("Jane", first.createdBy)
            assertNull(first.parent)
            assertNull(c.version(v2).comment, "an empty comment is none")
            val v4 = c.revert(file, v2, VersionOptions(comment = "Back to two"))
            assertContentEquals(text("two"), c.read(file))
            val reverted = c.version(v4)
            assertEquals(v3, reverted.parent)
            assertEquals("Back to two", reverted.comment)
        }
    }

    @Test
    fun keepCopies() {
        val (c, _) = testContainer()
        c.use {
            val file = c.createFile(Id.ROOT, "a.txt")
            assertEquals(DEFAULT_KEEP_COPIES, c.node(file).keepCopies)
            assertEquals(0L, c.node(c.createFolder(Id.ROOT, "F")).keepCopies)
            // the head and three previous versions stay; the fifth write prunes the first
            val ids = listOf("one", "two", "three", "four").map {
                c.write(file, text(it), VersionOptions(mediaType = "text/plain"))
            }
            c.version(ids[0])
            c.write(file, text("five"), VersionOptions(mediaType = "text/plain"))
            assertCode(Code.NOT_FOUND, "five versions: the first was not pruned") { c.version(ids[0]) }
            c.setKeepCopies(file, 0)
            assertCode(Code.NOT_FOUND, "keeping 0: the fourth was not pruned") { c.version(ids[3]) }
            c.setKeepCopies(file, null)
            assertNull(c.node(file).keepCopies)
            assertFailsWith<InvalidArgumentException> { c.setKeepCopies(file, -1) }
            c.setKeepCopies(file, Long.MAX_VALUE)
        }
    }

    @Test
    fun versionTrash() {
        val (c, _) = testContainer()
        c.use {
            val file = c.createFile(Id.ROOT, "a.txt")
            c.setKeepCopies(file, null)
            val v1 = c.write(file, text("one"), VersionOptions(mediaType = "text/plain"))
            val v2 = c.write(file, text("two"), VersionOptions(mediaType = "text/plain"))
            assertCode(Code.IS_HEAD) { c.trash.deleteVersion(file, v2) }
            c.trash.deleteVersion(file, v1)
            assertTrue(c.version(v1).isDeleted)
            // a version in the trash can still be read
            assertContentEquals(text("one"), c.readVersion(file, v1))
            c.trash.empty()
            assertNull(c.version(v2).parent, "the child of a hard-deleted version keeps its parent")
            c.maintenance.collectGarbage()
            assertEquals(1, c.maintenance.dump().blobs.size)
        }
    }

    @Test
    fun damagedContent() {
        val path = tempPath("x.amqhora")
        val file =
            Container.create(path).use { c ->
                c.createFile(Id.ROOT, "a.txt").also {
                    c.write(it, text("hello"), VersionOptions(mediaType = "text/plain"))
                }
            }
        rawSql(path, "UPDATE blob_chunks SET data = CAST('jello' AS BLOB)")
        open(path).use { c -> assertCode(Code.CORRUPT) { c.read(file) } }
    }

    @Test
    fun contentNeedsAFile() {
        val (c, _) = testContainer()
        c.use {
            val folder = c.createFolder(Id.ROOT, "F")
            assertCode(Code.NOT_A_FILE) { c.read(folder) }
        }
    }

    @Test
    fun versionOfAnotherFile() {
        val (c, _) = testContainer()
        c.use {
            val a = c.createFile(Id.ROOT, "a")
            val b = c.createFile(Id.ROOT, "b")
            c.write(a, text("A"), VersionOptions(mediaType = "text/plain"))
            val vb = c.write(b, text("B"), VersionOptions(mediaType = "text/plain"))
            assertCode(Code.NOT_FOUND) { c.setHead(a, vb) }
            assertCode(Code.NOT_FOUND) { c.readVersion(a, vb) }
            assertCode(Code.NOT_FOUND) { c.revert(a, vb) }
        }
    }

    @Test
    fun readWithoutAndWithEmptyContent() {
        val (c, _) = testContainer()
        c.use {
            val f = c.createFile(Id.ROOT, "f")
            assertNull(c.read(f))
            c.write(f, ByteArray(0), VersionOptions(mediaType = "text/plain"))
            assertContentEquals(ByteArray(0), c.read(f))
        }
    }

    @Test
    fun operationsThatChangeNothingCountNothing() {
        val (c, _) = testContainer()
        c.use {
            val dir = c.createFolder(Id.ROOT, "d")
            val f = c.createFile(dir, "f")
            val v = c.write(f, text("x"), VersionOptions(mediaType = "text/plain"))
            val before = c.node(f)
            c.rename(f, "f")
            c.move(f, dir)
            c.setDeletable(f, true)
            c.setWritable(f, true)
            c.setHead(f, v)
            c.setKeepCopies(f, DEFAULT_KEEP_COPIES)
            assertEquals(before, c.node(f))
            assertCode(Code.NOT_A_FILE) { c.setWritable(dir, false) }
        }
    }

    @Test
    fun compressedContentIsUnsupported() {
        val path = tempPath("c.amqhora")
        Container.create(path).use { c ->
            val f = c.createFile(Id.ROOT, "f")
            c.write(f, text("x"), VersionOptions(mediaType = "text/plain"))
            rawSql(path, "UPDATE blobs SET compression = 'deflate'")
            assertCode(Code.UNSUPPORTED_VERSION) { c.read(f) }
        }
    }

    @Test
    fun textThatIsNotUnicodeIsInvalid() {
        val (c, _) = testContainer()
        c.use {
            val f = c.createFile(Id.ROOT, "f")
            assertCode(Code.INVALID_TEXT) {
                c.write(f, text("x"), VersionOptions(mediaType = "text/plain", comment = "\uD800"))
            }
            assertCode(Code.INVALID_TEXT) {
                c.write(f, text("x"), VersionOptions(mediaType = "text/plain", author = "a\uDC00"))
            }
            assertCode(Code.INVALID_TEXT) {
                c.write(f, text("x"), VersionOptions(mediaType = "text/plain", "x".repeat(65537)))
            }
            assertCode(Code.INVALID_NAME) { c.createFile(Id.ROOT, "\uD800") }
            assertCode(Code.INVALID_NAME) { c.rename(f, "\uDFFF") }
            assertCode(Code.INVALID_MEDIA_TYPE) { c.write(f, text("x"), VersionOptions(mediaType = "text/pl\u00e4in")) }
        }
    }

    @Test
    fun incrementsLabels() {
        for ((a, b) in listOf(
            "1" to "2",
            "9" to "10",
            "1.2.99" to "1.2.100",
            "99999999999999999999" to "100000000000000000000",
        )) {
            assertEquals(b, incrementLabel(a))
        }
    }

    /**
     * The version string of a new version as it was computed before it read only the strings that can collide: from
     * every version and tombstone of the file.
     */
    private fun labelFromEverything(c: Container, file: Id): String {
        val head = c.node(file).head ?: return "1"
        return c.locked { s ->
            val used = HashSet<String>()
            var parentLabel = ""
            var hasChild = false
            s.each(listOf("id", "parent_id", "version"), "FROM versions WHERE node_id = ?", file) {
                if (it.id(0) == head) parentLabel = it.text(2)
                if (it.idOrNull(1) == head) hasChild = true
                used.add(it.text(2))
            }
            s.each(listOf("version"), "FROM tombstones WHERE node_id = ?", file) { r ->
                r.textOrNull(0)?.let(used::add)
            }
            val next = incrementLabel(parentLabel)
            if (!hasChild && next !in used) return@locked next
            val prefix = "$parentLabel."
            val branches = HashSet<String>()
            for (u in used) {
                if (!u.startsWith(prefix)) continue
                val dot = u.indexOf('.', prefix.length)
                if (dot >= 0) branches.add(u.substring(prefix.length, dot))
            }
            (1L..used.size.toLong() + 1).first { it.toString() !in branches }.let { "$prefix$it.1" }
        }
    }

    // The next version string reads only what can collide with it; with many tombstones and branches, the strings are
    // those it gave when it read every version and tombstone of the file.
    @Test
    fun versionStringsWithManyTombstones() {
        val c = Container.createInMemory()
        val f = c.createFile(Id.ROOT, "f")
        val other = c.createFile(Id.ROOT, "other")
        val rnd = java.util.Random(7)
        val labels = ArrayList<String>()
        var buried = 0L

        fun bury(label: String, node: Id = f) {
            buried++
            c.sql(
                "INSERT INTO tombstones (id, kind, node_id, version) VALUES (?, 'version', ?, ?)",
                Id.of(0x7fff_0000_0000_0000L, buried),
                node,
                label,
            )
        }
        // many that never collide, also with the same strings on another file
        for (i in 1..3000) bury("9$i.$i")
        for (i in 1..200) bury("${i + 1}", other)
        repeat(400) { step ->
            val head = c.node(f).head
            val headLabel = head?.let { c.version(it).label } ?: ""
            // pruning (a new file keeps no previous versions) buries versions as well; a branch on a long string would
            // not fit
            when (if (headLabel.length > 200) -1 else rnd.nextInt(6)) {
                0 -> c.versions(f).takeIf { it.isNotEmpty() }?.let { c.setHead(f, it[rnd.nextInt(it.size)].id) }
                1 -> bury(incrementLabel(headLabel))
                2 -> bury("$headLabel.${1 + rnd.nextInt(4)}.${1 + rnd.nextInt(3)}")
                else -> {}
            }
            val expected = labelFromEverything(c, f)
            val v = c.write(f, "step $step".toByteArray(), VersionOptions(mediaType = "text/plain"))
            labels.add(c.version(v).label)
            assertEquals(expected, labels.last(), "step $step")
        }
        assertTrue(labels.any { it.count { ch -> ch == '.' } >= 4 }, "no deep branches")
    }

    // A hard-deleted version's string, which no CHECK constrains, is compared as bytes and never decoded, as in every
    // implementation: one that is not UTF-8 does not make a write fail.
    @Test
    fun versionStringOfATombstoneThatIsNotUtf8() {
        val c = Container.createInMemory()
        val f = c.createFile(Id.ROOT, "f")
        c.write(f, "a".toByteArray(), VersionOptions(mediaType = "text/plain"))
        c.write(f, "b".toByteArray(), VersionOptions(mediaType = "text/plain"))
        // "3" is taken, so the next string branches; "2.1\xff.1" starts with "2." but not with "2.1."
        c.sql("INSERT INTO tombstones VALUES (?, 'version', ?, '3')", Id.of(0x7e00_0000_0000_0000L, 1), f)
        c.sql(
            "INSERT INTO tombstones VALUES (?, 'version', ?, CAST(x'322e31ff2e31' AS TEXT))",
            Id.of(0x7e00_0000_0000_0000L, 2),
            f,
        )
        val v = c.write(f, "c".toByteArray(), VersionOptions(mediaType = "text/plain"))
        assertEquals("2.1.1", c.version(v).label)
    }

    @Test
    fun mediaTypeDefaultsToTheCurrentVersions() {
        val c = Container.createInMemory()
        val f = c.createFile(Id.ROOT, "f")
        val first = c.write(f, text("a"))
        assertEquals("application/octet-stream", c.version(first).mediaType)
        c.write(f, text("b"), VersionOptions(mediaType = "text/markdown"))
        val third = c.write(f, text("c").inputStream(), VersionOptions(comment = "c"))
        assertEquals("text/markdown", c.version(third).mediaType)
        val g = c.createFile(Id.ROOT, "g", FileOptions(content = Content.of(text("g"))))
        assertEquals("application/octet-stream", c.version(c.node(g).head!!).mediaType)
        // a missing file is reported by the checks, not by the default
        assertCode(Code.NOT_FOUND) { c.write(Id.of(0, 99), text("x")) }
    }

    @Test
    fun optionsThatDoNotApply() {
        val c = Container.createInMemory()
        val f = c.createFile(Id.ROOT, "f")
        val v = c.write(f, text("a"), VersionOptions(mediaType = "text/plain"))
        // a first version's options without content, a revert with a media type or a transaction
        assertFailsWith<InvalidArgumentException> {
            c.createFile(Id.ROOT, "g", FileOptions(version = VersionOptions(comment = "lost")))
        }
        assertFailsWith<InvalidArgumentException> { c.revert(f, v, VersionOptions(mediaType = "text/html")) }
        assertFailsWith<InvalidArgumentException> { c.revert(f, v, VersionOptions { }) }
        assertEquals(listOf("f"), c.children(Id.ROOT).map { it.name })
        assertEquals(1, c.versions(f).size)
    }
}
