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
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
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
            // an I/O error of the signer is passed on unchanged too, not as a StorageException
            val unplugged = IOException("the card reader was unplugged")
            val nine =
                listOf(leaf, inter) +
                    listOf("root", "tsa", "tsa-root", "long-1", "long-2", "long-3", "long-4").map { cert(it) }
            val before = c.dump()
            val cases =
                mapOf(
                    "signer fails" to FailingSigner(pair, CmsAlgorithm.ECDSA_SHA256, error = refused),
                    "signer fails with I/O" to FailingSigner(pair, CmsAlgorithm.ECDSA_SHA256, error = unplugged),
                    "wrong signature" to
                        FailingSigner(pair, CmsAlgorithm.ECDSA_SHA256, unhex("3006020101020101")),
                    "no certificates" to FailingSigner(emptyList(), CmsAlgorithm.ECDSA_SHA256),
                    "RSA algorithm for EC" to FailingSigner(pair, CmsAlgorithm.RSA_PSS_SHA256),
                    "9 certificates" to FailingSigner(nine, CmsAlgorithm.ECDSA_SHA256),
                    "a certificate twice" to FailingSigner(listOf(leaf, inter, inter), CmsAlgorithm.ECDSA_SHA256),
                    "a certificate outside the profile" to
                        FailingSigner(listOf(leaf, inter, cert("other-p521")), CmsAlgorithm.ECDSA_SHA256),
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
                    if (name == "signer fails") {
                        assertSame(refused, e, name)
                    } else if (name == "signer fails with I/O") {
                        assertSame(unplugged, e, name)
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
            // an I/O error of the caller's timestamper is passed on unchanged too
            val io = IOException("no network")
            val e2 = assertFailsWith<IOException> {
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
            assertSame(io, e2)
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

    /** The elements of a certificate's tbsCertificate, its signatureAlgorithm and its signatureValue. */
    private fun split(cert: ByteArray): Triple<MutableList<ByteArray>, ByteArray, ByteArray> {
        val c = Der(cert).read(0x30)!!
        val tbs = c.read(0x30)!!
        val parts = ArrayList<ByteArray>()
        while (!tbs.isEmpty) parts.add(tbs.readAnyElement()!!.bytes())
        return Triple(parts, c.readAnyElement()!!.bytes(), c.readAnyElement()!!.bytes())
    }

    /** [cert] with its tbsCertificate edited; the signature is not made again. */
    private fun edited(cert: ByteArray, edit: (MutableList<ByteArray>) -> Unit): ByteArray {
        val (parts, alg, sig) = split(cert)
        edit(parts)
        return derSeq(derSeq(*parts.toTypedArray()), alg, sig)
    }

    private fun utc(s: String) = derTlv(0x17, s.toByteArray())

    private fun gen(s: String) = derTlv(0x18, s.toByteArray())

    private fun ext(oid: Oid, value: ByteArray, critical: Boolean = false): ByteArray =
        derSeq(oid.der(), if (critical) byteArrayOf(1, 1, -1) else ByteArray(0), derOctets(value))

    private fun withExtensions(vararg e: ByteArray): (MutableList<ByteArray>) -> Unit = {
        it[7] =
            derTlv(0xa3, derSeq(*e))
    }

    // The certificate profile (README 2.10): what does not decode, and what decodes but is outside the profile.
    @Test
    fun certificateProfile() {
        val root = fixture("certs/root.der")
        val p = parseCertificate(root)
        assertNotNull(p)
        assertTrue(p.inProfile)
        assertEquals(1577836800000L, p.notBefore)
        assertEquals(2208988800000L, p.notAfter)
        val bc = Oid(2, 5, 29, 19)
        val hugeArc = byteArrayOf(0x2a) + ByteArray(9) { -1 } + byteArrayOf(0x7f)
        val doesNotDecode =
            mapOf(
                "trailing byte" to root + byteArrayOf(0),
                "trailing in the version" to edited(root) { it[0] = derTlv(0xa0, derInt(2), derInt(2)) },
                "UTCTime without seconds" to edited(root) { it[4] = derSeq(utc("2001010000Z"), utc("400101000000Z")) },
                "UTCTime with an offset" to
                    edited(root) { it[4] = derSeq(utc("200101000000+0100"), utc("400101000000Z")) },
                "GeneralizedTime with a fraction" to
                    edited(root) { it[4] = derSeq(gen("20200101000000.5Z"), utc("400101000000Z")) },
                "GeneralizedTime with an offset" to
                    edited(root) { it[4] = derSeq(gen("20200101000000+0100"), utc("400101000000Z")) },
                "30 February" to edited(root) { it[4] = derSeq(utc("200230000000Z"), utc("400101000000Z")) },
                "29 February 2100" to edited(root) { it[4] = derSeq(gen("21000229000000Z"), utc("400101000000Z")) },
                "hour 24" to edited(root) { it[4] = derSeq(utc("200101240000Z"), utc("400101000000Z")) },
                "second 60" to edited(root) { it[4] = derSeq(utc("200101000060Z"), utc("400101000000Z")) },
                "a third time" to
                    edited(root) { it[4] = derSeq(utc("200101000000Z"), utc("400101000000Z"), utc("400101000000Z")) },
                "no extension" to edited(root) { it[7] = derTlv(0xa3, derSeq()) },
                "an OID with 0x80" to
                    edited(
                        root,
                        withExtensions(derSeq(derTlv(6, byteArrayOf(0x80.toByte(), 1)), derOctets(ByteArray(0)))),
                    ),
                "an OID cut" to
                    edited(
                        root,
                        withExtensions(derSeq(derTlv(6, byteArrayOf(0x55, 0x81.toByte())), derOctets(ByteArray(0)))),
                    ),
                "two parameters" to
                    edited(root) { it[2] = derSeq(Oid(1, 2, 840, 10045, 4, 3, 2).der(), DER_NULL, DER_NULL) },
                "something after the extensions" to edited(root) { it.add(derInt(1)) },
                "a constructed issuerUniqueID" to edited(root) { it.add(7, derTlv(0xa1, derInt(1))) },
            )
        for ((name, der) in doesNotDecode) assertNull(parseCertificate(der), name)
        val outside =
            mapOf(
                "explicit version 0 (v1)" to edited(root) { it[0] = derTlv(0xa0, derInt(0)) },
                "no version (v1)" to edited(root) { it.removeAt(0) },
                "version 3 (v4)" to edited(root) { it[0] = derTlv(0xa0, derInt(3)) },
                "serial 0" to edited(root) { it[1] = derInt(0) },
                "serial of 21 octets" to edited(root) { it[1] = derTlv(2, ByteArray(21) { 1 }) },
                "issuerUniqueID" to edited(root) { it.add(7, derTlv(0x81, byteArrayOf(0))) },
                "subjectUniqueID" to edited(root) { it.add(7, derTlv(0x82, byteArrayOf(0))) },
                "an extension twice" to
                    edited(
                        root,
                        withExtensions(ext(bc, derSeq(byteArrayOf(1, 1, -1))), ext(bc, derSeq(byteArrayOf(1, 1, -1)))),
                    ),
                "negative path length" to
                    edited(root, withExtensions(ext(bc, derSeq(byteArrayOf(1, 1, -1), derInt(-1))))),
                "path length 2^31" to edited(root, withExtensions(ext(bc, derSeq(derInt(1L shl 31))))),
                "basic constraints with something after" to
                    edited(root, withExtensions(ext(bc, derSeq(byteArrayOf(1, 1, -1)) + byteArrayOf(5, 0)))),
                "key usage not a BIT STRING" to
                    edited(root, withExtensions(ext(Oid(2, 5, 29, 15), derOctets(byteArrayOf(1))))),
                "empty extended key usage" to edited(root, withExtensions(ext(Oid(2, 5, 29, 37), derSeq()))),
                "another signatureAlgorithm" to
                    edited(root) { it[2] = derSeq(Oid(1, 2, 840, 10045, 4, 3, 3).der()) },
                "ECDSA with parameters" to
                    edited(root) { it[2] = derSeq(Oid(1, 2, 840, 10045, 4, 3, 2).der(), DER_NULL) },
                "SHA-1" to edited(root) { it[2] = derSeq(Oid(1, 2, 840, 10045, 4, 1).der()) },
                "a P-521 key" to fixture("certs/other-p521.der"),
                "an Ed25519 key" to fixture("certs/other-ed25519.der"),
                "an RSA-1024 key" to fixture("certs/other-rsa-1024.der"),
                "version 1 (v2)" to edited(root) { it[0] = derTlv(0xa0, derInt(1)) },
            )
        for ((name, der) in outside) {
            val c = parseCertificate(der)
            assertNotNull(c, name)
            assertFalse(c.inProfile, name)
        }
        for (name in listOf("other-p521", "other-ed25519", "other-rsa-1024")) {
            assertNull(parseCertificate(fixture("certs/$name.der"))!!.publicKey, name)
        }
        val inside =
            mapOf(
                "an unknown extension that is not DER" to
                    edited(root, withExtensions(ext(Oid(1, 2, 3), byteArrayOf(0x30, 0x80.toByte())))),
                "a SAN that is not DER" to edited(root, withExtensions(ext(Oid(2, 5, 29, 17), byteArrayOf(0x30)))),
                "an empty key usage" to edited(root, withExtensions(ext(Oid(2, 5, 29, 15), byteArrayOf(3, 1, 0)))),
                "an OID with an arc of 70 bits" to
                    edited(root, withExtensions(derSeq(derTlv(6, hugeArc), derOctets(ByteArray(0))))),
                "serial of 20 octets" to edited(root) { it[1] = derTlv(2, ByteArray(20) { 1 }) },
                "leap days" to edited(root) { it[4] = derSeq(utc("520229000000Z"), gen("20000229235959Z")) },
            )
        for ((name, der) in inside) {
            val c = parseCertificate(der)
            assertNotNull(c, name)
            assertTrue(c.inProfile, name)
        }
        val leap = parseCertificate(edited(root) { it[4] = derSeq(utc("491231235959Z"), gen("20000229235959Z")) })!!
        assertEquals(2524607999000L, leap.notBefore, "49 is 2049")
        assertEquals(951868799000L, leap.notAfter)
        assertEquals(
            -631152000000L,
            parseCertificate(
                edited(root) {
                    it[4] =
                        derSeq(utc("500101000000Z"), utc("500101000000Z"))
                },
            )!!.notBefore,
        )
    }

    // The caller's anchors need only decode: of an anchor only subject and key count, and one whose key is outside the
    // profile issues nothing.
    @Test
    fun anchorsOutsideTheProfile() {
        cmsContainer().use { c ->
            val sid = c.storeCms(file, version, fixture("signatures/p256.der"), "")
            val root = fixture("certs/root.der")
            val negative = certificate(hex(edited(root) { it[1] = derInt(-1) }))
            assertFalse(parseCertificate(negative.encoded)!!.inProfile)
            assertEquals(SignatureStatus.VALID, c.verifyWith(sid, VerifyOptions(listOf(negative), fixtureTime)).status)
            val p521Key = split(fixture("certs/other-p521.der")).first[6]
            val weak = certificate(hex(edited(root) { it[6] = p521Key }))
            assertNull(parseCertificate(weak.encoded)!!.publicKey)
            assertEquals(SignatureStatus.UNTRUSTED, c.verifyWith(sid, VerifyOptions(listOf(weak), fixtureTime)).status)
            assertEquals(
                SignatureStatus.VALID,
                c.verifyWith(sid, VerifyOptions(listOf(weak, cert("root")), fixtureTime)).status,
            )
        }
    }
}
