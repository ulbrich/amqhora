package org.amqhora

// The schema's CHECK constraints, applied by every read to the rows it decodes. A read-only open does not check them
// (SPECIFICATION R10), so a value outside the schema's domain reaches the reads, and is damage (`CORRUPT`) there. Each
// table has one check, which every read of the table and merge share. IDs (16 bytes) and hashes (32) are checked by
// [Row.id] and [Row.hash], the type of a column by [Row], text that is not UTF-8 by [storedText].

/** `CORRUPT` unless [ok]: a stored value of [what] lies outside the schema's domain. */
internal fun stored(ok: Boolean, what: String) {
    if (!ok) throw fail(Code.CORRUPT, "a stored $what is damaged")
}

/** The length of [s] in bytes of UTF-8; [s] was read from the file, so it is valid Unicode. */
private fun utf8Size(s: String): Int = utf8OrNull(s)?.size ?: Int.MAX_VALUE

/** Whether a text column holds at most [max] bytes; a BLOB (sealed) or `NULL` passes, a number does not. */
private fun textWithin(v: SqlValue, max: Int): Boolean = when (v) {
    SqlValue.Null, is SqlValue.Blob -> true
    is SqlValue.Text -> v.bytes.size <= max
    else -> false
}

/** The schema's rule for the name of a node other than the root, on its stored bytes. */
private fun validNameBytes(b: ByteArray): Boolean = b.size in 1..MAX_NAME_BYTES &&
    b.none { it == '/'.code.toByte() || it in 0..0x1f || it == 0x7f.toByte() } &&
    !(b.size == 1 && b[0] == '.'.code.toByte()) &&
    !(b.size == 2 && b[0] == '.'.code.toByte() && b[1] == '.'.code.toByte())

/**
 * The CHECK constraints of a node row: only the root has no parent; only files have a head and `keep_copies` other
 * than 0, which is `NULL` or at least 0; the root is named `''` and never in the trash; any other name is a valid name
 * as text without `name_mac`, or sealed (a BLOB) with a `name_mac` of 32 bytes. Flags are checked by [Row.bool].
 */
internal fun checkNodeRow(
    kind: Kind,
    parent: Id?,
    name: SqlValue,
    mac: SqlValue,
    head: Id?,
    keep: Long?,
    deleted: Long?,
) {
    stored((kind == Kind.ROOT) == (parent == null), "parent of a node")
    stored(keep == null || keep >= 0, "keep_copies")
    if (kind != Kind.FILE) stored(head == null && keep == 0L, "head or keep_copies of a folder")
    if (kind == Kind.ROOT) {
        stored(name is SqlValue.Text && name.bytes.isEmpty() && deleted == null, "root")
        return
    }
    when (name) {
        is SqlValue.Text -> stored(mac === SqlValue.Null && validNameBytes(name.bytes), "name")
        is SqlValue.Blob -> stored(mac is SqlValue.Blob && mac.bytes.size == 32, "sealed name")
        else -> stored(false, "name")
    }
}

/** The schema's rule for a version string: `1`, `2`, `2.1.1`, …, at most 255 bytes. */
private fun validVersionString(s: String): Boolean = s.length in 1..MAX_VERSION_BYTES &&
    s[0] in '1'..'9' &&
    s.all { it in '0'..'9' || it == '.' } &&
    !s.contains("..") &&
    !s.contains(".0") &&
    !s.endsWith('.')

/** The schema's CHECK of a media type, which is looser than [isValidMediaType]: `a…/b…`, at most 255 bytes. */
private fun storedMediaType(s: String): Boolean {
    fun alnum(c: Char) = c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9'
    if (s.isEmpty() || !alnum(s[0]) || utf8Size(s) > MAX_MEDIA_TYPE_BYTES) return false
    return (1 until s.length - 1).any { s[it] == '/' && alnum(s[it + 1]) }
}

/** The CHECK constraints of a version row: its version string, media type, comment and author. */
internal fun checkVersionRow(label: String, mediaType: String, comment: SqlValue, createdBy: SqlValue) {
    stored(validVersionString(label), "version string")
    stored(storedMediaType(mediaType), "media type")
    stored(textWithin(comment, MAX_COMMENT_BYTES), "comment")
    stored(textWithin(createdBy, MAX_CREATED_BY_BYTES), "author")
}

/** Whether a blob or preview is sealed, from its `encryption`: `NULL` or `xchacha20poly1305`. */
internal fun Row.sealed(i: Int): Boolean = when (val v = value(i)) {
    SqlValue.Null -> false
    is SqlValue.Text -> {
        stored(v.bytes.contentEquals(ENCRYPTION.toByteArray()), "encryption")
        true
    }
    else -> throw fail(Code.CORRUPT, "a stored encryption is damaged")
}

/** Whether a blob is compressed, from its `compression`: `NULL` or `deflate`, which this library cannot read. */
internal fun Row.compressed(i: Int): Boolean = when (val v = value(i)) {
    SqlValue.Null -> false
    is SqlValue.Text -> {
        stored(v.bytes.contentEquals("deflate".toByteArray()), "compression")
        true
    }
    else -> throw fail(Code.CORRUPT, "a stored compression is damaged")
}

private const val ENCRYPTION = "xchacha20poly1305"

/** The CHECK constraints of an app property of the container or a node: a key of 1 to 255 bytes, a value ≤ 64 KiB. */
internal fun checkPropertyRow(key: String, value: SqlValue) {
    stored(utf8Size(key) in 1..MAX_PROPERTY_KEY_BYTES, "property key")
    stored(value !is SqlValue.Text || value.bytes.size <= MAX_PROPERTY_VALUE_BYTES, "property value")
}

/** The CHECK constraints of a preview row: 16 to 4,096 pixels, PNG, JPEG or WebP. */
internal fun checkPreviewRow(maxPx: Long, mediaType: String) {
    stored(maxPx in 16..4096, "preview size")
    stored(mediaType == "image/png" || mediaType == "image/jpeg" || mediaType == "image/webp", "preview media type")
}

/**
 * The CHECK constraints of a signature row: of a version or of the container, which only a signature of a version
 * names; an Ed25519 public key of 32 bytes and signature of 64; a signer of at most 1 KiB.
 */
internal fun checkSignatureRow(
    scope: String,
    version: Id?,
    scheme: Scheme,
    publicKey: ByteArray?,
    signature: ByteArray,
    signer: SqlValue,
) {
    stored(scope == "version" || scope == "container", "signature scope")
    stored((scope == "version") == (version != null), "signature scope")
    if (scheme == Scheme.ED25519) stored(publicKey?.size == 32 && signature.size == 64, "Ed25519 signature")
    stored(textWithin(signer, MAX_CREATED_BY_BYTES), "signer")
}

/** The CHECK constraints of a tombstone row: of a node, without file and version, or of a version, with both. */
internal fun checkTombstoneRow(kind: String, node: SqlValue, version: SqlValue) {
    when (kind) {
        "node" -> stored(node === SqlValue.Null && version === SqlValue.Null, "tombstone")
        "version" -> stored(node !== SqlValue.Null && version !== SqlValue.Null, "tombstone")
        else -> stored(false, "tombstone kind")
    }
}

/** The CHECK constraints of a registered extension table: its name, a purpose of 1 to 64 KiB, an owner ≤ 1 KiB. */
internal fun checkExtensionRow(name: String, purpose: String, owner: String?) {
    stored(
        (name.startsWith("x_") && name.length > 2 || name.startsWith("cache_") && name.length > 6) &&
            name.all { it in 'a'..'z' || it in '0'..'9' || it == '_' } &&
            name.length <= 255,
        "extension table name",
    )
    stored(utf8Size(purpose) in 1..(64 shl 10), "extension purpose")
    stored(owner == null || utf8Size(owner) in 1..MAX_CREATED_BY_BYTES, "extension owner")
}

/**
 * The CHECK constraints of a wrapping of the data key: a key ID of 16 bytes, parameters exactly for a password, a
 * label of at most 1 KiB. The wrapping's ID is checked by [Row.id], the kdf by [Kdf.parse].
 */
internal fun checkKeyRow(keyId: ByteArray, kdf: Kdf, params: SqlValue, label: SqlValue) {
    stored(keyId.size == KEY_ID_SIZE, "key ID")
    stored((kdf == Kdf.ARGON2ID) == (params !== SqlValue.Null), "kdf_params")
    stored(textWithin(label, MAX_CREATED_BY_BYTES), "key label")
}
