package org.amqhora

import org.amqhora.testing.withSources
import java.nio.file.Files
import java.sql.DriverManager
import kotlin.concurrent.thread
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFails
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.test.fail

/** Field encryption: keys, sealed values, sealing what is stored and a new data key. */
class EncryptionTest {
    private val sealedName = NodeOptions(sealedName = true)
    private val sealedFile = FileOptions(sealedName = true)
    private val sealed = VersionOptions(sealing = Sealing.SEALED)

    @Test
    fun sealedRoundTrip() {
        val path = tempPath("x.amqhora")
        val appKey = ByteArray(32) { 7 }
        val (file, v) =
            Container.create(path).use { c ->
                // the real Argon2id cost, once
                assertCode(Code.NOT_ENCRYPTED) { c.createFolder(Id.ROOT, "Secret", sealedName) }
                c.encryption.addPassword("correct horse", "main")
                c.encryption.addKey(appKey, "keychain")
                val folder = c.createFolder(Id.ROOT, "secret-folder", sealedName)
                val file = c.createFile(folder, "plan.txt", sealedFile)
                c.previews.set(file, png("thumb"), 64)
                val v =
                    c.write(
                        file,
                        "TOP SECRET CONTENT".toByteArray(),
                        sealed.copy(mediaType = "text/plain", comment = "hush comment", author = "Agent Smith"),
                    )
                assertEquals("secret-folder/plan.txt", c.pathOf(file))
                assertEquals(file, c.nodeAt("secret-folder/plan.txt").id)
                file to v
            }
        val raw = Files.readAllBytes(path)
        for (secret in listOf(
            "TOP SECRET CONTENT",
            "secret-folder",
            "plan.txt",
            "hush comment",
            "Agent Smith",
            "thumb",
        )) {
            assertFalse(contains(raw, secret.toByteArray()), "the file contains \"$secret\" in clear")
        }
        open(path).use { c ->
            assertFalse(c.encryption.isUnlocked, "unlocked after opening")
            val n = c.node(file)
            assertTrue(n.name == null && n.nameSealed, "locked node $n")
            assertCode(Code.LOCKED) { c.read(file) }
            assertCode(Code.LOCKED) { c.pathOf(file) }
            assertCode(Code.LOCKED) { c.nodeAt("secret-folder") }
            assertCode(Code.LOCKED) { c.previews.all(file) }
            assertCode(Code.WRONG_KEY) { c.encryption.unlock("wrong") }
            c.encryption.unlockWithKey(appKey)
            c.encryption.lock()
            c.encryption.unlock("correct horse")
            assertContentEquals("TOP SECRET CONTENT".toByteArray(), c.read(file))
            val version = c.version(v)
            assertTrue(version.sealed)
            assertEquals("hush comment", version.comment)
            assertEquals("Agent Smith", version.createdBy)
            val previews = c.previews.all(file)
            assertTrue(previews.size == 1 && previews[0].sealed, "$previews")
            assertContentEquals(png("thumb"), previews[0].image)
            val keys = c.encryption.keys()
            assertEquals(listOf(Kdf.ARGON2ID, Kdf.RAW), keys.map { it.kdf })
            assertEquals(keys[0].keyId, keys[1].keyId)
            assertEquals("main", keys[0].label)
        }
    }

    @Test
    fun keysAndTheirChecks() {
        val c = Container.createInMemory(cheap(4))
        assertCode(Code.NOT_ENCRYPTED) { c.encryption.unlock("pw") }
        assertCode(Code.INVALID_KEY) { c.encryption.addPassword("") }
        assertCode(Code.INVALID_KEY) { c.encryption.addPassword("x".repeat(1025)) }
        assertCode(Code.INVALID_KEY) { c.encryption.addPassword("\ud800") }
        assertCode(Code.INVALID_KEY) { c.encryption.addKey(ByteArray(31)) }
        assertCode(Code.INVALID_TEXT) { c.encryption.addPassword("pw", "x".repeat(1025)) }
        assertCode(Code.INVALID_TEXT) { c.encryption.addPassword("pw", "\ud800") }
        val first = c.encryption.addPassword("x".repeat(1024), "x".repeat(1024))
        assertTrue(c.encryption.isUnlocked)
        assertCode(Code.LAST_KEY) { c.encryption.removeKey(first) }
        assertCode(Code.NOT_FOUND) { c.encryption.removeKey(Id.ROOT) }
        c.encryption.lock()
        assertCode(Code.LOCKED) { c.encryption.addKey(ByteArray(32) { 1 }) }
        assertCode(Code.LOCKED) { c.encryption.removeKey(first) }
        assertCode(Code.WRONG_KEY) { c.encryption.unlock("") }
        assertCode(Code.WRONG_KEY) { c.encryption.unlock("\ud800") }
        assertCode(Code.WRONG_KEY) { c.encryption.unlockWithKey(ByteArray(32) { 1 }) }
        assertCode(Code.WRONG_KEY) { c.encryption.unlockWithKey(ByteArray(3)) }
        c.encryption.unlock("x".repeat(1024))
        val second = c.encryption.addKey(ByteArray(32) { 1 })
        assertNull(c.encryption.keys().first { it.id == second }.label)
        c.encryption.removeKey(first)
        c.encryption.lock()
        assertCode(Code.WRONG_KEY) { c.encryption.unlock("x".repeat(1024)) }
        c.encryption.unlockWithKey(ByteArray(32) { 1 })
    }

    // Sealed values are bound to their place: moved or changed, they do not open.
    @Test
    fun sealedValuesAreBound() {
        val path = tempPath("x.amqhora")
        val (a, b) =
            Container.create(path, cheap(4 shl 20)).use { c ->
                c.encryption.addPassword("pw")
                val a = c.createFile(Id.ROOT, "a", sealedFile)
                val b = c.createFile(Id.ROOT, "b", sealedFile)
                c.write(a, "content".toByteArray(), sealed.copy(mediaType = "text/plain"))
                a to b
            }

        fun unlocked(): Container = openCheap(path).also { it.encryption.unlock("pw") }
        // always a different last byte: with a random key and nonce it is 0x00 about once in 256 runs
        rawSql(
            path,
            "UPDATE blob_chunks SET data = CAST(substr(data, 1, length(data) - 1) || " +
                "CASE WHEN substr(data, -1) = x'00' THEN x'01' ELSE x'00' END AS BLOB)",
        )
        unlocked().use { c -> assertCode(Code.CORRUPT) { c.read(a) } }
        rawSql(
            path,
            "UPDATE nodes SET name = (SELECT name FROM nodes WHERE id = x'${b.hex()}') WHERE id = x'${a.hex()}'",
        )
        unlocked().use { c -> assertCode(Code.CORRUPT) { c.node(a) } }
    }

    @Test
    fun untrustedKeyParameters() {
        val path = tempPath("x.amqhora")
        Container.create(path, cheap(4 shl 20)).use { it.encryption.addPassword("pw") }
        rawSql(path, "UPDATE encryption_keys SET kdf_params = json_set(kdf_params, '$.memory_kib', 4194304)")
        open(path).use { c -> assertCode(Code.CORRUPT, "4 GiB of memory") { c.encryption.unlock("pw") } }
    }

    // kdf_params is read strictly: the keys exactly as written (salt, memory_kib, passes, lanes), the salt only hex
    // digits, the numbers integers. Anything else is damage (CORRUPT), not a wrong password.
    @Test
    fun strictKeyParameters() {
        val salt = "\"00112233445566778899aabbccddeeff\""

        fun with(s: String, m: String, p: String, l: String) = "{\"salt\":$s,$m:8,$p:1,$l:1}"
        val mk = "\"memory_kib\""
        val ps = "\"passes\""
        val ln = "\"lanes\""

        fun normal(m: String) = with(salt, m, ps, ln)
        val cases =
            listOf(
                Triple("as written", normal(mk), Code.WRONG_KEY),
                Triple("upper-case hex", with("\"00112233445566778899AABBCCDDEEFF\"", mk, ps, ln), Code.WRONG_KEY),
                Triple("SALT", normal(mk).replace("\"salt\"", "\"SALT\""), Code.CORRUPT),
                Triple("Memory_KiB", normal("\"Memory_KiB\""), Code.CORRUPT),
                Triple("Passes", with(salt, mk, "\"Passes\"", ln), Code.CORRUPT),
                Triple("LANES", with(salt, mk, ps, "\"LANES\""), Code.CORRUPT),
                Triple("a salt with a sign", with("\"+0112233445566778899aabbccddeeff\"", mk, ps, ln), Code.CORRUPT),
                Triple("a salt with a space", with("\" 0112233445566778899aabbccddeeff\"", mk, ps, ln), Code.CORRUPT),
                Triple("a short salt", with("\"00112233445566778899aabbccddee\"", mk, ps, ln), Code.CORRUPT),
                Triple("an odd salt", with("\"00112233445566778899aabbccddeeff0\"", mk, ps, ln), Code.CORRUPT),
                Triple("a salt as a number", with("1", mk, ps, ln), Code.CORRUPT),
                Triple("memory as text", normal(mk).replace(":8,", ":\"8\","), Code.CORRUPT),
                Triple("memory as a fraction", normal(mk).replace(":8,", ":8.0,"), Code.CORRUPT),
                Triple("no lanes", "{\"salt\":$salt,\"memory_kib\":8,\"passes\":1}", Code.CORRUPT),
                Triple("not an object", "[1]", Code.CORRUPT),
            )
        for ((name, params, want) in cases) {
            val path = tempPath("x.amqhora")
            Container.create(path, cheap(4 shl 20)).use { it.encryption.addPassword("pw") }
            rawSql(path, "UPDATE encryption_keys SET kdf_params = '$params'")
            // readable parameters with another salt: the password unlocks nothing
            open(path).use { c -> assertCode(want, "$name: $params") { c.encryption.unlock("pw") } }
        }
    }

    @Test
    fun sealingRemovesPlainTextFromTheFile() {
        val path = tempPath("c.amqhora")
        val f =
            Container.create(path, cheap(4)).use { c ->
                val folder = c.createFolder(Id.ROOT, "Plain folder")
                val f = c.createFile(folder, "plain-name.txt")
                c.write(
                    f,
                    "PLAIN CONTENT".toByteArray(),
                    VersionOptions(mediaType = "text/plain", comment = "plain comment"),
                )
                assertCode(Code.NOT_ENCRYPTED) { c.encryption.seal(folder) }
                c.encryption.addPassword("pw")
                val before = c.node(f).changeCount
                c.encryption.seal(folder)
                val n = c.node(f)
                assertTrue(n.nameSealed, "the name is not sealed")
                assertEquals(before + 1, n.changeCount, "sealing counts one change")
                assertFalse(c.root().nameSealed, "the root's name")
                assertContentEquals("PLAIN CONTENT".toByteArray(), c.read(f))
                val v = c.versions(f)
                assertTrue(v.size == 1 && v[0].comment == "plain comment" && v[0].sealed, "$v")
                // sealing again changes nothing
                val dump = c.maintenance.dump()
                c.encryption.seal(folder)
                assertEquals(dump, c.maintenance.dump())
                f
            }
        val raw = Files.readAllBytes(path)
        for (secret in listOf("PLAIN CONTENT", "Plain folder", "plain-name", "plain comment")) {
            assertFalse(contains(raw, secret.toByteArray()), "the file still contains \"$secret\"")
        }
        openCheap(path).use { c ->
            c.encryption.unlock("pw")
            assertEquals("Plain folder/plain-name.txt", c.pathOf(f))
        }
    }

    @Test
    fun aSignedPlainVersionBlocksSealing() {
        val c = Container.createInMemory(cheap(4))
        c.encryption.addPassword("pw")
        val f = c.createFile(Id.ROOT, "f")
        val v = c.write(f, "plain".toByteArray(), VersionOptions(mediaType = "text/plain"))
        c.signatures.signVersion(f, v, SigningKey.fromSeed(ByteArray(32) { 1 }))
        assertCode(Code.SIGNED) { c.encryption.seal(Id.ROOT) }
        // a signed sealed version blocks a new data key
        val g = c.createFile(Id.ROOT, "g")
        val w = c.write(g, "sealed".toByteArray(), sealed.copy(mediaType = "text/plain"))
        c.encryption.rekeyWithPassword("pw2")
        c.signatures.signVersion(g, w, SigningKey.fromSeed(ByteArray(32) { 1 }))
        assertCode(Code.SIGNED) { c.encryption.rekeyWithPassword("pw3") }
    }

    @Test
    fun newDataKeyLocksOutOldSecrets() {
        val c = Container.createInMemory(cheap(4))
        c.encryption.addPassword("old")
        c.encryption.addKey(ByteArray(32))
        val f = c.createFile(Id.ROOT, "s", sealedFile)
        c.write(f, "secret".toByteArray(), sealed.copy(mediaType = "text/plain", comment = "c"))
        c.previews.set(f, png("p"), 32)
        c.encryption.rekeyWithPassword("new", "fresh")
        val keys = c.encryption.keys()
        assertTrue(keys.size == 1 && keys[0].label == "fresh", "$keys")
        assertContentEquals("secret".toByteArray(), c.read(f))
        c.encryption.lock()
        assertCode(Code.WRONG_KEY) { c.encryption.unlock("old") }
        assertCode(Code.WRONG_KEY) { c.encryption.unlockWithKey(ByteArray(32)) }
        c.encryption.unlock("new")
        assertEquals("s", c.pathOf(f))
        assertContentEquals("secret".toByteArray(), c.read(f))
        assertEquals("c", c.versions(f)[0].comment)
        assertContentEquals(png("p"), c.previews.all(f)[0].image)
        assertEquals(1, c.maintenance.dump().blobs.size, "the old sealed content stays")
        assertEquals(emptyList(), c.maintenance.check(CheckOptions(content = true)))
    }

    @Test
    fun copyOfReadOnlyFile() {
        val c = Container.createInMemory(cheap(4))
        val f = c.createFile(Id.ROOT, "a.txt")
        c.write(f, "one".toByteArray(), VersionOptions(mediaType = "text/plain"))
        c.write(f, "two".toByteArray(), VersionOptions(mediaType = "text/plain", comment = "second"))
        c.setWritable(f, false)
        val cp = c.copy(f, Id.ROOT, "b.txt")
        val n = c.node(cp)
        assertTrue(n.name == "b.txt" && !n.isWritable, "copy $n")
        val versions = c.versions(cp)
        assertTrue(
            versions.size == 1 && versions[0].label == "1" && versions[0].comment.isNullOrEmpty(),
            "versions $versions",
        )
        assertContentEquals("two".toByteArray(), c.read(cp))
        assertCode(Code.NAME_TAKEN) { c.copy(f, Id.ROOT) }
    }

    @Test
    fun copyHeightIgnoresTrash() {
        val c = Container.createInMemory(cheap(4))
        val x = c.createFolder(Id.ROOT, "x")
        val y = c.createFolder(Id.ROOT, "y")
        var parent = x
        var first: Id? = null
        repeat(254) {
            // depths 2..255
            val id = c.createFolder(parent, "d")
            if (first == null) first = id
            parent = id
        }
        c.trash.delete(first!!)
        c.copy(x, y)
    }

    @Test
    fun sealedStreamRoundTrip() {
        val c = Container.createInMemory(cheap(4))
        c.encryption.addPassword("pw")
        val f = c.createFile(Id.ROOT, "s")
        c.write(f, "STAGED SECRET".byteInputStream(), sealed.copy(mediaType = "text/plain"))
        assertContentEquals("STAGED SECRET".toByteArray(), c.read(f))
        val empty = c.createFile(Id.ROOT, "empty")
        assertFailsWith<InvalidArgumentException>("an end past an empty file reads") {
            c.openReader(empty, ReadOptions(start = 0, end = 1))
        }
    }

    // Error messages name nodes by ID, never by name: a name may be sealed.
    @Test
    fun errorsDoNotShowNames() {
        val c = Container.createInMemory(cheap(4))
        c.encryption.addPassword("pw")
        val secret = "TOPSECRET"
        val f = c.createFile(Id.ROOT, "$secret.txt", sealedFile)
        val d = c.createFolder(Id.ROOT, "$secret-dir", sealedName)
        val g = c.createFile(d, "$secret.txt", sealedFile)
        val h = c.createFile(Id.ROOT, "$secret-other", sealedFile)
        val v = c.write(g, "x".toByteArray(), VersionOptions(mediaType = "text/plain"))
        val errs = LinkedHashMap<String, AmqhoraException>()

        fun add(what: String, f: () -> Any?) {
            try {
                f()
            } catch (e: AmqhoraException) {
                errs[what] = e
                return
            }
            fail("$what succeeded")
        }
        add("create taken") { c.createFile(Id.ROOT, "$secret.txt", sealedFile) }
        add("create in file") { c.createFolder(f, "y") }
        add("create invalid") { c.createFile(Id.ROOT, "$secret/x") }
        add("rename taken") { c.rename(h, "$secret.txt") }
        add("rename invalid") { c.rename(h, "$secret/x") }
        add("move taken") { c.move(g, Id.ROOT) }
        add("move into file") { c.move(g, f) }
        add("node at") { c.nodeAt("$secret-missing") }
        add("flags of folder") { c.setWritable(d, false) }
        add("keep copies of folder") { c.setKeepCopies(d, 1) }
        add("read folder") { c.read(d) }
        add("version of other") { c.readVersion(f, v) }
        c.setWritable(f, false)
        add("write read-only") { c.write(f, "x".toByteArray(), sealed.copy(mediaType = "text/plain")) }
        c.trash.delete(h)
        c.createFile(Id.ROOT, "$secret-other")
        add("restore taken") { c.trash.restore(h) }
        for ((what, e) in errs) {
            assertFalse((e.message ?: "").contains(secret), "$what: the name in the message: ${e.message}")
        }
    }

    // Sealing or rekeying content whose stored chunks no longer match the blob's hash fails with CORRUPT and changes
    // nothing: it must not store the damaged content under a fresh, valid hash.
    @Test
    fun resealingDamagedContentIsCorrupt() {
        run {
            val path = tempPath("c.amqhora")
            val f =
                Container.create(path, cheap(4)).use { c ->
                    val f = c.createFile(Id.ROOT, "f")
                    c.write(f, "good content".toByteArray(), VersionOptions(mediaType = "text/plain"))
                    c.encryption.addPassword("pw")
                    f
                }
            rawSql(path, "UPDATE blob_chunks SET data = CAST('EVL!' AS BLOB) WHERE seq = 1")
            openCheap(path).use { c ->
                c.encryption.unlock("pw")
                val before = dbSnapshot(path)
                assertCode(Code.CORRUPT, "plain content changed, then sealed") { c.encryption.seal(f) }
                assertEquals(before, dbSnapshot(path), "the failed seal changed the file")
            }
        }
        for ((name, damage) in listOf(
            "a middle chunk" to "DELETE FROM blob_chunks WHERE seq = 1; UPDATE blobs SET size = 11",
            "the last chunk" to "DELETE FROM blob_chunks WHERE seq = 3; UPDATE blobs SET size = 12",
            "a true chunk size" to "UPDATE blob_chunks SET size = 3 WHERE seq = 0",
        )) {
            val path = tempPath("c.amqhora")
            Container.create(path, cheap(4)).use { c ->
                c.encryption.addPassword("pw")
                val f = c.createFile(Id.ROOT, "f")
                c.write(f, "pay 1000 to bob".toByteArray(), sealed.copy(mediaType = "text/plain"))
            }
            for (sql in damage.split("; ")) rawSql(path, sql)
            openCheap(path).use { c ->
                c.encryption.unlock("pw")
                val before = dbSnapshot(path)
                assertCode(Code.CORRUPT, "sealed content without $name") { c.encryption.rekeyWithPassword("pw2") }
                assertEquals(before, dbSnapshot(path), "the failed rekey changed the file")
                c.encryption.lock()
                c.encryption.unlock("pw")
            }
        }
    }

    // A leading U+FEFF is part of a text like any other character: names, sealed names, comments, signed payloads
    // and property values keep it.
    @Test
    fun leadingByteOrderMarkIsKept() {
        val bom = "\uFEFF"
        val path = tempPath("c.amqhora")
        val (secret, sid) =
            Container.create(path, cheap(4)).use { c ->
                val marked = c.createFile(Id.ROOT, "${bom}plain")
                val plain = c.createFile(Id.ROOT, "plain")
                for ((name, id) in listOf("${bom}plain" to marked, "plain" to plain)) {
                    val got = c.nodeAt(name)
                    assertTrue(got.id == id && got.nameOrEmpty == name, "node at $name: $got")
                }
                assertEquals(2, c.children(Id.ROOT).size)
                c.properties.set("${bom}key", "${bom}value")
                assertEquals("${bom}value", c.properties.get("${bom}key"))
                val v =
                    c.write(
                        marked,
                        "${bom}content".toByteArray(),
                        VersionOptions(mediaType = "text/plain", comment = "${bom}comment"),
                    )
                val sid = c.signatures.signVersion(marked, v, SigningKey.fromSeed(ByteArray(32)), "${bom}signer")
                assertEquals(SignatureStatus.VALID, c.signatures.verify(sid))
                val signature = c.signatures.all()[0]
                val payload = String(signature.payload, Charsets.UTF_8)
                assertTrue(payload.contains("\"comment\":\"${bom}comment\""), payload)
                assertEquals("${bom}signer", signature.signer)
                assertEquals("${bom}comment", c.versions(marked)[0].comment)
                c.encryption.addPassword("pw")
                val secret = c.createFile(Id.ROOT, "${bom}secret", sealedFile)
                c.createFile(Id.ROOT, "secret", sealedFile)
                c.encryption.rekeyWithPassword("pw2")
                secret to sid
            }
        openCheap(path).use { c ->
            c.encryption.unlock("pw2")
            val got = c.nodeAt("${bom}secret")
            assertTrue(got.id == secret && got.nameOrEmpty == "${bom}secret", "sealed name after rekey: $got")
            assertEquals(SignatureStatus.VALID, c.signatures.verify(sid), "verify after reopening")
        }
    }

    // Sealing a plain version whose comment or author is already a BLOB opens that value first: one that does not
    // open is damage (CORRUPT), and the failed seal changes nothing.
    @Test
    fun sealingAPlainVersionWithADamagedSealedTextIsCorrupt() {
        for (column in listOf("comment", "created_by")) {
            val path = tempPath("c.amqhora")
            val f =
                Container.create(path, cheap(4)).use { c ->
                    val f = c.createFile(Id.ROOT, "f")
                    c.write(f, "plain content".toByteArray(), VersionOptions(mediaType = "text/plain"))
                    c.encryption.addPassword("pw")
                    f
                }
            rawSql(
                path,
                "UPDATE versions SET $column = " +
                    "x'00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899'",
            )
            openCheap(path).use { c ->
                c.encryption.unlock("pw")
                val before = dbSnapshot(path)
                assertCode(Code.CORRUPT, column) { c.encryption.seal(f) }
                assertEquals(before, dbSnapshot(path), "$column: the failed seal changed the file")
            }
        }
    }

    // A plain comment or author that is not UTF-8 is damage (decision D1): sealing fails with CORRUPT instead of
    // sealing the bytes.
    @Test
    fun sealingPlainTextThatIsNotUtf8IsCorrupt() {
        for (column in listOf("comment", "created_by")) {
            val path = tempPath("c.amqhora")
            val f =
                Container.create(path, cheap(4)).use { c ->
                    val f = c.createFile(Id.ROOT, "f")
                    c.write(f, "plain content".toByteArray(), VersionOptions(mediaType = "text/plain"))
                    c.encryption.addPassword("pw")
                    f
                }
            // past the trigger that keeps versions as they are, which is put back as it was
            rawDb(path) { db ->
                db.createStatement().use { st ->
                    val trigger =
                        st.executeQuery("SELECT sql FROM sqlite_schema WHERE name = 'versions_immutable'").use {
                            it.next()
                            it.getString(1)
                        }
                    st.executeUpdate("DROP TRIGGER versions_immutable")
                    st.executeUpdate("UPDATE versions SET $column = CAST(x'fffe' AS TEXT)")
                    st.executeUpdate(trigger)
                }
            }
            openCheap(path).use { c ->
                c.encryption.unlock("pw")
                val before = dbSnapshot(path)
                assertCode(Code.CORRUPT, column) { c.encryption.seal(f) }
                assertEquals(before, dbSnapshot(path), "$column: the failed seal changed the file")
            }
        }
    }

    // A rekey checks every sealed blob before it seals names and texts again: with a sealed name that does not open
    // and compressed sealed content, it fails with UNSUPPORTED_VERSION (the blob check) and changes nothing.
    @Test
    fun rekeyChecksBlobsBeforeNames() {
        val path = tempPath("c.amqhora")
        val (a, b) =
            Container.create(path, cheap(4)).use { c ->
                c.encryption.addPassword("pw")
                val a = c.createFile(Id.ROOT, "a", sealedFile)
                val b = c.createFile(Id.ROOT, "b", sealedFile)
                c.write(b, "sealed content".toByteArray(), sealed.copy(mediaType = "text/plain"))
                a to b
            }
        // a's name sealed for b does not open as a's
        rawSql(
            path,
            "UPDATE nodes SET name = (SELECT name FROM nodes WHERE id = x'${b.hex()}') WHERE id = x'${a.hex()}'",
        )
        rawSql(path, "UPDATE blobs SET compression = 'deflate' WHERE encryption IS NOT NULL")
        openCheap(path).use { c ->
            c.encryption.unlock("pw")
            val before = dbSnapshot(path)
            assertCode(Code.UNSUPPORTED_VERSION) { c.encryption.rekeyWithPassword("pw2") }
            assertEquals(before, dbSnapshot(path), "the failed rekey changed the file")
        }
    }

    // Opening a container never unlocks it, also with the options of a test.
    @Test
    fun openingLeavesTheContainerLocked() {
        val path = tempPath("c.amqhora")
        Container.create(path, cheap(4)).use { c ->
            c.encryption.addPassword("pw")
            assertTrue(c.encryption.isUnlocked)
        }
        Container.open(path, cheapOpen()).use { c -> assertFalse(c.encryption.isUnlocked) }
    }

    // If the check for a stale key cannot read (another connection holds the file locked), isUnlocked answers from
    // the key in memory rather than throwing, as in Go and Rust.
    @Test
    fun isUnlockedAnswersFromTheKeyWhenItCannotRead() {
        val path = tempPath("b.amqhora")
        Container.create(path, cheap(4)).use { c ->
            c.locked { it.conn.exec("PRAGMA busy_timeout = 0") }
            DriverManager.getConnection("jdbc:sqlite:" + path.toAbsolutePath()).use { other ->
                other.exec("BEGIN EXCLUSIVE")
                assertFalse(c.encryption.isUnlocked, "locked")
                other.exec("ROLLBACK")
                c.encryption.addPassword("pw")
                other.exec("BEGIN EXCLUSIVE")
                assertTrue(c.encryption.isUnlocked, "unlocked")
                other.exec("ROLLBACK")
            }
            assertTrue(c.encryption.isUnlocked)
        }
    }

    // JSON allows escapes of lone surrogates; in a member a reader ignores they do not make kdf_params invalid (D8).
    @Test
    fun kdfParamsWithALoneSurrogateElsewhere() {
        val path = tempPath("s.amqhora")
        Container.create(path, cheap(4 shl 20)).use { it.encryption.addPassword("pw") }
        val params =
            rawDb(path) { db ->
                db.createStatement().use { st ->
                    st.executeQuery("SELECT kdf_params FROM encryption_keys").use { rs ->
                        rs.next()
                        rs.getString(1)
                    }
                }
            }
        val withSurrogates = params.replaceFirst("{", "{\"note\":\"\\ud800\",\"\\udc00\":[\"\\ud83d\"],")
        rawSql(path, "UPDATE encryption_keys SET kdf_params = '$withSurrogates'")
        open(path).use { it.encryption.unlock("pw") }
        // in a member a reader uses, it is no salt
        rawSql(
            path,
            "UPDATE encryption_keys SET kdf_params = '${withSurrogates.replaceFirst(
                "\"salt\":\"",
                "\"salt\":\"\\ud800",
            )}'",
        )
        open(path).use { c -> assertCode(Code.CORRUPT) { c.encryption.unlock("pw") } }
    }

    // -------------------------------------------------------------------------------------------------------------
    // Internals: failed key changes, damaged sealed values (from the Rust crate's src/tests.rs)

    /** Refuses every new wrapping while [on]. */
    private fun refuse(c: Container, on: Boolean) {
        val sql =
            if (on) {
                "CREATE TEMP TRIGGER refuse BEFORE INSERT ON main.encryption_keys BEGIN SELECT RAISE(ABORT, 'refused'); END"
            } else {
                "DROP TRIGGER IF EXISTS temp.refuse"
            }
        c.locked { it.conn.exec(sql) }
    }

    private fun keyId(c: Container): String? = c.locked { s -> s.key?.id?.let(::hex) }

    // A failed addPassword or rekey keeps the old key and wipes the new one.
    @Test
    fun failedKeyChangeKeepsTheOldKey() {
        val c = Container.createInMemory(cheap(4 shl 20))
        refuse(c, true)
        assertFailsWith<DatabaseException> { c.encryption.addPassword("pw") }
        assertNull(keyId(c), "a failed first addPassword unlocked")
        refuse(c, false)
        c.encryption.addPassword("pw")
        val old = keyId(c)
        val f = c.createFile(Id.ROOT, "f")
        c.write(f, "secret".toByteArray(), sealed.copy(mediaType = "text/plain"))

        refuse(c, true)
        assertFailsWith<DatabaseException> { c.encryption.rekeyWithPassword("new") }
        assertEquals(old, keyId(c), "a failed rekey changed the key")
        assertContentEquals("secret".toByteArray(), c.read(f))
        refuse(c, false)
        c.encryption.rekeyWithPassword("new")
        assertNotEquals(old, keyId(c))
        assertContentEquals("secret".toByteArray(), c.read(f))
    }

    // A sealed name that opens but is not UTF-8 is damaged: a rekey fails with CORRUPT and keeps the stored name.
    @Test
    fun rekeyRejectsASealedNameThatIsNotUtf8() {
        val c = Container.createInMemory(cheap(4 shl 20))
        c.encryption.addPassword("pw")
        val f = c.createFile(Id.ROOT, "f", sealedFile)
        val bad =
            c.locked { s ->
                val bad = s.seal(nameContext(f), byteArrayOf(0xff.toByte(), 0xfe.toByte()) + "name".toByteArray())
                s.execute("UPDATE nodes SET name = ? WHERE id = ?", bad, f)
                bad
            }
        // the damage is found before Argon2id runs
        var derived = 0
        c.encryption.beforeDerive = { derived++ }
        assertCode(Code.CORRUPT) { c.encryption.rekeyWithPassword("pw2") }
        assertEquals(0, derived, "Argon2id ran before the damage was found")
        c.encryption.beforeDerive = null
        val stored = c.locked { s -> s.row(listOf("name"), "FROM nodes WHERE id = ?", f) { it.blob(0) } }
        assertContentEquals(bad, stored, "the failed rekey changed the name")
        c.encryption.lock()
        c.encryption.unlock("pw")
    }

    // A sealed comment or author that opens but is not UTF-8 is damaged (decision E5): a rekey fails with CORRUPT and
    // keeps the old key and the stored value.
    @Test
    fun rekeyRejectsSealedTextThatIsNotUtf8() {
        for (column in listOf("comment", "created_by")) {
            val c = Container.createInMemory(cheap(4 shl 20))
            c.encryption.addPassword("pw")
            val f = c.createFile(Id.ROOT, "f")
            val v = c.write(
                f,
                "x".toByteArray(),
                sealed.copy(mediaType = "text/plain", comment = "note", author = "me"),
            )
            val bad =
                c.locked { s ->
                    val bad = s.seal(versionContext(column, v), byteArrayOf(0xff.toByte(), 0xfe.toByte()))
                    s.execute("UPDATE versions SET $column = ? WHERE id = ?", bad, v)
                    bad
                }
            // unlocked, the dump reads the text and fails as well
            assertCode(Code.CORRUPT, column) { c.maintenance.dump() }
            c.encryption.lock()
            val before = c.maintenance.dump()
            c.encryption.unlock("pw")
            assertCode(Code.CORRUPT, column) { c.encryption.rekeyWithPassword("pw2") }
            c.encryption.lock()
            assertEquals(before, c.maintenance.dump(), "$column: the failed rekey left changes")
            c.encryption.unlock("pw")
            val stored =
                c.locked { s ->
                    s.row(listOf(column), "FROM versions WHERE id = ?", v) { it.blob(0) }
                }
            assertContentEquals(bad, stored, "$column: the failed rekey changed the value")
        }
    }

    // A sealed name that opens to something that is not a valid name, such as `../../x`, is damage (decision D2):
    // reading the node, a folder export and a rekey fail with CORRUPT, and nothing is written outside the export's
    // target.
    @Test
    fun sealedNameThatIsNotAValidName() {
        for (bad in listOf("../../pwned", "a/b", "..", ".", "", "a\u0000b")) {
            val c = Container.createInMemory(cheap(4 shl 20))
            c.encryption.addKey(ByteArray(32) { 7 })
            val f = c.createFile(Id.ROOT, "x", sealedFile)
            c.write(f, "owned".toByteArray(), VersionOptions(mediaType = "text/plain"))
            c.locked { s ->
                s.execute("UPDATE nodes SET name = ? WHERE id = ?", s.seal(nameContext(f), bad.toByteArray()), f)
            }
            assertCode(Code.CORRUPT, bad) { c.node(f) }
            assertCode(Code.CORRUPT, bad) { c.pathOf(f) }
            val dir = tempDir()
            val sub = dir.resolve("a").resolve("b")
            Files.createDirectories(sub)
            assertCode(Code.CORRUPT, bad) { c.export(sub.resolve("out"), Archive.FOLDER) }
            assertFalse(Files.exists(dir.resolve("pwned")), "$bad: the export wrote outside its target")
            assertEquals(listOf(), Files.list(sub).use { it.toList() }, "$bad: the export left something")
            assertCode(Code.CORRUPT, bad) { c.encryption.rekeyWithKey(ByteArray(32) { 8 }) }
            // locked, the name is not read
            c.encryption.lock()
            assertNull(c.node(f).name)
        }
    }

    // The data key is wiped on lock and close.
    @Test
    fun keysAreWipedOnLockAndClose() {
        val c = Container.createInMemory(cheap(4 shl 20))
        c.encryption.addPassword("pw")
        val k1 = c.locked { it.key!! }
        c.encryption.lock()
        assertTrue(k1.seal.all { it == 0.toByte() } && k1.key.all { it == 0.toByte() })
        c.encryption.unlock("pw")
        val k2 = c.locked { it.key!! }
        c.encryption.rekeyWithPassword("pw2")
        assertTrue(k2.content.all { it == 0.toByte() }, "the old key after a rekey")
        val k3 = c.locked { it.key!! }
        c.close()
        assertTrue(k3.name.all { it == 0.toByte() })
    }

    /** A random source that records the size of every draw and whether another connection could write meanwhile. */
    private class LockProbe(private val path: java.nio.file.Path) : RandomSource {
        val draws = ArrayList<Pair<Int, Boolean>>()

        override fun fill(buf: ByteArray) {
            draws.add(buf.size to canWrite())
            OsRandom.fill(buf)
        }

        private fun canWrite(): Boolean = rawDb(path) { db ->
            db.createStatement().use { st ->
                st.execute("PRAGMA busy_timeout = 0")
                try {
                    st.execute("BEGIN IMMEDIATE")
                    st.execute("ROLLBACK")
                    true
                } catch (_: java.sql.SQLException) {
                    false
                }
            }
        }
    }

    // The checks of a new password run in a read transaction, Argon2id without the lock, then the checks again and the
    // wrapping in the write transaction: the random source sees the data key and its ID and the salt before it, the
    // nonce of the wrapping in it, and nothing when a check fails.
    @Test
    fun addPasswordDerivesOutsideTheWriteTransaction() {
        val path = tempPath("probe.amqhora")
        testContainer(path).first.close()
        val probe = LockProbe(path)
        val ids = ScriptedIds()
        Container.open(
            path,
            OpenOptions().withSources(idSource = ids, random = probe, argon2MemoryKib = 8, argon2Passes = 1),
        ).use { c ->
            // failures before the salt draw nothing
            ids.push(Id.ROOT)
            assertCode(Code.ID_TAKEN) { c.encryption.addPassword("pw") }
            ids.push(Id.parse("00000000-0000-0000-0000-000000000001"))
            assertCode(Code.INVALID_KEY) { c.encryption.addPassword("") }
            assertEquals(emptyList(), probe.draws)

            ids.push(Id.parse("00000000-0000-0000-0000-000000000002"))
            c.encryption.addPassword("first")
            assertEquals(listOf(32 to true, 16 to true, 16 to true, 24 to false), probe.draws)
            probe.draws.clear()

            ids.push(Id.parse("00000000-0000-0000-0000-000000000003"))
            c.encryption.addPassword("second")
            assertEquals(listOf(16 to true, 24 to false), probe.draws)
            probe.draws.clear()

            c.encryption.lock()
            ids.push(Id.parse("00000000-0000-0000-0000-000000000004"))
            assertCode(Code.LOCKED) { c.encryption.addPassword("third") }
            assertEquals(emptyList(), probe.draws)

            c.encryption.unlock("second")
            assertEquals(emptyList(), probe.draws)
            ids.push(Id.parse("00000000-0000-0000-0000-000000000005"))
            c.encryption.addKey(ByteArray(32) { 1 })
            assertEquals(listOf(24 to false), probe.draws)
            probe.draws.clear()

            // a rekey: the new data key, its ID and the salt before the write transaction, then the wrapping's nonce and
            // a nonce for every value it seals again (one name here)
            ids.push(Id.parse("00000000-0000-0000-0000-000000000007"))
            c.createFolder(Id.ROOT, "secret", NodeOptions(sealedName = true))
            probe.draws.clear()
            ids.push(Id.parse("00000000-0000-0000-0000-000000000006"))
            c.encryption.rekeyWithPassword("new")
            assertEquals(listOf(32 to true, 16 to true, 16 to true, 24 to false, 24 to false), probe.draws)
            probe.draws.clear()
            // a rekey that fails its checks draws nothing
            c.encryption.lock()
            ids.push(Id.parse("00000000-0000-0000-0000-000000000008"))
            assertCode(Code.LOCKED) { c.encryption.rekeyWithPassword("newer") }
            assertEquals(emptyList(), probe.draws)
            c.encryption.unlock("new")
        }
        Container.open(path, OpenOptions().withSources(argon2MemoryKib = 8, argon2Passes = 1)).use { c ->
            assertCode(Code.WRONG_KEY) { c.encryption.unlock("first") }
            c.encryption.unlock("new")
            assertEquals(1, c.encryption.keys().size)
        }
    }

    // Argon2id runs without the container's lock, for a new password and for unlocking: other calls go ahead while it
    // runs.
    @Test
    fun argon2RunsWithoutTheLock() {
        val salted = java.util.concurrent.CountDownLatch(1)
        val random = RandomSource { buf ->
            OsRandom.fill(buf)
            if (buf.size == SALT_SIZE) salted.countDown()
        }
        val slow = OpenOptions().withSources(random = random, argon2MemoryKib = 1 shl 17, argon2Passes = 8)
        Container.createInMemory(CreateOptions(open = slow)).use { c ->
            var failure: Throwable? = null
            val adding = thread {
                try {
                    c.encryption.addPassword("slow")
                } catch (e: Throwable) {
                    failure = e
                }
            }
            assertTrue(salted.await(30, java.util.concurrent.TimeUnit.SECONDS))
            c.createFolder(Id.ROOT, "meanwhile")
            assertTrue(adding.isAlive, "the folder waited for Argon2id of a new password")
            adding.join()
            failure?.let { throw it }
            assertTrue(c.encryption.isUnlocked)

            c.encryption.lock()
            val unlocking = thread { c.encryption.unlock("slow") }
            Thread.sleep(100)
            c.root()
            assertTrue(unlocking.isAlive, "the call waited for Argon2id of unlocking")
            unlocking.join()
            assertTrue(c.encryption.isUnlocked)
        }
    }

    @Test
    fun unlockTriesAgainOnlyIfItsWrappingChangedAndAtMostThreeTimes() {
        val path = tempPath("u.amqhora")
        testContainer(path).first.use { it.encryption.addPassword("pw") }
        openCheap(path).use { c ->
            openCheap(path).use { other ->
                other.encryption.unlock("pw")
                var calls = 0

                fun between(change: () -> Unit) {
                    calls = 0
                    c.encryption.afterDerive = {
                        // a loop without end would never fail
                        check(++calls <= 5) { "unlock tries again without end" }
                        change()
                    }
                }
                // another password meanwhile: the wrapping found is still there as it was
                between { other.encryption.addPassword("more $calls") }
                c.encryption.unlock("pw")
                assertEquals(1, calls)
                assertTrue(c.encryption.isUnlocked)
                c.encryption.lock()

                // a new data key once: the wrapping found is gone, so it reads them again
                between { if (calls == 1) other.encryption.rekeyWithPassword("pw") }
                c.encryption.unlock("pw")
                assertEquals(2, calls)
                assertTrue(c.encryption.isUnlocked)
                c.encryption.lock()

                // a new data key every time: two tries without the lock, then the third derives holding it
                between { other.encryption.rekeyWithPassword("pw") }
                c.encryption.unlock("pw")
                assertEquals(2, calls)
                assertTrue(c.encryption.isUnlocked)
                c.encryption.afterDerive = null
                // the key it installed is the one the container has now
                val f = other.createFile(Id.ROOT, "sealed", FileOptions(sealedName = true))
                assertEquals("sealed", c.node(f).name)
            }
        }
    }

    @Test
    fun addingAndRekeyingStopBeforeArgon2idWhenInterrupted() {
        val c = Container.createInMemory(cheap(4 shl 20))
        c.encryption.addPassword("pw")
        val before = c.encryption.keys()
        for (call in listOf<() -> Any>({
            c.encryption.addPassword("more")
        }, { c.encryption.rekeyWithPassword("new") })) {
            var derived = 0
            c.encryption.beforeDerive = { derived++ }
            Thread.currentThread().interrupt()
            try {
                assertFailsWith<InterruptedOperationException> { call() }
                assertTrue(Thread.currentThread().isInterrupted, "the interrupt stays set")
            } finally {
                Thread.interrupted()
            }
            c.encryption.beforeDerive = null
            assertEquals(before, c.encryption.keys(), "an interrupted call changed the keys")
        }
        c.encryption.lock()
        c.encryption.unlock("pw")
    }

    @Test
    fun unlockStopsBetweenWrappingsWhenInterrupted() {
        val path = tempPath("i.amqhora")
        testContainer(path).first.use {
            it.encryption.addPassword("first")
            it.encryption.addPassword("second")
        }
        openCheap(path).use { c ->
            var calls = 0
            c.encryption.afterDerive = { calls++ }
            Thread.currentThread().interrupt()
            try {
                val e = assertFailsWith<InterruptedOperationException> { c.encryption.unlock("second") }
                assertIs<AmqhoraException>(e)
                // the interrupt stays set for the caller
                assertTrue(Thread.currentThread().isInterrupted)
            } finally {
                Thread.interrupted()
            }
            assertEquals(0, calls)
            assertFalse(c.encryption.isUnlocked)
            c.encryption.unlock("second")
            assertTrue(c.encryption.isUnlocked)
        }
    }

    // toString never shows what sealing hides: a sealed name, comment or author.
    @Test
    fun toStringHidesSealedText() {
        val c = Container.createInMemory(cheap(4 shl 20))
        c.encryption.addPassword("pw")
        val f = c.createFile(Id.ROOT, "secret-name.txt", sealedFile)
        val v = c.write(f, "x".toByteArray(), sealed.copy(mediaType = "text/plain", comment = "hush", author = "Smith"))
        val shown = c.node(f).toString() + c.version(v).toString()
        for (secret in listOf("secret-name", "hush", "Smith")) assertFalse(secret in shown, shown)
        assertTrue("<sealed>" in shown, shown)
        val plain = c.createFile(Id.ROOT, "plain.txt")
        assertTrue("plain.txt" in c.node(plain).toString())
        val options = ImportOptions(sealed = true, mediaTypeOf = { "text/plain" })
        val tail = "updateExisting=false, sealing=LIKE_CURRENT, comment=, author=)"
        assertEquals("ImportOptions(sealed=true, mediaTypeOf=<function>, $tail", options.toString())
        assertEquals("ImportOptions(sealed=false, mediaTypeOf=null, $tail", ImportOptions().toString())
    }

    // Another connection's rekey leaves this connection's data key stale: every operation that needs it fails with
    // LOCKED where the check for the key sits, writes nothing and forgets the key (SPECIFICATION 2.11).
    @Test
    fun aKeyAnotherConnectionReplacedIsLocked() {
        val (a, path) = testContainer()
        a.encryption.addPassword("pw0")
        val f = a.createFile(Id.ROOT, "f", sealedFile)
        val v = a.write(
            f,
            "secret".toByteArray(),
            VersionOptions(mediaType = "text/plain", comment = "note", sealing = Sealing.SEALED),
        )
        val plainFile = a.createFile(Id.ROOT, "plain")
        val b = openCheap(path)
        var n = 0

        // a holds the key of pw<n>, b replaces it with pw<n+1>
        fun stale() {
            a.encryption.unlock("pw$n")
            assertTrue(a.encryption.isUnlocked)
            b.encryption.unlock("pw$n")
            n++
            b.encryption.rekeyWithPassword("pw$n")
            b.encryption.lock()
        }

        val copyPath = tempDir().resolve("copy.amqhora")
        val operations =
            listOf<Pair<String, () -> Any?>>(
                "write" to { a.write(f, "more".toByteArray(), sealed.copy(mediaType = "text/plain")) },
                "read" to { a.read(f) },
                "create with a sealed name" to { a.createFile(Id.ROOT, "g", sealedFile) },
                "seal" to { a.encryption.seal(plainFile) },
                "add_password" to { a.encryption.addPassword("other") },
                "add_key" to { a.encryption.addKey(ByteArray(32) { 1 }) },
                "rekey" to { a.encryption.rekeyWithPassword("other") },
                "remove_key" to { a.encryption.removeKey(a.encryption.keys()[0].id) },
                "merge" to {
                    b.locked { s -> s.execute("VACUUM INTO ?", copyPath.toAbsolutePath().toString()) }
                    openCheap(copyPath).use { other -> a.merge(other) }
                },
            )
        for ((what, op) in operations) {
            stale()
            Files.deleteIfExists(copyPath)
            val before = dbSnapshot(path)
            assertCode(Code.LOCKED, what) { op() }
            assertEquals(before, dbSnapshot(path), "$what changed the file")
            assertFalse(a.encryption.isUnlocked, "$what left the stale key")
        }
        // reads forget the stale key and give sealed text as null, as while locked
        stale()
        assertNull(a.node(f).name, "a name opened with the stale key")
        assertFalse(a.encryption.isUnlocked, "node left the stale key")
        stale()
        assertNull(a.version(v).comment, "a comment opened with the stale key")
        assertFalse(a.encryption.isUnlocked, "version left the stale key")
        stale()
        assertFalse(a.encryption.isUnlocked, "the stale key counts as unlocked")
        a.encryption.unlock("pw$n")
        a.write(f, "after".toByteArray(), sealed.copy(mediaType = "text/plain"))
        listOf(a, b).forEach { it.close() }
        openCheap(path).use { c ->
            c.encryption.unlock("pw$n")
            assertContentEquals("after".toByteArray(), c.read(f))
            assertEquals("f", c.node(f).name)
        }
    }

    // Regression test: a source, reader or signer that fails during an operation leaves nothing sealed with a zero
    // nonce, in what later operations seal (as Rust's no_zero_nonce_after_a_panic).
    @Test
    fun noZeroNonceAfterAFailure() {
        var failing = false
        val random = RandomSource { buf ->
            if (failing) throw IllegalStateException("the random source failed")
            OsRandom.fill(buf)
        }
        val uuids = UuidV7Source()
        val ids = IdSource {
            if (failing) throw IllegalStateException("the ID source failed")
            uuids.nextId()
        }
        val failingInput =
            object : java.io.InputStream() {
                override fun read(): Int = throw java.io.IOException("the reader failed")
            }
        val failingSigner =
            object : Ed25519Signer {
                override fun publicKey(): ByteArray = SigningKey.fromSeed(ByteArray(32) { 1 }).publicKey()

                override fun sign(message: ByteArray): ByteArray = throw IllegalStateException("the signer failed")
            }
        val (c, path) = testContainer(open = OpenOptions().withSources(random = random, idSource = ids))
        c.use {
            val withText = sealed.copy(comment = "c", author = "a")
            c.encryption.addPassword("pw")
            val f = c.createFile(Id.ROOT, "f", sealedFile)
            c.write(f, "v1".toByteArray(), VersionOptions(mediaType = "text/plain"))
            // in the random source, while sealing in a write transaction
            failing = true
            assertFails { c.write(f, "v2".toByteArray(), withText.copy(mediaType = "text/plain")) }
            assertFails { c.encryption.seal(Id.ROOT) }
            // in the ID source, with the lock held
            assertFails { c.createFolder(Id.ROOT, "d", sealedName) }
            failing = false
            // in a reader while content is staged, after the first checks
            assertFails {
                c.createFile(
                    Id.ROOT,
                    "g",
                    FileOptions(
                        sealedName = true,
                        content = Content.of(failingInput),
                        version = withText.copy(mediaType = "text/plain"),
                    ),
                )
            }
            assertFails { c.write(f, failingInput, withText.copy(mediaType = "text/plain")) }
            // in a signer
            assertFails { c.signatures.signVersion(f, c.node(f).head!!, failingSigner) }

            val g = c.createFile(Id.ROOT, "g", sealedFile)
            c.write(g, "content".toByteArray(), withText.copy(mediaType = "text/plain"))
            c.write(f, "streamed".byteInputStream(), withText.copy(mediaType = "text/plain"))
            c.createFile(
                Id.ROOT,
                "h",
                FileOptions(
                    sealedName = true,
                    content = Content.of("streamed".byteInputStream()),
                    version = withText.copy(mediaType = "text/plain"),
                ),
            )
            c.previews.set(g, png("image"), 64)
            c.copy(g, Id.ROOT, "g2")
            c.encryption.seal(Id.ROOT)
            val nonces = sealedNonces(path)
            assertTrue(nonces.size >= 12, "only ${nonces.size} sealed values")
            for (n in nonces) assertFalse(n.all { it == 0.toByte() }, "a value was sealed with a zero nonce")
            c.encryption.rekeyWithPassword("new")
            for (n in sealedNonces(path)) {
                assertFalse(n.all { it == 0.toByte() }, "a value was sealed again with a zero nonce")
            }
        }
    }

    /** The nonces of the sealed values of the file at [path]: bytes 17 to 40 of each. */
    private fun sealedNonces(path: java.nio.file.Path): List<ByteArray> = rawDb(path) { db ->
        val out = ArrayList<ByteArray>()
        for (sql in listOf(
            "SELECT name FROM nodes WHERE typeof(name) = 'blob'",
            "SELECT comment FROM versions WHERE typeof(comment) = 'blob'",
            "SELECT created_by FROM versions WHERE typeof(created_by) = 'blob'",
            "SELECT c.data FROM blob_chunks c JOIN blobs b ON b.hash = c.blob_hash WHERE b.encryption IS NOT NULL",
            "SELECT data FROM previews WHERE encryption IS NOT NULL",
        )) {
            db.createStatement().use { st ->
                st.executeQuery(sql).use { rs -> while (rs.next()) out.add(rs.getBytes(1).copyOfRange(17, 41)) }
            }
        }
        out
    }
}
