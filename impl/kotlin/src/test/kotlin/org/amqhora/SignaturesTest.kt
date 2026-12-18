package org.amqhora

import java.io.IOException
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Signing and verifying, and previews. */
class SignaturesTest {
    private fun key(): SigningKey = SigningKey.generate()

    @Test
    fun signAndVerify() {
        val key = key()
        val (c, _) = testContainer()
        c.use {
            val file = c.createFile(Id.ROOT, "a.txt")
            val v = c.write(file, "hello".toByteArray(), VersionOptions(mediaType = "text/plain"))
            val sig = c.signatures.signVersion(file, v, key, "Jane")
            val whole = c.signatures.signContainer(key)
            for (id in listOf(sig, whole)) assertEquals(SignatureStatus.VALID, c.signatures.verify(id), "$id")
            val all = c.signatures.all()
            assertEquals(2, all.size)
            assertEquals("Jane", all[0].signer)
            assertNull(all[1].version)
            assertNull(all[1].signer)
            assertContentEquals(key.publicKey(), all[0].publicKey)
            val ofV = c.signatures.ofVersion(v)
            assertTrue(ofV.size == 1 && ofV[0].id == sig, "$ofV")
            assertCode(Code.NOT_FOUND) { c.signatures.ofVersion(Id.ROOT) }
            c.write(file, "changed".toByteArray(), VersionOptions(mediaType = "text/plain"))
            assertEquals(SignatureStatus.CHANGED, c.signatures.verify(whole))
            assertEquals(SignatureStatus.VALID, c.signatures.verify(sig))
            assertEquals("1", c.version(v).label, "a signed version is never pruned")
            assertCode(Code.NOT_FOUND) { c.signatures.verify(Id.ROOT) }
        }
    }

    @Test
    fun signatureChecks() {
        val key = key()
        val (c, _) = testContainer()
        c.use {
            val file = c.createFile(Id.ROOT, "a.txt")
            val v = c.write(file, "hello".toByteArray(), VersionOptions(mediaType = "text/plain"))
            assertCode(Code.INVALID_TEXT) { c.signatures.signVersion(file, v, key, "x".repeat(1025)) }
            assertCode(Code.INVALID_TEXT) { c.signatures.signContainer(key, "x".repeat(1025)) }
            assertCode(Code.INVALID_TEXT) { c.signatures.signContainer(key, "\ud800") }
            assertCode(Code.NOT_A_FILE) { c.signatures.signVersion(Id.ROOT, v, key) }
            assertCode(Code.NOT_FOUND) { c.signatures.signVersion(file, Id.ROOT, key) }
            c.setKeepCopies(file, null)
            c.write(file, "two".toByteArray(), VersionOptions(mediaType = "text/plain"))
            c.trash.deleteVersion(file, v)
            assertCode(Code.IN_TRASH) { c.signatures.signVersion(file, v, key) }
            assertCode(Code.IN_TRASH) { c.signatures.signVersion(file, v, key, "x".repeat(1024)) }
        }
    }

    /** A key whose signing fails, e.g. a token that was unplugged. */
    private object Unplugged : Ed25519Signer {
        override fun publicKey(): ByteArray = ByteArray(32)

        override fun sign(message: ByteArray): ByteArray = throw IOException("unplugged")
    }

    // The key's error is passed on, and nothing is written.
    @Test
    fun aFailingKeyWritesNothing() {
        val (c, _) = testContainer()
        c.use {
            val before = c.maintenance.dump()
            val e = assertFailsWith<IOException> { c.signatures.signContainer(Unplugged) }
            assertEquals("unplugged", e.message)
            assertEquals(before, c.maintenance.dump())
        }
    }

    // A signer whose signature does not verify with its own public key stores nothing.
    @Test
    fun aSignatureThatDoesNotVerifyIsNotStored() {
        val right = key()
        val wrong = SigningKey.fromSeed(ByteArray(32) { 9 })
        val mixed =
            object : Ed25519Signer {
                override fun publicKey(): ByteArray = right.publicKey()

                override fun sign(message: ByteArray): ByteArray = wrong.sign(message)
            }
        val (c, _) = testContainer()
        c.use {
            val file = c.createFile(Id.ROOT, "a.txt")
            val v = c.write(file, "hello".toByteArray(), VersionOptions(mediaType = "text/plain"))
            val before = c.maintenance.dump()
            assertFailsWith<InvalidArgumentException> { c.signatures.signContainer(mixed) }
            assertFailsWith<InvalidArgumentException> { c.signatures.signVersion(file, v, mixed) }
            assertEquals(before, c.maintenance.dump())
            assertEquals(SignatureStatus.VALID, c.signatures.verify(c.signatures.signVersion(file, v, right)))
        }
    }

    // A forged signature or payload is invalid. (Version metadata cannot change: the schema's triggers forbid it.)
    @Test
    fun tamperedSignatures() {
        val key = key()
        val path = tempPath("x.amqhora")
        val (sig, whole) =
            Container.create(path).use { c ->
                val file = c.createFile(Id.ROOT, "a.txt")
                val v = c.write(file, "hello".toByteArray(), VersionOptions(mediaType = "text/plain"))
                c.signatures.signVersion(file, v, key) to c.signatures.signContainer(key)
            }
        rawSql(path, "UPDATE signatures SET signature = zeroblob(64) WHERE scope = 'container'")
        open(path).use { assertEquals(SignatureStatus.INVALID, it.signatures.verify(whole), "forged signature") }
        rawSql(
            path,
            "UPDATE signatures SET payload = CAST(replace(CAST(payload AS TEXT), 'text/plain', 'text/html') AS BLOB) " +
                "WHERE scope = 'version'",
        )
        open(path).use { assertEquals(SignatureStatus.INVALID, it.signatures.verify(sig), "changed payload") }
    }

    // In the dump, a signature without a public key (scheme cms keeps it in the signature) has public_key null;
    // verifying it needs a newer library.
    @Test
    fun aCmsSignature() {
        val path = tempPath("c.amqhora")
        createClosed(path)
        rawSql(
            path,
            "INSERT INTO signatures (id, scope, scheme, payload, signature, created_at) " +
                "VALUES (x'0190000000007000800000000000000a', 'container', 'cms', x'7b7d', x'00', 0)",
        )
        open(path).use { c ->
            val d = c.maintenance.dump()
            assertEquals(1, d.signatures.size)
            assertTrue(d.toJson().contains("\"public_key\":null"), d.toJson())
            assertCode(Code.UNSUPPORTED_VERSION) { c.signatures.verify(Id.parse("0190000000007000800000000000000a")) }
        }
    }

    // The payload of a sealed version has MACs of its comment and author, which need the key to sign and to verify.
    @Test
    fun sealedVersionsSignMacs() {
        val key = key()
        val c = Container.createInMemory(cheap(4 shl 20))
        c.encryption.addPassword("pw")
        val f = c.createFile(Id.ROOT, "f")
        val v = c.write(
            f,
            "x".toByteArray(),
            VersionOptions(mediaType = "text/plain", sealing = Sealing.SEALED, comment = "secret note"),
        )
        val sig = c.signatures.signVersion(f, v, key)
        val payload = String(c.signatures.all()[0].payload, Charsets.UTF_8)
        assertTrue(payload.contains("\"comment_mac\":\"") && !payload.contains("secret note"), payload)
        c.encryption.lock()
        assertCode(Code.LOCKED) { c.signatures.verify(sig) }
        assertCode(Code.LOCKED) { c.signatures.signVersion(f, v, key) }
        // without a comment or author, no key is needed
        c.encryption.unlock("pw")
        val w = c.write(f, "y".toByteArray(), VersionOptions(mediaType = "text/plain", sealing = Sealing.SEALED))
        c.encryption.lock()
        val sig2 = c.signatures.signVersion(f, w, key)
        assertEquals(SignatureStatus.VALID, c.signatures.verify(sig2))
    }

    // The dump keeps a signature's payload as its exact bytes: a damaged one that is not UTF-8 is not turned into
    // replacement characters, and the JSON shows it as hex.
    @Test
    fun dumpShowsAPayloadThatIsNotUtf8WithReplacementCharacters() {
        val c = Container.createInMemory()
        val f = c.createFile(Id.ROOT, "f")
        val v = c.write(f, "x".toByteArray(), VersionOptions(mediaType = "text/plain"))
        val sig = c.signatures.signVersion(f, v, SigningKey.fromSeed(ByteArray(32) { 5 }))
        val good = c.maintenance.dump().signatures[0].payload
        assertEquals('{'.code.toByte(), good[0])
        assertTrue(c.maintenance.dump().toJson().contains(jsonString(String(good, Charsets.UTF_8))))
        c.locked { it.execute("UPDATE signatures SET payload = x'7bff7d' WHERE id = ?", sig) }
        val dump = c.maintenance.dump()
        assertContentEquals(byteArrayOf(0x7b, 0xff.toByte(), 0x7d), dump.signatures[0].payload)
        // decision G2: U+FFFD for each invalid sequence, as Go and Dart dump it
        assertTrue(dump.toJson().contains("\"payload\":\"{\uFFFD}\""), dump.toJson())
    }

    // The lossy decoding of the dump: one U+FFFD per maximal invalid subsequence, as Dart's allowMalformed and Rust's
    // from_utf8_lossy decode (the JDK's decoder gives one U+FFFD for ED A0 80).
    @Test
    fun lossyUtf8() {
        for ((hex, want) in listOf(
            "ff" to "R",
            "e28241" to "RA",
            "f09f98" to "R",
            "eda080" to "RRR",
            "c0af" to "RR",
            "f4908080" to "RRRR",
            "7be282ac41f09f988000" to "{\u20acA\ud83d\ude00\u0000",
        )) {
            assertEquals(want, decodeUtf8Lossy(unhex(hex)).replace('\uFFFD', 'R'), hex)
        }
    }

    private fun jsonString(s: String): String = "\"" + s.replace("\\", "\\\\").replace("\"", "\\\"") + "\""

    @Test
    fun signingKeys() {
        assertFailsWith<InvalidArgumentException> { SigningKey.fromSeed(ByteArray(31)) }
        val a = SigningKey.generate()
        val b = SigningKey.generate()
        assertTrue(!a.publicKey().contentEquals(b.publicKey()))
        val m = "message".toByteArray()
        assertTrue(ed25519Valid(a.publicKey(), m, a.sign(m)))
        assertTrue(!ed25519Valid(b.publicKey(), m, a.sign(m)))
    }

    // -------------------------------------------------------------------------------------------------------------
    // Previews

    @Test
    fun previewForASize() {
        val (c, _) = testContainer()
        c.use {
            val file = c.createFile(Id.ROOT, "a.txt")
            assertNull(c.previews.get(file, 64), "a new file has a preview")
            for (px in listOf(256, 32, 1024)) c.previews.set(file, png(('a' + px % 26).toString()), px)
            for ((minPx, want) in listOf(1 to 32, 32 to 32, 33 to 256, 256 to 256, 1000 to 1024, 4096 to 1024)) {
                val p = c.previews.get(file, minPx)!!
                assertEquals(want to "image/png", p.maxPx to p.mediaType, "preview($minPx)")
            }
            assertEquals(listOf(32, 256, 1024), c.previews.all(file).map { it.maxPx })
            assertCode(Code.NOT_FOUND) { c.previews.get(Id.parse("0000000000000000000000000000abcd"), 1) }
            assertCode(Code.INVALID_PREVIEW) { c.previews.set(file, png("x"), 15) }
            assertCode(Code.INVALID_PREVIEW) { c.previews.set(file, png("x"), 4097) }
            assertCode(Code.INVALID_PREVIEW) { c.previews.set(file, png("x"), -1) }
            // the same image again changes nothing
            val dump = c.maintenance.dump()
            c.previews.set(file, png("k"), 1024) // 1024 % 26 = 10: "k"
            assertEquals(dump, c.maintenance.dump())
            c.previews.remove(file)
            assertTrue(c.previews.all(file).isEmpty())
        }
    }

    @Test
    fun containerPreview() {
        val (c, _) = testContainer()
        c.use {
            c.previews.setContainer(png("cover"), 128)
            val p = c.previews.container(512)!!
            assertTrue(p.image.contentEquals(png("cover")) && p.node == Id.ROOT, "$p")
            assertCode(Code.INVALID_PREVIEW) { c.previews.setContainer("GIF89a".toByteArray(), 128) }
            val f = c.createFile(Id.ROOT, "f")
            c.previews.set(f, byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 1), 64)
            c.previews.useAsContainer(f)
            val ours = c.previews.all(Id.ROOT)
            assertTrue(ours.size == 1 && ours[0].mediaType == "image/jpeg" && ours[0].maxPx == 64, "$ours")
            assertCode(Code.IS_ROOT) { c.previews.useAsContainer(Id.ROOT) }
        }
    }

    @Test
    fun sealedPreviewsNeedTheKey() {
        val path = tempPath("x.amqhora")
        Container.create(path).use { it.previews.setContainer(png("cover"), 128) }
        rawSql(path, "UPDATE previews SET encryption = 'xchacha20poly1305'")
        open(path).use { assertCode(Code.LOCKED) { it.previews.container(1) } }
    }

    // Writing sealed content seals the file's previews, now and later.
    @Test
    fun sealedContentSealsPreviews() {
        val c = Container.createInMemory(cheap(4 shl 20))
        c.encryption.addPassword("pw")
        val f = c.createFile(Id.ROOT, "f")
        c.previews.set(f, png("before"), 64)
        assertTrue(!c.previews.all(f)[0].sealed)
        c.write(f, "x".toByteArray(), VersionOptions(mediaType = "text/plain", sealing = Sealing.SEALED))
        c.previews.set(f, png("after"), 128)
        val all = c.previews.all(f)
        assertTrue(all.all { it.sealed }, "$all")
        assertContentEquals(png("before"), all[0].image)
        c.encryption.lock()
        assertCode(Code.LOCKED) { c.previews.set(f, png("locked"), 32) }
        assertCode(Code.LOCKED) { c.previews.useAsContainer(f) }
        val dump = c.maintenance.dump()
        assertTrue(dump.previews.all { it.hash == null && it.size > 0 }, "${dump.previews}")
    }
}
