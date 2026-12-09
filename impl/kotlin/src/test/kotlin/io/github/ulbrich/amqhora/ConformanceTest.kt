package io.github.ulbrich.amqhora

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.Paths
import java.security.MessageDigest
import java.sql.DriverManager
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/**
 * Runs the conformance tests generated from the Lean specification (the JSON files in `conformance`).
 *
 * The runner knows the operations in [steps]; an operation it does not know fails the case. At the end of each case
 * every signature must verify and every version read back, whole and streamed. `merge.json` runs in both directions,
 * and merges again with the other copy and with a copy of itself.
 */
class ConformanceTest {
    /** The scripted sources of one container. */
    private class Scripted(val clock: ScriptedClock, val ids: ScriptedIds, val random: ScriptedRandom)

    private fun notes(step: JsonObject): VersionOptions =
        VersionOptions(comment = step.strOrNull("comment") ?: "", author = step.strOrNull("created_by") ?: "")

    /** The operations this runner knows, each run on a container with its scripted sources. */
    private val steps: Map<String, (Container, Scripted, JsonObject) -> Unit> =
        mapOf(
            "create_folder" to { c, s, step ->
                s.ids.push(step.id("id"))
                c.createFolder(step.id("parent"), step.str("name"), NodeOptions(step.flag("sealed")))
            },
            "create_file" to { c, s, step ->
                s.ids.push(step.id("id"))
                c.createFile(step.id("parent"), step.str("name"), NodeOptions(step.flag("sealed")))
            },
            "rename" to { c, _, step -> c.rename(step.id("id"), step.str("name")) },
            "move" to { c, _, step -> c.move(step.id("id"), step.id("parent")) },
            "soft_delete" to { c, _, step -> c.softDelete(step.id("id")) },
            "restore" to { c, _, step -> c.restore(step.id("id"), step.strOrNull("name")) },
            "purge" to { c, _, step -> c.purge(step.id("id")) },
            "set_deletable" to { c, _, step -> c.setDeletable(step.id("id"), step.flag("value")) },
            "set_writable" to { c, _, step -> c.setWritable(step.id("id"), step.flag("value")) },
            "set_property" to { c, _, step -> c.setProperty(step.str("key"), step.str("value")) },
            "remove_property" to { c, _, step -> c.removeProperty(step.str("key")) },
            "write" to { c, s, step ->
                s.ids.push(step.id("new_version_id"))
                val content = step.str("content").toByteArray(Charsets.UTF_8)
                c.write(step.id("id"), content, step.str("media_type"), notes(step).copy(sealed = step.flag("sealed")))
            },
            "set_head" to { c, _, step -> c.setHead(step.id("id"), step.id("version_id")) },
            "revert" to { c, s, step ->
                s.ids.push(step.id("new_version_id"))
                c.revert(step.id("id"), step.id("version_id"), notes(step))
            },
            "soft_delete_version" to { c, _, step -> c.softDeleteVersion(step.id("id"), step.id("version_id")) },
            "restore_version" to { c, _, step -> c.restoreVersion(step.id("id"), step.id("version_id")) },
            "set_keep_copies" to { c, _, step ->
                c.setKeepCopies(step.id("id"), (step["value"] as? JsonPrimitive)?.takeIf { it !is JsonNull }?.long)
            },
            "empty_trash" to { c, _, _ -> c.emptyTrash() },
            "gc_blobs" to { c, _, _ -> c.gcBlobs() },
            "set_preview" to { c, _, step ->
                c.setPreview(step.id("id"), unhex(step.str("image")), step.getValue("max_px").jsonPrimitive.int)
            },
            "use_as_container_preview" to { c, _, step -> c.useAsContainerPreview(step.id("id")) },
            "remove_previews" to { c, _, step -> c.removePreviews(step.id("id")) },
            "sign_version" to { c, s, step ->
                s.ids.push(step.id("new_signature_id"))
                c.signVersion(step.id("id"), step.id("version_id"), testKey(step), step.strOrNull("signer") ?: "")
            },
            "sign_container" to { c, s, step ->
                s.ids.push(step.id("new_signature_id"))
                c.signContainer(testKey(step), step.strOrNull("signer") ?: "")
            },
            "verify" to { c, _, step ->
                val status = c.verify(step.id("id"))
                if (status.text != step.str("result")) throw WrongResult("verify gives $status, want ${step["result"]}")
            },
            "add_password" to { c, s, step -> addSecret(c, s, step) },
            "add_key" to { c, s, step -> addSecret(c, s, step) },
            "unlock" to { c, _, step ->
                val password = step.strOrNull("password")
                if (password != null) c.unlock(password) else c.unlockWithKey(unhex(step.str("raw_key")))
            },
            "lock" to { c, _, _ -> c.lock() },
            "remove_key" to { c, _, step -> c.removeKey(step.id("id")) },
            "seal" to { c, _, step -> c.seal(step.id("id")) },
            "copy" to { c, s, step ->
                for (i in step.getValue("new_ids").jsonArray) s.ids.push(Id.parse(i.jsonPrimitive.content))
                s.ids.rootWhenEmpty = true
                c.copy(step.id("id"), step.id("parent"), step.strOrNull("name"))
            },
            "rekey" to { c, s, step ->
                s.ids.push(step.id("id"))
                queueDataKey(s, step)
                val label = step.strOrNull("label") ?: ""
                val password = step.strOrNull("password")
                if (password != null) {
                    c.rekeyWithPassword(password, label)
                } else {
                    c.rekeyWithKey(unhex(step.str("raw_key")), label)
                }
            },
        )

    /** A step whose result is not the one the test wants. */
    private class WrongResult(message: String) : Exception(message)

    /** The step's Ed25519 key; its public key must be the one the step names. */
    private fun testKey(step: JsonObject): SigningKey {
        val key = SigningKey.fromSeed(unhex(step.str("private_key")))
        assertEquals(step.str("public_key"), hex(key.publicKey()), "the test key")
        return key
    }

    /** Queues the data key and its key ID of an `add_password`, `add_key` or `rekey` step. */
    private fun queueDataKey(s: Scripted, step: JsonObject) {
        val dataKey = step.strOrNull("data_key") ?: return
        s.random.push(unhex(dataKey))
        s.random.push(step.id("key_id").toBytes())
    }

    private fun addSecret(c: Container, s: Scripted, step: JsonObject) {
        s.ids.push(step.id("id"))
        queueDataKey(s, step)
        val label = step.strOrNull("label") ?: ""
        val password = step.strOrNull("password")
        if (password != null) c.addPassword(password, label) else c.addKey(unhex(step.str("raw_key")), label)
    }

    /** Runs one step and returns `ok` or the error code. */
    private fun runStep(c: Container, s: Scripted, step: JsonObject): String {
        val op = step.str("op")
        val run = steps[op] ?: error("unknown operation $op")
        val result =
            try {
                run(c, s, step)
                "ok"
            } catch (e: FormatException) {
                e.code
            } catch (e: WrongResult) {
                e.message ?: ""
            } catch (e: AmqhoraException) {
                "unexpected error: $e"
            }
        s.ids.reset()
        s.random.reset()
        return result
    }

    private fun scripted(now: Long) = Scripted(ScriptedClock(now), ScriptedIds(), ScriptedRandom())

    /** A new container of a case, in memory or in a file at [path]. */
    private fun newContainer(case: JsonObject, containerId: Id, path: Path? = null): Pair<Container, Scripted> {
        val s = scripted(case.getValue("created_at").jsonPrimitive.long)
        s.ids.push(containerId)
        val options =
            CreateOptions(
                open = OpenOptions(s.clock, s.ids, s.random, argon2MemoryKib = 8, argon2Passes = 1),
                chunkSize = case.getValue("chunk_size").jsonPrimitive.int,
            )
        val c = if (path == null) Container.createInMemory(options) else Container.create(path, options)
        s.ids.reset()
        return c to s
    }

    private fun conformanceFile(name: String): JsonObject {
        val doc = conformanceJson(name).jsonObject
        assertEquals("amqhora-conformance/1", doc.str("format"), name)
        assertTrue(doc.getValue("cases").jsonArray.isNotEmpty(), "$name has no cases")
        return doc
    }

    /** Runs one case; returns the first difference, or `null`. */
    private fun runCase(case: JsonObject): String? {
        val (c, s) = newContainer(case, Id.parse("ffffffffffffffffffffffffffffffff"))
        c.use {
            for ((n, element) in case.getValue("steps").jsonArray.withIndex()) {
                val step = element.jsonObject
                (step["now"] as? JsonPrimitive)?.let { s.clock.now = it.long }
                val expect = step.str("expect")
                // a failing step must change nothing, also nothing a later step would hide
                val before = if (expect != "ok") c.dump() else null
                val got = runStep(c, s, step)
                val what = "step ${n + 1} (${step.str("op")} ${step["id"]})"
                if (got != expect) return "$what: got $got, want $expect"
                if (before != null && c.dump() != before) return "$what failed but changed the state"
            }
            val dump = c.dump()
            val got = Json.parseToJsonElement(dump.toJson())
            if (got != case.getValue("final")) {
                return "final state differs\ngot:  $got\nwant: ${case.getValue("final")}"
            }
            // Ed25519 is deterministic, but the dump leaves the signature bytes out: every signature must verify
            for (g in dump.signatures) {
                val status =
                    try {
                        c.verify(Id.parse(g.id))
                    } catch (e: FormatException) {
                        if (e.formatCode == Code.LOCKED) continue
                        return "verifying signature ${g.id}: $e"
                    }
                if (status == SignatureStatus.INVALID) return "signature ${g.id} is invalid"
            }
            for (v in dump.versions) {
                if (v.sealed && !dump.unlocked) continue
                // a sealed version's content is checked against its HMAC while reading
                val content =
                    try {
                        c.readVersion(Id.parse(v.node), Id.parse(v.id))
                    } catch (e: AmqhoraException) {
                        return "reading version ${v.id}: $e"
                    }
                val sum = hex(MessageDigest.getInstance("SHA-256").digest(content))
                if (!v.sealed && sum != v.blob) return "version ${v.id} reads back other content"
                // the same, chunk by chunk
                val streamed =
                    try {
                        c.openReader(Id.parse(v.node), ReadOptions(version = Id.parse(v.id))).use { it.readBytes() }
                    } catch (e: Exception) {
                        return "streaming version ${v.id}: $e"
                    }
                if (!streamed.contentEquals(content)) return "version ${v.id} streams other content"
            }
        }
        return null
    }

    /** Runs every case of a file. */
    private fun runFile(name: String) {
        val cases = conformanceFile(name).getValue("cases").jsonArray.map { it.jsonObject }
        val failures = ArrayList<String>()
        for (case in cases) {
            val error =
                try {
                    runCase(case)
                } catch (e: Exception) {
                    "unexpected exception: $e"
                }
            if (error != null) failures.add("$name: ${case.str("name")}: $error")
        }
        println("$name: ${cases.size} cases")
        assertTrue(
            failures.isEmpty(),
            "${failures.size} of ${cases.size} cases fail:\n" + failures.take(20).joinToString("\n\n"),
        )
    }

    @Test
    fun tree() = runFile("tree.json")

    @Test
    fun content() = runFile("content.json")

    @Test
    fun history() = runFile("history.json")

    @Test
    fun previews() = runFile("previews.json")

    @Test
    fun signatures() = runFile("signatures.json")

    @Test
    fun encryption() = runFile("encryption.json")

    @Test
    fun copy() = runFile("copy.json")

    /** One copy in a merge case, in a file, with its scripted sources. */
    private inner class Side(val c: Container, val s: Scripted, val path: Path) {
        /** A copy of this side's file, opened anew: locked. */
        fun copyTo(to: Path): Side {
            rawDb(path) { db ->
                db.prepareStatement("VACUUM INTO ?").use { st ->
                    st.setString(1, to.toAbsolutePath().toString())
                    st.executeUpdate()
                }
            }
            val s = scripted(s.clock.now)
            val c = Container.open(to, OpenOptions(s.clock, s.ids, s.random, argon2MemoryKib = 8, argon2Passes = 1))
            return Side(c, s, to)
        }

        fun runAll(steps: JsonElement, label: String): String? {
            for ((n, element) in steps.jsonArray.withIndex()) {
                val step = element.jsonObject
                (step["now"] as? JsonPrimitive)?.let { s.clock.now = it.long }
                val got = runStep(c, s, step)
                val expect = step.str("expect")
                if (got !=
                    expect
                ) {
                    return "$label step ${n + 1} (${step.str("op")} ${step["id"]}): got $got, want $expect"
                }
            }
            return null
        }
    }

    private fun dumpJson(c: Container): JsonElement = Json.parseToJsonElement(c.dump().toJson())

    private fun sameJson(what: String, got: JsonElement, want: JsonElement?): String? =
        if (got == want) null else "$what: differs\ngot:  $got\nwant: $want"

    /** Runs a merge case in one direction, from scratch; returns the first difference, or `null`. */
    private fun runMergeCase(case: JsonObject, aFirst: Boolean): String? {
        val dir = tempDir()
        val aPath = dir.resolve("a.amqhora")
        val (ac, asrc) = newContainer(case, Id.parse("ffffffffffffffffffffffffffffffff"), aPath)
        val a = Side(ac, asrc, aPath)
        var b: Side? = null
        try {
            a.runAll(case.getValue("base"), "base")?.let { return it }
            b =
                if (case.flag("other_container")) {
                    val bPath = dir.resolve("b.amqhora")
                    val (bc, bsrc) = newContainer(case, Id.parse("fffffffffffffffffffffffffffffffe"), bPath)
                    Side(bc, bsrc, bPath)
                } else {
                    a.copyTo(dir.resolve("b.amqhora"))
                }
            a.runAll(case.getValue("a"), "A")?.let { return it }
            b.runAll(case.getValue("b"), "B")?.let { return it }
            val (into, from, direction) = if (aFirst) Triple(a, b, "A merges B") else Triple(b, a, "B merges A")
            val before = dumpJson(into.c)
            val fromBefore = dumpJson(from.c)
            var conflicts: List<Conflict>? = null
            val got =
                try {
                    conflicts = into.c.merge(from.c)
                    "ok"
                } catch (e: FormatException) {
                    e.code
                } catch (e: AmqhoraException) {
                    return "$direction: unexpected error $e"
                }
            if (got != case.str("expect")) return "$direction: got $got, want ${case.str("expect")}"
            val after = dumpJson(into.c)
            if (conflicts != null) {
                sameJson(direction, after, case["merged"])?.let { return it }
                val reported =
                    JsonArray(
                        conflicts.map {
                            JsonObject(mapOf("kind" to JsonPrimitive(it.kind.text), "id" to JsonPrimitive(it.id.hex())))
                        },
                    )
                sameJson("$direction: conflicts", reported, case["conflicts"])?.let { return it }
                if (aFirst) {
                    into.c.merge(from.c)
                    sameJson("merging again changes nothing", dumpJson(into.c), case["merged"])?.let { return it }
                    val itself = into.copyTo(dir.resolve("itself.amqhora"))
                    itself.c.use { into.c.merge(it) }
                    sameJson("merging with itself changes nothing", dumpJson(into.c), case["merged"])?.let { return it }
                }
            } else if (after != before) {
                return "$direction: a failed merge changed the state"
            }
            if (dumpJson(from.c) != fromBefore) return "$direction: the other copy changed"
            return null
        } finally {
            a.c.close()
            b?.c?.close()
        }
    }

    @Test
    fun merge() {
        val cases = conformanceFile("merge.json").getValue("cases").jsonArray.map { it.jsonObject }
        val failures = ArrayList<String>()
        for (case in cases) {
            // both directions, each from scratch; the first also merges twice
            for (aFirst in listOf(true, false)) {
                val error =
                    try {
                        runMergeCase(case, aFirst)
                    } catch (e: Exception) {
                        "unexpected exception: $e"
                    }
                if (error != null) failures.add("merge.json: ${case.str("name")}: $error")
            }
        }
        println("merge.json: ${cases.size} cases, both directions")
        assertTrue(failures.isEmpty(), "${failures.size} runs fail:\n" + failures.take(20).joinToString("\n\n"))
    }

    @Test
    fun theDumpIsCanonicalJson() {
        val c = Container.createInMemory()
        val dump = Json.parseToJsonElement(c.dump().toJson()).jsonObject
        assertEquals(
            listOf(
                "nodes",
                "versions",
                "blobs",
                "tombstones",
                "properties",
                "previews",
                "signatures",
                "keys",
                "unlocked",
            ),
            dump.keys.toList(),
        )
        assertEquals(JsonArray(emptyList()), dump.getValue("versions"))
    }
}
