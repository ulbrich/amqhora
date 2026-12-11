package io.github.ulbrich.amqhora

import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.nio.charset.StandardCharsets

/** Longest name, in bytes of UTF-8. */
internal const val MAX_NAME_BYTES = 255

/** Longest media type, in bytes. */
internal const val MAX_MEDIA_TYPE_BYTES = 255

/** Longest version comment, in bytes of UTF-8. */
internal const val MAX_COMMENT_BYTES = 64 shl 10

/** Longest author, signer or key label, in bytes of UTF-8. */
internal const val MAX_CREATED_BY_BYTES = 1 shl 10

/** Longest app property key, in bytes of UTF-8. */
internal const val MAX_PROPERTY_KEY_BYTES = 255

/** Longest app property value, in bytes of UTF-8. */
internal const val MAX_PROPERTY_VALUE_BYTES = 64 shl 10

/** Longest version string; the schema's CHECK constraint enforces it too. */
internal const val MAX_VERSION_BYTES = 255

/** The deepest a node may be: the root has depth 0, a node in the root 1. */
internal const val MAX_DEPTH = 255L

/**
 * Whether a name is allowed (SPECIFICATION 2.2): 1 to 255 bytes of UTF-8, not `.` or `..`, no `/`, no C0 control characters
 * or DEL, and valid Unicode (no unpaired surrogate). Names are stored and compared exactly as given; pass them in
 * Unicode NFC.
 */
public fun isValidName(name: String): Boolean {
    val b = utf8OrNull(name) ?: return false
    if (b.isEmpty() || b.size > MAX_NAME_BYTES || name == "." || name == "..") return false
    return b.none { it == '/'.code.toByte() || (it in 0..0x1f) || it == 0x7f.toByte() }
}

/** Whether [s] is `type/subtype`, optionally followed by `;` and parameters in printable ASCII, at most 255 bytes. */
public fun isValidMediaType(s: String): Boolean {
    if (s.length > MAX_MEDIA_TYPE_BYTES || s.any { it.code > 0x7f }) return false
    val semicolon = s.indexOf(';')
    val main = if (semicolon < 0) s else s.substring(0, semicolon)
    val params = if (semicolon < 0) "" else s.substring(semicolon + 1)
    val slash = main.indexOf('/')
    if (slash < 0) return false
    return mediaTypeName(main.substring(0, slash)) &&
        mediaTypeName(main.substring(slash + 1)) &&
        params.all { it.code in 0x20..0x7e }
}

private fun mediaTypeName(s: String): Boolean =
    s.isNotEmpty() && s[0].isAsciiAlphanumeric() && s.all { it.isAsciiAlphanumeric() || it in "!#$&^_.+-" }

private fun Char.isAsciiAlphanumeric(): Boolean = this in 'a'..'z' || this in 'A'..'Z' || this in '0'..'9'

internal fun checkName(name: String) {
    if (!isValidName(name)) throw fail(Code.INVALID_NAME, "invalid name")
}

/** The UTF-8 bytes of [s]; `null` if it has an unpaired surrogate, which UTF-8 cannot encode. */
internal fun utf8OrNull(s: String): ByteArray? {
    // the common case: no surrogates at all
    if (s.none { Character.isSurrogate(it) }) return s.toByteArray(StandardCharsets.UTF_8)
    return try {
        val encoder =
            StandardCharsets.UTF_8
                .newEncoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
        val buf = encoder.encode(CharBuffer.wrap(s))
        ByteArray(buf.remaining()).also { buf.get(it) }
    } catch (_: CharacterCodingException) {
        null
    }
}

/** Whether [s] is valid Unicode: no unpaired surrogate. */
internal fun isValidUnicode(s: String): Boolean = utf8OrNull(s) != null

/** The text of UTF-8 bytes, exactly (a leading U+FEFF stays); `null` if they are not valid UTF-8. */
internal fun decodeUtf8OrNull(b: ByteArray): String? = try {
    StandardCharsets.UTF_8
        .newDecoder()
        .onMalformedInput(CodingErrorAction.REPORT)
        .onUnmappableCharacter(CodingErrorAction.REPORT)
        .decode(ByteBuffer.wrap(b))
        .toString()
} catch (_: CharacterCodingException) {
    null
}

/** Stored text as a string, exactly; `CORRUPT` if it is not UTF-8 (decision D1). */
internal fun storedText(b: ByteArray): String =
    decodeUtf8OrNull(b) ?: throw fail(Code.CORRUPT, "stored text is not valid UTF-8")

/** Compares strings by their UTF-8 bytes, which is code point order: SQLite's `BINARY` order of text. */
internal fun compareUtf8(a: String, b: String): Int {
    // UTF-16 order differs from code point order only around surrogates
    var i = 0
    val n = minOf(a.length, b.length)
    while (i < n) {
        val x = a[i]
        val y = b[i]
        if (x != y) {
            return if (Character.isSurrogate(x) || Character.isSurrogate(y)) {
                Integer.compare(a.codePointAt(i), b.codePointAt(i))
            } else {
                x.compareTo(y)
            }
        }
        i++
    }
    return a.length - b.length
}

/**
 * The text of UTF-8 bytes with U+FFFD for each maximal subpart of an invalid sequence (Unicode 3.9, the WHATWG
 * decoder), as Dart's `allowMalformed` and Rust's `from_utf8_lossy` decode; the JDK's decoder replaces some sequences
 * as a whole instead (`ED A0 80` gives one U+FFFD, not three).
 */
internal fun decodeUtf8Lossy(b: ByteArray): String {
    val out = StringBuilder(b.size)
    var i = 0
    while (i < b.size) {
        val lead = b[i].toInt() and 0xff
        if (lead < 0x80) {
            out.append(lead.toChar())
            i++
            continue
        }
        var lower = 0x80
        var upper = 0xbf
        val need =
            when (lead) {
                in 0xc2..0xdf -> 1
                0xe0 -> 2.also { lower = 0xa0 }
                0xed -> 2.also { upper = 0x9f }
                in 0xe1..0xef -> 2
                0xf0 -> 3.also { lower = 0x90 }
                0xf4 -> 3.also { upper = 0x8f }
                in 0xf1..0xf3 -> 3
                else -> 0
            }
        var cp = lead and (0x3f shr need)
        var j = i + 1
        var seen = 0
        while (seen < need && j < b.size) {
            val c = b[j].toInt() and 0xff
            if (c !in lower..upper) break
            cp = (cp shl 6) or (c and 0x3f)
            lower = 0x80
            upper = 0xbf
            j++
            seen++
        }
        if (need > 0 && seen == need) out.appendCodePoint(cp) else out.append('�')
        i = j
    }
    return out.toString()
}
