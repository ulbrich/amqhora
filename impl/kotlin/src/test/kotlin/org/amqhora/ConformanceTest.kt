package org.amqhora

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
import kotlinx.serialization.json.longOrNull
import org.amqhora.testing.withSources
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
    /** The scripted sources of one container, and the archives of an exchange case. */
    internal class Scripted(val clock: ScriptedClock, val ids: ScriptedIds, val random: ScriptedRandom) {
        val exchange = ExchangeFiles()

        /** The container's file, for `sql` steps. */
        var file: Path? = null

        fun container(): Path = file ?: error("the container is not in a file")
    }

    /** Where the archives of an exchange case go, and what its last export wrote. */
    internal class ExchangeFiles {
        private var dir: Path? = null
        private var count = 0
        var lastExport: Path? = null

        fun next(format: String): Path {
            val d = dir ?: Files.createTempDirectory("amqhora-exchange").also { dir = it }
            return d.resolve("archive-${++count}.$format")
        }

        fun close() {
            dir?.toFile()?.deleteRecursively()
        }
    }

    private fun archiveFormat(step: JsonObject): Archive = Archive.entries.first { it.text == step.str("format") }

    /** An `import` step: the archive written to a file, or the last export. */
    private fun import(c: Container, s: Scripted, step: JsonObject) {
        for (i in step.getValue("new_ids").jsonArray) s.ids.push(Id.parse(i.jsonPrimitive.content))
        s.ids.rootWhenEmpty = true
        val archive = step.getValue("archive")
        val path =
            when {
                archive is JsonNull -> s.exchange.lastExport ?: error("no export before")
                archive is JsonPrimitive ->
                    s.exchange.next("zip").also { Files.write(it, unhex(archive.content)) }
                step.str("format") == "folder" -> s.exchange.next("folder").also { makeFolder(it, archive.jsonArray) }
                else ->
                    s.exchange.next("sqlar").also { path ->
                        DriverManager.getConnection("jdbc:sqlite:$path").use { db ->
                            db.createStatement().use { q ->
                                archive.jsonArray.forEach { q.execute(it.jsonPrimitive.content) }
                            }
                        }
                    }
            }
        val notes = notes(step)
        val mediaType = step.strOrNull("media_type")
        val options =
            ImportOptions(
                sealed = step.flag("sealed"),
                mediaTypeOf = mediaType?.let { type -> MediaTypeOf { type } },
                updateExisting = step.flag("update_existing"),
                sealing = notes.sealing,
                comment = notes.comment,
                author = notes.author,
            )
        val files = c.import(path, archiveFormat(step), step.id("into"), options)
        if (files !=
            step.getValue("files").jsonPrimitive.long
        ) {
            throw WrongResult("imported $files files, want ${step["files"]}")
        }
    }

    /** Makes the folder an import step describes: its entries in order, each a folder, a file or a symbolic link. */
    private fun makeFolder(path: Path, entries: JsonArray) {
        Files.createDirectory(path)
        for (e in entries) {
            val entry = e.jsonObject
            val at = path.resolve(entry.str("path"))
            when {
                entry.flag("folder") -> Files.createDirectory(at)
                entry["link"] != null -> Files.createSymbolicLink(at, Paths.get(entry.str("link")))
                else -> Files.write(at, entry.str("content").toByteArray(Charsets.UTF_8))
            }
        }
    }

    /** The row of a `seal_value` or `open_value`: the primary key, in its order. */
    private fun rowOf(step: JsonObject): List<Any> = step.getValue("row").jsonArray.map { element ->
        val part = element.jsonObject
        part.strOrNull("integer")?.toLong() ?: part.strOrNull("text") ?: unhex(part.str("blob"))
    }

    /** Opens, for the step's place, the value the step's query gives. */
    private fun openValue(c: Container, s: Scripted, step: JsonObject): String {
        val sealed = rawDb(s.container()) { db ->
            db.createStatement().use { st -> st.executeQuery(step.str("sql")).use { it.next() to it.getBytes(1) } }
        }.second
        return String(c.encryption.openValue(step.str("table"), step.str("column"), rowOf(step), sealed))
    }

    /** An `sql` step: the statement, run on a connection of its own to the container's file. */
    private fun sql(s: Scripted, step: JsonObject) {
        DriverManager.getConnection("jdbc:sqlite:${s.container()}").use { db ->
            // not execute, which runs only the first of several statements
            db.createStatement().use { it.executeUpdate(step.str("sql")) }
        }
    }

    /** A `search` step: the hits must be exactly the expected nodes, as a set; rank and snippets are not compared. */
    private fun search(c: Container, step: JsonObject) {
        val hits = c.search.query(step.str("query"), step.getValue("limit").jsonPrimitive.int)
        val got =
            hits
                .map { h -> Triple(h.node.hex(), h.version?.hex(), h.path) }
                .sortedBy { it.first }
        val want =
            (step["hits"] as? JsonArray ?: JsonArray(emptyList())).map {
                val h = it.jsonObject
                Triple(h.str("id"), h.strOrNull("version_id"), h.str("path"))
            }
        if (got != want) throw WrongResult("hits $got, not $want")
    }

    /** An `export` step: the export, the entries of the archive it wrote, and nothing left behind on failure. */
    private fun export(c: Container, s: Scripted, step: JsonObject) {
        val format = step.str("format")
        val path = s.exchange.next(format)
        val files =
            try {
                c.export(path, archiveFormat(step), step.id("from"))
            } catch (e: AmqhoraException) {
                if (Files.exists(
                        path,
                        java.nio.file.LinkOption.NOFOLLOW_LINKS,
                    )
                ) {
                    throw WrongResult("a failed export left $path")
                }
                throw e
            }
        if (files !=
            step.getValue("files").jsonPrimitive.long
        ) {
            throw WrongResult("exported $files files, want ${step["files"]}")
        }
        val want = step["entries"] as? JsonArray
        if (want != null) {
            val got = if (format == "zip") zipEntries(Files.readAllBytes(path)) else sqlarEntries(path)
            if (got.size != want.size) throw WrongResult("${got.size} entries, want ${want.size}: $got")
            for ((i, w) in want.withIndex()) {
                for ((k, v) in w.jsonObject) {
                    if (v !is JsonNull && got[i][k] != v) {
                        throw WrongResult("entry ${i + 1} (${got[i]["name"]}): $k is ${got[i][k]}, want $v")
                    }
                }
            }
        }
        s.exchange.lastExport = path
    }

    /** The entries of a ZIP file's central directory (no comment, no ZIP64); a name that is not ASCII needs the UTF-8 flag. */
    private fun zipEntries(zip: ByteArray): List<JsonObject> {
        fun le16(at: Int) = (zip[at].toInt() and 0xff) or ((zip[at + 1].toInt() and 0xff) shl 8)

        fun le32(at: Int) = le16(at).toLong() or (le16(at + 2).toLong() shl 16)
        val end = zip.size - 22
        if (le32(end) != 0x06054b50L) throw WrongResult("the end record does not end the file")
        var at = le32(end + 16).toInt()
        return List(le16(end + 10)) {
            if (le32(at) != 0x02014b50L) throw WrongResult("damaged directory")
            val nameLength = le16(at + 28)
            val extraLength = le16(at + 30)
            val name = zip.copyOfRange(at + 46, at + 46 + nameLength)
            if (name.any { it < 0 } && le16(at + 8) and 0x800 == 0) throw WrongResult("a name lacks the UTF-8 flag")
            var unix: JsonPrimitive = JsonNull
            var x = at + 46 + nameLength
            while (x + 4 <= at + 46 + nameLength + extraLength) {
                val size = le16(x + 2)
                if (le16(x) == 0x5455 && size >= 5) unix = JsonPrimitive(le32(x + 5))
                x += 4 + size
            }
            val text = String(name, Charsets.UTF_8)
            val entry =
                JsonObject(
                    mapOf(
                        "name" to JsonPrimitive(text),
                        "folder" to JsonPrimitive(text.endsWith("/")),
                        "size" to JsonPrimitive(le32(at + 24)),
                        "crc32" to JsonPrimitive(le32(at + 16)),
                        "dos_date" to JsonPrimitive(le16(at + 14)),
                        "dos_time" to JsonPrimitive(le16(at + 12)),
                        "unix_time" to unix,
                    ),
                )
            at += 46 + nameLength + extraLength + le16(at + 32)
            entry
        }
    }

    /** The rows of an SQLite Archive by name. */
    private fun sqlarEntries(path: Path): List<JsonObject> =
        DriverManager.getConnection("jdbc:sqlite:$path").use { db ->
            db.createStatement().use { q ->
                q.executeQuery("SELECT name, mode, mtime, sz FROM sqlar ORDER BY name").use { r ->
                    buildList {
                        while (r.next()) {
                            add(
                                JsonObject(
                                    mapOf(
                                        "name" to JsonPrimitive(r.getString(1)),
                                        "folder" to JsonPrimitive(r.getLong(2) and 0xf000L == 0x4000L),
                                        "size" to JsonPrimitive(r.getLong(4)),
                                        "mtime" to JsonPrimitive(r.getLong(3)),
                                    ),
                                ),
                            )
                        }
                    }
                }
            }
        }

    /** The step's comment, author and `sealing`: `like_current` (also when absent), `sealed` or `plain`. */
    private fun notes(step: JsonObject): VersionOptions = VersionOptions(
        comment = step.strOrNull("comment") ?: "",
        author = step.strOrNull("created_by") ?: "",
        sealing =
            when (val s = step.strOrNull("sealing")) {
                null, "like_current" -> Sealing.LIKE_CURRENT
                "sealed" -> Sealing.SEALED
                "plain" -> Sealing.PLAIN
                else -> error("unknown sealing $s")
            },
    )

    /** The operations this runner knows, each run on a container with its scripted sources. */
    private val steps: Map<String, (Container, Scripted, JsonObject) -> Unit> =
        mapOf(
            "create_folder" to { c, s, step ->
                s.ids.push(step.id("id"))
                c.createFolder(step.id("parent"), step.str("name"), NodeOptions(step.flag("sealed")))
            },
            "create_file" to { c, s, step ->
                s.ids.push(step.id("id"))
                c.createFile(step.id("parent"), step.str("name"), FileOptions(step.flag("sealed")))
            },
            "rename" to { c, _, step -> c.rename(step.id("id"), step.str("name")) },
            "move" to { c, _, step -> c.move(step.id("id"), step.id("parent")) },
            "move_as" to { c, _, step -> c.move(step.id("id"), step.id("parent"), step.str("name")) },
            "soft_delete" to { c, _, step -> c.trash.delete(step.id("id")) },
            "restore" to { c, _, step -> c.trash.restore(step.id("id"), step.strOrNull("name")) },
            "purge" to { c, _, step -> c.trash.purge(step.id("id")) },
            "set_deletable" to { c, _, step -> c.setDeletable(step.id("id"), step.flag("value")) },
            "set_writable" to { c, _, step -> c.setWritable(step.id("id"), step.flag("value")) },
            "set_property" to { c, _, step -> c.properties.set(step.str("key"), step.str("value")) },
            "remove_property" to { c, _, step -> c.properties.remove(step.str("key")) },
            "write" to { c, s, step ->
                s.ids.push(step.id("new_version_id"))
                val options = notes(step)
                val pieces = step["pieces"]?.jsonArray
                if (pieces == null) {
                    val content = step.str("content").toByteArray(Charsets.UTF_8)
                    c.write(step.id("id"), content, options.copy(mediaType = step.str("media_type")))
                } else {
                    // one stream per piece: a read returns at most one piece
                    val streams = pieces.map { it.jsonPrimitive.content.toByteArray(Charsets.UTF_8).inputStream() }
                    val input = java.io.SequenceInputStream(java.util.Collections.enumeration(streams))
                    c.write(step.id("id"), input, options.copy(mediaType = step.str("media_type")))
                }
            },
            "read_range" to { c, _, step ->
                val version = if (step["version_id"] is JsonNull) null else step.id("version_id")
                val start = step.getValue("start").jsonPrimitive.long
                val end = step.getValue("end").jsonPrimitive.longOrNull
                val reader =
                    try {
                        c.openReader(step.id("id"), ReadOptions(version, start, end))
                    } catch (_: InvalidArgumentException) {
                        throw WrongResult("INVALID_RANGE")
                    }
                val got = hex(reader.use { it.readBytes() })
                if (got != step.str("bytes")) throw WrongResult("read $got, not ${step.str("bytes")}")
            },
            "create_file_with_content" to { c, s, step ->
                s.ids.push(step.id("id"))
                s.ids.push(step.id("new_version_id"))
                val sealedName = step.flag("sealed_name")
                val version = notes(step).copy(mediaType = step.str("media_type"))
                val pieces = step["pieces"]?.jsonArray
                if (pieces == null) {
                    c.createFile(
                        step.id("parent"),
                        step.str("name"),
                        FileOptions(sealedName, Content.of(step.str("content").toByteArray(Charsets.UTF_8)), version),
                    )
                } else {
                    // one stream per piece: a read returns at most one piece
                    val streams = pieces.map { it.jsonPrimitive.content.toByteArray(Charsets.UTF_8).inputStream() }
                    val input = java.io.SequenceInputStream(java.util.Collections.enumeration(streams))
                    c.createFile(
                        step.id("parent"),
                        step.str("name"),
                        FileOptions(sealedName, Content.of(input), version),
                    )
                }
            },
            "set_head" to { c, _, step -> c.setHead(step.id("id"), step.id("version_id")) },
            "revert" to { c, s, step ->
                s.ids.push(step.id("new_version_id"))
                c.revert(step.id("id"), step.id("version_id"), notes(step))
            },
            "soft_delete_version" to { c, _, step -> c.trash.deleteVersion(step.id("id"), step.id("version_id")) },
            "restore_version" to { c, _, step -> c.trash.restoreVersion(step.id("id"), step.id("version_id")) },
            "set_keep_copies" to { c, _, step ->
                c.setKeepCopies(step.id("id"), (step["value"] as? JsonPrimitive)?.takeIf { it !is JsonNull }?.long)
            },
            "empty_trash" to { c, _, _ -> c.trash.empty() },
            "gc_blobs" to { c, _, _ -> c.maintenance.collectGarbage() },
            "set_preview" to { c, _, step ->
                c.previews.set(step.id("id"), unhex(step.str("image")), step.getValue("max_px").jsonPrimitive.int)
            },
            "use_as_container_preview" to { c, _, step -> c.previews.useAsContainer(step.id("id")) },
            "remove_previews" to { c, _, step -> c.previews.remove(step.id("id")) },
            "sign_version" to { c, s, step -> sign(c, s, step, step.id("id"), step.id("version_id")) },
            "sign_container" to { c, s, step -> sign(c, s, step, null, null) },
            "verify" to { c, _, step ->
                val status = c.signatures.verify(step.id("id"))
                if (status.text != step.str("result")) throw WrongResult("verify gives $status, want ${step["result"]}")
            },
            "add_password" to { c, s, step -> addSecret(c, s, step) },
            "add_key" to { c, s, step -> addSecret(c, s, step) },
            "unlock" to { c, _, step ->
                val password = step.strOrNull("password")
                if (password !=
                    null
                ) {
                    c.encryption.unlock(password)
                } else {
                    c.encryption.unlockWithKey(unhex(step.str("raw_key")))
                }
            },
            "lock" to { c, _, _ -> c.encryption.lock() },
            "remove_key" to { c, _, step -> c.encryption.removeKey(step.id("id")) },
            "seal" to { c, _, step -> c.encryption.seal(step.id("id")) },
            "copy" to { c, s, step ->
                for (i in step.getValue("new_ids").jsonArray) s.ids.push(Id.parse(i.jsonPrimitive.content))
                s.ids.rootWhenEmpty = true
                c.copy(step.id("id"), step.id("parent"), step.strOrNull("name"))
            },
            "import" to { c, s, step -> import(c, s, step) },
            "export" to { c, s, step -> export(c, s, step) },
            "sql" to { _, s, step -> sql(s, step) },
            "seal_value" to { c, s, step ->
                val plain = step.str("plain").toByteArray()
                val sealed = c.encryption.sealValue(step.str("table"), step.str("column"), rowOf(step), plain)
                rawDb(s.container()) { db ->
                    db.prepareStatement(step.str("sql")).use { st ->
                        st.setBytes(1, sealed)
                        assertEquals(1, st.executeUpdate())
                    }
                }
            },
            "open_value" to { c, s, step ->
                val plain = openValue(c, s, step)
                if (plain != step.str("plain")) throw WrongResult("opened $plain")
            },
            "set_node_property" to { c, _, step ->
                c.nodeProperties.set(step.id("id"), step.str("key"), step.str("value"))
            },
            "remove_node_property" to { c, _, step -> c.nodeProperties.remove(step.id("id"), step.str("key")) },
            "register_extension" to { c, _, step ->
                c.extensions.register(step.str("name"), step.str("purpose"), step.strOrNull("owner"))
            },
            "remove_extension" to { c, _, step -> c.extensions.remove(step.str("name")) },
            "search" to { c, _, step -> search(c, step) },
            "rekey" to { c, s, step ->
                s.ids.push(step.id("id"))
                queueDataKey(s, step)
                val label = step.strOrNull("label") ?: ""
                val password = step.strOrNull("password")
                if (password != null) {
                    c.encryption.rekeyWithPassword(password, label)
                } else {
                    c.encryption.rekeyWithKey(unhex(step.str("raw_key")), label)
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

    /** A `sign_version` (of [version] in [file]) or `sign_container` step, with the step's Ed25519 key. */
    private fun sign(c: Container, s: Scripted, step: JsonObject, file: Id?, version: Id?) {
        s.ids.push(step.id("new_signature_id"))
        val signer = step.strOrNull("signer") ?: ""
        if (version != null) {
            c.signatures.signVersion(file!!, version, testKey(step), signer)
        } else {
            c.signatures.signContainer(testKey(step), signer)
        }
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
        if (password !=
            null
        ) {
            c.encryption.addPassword(password, label)
        } else {
            c.encryption.addKey(unhex(step.str("raw_key")), label)
        }
    }

    /** Runs one step and returns `ok` or the error code. */
    internal fun runStep(c: Container, s: Scripted, step: JsonObject): String {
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
            } catch (_: DamagedArchiveException) {
                "DAMAGED_ARCHIVE"
            } catch (_: UnportableNameException) {
                "UNPORTABLE_NAME"
            } catch (_: TooLargeForZipException) {
                "TOO_LARGE_FOR_ZIP"
            } catch (e: AmqhoraException) {
                "unexpected error: $e"
            }
        s.ids.reset()
        s.random.reset()
        return result
    }

    internal fun scripted(now: Long) = Scripted(ScriptedClock(now), ScriptedIds(), ScriptedRandom())

    /** A new container of a case, in memory or in a file at [path]. */
    private fun newContainer(case: JsonObject, containerId: Id, path: Path? = null): Pair<Container, Scripted> {
        val s = scripted(case.getValue("created_at").jsonPrimitive.long)
        s.ids.push(containerId)
        val options =
            CreateOptions(
                open = OpenOptions().withSources(s.clock, s.ids, s.random, argon2MemoryKib = 8, argon2Passes = 1),
                chunkSize = case.getValue("chunk_size").jsonPrimitive.int,
            )
        val c = if (path == null) Container.createInMemory(options) else Container.create(path, options)
        s.ids.reset()
        return c to s
    }

    internal fun conformanceFile(name: String): JsonObject {
        val doc = conformanceJson(name).jsonObject
        assertEquals("amqhora-conformance/1", doc.str("format"), name)
        assertTrue(doc.getValue("cases").jsonArray.isNotEmpty(), "$name has no cases")
        return doc
    }

    /** Runs every read of a case on its final state (conformance/README.md, "Reads"); what differs, if anything. */
    private fun checkReads(c: Container, s: Scripted, case: JsonObject): String? {
        val reads = (case["reads"] as? JsonArray) ?: return null

        fun ids(list: List<Id>): JsonElement = JsonArray(list.map { JsonPrimitive(it.hex()) })
        for (element in reads) {
            val r = element.jsonObject
            val id = { Id.parse(r.str("id")) }
            var key = "ids"
            var got: JsonElement = JsonNull
            val code =
                try {
                    got =
                        when (r.str("read")) {
                            "children" -> ids(c.children(id()).map { it.id })
                            "is_in_trash" -> JsonPrimitive(c.trash.contains(id())).also { key = "value" }
                            "path_of" -> JsonPrimitive(c.pathOf(id())).also { key = "path" }
                            "node_at" -> JsonPrimitive(c.nodeAt(r.str("path")).id.hex()).also { key = "id" }
                            "versions" -> ids(c.versions(id()).map { it.id })
                            "get_preview" -> {
                                key = "max_px"
                                c.previews.get(id(), r.getValue("min_px").jsonPrimitive.int)?.let {
                                    JsonPrimitive(it.maxPx)
                                }
                                    ?: JsonNull
                            }
                            "signatures" -> ids(c.signatures.all().map { it.id })
                            "open_value" -> JsonPrimitive(openValue(c, s, r)).also { key = "plain" }
                            else -> error("unknown read ${r.str("read")}")
                        }
                    "ok"
                } catch (e: FormatException) {
                    e.code
                }
            val what = "${r.str("read")} ${r["id"]}${r["path"]}"
            if (code != r.str("expect")) return "$what: got $code, want ${r.str("expect")}"
            if (code == "ok" && got != r.getValue(key)) return "$what: got $got, want ${r[key]}"
        }
        return null
    }

    /**
     * Runs one case; returns the first difference, or `null`. With [raw], the container lives in a file, and its
     * canonical raw dump goes to [raw].
     */
    private fun runCase(case: JsonObject, raw: Path?): String? {
        // a case with an sql step keeps its container in a file, which the statement changes on a connection of its own
        val sql = case.getValue("steps").jsonArray.any { it.jsonObject.str("op") == "sql" }
        val dir = if (raw != null || sql) Files.createTempDirectory("amqhora-raw") else null
        val file = dir?.resolve("case.amqhora")
        val (c, s) = newContainer(case, Id.parse("ffffffffffffffffffffffffffffffff"), file)
        s.file = file
        try {
            s.random.startStep(0)
            runSteps(c, s, case)?.let { return it }
            if (raw != null && file != null) {
                Files.createDirectories(raw.parent)
                Files.writeString(raw, case.str("name") + "\n" + rawDump(file))
            }
            return null
        } finally {
            s.exchange.close()
            dir?.toFile()?.deleteRecursively()
        }
    }

    /**
     * The canonical raw dump of conformance/README.md: every row of every table, every column in schema order as
     * SQLite's quote() gives it; meta.created_by, which names the library, left out.
     */
    private fun rawDump(path: Path): String {
        val out = StringBuilder()
        rawDb(path) { db ->
            fun strings(sql: String, vararg args: String): List<String> {
                val found = ArrayList<String>()
                db.prepareStatement(sql).use { st ->
                    args.forEachIndexed { i, a -> st.setString(i + 1, a) }
                    st.executeQuery().use { rs -> while (rs.next()) found.add(rs.getString(1)) }
                }
                return found
            }
            val tables =
                strings(
                    "SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' " +
                        "AND name NOT LIKE 'cache\\_%' ESCAPE '\\' ORDER BY name",
                )
            for (table in tables) {
                val quoted =
                    strings("SELECT name FROM pragma_table_info(?) ORDER BY cid", table)
                        .map { "quote(\"${it.replace("\"", "\"\"")}\")" }
                val where = if (table == "meta") " WHERE key <> 'created_by'" else ""
                out.append(table).append('\n')
                val sql =
                    "SELECT ${quoted.joinToString(" || ',' || ")} FROM \"$table\"$where " +
                        "ORDER BY ${quoted.joinToString(", ")}"
                for (row in strings(sql)) out.append(' ').append(row).append('\n')
            }
        }
        return out.toString()
    }

    /**
     * Where case [i] of [file] writes its canonical raw dump: below the directory AMQHORA_RAW_DUMP_DIR names, if it is
     * set, and only for the slices make conformance-cross compares.
     */
    private fun rawDumpPath(file: String, i: Int): Path? {
        val dir = System.getenv("AMQHORA_RAW_DUMP_DIR")?.takeIf { it.isNotEmpty() } ?: return null
        val slice = file.removeSuffix(".json")
        val compared = "tree content history previews signatures encryption copy exchange metadata values"
        if (slice !in compared.split(' ')) return null
        return Paths.get(dir, "$slice-${(i + 1).toString().padStart(3, '0')}.txt")
    }

    private fun runSteps(c: Container, s: Scripted, case: JsonObject): String? {
        c.use {
            for ((n, element) in case.getValue("steps").jsonArray.withIndex()) {
                val step = element.jsonObject
                (step["now"] as? JsonPrimitive)?.let { s.clock.now = it.long }
                s.random.startStep(n + 1L)
                val expect = step.str("expect")
                // a failing step must change nothing, also nothing a later step would hide
                val before = if (expect != "ok") c.maintenance.dump() else null
                val got = runStep(c, s, step)
                val what = "step ${n + 1} (${step.str("op")} ${step["id"]})"
                if (got != expect) return "$what: got $got, want $expect"
                if (before != null && c.maintenance.dump() != before) return "$what failed but changed the state"
            }
            val dump = c.maintenance.dump()
            val got = Json.parseToJsonElement(dump.toJson())
            if (got != case.getValue("final")) {
                return "final state differs\ngot:  $got\nwant: ${case.getValue("final")}"
            }
            checkReads(c, s, case)?.let { return it }
            // Ed25519 is deterministic, but the dump leaves the signature bytes out: every signature must verify
            for (g in dump.signatures) {
                if (g.scheme == "cms") continue // reserved: verifying is UNSUPPORTED_VERSION, which the steps check
                val status =
                    try {
                        c.signatures.verify(Id.parse(g.id))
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
        for ((i, case) in cases.withIndex()) {
            val error =
                try {
                    runCase(case, rawDumpPath(name, i))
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

    @Test
    fun exchange() = runFile("exchange.json")

    @Test
    fun metadata() = runFile("metadata.json")

    @Test
    fun values() = runFile("values.json")

    /** The steps of a merge case so far, the merges included. */
    private class StepCount {
        private var n = 0L

        fun next(): Long = ++n
    }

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
            val c = Container.open(
                to,
                OpenOptions().withSources(s.clock, s.ids, s.random, argon2MemoryKib = 8, argon2Passes = 1),
            )
            return Side(c, s, to)
        }

        /**
         * Runs [steps] on this copy; [count] counts the steps of the case, whose number gives each step's random
         * stream.
         */
        fun runAll(steps: JsonElement, label: String, count: StepCount): String? {
            for ((n, element) in steps.jsonArray.withIndex()) {
                val step = element.jsonObject
                (step["now"] as? JsonPrimitive)?.let { s.clock.now = it.long }
                s.random.startStep(count.next())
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

    private fun dumpJson(c: Container): JsonElement = Json.parseToJsonElement(c.maintenance.dump().toJson())

    private fun sameJson(what: String, got: JsonElement, want: JsonElement?): String? =
        if (got == want) null else "$what: differs\ngot:  $got\nwant: $want"

    private fun conflictList(conflicts: List<Conflict>): JsonArray = JsonArray(
        conflicts.map {
            JsonObject(mapOf("kind" to JsonPrimitive(it.kind.text), "id" to JsonPrimitive(it.id.hex())))
        },
    )

    /** Merges [from] into [into]; returns "ok" and the conflicts, or the error code and `null`. */
    private fun mergeCode(into: Side, from: Side): Pair<String, List<Conflict>?> = try {
        "ok" to into.c.merge(from.c)
    } catch (e: FormatException) {
        e.code to null
    }

    /**
     * The `between` steps of a merge case: steps on copy a, b or c, and merges of one copy into another. Returns the
     * first difference, or `null`.
     */
    private fun runBetween(steps: JsonArray, sides: Map<String, Side>, count: StepCount): String? {
        for ((n, element) in steps.withIndex()) {
            val step = element.jsonObject
            val label = "between, step ${n + 1} (${step.str("copy")}: ${step.str("op")})"
            val into = sides.getValue(step.str("copy"))
            if (step.str("op") != "merge") {
                into.runAll(JsonArray(listOf(step)), label, count)?.let { return it }
                continue
            }
            into.s.random.startStep(count.next())
            val from = sides.getValue(step.str("from"))
            val fromBefore = dumpJson(from.c)
            val before = dumpJson(into.c)
            val (got, conflicts) = mergeCode(into, from)
            if (got != step.str("expect")) return "$label: got $got, want ${step.str("expect")}"
            if (conflicts != null) {
                sameJson(label, dumpJson(into.c), step["merged"])?.let { return it }
                sameJson("$label: conflicts", conflictList(conflicts), step["conflicts"])?.let { return it }
            } else if (dumpJson(into.c) != before) {
                return "$label: a failed merge changed the state"
            }
            if (dumpJson(from.c) != fromBefore) return "$label: the other copy changed"
        }
        return null
    }

    /**
     * Runs a merge case in one direction, from scratch; returns the first difference, or `null`. With [raw], writes the
     * canonical raw dump of the copy merged into there.
     */
    private fun runMergeCase(case: JsonObject, aFirst: Boolean, raw: Path?): String? {
        val dir = tempDir()
        val count = StepCount()
        var merged: Path? = null
        val aPath = dir.resolve("a.amqhora")
        val (ac, asrc) = newContainer(case, Id.parse("ffffffffffffffffffffffffffffffff"), aPath)
        val a = Side(ac, asrc, aPath)
        var b: Side? = null
        var c: Side? = null
        try {
            a.runAll(case.getValue("base"), "base", count)?.let { return it }
            b =
                if (case.flag("other_container")) {
                    val bPath = dir.resolve("b.amqhora")
                    val (bc, bsrc) = newContainer(case, Id.parse("fffffffffffffffffffffffffffffffe"), bPath)
                    Side(bc, bsrc, bPath)
                } else {
                    a.copyTo(dir.resolve("b.amqhora"))
                }
            val between = case["between"]?.jsonArray ?: JsonArray(emptyList())
            if (between.any {
                    val x = it.jsonObject
                    x["copy"]?.jsonPrimitive?.content == "c" ||
                        x["from"]?.jsonPrimitive?.content == "c"
                }
            ) {
                c = a.copyTo(dir.resolve("c.amqhora"))
            }
            runBetween(between, listOfNotNull("a" to a, "b" to b, c?.let { "c" to it }).toMap(), count)
                ?.let { return it }
            a.runAll(case.getValue("a"), "A", count)?.let { return it }
            b.runAll(case.getValue("b"), "B", count)?.let { return it }
            val (into, from, direction) = if (aFirst) Triple(a, b, "A merges B") else Triple(b, a, "B merges A")
            into.s.random.startStep(count.next())
            val want = if (aFirst) case["conflicts"] else case["conflicts_b"]
            val before = dumpJson(into.c)
            val fromBefore = dumpJson(from.c)
            val (got, conflicts) = mergeCode(into, from)
            if (got != case.str("expect")) return "$direction: got $got, want ${case.str("expect")}"
            val after = dumpJson(into.c)
            if (conflicts != null) {
                sameJson(direction, after, case["merged"])?.let { return it }
                sameJson("$direction: conflicts", conflictList(conflicts), want)?.let { return it }
                if (aFirst) {
                    // a merge that changes nothing reports nothing
                    val again = into.c.merge(from.c)
                    if (again.isNotEmpty()) return "merging again reports $again"
                    sameJson("merging again changes nothing", dumpJson(into.c), case["merged"])?.let { return it }
                    val itself = into.copyTo(dir.resolve("itself.amqhora"))
                    val self = itself.c.use { into.c.merge(it) }
                    if (self.isNotEmpty()) return "merging with itself reports $self"
                    sameJson("merging with itself changes nothing", dumpJson(into.c), case["merged"])?.let { return it }
                }
            } else if (after != before) {
                return "$direction: a failed merge changed the state"
            }
            if (dumpJson(from.c) != fromBefore) return "$direction: the other copy changed"
            merged = into.path
        } finally {
            a.c.close()
            b?.c?.close()
            c?.c?.close()
        }
        if (raw != null) {
            Files.createDirectories(raw.parent)
            Files.writeString(raw, case.str("name") + "\n" + rawDump(merged))
        }
        return null
    }

    /**
     * Where case [i] of merge.json writes the canonical raw dump of the copy merged into, A ([aFirst]) or B: below the
     * directory AMQHORA_RAW_DUMP_DIR names, if it is set.
     */
    private fun mergeRawDumpPath(i: Int, aFirst: Boolean): Path? {
        val dir = System.getenv("AMQHORA_RAW_DUMP_DIR")?.takeIf { it.isNotEmpty() } ?: return null
        return Paths.get(dir, "merge-${(i + 1).toString().padStart(3, '0')}-${if (aFirst) "a" else "b"}.txt")
    }

    @Test
    fun merge() {
        val cases = conformanceFile("merge.json").getValue("cases").jsonArray.map { it.jsonObject }
        val failures = ArrayList<String>()
        for ((i, case) in cases.withIndex()) {
            // both directions, each from scratch; the first also merges twice
            for (aFirst in listOf(true, false)) {
                val error =
                    try {
                        runMergeCase(case, aFirst, mergeRawDumpPath(i, aFirst))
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
        val dump = Json.parseToJsonElement(c.maintenance.dump().toJson()).jsonObject
        assertEquals(
            listOf(
                "nodes",
                "versions",
                "blobs",
                "tombstones",
                "properties",
                "node_properties",
                "extension_tables",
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
