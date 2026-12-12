package io.github.ulbrich.amqhora

import java.io.IOException
import java.sql.SQLException

/**
 * Why an operation failed, as the format defines it (SPECIFICATION 3.2). The [name] of each constant is the code every
 * implementation uses, e.g. `NAME_TAKEN`.
 */
public enum class Code {
    /** No node, version, signature or key has this ID, or the version belongs to another file. */
    NOT_FOUND,

    /** A node, version, signature or key already has this ID. */
    ID_TAKEN,

    /** The ID belonged to something purged; it can never be used again. */
    HARD_DELETED,

    /** The name breaks the rules of SPECIFICATION 2.2. */
    INVALID_NAME,

    /** The parent, move target or copy target is a file. */
    NOT_A_FOLDER,

    /** Not allowed on the root. */
    IS_ROOT,

    /** Another node in the folder has the name. */
    NAME_TAKEN,

    /** The move would put a folder inside itself. */
    CYCLE,

    /** The parent, target, file or version is in the trash. */
    IN_TRASH,

    /** The node or version to restore is not soft-deleted itself. */
    NOT_IN_TRASH,

    /** The node or something inside it is protected. */
    NOT_DELETABLE,

    /** The operation needs a file. */
    NOT_A_FILE,

    /** A node would be more than 255 levels below the root. */
    NESTED_TOO_DEEP,

    /** The file is read-only. */
    NOT_WRITABLE,

    /** The current version cannot go to the trash. */
    IS_HEAD,

    /** A preview size or image the format does not accept. */
    INVALID_PREVIEW,

    /** Not a media type such as `text/plain; charset=utf-8`. */
    INVALID_MEDIA_TYPE,

    /** A comment, author, signer or key label too long, or not valid Unicode. */
    INVALID_TEXT,

    /** The new version string would exceed 255 bytes. */
    VERSION_TOO_LONG,

    /** A property key outside 1 to 255 bytes, a value over 64 KiB, or either not valid Unicode. */
    INVALID_PROPERTY,

    /** Not an Amqhora container, or its schema was changed. */
    NOT_A_CONTAINER,

    /** Sealing, or unlocking, needs a password or key first. */
    NOT_ENCRYPTED,

    /** The data key is needed: unlock first. */
    LOCKED,

    /** The password or key unlocks nothing, or the copy to merge has another data key. */
    WRONG_KEY,

    /** The last password or key cannot be removed. */
    LAST_KEY,

    /** A password outside 1 to 1,024 bytes, or a key that is not 32 bytes. */
    INVALID_KEY,

    /** The copy to merge belongs to another container. */
    OTHER_CONTAINER,

    /** A signed version cannot be sealed, or sealed again. */
    SIGNED,

    /** The file or its content is damaged. */
    CORRUPT,

    /** Needs a newer version of this library. */
    UNSUPPORTED_VERSION,

    /** Not a name for an extension table: `x_` or `cache_`, then `[a-z0-9_]`, at most 255 bytes. */
    INVALID_TABLE,

    /** A search query that is empty, too long or refused by FTS5, or a limit outside 1 to 1,000. */
    INVALID_QUERY,
}

/**
 * A failed operation. The container is unchanged.
 *
 * [FormatException] is a broken rule of the format; its [code] is one of the codes of SPECIFICATION 3.2, the same in every
 * implementation. Every other subclass is a failure the format does not cover, and its [code] is `null`.
 *
 * It is unchecked, so that Java callers can catch [FormatException] and the others without `throws` clauses.
 */
public sealed class AmqhoraException(message: String, cause: Throwable? = null) : RuntimeException(message, cause) {
    /** The code of a broken rule of the format, e.g. `"NAME_TAKEN"`; `null` for other failures. */
    public open val code: String? get() = null

    /** Whether this is a broken rule of the format with this code. */
    public fun hasCode(code: Code): Boolean = this.code == code.name
}

/** A broken rule of the format. Its message never contains a name, which may be sealed. */
public class FormatException(
    /** The code as an enum constant. */
    public val formatCode: Code,
    message: String,
) : AmqhoraException("amqhora: ${formatCode.name}" + if (message.isEmpty()) "" else ": $message") {
    override val code: String get() = formatCode.name
}

/** An error of SQLite that is not about the format: a busy or full database, for example. */
public class DatabaseException(cause: SQLException) : AmqhoraException("amqhora: sqlite: ${cause.message}", cause) {
    /** SQLite's result code, e.g. 5 for `SQLITE_BUSY`; extended codes are kept. */
    public val sqliteCode: Int get() = (cause as SQLException).errorCode
}

/** An error of the file system. */
public class StorageException(cause: IOException) :
    AmqhoraException("amqhora: ${cause.message ?: cause.javaClass.simpleName}", cause)

/** A wrong argument or option that the format does not cover, such as a chunk size of 0. */
public class InvalidArgumentException(message: String) : AmqhoraException("amqhora: $message")

/**
 * A bug of this library or an environment it does not support: an invariant that should always hold did not.
 */
public class InternalException internal constructor(message: String, cause: Throwable? = null) :
    AmqhoraException("amqhora: internal error: $message", cause)

/**
 * The content a reader reads went while it read: sealing, a new data key or collecting garbage after a change replaced or
 * removed it. The container is fine; open a new reader to read what is there now.
 */
public class ContentChangedException : AmqhoraException("amqhora: the content changed while it was read")

/**
 * The container is closed: any operation on it after [Container.close], also one that was running and needs the lock
 * again after a pass without it (a streamed write, an unlock, signing). A [ContentReader] is an [java.io.InputStream],
 * whose errors are [ContentReadException]s with this inside.
 */
public class ContainerClosedException : AmqhoraException("amqhora: the container is closed")

/**
 * The thread was interrupted during a long operation, which stopped at its next safe point without changing
 * anything: around each run of Argon2id, that is between the passwords [Encryption.unlock] tries, and before and after
 * the derivation of [Encryption.addPassword] and [Encryption.rekeyWithPassword] (and their variants with a key). The
 * thread's interrupt status stays set.
 */
public class InterruptedOperationException : AmqhoraException("amqhora: interrupted")

/** The container changed while a signer signed, so that what it signed is out of date: sign again. */
public class ChangedWhileSigningException :
    AmqhoraException("amqhora: the container changed while signing; sign again")

/**
 * An archive to import is damaged or not supported: an entry that inflates to more or less than it declares, a ZIP
 * file this library cannot read, an SQLite Archive whose `sqlar` is not a table or holds values of the wrong type.
 */
public class DamagedArchiveException(message: String) :
    AmqhoraException("amqhora: damaged or unsupported archive: $message")

/**
 * A name cannot be exported to a folder: it is not a portable file name, or two names in one folder differ only in
 * case.
 */
public class UnportableNameException(message: String) : AmqhoraException("amqhora: not a portable file name: $message")

/**
 * An export to a ZIP file would need ZIP64, which this library does not write: 65,535 entries or more, an entry of
 * 4 GiB or more, or a file that grows beyond 4 GiB, or a name longer than 65,535 bytes.
 */
public class TooLargeForZipException(message: String) :
    AmqhoraException("amqhora: the export is too large for a ZIP file without ZIP64: $message")

/** An exception of the caller's code (a signer), carried past [translate] to be thrown unchanged. */
internal class CallerException(override val cause: Exception) : RuntimeException(null, cause, false, false)

/** Runs the caller's [body]; an exception it throws becomes a [CallerException], which [passCallerErrors] unwraps. */
internal inline fun <T> callerCode(body: () -> T): T = try {
    body()
} catch (e: Exception) {
    throw CallerException(e)
}

/** Runs [body]; an exception of the caller's code in it is thrown as it was, not translated. */
internal inline fun <T> passCallerErrors(body: () -> T): T = try {
    body()
} catch (e: CallerException) {
    throw e.cause
}

/** A broken rule of the format. */
internal fun fail(code: Code, message: String): FormatException = FormatException(code, message)

/**
 * One check of an operation: [code] unless [ok]. The code stands at the call site, so that a check function reads as
 * its line of the table in SPECIFICATION 3.3.
 */
internal inline fun ensure(ok: Boolean, code: Code, message: () -> String) {
    if (!ok) throw fail(code, message())
}

/** One lookup of an operation: [value], or [code] if it is `null`. */
internal inline fun <T : Any> need(value: T?, code: Code, message: () -> String): T =
    value ?: throw fail(code, message())

/** Runs [body]; if it throws, runs [cleanup], whose own errors are ignored, and throws again. */
internal inline fun <T> cleanUpOnFailure(cleanup: () -> Unit, body: () -> T): T = try {
    body()
} catch (e: Throwable) {
    runCatching { cleanup() }
    throw e
}

/** The constant of an enum whose stored text is [s]; `CORRUPT` for text no constant has, which only damage stores. */
internal inline fun <reified E : Enum<E>> storedEnum(s: String, what: String, text: (E) -> String): E =
    enumValues<E>().firstOrNull { text(it) == s } ?: throw fail(Code.CORRUPT, "unknown $what")
