package org.amqhora

import java.nio.file.FileAlreadyExistsException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import java.nio.file.attribute.BasicFileAttributes
import java.security.SecureRandom

// Exchange with the rest of the world (SPECIFICATION 2.13): a clean copy to share, and export and import as a folder, a ZIP
// file or an SQLite Archive.

/** A format of [Container.export] and [Container.import]. */
public enum class Archive(
    /** `folder`, `zip` or `sqlar`. */
    public val text: String,
) {
    /** A folder of the file system. */
    FOLDER("folder"),

    /**
     * A ZIP file: stored or deflated entries, UTF-8 names, without ZIP64. Export sets the UTF-8 flag for every name
     * that is not plain ASCII. On import a name without the flag is UTF-8 if it is valid, else Latin-1; a name with
     * the flag that is not valid UTF-8 is damage.
     */
    ZIP("zip"),

    /** An SQLite Archive (`sqlar`), as `sqlite3 -A` reads and writes it. */
    SQLAR("sqlar"),
    ;

    override fun toString(): String = text
}

/**
 * Gives the media type of a file an import creates; see [ImportOptions.mediaTypeOf]. From Java, a lambda
 * `path -> "text/plain"`.
 */
public fun interface MediaTypeOf {
    /**
     * The media type of the file at [path] inside the archive, with `/` between the parts. Never `null`: a Java
     * implementation that returns it fails the import with [IllegalArgumentException] before anything is read.
     */
    public fun mediaTypeOf(path: String): String
}

/**
 * Options of [Container.import]. Two options are equal if their values are and they hold the same [mediaTypeOf]
 * object (or none): functions are compared by identity, as they cannot be compared by what they do.
 *
 * @property sealed Seals the names of the folders and files the import creates, and the content, comment and author of
 *   every version it writes, whatever [sealing] says; it needs the container unlocked.
 * @property mediaTypeOf Gives the media type of each imported file from its path inside the archive (`/` between the
 *   parts), for a new file and for one it updates alike; without it every file is `application/octet-stream`. The
 *   result is used as it is: an empty or otherwise invalid media type fails the import with `INVALID_MEDIA_TYPE`. The
 *   import calls it for every file before it takes the container's lock and starts its transaction, so it may call
 *   the container but sees it as it was before the import.
 * @property updateExisting A file entry whose name a file in its folder holds (one that is not soft-deleted) gives
 *   that file a new version, as [Container.write] with this import's sealing, comment, author and media type would,
 *   with its checks (`NOT_WRITABLE`, `LOCKED` for sealed content without the key, …), instead of failing with
 *   `NAME_TAKEN`. A file entry where a folder is and a folder entry where a file is still fail with `NAME_TAKEN`; a
 *   file in the trash is not updated, so the entry makes a new file. The updated file keeps its name as it is stored,
 *   sealed or plain. Off by default.
 * @property sealing How the content, comment and author of every version the import writes are sealed, unless
 *   [sealed] seals them: [Sealing.LIKE_CURRENT] by default, which is plain for a new file and like the current version
 *   for one it updates. [Sealing.SEALED] seals the content and leaves the names plain; [Sealing.PLAIN] writes plain
 *   content also over sealed content, without the key.
 * @property comment The comment of every version the import writes, at most 64 KiB (`INVALID_TEXT` at the first file
 *   otherwise); empty means none.
 * @property author Who wrote every version the import writes, at most 1 KiB (`INVALID_TEXT` at the first file
 *   otherwise); empty means none.
 */
public class ImportOptions
    @JvmOverloads
    public constructor(
        public val sealed: Boolean = false,
        public val mediaTypeOf: MediaTypeOf? = null,
        public val updateExisting: Boolean = false,
        public val sealing: Sealing = Sealing.LIKE_CURRENT,
        public val comment: String = "",
        public val author: String = "",
    ) {
        /** How the content of the versions is sealed: [sealed] seals it. */
        internal val contentSealing: Sealing get() = if (sealed) Sealing.SEALED else sealing

        private fun parts(): List<Any?> = listOf(sealed, updateExisting, sealing, comment, author)

        override fun equals(other: Any?): Boolean = this === other ||
            other is ImportOptions && parts() == other.parts() && mediaTypeOf === other.mediaTypeOf

        override fun hashCode(): Int = 31 * parts().hashCode() + System.identityHashCode(mediaTypeOf)

        override fun toString(): String = describe(
            "ImportOptions",
            "sealed" to sealed,
            "mediaTypeOf" to if (mediaTypeOf == null) null else "<function>",
            "updateExisting" to updateExisting,
            "sealing" to sealing,
            "comment" to comment,
            "author" to author,
        )
    }

/**
 * Options of [Maintenance.cleanCopy].
 *
 * @property history Keeps every version that is not in the trash, not only the current one of each file.
 */
public class CleanCopyOptions
    @JvmOverloads
    public constructor(public val history: Boolean = false) {
        private fun parts(): List<Any?> = listOf(history)

        override fun equals(other: Any?): Boolean =
            this === other || other is CleanCopyOptions && parts() == other.parts()

        override fun hashCode(): Int = parts().hashCode()

        override fun toString(): String = describe("CleanCopyOptions", "history" to history)
    }

/** The Unix modes `sqlite3 -A` writes for directories and files. */
internal const val SQLAR_DIRECTORY = 0x41ed // 0o40755
internal const val SQLAR_FILE = 0x81a4 // 0o100644

/** The range of times the Dart implementation can hold: ±8.64e15 ms. */
internal const val MAX_SQLAR_SECONDS = 8_640_000_000_000L

/** The default media type of imported files. */
internal const val OCTET_STREAM = "application/octet-stream"

private val TEMP_RANDOM = SecureRandom()

/** 16 random hex digits for a temporary name; never the container's random source. */
internal fun randomSuffix(): String = toHex(ByteArray(8).also(TEMP_RANDOM::nextBytes))

/** A [FileAlreadyExistsException] if anything is at [path], also a dangling link. */
internal fun mustNotExist(path: Path) {
    try {
        Files.readAttributes(path, BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS)
    } catch (_: NoSuchFileException) {
        return
    }
    throw FileAlreadyExistsException(path.toString(), null, "it exists")
}
