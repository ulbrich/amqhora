package io.github.ulbrich.amqhora

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.nio.file.Files
import java.nio.file.Paths
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** The primitives and Amqhora's sealing against `conformance/crypto.json`, and the parsing of `kdf_params`. */
class CryptoTest {
    private val doc: JsonObject =
        conformanceJson("crypto.json").jsonObject

    private fun list(key: String): JsonArray {
        val l = doc.getValue(key).jsonArray
        assertTrue(l.isNotEmpty(), "no $key vectors")
        return l
    }

    /** Gives the bytes it was made with, once. */
    private class FixedRandom(private var bytes: ByteArray?) : RandomSource {
        override fun fill(buf: ByteArray) {
            val b = bytes ?: error("drawn twice")
            assertEquals(b.size, buf.size)
            b.copyInto(buf)
            bytes = null
        }
    }

    @Test
    fun format() {
        assertEquals("amqhora-crypto/1", doc.getValue("format").jsonPrimitive.content)
    }

    @Test
    fun ed25519Signing() {
        for (c in list("ed25519")) {
            val key = SigningKey.fromSeed(c.bytes("private_key"))
            assertContentEquals(c.bytes("public_key"), key.publicKey(), c.str("source"))
            assertContentEquals(c.bytes("signature"), key.sign(c.bytes("message")), c.str("source"))
            assertTrue(ed25519Valid(c.bytes("public_key"), c.bytes("message"), c.bytes("signature")), c.str("source"))
        }
    }

    // the verification rule of libsodium (decision D3), at its edges
    @Test
    fun ed25519Verification() {
        for (c in list("ed25519_verify")) {
            val valid = ed25519Valid(c.bytes("public_key"), c.bytes("message"), c.bytes("signature"))
            val want =
                c.jsonObject
                    .getValue("valid")
                    .jsonPrimitive.boolean
            assertEquals(want, valid, "${c.str("source")}: ${c.str("case")}")
        }
    }

    @Test
    fun hmacAndHkdf() {
        for (c in list("hmac_sha256")) {
            assertContentEquals(c.bytes("mac"), hmacSha256(c.bytes("key"), c.bytes("message")), c.str("source"))
        }
        for (c in list("hkdf_sha256")) {
            val okm = hkdfSha256(c.bytes("salt"), c.bytes("ikm"), c.bytes("info"), c.int("length"))
            assertContentEquals(c.bytes("okm"), okm, c.str("source"))
        }
    }

    @Test
    fun xChaCha20Poly1305() {
        for (c in list("xchacha20poly1305")) {
            val sealed = xChaCha20Poly1305(true, c.bytes("key"), c.bytes("nonce"), c.bytes("aad"), c.bytes("plaintext"))
            assertContentEquals(c.bytes("ciphertext"), sealed, c.str("source"))
            val opened = xChaCha20Poly1305(false, c.bytes("key"), c.bytes("nonce"), c.bytes("aad"), sealed!!)
            assertContentEquals(c.bytes("plaintext"), opened, c.str("source"))
            sealed[0] = (sealed[0].toInt() xor 1).toByte()
            assertNull(xChaCha20Poly1305(false, c.bytes("key"), c.bytes("nonce"), c.bytes("aad"), sealed))
        }
    }

    @Test
    fun argon2id() {
        for (c in list("argon2id")) {
            assertEquals(1, c.int("lanes"))
            val p = Argon2Params(c.int("memory_kib"), c.int("passes"))
            val out = p.derive(c.str("password").toByteArray(Charsets.UTF_8), c.bytes("salt"))
            assertContentEquals(c.bytes("output"), out, "Argon2id $p")
        }
    }

    @Test
    fun amqhoraSealing() {
        val a = doc.getValue("amqhora")
        val keyId = a.bytes("key_id")
        val key = DataKey.of(keyId, a.bytes("data_key"))
        assertContentEquals(a.bytes("seal_key"), key.seal)
        assertContentEquals(a.bytes("name_key"), key.name)
        assertContentEquals(a.bytes("content_key"), key.content)
        val name = a.str("name")
        assertContentEquals(a.bytes("name_mac"), key.nameMac(name.toByteArray(Charsets.UTF_8)))
        assertContentEquals(a.bytes("content_mac"), hmacSha256(key.content, a.str("content").toByteArray()))

        val sn = a.jsonObject.getValue("sealed_name")
        val context = sealContext("nodes.name", sn.bytes("node"))
        assertContentEquals(sn.bytes("context"), context)
        val sealed = sealWith(FixedRandom(sn.bytes("nonce")), key.seal, keyId, context, name.toByteArray())
        assertContentEquals(sn.bytes("sealed"), sealed)
        assertContentEquals(name.toByteArray(), openWith(key.seal, keyId, context, sealed))
        val elsewhere = sealContext("nodes.name", ByteArray(16))
        assertNull(openWith(key.seal, keyId, elsewhere, sealed), "a sealed name opens for another node")
        assertNull(openWith(key.seal, ByteArray(16), context, sealed), "a sealed name opens with another key ID")

        val w = a.jsonObject.getValue("wrapped_key")
        val p = Argon2Params(w.int("memory_kib"), w.int("passes"))
        val kek = p.derive(w.str("password").toByteArray(), w.bytes("salt"))
        assertContentEquals(w.bytes("kek"), kek)
        val wrapContext = sealContext("encryption_keys.wrapped_key", w.bytes("id"))
        assertContentEquals(w.bytes("context"), wrapContext)
        val wrapped = sealWith(FixedRandom(w.bytes("nonce")), kek, keyId, wrapContext, a.bytes("data_key"))
        assertContentEquals(w.bytes("wrapped"), wrapped)
    }

    @Test
    fun dataKeysAreWiped() {
        val k = DataKey.of(ByteArray(16) { 1 }, ByteArray(32) { 2 })
        assertFalse(k.seal.all { it == 0.toByte() })
        k.wipe()
        for (part in listOf(k.key, k.seal, k.name, k.content)) assertTrue(part.all { it == 0.toByte() })
    }

    @Test
    fun strictParams() {
        val salt = "\"00112233445566778899aabbccddeeff\""
        val cases =
            listOf(
                """{"salt":$salt,"memory_kib":8,"passes":1,"lanes":1}""" to true,
                """{"salt":"00112233445566778899AABBCCDDEEFF","memory_kib":8,"passes":1,"lanes":1}""" to true,
                """{"salt":$salt,"memory_kib":8,"passes":1,"lanes":1,"lanes":1}""" to true,
                """{"salt":$salt,"memory_kib":8,"passes":1,"lanes":2,"lanes":1}""" to true,
                """{"salt":$salt,"memory_kib":8,"passes":1,"lanes":1,"x":[]}""" to true,
                """ {"salt":$salt,"memory_kib":8,"passes":1,"lanes":1} """ to true,
                """{"salt":$salt,"memory_kib":8,"passes":1,"lanes":1}""" to true,
                """{"SALT":$salt,"memory_kib":8,"passes":1,"lanes":1}""" to false,
                """{"salt":$salt,"memory_kib":8.0,"passes":1,"lanes":1}""" to false,
                """{"salt":$salt,"memory_kib":8e0,"passes":1,"lanes":1}""" to false,
                """{"salt":$salt,"memory_kib":"8","passes":1,"lanes":1}""" to false,
                """{"salt":$salt,"memory_kib":null,"passes":1,"lanes":1}""" to false,
                """{"salt":$salt,"memory_kib":7,"passes":1,"lanes":1}""" to false,
                """{"salt":$salt,"memory_kib":1048577,"passes":1,"lanes":1}""" to false,
                """{"salt":$salt,"memory_kib":8,"passes":17,"lanes":1}""" to false,
                """{"salt":$salt,"memory_kib":8,"passes":0,"lanes":1}""" to false,
                """{"salt":$salt,"memory_kib":08,"passes":1,"lanes":1}""" to false,
                """{"salt":$salt,"memory_kib":8,"passes":1,"lanes":1} x""" to false,
                """{"salt":$salt,"memory_kib":8,"passes":1,"lanes":1,}""" to false,
                """{"salt":$salt,"memory_kib":8,"passes":1,"lanes":1,"x":[1,]}""" to false,
                """{"salt":$salt,"memory_kib":8,"passes":1,"lanes":1,"x":"\x"}""" to false,
                """{"salt":$salt,"memory_kib":8,"passes":1,"lanes":1,"x":"\u00g0"}""" to false,
                """{"salt":$salt,"memory_kib":8,"passes":1,"lanes":1,"x":tru}""" to false,
                """{"salt":$salt,"memory_kib":8,"passes":1}""" to false,
                // a byte order mark before the object
                Char(0xFEFF) + "{\"salt\":$salt,\"memory_kib\":8,\"passes\":1,\"lanes\":1}" to false,
                "null" to false,
                "" to false,
                // RFC 8259 allows escapes of lone surrogates; ignored members may hold them (decision D8)
                """{"salt":$salt,"memory_kib":8,"passes":1,"lanes":1,"x":"\ud800"}""" to true,
                """{"\udc00":["\ud800",{"\ud800":1}],"salt":$salt,"memory_kib":8,"passes":1,"lanes":1}""" to true,
                """{"salt":"\ud800","memory_kib":8,"passes":1,"lanes":1}""" to false,
                """{"salt":$salt,"memory_kib":8,"passes":1,"lanes":1,"lanes":"\ud800"}""" to false,
                """[{"salt":$salt,"memory_kib":8,"passes":1,"lanes":1}]""" to false,
                // deep nesting in an ignored member, without recursion
                """{"x":${"[".repeat(5000)}${"]".repeat(5000)},"salt":$salt,"memory_kib":8,"passes":1,"lanes":1}""" to
                    true,
                """{"x":${"[{\"a\":".repeat(3000)}1${"}]".repeat(3000)},"salt":$salt,"memory_kib":8,"passes":1,""" +
                    """"lanes":1}""" to true,
                """{"x":${"[".repeat(5000)}${"]".repeat(4999)},"salt":$salt,"memory_kib":8,"passes":1,"lanes":1}""" to
                    false,
            )
        for ((params, ok) in cases) {
            val got =
                try {
                    parseArgon2Params(params.toByteArray(Charsets.UTF_8))
                    true
                } catch (e: FormatException) {
                    assertEquals(Code.CORRUPT, e.formatCode, params.take(80))
                    false
                }
            assertEquals(ok, got, params.take(120))
        }
        // text that is not UTF-8
        assertEquals(Code.CORRUPT, code { parseArgon2Params(byteArrayOf(0x7b, 0xff.toByte(), 0x7d)) })
        val (p, s) = parseArgon2Params("""{"salt":$salt,"memory_kib":1048576,"passes":16,"lanes":1}""".toByteArray())
        assertEquals(Argon2Params(1 shl 20, 16), p)
        assertEquals("00112233445566778899aabbccddeeff", hex(s))
    }

    @Test
    fun canonicalJson() {
        val j =
            jcs(
                sortedMapOf(
                    "b" to "q\"\\\b\t\n\u000c\r\u0001\u007fé\uFEFF",
                    "a" to listOf(-1L, listOf<Any>()),
                ),
            )
        assertEquals("{\"a\":[-1,[]],\"b\":\"q\\\"\\\\\\b\\t\\n\\f\\r\\u0001\u007fé\uFEFF\"}", j)
    }

    @Test
    fun previewMediaTypes() {
        assertEquals("image/png", previewMediaType(png("rest")))
        assertEquals(
            "image/jpeg",
            previewMediaType(byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte())),
        )
        assertEquals("image/webp", previewMediaType("RIFF\u0000\u0000\u0000\u0000WEBPVP8 ".toByteArray()))
        assertNull(previewMediaType("RIFF\u0000\u0000\u0000\u0000WEB".toByteArray()))
        assertNull(previewMediaType("GIF89a".toByteArray()))
        assertNull(previewMediaType(ByteArray(0)))
    }
}
