package io.github.ulbrich.amqhora

import org.bouncycastle.math.ec.rfc7748.X25519Field
import java.math.BigInteger
import java.security.MessageDigest

/**
 * Ed25519 verification by the rule of libsodium's `crypto_sign_verify_detached` (decision D3), written out so that
 * no library's own leniency decides: `s` below the group order; the public key a canonical encoding (y < p) of a
 * point that is not of small order; R not of small order; and the equation without the cofactor, `[s]B - [h]A`
 * encoded and compared with R byte for byte.
 *
 * Small order is decided as libsodium does, by comparing y (the sign bit cleared) with the y of the eight points of
 * small order, also in their non-canonical forms y + p. The curve arithmetic runs on Bouncy Castle's field
 * ([X25519Field], variable time, which is fine: verification needs no secret). Bouncy Castle's own
 * `Ed25519.verify` is not used: it multiplies the equation by a scalar to halve the doublings, which makes its answer
 * differ from the cofactorless one when A or R has a component of small order.
 */
internal object Ed25519Verify {
    private val P: BigInteger = BigInteger.ONE.shiftLeft(255).subtract(BigInteger.valueOf(19))
    private val L: BigInteger =
        BigInteger.ONE.shiftLeft(252).add(BigInteger("27742317777372353535851937790883648493"))

    /** L in little endian. */
    private val L_BYTES: ByteArray = littleEndian(L)

    /**
     * The y of the points of small order, sign bit cleared, as libsodium's `ge25519_has_small_order` lists them: 0
     * (order 4), 1 (order 1), the two of order 8, p - 1 (order 2), and the non-canonical p and p + 1.
     */
    private val SMALL_ORDER_Y: List<ByteArray> =
        listOf(
            BigInteger.ZERO,
            BigInteger.ONE,
            BigInteger("2707385501144840649318225287225658788936804267575313519463743609750303402022"),
            BigInteger("55188659117513257062467267217118295137698188065244968500265048394206261417927"),
            P.subtract(BigInteger.ONE),
            P,
            P.add(BigInteger.ONE),
        ).map(::littleEndian)

    private fun littleEndian(n: BigInteger): ByteArray {
        val be = n.toByteArray()
        val out = ByteArray(32)
        for (i in 0 until minOf(32, be.size)) out[i] = be[be.size - 1 - i]
        return out
    }

    private fun field(n: BigInteger): IntArray =
        IntArray(X25519Field.SIZE).also { X25519Field.decode(littleEndian(n.mod(P)), 0, it) }

    /** The curve's d = -121665/121666, and 2d. */
    private val D_NUMBER: BigInteger = BigInteger.valueOf(-121665).multiply(BigInteger.valueOf(121666).modInverse(P))
    private val D: IntArray = field(D_NUMBER)
    private val D2: IntArray = field(D_NUMBER.shiftLeft(1))

    /** A point in extended coordinates: x = X/Z, y = Y/Z, xy = T/Z. */
    private class Ext {
        val x = X25519Field.create()
        val y = X25519Field.create()
        val z = X25519Field.create()
        val t = X25519Field.create()
    }

    /** A point ready to be added: Y + X, Y - X, 2Z and 2dT. */
    private class Cached {
        val ypx = X25519Field.create()
        val ymx = X25519Field.create()
        val z2 = X25519Field.create()
        val t2d = X25519Field.create()
    }

    /** Scratch space for the formulas; one per verification. */
    private class Tmp {
        val a = X25519Field.create()
        val b = X25519Field.create()
        val c = X25519Field.create()
        val d = X25519Field.create()
        val e = X25519Field.create()
        val f = X25519Field.create()
        val g = X25519Field.create()
        val h = X25519Field.create()
    }

    private fun setIdentity(p: Ext) {
        X25519Field.zero(p.x)
        X25519Field.one(p.y)
        X25519Field.one(p.z)
        X25519Field.zero(p.t)
    }

    private fun cache(p: Ext, out: Cached) {
        X25519Field.apm(p.y, p.x, out.ypx, out.ymx)
        X25519Field.carry(out.ypx)
        X25519Field.carry(out.ymx)
        X25519Field.add(p.z, p.z, out.z2)
        X25519Field.carry(out.z2)
        X25519Field.mul(p.t, D2, out.t2d)
    }

    /** Sets [p] to 2[p] (RFC 8032, 5.1.4); [withT] says whether T is needed afterwards. */
    private fun double(p: Ext, withT: Boolean, w: Tmp) {
        X25519Field.sqr(p.x, w.a)
        X25519Field.sqr(p.y, w.b)
        X25519Field.sqr(p.z, w.c)
        X25519Field.add(w.c, w.c, w.c)
        X25519Field.add(p.x, p.y, w.e)
        X25519Field.carry(w.e)
        X25519Field.sqr(w.e, w.e)
        X25519Field.apm(w.a, w.b, w.h, w.g) // H = A + B, G = A - B
        X25519Field.sub(w.h, w.e, w.e) // E = H - (X + Y)^2
        X25519Field.add(w.c, w.g, w.f) // F = C + G
        X25519Field.carry(w.e)
        X25519Field.carry(w.f)
        X25519Field.carry(w.g)
        X25519Field.carry(w.h)
        X25519Field.mul(w.e, w.f, p.x)
        X25519Field.mul(w.g, w.h, p.y)
        X25519Field.mul(w.f, w.g, p.z)
        if (withT) X25519Field.mul(w.e, w.h, p.t)
    }

    /** Sets [p] to [p] + [q], or [p] - [q] if [negate] (RFC 8032, 5.1.4); [withT] as for [double]. */
    private fun add(p: Ext, q: Cached, negate: Boolean, withT: Boolean, w: Tmp) {
        X25519Field.apm(p.y, p.x, w.b, w.a) // Y + X, Y - X
        X25519Field.carry(w.a)
        X25519Field.carry(w.b)
        if (negate) {
            X25519Field.mul(w.a, q.ypx, w.a)
            X25519Field.mul(w.b, q.ymx, w.b)
        } else {
            X25519Field.mul(w.a, q.ymx, w.a)
            X25519Field.mul(w.b, q.ypx, w.b)
        }
        X25519Field.mul(p.t, q.t2d, w.c)
        X25519Field.mul(p.z, q.z2, w.d)
        X25519Field.apm(w.b, w.a, w.h, w.e) // H = B + A, E = B - A
        if (negate) {
            X25519Field.apm(w.d, w.c, w.f, w.g) // -C swaps F and G
        } else {
            X25519Field.apm(w.d, w.c, w.g, w.f) // G = D + C, F = D - C
        }
        X25519Field.carry(w.e)
        X25519Field.carry(w.f)
        X25519Field.carry(w.g)
        X25519Field.carry(w.h)
        X25519Field.mul(w.e, w.f, p.x)
        X25519Field.mul(w.g, w.h, p.y)
        X25519Field.mul(w.f, w.g, p.z)
        if (withT) X25519Field.mul(w.e, w.h, p.t)
    }

    /** The odd multiples P, 3P, …, (2n - 1)P of [p]. */
    private fun oddMultiples(p: Ext, n: Int, w: Tmp): Array<Cached> {
        val out = Array(n) { Cached() }
        cache(p, out[0])
        val twice = Ext()
        copy(p, twice)
        double(twice, true, w)
        val twiceCached = Cached()
        cache(twice, twiceCached)
        val acc = Ext()
        copy(p, acc)
        for (i in 1 until n) {
            add(acc, twiceCached, false, true, w)
            cache(acc, out[i])
        }
        return out
    }

    private fun copy(from: Ext, to: Ext) {
        X25519Field.copy(from.x, 0, to.x, 0)
        X25519Field.copy(from.y, 0, to.y, 0)
        X25519Field.copy(from.z, 0, to.z, 0)
        X25519Field.copy(from.t, 0, to.t, 0)
    }

    private const val BASE_WIDTH = 8
    private const val POINT_WIDTH = 5

    /** The odd multiples B, 3B, …, 127B of the base point. */
    private val BASE_TABLE: Array<Cached> =
        Ext().let { b ->
            val x = field(BigInteger("15112221349535400772501151409588531511454012693041857206046113283949847762202"))
            val y = field(BigInteger("46316835694926478169428394003475163141307993866256225615783033603165251855960"))
            X25519Field.copy(x, 0, b.x, 0)
            X25519Field.copy(y, 0, b.y, 0)
            X25519Field.one(b.z)
            X25519Field.mul(x, y, b.t)
            oddMultiples(b, 1 shl (BASE_WIDTH - 2), Tmp())
        }

    /**
     * The width-[width] non-adjacent form of a little-endian scalar below 2^253: digits odd and below 2^(width-1)
     * in magnitude, every [width] consecutive ones at most one of them not zero.
     */
    private fun wnaf(k: ByteArray, width: Int): ByteArray {
        val out = ByteArray(256)
        val bits = IntArray(257)
        for (i in 0 until 256) bits[i] = (k[i ushr 3].toInt() ushr (i and 7)) and 1
        val full = 1 shl width
        val half = 1 shl (width - 1)
        var carry = 0
        var i = 0
        while (i < 256) {
            if (bits[i] + carry == 1) {
                // the next width bits, with what is carried in
                var v = carry
                for (j in 0 until width) if (i + j < 256) v += bits[i + j] shl j
                if (v >= half) {
                    v -= full
                    carry = 1
                } else {
                    carry = 0
                }
                out[i] = v.toByte()
                i += width
            } else {
                // bit plus carry is 0 or 2: no digit; a carry of 1 stays
                carry = (bits[i] + carry) ushr 1
                i++
            }
        }
        return out
    }

    /** Whether the little-endian [k] is below L. */
    private fun belowL(k: ByteArray): Boolean {
        for (i in 31 downTo 0) {
            val a = k[i].toInt() and 0xff
            val b = L_BYTES[i].toInt() and 0xff
            if (a != b) return a < b
        }
        return false
    }

    /** Whether y, the sign bit cleared, is less than p = 2^255 - 19. */
    private fun canonicalY(b: ByteArray): Boolean {
        if ((b[31].toInt() and 0x7f) != 0x7f) return true
        for (i in 30 downTo 1) if (b[i] != 0xff.toByte()) return true
        return (b[0].toInt() and 0xff) < 0xed
    }

    /** Whether y, the sign bit cleared, is that of a point of small order (libsodium's list). */
    private fun smallOrder(b: ByteArray): Boolean = SMALL_ORDER_Y.any { y ->
        var same = (b[31].toInt() and 0x7f) == y[31].toInt()
        var i = 0
        while (same && i < 31) {
            same = b[i] == y[i]
            i++
        }
        same
    }

    /** Decodes the point [b] (y below p) negated, as libsodium's `ge25519_frombytes_negate_vartime`; false if none. */
    private fun decodeNegated(b: ByteArray, out: Ext): Boolean {
        val bytes = b.copyOf()
        val sign = (bytes[31].toInt() ushr 7) and 1
        bytes[31] = (bytes[31].toInt() and 0x7f).toByte()
        X25519Field.decode(bytes, 0, out.y)
        val u = X25519Field.create()
        val v = X25519Field.create()
        X25519Field.sqr(out.y, u)
        X25519Field.mul(D, u, v)
        X25519Field.subOne(u) // y^2 - 1
        X25519Field.addOne(v) // d y^2 + 1
        X25519Field.carry(u)
        X25519Field.carry(v)
        if (!X25519Field.sqrtRatioVar(u, v, out.x)) return false
        X25519Field.normalize(out.x)
        // the sign of -x is the opposite one; x = 0 is accepted with either sign
        if ((out.x[0] and 1) == sign) X25519Field.negate(out.x, out.x)
        X25519Field.normalize(out.x)
        X25519Field.one(out.z)
        X25519Field.mul(out.x, out.y, out.t)
        return true
    }

    /** The canonical encoding of [p]: y in little endian, the sign of x in the top bit. */
    private fun encode(p: Ext): ByteArray {
        val zInv = X25519Field.create()
        X25519Field.invVar(p.z, zInv)
        val x = X25519Field.create()
        val y = X25519Field.create()
        X25519Field.mul(p.x, zInv, x)
        X25519Field.mul(p.y, zInv, y)
        X25519Field.normalize(x)
        X25519Field.normalize(y)
        val out = ByteArray(32)
        X25519Field.encode(y, out, 0)
        val xb = ByteArray(32)
        X25519Field.encode(x, xb, 0)
        if ((xb[0].toInt() and 1) == 1) out[31] = (out[31].toInt() or 0x80).toByte()
        return out
    }

    /** Whether [signature] is a correct Ed25519 signature of [message] by [publicKey] (decision D3). */
    fun verify(publicKey: ByteArray, message: ByteArray, signature: ByteArray): Boolean {
        if (publicKey.size != 32 || signature.size != 64) return false
        val r = signature.copyOfRange(0, 32)
        val s = signature.copyOfRange(32, 64)
        if (!belowL(s)) return false
        if (!canonicalY(publicKey) || smallOrder(publicKey) || smallOrder(r)) return false
        val w = Tmp()
        val minusA = Ext()
        if (!decodeNegated(publicKey, minusA)) return false
        val digest = MessageDigest.getInstance("SHA-512")
        digest.update(r)
        digest.update(publicKey)
        digest.update(message)
        val h = littleEndian(BigInteger(1, digest.digest().reversedArray()).mod(L))
        // [s]B + [h](-A), both scalars in non-adjacent form, sharing the doublings
        val sDigits = wnaf(s, BASE_WIDTH)
        val hDigits = wnaf(h, POINT_WIDTH)
        val aTable = oddMultiples(minusA, 1 shl (POINT_WIDTH - 2), w)
        var top = 255
        while (top >= 0 && sDigits[top].toInt() == 0 && hDigits[top].toInt() == 0) top--
        val acc = Ext()
        setIdentity(acc)
        for (i in top downTo 0) {
            val sd = sDigits[i].toInt()
            val hd = hDigits[i].toInt()
            double(acc, sd != 0 || hd != 0, w)
            if (sd != 0) add(acc, BASE_TABLE[(if (sd > 0) sd else -sd) ushr 1], sd < 0, hd != 0, w)
            if (hd != 0) add(acc, aTable[(if (hd > 0) hd else -hd) ushr 1], hd < 0, false, w)
        }
        return encode(acc).contentEquals(r)
    }
}
