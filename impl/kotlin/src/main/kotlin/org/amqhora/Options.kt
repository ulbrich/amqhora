package org.amqhora

/** The Argon2id costs a reader accepts from a file (rules R10 and R13), and so the only ones a new password may get. */
internal const val MIN_ARGON2_MEMORY_KIB: Int = 8
internal const val MAX_ARGON2_MEMORY_KIB: Int = 1 shl 20
internal const val MAX_ARGON2_PASSES: Int = 16

/**
 * Options of [Container.open]; also part of [CreateOptions].
 *
 * @property clock The clock (default: [SystemClock]).
 * @property idSource The source of new IDs (default: a [UuidV7Source] with the container's clock). Creating a
 *   container takes its first ID for the container's.
 * @property random The source of random bytes: data keys, salts and nonces (default: [OsRandom]).
 * @property argon2MemoryKib The memory cost of new passwords in KiB, 8 to 1,048,576 (rule R10). Lower it only for
 *   tests; the cost is stored with each password, so any reader can unlock. Out of range: creating or opening fails
 *   with [InvalidArgumentException].
 * @property argon2Passes The passes of new passwords, 1 to 16.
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
public class OpenOptions
    @JvmOverloads
    public constructor(
        public val clock: Clock? = null,
        public val idSource: IdSource? = null,
        public val random: RandomSource? = null,
        public val argon2MemoryKib: Int = DEFAULT_ARGON2_MEMORY_KIB,
        public val argon2Passes: Int = DEFAULT_ARGON2_PASSES,
        public val fullSync: Boolean = false,
        public val readOnly: Boolean = false,
    ) {
        internal fun resolve(): Sources {
            if (argon2MemoryKib !in MIN_ARGON2_MEMORY_KIB..MAX_ARGON2_MEMORY_KIB) {
                throw InvalidArgumentException(
                    "an Argon2id memory cost of $argon2MemoryKib KiB is not between $MIN_ARGON2_MEMORY_KIB and " +
                        "$MAX_ARGON2_MEMORY_KIB",
                )
            }
            if (argon2Passes !in 1..MAX_ARGON2_PASSES) {
                throw InvalidArgumentException("$argon2Passes Argon2id passes are not between 1 and $MAX_ARGON2_PASSES")
            }
            val clock = clock ?: SystemClock
            return Sources(
                clock,
                idSource ?: UuidV7Source(clock),
                random ?: OsRandom,
                argon2MemoryKib,
                argon2Passes,
                fullSync,
            )
        }

        private fun parts(): List<Any?> =
            listOf(clock, idSource, random, argon2MemoryKib, argon2Passes, fullSync, readOnly)

        override fun equals(other: Any?): Boolean = this === other || other is OpenOptions && parts() == other.parts()

        override fun hashCode(): Int = parts().hashCode()

        override fun toString(): String = describe(
            "OpenOptions",
            "clock" to clock,
            "idSource" to idSource,
            "random" to random,
            "argon2MemoryKib" to argon2MemoryKib,
            "argon2Passes" to argon2Passes,
            "fullSync" to fullSync,
            "readOnly" to readOnly,
        )
    }

/**
 * Options of [Container.create]: those of [OpenOptions] and what is fixed when a container is made.
 *
 * @property open The clock, sources and Argon2id cost.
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
 * How [Container.createFolder] and [Container.createFile] create a node.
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
 * Optional fields of a new version.
 *
 * @property comment The new version's comment, at most 64 KiB; empty means none.
 * @property author Who wrote it, at most 1 KiB, e.g. `Jane Doe <jane@example.com>`; empty means none.
 * @property sealed Seals the new version's content, comment and author, and the file's previews (SPECIFICATION 2.11). It
 *   needs the container unlocked: `NOT_ENCRYPTED` without any key, `LOCKED`. Only for [Container.write]:
 *   [Container.revert] copies whether the old version is sealed.
 */
public class VersionOptions
    @JvmOverloads
    public constructor(
        public val comment: String = "",
        public val author: String = "",
        public val sealed: Boolean = false,
    ) {
        internal fun check() {
            val c = utf8OrNull(comment)
            val a = utf8OrNull(author)
            if (c == null || a == null || c.size > MAX_COMMENT_BYTES || a.size > MAX_CREATED_BY_BYTES) {
                throw fail(Code.INVALID_TEXT, "comment or author too long or not valid Unicode")
            }
        }

        private fun parts(): List<Any?> = listOf(comment, author, sealed)

        override fun equals(other: Any?): Boolean =
            this === other || other is VersionOptions && parts() == other.parts()

        override fun hashCode(): Int = parts().hashCode()

        override fun toString(): String = describe(
            "VersionOptions",
            "comment" to comment,
            "author" to author,
            "sealed" to sealed,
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
