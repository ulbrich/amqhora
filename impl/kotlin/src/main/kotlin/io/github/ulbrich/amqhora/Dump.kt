package io.github.ulbrich.amqhora

import java.security.MessageDigest

/**
 * A container's state in the canonical form of the conformance tests (I4, `conformance/README.md`); [toJson] gives
 * exactly that form. IDs are 32 hex digits, times Unix milliseconds. Meant for tests and tools.
 *
 * @property nodes Sorted by ID.
 * @property versions Sorted by ID.
 * @property blobs Sorted by hash.
 * @property tombstones Sorted by ID.
 * @property properties Sorted by key (bytes).
 * @property nodeProperties Sorted by node, then key (bytes).
 * @property extensionTables Sorted by name (bytes).
 * @property previews Sorted by node and size.
 * @property signatures Sorted by ID.
 * @property keys Sorted by ID.
 * @property unlocked Whether this connection holds the data key.
 */
internal data class Dump(
    val nodes: List<DumpNode>,
    val versions: List<DumpVersion>,
    val blobs: List<DumpBlob>,
    val tombstones: List<DumpTombstone>,
    val properties: List<DumpProperty>,
    val nodeProperties: List<DumpNodeProperty>,
    val extensionTables: List<DumpExtension>,
    val previews: List<DumpPreview>,
    val signatures: List<DumpSignature>,
    val keys: List<DumpKey>,
    val unlocked: Boolean,
) {
    /** The dump as JSON text, in the form of `conformance/README.md`. */
    fun toJson(): String = JsonWriter()
        .apply {
            obj {
                field("nodes") { array(nodes) { it.write(this) } }
                field("versions") { array(versions) { it.write(this) } }
                field("blobs") { array(blobs) { it.write(this) } }
                field("tombstones") { array(tombstones) { it.write(this) } }
                field("properties") { array(properties) { it.write(this) } }
                field("node_properties") { array(nodeProperties) { it.write(this) } }
                field("extension_tables") { array(extensionTables) { it.write(this) } }
                field("previews") { array(previews) { it.write(this) } }
                field("signatures") { array(signatures) { it.write(this) } }
                field("keys") { array(keys) { it.write(this) } }
                field("unlocked", unlocked)
            }
        }.toString()
}

/** One row of the `nodes` table; [name] is `null` for a sealed name while locked. */
internal data class DumpNode(
    val id: String,
    val parent: String?,
    val kind: String,
    val name: String?,
    val nameSealed: Boolean,
    val nameMac: String?,
    val head: String?,
    val isWritable: Boolean,
    val isDeletable: Boolean,
    val keepCopies: Long?,
    val changeCount: Long,
    val createdAt: Long,
    val updatedAt: Long,
    val changedAt: Long,
    val deletedAt: Long?,
) {
    internal fun write(w: JsonWriter) {
        w.obj {
            field("id", id)
            field("parent", parent)
            field("type", kind)
            field("name", name)
            field("name_sealed", nameSealed)
            field("name_mac", nameMac)
            field("head", head)
            field("is_writable", isWritable)
            field("is_deletable", isDeletable)
            field("keep_copies", keepCopies)
            field("change_count", changeCount)
            field("created_at", createdAt)
            field("updated_at", updatedAt)
            field("changed_at", changedAt)
            field("deleted_at", deletedAt)
        }
    }
}

/** One row of the `versions` table. */
internal data class DumpVersion(
    val id: String,
    val node: String,
    val parent: String?,
    val version: String,
    val blob: String,
    val mediaType: String,
    val comment: String?,
    val createdBy: String?,
    val createdAt: Long,
    val deletedAt: Long?,
    val sealed: Boolean,
) {
    internal fun write(w: JsonWriter) {
        w.obj {
            field("id", id)
            field("node", node)
            field("parent", parent)
            field("version", version)
            field("blob", blob)
            field("media_type", mediaType)
            field("comment", comment)
            field("created_by", createdBy)
            field("created_at", createdAt)
            field("deleted_at", deletedAt)
            field("sealed", sealed)
        }
    }
}

/** One stored content with the plain sizes of its chunks in order. */
internal data class DumpBlob(val hash: String, val size: Long, val chunks: List<Long>, val sealed: Boolean) {
    internal fun write(w: JsonWriter) {
        w.obj {
            field("hash", hash)
            field("size", size)
            field("chunks") { array(chunks) { value(it) } }
            field("sealed", sealed)
        }
    }
}

/** One hard-deleted ID. A version's tombstone also names its file and version string. */
internal data class DumpTombstone(val id: String, val kind: String, val node: String?, val version: String?) {
    internal fun write(w: JsonWriter) {
        w.obj {
            field("id", id)
            field("kind", kind)
            field("node", node)
            field("version", version)
        }
    }
}

/** One row of `node_properties`; [value] is `null` for a value that is not text. */
internal data class DumpNodeProperty(val node: String, val key: String, val value: String?) {
    internal fun write(w: JsonWriter) {
        w.obj {
            field("node", node)
            field("key", key)
            field("value", value)
        }
    }
}

/** One row of `extension_tables`. */
internal data class DumpExtension(val name: String, val purpose: String, val owner: String?, val changedAt: Long) {
    internal fun write(w: JsonWriter) {
        w.obj {
            field("name", name)
            field("purpose", purpose)
            field("owner", owner)
            field("changed_at", changedAt)
        }
    }
}

/** One app property. */
internal data class DumpProperty(val key: String, val value: String) {
    internal fun write(w: JsonWriter) {
        w.obj {
            field("key", key)
            field("value", value)
        }
    }
}

/** One preview: the SHA-256 and length of its plain image; [hash] is `null` for a sealed preview while locked. */
internal data class DumpPreview(
    val node: String,
    val maxPx: Long,
    val mediaType: String,
    val hash: String?,
    val size: Long,
    val createdAt: Long,
    val sealed: Boolean,
) {
    internal fun write(w: JsonWriter) {
        w.obj {
            field("node", node)
            field("max_px", maxPx)
            field("media_type", mediaType)
            field("hash", hash)
            field("size", size)
            field("created_at", createdAt)
            field("sealed", sealed)
        }
    }
}

/**
 * One signature without its signature bytes. [payload] holds the signed bytes as stored: JSON text in a valid file,
 * but kept exactly, so that a damaged payload compares as it is; [publicKey] is hex, `null` without one (CMS).
 */
internal class DumpSignature(
    public val id: String,
    public val scope: String,
    public val version: String?,
    public val scheme: String,
    public val signer: String?,
    public val publicKey: String?,
    payload: ByteArray,
    public val createdAt: Long,
) {
    private val payloadBytes = payload.copyOf()

    /** The signed bytes as stored; a new array on every call. */
    public val payload: ByteArray get() = payloadBytes.copyOf()

    override fun equals(other: Any?): Boolean =
        other is DumpSignature && other.id == id && other.scope == scope && other.version == version &&
            other.scheme == scheme && other.signer == signer && other.publicKey == publicKey &&
            other.payloadBytes.contentEquals(payloadBytes) && other.createdAt == createdAt

    override fun hashCode(): Int = id.hashCode()

    override fun toString(): String = "DumpSignature($id)"

    internal fun write(w: JsonWriter) {
        w.obj {
            field("id", id)
            field("scope", scope)
            field("version", version)
            field("scheme", scheme)
            field("signer", signer)
            field("public_key", publicKey)
            // bytes that are not UTF-8, which only a damaged file holds, with U+FFFD for each invalid sequence
            field("payload", decodeUtf8Lossy(payloadBytes))
            field("created_at", createdAt)
        }
    }
}

/** One wrapping of the data key, without the wrapped key. */
internal data class DumpKey(
    val id: String,
    val keyId: String,
    val kdf: String,
    val label: String?,
    val createdAt: Long,
) {
    internal fun write(w: JsonWriter) {
        w.obj {
            field("id", id)
            field("key_id", keyId)
            field("kdf", kdf)
            field("label", label)
            field("created_at", createdAt)
        }
    }
}

internal fun Session.dump(): Dump {
    val nodes =
        nodeRows("FROM nodes ORDER BY id").map { row ->
            val n = row.node
            DumpNode(
                id = n.id.hex(),
                parent = n.parent?.hex(),
                kind = n.kind.text,
                name = n.name,
                nameSealed = n.nameSealed,
                nameMac = row.nameMac?.let(::toHex),
                head = n.head?.hex(),
                isWritable = n.isWritable,
                isDeletable = n.isDeletable,
                keepCopies = n.keepCopies,
                // as stored: a count that wrapped is negative
                changeCount = n.changeCount,
                createdAt = n.createdAt,
                updatedAt = n.updatedAt,
                changedAt = n.changedAt,
                deletedAt = n.deletedAt,
            )
        }
    val versions =
        versions("ORDER BY v.id").map { v ->
            DumpVersion(
                id = v.id.hex(),
                node = v.file.hex(),
                parent = v.parent?.hex(),
                version = v.label,
                blob = v.hash.hex(),
                mediaType = v.mediaType,
                comment = v.comment?.takeIf { it.isNotEmpty() },
                createdBy = v.createdBy?.takeIf { it.isNotEmpty() },
                createdAt = v.createdAt,
                deletedAt = v.deletedAt,
                sealed = v.sealed,
            )
        }
    return Dump(
        nodes = nodes,
        versions = versions,
        blobs = dumpBlobs(),
        tombstones = dumpTombstones(),
        properties = dumpProperties(),
        nodeProperties = dumpNodeProperties(),
        extensionTables = dumpExtensionTables(),
        previews = dumpPreviews(),
        signatures = dumpSignatures(),
        keys = dumpKeys(),
        unlocked = key != null,
    )
}

private fun Session.dumpBlobs(): List<DumpBlob> {
    val cols = listOf("b.hash", "b.size", "b.encryption IS NOT NULL", "c.size")
    val blobs = ArrayList<DumpBlob>()
    var chunks = ArrayList<Long>()
    each(
        cols,
        "FROM blobs b LEFT JOIN blob_chunks c ON c.blob_hash = b.hash ORDER BY b.hash, c.seq",
    ) { r ->
        val hash = toHex(r.blob(0))
        if (blobs.lastOrNull()?.hash != hash) {
            chunks = ArrayList()
            blobs.add(DumpBlob(hash, nonNegative(r.long(1), "a content size"), chunks, r.bool(2)))
        }
        r.longOrNull(3)?.let { chunks.add(nonNegative(it, "a chunk size")) }
    }
    return blobs
}

private fun Session.dumpTombstones(): List<DumpTombstone> {
    val cols = listOf("id", "kind", "node_id", "version")
    return rows(cols, "FROM tombstones ORDER BY id") { r ->
        DumpTombstone(r.id(0).hex(), r.text(1), r.blobOrNull(2)?.let(::toHex), r.textOrNull(3))
    }
}

private fun Session.dumpProperties(): List<DumpProperty> {
    val cols = listOf("key", "value")
    return rows(cols, "FROM container_properties ORDER BY key") {
        DumpProperty(it.text(0), it.text(1))
    }
}

/** Text as the dump shows it: bytes that are not UTF-8 as U+FFFD (R10). */
private fun lossy(bytes: ByteArray): String = Charsets.UTF_8.newDecoder()
    .onMalformedInput(java.nio.charset.CodingErrorAction.REPLACE)
    .onUnmappableCharacter(java.nio.charset.CodingErrorAction.REPLACE)
    .decode(java.nio.ByteBuffer.wrap(bytes))
    .toString()

private fun Session.dumpNodeProperties(): List<DumpNodeProperty> {
    val cols = listOf("node_id", "CAST(key AS BLOB)", "CASE typeof(value) WHEN 'text' THEN CAST(value AS BLOB) END")
    return rows(cols, "FROM node_properties ORDER BY node_id, CAST(key AS BLOB)") { r ->
        DumpNodeProperty(toHex(r.blob(0)), lossy(r.blob(1)), r.blobOrNull(2)?.let(::lossy))
    }
}

private fun Session.dumpExtensionTables(): List<DumpExtension> {
    val cols = listOf("CAST(name AS BLOB)", "CAST(purpose AS BLOB)", "CAST(owner AS BLOB)", "changed_at")
    return rows(cols, "FROM extension_tables ORDER BY CAST(name AS BLOB)") { r ->
        DumpExtension(lossy(r.blob(0)), lossy(r.blob(1)), r.blobOrNull(2)?.let(::lossy), r.long(3))
    }
}

/** The previews; a sealed one's hash only while unlocked. */
private fun Session.dumpPreviews(): List<DumpPreview> = previewsWhere("ORDER BY node_id, max_px").map { p ->
    val size = p.image.size - if (p.sealed) minOf(SEAL_OVERHEAD, p.image.size) else 0
    val hash =
        if (!p.sealed || key != null) toHex(MessageDigest.getInstance("SHA-256").digest(previewImage(p))) else null
    DumpPreview(p.node.hex(), p.maxPx, p.mediaType, hash, size.toLong(), p.createdAt, p.sealed)
}

private fun Session.dumpSignatures(): List<DumpSignature> {
    val cols = listOf("id", "scope", "version_id", "scheme", "signer", "public_key", "payload", "created_at")
    return rows(cols, "FROM signatures ORDER BY id") { r ->
        val payload =
            when (val v = r.value(6)) {
                is SqlValue.Blob -> v.bytes
                SqlValue.Null -> ByteArray(0)
                else -> r.blob(6)
            }
        DumpSignature(
            id = r.id(0).hex(),
            scope = r.text(1),
            version = r.idOrNull(2)?.hex(),
            scheme = r.text(3),
            signer = r.textOrNull(4)?.takeIf { it.isNotEmpty() },
            publicKey = r.blobOrNull(5)?.let(::toHex),
            payload = payload,
            createdAt = r.long(7),
        )
    }
}

private fun Session.dumpKeys(): List<DumpKey> {
    val cols = listOf("id", "key_id", "kdf", "label", "created_at")
    return rows(cols, "FROM encryption_keys ORDER BY id") { r ->
        DumpKey(toHex(r.blob(0)), toHex(r.blob(1)), r.text(2), r.textOrNull(3), r.long(4))
    }
}

/** A size or count the file stores, which cannot be negative. */
internal fun nonNegative(n: Long, what: String): Long {
    if (n < 0) throw fail(Code.CORRUPT, "$what is negative")
    return n
}
