package org.amqhora

import java.io.InputStream

/** The Argon2id costs a reader accepts from a file (rules R10 and R13), and so the only ones a new password may get. */
internal const val MIN_ARGON2_MEMORY_KIB: Int = 8
internal const val MAX_ARGON2_MEMORY_KIB: Int = 1 shl 20
internal const val MAX_ARGON2_PASSES: Int = 16

/**
 * Options of [Container.open]; also part of [CreateOptions]. Tests and benchmarks fix the clock, the ID source, the
 * random source and the Argon2id cost with `withSources` of `org.amqhora.testing`; apps leave them at their defaults:
 * the system clock, UUIDv7 IDs, the system's random numbers and the Argon2id cost of [DEFAULT_ARGON2_MEMORY_KIB] and
 * [DEFAULT_ARGON2_PASSES].
 *
 * @property fullSync Makes every commit reach the disk itself on macOS and iOS, not only the drive's cache (`PRAGMA
 *   fullfsync` and `checkpoint_fullfsync`): there a plain `fsync` leaves the data in the drive's cache, where a power
 *   failure loses it. A full sync takes milliseconds instead of microseconds. Other systems flush with every `fsync`
 *   already and ignore it. Default: off, as in SQLite. Connections from [Container.openAppConnection] get the same
 *   setting.
 * @property readOnly Opens the file for reading only ([Container.open]; creating fails with
 *   [InvalidArgumentException]): SQLite opens it read-only, with `PRAGMA query_only` on as well. Every operation that
 *   would change it fails with a [DatabaseException] holding SQLite's error, a streamed write before it reads its
 *   input. The file is never written, not even by housekeeping: closing leaves its journal mode as it is (rule R6).
 *   Connections from [Container.openAppConnection] are read-only too. Default: off.
 */
public class OpenOptions internal constructor(
    public val fullSync: Boolean,
    public val readOnly: Boolean,
    internal val testSources: TestSources?,
) {
    @JvmOverloads
    public constructor(fullSync: Boolean = false, readOnly: Boolean = false) : this(fullSync, readOnly, null)

    internal fun resolve(): Sources {
        val t = testSources ?: TestSources()
        if (t.argon2MemoryKib !in MIN_ARGON2_MEMORY_KIB..MAX_ARGON2_MEMORY_KIB) {
            throw InvalidArgumentException(
                "an Argon2id memory cost of ${t.argon2MemoryKib} KiB is not between $MIN_ARGON2_MEMORY_KIB and " +
                    "$MAX_ARGON2_MEMORY_KIB",
            )
        }
        if (t.argon2Passes !in 1..MAX_ARGON2_PASSES) {
            throw InvalidArgumentException("${t.argon2Passes} Argon2id passes are not between 1 and $MAX_ARGON2_PASSES")
        }
        val clock = t.clock ?: SystemClock
        return Sources(
            clock,
            t.idSource ?: UuidV7Source(clock),
            t.random ?: OsRandom,
            t.argon2MemoryKib,
            t.argon2Passes,
            fullSync,
        )
    }

    private fun parts(): List<Any?> = listOf(fullSync, readOnly, testSources)

    override fun equals(other: Any?): Boolean = this === other || other is OpenOptions && parts() == other.parts()

    override fun hashCode(): Int = parts().hashCode()

    override fun toString(): String = describe(
        "OpenOptions",
        "fullSync" to fullSync,
        "readOnly" to readOnly,
        "testSources" to testSources,
    )
}

/**
 * The clock, sources and Argon2id cost that `withSources` of `org.amqhora.testing` sets; `null` means the default.
 */
internal data class TestSources(
    val clock: Clock? = null,
    val idSource: IdSource? = null,
    val random: RandomSource? = null,
    val argon2MemoryKib: Int = DEFAULT_ARGON2_MEMORY_KIB,
    val argon2Passes: Int = DEFAULT_ARGON2_PASSES,
)

/**
 * Options of [Container.create]: those of [OpenOptions] and what is fixed when a container is made.
 *
 * @property open How the new container is opened: [OpenOptions.fullSync], and in tests the sources.
 * @property createdBy `meta.created_by`, at most 1 KiB (default: `amqhora-kotlin <version>`).
 * @property documentType `meta.document_type`: which kind of app document this is, e.g.
 *   `application/vnd.example.project`; a media type.
 * @property chunkSize `meta.chunk_size`: the size in bytes of the chunks content is stored in, 1 byte to
 *   [MAX_CHUNK_SIZE].
 */
public class CreateOptions
    @JvmOverloads
    public constructor(
        public val open: OpenOptions = OpenOptions(),
        public val createdBy: String = "amqhora-kotlin $PACKAGE_VERSION",
        public val documentType: String? = null,
        public val chunkSize: Int = DEFAULT_CHUNK_SIZE,
    ) {
        private fun parts(): List<Any?> = listOf(open, createdBy, documentType, chunkSize)

        override fun equals(other: Any?): Boolean = this === other || other is CreateOptions && parts() == other.parts()

        override fun hashCode(): Int = parts().hashCode()

        override fun toString(): String = describe(
            "CreateOptions",
            "open" to open,
            "createdBy" to createdBy,
            "documentType" to documentType,
            "chunkSize" to chunkSize,
        )
    }

/**
 * How [Container.createFolder] creates a folder.
 *
 * @property sealedName Seals the new node's name, and every later one: it needs the container unlocked
 *   (`NOT_ENCRYPTED` without any key, `LOCKED`).
 */
public class NodeOptions
    @JvmOverloads
    public constructor(public val sealedName: Boolean = false) {
        private fun parts(): List<Any?> = listOf(sealedName)

        override fun equals(other: Any?): Boolean = this === other || other is NodeOptions && parts() == other.parts()

        override fun hashCode(): Int = parts().hashCode()

        override fun toString(): String = describe("NodeOptions", "sealedName" to sealedName)
    }

/**
 * Whether a new version's content, comment and author are sealed (SPECIFICATION 2.11). Sealing is sticky: by default a
 * new version is sealed like the file's current version, so writing over sealed content needs the key instead of
 * storing the new content plain. A sealed version needs the container unlocked: `NOT_ENCRYPTED` without any key,
 * `LOCKED`.
 */
public enum class Sealing {
    /**
     * The default: sealed if the file's current version is; a file without content gets a plain version. A revert is
     * also sealed if the old version is.
     */
    LIKE_CURRENT,

    /** Always sealed, and so are the file's previews. */
    SEALED,

    /** Always plain, also over sealed content: the way to unseal a file. */
    PLAIN,

    ;

    /** Whether a version is sealed under this choice, given whether the version it is like is sealed. */
    internal fun resolve(current: Boolean): Boolean = when (this) {
        LIKE_CURRENT -> current
        SEALED -> true
        PLAIN -> false
    }
}

/**
 * The options of a new version, for [Container.write] and the first version of [Container.createFile].
 *
 * @property mediaType The new version's media type, such as `text/plain; charset=utf-8`; `null`, the default, takes
 *   the media type of the file's current version, or `application/octet-stream` for a file without content.
 * @property comment The new version's comment, at most 64 KiB; empty means none.
 * @property author Who wrote it, at most 1 KiB, e.g. `Jane Doe <jane@example.com>`; empty means none.
 * @property sealing Whether the new version, and with it the file's previews, is sealed: by default like the file's
 *   current version ([Sealing.LIKE_CURRENT]).
 * @property transaction Runs in the transaction that makes the version, after it, with a [WriteTx] for the app's own
 *   rows: they commit with the version, or neither does. An exception it throws rolls the version back and comes out
 *   of the call unchanged. A call of the [WriteTx] that fails ([WriteTx.execute], [WriteTx.setKeepCopies]) fails the
 *   whole write with the first such error, also if [transaction] catches it. It runs holding the container's lock and must not call the container:
 *   such a call fails with [InvalidArgumentException], and so does the write, also if [transaction] catches it.
 *   [WriteTx.version] is the
 *   new version's ID; an app gets values out through the closure. [Container.revert] takes no transaction.
 */
public class VersionOptions
    @JvmOverloads
    public constructor(
        public val mediaType: String? = null,
        public val comment: String = "",
        public val author: String = "",
        public val sealing: Sealing = Sealing.LIKE_CURRENT,
        public val transaction: ((WriteTx) -> Unit)? = null,
    ) {
        /** These options with the sealing fixed to what the first run of the checks resolved, as a streamed write keeps it. */
        internal fun pinned(sealed: Boolean): VersionOptions =
            VersionOptions(mediaType, comment, author, if (sealed) Sealing.SEALED else Sealing.PLAIN, transaction)

        internal fun check() {
            val c = utf8OrNull(comment)
            val a = utf8OrNull(author)
            if (c == null || a == null || c.size > MAX_COMMENT_BYTES || a.size > MAX_CREATED_BY_BYTES) {
                throw fail(Code.INVALID_TEXT, "comment or author too long or not valid Unicode")
            }
        }

        private fun parts(): List<Any?> = listOf(mediaType, comment, author, sealing, transaction)

        override fun equals(other: Any?): Boolean =
            this === other || other is VersionOptions && parts() == other.parts()

        override fun hashCode(): Int = parts().hashCode()

        override fun toString(): String = describe(
            "VersionOptions",
            "mediaType" to mediaType,
            "comment" to comment,
            "author" to author,
            "sealing" to sealing,
            "transaction" to (transaction != null),
        )
    }

/**
 * The content of a new version: bytes in memory ([Content.of] a [ByteArray]) or a stream read to its end
 * ([Content.of] an [InputStream]), which never has to fit in memory.
 */
public sealed class Content {
    /** Content held in memory. */
    public class Bytes internal constructor(public val bytes: ByteArray) : Content() {
        override fun toString(): String = "Content.Bytes(size=${bytes.size})"
    }

    /** Content read from [input] until its end, chunk by chunk; [input] is not closed. */
    public class Stream internal constructor(public val input: InputStream) : Content() {
        override fun toString(): String = "Content.Stream"
    }

    public companion object {
        /** [bytes] as content; the array is not copied and must not change until the call returns. */
        @JvmStatic
        public fun of(bytes: ByteArray): Content = Bytes(bytes)

        /** The content [input] gives until its end. */
        @JvmStatic
        public fun of(input: InputStream): Content = Stream(input)
    }
}

/**
 * How [Container.createFile] creates a file.
 *
 * @property sealedName Seals the new file's name, and every later one: it needs the container unlocked
 *   (`NOT_ENCRYPTED` without any key, `LOCKED`).
 * @property content The file's first version; `null`, the default, creates a file without content.
 * @property version The options of the first version; only with [content] ([InvalidArgumentException] without). A new
 *   file has no current version, so [Sealing.LIKE_CURRENT] writes it plain and a missing media type is
 *   `application/octet-stream`.
 */
public class FileOptions
    @JvmOverloads
    public constructor(
        public val sealedName: Boolean = false,
        public val content: Content? = null,
        public val version: VersionOptions = VersionOptions(),
    ) {
        private fun parts(): List<Any?> = listOf(sealedName, content, version)

        override fun equals(other: Any?): Boolean = this === other || other is FileOptions && parts() == other.parts()

        override fun hashCode(): Int = parts().hashCode()

        override fun toString(): String = describe(
            "FileOptions",
            "sealedName" to sealedName,
            "content" to content,
            "version" to version,
        )
    }

/** The resolved sources of a container. */
internal class Sources(
    val clock: Clock,
    val ids: IdSource,
    val random: RandomSource,
    val argon2MemoryKib: Int,
    val argon2Passes: Int,
    /** [OpenOptions.fullSync]. */
    val fullSync: Boolean,
)
