package io.github.ulbrich.amqhora

import java.nio.ByteBuffer

/**
 * Identifies a node, version, signature or key: a UUID, stored as 16 bytes. New IDs are UUIDv7. The root's is the
 * nil UUID, [ROOT].
 *
 * IDs order by their bytes, which is also the order of their hex forms. [toString] gives the usual form with dashes,
 * [hex] 32 lowercase hex digits.
 */
public class Id private constructor(
    /** The first 8 bytes, big-endian. */
    public val high: Long,
    /** The last 8 bytes, big-endian. */
    public val low: Long,
) : Comparable<Id> {
    /** The 16 bytes; a new array on every call. */
    public fun toBytes(): ByteArray = ByteBuffer
        .allocate(16)
        .putLong(high)
        .putLong(low)
        .array()

    /** 32 lowercase hex digits, the form of the conformance tests. */
    public fun hex(): String = toHex(toBytes())

    /** The same 16 bytes as a [java.util.UUID]. */
    public fun toUuid(): java.util.UUID = java.util.UUID(high, low)

    /** Whether this is [ROOT]. */
    public val isRoot: Boolean get() = high == 0L && low == 0L

    override fun compareTo(other: Id): Int {
        val h = java.lang.Long.compareUnsigned(high, other.high)
        return if (h != 0) h else java.lang.Long.compareUnsigned(low, other.low)
    }

    override fun equals(other: Any?): Boolean = other is Id && other.high == high && other.low == low

    override fun hashCode(): Int = (high xor low).hashCode()

    /** The usual form with dashes, e.g. `0190f5e2-7b1c-7d3e-8f00-0123456789ab`. */
    override fun toString(): String {
        val h = hex()
        return "${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-" +
            h.substring(20)
    }

    /** The UUIDv7 after this one: one more in the random bits, carrying into the timestamp; version and variant stay. */
    internal fun nextV7(): Id {
        val b = toBytes()
        for (i in 15 downTo 0) {
            val free =
                when (i) {
                    6 -> 0x0f
                    8 -> 0x3f
                    else -> 0xff
                }
            val v = b[i].toInt() and 0xff
            if (v and free != free) {
                b[i] = ((v and free.inv()) or ((v and free) + 1)).toByte()
                return of(b)
            }
            b[i] = (v and free.inv()).toByte() // wrapped: zero the free bits and carry on
        }
        return of(b)
    }

    public companion object {
        /** The root folder's ID: the nil UUID. */
        @JvmField
        public val ROOT: Id = Id(0, 0)

        /** The ID of two longs, the first 8 and the last 8 bytes. */
        @JvmStatic
        public fun of(high: Long, low: Long): Id = Id(high, low)

        /** The ID with the same 16 bytes as [uuid]. */
        @JvmStatic
        public fun of(uuid: java.util.UUID): Id = Id(uuid.mostSignificantBits, uuid.leastSignificantBits)

        /** The ID of 16 bytes; [InvalidArgumentException] for any other length. */
        @JvmStatic
        public fun of(bytes: ByteArray): Id =
            fromBytesOrNull(bytes) ?: throw InvalidArgumentException("an ID has 16 bytes, not ${bytes.size}")

        /** The ID of 16 stored bytes; `null` for any other length. */
        @JvmStatic
        public fun fromBytesOrNull(bytes: ByteArray): Id? {
            if (bytes.size != 16) return null
            val buf = ByteBuffer.wrap(bytes)
            return Id(buf.getLong(), buf.getLong())
        }

        /**
         * Parses a UUID with or without dashes, e.g. `"0190f5e2-7b1c-7d3e-8f00-0123456789ab"`;
         * [InvalidArgumentException] if it is not one.
         */
        @JvmStatic
        public fun parse(s: String): Id {
            val digits =
                if (s.length == 36) {
                    if (listOf(8, 13, 18, 23).any { s[it] != '-' }) throw InvalidArgumentException("invalid ID")
                    s.filterIndexed { i, _ -> i !in listOf(8, 13, 18, 23) }
                } else {
                    s
                }
            val bytes = fromHex(digits)
            if (digits.length != 32 || bytes == null) throw InvalidArgumentException("invalid ID ${quote(s)}")
            return of(bytes)
        }
    }
}

/** SHA-256 of a version's content, or its HMAC-SHA-256 if the content is sealed; [toString] gives 64 hex digits. */
public class ContentHash(bytes: ByteArray) : Comparable<ContentHash> {
    private val value: ByteArray = bytes.copyOf()

    init {
        if (value.size != 32) throw InvalidArgumentException("a content hash has 32 bytes, not ${value.size}")
    }

    /** The 32 bytes; a new array on every call. */
    public fun toBytes(): ByteArray = value.copyOf()

    internal val bytes: ByteArray get() = value

    /** 64 lowercase hex digits. */
    public fun hex(): String = toHex(value)

    override fun compareTo(other: ContentHash): Int = compareBytes(value, other.value)

    override fun equals(other: Any?): Boolean = other is ContentHash && other.value.contentEquals(value)

    override fun hashCode(): Int = value.contentHashCode()

    override fun toString(): String = hex()
}

private const val HEX_DIGITS = "0123456789abcdef"

/** Lowercase hex digits of [b]. */
internal fun toHex(b: ByteArray): String {
    val sb = StringBuilder(b.size * 2)
    for (x in b) {
        val v = x.toInt() and 0xff
        sb.append(HEX_DIGITS[v shr 4]).append(HEX_DIGITS[v and 15])
    }
    return sb.toString()
}

private fun hexValue(c: Char): Int = when (c) {
    in '0'..'9' -> c - '0'
    in 'a'..'f' -> c - 'a' + 10
    in 'A'..'F' -> c - 'A' + 10
    else -> -1
}

/** The bytes of lowercase or uppercase hex digits; `null` if [s] is not hex. */
internal fun fromHex(s: String): ByteArray? {
    if (s.length % 2 != 0) return null
    val out = ByteArray(s.length / 2)
    for (i in out.indices) {
        val hi = hexValue(s[2 * i])
        val lo = hexValue(s[2 * i + 1])
        if (hi < 0 || lo < 0) return null
        out[i] = (hi shl 4 or lo).toByte()
    }
    return out
}

/** Compares byte arrays as unsigned bytes, a shorter prefix first: SQLite's order of BLOBs and of UTF-8 text. */
internal fun compareBytes(a: ByteArray, b: ByteArray): Int = java.util.Arrays.compareUnsigned(a, b)

/** A string for a message, quoted and cut short. */
internal fun quote(s: String): String = "\"" + (if (s.length > 40) s.take(40) + "…" else s) + "\""
