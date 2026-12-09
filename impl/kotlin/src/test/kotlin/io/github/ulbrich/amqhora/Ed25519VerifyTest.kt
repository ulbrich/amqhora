package io.github.ulbrich.amqhora

import org.bouncycastle.crypto.params.Ed25519PrivateKeyParameters
import org.bouncycastle.crypto.signers.Ed25519Signer
import java.math.BigInteger
import java.security.MessageDigest
import kotlin.random.Random
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/** [Ed25519Verify] against the slow reference [Ed25519Oracle] on random and edge-case inputs. */
class Ed25519VerifyTest {
    private val random = Random(20261209)
    private val p: BigInteger = BigInteger.ONE.shiftLeft(255).subtract(BigInteger.valueOf(19))

    private fun bytes(n: Int) = random.nextBytes(n)

    private fun le(n: BigInteger): ByteArray {
        val be = n.toByteArray()
        val out = ByteArray(32)
        for (i in 0 until minOf(32, be.size)) out[i] = be[be.size - 1 - i]
        return out
    }

    private class Case(val publicKey: ByteArray, val message: ByteArray, val signature: ByteArray)

    private fun signed(): Case {
        val key = Ed25519PrivateKeyParameters(bytes(32), 0)
        val message = bytes(random.nextInt(0, 100))
        val signer = Ed25519Signer()
        signer.init(true, key)
        signer.update(message, 0, message.size)
        return Case(key.generatePublicKey().encoded, message, signer.generateSignature())
    }

    /** The y of the points of small order with both signs, and their non-canonical forms y + p. */
    private val smallOrderEncodings: List<ByteArray> =
        listOf(
            BigInteger.ZERO,
            BigInteger.ONE,
            BigInteger("2707385501144840649318225287225658788936804267575313519463743609750303402022"),
            BigInteger("55188659117513257062467267217118295137698188065244968500265048394206261417927"),
            p.subtract(BigInteger.ONE),
            p,
            p.add(BigInteger.ONE),
        ).flatMap { y -> listOf(le(y), le(y).also { it[31] = (it[31].toInt() or 0x80).toByte() }) }

    /** Encodings with y >= p: y + p for y below 19, either sign. */
    private fun nonCanonical(): ByteArray {
        val b = le(p.add(BigInteger.valueOf(random.nextLong(0, 19))))
        if (random.nextBoolean()) b[31] = (b[31].toInt() or 0x80).toByte()
        return b
    }

    private fun withS(sig: ByteArray, s: BigInteger): ByteArray = sig.copyOf().also { le(s).copyInto(it, 32) }

    private fun flip(b: ByteArray): ByteArray = b.copyOf().also {
        val bit = random.nextInt(b.size * 8)
        it[bit / 8] = (it[bit / 8].toInt() xor (1 shl (bit % 8))).toByte()
    }

    /** A signature whose A and R may carry components of small order, made with the reference's arithmetic. */
    private fun torsion(t8: Ed25519Oracle.Point): Case {
        val o = Ed25519Oracle
        val l = o.L
        val a = BigInteger(256, java.util.Random(random.nextLong())).mod(l)
        val r = BigInteger(256, java.util.Random(random.nextLong())).mod(l)
        val ja = random.nextInt(0, 8)
        val jr = random.nextInt(0, 8)
        var pa = o.multiply(a, o.BASE)
        if (ja > 0) pa = o.add(pa, o.multiply(BigInteger.valueOf(ja.toLong()), t8))
        var pr = o.multiply(r, o.BASE)
        if (jr > 0) pr = o.add(pr, o.multiply(BigInteger.valueOf(jr.toLong()), t8))
        val publicKey = o.encode(pa)
        val rBytes = o.encode(pr)
        val message = bytes(random.nextInt(0, 40))
        val digest = MessageDigest.getInstance("SHA-512")
        digest.update(rBytes)
        digest.update(publicKey)
        digest.update(message)
        val h = o.number(digest.digest()).mod(l)
        val s = r.add(h.multiply(a)).mod(l)
        return Case(publicKey, message, rBytes + le(s))
    }

    @Test
    fun agreesWithTheReference() {
        val t8 = Ed25519Oracle.decode(smallOrderEncodings[4])!!
        val cases = ArrayList<Case>()
        repeat(600) { cases.add(signed()) }
        repeat(600) {
            val c = signed()
            when (random.nextInt(3)) {
                0 -> cases.add(Case(c.publicKey, c.message, flip(c.signature)))
                1 -> cases.add(Case(flip(c.publicKey), c.message, c.signature))
                else -> cases.add(
                    Case(c.publicKey, if (c.message.isEmpty()) byteArrayOf(0) else flip(c.message), c.signature),
                )
            }
        }
        repeat(300) {
            val c = signed()
            val s = Ed25519Oracle.number(c.signature.copyOfRange(32, 64))
            val big =
                when (random.nextInt(4)) {
                    0 -> s.add(Ed25519Oracle.L)
                    1 -> Ed25519Oracle.L
                    2 -> Ed25519Oracle.L.subtract(BigInteger.ONE)
                    else -> BigInteger.ONE.shiftLeft(256).subtract(BigInteger.ONE)
                }
            cases.add(Case(c.publicKey, c.message, withS(c.signature, big)))
        }
        for (e in smallOrderEncodings) {
            repeat(10) {
                val c = signed()
                cases.add(Case(e, c.message, c.signature))
                cases.add(Case(c.publicKey, c.message, e + c.signature.copyOfRange(32, 64)))
                // s = 0 or 1 with small-order A and R: the equation would hold
                cases.add(
                    Case(
                        e,
                        c.message,
                        smallOrderEncodings.random(random) + withS(c.signature, BigInteger.ZERO).copyOfRange(32, 64),
                    ),
                )
            }
        }
        repeat(300) {
            val c = signed()
            if (random.nextBoolean()) {
                cases.add(Case(nonCanonical(), c.message, c.signature))
            } else {
                cases.add(Case(c.publicKey, c.message, nonCanonical() + c.signature.copyOfRange(32, 64)))
            }
        }
        repeat(300) {
            val c = signed()
            when (random.nextInt(3)) {
                0 -> cases.add(Case(bytes(32), c.message, c.signature))
                1 -> cases.add(Case(c.publicKey, c.message, bytes(32) + c.signature.copyOfRange(32, 64)))
                else -> cases.add(Case(c.publicKey, c.message, bytes(64)))
            }
        }
        repeat(400) { cases.add(torsion(t8)) }
        cases.add(Case(ByteArray(31), ByteArray(0), ByteArray(64)))
        cases.add(Case(ByteArray(32), ByteArray(0), ByteArray(63)))
        var accepted = 0
        var torsionAccepted = 0
        for ((i, c) in cases.withIndex()) {
            val want = Ed25519Oracle.verify(c.publicKey, c.message, c.signature)
            assertEquals(want, Ed25519Verify.verify(c.publicKey, c.message, c.signature), "case $i")
            if (want) accepted++
            if (want && i >= cases.size - 402) torsionAccepted++
        }
        assertTrue(accepted >= 600, "accepted $accepted")
        assertTrue(torsionAccepted in 1..399, "torsion cases accepted: $torsionAccepted")
    }
}
