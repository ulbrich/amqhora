package io.github.ulbrich.amqhora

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
 * A broken rule of the format is a [FormatException] whose [AmqhoraException.code] is one of the codes of README 3.2;
 * the checks, and their order, follow the specification (the Lean model in `spec/Amqhora`), so the codes are the same in every
 * implementation. Every other failure is another [AmqhoraException].
 */
public class Container private constructor(
    private val session: Session,
    /** What the format records about this container. */
    public val info: Info,
) : Closeable {
    private val mutex = ReentrantLock()
    private var closed = false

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
                val session = connect(path, sources)
                return cleanUpOnFailure({ session.close() }) { Container(session, session.verifyOnOpen()) }
            }
        }

        private fun createAt(path: Path?, o: CreateOptions): Container {
            val sources = o.open.resolve()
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
                    cleanUpOnFailure({ session.close() }) { Container(session, session.initialize(o)) }
                }
            }
        }
    }

    /**
     * Closes the container. Closing twice does nothing; any other operation on a closed container throws
     * [IllegalStateException].
     */
    override fun close() {
        mutex.withLock {
            if (closed) return
            closed = true
            translate { session.close() }
        }
    }

    // -------------------------------------------------------------------------------------------------------------
    // The lock and transactions

    /** Runs [body] with the container's lock, turning SQLite and I/O errors into [AmqhoraException]s. */
    internal fun <T> locked(body: (Session) -> T): T = mutex.withLock {
        check(!closed) { "the container is closed" }
        translate { body(session) }
    }

    /** Runs [body] in a write transaction with the time of the call. */
    internal fun <T> change(body: (Session, Long) -> T): T = locked { s ->
        val now = s.now()
        s.write { body(it, now) }
    }

    /** Runs [body] in a read transaction, so that it sees one state of the container. */
    internal fun <T> view(body: (Session) -> T): T = locked { s -> s.read(body) }

    /** Runs [body] in a write transaction with a new ID, after checking that the ID is unused; returns the ID. */
    internal fun insertNew(body: (Session, Id, Long) -> Unit): Id = locked { it.writeWithNewId(body) }

    // -------------------------------------------------------------------------------------------------------------
    // App properties

    /** The app's own container metadata, sorted by key (byte order of the UTF-8 encoding). */
    public fun properties(): Map<String, String> = view { s ->
        val pairs =
            s.rows(listOf("key", "value"), "FROM container_properties ORDER BY key") {
                it.text(0) to it.text(1)
            }
        LinkedHashMap<String, String>().apply { putAll(pairs) }
    }

    /** The value of one app property; `null` if it is not set. */
    public fun property(key: String): String? {
        if (!isValidUnicode(key)) return null
        return locked { s ->
            s.row(listOf("value"), "FROM container_properties WHERE key = ?", key) {
                it.text(0)
            }
        }
    }

    /**
     * Sets an app property. Keys have 1 to 255 bytes, values at most 64 KiB, both valid Unicode; otherwise it fails
     * with `INVALID_PROPERTY`.
     */
    public fun setProperty(key: String, value: String) {
        val k = utf8OrNull(key)
        if (k == null || k.isEmpty() || k.size > MAX_PROPERTY_KEY_BYTES) {
            throw fail(Code.INVALID_PROPERTY, "invalid property key (${k?.size} bytes)")
        }
        val v = utf8OrNull(value)
        if (v == null || v.size > MAX_PROPERTY_VALUE_BYTES) {
            throw fail(Code.INVALID_PROPERTY, "invalid property value (${v?.size} bytes)")
        }
        change {
            s,
            _,
            ->
            s.execute("INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)", key, value)
        }
    }

    /** Removes an app property; nothing happens if it is not set. */
    public fun removeProperty(key: String) {
        if (!isValidUnicode(key)) return
        change { s, _ -> s.execute("DELETE FROM container_properties WHERE key = ?", key) }
    }

    // -------------------------------------------------------------------------------------------------------------
    // Reading the tree

    /** The root folder. */
    public fun root(): Node = node(Id.ROOT)

    /** The node with this ID, also if it is in the trash; `NOT_FOUND` for an unknown ID. */
    public fun node(id: Id): Node = locked { it.existing(id) }

    /**
     * The nodes directly inside [parent] that are not soft-deleted, sorted by name (byte order; sealed names read as
     * empty while locked), then ID. `NOT_FOUND` for an unknown parent.
     */
    public fun children(parent: Id): List<Node> = view { it.sortedChildren(parent, " AND deleted_at IS NULL") }

    /** [children] including soft-deleted nodes. */
    public fun allChildren(parent: Id): List<Node> = view { it.sortedChildren(parent, "") }

    /** Whether a node is soft-deleted itself or inside a soft-deleted folder; `NOT_FOUND` for an unknown ID. */
    public fun isInTrash(id: Id): Boolean = view {
        it.existing(id)
        it.inTrash(id)
    }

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
    public fun rename(id: Id, name: String): Unit = change { s, now -> s.rename(id, name, now) }

    /** Moves a node into the folder [into], which must not be in the trash. */
    public fun move(id: Id, into: Id): Unit = change { s, now -> s.move(id, into, now) }

    /** Moves a node to the trash; everything inside it goes with it. `IN_TRASH` only if the node itself is there. */
    public fun softDelete(id: Id): Unit = change { s, now -> s.softDelete(id, now) }

    /**
     * Undoes a soft delete, under the node's old name or, if [name] is given, a new one. `NOT_IN_TRASH` unless the
     * node itself is soft-deleted.
     */
    @JvmOverloads
    public fun restore(id: Id, name: String? = null): Unit = change { s, now -> s.restore(id, name, now) }

    /**
     * Deletes a node, everything inside it and all their versions for good. Their IDs are kept as tombstones and can
     * never be used again.
     */
    public fun purge(id: Id): Unit = change { s, _ -> s.purge(id) }

    /** Protects a node against deletion, also through a folder above it, or lifts the protection. */
    public fun setDeletable(id: Id, deletable: Boolean): Unit = change { s, now -> s.setDeletable(id, deletable, now) }

    /**
     * Makes a file's content read-only or writable again. Renaming and moving stay possible. Folders have no content:
     * `NOT_A_FILE`.
     */
    public fun setWritable(id: Id, writable: Boolean): Unit = change { s, now -> s.setWritable(id, writable, now) }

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
                s.checkNewId(id)
                s.createBody(Kind.FILE, parent, name, nodeOptions.sealedName, id, now)
                s.checkNewId(vid)
                s.writeBody(id, content.size.toLong(), mediaType, versionOptions, source, vid, now)
            }
            id
        }
    }

    /**
     * Makes an older version the current one; the next write starts a branch from it. A version in the trash cannot
     * become the current one (`IN_TRASH`). Nothing changes if it already is the current one.
     */
    public fun setHead(file: Id, to: Id): Unit = change { s, now -> s.setHead(file, to, now) }

    /**
     * Writes the content and media type of the old version [to] again, as a new version on top of the current one,
     * and returns the new version's ID. The old version may be in the trash. The copy of a sealed version is sealed,
     * which needs the container unlocked; [VersionOptions.sealed] is ignored.
     */
    @JvmOverloads
    public fun revert(file: Id, to: Id, options: VersionOptions = VersionOptions()): Id =
        insertNew { s, vid, now -> s.revert(file, to, options, vid, now) }

    /** The content of a file's current version; `null` if the file has no content yet. */
    public fun read(file: Id): ByteArray? = view { s ->
        val n = s.file(file)
        n.head?.let { s.readBlob(s.versionOf(n, it)) }
    }

    /** The content of one version of a file. */
    public fun readVersion(file: Id, version: Id): ByteArray =
        view { s -> s.readBlob(s.versionOf(s.file(file), version)) }

    /** One version, or `NOT_FOUND`. */
    public fun version(id: Id): Version = locked { it.version(id) }

    /** All versions of a file, oldest first; versions made in the same millisecond in the order of their IDs. */
    public fun versions(file: Id): List<Version> = view { s ->
        s.file(file)
        s.versions("WHERE v.node_id = ? ORDER BY v.created_at, v.id", file)
    }

    // -------------------------------------------------------------------------------------------------------------
    // The version trash, pruning, emptying the trash

    /**
     * Moves one version of a file to the trash. `IN_TRASH` if the version is there already or the file is in the
     * trash, `NOT_WRITABLE` for a read-only file, `IS_HEAD` for the current version.
     */
    public fun softDeleteVersion(file: Id, version: Id): Unit =
        change { s, now -> s.softDeleteVersion(file, version, now) }

    /** Takes one version of a file out of the trash. `NOT_IN_TRASH` unless the version is soft-deleted. */
    public fun restoreVersion(file: Id, version: Id): Unit = change { s, _ -> s.restoreVersion(file, version) }

    /**
     * Sets how many previous versions per branch a file keeps (`null`: every version) and prunes the others at once.
     * A new file keeps 0: only the current version and the tip of every branch. Every write and revert prunes too.
     * The current version, the branch tips, signed versions and versions in the trash are never pruned. Like a
     * content change, it needs a writable file outside the trash. A negative count is an [InvalidArgumentException].
     */
    public fun setKeepCopies(file: Id, copies: Long?) {
        if (copies != null && copies < 0) throw InvalidArgumentException("keep copies $copies is negative")
        change { s, now -> s.setKeepCopies(file, copies, now) }
    }

    /**
     * Deletes for good everything in the trash that can be: every soft-deleted node with everything inside it
     * (unless something inside was made non-deletable), then every soft-deleted version of a writable file outside
     * the trash. Their IDs are kept as tombstones. Content stays until [gcBlobs].
     */
    public fun emptyTrash(): Unit = change { s, _ -> s.emptyTrash() }

    /** Deletes the content that no version uses any more, also no version in the trash. */
    public fun gcBlobs(): Unit = change { s, _ -> s.gcBlobs() }

    /**
     * The content of a file's current version, or of the version [ReadOptions.version] names, from
     * [ReadOptions.start] up to [ReadOptions.end], read one chunk at a time. A file without content reads as empty.
     * Reading everything checks the content's hash at the end: the last read fails with `CORRUPT` instead of
     * returning the end if it does not match. Sealed chunks are opened and checked one by one; like [read], sealed
     * content is `LOCKED` while the container is locked. A start or end outside the content is an
     * [InvalidArgumentException].
     *
     * Other operations can run between the reader's reads. If they replace or remove the content (sealing, a new data
     * key, [gcBlobs]), the reader fails with a [ContentChangedException]; a chunk missing from content that is still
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
     * content fails with `LOCKED`. An [IOException] of [input] is a [StorageException].
     */
    @JvmOverloads
    public fun writeFrom(
        file: Id,
        input: java.io.InputStream,
        mediaType: String,
        options: VersionOptions = VersionOptions(),
    ): Id = writeStaged(file, input, mediaType, options)

    // -------------------------------------------------------------------------------------------------------------
    // Previews

    /**
     * Stores an image of a node whose longest side is [maxPx] pixels (16 to 4,096), replacing the one of that size.
     * The image must be PNG, JPEG or WebP; otherwise, or for another size, it fails with `INVALID_PREVIEW`. The app
     * decides what gets a preview and renders it; this library never decodes images. Previews are not part of the
     * trash or of a file's versions: a node in the trash or a read-only file can get them too. A file with sealed
     * content gets sealed previews, which needs the container unlocked.
     */
    public fun setPreview(node: Id, image: ByteArray, maxPx: Int) {
        val copy = image.copyOf()
        change { s, now -> s.setPreview(node, copy, maxPx, now) }
    }

    /** [setPreview] for the container: the root's preview. */
    public fun setContainerPreview(image: ByteArray, maxPx: Int): Unit = setPreview(Id.ROOT, image, maxPx)

    /**
     * Makes a node's previews the container's: the root's previews become copies of them (none, if the node has
     * none). `IS_ROOT` for the root. Sealed previews stay sealed, which needs the container unlocked.
     */
    public fun useAsContainerPreview(node: Id): Unit = change { s, now -> s.useAsContainerPreview(node, now) }

    /**
     * The preview of a node to show at [minPx] pixels: the smallest one at least that large, else the largest there
     * is; `null` if the node has none. A sealed one needs the container unlocked (`LOCKED`).
     */
    public fun preview(node: Id, minPx: Int): Preview? = view { s ->
        val all = s.nodePreviews(node)
        all.firstOrNull { it.maxPx >= minPx } ?: all.lastOrNull()
    }

    /** [preview] for the container: the root's preview. */
    public fun containerPreview(minPx: Int): Preview? = preview(Id.ROOT, minPx)

    /** The previews of a node, smallest first. Sealed previews need the container unlocked (`LOCKED`). */
    public fun previews(node: Id): List<Preview> = view { it.nodePreviews(node) }

    /** Removes every preview of a node. */
    public fun removePreviews(node: Id): Unit = change { s, _ ->
        s.existing(node)
        s.execute("DELETE FROM previews WHERE node_id = ?", node)
    }

    // -------------------------------------------------------------------------------------------------------------
    // Signatures

    /**
     * Signs one version of a file with an Ed25519 key and returns the signature's ID. [signer] is a display name (at
     * most 1 KiB, `INVALID_TEXT`; empty means none). A version in the trash cannot be signed (`IN_TRASH`); the
     * comment or author of a sealed version is covered by its MAC, which needs the container unlocked. A signed
     * version is never pruned. The key signs outside any transaction: the checks run before it and again after it.
     * Any exception of the key is passed on unchanged, an [IOException] too (not as a [StorageException]).
     */
    @JvmOverloads
    public fun signVersion(file: Id, version: Id, key: Ed25519Signer, signer: String = ""): Id {
        val public = publicKeyOf(key)
        return signTwice(version, signer, Scheme.ED25519, public, ed25519Sign(key)) { s, _ ->
            s.versionSignChecks(file, version, signer)
        }
    }

    /**
     * Signs the whole container as it is now with an Ed25519 key: every file outside the trash that has content,
     * with its current version. Later changes do not make the signature wrong; [verify] reports them as
     * [SignatureStatus.CHANGED].
     */
    @JvmOverloads
    public fun signContainer(key: Ed25519Signer, signer: String = ""): Id {
        val public = publicKeyOf(key)
        return signTwice(null, signer, Scheme.ED25519, public, ed25519Sign(key)) { s, now ->
            s.containerSignChecks(info.containerId, signer, now)
        }
    }

    /**
     * Signs one version of a file with CMS (README 2.10): the library builds a detached SignedData whose signature the
     * external signer [cms] makes, and returns the signature's ID. The checks and codes are those of [signVersion],
     * then, with a timestamper, `INVALID_TIMESTAMP`. A signer that does not fit the profile, or returns a signature
     * that does not verify with its certificate, is an [InvalidArgumentException]; any exception of the signer or the
     * timestamper is passed on unchanged, an [IOException] too (not as a [StorageException]). Either way nothing changes. Neither runs inside a transaction of the file.
     */
    @JvmOverloads
    public fun signVersionCms(
        file: Id,
        version: Id,
        cms: CmsSigner,
        signer: String = "",
        options: CmsSignOptions = CmsSignOptions(),
    ): Id {
        val builder = CmsBuilder(cms, options)
        return signTwice(version, signer, Scheme.CMS, null, builder::build) { s, _ ->
            s.versionSignChecks(file, version, signer)
        }
    }

    /** Signs the whole container as it is now with CMS, as [signContainer] does with Ed25519 and [signVersionCms]. */
    @JvmOverloads
    public fun signContainerCms(cms: CmsSigner, signer: String = "", options: CmsSignOptions = CmsSignOptions()): Id {
        val builder = CmsBuilder(cms, options)
        return signTwice(null, signer, Scheme.CMS, null, builder::build) { s, now ->
            s.containerSignChecks(info.containerId, signer, now)
        }
    }

    /**
     * Stores a SignedData as another program wrote it, of [version] (in [file]) or, if it is `null`, of the
     * container: the checks of signing, but the bytes as they are. For tests.
     */
    internal fun storeCms(file: Id?, version: Id?, der: ByteArray, signer: String): Id {
        val stored = { _: ByteArray -> der }
        if (version == null) {
            return signTwice(null, signer, Scheme.CMS, null, stored) { s, now ->
                s.containerSignChecks(info.containerId, signer, now)
            }
        }
        return signTwice(version, signer, Scheme.CMS, null, stored) { s, _ ->
            s.versionSignChecks(file!!, version, signer)
        }
    }

    private fun signTwice(
        version: Id?,
        signer: String,
        scheme: Scheme,
        public: ByteArray?,
        sign: (ByteArray) -> ByteArray,
        checks: (Session, Long) -> ByteArray,
    ): Id = passCallerErrors { locked { it.signTwice(version, signer, scheme, public, sign, checks) } }

    /**
     * Checks a signature and compares what it covers with the container as it is now. A signature of a sealed version
     * with a comment or author needs the container unlocked. Whether an Ed25519 key is trusted is the app's decision; a
     * CMS signature needs trust anchors and a time ([verifyWith]), without them it is at best
     * [SignatureStatus.UNTRUSTED].
     */
    public fun verify(id: Id): SignatureStatus = verifyWith(id).status

    /**
     * Checks a signature as [verify] does; a CMS signature also against the trust anchors and at the time of
     * [options] (README 2.10). A SignedData that does not decode or is over a limit is `CORRUPT`, one outside the
     * profile `UNSUPPORTED_VERSION`. Anchors without a time, or an anchor that is no certificate this library
     * accepts, are an [InvalidArgumentException].
     */
    @JvmOverloads
    public fun verifyWith(id: Id, options: VerifyOptions = VerifyOptions()): Verification {
        if (options.anchors.isNotEmpty() && options.time == null) {
            throw InvalidArgumentException("verify options with anchors need a time")
        }
        val anchors = Anchors(options.anchors)
        return view { it.verifyWith(info.containerId, id, anchors, options.time) }
    }

    /** Every signature, oldest first. */
    public fun signatures(): List<Signature> = view { it.signaturesWhere("ORDER BY created_at, id") }

    /** The signatures of one version, oldest first; `NOT_FOUND` for an unknown version. */
    public fun versionSignatures(version: Id): List<Signature> = view { s ->
        s.version(version)
        s.signaturesWhere("WHERE version_id = ? ORDER BY created_at, id", version)
    }

    // -------------------------------------------------------------------------------------------------------------
    // Field encryption

    /**
     * Adds a password that unlocks the container and returns the ID of its wrapping. The first password or key
     * creates the data key and unlocks the container; every later one needs it unlocked (`LOCKED`). A password has 1
     * to 1,024 bytes (`INVALID_KEY`); [label], at most 1 KiB (`INVALID_TEXT`), says what it is; empty means none.
     */
    @JvmOverloads
    public fun addPassword(password: String, label: String = ""): Id = addSecret(Secret.password(password), label)

    /** [addPassword] for a 256-bit key from the app, e.g. one kept in the system's keychain; else `INVALID_KEY`. */
    @JvmOverloads
    public fun addKey(key: ByteArray, label: String = ""): Id = addSecret(Secret.raw(key), label)

    /**
     * Wrapping the key takes long with a password (Argon2id), so it runs before the write transaction when it can:
     * the checks run first in a read transaction, in the order of the write transaction, and only if they pass are
     * the new data key (for the first password or key) drawn and the key wrapped, so that the random source sees the
     * same draws in the same order as when everything ran in the write transaction. That transaction checks again
     * and reports the first failure; the wrapping does not depend on the file.
     */
    private fun addSecret(secret: Secret?, label: String): Id = withNewDataKey(secret) { s, wid ->
        fun checks(t: Session): Pair<Secret, DataKey?> {
            t.checkNewId(wid)
            val checked = checkSecret(secret, label)
            return checked to t.dataKeyToWrap()
        }
        object : KeyChange {
            var fresh: DataKey? = null
            var early: WrappedKey? = null

            override val newKey: DataKey? get() = fresh

            override fun prepare() {
                val (checked, key) = s.read { checks(it) }
                val k = key ?: s.newDataKey().also { fresh = it }
                early = s.wrapKey(wid, k, checked)
            }

            override fun apply(t: Session, now: Long) {
                val (checked, key) = checks(t)
                val k = key ?: fresh ?: t.newDataKey().also { fresh = it }
                t.insertWrapping(early ?: t.wrapKey(wid, k, checked), label, now)
            }
        }
    }

    /** What [withNewDataKey] runs: [prepare] before the write transaction, [apply] in it. */
    private interface KeyChange {
        /** The new data key, once there is one; it becomes the container's when the transaction commits. */
        val newKey: DataKey?

        /** The checks in a read transaction, then the random draws and the wrapping; a failure here is ignored. */
        fun prepare()

        /** The checks again, then the change. */
        fun apply(t: Session, now: Long)
    }

    /**
     * Takes a new ID and the time, runs [change]'s preparation (whose failure the write transaction reports again),
     * then its change in a write transaction, holding the lock across both and the key change, and returns the ID.
     * Once the transaction commits, a new data key becomes the container's, so no other call sees it before the
     * commit or the old one after it. A new key that is not committed is wiped, and so is [secret] in any case.
     */
    private fun withNewDataKey(secret: Secret?, change: (Session, Id) -> KeyChange): Id = try {
        locked { s ->
            val wid = s.ids.nextId()
            val now = s.now()
            val c = change(s, wid)
            var committed = false
            try {
                try {
                    c.prepare()
                } catch (_: AmqhoraException) {
                    // the write transaction checks again and reports it
                }
                s.write { t -> c.apply(t, now) }
                c.newKey?.let {
                    s.key?.wipe()
                    s.key = it
                }
                committed = true
                wid
            } finally {
                if (!committed) c.newKey?.wipe()
            }
        }
    } finally {
        secret?.wipe()
    }

    /**
     * Unlocks the container with a password: `NOT_ENCRYPTED` if it has none, `WRONG_KEY` if the password unlocks
     * nothing, `CORRUPT` if a password's stored parameters are damaged or out of bounds (rule R10).
     */
    public fun unlock(password: String) {
        unlockWith(Secret.Password(utf8OrNull(password) ?: ByteArray(0)))
    }

    /** Unlocks the container with a key added by [addKey]. A key that is not 32 bytes unlocks nothing (`WRONG_KEY`). */
    public fun unlockWithKey(key: ByteArray) {
        val secret = Secret.raw(key)
        if (secret == null) {
            view { s ->
                if (!s.encrypted()) throw fail(Code.NOT_ENCRYPTED, "the container has no key")
                throw fail(Code.WRONG_KEY, "the password or key unlocks nothing")
            }
        }
        unlockWith(secret)
    }

    private fun unlockWith(secret: Secret) {
        try {
            locked { s ->
                // Argon2id runs after the read transaction, which holds a lock that keeps writers from committing
                val found = findKey(s.read { it.wrappings() }, secret)
                s.key?.wipe()
                s.key = found
            }
        } finally {
            secret.wipe()
        }
    }

    /**
     * Forgets the data key, which is wiped. Sealed names, comments and authors read as `null` until the next unlock;
     * reading sealed content fails with `LOCKED`.
     */
    public fun lock() {
        locked { s ->
            s.key?.wipe()
            s.key = null
        }
    }

    /** Whether this connection holds the data key. */
    public val isUnlocked: Boolean get() = locked { it.key != null }

    /**
     * Removes one password or key; it needs the container unlocked (`LOCKED`). The last one stays (`LAST_KEY`):
     * removing it would make everything sealed unreadable. Whoever had the data key keeps access to existing copies.
     */
    public fun removeKey(id: Id): Unit = change { s, _ ->
        val count = s.long("SELECT count(*) FROM encryption_keys")
        if (!s.flag("SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?)", id)) {
            throw fail(Code.NOT_FOUND, "no key $id")
        }
        s.key()
        if (count == 1L) throw fail(Code.LAST_KEY, "the last password or key cannot be removed")
        s.execute("DELETE FROM encryption_keys WHERE id = ?", id)
    }

    /** The passwords and keys that unlock the container, by ID. */
    public fun keys(): List<KeyInfo> = view { it.keyInfos() }

    /**
     * Seals what is plain in a node and everything below it, also in the trash: names (never the root's), the content,
     * comment and author of every version, and previews. Sealing the root seals the whole container. It needs the
     * container unlocked (`NOT_ENCRYPTED`, `LOCKED`); a signed version cannot be sealed (`SIGNED`). Content is checked
     * against its hash first (`CORRUPT`). Plain content no version needs any more is deleted at once; `secure_delete`
     * overwrites it. Every node with something sealed counts a change; no time changes.
     */
    public fun seal(id: Id): Unit = change { s, _ -> s.sealSubtree(id) }

    /**
     * Replaces the data key with a new one, wrapped only with [password], and returns the ID of the new wrapping:
     * every other password and key is removed, since it wraps the old data key. Everything sealed is sealed again, so
     * whoever had the old data key cannot read what is sealed from now on. The checks are those of [addPassword];
     * then it needs the container unlocked (`NOT_ENCRYPTED`, `LOCKED`), and a signed sealed version cannot be sealed
     * again (`SIGNED`). Damaged sealed content is `CORRUPT`.
     */
    @JvmOverloads
    public fun rekeyWithPassword(password: String, label: String = ""): Id = rekey(Secret.password(password), label)

    /** [rekeyWithPassword] with a 256-bit key from the app. */
    @JvmOverloads
    public fun rekeyWithKey(key: ByteArray, label: String = ""): Id = rekey(Secret.raw(key), label)

    /**
     * As [addSecret]: the new data key is drawn and wrapped before the write transaction if the checks pass, so the
     * random source gives the data key, its ID, the salt and the wrapping's nonce, then the nonces of re-sealing.
     */
    private fun rekey(secret: Secret?, label: String): Id = withNewDataKey(secret) { s, wid ->
        fun checks(t: Session): Pair<Secret, DataKey> {
            t.checkNewId(wid)
            val checked = checkSecret(secret, label)
            val old = t.requireKey()
            t.checkNoSignedSealed()
            return checked to old
        }
        object : KeyChange {
            var fresh: DataKey? = null
            var early: WrappedKey? = null

            override val newKey: DataKey? get() = fresh

            override fun prepare() {
                val (checked, _) = s.read { checks(it) }
                val k = s.newDataKey().also { fresh = it }
                early = s.wrapKey(wid, k, checked)
            }

            override fun apply(t: Session, now: Long) {
                val (checked, old) = checks(t)
                val new = fresh ?: t.newDataKey().also { fresh = it }
                val w = early ?: t.wrapKey(wid, new, checked)
                t.rekeyBody(old, new, w, label, now)
            }
        }
    }

    // -------------------------------------------------------------------------------------------------------------
    // Maintenance

    /**
     * Looks for damage of the file's physical state, which the operations always keep valid but a crash of the
     * storage, a bug elsewhere or a hand edit can break. It returns what it finds; empty means healthy. With
     * [CheckOptions.content], every blob's chunks are read and its hash checked, which reads the whole file. Sealed
     * content is checked only while the container is unlocked; locked, only its chunk sizes are.
     */
    @JvmOverloads
    public fun check(options: CheckOptions = CheckOptions()): List<Problem> = view { it.problems(options.content) }

    /**
     * Fixes what can be fixed without losing anything a user made: it rebuilds the indexes and removes content no
     * version uses and rows that belong to nothing (chunks, properties, previews and signatures whose owner is gone).
     * It returns what [check] still finds afterwards: damaged content and broken nodes or versions need a backup.
     */
    @JvmOverloads
    public fun repair(options: CheckOptions = CheckOptions()): List<Problem> {
        change { s, _ -> s.repairRows() }
        return check(options)
    }

    /**
     * Gives the space of deleted data back to the file system (incremental vacuum) and returns how many bytes the
     * file shrank by. Deleted data is overwritten as it is deleted (`secure_delete`), so this is about size, not
     * privacy. It changes nothing a reader sees.
     */
    public fun compact(): Long = locked { it.compact() }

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
     * Writes a copy of the container to [path] without what should not travel with a shared file (rule R11): the
     * trash, soft-deleted versions, tombstones, unused content, container signatures and, unless
     * [CleanCopyOptions.history], every version but the current one of each file. The copy gets a new container ID
     * from the ID source: it was never shared, so it has nothing to merge with. Deleted content is overwritten and the
     * copy is vacuumed, so its free pages hold nothing. Sealed values stay sealed with the same keys.
     *
     * It fails with a [StorageException] holding a [java.nio.file.FileAlreadyExistsException] if [path] exists,
     * without taking an ID. The copy is built under a temporary name next to [path], which holds an empty file
     * meanwhile, and renamed into place at the end. On failure nothing is left behind.
     */
    @JvmOverloads
    public fun exportCleanCopy(path: Path, options: CleanCopyOptions = CleanCopyOptions()): Unit =
        writeCleanCopy(path, options)

    /**
     * Writes the current content of everything in the folder [from] ([Id.ROOT] for all) to [path]: a folder with
     * files and subfolders, a ZIP file or an SQLite Archive. A file without content becomes an empty file; times are
     * those of the current versions. Sealed names and content need the key (`LOCKED`). It returns the number of files
     * written. A name that is not valid (README 2.2), which only a damaged file can hold, is `CORRUPT`: an export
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
     * breaks the rules (README 2.2), also one that is not UTF-8, with `INVALID_NAME` at its entry. Every file gets
     * one version with its content. Symbolic links are skipped. It returns the number of files.
     *
     * Archives are untrusted: the content of a file in a folder or of a ZIP entry is read, inflated and stored one
     * piece at a time. An SQLite Archive entry's stored BLOB is read into memory whole. A damaged archive, an entry
     * that inflates to more or less than it declares, and an SQLite Archive whose `sqlar` is not a table or holds
     * values of the wrong type fail with [DamagedArchiveException].
     */
    @JvmOverloads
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
     * It fails with `OTHER_CONTAINER` for a copy of another container, `WRONG_KEY` if the copies have different data
     * keys, and `LOCKED` if either has keys but neither is unlocked. Afterwards this container is unlocked if either
     * was: it takes the other's key if needed.
     */
    public fun merge(other: Container): List<Conflict> {
        if (other === this) return emptyList()
        // a fixed order, so that a.merge(b) and b.merge(a) at once cannot deadlock
        val (first, second) = if (other.serial < serial) other.mutex to mutex else mutex to other.mutex
        return first.withLock {
            second.withLock {
                check(!closed) { "the container is closed" }
                check(!other.closed) { "the other container is closed" }
                translate { mergeSessions(session, other.session, info.containerId == other.info.containerId) }
            }
        }
    }

    // -------------------------------------------------------------------------------------------------------------
    // The dump

    /** The container's state in the canonical form of the conformance tests (I4). */
    public fun dump(): Dump = view { it.dump() }
}

/** The public key of [key], which must have 32 bytes. */
private fun publicKeyOf(key: Ed25519Signer): ByteArray {
    val public = key.publicKey().copyOf()
    if (public.size != 32) throw InvalidArgumentException("an Ed25519 public key has 32 bytes, not ${public.size}")
    return public
}

/** Runs [body], turning SQLite and I/O errors into [AmqhoraException]s. */
internal inline fun <T> translate(body: () -> T): T = try {
    body()
} catch (e: SQLException) {
    throw DatabaseException(e)
} catch (e: IOException) {
    throw StorageException(e)
}
