package io.github.ulbrich.amqhora

import java.io.IOException
import java.nio.file.Files
import java.nio.file.Paths
import java.security.KeyFactory
import java.security.PrivateKey
import java.security.cert.X509Certificate
import java.security.spec.PKCS8EncodedKeySpec
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue
import kotlin.test.fail

/** CMS signatures (README 2.10) with the test PKI of spec/fixtures/cms (scripts/cms-fixtures/main.go). */
class CmsTest {
    private fun fixture(path: String): ByteArray = Files.readAllBytes(Paths.get("../../spec/fixtures/cms", path))

    private fun cert(name: String): X509Certificate = certificate(hex(fixture("certs/$name.der")))

    private fun key(name: String): PrivateKey {
        val spec = PKCS8EncodedKeySpec(fixture("keys/$name.pk8"))
        return runCatching { KeyFactory.getInstance("EC").generatePrivate(spec) }
            .getOrElse { KeyFactory.getInstance("RSA").generatePrivate(spec) }
    }

    /** When the fixtures' signer certificates are valid: 2026-01-01. */
    private val fixtureTime = 1767225600000L

    private val file = Id.parse("00000000000000000000000000000001")
    private val version = Id.parse("00000000000000000000000000000065")

    /** A container with the version the fixtures sign: file 1, version 0x65, "hello", as in conformance/cms.json. */
    private fun cmsContainer(): Container {
        val clock = ScriptedClock(1700000000000)
        val ids = ScriptedIds()
        ids.push(Id.parse("ffffffffffffffffffffffffffffffff"))
        ids.push(file)
        ids.push(version)
        for (i in 0 until 200) ids.push(Id.parse("%032x".format(0xc9 + i)))
        val c = Container.createInMemory(CreateOptions(open = OpenOptions(clock = clock, idSource = ids)))
        clock.now += 1000
        c.createFile(Id.ROOT, "a.txt")
        clock.now += 1000
        c.write(file, "hello".toByteArray(), "text/plain")
        return c
    }

    private fun signer(name: String): CmsSigner = KeyCmsSigner(key(name), listOf(cert(name), cert("intermediate")))

    @Test
    fun keySigner() {
        val inter = cert("intermediate")
        val root = cert("root")
        for ((name, alg) in listOf(
            "signer-p256" to CmsAlgorithm.ECDSA_SHA256,
            "signer-rsa" to CmsAlgorithm.RSA_PSS_SHA256,
        )) {
            cmsContainer().use { c ->
                val leaf = cert(name)
                val s = KeyCmsSigner(key(name), listOf(leaf, inter))
                assertEquals(alg, s.algorithm())
                val sid = c.signVersionCms(file, version, s, "Jane", CmsSignOptions(signingTime = fixtureTime))
                val got = c.verifyWith(sid, VerifyOptions(listOf(root), fixtureTime))
                assertEquals(SignatureStatus.VALID, got.status, name)
                assertEquals(leaf, got.signer)
                assertEquals(listOf(leaf, inter, root), got.chain)
                assertSame(root, got.chain[2], "the anchor is the caller's")
                assertEquals(fixtureTime, got.signingTime)
                assertNull(got.timestamp)
                assertEquals(fixtureTime, got.validatedAt)
                // without anchors nothing is trusted
                assertEquals(SignatureStatus.UNTRUSTED, c.verify(sid))
                val g = c.signatures().single()
                assertEquals(Scheme.CMS, g.scheme)
                assertNull(g.publicKey)
            }
        }
        // a first certificate that is not the key's
        assertFailsWith<InvalidArgumentException> { KeyCmsSigner(key("signer-p256"), listOf(cert("signer-rsa"))) }
        assertFailsWith<InvalidArgumentException> { KeyCmsSigner(key("signer-p256"), emptyList()) }
    }

    /** An external signer that fails or returns a wrong signature. */
    private class FailingSigner(
        val certs: List<X509Certificate>,
        val alg: CmsAlgorithm,
        val raw: ByteArray = byteArrayOf(1),
        val error: Exception? = null,
    ) : CmsSigner {
        override fun certificates() = certs

        override fun algorithm() = alg

        override fun signCms(signedAttributes: ByteArray): ByteArray = error?.let { throw it } ?: raw
    }

    // A signer that fails, returns a wrong signature, or does not fit the profile leaves the container as it was.
    @Test
    fun aFailingSignerChangesNothing() {
        cmsContainer().use { c ->
            val leaf = cert("signer-p256")
            val inter = cert("intermediate")
            val pair = listOf(leaf, inter)
            val refused = IllegalStateException("the card was removed")
            val nine =
                listOf(leaf, inter) +
                    listOf("root", "tsa", "tsa-root", "long-1", "long-2", "long-3", "long-4").map { cert(it) }
            val before = c.dump()
            val cases =
                mapOf(
                    "signer fails" to FailingSigner(pair, CmsAlgorithm.ECDSA_SHA256, error = refused),
                    "wrong signature" to
                        FailingSigner(pair, CmsAlgorithm.ECDSA_SHA256, unhex("3006020101020101")),
                    "no certificates" to FailingSigner(emptyList(), CmsAlgorithm.ECDSA_SHA256),
                    "RSA algorithm for EC" to FailingSigner(pair, CmsAlgorithm.RSA_PSS_SHA256),
                    "9 certificates" to FailingSigner(nine, CmsAlgorithm.ECDSA_SHA256),
                    "a certificate twice" to FailingSigner(listOf(leaf, inter, inter), CmsAlgorithm.ECDSA_SHA256),
                )
            for ((name, s) in cases) {
                for (sign in listOf({ c.signVersionCms(file, version, s) }, { c.signContainerCms(s) })) {
                    val e =
                        try {
                            sign()
                            fail("$name: signing succeeds")
                        } catch (e: Exception) {
                            e
                        }
                    if (name ==
                        "signer fails"
                    ) {
                        assertSame(refused, e, name)
                    } else {
                        assertTrue(e is InvalidArgumentException, "$name: $e")
                    }
                }
            }
            assertEquals(before, c.dump(), "a failed signing changed the container")
        }
    }

    // A SignedData another program wrote: limits and damage give codes, never another exception; a timestamp shows in
    // the result.
    @Test
    fun verifyStored() {
        cmsContainer().use { c ->
            val anchors = VerifyOptions(listOf(cert("root"), cert("tsa-root")), fixtureTime)
            val store = { der: ByteArray -> c.storeCms(file, version, der, "") }
            val ts = store(fixture("signatures/timestamped.der"))
            val got = c.verifyWith(ts, anchors)
            val genTime = 1717200000000L // 2024-06-01
            assertEquals(SignatureStatus.VALID, got.status)
            assertEquals(genTime, got.timestamp)
            assertEquals(genTime, got.validatedAt)
            assertEquals(2, got.tsaChain.size)
            assertTrue(
                got.tsaChain[0].subjectX500Principal.name.contains("CN=Amqhora Test tsa"),
                got.tsaChain[0].subjectX500Principal.name,
            )
            // anchors without a time are the caller's mistake, not a code
            assertFailsWith<InvalidArgumentException> { c.verifyWith(ts, VerifyOptions(anchors.anchors)) }
            val p256 = fixture("signatures/p256.der")
            val damaged =
                mapOf(
                    "empty" to ByteArray(0),
                    "one byte" to byteArrayOf(0x30),
                    "garbage" to "not DER at all".toByteArray(),
                    "trailing bytes" to p256 + byteArrayOf(0),
                    "65537 zeros" to ByteArray(65537),
                    "a cut length" to p256.copyOf(4),
                    // the outer length in four bytes, the first zero: not minimal
                    "non-minimal length" to byteArrayOf(0x30, 0x83.toByte(), 0x00) + p256.copyOfRange(2, p256.size),
                    "indefinite length" to
                        byteArrayOf(0x30, 0x80.toByte()) + p256.copyOfRange(4, p256.size) + byteArrayOf(0, 0),
                )
            for ((name, der) in damaged) {
                val id = store(der)
                assertCode(Code.CORRUPT, name) { c.verifyWith(id, anchors) }
            }
            // every prefix of a valid SignedData is damaged
            for (n in 0 until p256.size step 7) {
                val id = store(p256.copyOf(n))
                assertCode(Code.CORRUPT, "prefix of $n bytes") { c.verifyWith(id, anchors) }
            }
        }
    }

    // The limits: 8 certificates, 65,536 bytes and a path of 6, each and one more.
    @Test
    fun limits() {
        cmsContainer().use { c ->
            val anchors = VerifyOptions(listOf(cert("root"), cert("tsa-root")), fixtureTime)

            fun verify(name: String) =
                c.verifyWith(c.storeCms(file, version, fixture("signatures/$name.der"), ""), anchors)
            assertEquals(SignatureStatus.VALID, verify("certs-8").status)
            assertCode(Code.CORRUPT) { verify("certs-9") }
            assertEquals(65536, fixture("signatures/size-65536.der").size)
            assertEquals(SignatureStatus.VALID, verify("size-65536").status)
            assertCode(Code.CORRUPT) { verify("size-65537") }
            val six = verify("chain-6")
            assertEquals(SignatureStatus.VALID, six.status)
            assertEquals(6, six.chain.size)
            val seven = verify("chain-7")
            assertEquals(SignatureStatus.UNTRUSTED, seven.status)
            assertEquals(6, seven.chain.size, "the path as far as it was built")
        }
    }

    /** Runs [during] before signing, as a slow card or a remote service would. */
    private class BlockingSigner(val inner: CmsSigner, val during: () -> Unit) : CmsSigner by inner {
        override fun signCms(signedAttributes: ByteArray): ByteArray {
            during()
            return inner.signCms(signedAttributes)
        }
    }

    // The signer runs without the write lock: another connection can write meanwhile. A change in between that fails a
    // check of signing fails it.
    @Test
    fun theSignerRunsWithoutTheWriteLock() {
        val (c, path) = testContainer()
        c.use {
            val f = c.createFile(Id.ROOT, "a.txt")
            val v = c.write(f, "hello".toByteArray(), "text/plain")
            c.setKeepCopies(f, null)
            open(path).use { other ->
                val key = signer("signer-p256")
                c.signVersionCms(f, v, BlockingSigner(key) { other.setProperty("k", "v") })
                assertEquals("v", c.property("k"))
                // the version goes to the trash while the signer runs: the second pass fails
                val s =
                    BlockingSigner(key) {
                        other.write(f, "newer".toByteArray(), "text/plain")
                        other.softDeleteVersion(f, v)
                    }
                val before = c.signatures().size
                assertCode(Code.IN_TRASH) { c.signVersionCms(f, v, s) }
                assertEquals(before, c.signatures().size, "the signature was stored")
                // the container changes while it is signed: what was signed is out of date
                val changing = BlockingSigner(key) { other.write(f, "newest".toByteArray(), "text/plain") }
                assertFailsWith<ChangedWhileSigningException> { c.signContainerCms(changing) }
                assertEquals(before, c.signatures().size, "the signature was stored")
            }
        }
    }

    // Ed25519 signs in two passes too.
    @Test
    fun ed25519SignsWithoutTheWriteLock() {
        val (c, path) = testContainer()
        c.use {
            val f = c.createFile(Id.ROOT, "a.txt")
            val v = c.write(f, "hello".toByteArray(), "text/plain")
            open(path).use { other ->
                val key = SigningKey.generate()
                val slow =
                    object : Ed25519Signer {
                        override fun publicKey(): ByteArray = key.publicKey()

                        override fun sign(message: ByteArray): ByteArray {
                            other.setProperty("k", "v")
                            return key.sign(message)
                        }
                    }
                val sid = c.signVersion(f, v, slow)
                assertEquals(SignatureStatus.VALID, c.verify(sid))
                assertEquals("v", c.property("k"))
            }
        }
    }

    // A timestamper that fails fails the signing, and nothing changes; it gets the imprint with the signature's hash.
    @Test
    fun aFailingTimestamperChangesNothing() {
        cmsContainer().use { c ->
            val down = IllegalStateException("the TSA is down")
            var asked: ByteArray? = null
            val options =
                CmsSignOptions(
                    timestamper = { imprint, hash ->
                        asked = imprint
                        assertEquals(CmsHash.SHA256, hash)
                        throw down
                    },
                )
            val before = c.dump()
            val e =
                assertFailsWith<IllegalStateException> {
                    c.signVersionCms(file, version, signer("signer-p256"), "", options)
                }
            assertSame(down, e)
            // an I/O error is a StorageException, as everywhere in this library
            val io = IOException("no network")
            val e2 = assertFailsWith<StorageException> {
                c.signVersionCms(
                    file,
                    version,
                    signer("signer-p256"),
                    "",
                    CmsSignOptions(timestamper = {
                        _,
                        _,
                        ->
                        throw io
                    }),
                )
            }
            assertSame(io, e2.cause)
            assertEquals(32, asked?.size)
            assertEquals(before, c.dump(), "a failed timestamp changed the container")
            // a token that is not one: INVALID_TIMESTAMP, and nothing changes
            val garbage = CmsSignOptions(timestamper = { _, _ -> byteArrayOf(0x30, 0x00) })
            assertCode(Code.INVALID_TIMESTAMP) { c.signVersionCms(file, version, signer("signer-p256"), "", garbage) }
            assertEquals(before, c.dump())
            // TSA anchors without a time
            assertFailsWith<InvalidArgumentException> {
                c.signContainerCms(
                    signer("signer-p256"),
                    "",
                    CmsSignOptions(timestamper = options.timestamper, tsaAnchors = listOf(cert("tsa-root"))),
                )
            }
        }
    }

    // Times as cryptobyte reads them: only the canonical spelling.
    @Test
    fun strictTimes() {
        fun utc(s: String) = Der(derTlv(0x17, s.toByteArray())).readUtcTime()

        fun gen(s: String) = Der(derTlv(0x18, s.toByteArray())).readGeneralizedTime()
        assertEquals(1767225600000L, utc("260101000000Z"))
        assertEquals(1767225600000L, utc("2601010000Z"))
        assertEquals(-631152000000L, utc("500101000000Z"), "50 is 1950")
        assertEquals(1767225600000L, gen("20260101000000Z"))
        assertEquals(1767225600000L - 3600000L, gen("20260101000000+0100"))
        for (bad in listOf(
            "20260101000000+0000",
            "20260101000000.5Z",
            "20260230000000Z",
            "20260101240000Z",
            "2026010100000Z",
        )) {
            assertNull(gen(bad), bad)
        }
        assertNull(utc("260101000060Z"))
    }
}
