package org.amqhora

import java.io.Closeable
import java.io.IOException
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.attribute.BasicFileAttributes
import java.security.MessageDigest
import java.sql.SQLException
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * An open Amqhora container. Its operations run one at a time on one SQLite connection, each in its own transaction:
 * one either succeeds completely or changes nothing. An operation that would change nothing, such as renaming a node
 * to its own name, succeeds without counting a change. A container can be shared between threads.
 *
 * A broken rule of the format is a [FormatException] whose [AmqhoraException.code] is one of the codes of SPECIFICATION 3.2;
 * the checks, and their order, follow the specification (the Lean model in `spec/Amqhora`), so the codes are the same in every
 * implementation. Every other failure is another [AmqhoraException].
 */
public class Container internal constructor(
    private val session: Session,
    /** What the format records about this container. */
    public val info: Info,
    /** The absolute path of the file; `null` in memory. */
    private val file: Path?,
) : Closeable {
    private val mutex = ReentrantLock()
    private var closed = false

    /** The group commit state, outside the lock ([Groups]). */
    internal val groups = Groups()

    /** The open group of writes, if any: its transaction is open on the connection. Guarded by [mutex]. */
    private var group: OpenGroup? = null

    /**
     * Whether a write's body runs now ([grouped]), holding [mutex] inside the write's savepoint: with the caller's
     * callback, clock and ID source. Guarded by [mutex].
     */
    private var inWrite = false

    /** The [WriteTx] of the callback that runs now, inside [inWrite]; `null` if none. Guarded by [mutex]. */
    private var runningTx: WriteTx? = null

    /** Runs before an import reads entry k, without the lock; for tests. */
    @Volatile
    @JvmSynthetic
    internal var beforeImportRead: ((Int) -> Unit)? = null

    /** Runs in a merge after the other copy is read and before anything is written; for tests. */
    @Volatile
    @JvmSynthetic
    internal var beforeMergeApply: (() -> Unit)? = null

    /** The order in which an operation on two containers locks them. */
    internal val serial: Long = CONTAINERS.incrementAndGet()

    public companion object {
        /** Counts the containers this process opened. */
        private val CONTAINERS = AtomicLong()

        /**
         * Makes a new container at [path], which must not exist ([StorageException] with a
         * [java.nio.file.FileAlreadyExistsException]); if creating fails, nothing is left behind. An invalid option is
         * an [InvalidArgumentException].
         */
        @JvmStatic
        @JvmOverloads
        public fun create(path: Path, options: CreateOptions = CreateOptions()): Container = createAt(path, options)

        /** Makes a new container that lives in memory only. */
        @JvmStatic
        @JvmOverloads
        public fun createInMemory(options: CreateOptions = CreateOptions()): Container = createAt(null, options)

        /**
         * Opens an existing container at [path]. It fails with `NOT_A_CONTAINER` if the file is not one (also a
         * directory, or if its schema has unknown triggers or views or lacks a part), `CORRUPT` if it is damaged, and
         * `UNSUPPORTED_VERSION` if it needs a newer version of this library; a missing file is a [StorageException].
         * With [OpenOptions.readOnly], the file is opened for reading only ([isReadOnly]).
         */
        @JvmStatic
        @JvmOverloads
        public fun open(path: Path, options: OpenOptions = OpenOptions()): Container {
            val sources = options.resolve()
            translate {
                if (Files.readAttributes(path, BasicFileAttributes::class.java).isDirectory) {
                    // SQLite cannot open it; like any other file that is not a container
                    throw fail(Code.NOT_A_CONTAINER, "$path is a directory")
                }
                val session = connect(path, sources, options.readOnly)
                return cleanUpOnFailure({ session.close() }) {
                    Container(session, session.verifyOnOpen(), path.toAbsolutePath())
                }
            }
        }

        private fun createAt(path: Path?, o: CreateOptions): Container {
            val sources = o.open.resolve()
            if (o.open.readOnly) throw InvalidArgumentException("a new container cannot be read-only")
            if (o.chunkSize !in 1..MAX_CHUNK_SIZE) {
                throw InvalidArgumentException("chunk size ${o.chunkSize} is not between 1 and $MAX_CHUNK_SIZE")
            }
            val createdBy = utf8OrNull(o.createdBy)
            if (createdBy == null || createdBy.size > MAX_CREATED_BY_BYTES) {
                throw InvalidArgumentException("created-by is longer than $MAX_CREATED_BY_BYTES bytes or not Unicode")
            }
            if (o.documentType != null && !isValidMediaType(o.documentType)) {
                throw InvalidArgumentException("document type ${quote(o.documentType)} is not a media type")
            }
            return translate {
                // fails if the file exists, also when another process creates it now
                if (path != null) Files.createFile(path)
                cleanUpOnFailure({ if (path != null) removeDatabaseFiles(path) }) {
                    val session = connect(path, sources)
                    cleanUpOnFailure({ session.close() }) {
                        Container(session, session.initialize(o), path?.toAbsolutePath())
                    }
                }
            }
        }
    }

    /**
     * Closes the container. Closing twice does nothing; any other operation on a closed container throws
     * [ContainerClosedException], also one that was running and needs the lock again: a streamed write or an unlock
     * between its passes, or a [ContentReader] between its reads.
     */
    override fun close() {
        enter()
        mutex.withLock {
            if (closed) return
            closed = true
            try {
                // the writes of an open group wait for its commit
                settle()
                translate { session.close() }
            } finally {
                // rule R6: back from WAL, if no other connection has the file open; a read-only container never
                // writes the file
                if (!session.readOnly) file?.let { switchFromWal(it) }
            }
        }
    }

    /**
     * Whether the container was opened for reading only ([OpenOptions.readOnly]): every operation that would change it
     * fails with a [DatabaseException].
     */
    public val isReadOnly: Boolean get() = session.readOnly

    /**
     * Opens a new JDBC connection on this container's file, for the app's own tables (rule R12):
     * `x_<vendor>_<name>`, with foreign keys to the core tables. The library runs no SQL on them; this connection is
     * the app's, with what every connection needs: foreign keys on (R3), `trusted_schema` off (R4) and a busy timeout
     * of 5 s, as the library's. Close it when done.
     *
     * It uses this library's driver (`org.xerial:sqlite-jdbc`, an `api` dependency), so both may work on the file at
     * the same time in one process; a write waits for the other's. A file operation and the app's SQL are two
     * transactions: they cannot commit together. A container in memory has no file to open
     * ([InvalidArgumentException]). See the README, "Your own tables and SQL".
     *
     * With [wal], the file goes into WAL mode, so that readers and the one writer do not wait for each other, and the
     * connection opens the WAL at once. A connection that only switched holds no lock until its first read, so a
     * container closing in between would see no other connection and switch the file back to `DELETE` (rule R6).
     * Opened this way, the file stays in WAL mode until the last connection closes.
     *
     * The connection of a read-only container ([isReadOnly]) is read-only as well, with `query_only` on; [wal] is
     * then an [InvalidArgumentException], since switching the journal mode writes the file.
     */
    @JvmOverloads
    public fun openAppConnection(wal: Boolean = false): java.sql.Connection {
        enter()
        val path = mutex.withLock {
            if (closed) throw ContainerClosedException()
            file
        } ?: throw InvalidArgumentException("a container in memory has no file to connect to")
        if (wal &&
            session.readOnly
        ) {
            throw InvalidArgumentException("a read-only container cannot put its file in WAL mode")
        }
        return translate { openAppSqlite(path, wal, session.fullSync, session.readOnly) }
    }

    // -------------------------------------------------------------------------------------------------------------
    // The groups of operations beyond the tree, content and versions

    /** The trash: soft-deleting, restoring and purging nodes and versions. */
    public val trash: Trash = Trash(this)

    /** The app's own container metadata. */
    public val properties: Properties = Properties(this)

    /** Free metadata of single folders and files. */
    public val nodeProperties: NodeProperties = NodeProperties(this)

    /** The register of the tables apps add to the container. */
    public val extensions: Extensions = Extensions(this)

    /** Full-text search over names, some node properties and the content of text files. */
    public val search: Search = Search(this)

    /** The previews of nodes and of the container. */
    public val previews: Previews = Previews(this)

    /** Field encryption: passwords and keys, locking, sealing and rekeying. */
    public val encryption: Encryption = Encryption(this)

    /** Signing versions and the container, and checking signatures. */
    public val signatures: Signatures = Signatures(this)

    /** Checking, repairing and compacting the file, clean copies, unused content and the canonical dump. */
    public val maintenance: Maintenance = Maintenance(this)

    // -------------------------------------------------------------------------------------------------------------
    // The lock and transactions

    /**
     * Runs [body] with the container's lock, after committing an open group of writes (`Commit.kt`): [body] then sees
     * only committed state and may begin a transaction. SQLite and I/O errors become [AmqhoraException]s;
     * [ContainerClosedException] once closed.
     */
    internal fun <T> locked(body: (Session) -> T): T {
        enter()
        return mutex.withLock {
            if (closed) throw ContainerClosedException()
            // a failed commit fails the writes of the group, which learn it
            settle()
            translate { body(session) }
        }
    }

    /**
     * [locked] without committing an open group, for work that may run inside it: the checks a write makes before it
     * reads its content, and the temporary tables it stages content in.
     */
    internal fun <T> lockedJoining(body: (Session) -> T): T {
        enter()
        return mutex.withLock {
            if (closed) throw ContainerClosedException()
            val before = session.rollbacks
            try {
                translate { body(session) }
            } finally {
                // SQLite rolled back the open group's transaction: its writes failed, and later ones start anew
                if (session.rollbacks != before) abandon()
            }
        }
    }

    /**
     * Runs [body] in a read transaction, or inside the open group: for the checks a write makes before it reads its
     * content, which it makes again when it commits. Inside the group, [body] sees the group's writes before they are
     * committed. A write that passes loses nothing by that: it checks again when it commits. If [body] fails inside
     * the group, the group is committed first, so that the error holds against committed state: if the commit fails,
     * [body] runs again, in a read transaction, as the checks saw writes that are gone. On a read-only container it
     * runs in a write transaction, which SQLite refuses.
     */
    internal fun <T> viewJoining(body: (Session) -> T): T = lockedJoining { s ->
        // a read-only connection refuses a write transaction: the write fails before it reads its content
        if (s.readOnly) return@lockedJoining s.write(body)
        if (group == null) return@lockedJoining s.read(body)
        try {
            body(s)
        } catch (e: Throwable) {
            if (group == null || settle() == null) throw e
            s.read(body)
        }
    }

    /**
     * Fails with [InvalidArgumentException] if the thread runs a write's body ([grouped]), such as the callback of
     * [writeFromWith], and so holds the lock inside the write's savepoint: an operation would commit or nest a
     * transaction there. The lock is reentrant, so it would not wait. A callback's call fails its write, also if the
     * callback catches the error.
     */
    private fun enter() {
        if (inWrite && mutex.isHeldByCurrentThread) {
            val e =
                InvalidArgumentException(
                    "a write called its container from inside its transaction; a callback uses the WriteTx it gets",
                )
            throw runningTx?.refuse(e) ?: e
        }
    }

    /** Runs [body] in a write transaction with the time of the call; writes at the same time share commits. */
    internal fun <T> change(body: (Session, Long) -> T): T = grouped { s -> body(s, s.now()) }

    /** Runs [body] in a read transaction, so that it sees one state of the container. */
    internal fun <T> view(body: (Session) -> T): T = locked { s -> s.read(body) }

    /** Runs [body] in a write transaction with a new ID, after checking that the ID is unused; returns the ID. */
    internal fun insertNew(body: (Session, Id, Long) -> Unit): Id = grouped { s -> s.withNewId(body) }

    /**
     * Runs [body] as one write: in a savepoint of the open group, or of a new one. Returns once the write is
     * committed, with what [body] returned, or throws what [body] threw or the commit's error. A write that was
     * [coming] until now passes it, which ends that once the write waits for the lock.
     */
    internal fun <T> grouped(coming: Coming? = null, body: (Session) -> T): T {
        enter()
        groups.waiting.incrementAndGet()
        coming?.close()
        var number = 0L
        var outcome: Result<T>
        var leaveOpen = false
        var committed: Throwable? = null
        mutex.lock()
        try {
            groups.waiting.decrementAndGet()
            if (closed) throw ContainerClosedException()
            val g =
                group ?: run {
                    translate { session.beginGroup() }
                    OpenGroup(groups.begun.incrementAndGet())
                }
            group = g
            number = g.number
            inWrite = true
            val before = session.rollbacks
            // catches everything, so that the write's end below always runs
            outcome = runCatching { translate { session.inSavepoint(body) } }
            inWrite = false
            if (session.rollbacks != before || session.savepointLost) {
                // the group's transaction is gone or in doubt: a write that joined would run without one and
                // commit alone, and the commit would fail although it committed
                committed = abandon()
            } else if (outcome.isFailure && g.members > 0) {
                // its checks saw the writes of the others, not yet committed: its error holds only if they commit;
                // if not, it fails with them
                settle()?.let { outcome = Result.failure(groupFailure(it)) }
            } else {
                if (outcome.isSuccess) g.members++
                // a group without a write in it has nobody to commit it later
                if (g.members in 1 until MAX_GROUP && groups.others()) {
                    // a write that comes commits, or whoever takes the lock after it, or a write of the group that
                    // waited long enough
                    leaveOpen = true
                } else {
                    committed = settle()
                }
            }
        } finally {
            mutex.unlock()
        }
        val value = outcome.getOrElse { throw (it as? CallbackException)?.cause ?: it }
        if (leaveOpen) waitFor(number) else committed?.let { throw groupFailure(it) }
        return value
    }

    /**
     * Waits for the commit of group [number]; if it takes longer than a commit, commits it. An interrupt does not end
     * the wait; the thread's interrupt flag is set again at the end.
     */
    private fun waitFor(number: Long) {
        var interrupted = false
        try {
            while (true) {
                val settled = groups.await(number, groups.patienceNanos()) { interrupted = true }
                if (settled != null) {
                    settled.failure?.let { throw groupFailure(it) }
                    return
                }
                // closing commits the group first
                mutex.withLock { if (group?.number == number) settle() }
            }
        } finally {
            if (interrupted) Thread.currentThread().interrupt()
        }
    }

    /**
     * Commits the open group, if there is one, and lets its writes return; returns the commit's error, which every
     * write of the group gets. Runs holding the lock.
     */
    private fun settle(): Throwable? {
        val g = group ?: return null
        group = null
        val started = System.nanoTime()
        val failure = runCatching { session.conn.exec("COMMIT") }.exceptionOrNull()
        groups.took(System.nanoTime() - started)
        if (failure != null) session.rollback()
        groups.commits.incrementAndGet()
        groups.writes.addAndGet(g.members.toLong())
        groups.publish(g.number, failure)
        return failure
    }

    /**
     * Ends the open group, if there is one, whose transaction SQLite rolled back (or that a write left in doubt): rolls
     * back what may be left of it and fails its writes. Returns the error they get. Runs holding the lock.
     */
    private fun abandon(): Throwable? {
        val g = group ?: return null
        group = null
        session.rollback()
        val failure = SQLException("SQLite rolled back the transaction of a group of writes after an error")
        groups.commits.incrementAndGet()
        groups.publish(g.number, failure)
        return failure
    }

    /** How many writes succeeded through [grouped] so far, and in how many commits; for the tests. */
    internal fun groupCommits(): Pair<Long, Long> = groups.writes.get() to groups.commits.get()

    /**
     * Runs the caller's [callback] of a write with a [WriteTx] on [session] at [now], which ends with it. What the
     * callback throws comes out of the write unchanged, not translated as the library's own errors are. If it returns,
     * the write still fails with the first statement the guard refused or call of the callback on its container
     * ([InvalidArgumentException]), or with the error after which SQLite rolled back the whole transaction.
     */
    internal fun <T> callback(session: Session, now: Long, callback: (WriteTx) -> T): T {
        val tx = WriteTx(session, now)
        runningTx = tx
        val value =
            try {
                callback(tx)
            } catch (e: Throwable) {
                throw CallbackException(e)
            } finally {
                tx.end()
                runningTx = null
            }
        // a refusal, a call of the container, or a transaction SQLite rolled back fails the write even if the
        // callback caught the error
        tx.refused?.let { throw it }
        tx.gone?.let { throw it }
        return value
    }

    // -------------------------------------------------------------------------------------------------------------
    // Reading the tree

    /** The root folder. */
    public fun root(): Node = node(Id.ROOT)

    /** The node with this ID, also if it is in the trash; `NOT_FOUND` for an unknown ID. */
    public fun node(id: Id): Node = view { it.existing(id) }

    /**
     * The nodes directly inside [parent] that are not soft-deleted, sorted by name (byte order; sealed names read as
     * empty while locked), then ID. `NOT_FOUND` for an unknown parent.
     */
    public fun children(parent: Id): List<Node> = view { it.sortedChildren(parent, " AND deleted_at IS NULL") }

    /** [children] including soft-deleted nodes. */
    public fun allChildren(parent: Id): List<Node> = view { it.sortedChildren(parent, "") }

    /**
     * The node at a `/`-separated path from the root, e.g. `Docs/readme.md`. Only nodes outside the trash are found;
     * the empty path is the root, and empty parts are skipped (`/Docs//readme.md` is `Docs/readme.md`). `NOT_FOUND`
     * if there is no such node, `LOCKED` if it could be one with a sealed name.
     */
    public fun nodeAt(path: String): Node = view { it.nodeAt(path) }

    /**
     * The `/`-separated path of a node from the root, e.g. `Docs/readme.md`; empty for the root. `NOT_FOUND` for an
     * unknown ID, `LOCKED` for a path with a sealed name while locked, `CORRUPT` when the chain of parents does not
     * reach the root within 255 names (a loop or a too-deep chain).
     */
    public fun pathOf(id: Id): String = view { it.pathOf(id) }

    // -------------------------------------------------------------------------------------------------------------
    // Changing the tree

    /** Creates a folder in [parent] and returns its ID. */
    @JvmOverloads
    public fun createFolder(parent: Id, name: String, options: NodeOptions = NodeOptions()): Id =
        insertNew { s, id, now -> s.createBody(Kind.FOLDER, parent, name, options.sealedName, id, now) }

    /** Creates a file without content in [parent] and returns its ID; [write] adds content. */
    @JvmOverloads
    public fun createFile(parent: Id, name: String, options: NodeOptions = NodeOptions()): Id =
        insertNew { s, id, now -> s.createBody(Kind.FILE, parent, name, options.sealedName, id, now) }

    /** Renames a node. A soft-deleted node may take a name that is in use. */
    public fun rename(id: Id, name: String): Unit =
        change { s, now -> s.checkRename(id, name)?.let { s.applyMove(it, now) } }

    /**
     * Moves a node into the folder [into], which must not be in the trash, under its own name or [name], in one
     * change. With a name it checks what a move checks, with the name checks of [rename] after the target's lookup;
     * `NAME_TAKEN` is about the new name in [into]. Staying in the same folder is then a [rename], which a folder in
     * the trash allows; a sealed name needs the container unlocked even if it stays (a new one is sealed again).
     * Moving to the same folder under the same name changes nothing.
     */
    @JvmOverloads
    public fun move(id: Id, into: Id, name: String? = null): Unit = change { s, now ->
        val plan = if (name == null) s.checkMove(id, into) else s.checkMoveAs(id, into, name)
        if (plan != null) s.applyMove(plan, now)
    }

    /**
     * The role of a node: what it means to the app, such as `main-document` (the column `nodes.role`, which the format
     * copies but does not interpret); `null` if it has none. `NOT_FOUND` for an unknown ID, `CORRUPT` for a role that
     * is not UTF-8. [Node] does not carry the role, so that a damaged role never stops the node from being read.
     */
    public fun role(id: Id): String? = view { it.role(id) }

    /** Protects a node against deletion, also through a folder above it, or lifts the protection. */
    public fun setDeletable(id: Id, deletable: Boolean): Unit = change { s, now ->
        if (s.checkSetDeletable(id, deletable)) s.applySetDeletable(id, deletable, now)
    }

    /**
     * Makes a file's content read-only or writable again. Renaming and moving stay possible. Folders have no content:
     * `NOT_A_FILE`.
     */
    public fun setWritable(id: Id, writable: Boolean): Unit = change { s, now ->
        if (s.checkSetWritable(id, writable)) s.applySetWritable(id, writable, now)
    }

    // -------------------------------------------------------------------------------------------------------------
    // Content and versions

    /**
     * Stores new content as a new version on top of the file's current one, which it becomes, and returns the new
     * version's ID.
     */
    @JvmOverloads
    public fun write(file: Id, content: ByteArray, mediaType: String, options: VersionOptions = VersionOptions()): Id {
        val sum = MessageDigest.getInstance("SHA-256").digest(content) // outside the lock: hashing takes time
        val source = BytesSource(content, sum)
        return insertNew {
            s,
            vid,
            now,
            ->
            s.writeBody(file, content.size.toLong(), mediaType, options, source, vid, now)
        }
    }

    /**
     * Creates a file in [parent] with [content] as its first version, in one transaction, and returns the file's ID.
     * It creates and writes as [createFile] and [write] would, at the same time, with their checks in that order: if
     * either fails, nothing changes.
     */
    @JvmOverloads
    public fun createFileWithContent(
        parent: Id,
        name: String,
        content: ByteArray,
        mediaType: String,
        nodeOptions: NodeOptions = NodeOptions(),
        versionOptions: VersionOptions = VersionOptions(),
    ): Id {
        val sum = MessageDigest.getInstance("SHA-256").digest(content) // outside the lock: hashing takes time
        val source = BytesSource(content, sum)
        return locked { s ->
            val id = s.ids.nextId()
            val vid = s.ids.nextId()
            val now = s.now()
            s.write {
                val (file, version) = s.checkCreateFileWithContent(
                    parent,
                    name,
                    mediaType,
                    nodeOptions,
                    versionOptions,
                    id,
                    vid,
                )
                s.applyCreate(file, now)
                s.applyWrite(version, content.size.toLong(), source, now)
            }
            id
        }
    }

    /**
     * Makes an older version the current one; the next write starts a branch from it. A version in the trash cannot
     * become the current one (`IN_TRASH`). Nothing changes if it already is the current one.
     */
    public fun setHead(file: Id, to: Id): Unit = change { s, now ->
        if (s.checkSetHead(file, to)) s.applySetHead(file, to, now)
    }

    /**
     * Writes the content and media type of the old version [to] again, as a new version on top of the current one,
     * and returns the new version's ID. The old version may be in the trash. The copy of a sealed version is sealed,
     * which needs the container unlocked; [VersionOptions.sealed] is ignored.
     */
    @JvmOverloads
    public fun revert(file: Id, to: Id, options: VersionOptions = VersionOptions()): Id =
        insertNew { s, vid, now -> s.applyRevert(s.checkRevert(file, to, options, vid), now) }

    /** The content of a file's current version; `null` if the file has no content yet. */
    public fun read(file: Id): ByteArray? = view { s ->
        val n = s.file(file)
        n.head?.let { s.readBlob(s.versionOf(n, it)) }
    }

    /** The content of one version of a file. */
    public fun readVersion(file: Id, version: Id): ByteArray =
        view { s -> s.readBlob(s.versionOf(s.file(file), version)) }

    /** One version, or `NOT_FOUND`. */
    public fun version(id: Id): Version = view { it.version(id) }

    /** All versions of a file, oldest first; versions made in the same millisecond in the order of their IDs. */
    public fun versions(file: Id): List<Version> = view { s ->
        s.file(file)
        s.versions("WHERE v.node_id = ? ORDER BY v.created_at, v.id", file)
    }

    /**
     * Sets how many previous versions per branch a file keeps (`null`: every version) and prunes the others at once.
     * A new file keeps 0: only the current version and the tip of every branch. Every write and revert prunes too.
     * The current version, the branch tips, signed versions and versions in the trash are never pruned. Like a
     * content change, it needs a writable file outside the trash. A negative count is an [InvalidArgumentException].
     */
    public fun setKeepCopies(file: Id, copies: Long?) {
        if (copies != null && copies < 0) throw InvalidArgumentException("keep copies $copies is negative")
        change { s, now -> s.checkSetKeepCopies(file, copies)?.let { s.applySetKeepCopies(file, copies, now, it) } }
    }

    /**
     * The content of a file's current version, or of the version [ReadOptions.version] names, from
     * [ReadOptions.start] up to [ReadOptions.end], read one chunk at a time. A file without content reads as empty.
     * Reading everything checks the content's hash at the end: the last read fails with `CORRUPT` instead of
     * returning the end if it does not match. Sealed chunks are opened and checked one by one; like [read], sealed
     * content is `LOCKED` while the container is locked. A start or end outside the content is an
     * [InvalidArgumentException].
     *
     * Other operations can run between the reader's reads. If they replace or remove the content (sealing, a new data
     * key, [Maintenance.collectGarbage]), the reader fails with a [ContentChangedException]; a chunk missing from content that is still
     * there is `CORRUPT`. The reader's errors are [ContentReadException]s with the [AmqhoraException] inside.
     */
    @JvmOverloads
    public fun openReader(file: Id, options: ReadOptions = ReadOptions()): ContentReader =
        newContentReader(file, options)

    /**
     * [write] with content read from [input] until its end, chunk by chunk, so it never has to fit in memory; [input]
     * is not closed. The checks of [write] run before the first byte is read and again when the version is made;
     * until then the content waits in a temporary table of this container's connection, and other operations can
     * run. Sealed content waits there sealed with a throw-away key of this call, since temporary tables can reach the
     * disk; staging draws nothing from the container's random source. If the data key changes meanwhile, sealed
     * content fails with `LOCKED`. An [IOException] of [input] is a [StorageException]; a [ContentReadException], as
     * a [ContentReader] of another file throws it, fails the write with the [AmqhoraException] inside, such as
     * `CORRUPT` or a [ContentChangedException].
     */
    @JvmOverloads
    public fun writeFrom(
        file: Id,
        input: java.io.InputStream,
        mediaType: String,
        options: VersionOptions = VersionOptions(),
    ): Id = writeStaged(file, input, mediaType, options) { _, _ -> }.first

    /**
     * [writeFrom] that also runs [then] in the transaction that makes the version, after it, with the version's ID,
     * and returns that ID and what [then] returned: what [then] writes commits with the version, or neither does. An
     * exception from [then] rolls the version back and comes out of the call unchanged. [then] runs holding the
     * container's lock and must not call the container: such a call fails with [InvalidArgumentException], and so
     * does the write, also if [then] catches it. The [WriteTx] it gets offers what it can do instead: the app's own
     * rows and [WriteTx.setKeepCopies]; a statement it refuses fails the write in the same way.
     */
    @JvmOverloads
    public fun <T> writeFromWith(
        file: Id,
        input: java.io.InputStream,
        mediaType: String,
        options: VersionOptions = VersionOptions(),
        then: (WriteTx, Id) -> T,
    ): Pair<Id, T> = writeStaged(file, input, mediaType, options, then)

    /**
     * [createFileWithContent] with content read from [input] until its end, chunk by chunk, as [writeFrom] reads it;
     * [input] is not closed. The IDs of the file and its version and the time are drawn once, before the first check.
     * The checks of [createFileWithContent] run, in their order, before the first byte is read and again when the file
     * is made; none of them depends on the content, and the first run draws nothing from the random source. If either
     * run fails, or [input] does, there is no new file. An [IOException] of [input] is a [StorageException], a
     * [ContentReadException] the [AmqhoraException] inside, as for [writeFrom].
     */
    @JvmOverloads
    public fun createFileFrom(
        parent: Id,
        name: String,
        input: java.io.InputStream,
        mediaType: String,
        nodeOptions: NodeOptions = NodeOptions(),
        versionOptions: VersionOptions = VersionOptions(),
    ): Id = createStaged(parent, name, input, mediaType, nodeOptions, versionOptions) { _, _, _ -> }.first

    /**
     * [createFileFrom] that also runs [then] in the transaction that makes the file, after it, with the IDs of the
     * file and its version, as [writeFromWith] does; it returns the file's ID and what [then] returned.
     */
    @JvmOverloads
    public fun <T> createFileFromWith(
        parent: Id,
        name: String,
        input: java.io.InputStream,
        mediaType: String,
        nodeOptions: NodeOptions = NodeOptions(),
        versionOptions: VersionOptions = VersionOptions(),
        then: (WriteTx, Id, Id) -> T,
    ): Pair<Id, T> = createStaged(parent, name, input, mediaType, nodeOptions, versionOptions, then)

    // -------------------------------------------------------------------------------------------------------------
    // Copies, export and import

    /**
     * Copies the node [id] with everything below it into the folder [into], under its own name or [name], and
     * returns the ID of the copy. Each file gets one version, a copy of its current one ("1"), and is writable;
     * properties, previews, roles and settings come along; signatures, history and what is in the trash do not.
     */
    @JvmOverloads
    public fun copy(id: Id, into: Id, name: String? = null): Id = change { s, now -> s.copy(id, into, name, now) }

    /**
     * Writes the current content of everything in the folder [from] ([Id.ROOT] for all) to [path]: a folder with
     * files and subfolders, a ZIP file or an SQLite Archive. A file without content becomes an empty file; times are
     * those of the current versions. Sealed names and content need the key (`LOCKED`). It returns the number of files
     * written. A name that is not valid (SPECIFICATION 2.2), which only a damaged file can hold, is `CORRUPT`: an export
     * never writes outside [path]. [from] must not be in the trash (`IN_TRASH`), and what is inside a folder in the
     * trash is left out.
     *
     * It fails with a [StorageException] holding a [java.nio.file.FileAlreadyExistsException] if [path] exists. For a
     * folder it fails with [UnportableNameException], before anything is written, if a name is not a portable file
     * name (one of `\ : * ? " < > |`, a dot or space at the end, a name Windows reserves such as `CON` or `nul.txt`)
     * or two names in one folder are the same after the simple lowercase mapping of each character. Every file and
     * folder is created only if nothing is there, so a clash the file system sees and this rule does not fails as
     * well. For a ZIP file it fails with [TooLargeForZipException] if the export would need ZIP64 or a path longer
     * than 65,535 bytes. The folder is filled under a temporary name next to [path] and renamed at the end; ZIP and
     * SQLite Archive files are created only if [path] does not exist. On failure nothing is left at [path], and
     * nothing that was there before is touched.
     */
    @JvmOverloads
    public fun export(path: Path, format: Archive, from: Id = Id.ROOT): Long = exportTo(path, format, from)

    /**
     * Imports a folder of the file system, a ZIP file or an SQLite Archive into the folder [into], in one
     * transaction: all of it or nothing. The target is checked first (`NOT_FOUND`, `NOT_A_FOLDER`), then what the
     * archive declares, then the entries are imported in order. Only a source that cannot be read as the format at
     * all fails before the target is checked: a folder that is missing, a ZIP file whose directory is damaged or uses
     * what is not supported, an SQLite Archive that is no database, has no `sqlar` table or a value of the wrong type
     * in it. Folders that exist already are reused; a file whose name is taken fails with `NAME_TAKEN`, a name that
     * breaks the rules (SPECIFICATION 2.2), also one that is not UTF-8, with `INVALID_NAME` at its entry. Every file gets
     * one version with its content. Symbolic links are skipped. It returns the number of files.
     *
     * Archives are untrusted: the content of a file in a folder or of a ZIP entry is read, inflated and hashed one
     * piece at a time, into a temporary table of this container's connection, with no lock held, so that other
     * operations can run meanwhile; the transaction then stores it. An SQLite Archive entry's stored BLOB is read into
     * memory whole. A damaged archive, an entry
     * that inflates to more or less than it declares, and an SQLite Archive whose `sqlar` is not a table or holds
     * values of the wrong type fail with [DamagedArchiveException].
     */
    @JvmOverloads
    @JvmName("importFrom")
    public fun import(
        path: Path,
        format: Archive,
        into: Id = Id.ROOT,
        options: ImportOptions = ImportOptions(),
    ): Long = importFrom(path, format, into, options)

    // -------------------------------------------------------------------------------------------------------------
    // Merging

    /**
     * Merges [other], another copy of this container, into this one, in one transaction, and returns the conflicts
     * it fixed that changed this copy, sorted by kind name and ID. [other] does not change. The result does not depend
     * on which copy merges which: `a.merge(b)` leaves `a` as `b.merge(a)` leaves `b`, and merging again changes nothing
     * and reports nothing. Only what differs is written.
     *
     * It fails with `OTHER_CONTAINER` for a copy of another container, `CORRUPT` if the root of either copy is damaged
     * (or other stored data of either, such as chunks), `WRONG_KEY` if the copies have different data keys, and
     * `LOCKED` if either has keys but neither is unlocked. Afterwards this container is unlocked if either was: it
     * takes the other's key if needed. A closed container, this or [other], gives [ContainerClosedException],
     * also when [other] is this container.
     */
    public fun merge(other: Container): List<Conflict> {
        if (other === this) return locked { emptyList() }
        enter()
        other.enter()
        // a fixed order, so that a.merge(b) and b.merge(a) at once cannot deadlock
        val (first, second) = if (other.serial < serial) other.mutex to mutex else mutex to other.mutex
        return first.withLock {
            second.withLock {
                if (closed || other.closed) throw ContainerClosedException()
                settle()
                other.settle()
                translate {
                    mergeSessions(session, other.session, info.containerId == other.info.containerId, beforeMergeApply)
                }
            }
        }
    }
}

/** Runs [body], turning SQLite and I/O errors into [AmqhoraException]s. */
internal inline fun <T> translate(body: () -> T): T = try {
    body()
} catch (e: SQLException) {
    throw DatabaseException(e)
} catch (e: IOException) {
    throw StorageException(e)
}
