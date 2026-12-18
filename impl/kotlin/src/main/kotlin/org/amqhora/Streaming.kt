package org.amqhora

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
public class ReadOptions
    @JvmOverloads
    public constructor(
        public val version: Id? = null,
        public val start: Long = 0,
        public val end: Long? = null,
    ) {
        private fun parts(): List<Any?> = listOf(version, start, end)

        override fun equals(other: Any?): Boolean = this === other || other is ReadOptions && parts() == other.parts()

        override fun hashCode(): Int = parts().hashCode()

        override fun toString(): String = describe("ReadOptions", "version" to version, "start" to start, "end" to end)
    }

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
    private var buf = EMPTY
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
            if (len == 0) {
                // the same answers as with room: the error again, or the end
                failed?.let { throw ContentReadException(it) }
                return if (done || source == null) -1 else 0
            }
            if (!advance()) return -1
        }
    }

    override fun available(): Int = buf.size - pos

    /**
     * The next part of the content as one buffer: what is left of the chunk read last, or the next chunk's part within
     * the range; `null` at the end. Unlike [read], it hands over the buffer the chunk was read into instead of copying
     * it, so that a server can send it as it is; only what is left of a chunk that [read] began is a copy. The two
     * can be mixed; the checks, errors ([ContentReadException]) and the hash check at the end are the same.
     */
    public fun nextChunk(): ByteArray? {
        while (true) {
            if (pos < buf.size) {
                val part = if (pos == 0) buf else buf.copyOfRange(pos, buf.size)
                buf = EMPTY
                pos = 0
                return part
            }
            if (!advance()) return null
        }
    }

    /**
     * Takes the hash check out of a reader that reads the whole content and has not read yet: the reader then returns
     * the end without checking, and the caller feeds every byte it read to the [ContentCheck] instead, in order.
     * Hashing costs about as much as reading, so a caller can run it on another thread while it sends the content.
     * `null` for a range, for a file without content, and once the reader has read or was closed.
     */
    public fun takeCheck(): ContentCheck? {
        val src = source ?: return null
        if (seq != 0 || done || failed != null) return null
        val h = hashing ?: return null
        hashing = null
        return ContentCheck(h, src.hash, contentSize)
    }

    /** Reads the next chunk into [buf] unless the reader is done (`false`) or failed before (the same error again). */
    private fun advance(): Boolean {
        failed?.let { throw ContentReadException(it) }
        val src = source
        if (done || src == null) return false
        try {
            next(src)
        } catch (e: AmqhoraException) {
            failed = e
            throw ContentReadException(e)
        }
        return true
    }

    /** Ends reading; later reads return the end. */
    override fun close() {
        done = true
        buf = EMPTY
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
            // within the chunk, whose length is chunkSize; a whole chunk as it is, since a copy costs as much as
            // reading it
            val from = maxOf(src.start - offset, 0L).toInt()
            val to = minOf(src.stop - offset, chunkSize).toInt()
            buf = if (from == 0 && to == data.size) data else data.copyOfRange(from, to)
            pos = 0
        }
        offset = chunkEnd
        seq++
    }

    /** Reads and opens one chunk: [ContentChangedException] if the content is gone, `CORRUPT` if only the chunk is. */
    private fun chunk(src: ReaderSource, seq: Long, size: Long): ByteArray = src.container.view { s ->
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

/** The buffer of a reader with nothing in it. */
private val EMPTY = ByteArray(0)

/**
 * The hash check of a whole read, taken out of a [ContentReader] with [ContentReader.takeCheck]. Like the reader, it is
 * for one thread at a time; it may be another thread than the reader's.
 */
public class ContentCheck internal constructor(
    private val hasher: Hasher,
    private val hash: ContentHash,
    private val size: Long,
) {
    private var seen = 0L
    private var finished = false

    /**
     * Adds the next [length] bytes the reader returned, from [offset] in [data]; [IllegalStateException] after
     * [finish].
     */
    @JvmOverloads
    public fun update(data: ByteArray, offset: Int = 0, length: Int = data.size - offset) {
        check(!finished) { "the check is finished" }
        java.util.Objects.checkFromIndexSize(offset, length, data.size)
        hasher.update(data, offset, length)
        seen += length
    }

    /**
     * `CORRUPT` unless the bytes added are the whole content and match its hash, as the reader's last read would have
     * reported it. Call it once: a second call is an [IllegalStateException].
     */
    public fun finish() {
        check(!finished) { "the check is finished" }
        finished = true
        if (seen != size || hasher.finish() != hash) throw fail(Code.CORRUPT, "content $hash does not match its hash")
    }

    override fun toString(): String = "ContentCheck(size=$size, seen=$seen)"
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

/**
 * The 12-byte nonce of staged chunk [seq] of [item]: the key is new for every table, so the two numbers are a safe
 * nonce.
 */
private fun stagingNonce(item: Int, seq: Long): ByteArray = java.nio.ByteBuffer
    .allocate(12)
    .putInt(item)
    .putLong(seq)
    .array()

/**
 * A temporary table of the container's connection that holds content to be stored, chunk by chunk, for one or more
 * items: sealed with a throw-away key if [sealed], since temporary tables can reach the disk. It draws nothing from
 * the container's random source. [close] drops it. Each insert takes the container's lock for itself only, and may
 * run inside an open group of writes (`Commit.kt`), since a temporary table changes nothing in the file.
 */
internal class StagingTable(private val container: Container, sealed: Boolean) : AutoCloseable {
    private val table = "temp.amqhora_staging_${STAGING_TABLES.incrementAndGet()}"
    private val staging: ByteArray? = if (sealed) ByteArray(32).also(STAGING_RANDOM::nextBytes) else null
    private var created = false

    /** Stores [n] bytes of [buf] as chunk [seq] of [item]. */
    fun insert(item: Int, seq: Long, buf: ByteArray, n: Int) {
        val plain = buf.copyOf(n)
        val data =
            if (staging == null) {
                plain
            } else {
                chaCha20Poly1305(true, staging, stagingNonce(item, seq), ByteArray(0), plain)
                    ?: throw InternalException("a chunk could not be staged")
            }
        container.lockedJoining { s ->
            if (!created) {
                s.conn.exec(
                    "CREATE TABLE $table (item INTEGER, seq INTEGER, data BLOB NOT NULL, PRIMARY KEY (item, seq))",
                )
                created = true
            }
            s.conn.prepareStatement("INSERT INTO $table (item, seq, data) VALUES (?, ?, ?)").use { st ->
                st.setInt(1, item)
                st.setLong(2, seq)
                st.setBytes(3, data)
                st.executeUpdate()
            }
        }
    }

    /**
     * The [chunks] chunks of [item] as the source of a new version: [sum] is their hash, keyed with the data key
     * whose ID is [keyId] (`null`: plain); [failure], if any, is what reading the item threw, which the source's
     * check throws again in its place. With [rehash] (an import, whose sealing each file decides) content hashed in
     * another form than the version takes is hashed again; without it, a data key that changed is `LOCKED`.
     */
    fun source(
        item: Int,
        keyId: ByteArray?,
        sum: ContentHash?,
        chunks: Long,
        failure: Throwable?,
        rehash: Boolean = false,
    ): ContentSource = Staged(item, keyId, sum, chunks, failure, rehash)

    override fun close() {
        staging?.fill(0)
        if (created) runCatching { container.lockedJoining { it.conn.exec("DROP TABLE IF EXISTS $table") } }
    }

    /** Content staged in the table. */
    private inner class Staged(
        private val item: Int,
        /** The data key the content was hashed with, if sealed. */
        private val keyId: ByteArray?,
        private val sum: ContentHash?,
        private val chunks: Long,
        private val failure: Throwable?,
        private val rehash: Boolean,
    ) : ContentSource {
        /**
         * What reading the content threw, then, unless [rehash]: the data key must be the one the content was hashed
         * with.
         */
        override fun check(key: DataKey?) {
            failure?.let { throw it }
            if (rehash) return
            ensure(
                (staging == null) == (keyId == null) && (keyId == null || key?.id?.contentEquals(keyId) == true),
                Code.LOCKED,
            ) { "the data key changed" }
        }

        override fun hash(session: Session, key: DataKey?): ContentHash {
            val same = if (key == null) keyId == null else keyId?.contentEquals(key.id) == true
            if (same) return sum ?: throw InternalException("staged content without a hash")
            // hashed in another form than the version takes (an import's): hashed again, with the data key the checks
            // required for a sealed version
            val hashing = Hasher(key?.content)
            chunks(session, 0) { data, offset, length -> hashing.update(data, offset, length) }
            return hashing.finish()
        }

        override fun chunks(session: Session, chunkSize: Int, emit: (ByteArray, Int, Int) -> Unit) {
            // empty content made no table
            if (chunks == 0L) return
            session.conn.prepareStatement("SELECT data FROM $table WHERE item = ? AND seq = ?").use { st ->
                for (seq in 0 until chunks) {
                    st.setInt(1, item)
                    st.setLong(2, seq)
                    val stored =
                        st.executeQuery().use { rs ->
                            if (!rs.next()) throw InternalException("staged chunk $seq is missing")
                            rs.getBytes(1) ?: ByteArray(0)
                        }
                    val data =
                        if (staging == null) {
                            stored
                        } else {
                            // the table is this call's own, on this connection: not the container's damage
                            chaCha20Poly1305(false, staging, stagingNonce(item, seq), ByteArray(0), stored)
                                ?: throw InternalException("a staged chunk does not open")
                        }
                    emit(data, 0, data.size)
                }
            }
        }
    }
}

/** The data key's ID and a copy of its content MAC key, for the content of [p]; `null` if plain. */
private fun stagingKey(p: VersionPlan): Pair<ByteArray, ByteArray>? =
    p.key?.let { it.id.copyOf() to it.content.copyOf() }

/**
 * [Container.write] of a stream, and of bytes with a [VersionOptions.transaction], in two passes: the new ID and the
 * time, the checks in a read transaction (or the open group's), the staging without the lock, then the checks again,
 * the version and the transaction as one write of a group (`Commit.kt`). Until it waits for the lock to write, the
 * write is coming: other writes leave their group open for it.
 */
internal fun Container.writeStaged(file: Id, input: InputStream, options: VersionOptions): Id =
    Coming(groups).use { coming ->
        val (vid, now) = lockedJoining { s -> s.ids.nextId() to s.now() }
        // the first pass resolves the sealing; the second keeps it, as the content is staged in that form. Each pass
        // resolves a missing media type, so the version gets that of the version current when it is made
        var pinned = options
        val key =
            viewJoining { s ->
                s.checkWrite(file, vid, s.newMediaType(file, options), options).let { p ->
                    pinned = options.pinned(p.sealed)
                    stagingKey(p)
                }
            }
        staged(input, key) { source, size ->
            grouped(coming) { s ->
                s.applyWrite(s.checkWrite(file, vid, s.newMediaType(file, pinned), pinned, source), size, source, now)
                pinned.transaction?.let { callback(s, now, file, vid, it) }
            }
        }
        vid
    }

/** [Container.createFile] with a stream, or with bytes and a [VersionOptions.transaction], in two passes as [writeStaged]. */
internal fun Container.createStaged(
    parent: Id,
    name: String,
    input: InputStream,
    nodeOptions: NodeOptions,
    versionOptions: VersionOptions,
): Id = Coming(groups).use { coming ->
    var id = Id.ROOT
    var vid = Id.ROOT
    var now = 0L

    val mediaType = versionOptions.mediaType ?: OCTET_STREAM
    var pinned = versionOptions

    fun Session.check(source: ContentSource?) =
        checkCreateFileWithContent(parent, name, mediaType, nodeOptions, pinned, id, vid, source)
    lockedJoining { s ->
        id = s.ids.nextId()
        vid = s.ids.nextId()
        now = s.now()
    }
    val key =
        viewJoining { s ->
            s.check(null).second.let { p ->
                pinned = versionOptions.pinned(p.sealed)
                stagingKey(p)
            }
        }
    staged(input, key) { source, size ->
        grouped(coming) { s ->
            val (file, version) = s.check(source)
            s.applyCreate(file, now)
            s.applyWrite(version, size, source, now)
            pinned.transaction?.let { callback(s, now, id, vid, it) }
        }
    }
    id
}

/**
 * Reads [input] to its end into a new [StagingTable], sealed with a throw-away key if [key] (the data key's ID and a
 * copy of its content MAC key, which is cleared) is given, then calls [finish] with the staged content and its size;
 * the table is dropped at the end.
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
    val chunkSize = info.chunkSize
    val buf = ByteArray(chunkSize)
    try {
        StagingTable(this, sealed = key != null).use { table ->
            var chunks = 0L
            var size = 0L
            while (true) {
                val n = translate { readSource(input, buf, chunkSize) }
                if (n == 0) break
                hashing.update(buf, 0, n)
                table.insert(0, chunks, buf, n)
                chunks++
                size += n
                if (n < chunkSize) break
            }
            return finish(table.source(0, key?.first, hashing.finish(), chunks, null), size)
        }
    } finally {
        buf.fill(0)
    }
}

/**
 * Reads up to [n] bytes of [input] into [buf]. An error of this library that the source throws, as a [ContentReader]
 * of another file does in a [ContentReadException], comes out as it is, with its code; other [IOException]s become
 * [StorageException]s in [translate].
 */
private fun readSource(input: InputStream, buf: ByteArray, n: Int): Int = try {
    input.readNBytes(buf, 0, n)
} catch (e: ContentReadException) {
    throw e.error
}
