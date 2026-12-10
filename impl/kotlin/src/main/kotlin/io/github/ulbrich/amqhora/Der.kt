package io.github.ulbrich.amqhora

import java.io.ByteArrayOutputStream
import java.math.BigInteger
import java.time.LocalDateTime
import java.time.ZoneOffset

// Strict DER for CMS signatures (README 2.10). The reader follows Go's golang.org/x/crypto/cryptobyte rule for
// rule, since Go is the reference for what decodes: definite, minimal lengths of at most 4 bytes, low tag numbers
// only, minimal integers. A tag is compared as one byte, as cryptobyte does.

/** Thrown inside the decoders for input that does not decode; the callers turn it into a result. */
internal class Malformed : RuntimeException(null, null, false, false)

/** The value, or [Malformed] if it is `null`. */
internal fun <T : Any> T?.orBad(): T = this ?: throw Malformed()

/** [Malformed] unless [ok]. */
internal fun need(ok: Boolean) {
    if (!ok) throw Malformed()
}

private fun u(b: Byte): Int = b.toInt() and 0xff

/** An object identifier: its components. */
internal class Oid(vararg val parts: Int) {
    override fun equals(other: Any?): Boolean = other is Oid && other.parts.contentEquals(parts)

    override fun hashCode(): Int = parts.contentHashCode()

    override fun toString(): String = parts.joinToString(".")

    /** The DER of the OID, tag and length included. */
    fun der(): ByteArray {
        val out = ByteArrayOutputStream()

        fun base128(n: Long) {
            var len = 1
            var i = n
            while (i >= 0x80) {
                len++
                i = i shr 7
            }
            for (k in len - 1 downTo 0) {
                var o = ((n shr (k * 7)) and 0x7f).toInt()
                if (k != 0) o = o or 0x80
                out.write(o)
            }
        }
        base128(parts[0] * 40L + parts[1])
        for (p in parts.drop(2)) base128(p.toLong())
        return derTlv(0x06, out.toByteArray())
    }
}

/** An ASN.1 BIT STRING: the bytes and the number of bits used. */
internal class BitString(val bytes: ByteArray, val bitLength: Int) {
    /** Bit [i], 0 outside the string, as Go's `BitString.At`. */
    fun at(i: Int): Int {
        if (i < 0 || i >= bitLength) return 0
        return (u(bytes[i / 8]) shr (7 - i % 8)) and 1
    }

    /** The bytes with the padding bits at the beginning, as Go's `BitString.RightAlign`. */
    fun rightAlign(): ByteArray {
        val shift = 8 - bitLength % 8
        if (shift == 8 || bytes.isEmpty()) return bytes
        val a = ByteArray(bytes.size)
        a[0] = (u(bytes[0]) shr shift).toByte()
        for (i in 1 until bytes.size) {
            a[i] = (((u(bytes[i - 1]) shl (8 - shift)) or (u(bytes[i]) shr shift)) and 0xff).toByte()
        }
        return a
    }
}

/**
 * A DER reader over `buf[pos until end]`, as Go's `cryptobyte.String`: every read either succeeds and advances or
 * fails (`null` or `false`) without advancing.
 */
internal class Der(private val buf: ByteArray, private var pos: Int, private val end: Int) {
    constructor(b: ByteArray) : this(b, 0, b.size)

    /** The tag of the last element read. */
    var tag: Int = 0
        private set

    val isEmpty: Boolean get() = pos >= end

    val size: Int get() = end - pos

    fun bytes(): ByteArray = buf.copyOfRange(pos, end)

    fun peek(tag: Int): Boolean = pos < end && u(buf[pos]) == tag

    private fun readTlv(withHeader: Boolean): Der? {
        if (end - pos < 2) return null
        val t = u(buf[pos])
        val lenByte = u(buf[pos + 1])
        if (t and 0x1f == 0x1f) return null
        val headerLen: Int
        val length: Long
        if (lenByte and 0x80 == 0) {
            headerLen = 2
            length = lenByte + 2L
        } else {
            val lenLen = lenByte and 0x7f
            if (lenLen == 0 || lenLen > 4 || end - pos < 2 + lenLen) return null
            var len32 = 0L
            for (i in 0 until lenLen) len32 = (len32 shl 8) or u(buf[pos + 2 + i]).toLong()
            if (len32 < 128) return null
            if (len32 shr ((lenLen - 1) * 8) == 0L) return null
            headerLen = 2 + lenLen
            length = headerLen + len32
        }
        if (length > end - pos) return null
        val start = pos
        pos += length.toInt()
        tag = t
        return if (withHeader) Der(buf, start, pos) else Der(buf, start + headerLen, pos)
    }

    /** Any element's content; its tag is [tag]. */
    fun readAny(): Der? = readTlv(false)

    /** Any element, tag and length included; its tag is [tag]. */
    fun readAnyElement(): Der? = readTlv(true)

    /** The content of an element with tag [t]. */
    fun read(t: Int): Der? {
        val save = pos
        val r = readTlv(false) ?: return null
        if (tag != t) {
            pos = save
            return null
        }
        return r
    }

    /** An element with tag [t], tag and length included. */
    fun readElement(t: Int): Der? {
        val save = pos
        val r = readTlv(true) ?: return null
        if (tag != t) {
            pos = save
            return null
        }
        return r
    }

    fun skip(t: Int): Boolean = read(t) != null

    /** Skips an element with tag [t] if there is one; `false` only if it is there but malformed. */
    fun skipOptional(t: Int): Boolean = !peek(t) || read(t) != null

    /** `BOOLEAN`: one byte, 0x00 or 0xff. */
    fun readBoolean(): Boolean? {
        val save = pos
        val b = read(TAG_BOOLEAN) ?: return null
        val v =
            if (b.size != 1) {
                null
            } else {
                when (u(b.buf[b.pos])) {
                    0 -> false
                    0xff -> true
                    else -> null
                }
            }
        if (v == null) pos = save
        return v
    }

    /** The content bytes of an `INTEGER` if it is minimally encoded. */
    private fun integerBytes(t: Int = TAG_INTEGER): ByteArray? {
        val save = pos
        val b = read(t)?.bytes() ?: return null
        if (!checkInteger(b)) {
            pos = save
            return null
        }
        return b
    }

    fun readBigInteger(): BigInteger? = integerBytes()?.let { BigInteger(it) }

    /** An `INTEGER` that fits in 64 bits (Go's `int`). */
    fun readInt64(t: Int = TAG_INTEGER): Long? {
        val save = pos
        val b = integerBytes(t) ?: return null
        if (b.size > 8) {
            pos = save
            return null
        }
        return BigInteger(b).toLong()
    }

    /** A non-negative `INTEGER` of at most 64 bits (Go's `uint64`); `null` also for one above [Long.MAX_VALUE]. */
    fun readUint63(): Long? {
        val save = pos
        val b = integerBytes() ?: return null
        if (b.size > 9 || b.size == 9 && b[0].toInt() != 0 || u(b[0]) and 0x80 != 0) {
            pos = save
            return null
        }
        val v = BigInteger(1, b)
        if (v.bitLength() > 63) {
            pos = save
            return null
        }
        return v.toLong()
    }

    /** A non-negative `INTEGER` as unsigned bytes without leading zeros (Go's `ReadASN1Integer(*[]byte)`). */
    fun readUnsignedBytes(): ByteArray? {
        val save = pos
        var b = integerBytes() ?: return null
        if (u(b[0]) and 0x80 != 0) {
            pos = save
            return null
        }
        var i = 0
        while (b.size - i > 1 && b[i].toInt() == 0) i++
        if (i > 0) b = b.copyOfRange(i, b.size)
        return b
    }

    fun readOid(): Oid? {
        val save = pos
        val b = read(TAG_OID)?.bytes()
        val oid = b?.let { parseOid(it) }
        if (oid == null) pos = save
        return oid
    }

    fun readBitString(): BitString? {
        val save = pos
        val b = read(TAG_BIT_STRING)?.bytes()
        val bs =
            b?.let {
                if (it.isEmpty()) return@let null
                val padding = u(it[0])
                val rest = it.copyOfRange(1, it.size)
                if (padding > 7 || rest.isEmpty() && padding != 0 ||
                    rest.isNotEmpty() && u(rest[rest.size - 1]) and ((1 shl padding) - 1) != 0
                ) {
                    null
                } else {
                    BitString(rest, rest.size * 8 - padding)
                }
            }
        if (bs == null) pos = save
        return bs
    }

    /** `UTCTime` as cryptobyte reads it, in Unix milliseconds. */
    fun readUtcTime(): Long? {
        val save = pos
        val s = read(TAG_UTC_TIME)?.let { String(it.bytes(), Charsets.ISO_8859_1) }
        val t = s?.let { parseUtcTime(it) }
        if (t == null) pos = save
        return t
    }

    /** `GeneralizedTime` as cryptobyte reads it, in Unix milliseconds. */
    fun readGeneralizedTime(): Long? {
        val save = pos
        val s = read(TAG_GENERALIZED_TIME)?.let { String(it.bytes(), Charsets.ISO_8859_1) }
        val t = s?.let { parseGoTime(it, 4, true) }
        if (t == null) pos = save
        return t
    }

    companion object {
        const val TAG_BOOLEAN = 0x01
        const val TAG_INTEGER = 0x02
        const val TAG_BIT_STRING = 0x03
        const val TAG_OCTET_STRING = 0x04
        const val TAG_NULL = 0x05
        const val TAG_OID = 0x06
        const val TAG_UTF8_STRING = 0x0c
        const val TAG_SEQUENCE = 0x30
        const val TAG_SET = 0x31
        const val TAG_NUMERIC_STRING = 0x12
        const val TAG_PRINTABLE_STRING = 0x13
        const val TAG_T61_STRING = 0x14
        const val TAG_IA5_STRING = 0x16
        const val TAG_UTC_TIME = 0x17
        const val TAG_GENERALIZED_TIME = 0x18
        const val TAG_BMP_STRING = 0x1e

        /** `[n]` constructed, as an explicit or a constructed implicit tag. */
        fun context(n: Int): Int = 0xa0 or n

        /** `[n]` primitive. */
        fun contextPrimitive(n: Int): Int = 0x80 or n
    }
}

/** Whether an `INTEGER`'s content is minimally encoded. */
private fun checkInteger(b: ByteArray): Boolean {
    if (b.isEmpty()) return false
    if (b.size == 1) return true
    return !(b[0].toInt() == 0 && u(b[1]) and 0x80 == 0 || u(b[0]) == 0xff && u(b[1]) and 0x80 == 0x80)
}

/** The content of an `OBJECT IDENTIFIER`, as cryptobyte reads it (components below 2^31). */
private fun parseOid(b: ByteArray): Oid? {
    if (b.isEmpty()) return null
    var p = 0

    fun base128(): Int? {
        var ret = 0
        var i = 0
        while (p < b.size) {
            if (i == 5) return null
            if (ret >= 1 shl (31 - 7)) return null
            ret = ret shl 7
            val c = u(b[p++])
            if (i == 0 && c == 0x80) return null
            ret = ret or (c and 0x7f)
            if (c and 0x80 == 0) return ret
            i++
        }
        return null
    }
    val first = base128() ?: return null
    val parts = ArrayList<Int>()
    if (first < 80) {
        parts.add(first / 40)
        parts.add(first % 40)
    } else {
        parts.add(2)
        parts.add(first - 80)
    }
    while (p < b.size) parts.add(base128() ?: return null)
    return Oid(*parts.toIntArray())
}

private fun digits(s: String, from: Int, n: Int): Int? {
    if (from + n > s.length) return null
    var v = 0
    for (i in from until from + n) {
        val c = s[i]
        if (c !in '0'..'9') return null
        v = v * 10 + (c - '0')
    }
    return v
}

private fun daysIn(month: Int, year: Int): Int = when (month) {
    2 -> if (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) 29 else 28
    4, 6, 9, 11 -> 30
    else -> 31
}

/**
 * A time in Go's layout `20060102150405Z0700` ([yearDigits] 4) or `060102150405Z0700` (2), parsed and formatted again
 * as cryptobyte does, so only the canonical spelling passes; without [seconds] the layout has no seconds. Returns Unix
 * milliseconds, and the year before the offset applies through [yearOut].
 */
private fun parseGoTime(s: String, yearDigits: Int, seconds: Boolean, yearOut: IntArray? = null): Long? {
    var p = 0
    var year = digits(s, p, yearDigits) ?: return null
    p += yearDigits
    if (yearDigits == 2) year += if (year >= 69) 1900 else 2000
    val month = digits(s, p, 2) ?: return null
    val day = digits(s, p + 2, 2) ?: return null
    val hour = digits(s, p + 4, 2) ?: return null
    val minute = digits(s, p + 6, 2) ?: return null
    p += 8
    var second = 0
    if (seconds) {
        second = digits(s, p, 2) ?: return null
        p += 2
    }
    if (month !in 1..12 || day < 1 || day > daysIn(month, year) || hour > 23 || minute > 59 || second > 59) {
        return null
    }
    if (p >= s.length) return null
    var offsetMinutes = 0
    if (s[p] == 'Z') {
        p++
    } else {
        val sign =
            when (s[p]) {
                '+' -> 1
                '-' -> -1
                else -> return null
            }
        val hh = digits(s, p + 1, 2) ?: return null
        val mm = digits(s, p + 3, 2) ?: return null
        if (hh > 24 || mm > 60) return null
        offsetMinutes = sign * (hh * 60 + mm)
        p += 5
    }
    if (p != s.length) return null
    // formatted again: an offset of zero is written Z, the minutes below 60
    if (s.last() != 'Z') {
        if (offsetMinutes == 0) return null
        val abs = Math.abs(offsetMinutes)
        val again = (if (offsetMinutes < 0) "-" else "+") + "%02d%02d".format(abs / 60, abs % 60)
        if (s.substring(s.length - 5) != again) return null
    }
    yearOut?.set(0, year)
    val local = LocalDateTime.of(year, month, day, hour, minute, second).toEpochSecond(ZoneOffset.UTC)
    return (local - offsetMinutes * 60L) * 1000
}

/** `UTCTime` as cryptobyte reads it: with or without seconds; years from 2050 on are a century earlier. */
private fun parseUtcTime(s: String): Long? {
    val year = IntArray(1)
    val t = parseGoTime(s, 2, true, year) ?: parseGoTime(s, 2, false, year) ?: return null
    if (year[0] < 2050) return t
    val local = java.time.Instant.ofEpochMilli(t).atOffset(ZoneOffset.UTC)
    return local.minusYears(100).toInstant().toEpochMilli()
}

// ---------------------------------------------------------------------------------------------------------------
// Writing

/** One DER element: [tag], the length, then [parts] one after the other. */
internal fun derTlv(tag: Int, vararg parts: ByteArray): ByteArray {
    val n = parts.sumOf { it.size }
    val out = ByteArrayOutputStream(n + 5)
    out.write(tag)
    when {
        n < 0x80 -> out.write(n)
        n < 0x100 -> {
            out.write(0x81)
            out.write(n)
        }
        n < 0x10000 -> {
            out.write(0x82)
            out.write(n shr 8)
            out.write(n and 0xff)
        }
        else -> {
            out.write(0x83)
            out.write((n shr 16) and 0xff)
            out.write((n shr 8) and 0xff)
            out.write(n and 0xff)
        }
    }
    for (p in parts) out.write(p)
    return out.toByteArray()
}

internal fun derSeq(vararg parts: ByteArray): ByteArray = derTlv(0x30, *parts)

/** A `SET OF`, its elements sorted as DER requires (X.690 11.6). */
internal fun derSetOf(vararg parts: ByteArray): ByteArray = derTlv(0x31, *sortDer(parts.toList()).toTypedArray())

/** Sorted as DER sorts a `SET OF`: as octet strings, the shorter padded with zero octets; stable. */
internal fun sortDer(parts: List<ByteArray>): List<ByteArray> = parts.sortedWith { a, b ->
    var r = 0
    for (i in 0 until maxOf(a.size, b.size)) {
        val x = if (i < a.size) u(a[i]) else 0
        val y = if (i < b.size) u(b[i]) else 0
        if (x != y) {
            r = x.compareTo(y)
            break
        }
    }
    if (r != 0) r else a.size.compareTo(b.size)
}

internal fun derInt(n: BigInteger): ByteArray = derTlv(0x02, n.toByteArray())

internal fun derInt(n: Long): ByteArray = derInt(BigInteger.valueOf(n))

internal fun derOctets(b: ByteArray): ByteArray = derTlv(0x04, b)

internal val DER_NULL = byteArrayOf(0x05, 0x00)

/** A signing time as Go's `asn1.Marshal` writes it: `UTCTime` for 1950 to 2049, else `GeneralizedTime`. */
internal fun derTime(ms: Long): ByteArray {
    val t = java.time.Instant.ofEpochSecond(Math.floorDiv(ms, 1000L)).atOffset(ZoneOffset.UTC)
    val y = t.year
    if (y < 0 || y > 9999) throw InvalidArgumentException("the signing time is outside the years 0 to 9999")
    val rest = "%02d%02d%02d%02d%02dZ".format(t.monthValue, t.dayOfMonth, t.hour, t.minute, t.second)
    return if (y in 1950..2049) {
        derTlv(0x17, ("%02d".format(y % 100) + rest).toByteArray(Charsets.US_ASCII))
    } else {
        derTlv(0x18, ("%04d".format(y) + rest).toByteArray(Charsets.US_ASCII))
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Go's encoding/asn1, for the one place where Go's x509 uses it: RSASSA-PSS parameters of a certificate's signature

/** Go's `encoding/asn1` tag and length, or `null`. Returns the new offset through [next]. */
private class TagLength(val cls: Int, val compound: Boolean, val tag: Int, val length: Int, val next: Int)

private fun goTagAndLength(b: ByteArray, start: Int): TagLength? {
    var off = start
    if (off >= b.size) return null
    var c = u(b[off++])
    val cls = c shr 6
    val compound = c and 0x20 != 0
    var tag = c and 0x1f
    if (tag == 0x1f) {
        var ret = 0L
        var shifted = 0
        while (true) {
            if (off >= b.size) return null
            if (shifted == 5) return null
            ret = ret shl 7
            c = u(b[off])
            if (shifted == 0 && c == 0x80) return null
            ret = ret or (c and 0x7f).toLong()
            off++
            shifted++
            if (c and 0x80 == 0) break
        }
        if (ret > Int.MAX_VALUE) return null
        tag = ret.toInt()
        if (tag < 0x1f) return null
    }
    if (off >= b.size) return null
    c = u(b[off++])
    var length: Int
    if (c and 0x80 == 0) {
        length = c and 0x7f
    } else {
        val n = c and 0x7f
        if (n == 0) return null
        length = 0
        for (i in 0 until n) {
            if (off >= b.size) return null
            if (length >= 1 shl 23) return null
            length = (length shl 8) or u(b[off++])
            if (length == 0) return null
        }
        if (length < 0x80) return null
    }
    return TagLength(cls, compound, tag, length, off)
}

/** Go's `encoding/asn1` reading of a `pkix.AlgorithmIdentifier` at [start] of [b]: OID and the parameters' TLV. */
private class GoAlgorithm(val oid: Oid, val params: ByteArray, val next: Int)

private fun goAlgorithm(b: ByteArray, start: Int): GoAlgorithm? {
    val t = goTagAndLength(b, start) ?: return null
    if (t.cls != 0 || t.tag != 0x10 || !t.compound) return null
    if (t.length > b.size - t.next) return null
    val inner = b.copyOfRange(t.next, t.next + t.length)
    // Algorithm OBJECT IDENTIFIER
    if (inner.isEmpty()) return null
    val o = goTagAndLength(inner, 0) ?: return null
    if (o.cls != 0 || o.tag != 6 || o.compound) return null
    if (o.length > inner.size - o.next) return null
    val oid = goOid(inner.copyOfRange(o.next, o.next + o.length)) ?: return null
    var params = ByteArray(0)
    val off = o.next + o.length
    if (off < inner.size) {
        // Parameters asn1.RawValue `asn1:"optional"`: any element
        val p = goTagAndLength(inner, off) ?: return null
        if (p.length > inner.size - p.next) return null
        params = inner.copyOfRange(off, p.next + p.length)
    }
    return GoAlgorithm(oid, params, t.next + t.length)
}

private fun goOid(b: ByteArray): Oid? {
    if (b.isEmpty()) return null
    var p = 0

    fun base128(): Int? {
        var ret = 0L
        var shifted = 0
        while (p < b.size) {
            if (shifted == 5) return null
            ret = ret shl 7
            val c = u(b[p])
            if (shifted == 0 && c == 0x80) return null
            ret = ret or (c and 0x7f).toLong()
            p++
            shifted++
            if (c and 0x80 == 0) return if (ret > Int.MAX_VALUE) null else ret.toInt()
        }
        return null
    }
    val first = base128() ?: return null
    val parts = ArrayList<Int>()
    if (first < 80) {
        parts.add(first / 40)
        parts.add(first % 40)
    } else {
        parts.add(2)
        parts.add(first - 80)
    }
    while (p < b.size) parts.add(base128() ?: return null)
    return Oid(*parts.toIntArray())
}

/** Go's `encoding/asn1` `parseInt64` of an INTEGER's content. */
private fun goInt64(b: ByteArray): Long? = if (!checkInteger(b) || b.size > 8) null else BigInteger(b).toLong()

/** What Go's x509 reads from RSASSA-PSS parameters. */
internal class GoPssParams(
    val hash: Oid,
    val hashParams: ByteArray,
    val mgf: Oid,
    val mgfHash: Oid,
    val mgfHashParams: ByteArray,
    val saltLength: Long,
    val trailer: Long,
)

/**
 * RSASSA-PSS parameters as Go's x509 reads them with `encoding/asn1.Unmarshal` (`getSignatureAlgorithmFromAI`):
 * hash `[0]`, mask generation `[1]` and salt length `[2]` explicit and required, trailer field `[3]` optional, extra
 * bytes allowed; `null` where it fails.
 */
internal fun goPssParams(der: ByteArray): GoPssParams? {
    val t = goTagAndLength(der, 0) ?: return null
    if (t.cls != 0 || t.tag != 0x10 || !t.compound) return null
    if (t.length > der.size - t.next) return null
    val b = der.copyOfRange(t.next, t.next + t.length)
    var off = 0

    // an explicitly tagged field: the wrapper's header, then the inner element at once (Go does not check the
    // wrapper's length); null for a field that is not there, Malformed for one that is broken
    fun explicit(n: Int): Int? {
        if (off == b.size) return null
        val w = goTagAndLength(b, off) ?: throw Malformed()
        if (w.next == b.size) throw Malformed()
        if (w.cls != 2 || w.tag != n || !(w.length == 0 || w.compound)) return null
        if (w.length == 0) throw Malformed()
        return w.next
    }
    return try {
        val h = goAlgorithm(b, explicit(0) ?: throw Malformed()) ?: throw Malformed()
        off = h.next
        val m = goAlgorithm(b, explicit(1) ?: throw Malformed()) ?: throw Malformed()
        off = m.next
        val saltAt = explicit(2) ?: throw Malformed()
        val s = goTagAndLength(b, saltAt) ?: throw Malformed()
        need(s.cls == 0 && s.tag == 2 && !s.compound && s.length <= b.size - s.next)
        val salt = goInt64(b.copyOfRange(s.next, s.next + s.length)).orBad()
        off = s.next + s.length
        var trailer = 1L
        val trailerAt = explicit(3)
        if (trailerAt != null) {
            val r = goTagAndLength(b, trailerAt) ?: throw Malformed()
            if (r.cls == 0 && r.tag == 2 && !r.compound) {
                need(r.length <= b.size - r.next)
                trailer = goInt64(b.copyOfRange(r.next, r.next + r.length)).orBad()
            }
            // a mismatching inner tag of an optional field takes the default
        }
        // MGF parameters: an AlgorithmIdentifier (the MGF1 hash)
        val mh = goAlgorithm(m.params, 0) ?: throw Malformed()
        GoPssParams(h.oid, h.params, m.oid, mh.oid, mh.params, salt, trailer)
    } catch (_: Malformed) {
        null
    }
}
