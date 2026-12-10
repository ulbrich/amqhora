package io.github.ulbrich.amqhora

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
            val v = c.write(file, "hello".toByteArray(), "text/plain")
            val sig = c.signVersion(file, v, key, "Jane")
            val whole = c.signContainer(key)
            for (id in listOf(sig, whole)) assertEquals(SignatureStatus.VALID, c.verify(id), "$id")
            val all = c.signatures()
            assertEquals(2, all.size)
            assertEquals("Jane", all[0].signer)
            assertNull(all[1].version)
            assertNull(all[1].signer)
            assertContentEquals(key.publicKey(), all[0].publicKey)
            val ofV = c.versionSignatures(v)
            assertTrue(ofV.size == 1 && ofV[0].id == sig, "$ofV")
            assertCode(Code.NOT_FOUND) { c.versionSignatures(Id.ROOT) }
            c.write(file, "changed".toByteArray(), "text/plain")
            assertEquals(SignatureStatus.CHANGED, c.verify(whole))
            assertEquals(SignatureStatus.VALID, c.verify(sig))
            assertEquals("1", c.version(v).label, "a signed version is never pruned")
            assertCode(Code.NOT_FOUND) { c.verify(Id.ROOT) }
        }
    }

    @Test
    fun signatureChecks() {
        val key = key()
        val (c, _) = testContainer()
        c.use {
            val file = c.createFile(Id.ROOT, "a.txt")
            val v = c.write(file, "hello".toByteArray(), "text/plain")
            assertCode(Code.INVALID_TEXT) { c.signVersion(file, v, key, "x".repeat(1025)) }
            assertCode(Code.INVALID_TEXT) { c.signContainer(key, "x".repeat(1025)) }
            assertCode(Code.INVALID_TEXT) { c.signContainer(key, "\ud800") }
            assertCode(Code.NOT_A_FILE) { c.signVersion(Id.ROOT, v, key) }
            assertCode(Code.NOT_FOUND) { c.signVersion(file, Id.ROOT, key) }
            c.setKeepCopies(file, null)
            c.write(file, "two".toByteArray(), "text/plain")
            c.softDeleteVersion(file, v)
            assertCode(Code.IN_TRASH) { c.signVersion(file, v, key) }
            assertCode(Code.IN_TRASH) { c.signVersion(file, v, key, "x".repeat(1024)) }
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
            val before = c.dump()
            val e = assertFailsWith<StorageException> { c.signContainer(Unplugged) }
            assertEquals("unplugged", e.cause?.message)
            assertEquals(before, c.dump())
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
                val v = c.write(file, "hello".toByteArray(), "text/plain")
                c.signVersion(file, v, key) to c.signContainer(key)
            }
        rawSql(path, "UPDATE signatures SET signature = zeroblob(64) WHERE scope = 'container'")
        open(path).use { assertEquals(SignatureStatus.INVALID, it.verify(whole), "forged signature") }
        rawSql(
            path,
            "UPDATE signatures SET payload = CAST(replace(CAST(payload AS TEXT), 'text/plain', 'text/html') AS BLOB) " +
                "WHERE scope = 'version'",
        )
        open(path).use { assertEquals(SignatureStatus.INVALID, it.verify(sig), "changed payload") }
    }

    // In the dump, a signature without a public key (scheme cms keeps it in the signature) has public_key null;
    // one whose SignedData does not decode is CORRUPT.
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
            val d = c.dump()
            assertEquals(1, d.signatures.size)
            assertTrue(d.toJson().contains("\"public_key\":null"), d.toJson())
            assertCode(Code.CORRUPT) { c.verify(Id.parse("0190000000007000800000000000000a")) }
        }
    }

    // The payload of a sealed version has MACs of its comment and author, which need the key to sign and to verify.
    @Test
    fun sealedVersionsSignMacs() {
        val key = key()
        val c = Container.createInMemory(cheap(4 shl 20))
        c.addPassword("pw")
        val f = c.createFile(Id.ROOT, "f")
        val v = c.write(f, "x".toByteArray(), "text/plain", VersionOptions(sealed = true, comment = "secret note"))
        val sig = c.signVersion(f, v, key)
        val payload = String(c.signatures()[0].payload, Charsets.UTF_8)
        assertTrue(payload.contains("\"comment_mac\":\"") && !payload.contains("secret note"), payload)
        c.lock()
        assertCode(Code.LOCKED) { c.verify(sig) }
        assertCode(Code.LOCKED) { c.signVersion(f, v, key) }
        // without a comment or author, no key is needed
        c.unlock("pw")
        val w = c.write(f, "y".toByteArray(), "text/plain", VersionOptions(sealed = true))
        c.lock()
        val sig2 = c.signVersion(f, w, key)
        assertEquals(SignatureStatus.VALID, c.verify(sig2))
    }

    // The dump keeps a signature's payload as its exact bytes: a damaged one that is not UTF-8 is not turned into
    // replacement characters, and the JSON shows it as hex.
    @Test
    fun dumpShowsAPayloadThatIsNotUtf8WithReplacementCharacters() {
        val c = Container.createInMemory()
        val f = c.createFile(Id.ROOT, "f")
        val v = c.write(f, "x".toByteArray(), "text/plain")
        val sig = c.signVersion(f, v, SigningKey.fromSeed(ByteArray(32) { 5 }))
        val good = c.dump().signatures[0].payload
        assertEquals('{'.code.toByte(), good[0])
        assertTrue(c.dump().toJson().contains(jsonString(String(good, Charsets.UTF_8))))
        c.locked { it.execute("UPDATE signatures SET payload = x'7bff7d' WHERE id = ?", sig) }
        val dump = c.dump()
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
            assertNull(c.preview(file, 64), "a new file has a preview")
            for (px in listOf(256, 32, 1024)) c.setPreview(file, png(('a' + px % 26).toString()), px)
            for ((minPx, want) in listOf(1 to 32, 32 to 32, 33 to 256, 256 to 256, 1000 to 1024, 4096 to 1024)) {
                val p = c.preview(file, minPx)!!
                assertEquals(want to "image/png", p.maxPx to p.mediaType, "preview($minPx)")
            }
            assertEquals(listOf(32, 256, 1024), c.previews(file).map { it.maxPx })
            assertCode(Code.NOT_FOUND) { c.preview(Id.parse("0000000000000000000000000000abcd"), 1) }
            assertCode(Code.INVALID_PREVIEW) { c.setPreview(file, png("x"), 15) }
            assertCode(Code.INVALID_PREVIEW) { c.setPreview(file, png("x"), 4097) }
            assertCode(Code.INVALID_PREVIEW) { c.setPreview(file, png("x"), -1) }
            // the same image again changes nothing
            val dump = c.dump()
            c.setPreview(file, png("k"), 1024) // 1024 % 26 = 10: "k"
            assertEquals(dump, c.dump())
            c.removePreviews(file)
            assertTrue(c.previews(file).isEmpty())
        }
    }

    @Test
    fun containerPreview() {
        val (c, _) = testContainer()
        c.use {
            c.setContainerPreview(png("cover"), 128)
            val p = c.containerPreview(512)!!
            assertTrue(p.image.contentEquals(png("cover")) && p.node == Id.ROOT, "$p")
            assertCode(Code.INVALID_PREVIEW) { c.setContainerPreview("GIF89a".toByteArray(), 128) }
            val f = c.createFile(Id.ROOT, "f")
            c.setPreview(f, byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 1), 64)
            c.useAsContainerPreview(f)
            val ours = c.previews(Id.ROOT)
            assertTrue(ours.size == 1 && ours[0].mediaType == "image/jpeg" && ours[0].maxPx == 64, "$ours")
            assertCode(Code.IS_ROOT) { c.useAsContainerPreview(Id.ROOT) }
        }
    }

    @Test
    fun sealedPreviewsNeedTheKey() {
        val path = tempPath("x.amqhora")
        Container.create(path).use { it.setContainerPreview(png("cover"), 128) }
        rawSql(path, "UPDATE previews SET encryption = 'xchacha20poly1305'")
        open(path).use { assertCode(Code.LOCKED) { it.containerPreview(1) } }
    }

    // Writing sealed content seals the file's previews, now and later.
    @Test
    fun sealedContentSealsPreviews() {
        val c = Container.createInMemory(cheap(4 shl 20))
        c.addPassword("pw")
        val f = c.createFile(Id.ROOT, "f")
        c.setPreview(f, png("before"), 64)
        assertTrue(!c.previews(f)[0].sealed)
        c.write(f, "x".toByteArray(), "text/plain", VersionOptions(sealed = true))
        c.setPreview(f, png("after"), 128)
        val all = c.previews(f)
        assertTrue(all.all { it.sealed }, "$all")
        assertContentEquals(png("before"), all[0].image)
        c.lock()
        assertCode(Code.LOCKED) { c.setPreview(f, png("locked"), 32) }
        assertCode(Code.LOCKED) { c.useAsContainerPreview(f) }
        val dump = c.dump()
        assertTrue(dump.previews.all { it.hash == null && it.size > 0 }, "${dump.previews}")
    }
}
