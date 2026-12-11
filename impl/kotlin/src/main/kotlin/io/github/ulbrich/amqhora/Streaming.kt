package io.github.ulbrich.amqhora

import java.io.IOException
import java.io.InputStream
import java.security.SecureRandom
import java.util.concurrent.atomic.AtomicLong

// Reading and writing content chunk by chunk, so that a large file never has to fit in memory.

/**
 * Which version, and which part of it, [Container.openReader] reads.
 *
 * @property version The version to read; `null` for the file's current one.
 * @property start The first byte to read.
 * @property end Where to stop, not including it; `null` for the end of the content.
 */
public data class ReadOptions(val version: Id? = null, val start: Long = 0, val end: Long? = null)

/**
 * The failure of a read of a [ContentReader]: an [IOException], as [InputStream] has them, whose [error] (also its
 * [cause]) is the [AmqhoraException], e.g. a [FormatException] with `CORRUPT` or a [ContentChangedException].
 */
public class ContentReadException(
    /** What went wrong. */
    public val error: AmqhoraException,
) : IOException(error.message, error)

/** What a [ContentReader] of a version with content reads: its chunks, and the part of them to return. */
internal class ReaderSource(
    val container: Container,
    val hash: ContentHash,
    val sealed: Boolean,
    /** The sizes of the chunks, in order. */
    val sizes: LongArray,
    /** The first byte to return. */
    val start: Long,
    /** Where to stop, not including it. */
    val stop: Long,
    /** `null` unless the whole content is read. */
    val hashing: Hasher?,
)

/**
 * Reads content chunk by chunk; see [Container.openReader]. It holds the container's lock only while it reads a
 * chunk, so other operations can run between its reads. Once a read fails, every later read fails with the same
 * error. Like any [InputStream], it is for one thread at a time.
 */
public class ContentReader internal constructor(
    /** What to read; `null` for a file without content, which reads as empty. */
    private val source: ReaderSource?,
    /** The size of the whole content in bytes, as the version records it. */
    public val contentSize: Long,
) : InputStream() {
    /** The next chunk. */
    private var seq = 0

    /** Where the next chunk starts. */
    private var offset = 0L
    private var buf = ByteArray(0)
    private var pos = 0
    private var done = source == null
    private var failed: AmqhoraException? = null
    private var hashing: Hasher? = source?.hashing

    override fun read(): Int = readOneByte()

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        java.util.Objects.checkFromIndexSize(off, len, b.size)
        while (true) {
            if (pos < buf.size) {
                val n = minOf(len, buf.size - pos)
                buf.copyInto(b, off, pos, pos + n)
                pos += n
                return n
            }
            failed?.let { throw ContentReadException(it) }
            val src = source
            if (done || src == null) return -1
            if (len == 0) return 0
            try {
                next(src)
            } catch (e: AmqhoraException) {
                failed = e
                throw ContentReadException(e)
            }
        }
    }

    override fun available(): Int = buf.size - pos

    /** Ends reading; later reads return the end. */
    override fun close() {
        done = true
        buf = ByteArray(0)
        pos = 0
        hashing = null
    }

    /** Fills [buf] with the next part of the range, if any, or ends. */
    private fun next(src: ReaderSource) {
        if (seq >= src.sizes.size || (hashing == null && offset >= src.stop)) return finish(src)
        val chunkSize = src.sizes[seq]
        val chunkEnd = if (offset > Long.MAX_VALUE - chunkSize) Long.MAX_VALUE else offset + chunkSize
        if (chunkEnd > src.start && offset < src.stop) {
            val data = chunk(src, seq.toLong(), chunkSize)
            hashing?.update(data)
            // within the chunk, whose length is chunkSize
            val from = maxOf(src.start - offset, 0L).toInt()
            val to = minOf(src.stop - offset, chunkSize).toInt()
            buf = data.copyOfRange(from, to)
            pos = 0
        }
        offset = chunkEnd
        seq++
    }

    /** Reads and opens one chunk: [ContentChangedException] if the content is gone, `CORRUPT` if only the chunk is. */
    private fun chunk(src: ReaderSource, seq: Long, size: Long): ByteArray = src.container.locked { s ->
        val stored =
            s.chunkData(src.hash, seq) ?: run {
                if (!s.flag("SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", src.hash)) {
                    throw ContentChangedException()
                }
                throw fail(Code.CORRUPT, "chunk $seq of ${src.hash} is missing")
            }
        val data = openChunk(if (src.sealed) s.key() else null, src.hash, seq, stored)
        if (data.size.toLong() != size) throw fail(Code.CORRUPT, "chunk $seq of ${src.hash} is damaged")
        data
    }

    /** Checks the hash after a whole read. */
    private fun finish(src: ReaderSource) {
        val h = hashing
        hashing = null
        if (h != null && (offset != contentSize || h.finish() != src.hash)) {
            throw fail(Code.CORRUPT, "content ${src.hash} does not match its hash")
        }
        done = true
    }
}

/** What [Container.openReader] reads, found in one view of the container. */
internal fun Container.newContentReader(file: Id, options: ReadOptions): ContentReader {
    class Found(val hash: ContentHash, val size: Long, val sealed: Boolean, val hashing: Hasher, val sizes: LongArray)
    val found =
        view { s ->
            val n = s.file(file)
            val id = options.version ?: n.head ?: return@view null
            val v = s.versionOf(n, id)
            val sealed = s.blobOf(v)
            val hashing = Hasher(if (sealed) s.key().content else null)
            val sizes =
                s.rows(listOf("size"), "FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", v.hash) {
                    nonNegative(it.long(0), "a chunk size")
                }
            Found(v.hash, v.size, sealed, hashing, sizes.toLongArray())
        }
    if (found == null) {
        if (options.start != 0L) {
            throw InvalidArgumentException("start ${options.start} is not 0 for a file without content")
        }
        if (options.end != null && options.end != 0L) {
            throw InvalidArgumentException("end ${options.end} is not 0 for a file without content")
        }
        return ContentReader(source = null, contentSize = 0)
    }
    val start = options.start
    val stop = options.end ?: found.size
    if (start < 0 || start > found.size) {
        throw InvalidArgumentException("start $start is not between 0 and ${found.size}")
    }
    if (stop < start || stop > found.size) {
        throw InvalidArgumentException("end $stop is not between $start and ${found.size}")
    }
    val source =
        ReaderSource(
            container = this,
            hash = found.hash,
            sealed = found.sealed,
            sizes = found.sizes,
            start = start,
            stop = stop,
            // the hash is checked only when the whole content is read
            hashing = if (start == 0L && stop == found.size) found.hashing else null,
        )
    return ContentReader(source = source, contentSize = found.size)
}

/** Counts the staging tables of this process, for unique names. */
private val STAGING_TABLES = AtomicLong()

/** The staging cipher's random keys; never the container's random source. */
private val STAGING_RANDOM = SecureRandom()

/** The 12-byte nonce of staged chunk [seq]: the key is new for every call, so a counter is a safe nonce. */
private fun stagingNonce(seq: Long): ByteArray = java.nio.ByteBuffer
    .allocate(12)
    .putInt(0)
    .putLong(seq)
    .array()

/** Content staged in a temporary table of the container's connection, as the source of a new version. */
private class Staged(
    private val table: String,
    /** The throw-away key the chunks are staged with; `null` for plain content. */
    private val staging: ByteArray?,
    /** The data key the content was hashed with, if sealed. */
    private val keyId: ByteArray?,
    private val sum: ContentHash,
    private val chunks: Long,
) : ContentSource {
    override fun hash(session: Session, sealed: Boolean): ContentHash {
        if (keyId != null && !session.key().id.contentEquals(keyId)) {
            throw fail(Code.LOCKED, "the data key changed")
        }
        return sum
    }

    override fun chunks(session: Session, chunkSize: Int, emit: (ByteArray, Int, Int) -> Unit) {
        session.conn.prepareStatement("SELECT data FROM $table WHERE seq = ?").use { st ->
            for (seq in 0 until chunks) {
                st.setLong(1, seq)
                val stored =
                    st.executeQuery().use { rs ->
                        if (!rs.next()) throw InternalException("staged chunk $seq is missing")
                        rs.getBytes(1) ?: ByteArray(0)
                    }
                val data =
                    if (staging == null) {
                        stored
                    } else {
                        chaCha20Poly1305(false, staging, stagingNonce(seq), ByteArray(0), stored)
                            ?: throw fail(Code.CORRUPT, "a staged chunk does not open")
                    }
                emit(data, 0, data.size)
            }
        }
    }
}

/** The data key's ID and a copy of its content MAC key, for content written with [options]; `null` if plain. */
private fun Session.stagingKey(options: VersionOptions): Pair<ByteArray, ByteArray>? =
    if (!options.sealed) null else key().let { it.id.copyOf() to it.content.copyOf() }

/** [Container.writeFrom]: the checks, the staging, then the version. */
internal fun Container.writeStaged(file: Id, input: InputStream, mediaType: String, options: VersionOptions): Id {
    val key =
        view { s ->
            s.checkWrite(file, mediaType, options)
            s.stagingKey(options)
        }
    return staged(input, key) { source, size ->
        insertNew { s, vid, now -> s.writeBody(file, size, mediaType, options, source, vid, now) }
    }
}

/** [Container.createFileFrom]: the IDs and the time, the checks in a dry run, the staging, then the file. */
internal fun Container.createStaged(
    parent: Id,
    name: String,
    input: InputStream,
    mediaType: String,
    nodeOptions: NodeOptions,
    versionOptions: VersionOptions,
): Id {
    var id = Id.ROOT
    var vid = Id.ROOT
    var now = 0L

    /** The checks of createFileWithContent up to the version's. */
    fun Session.create() {
        checkNewId(id)
        createBody(Kind.FILE, parent, name, nodeOptions.sealedName, id, now)
        checkNewId(vid)
    }
    val key =
        locked { s ->
            id = s.ids.nextId()
            vid = s.ids.nextId()
            now = s.now()
            s.dryRun {
                s.create()
                s.checkWrite(id, mediaType, versionOptions)
                s.stagingKey(versionOptions)
            }
        }
    return staged(input, key) { source, size ->
        locked { s ->
            s.write {
                s.create()
                s.writeBody(id, size, mediaType, versionOptions, source, vid, now)
            }
        }
        id
    }
}

/**
 * Reads [input] to its end into a new temporary table, sealed with a throw-away key if [key] (the data key's ID and a
 * copy of its content MAC key, which is cleared) is given, then calls [finish] with the staged content and its size;
 * the table is dropped at the end. It draws nothing from the container's random source.
 */
private fun <T> Container.staged(
    input: InputStream,
    key: Pair<ByteArray, ByteArray>?,
    finish: (ContentSource, Long) -> T,
): T {
    val hashing =
        try {
            Hasher(key?.second)
        } finally {
            key?.second?.fill(0)
        }
    val staging = key?.let { ByteArray(32).also(STAGING_RANDOM::nextBytes) }
    val table = "temp.amqhora_staging_${STAGING_TABLES.incrementAndGet()}"
    val chunkSize = info.chunkSize
    val buf = ByteArray(chunkSize)
    try {
        locked { it.conn.exec("CREATE TABLE $table (seq INTEGER PRIMARY KEY, data BLOB NOT NULL)") }
        var chunks = 0L
        var size = 0L
        while (true) {
            val n = translate { input.readNBytes(buf, 0, chunkSize) }
            if (n == 0) break
            hashing.update(buf, 0, n)
            val plain = buf.copyOf(n)
            val data =
                if (staging == null) {
                    plain
                } else {
                    chaCha20Poly1305(true, staging, stagingNonce(chunks), ByteArray(0), plain)
                        ?: throw InternalException("a chunk could not be staged")
                }
            locked { s ->
                s.conn.prepareStatement("INSERT INTO $table (seq, data) VALUES (?, ?)").use { st ->
                    st.setLong(1, chunks)
                    st.setBytes(2, data)
                    st.executeUpdate()
                }
            }
            chunks++
            size += n
            if (n < chunkSize) break
        }
        return finish(Staged(table, staging, key?.first, hashing.finish(), chunks), size)
    } finally {
        staging?.fill(0)
        buf.fill(0)
        runCatching { locked { it.conn.exec("DROP TABLE IF EXISTS $table") } }
    }
}
