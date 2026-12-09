package io.github.ulbrich.amqhora

/** What a node is. */
public enum class Kind(
    /** The value of `nodes.type`. */
    public val text: String,
) {
    /** The root folder; exactly one per container. */
    ROOT("root"),

    /** A folder. */
    FOLDER("folder"),

    /** A file. */
    FILE("file"),
    ;

    override fun toString(): String = text

    internal companion object {
        fun parse(s: String): Kind = storedEnum(s, "node type") { it.text }
    }
}

/**
 * One entry of the tree: the root, a folder or a file. Times are Unix milliseconds, UTC.
 *
 * @property id The node's ID.
 * @property parent The folder it is in; `null` only for the root.
 * @property kind Root, folder or file.
 * @property name The name; empty for the root. `null` only for a sealed name while the container is locked.
 * @property nameSealed Whether the name is sealed (stored encrypted).
 * @property head Files only: the current version; `null` while the file has no content.
 * @property isWritable Whether the content may change; renaming and moving are always allowed.
 * @property isDeletable Whether the node may be deleted, also through a folder above it.
 * @property keepCopies Files only: previous versions kept per branch when pruning; `null` keeps every version.
 * @property changeCount Counts every change to this node, as the file stores it: a signed 64-bit integer that wraps
 *   around from [Long.MAX_VALUE] to [Long.MIN_VALUE].
 * @property createdAt When the node was created.
 * @property updatedAt The last content change (the head moved).
 * @property changedAt The last change of name, parent, flags or trash state.
 * @property deletedAt Set only if the node itself is in the trash.
 */
public data class Node(
    val id: Id,
    val parent: Id?,
    val kind: Kind,
    val name: String?,
    val nameSealed: Boolean,
    val head: Id?,
    val isWritable: Boolean,
    val isDeletable: Boolean,
    val keepCopies: Long?,
    val changeCount: Long,
    val createdAt: Long,
    val updatedAt: Long,
    val changedAt: Long,
    val deletedAt: Long?,
) {
    /** Whether this is the root folder. */
    val isRoot: Boolean get() = kind == Kind.ROOT

    /** Whether this is a folder other than the root. */
    val isFolder: Boolean get() = kind == Kind.FOLDER

    /** Whether this is a file. */
    val isFile: Boolean get() = kind == Kind.FILE

    /** Whether the node itself is soft-deleted; see [Container.isInTrash] for nodes inside a soft-deleted folder. */
    val isDeleted: Boolean get() = deletedAt != null

    /** The name, or `""` for a sealed name while the container is locked. */
    val nameOrEmpty: String get() = name ?: ""
}

/**
 * One version of a file. Once written, only `deletedAt` (and, when pruning, `parent`) can change. Times are Unix
 * milliseconds, UTC.
 *
 * @property id The version's ID.
 * @property file The file it belongs to.
 * @property parent The version this one was written on top of; `null` for the first.
 * @property label Generated, like RCS: `1`, `2`, `2.1.1`, …
 * @property hash SHA-256 of the content; HMAC-SHA-256 if sealed.
 * @property size Size of the content in bytes.
 * @property mediaType E.g. `text/plain; charset=utf-8`.
 * @property comment The comment; `null` if none, or if sealed while locked.
 * @property createdBy Who wrote it; `null` if none, or if sealed while locked.
 * @property createdAt When it was written.
 * @property deletedAt Set only if the version is in the trash.
 * @property sealed Content, comment and author are encrypted; [hash] is then an HMAC.
 */
public data class Version(
    val id: Id,
    val file: Id,
    val parent: Id?,
    val label: String,
    val hash: ContentHash,
    val size: Long,
    val mediaType: String,
    val comment: String?,
    val createdBy: String?,
    val createdAt: Long,
    val deletedAt: Long?,
    val sealed: Boolean,
) {
    /** Whether the version is in the trash. */
    val isDeleted: Boolean get() = deletedAt != null
}
