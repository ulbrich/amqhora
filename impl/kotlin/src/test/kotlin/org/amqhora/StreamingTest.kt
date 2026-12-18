package org.amqhora

import java.io.ByteArrayInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.file.Path
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFails
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertTrue
import kotlin.test.fail

/** Reading and writing content chunk by chunk. */
class StreamingTest {
    /** 21 bytes, 6 chunks of 4. */
    private val text = "0123456789abcdefghij!".toByteArray()

    /** Everything a reader gives; a read error is the [AmqhoraException] inside it. */
    private fun readAll(c: Container, file: Id, options: ReadOptions = ReadOptions()): ByteArray = try {
        c.openReader(file, options).use { it.readBytes() }
    } catch (e: ContentReadException) {
        throw e.error
    }

    @Test
    fun readAllOrPartAcrossChunks() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, text, VersionOptions(mediaType = "text/plain"))
            assertContentEquals(text, readAll(c, f))
            // one read per chunk
            c.openReader(f).use { r ->
                assertEquals(21, r.contentSize)
                var reads = 0
                val buf = ByteArray(100)
                while (r.read(buf) > 0) reads++
                assertEquals(6, reads)
            }
            for ((options, want) in listOf(
                ReadOptions(start = 3, end = 9) to "345678",
                ReadOptions(start = 20) to "!",
                ReadOptions(start = 21) to "",
                ReadOptions(start = 4, end = 8) to "4567",
                ReadOptions(start = 5, end = 5) to "",
            )) {
                assertEquals(want, String(readAll(c, f, options)), "$options")
            }
            for (options in listOf(
                ReadOptions(start = 22),
                ReadOptions(start = 5, end = 4),
                ReadOptions(start = 0, end = 22),
                ReadOptions(start = -1),
            )) {
                assertFailsWith<InvalidArgumentException>("$options") { c.openReader(f, options) }
            }
            val empty = c.createFile(Id.ROOT, "empty")
            assertTrue(readAll(c, empty).isEmpty())
            val folder = c.createFolder(Id.ROOT, "folder")
            assertCode(Code.NOT_A_FILE) { c.openReader(folder) }
            assertCode(Code.NOT_FOUND) { c.openReader(f, ReadOptions(version = Id.ROOT)) }
        }
    }

    @Test
    fun readAfterCloseIsAContentReadException() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        val f = c.createFile(Id.ROOT, "f")
        c.write(f, text, VersionOptions(mediaType = "text/plain"))
        val r = c.openReader(f)
        assertEquals('0'.code, r.read())
        c.close()
        // the first chunk is read; the next needs the container
        r.readNBytes(3)
        val e = assertFailsWith<ContentReadException> { r.read() }
        assertIs<ContainerClosedException>(e.error)
        // and stays failed
        assertFailsWith<ContentReadException> { r.read(ByteArray(4)) }
    }

    @Test
    fun closedBetweenThePassesOfAStreamedWrite() {
        // the stream closes the container while it is read: the next step that needs the lock fails
        fun closing(c: Container, after: Int): InputStream = object : InputStream() {
            var left = after

            override fun read(): Int {
                if (left-- == 0) c.close()
                return if (left < -1) -1 else 'x'.code
            }
        }
        for (after in listOf(0, 1, 9)) {
            val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
            val f = c.createFile(Id.ROOT, "f")
            assertFailsWith<ContainerClosedException>("after $after") {
                c.write(f, closing(c, after), VersionOptions(mediaType = "text/plain"))
            }
            val (d, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
            assertFailsWith<ContainerClosedException>("after $after") {
                d.createFile(
                    Id.ROOT,
                    "g",
                    FileOptions(
                        content = Content.of(closing(d, after)),
                        version = VersionOptions(mediaType = "text/plain"),
                    ),
                )
            }
        }
    }

    @Test
    fun singleBytesAndSkips() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, text, VersionOptions(mediaType = "text/plain"))
            c.openReader(f).use { r ->
                assertEquals('0'.code, r.read())
                assertEquals(3, r.skip(3))
                assertEquals('4'.code, r.read())
                assertEquals(0, r.read(ByteArray(4), 0, 0))
                assertContentEquals("56789abcdefghij!".toByteArray(), r.readBytes())
                assertEquals(-1, r.read())
            }
        }
    }

    @Test
    fun readerOfAnOlderVersion() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            c.setKeepCopies(f, null)
            val v1 = c.write(f, "first".toByteArray(), VersionOptions(mediaType = "text/plain"))
            c.write(f, "second".toByteArray(), VersionOptions(mediaType = "text/plain"))
            assertEquals("irst", String(readAll(c, f, ReadOptions(version = v1, start = 1))))
        }
    }

    @Test
    fun wholeReadChecksTheHash() {
        val (c, path) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, text, VersionOptions(mediaType = "text/plain"))
            rawSql(path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0")
            assertCode(Code.CORRUPT) { readAll(c, f) }
            // a part is not checked against the hash
            assertEquals("HELL", String(readAll(c, f, ReadOptions(start = 0, end = 4))))
            rawSql(path, "DELETE FROM blob_chunks WHERE seq = 2")
            assertCode(Code.CORRUPT, "missing chunk") { readAll(c, f, ReadOptions(start = 4)) }
        }
    }

    /** Gives its parts one read at a time, the last one byte by byte. */
    private class Pieces(parts: List<ByteArray>) : InputStream() {
        private val parts = ArrayDeque(parts.map { it.toMutableList() })

        override fun read(): Int {
            val b = ByteArray(1)
            return if (read(b, 0, 1) < 0) -1 else b[0].toInt() and 0xff
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            val first = parts.firstOrNull() ?: return -1
            val last = parts.size == 1
            val n = minOf(len, first.size, if (last) 1 else Int.MAX_VALUE)
            for (i in 0 until n) b[off + i] = first.removeAt(0)
            if (first.isEmpty()) parts.removeFirst()
            return n
        }
    }

    /** Fails at once. */
    private object Broken : InputStream() {
        override fun read(): Int = throw IOException("broken")
    }

    @Test
    fun writeFromStoresWhatWriteStores() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val a = c.createFile(Id.ROOT, "a")
            val b = c.createFile(Id.ROOT, "b")
            val va = c.write(a, text, VersionOptions(mediaType = "text/plain", comment = "c"))
            val source =
                Pieces(listOf(text.copyOfRange(0, 1), text.copyOfRange(1, 10), text.copyOfRange(10, 21)))
            val vb = c.write(b, source, VersionOptions(mediaType = "text/plain", comment = "c"))
            assertEquals(c.version(va).hash, c.version(vb).hash)
            assertContentEquals(text, c.read(b))
            assertEquals(1, c.maintenance.dump().blobs.size)
            // new content in its own blob, with chunks like write's
            val other = c.write(a, "streamed content".byteInputStream(), VersionOptions(mediaType = "text/plain"))
            assertContentEquals("streamed content".toByteArray(), c.readVersion(a, other))
            assertEquals(
                listOf(4L, 4L, 4L, 4L),
                c
                    .maintenance.dump()
                    .blobs
                    .first { it.hash == c.version(other).hash.hex() }
                    .chunks,
            )
            val e = c.createFile(Id.ROOT, "e")
            val empty = c.write(e, ByteArrayInputStream(ByteArray(0)), VersionOptions(mediaType = "text/plain"))
            assertEquals(0, c.version(empty).size)
            // the reader's error is passed on and nothing is written
            val err = assertFailsWith<StorageException> { c.write(e, Broken, VersionOptions(mediaType = "text/plain")) }
            assertEquals("broken", err.cause?.message)
            assertEquals(1, c.versions(e).size)
            c.locked { s ->
                assertEquals(0L, s.long("SELECT count(*) FROM temp.sqlite_schema"), "a staging table is left")
            }
        }
    }

    /** Fails the test if it is read. */
    private object Unreadable : InputStream() {
        override fun read(): Int = fail("the reader was read")
    }

    @Test
    fun writeFromFailsBeforeReading() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            c.setWritable(f, false)
            val sealed = VersionOptions(sealing = Sealing.SEALED)
            assertCode(Code.NOT_WRITABLE) { c.write(f, Unreadable, VersionOptions(mediaType = "text/plain")) }
            assertCode(Code.INVALID_MEDIA_TYPE) { c.write(f, Unreadable, VersionOptions(mediaType = "nope")) }
            assertCode(Code.NOT_WRITABLE) { c.write(f, Unreadable, sealed.copy(mediaType = "text/plain")) }
            val g = c.createFile(Id.ROOT, "g")
            assertCode(Code.NOT_ENCRYPTED) { c.write(g, Unreadable, sealed.copy(mediaType = "text/plain")) }
        }
    }

    /** Calls [change] after its first read. */
    private class Meddler(private val r: InputStream, private var change: (() -> Unit)?) : InputStream() {
        override fun read(): Int = throw UnsupportedOperationException()

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            val n = r.read(b, off, len)
            change?.let {
                change = null
                it()
            }
            return n
        }
    }

    @Test
    fun writeFromChecksAgainAtTheEnd() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            val source = Meddler(text.inputStream()) { c.setWritable(f, false) }
            assertCode(Code.NOT_WRITABLE) { c.write(f, source, VersionOptions(mediaType = "text/plain")) }
            assertTrue(c.versions(f).isEmpty())
            assertTrue(c.maintenance.dump().blobs.isEmpty())
        }
    }

    @Test
    fun sealedContentStreamsBothWays() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            c.encryption.addPassword("pw")
            val f = c.createFile(Id.ROOT, "a")
            val sealed = VersionOptions(sealing = Sealing.SEALED)
            c.write(f, text.inputStream(), sealed.copy(mediaType = "text/plain"))
            assertContentEquals(text.copyOfRange(2, 6), readAll(c, f, ReadOptions(start = 2, end = 6)))
            assertContentEquals(text, readAll(c, f))
            assertContentEquals(text, c.read(f))
            c.encryption.lock()
            assertCode(Code.LOCKED) { c.openReader(f) }
            assertCode(Code.LOCKED) { c.write(f, Unreadable, sealed.copy(mediaType = "text/plain")) }
            // locked while streaming
            c.encryption.unlock("pw")
            val source = Meddler(text.inputStream()) { c.encryption.lock() }
            assertCode(Code.LOCKED) { c.write(f, source, sealed.copy(mediaType = "text/plain")) }
        }
    }

    /** Gives 0, 1, 2, … and counts what it gave. */
    private class CountingRandom : RandomSource {
        val drawn = AtomicInteger()

        override fun fill(buf: ByteArray) {
            for (i in buf.indices) buf[i] = drawn.getAndIncrement().toByte()
        }
    }

    // writeFrom stages without the container's random source: it draws what write draws for the same content, so
    // results stay reproducible.
    @Test
    fun writeFromDrawsWhatWriteDraws() {
        val drawn = IntArray(2)
        for ((i, stream) in listOf(false, true).withIndex()) {
            val random = CountingRandom()
            val c = Container.createInMemory(CreateOptions(open = cheapOpen().copy(random = random), chunkSize = 4))
            c.use {
                c.encryption.addPassword("pw")
                val f = c.createFile(Id.ROOT, "a")
                val before = random.drawn.get()
                val sealed = VersionOptions(sealing = Sealing.SEALED)
                if (stream) {
                    c.write(
                        f,
                        text.inputStream(),
                        sealed.copy(mediaType = "text/plain"),
                    )
                } else {
                    c.write(f, text, sealed.copy(mediaType = "text/plain"))
                }
                drawn[i] = random.drawn.get() - before
                assertContentEquals(text, c.read(f), "stream $stream")
            }
        }
        assertEquals(drawn[0], drawn[1], "write drew ${drawn[0]}, writeFrom ${drawn[1]}")
    }

    @Test
    fun createFileFromStoresWhatCreateFileWithContentStores() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val a = c.createFile(
                Id.ROOT,
                "a",
                FileOptions(content = Content.of(text), version = VersionOptions(mediaType = "text/plain")),
            )
            val source =
                Pieces(listOf(text.copyOfRange(0, 1), text.copyOfRange(1, 10), text.copyOfRange(10, 21)))
            val b = c.createFile(
                Id.ROOT,
                "b",
                FileOptions(
                    content = Content.of(source),
                    version = VersionOptions(mediaType = "text/plain", comment = "c"),
                ),
            )
            val vb = c.version(c.node(b).head!!)
            assertEquals("1", vb.label)
            assertEquals("c", vb.comment)
            assertContentEquals(text, c.read(b))
            assertEquals(1, c.maintenance.dump().blobs.size)
            assertEquals(c.version(c.node(a).head!!).hash, vb.hash)
            // the checks of createFileWithContent run before the first byte is read
            assertCode(Code.NAME_TAKEN) {
                c.createFile(
                    Id.ROOT,
                    "a",
                    FileOptions(content = Content.of(Unreadable), version = VersionOptions(mediaType = "text/plain")),
                )
            }
            assertCode(Code.INVALID_NAME) {
                c.createFile(
                    Id.ROOT,
                    "",
                    FileOptions(content = Content.of(Unreadable), version = VersionOptions(mediaType = "nope")),
                )
            }
            assertCode(Code.INVALID_MEDIA_TYPE) {
                c.createFile(
                    Id.ROOT,
                    "c",
                    FileOptions(content = Content.of(Unreadable), version = VersionOptions(mediaType = "nope")),
                )
            }
            assertCode(Code.NOT_ENCRYPTED) {
                c.createFile(
                    Id.ROOT,
                    "c",
                    FileOptions(
                        content = Content.of(Unreadable),
                        version = VersionOptions(mediaType = "text/plain", sealing = Sealing.SEALED),
                    ),
                )
            }
            assertEquals(2, c.children(Id.ROOT).size)
        }
    }

    @Test
    fun createFileFromLeavesNoFileWhenTheStreamFails() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val source = java.io.SequenceInputStream(text.inputStream(), Broken)
            val err =
                assertFailsWith<StorageException> {
                    c.createFile(
                        Id.ROOT,
                        "a",
                        FileOptions(content = Content.of(source), version = VersionOptions(mediaType = "text/plain")),
                    )
                }
            assertEquals("broken", err.cause?.message)
            val d = c.maintenance.dump()
            assertEquals(1, d.nodes.size)
            assertTrue(d.blobs.isEmpty())
            c.locked { s ->
                assertEquals(0L, s.long("SELECT count(*) FROM temp.sqlite_schema"), "a staging table is left")
            }
            // the name is still free
            c.createFile(
                Id.ROOT,
                "a",
                FileOptions(
                    content = Content.of(text.inputStream()),
                    version = VersionOptions(mediaType = "text/plain"),
                ),
            )
        }
    }

    @Test
    fun createFileFromChecksAgainAtTheEnd() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val source = Meddler(text.inputStream()) { c.createFile(Id.ROOT, "a") }
            assertCode(Code.NAME_TAKEN) {
                c.createFile(
                    Id.ROOT,
                    "a",
                    FileOptions(content = Content.of(source), version = VersionOptions(mediaType = "text/plain")),
                )
            }
            assertTrue(c.maintenance.dump().blobs.isEmpty())
            assertEquals(1, c.children(Id.ROOT).size)
        }
    }

    // the checks before reading seal nothing for good: createFileFrom draws what createFileWithContent draws
    @Test
    fun createFileFromDrawsWhatCreateFileWithContentDraws() {
        val drawn = IntArray(2)
        for ((i, stream) in listOf(false, true).withIndex()) {
            val random = CountingRandom()
            val c = Container.createInMemory(CreateOptions(open = cheapOpen().copy(random = random), chunkSize = 4))
            c.use {
                c.encryption.addPassword("pw")
                val before = random.drawn.get()
                val node = NodeOptions(sealedName = true)
                val version = VersionOptions(sealing = Sealing.SEALED)
                val f =
                    if (stream) {
                        c.createFile(
                            Id.ROOT,
                            "s",
                            FileOptions(
                                sealedName = true,
                                content = Content.of(text.inputStream()),
                                version = version.copy(mediaType = "text/plain"),
                            ),
                        )
                    } else {
                        c.createFile(
                            Id.ROOT,
                            "s",
                            FileOptions(
                                sealedName = true,
                                content = Content.of(text),
                                version = version.copy(mediaType = "text/plain"),
                            ),
                        )
                    }
                drawn[i] = random.drawn.get() - before
                assertContentEquals(text, c.read(f), "stream $stream")
            }
        }
        assertTrue(drawn[0] > 0)
        assertEquals(drawn[0], drawn[1], "createFileWithContent drew ${drawn[0]}, createFileFrom ${drawn[1]}")
    }

    /** Locks the container (and unlocks it again) on its second read. */
    private class Locking(private val r: InputStream, private val c: Container, private val unlock: Boolean) :
        InputStream() {
        private var n = 0

        override fun read(): Int = throw UnsupportedOperationException()

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            n++
            if (n == 2) {
                c.encryption.lock()
                if (unlock) c.encryption.unlock("pw")
            }
            return r.read(b, off, minOf(len, 3))
        }
    }

    @Test
    fun lockDuringWriteFrom() {
        for (unlock in listOf(false, true)) {
            val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
            c.use {
                c.encryption.addPassword("pw")
                val f = c.createFile(Id.ROOT, "a")
                val source = Locking(text.inputStream(), c, unlock)
                if (!unlock) {
                    assertCode(Code.LOCKED, "locked during writeFrom") {
                        c.write(f, source, VersionOptions(mediaType = "text/plain", sealing = Sealing.SEALED))
                    }
                } else {
                    c.write(f, source, VersionOptions(mediaType = "text/plain", sealing = Sealing.SEALED))
                    assertContentEquals(text, c.read(f))
                }
            }
        }
    }

    // A new data key while streaming: the staged content was hashed with the old one, so the write fails with LOCKED.
    @Test
    fun rekeyDuringWriteFrom() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            c.encryption.addPassword("pw")
            val f = c.createFile(Id.ROOT, "a")
            val source = Meddler(text.inputStream()) { c.encryption.rekeyWithPassword("pw2") }
            assertCode(Code.LOCKED) {
                c.write(f, source, VersionOptions(mediaType = "text/plain", sealing = Sealing.SEALED))
            }
        }
    }

    // The data key's check of a streamed write is part of the key check, right before VERSION_TOO_LONG (SPECIFICATION
    // 3.3): a new data key while staging is LOCKED, also if the version string became too long meanwhile.
    @Test
    fun aChangedKeyComesBeforeVersionTooLong() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            c.encryption.addPassword("pw")
            val f = c.createFile(Id.ROOT, "a")
            c.setKeepCopies(f, null)
            // a head whose string has 253 bytes: the next one, …1.2, fits; a branch from it, …1.1.1, does not
            var head = c.write(f, "v".toByteArray(), VersionOptions(mediaType = "text/plain"))
            while (c.version(head).label.length < 253) {
                c.write(f, "w".toByteArray(), VersionOptions(mediaType = "text/plain"))
                c.setHead(f, head)
                head = c.write(f, "b".toByteArray(), VersionOptions(mediaType = "text/plain"))
            }
            assertEquals(253, c.version(head).label.length)
            val source =
                Meddler(text.inputStream()) {
                    c.write(f, "x".toByteArray(), VersionOptions(mediaType = "text/plain"))
                    c.setHead(f, head)
                    c.encryption.rekeyWithPassword("pw2")
                }
            assertCode(Code.LOCKED) {
                c.write(f, source, VersionOptions(mediaType = "text/plain", sealing = Sealing.SEALED))
            }
            // the string alone is too long now
            assertCode(Code.VERSION_TOO_LONG) {
                c.write(f, text.inputStream(), VersionOptions(mediaType = "text/plain", sealing = Sealing.SEALED))
            }
        }
    }

    // An error of this library that the source of a streamed write throws inside a ContentReadException, as a
    // ContentReader does, comes out of the write as it is, with its code.
    @Test
    fun aStreamedWriteKeepsTheSourcesOwnError() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            val notFound = assertFailsWith<FormatException> { c.node(Id.parse("00000000-0000-7000-8000-000000000001")) }
            assertEquals(Code.NOT_FOUND, notFound.formatCode)
            for (error in listOf(notFound, ContentChangedException())) {
                fun failing() = java.io.SequenceInputStream(
                    "abcdefgh".byteInputStream(),
                    object : InputStream() {
                        override fun read(): Int = throw ContentReadException(error)
                    },
                )
                assertEquals(
                    error,
                    assertFails {
                        c.write(f, failing(), VersionOptions(mediaType = "text/plain"))
                    },
                    "writeFrom",
                )
                assertEquals(
                    error,
                    assertFails {
                        c.createFile(
                            Id.ROOT,
                            "b",
                            FileOptions(
                                content = Content.of(failing()),
                                version = VersionOptions(mediaType = "text/plain"),
                            ),
                        )
                    },
                    "create",
                )
            }
            // a reader of this library whose content went
            val g = c.createFile(Id.ROOT, "c")
            c.write(g, text, VersionOptions(mediaType = "text/plain"))
            c.openReader(g).use { r ->
                c.encryption.addPassword("pw")
                c.encryption.seal(g)
                assertFailsWith<ContentChangedException> { c.write(f, r, VersionOptions(mediaType = "text/plain")) }
            }
            assertTrue(c.versions(f).isEmpty())
            assertEquals(listOf("a", "c"), c.children(Id.ROOT).map { it.name })
        }
    }

    // A container opened read-only refuses a streamed write before it reads the input: its first checks run in a
    // write transaction, which SQLite refuses.
    @Test
    fun streamedWritesOfAReadOnlyContainerFailBeforeTheyRead() {
        val (c, path) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        val f = c.use { it.createFile(Id.ROOT, "a") }
        Container.open(path, OpenOptions(readOnly = true)).use { r ->
            var reads = 0

            fun input() = object : InputStream() {
                override fun read(): Int {
                    reads++
                    return -1
                }
            }
            assertFailsWith<DatabaseException> { r.write(f, input(), VersionOptions(mediaType = "text/plain")) }
            assertFailsWith<DatabaseException> {
                r.createFile(
                    Id.ROOT,
                    "b",
                    FileOptions(content = Content.of(input()), version = VersionOptions(mediaType = "text/plain")),
                )
            }
            assertFailsWith<DatabaseException> {
                r.write(f, input(), VersionOptions(mediaType = "text/plain") { _ -> })
            }
            assertEquals(0, reads)
        }
    }

    // Content that goes while a reader reads it (here: seal replaces it) ends the reader with ContentChanged, not
    // CORRUPT.
    @Test
    fun readerOfContentThatGoes() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, text, VersionOptions(mediaType = "text/plain"))
            c.openReader(f).use { r ->
                assertEquals(4, r.readNBytes(4).size)
                c.encryption.addPassword("pw")
                c.encryption.seal(Id.ROOT)
                val e = assertFailsWith<ContentReadException> { r.readBytes() }
                assertIs<ContentChangedException>(e.error)
                assertIs<ContentChangedException>(e.cause)
            }
        }
    }

    // Other threads can work while a reader is open.
    @Test
    fun readersDoNotHoldTheLock() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, text, VersionOptions(mediaType = "text/plain"))
            c.openReader(f).use { r ->
                assertEquals('0'.code, r.read())
                thread { c.createFolder(Id.ROOT, "x") }.join(10_000)
                assertEquals(1, c.children(Id.ROOT).count { it.name == "x" })
                val out = java.io.ByteArrayOutputStream()
                r.transferTo(out)
                assertContentEquals(text.copyOfRange(1, text.size), out.toByteArray())
            }
        }
    }

    // A read that failed fails again with the same typed error.
    @Test
    fun failedReadRepeatsItsError() {
        val (c, path) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, text, VersionOptions(mediaType = "text/plain"))
            rawSql(path, "UPDATE blob_chunks SET data = X'00' WHERE seq = 1")
            c.openReader(f).use { r ->
                repeat(3) { attempt ->
                    val e =
                        assertFailsWith<ContentReadException>(
                            "attempt $attempt",
                        ) { r.transferTo(OutputStream.nullOutputStream()) }
                    assertEquals("CORRUPT", e.error.code, "attempt $attempt")
                }
            }
        }
    }

    /** Every part [ContentReader.nextChunk] gives, none of them empty. */
    private fun chunks(r: ContentReader): List<ByteArray> {
        val out = ArrayList<ByteArray>()
        while (true) {
            val part = r.nextChunk() ?: return out
            assertTrue(part.isNotEmpty(), "an empty part")
            out.add(part)
        }
    }

    private fun List<ByteArray>.concat(): ByteArray = fold(ByteArray(0)) { all, part -> all + part }

    @Test
    fun nextChunkGivesTheChunksWithinTheRange() {
        val (c, path) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, text, VersionOptions(mediaType = "text/plain"))
            c.openReader(f).use { r ->
                val parts = chunks(r)
                assertEquals(listOf(4, 4, 4, 4, 4, 1), parts.map { it.size })
                assertContentEquals(text, parts.concat())
                assertEquals(null, r.nextChunk(), "the end again")
            }
            c.openReader(f, ReadOptions(start = 3, end = 9)).use { r ->
                assertEquals(listOf("3", "4567", "8"), chunks(r).map { String(it) })
            }
            // mixed with read: what is left of the chunk, then the next
            c.openReader(f).use { r ->
                assertEquals("01", String(r.readNBytes(2)))
                assertEquals("23", String(r.nextChunk()!!))
                assertEquals("4567", String(r.nextChunk()!!))
            }
            // the hash check at the end, and the same error after it
            rawSql(path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0")
            c.openReader(f).use { r ->
                assertEquals("CORRUPT", assertFailsWith<ContentReadException> { chunks(r) }.error.code)
                assertEquals("CORRUPT", assertFailsWith<ContentReadException> { r.nextChunk() }.error.code)
            }
        }
    }

    @Test
    fun takeCheckMovesTheHashCheckToTheCaller() {
        val (c, path) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, text, VersionOptions(mediaType = "text/plain"))
            c.openReader(f).use { r ->
                val check = r.takeCheck()!!
                assertEquals(null, r.takeCheck(), "taken once")
                for (part in chunks(r)) check.update(part)
                check.finish()
                // once: a second call is a mistake of the caller, not damage
                assertFailsWith<IllegalStateException> { check.finish() }
                assertFailsWith<IllegalStateException> { check.update(text) }
            }
            // only before the first read, and only for the whole content
            c.openReader(f).use { r ->
                r.nextChunk()
                assertEquals(null, r.takeCheck(), "after a read")
            }
            assertEquals(null, c.openReader(f, ReadOptions(end = 4)).takeCheck(), "a range")
            val empty = c.createFile(Id.ROOT, "empty")
            assertEquals(null, c.openReader(empty).takeCheck(), "no content")
            // too little, or other bytes, is CORRUPT
            c.openReader(f).use { r ->
                val check = r.takeCheck()!!
                check.update(text, 0, 20)
                assertCode(Code.CORRUPT) { check.finish() }
            }
            // damaged content: the reader no longer notices, the check does
            rawSql(path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0")
            c.openReader(f).use { r ->
                val check = r.takeCheck()!!
                for (part in chunks(r)) check.update(part)
                assertCode(Code.CORRUPT) { check.finish() }
            }
        }
    }

    @Test
    fun takeCheckOfSealedContent() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            c.encryption.addPassword("pw")
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, text, VersionOptions(mediaType = "text/plain", sealing = Sealing.SEALED))
            c.openReader(f).use { r ->
                val check = r.takeCheck()!!
                val parts = chunks(r)
                assertContentEquals(text, parts.concat())
                for (part in parts) check.update(part)
                check.finish()
            }
        }
    }

    /** The tags of x_test_tags, sorted, read through the app's own connection. */
    private fun java.sql.Connection.tags(): List<String> = createStatement().use { st ->
        st.executeQuery("SELECT tag FROM x_test_tags ORDER BY tag").use { rs ->
            buildList { while (rs.next()) add(rs.getString(1)) }
        }
    }

    @Test
    fun transactionCommitsAppRowsWithTheVersion() {
        val (c, _) = testContainer(tempPath("s.amqhora"), chunkSize = 4)
        c.use {
            c.openAppConnection().use { app ->
                app.createStatement().use {
                    it.execute(
                        "CREATE TABLE x_test_tags (version_id BLOB PRIMARY KEY REFERENCES versions(id) " +
                            "ON DELETE CASCADE, tag TEXT)",
                    )
                }
                var v: Id? = null
                val first =
                    VersionOptions(mediaType = "text/plain") { tx ->
                        tx.setKeepCopies(tx.file, null)
                        tx.execute("INSERT INTO x_test_tags VALUES (?, 'first')", tx.version)
                        v = tx.version
                    }
                val f = c.createFile(
                    Id.ROOT,
                    "a",
                    FileOptions(content = Content.of(ByteArrayInputStream(text)), version = first),
                )
                assertEquals(v, c.node(f).head)
                assertEquals(null, c.node(f).keepCopies)
                var n = 0
                val v2 =
                    c.write(
                        f,
                        ByteArrayInputStream("more".toByteArray()),
                        VersionOptions { tx ->
                            n = tx.execute("INSERT INTO x_test_tags VALUES (?, 'second')", tx.version.toBytes())
                        },
                    )
                assertEquals(v2, c.node(f).head)
                assertEquals(1, n)
                assertEquals("text/plain", c.version(v2).mediaType)
                assertEquals(listOf("first", "second"), app.tags())

                // an exception in the callback rolls the version back too, and comes out as it is
                class No : RuntimeException("no")
                assertFailsWith<No> {
                    c.write(
                        f,
                        "gone".toByteArray(),
                        VersionOptions { tx ->
                            tx.execute("INSERT INTO x_test_tags VALUES (?, 'third')", tx.version)
                            throw No()
                        },
                    )
                }
                assertEquals(v2, c.node(f).head)
                assertEquals(listOf("first", "second"), app.tags())
                // the checks of setKeepCopies, and only the app's tables
                val other = c.createFolder(Id.ROOT, "folder")
                assertCode(Code.NOT_A_FILE) {
                    c.write(
                        f,
                        ByteArrayInputStream("x".toByteArray()),
                        VersionOptions(mediaType = "text/plain") { tx ->
                            tx.setKeepCopies(other, null)
                        },
                    )
                }
                for (sql in listOf(
                    "UPDATE nodes SET name = 'b'",
                    "DELETE FROM versions",
                    "DELETE FROM nodes WHERE id = x'00'",
                    "INSERT INTO container_properties VALUES ('k', 'v')",
                    "CREATE TABLE x_test_more (a)",
                    "DROP TABLE x_test_tags",
                    "PRAGMA foreign_keys = OFF",
                    "/* a comment */ PRAGMA trusted_schema = ON",
                    "SAVEPOINT s",
                    "COMMIT",
                    "ATTACH ':memory:' AS other",
                    "UPDATE x_test_tags SET tag = 'y'; DELETE FROM nodes",
                    "WITH t(a) AS (SELECT 1) DELETE FROM node_properties",
                    "REPLACE INTO meta VALUES ('format', 'other')",
                    "not even SQL",
                )) {
                    assertFailsWith<InvalidArgumentException>(sql) {
                        c.write(
                            f,
                            ByteArrayInputStream("x".toByteArray()),
                            VersionOptions(mediaType = "text/plain") { tx ->
                                tx.execute(sql)
                            },
                        )
                    }
                }
                // what writes only the app's tables passes, also emptying one
                assertFailsWith<No> {
                    c.write(
                        f,
                        ByteArrayInputStream("x".toByteArray()),
                        VersionOptions(mediaType = "text/plain") { tx ->
                            for (sql in listOf(
                                "DELETE FROM x_test_tags WHERE tag = 'none'",
                                "INSERT INTO x_test_tags SELECT id, 'x' FROM versions WHERE 0",
                                "WITH t(a) AS (SELECT 1) UPDATE x_test_tags SET tag = tag WHERE tag IN (SELECT a FROM t)",
                                "REPLACE INTO x_test_tags SELECT version_id, tag FROM x_test_tags WHERE 0",
                            )) {
                                assertEquals(0, tx.execute(sql), sql)
                            }
                            assertEquals(2, tx.execute("DELETE FROM x_test_tags"))
                            throw No()
                        },
                    )
                }
                assertEquals(v2, c.node(f).head)
                assertEquals("a", c.node(f).name)
                assertEquals("1", c.locked { s -> s.long("PRAGMA foreign_keys").toString() })
                assertEquals("0", c.locked { s -> s.long("PRAGMA trusted_schema").toString() })
                // reading any table, and the library's own statements afterwards
                var changed = 0
                c.write(
                    f,
                    ByteArrayInputStream("y".toByteArray()),
                    VersionOptions(mediaType = "text/plain") { tx ->
                        changed = tx.execute(
                            "-- every tag\nUPDATE x_test_tags SET tag = tag || ';' " +
                                "WHERE version_id IN (SELECT id FROM versions)",
                        )
                    },
                )
                assertEquals(2, changed)
                assertEquals(listOf("first;", "second;"), app.tags())
                c.rename(f, "b")
                // the transaction ends with the callback; the container may not be called inside it
                var kept: WriteTx? = null
                c.write(
                    f,
                    ByteArrayInputStream("z".toByteArray()),
                    VersionOptions(mediaType = "text/plain") { tx ->
                        kept =
                            tx
                    },
                )
                assertFailsWith<IllegalStateException> { kept!!.execute("DELETE FROM x_test_tags") }
                assertFailsWith<InvalidArgumentException> {
                    c.write(
                        f,
                        ByteArrayInputStream("z".toByteArray()),
                        VersionOptions(mediaType = "text/plain") { _ ->
                            c.node(f)
                        },
                    )
                }
                // bytes with a transaction: the same transaction, also for a new file
                assertFailsWith<InvalidArgumentException> {
                    c.write(f, "z".toByteArray(), VersionOptions { _ -> c.node(f) })
                }
                var tagged: Id? = null
                val g =
                    c.createFile(
                        Id.ROOT,
                        "g",
                        FileOptions(
                            content = Content.of("g".toByteArray()),
                            version = VersionOptions { tx ->
                                tx.execute("INSERT INTO x_test_tags VALUES (?, 'g')", tx.version)
                                tagged = tx.file
                            },
                        ),
                    )
                assertEquals(g, tagged)
                assertEquals("application/octet-stream", c.version(c.node(g).head!!).mediaType)
                assertEquals(listOf("first;", "g", "second;"), app.tags())
                assertFailsWith<No> {
                    c.createFile(
                        Id.ROOT,
                        "h",
                        FileOptions(content = Content.of("h".toByteArray()), version = VersionOptions { throw No() }),
                    )
                }
                assertEquals(listOf("first;", "g", "second;"), app.tags())
                assertEquals(listOf("b", "folder", "g"), c.children(Id.ROOT).map { it.name })
            }
        }
    }
}
