package io.github.ulbrich.amqhora

import org.bouncycastle.crypto.params.Ed25519PrivateKeyParameters
import java.util.TreeMap
import org.bouncycastle.crypto.signers.Ed25519Signer as BcEd25519Signer

// Signatures (README 2.10): Ed25519 signatures of one version or of the whole container. The checks, and their
// order, follow `spec/Amqhora/Signatures.lean`.

/** What [Container.verify] finds. */
public enum class SignatureStatus(
    /** `valid`, `changed` or `invalid`. */
    public val text: String,
) {
    /** The signature is correct and its payload is what the version or the container is now. */
    VALID("valid"),

    /** A correct signature of the container, which changed since it was signed. */
    CHANGED("changed"),

    /** The signature is wrong, or the version no longer matches it. */
    INVALID("invalid"),
    ;

    override fun toString(): String = text
}

/** How a signature is made. */
public enum class Scheme(
    /** The value of `signatures.scheme`. */
    public val text: String,
) {
    /** Ed25519 with a public key of its own. */
    ED25519("ed25519"),

    /** CMS (designed, not implemented: verifying one is `UNSUPPORTED_VERSION`). */
    CMS("cms"),
    ;

    override fun toString(): String = text

    internal companion object {
        fun parse(s: String): Scheme = storedEnum(s, "signature scheme") { it.text }
    }
}

/**
 * A signature of one version or of the whole container. Whether its key is trusted is the app's decision.
 *
 * @property id The signature's ID.
 * @property version The signed version; `null` for a signature of the container.
 * @property scheme How it is made.
 * @property signer A display name; `null` if none.
 * @property createdAt Unix milliseconds, UTC.
 */
public class Signature internal constructor(
    public val id: Id,
    public val version: Id?,
    public val scheme: Scheme,
    public val signer: String?,
    publicKey: ByteArray?,
    payload: ByteArray,
    signature: ByteArray,
    public val createdAt: Long,
) {
    private val key = publicKey?.copyOf()
    private val signed = payload.copyOf()
    private val sig = signature.copyOf()

    /** The public key; `null` without one (`cms`). A new array on every call. */
    public val publicKey: ByteArray? get() = key?.copyOf()

    /** The exact signed bytes: RFC 8785 JSON. A new array on every call. */
    public val payload: ByteArray get() = signed.copyOf()

    /** The signature bytes. A new array on every call. */
    public val signature: ByteArray get() = sig.copyOf()

    internal val payloadBytes: ByteArray get() = signed
    internal val keyBytes: ByteArray? get() = key
    internal val signatureBytes: ByteArray get() = sig

    override fun equals(other: Any?): Boolean =
        other is Signature && other.id == id && other.version == version && other.scheme == scheme &&
            other.signer == signer && other.key.contentEquals(key) && other.signed.contentEquals(signed) &&
            other.sig.contentEquals(sig) && other.createdAt == createdAt

    override fun hashCode(): Int = id.hashCode()

    override fun toString(): String = "Signature($id, version=$version, $scheme, signer=$signer)"
}

/**
 * A key that signs with Ed25519, such as [SigningKey]. Implement it for keys kept elsewhere, e.g. in hardware. An
 * exception of [sign] is passed on, and nothing is written.
 */
public interface Ed25519Signer {
    /** The 32 bytes of the public key. */
    public fun publicKey(): ByteArray

    /** The 64-byte Ed25519 signature of [message]. */
    public fun sign(message: ByteArray): ByteArray
}

/** An Ed25519 key in memory, from its 32-byte seed (RFC 8032's private key). */
public class SigningKey private constructor(private val key: Ed25519PrivateKeyParameters) : Ed25519Signer {
    override fun publicKey(): ByteArray = key.generatePublicKey().encoded

    override fun sign(message: ByteArray): ByteArray {
        val s = BcEd25519Signer()
        s.init(true, key)
        s.update(message, 0, message.size)
        return s.generateSignature()
    }

    public companion object {
        /** The key of a 32-byte seed; [InvalidArgumentException] for another length. */
        @JvmStatic
        public fun fromSeed(seed: ByteArray): SigningKey {
            if (seed.size != 32) throw InvalidArgumentException("an Ed25519 seed has 32 bytes, not ${seed.size}")
            return SigningKey(Ed25519PrivateKeyParameters(seed, 0))
        }

        /** A new random key from [random]. */
        @JvmStatic
        @JvmOverloads
        public fun generate(random: RandomSource = OsRandom): SigningKey {
            val seed = ByteArray(32)
            random.fill(seed)
            try {
                return fromSeed(seed)
            } finally {
                seed.fill(0)
            }
        }
    }
}

/** `INVALID_TEXT` for a signer's name over 1 KiB or not valid Unicode. */
internal fun checkSigner(signer: String) {
    val b = utf8OrNull(signer)
    if (b == null || b.size > MAX_CREATED_BY_BYTES) {
        throw fail(
            Code.INVALID_TEXT,
            "the signer's name is longer than $MAX_CREATED_BY_BYTES bytes or not valid Unicode",
        )
    }
}

/** Whether [signature] is a correct Ed25519 signature of [payload] by [publicKey] (decision D3). */
internal fun ed25519Valid(publicKey: ByteArray?, payload: ByteArray, signature: ByteArray): Boolean =
    publicKey != null && Ed25519Verify.verify(publicKey, payload, signature)

internal fun Session.signVersion(
    file: Id,
    version: Id,
    key: Ed25519Signer,
    public: ByteArray,
    signer: String,
    sid: Id,
    now: Long,
) {
    checkSigner(signer)
    val n = file(file)
    val row = versionRow(version)
    val v = row.version
    if (v.file != n.id) throw fail(Code.NOT_FOUND, "no version $version of $file")
    if (v.isDeleted) throw fail(Code.IN_TRASH, "version $version is in the trash")
    if (v.sealed && row.hasText) requireKey()
    addSignature(sid, version, key, public, signer, versionPayload(v), now)
}

internal fun Session.signContainer(
    container: Id,
    key: Ed25519Signer,
    public: ByteArray,
    signer: String,
    sid: Id,
    now: Long,
) {
    checkSigner(signer)
    addSignature(sid, null, key, public, signer, containerPayload(container, now), now)
}

internal fun Session.verify(container: Id, id: Id): SignatureStatus {
    val g = signaturesWhere("WHERE id = ?", id).firstOrNull() ?: throw fail(Code.NOT_FOUND, "no signature $id")
    val version =
        g.version?.let { vid ->
            versionRow(vid).let { r ->
                if (r.version.sealed && r.hasText) requireKey()
                r.version
            }
        }
    if (g.scheme != Scheme.ED25519) {
        throw fail(Code.UNSUPPORTED_VERSION, "${g.scheme} signatures need a newer version of this library")
    }
    if (!ed25519Valid(g.keyBytes, g.payloadBytes, g.signatureBytes)) return SignatureStatus.INVALID
    return if (version == null) {
        if (containerPayload(container, g.createdAt).contentEquals(g.payloadBytes)) {
            SignatureStatus.VALID
        } else {
            SignatureStatus.CHANGED
        }
    } else {
        if (versionPayload(version).contentEquals(g.payloadBytes)) SignatureStatus.VALID else SignatureStatus.INVALID
    }
}

private fun Session.addSignature(
    sid: Id,
    version: Id?,
    key: Ed25519Signer,
    public: ByteArray,
    signer: String,
    payload: ByteArray,
    now: Long,
) {
    val signature = key.sign(payload)
    if (signature.size != 64) throw InvalidArgumentException("an Ed25519 signature has 64 bytes, not ${signature.size}")
    execute(
        "INSERT INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, created_at) " +
            "VALUES (?, ?, ?, 'ed25519', ?, ?, ?, ?, ?)",
        sid,
        if (version != null) "version" else "container",
        version,
        signer.ifEmpty { null },
        public,
        payload,
        signature,
        now,
    )
}

/** The signatures a query selects (add `WHERE …` or `ORDER BY …`). */
internal fun Session.signaturesWhere(filter: String, vararg params: Any?): List<Signature> {
    val cols = listOf("id", "version_id", "scheme", "signer", "public_key", "payload", "signature", "created_at")
    return rows(cols, "FROM signatures $filter", *params) { r ->
        Signature(
            id = r.id(0),
            version = r.idOrNull(1),
            scheme = Scheme.parse(r.text(2)),
            signer = r.textOrNull(3)?.takeIf { it.isNotEmpty() },
            publicKey = r.blobOrNull(4),
            payload = r.blob(5),
            signature = r.blob(6),
            createdAt = r.long(7),
        )
    }
}

/** What a signature of [v] covers: of a sealed version's comment and author only their MACs, which need the key. */
internal fun Session.versionPayload(v: Version): ByteArray = versionPayload(key?.content, v)

/**
 * What a signature of the container at the time [now] covers: every file outside the trash that has content, by
 * node ID.
 */
internal fun Session.containerPayload(container: Id, now: Long): ByteArray {
    val cols = listOf("n.id", "n.head_version_id", "v.blob_hash")
    val candidates =
        rows(
            cols,
            "FROM nodes n JOIN versions v ON v.id = n.head_version_id " +
                "WHERE n.type = 'file' ORDER BY n.id",
        ) { Triple(it.id(0), it.id(1), it.hash(2)) }
    val files = ArrayList<Any>()
    for ((node, head, hash) in candidates) {
        if (inTrash(node)) continue
        files.add(
            jcsObject("node_id" to node.toString(), "version_id" to head.toString(), "blob_hash" to hash.hex()),
        )
    }
    val payload =
        jcsObject(
            "scope" to "container",
            "container_id" to container.toString(),
            "signed_at" to now,
            "files" to files,
        )
    return jcs(payload).toByteArray(Charsets.UTF_8)
}

/**
 * What a signature of [v] covers: of a sealed version's comment and author only their MACs with [contentKey], the
 * content MAC key; `LOCKED` without it.
 */
internal fun versionPayload(contentKey: ByteArray?, v: Version): ByteArray {
    val fields =
        jcsObject(
            "scope" to "version",
            "node_id" to v.file.toString(),
            "version_id" to v.id.toString(),
            "blob_hash" to v.hash.hex(),
            "size" to v.size,
            "media_type" to v.mediaType,
            "created_at" to v.createdAt,
        )
    for ((name, macName, value) in listOf(
        Triple("comment", "comment_mac", v.comment),
        Triple("created_by", "created_by_mac", v.createdBy),
    )) {
        if (value.isNullOrEmpty()) continue
        if (v.sealed) {
            val k = contentKey ?: throw fail(Code.LOCKED, "the container is locked")
            fields[macName] = toHex(hmacSha256(k, value.toByteArray(Charsets.UTF_8)))
        } else {
            fields[name] = value
        }
    }
    return jcs(fields).toByteArray(Charsets.UTF_8)
}

/** A JSON object for [jcs], its members sorted by name (ASCII names: byte order is UTF-16 order). */
private fun jcsObject(vararg members: Pair<String, Any>): TreeMap<String, Any> = TreeMap(members.toMap())

/**
 * RFC 8785 canonical JSON of strings, integers ([Long]), lists and [jcsObject]s. Strings are valid Unicode here: they
 * come from the file as UTF-8, or are IDs and hex.
 */
internal fun jcs(value: Any): String {
    val out = StringBuilder()

    fun string(s: String) {
        out.append('"')
        for (c in s) {
            when {
                c == '"' -> out.append("\\\"")
                c == '\\' -> out.append("\\\\")
                c == '\b' -> out.append("\\b")
                c == '\t' -> out.append("\\t")
                c == '\n' -> out.append("\\n")
                c == '\u000c' -> out.append("\\f")
                c == '\r' -> out.append("\\r")
                c < ' ' -> out.append(String.format("\\u%04x", c.code))
                else -> out.append(c)
            }
        }
        out.append('"')
    }

    // the payloads are at most three levels deep, so recursion is fine
    fun write(v: Any) {
        when (v) {
            is String -> string(v)
            is Long -> out.append(v)
            is List<*> -> {
                out.append('[')
                for ((i, item) in v.withIndex()) {
                    if (i > 0) out.append(',')
                    write(item ?: throw InternalException("null in canonical JSON"))
                }
                out.append(']')
            }
            is Map<*, *> -> {
                out.append('{')
                for ((i, entry) in v.entries.withIndex()) {
                    if (i > 0) out.append(',')
                    string(entry.key as String)
                    out.append(':')
                    write(entry.value ?: throw InternalException("null in canonical JSON"))
                }
                out.append('}')
            }
            else -> throw InternalException("cannot write ${v.javaClass.name} as canonical JSON")
        }
    }
    write(value)
    return out.toString()
}
