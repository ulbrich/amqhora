package io.github.ulbrich.amqhora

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
        val v = c.write(file, data, "application/octet-stream")
        assertContentEquals(data, c.read(file))
        assertEquals(
            listOf(DumpBlob(c.version(v).hash.hex(), 2500, listOf(1000, 1000, 500), false)),
            c.dump().blobs,
        )
    }

    @Test
    fun versions() {
        val (c, _) = testContainer()
        c.use {
            val file = c.createFile(Id.ROOT, "a.txt")
            c.setKeepCopies(file, null)
            val v1 = c.write(file, text("one"), "text/plain", VersionOptions(author = "Jane"))
            val v2 = c.write(file, text("two"), "text/plain", VersionOptions(comment = ""))
            c.setHead(file, v1)
            val v3 = c.write(file, text("branch"), "text/plain")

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
            assertEquals(0L, c.node(file).keepCopies)
            val v1 = c.write(file, text("one"), "text/plain")
            c.write(file, text("two"), "text/plain")
            assertCode(Code.NOT_FOUND, "the first version was not pruned") { c.version(v1) }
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
            val v1 = c.write(file, text("one"), "text/plain")
            val v2 = c.write(file, text("two"), "text/plain")
            assertCode(Code.IS_HEAD) { c.softDeleteVersion(file, v2) }
            c.softDeleteVersion(file, v1)
            assertTrue(c.version(v1).isDeleted)
            // a version in the trash can still be read
            assertContentEquals(text("one"), c.readVersion(file, v1))
            c.emptyTrash()
            assertNull(c.version(v2).parent, "the child of a hard-deleted version keeps its parent")
            c.gcBlobs()
            assertEquals(1, c.dump().blobs.size)
        }
    }

    @Test
    fun damagedContent() {
        val path = tempPath("x.amqhora")
        val file =
            Container.create(path).use { c ->
                c.createFile(Id.ROOT, "a.txt").also { c.write(it, text("hello"), "text/plain") }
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
            c.write(a, text("A"), "text/plain")
            val vb = c.write(b, text("B"), "text/plain")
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
            c.write(f, ByteArray(0), "text/plain")
            assertContentEquals(ByteArray(0), c.read(f))
        }
    }

    @Test
    fun operationsThatChangeNothingCountNothing() {
        val (c, _) = testContainer()
        c.use {
            val dir = c.createFolder(Id.ROOT, "d")
            val f = c.createFile(dir, "f")
            val v = c.write(f, text("x"), "text/plain")
            val before = c.node(f)
            c.rename(f, "f")
            c.move(f, dir)
            c.setDeletable(f, true)
            c.setWritable(f, true)
            c.setHead(f, v)
            c.setKeepCopies(f, 0)
            assertEquals(before, c.node(f))
            assertCode(Code.NOT_A_FILE) { c.setWritable(dir, false) }
        }
    }

    @Test
    fun compressedContentIsUnsupported() {
        val path = tempPath("c.amqhora")
        Container.create(path).use { c ->
            val f = c.createFile(Id.ROOT, "f")
            c.write(f, text("x"), "text/plain")
            rawSql(path, "UPDATE blobs SET compression = 'deflate'")
            assertCode(Code.UNSUPPORTED_VERSION) { c.read(f) }
        }
    }

    @Test
    fun textThatIsNotUnicodeIsInvalid() {
        val (c, _) = testContainer()
        c.use {
            val f = c.createFile(Id.ROOT, "f")
            assertCode(Code.INVALID_TEXT) { c.write(f, text("x"), "text/plain", VersionOptions(comment = "\uD800")) }
            assertCode(Code.INVALID_TEXT) { c.write(f, text("x"), "text/plain", VersionOptions(author = "a\uDC00")) }
            assertCode(Code.INVALID_TEXT) { c.write(f, text("x"), "text/plain", VersionOptions("x".repeat(65537))) }
            assertCode(Code.INVALID_NAME) { c.createFile(Id.ROOT, "\uD800") }
            assertCode(Code.INVALID_NAME) { c.rename(f, "\uDFFF") }
            assertCode(Code.INVALID_MEDIA_TYPE) { c.write(f, text("x"), "text/pl\u00e4in") }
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
}
