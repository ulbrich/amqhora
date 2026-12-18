// Runs one workload of the Amqhora benchmark on the Kotlin implementation and prints the result as one line of JSON.
// The protocol and the workloads are described in ../README.md; the Dart, Go and Rust programs do exactly the same.
//
// With -repeat n the workload runs n times in this process, each time in a new subfolder with new sources, and the
// result is that of the last run: the figure of a warmed-up JVM. run.sh reports it as "kotlin-warm".

import org.amqhora.Archive
import org.amqhora.CheckOptions
import org.amqhora.Clock
import org.amqhora.Conflict
import org.amqhora.Container
import org.amqhora.CreateOptions
import org.amqhora.FileOptions
import org.amqhora.Id
import org.amqhora.IdSource
import org.amqhora.OpenOptions
import org.amqhora.Problem
import org.amqhora.RandomSource
import org.amqhora.Sealing
import org.amqhora.SignatureStatus
import org.amqhora.SigningKey
import org.amqhora.VersionOptions
import org.amqhora.testing.dumpJson
import org.amqhora.testing.withSources
import java.io.File
import java.io.InputStream
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import kotlin.math.floor
import kotlin.system.exitProcess

// ---------------------------------------------------------------------------------------------------------------------
// Deterministic sources, identical in every language

const val SEED: Long = 0x416d71686f7261L // "Amqhora"

/** The fixed time of the clock, in Unix milliseconds. */
const val T0: Long = 1_700_000_000_000L
const val MEDIA_TYPE = "application/octet-stream"
const val PASSWORD = "correct horse battery staple"

/** The options of every plain write: the media type given, as in the other languages' benchmarks. */
val AS_MEDIA_TYPE = VersionOptions(mediaType = MEDIA_TYPE)

/** SplitMix64 on the JVM's 64-bit integers, which wrap like Go's and Rust's. */
class SplitMix(var state: Long) {
    fun next(): Long {
        state += -0x61c8864680b583ebL // 0x9E3779B97F4A7C15
        var z = state
        z = (z xor (z ushr 30)) * -0x40a7b892e31b1a47L // 0xBF58476D1CE4E5B9
        z = (z xor (z ushr 27)) * -0x6b2fb644ecceee15L // 0x94D049BB133111EB
        return z xor (z ushr 31)
    }
}

/** [size] bytes of the stream `SEED ^ tag << 48 ^ i`: SplitMix64 outputs, little-endian. */
fun content(tag: Long, i: Long, size: Int): ByteArray {
    val r = SplitMix(SEED xor (tag shl 48) xor i)
    val b = ByteArray(size)
    var off = 0
    while (off < size) {
        val v = r.next()
        var j = 0
        while (j < 8 && off + j < size) {
            b[off + j] = (v ushr (8 * j)).toByte()
            j++
        }
        off += 8
    }
    return b
}

/** The container's source of random bytes: one SplitMix64 stream. */
class Rng : RandomSource {
    private val r = SplitMix(SEED xor (0xFFFFL shl 48))
    private val pending = ByteArray(8)
    private var left = 0

    @Synchronized
    override fun fill(buf: ByteArray) {
        for (i in buf.indices) {
            if (left == 0) {
                val v = r.next()
                for (j in 0 until 8) pending[j] = (v ushr (8 * j)).toByte()
                left = 8
            }
            buf[i] = pending[8 - left]
            left--
        }
    }
}

/** The IDs stream‖n, 8 bytes each, big-endian, n from 1. */
class Ids(private val stream: Long) : IdSource {
    private var n = 0L

    @Synchronized
    override fun nextId(): Id {
        n++
        return Id.of(stream, n)
    }
}

/** What a container is created and opened with. */
class Sources(stream: Long, ms: Long) {
    val options = OpenOptions().withSources(clock = Clock { ms }, idSource = Ids(stream), random = Rng())

    fun create(path: Path): Container = Container.create(path, CreateOptions(open = options))

    fun open(path: Path): Container = Container.open(path, options)
}

fun folderName(i: Int) = "folder-%03d".format(i)

fun fileName(i: Int) = "file-%04d.bin".format(i)

// ---------------------------------------------------------------------------------------------------------------------
// The result

class Phase(val name: String, val seconds: Double, val ops: Int, val bytes: Long)

lateinit var dir: Path
var scale = 1.0
var dumpFile: String? = null
var phases = mutableListOf<Phase>()
var sizes = sortedMapOf<String, Long>()
var checks = mutableListOf<String>()
var dumps = linkedMapOf<String, String>() // name to the dump's JSON

/** [n] times the scale factor, rounded, at least [min]. */
fun scaled(n: Int, min: Int): Int {
    val v = floor(n * scale + 0.5).toInt()
    return if (v < min) min else v
}

fun path(name: String): Path = dir.resolve(name)

/** Runs [f] and records it as a phase. */
inline fun <T> timed(name: String, ops: Int, bytes: Long, f: () -> T): T {
    val start = System.nanoTime()
    val v = f()
    phases.add(Phase(name, (System.nanoTime() - start) / 1e9, ops, bytes))
    return v
}

fun size(name: String, file: Path) {
    sizes[name] = Files.size(file)
}

fun takeDump(name: String, c: Container) {
    if (dumpFile != null) dumps[name] = c.maintenance.dumpJson()
}

fun hashAll(parts: List<ByteArray>): String {
    val h = MessageDigest.getInstance("SHA-256")
    for (p in parts) h.update(p)
    return h.digest().joinToString("") { "%02x".format(it) }
}

// ---------------------------------------------------------------------------------------------------------------------
// Workloads

/** Makes [n] files of 4 KiB with one version each: in the root, or in folders of 100 if [folders] is set. */
fun fillFiles(c: Container, n: Int, folders: Boolean): Pair<List<Id>, List<Id>> {
    val files = ArrayList<Id>(n)
    val versions = ArrayList<Id>(n)
    var parent = Id.ROOT
    for (i in 0 until n) {
        if (folders && i % 100 == 0) parent = c.createFolder(Id.ROOT, folderName(i / 100))
        val f = c.createFile(parent, fileName(i))
        files.add(f)
        versions.add(c.write(f, content(1, i.toLong(), 4096), AS_MEDIA_TYPE))
    }
    return files to versions
}

fun tree() {
    val p = path("tree.amqhora")
    val c = Sources(1, T0).create(p)
    val folders = scaled(100, 1)
    timed("create", folders * 100, 0) {
        for (f in 0 until folders) {
            val id = c.createFolder(Id.ROOT, folderName(f))
            for (j in 0 until 99) c.createFile(id, fileName(j))
        }
    }
    takeDump("tree", c)
    c.close()
    size("container", p)
}

fun smallWrites() {
    val p = path("small.amqhora")
    val c = Sources(1, T0).create(p)
    val n = scaled(1000, 1)
    val files = List(n) { c.createFile(Id.ROOT, fileName(it)) }
    val data = List(n) { content(1, it.toLong(), 4096) }
    timed("write", n, n * 4096L) {
        for (i in 0 until n) c.write(files[i], data[i], AS_MEDIA_TYPE)
    }
    takeDump("small", c)
    c.close()
    size("container", p)
}

fun history() {
    val p = path("history.amqhora")
    val c = Sources(1, T0).create(p)
    val f = c.createFile(Id.ROOT, "history.bin")
    c.setKeepCopies(f, 10)
    val n = scaled(500, 12)
    val data = List(n) { content(3, it.toLong(), 16384) }
    timed("write", n, n * 16384L) {
        for (d in data) c.write(f, d, AS_MEDIA_TYPE)
    }
    checks.add("versions=${c.versions(f).size}")
    takeDump("history", c)
    c.close()
    size("container", p)
}

/** Reads [block] [left] times. */
class Repeated(private val block: ByteArray, private var left: Int) : InputStream() {
    private var off = 0

    override fun read(): Int {
        val one = ByteArray(1)
        return if (read(one, 0, 1) < 0) -1 else one[0].toInt() and 0xff
    }

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        if (left == 0) return -1
        if (len == 0) return 0
        val n = minOf(len, block.size - this.off)
        block.copyInto(b, off, this.off, this.off + n)
        this.off += n
        if (this.off == block.size) {
            this.off = 0
            left--
        }
        return n
    }
}

fun large() {
    val p = path("large.amqhora")
    val c = Sources(1, T0).create(p)
    val mib = scaled(256, 1)
    val block = content(4, 0, 1 shl 20)
    val total = mib.toLong() shl 20
    val f = c.createFile(Id.ROOT, "large.bin")
    timed("write", 1, total) { c.write(f, Repeated(block, mib), AS_MEDIA_TYPE) }
    val read = timed("read", 1, total) {
        var read = 0L
        c.openReader(f).use { r ->
            val buf = ByteArray(64 shl 10)
            while (true) {
                val n = r.read(buf)
                if (n < 0) break
                read += n
            }
        }
        read
    }
    checks.add("read_bytes=$read")
    takeDump("large", c)
    c.close()
    size("container", p)
}

fun reads() {
    val p = path("reads.amqhora")
    val c = Sources(1, T0).create(p)
    val n = scaled(1000, 1)
    val (files, _) = fillFiles(c, n, false)
    val got = timed("read", 3 * n, 3L * n * 4096) {
        val got = ArrayList<ByteArray>(3 * n)
        repeat(3) { for (f in files) got.add(c.read(f) ?: ByteArray(0)) }
        got
    }
    checks.add("read=${hashAll(got)}")
    takeDump("reads", c)
    c.close()
}

fun rawKey(): ByteArray = content(5, 0, 32)

fun encryption() {
    val p = path("encryption.amqhora")
    val c = Sources(1, T0).create(p)
    c.encryption.addKey(rawKey(), "bench")
    val n = scaled(1000, 1)
    val data = List(n) { content(1, it.toLong(), 4096) }
    val files = timed("write", n, n * 4096L) {
        List(n) { i ->
            val f = c.createFile(Id.ROOT, fileName(i), FileOptions(sealedName = true))
            c.write(f, data[i], VersionOptions(mediaType = MEDIA_TYPE, sealing = Sealing.SEALED))
            f
        }
    }
    val got = timed("read", n, n * 4096L) { files.map { c.read(it) ?: ByteArray(0) } }
    checks.add("read=${hashAll(got)}")
    takeDump("encryption", c)
    c.close()
    size("container", p)
}

fun unlock() {
    val p = path("unlock.amqhora")
    val s = Sources(1, T0)
    var c = s.create(p)
    c.encryption.addPassword(PASSWORD, "bench")
    c.close()
    c = s.open(p)
    timed("unlock", 1, 0) { c.encryption.unlock(PASSWORD) }
    checks.add("unlocked=${c.encryption.isUnlocked}")
    takeDump("unlock", c)
    c.close()
}

fun seal() {
    val p = path("seal.amqhora")
    val c = Sources(1, T0).create(p)
    val n = scaled(1000, 1)
    fillFiles(c, n, false)
    c.encryption.addKey(rawKey(), "bench")
    timed("seal", 1, n * 4096L) { c.encryption.seal(Id.ROOT) }
    takeDump("seal", c)
    c.close()
    size("container", p)
}

fun signatures() {
    val p = path("signatures.amqhora")
    val c = Sources(1, T0).create(p)
    val n = scaled(1000, 1)
    val (files, versions) = fillFiles(c, n, false)
    val key = SigningKey.fromSeed(ByteArray(32) { it.toByte() })
    val sigs = timed("sign", n, 0) { List(n) { c.signatures.signVersion(files[it], versions[it], key, "Bench Signer") } }
    val valid = timed("verify", n, 0) { sigs.count { c.signatures.verify(it) == SignatureStatus.VALID } }
    checks.add("valid=$valid")
    takeDump("signatures", c)
    c.close()
    size("container", p)
}

fun exchange() {
    val c = Sources(1, T0).create(path("source.amqhora"))
    val n = scaled(1000, 1)
    fillFiles(c, n, true)
    val formats = listOf(
        Triple("zip", Archive.ZIP, "export.zip"),
        Triple("sqlar", Archive.SQLAR, "export.sqlar"),
        Triple("folder", Archive.FOLDER, "export"),
    )
    for ((k, format) in formats.withIndex()) {
        val (name, archive, file) = format
        val out = path(file)
        val exported = timed("export-$name", n, n * 4096L) { c.export(out, archive, Id.ROOT) }
        if (archive != Archive.FOLDER) size(name, out)
        val d = Sources(10L + k, T0).create(path("import-$name.amqhora"))
        val imported = timed("import-$name", n, n * 4096L) { d.import(out, archive, Id.ROOT) }
        checks.add("$name=$exported/$imported")
        takeDump("import-$name", d)
        d.close()
    }
    c.close()
}

fun merge() {
    val base = path("base.amqhora")
    val c = Sources(1, T0).create(base)
    val n = scaled(2000, 4)
    val changed = scaled(500, 1)
    val renamed = scaled(100, 1)
    val (files, _) = fillFiles(c, n, true)
    c.close()
    val pathA = path("a.amqhora")
    val pathB = path("b.amqhora")
    Files.copy(base, pathA, StandardCopyOption.REPLACE_EXISTING)
    Files.copy(base, pathB, StandardCopyOption.REPLACE_EXISTING)

    fun edit(p: Path, stream: Long, ms: Long, from: Int, suffix: String): Container {
        val e = Sources(stream, ms).open(p)
        for (i in from until from + changed) e.write(files[i], content(2, i.toLong(), 4096), AS_MEDIA_TYPE)
        val start = 2 * changed + (from / changed) * renamed
        for (i in start until start + renamed) e.rename(files[i], "file-%04d-%s.bin".format(i, suffix))
        return e
    }

    val a = edit(pathA, 2, T0 + 1000, 0, "a")
    val b = edit(pathB, 3, T0 + 2000, changed, "b")
    val conflicts: List<Conflict> = timed("merge", 1, 0) { a.merge(b) }
    checks.add("conflicts=${conflicts.size}")
    takeDump("merged", a)
    a.close()
    b.close()
    size("container", pathA)
}

fun open() {
    val p = path("open.amqhora")
    val s = Sources(1, T0)
    var c = s.create(p)
    val folders = scaled(100, 1)
    val versions = scaled(1000, 1)
    var written = 0
    for (f in 0 until folders) {
        val id = c.createFolder(Id.ROOT, folderName(f))
        for (j in 0 until 99) {
            val file = c.createFile(id, fileName(j))
            if (written < versions) {
                c.write(file, content(1, written.toLong(), 4096), AS_MEDIA_TYPE)
                written++
            }
        }
    }
    c.close()
    val times = 20
    timed("open", times, 0) { repeat(times) { s.open(p).close() } }
    c = s.open(p)
    takeDump("open", c)
    c.close()
    size("container", p)
}

fun check() {
    val c = Sources(1, T0).create(path("check.amqhora"))
    val n = scaled(1000, 1)
    fillFiles(c, n, false)
    val problems: List<Problem> = timed("check", 1, n * 4096L) { c.maintenance.check(CheckOptions(content = true)) }
    checks.add("problems=${problems.size}")
    takeDump("check", c)
    c.close()
}

val workloads: Map<String, () -> Unit> = mapOf(
    "tree" to ::tree,
    "small-writes" to ::smallWrites,
    "history" to ::history,
    "large" to ::large,
    "reads" to ::reads,
    "encryption" to ::encryption,
    "unlock" to ::unlock,
    "seal" to ::seal,
    "signatures" to ::signatures,
    "exchange" to ::exchange,
    "merge" to ::merge,
    "open" to ::open,
    "check" to ::check,
)

// ---------------------------------------------------------------------------------------------------------------------
// JSON output

fun jsonString(s: String): String = buildString {
    append('"')
    for (ch in s) {
        when {
            ch == '"' -> append("\\\"")
            ch == '\\' -> append("\\\\")
            ch < ' ' -> append("\\u%04x".format(ch.code))
            else -> append(ch)
        }
    }
    append('"')
}

fun resultJson(lang: String, workload: String): String = buildString {
    append("{\"lang\":").append(jsonString(lang))
    append(",\"workload\":").append(jsonString(workload))
    append(",\"scale\":").append(scale)
    append(",\"phases\":[")
    phases.forEachIndexed { i, p ->
        if (i > 0) append(',')
        append("{\"name\":").append(jsonString(p.name)).append(",\"seconds\":").append(p.seconds)
        append(",\"ops\":").append(p.ops)
        if (p.bytes > 0) append(",\"bytes\":").append(p.bytes)
        append('}')
    }
    append("],\"sizes\":{")
    append(sizes.entries.joinToString(",") { "${jsonString(it.key)}:${it.value}" })
    append("},\"check\":[")
    append(checks.joinToString(",") { jsonString(it) })
    append("]}")
}

fun usage(): Nothing {
    System.err.println("usage: bench [-scale f] [-dump file] [-repeat n] <workload> <empty folder>")
    exitProcess(2)
}

fun main(args: Array<String>) {
    var repeat = 1
    val rest = mutableListOf<String>()
    var i = 0
    while (i < args.size) {
        when (args[i]) {
            "-scale" -> scale = args.getOrNull(++i)?.toDoubleOrNull() ?: usage()
            "-dump" -> dumpFile = args.getOrNull(++i) ?: usage()
            "-repeat" -> repeat = args.getOrNull(++i)?.toIntOrNull()?.takeIf { it >= 1 } ?: usage()
            else -> rest.add(args[i])
        }
        i++
    }
    if (rest.size != 2) usage()
    val run = workloads[rest[0]] ?: run {
        System.err.println("bench: unknown workload \"${rest[0]}\"")
        exitProcess(2)
    }
    val top = Path.of(rest[1])
    for (k in 1..repeat) {
        // every repetition starts afresh: new folder, new sources, empty result; the last one is reported
        phases = mutableListOf()
        sizes = sortedMapOf()
        checks = mutableListOf()
        dumps = linkedMapOf()
        dir = if (repeat == 1) top else top.resolve("repeat-$k").also { Files.createDirectories(it) }
        run()
        if (k < repeat) File(dir.toString()).deleteRecursively()
    }
    dumpFile?.let { f ->
        File(f).writeText(dumps.entries.joinToString(",", "{", "}") { "${jsonString(it.key)}:${it.value}" })
    }
    println(resultJson(if (repeat == 1) "kotlin" else "kotlin-warm", rest[0]))
}
