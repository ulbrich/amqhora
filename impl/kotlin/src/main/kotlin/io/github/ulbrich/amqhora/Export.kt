package io.github.ulbrich.amqhora

import java.io.IOException
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.FileAlreadyExistsException
import java.nio.file.FileSystems
import java.nio.file.FileVisitResult
import java.nio.file.Files
import java.nio.file.InvalidPathException
import java.nio.file.LinkOption
import java.nio.file.Path
import java.nio.file.SimpleFileVisitor
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.nio.file.attribute.BasicFileAttributes
import java.nio.file.attribute.FileTime
import java.nio.file.attribute.PosixFilePermissions
import java.time.Instant
import java.util.concurrent.TimeUnit

// Export as a folder, a ZIP file or an SQLite Archive (SPECIFICATION 2.13).

/** One entry of an export, a folder before what is inside it; [path] has `/` between the parts. */
private class ExportItem(
    val id: Id,
    val path: String,
    /** Unix milliseconds. */
    val modified: Long,
    /** Of the content. */
    val size: Long,
    val isFile: Boolean,
    /** A file's current version; `null` for a folder or a file without content. */
    val version: Version?,
) {
    /** A file's content; empty without a version. */
    fun read(s: Session): ByteArray = version?.let { s.readBlob(it) } ?: ByteArray(0)

    /** Passes a file's content to [f] piece by piece, checked as [readBlob] checks it; nothing without a version. */
    fun eachPiece(s: Session, f: (ByteArray) -> Unit) {
        version?.let { s.eachBlobPiece(it, f) }
    }
}

/** [Container.export]. */
internal fun Container.exportTo(path: Path, format: Archive, from: Id): Long = view { s ->
    val folder = s.existing(from)
    if (folder.isFile) throw fail(Code.NOT_A_FOLDER, "node $from is a file")
    if (s.inTrash(from)) throw fail(Code.IN_TRASH, "node $from is in the trash")
    val items = s.exportItems(from)
    mustNotExist(path)
    when (format) {
        Archive.FOLDER -> s.exportFolder(path, items)
        Archive.ZIP -> s.exportZip(path, items)
        Archive.SQLAR -> s.exportSqlar(path, items)
    }
    items.count { it.isFile }.toLong()
}

/**
 * What an export writes of [folder], a folder before what is inside it, in the order of [Container.children]. It
 * walks with a stack of its own, not by recursion, and a node more than 255 levels below the root, which only a
 * damaged file can hold, is `CORRUPT`: that bounds every path.
 */
private fun Session.exportItems(folder: Id): List<ExportItem> {
    fun tooDeep(id: Id) = fail(Code.CORRUPT, "node $id is more than $MAX_DEPTH levels deep")
    val top = depth(folder)
    if (top > MAX_DEPTH) throw tooDeep(folder)
    val children = sortedChildren(folder, " AND deleted_at IS NULL")
    if (children.isNotEmpty() && top + 1 > MAX_DEPTH) throw tooDeep(children[0].id)
    val items = ArrayList<ExportItem>()
    // per folder on the way down: its path and the children still to go; the children of the last folder are
    // `stack.size` levels below `folder`
    val stack = ArrayList<Pair<String, Iterator<Node>>>()
    stack.add("" to children.iterator())
    while (stack.isNotEmpty()) {
        val (prefix, rest) = stack.last()
        if (!rest.hasNext()) {
            stack.removeAt(stack.size - 1)
            continue
        }
        val n = rest.next()
        val name = n.name ?: throw fail(Code.LOCKED, "a name is sealed")
        // names are checked when they are read; this keeps an export inside its target even if one slipped through
        if (!isValidName(name)) throw fail(Code.CORRUPT, "node ${n.id} has an invalid name")
        val path = prefix + name
        val head = n.head
        val item =
            if (head != null) {
                val v = version(head)
                ExportItem(n.id, path, v.createdAt, v.size, true, v)
            } else {
                ExportItem(n.id, path, n.updatedAt, 0, n.isFile, null)
            }
        if (!n.isFile) {
            val below = sortedChildren(n.id, " AND deleted_at IS NULL")
            // `n` is `top + stack.size` levels below the root
            if (below.isNotEmpty() && top + stack.size + 1 > MAX_DEPTH) throw tooDeep(below[0].id)
            stack.add("$path/" to below.iterator())
        }
        items.add(item)
    }
    return items
}

/** Names Windows reserves, also with an extension: `CON`, `nul.txt`. */
internal fun reservedName(name: String): Boolean {
    val stem = name.substringBefore('.').map { if (it in 'A'..'Z') it + 32 else it }.joinToString("")
    val points = stem.codePoints().toArray()
    val prefix = String(points, 0, minOf(3, points.size))
    val rest = if (points.size > 3) points.copyOfRange(3, points.size) else IntArray(0)
    return when (prefix) {
        "con", "prn", "aux", "nul" -> rest.isEmpty()
        "com", "lpt" -> rest.size == 1 && (rest[0] in '0'.code..'9'.code || rest[0] in intArrayOf(0xb9, 0xb2, 0xb3))
        else -> false
    }
}

/** Whether a name can be a file name everywhere. */
private fun portable(name: String): Boolean =
    name.none { it in "\\:*?\"<>|" } && !name.endsWith('.') && !name.endsWith(' ') && !reservedName(name)

/**
 * [name] with every code point replaced by its simple lowercase mapping (`UnicodeData.txt`, field 13), as
 * [Character.toLowerCase] of a code point gives it: one for one, without the rule for a final sigma, so `İ` (U+0130)
 * becomes `i`.
 */
internal fun simpleLowercase(name: String): String {
    val out = StringBuilder(name.length)
    name.codePoints().forEach { out.appendCodePoint(Character.toLowerCase(it)) }
    return out.toString()
}

/** Makes a new private folder (0700 where the file system has permissions) next to [path]. */
private fun tempFolder(path: Path): Path {
    val dir = path.toAbsolutePath().parent ?: path.toAbsolutePath()
    val posix = dir.fileSystem.supportedFileAttributeViews().contains("posix")
    while (true) {
        val candidate = dir.resolve(".amqhora-export-${randomSuffix()}")
        try {
            return if (posix) {
                Files.createDirectory(
                    candidate,
                    PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString("rwx------")),
                )
            } else {
                Files.createDirectory(candidate)
            }
        } catch (_: FileAlreadyExistsException) {
            continue
        }
    }
}

/** Removes a folder and everything in it, without following links; errors are ignored. */
private fun removeTree(dir: Path) {
    runCatching {
        Files.walkFileTree(
            dir,
            object : SimpleFileVisitor<Path>() {
                override fun visitFile(file: Path, attrs: BasicFileAttributes): FileVisitResult {
                    Files.deleteIfExists(file)
                    return FileVisitResult.CONTINUE
                }

                override fun postVisitDirectory(d: Path, exc: IOException?): FileVisitResult {
                    Files.deleteIfExists(d)
                    return FileVisitResult.CONTINUE
                }
            },
        )
    }
}

/** Writes what [content] passes to its argument, piece by piece, to [path], which must not exist, and syncs it. */
private fun writeNew(path: Path, content: ((ByteArray) -> Unit) -> Unit) {
    FileChannel.open(path, StandardOpenOption.WRITE, StandardOpenOption.CREATE_NEW).use { ch ->
        content { piece ->
            val buf = ByteBuffer.wrap(piece)
            while (buf.hasRemaining()) ch.write(buf)
        }
        ch.force(true)
    }
}

/**
 * Writes items to a new folder at [path]: built in a temporary folder next to it first, then renamed. Only the
 * temporary folder is ever deleted, and it always is.
 */
private fun Session.exportFolder(path: Path, items: List<ExportItem>) {
    val seen = HashSet<String>()
    for (item in items) {
        if (!portable(item.path.substringAfterLast('/'))) {
            throw UnportableNameException("the name of node ${item.id}")
        }
        // the parent's path is checked already, so a clash is between siblings
        if (!seen.add(simpleLowercase(item.path))) {
            throw UnportableNameException("the name of node ${item.id} differs from another only in case")
        }
    }
    // the temporary folder is private; the export is built in a folder made as usual inside it, so it gets the usual
    // permissions
    val temporary = tempFolder(path)
    try {
        val out = temporary.resolve("out")
        Files.createDirectory(out)
        for (item in items) {
            fun clash() = UnportableNameException("the name of node ${item.id} clashes with another in the file system")
            val target =
                try {
                    item.path.split('/').fold(out) { p, part -> p.resolve(part) }
                } catch (_: InvalidPathException) {
                    throw UnportableNameException("the name of node ${item.id}")
                }
            // never outside the target, whatever a name holds
            if (target.normalize() != target || !target.startsWith(out) || target == out) {
                throw fail(Code.CORRUPT, "node ${item.id} has an invalid name")
            }
            // a file system that folds case or normalises names otherwise; creating only what does not exist stops a
            // clash this misses
            if (Files.exists(target, LinkOption.NOFOLLOW_LINKS)) throw clash()
            try {
                if (!item.isFile) {
                    Files.createDirectory(target)
                    continue
                }
                writeNew(target) { sink -> item.eachPiece(this, sink) }
            } catch (_: FileAlreadyExistsException) {
                throw clash()
            }
            Files.setLastModifiedTime(target, exportFileTime(item.modified))
        }
        moveIntoPlace(out, path)
    } finally {
        removeTree(temporary)
    }
}

/**
 * Renames the finished folder [from] to [to], which must not exist (else [FileAlreadyExistsException]).
 *
 * The JDK offers no rename that refuses to replace its target (`renameat2` with `RENAME_NOREPLACE` on Linux,
 * `renamex_np` with `RENAME_EXCL` on macOS) without native code, and `Files.move` checks for the target before it
 * renames, so an empty folder made at [to] in between would be replaced. On a POSIX file system the target is claimed
 * first instead: an empty folder made there, which fails if anything is there, then [from] renamed over it with
 * `rename(2)` (`ATOMIC_MOVE`), which replaces an empty folder and nothing else. Only someone who removes the claimed
 * folder and makes another in its place in the moment before the rename can still have theirs replaced. Elsewhere
 * (Windows) it checks and moves. [beforeRename] is for tests: it runs between the claim and the rename.
 */
internal fun moveIntoPlace(from: Path, to: Path, beforeRename: () -> Unit = {}) {
    val fs = to.fileSystem
    if (fs != FileSystems.getDefault() || !fs.supportedFileAttributeViews().contains("posix")) {
        mustNotExist(to)
        Files.move(from, to)
        return
    }
    Files.createDirectory(to)

    fun key(): Any? = try {
        Files.readAttributes(to, BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS).fileKey()
    } catch (_: IOException) {
        null
    }
    val claimed = key() ?: throw FileAlreadyExistsException(to.toString(), null, "it was replaced")
    try {
        beforeRename()
        if (key() != claimed) throw FileAlreadyExistsException(to.toString(), null, "it was replaced")
        try {
            Files.move(from, to, StandardCopyOption.ATOMIC_MOVE)
        } catch (e: IOException) {
            // ENOTEMPTY, which the JDK reports as a plain FileSystemException: someone put something into it
            val untouched =
                runCatching { key() == claimed && Files.newDirectoryStream(to).use { !it.iterator().hasNext() } }
                    .getOrDefault(false)
            if (!untouched) throw FileAlreadyExistsException(to.toString(), null, "something was put there")
            throw e
        }
    } catch (e: Throwable) {
        // the claimed folder goes if it is still ours and empty
        runCatching { if (key() == claimed) Files.delete(to) }
        throw e
    }
}

/**
 * Writes a new ZIP file; on failure it removes it. It fails with [TooLargeForZipException] where a ZIP file would
 * need ZIP64, before anything is written if the entry count or sizes tell.
 */
private fun Session.exportZip(path: Path, items: List<ExportItem>) {
    checkZipLimits(items.map { ZipLimitItem(it.id, it.path, it.size, it.isFile) })
    var done = false
    try {
        ZipWriter.create(path).use { w ->
            for (item in items) {
                if (!item.isFile) {
                    w.addDirectory(item.path, item.modified)
                } else {
                    w.addFile(item.path, item.modified, item.size) { sink -> item.eachPiece(this, sink) }
                }
            }
            w.finish()
        }
        done = true
    } finally {
        if (!done) runCatching { Files.deleteIfExists(path) }
    }
}

/** What [checkZipLimits] needs of an export item. */
internal class ZipLimitItem(val id: Id, val path: String, val size: Long, val isFile: Boolean)

/** [TooLargeForZipException] if a ZIP file of these items would need ZIP64 or a name longer than 65,535 bytes. */
internal fun checkZipLimits(items: List<ZipLimitItem>) {
    if (items.size >= ZIP_MAX_ENTRIES) throw TooLargeForZipException("${items.size} entries")
    var directory = 0L
    for (item in items) {
        if (item.size >= ZIP_MAX_SIZE) throw TooLargeForZipException("node ${item.id} has ${item.size} bytes")
        // a folder's name ends with `/`
        val name = item.path.toByteArray(Charsets.UTF_8).size + if (item.isFile) 0 else 1
        if (name > ZIP_MAX_NAME) throw TooLargeForZipException("the path of node ${item.id} has $name bytes")
        directory += CENTRAL_RECORD + name + TIMESTAMP_EXTRA
    }
    if (directory >= ZIP_MAX_SIZE) throw TooLargeForZipException("the directory is too large")
}

/** Writes a new SQLite Archive; on failure it removes it. */
private fun Session.exportSqlar(path: Path, items: List<ExportItem>) {
    Files.newByteChannel(path, StandardOpenOption.WRITE, StandardOpenOption.CREATE_NEW).close()
    var done = false
    try {
        openSqlite(path, OpenMode.READ_WRITE).use { db ->
            db.exec("CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)")
            db.exec("BEGIN")
            db.prepareStatement("INSERT INTO sqlar (name, mode, mtime, sz, data) VALUES (?, ?, ?, ?, ?)").use { st ->
                for (item in items) {
                    var mode = SQLAR_DIRECTORY
                    var size = 0L
                    var data: ByteArray? = null
                    if (item.isFile) {
                        val content = item.read(this)
                        mode = SQLAR_FILE
                        size = content.size.toLong()
                        // stored as is when compressing does not make it smaller
                        val packed = if (content.isEmpty()) content else zlibCompress(content)
                        data = if (packed.isNotEmpty() && packed.size < content.size) packed else content
                    }
                    st.bindAll(arrayOf(item.path, mode, Math.floorDiv(item.modified, 1000L), size, data))
                    st.executeUpdate()
                }
            }
            db.exec("COMMIT")
        }
        done = true
    } finally {
        if (!done) removeDatabaseFiles(path)
    }
}

/** The earliest whole second the JDK passes to the OS exactly (as nanoseconds in a signed 64-bit integer). */
private const val MIN_FILE_SECONDS = -9_223_372_036L

/**
 * The modification time an export sets for [ms] Unix milliseconds: exact where the JDK can pass it on (SPECIFICATION 2.13:
 * the file system keeps what it can), else the nearest time it can pass on.
 *
 * `FileTime.fromMillis` is not used: the JDK hands a time to the OS as nanoseconds since 1970 in a signed 64-bit
 * integer, split into seconds and a nanosecond part that has the sign of the time, and resets a time the OS refuses
 * to 1970. So it is exact only from the year 1677 to 2262, and before 1970 only for whole seconds; a negative time
 * with a fraction of a second becomes the nearest whole second, and a time outside the range its nearest end.
 */
internal fun exportFileTime(ms: Long): FileTime {
    var seconds = Math.floorDiv(ms, 1000L)
    var nanos = Math.floorMod(ms, 1000L) * 1_000_000L
    if (seconds < 0 && nanos != 0L) {
        // between two whole seconds: the nearer, the later one on a tie
        if (nanos >= 500_000_000L) seconds++
        nanos = 0
    }
    if (seconds < MIN_FILE_SECONDS) return FileTime.from(Instant.ofEpochSecond(MIN_FILE_SECONDS))
    if (seconds > Long.MAX_VALUE / 1_000_000_000L ||
        (seconds == Long.MAX_VALUE / 1_000_000_000L && nanos > Long.MAX_VALUE % 1_000_000_000L)
    ) {
        return FileTime.from(Long.MAX_VALUE, TimeUnit.NANOSECONDS)
    }
    return FileTime.from(Instant.ofEpochSecond(seconds, nanos))
}
