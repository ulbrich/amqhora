package io.github.ulbrich.amqhora

import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

// Field encryption (SPECIFICATION 2.11): one random data key per container, stored only wrapped, once per password or app
// key that unlocks it. The checks, and their order, follow `spec/Amqhora/Encryption.lean`.

/** The size of the data key and of raw app keys: 256 bits. */
public const val DATA_KEY_SIZE: Int = 32

/** The longest password, in bytes of UTF-8. */
public const val MAX_PASSWORD_BYTES: Int = 1024

/** The encryption of sealed content and previews. */
internal const val CIPHER = "xchacha20poly1305"

/** Version byte, key ID, nonce and tag: 57 bytes. */
internal const val SEALED_OVERHEAD = 1 + 16 + 24 + 16

/** How a wrapping of the data key is unlocked. */
public enum class Kdf(
    /** The value of `encryption_keys.kdf`. */
    public val text: String,
) {
    /** With a password, through Argon2id. */
    ARGON2ID("argon2id"),

    /** With a 256-bit key from the app. */
    RAW("raw"),
    ;

    override fun toString(): String = text

    internal companion object {
        fun parse(s: String): Kdf = storedEnum(s, "kdf") { it.text }
    }
}

/**
 * One way of unlocking the data key, without any secret.
 *
 * @property id The wrapping's ID.
 * @property keyId The data key it unlocks.
 * @property kdf A password or a key from the app.
 * @property label What it is, e.g. `recovery key`; `null` if none.
 * @property createdAt Unix milliseconds, UTC.
 */
public data class KeyInfo(val id: Id, val keyId: Id, val kdf: Kdf, val label: String?, val createdAt: Long)

/**
 * The data key of an unlocked container with the keys HKDF derives from it (SPECIFICATION 2.11). Its arrays are wiped by
 * [wipe] when the container locks, closes or gets a new data key.
 */
internal class DataKey private constructor(
    /** `key_id`: which data key this is. */
    val id: ByteArray,
    /** The data key itself. */
    val key: ByteArray,
) {
    /** The key that seals values. */
    val seal: ByteArray = derive("seal")

    /** The key of name MACs. */
    val name: ByteArray = derive("name")

    /** The key of content MACs. */
    val content: ByteArray = derive("content")

    /** HKDF-SHA-256 with an empty salt and the info `amqhora/1 <purpose>`. */
    private fun derive(purpose: String): ByteArray =
        hkdfSha256(null, key, "amqhora/1 $purpose".toByteArray(Charsets.UTF_8), 32)

    /** Overwrites the key and the derived keys with zeros. */
    fun wipe() {
        key.fill(0)
        seal.fill(0)
        name.fill(0)
        content.fill(0)
    }

    /** The MAC of a name with the name MAC key. */
    fun nameMac(name: ByteArray): ByteArray = hmacSha256(this.name, name)

    companion object {
        /** The data key [key] with the ID [id] and its derived keys; both arrays are copied. */
        fun of(id: ByteArray, key: ByteArray): DataKey {
            if (id.size != KEY_ID_SIZE || key.size != DATA_KEY_SIZE) throw InternalException("a data key of wrong size")
            return DataKey(id.copyOf(), key.copyOf())
        }
    }
}

/** HMAC-SHA-256. */
internal fun hmacSha256(key: ByteArray, data: ByteArray): ByteArray {
    val mac = Mac.getInstance("HmacSHA256")
    mac.init(SecretKeySpec(key, "HmacSHA256"))
    return mac.doFinal(data)
}

/** The associated data of a sealed value: the column, a zero byte, then the parts that name the row. */
internal fun sealContext(column: String, vararg row: ByteArray): ByteArray {
    val out = java.io.ByteArrayOutputStream()
    out.write(column.toByteArray(Charsets.UTF_8))
    out.write(0)
    for (r in row) out.write(r)
    return out.toByteArray()
}

/** The associated data of a node's sealed name. */
internal fun nameContext(id: Id): ByteArray = sealContext("nodes.name", id.toBytes())

/** The associated data of a wrapped data key. */
internal fun wrappingContext(id: Id): ByteArray = sealContext("encryption_keys.wrapped_key", id.toBytes())

/** `CORRUPT` unless an opened sealed name is a valid name (decision D2). */
internal fun checkOpenedName(name: String) {
    if (!isValidName(name)) throw fail(Code.CORRUPT, "a sealed name is not a valid name")
}

/** A password or a raw key, as bytes; [wipe] overwrites them. */
internal sealed class Secret(val bytes: ByteArray) {
    abstract val kdf: Kdf

    fun wipe() {
        bytes.fill(0)
    }

    class Password(bytes: ByteArray) : Secret(bytes) {
        override val kdf: Kdf get() = Kdf.ARGON2ID

        /** Whether a new password may be this: 1 to 1,024 bytes. */
        val valid: Boolean get() = bytes.isNotEmpty() && bytes.size <= MAX_PASSWORD_BYTES
    }

    class Raw(bytes: ByteArray) : Secret(bytes) {
        override val kdf: Kdf get() = Kdf.RAW
    }

    companion object {
        /** A password as UTF-8; one that is not valid Unicode is no password (`null`). */
        fun password(p: String): Password? = utf8OrNull(p)?.let(::Password)

        /** A key of 32 bytes, copied; `null` for another length. */
        fun raw(k: ByteArray): Raw? = if (k.size == DATA_KEY_SIZE) Raw(k.copyOf()) else null
    }
}

/** `INVALID_KEY` without a valid password or key, `INVALID_TEXT` for a label over 1 KiB or not valid Unicode. */
internal fun checkSecret(secret: Secret?, label: String): Secret {
    if (secret == null || (secret is Secret.Password && !secret.valid)) {
        throw fail(Code.INVALID_KEY, "a password has 1 to $MAX_PASSWORD_BYTES bytes, a key $DATA_KEY_SIZE")
    }
    val l = utf8OrNull(label)
    if (l == null || l.size > MAX_CREATED_BY_BYTES) {
        throw fail(Code.INVALID_TEXT, "the label is longer than $MAX_CREATED_BY_BYTES bytes or not valid Unicode")
    }
    return secret
}

/** The data key, or `NOT_ENCRYPTED` without any password or key, `LOCKED` with one. */
internal fun Session.requireKey(): DataKey {
    key?.let { return it }
    if (!encrypted()) throw fail(Code.NOT_ENCRYPTED, "the container has no key; add a password or key first")
    throw fail(Code.LOCKED, "the container is locked")
}

/** Whether the container has a password or key. */
internal fun Session.encrypted(): Boolean = flag("SELECT EXISTS (SELECT 1 FROM encryption_keys)")

/**
 * The data key a new password or key wraps: the container's, `null` if there is none yet (the first password or key
 * makes one), `LOCKED` if the container has one but is locked.
 */
internal fun Session.dataKeyToWrap(): DataKey? {
    key?.let { return it }
    if (encrypted()) throw fail(Code.LOCKED, "the container is locked")
    return null
}

/** The data key, or `LOCKED`. */
internal fun Session.key(): DataKey = key ?: throw fail(Code.LOCKED, "the container is locked")

/** The MAC of a name, or `null` while locked (or for a name that is not valid Unicode, which matches nothing). */
internal fun Session.nameMac(name: String): ByteArray? {
    val k = key ?: return null
    return k.nameMac(utf8OrNull(name) ?: return null)
}

/** Seals a value with the data key; `LOCKED` without it. */
internal fun Session.seal(context: ByteArray, plain: ByteArray): ByteArray = sealFor(key(), context, plain)

/** Seals a value with [key]. */
internal fun Session.sealFor(key: DataKey, context: ByteArray, plain: ByteArray): ByteArray =
    sealWith(if (dryRun) ZERO_RANDOM else random, key.seal, key.id, context, plain)

/** Zeros, for sealing in a [Session.dryRun], which keeps nothing it seals. */
private val ZERO_RANDOM = RandomSource { it.fill(0) }

/** Opens a value sealed with the data key: `LOCKED` without it, `CORRUPT` if it does not open. */
internal fun Session.open(context: ByteArray, sealed: ByteArray): ByteArray {
    val k = key()
    return openWith(k.seal, k.id, context, sealed) ?: throw fail(Code.CORRUPT, "a sealed value does not open")
}

/**
 * Text that may be sealed: plain text as it is, a sealed value opened, or `null` while locked; and whether it is
 * sealed. `NULL` is `null`; text that is not UTF-8 or a number is `CORRUPT`.
 */
internal fun Session.openText(context: ByteArray, value: SqlValue): Pair<String?, Boolean> = when (value) {
    SqlValue.Null -> null to false
    is SqlValue.Text -> storedText(value.bytes) to false
    is SqlValue.Blob -> {
        if (key == null) {
            null to true
        } else {
            val plain = open(context, value.bytes)
            (decodeUtf8OrNull(plain) ?: throw fail(Code.CORRUPT, "sealed text is not valid UTF-8")) to true
        }
    }
    else -> throw fail(Code.CORRUPT, "a text column holds a number")
}

/**
 * The name of the node [id] from its stored value, as [openText] gives it. A sealed name must be a valid name once
 * opened (SPECIFICATION 2.2), else `CORRUPT`: the schema's checks cannot see inside it.
 */
internal fun Session.openName(id: Id, value: SqlValue): Pair<String?, Boolean> {
    val (name, sealed) = openText(nameContext(id), value)
    if (sealed && name != null) checkOpenedName(name)
    return name to sealed
}

/** The stored value of a text column: `null` for empty text, sealed if [sealed]. */
internal fun Session.sealText(sealed: Boolean, context: ByteArray, text: String): SqlValue? {
    if (text.isEmpty()) return null
    if (!sealed) return SqlValue.text(text)
    return SqlValue.Blob(seal(context, utf8OrNull(text) ?: throw fail(Code.INVALID_TEXT, "not valid Unicode")))
}

/** The keyed hash of sealed content: HMAC-SHA-256 with the content key. */
internal fun Session.contentMac(content: ByteArray): ContentHash = ContentHash(hmacSha256(key().content, content))

/** Draws a new data key from the random source: the key, then its key ID. */
internal fun Session.newDataKey(): DataKey {
    val secret = ByteArray(DATA_KEY_SIZE)
    val id = ByteArray(KEY_ID_SIZE)
    try {
        random.fill(secret)
        random.fill(id)
        return DataKey.of(id, secret)
    } finally {
        secret.fill(0)
    }
}

/** The data key wrapped for the wrapping [wid], ready to be stored; it holds no secret. */
internal class WrappedKey(val wid: Id, val keyId: ByteArray, val kdf: Kdf, val params: String?, val wrapped: ByteArray)

/**
 * Wraps [key] with a password (Argon2id with a new salt, then a nonce) or a raw key (a nonce) for the wrapping [wid].
 * It does not read the file, so it can run before the write transaction: Argon2id takes long.
 */
internal fun Session.wrapKey(wid: Id, key: DataKey, secret: Secret): WrappedKey {
    val context = wrappingContext(wid)
    return when (secret) {
        is Secret.Raw -> WrappedKey(
            wid,
            key.id,
            Kdf.RAW,
            null,
            sealWith(random, secret.bytes, key.id, context, key.key),
        )
        is Secret.Password -> {
            val salt = ByteArray(SALT_SIZE)
            random.fill(salt)
            val p = Argon2Params(argon2MemoryKib, argon2Passes)
            val kek = p.derive(secret.bytes, salt)
            try {
                WrappedKey(wid, key.id, Kdf.ARGON2ID, p.json(salt), sealWith(random, kek, key.id, context, key.key))
            } finally {
                kek.fill(0)
            }
        }
    }
}

/** Stores a wrapping made by [wrapKey]. */
internal fun Session.insertWrapping(w: WrappedKey, label: String, now: Long) {
    execute(
        "INSERT INTO encryption_keys (id, key_id, kdf, kdf_params, wrapped_key, label, created_at) " +
            "VALUES (?, ?, ?, ?, ?, ?, ?)",
        w.wid,
        w.keyId,
        w.kdf.text,
        w.params,
        w.wrapped,
        label.ifEmpty { null },
        now,
    )
}

/** One stored wrapping of the data key. */
internal class Wrapping(val id: Id, val keyId: ByteArray, val kdf: Kdf, val params: ByteArray?, val wrapped: ByteArray)

/**
 * Every stored wrapping of the data key, by ID: `NOT_ENCRYPTED` without any, `CORRUPT` for a damaged row. Unlocking
 * reads them in a read transaction and runs Argon2id after it, so that no lock is held while it runs.
 */
internal fun Session.wrappings(): List<Wrapping> {
    val cols = listOf("id", "key_id", "kdf", "kdf_params", "wrapped_key")
    val all =
        rows(cols, "FROM encryption_keys ORDER BY id") { r ->
            // as bytes: only a password reads the parameters
            val params =
                when (val v = r.value(3)) {
                    SqlValue.Null -> null
                    is SqlValue.Text -> v.bytes
                    else -> throw fail(Code.CORRUPT, "kdf_params is not text")
                }
            val keyId = r.blob(1)
            if (keyId.size != KEY_ID_SIZE) throw fail(Code.CORRUPT, "a key ID has ${keyId.size} bytes")
            Wrapping(r.id(0), keyId, Kdf.parse(r.text(2)), params, r.blob(4))
        }
    if (all.isEmpty()) throw fail(Code.NOT_ENCRYPTED, "the container has no key")
    return all
}

/**
 * Finds the data key that [secret] unwraps among [all] (from [wrappings]): `WRONG_KEY` if it unwraps none. A password
 * of the wrong length unlocks nothing, after the parameters of every password were checked as for any other
 * (`CORRUPT`).
 */
internal fun findKey(all: List<Wrapping>, secret: Secret): DataKey {
    for (w in all) {
        if (w.kdf != secret.kdf) continue
        val kek =
            when (secret) {
                is Secret.Password -> {
                    val (p, salt) = parseArgon2Params(w.params ?: ByteArray(0))
                    if (!secret.valid) continue
                    p.derive(secret.bytes, salt)
                }
                is Secret.Raw -> secret.bytes.copyOf()
            }
        val key =
            try {
                openWith(kek, w.keyId, wrappingContext(w.id), w.wrapped)
            } finally {
                kek.fill(0)
            } ?: continue
        try {
            if (key.size != DATA_KEY_SIZE) throw fail(Code.CORRUPT, "the data key has ${key.size} bytes")
            return DataKey.of(w.keyId, key)
        } finally {
            key.fill(0)
        }
    }
    throw fail(Code.WRONG_KEY, "the password or key unlocks nothing")
}

/** The passwords and keys that unlock the container, by ID. */
internal fun Session.keyInfos(): List<KeyInfo> {
    val cols = listOf("id", "key_id", "kdf", "label", "created_at")
    return rows(cols, "FROM encryption_keys ORDER BY id") { r ->
        val keyId = r.blob(1)
        if (keyId.size != KEY_ID_SIZE) throw fail(Code.CORRUPT, "a key ID has ${keyId.size} bytes")
        KeyInfo(r.id(0), Id.of(keyId), Kdf.parse(r.text(2)), r.textOrNull(3), r.long(4))
    }
}
