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
public class Node internal constructor(
    public val id: Id,
    public val parent: Id?,
    public val kind: Kind,
    public val name: String?,
    public val nameSealed: Boolean,
    public val head: Id?,
    public val isWritable: Boolean,
    public val isDeletable: Boolean,
    public val keepCopies: Long?,
    public val changeCount: Long,
    public val createdAt: Long,
    public val updatedAt: Long,
    public val changedAt: Long,
    public val deletedAt: Long?,
) {
    /** Whether this is the root folder. */
    public val isRoot: Boolean get() = kind == Kind.ROOT

    /** Whether this is a folder other than the root. */
    public val isFolder: Boolean get() = kind == Kind.FOLDER

    /** Whether this is a file. */
    public val isFile: Boolean get() = kind == Kind.FILE

    /** Whether the node itself is soft-deleted; see [Trash.contains] for nodes inside a soft-deleted folder. */
    public val isDeleted: Boolean get() = deletedAt != null

    /** The name, or `""` for a sealed name while the container is locked. */
    public val nameOrEmpty: String get() = name ?: ""

    private fun parts(): List<Any?> = listOf(
        id,
        parent,
        kind,
        name,
        nameSealed,
        head,
        isWritable,
        isDeletable,
        keepCopies,
        changeCount,
        createdAt,
        updatedAt,
        changedAt,
        deletedAt,
    )

    override fun equals(other: Any?): Boolean = this === other || other is Node && parts() == other.parts()

    override fun hashCode(): Int = parts().hashCode()

    /** Like a data class, but a sealed name shows as `<sealed>`: logs must not hold what sealing hides. */
    override fun toString(): String = describe(
        "Node",
        "id" to id,
        "parent" to parent,
        "kind" to kind,
        "name" to if (nameSealed) SEALED else name,
        "nameSealed" to nameSealed,
        "head" to head,
        "isWritable" to isWritable,
        "isDeletable" to isDeletable,
        "keepCopies" to keepCopies,
        "changeCount" to changeCount,
        "createdAt" to createdAt,
        "updatedAt" to updatedAt,
        "changedAt" to changedAt,
        "deletedAt" to deletedAt,
    )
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
public class Version internal constructor(
    public val id: Id,
    public val file: Id,
    public val parent: Id?,
    public val label: String,
    public val hash: ContentHash,
    public val size: Long,
    public val mediaType: String,
    public val comment: String?,
    public val createdBy: String?,
    public val createdAt: Long,
    public val deletedAt: Long?,
    public val sealed: Boolean,
) {
    /** Whether the version is in the trash. */
    public val isDeleted: Boolean get() = deletedAt != null

    private fun parts(): List<Any?> =
        listOf(id, file, parent, label, hash, size, mediaType, comment, createdBy, createdAt, deletedAt, sealed)

    override fun equals(other: Any?): Boolean = this === other || other is Version && parts() == other.parts()

    override fun hashCode(): Int = parts().hashCode()

    /** Like a data class, but a sealed comment and author show as `<sealed>`. */
    override fun toString(): String = describe(
        "Version",
        "id" to id,
        "file" to file,
        "parent" to parent,
        "label" to label,
        "hash" to hash,
        "size" to size,
        "mediaType" to mediaType,
        "comment" to if (sealed && comment != null) SEALED else comment,
        "createdBy" to if (sealed && createdBy != null) SEALED else createdBy,
        "createdAt" to createdAt,
        "deletedAt" to deletedAt,
        "sealed" to sealed,
    )
}

/** What [Node.toString] and [Version.toString] show in place of sealed text. */
private const val SEALED = "<sealed>"

/** `Name(a=1, b=2)`, as a data class writes itself. */
internal fun describe(name: String, vararg fields: Pair<String, Any?>): String =
    fields.joinToString(", ", "$name(", ")") { (k, v) -> "$k=$v" }
