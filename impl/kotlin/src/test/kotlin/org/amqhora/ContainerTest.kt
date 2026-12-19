package org.amqhora

import org.amqhora.testing.withSources
import java.nio.file.FileAlreadyExistsException
import java.nio.file.Files
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import kotlin.concurrent.thread
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Creating and opening containers, the tree, IDs and app properties. */
class ContainerTest {
    @Test
    fun reopenKeepsTheTree() {
        val path = tempPath("notes.amqhora")
        val docs =
            Container.create(path).use { c ->
                val docs = c.createFolder(Id.ROOT, "Docs")
                c.createFile(docs, "readme.md")
                docs
            }
        open(path).use { c ->
            val root = c.children(Id.ROOT)
            assertEquals(listOf("Docs"), root.map { it.nameOrEmpty })
            assertEquals(listOf("readme.md"), c.children(docs).map { it.nameOrEmpty })
            assertEquals(FORMAT_VERSION, c.info.formatVersion)
        }
    }

    @Test
    fun fileHeader() {
        val path = tempPath("x.amqhora")
        createClosed(path)
        val data = Files.readAllBytes(path)
        assertContentEquals("AMQ1".toByteArray(), data.copyOfRange(68, 72))
        for (suffix in listOf("-journal", "-wal")) {
            assertFalse(Files.exists(Path.of("$path$suffix")), "$suffix left behind")
        }
    }

    @Test
    fun createOverExistingFileFails() {
        val path = tempPath("x.amqhora")
        Files.writeString(path, "hello")
        val e = assertFailsWith<StorageException> { Container.create(path) }
        assertIs<FileAlreadyExistsException>(e.cause)
        assertEquals("hello", Files.readString(path))
    }

    @Test
    fun openMissingFileFails() {
        val path = tempPath("missing.amqhora")
        val e = assertFailsWith<StorageException> { open(path) }
        assertIs<NoSuchFileException>(e.cause)
        assertFalse(Files.exists(path), "open created the file")
    }

    @Test
    fun ordinaryDatabaseIsNotAContainer() {
        val other = tempPath("other.db")
        rawSql(other, "CREATE TABLE t (x)")
        assertCode(Code.NOT_A_CONTAINER) { open(other) }
        val text = tempPath("text.amqhora")
        Files.writeString(text, "not a database ".repeat(100))
        assertCode(Code.NOT_A_CONTAINER) { open(text) }
        val empty = tempPath("empty.amqhora")
        Files.writeString(empty, "")
        assertCode(Code.NOT_A_CONTAINER) { open(empty) }
    }

    @Test
    fun directoryIsNotAContainer() {
        val path = tempPath("folder.amqhora")
        Files.createDirectory(path)
        assertCode(Code.NOT_A_CONTAINER) { open(path) }
    }

    @Test
    fun newerReaderNeeded() {
        val path = tempPath("future.amqhora")
        createClosed(path)
        rawSql(path, "UPDATE meta SET value = '2.0' WHERE key = 'min_reader_version'")
        assertCode(Code.UNSUPPORTED_VERSION) { open(path) }
    }

    @Test
    fun uuidV7() {
        val h = UuidV7Source(FixedClock(0x0123_4567_89AB)).nextId().hex()
        assertEquals("0123456789ab", h.substring(0, 12))
        assertEquals("7", h.substring(12, 13))
        assertTrue(h[16] in "89ab", h)
    }

    @Test
    fun monotonicIds() {
        val src = UuidV7Source(FixedClock(1))
        var last = src.nextId()
        repeat(10_000) {
            val id = src.nextId()
            assertTrue(id > last && id.hex()[12] == '7', "$id follows $last")
            last = id
        }
    }

    @Test
    fun nextIdCarriesIntoTheTimestamp() {
        assertEquals("00000000000270008000000000000000", Id.parse("0000000000017fffbfffffffffffffff").nextV7().hex())
        assertEquals("00000000000170008000000000000100", Id.parse("000000000001700080000000000000ff").nextV7().hex())
    }

    @Test
    fun idForms() {
        val id = Id.parse("0123456789abcdef0123456789abcdef")
        assertEquals("01234567-89ab-cdef-0123-456789abcdef", id.toString())
        assertEquals(id, Id.parse(id.toString()))
        assertEquals(id, Id.parse("0123456789ABCDEF0123456789ABCDEF"))
        assertTrue(Id.ROOT.isRoot)
        assertTrue(Id.parse("ffffffffffffffffffffffffffffffff") > Id.parse("7fffffffffffffffffffffffffffffff"))
        for (bad in listOf(
            "",
            "xyz",
            "0123456789abcdef0123456789abcdeg",
            "0123",
            "-0123456789abcdef0123456789abcdef",
            "01-23456789abcdef0123456789abcdef",
            "0123456789abcdef",
            "+123456789abcdef0123456789abcdef",
        )) {
            assertFailsWith<InvalidArgumentException>(bad) { Id.parse(bad) }
        }
    }

    @Test
    fun hexRoundTrip() {
        assertContentEquals(byteArrayOf(0, -1, 16), fromHex("00ff10"))
        assertNull(fromHex("0"))
        assertNull(fromHex("zz"))
        assertEquals("00ff10", toHex(byteArrayOf(0, -1, 16)))
    }

    @Test
    fun paths() {
        val (c, _) = testContainer()
        c.use {
            val docs = c.createFolder(Id.ROOT, "Docs")
            val readme = c.createFile(docs, "readme.md")
            for (path in listOf("Docs/readme.md", "/Docs/readme.md/", "Docs//readme.md")) {
                assertEquals(readme, c.nodeAt(path).id, path)
            }
            assertTrue(c.nodeAt("").isRoot)
            assertCode(Code.NOT_FOUND) { c.nodeAt("Docs/missing.md") }
            assertCode(Code.NOT_FOUND) { c.nodeAt("Docs/\uD800") }
            assertEquals("Docs/readme.md", c.pathOf(readme))
            assertEquals("", c.pathOf(Id.ROOT))

            c.trash.delete(docs)
            assertCode(Code.NOT_FOUND) { c.nodeAt("Docs/readme.md") }
            assertTrue(c.trash.contains(readme))
            val all = c.allChildren(Id.ROOT)
            assertTrue(all.size == 1 && all[0].isDeleted)
            assertTrue(c.children(Id.ROOT).isEmpty())
        }
    }

    @Test
    fun nodeFields() {
        val (c, _) = testContainer()
        c.use {
            val n = c.node(c.createFolder(Id.ROOT, "Docs"))
            assertTrue(n.isFolder && !n.isFile && !n.isDeleted && n.parent == Id.ROOT)
            assertTrue(c.root().isRoot)
            assertCode(Code.NOT_FOUND) { c.node(Id.parse("ffffffffffffffffffffffffffffffff")) }
        }
    }

    // move with a name is one change: one changed_at, one change_count
    @Test
    fun moveUnderANewNameIsOneChange() {
        val (c, _) = testContainer()
        c.use {
            val a = c.createFolder(Id.ROOT, "A")
            val f = c.createFile(Id.ROOT, "f.txt")
            c.move(f, a, "g.txt")
            val n = c.node(f)
            assertTrue(n.parent == a && n.name == "g.txt" && n.changeCount == 1L, "$n")
            // the same folder and name: nothing changes
            c.move(f, a, "g.txt")
            assertEquals(1L, c.node(f).changeCount)
            assertCode(Code.CYCLE) { c.move(a, a, "B") }
            assertCode(Code.INVALID_NAME) { c.move(f, Id.ROOT, "a/b") }
            // a rename inside a folder in the trash: the trigger on parent_id must not fire
            c.trash.delete(a)
            c.move(f, a, "h.txt")
            assertEquals("h.txt", c.node(f).name)
            assertCode(Code.IN_TRASH) { c.move(c.createFile(Id.ROOT, "g"), a, "x") }
        }
    }

    // role reads the column nodes.role as it is stored: null without one, CORRUPT for text that is not UTF-8
    @Test
    fun role() {
        val (c, _) = testContainer()
        c.use {
            val f = c.createFile(Id.ROOT, "f")
            assertNull(c.role(f))
            c.sql("UPDATE nodes SET role = 'main-document' WHERE id = ?", f)
            assertEquals("main-document", c.role(f))
            assertCode(Code.NOT_FOUND) { c.role(Id.parse("ffffffffffffffffffffffffffffffff")) }
            c.sql("UPDATE nodes SET role = CAST(x'61ff' AS TEXT) WHERE id = ?", f)
            assertCode(Code.CORRUPT) { c.role(f) }
            // the node itself still reads
            c.node(f)
        }
    }

    @Test
    fun errors() {
        val (c, _) = testContainer()
        c.use {
            c.createFolder(Id.ROOT, "Docs")
            val e = assertFailsWith<FormatException> { c.createFolder(Id.ROOT, "Docs") }
            assertTrue(e.hasCode(Code.NAME_TAKEN) && !e.hasCode(Code.NOT_FOUND))
            assertEquals("NAME_TAKEN", e.code)
            // nodes by ID, never by name: a name may be sealed
            val message = e.message ?: ""
            assertTrue(!message.contains("Docs") && message.contains(Id.ROOT.toString()), message)
        }
    }

    @Test
    fun concurrentUse() {
        val (c, _) = testContainer()
        c.use {
            val threads = (0 until 20).map { i -> thread { c.createFolder(Id.ROOT, ('a' + i).toString()) } }
            threads.forEach { it.join() }
            assertEquals(20, c.children(Id.ROOT).size)
        }
    }

    @Test
    fun info() {
        val created = 1_796_725_800_000 // 2026-12-08 10:30 UTC
        val c =
            Container.createInMemory(
                CreateOptions(
                    open = OpenOptions().withSources(clock = FixedClock(created)),
                    createdBy = "ExampleApp 2.3.0",
                    documentType = "application/vnd.example.project",
                ),
            )
        val info = c.info
        assertEquals(
            Info(
                containerId = info.containerId,
                formatVersion = FORMAT_VERSION,
                minReaderVersion = FORMAT_VERSION,
                createdAt = created,
                createdBy = "ExampleApp 2.3.0",
                documentType = "application/vnd.example.project",
                chunkSize = DEFAULT_CHUNK_SIZE,
            ),
            info,
        )
        assertEquals("%012x".format(created), info.containerId.hex().substring(0, 12), "not a UUIDv7 of the time")
        val plain = Container.createInMemory()
        assertNull(plain.info.documentType)
        assertEquals("amqhora-kotlin $PACKAGE_VERSION", plain.info.createdBy)
    }

    @Test
    fun invalidCreateOptions() {
        for (options in listOf(
            CreateOptions(chunkSize = 0),
            CreateOptions(chunkSize = MAX_CHUNK_SIZE + 1),
            CreateOptions(createdBy = "x".repeat(1025)),
            CreateOptions(createdBy = "\uDC00"),
            CreateOptions(documentType = "not a media type"),
            // the empty string is no media type, as in every library
            CreateOptions(documentType = ""),
            CreateOptions(open = OpenOptions().withSources(argon2MemoryKib = 7)),
            CreateOptions(open = OpenOptions().withSources(argon2MemoryKib = (1 shl 20) + 1)),
            CreateOptions(open = OpenOptions().withSources(argon2Passes = 0)),
            CreateOptions(open = OpenOptions().withSources(argon2Passes = 17)),
        )) {
            assertFailsWith<InvalidArgumentException>(options.toString()) { Container.createInMemory(options) }
        }
        Container.createInMemory(
            CreateOptions(open = OpenOptions().withSources(argon2MemoryKib = 1 shl 20, argon2Passes = 16)),
        )
    }

    @Test
    fun properties() {
        val (c, _) = testContainer()
        c.use {
            c.properties.set("title", "Quarterly report")
            c.properties.set("author", "Jane")
            c.properties.set("title", "Annual report")
            assertEquals(mapOf("author" to "Jane", "title" to "Annual report"), c.properties.all())
            assertEquals(listOf("author", "title"), c.properties.all().keys.toList())
            assertEquals("Annual report", c.properties.get("title"))
            assertNull(c.properties.get("missing"))
            c.properties.remove("author")
            c.properties.remove("missing")
            assertEquals(1, c.properties.all().size)

            for ((k, v) in listOf(
                "" to "x",
                "ä".repeat(128) to "x",
                "k" to "x".repeat(65537),
                "\uD800" to "x",
                "k" to "\uDFFF",
            )) {
                assertCode(Code.INVALID_PROPERTY, "${k.length} chars, ${v.length} chars") { c.properties.set(k, v) }
            }
            c.properties.set("ä".repeat(127), "x".repeat(65536))
        }
    }

    @Test
    fun validNames() {
        for ((name, want) in listOf(
            "Ünïcödé ✓" to true,
            "ä".repeat(127) to true,
            "ä".repeat(128) to false,
            "a/b" to false,
            "tab\there" to false,
            "del\u007f" to false,
            "nul\u0000x" to false,
            ".." to false,
            "." to false,
            "..." to true,
            "" to false,
            "\uFEFF" to true,
            "\uD83D\uDE00" to true,
            "\uD83D" to false,
            "a\uDE00" to false,
        )) {
            assertEquals(want, isValidName(name), name)
        }
    }

    @Test
    fun mediaTypes() {
        for ((s, want) in listOf(
            "text/plain" to true,
            "text/plain; charset=utf-8" to true,
            "application/vnd.example+json" to true,
            "" to false,
            "text" to false,
            "text/" to false,
            "text/pl ain" to false,
            "text/plain; ä=1" to false,
            "a/b/c" to false,
        )) {
            assertEquals(want, isValidMediaType(s), s)
        }
    }

    // A leading U+FEFF is part of a text like any other character.
    @Test
    fun leadingByteOrderMarkIsKept() {
        val (c, _) = testContainer()
        c.use {
            val bom = "\uFEFF"
            val marked = c.createFile(Id.ROOT, "${bom}plain")
            val plain = c.createFile(Id.ROOT, "plain")
            assertEquals("${bom}plain", c.node(marked).nameOrEmpty)
            assertEquals(marked, c.nodeAt("${bom}plain").id)
            assertEquals(plain, c.nodeAt("plain").id)
            assertEquals("${bom}plain", c.pathOf(marked))
            assertEquals(listOf("plain", "${bom}plain"), c.children(Id.ROOT).map { it.name })
            assertCode(Code.NAME_TAKEN) { c.rename(plain, "${bom}plain") }
            c.properties.set("${bom}key", "${bom}value")
            assertEquals("${bom}value", c.properties.get("${bom}key"))
            assertNull(c.properties.get("key"))
            val v = c.version(
                c.write(marked, byteArrayOf(1), VersionOptions(mediaType = "text/plain", "${bom}note", bom)),
            )
            assertEquals("${bom}note", v.comment)
            assertEquals(bom, v.createdBy)
        }
    }

    // Children sort by the bytes of their names: code point order, not the UTF-16 order of Kotlin strings.
    @Test
    fun childrenSortByBytes() {
        val (c, _) = testContainer()
        c.use {
            c.createFile(Id.ROOT, "\uD83D\uDE00") // U+1F600, F0 9F 98 80
            c.createFile(Id.ROOT, "\uFF21") // U+FF21, EF BC A1
            c.createFile(Id.ROOT, "a")
            assertEquals(listOf("a", "\uFF21", "\uD83D\uDE00"), c.children(Id.ROOT).map { it.name })
        }
    }

    // The library takes no URIs: a path with URI characters is a plain path.
    @Test
    fun pathsWithUriCharacters() {
        val path = tempPath("q?#% a.amqhora")
        createClosed(path)
        open(path).close()
        Files.list(path.parent).use { assertEquals(1, it.count()) }
        val uri = tempPath("file:x.amqhora")
        createClosed(uri)
        assertTrue(Files.exists(uri))
    }

    @Test
    fun idsAreUsedOnce() {
        val same = IdSource { Id.parse("0190f5e27b1c7d3e8f000123456789ab") }
        val c = Container.createInMemory(CreateOptions(open = OpenOptions().withSources(idSource = same)))
        // the container's own ID is no node's
        val f = c.createFolder(Id.ROOT, "a")
        assertCode(Code.ID_TAKEN) { c.createFolder(Id.ROOT, "b") }
        c.trash.purge(f)
        assertCode(Code.HARD_DELETED) { c.createFolder(Id.ROOT, "b") }
    }

    @Test
    fun comparesSpecVersions() {
        for ((a, b, want) in listOf(
            Triple("1.0", "1.0", 0),
            Triple("1.0", "1", 0),
            Triple("1.2", "1.10", -1),
            Triple("99999999999999999999", "1.0", 1),
            Triple("01.0", "1.0", 0),
        )) {
            assertEquals(want, Integer.signum(compareSpecVersions(a, b)), "$a $b")
        }
    }

    @Test
    fun normalizesSql() {
        assertEquals("CREATE INDEX a ON t(x)", normalizeSql("CREATE INDEX   a\r\n  ON t(x) -- why; note\r\n"))
        assertEquals("a\u00a0b", normalizeSql("a\u00a0b"))
        assertEquals("a b", normalizeSql("  a -- x\nb  "))
    }

    @Test
    fun closedContainer() {
        val c = Container.createInMemory()
        c.close()
        c.close()
        val e = assertFailsWith<ContainerClosedException> { c.root() }
        assertIs<AmqhoraException>(e)
        Container.createInMemory().use { other -> assertFailsWith<ContainerClosedException> { other.merge(c) } }
    }

    /** [a] equals [same], with the same hash, and none of [others]; its `toString` is [shown]. */
    private fun assertValue(a: Any, same: Any, shown: String, vararg others: Any) {
        assertEquals(same, a)
        assertEquals(same.hashCode(), a.hashCode())
        for (o in others) assertNotEquals(o, a)
        assertNotEquals<Any?>(null, a)
        assertEquals(shown, a.toString())
    }

    // Options and results are plain classes that compare by value and show their values, as data classes would
    @Test
    fun optionsAndInfoAreValues() {
        assertValue(
            OpenOptions(fullSync = true),
            OpenOptions(fullSync = true),
            "OpenOptions(fullSync=true, readOnly=false, testSources=null)",
            OpenOptions(),
            OpenOptions(fullSync = true, readOnly = true),
        )
        assertValue(
            CreateOptions(createdBy = "app", chunkSize = 4),
            CreateOptions(createdBy = "app", chunkSize = 4),
            "CreateOptions(open=OpenOptions(fullSync=false, readOnly=false, testSources=null), createdBy=app, " +
                "documentType=null, chunkSize=4)",
            CreateOptions(createdBy = "app"),
            CreateOptions(createdBy = "app", documentType = "x/y", chunkSize = 4),
        )
        assertValue(NodeOptions(true), NodeOptions(true), "NodeOptions(sealedName=true)", NodeOptions())
        val note = VersionOptions(mediaType = "text/plain", comment = "c", author = "me", sealing = Sealing.PLAIN)
        assertValue(
            note,
            VersionOptions("text/plain", "c", "me", Sealing.PLAIN),
            "VersionOptions(mediaType=text/plain, comment=c, author=me, sealing=PLAIN, transaction=false)",
            VersionOptions("text/plain", "c", "me"),
            VersionOptions("text/plain", "c", "me", Sealing.PLAIN) {},
        )
        val bytes = Content.of(ByteArray(3))
        assertValue(
            FileOptions(true, bytes, note),
            FileOptions(true, bytes, note),
            "FileOptions(sealedName=true, content=Content.Bytes(size=3), version=$note)",
            FileOptions(true, bytes),
            FileOptions(true, Content.of(ByteArray(3)), note),
        )
        assertEquals("Content.Stream", Content.of(ByteArray(0).inputStream()).toString())
        assertValue(
            CleanCopyOptions(true),
            CleanCopyOptions(true),
            "CleanCopyOptions(history=true)",
            CleanCopyOptions(),
        )

        val dir = tempDir()
        val path = dir.resolve("c.amqhora")
        Container.create(path, CreateOptions(createdBy = "app", documentType = "x/y", chunkSize = 4)).use { c ->
            val info = c.info
            Container.open(path).use { again ->
                assertValue(
                    again.info,
                    info,
                    "Info(containerId=${info.containerId}, formatVersion=$FORMAT_VERSION, " +
                        "minReaderVersion=$FORMAT_VERSION, createdAt=${info.createdAt}, createdBy=app, " +
                        "documentType=x/y, chunkSize=4)",
                )
            }
            Container.createInMemory().use { other -> assertNotEquals(info, other.info) }
        }
    }
}
