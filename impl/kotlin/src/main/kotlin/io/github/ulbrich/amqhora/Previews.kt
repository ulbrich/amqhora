package io.github.ulbrich.amqhora

// Previews (SPECIFICATION 2.9): images of a node that file managers and apps can show without opening the app. The checks,
// and their order, follow `spec/Amqhora/Previews.lean`.

/** The smallest size of a preview's longest side, in pixels. */
public const val MIN_PREVIEW_PX: Int = 16

/** The largest size of a preview's longest side, in pixels. */
public const val MAX_PREVIEW_PX: Int = 4096

/**
 * An image of a node. The root's previews stand for the container.
 *
 * @property node The node it shows.
 * @property maxPx The longest side in pixels, as the app said.
 * @property mediaType `image/png`, `image/jpeg` or `image/webp`.
 * @property createdAt Unix milliseconds, UTC.
 * @property sealed Stored encrypted, as every preview of a file with sealed content.
 */
public class Preview internal constructor(
    public val node: Id,
    public val maxPx: Int,
    public val mediaType: String,
    image: ByteArray,
    public val createdAt: Long,
    public val sealed: Boolean,
) {
    private val bytes = image.copyOf()

    /** The image; a new array on every call. */
    public val image: ByteArray get() = bytes.copyOf()

    override fun equals(other: Any?): Boolean =
        other is Preview && other.node == node && other.maxPx == maxPx && other.mediaType == mediaType &&
            other.bytes.contentEquals(bytes) && other.createdAt == createdAt && other.sealed == sealed

    override fun hashCode(): Int = node.hashCode() * 31 + maxPx

    override fun toString(): String = "Preview($node, $maxPx px, $mediaType, ${bytes.size} bytes, sealed=$sealed)"
}

/**
 * The media type of an image from its magic number: `image/png`, `image/jpeg` or `image/webp`, or `null` for
 * anything else. Images are never decoded.
 */
public fun previewMediaType(image: ByteArray): String? {
    fun startsWith(prefix: ByteArray): Boolean =
        image.size >= prefix.size && prefix.indices.all { image[it] == prefix[it] }
    return when {
        startsWith(
            byteArrayOf(0x89.toByte(), 'P'.code.toByte(), 'N'.code.toByte(), 'G'.code.toByte(), 13, 10, 26, 10),
        ) ->
            "image/png"
        startsWith(byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte())) -> "image/jpeg"
        image.size >= 12 && startsWith("RIFF".toByteArray()) &&
            image.copyOfRange(8, 12).contentEquals("WEBP".toByteArray()) -> "image/webp"
        else -> null
    }
}

/** A preview as stored: a sealed image sealed. */
internal class PreviewRow(
    val node: Id,
    val maxPx: Long,
    val mediaType: String,
    val image: ByteArray,
    val createdAt: Long,
    val sealed: Boolean,
)

/** The associated data of a sealed preview. */
internal fun previewContext(node: Id, maxPx: Long): ByteArray = sealContext(
    "previews.data",
    node.toBytes(),
    java.nio.ByteBuffer
        .allocate(4)
        .putInt(maxPx.toInt())
        .array(),
)

/** The previews a query selects (add `WHERE …` and `ORDER BY …`), as stored. */
internal fun Session.previewsWhere(filter: String, vararg params: Any?): List<PreviewRow> {
    val cols = listOf("node_id", "max_px", "media_type", "encryption IS NOT NULL", "data", "created_at")
    return rows(cols, "FROM previews $filter", *params) { r ->
        val maxPx = r.long(1)
        if (maxPx !in 0..0xffffffffL) throw fail(Code.CORRUPT, "a preview size is out of range")
        PreviewRow(r.id(0), maxPx, r.text(2), r.blob(4), r.long(5), r.bool(3))
    }
}

/** A node's previews as stored, sorted by size. */
internal fun Session.previewRows(node: Id): List<PreviewRow> = previewsWhere("WHERE node_id = ? ORDER BY max_px", node)

/** The image of a preview row: opened if sealed. */
internal fun Session.previewImage(p: PreviewRow): ByteArray =
    if (!p.sealed) p.image else open(previewContext(p.node, p.maxPx), p.image)

internal fun Session.setPreview(node: Id, image: ByteArray, maxPx: Int, now: Long) {
    existing(node)
    if (maxPx !in MIN_PREVIEW_PX..MAX_PREVIEW_PX) {
        throw fail(Code.INVALID_PREVIEW, "a preview has $MIN_PREVIEW_PX to $MAX_PREVIEW_PX pixels, not $maxPx")
    }
    val mediaType =
        previewMediaType(image) ?: throw fail(Code.INVALID_PREVIEW, "a preview is a PNG, JPEG or WebP image")
    val sealed =
        flag(
            "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash " +
                "WHERE v.node_id = ? AND b.encryption IS NOT NULL)",
            node,
        )
    if (sealed) requireKey()
    for (p in previewRows(node)) {
        if (p.maxPx == maxPx.toLong() && p.sealed == sealed && previewImage(p).contentEquals(image)) return
    }
    insertPreview(node, maxPx.toLong(), mediaType, image, sealed, now)
}

internal fun Session.useAsContainerPreview(node: Id, now: Long) {
    val n = existing(node)
    if (n.isRoot) throw fail(Code.IS_ROOT, "the root's previews are the container's already")
    val theirs = previewRows(node)
    if (theirs.any { it.sealed }) requireKey()
    val ours = previewRows(Id.ROOT)
    if (samePreviews(theirs, ours)) return
    execute("DELETE FROM previews WHERE node_id = ?", Id.ROOT)
    for (p in theirs) insertPreview(Id.ROOT, p.maxPx, p.mediaType, previewImage(p), p.sealed, now)
}

/** The previews of an existing node with their images opened, smallest first. */
internal fun Session.nodePreviews(node: Id): List<Preview> {
    existing(node)
    return previewRows(node).map { p ->
        Preview(p.node, p.maxPx.toInt(), p.mediaType, previewImage(p), p.createdAt, p.sealed)
    }
}

/** Whether two nodes' previews have the same images at the same sizes, sealed alike; both are sorted by size. */
private fun Session.samePreviews(a: List<PreviewRow>, b: List<PreviewRow>): Boolean {
    if (a.size != b.size) return false
    for ((x, y) in a.zip(b)) {
        if (x.maxPx != y.maxPx || x.sealed != y.sealed || !previewImage(x).contentEquals(previewImage(y))) return false
    }
    return true
}

internal fun Session.insertPreview(
    node: Id,
    maxPx: Long,
    mediaType: String,
    image: ByteArray,
    sealed: Boolean,
    now: Long,
) {
    val data = if (sealed) seal(previewContext(node, maxPx), image) else image
    execute(
        "INSERT OR REPLACE INTO previews (node_id, max_px, media_type, encryption, data, created_at) " +
            "VALUES (?, ?, ?, ?, ?, ?)",
        node,
        maxPx,
        mediaType,
        if (sealed) CIPHER else null,
        data,
        now,
    )
}

/**
 * The previews of nodes and of the container, reached through [Container.previews]. It holds no state of its own.
 */
public class Previews internal constructor(private val owner: Container) {
    /**
     * Stores an image of a node whose longest side is [maxPx] pixels (16 to 4,096), replacing the one of that size.
     * The image must be PNG, JPEG or WebP; otherwise, or for another size, it fails with `INVALID_PREVIEW`. The app
     * decides what gets a preview and renders it; this library never decodes images. Previews are not part of the
     * trash or of a file's versions: a node in the trash or a read-only file can get them too. A file with sealed
     * content gets sealed previews, which needs the container unlocked.
     */
    public fun set(node: Id, image: ByteArray, maxPx: Int) {
        val copy = image.copyOf()
        owner.change { s, now -> s.setPreview(node, copy, maxPx, now) }
    }

    /**
     * The preview of a node to show at [minPx] pixels: the smallest one at least that large, else the largest there
     * is; `null` if the node has none. A sealed one needs the container unlocked (`LOCKED`).
     */
    public fun get(node: Id, minPx: Int): Preview? = owner.view { s ->
        val all = s.nodePreviews(node)
        all.firstOrNull { it.maxPx >= minPx } ?: all.lastOrNull()
    }

    /** The previews of a node, smallest first. Sealed previews need the container unlocked (`LOCKED`). */
    public fun all(node: Id): List<Preview> = owner.view { it.nodePreviews(node) }

    /** Removes every preview of a node. */
    public fun remove(node: Id): Unit = owner.change { s, _ ->
        s.existing(node)
        s.execute("DELETE FROM previews WHERE node_id = ?", node)
    }

    /** [set] for the container: the root's preview. */
    public fun setContainer(image: ByteArray, maxPx: Int): Unit = set(Id.ROOT, image, maxPx)

    /** [get] for the container: the root's preview. */
    public fun container(minPx: Int): Preview? = get(Id.ROOT, minPx)

    /**
     * Makes a node's previews the container's: the root's previews become copies of them (none, if the node has
     * none). `IS_ROOT` for the root. Sealed previews stay sealed, which needs the container unlocked.
     */
    public fun useAsContainer(node: Id): Unit = owner.change { s, now -> s.useAsContainerPreview(node, now) }
}
