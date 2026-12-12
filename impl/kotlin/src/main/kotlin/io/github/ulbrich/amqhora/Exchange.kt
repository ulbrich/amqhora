package io.github.ulbrich.amqhora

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
 * Options of [Container.import]. Two options are equal if [sealed] is and they hold the same [mediaTypeOf] object
 * (or none): functions are compared by identity, as they cannot be compared by what they do.
 *
 * @property sealed Seals the names and content of everything the import creates; it needs the container unlocked.
 * @property mediaTypeOf Gives the media type of each imported file from its path inside the archive (`/` between the
 *   parts); without it every file is `application/octet-stream`. The result is used as it is: an empty or otherwise
 *   invalid media type fails the import with `INVALID_MEDIA_TYPE`. The import calls it for every file before it takes
 *   the container's lock and starts its transaction, so it may call the container but sees it as it was before the
 *   import.
 */
public class ImportOptions
    @JvmOverloads
    public constructor(
        public val sealed: Boolean = false,
        public val mediaTypeOf: MediaTypeOf? = null,
    ) {
        override fun equals(other: Any?): Boolean =
            this === other || other is ImportOptions && sealed == other.sealed && mediaTypeOf === other.mediaTypeOf

        override fun hashCode(): Int = 31 * sealed.hashCode() + System.identityHashCode(mediaTypeOf)

        override fun toString(): String = describe(
            "ImportOptions",
            "sealed" to sealed,
            "mediaTypeOf" to if (mediaTypeOf == null) null else "<function>",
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
