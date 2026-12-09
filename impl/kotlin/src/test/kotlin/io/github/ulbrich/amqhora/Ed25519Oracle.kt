package io.github.ulbrich.amqhora

import java.math.BigInteger
import java.security.MessageDigest

/**
 * A slow, plain reference for [Ed25519Verify]: the rule of libsodium's `crypto_sign_verify_detached` (decision D3)
 * on [BigInteger] arithmetic, small order decided by multiplying by 8. The tests compare the two, and build
 * signatures with components of small order from its point arithmetic.
 */
internal object Ed25519Oracle {
    private val P: BigInteger = BigInteger.ONE.shiftLeft(255).subtract(BigInteger.valueOf(19))
    val L: BigInteger =
        BigInteger.ONE.shiftLeft(252).add(BigInteger("27742317777372353535851937790883648493"))
    private val D: BigInteger =
        BigInteger.valueOf(-121665).multiply(BigInteger.valueOf(121666).modInverse(P)).mod(P)
    private val TWO_D: BigInteger = D.shiftLeft(1).mod(P)

    /** The square root of -1: 2^((p-1)/4). */
    private val SQRT_M1: BigInteger = BigInteger.TWO.modPow(P.subtract(BigInteger.ONE).shiftRight(2), P)

    /** A point in extended coordinates: x = X/Z, y = Y/Z, xy = T/Z. */
    class Point(val x: BigInteger, val y: BigInteger, val z: BigInteger, val t: BigInteger)

    private val IDENTITY = Point(BigInteger.ZERO, BigInteger.ONE, BigInteger.ONE, BigInteger.ZERO)

    val BASE: Point =
        affine(
            BigInteger("15112221349535400772501151409588531511454012693041857206046113283949847762202"),
            BigInteger("46316835694926478169428394003475163141307993866256225615783033603165251855960"),
        )

    private fun affine(x: BigInteger, y: BigInteger): Point = Point(x, y, BigInteger.ONE, x.multiply(y).mod(P))

    /** The sum of two points (RFC 8032, 5.1.4); complete, so it doubles too. */
    fun add(p: Point, q: Point): Point {
        val a =
            p.y
                .subtract(p.x)
                .multiply(q.y.subtract(q.x))
                .mod(P)
        val b =
            p.y
                .add(p.x)
                .multiply(q.y.add(q.x))
                .mod(P)
        val c =
            p.t
                .multiply(TWO_D)
                .multiply(q.t)
                .mod(P)
        val d =
            p.z
                .shiftLeft(1)
                .multiply(q.z)
                .mod(P)
        val e = b.subtract(a)
        val f = d.subtract(c)
        val g = d.add(c)
        val h = b.add(a)
        return Point(e.multiply(f).mod(P), g.multiply(h).mod(P), f.multiply(g).mod(P), e.multiply(h).mod(P))
    }

    fun multiply(k: BigInteger, p: Point): Point {
        var r = IDENTITY
        for (i in k.bitLength() - 1 downTo 0) {
            r = add(r, r)
            if (k.testBit(i)) r = add(r, p)
        }
        return r
    }

    private fun negate(p: Point): Point = Point(P.subtract(p.x).mod(P), p.y, p.z, P.subtract(p.t).mod(P))

    private fun isIdentity(p: Point): Boolean = p.x.signum() == 0 && p.y
        .subtract(p.z)
        .mod(P)
        .signum() == 0

    /** A little-endian number. */
    fun number(b: ByteArray): BigInteger = BigInteger(1, b.reversedArray())

    /** The canonical encoding of a point: y in little endian, the sign of x in the top bit. */
    fun encode(p: Point): ByteArray {
        val zInv = p.z.modInverse(P)
        val x = p.x.multiply(zInv).mod(P)
        val y = p.y.multiply(zInv).mod(P)
        val be = y.toByteArray()
        val out = ByteArray(32)
        for (i in be.indices) {
            val at = be.size - 1 - i
            if (i < 32) out[i] = be[at]
        }
        if (x.testBit(0)) out[31] = (out[31].toInt() or 0x80).toByte()
        return out
    }

    /**
     * Decodes a point as libsodium and most libraries do: y taken modulo p, and x = 0 accepted with either sign;
     * `null` if no point has that y.
     */
    fun decode(b: ByteArray): Point? {
        val sign = (b[31].toInt() ushr 7) and 1
        val yBytes = b.copyOf()
        yBytes[31] = (yBytes[31].toInt() and 0x7f).toByte()
        val y = number(yBytes).mod(P)
        val yy = y.multiply(y).mod(P)
        val u = yy.subtract(BigInteger.ONE).mod(P)
        val v = D.multiply(yy).add(BigInteger.ONE).mod(P)
        // x = u v^3 (u v^7)^((p-5)/8)
        val v3 = v.modPow(BigInteger.valueOf(3), P)
        val v7 = v3.multiply(v3).multiply(v).mod(P)
        var x =
            u
                .multiply(v3)
                .multiply(u.multiply(v7).mod(P).modPow(P.subtract(BigInteger.valueOf(5)).shiftRight(3), P))
                .mod(P)
        val vxx = v.multiply(x).multiply(x).mod(P)
        if (vxx != u) {
            if (vxx != P.subtract(u).mod(P)) return null
            x = x.multiply(SQRT_M1).mod(P)
        }
        if (x.testBit(0) != (sign == 1)) x = P.subtract(x).mod(P)
        return affine(x, y)
    }

    /** Whether y, the sign bit cleared, is less than p. */
    private fun canonicalY(b: ByteArray): Boolean {
        val y = b.copyOf()
        y[31] = (y[31].toInt() and 0x7f).toByte()
        return number(y) < P
    }

    /** Whether an encoding is of a point of small order (8P is the identity); one that is no point is not. */
    fun smallOrder(b: ByteArray): Boolean {
        var p = decode(b) ?: return false
        repeat(3) { p = add(p, p) }
        return isIdentity(p)
    }

    /** Whether [signature] is a correct Ed25519 signature of [message] by [publicKey] (decision D3). */
    fun verify(publicKey: ByteArray, message: ByteArray, signature: ByteArray): Boolean {
        if (publicKey.size != 32 || signature.size != 64) return false
        val r = signature.copyOfRange(0, 32)
        val s = number(signature.copyOfRange(32, 64))
        if (s >= L) return false
        if (!canonicalY(publicKey) || smallOrder(publicKey) || smallOrder(r)) return false
        val a = decode(publicKey) ?: return false
        val digest = MessageDigest.getInstance("SHA-512")
        digest.update(r)
        digest.update(publicKey)
        digest.update(message)
        val h = number(digest.digest()).mod(L)
        val check = add(multiply(s, BASE), multiply(h, negate(a)))
        return encode(check).contentEquals(r)
    }
}
