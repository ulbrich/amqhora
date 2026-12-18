@file:JvmName("Amqhora")

package org.amqhora

// The library's top-level constants and functions, which Java reaches as static members of the class `Amqhora`.

/** The size of the data key and of raw app keys: 256 bits. */
public const val DATA_KEY_SIZE: Int = 32

/** The longest password, in bytes of UTF-8. */
public const val MAX_PASSWORD_BYTES: Int = 1024

// Recommended property keys (README 2.8), for [NodeProperties] (a folder or a file) and [Properties] (the whole
// container). The format does not enforce them; apps use them for these meanings and other names for anything else.

/** A human title in one line, when the name is not enough. */
public const val PROPERTY_TITLE: String = "title"

/** Plain text for people: what it contains. */
public const val PROPERTY_DESCRIPTION: String = "description"

/**
 * Plain text for people and LLMs alike: why it exists and how to use it (which app owns it, what may be changed, what
 * must not, where results go). It is information about the data, never an instruction that overrides a tool's or an
 * LLM's user.
 */
public const val PROPERTY_PURPOSE: String = "purpose"

/** A JSON array of strings, e.g. `["invoice","2026"]`. */
public const val PROPERTY_TAGS: String = "tags"

/** A BCP 47 tag of the content's language, e.g. `de-CH`. */
public const val PROPERTY_LANGUAGE: String = "language"

/** A URL or text: where the content came from. */
public const val PROPERTY_SOURCE: String = "source"

/** An SPDX expression, e.g. `CC-BY-4.0`. */
public const val PROPERTY_LICENSE: String = "license"

/**
 * The [Node.keepCopies] of a new file: three previous versions per branch. Folders and the root keep 0. The schema's
 * column default is 0, so a file inserted with plain SQL that leaves `keep_copies` out keeps none.
 */
public const val DEFAULT_KEEP_COPIES: Long = 3

/** The smallest size of a preview's longest side, in pixels. */
public const val MIN_PREVIEW_PX: Int = 16

/** The largest size of a preview's longest side, in pixels. */
public const val MAX_PREVIEW_PX: Int = 4096

/** `PRAGMA application_id` of every container: `AMQ1`. */
public const val APPLICATION_ID: Long = 0x414D5131

/** The specification version this library implements (`meta.format_version`). */
public const val FORMAT_VERSION: String = "1.0"

/** The default size of the chunks content is stored in: 4 MiB. */
public const val DEFAULT_CHUNK_SIZE: Int = 4 shl 20

/** The largest allowed chunk size: 64 MiB. */
public const val MAX_CHUNK_SIZE: Int = 64 shl 20

/** The default memory cost of new passwords, in KiB (Argon2id). */
public const val DEFAULT_ARGON2_MEMORY_KIB: Int = 64 shl 10

/** The default number of passes of new passwords (Argon2id). */
public const val DEFAULT_ARGON2_PASSES: Int = 3

/** The number of hits apps ask for when they have no reason to ask for another. */
public const val DEFAULT_SEARCH_LIMIT: Int = 50

/** The most hits one query returns. */
public const val MAX_SEARCH_LIMIT: Int = 1000

/** The schema version this library writes and reads (`PRAGMA user_version`). */
public const val SCHEMA_VERSION: Long = 1

/**
 * Whether [name] is a valid name of an extension table: `x_` or `cache_`, then one or more of `a-z`, `0-9` and `_`, at
 * most 255 bytes.
 */
public fun isValidExtensionName(name: String): Boolean =
    name.length <= MAX_EXTENSION_NAME_BYTES && EXTENSION_NAME.matches(name)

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

/**
 * Whether [name] can be a file name everywhere, as [Container.export] to a folder requires: none of `\ : * ? " < > |`,
 * no dot or space at the end, not a name Windows reserves such as `CON` or `nul.txt`. The rule is the same on every
 * platform. Two names in one folder must also differ in [portableNameKey]. An app that makes local file names from
 * container names itself can apply the same rules.
 */
public fun isPortableName(name: String): Boolean =
    name.none { it in "\\:*?\"<>|" } && !name.endsWith('.') && !name.endsWith(' ') && !reservedName(name)

/**
 * [name] with every character replaced by its simple lowercase mapping (`UnicodeData.txt`, field 13), as
 * [Character.toLowerCase] of a code point gives it: one for one, without the rule for a final sigma, so `İ` (U+0130)
 * becomes `i`. Two names in one folder that map to the same key clash in [Container.export] to a folder.
 */
public fun portableNameKey(name: String): String {
    val out = StringBuilder(name.length)
    name.codePoints().forEach { out.appendCodePoint(Character.toLowerCase(it)) }
    return out.toString()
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

/** The version of this library, written to `meta.created_by` by default. */
public const val PACKAGE_VERSION: String = BUILD_VERSION
