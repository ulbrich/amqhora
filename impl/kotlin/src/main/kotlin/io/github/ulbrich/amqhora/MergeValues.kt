package io.github.ulbrich.amqhora

import java.util.TreeMap
import java.util.TreeSet

// One copy as a merge sees it: its rows, with plain text where it is sealed and every other value as it is stored.

/** Which copy a row came from: this one (A) or the other (B). */
internal enum class Side { A, B }

/** One node, with what its stored row holds. */
internal data class MNode(
    val id: Id,
    var parent: Id?,
    val kind: Kind,
    /** Plain text, also where it is sealed. */
    var name: String,
    var sealed: Boolean,
    var head: Id?,
    val writable: Boolean,
    val deletable: Boolean,
    /** `null`: keep every version. */
    val keep: Long?,
    /** As stored: a count that wrapped is negative. */
    var changeCount: Long,
    var createdAt: Long,
    var updatedAt: Long,
    val changedAt: Long,
    val deletedAt: Long?,
    val storedName: SqlValue,
    val storedMac: ByteArray?,
    val role: SqlValue,
) {
    val isRoot: Boolean get() = kind == Kind.ROOT
    val isFile: Boolean get() = kind == Kind.FILE

    /** Whether [x], this node in the copy merged into, already holds what this one holds. */
    fun sameRow(x: MNode): Boolean =
        x.parent == parent && x.name == name && x.sealed == sealed && sqliteCompare(x.role, role) == 0 &&
            x.keep == keep && x.writable == writable && x.deletable == deletable && x.changeCount == changeCount &&
            x.createdAt == createdAt && x.updatedAt == updatedAt && x.changedAt == changedAt &&
            x.deletedAt == deletedAt
}

/** One version, with what its stored row holds. */
internal data class MVersion(
    val id: Id,
    val node: Id,
    var parent: Id?,
    var version: String,
    val hash: ContentHash,
    val size: Long,
    val mediaType: String,
    /** Plain text. */
    val comment: String,
    val createdBy: String,
    /** As stored: text, sealed (a BLOB) or NULL. */
    val rawComment: SqlValue,
    val rawCreatedBy: SqlValue,
    val createdAt: Long,
    var deletedAt: Long?,
    val sealed: Boolean,
) {
    fun sameRow(x: MVersion): Boolean =
        x.parent == parent && x.version == version && x.hash == hash && x.deletedAt == deletedAt &&
            sqliteCompare(x.rawComment, rawComment) == 0 && sqliteCompare(x.rawCreatedBy, rawCreatedBy) == 0

    /** The version as the public type, for its signature payload. */
    fun public(): Version = Version(
        id = id,
        file = node,
        parent = parent,
        label = version,
        hash = hash,
        size = size,
        mediaType = mediaType,
        comment = comment,
        createdBy = createdBy,
        createdAt = createdAt,
        deletedAt = deletedAt,
        sealed = sealed,
    )
}

/** A hard-deleted node ([node] is `null`) or version. */
internal data class MTombstone(val id: Id, val node: Id?, val version: String)

/** A preview, with what its stored row holds. A plain class: it holds arrays and changes. */
internal class MPreview(
    val node: Id,
    val maxPx: Long,
    val mediaType: String,
    /** Plain. */
    val image: ByteArray,
    val createdAt: Long,
    var sealed: Boolean,
    /** The copy of the stored row it came from, and what that row holds. */
    var side: Side,
    val rawData: ByteArray,
    val rawSealed: Boolean,
) {
    /** A copy that is [sealed] or not. */
    fun withSealed(sealed: Boolean): MPreview =
        MPreview(node, maxPx, mediaType, image, createdAt, sealed, side, rawData, rawSealed)
}

/**
 * A signature; [payload] is `null` if it is not UTF-8, so it matches nothing. A plain class: it holds arrays and
 * changes.
 */
internal class MSignature(
    val version: Id?,
    val payload: ByteArray?,
    val scope: String,
    val scheme: String,
    val signer: SqlValue,
    val publicKey: SqlValue,
    val rawPayload: ByteArray,
    val signature: ByteArray,
    val createdAt: Long,
    var side: Side,
)

/** A key wrapping, as stored. A plain class: its values hold arrays. */
internal class MKey(
    val id: SqlValue,
    val keyId: SqlValue,
    val kdf: SqlValue,
    val kdfParams: SqlValue,
    val wrapped: SqlValue,
    val label: SqlValue,
    val createdAt: SqlValue,
)

internal data class MBlob(val size: Long, val compression: SqlValue, val sealed: Boolean)

/** A preview's key: its node and size. */
internal data class PreviewKey(val node: Id, val maxPx: Long) : Comparable<PreviewKey> {
    override fun compareTo(other: PreviewKey): Int {
        val c = node.compareTo(other.node)
        return if (c != 0) c else maxPx.compareTo(other.maxPx)
    }
}

/** A node property's key: its node and key. */
internal data class PropertyKey(val node: Id, val key: String) : Comparable<PropertyKey> {
    override fun compareTo(other: PropertyKey): Int {
        val c = node.compareTo(other.node)
        return if (c != 0) c else compareUtf8(key, other.key)
    }
}

/** One entry of the register of extension tables. */
internal data class MExtension(val purpose: String, val owner: String?, val changedAt: Long) {
    /** Whether this entry wins over [y]: the later change, then the larger purpose, then the larger owner (none first). */
    fun laterThan(y: MExtension): Boolean {
        if (changedAt != y.changedAt) return changedAt > y.changedAt
        if (purpose != y.purpose) return compareUtf8(purpose, y.purpose) > 0
        if ((owner == null) != (y.owner == null)) return y.owner == null
        return owner != null && compareUtf8(owner, y.owner!!) > 0
    }
}

/** Everything of one copy a merge needs, plain text where it is sealed. */
internal class MergeCopy {
    val nodes = TreeMap<Id, MNode>()
    val versions = TreeMap<Id, MVersion>()
    val nodeTombstones = TreeSet<Id>()
    val versionTombstones = TreeMap<Id, MTombstone>()
    val blobs = TreeMap<ContentHash, MBlob>()
    val previews = TreeMap<PreviewKey, MPreview>()
    val signatures = TreeMap<Id, MSignature>()
    val properties = TreeMap<String, String>(::compareUtf8)
    val nodeProperties = TreeMap<PropertyKey, SqlValue>()
    val extensions = TreeMap<String, MExtension>(::compareUtf8)
    val keys = TreeMap<Id, MKey>()

    /** Marks the rows that carry their copy as coming from the other copy. */
    fun asOther(): MergeCopy {
        for (p in previews.values) p.side = Side.B
        for (g in signatures.values) g.side = Side.B
        return this
    }
}

/**
 * Orders values of any type as SQLite does: NULL, then numbers (an integer before an equal real), then text (byte
 * order, which is code point order), then BLOBs byte by byte. Integers and reals compare exactly, also beyond 2^53.
 */
internal fun sqliteCompare(a: SqlValue, b: SqlValue): Int {
    fun rank(v: SqlValue) = when (v) {
        SqlValue.Null -> 0
        is SqlValue.Integer, is SqlValue.Real -> 1
        is SqlValue.Text -> 2
        is SqlValue.Blob -> 3
    }
    return when {
        a is SqlValue.Integer && b is SqlValue.Integer -> a.value.compareTo(b.value)
        // 1 and 1.0 are equal to SQLite: the integer first
        a is SqlValue.Integer && b is SqlValue.Real -> compareIntReal(a.value, b.value).let { if (it == 0) -1 else it }
        a is SqlValue.Real && b is SqlValue.Integer ->
            (-compareIntReal(b.value, a.value)).let {
                if (it ==
                    0
                ) {
                    1
                } else {
                    it
                }
            }
        a is SqlValue.Real && b is SqlValue.Real ->
            if (a.value < b.value) {
                -1
            } else if (a.value > b.value) {
                1
            } else {
                0
            }
        a is SqlValue.Text && b is SqlValue.Text -> compareBytes(a.bytes, b.bytes)
        a is SqlValue.Blob && b is SqlValue.Blob -> compareBytes(a.bytes, b.bytes)
        else -> rank(a).compareTo(rank(b))
    }
}

/** Compares an integer with a real exactly, also beyond 2^53. */
internal fun compareIntReal(i: Long, f: Double): Int {
    val twoTo63 = 9.223372036854775808e18
    if (f.isNaN()) return 1
    if (f >= twoTo63) return -1
    if (f < -twoTo63) return 1
    val t = if (f < 0) Math.ceil(f) else Math.floor(f)
    val c = i.compareTo(t.toLong())
    if (c != 0) return c
    val frac = f - t
    return if (0.0 < frac) {
        -1
    } else if (0.0 > frac) {
        1
    } else {
        0
    }
}
