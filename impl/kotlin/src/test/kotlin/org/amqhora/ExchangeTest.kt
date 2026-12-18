package org.amqhora

import org.amqhora.testing.withSources
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.FileAlreadyExistsException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import java.nio.file.attribute.FileTime
import java.nio.file.attribute.PosixFilePermissions
import java.sql.DriverManager
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.zip.CRC32
import java.util.zip.Deflater
import kotlin.concurrent.thread
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/** Clean copies, and export and import as a folder, a ZIP file and an SQLite Archive, also of untrusted archives. */
class ExchangeTest {
    private val archives = Archive.entries

    /** The cause of a [StorageException]. */
    private fun ioCause(f: () -> Any?): Throwable {
        val e = assertFailsWith<StorageException> { f() }
        return assertNotNull(e.cause)
    }

    private fun assertExists(f: () -> Any?) {
        val cause = ioCause(f)
        assertTrue(cause is FileAlreadyExistsException, "not AlreadyExists: $cause")
    }

    private fun assertDamaged(what: String = "", f: () -> Any?): DamagedArchiveException =
        assertFailsWith<DamagedArchiveException>(what) { f() }

    private fun exists(p: Path): Boolean = Files.exists(p, LinkOption.NOFOLLOW_LINKS)

    /** Makes the tree the exchange tests export: folders, an empty folder, a file without content and one in the trash. */
    private fun fill(c: Container) {
        val docs = c.createFolder(Id.ROOT, "Docs")
        c.createFolder(docs, "Empty")
        val notes = c.createFile(docs, "notes ✓.md")
        c.write(notes, "# Notes\n".repeat(50).toByteArray(), VersionOptions(mediaType = "text/markdown"))
        val bin = ByteArray(300) { it.toByte() }
        val a = c.createFile(Id.ROOT, "a.bin")
        c.write(a, bin, VersionOptions(mediaType = "x/y"))
        c.createFile(Id.ROOT, "no content")
        val gone = c.createFile(Id.ROOT, "gone")
        c.write(gone, "GONEGONE".toByteArray(), VersionOptions(mediaType = "text/plain"))
        c.trash.delete(gone)
    }

    /** Every path outside the trash with its content (hex); folders end with `/` and map to `<folder>`. */
    private fun tree(c: Container): Map<String, String> {
        val out = sortedMapOf<String, String>()
        val stack = ArrayList<Pair<Id, String>>()
        stack.add(Id.ROOT to "")
        while (stack.isNotEmpty()) {
            val (folder, prefix) = stack.removeAt(stack.size - 1)
            for (n in c.children(folder)) {
                val path = prefix + (n.name ?: "")
                if (n.isFile) {
                    out[path] = hex(c.read(n.id) ?: ByteArray(0))
                } else {
                    out["$path/"] = "<folder>"
                    stack.add(n.id to "$path/")
                }
            }
        }
        return out
    }

    private fun children(c: Container): List<Node> = c.children(Id.ROOT)

    private fun writeFiles(root: Path, vararg files: Pair<String, String>): Path {
        for ((name, content) in files) {
            val p = root.resolve(name)
            Files.createDirectories(p.parent)
            Files.writeString(p, content)
        }
        return root
    }

    private fun listDir(dir: Path): List<String> = Files.list(dir).use { s ->
        s
            .map {
                it.fileName.toString()
            }.sorted()
            .toList()
    }

    // -------------------------------------------------------------------------------------------------------------
    // ZIP files byte by byte

    /** One entry of [rawZip]. */
    private data class RawEntry(
        val name: ByteArray = ByteArray(0),
        val data: ByteArray = ByteArray(0),
        val deflate: Boolean = false,
        val flags: Int = 0,
        /** Sizes and CRC in a data descriptor after the content, as streaming writers do. */
        val descriptor: Boolean = false,
        val localExtra: ByteArray = ByteArray(0),
        val centralExtra: ByteArray = ByteArray(0),
        /** The compressed data, if not that of deflating [data]. */
        val compressed: ByteArray? = null,
    )

    private fun entry(name: String, data: ByteArray) = RawEntry(name = name.toByteArray(), data = data)

    private fun entry(name: String, data: String) = entry(name, data.toByteArray())

    private class Le {
        val out = ByteArrayOutputStream()

        fun u16(x: Int) {
            out.write(x and 0xff)
            out.write((x shr 8) and 0xff)
        }

        fun u32(x: Long) {
            for (i in 0 until 4) out.write(((x shr (8 * i)) and 0xff).toInt())
        }

        fun bytes(b: ByteArray) {
            out.write(b)
        }

        val size: Int get() = out.size()
    }

    private fun crc32(data: ByteArray): Long = CRC32().also { it.update(data) }.value

    private fun rawDeflate(data: ByteArray): ByteArray {
        val d = Deflater(Deflater.DEFAULT_COMPRESSION, true)
        d.setInput(data)
        d.finish()
        val out = ByteArrayOutputStream()
        val buf = ByteArray(8192)
        while (!d.finished()) out.write(buf, 0, d.deflate(buf))
        d.end()
        return out.toByteArray()
    }

    private fun zlib(data: ByteArray): ByteArray {
        val d = Deflater()
        d.setInput(data)
        d.finish()
        val out = ByteArrayOutputStream()
        val buf = ByteArray(8192)
        while (!d.finished()) out.write(buf, 0, d.deflate(buf))
        d.end()
        return out.toByteArray()
    }

    /** A ZIP file of the entries; the extra field of a local header may differ from that of its central record. */
    private fun rawZip(entries: List<RawEntry>): ByteArray {
        val out = Le()
        val central = Le()
        for (e in entries) {
            val crc = crc32(e.data)
            val stored = e.compressed ?: if (e.deflate) rawDeflate(e.data) else e.data
            val flags = e.flags or if (e.descriptor) 8 else 0
            val method = if (e.deflate) 8 else 0
            val offset = out.size.toLong()
            out.u32(0x04034b50)
            out.u16(20)
            out.u16(flags)
            out.u16(method)
            out.u16(0)
            out.u16(0x21)
            if (e.descriptor) {
                out.u32(0)
                out.u32(0)
                out.u32(0)
            } else {
                out.u32(crc)
                out.u32(stored.size.toLong())
                out.u32(e.data.size.toLong())
            }
            out.u16(e.name.size)
            out.u16(e.localExtra.size)
            out.bytes(e.name)
            out.bytes(e.localExtra)
            out.bytes(stored)
            if (e.descriptor) {
                out.u32(0x08074b50)
                out.u32(crc)
                out.u32(stored.size.toLong())
                out.u32(e.data.size.toLong())
            }
            central.u32(0x02014b50)
            central.u16(20)
            central.u16(20)
            central.u16(flags)
            central.u16(method)
            central.u16(0)
            central.u16(0x21)
            central.u32(crc)
            central.u32(stored.size.toLong())
            central.u32(e.data.size.toLong())
            central.u16(e.name.size)
            central.u16(e.centralExtra.size)
            central.bytes(ByteArray(10)) // comment, disk, attributes
            central.u32(offset)
            central.bytes(e.name)
            central.bytes(e.centralExtra)
        }
        val start = out.size.toLong()
        val dir = central.out.toByteArray()
        out.bytes(dir)
        out.u32(0x06054b50)
        out.u32(0) // disks
        out.u16(entries.size)
        out.u16(entries.size)
        out.u32(dir.size.toLong())
        out.u32(start)
        out.u16(0)
        return out.out.toByteArray()
    }

    private fun isAscii(s: String) = s.all { it.code < 128 }

    /** A ZIP file as a streaming writer makes it: deflated entries, sorted by name, sizes in data descriptors. */
    private fun writeZip(path: Path, vararg entries: Pair<String, ByteArray>) {
        val sorted = entries.sortedWith { a, b -> compareUtf8(a.first, b.first) }
        val raw =
            sorted.map { (name, data) ->
                entry(name, data).copy(deflate = true, descriptor = true, flags = if (isAscii(name)) 0 else 0x800)
            }
        Files.write(path, rawZip(raw))
    }

    private fun u32At(b: ByteArray, at: Int): Long = ByteBuffer
        .wrap(b, at, 4)
        .order(ByteOrder.LITTLE_ENDIAN)
        .int
        .toLong() and 0xffffffffL

    private fun u16At(b: ByteArray, at: Int): Int = (b[at].toInt() and 0xff) or ((b[at + 1].toInt() and 0xff) shl 8)

    private fun putU32(b: ByteArray, at: Int, x: Long) {
        for (i in 0 until 4) b[at + i] = ((x shr (8 * i)) and 0xff).toByte()
    }

    /** Patches every local header and central record of a ZIP file. */
    private fun patchZip(path: Path, f: (Long, ByteArray, Int) -> Unit) {
        val data = Files.readAllBytes(path)
        for (i in 0 until data.size - 3) {
            val sig = u32At(data, i)
            if (sig == 0x04034b50L || sig == 0x02014b50L) f(sig, data, i)
        }
        Files.write(path, data)
    }

    // -------------------------------------------------------------------------------------------------------------
    // Round trips

    @Test
    fun exportImportRoundTrip() {
        for (format in archives) {
            val dir = tempDir()
            val c = testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first
            fill(c)
            val path = dir.resolve("out.$format")
            assertEquals(3, c.export(path, format, Id.ROOT), "$format: exported")
            assertExists { c.export(path, format, Id.ROOT) }
            val d = testContainer(dir.resolve("d.amqhora"), chunkSize = 4).first
            val into = d.createFolder(Id.ROOT, "Imported")
            val media =
                ImportOptions(mediaTypeOf = { p ->
                    if (p.endsWith(".md")) "text/markdown" else "application/octet-stream"
                })
            assertEquals(3, d.import(path, format, into, media), "$format: imported")
            val want = sortedMapOf("Imported/" to "<folder>")
            for ((k, v) in tree(c)) want["Imported/$k"] = v
            assertEquals(want, tree(d), "$format: imported tree")
            val md = d.nodeAt("Imported/Docs/notes ✓.md")
            val vs = d.versions(md.id)
            assertTrue(vs.size == 1 && vs[0].mediaType == "text/markdown", "$format: versions $vs")
            val bin = d.nodeAt("Imported/a.bin")
            assertEquals("application/octet-stream", d.versions(bin.id)[0].mediaType, "$format")
            assertNotNull(d.nodeAt("Imported/no content").head, "$format: an empty file gets a version")
            // a second import into the same folder: the folders are reused, the files clash
            assertCode(Code.NAME_TAKEN, "$format") { d.import(path, format, into) }
            assertEquals(3, d.children(into).size, "$format: children after a failed import")
            c.close()
            d.close()
        }
    }

    // Decision G6: a folder export sets the time of each file from seconds and nanoseconds, not through
    // FileTime.fromMillis, as far as the JDK passes it on exactly (1677 to 2262, before 1970 whole seconds only).
    @Test
    fun exportFileTimesAreExact() {
        val dir = tempDir()
        // times every common file system keeps (some keep only 1901 to 2038, as 32-bit seconds)
        val times = listOf(1L, 1_714_979_290_123L, -1_000L, -631_152_000_000L, 2_000_000_000_999L)
        val clock = ScriptedClock()
        val c = testContainer(dir.resolve("c.amqhora"), open = OpenOptions().withSources(clock = clock)).first
        c.use {
            for ((k, ms) in times.withIndex()) {
                clock.now = ms
                val f = c.createFile(Id.ROOT, "f$k")
                c.write(f, "x".toByteArray(), VersionOptions(mediaType = "text/plain"))
            }
            c.export(dir.resolve("out"), Archive.FOLDER)
        }
        for ((k, ms) in times.withIndex()) {
            val got = Files.getLastModifiedTime(dir.resolve("out").resolve("f$k")).toInstant()
            assertEquals(java.time.Instant.ofEpochMilli(ms), got, "f$k")
        }
        // what the JDK passes on exactly, as the time to set
        for (ms in listOf(-9_000_000_000_000L, 9_000_000_000_000L, -9_223_372_036_000L)) {
            assertEquals(java.time.Instant.ofEpochMilli(ms), exportFileTime(ms).toInstant(), "$ms")
        }
        // what the JDK cannot pass on: a fraction of a second before 1970, and past 2262
        assertEquals(java.time.Instant.ofEpochSecond(0), exportFileTime(-1).toInstant())
        assertEquals(java.time.Instant.ofEpochSecond(-2), exportFileTime(-1_501).toInstant())
        assertEquals(java.time.Instant.ofEpochSecond(-1), exportFileTime(-1_500).toInstant())
        assertEquals(
            Long.MAX_VALUE,
            exportFileTime(8_640_000_000_000_000L).to(java.util.concurrent.TimeUnit.NANOSECONDS),
        )
        assertEquals(
            java.time.Instant.ofEpochSecond(-9_223_372_036L),
            exportFileTime(-8_640_000_000_000_000L).toInstant(),
        )
    }

    @Test
    fun exportTimes() {
        val dir = tempDir()
        val ms = 1_714_979_290_000L // 2024-05-06 07:08:10 UTC
        val c = testContainer(
            dir.resolve("c.amqhora"),
            chunkSize = 4,
            open = OpenOptions().withSources(clock = FixedClock(ms)),
        ).first
        c.use {
            val f = c.createFile(Id.ROOT, "f")
            c.write(f, "x".toByteArray(), VersionOptions(mediaType = "text/plain"))
            c.export(dir.resolve("out"), Archive.FOLDER)
            assertEquals(FileTime.fromMillis(ms), Files.getLastModifiedTime(dir.resolve("out").resolve("f")))
            c.export(dir.resolve("out.zip"), Archive.ZIP)
            val data = Files.readAllBytes(dir.resolve("out.zip"))
            val at = (0 until data.size - 3).first { u32At(data, it) == 0x02014b50L }
            // DOS time and date in UTC
            assertEquals((7 shl 11) or (8 shl 5) or 5, u16At(data, at + 12))
            assertEquals((44 shl 9) or (5 shl 5) or 6, u16At(data, at + 14))
            // the extended timestamp: Unix seconds
            val extraAt = at + 46 + u16At(data, at + 28)
            assertEquals(0x5455, u16At(data, extraAt))
            assertEquals(ms / 1000, u32At(data, extraAt + 5))
            c.export(dir.resolve("out.sqlar"), Archive.SQLAR)
            rawDb(dir.resolve("out.sqlar")) { db ->
                db.createStatement().use { st ->
                    st.executeQuery("SELECT mode, mtime, sz, data FROM sqlar WHERE name = 'f'").use { rs ->
                        assertTrue(rs.next())
                        assertEquals(0x81a4L, rs.getLong(1))
                        assertEquals(ms / 1000, rs.getLong(2))
                        assertEquals(1L, rs.getLong(3))
                        assertContentEquals("x".toByteArray(), rs.getBytes(4))
                    }
                }
            }
        }
    }

    @Test
    fun importBadZipName() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val bad = dir.resolve("bad.zip")
            writeZip(bad, "ok.txt" to "ok".toByteArray(), "../evil.txt" to "evil".toByteArray())
            assertCode(Code.INVALID_NAME) { c.import(bad, Archive.ZIP) }
            assertTrue(children(c).isEmpty(), "imported")
            val broken = dir.resolve("broken.zip")
            Files.write(broken, byteArrayOf(1, 2, 3))
            assertDamaged("not a ZIP") { c.import(broken, Archive.ZIP) }
        }
    }

    @Test
    fun exportSealedNeedsKey() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            c.encryption.addPassword("pw")
            val src = writeFiles(dir.resolve("src"), "s/x.txt" to "secret")
            c.import(src, Archive.FOLDER, Id.ROOT, ImportOptions(sealed = true))
            assertTrue(c.nodeAt("s/x.txt").nameSealed, "the name is not sealed")
            c.encryption.lock()
            val out = dir.resolve("out")
            for (format in archives) {
                assertCode(Code.LOCKED, "$format while locked") { c.export(out, format) }
                assertFalse(exists(out), "$format left something behind")
            }
            c.encryption.unlock("pw")
            c.export(out, Archive.FOLDER)
            assertEquals("secret", Files.readString(out.resolve("s").resolve("x.txt")))
        }
    }

    @Test
    fun importUpdatesExistingFilesLikeWrite() {
        val dir = tempDir()
        // chunks of 4 bytes: every content here is longer than a chunk, so it is hashed after the checks
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            c.encryption.addPassword("pw")
            val plain = c.createFile(Id.ROOT, "p.txt")
            c.write(plain, "plain old".toByteArray())
            val sealed = c.createFile(Id.ROOT, "s.txt")
            c.write(sealed, "sealed old".toByteArray(), VersionOptions(sealing = Sealing.SEALED))
            val src =
                writeFiles(dir.resolve("src"), "p.txt" to "plain new", "s.txt" to "sealed new", "n.txt" to "new!!")
            val options =
                ImportOptions(
                    mediaTypeOf = { "text/plain" },
                    updateExisting = true,
                    comment = "imported",
                    author = "me",
                )
            assertEquals(3, c.import(src, Archive.FOLDER, Id.ROOT, options))
            // like the current version: the sealed file stays sealed, its content hashed with the key as a write's
            val s = c.versions(sealed).last()
            assertTrue(s.sealed, "the update of sealed content is plain")
            assertEquals("sealed new", String(c.read(sealed)!!))
            val twin = c.createFile(Id.ROOT, "twin.txt")
            c.write(twin, "sealed new".toByteArray(), VersionOptions(sealing = Sealing.SEALED))
            assertEquals(c.versions(twin).single().hash, s.hash, "sealed content hashed otherwise than by write")
            val p = c.versions(plain).last()
            assertFalse(p.sealed, "the update of plain content is sealed")
            assertEquals(listOf("imported", "me", "text/plain"), listOf(p.comment, p.createdBy, p.mediaType))
            assertEquals(2, c.versions(plain).size)
            val n = c.nodeAt("n.txt")
            assertFalse(c.versions(n.id).single().sealed, "a new file is sealed")

            // without the key the sealed file fails, and the plain one before it is undone
            c.encryption.lock()
            writeFiles(src, "p.txt" to "plain 3", "s.txt" to "sealed 3")
            assertCode(Code.LOCKED) { c.import(src, Archive.FOLDER, Id.ROOT, options) }
            assertEquals(2, c.versions(plain).size, "the update before the failure stayed")
            // plain also over sealed content, without the key
            c.import(src, Archive.FOLDER, Id.ROOT, ImportOptions(updateExisting = true, sealing = Sealing.PLAIN))
            assertFalse(c.versions(sealed).last().sealed, "plain over sealed content is sealed")
            assertEquals("sealed 3", String(c.read(sealed)!!))
        }
    }

    @Test
    fun importUpdateRollsBackPruning() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val a = c.createFile(Id.ROOT, "a.txt")
            for (v in 1..4) c.write(a, "version $v".toByteArray())
            val before = c.versions(a)
            val zip = dir.resolve("a.zip")
            writeZip(zip, "a.txt" to "version 5".toByteArray(), "b/../x" to "x".toByteArray())
            assertCode(Code.INVALID_NAME) { c.import(zip, Archive.ZIP, Id.ROOT, ImportOptions(updateExisting = true)) }
            assertEquals(before, c.versions(a), "the pruned version is gone")
            // without the option the name is taken
            assertCode(Code.NAME_TAKEN) { c.import(zip, Archive.ZIP) }
            writeZip(zip, "a.txt" to "version 5".toByteArray())
            assertEquals(1, c.import(zip, Archive.ZIP, Id.ROOT, ImportOptions(updateExisting = true)))
            val after = c.versions(a)
            assertEquals(4, after.size, "not pruned to its three copies and the head")
            assertFalse(after.any { it.id == before.first().id }, "the oldest version stayed")
            assertEquals("version 5", String(c.read(a)!!))
        }
    }

    @Test
    fun importOptionsValues() {
        val f = MediaTypeOf { "text/plain" }
        val a = ImportOptions(true, f, true, Sealing.PLAIN, "c", "me")
        assertEquals(a, ImportOptions(true, f, true, Sealing.PLAIN, "c", "me"))
        assertEquals(a.hashCode(), ImportOptions(true, f, true, Sealing.PLAIN, "c", "me").hashCode())
        assertNotEquals(a, ImportOptions(true, MediaTypeOf { "text/plain" }, true, Sealing.PLAIN, "c", "me"))
        assertNotEquals(a, ImportOptions(true, f, false, Sealing.PLAIN, "c", "me"))
        assertNotEquals(a, ImportOptions(true, f, true, Sealing.SEALED, "c", "me"))
        assertNotEquals(a, ImportOptions(true, f, true, Sealing.PLAIN, "", "me"))
        assertNotEquals(a, ImportOptions(true, f, true, Sealing.PLAIN, "c", ""))
        assertEquals(
            "ImportOptions(sealed=true, mediaTypeOf=<function>, updateExisting=true, sealing=PLAIN, comment=c, " +
                "author=me)",
            a.toString(),
        )
        // sealed seals the content whatever sealing says
        assertEquals(Sealing.SEALED, a.contentSealing)
        assertEquals(Sealing.PLAIN, ImportOptions(sealing = Sealing.PLAIN).contentSealing)
    }

    @Test
    fun exportCleanCopy() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            fill(c)
            val f = c.nodeAt("a.bin").id
            c.setKeepCopies(f, null)
            c.write(f, "second".toByteArray(), VersionOptions(mediaType = "x/y"))
            c.setDeletable(f, false)
            c.trash.purge(c.createFile(Id.ROOT, "purged"))
            val clean = dir.resolve("clean.amqhora")
            c.maintenance.cleanCopy(clean)
            assertExists { c.maintenance.cleanCopy(clean) }
            Container.open(clean).use { d ->
                assertNotEquals(c.info.containerId, d.info.containerId, "the copy keeps the container ID")
                assertEquals(tree(c), tree(d))
                val vs = d.versions(f)
                assertTrue(vs.size == 1 && vs[0].parent == null, "versions of the copy: $vs")
                assertFalse(d.node(f).isDeletable, "the copy lost the protection")
                assertEquals(emptyList(), d.maintenance.check(CheckOptions(content = true)))
            }
            val raw = Files.readAllBytes(clean)
            assertFalse(contains(raw, "GONE".toByteArray()), "the copy holds deleted content")
            val history = dir.resolve("history.amqhora")
            c.maintenance.cleanCopy(history, CleanCopyOptions(history = true))
            Container.open(history).use { h -> assertEquals(2, h.versions(f).size, "history") }
        }
    }

    /** Counts the IDs it hands out; throws while [fails] is set. */
    private class CountingIds : IdSource {
        val inner = UuidV7Source(SystemClock)
        val count = AtomicInteger()
        val fails = AtomicBoolean()

        override fun nextId(): Id {
            if (fails.get()) throw IllegalStateException("no IDs today")
            count.incrementAndGet()
            return inner.nextId()
        }
    }

    @Test
    fun failedCleanCopyLeavesNothing() {
        val dir = tempDir()
        val ids = CountingIds()
        testContainer(
            dir.resolve("c.amqhora"),
            chunkSize = 4,
            open = OpenOptions().withSources(idSource = ids),
        ).first.use { c ->
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, "a".toByteArray(), VersionOptions(mediaType = "text/plain"))
            Files.writeString(dir.resolve("taken"), "mine")
            val before = ids.count.get()
            assertExists { c.maintenance.cleanCopy(dir.resolve("taken")) }
            assertEquals(before, ids.count.get(), "a failed check took an ID")
            // fails halfway: the new container ID is taken after the copy is written
            ids.fails.set(true)
            val copy = dir.resolve("copy.amqhora")
            assertFailsWith<IllegalStateException> { c.maintenance.cleanCopy(copy) }
            ids.fails.set(false)
            assertEquals(listOf("c.amqhora", "taken"), listDir(dir), "left behind")
            c.maintenance.cleanCopy(copy)
            assertEquals(listOf("c.amqhora", "copy.amqhora", "taken"), listDir(dir))
            Container.open(copy).use { assertEquals(emptyList(), it.maintenance.check(CheckOptions(content = true))) }
            assertEquals("mine", Files.readString(dir.resolve("taken")), "the existing file changed")
        }
    }

    // -------------------------------------------------------------------------------------------------------------
    // Untrusted archives and export targets

    /** Writes a ZIP file with one deflated entry of [size] zero bytes whose declared size is [declared]. */
    private fun bomb(path: Path, size: Int, declared: Long) {
        writeZip(path, "zeros" to ByteArray(size))
        patchZip(path) { sig, b, at -> putU32(b, at + if (sig == 0x04034b50L) 22 else 24, declared) }
    }

    @Test
    fun importZipLargerThanDeclared() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val path = dir.resolve("bomb.zip")
            bomb(path, 32 shl 20, 1000)
            assertDamaged("bomb") { c.import(path, Archive.ZIP) }
            assertTrue(children(c).isEmpty(), "imported")
        }
    }

    @Test
    fun importZipDataOutsideTheFile() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val path = dir.resolve("lie.zip")
            writeZip(path, "a" to "hello hello hello".toByteArray())
            patchZip(path) { sig, b, at -> if (sig == 0x02014b50L) putU32(b, at + 20, 0xf0000000L) }
            assertDamaged("lie") { c.import(path, Archive.ZIP) }
            assertTrue(children(c).isEmpty(), "imported")
        }
    }

    @Test
    fun importLargeEntriesChunkByChunk() {
        val dir = tempDir()
        Container.create(dir.resolve("c.amqhora"), cheap(1 shl 16)).use { c ->
            val content = ByteArray(300_000) { ((it * 31) % 251).toByte() }
            writeZip(dir.resolve("big.zip"), "d/big.bin" to content)
            assertEquals(1, c.import(dir.resolve("big.zip"), Archive.ZIP))
            val big = c.nodeAt("d/big.bin")
            assertContentEquals(content, c.read(big.id), "content differs")
            // sealed and from a folder
            c.encryption.addPassword("pw")
            val src = dir.resolve("src")
            Files.createDirectories(src.resolve("x"))
            Files.write(src.resolve("x").resolve("big.bin"), content)
            c.import(src, Archive.FOLDER, Id.ROOT, ImportOptions(sealed = true))
            val sealed = c.nodeAt("x/big.bin")
            assertContentEquals(content, c.read(sealed.id), "sealed content differs")
            assertEquals(emptyList(), c.maintenance.check(CheckOptions(content = true)))
        }
    }

    /** A value of an `sqlar` row, as an SQL literal. */
    private fun t(s: String) = "'" + s.replace("'", "''") + "'"

    /** Text with these bytes, which need not be UTF-8. */
    private fun raw(b: ByteArray) = "CAST(x'${hex(b)}' AS TEXT)"

    private fun b(b: ByteArray) = "x'${hex(b)}'"

    private fun newSqlar(
        path: Path,
        vararg rows: List<Any?>,
        table: String = "CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)",
    ) {
        rawDb(path) { db ->
            db.createStatement().use { st ->
                st.executeUpdate(table)
                for (row in rows) {
                    val values = row.joinToString(", ") { it?.toString() ?: "NULL" }
                    st.executeUpdate("INSERT INTO sqlar VALUES ($values)")
                }
            }
        }
    }

    @Test
    fun importSqlar() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val path = dir.resolve("ok.sqlar")
            newSqlar(
                path,
                listOf(t("d"), 0x41ed, 0, 0, null),
                listOf(t("d/raw"), 0x81a4, 0, 3, b("abc".toByteArray())),
                listOf(t("d/packed"), 0x81a4, 0, 1000, b(zlib(ByteArray(1000)))),
                listOf(t("d/empty"), 0x81a4, 0, 0, null),
                listOf(t("link"), 0xa1ff, 0, 1, b("d".toByteArray())),
            )
            assertEquals(3, c.import(path, Archive.SQLAR))
            val want =
                sortedMapOf(
                    "d/" to "<folder>",
                    "d/raw" to hex("abc".toByteArray()),
                    "d/packed" to hex(ByteArray(1000)),
                    "d/empty" to "",
                )
            assertEquals(want, tree(c))
        }
    }

    // An entry's content is found again by its rowid, or in a table without rowid by the exact bytes of its name: a
    // `name` column that compares without case or trailing spaces cannot give one entry another's content.
    @Test
    fun importSqlarFindsEachRowExactly() {
        val dir = tempDir()
        val file = 0x81a4
        val rows =
            arrayOf(
                listOf(t("a"), file, 0, 1, b("1".toByteArray())),
                listOf(t("A"), file, 0, 1, b("2".toByteArray())),
                listOf(t("x"), file, 0, 1, b("3".toByteArray())),
                listOf(t("x "), file, 0, 1, b("4".toByteArray())),
            )
        val want = sortedMapOf("a" to "31", "A" to "32", "x" to "33", "x " to "34")
        val tables =
            mapOf(
                "nocase" to "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB)",
                "rtrim" to "CREATE TABLE sqlar(name TEXT COLLATE RTRIM, mode INT, mtime INT, sz INT, data BLOB)",
                // a column named rowid hides the rowid under that name; the others still reach it
                "shadowed" to
                    "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, rowid INT, " +
                    "oid INT)",
                "without_rowid" to
                    "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, " +
                    "k INTEGER PRIMARY KEY) WITHOUT ROWID",
            )
        for ((what, table) in tables) {
            testContainer(dir.resolve("$what.amqhora"), chunkSize = 4).first.use { c ->
                val path = dir.resolve("$what.sqlar")
                val values = if (what == "shadowed") rows.map { it + listOf(7, 7) } else rows.toList()
                val keyed = if (what == "without_rowid") values.mapIndexed { k, r -> r + listOf(k) } else values
                newSqlar(path, *keyed.toTypedArray(), table = table)
                assertEquals(4, c.import(path, Archive.SQLAR), what)
                assertEquals(want, tree(c), what)
            }
        }
        // two rows with the same exact name, which only a table without rowid can hold, are a damaged archive
        testContainer(dir.resolve("twice.amqhora"), chunkSize = 4).first.use { c ->
            val path = dir.resolve("twice.sqlar")
            newSqlar(
                path,
                listOf(t("a"), file, 0, 1, b("1".toByteArray()), 1),
                listOf(t("a"), file, 0, 1, b("2".toByteArray()), 2),
                table =
                    "CREATE TABLE sqlar(name TEXT, mode INT, mtime INT, sz INT, data BLOB, k INTEGER PRIMARY KEY) " +
                        "WITHOUT ROWID",
            )
            assertDamaged("two rows named a") { c.import(path, Archive.SQLAR) }
            assertTrue(children(c).isEmpty(), "imported")
        }
    }

    @Test
    fun importSqlarLargerThanDeclared() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val path = dir.resolve("bomb.sqlar")
            newSqlar(path, listOf(t("zeros"), 0x81a4, 0, 1000, b(zlib(ByteArray(32 shl 20)))))
            assertDamaged("bomb") { c.import(path, Archive.SQLAR) }
            assertTrue(children(c).isEmpty(), "imported")
        }
    }

    /**
     * An archive that cannot be read (a folder, a file without read permission) is the same I/O error for a ZIP file
     * and an SQLite Archive; a readable file that is not an SQLite database is a damaged archive.
     */
    @Test
    fun importUnreadableArchive() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val folder = Files.createDirectory(dir.resolve("folder"))
            val noRead = Files.write(dir.resolve("noread"), "PK".toByteArray())
            Files.setPosixFilePermissions(noRead, PosixFilePermissions.fromString("-w-------"))
            // root reads any file
            val unreadable = listOf(folder) + if (Files.isReadable(noRead)) listOf() else listOf(noRead)
            for (path in unreadable) {
                val zip = ioCause { c.import(path, Archive.ZIP) }
                val sqlar = ioCause { c.import(path, Archive.SQLAR) }
                assertEquals(zip.javaClass, sqlar.javaClass, "$path: $zip, $sqlar")
            }
            val text = Files.write(dir.resolve("text.sqlar"), "not a database, only some text".repeat(10).toByteArray())
            assertDamaged("text") { c.import(text, Archive.SQLAR) }
            assertTrue(children(c).isEmpty(), "imported")
        }
    }

    @Test
    fun importSqlarWrongShape() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val view = dir.resolve("view.sqlar")
            rawDb(view) { db ->
                db.createStatement().use {
                    it.executeUpdate(
                        "CREATE VIEW sqlar AS SELECT 'a' AS name, 33188 AS mode, 0 AS mtime, 1 AS sz, x'41' AS data",
                    )
                }
            }
            assertDamaged("view") { c.import(view, Archive.SQLAR) }
            val zero = b(byteArrayOf(0))
            val rows =
                listOf(
                    listOf(t("a"), t("not a mode"), 0, 1, zero),
                    listOf(zero, 0x81a4, 0, 1, zero),
                    listOf(t("a"), 0x81a4, t("noon"), 1, zero),
                    listOf(t("a"), 0x81a4, 0, t("one"), zero),
                    listOf(t("a"), 0x81a4, 0, 1, t("text, not a blob")),
                    listOf(t("a"), 0x81a4, 0, -1, "x''"),
                    listOf(t("a"), 0x81a4, 1L shl 60, 1, zero),
                )
            for ((i, row) in rows.withIndex()) {
                val path = dir.resolve("bad$i.sqlar")
                newSqlar(path, row)
                assertDamaged("row $row") { c.import(path, Archive.SQLAR) }
            }
            assertTrue(children(c).isEmpty(), "imported")
        }
    }

    @Test
    fun exportUnportableNames() {
        for (name in listOf(
            "a:b",
            "a\\b",
            "what?",
            "star*",
            "q\"",
            "<",
            ">",
            "pipe|",
            "dot.",
            "space ",
            "CON",
            "nul.txt",
        )) {
            val dir = tempDir()
            testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
                val f = c.createFile(Id.ROOT, name)
                c.write(f, "x".toByteArray(), VersionOptions(mediaType = "text/plain"))
                assertFailsWith<UnportableNameException>(name) { c.export(dir.resolve("out"), Archive.FOLDER) }
                assertEquals(listOf("c.amqhora"), listDir(dir), "$name left something behind")
                // an archive keeps any name
                c.export(dir.resolve("out.zip"), Archive.ZIP)
            }
        }
    }

    @Test
    fun exportNamesDifferingInCase() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val d = c.createFolder(Id.ROOT, "Docs")
            for (name in listOf("Read.me", "read.ME")) {
                val f = c.createFile(d, name)
                c.write(f, name.toByteArray(), VersionOptions(mediaType = "text/plain"))
            }
            assertFailsWith<UnportableNameException>("case clash") { c.export(dir.resolve("out"), Archive.FOLDER) }
            assertEquals(listOf("c.amqhora"), listDir(dir), "left behind")
        }
    }

    @Test
    fun exportTargetSurvives() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val f = c.createFile(Id.ROOT, "a")
            c.write(f, "a".toByteArray(), VersionOptions(mediaType = "text/plain"))
            val out = writeFiles(dir.resolve("out"), "keep.txt" to "mine")
            val taken = dir.resolve("taken.zip")
            Files.writeString(taken, "mine")
            for (format in archives) {
                for (target in listOf(out, taken)) assertExists { c.export(target, format) }
                assertEquals("mine", Files.readString(out.resolve("keep.txt")), "$format changed the folder")
                assertEquals("mine", Files.readString(taken), "$format changed the file")
            }
            assertEquals(listOf("c.amqhora", "out", "taken.zip"), listDir(dir))
        }
    }

    @Test
    fun exportFromTrashOrFile() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val d = c.createFolder(Id.ROOT, "d")
            val f = c.createFile(d, "a")
            c.write(f, "a".toByteArray(), VersionOptions(mediaType = "text/plain"))
            val out = dir.resolve("out")
            assertCode(Code.NOT_A_FOLDER, "from a file") { c.export(out, Archive.FOLDER, f) }
            c.trash.delete(d)
            assertCode(Code.IN_TRASH, "from the trash") { c.export(out, Archive.FOLDER, d) }
            assertFalse(exists(out), "left behind")
            val cause = ioCause { c.import(out, Archive.FOLDER, f) }
            assertTrue(cause is NoSuchFileException, "import from a missing folder: $cause")
            val src = writeFiles(dir.resolve("src"), "x" to "x")
            assertCode(Code.NOT_A_FOLDER, "import into a file") { c.import(src, Archive.FOLDER, f) }
        }
    }

    private val unix = Files.getFileStore(tempDir()).supportsFileAttributeView("posix")

    @Test
    fun importSkipsSymlinks() {
        if (!unix) return
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val src = writeFiles(dir.resolve("src"), "real.txt" to "real")
            Files.createSymbolicLink(src.resolve("link.txt"), src.resolve("real.txt"))
            assertEquals(1, c.import(src, Archive.FOLDER))
        }
    }

    // An exported folder has the usual permissions, not those of a temporary folder (0700), and nothing temporary is
    // left next to it.
    @Test
    fun exportedFolderHasTheUsualPermissions() {
        if (!unix) return
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            c.createFolder(Id.ROOT, "sub")
            c.export(dir.resolve("out"), Archive.FOLDER)
            Files.createDirectory(dir.resolve("usual"))

            fun mode(p: Path) = PosixFilePermissions.toString(Files.getPosixFilePermissions(p))
            val want = mode(dir.resolve("usual"))
            for (p in listOf("out", "out/sub")) assertEquals(want, mode(dir.resolve(p)), p)
            for (name in listDir(dir)) assertFalse(name.startsWith(".amqhora-export-"), "left behind: $name")
        }
    }

    /** A ZIP file with one stored entry `x` per name. */
    private fun writeRawZip(path: Path, vararg entries: RawEntry) {
        Files.write(path, rawZip(entries.map { it.copy(data = "x".toByteArray()) }))
    }

    // A ZIP entry name without the UTF-8 flag is UTF-8 if it is valid, else Latin-1; one with the flag that is not
    // valid UTF-8 is damage.
    @Test
    fun importZipNameEncodings() {
        val dir = tempDir()
        for ((name, flag, want) in listOf(
            Triple(unhex("636166c3a92e747874"), false, "café.txt"),
            Triple(unhex("636166e92e747874"), false, "café.txt"),
            Triple(unhex("636166c3a92e747874"), true, "café.txt"),
            Triple(unhex("636166e92e747874"), true, null),
        )) {
            val sub = tempDir()
            testContainer(sub.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
                val path = dir.resolve("a.zip")
                writeRawZip(path, RawEntry(name = name, flags = if (flag) 0x800 else 0))
                if (want == null) {
                    assertDamaged("${hex(name)} with the flag") { c.import(path, Archive.ZIP) }
                } else {
                    c.import(path, Archive.ZIP)
                    val got = children(c)
                    assertTrue(got.size == 1 && got[0].name == want, "${hex(name)} (flag $flag): imported $got")
                }
            }
        }
    }

    // ZIP64 is not supported: an entry with a ZIP64 extra field is refused.
    @Test
    fun importZip64Refused() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val path = dir.resolve("a.zip")
            val extra = byteArrayOf(1, 0, 0, 0)
            writeRawZip(path, entry("a.txt", "").copy(localExtra = extra, centralExtra = extra))
            assertDamaged { c.import(path, Archive.ZIP) }
        }
    }

    // An empty media type from `mediaTypeOf` is not replaced by a default: the import fails with INVALID_MEDIA_TYPE.
    @Test
    fun importEmptyMediaTypeFails() {
        val dir = tempDir()
        Files.writeString(dir.resolve("a"), "x")
        testContainer(tempDir().resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            assertCode(Code.INVALID_MEDIA_TYPE) {
                c.import(dir, Archive.FOLDER, Id.ROOT, ImportOptions(mediaTypeOf = { "" }))
            }
        }
    }

    // `null` from a Java `mediaTypeOf` is the caller's mistake, not application/octet-stream, and imports nothing.
    @Test
    fun importNullMediaTypeFails() {
        val dir = tempDir()
        Files.writeString(dir.resolve("a"), "x")
        // what a Java lambda returning null gives
        val javaNull =
            java.lang.reflect.Proxy.newProxyInstance(
                MediaTypeOf::class.java.classLoader,
                arrayOf(MediaTypeOf::class.java),
            ) {
                _,
                _,
                _,
                ->
                null
            } as MediaTypeOf
        testContainer(tempDir().resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            assertFailsWith<IllegalArgumentException> {
                c.import(dir, Archive.FOLDER, Id.ROOT, ImportOptions(mediaTypeOf = javaNull))
            }
            assertEquals(emptyList(), c.children(Id.ROOT))
        }
    }

    // The `mediaTypeOf` callback runs before `import` takes the container's lock, so it may call the container, also
    // from another thread.
    @Test
    fun mediaTypeOfMayCallTheContainer() {
        val dir = tempDir()
        Files.writeString(dir.resolve("a"), "x")
        Container.create(tempDir().resolve("c.amqhora")).use { c ->
            val result =
                CompletableFuture.supplyAsync {
                    val media =
                        ImportOptions(mediaTypeOf = {
                            val other = CompletableFuture.supplyAsync { runCatching { c.children(Id.ROOT) }.isSuccess }
                            if (other.get(5, TimeUnit.SECONDS)) "text/plain" else ""
                        })
                    c.import(dir, Archive.FOLDER, Id.ROOT, media)
                }
            assertEquals(1L, result.get(10, TimeUnit.SECONDS), "deadlock: the callback runs under the container's lock")
        }
    }

    // A ZIP64 extra field only in an entry's local header is refused as well, whether the entry comes first or
    // second; nothing is imported. Another extra field in the local header is ignored.
    @Test
    fun importZip64InLocalHeaderRefused() {
        val zip64 =
            ByteBuffer
                .allocate(
                    20,
                ).order(ByteOrder.LITTLE_ENDIAN)
                .put(byteArrayOf(1, 0, 16, 0))
                .putLong(1)
                .putLong(1)
                .array()
        val other = byteArrayOf(0x75, 0x78, 4, 0, 0, 0, 0, 0)

        fun with(extra: ByteArray) = entry("f", "x").copy(localExtra = extra)
        for ((name, entries, refused) in listOf(
            Triple("first", listOf(with(zip64)), true),
            Triple("second", listOf(entry("a", "aa"), with(zip64)), true),
            Triple("another extra field", listOf(with(other)), false),
        )) {
            val dir = tempDir()
            testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
                val path = dir.resolve("a.zip")
                Files.write(path, rawZip(entries))
                if (!refused) {
                    c.import(path, Archive.ZIP)
                    val got = children(c)
                    assertTrue(got.size == 1 && c.read(got[0].id).contentEquals("x".toByteArray()), "$name: $got")
                } else {
                    val e = assertDamaged(name) { c.import(path, Archive.ZIP) }
                    assertTrue(e.message!!.contains("ZIP64"), "$name: $e")
                    assertTrue(children(c).isEmpty(), "$name: imported")
                }
            }
        }
    }

    // One ZIP layout only, as in Dart: data in front of the archive, or an end record whose comment does not reach
    // the end of the file, is damaged.
    @Test
    fun importZipLayout() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val good = rawZip(listOf(entry("a.txt", "x")))
            val short = good.copyOf()
            short[short.size - 2] = 5
            val front = ByteArray(100) + good
            for ((name, data) in listOf("front.zip" to front, "comment.zip" to short)) {
                val path = dir.resolve(name)
                Files.write(path, data)
                assertDamaged(name) { c.import(path, Archive.ZIP) }
            }
            val path = dir.resolve("good.zip")
            Files.write(path, good)
            assertEquals(1, c.import(path, Archive.ZIP))
        }
    }

    // -------------------------------------------------------------------------------------------------------------
    // ZIP damage, depth, names

    /** The central directory records of a ZIP file: name and flags. */
    private fun centralFlags(zip: ByteArray): List<Pair<String, Int>> {
        val found = ArrayList<Pair<String, Int>>()
        for (i in 0 until zip.size - 46) {
            if (u32At(zip, i) == 0x02014b50L) {
                val length = u16At(zip, i + 28)
                found.add(String(zip, i + 46, length, Charsets.UTF_8) to u16At(zip, i + 8))
            }
        }
        return found
    }

    // Export sets the UTF-8 flag for names that are not plain ASCII, and only for them (decision D10).
    @Test
    fun exportZipUtf8Flag() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val d = c.createFolder(Id.ROOT, "Dokumente")
            for (name in listOf("plain.txt", "Grüße.txt")) c.createFile(d, name)
            val path = dir.resolve("out.zip")
            c.export(path, Archive.ZIP)
            assertEquals(
                listOf("Dokumente/" to 0, "Dokumente/Grüße.txt" to 0x800, "Dokumente/plain.txt" to 0),
                centralFlags(Files.readAllBytes(path)),
            )
        }
    }

    /** The offset of the [k]-th central directory record of a ZIP file. */
    private fun centralRecord(zip: ByteArray, k: Int): Int =
        (0 until zip.size - 4).filter { u32At(zip, it) == 0x02014b50L }[k]

    // What the directory of a ZIP file declares wrongly fails an import with DamagedArchive, but only after the target
    // is checked (NOT_FOUND, NOT_A_FOLDER), and before anything is written.
    @Test
    fun importZipChecksTheTargetFirst() {
        val dir = tempDir()
        val good = rawZip(listOf(entry("d/", ""), entry("d/a.txt", "hello"), entry("b.txt", "world")))
        val damaged = ArrayList<Pair<String, ByteArray>>()
        // a stored entry whose compressed size is not its size
        var z = good.copyOf()
        putU32(z, centralRecord(z, 1) + 20, 4)
        damaged.add("stored size" to z)
        // data past the directory
        z = good.copyOf()
        var at = centralRecord(z, 2)
        for (field in listOf(20, 24)) putU32(z, at + field, 5000)
        damaged.add("past the directory" to z)
        // a CRC-32 of 0 for content
        z = good.copyOf()
        putU32(z, centralRecord(z, 2) + 16, 0)
        damaged.add("CRC 0" to z)
        // two entries share one local header
        z = good.copyOf()
        val first = u32At(z, centralRecord(z, 1) + 42)
        putU32(z, centralRecord(z, 2) + 42, first)
        damaged.add("shared local header" to z)
        // one entry's data runs into the next entry
        z = rawZip(listOf(entry("a", "hello"), entry("b", "world")))
        at = centralRecord(z, 0)
        for (field in listOf(20, 24)) putU32(z, at + field, 10)
        damaged.add("overlap" to z)
        for ((what, zip) in damaged) {
            testContainer(dir.resolve("$what.amqhora"), chunkSize = 4).first.use { c ->
                val f = c.createFile(Id.ROOT, "f")
                val path = dir.resolve("a.zip")
                Files.write(path, zip)
                val before = c.maintenance.dump()
                assertCode(Code.NOT_FOUND, what) { c.import(path, Archive.ZIP, Id.of(ByteArray(16) { 9 })) }
                assertCode(Code.NOT_A_FOLDER, what) { c.import(path, Archive.ZIP, f) }
                assertDamaged(what) { c.import(path, Archive.ZIP) }
                assertEquals(before, c.maintenance.dump(), "$what: the failed import changed something")
            }
        }
        // the data-descriptor flag without a descriptor is damaged (SPECIFICATION 2.13)
        testContainer(dir.resolve("descriptor.amqhora"), chunkSize = 4).first.use { c ->
            val path = dir.resolve("a.zip")
            Files.write(path, rawZip(listOf(entry("a.txt", "hello").copy(flags = 8))))
            assertFailsWith<DamagedArchiveException> { c.import(path, Archive.ZIP) }
            // a CRC-32 of 0 for empty content is the right one
            val empty = dir.resolve("b.zip")
            Files.write(empty, rawZip(listOf(entry("empty.txt", ""))))
            assertEquals(1, c.import(empty, Archive.ZIP))
        }
    }

    // A ZIP path of 32,000 levels creates folders from the top down until one would be too deep (NESTED_TOO_DEEP),
    // then rolls back; no recursion per level (decision D9).
    @Test
    fun importDeepZipPath() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val path = dir.resolve("deep.zip")
            val name = "a/".repeat(32_000) + "f"
            Files.write(path, rawZip(listOf(RawEntry(name = name.toByteArray()))))
            val before = c.maintenance.dump()
            var result: Code? = null
            val t = Thread(null, { result = code { c.import(path, Archive.ZIP) } }, "deep", 1L shl 20)
            t.start()
            t.join()
            assertEquals(Code.NESTED_TOO_DEEP, result)
            assertEquals(before, c.maintenance.dump(), "the failed import changed something")
        }
    }

    // Folder export compares names by the simple lowercase mapping of each character (decision D4): `İ` and `i`,
    // `ẞ` and `ß` clash.
    @Test
    fun exportNamesDifferingInSimpleCase() {
        for (pair in listOf(listOf("\u0130", "i"), listOf("\u1e9e", "\u00df"))) {
            val dir = tempDir()
            testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
                for (name in pair) c.createFile(Id.ROOT, name)
                assertFailsWith<UnportableNameException>("$pair") { c.export(dir.resolve("out"), Archive.FOLDER) }
                assertEquals(listOf("c.amqhora"), listDir(dir), "left behind")
            }
        }
    }

    // A name that is not UTF-8 is INVALID_NAME at its entry (decision F1): after the target is checked (NOT_FOUND,
    // NOT_A_FOLDER) and after the entries before it, before those after it. Nothing is written.
    @Test
    fun importNameThatIsNotUtf8() {
        val dir = tempDir()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val file = c.createFile(Id.ROOT, "zz")
            val missing = Id.parse("7f000000000000000000000000000009")
            val path = dir.resolve("bad.sqlar")
            // in the order of names: "A\xff", "zz" (taken), "\xff"
            newSqlar(
                path,
                listOf(raw(unhex("41ff")), 0x81a4, 0, 1, b("a".toByteArray())),
                listOf(t("zz"), 0x81a4, 0, 1, b("z".toByteArray())),
                listOf(raw(unhex("ff2f696e6e6572")), 0x81a4, 0, 1, b("b".toByteArray())),
            )
            val before = c.maintenance.dump()
            assertCode(Code.NOT_FOUND) { c.import(path, Archive.SQLAR, missing) }
            assertCode(Code.NOT_A_FOLDER) { c.import(path, Archive.SQLAR, file) }
            assertCode(Code.INVALID_NAME) { c.import(path, Archive.SQLAR) }
            // without the first entry, the taken name comes first
            val later = dir.resolve("later.sqlar")
            newSqlar(
                later,
                listOf(t("zz"), 0x81a4, 0, 1, b("z".toByteArray())),
                listOf(raw(unhex("ff2f696e6e6572")), 0x81a4, 0, 1, b("b".toByteArray())),
            )
            assertCode(Code.NAME_TAKEN) { c.import(later, Archive.SQLAR) }
            // a folder that is not UTF-8, below valid entries
            val only = dir.resolve("only.sqlar")
            newSqlar(
                only,
                listOf(t("a"), 0x41ed, 0, 0, null),
                listOf(raw(unhex("612fff")), 0x41ed, 0, 0, null),
                listOf(raw(unhex("612fff2f66")), 0x81a4, 0, 1, b("b".toByteArray())),
            )
            assertCode(Code.INVALID_NAME) { c.import(only, Archive.SQLAR) }
            if (unix) {
                val src = dir.resolve("src")
                Files.createDirectory(src)
                // some file systems refuse such names; then there is nothing to test
                val made =
                    ProcessBuilder("sh", "-c", "printf x > \"\$(printf '\\377')\"")
                        .directory(src.toFile())
                        .start()
                        .waitFor() == 0 && listDir(src).isNotEmpty()
                if (made) {
                    assertCode(Code.NOT_FOUND) { c.import(src, Archive.FOLDER, missing) }
                    assertCode(Code.NOT_A_FOLDER) { c.import(src, Archive.FOLDER, file) }
                    assertCode(Code.INVALID_NAME) { c.import(src, Archive.FOLDER) }
                }
            }
            assertEquals(before, c.maintenance.dump(), "a failed import changed something")
        }
    }

    // -------------------------------------------------------------------------------------------------------------
    // Internals

    @Test
    fun reservedNames() {
        for ((name, want) in listOf(
            "CON" to true,
            "nul.txt" to true,
            "Com1" to true,
            "lpt¹.x" to true,
            "COM" to false,
            "com10" to false,
            "console" to false,
            "aux." to true,
            "x.con" to false,
        )) {
            assertEquals(want, reservedName(name), name)
        }
    }

    // Folder export compares names by the simple lowercase mapping of each character (decision D4).
    @Test
    fun simpleLowercaseMapping() {
        assertEquals("abc", portableNameKey("ABC"))
        assertEquals("i", portableNameKey("\u0130")) // İ: one character, not two
        assertEquals("οδοσ", portableNameKey("ΟΔΟΣ")) // no final sigma
        assertEquals("ς", portableNameKey("ς"))
        assertEquals("ß", portableNameKey("ẞ"))
        assertNotEquals(portableNameKey("ss"), portableNameKey("ß"))
    }

    // The names an export to a folder accepts, as the Rust library's portable_name gives them.
    @Test
    fun portableNames() {
        for (name in listOf(
            "a:b",
            "a\\b",
            "what?",
            "star*",
            "q\"",
            "<",
            ">",
            "pipe|",
            "dot.",
            "space ",
            "CON",
            "nul.txt",
        )) {
            assertFalse(isPortableName(name), name)
        }
        for (name in listOf("a", "a.b", ".hidden", " lead", "COM", "console", "x.con", "Readme.md", "ü")) {
            assertTrue(isPortableName(name), name)
        }
    }

    // An import reads the archive with no lock held: other calls run between its entries.
    @Test
    fun importReadsTheArchiveWithoutTheLock() {
        val src = writeFiles(tempDir().resolve("src"), "a.txt" to "a", "d/b.txt" to "b")
        Container.createInMemory().use { c ->
            var others = 0
            c.beforeImportRead = { _ ->
                val other = thread { c.root().also { others++ } }
                other.join(10_000)
                assertFalse(other.isAlive, "the import held the lock while it read")
            }
            assertEquals(2, c.import(src, Archive.FOLDER))
            assertEquals(2, others)
            assertEquals("b", String(c.read(c.nodeAt("d/b.txt").id)!!))
        }
    }

    // A sealed import into a container that is unlocked while the import reads: the content staged while it was locked
    // is hashed with the data key when it is stored, not refused with LOCKED.
    @Test
    fun sealedImportUnlockedWhileReading() {
        val src = writeFiles(tempDir().resolve("src"), "a.txt" to "a", "d/b.txt" to "b")
        Container.createInMemory(cheap(4 shl 20)).use { c ->
            c.encryption.addPassword("pw")
            c.encryption.lock()
            c.beforeImportRead = { k -> if (k == 0) c.encryption.unlock("pw") }
            assertEquals(2, c.import(src, Archive.FOLDER, Id.ROOT, ImportOptions(sealed = true)))
            c.beforeImportRead = null
            val b = c.nodeAt("d/b.txt")
            assertTrue(b.nameSealed)
            assertEquals("b", String(c.read(b.id)!!))
            assertEquals(emptyList(), c.maintenance.check())
        }
    }

    // An entry that fails to read fails the import where it is: nothing after it is read, and an earlier entry's error
    // wins.
    @Test
    fun importStopsReadingAtAFailedEntry() {
        val src = writeFiles(tempDir().resolve("src"), "a.txt" to "a", "b.txt" to "b", "c.txt" to "c")
        Container.createInMemory().use { c ->
            val read = ArrayList<Int>()
            c.beforeImportRead = { k ->
                read.add(k)
                // longer than listed: content that changed
                if (k == 1) Files.writeString(src.resolve("b.txt"), "longer")
            }
            val before = c.maintenance.dump()
            assertDamaged("b.txt grew") { c.import(src, Archive.FOLDER) }
            assertEquals(listOf(0, 1), read)
            assertEquals(before, c.maintenance.dump(), "the failed import changed something")
            Files.writeString(src.resolve("b.txt"), "b")
            c.createFile(Id.ROOT, "a.txt")
            read.clear()
            assertCode(Code.NAME_TAKEN) { c.import(src, Archive.FOLDER) }
            assertEquals(listOf(0, 1), read)
        }
    }

    // An export that would need ZIP64 fails before anything is written.
    @Test
    fun exportTooLargeForZip() {
        fun item(path: String, size: Long, isFile: Boolean) = ZipLimitItem(Id.ROOT, path, size, isFile)
        val many = (0 until 0xffff).map { item(it.toString(), 0, false) }
        for ((what, items) in listOf(
            "65535 entries" to many,
            "4 GiB entry" to listOf(item("a", 0xffffffffL, true)),
            // a folder's name gets a `/`
            "long folder name" to listOf(item("a".repeat(MAX_NAME_ZIP), 0, false)),
            "long file name" to listOf(item("a".repeat(MAX_NAME_ZIP + 1), 0, true)),
        )) {
            assertFailsWith<TooLargeForZipException>(what) { checkZipLimits(items) }
        }
        checkZipLimits(many.subList(0, 0xfffe))
        checkZipLimits(listOf(item("a".repeat(MAX_NAME_ZIP), 0, true)))
    }

    @Test
    fun dosTimes() {
        // 2024-05-06 07:08:10 UTC
        assertEquals(DosTime((44 shl 9) or (5 shl 5) or 6, (7 shl 11) or (8 shl 5) or 5), dosTime(1_714_979_290_000))
        assertEquals(DosTime((1 shl 5) or 1, 0), dosTime(0))
        assertEquals(DosTime((1 shl 5) or 1, 0), dosTime(-1))
        // 2107-12-31 23:59:58 is the last time MS-DOS holds
        val last = DosTime((127 shl 9) or (12 shl 5) or 31, (23 shl 11) or (59 shl 5) or 29)
        assertEquals(last, dosTime(4_354_819_198_000))
        assertEquals(last, dosTime(4_354_819_200_000))
        assertEquals(last, dosTime(Long.MAX_VALUE))
        assertEquals(CivilDate(1970L, 1, 1), civilFromDays(0))
        assertEquals(CivilDate(1969L, 12, 31), civilFromDays(-1))
        assertEquals(CivilDate(2000L, 2, 29), civilFromDays(11_016))
    }

    @Test
    fun zip64Extra() {
        assertTrue(hasZip64(byteArrayOf(1, 0, 0, 0)))
        assertFalse(hasZip64(byteArrayOf(0x75, 0x78, 4, 0, 0, 0, 0, 0)))
        assertTrue(hasZip64(byteArrayOf(0x75, 0x78, 0, 0, 1, 0, 0, 0)))
        assertFalse(hasZip64(byteArrayOf(1)))
    }

    private companion object {
        /** The longest name a ZIP file holds. */
        const val MAX_NAME_ZIP = 0xffff
    }

    // A ZIP export streams each file: its content and deflated form are never whole in memory, and the local header
    // is written once the sizes are known. The bytes are those of deflating each file whole, stored where that is no
    // smaller, with no data descriptor, and the file ends with the end record (an incompressible last entry
    // overwrote the deflated bytes written first).
    @Test
    fun zipExportStreamsEachFile() {
        val dir = tempDir()
        val rnd = java.util.Random(3)

        fun rand(n: Int) = ByteArray(n).also(rnd::nextBytes)
        val contents =
            linkedMapOf(
                "a/low.bin" to ByteArray(20_000) { rnd.nextInt(16).toByte() },
                "a/mixed.bin" to rand(3000) + ByteArray(9000) { (it % 7).toByte() },
                "a/text.txt" to ByteArray(3 * 1024 + 17) { "abcdefgh $it\n"[it % 11].code.toByte() },
                "empty" to ByteArray(0),
                "one" to byteArrayOf(1),
                "sealed.txt" to ByteArray(5000) { 'x'.code.toByte() },
                "z-random.bin" to rand(10_001),
            )
        val path = dir.resolve("x.zip")
        testContainer(dir.resolve("c.amqhora"), chunkSize = 1024).first.use { c ->
            c.encryption.addPassword("pw")
            val a = c.createFolder(Id.ROOT, "a")
            for ((name, data) in contents) {
                val inA = name.startsWith("a/")
                val f = c.createFile(if (inA) a else Id.ROOT, name.substringAfter('/'))
                if (data.isNotEmpty() || name == "empty") {
                    c.write(
                        f,
                        data,
                        VersionOptions(
                            mediaType = "application/octet-stream",
                            sealing = if (name ==
                                "sealed.txt"
                            ) {
                                Sealing.SEALED
                            } else {
                                Sealing.PLAIN
                            },
                        ),
                    )
                }
            }
            c.export(path, Archive.ZIP)
        }
        val zip = Files.readAllBytes(path)
        val le = ByteBuffer.wrap(zip).order(ByteOrder.LITTLE_ENDIAN)
        var at = 0
        val seen = ArrayList<String>()
        while (le.getInt(at) == 0x04034b50) {
            val flags = le.getShort(at + 6).toInt()
            val method = le.getShort(at + 8).toInt()
            val crc = le.getInt(at + 14).toLong() and 0xffffffffL
            val stored = le.getInt(at + 18)
            val size = le.getInt(at + 22)
            val nameLength = le.getShort(at + 26).toInt()
            val extraLength = le.getShort(at + 28).toInt()
            val name = String(zip, at + 30, nameLength, Charsets.UTF_8)
            val dataAt = at + 30 + nameLength + extraLength
            val data = zip.copyOfRange(dataAt, dataAt + stored)
            assertEquals(0, flags and 8, "$name: a data descriptor")
            seen.add(name)
            val want = contents[name]
            if (want == null) {
                assertEquals("a/", name)
            } else {
                val deflated = if (want.isEmpty()) want else rawDeflate(want)
                val deflate = want.isNotEmpty() && deflated.size < want.size
                assertEquals(if (deflate) 8 else 0, method, name)
                assertContentEquals(if (deflate) deflated else want, data, name)
                assertEquals(want.size, size, name)
                assertEquals(crc32(want), crc, name)
            }
            at = dataAt + stored
        }
        assertEquals(listOf("a/") + contents.keys, seen)
        assertEquals(0x02014b50, le.getInt(at), "the central directory follows the last entry")
        val end = zip.size - 22
        assertEquals(0x06054b50, le.getInt(end), "the file ends with the end record")
        assertEquals(at, le.getInt(end + 16), "where the central directory starts")
        assertEquals(end - at, le.getInt(end + 12), "the size of the central directory")
    }

    // A folder export claims its target with an empty folder and renames over it: a folder someone else makes there
    // after the first check is not replaced, nor is the claimed folder once someone put something into it.
    @Test
    fun folderExportNeverReplacesAFolderMadeInBetween() {
        if (!unix) return
        val dir = tempDir()
        val built = Files.createDirectory(dir.resolve("built"))
        Files.writeString(built.resolve("f"), "f")
        val target = dir.resolve("out")
        Files.createDirectory(target)
        assertFailsWith<FileAlreadyExistsException>("an empty folder there") { moveIntoPlace(built, target) }
        assertTrue(Files.exists(built.resolve("f")) && listDir(target).isEmpty(), "replaced")
        Files.delete(target)
        // something put into the claimed folder
        assertFailsWith<FileAlreadyExistsException>("something put into it") {
            moveIntoPlace(built, target) { Files.writeString(target.resolve("theirs"), "t") }
        }
        assertEquals(listOf("theirs"), listDir(target), "theirs went")
        Files.delete(target.resolve("theirs"))
        Files.delete(target)
        moveIntoPlace(built, target)
        assertEquals(listOf("f"), listDir(target))
        assertFalse(exists(built))
    }

    // A folder import opens each file without following a link and checks that it is the one it listed: a folder above
    // it replaced with a link, or another file renamed over it, after the listing is not read.
    @Test
    fun folderImportReadsOnlyWhatItListed() {
        if (!unix) return
        val dir = tempDir()
        val elsewhere = writeFiles(dir.resolve("elsewhere"), "sub/a.txt" to "SECRET!")
        testContainer(dir.resolve("c.amqhora")).first.use { c ->
            val src = writeFiles(dir.resolve("src1"), "sub/a.txt" to "public!")
            assertDamaged("a folder replaced with a link") {
                c.import(
                    src,
                    Archive.FOLDER,
                    Id.ROOT,
                    ImportOptions(mediaTypeOf = {
                        if (Files.isDirectory(src.resolve("sub"), LinkOption.NOFOLLOW_LINKS)) {
                            Files.move(src.resolve("sub"), dir.resolve("moved"))
                            Files.createSymbolicLink(src.resolve("sub"), elsewhere.resolve("sub"))
                        }
                        "text/plain"
                    }),
                )
            }
            val src2 = writeFiles(dir.resolve("src2"), "a.txt" to "public!")
            assertDamaged("another file renamed over it") {
                c.import(
                    src2,
                    Archive.FOLDER,
                    Id.ROOT,
                    ImportOptions(mediaTypeOf = {
                        Files.writeString(dir.resolve("other.txt"), "SECRET!")
                        Files.move(
                            dir.resolve("other.txt"),
                            src2.resolve("a.txt"),
                            java.nio.file.StandardCopyOption.REPLACE_EXISTING,
                        )
                        "text/plain"
                    }),
                )
            }
            val src4 = writeFiles(dir.resolve("src4"), "a.txt" to "public!")
            assertDamaged("a link put in its place") {
                c.import(
                    src4,
                    Archive.FOLDER,
                    Id.ROOT,
                    ImportOptions(mediaTypeOf = {
                        Files.delete(src4.resolve("a.txt"))
                        Files.createSymbolicLink(src4.resolve("a.txt"), elsewhere.resolve("sub/a.txt"))
                        "text/plain"
                    }),
                )
            }
            assertEquals(emptyList(), c.children(Id.ROOT), "something was imported")
            val src3 = writeFiles(dir.resolve("src3"), "sub/a.txt" to "public!")
            assertEquals(1, c.import(src3, Archive.FOLDER))
        }
    }

    /**
     * [data] deflated (raw with [nowrap], else zlib) and flushed before the end, so that the stream without its last
     * byte still gives all of [data] but has not ended.
     */
    private fun flushedDeflate(data: ByteArray, nowrap: Boolean): ByteArray {
        val d = Deflater(Deflater.DEFAULT_COMPRESSION, nowrap)
        val out = ByteArrayOutputStream()
        val buf = ByteArray(8192)
        d.setInput(data)
        while (true) {
            val n = d.deflate(buf, 0, buf.size, Deflater.SYNC_FLUSH)
            out.write(buf, 0, n)
            if (n < buf.size) break
        }
        d.finish()
        while (!d.finished()) out.write(buf, 0, d.deflate(buf))
        d.end()
        return out.toByteArray()
    }

    // SPECIFICATION 2.13: a deflated entry whose stream ends early, even after all the content came out, or that has data
    // after its end, is damaged; in a ZIP file and in an SQLite Archive.
    @Test
    fun importDeflateStreamCutOrWithTrailingData() {
        val dir = tempDir()
        val data = "hello hello hello hello".toByteArray()
        testContainer(dir.resolve("c.amqhora"), chunkSize = 4).first.use { c ->
            val raw = flushedDeflate(data, nowrap = true)
            val zlibbed = flushedDeflate(data, nowrap = false)
            val cases =
                listOf(
                    "whole" to raw,
                    "cut" to raw.copyOf(raw.size - 1),
                    "trailing" to raw + "junk".toByteArray(),
                    "trailing zero" to raw + byteArrayOf(0),
                )
            for ((what, compressed) in cases) {
                val path = dir.resolve("$what.zip")
                Files.write(
                    path,
                    rawZip(
                        listOf(
                            RawEntry(name = "a".toByteArray(), data = data, deflate = true, compressed = compressed),
                        ),
                    ),
                )
                if (what == "whole") {
                    assertEquals(1, c.import(path, Archive.ZIP, c.createFolder(Id.ROOT, "zip-ok")), what)
                } else {
                    assertDamaged("zip $what") { c.import(path, Archive.ZIP) }
                }
            }
            val sqlarCases =
                listOf(
                    "whole" to zlibbed,
                    "cut" to zlibbed.copyOf(zlibbed.size - 1),
                    "trailing" to zlibbed + "junk".toByteArray(),
                )
            for ((what, compressed) in sqlarCases) {
                val path = dir.resolve("$what.sqlar")
                newSqlar(path, listOf(t("a"), 0x81a4, 0, data.size, b(compressed)))
                if (what == "whole") {
                    assertEquals(1, c.import(path, Archive.SQLAR, c.createFolder(Id.ROOT, "sqlar-ok")), what)
                } else {
                    assertDamaged("sqlar $what") { c.import(path, Archive.SQLAR) }
                }
            }
            assertEquals(listOf("sqlar-ok", "zip-ok"), children(c).map { it.name })
        }
    }
}
