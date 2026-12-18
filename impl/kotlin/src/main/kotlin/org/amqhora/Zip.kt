package org.amqhora

import java.io.IOException
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.Path
import java.nio.file.StandardOpenOption
import java.util.zip.CRC32
import java.util.zip.DataFormatException
import java.util.zip.Deflater
import java.util.zip.Inflater

// A small ZIP reader and writer for export and import: stored and deflated entries, UTF-8 names, no ZIP64 and no
// encryption. Archives are untrusted (rule R8): one layout only, every size checked before anything is read, and
// content inflated piece by piece, never beyond what an entry declares.

private const val LOCAL_HEADER = 0x04034b50L
private const val CENTRAL_HEADER = 0x02014b50L
private const val END = 0x06054b50L
private const val UTF8_FLAG = 1 shl 11
private const val STORED = 0
private const val DEFLATED = 8

/** The ZIP64 markers: without ZIP64, sizes and offsets stay below [ZIP_MAX_SIZE]; an export writes fewer entries than 65,535. */
internal const val ZIP_MAX_SIZE = 0xffffffffL
internal const val ZIP_MAX_ENTRIES = 0xffff

/** The longest name an entry can have: its length is a 16-bit field. */
internal const val ZIP_MAX_NAME = 0xffff

/** The fixed part of a central directory record. */
internal const val CENTRAL_RECORD = 46L

/** The fixed part of a local header. */
private const val LOCAL_RECORD = 30L

/** The "extended timestamp" extra field every entry gets. */
internal const val TIMESTAMP_EXTRA = 9L

internal fun damaged(what: String): DamagedArchiveException = DamagedArchiveException(what)

/** Little-endian fields, appended. */
private class LeBytes(capacity: Int) {
    private val out = java.io.ByteArrayOutputStream(capacity)

    fun u16(v: Int): LeBytes {
        out.write(v and 0xff)
        out.write((v ushr 8) and 0xff)
        return this
    }

    fun u32(v: Long): LeBytes {
        u16((v and 0xffff).toInt())
        u16(((v ushr 16) and 0xffff).toInt())
        return this
    }

    fun bytes(b: ByteArray): LeBytes {
        out.write(b)
        return this
    }

    fun toByteArray(): ByteArray = out.toByteArray()
}

// -----------------------------------------------------------------------------------------------------------------
// Writing

/** Writes a new ZIP file entry by entry; the caller removes the file if writing fails. */
internal class ZipWriter private constructor(private val out: FileChannel) : AutoCloseable {
    private var offset = 0L
    private val central = java.io.ByteArrayOutputStream()
    private var count = 0

    companion object {
        /** Creates the file at [path]; fails if it exists. */
        fun create(path: Path): ZipWriter =
            ZipWriter(FileChannel.open(path, StandardOpenOption.WRITE, StandardOpenOption.CREATE_NEW))
    }

    /** Writes [len] bytes of [b] from [off] at [offset], which does not move. */
    private fun writeAt(b: ByteArray, off: Int, len: Int, at: Long) {
        val buf = ByteBuffer.wrap(b, off, len)
        var pos = at
        while (buf.hasRemaining()) pos += out.write(buf, pos)
    }

    /** Adds a directory. [modified] is in Unix milliseconds. */
    fun addDirectory(name: String, modified: Long) {
        addEntry(name, modified, null, 0) { }
    }

    /**
     * Adds a file of [size] bytes, deflated when that makes it smaller. [content] passes the content to its argument
     * piece by piece; it runs once, or twice when the content is stored after all, and must pass the same bytes each
     * time. Neither the content nor its deflated form is held whole: the local header is written once the sizes are
     * known, before the data, as if both had been known in advance. [modified] is in Unix milliseconds. Whatever a
     * field cannot hold is a [TooLargeForZipException]; nothing is cut off.
     */
    fun addFile(name: String, modified: Long, size: Long, content: ((ByteArray) -> Unit) -> Unit) {
        addEntry(name, modified, size, size, content)
    }

    private fun addEntry(
        name: String,
        modified: Long,
        file: Long?,
        size: Long,
        content: ((ByteArray) -> Unit) -> Unit,
    ) {
        if (offset >= ZIP_MAX_SIZE) throw TooLargeForZipException("the file grows beyond 4 GiB")
        if (count + 1 >= ZIP_MAX_ENTRIES) throw TooLargeForZipException("${count + 1} entries")
        val dir = file == null
        if (size >= ZIP_MAX_SIZE) throw TooLargeForZipException("an entry of $size bytes")
        val fullName = utf8OrNull(if (dir) "$name/" else name) ?: throw InternalException("a name is not Unicode")
        if (fullName.size > ZIP_MAX_NAME) throw TooLargeForZipException("a name of ${fullName.size} bytes")
        val (date, time) = dosTime(modified)
        val extra = timestampExtra(modified)
        // the flag says the name is UTF-8; plain ASCII needs none
        val flags = if (fullName.all { it >= 0 }) 0 else UTF8_FLAG
        val dataStart = offset + LOCAL_RECORD + fullName.size + extra.size

        // the data first, deflated, as long as that stays smaller than the content
        val crc = CRC32()
        var method = STORED
        var stored = 0L
        var seen = 0L
        if (size > 0) {
            val d = Deflater(Deflater.DEFAULT_COMPRESSION, true)
            try {
                val buf = ByteArray(64 shl 10)
                // false once the deflated form is no smaller than the content: then it is stored
                var smaller = true

                fun emit(n: Int) {
                    writeAt(buf, 0, n, dataStart + stored)
                    stored += n
                    if (stored >= size) smaller = false
                }
                content { piece ->
                    seen += piece.size
                    crc.update(piece)
                    if (smaller) {
                        d.setInput(piece)
                        while (smaller && !d.needsInput()) emit(d.deflate(buf))
                    }
                }
                if (smaller) {
                    d.finish()
                    while (smaller && !d.finished()) emit(d.deflate(buf))
                }
                if (smaller) method = DEFLATED
            } finally {
                d.end()
            }
            if (method == STORED) {
                // deflating does not make it smaller: the content as it is, over what was written
                stored = 0L
                content { piece ->
                    writeAt(piece, 0, piece.size, dataStart + stored)
                    stored += piece.size
                }
                out.truncate(dataStart + stored)
            }
        }
        if (seen != size || stored > size) throw InternalException("the content is not $size bytes")
        val crcValue = crc.value

        fun header(isCentral: Boolean): ByteArray {
            val b = LeBytes(64 + fullName.size)
            b.u32(if (isCentral) CENTRAL_HEADER else LOCAL_HEADER)
            if (isCentral) b.u16(0x031e) // made by: Unix, ZIP 3.0
            b
                .u16(20)
                .u16(flags)
                .u16(method)
                .u16(time)
                .u16(date)
            b.u32(crcValue).u32(stored).u32(size)
            b.u16(fullName.size).u16(TIMESTAMP_EXTRA.toInt())
            if (isCentral) {
                b.bytes(ByteArray(6)) // comment, disk, internal attributes
                // Unix mode drwxr-xr-x (and the MS-DOS directory bit) or -rw-r--r--
                val attributes = if (dir) (0x41ed.toLong() shl 16) or 0x10 else 0x81a4.toLong() shl 16
                b.u32(attributes)
                b.u32(offset)
            }
            return b.bytes(fullName).bytes(extra).toByteArray()
        }
        val local = header(false)
        writeAt(local, 0, local.size, offset)
        central.write(header(true))
        offset = dataStart + stored
        count++
    }

    /** Writes the central directory and the end record, and syncs the file. */
    fun finish() {
        val size = central.size().toLong()
        if (offset >= ZIP_MAX_SIZE || size >= ZIP_MAX_SIZE) throw TooLargeForZipException("the file grows beyond 4 GiB")
        val end =
            LeBytes(22)
                .u32(END)
                .u32(0) // disks
                .u16(count)
                .u16(count)
                .u32(size)
                .u32(offset)
                .u16(0) // comment
                .toByteArray()
        val directory = central.toByteArray()
        writeAt(directory, 0, directory.size, offset)
        writeAt(end, 0, end.size, offset + directory.size)
        out.truncate(offset + directory.size + end.size)
        out.force(true)
    }

    override fun close() {
        out.close()
    }
}

/** Deflate with a zlib header and trailer, as an SQLite Archive stores content. */
internal fun zlibCompress(data: ByteArray): ByteArray {
    val d = Deflater(Deflater.DEFAULT_COMPRESSION, false)
    try {
        d.setInput(data)
        d.finish()
        val out = java.io.ByteArrayOutputStream(maxOf(64, data.size / 2))
        val buf = ByteArray(64 shl 10)
        while (!d.finished()) {
            val n = d.deflate(buf)
            out.write(buf, 0, n)
        }
        return out.toByteArray()
    } finally {
        d.end()
    }
}

/** A date of the proleptic Gregorian calendar. */
internal data class CivilDate(val year: Long, val month: Int, val day: Int)

/** The days since 1970-01-01 as a date of the proleptic Gregorian calendar. */
internal fun civilFromDays(days: Long): CivilDate {
    val z = days + 719_468
    val era = Math.floorDiv(z, 146_097L)
    val doe = Math.floorMod(z, 146_097L)
    val yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
    val doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    val mp = (5 * doy + 2) / 153
    val day = (doy - (153 * mp + 2) / 5 + 1).toInt()
    val month = (if (mp < 10) mp + 3 else mp - 9).toInt()
    return CivilDate(yoe + era * 400 + if (month <= 2) 1 else 0, month, day)
}

/** An MS-DOS date and time, as a ZIP header holds them. */
internal data class DosTime(val date: Int, val time: Int)

/**
 * The MS-DOS date and time of Unix milliseconds in UTC; MS-DOS holds the years 1980 to 2107 only, so earlier times
 * are its first moment and later ones its last.
 */
internal fun dosTime(ms: Long): DosTime {
    val secs = Math.floorDiv(ms, 1000L)
    val (year, month, day) = civilFromDays(Math.floorDiv(secs, 86_400L))
    if (year < 1980) return DosTime((1 shl 5) or 1, 0)
    if (year > 2107) return DosTime((127 shl 9) or (12 shl 5) or 31, (23 shl 11) or (59 shl 5) or 29)
    val s = Math.floorMod(secs, 86_400L).toInt()
    val hour = s / 3600
    val minute = s / 60 % 60
    val second = s % 60
    val date = ((year - 1980).toInt() shl 9) or (month shl 5) or day
    val time = (hour shl 11) or (minute shl 5) or (second / 2)
    return DosTime(date, time)
}

/**
 * The "extended timestamp" extra field (0x5455) with the Unix time. The field holds 32 bits: a time outside them
 * keeps its low 32 bits, as other ZIP writers do; the MS-DOS time is the one readers fall back on.
 */
private fun timestampExtra(ms: Long): ByteArray {
    val seconds = Math.floorDiv(ms, 1000L) and 0xffffffffL
    return LeBytes(9)
        .u16(0x5455)
        .u16(5)
        .bytes(byteArrayOf(1))
        .u32(seconds)
        .toByteArray()
}

// -----------------------------------------------------------------------------------------------------------------
// Reading

/**
 * One entry of a ZIP file as its directory declares it.
 *
 * @property name The path inside the archive, with `/` between the parts; without the `/` at the end of a directory.
 * @property size The size of the content, as declared.
 */
internal class ZipEntry(
    val name: String,
    val isDir: Boolean,
    val size: Long,
    val method: Int,
    val crc: Long,
    val compressed: Long,
    val offset: Long,
    /** The flags of the directory, which the local header must repeat. */
    val flags: Int,
    /** The name's bytes in the directory, which the local header must repeat. */
    val rawName: ByteArray,
)

/** The signature of a data descriptor, which may precede it. */
private const val DESCRIPTOR = 0x08074b50L

/** The flag of a data descriptor after the data. */
private const val DESCRIPTOR_FLAG = 8

/** The flags a local header must repeat: encrypted, data descriptor, UTF-8. */
private const val SAME_FLAGS = 1 or DESCRIPTOR_FLAG or UTF8_FLAG

/** Bounds-checked little-endian reads; `null` past the end. */
private class Cursor(val data: ByteArray, var at: Int = 0) {
    fun bytes(n: Int): ByteArray? {
        if (n < 0 || at > data.size - n) return null
        val b = data.copyOfRange(at, at + n)
        at += n
        return b
    }

    fun skip(n: Int): Boolean {
        if (n < 0 || at > data.size - n) return false
        at += n
        return true
    }

    fun u16(): Int? {
        if (at > data.size - 2) return null
        val v = (data[at].toInt() and 0xff) or ((data[at + 1].toInt() and 0xff) shl 8)
        at += 2
        return v
    }

    fun u32(): Long? {
        val lo = u16() ?: return null
        val hi = u16() ?: return null
        return lo.toLong() or (hi.toLong() shl 16)
    }
}

/** Whether an extra field holds a ZIP64 record (tag 0x0001). */
internal fun hasZip64(extra: ByteArray): Boolean {
    val c = Cursor(extra)
    while (true) {
        val tag = c.u16() ?: return false
        val size = c.u16() ?: return false
        if (tag == 0x0001) return true
        if (!c.skip(size)) return false
    }
}

/** Up to [n] bytes of [file] from [offset]; fewer at the end of the file. */
private fun readAt(file: FileChannel, offset: Long, n: Int): ByteArray {
    val buf = ByteBuffer.allocate(n)
    var at = offset
    while (buf.hasRemaining()) {
        val got = file.read(buf, at)
        if (got <= 0) break
        at += got
    }
    return buf.array().copyOf(buf.position())
}

/** Reads a ZIP file: the directory at once, the content of each entry on demand and piece by piece. */
internal class ZipReader private constructor(
    private val file: FileChannel,
    /** Where the central directory starts: every entry's data ends before it. */
    private val directory: Long,
    /** The entries, in the order of the directory. */
    val entries: List<ZipEntry>,
) : AutoCloseable {
    override fun close() {
        file.close()
    }

    companion object {
        /**
         * Opens a ZIP file and reads its directory: [DamagedArchiveException] for a file that uses what this reader
         * does not support, or whose directory or end record is damaged. The damage [check] finds is left to it.
         */
        fun open(path: Path): ZipReader {
            val file = FileChannel.open(path, StandardOpenOption.READ)
            try {
                return read(file)
            } catch (e: Throwable) {
                runCatching { file.close() }
                throw e
            }
        }

        private fun read(file: FileChannel): ZipReader {
            val length = file.size()
            // the end record is in the last 22 bytes plus a comment of up to 64 KiB
            val tailLength = minOf(length, 22L + 0xffff).toInt()
            val tailStart = length - tailLength
            val tail = readAt(file, tailStart, tailLength)
            if (tail.size != tailLength) throw damaged("not a ZIP file")
            var end = -1
            for (i in tail.size - 22 downTo 0) {
                if (Cursor(tail, i).u32() == END) {
                    end = i
                    break
                }
            }
            if (end < 0) throw damaged("not a ZIP file")
            val e = Cursor(tail, end + 10)

            fun broken() = damaged("damaged ZIP end record")
            val count = e.u16() ?: throw broken()
            val size = e.u32() ?: throw broken()
            val start = e.u32() ?: throw broken()
            val comment = e.u16() ?: throw broken()
            // a count of 65,535 may also mean "see ZIP64"; taken as the count, a ZIP64 file fails below, as its ZIP64
            // records lie between the directory and the end record
            if (size == ZIP_MAX_SIZE || start == ZIP_MAX_SIZE) throw damaged("ZIP64 is not supported")
            // one layout only, so that every reader sees the same entries: the end record's comment reaches the end
            // of the file, the directory ends where the end record starts, and (below) the first entry starts the
            // file
            if (end + 22 + comment != tail.size) throw broken()
            if (start + size != tailStart + end) throw damaged("the ZIP directory is out of range")
            if (size > Int.MAX_VALUE - 8) throw damaged("the ZIP directory is too large")
            val dir = readAt(file, start, size.toInt())
            val c = Cursor(dir)
            val entries = ArrayList<ZipEntry>(count)
            var first = start // the smallest offset of a local header
            repeat(count) {
                val entry = readCentral(c) ?: throw damaged("damaged ZIP directory")
                first = minOf(first, entry.offset)
                entries.add(entry)
            }
            // the directory holds exactly the entries the end record counts: a reader that goes by the directory
            // would see other entries
            if (c.at != dir.size) throw damaged("the ZIP directory holds more than its entries")
            // nothing in front of the first entry: no prepended data whose offsets other readers would shift
            if (count > 0 && first != 0L) throw damaged("the ZIP file has data before its first entry")
            return ZipReader(file, start, entries)
        }
    }

    /**
     * Where the extra field of an entry's local header starts, and where its data starts and ends;
     * [DamagedArchiveException] if the local header is not there.
     */
    private fun dataRange(e: ZipEntry): DataRange {
        val h = Cursor(readAt(file, e.offset, LOCAL_RECORD.toInt()))

        fun missing() = damaged("the local header of a ZIP entry was not found")
        if (h.u32() != LOCAL_HEADER) throw missing()
        h.at = 26
        val nameLength = h.u16() ?: throw missing()
        val extraLength = h.u16() ?: throw missing()
        val extra = e.offset + LOCAL_RECORD + nameLength
        val start = extra + extraLength
        return DataRange(extra, start, start + e.compressed)
    }

    /**
     * Where [e] ends: its local header, data and data descriptor. [DamagedArchiveException] unless the local header
     * repeats what the directory says (name, method, the flags of [SAME_FLAGS] and, without a data descriptor, CRC-32
     * and sizes), and so does the data descriptor, with or without its signature. Reads no further than [limit].
     */
    private fun localEnd(e: ZipEntry, limit: Long): Long {
        fun differs() = damaged("the local header of the ZIP entry ${quote(e.name)} differs")
        val h = Cursor(readAt(file, e.offset, LOCAL_RECORD.toInt()))
        if (h.u32() != LOCAL_HEADER) throw damaged("the local header of a ZIP entry was not found")
        h.at = 6
        val flags = h.u16() ?: throw differs()
        val method = h.u16() ?: throw differs()
        h.at = 14
        val crc = h.u32() ?: throw differs()
        val compressed = h.u32() ?: throw differs()
        val size = h.u32() ?: throw differs()
        val nameLength = h.u16() ?: throw differs()
        val extraLength = h.u16() ?: throw differs()
        if (flags and SAME_FLAGS != e.flags and SAME_FLAGS || method != e.method) throw differs()
        if (!readAt(file, e.offset + LOCAL_RECORD, nameLength).contentEquals(e.rawName)) throw differs()
        val end = e.offset + LOCAL_RECORD + nameLength + extraLength + e.compressed
        if (flags and DESCRIPTOR_FLAG == 0) {
            if (crc != e.crc || compressed != e.compressed || size != e.size) throw differs()
            return end
        }
        // the descriptor, with or without its signature, repeats the directory
        if (end >= limit) throw differs()
        val d = readAt(file, end, minOf(16L, limit - end).toInt())

        fun repeats(at: Int): Boolean {
            val c = Cursor(d, at)
            return c.u32() == e.crc && c.u32() == e.compressed && c.u32() == e.size
        }
        if (d.size >= 16 && Cursor(d).u32() == DESCRIPTOR && repeats(4)) return end + 16
        if (repeats(0)) return end + 12
        throw differs()
    }

    /**
     * Checks what the directory declares of each entry, before an import writes anything and after it checked its
     * target: a stored entry as long as its content, data inside the file and before the directory, a CRC-32 of 0
     * only for empty content, and no entry's data reaching into the next entry. [DamagedArchiveException] otherwise.
     */
    fun check() {
        for (e in entries) {
            if (e.isDir) continue
            if (e.method == STORED && e.compressed != e.size) {
                throw damaged("the ZIP entry ${quote(e.name)} is damaged")
            }
            if (e.offset + LOCAL_RECORD + e.compressed > directory) {
                throw damaged("the ZIP entry ${quote(e.name)} is out of range")
            }
            if (e.crc == 0L && e.size > 0) throw damaged("the ZIP entry ${quote(e.name)} has no CRC-32")
        }
        // every entry, its local header and data, ends before the next starts
        val order = entries.sortedBy { it.offset }
        for ((k, e) in order.withIndex()) {
            val next = if (k + 1 < order.size) order[k + 1].offset else directory
            if (localEnd(e, next) > next) throw damaged("the ZIP entry ${quote(e.name)} overlaps another")
        }
    }

    /**
     * The content of a file entry, read piece by piece. A read fails with [DamagedArchiveException] as soon as the
     * content would be longer than the entry declares, and at the end if it is shorter or its CRC-32 does not match.
     */
    fun reader(e: ZipEntry): InputStream {
        val (extraStart, start, end) = dataRange(e)
        // at most 64 KiB
        val extra = readAt(file, extraStart, (start - extraStart).toInt())
        if (extra.size.toLong() != start - extraStart) throw damaged("the local header of a ZIP entry was not found")
        if (hasZip64(extra)) throw damaged("ZIP64 is not supported")
        if (end > directory) throw damaged("the ZIP entry ${quote(e.name)} is out of range")
        val section = Section(file, start, e.compressed)
        val inner = if (e.method == DEFLATED) InflatingStream(section, Inflater(true)) else section
        return CheckedStream(inner, e.name, e.size, e.crc)
    }
}

/** Where the extra field of an entry's local header starts, and where its data starts and ends. */
private data class DataRange(val extraStart: Long, val start: Long, val end: Long)

/** One central directory record; `null` if it is cut off or not one. */
private fun readCentral(c: Cursor): ZipEntry? {
    if (c.u32() != CENTRAL_HEADER) return null
    if (!c.skip(4)) return null
    val flags = c.u16() ?: return null
    val method = c.u16() ?: return null
    if (!c.skip(4)) return null // time, date
    val crc = c.u32() ?: return null
    val compressed = c.u32() ?: return null
    val uncompressed = c.u32() ?: return null
    val nameLength = c.u16() ?: return null
    val extraLength = c.u16() ?: return null
    val commentLength = c.u16() ?: return null
    if (!c.skip(8)) return null
    val offset = c.u32() ?: return null
    val rawName = c.bytes(nameLength) ?: return null
    val extra = c.bytes(extraLength) ?: return null
    if (!c.skip(commentLength)) return null
    if (flags and 1 != 0) throw damaged("encrypted ZIP entries are not supported")
    if (compressed == ZIP_MAX_SIZE || uncompressed == ZIP_MAX_SIZE || offset == ZIP_MAX_SIZE || hasZip64(extra)) {
        throw damaged("ZIP64 is not supported")
    }
    val name =
        decodeUtf8OrNull(rawName)
            ?: if (flags and UTF8_FLAG != 0) {
                throw damaged("a ZIP entry name is not valid UTF-8 despite its flag")
            } else {
                // without the flag: UTF-8 if it is valid (many tools omit the flag), else Latin-1
                String(rawName, Charsets.ISO_8859_1)
            }
    if (name.endsWith("/")) {
        // a folder holds no data, and no reader may see a method it lacks
        if (method != STORED && method != DEFLATED || compressed != 0L || uncompressed != 0L) {
            throw damaged("a ZIP folder entry has data")
        }
        return ZipEntry(name.dropLast(1), true, 0, method, crc, 0, offset, flags, rawName)
    }
    // what the entry declares is checked before anything is read; its sizes by `check`
    if (method != STORED && method != DEFLATED) throw damaged("ZIP compression method $method is not supported")
    return ZipEntry(name, false, uncompressed, method, crc, compressed, offset, flags, rawName)
}

/** [left] bytes of a file from [at]. */
private class Section(private val file: FileChannel, private var at: Long, private var left: Long) : InputStream() {
    override fun read(): Int = readOneByte()

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        if (len == 0) return 0
        if (left == 0L) return -1
        val n = minOf(len.toLong(), left, 64L shl 10).toInt()
        val got = file.read(ByteBuffer.wrap(b, off, n), at)
        if (got <= 0) throw damaged("a ZIP entry is cut off")
        at += got
        left -= got
        return got
    }
}

/**
 * Inflates what [source] gives, piece by piece; bad data is a [DamagedArchiveException] (SPECIFICATION 2.13). So is a
 * stream that ends early, even if all the content came out of it, and data after its end.
 */
internal class InflatingStream(private val source: InputStream, private val inflater: Inflater) : InputStream() {
    private val input = ByteArray(16 shl 10)
    private var ended = false

    override fun read(): Int = readOneByte()

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        if (len == 0) return 0
        while (true) {
            if (inflater.finished()) {
                if (!ended) {
                    if (inflater.remaining > 0 || source.read(input, 0, input.size) > 0) {
                        throw damaged("data after the end of the compressed data")
                    }
                    ended = true
                }
                return -1
            }
            val n =
                try {
                    inflater.inflate(b, off, len)
                } catch (e: DataFormatException) {
                    throw damaged("bad compressed data: ${e.message}")
                }
            if (n > 0) return n
            if (inflater.needsDictionary()) throw damaged("bad compressed data: a dictionary is needed")
            if (inflater.needsInput() && !inflater.finished()) {
                val got = source.read(input, 0, input.size)
                if (got <= 0) throw damaged("the compressed data is cut off")
                inflater.setInput(input, 0, got)
            }
        }
    }

    override fun close() {
        inflater.end()
        source.close()
    }
}

/** Checks content against its declared size and CRC-32 while it is read; every error is damage. */
private class CheckedStream(
    private val inner: InputStream,
    private val name: String,
    private val size: Long,
    private val crc: Long,
) : InputStream() {
    private var total = 0L
    private val sum = CRC32()

    override fun read(): Int = readOneByte()

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        if (len == 0) return 0
        val n =
            try {
                inner.read(b, off, len)
            } catch (e: IOException) {
                throw damaged("the ZIP entry ${quote(name)} cannot be read: ${e.message}")
            }
        if (n < 0) {
            if (total != size || sum.value != crc) throw damaged("the ZIP entry ${quote(name)} is damaged")
            return -1
        }
        total += n
        if (total > size) throw damaged("the ZIP entry ${quote(name)} is longer than it declares")
        sum.update(b, off, n)
        return n
    }

    override fun close() {
        inner.close()
    }
}

/**
 * The single-byte [InputStream.read] of the streams of this library, through their array read: the next byte, or -1
 * at the end. A read of one byte that returns 0 is tried again.
 */
internal fun InputStream.readOneByte(): Int {
    val one = ByteArray(1)
    while (true) {
        val n = read(one, 0, 1)
        if (n < 0) return -1
        if (n == 1) return one[0].toInt() and 0xff
    }
}
