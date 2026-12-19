package org.amqhora

import org.amqhora.testing.dumpJson
import java.nio.file.Files
import java.nio.file.Path
import kotlin.test.Test
import kotlin.test.fail

/**
 * A read-only open does not check CHECK constraints (SPECIFICATION R10), so a row whose values lie outside the
 * schema's domain reaches the reads. Each read that touches such a value gives `CORRUPT`; no read crashes, fails with
 * a driver's error or hands the value on as if it were valid. Every library runs the same table.
 */
class DamagedRowsTest {
    /** A damage; [target] is the node it is in ("f", "d" or "root"); [corrupt] and [ok] name reads of [ALL_READS]. */
    private class Case(
        val name: String,
        val damage: List<String>,
        val target: String = "f",
        val corrupt: List<String> = emptyList(),
        val ok: List<String> = emptyList(),
    )

    private companion object {
        val NODE_READS = listOf("node", "children", "export", "merge")
        val ROOT_READS = listOf("node", "export", "merge")
        val VERSION_READS = listOf("versions", "merge")
        val CONTENT_READS = listOf("read", "stream", "export", "merge")
        val SIG_READS = listOf("sigs", "verify", "merge")
        val KEY_READS = listOf("keys", "unlock", "merge")

        /** The reads of each case; a read the case does not name may succeed or fail with any of the format's codes. */
        val ALL_READS =
            listOf(
                "node",
                "children",
                "versions",
                "read",
                "stream",
                "export",
                "merge",
                "check",
                "dump",
                "props",
                "cprops",
                "previews",
                "sigs",
                "verify",
                "keys",
                "unlock",
                "ext",
            )

        val CASES =
            listOf(
                // nodes
                Case(
                    "a type outside the domain",
                    listOf("UPDATE nodes SET type = 'weird' WHERE name = 'f'"),
                    corrupt = NODE_READS,
                ),
                Case(
                    "is_writable 2",
                    listOf("UPDATE nodes SET is_writable = 2 WHERE name = 'f'"),
                    corrupt = NODE_READS,
                ),
                Case(
                    "is_writable -1",
                    listOf("UPDATE nodes SET is_writable = -1 WHERE name = 'f'"),
                    corrupt = NODE_READS,
                ),
                Case(
                    "is_deletable 2",
                    listOf("UPDATE nodes SET is_deletable = 2 WHERE name = 'f'"),
                    corrupt = NODE_READS,
                ),
                Case(
                    "keep_copies -1",
                    listOf("UPDATE nodes SET keep_copies = -1 WHERE name = 'f'"),
                    corrupt = NODE_READS,
                ),
                Case(
                    "a name that is a number",
                    listOf("UPDATE nodes SET name = 5 WHERE name = 'f'"),
                    corrupt = NODE_READS,
                ),
                Case(
                    "a name that is a real",
                    listOf("UPDATE nodes SET name = 1.5 WHERE name = 'f'"),
                    corrupt = NODE_READS,
                ),
                Case("an empty name", listOf("UPDATE nodes SET name = '' WHERE name = 'f'"), corrupt = NODE_READS),
                Case(
                    "a name with a slash",
                    listOf("UPDATE nodes SET name = 'a/b' WHERE name = 'f'"),
                    corrupt = NODE_READS,
                ),
                Case("the name ..", listOf("UPDATE nodes SET name = '..' WHERE name = 'f'"), corrupt = NODE_READS),
                Case(
                    "a name with a line feed",
                    listOf("UPDATE nodes SET name = 'a' || char(10) || 'b' WHERE name = 'f'"),
                    corrupt = NODE_READS,
                ),
                Case(
                    "a name of 256 bytes",
                    listOf("UPDATE nodes SET name = printf('%.256c', 'n') WHERE name = 'f'"),
                    corrupt = NODE_READS,
                ),
                Case(
                    "a sealed name without name_mac",
                    listOf("UPDATE nodes SET name = x'0102' WHERE name = 'f'"),
                    corrupt = NODE_READS,
                ),
                Case(
                    "a sealed name with a name_mac of 1 byte",
                    listOf("UPDATE nodes SET name = x'0102', name_mac = x'01' WHERE name = 'f'"),
                    corrupt = NODE_READS,
                ),
                Case(
                    "a plain name with a name_mac",
                    listOf("UPDATE nodes SET name_mac = zeroblob(32) WHERE name = 'f'"),
                    corrupt = NODE_READS,
                ),
                Case(
                    "a node ID of 1 byte",
                    listOf("UPDATE nodes SET id = x'01' WHERE name = 'f'"),
                    corrupt = listOf("children", "export", "merge"),
                ),
                Case(
                    "a folder without a parent",
                    listOf("UPDATE nodes SET parent_id = NULL WHERE name = 'd'"),
                    "d",
                    listOf("node", "merge"),
                ),
                Case(
                    "a folder with a head",
                    listOf(
                        "UPDATE nodes SET head_version_id = (SELECT head_version_id FROM nodes WHERE name = 'f') " +
                            "WHERE name = 'd'",
                    ),
                    "d",
                    NODE_READS,
                ),
                Case(
                    "a folder with keep_copies 5",
                    listOf("UPDATE nodes SET keep_copies = 5 WHERE name = 'd'"),
                    "d",
                    NODE_READS,
                ),
                Case(
                    "a root in the trash",
                    listOf("UPDATE nodes SET deleted_at = 1 WHERE type = 'root'"),
                    "root",
                    ROOT_READS,
                ),
                Case(
                    "a root with a name",
                    listOf("UPDATE nodes SET name = 'r' WHERE type = 'root'"),
                    "root",
                    ROOT_READS,
                ),
                Case(
                    "times at the limits of 64 bits",
                    listOf(
                        "UPDATE nodes SET created_at = 9223372036854775807, updated_at = -9223372036854775808, " +
                            "changed_at = 9223372036854775807, deleted_at = -9223372036854775808 WHERE name = 'g2'",
                        "UPDATE nodes SET created_at = -9223372036854775808, updated_at = 9223372036854775807, " +
                            "changed_at = -9223372036854775808 WHERE name = 'f'",
                        "UPDATE versions SET created_at = 9223372036854775807, deleted_at = -9223372036854775808 " +
                            "WHERE parent_id IS NULL",
                    ),
                    ok = listOf("node", "children", "versions", "read", "merge"),
                ),
                // versions
                Case(
                    "a version 1.0",
                    listOf("UPDATE versions SET version = '1.0' WHERE parent_id IS NULL"),
                    corrupt = VERSION_READS,
                ),
                Case(
                    "a version x",
                    listOf("UPDATE versions SET version = 'x' WHERE parent_id IS NULL"),
                    corrupt = VERSION_READS,
                ),
                Case(
                    "a media type without a slash",
                    listOf("UPDATE versions SET media_type = 'text'"),
                    corrupt = VERSION_READS,
                ),
                Case("a comment that is a number", listOf("UPDATE versions SET comment = 5"), corrupt = VERSION_READS),
                Case(
                    "a comment of 64 KiB + 1",
                    listOf("UPDATE versions SET comment = printf('%.65537c', 'c')"),
                    corrupt = VERSION_READS,
                ),
                Case(
                    "an author that is a number",
                    listOf("UPDATE versions SET created_by = 5"),
                    corrupt = VERSION_READS,
                ),
                Case(
                    "an author of 1 KiB + 1",
                    listOf("UPDATE versions SET created_by = printf('%.1025c', 'a')"),
                    corrupt = VERSION_READS,
                ),
                // blobs and chunks
                Case(
                    "a blob of size -1",
                    listOf("UPDATE blobs SET size = -1"),
                    corrupt = listOf("versions", "read", "stream", "export", "merge"),
                ),
                Case(
                    "a hash of 1 byte",
                    listOf(
                        "UPDATE blob_chunks SET blob_hash = x'01' " +
                            "WHERE blob_hash = (SELECT blob_hash FROM versions WHERE parent_id IS NULL)",
                        "UPDATE blobs SET hash = x'01' WHERE hash = (SELECT blob_hash FROM versions WHERE parent_id IS NULL)",
                        "UPDATE versions SET blob_hash = x'01' WHERE parent_id IS NULL",
                    ),
                    corrupt = VERSION_READS,
                ),
                Case(
                    "a compression outside the domain",
                    listOf("UPDATE blobs SET compression = 'gzip'"),
                    corrupt = CONTENT_READS,
                ),
                Case(
                    "an encryption outside the domain",
                    listOf("UPDATE blobs SET encryption = 'rot13'"),
                    corrupt = listOf("versions", "read", "stream", "export", "merge"),
                ),
                Case("a chunk with seq -1", listOf("UPDATE blob_chunks SET seq = -1"), corrupt = CONTENT_READS),
                Case("a chunk of size 0", listOf("UPDATE blob_chunks SET size = 0"), corrupt = CONTENT_READS),
                Case("a chunk of size -1", listOf("UPDATE blob_chunks SET size = -1"), corrupt = CONTENT_READS),
                Case(
                    "a chunk of 64 MiB + 1",
                    listOf("UPDATE blob_chunks SET size = 67108865"),
                    corrupt = CONTENT_READS,
                ),
                // properties
                Case(
                    "an empty node property key",
                    listOf("UPDATE node_properties SET key = ''"),
                    corrupt = listOf("props", "merge"),
                ),
                Case(
                    "a node property key of 256 bytes",
                    listOf("UPDATE node_properties SET key = printf('%.256c', 'k')"),
                    corrupt = listOf("props", "merge"),
                ),
                Case(
                    "a node property of 64 KiB + 1",
                    listOf("UPDATE node_properties SET value = printf('%.65537c', 'v')"),
                    corrupt = listOf("props", "merge"),
                ),
                Case(
                    "an empty container property key",
                    listOf("UPDATE container_properties SET key = ''"),
                    corrupt = listOf("cprops", "merge"),
                ),
                Case(
                    "a container property of 64 KiB + 1",
                    listOf("UPDATE container_properties SET value = printf('%.65537c', 'v')"),
                    corrupt = listOf("cprops", "merge"),
                ),
                // previews
                Case(
                    "a preview of 8 px",
                    listOf("UPDATE previews SET max_px = 8"),
                    corrupt = listOf("previews", "merge"),
                ),
                Case(
                    "a preview as GIF",
                    listOf("UPDATE previews SET media_type = 'image/gif'"),
                    corrupt = listOf("previews", "merge"),
                ),
                Case(
                    "a preview's encryption outside the domain",
                    listOf("UPDATE previews SET encryption = 'rot13'"),
                    corrupt = listOf("previews", "merge"),
                ),
                // signatures
                Case(
                    "a signature's scope outside the domain",
                    listOf("UPDATE signatures SET scope = 'file'"),
                    corrupt = SIG_READS,
                ),
                Case(
                    "a signature's scheme outside the domain",
                    listOf("UPDATE signatures SET scheme = 'rsa'"),
                    corrupt = SIG_READS,
                ),
                Case(
                    "a container signature with a version",
                    listOf("UPDATE signatures SET scope = 'container'"),
                    corrupt = SIG_READS,
                ),
                Case(
                    "an ed25519 public key of 31 bytes",
                    listOf("UPDATE signatures SET public_key = substr(public_key, 2)"),
                    corrupt = SIG_READS,
                ),
                Case(
                    "an ed25519 signature of 63 bytes",
                    listOf("UPDATE signatures SET signature = substr(signature, 2)"),
                    corrupt = SIG_READS,
                ),
                Case(
                    "a signer of 1 KiB + 1",
                    listOf("UPDATE signatures SET signer = printf('%.1025c', 's')"),
                    corrupt = SIG_READS,
                ),
                // tombstones
                Case(
                    "a tombstone's kind outside the domain",
                    listOf("UPDATE tombstones SET kind = 'file'"),
                    corrupt = listOf("merge"),
                ),
                Case(
                    "a version tombstone without a file",
                    listOf("UPDATE tombstones SET kind = 'version'"),
                    corrupt = listOf("merge"),
                ),
                Case(
                    "a node tombstone with a file",
                    listOf("UPDATE tombstones SET node_id = id"),
                    corrupt = listOf("merge"),
                ),
                Case("a tombstone ID of 1 byte", listOf("UPDATE tombstones SET id = x'01'"), corrupt = listOf("merge")),
                // extension tables
                Case(
                    "an extension table name outside the domain",
                    listOf("UPDATE extension_tables SET name = 'Notes'"),
                    corrupt = listOf("ext", "merge"),
                ),
                Case(
                    "an empty extension purpose",
                    listOf("UPDATE extension_tables SET purpose = ''"),
                    corrupt = listOf("ext", "merge"),
                ),
                Case(
                    "an empty extension owner",
                    listOf("UPDATE extension_tables SET owner = ''"),
                    corrupt = listOf("ext", "merge"),
                ),
                // encryption keys
                Case(
                    "a kdf outside the domain",
                    listOf("UPDATE encryption_keys SET kdf = 'scrypt'"),
                    corrupt = KEY_READS,
                ),
                Case(
                    "argon2id without kdf_params",
                    listOf("UPDATE encryption_keys SET kdf = 'argon2id'"),
                    corrupt = KEY_READS,
                ),
                Case(
                    "raw with kdf_params",
                    listOf("UPDATE encryption_keys SET kdf_params = '{}'"),
                    corrupt = KEY_READS,
                ),
                Case("a wrapping ID of 1 byte", listOf("UPDATE encryption_keys SET id = x'01'"), corrupt = KEY_READS),
                Case("a key ID of 1 byte", listOf("UPDATE encryption_keys SET key_id = x'01'"), corrupt = KEY_READS),
                Case(
                    "a key label of 1 KiB + 1",
                    listOf("UPDATE encryption_keys SET label = printf('%.1025c', 'l')"),
                    corrupt = KEY_READS,
                ),
            )
    }

    /**
     * The outcome of [read]: "ok", a format code, "ERR(…)" for another error of the library, "CRASH(…)" else. A stream
     * fails with a [ContentReadException] that carries the library's error.
     */
    private fun outcome(read: () -> Any?): String = try {
        try {
            read()
        } catch (e: ContentReadException) {
            throw e.error
        }
        "ok"
    } catch (e: FormatException) {
        e.formatCode.name
    } catch (e: AmqhoraException) {
        "ERR(${e.javaClass.simpleName}: ${e.message})"
    } catch (e: Throwable) {
        "CRASH(${e.javaClass.simpleName}: ${e.message})"
    }

    /** Runs [damage] with CHECK constraints, foreign keys and the triggers set aside, then puts the triggers back. */
    private fun damageRows(path: Path, damage: List<String>) {
        rawDb(path) { db ->
            val triggers = mutableListOf<Pair<String, String>>()
            db.createStatement().use { st ->
                st.executeQuery("SELECT name, sql FROM sqlite_schema WHERE type = 'trigger'").use {
                    while (it.next()) triggers += it.getString(1) to it.getString(2)
                }
            }
            val statements =
                listOf("PRAGMA foreign_keys = 0", "PRAGMA ignore_check_constraints = 1") +
                    triggers.map { "DROP TRIGGER ${it.first}" } + damage + triggers.map { it.second }
            db.createStatement().use { st -> statements.forEach { st.execute(it) } }
        }
    }

    @Test
    fun damagedRowsOpenedReadOnly() {
        val dir = tempDir()
        val base = dir.resolve("base.amqhora")
        val empty = dir.resolve("empty.amqhora")
        Container.create(base).close()
        Files.copy(base, empty) // the same container, for merges that read every row
        val key = ByteArray(32)
        lateinit var d: Id
        lateinit var f: Id
        lateinit var sig: Id
        Container.open(base).use { c ->
            d = c.createFolder(Id.ROOT, "d")
            f = c.createFile(d, "f")
            c.write(f, "one".toByteArray(), VersionOptions(mediaType = "text/plain", comment = "c", author = "a"))
            val head = c.write(f, "two".toByteArray())
            c.nodeProperties.set(f, "k", "v")
            c.properties.set("ck", "cv")
            c.previews.set(f, byteArrayOf(0x89.toByte()) + "PNG\r\n\u001a\nt".toByteArray(), 64)
            sig = c.signatures.signVersion(f, head, SigningKey.fromSeed(ByteArray(32)), "s")
            c.extensions.register("x_notes", "notes", "app")
            val g = c.createFile(Id.ROOT, "g")
            c.trash.delete(g)
            c.trash.purge(g)
            c.trash.delete(c.createFile(Id.ROOT, "g2"))
            c.encryption.addKey(key, "app")
        }
        val targets = mapOf("f" to (f to d), "d" to (d to Id.ROOT), "root" to (Id.ROOT to Id.ROOT))
        val readOnly = OpenOptions(readOnly = true)
        val failures = mutableListOf<String>()
        for ((i, case) in CASES.withIndex()) {
            val path = dir.resolve("damaged-$i.amqhora")
            Files.copy(base, path)
            damageRows(path, case.damage)
            val (node, parent) = targets.getValue(case.target)
            Container.open(path, readOnly).use { r ->
                val reads: Map<String, () -> Any?> =
                    mapOf(
                        "node" to { r.node(node) },
                        "children" to { r.children(parent) },
                        "versions" to { r.versions(f) },
                        "read" to { r.read(f) },
                        "stream" to { r.openReader(f).use { it.readBytes() } },
                        "export" to { r.export(tempDir().resolve("export.zip"), Archive.ZIP, Id.ROOT) },
                        // into a copy that holds only the root, so that the merge reads every row
                        "merge" to {
                            Container.open(path, readOnly).use { from ->
                                from.encryption.unlockWithKey(key)
                                val into = tempDir().resolve("into.amqhora")
                                Files.copy(empty, into)
                                Container.open(into).use { it.merge(from) }
                            }
                        },
                        "check" to { r.maintenance.check(CheckOptions(content = true)) },
                        "dump" to { r.maintenance.dumpJson() },
                        "props" to { r.nodeProperties.all(f) },
                        "cprops" to { r.properties.all() },
                        "previews" to { r.previews.all(f) },
                        "sigs" to { r.signatures.all() },
                        "verify" to { r.signatures.verify(sig) },
                        "keys" to { r.encryption.keys() },
                        "unlock" to { r.encryption.unlockWithKey(key) },
                        "ext" to { r.extensions.all() },
                    )
                for (name in ALL_READS) {
                    val got = outcome(reads.getValue(name))
                    val problem =
                        when {
                            name in case.corrupt -> if (got != "CORRUPT") "$got, want CORRUPT" else null
                            name in case.ok -> if (got != "ok") "$got, want success" else null
                            got.startsWith("ERR") || got.startsWith("CRASH") ->
                                "$got, want success or one of the format's codes"
                            else -> null
                        }
                    if (problem != null) failures += "${case.name}: $name: $problem"
                }
            }
        }
        if (failures.isNotEmpty()) fail(failures.joinToString("\n"))
    }
}
