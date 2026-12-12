package io.github.ulbrich.amqhora

import org.bouncycastle.crypto.InvalidCipherTextException
import org.bouncycastle.crypto.digests.SHA256Digest
import org.bouncycastle.crypto.generators.Argon2BytesGenerator
import org.bouncycastle.crypto.generators.HKDFBytesGenerator
import org.bouncycastle.crypto.modes.ChaCha20Poly1305
import org.bouncycastle.crypto.params.AEADParameters
import org.bouncycastle.crypto.params.Argon2Parameters
import org.bouncycastle.crypto.params.HKDFParameters
import org.bouncycastle.crypto.params.KeyParameter

// The primitives of field encryption (SPECIFICATION 2.11): XChaCha20-Poly1305, HKDF-SHA-256 and Argon2id.

/** The first byte of every sealed value. */
private const val SEALED_VERSION: Byte = 0x01

/** The size of a key ID. */
internal const val KEY_ID_SIZE = 16

/** The size of an XChaCha20-Poly1305 nonce. */
private const val NONCE_SIZE = 24

/** The size of a Poly1305 tag. */
private const val TAG_SIZE = 16

/** Version byte and key ID. */
private const val HEADER_SIZE = 1 + KEY_ID_SIZE

/** How much longer a sealed value is than the plain one: header, nonce and tag, 57 bytes. */
internal const val SEAL_OVERHEAD = HEADER_SIZE + NONCE_SIZE + TAG_SIZE

/** HChaCha20 (draft-irtf-cfrg-xchacha, 2.2): a 256-bit subkey of a key and the first 16 bytes of a nonce. */
internal fun hChaCha20(key: ByteArray, nonce: ByteArray): ByteArray {
    val s = IntArray(16)
    s[0] = 0x61707865
    s[1] = 0x3320646e
    s[2] = 0x79622d32
    s[3] = 0x6b206574
    for (i in 0 until 8) s[4 + i] = le32(key, 4 * i)
    for (i in 0 until 4) s[12 + i] = le32(nonce, 4 * i)

    fun quarter(a: Int, b: Int, c: Int, d: Int) {
        s[a] += s[b]
        s[d] = Integer.rotateLeft(s[d] xor s[a], 16)
        s[c] += s[d]
        s[b] = Integer.rotateLeft(s[b] xor s[c], 12)
        s[a] += s[b]
        s[d] = Integer.rotateLeft(s[d] xor s[a], 8)
        s[c] += s[d]
        s[b] = Integer.rotateLeft(s[b] xor s[c], 7)
    }
    repeat(10) {
        quarter(0, 4, 8, 12)
        quarter(1, 5, 9, 13)
        quarter(2, 6, 10, 14)
        quarter(3, 7, 11, 15)
        quarter(0, 5, 10, 15)
        quarter(1, 6, 11, 12)
        quarter(2, 7, 8, 13)
        quarter(3, 4, 9, 14)
    }
    val out = ByteArray(32)
    for (i in 0 until 4) {
        putLe32(out, 4 * i, s[i])
        putLe32(out, 16 + 4 * i, s[12 + i])
    }
    s.fill(0)
    return out
}

private fun le32(b: ByteArray, at: Int): Int =
    (b[at].toInt() and 0xff) or ((b[at + 1].toInt() and 0xff) shl 8) or ((b[at + 2].toInt() and 0xff) shl 16) or
        ((b[at + 3].toInt() and 0xff) shl 24)

private fun putLe32(b: ByteArray, at: Int, v: Int) {
    for (i in 0 until 4) b[at + i] = (v ushr (8 * i)).toByte()
}

/**
 * XChaCha20-Poly1305 (draft-irtf-cfrg-xchacha): encrypts or decrypts [input] with a 24-byte nonce. Decrypting
 * returns `null` if the tag does not match.
 */
internal fun xChaCha20Poly1305(
    encrypt: Boolean,
    key: ByteArray,
    nonce: ByteArray,
    aad: ByteArray,
    input: ByteArray,
): ByteArray? {
    val subkey = hChaCha20(key, nonce.copyOfRange(0, 16))
    try {
        val ietfNonce = ByteArray(12)
        nonce.copyInto(ietfNonce, 4, 16, 24)
        return chaCha20Poly1305(encrypt, subkey, ietfNonce, aad, input)
    } finally {
        subkey.fill(0)
    }
}

/** ChaCha20-Poly1305 of RFC 8439 with a 12-byte nonce; `null` if decrypting finds a wrong tag. */
internal fun chaCha20Poly1305(
    encrypt: Boolean,
    key: ByteArray,
    nonce: ByteArray,
    aad: ByteArray,
    input: ByteArray,
): ByteArray? {
    if (!encrypt && input.size < TAG_SIZE) return null
    val cipher = ChaCha20Poly1305()
    cipher.init(encrypt, AEADParameters(KeyParameter(key), TAG_SIZE * 8, nonce, aad))
    val out = ByteArray(cipher.getOutputSize(input.size))
    return try {
        val n = cipher.processBytes(input, 0, input.size, out, 0)
        val total = n + cipher.doFinal(out, n)
        if (total == out.size) out else out.copyOf(total)
    } catch (_: InvalidCipherTextException) {
        out.fill(0)
        null
    }
}

/**
 * Seals [plain]: version byte, key ID, nonce, then the ciphertext with its tag. The header and [context] are the
 * associated data. The nonce comes from [random].
 */
internal fun sealWith(
    random: RandomSource,
    key: ByteArray,
    keyId: ByteArray,
    context: ByteArray,
    plain: ByteArray,
): ByteArray {
    val nonce = ByteArray(NONCE_SIZE)
    random.fill(nonce)
    val header = ByteArray(HEADER_SIZE)
    header[0] = SEALED_VERSION
    keyId.copyInto(header, 1)
    val body =
        xChaCha20Poly1305(true, key, nonce, header + context, plain)
            ?: throw InternalException("a value could not be sealed")
    val out = ByteArray(HEADER_SIZE + NONCE_SIZE + body.size)
    header.copyInto(out)
    nonce.copyInto(out, HEADER_SIZE)
    body.copyInto(out, HEADER_SIZE + NONCE_SIZE)
    return out
}

/** Opens a sealed value; `null` if it is damaged, sealed with another key or for another place. */
internal fun openWith(key: ByteArray, keyId: ByteArray, context: ByteArray, sealed: ByteArray): ByteArray? {
    if (sealed.size < SEAL_OVERHEAD || sealed[0] != SEALED_VERSION) return null
    if (!sealed.copyOfRange(1, HEADER_SIZE).contentEquals(keyId)) return null
    val nonce = sealed.copyOfRange(HEADER_SIZE, HEADER_SIZE + NONCE_SIZE)
    val aad = sealed.copyOfRange(0, HEADER_SIZE) + context
    return xChaCha20Poly1305(false, key, nonce, aad, sealed.copyOfRange(HEADER_SIZE + NONCE_SIZE, sealed.size))
}

/** HKDF-SHA-256 (RFC 5869); an empty or `null` salt is a salt of zeros. */
internal fun hkdfSha256(salt: ByteArray?, ikm: ByteArray, info: ByteArray, length: Int): ByteArray {
    val gen = HKDFBytesGenerator(SHA256Digest())
    gen.init(HKDFParameters(ikm, salt, info))
    val out = ByteArray(length)
    gen.generateBytes(out, 0, length)
    return out
}

/** The size of an Argon2id salt. */
internal const val SALT_SIZE = 16

/** `encryption_keys.kdf_params` of a password: Argon2id, version 0x13, one lane. */
internal data class Argon2Params(val memoryKib: Int, val passes: Int) {
    /** The 32-byte key-encryption key of [password]. */
    fun derive(password: ByteArray, salt: ByteArray): ByteArray {
        val params =
            Argon2Parameters
                .Builder(Argon2Parameters.ARGON2_id)
                .withVersion(Argon2Parameters.ARGON2_VERSION_13)
                .withMemoryAsKB(memoryKib)
                .withIterations(passes)
                .withParallelism(1)
                .withSalt(salt)
                .build()
        val gen = Argon2BytesGenerator()
        gen.init(params)
        val out = ByteArray(DATA_KEY_SIZE)
        gen.generateBytes(password, out)
        return out
    }

    /** The JSON text a new password stores. */
    fun json(salt: ByteArray): String =
        """{"salt":"${toHex(salt)}","memory_kib":$memoryKib,"passes":$passes,"lanes":1}"""
}

/**
 * Reads `kdf_params` from a file, which is untrusted (rule R10): a JSON object (RFC 8259) whose member names are
 * compared exactly, after their escapes; the salt 32 hex digits, the numbers integers within their limits; else
 * `CORRUPT`. Text that is not UTF-8 is `CORRUPT` too. Other members are ignored, also if they hold escapes of lone
 * surrogates, which JSON allows (decision D8); of a member given twice the last counts. Nesting is followed without
 * recursion, up to 10,000 levels as in Go.
 */
internal fun parseArgon2Params(text: ByteArray): Pair<Argon2Params, ByteArray> {
    val invalid = fail(Code.CORRUPT, "invalid kdf_params")
    val s = decodeUtf8OrNull(text) ?: throw invalid
    val members =
        try {
            JsonMembers(s).parse(setOf("salt", "memory_kib", "passes", "lanes"))
        } catch (_: JsonSyntaxError) {
            throw invalid
        }

    fun integer(name: String): Long {
        val v = members[name] as? JsonNumber ?: throw invalid
        // an integer literal: no fraction, no exponent
        if (v.text.any { it == '.' || it == 'e' || it == 'E' }) throw invalid
        return v.text.toLongOrNull() ?: throw invalid
    }
    val saltText = members["salt"] as? String ?: throw invalid
    val memory = integer("memory_kib")
    val passes = integer("passes")
    val lanes = integer("lanes")
    val salt = fromHex(saltText)?.takeIf { it.size == SALT_SIZE }
    if (salt == null || lanes != 1L || memory !in MIN_ARGON2_MEMORY_KIB..MAX_ARGON2_MEMORY_KIB ||
        passes !in 1..MAX_ARGON2_PASSES
    ) {
        throw fail(Code.CORRUPT, "kdf_params out of range")
    }
    return Argon2Params(memory.toInt(), passes.toInt()) to salt
}

/** A JSON number as written. */
private class JsonNumber(val text: String)

/** Any other JSON value: an object, an array, `true`, `false` or `null`. */
private object JsonOther

private class JsonSyntaxError : Exception() {
    override fun fillInStackTrace(): Throwable = this
}

/** The deepest nesting accepted, as Go's `encoding/json`. */
private const val MAX_JSON_DEPTH = 10_000

/**
 * A strict reader of one JSON object (RFC 8259) that keeps the members it is asked for: a string as its text, a
 * number as written, anything else as [JsonOther]. Every other value is checked and skipped.
 */
private class JsonMembers(private val s: String) {
    private var i = 0

    private fun error(): Nothing = throw JsonSyntaxError()

    private fun peek(): Char = if (i < s.length) s[i] else error()

    private fun ws() {
        while (i < s.length && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r')) i++
    }

    private fun expect(c: Char) {
        if (peek() != c) error()
        i++
    }

    fun parse(wanted: Set<String>): Map<String, Any> {
        val found = HashMap<String, Any>()
        ws()
        expect('{')
        ws()
        if (peek() == '}') {
            i++
        } else {
            while (true) {
                ws()
                val name = string()
                ws()
                expect(':')
                ws()
                val value = value()
                if (name in wanted) found[name] = value
                ws()
                if (peek() == ',') {
                    i++
                    continue
                }
                expect('}')
                break
            }
        }
        ws()
        if (i != s.length) error()
        return found
    }

    /** One value at the top of a member: a string's text, a number as written, else [JsonOther]. */
    private fun value(): Any = when (val c = peek()) {
        '"' -> string()
        '{', '[' -> {
            nested()
            JsonOther
        }
        't' -> literal("true")
        'f' -> literal("false")
        'n' -> literal("null")
        else -> if (c == '-' || c in '0'..'9') JsonNumber(number()) else error()
    }

    private fun literal(word: String): JsonOther {
        if (!s.startsWith(word, i)) error()
        i += word.length
        return JsonOther
    }

    /** Skips an object or array, checking it, without recursion; the member holding it is at depth 1. */
    private fun nested() {
        val open = StringBuilder()
        var expectValue = true
        while (true) {
            ws()
            if (expectValue) {
                when (val c = peek()) {
                    '{', '[' -> {
                        i++
                        open.append(c)
                        if (open.length + 1 > MAX_JSON_DEPTH) error()
                        ws()
                        val close = if (c == '{') '}' else ']'
                        if (peek() == close) {
                            i++
                            open.setLength(open.length - 1)
                            if (open.isEmpty()) return
                            expectValue = false
                        } else if (c == '{') {
                            key()
                        }
                    }
                    else -> {
                        value()
                        expectValue = false
                    }
                }
            } else {
                val top = open[open.length - 1]
                when (peek()) {
                    ',' -> {
                        i++
                        if (top == '{') {
                            ws()
                            key()
                        }
                        expectValue = true
                    }
                    if (top == '{') '}' else ']' -> {
                        i++
                        open.setLength(open.length - 1)
                        if (open.isEmpty()) return
                    }
                    else -> error()
                }
            }
        }
    }

    /** A member name and its colon. */
    private fun key() {
        string()
        ws()
        expect(':')
    }

    private fun string(): String {
        expect('"')
        val out = StringBuilder()
        while (true) {
            val c = peek()
            i++
            when {
                c == '"' -> return out.toString()
                c == '\\' -> {
                    when (peek()) {
                        '"' -> out.append('"')
                        '\\' -> out.append('\\')
                        '/' -> out.append('/')
                        'b' -> out.append('\b')
                        'f' -> out.append('\u000c')
                        'n' -> out.append('\n')
                        'r' -> out.append('\r')
                        't' -> out.append('\t')
                        'u' -> {
                            if (i + 5 > s.length) error()
                            var v = 0
                            for (k in 1..4) {
                                val d = asciiHexDigit(s[i + k])
                                if (d < 0) error()
                                v = v * 16 + d
                            }
                            // a lone surrogate is allowed: it stays one char
                            out.append(v.toChar())
                            i += 4
                        }
                        else -> error()
                    }
                    i++
                }
                c < ' ' -> error()
                else -> out.append(c)
            }
        }
    }

    private fun asciiHexDigit(c: Char): Int = when (c) {
        in '0'..'9' -> c - '0'
        in 'a'..'f' -> c - 'a' + 10
        in 'A'..'F' -> c - 'A' + 10
        else -> -1
    }

    private fun number(): String {
        val start = i
        if (peek() == '-') i++
        when (peek()) {
            '0' -> i++
            in '1'..'9' -> while (i < s.length && s[i] in '0'..'9') i++
            else -> error()
        }
        if (i < s.length && s[i] == '.') {
            i++
            digits()
        }
        if (i < s.length && (s[i] == 'e' || s[i] == 'E')) {
            i++
            if (i < s.length && (s[i] == '+' || s[i] == '-')) i++
            digits()
        }
        return s.substring(start, i)
    }

    private fun digits() {
        if (peek() !in '0'..'9') error()
        while (i < s.length && s[i] in '0'..'9') i++
    }
}
