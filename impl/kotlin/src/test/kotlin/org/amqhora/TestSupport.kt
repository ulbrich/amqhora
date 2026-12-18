package org.amqhora

import org.amqhora.testing.withSources
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.sql.Connection
import java.sql.DriverManager
import java.util.ArrayDeque
import kotlin.test.assertEquals
import kotlin.test.fail

/** The folder of every temporary directory of the tests; removed with everything in it when the JVM exits. */
private val TEST_ROOT: Path by lazy {
    val root = Files.createTempDirectory("amqhora-test")
    Runtime.getRuntime().addShutdownHook(Thread { deleteTree(root) })
    root
}

/** Removes a folder and everything in it, without following links; what cannot be removed stays. */
fun deleteTree(dir: Path) {
    if (!Files.exists(dir, LinkOption.NOFOLLOW_LINKS)) return
    Files.walk(dir).use { paths ->
        // the deepest first
        paths.sorted(Comparator.reverseOrder()).forEach { runCatching { Files.deleteIfExists(it) } }
    }
}

/** A new temporary directory, removed with everything in it when the JVM exits. */
fun tempDir(): Path = Files.createTempDirectory(TEST_ROOT, "t")

/** A path for a container in a new temporary directory. */
fun tempPath(name: String = "test.amqhora"): Path = tempDir().resolve(name)

/**
 * The tests' one factory of containers: a new one at [path] (default: in a new temporary directory) with a cheap
 * Argon2id cost and [chunkSize]; [open] gives the clock and sources.
 */
fun testContainer(
    path: Path = tempPath(),
    chunkSize: Int = DEFAULT_CHUNK_SIZE,
    open: OpenOptions = OpenOptions(),
): Pair<Container, Path> {
    val options = CreateOptions(open = open.copy(argon2MemoryKib = 8, argon2Passes = 1), chunkSize = chunkSize)
    return Container.create(path, options) to path
}

/** A new container at [path], closed at once. */
fun createClosed(path: Path) {
    Container.create(path).close()
}

fun open(path: Path): Container = Container.open(path)

/** Runs [f] on a plain JDBC connection to the file at [path], as SQLite has it by default (foreign keys off). */
fun <T> rawDb(path: Path, f: (Connection) -> T): T =
    DriverManager.getConnection("jdbc:sqlite:" + path.toAbsolutePath()).use(f)

/** Changes a container behind the library's back, with foreign keys off as SQLite has them by default. */
fun rawSql(path: Path, sql: String) {
    rawDb(path) { db ->
        db.createStatement().use { st ->
            st.executeUpdate("PRAGMA foreign_keys = OFF")
            st.executeUpdate(sql)
        }
    }
}

/** The first column of the first row of a query on the file at [path], as text; `null` without rows. */
fun rawQuery(path: Path, sql: String): String? = rawDb(path) { db ->
    db.createStatement().use { st ->
        st.executeQuery(sql).use { if (it.next()) it.getString(1) else null }
    }
}

/** Runs a statement on the container's own connection, behind the operations' backs. */
fun Container.sql(query: String, vararg args: Any?) {
    locked { it.execute(query, *args) }
}

/** The code of a failed call; fails the test for success or another failure. */
fun code(f: () -> Any?): Code {
    val result =
        try {
            f()
        } catch (e: FormatException) {
            return e.formatCode
        }
    fail("succeeded: $result")
}

fun assertCode(want: Code, message: String? = null, f: () -> Any?) {
    assertEquals(want, code(f), message)
}

/** Bytes from hex digits. */
fun unhex(s: String): ByteArray = fromHex(s) ?: error("not hex: $s")

/** Bytes as lowercase hex digits. */
fun hex(b: ByteArray): String = toHex(b)

/** A clock that always gives the same time. */
class FixedClock(private val ms: Long) : Clock {
    override fun nowMillis(): Long = ms
}

/** A clock the test sets before every step. */
class ScriptedClock(
    @Volatile var now: Long = 0,
) : Clock {
    override fun nowMillis(): Long = now
}

/** Hands out exactly the IDs the test queues. With [rootWhenEmpty], as for copies, a missing ID is the root's. */
class ScriptedIds : IdSource {
    private val queue = ArrayDeque<Id>()

    @Volatile var rootWhenEmpty = false

    @Synchronized
    fun push(id: Id) {
        queue.addLast(id)
    }

    @Synchronized
    fun reset() {
        queue.clear()
        rootWhenEmpty = false
    }

    @Synchronized
    override fun nextId(): Id =
        queue.pollFirst() ?: if (rootWhenEmpty) Id.ROOT else error("the test did not provide an ID")
}

/**
 * Gives the bytes the test queues first, then random ones; after [startStep], those of the deterministic stream of
 * the step instead (conformance/README.md): SHA-256 of the step's number and a block counter, 8 bytes big-endian each.
 */
class ScriptedRandom : RandomSource {
    private val queue = ArrayDeque<ByteArray>()
    private var step: Long? = null
    private var block = 0L
    private var left = ByteArray(0)
    private var at = 0

    /** Restarts the deterministic stream for step [n] (0 before the first step). */
    @Synchronized
    fun startStep(n: Long) {
        step = n
        block = 0
        left = ByteArray(0)
        at = 0
    }

    private fun streamed(buf: ByteArray, n: Long) {
        for (i in buf.indices) {
            if (at == left.size) {
                val seed = java.nio.ByteBuffer.allocate(16).putLong(n).putLong(block++).array()
                left = java.security.MessageDigest.getInstance("SHA-256").digest(seed)
                at = 0
            }
            buf[i] = left[at++]
        }
    }

    @Synchronized
    fun push(b: ByteArray) {
        queue.addLast(b)
    }

    @Synchronized
    fun reset() {
        queue.clear()
    }

    @Synchronized
    override fun fill(buf: ByteArray) {
        val b = queue.pollFirst() ?: return step?.let { streamed(buf, it) } ?: OsRandom.fill(buf)
        assertEquals(b.size, buf.size, "the test queued ${b.size} random bytes, ${buf.size} were asked for")
        b.copyInto(buf)
    }
}

/** Every row of every table of the file at [path], to see that a failed operation changed nothing. */
fun dbSnapshot(path: Path): String {
    val out = StringBuilder()
    rawDb(path) { db ->
        val tables = ArrayList<String>()
        db.createStatement().use { st ->
            st.executeQuery("SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name").use { rs ->
                while (rs.next()) tables.add(rs.getString(1))
            }
        }
        for (table in tables) {
            val lines = ArrayList<String>()
            db.createStatement().use { st ->
                st.executeQuery("SELECT * FROM \"$table\"").use { rs ->
                    val n = rs.metaData.columnCount
                    while (rs.next()) {
                        lines.add((1..n).joinToString("|") { rs.getBytes(it)?.let(::hex) ?: "NULL" })
                    }
                }
            }
            lines.sort()
            out
                .append(table)
                .append('\n')
                .append(lines.joinToString("\n"))
                .append('\n')
        }
    }
    return out.toString()
}

/** A PNG "image" with a tag. */
fun png(tag: String): ByteArray =
    byteArrayOf(0x89.toByte(), 'P'.code.toByte(), 'N'.code.toByte(), 'G'.code.toByte(), 13, 10, 26, 10) +
        tag.toByteArray()

/** Whether [needle] occurs in [haystack]. */
fun contains(haystack: ByteArray, needle: ByteArray): Boolean {
    if (needle.isEmpty()) return true
    outer@ for (i in 0..haystack.size - needle.size) {
        for (j in needle.indices) if (haystack[i + j] != needle[j]) continue@outer
        return true
    }
    return false
}

/** Open options with a cheap Argon2id cost. */
fun cheapOpen(): OpenOptions = OpenOptions().withSources(argon2MemoryKib = 8, argon2Passes = 1)

/** Options with a cheap Argon2id cost and the given chunk size. */
fun cheap(chunkSize: Int): CreateOptions = CreateOptions(open = cheapOpen(), chunkSize = chunkSize)

/** Opens with a cheap Argon2id cost. */
fun openCheap(path: Path): Container = Container.open(path, cheapOpen())

/** A copy with some fields changed: the options are plain classes, without the `copy` of a data class. */
fun VersionOptions.copy(
    mediaType: String? = this.mediaType,
    comment: String = this.comment,
    author: String = this.author,
    sealing: Sealing = this.sealing,
    transaction: ((WriteTx) -> Unit)? = this.transaction,
) = VersionOptions(mediaType, comment, author, sealing, transaction)

/** A copy with some fields changed. */
fun OpenOptions.copy(
    clock: Clock? = testSources?.clock,
    idSource: IdSource? = testSources?.idSource,
    random: RandomSource? = testSources?.random,
    argon2MemoryKib: Int = testSources?.argon2MemoryKib ?: DEFAULT_ARGON2_MEMORY_KIB,
    argon2Passes: Int = testSources?.argon2Passes ?: DEFAULT_ARGON2_PASSES,
    fullSync: Boolean = this.fullSync,
    readOnly: Boolean = this.readOnly,
) = OpenOptions(fullSync, readOnly).withSources(clock, idSource, random, argon2MemoryKib, argon2Passes)
