package io.github.ulbrich.amqhora

import org.bouncycastle.crypto.params.Ed25519PrivateKeyParameters
import java.util.TreeMap
import org.bouncycastle.crypto.signers.Ed25519Signer as BcEd25519Signer

// Signatures (README 2.10): Ed25519 and CMS signatures of one version or of the whole container. The checks, and their
// order, follow `spec/Amqhora/Signatures.lean`; CMS itself is in Cms.kt.

/** What [Container.verify] finds. */
public enum class SignatureStatus(
    /** `valid`, `changed`, `invalid`, `untrusted`, `expired` or `not_yet_valid`. */
    public val text: String,
) {
    /** The signature is correct and its payload is what the version or the container is now. */
    VALID("valid"),

    /** A correct signature of the container, which changed since it was signed. */
    CHANGED("changed"),

    /** The signature is wrong, or the version no longer matches it. */
    INVALID("invalid"),

    /**
     * A correct CMS signature without a certification path to one of the caller's trust anchors, or with one that
     * breaks a constraint (key usage, basic constraints, path length), for the signer or the timestamp authority.
     */
    UNTRUSTED("untrusted"),

    /** A correct and trusted CMS signature with a certificate whose validity ended before the validation time. */
    EXPIRED("expired"),

    /** As [EXPIRED], for a certificate whose validity begins after the validation time. */
    NOT_YET_VALID("not_yet_valid"),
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

    /** A detached CMS SignedData with X.509 certificates (README 2.10). */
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
 * exception of [sign], an [java.io.IOException] included, is passed on unchanged, and nothing is written.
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

/** The checks of signing a version, in the order of the model; returns the payload. */
internal fun Session.versionSignChecks(file: Id, version: Id, signer: String): ByteArray {
    checkSigner(signer)
    val n = file(file)
    val row = versionRow(version)
    val v = row.version
    if (v.file != n.id) throw fail(Code.NOT_FOUND, "no version $version of $file")
    if (v.isDeleted) throw fail(Code.IN_TRASH, "version $version is in the trash")
    if (v.sealed && row.hasText) requireKey()
    return versionPayload(v)
}

/** The checks of signing the container at the time [now]; returns the payload. */
internal fun Session.containerSignChecks(container: Id, signer: String, now: Long): ByteArray {
    checkSigner(signer)
    return containerPayload(container, now)
}

/**
 * Signs in two passes: the checks of signing (after the new ID's) in a read transaction, then [sign] on the payload
 * outside any transaction, so that a slow signer or timestamper holds no lock of the file, then the same checks again
 * in the write transaction before storing. A check that fails there wins, and the signature is discarded; so is one
 * of a payload that changed in between ([ChangedWhileSigningException]).
 */
internal fun Session.signTwice(
    version: Id?,
    signer: String,
    scheme: Scheme,
    public: ByteArray?,
    sign: (ByteArray) -> ByteArray,
    checks: (Session, Long) -> ByteArray,
): Id {
    val sid = ids.nextId()
    val now = now()
    val pass = { s: Session ->
        s.checkNewId(sid)
        checks(s, now)
    }
    val payload = read(pass)
    val signature = sign(payload.copyOf())
    write { s ->
        if (!pass(s).contentEquals(payload)) throw ChangedWhileSigningException()
        s.addSignature(sid, version, scheme, public, signature, signer, payload, now)
    }
    return sid
}

/** What signs a payload with an Ed25519 key. */
internal fun ed25519Sign(key: Ed25519Signer): (ByteArray) -> ByteArray = { payload ->
    val signature = callerCode { key.sign(payload) }
    if (signature.size != 64) throw InvalidArgumentException("an Ed25519 signature has 64 bytes, not ${signature.size}")
    signature
}

/**
 * Checks a signature as [Container.verifyWith] describes: an Ed25519 signature, or a CMS one against [anchors] at
 * [time].
 */
internal fun Session.verifyWith(container: Id, id: Id, anchors: Anchors, time: Long?): Verification {
    val g = signaturesWhere("WHERE id = ?", id).firstOrNull() ?: throw fail(Code.NOT_FOUND, "no signature $id")
    val version =
        g.version?.let { vid ->
            versionRow(vid).let { r ->
                if (r.version.sealed && r.hasText) requireKey()
                r.version
            }
        }
    val now = {
        if (version == null) {
            if (containerPayload(container, g.createdAt).contentEquals(g.payloadBytes)) {
                SignatureStatus.VALID
            } else {
                SignatureStatus.CHANGED
            }
        } else {
            if (versionPayload(
                    version,
                ).contentEquals(g.payloadBytes)
            ) {
                SignatureStatus.VALID
            } else {
                SignatureStatus.INVALID
            }
        }
    }
    return when (g.scheme) {
        Scheme.ED25519 ->
            if (ed25519Valid(g.keyBytes, g.payloadBytes, g.signatureBytes)) {
                Verification(now())
            } else {
                Verification(SignatureStatus.INVALID)
            }
        Scheme.CMS -> verifyCms(g.signatureBytes, g.payloadBytes, anchors, time, now)
    }
}

private fun Session.addSignature(
    sid: Id,
    version: Id?,
    scheme: Scheme,
    public: ByteArray?,
    signature: ByteArray,
    signer: String,
    payload: ByteArray,
    now: Long,
) {
    execute(
        "INSERT INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, created_at) " +
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
        sid,
        if (version != null) "version" else "container",
        version,
        scheme.text,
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
