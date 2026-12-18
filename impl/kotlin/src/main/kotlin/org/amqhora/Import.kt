package org.amqhora

import org.sqlite.SQLiteConnection
import java.io.ByteArrayInputStream
import java.io.IOException
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.InvalidPathException
import java.nio.file.LinkOption
import java.nio.file.NotDirectoryException
import java.nio.file.Path
import java.nio.file.StandardOpenOption
import java.nio.file.attribute.BasicFileAttributes
import java.sql.SQLException
import java.util.zip.Inflater

// Import from a folder, a ZIP file or an SQLite Archive (SPECIFICATION 2.13). Archives are untrusted.

/**
 * What [f] gives for [path]. `null`, which only Java can return, is the caller's mistake: [IllegalArgumentException],
 * not `application/octet-stream`.
 */
private fun mediaTypeFrom(f: MediaTypeOf, path: String): String {
    val type: String? = f.mediaTypeOf(path)
    return requireNotNull(type) { "mediaTypeOf gave null for $path" }
}

/**
 * [Container.import], in two passes as [Container.createFile] with a stream: the target's checks in a read transaction and what
 * the archive declares; then, without the lock, the content of every file read, inflated and hashed into a staging
 * table, one piece at a time; then, in one write transaction, the target checked again and the entries imported in
 * order, each with its checks. Reading an entry may fail (a damaged entry, an I/O error): the failure is kept and
 * thrown at that entry's turn inside the transaction, so that an earlier entry's error still wins and the IDs drawn do
 * not depend on when the entry was read. Nothing after a failed entry is read.
 */
internal fun Container.importFrom(path: Path, format: Archive, into: Id, options: ImportOptions): Long {
    // a read-only container fails as every write does, before the target is checked or the source is read
    if (isReadOnly) locked { s -> s.write {} }
    val source: ImportSource =
        translate {
            when (format) {
                Archive.FOLDER -> FolderSource.open(path)
                Archive.ZIP -> ZipSource(ZipReader.open(path))
                Archive.SQLAR -> SqlarSource.open(path)
            }
        }
    source.use {
        val items = source.items
        // before the lock: the callback may call the container
        val mediaTypes =
            items.map { item ->
                val name = decodeUtf8OrNull(item.path)
                when {
                    item.size == null -> ""
                    // a name that is not UTF-8 fails at its entry, before the media type counts
                    name == null -> ""
                    else -> options.mediaTypeOf?.let { mediaTypeFrom(it, name) } ?: OCTET_STREAM
                }
            }
        val sealed = options.sealed
        val sealing = options.contentSealing
        val note = VersionOptions(comment = options.comment, author = options.author, sealing = sealing)
        // the data key's ID and a copy of its content MAC key, to hash content that is sealed; content whose sealing
        // only the file decides is hashed plain, and again with the key when its version is sealed. Without the key,
        // the first file fails as it always did (`NOT_ENCRYPTED`, `LOCKED`)
        val key =
            locked { s ->
                s.read { t ->
                    t.checkImportTarget(into)
                    if (sealing == Sealing.SEALED) t.key?.let { it.id.copyOf() to it.content.copyOf() } else null
                }
            }
        // content that may be sealed waits sealed with a throw-away key: like the current version is plain for a new
        // file, but may be sealed for one the import updates
        val mayBeSealed = sealing == Sealing.SEALED || (sealing == Sealing.LIKE_CURRENT && options.updateExisting)
        try {
            // damage the directory declares, before anything is read
            source.check()
            StagingTable(this, mayBeSealed).use { table ->
                val staged = stageItems(source, items, table, key, info.chunkSize, beforeImportRead)
                return locked { s ->
                    s.write { t ->
                        val top = t.checkImportTarget(into)
                        val folders = HashMap<String, Id>()
                        folders[""] = top
                        var files = 0L
                        for ((k, item) in items.withIndex()) {
                            val size = item.size
                            if (size == null) {
                                t.folderAt(folders, item.path, sealed)
                                continue
                            }
                            val slash = item.path.lastIndexOf('/'.code.toByte())
                            val above = if (slash < 0) ByteArray(0) else item.path.copyOfRange(0, slash)
                            val parent = t.folderAt(folders, above, sealed)
                            val name = utf8Name(item.path.copyOfRange(slash + 1, item.path.size))
                            val file =
                                (if (options.updateExisting) t.fileToUpdate(parent, name, sealed) else null)
                                    ?: t.withNewId {
                                        u,
                                        id,
                                        now,
                                        ->
                                        u.createBody(Kind.FILE, parent, name, sealed, id, now)
                                    }
                            val content = staged[k] ?: throw InternalException("entry $k was not read")
                            // content of one chunk at most was read before the version's ID, larger content once
                            // its checks passed
                            if (size <= t.chunkSize) content.failure?.let { throw it }
                            t.withNewId { u, vid, now ->
                                u.writeBody(file, size, mediaTypes[k], note, content.source, vid, now)
                            }
                            files++
                        }
                        files
                    }
                }
            }
        } finally {
            key?.second?.fill(0)
        }
    }
}

/** The checks of the target of `import`, in the order of SPECIFICATION 3.3: it exists and is a folder. */
private fun Session.checkImportTarget(into: Id): Id {
    val top = existing(into) // NOT_FOUND
    ensure(!top.isFile, Code.NOT_A_FOLDER) { "node $into is a file" }
    return top.id
}

/**
 * The file in [parent] that a file entry named [name] updates with `update_existing`, if one holds the name and is not
 * soft-deleted. First the checks of `create_file` that come before its name check, in the order of SPECIFICATION 3.3,
 * without those of a new ID: the name is valid, the parent a folder outside the trash, and the key there if the
 * import seals names ([sealed]) or the folder holds names of the other kind, as comparing a plain name with a sealed
 * one needs it.
 */
private fun Session.fileToUpdate(parent: Id, name: String, sealed: Boolean): Id? {
    ensure(isValidName(name), Code.INVALID_NAME) { "invalid name" }
    val p = need(nodeOrNull(parent), Code.NOT_FOUND) { "no node $parent" }
    ensure(!p.isFile, Code.NOT_A_FOLDER) { "node $parent is a file" }
    ensure(!inTrash(parent), Code.IN_TRASH) { "the parent is in the trash" }
    if (keyNeededForName(sealed, parent, sealed, Id.ROOT)) requireKey() // NOT_ENCRYPTED, LOCKED
    return selectIds(
        "id",
        "FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND type = 'file' " +
            "AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?)",
        parent,
        name,
        nameMac(name),
    ).firstOrNull()
}

/** The content of one entry, staged: its source, and what reading it threw, if it failed. */
private class StagedItem(val source: ContentSource, val failure: Throwable?)

/**
 * Reads the content of every file among [items] into [table], in order, in chunks of [chunkSize] bytes, with no lock
 * held but for each insert; stops after the first entry that fails to read. Sealed content ([key] given) is hashed with
 * the data key's content MAC key. The result has an entry for every file read, failed or not.
 */
private fun stageItems(
    source: ImportSource,
    items: List<ImportItem>,
    table: StagingTable,
    key: Pair<ByteArray, ByteArray>?,
    chunkSize: Int,
    beforeRead: ((Int) -> Unit)?,
): Map<Int, StagedItem> {
    val staged = HashMap<Int, StagedItem>()
    for ((k, item) in items.withIndex()) {
        val size = item.size ?: continue
        beforeRead?.invoke(k)
        val hashing = Hasher(key?.second)
        var chunks = 0L
        // an error of the table (a closed container) is not the entry's
        var ours: Throwable? = null
        val failure =
            try {
                eachPiece({ source.open(k) }, size, chunkSize) { b, n ->
                    try {
                        hashing.update(b, 0, n)
                        table.insert(k, chunks, b, n)
                        chunks++
                    } catch (e: Throwable) {
                        ours = e
                        throw e
                    }
                }
                null
            } catch (e: Exception) {
                ours?.let { throw it }
                e
            }
        val sum = if (failure == null) hashing.finish() else null
        staged[k] = StagedItem(table.source(k, key?.first, sum, chunks, failure, rehash = true), failure)
        if (failure != null) break
    }
    return staged
}

/** A part of an imported path as a name: `INVALID_NAME` unless it is UTF-8. Creating the node checks the rest. */
private fun utf8Name(name: ByteArray): String =
    decodeUtf8OrNull(name) ?: throw fail(Code.INVALID_NAME, "an archive name is not UTF-8")

/** Bytes as a string of the same length, one character per byte: a key that tells all byte strings apart. */
private fun byteKey(b: ByteArray, length: Int = b.size): String = String(b, 0, length, Charsets.ISO_8859_1)

/**
 * The folder at [path] (`/` between the parts) below the import's target: found among the folders not in the trash,
 * or created, and every folder above it too, from the top down. It walks without recursion: creating a folder too
 * deep fails with `NESTED_TOO_DEEP` however long the path is. A name that is not UTF-8 is `INVALID_NAME` where the
 * folder would be created.
 */
private fun Session.folderAt(folders: HashMap<String, Id>, path: ByteArray, sealed: Boolean): Id {
    folders[byteKey(path)]?.let { return it }
    var parent = folders.getValue("")
    var start = 0
    while (start <= path.size) {
        var end = start
        while (end < path.size && path[end] != '/'.code.toByte()) end++
        val key = byteKey(path, end)
        val known = folders[key]
        if (known != null) {
            parent = known
        } else {
            // no folder of a valid file has such a name, so it is created, and creating checks the name first
            val name = utf8Name(path.copyOfRange(start, end))
            val existing =
                selectIds(
                    "id",
                    "FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND type = 'folder' " +
                        "AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?)",
                    parent,
                    name,
                    nameMac(name),
                )
            val above = parent
            parent = existing.firstOrNull()
                ?: withNewId { s, id, now -> s.createBody(Kind.FOLDER, above, name, sealed, id, now) }
            folders[key] = parent
        }
        start = end + 1
    }
    return parent
}

internal fun changed(): DamagedArchiveException = damaged("content changed or is not as long as declared")

/**
 * Reads content in pieces of [pieceSize] bytes (the last may be shorter) and fails once it is longer, or at the end
 * shorter, than [size].
 */
private fun eachPiece(open: () -> InputStream, size: Long, pieceSize: Int, f: (ByteArray, Int) -> Unit) {
    open().use { r ->
        val buf =
            ByteArray(
                maxOf(
                    1L,
                    minOf(
                        pieceSize.toLong(),
                        if (size ==
                            Long.MAX_VALUE
                        ) {
                            size
                        } else {
                            size + 1
                        },
                    ),
                ).toInt(),
            )
        var total = 0L
        while (true) {
            var n = 0
            var eof = false
            while (n < buf.size) {
                val got = r.read(buf, n, buf.size - n)
                if (got < 0) {
                    eof = true
                    break
                }
                n += got
            }
            total += n
            if (total > size) throw changed()
            if (n > 0) f(buf, n)
            if (eof) break
        }
        if (total != size) throw changed()
    }
}

/** One entry of an import: a folder ([size] is `null`) or a file; [path] has `/` between the parts, as bytes. */
private class ImportItem(val path: ByteArray, val size: Long?)

/** What an import reads: its entries, and the content of each file. */
private interface ImportSource : AutoCloseable {
    val items: List<ImportItem>

    /** Checks what the source declares of its entries, once the import's target is checked. */
    fun check() {}

    /** The content of item [k]; each call reads it from the start. */
    fun open(k: Int): InputStream

    override fun close() {}
}

/**
 * A folder of the file system, without following links; files are read when they are imported. Each file is opened
 * with `O_NOFOLLOW` and must then be the one listed (the same file key: device and inode), so that a link or another
 * file put in its place, or in place of a folder above it, after the listing is not read.
 */
private class FolderSource(
    override val items: List<ImportItem>,
    private val paths: List<Path?>,
    private val keys: List<Any?>,
) : ImportSource {
    override fun open(k: Int): InputStream {
        val path = paths[k] ?: throw InternalException("a folder has no content")
        val key = keys[k]
        val stream =
            try {
                Files.newInputStream(path, LinkOption.NOFOLLOW_LINKS)
            } catch (e: IOException) {
                // ELOOP: a link now; or another file: content that changed
                if (Files.isSymbolicLink(path) || (key != null && fileKey(path).let { it != null && it != key })) {
                    throw changed()
                }
                throw e
            }
        try {
            // the JDK cannot read the attributes of an open file, so those of the path, once it is open
            if (key != null && fileKey(path) != key) throw changed()
        } catch (e: Throwable) {
            stream.close()
            throw e
        }
        return stream
    }

    private fun fileKey(path: Path): Any? = try {
        Files.readAttributes(path, BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS).fileKey()
    } catch (_: IOException) {
        null
    }

    /** One entry of a folder with its name as bytes. */
    private class Entry(val path: Path, val name: ByteArray)

    companion object {
        fun open(root: Path): FolderSource {
            // the root itself may be a link
            if (!Files.readAttributes(root, BasicFileAttributes::class.java).isDirectory) {
                throw NotDirectoryException(root.toString())
            }
            val base = root.toRealPath()
            val items = ArrayList<ImportItem>()
            val paths = ArrayList<Path?>()
            // where the file system has them (null on some): device and inode
            val keys = ArrayList<Any?>()
            // per folder on the way down: its path and the entries still to go, a stack rather than recursion
            val stack = ArrayList<Pair<ByteArray, Iterator<Entry>>>()
            stack.add(ByteArray(0) to sortedEntries(base).iterator())
            while (stack.isNotEmpty()) {
                val (prefix, rest) = stack.last()
                if (!rest.hasNext()) {
                    stack.removeAt(stack.size - 1)
                    continue
                }
                val e = rest.next()
                val path = prefix + e.name
                val attrs = Files.readAttributes(e.path, BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS)
                if (attrs.isDirectory) {
                    items.add(ImportItem(path, null))
                    paths.add(null)
                    keys.add(null)
                    stack.add(path + '/'.code.toByte() to sortedEntries(e.path).iterator())
                } else if (attrs.isRegularFile) {
                    items.add(ImportItem(path, attrs.size()))
                    paths.add(e.path)
                    keys.add(attrs.fileKey())
                } // links and special files are skipped
            }
            return FolderSource(items, paths, keys)
        }

        /** The entries of a folder, by the bytes of their names. */
        private fun sortedEntries(dir: Path): List<Entry> {
            val entries = Files.newDirectoryStream(dir).use { s -> s.map { Entry(it, nameBytes(dir, it)) } }
            return entries.sortedWith { a, b -> compareBytes(a.name, b.name) }
        }

        /**
         * The name of [entry] as bytes. The JVM decodes a name that is not UTF-8 with U+FFFD in place of what it
         * cannot decode; such a name gets a byte that is never UTF-8 (0xFF), so that it fails as one that is not
         * UTF-8. A name that really holds U+FFFD names the same file when encoded again.
         */
        private fun nameBytes(dir: Path, entry: Path): ByteArray {
            val name = entry.fileName.toString()
            val bytes = name.toByteArray(Charsets.UTF_8)
            if ('\uFFFD' !in name) return bytes
            val same =
                try {
                    Files.isSameFile(dir.resolve(name), entry)
                } catch (_: IOException) {
                    false
                } catch (_: InvalidPathException) {
                    false
                }
            return if (same) bytes else bytes + 0xff.toByte()
        }
    }
}

/** A ZIP file; content is checked against its size and CRC-32 while it is read. */
private class ZipSource(private val zip: ZipReader) : ImportSource {
    override val items: List<ImportItem> =
        zip.entries.map { ImportItem(it.name.toByteArray(Charsets.UTF_8), if (it.isDir) null else it.size) }

    override fun check() {
        zip.check()
    }

    override fun open(k: Int): InputStream = zip.reader(zip.entries[k])

    override fun close() {
        zip.close()
    }
}

/** How [SqlarSource.open] finds an item's row again. */
private sealed class SqlarRow {
    /**
     * By the rowid the listing read, so that a crafted `name` column that compares without case (`COLLATE NOCASE`)
     * or ignoring trailing spaces cannot give one entry another's data.
     */
    class Rowid(val rowid: Long) : SqlarRow()

    /** By the exact bytes of its name, in a table without rowid; a name two rows hold is a damaged archive. */
    object Name : SqlarRow()
}

/**
 * The directories and regular files of an SQLite Archive, opened read-only and without trusting its schema; the
 * content of one row is read at a time, inflated piece by piece.
 */
private class SqlarSource(
    private val db: SQLiteConnection,
    override val items: List<ImportItem>,
    /** How each item's row is found again. */
    private val rows: List<SqlarRow>,
    /** A name of the rowid that no column of `sqlar` takes; `null` for a table without rowid. */
    private val rowid: String?,
) : ImportSource {
    override fun close() {
        runCatching { db.close() }
    }

    override fun open(k: Int): InputStream {
        val item = items[k]
        // only an entry with a valid name is read
        val name = utf8Name(item.path)

        fun notBlob() = damaged("the archive entry ${quote(name)} is not a BLOB")
        val row = rows[k]
        val (sql, param) =
            if (row is SqlarRow.Rowid && rowid != null) {
                "FROM sqlar WHERE $rowid = ?" to row.rowid
            } else {
                // the exact bytes, whatever collation the column has
                "FROM sqlar WHERE name = CAST(? AS TEXT) COLLATE BINARY" to item.path
            }
        var stored: ByteArray? = null
        var found = 0
        try {
            db.prepareStatement(typedQuery(listOf("data"), sql)).use { st ->
                st.bindAll(arrayOf(param))
                st.eachRow(1) { r ->
                    if (++found > 1) throw damaged("two archive entries are named ${quote(name)}")
                    stored =
                        when (val d = r.value(0)) {
                            is SqlValue.Blob -> d.bytes
                            SqlValue.Null -> ByteArray(0)
                            else -> throw notBlob()
                        }
                }
            }
        } catch (e: SQLException) {
            throw damaged(e.message ?: "the archive cannot be read")
        }
        val data = stored ?: throw notBlob()
        // zlib-compressed unless it is as long as the file
        if (data.size.toLong() == item.size) return ByteArrayInputStream(data)
        return InflatingStream(ByteArrayInputStream(data), Inflater(false))
    }

    companion object {
        fun open(path: Path): SqlarSource {
            // a file that cannot be read (no permission, a folder) is an I/O error, as for a ZIP file; what SQLite
            // then finds wrong with a readable file is a damaged archive
            FileChannel.open(path, StandardOpenOption.READ).use { it.read(ByteBuffer.allocate(1)) }
            try {
                return read(path)
            } catch (e: DamagedArchiveException) {
                throw e
            } catch (e: FormatException) {
                throw e
            } catch (e: SQLException) {
                throw damaged("not an SQLite Archive: ${e.message}")
            } catch (e: IOException) {
                throw damaged("not an SQLite Archive: ${e.message}")
            } catch (e: AmqhoraException) {
                throw damaged("not an SQLite Archive: ${e.message}")
            }
        }

        private fun read(path: Path): SqlarSource {
            val db = openSqlite(path, OpenMode.READ_ONLY)
            return cleanUpOnFailure({ db.close() }) {
                val kind =
                    db.prepareStatement(
                        typedQuery(listOf("type"), "FROM sqlite_schema WHERE name = 'sqlar' COLLATE NOCASE"),
                    ).use {
                        var type: SqlValue? = null
                        it.eachRow(1) { r -> if (type == null) type = r.value(0) }
                        (type as? SqlValue.Text)?.bytes?.let(::decodeUtf8OrNull)
                    }
                if (kind != "table") throw damaged("not an SQLite Archive: no table sqlar")
                val rowid = rowidName(db)
                val items = ArrayList<ImportItem>()
                val rows = ArrayList<SqlarRow>()
                val cols = listOf("name", "mode", "mtime", "sz", "typeof(data)", rowid ?: "NULL")
                // in the order of the names' bytes, whatever collation the archive declares: the IDs are drawn in
                // this order
                db.prepareStatement(typedQuery(cols, "FROM sqlar ORDER BY name COLLATE BINARY")).use { st ->
                    st.eachRow(cols.size) { r ->
                        val item = sqlarItem(r) ?: return@eachRow
                        items.add(item)
                        rows.add((r.value(5) as? SqlValue.Integer)?.let { SqlarRow.Rowid(it.value) } ?: SqlarRow.Name)
                    }
                }
                SqlarSource(db, items, rows, rowid)
            }
        }

        /** A name of the rowid of `sqlar` that no column of it takes; `null` without rowid or with all three taken. */
        private fun rowidName(db: SQLiteConnection): String? {
            var withoutRowid = false
            db
                .prepareStatement(
                    typedQuery(
                        listOf("wr"),
                        "FROM pragma_table_list WHERE schema = 'main' AND name = 'sqlar' COLLATE NOCASE",
                    ),
                ).use { st -> st.eachRow(1) { r -> withoutRowid = (r.value(0) as? SqlValue.Integer)?.value == 1L } }
            if (withoutRowid) return null
            val columns = HashSet<String>()
            db.prepareStatement(typedQuery(listOf("name"), "FROM pragma_table_xinfo('sqlar')")).use { st ->
                st.eachRow(1) { r ->
                    (r.value(0) as? SqlValue.Text)?.let {
                        columns.add(String(it.bytes, Charsets.ISO_8859_1).lowercase())
                    }
                }
            }
            return listOf("rowid", "_rowid_", "oid").firstOrNull { it !in columns }
        }

        /** One row of `sqlar` as an item; `null` for a link; damaged for a value of the wrong type. */
        private fun sqlarItem(r: Row): ImportItem? {
            fun wrong() = damaged("an SQLite Archive row has a value of the wrong type")
            // checked at the entry, after the target and the whole archive
            val name = (r.value(0) as? SqlValue.Text)?.bytes ?: throw wrong()
            val mode = (r.value(1) as? SqlValue.Integer)?.value ?: throw wrong()
            val mtime = (r.value(2) as? SqlValue.Integer)?.value ?: throw wrong()
            val size = (r.value(3) as? SqlValue.Integer)?.value ?: throw wrong()
            if (size < 0) throw wrong()
            val shown = String(name, Charsets.UTF_8)
            val dataType = (r.value(4) as? SqlValue.Text)?.bytes?.let(::decodeUtf8OrNull)
            if (dataType != "blob" && dataType != "null") {
                throw damaged("the archive entry ${quote(shown)} is not a BLOB")
            }
            if (mtime !in -MAX_SQLAR_SECONDS..MAX_SQLAR_SECONDS) {
                throw damaged("the archive entry ${quote(shown)} has an invalid time")
            }
            return when (mode and 0xf000L) {
                0x4000L -> ImportItem(name, null)
                0x8000L -> ImportItem(name, size)
                else -> null
            }
        }
    }
}
