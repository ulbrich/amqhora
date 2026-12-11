package io.github.ulbrich.amqhora

import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption

// A clean copy to share (SPECIFICATION 2.13, rule R11).

/** [Maintenance.cleanCopy]. */
internal fun Container.writeCleanCopy(path: Path, options: CleanCopyOptions) {
    locked { s ->
        // the name is ours from now on
        Files.newByteChannel(path, StandardOpenOption.WRITE, StandardOpenOption.CREATE_NEW).close()
        var placeholder: Path? = path
        val temporary = path.resolveSibling("${path.fileName}.${randomSuffix()}.tmp")
        var leftover: Path? = temporary
        try {
            // a URI, so that no path is read as one
            s.execute("VACUUM INTO ?", sqliteUri(temporary))
            // foreign_keys and secure_delete are on, as for every container
            val copy = connect(temporary, s.sources())
            try {
                copy.write { it.clean(options.history) }
                copy.conn.exec("VACUUM")
            } finally {
                copy.close()
            }
            Files.move(temporary, path, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
            placeholder = null
            leftover = null
        } finally {
            leftover?.let(::removeDatabaseFiles)
            placeholder?.let { runCatching { Files.deleteIfExists(it) } }
        }
    }
}

/** Removes from a copy what a clean copy leaves out and gives it a new container ID; the caller runs the transaction. */
private fun Session.clean(history: Boolean) {
    // the trash goes as a whole, also what was protected inside it
    val protected = selectIds("id", "FROM nodes WHERE is_deletable = 0")
    conn.exec("UPDATE nodes SET is_deletable = 1 WHERE is_deletable = 0")
    conn.exec("DELETE FROM nodes WHERE deleted_at IS NOT NULL")
    for (id in protected) execute("UPDATE nodes SET is_deletable = 0 WHERE id = ?", id)
    for (file in selectIds("id", "FROM nodes WHERE type = 'file'")) {
        val gone =
            selectIds(
                "v.id",
                "FROM versions v JOIN nodes n ON n.id = v.node_id " +
                    "WHERE v.node_id = ? AND (v.deleted_at IS NOT NULL OR (? AND v.id IS NOT n.head_version_id))",
                file,
                !history,
            )
        removeVersions(file, gone)
    }
    conn.exec("DELETE FROM signatures WHERE scope = 'container'")
    conn.exec("DELETE FROM tombstones")
    conn.exec("DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)")
    dropDerivedTables()
    execute("UPDATE meta SET value = ? WHERE key = 'container_id'", ids.nextId().toString())
}

/**
 * Drops every `cache_` table, the search index included: derived data may hold text of what a clean copy leaves out
 * (rule R11). Virtual tables go first, with their shadow tables.
 */
private fun Session.dropDerivedTables() {
    while (true) {
        val name =
            row(
                listOf("name"),
                "FROM sqlite_schema WHERE type = 'table' AND name LIKE 'cache\\_%' ESCAPE '\\' " +
                    "ORDER BY sql NOT LIKE 'CREATE VIRTUAL%', name LIMIT 1",
            ) { it.text(0) } ?: return
        conn.exec("DROP TABLE \"${name.replace("\"", "\"\"")}\"")
    }
}
