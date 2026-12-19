package org.amqhora

// Merging two copies of a container (SPECIFICATION section 6, `spec/Amqhora/Merge.lean`): a pure computation of the merged
// state from the rows of both copies, then one transaction that writes only what differs. MergeValues.kt holds the
// rows of one copy as a merge sees them, MergeLoad.kt reads them, MergeCompute.kt and MergeTreeFix.kt compute the
// merged state and MergeApply.kt writes it.

import org.sqlite.SQLiteErrorCode
import org.sqlite.SQLiteException

/** What a merge fixed; [text] is the name every implementation uses, such as `too_deep`. */
public enum class ConflictKind(
    /**
     * `branch`, `renamed`, `cycle`, `too_deep`, `orphaned`, `renumbered`, `too_long`, `restored` or `unsigned`.
     */
    public val text: String,
) {
    /** A file was changed in both copies. The head is one copy's version; the other's stays a branch tip. */
    BRANCH("branch"),

    /** A node got a suffix such as ` (2)`. */
    RENAMED("renamed"),

    /** A node moved to the root, as it closed a cycle. */
    CYCLE("cycle"),

    /** A node moved to the root, as it was too deep. */
    TOO_DEEP("too_deep"),

    /** A node moved to the root, as its folder is gone. */
    ORPHANED("orphaned"),

    /** A version got a new version string. */
    RENUMBERED("renumbered"),

    /**
     * A version got a new version string, but the usual one would have been longer than 255 bytes: it took the next
     * free number at its parent's level or higher up, and may have a new parent or none.
     */
    TOO_LONG("too_long"),

    /** A head came back from the trash. */
    RESTORED("restored"),

    /** A signature no longer matched and was removed. */
    UNSIGNED("unsigned"),
    ;

    override fun toString(): String = text
}

/**
 * A conflict that [Container.merge] fixed.
 *
 * @property kind What happened.
 * @property id The node, version or signature.
 */
public class Conflict internal constructor(public val kind: ConflictKind, public val id: Id) {
    override fun toString(): String = "$kind $id"

    private fun parts(): List<Any?> = listOf(kind, id)

    override fun equals(other: Any?): Boolean = this === other || other is Conflict && parts() == other.parts()

    override fun hashCode(): Int = parts().hashCode()
}

/** The ID of the data key of a copy; `null` without one. */
private fun Session.mergeKeyId(): ByteArray? = row(listOf("key_id"), "FROM encryption_keys LIMIT 1") { r -> r.value(0) }
    ?.let { if (it === SqlValue.Null) null else bytesOf(it) }

/**
 * Whether the node with the root's ID is there, has no tombstone, is of type root and has no parent
 * (`State.rootSound`). Operations keep this; a damaged file may not, and merge refuses it.
 */
private fun Session.mergeRootSound(): Boolean = flag(
    "SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?1 AND type = 'root' AND parent_id IS NULL) " +
        "AND NOT EXISTS (SELECT 1 FROM tombstones WHERE id = ?1 AND kind = 'node')",
    Id.ROOT,
)

/**
 * [Container.merge] with both locks held: merges [theirs] into [mine], in one transaction of [mine]. The merged copy
 * works with this copy's key, else the other's; on failure it is locked again.
 */
internal fun mergeSessions(
    mine: Session,
    theirs: Session,
    sameContainer: Boolean,
    beforeApply: (() -> Unit)? = null,
): List<Conflict> {
    var tookKey = false
    var done = false
    try {
        val result =
            // each transaction starts by forgetting a key that is no longer stored in its copy (stale)
            mine.write { i ->
                // one snapshot of the other copy for everything read from it: its rows, key ID and chunks
                theirs.read { t ->
                    val theirKey = t.key
                    if (i.key == null && theirKey != null) {
                        i.key = DataKey.of(theirKey.id, theirKey.key)
                        tookKey = true
                    }
                    if (!sameContainer) throw fail(Code.OTHER_CONTAINER, "the copies belong to different containers")
                    if (!i.mergeRootSound() || !t.mergeRootSound()) {
                        throw fail(Code.CORRUPT, "the root of a copy is damaged")
                    }
                    // every wrapping of a copy has the same key ID (rule R4), and a key held is one of them
                    val ours = i.mergeKeyId()
                    val otherKey = t.mergeKeyId()
                    if (ours != null && otherKey != null && !ours.contentEquals(otherKey)) {
                        throw fail(Code.WRONG_KEY, "the copies have different data keys")
                    }
                    if ((ours != null || otherKey != null) && i.key == null) {
                        throw fail(Code.LOCKED, "both copies are locked")
                    }
                    val a = i.loadMergeCopy()
                    // opens what is sealed in either copy
                    val own = t.key
                    t.key = i.key?.let { DataKey.of(it.id, it.key) }
                    val b =
                        try {
                            t.loadMergeCopy().asOther()
                        } finally {
                            t.key?.wipe()
                            t.key = own
                        }
                    val m = MergeResult(a, b, i.key?.content)
                    m.run()
                    val guards = i.checkMergeGuards() // CORRUPT
                    t.checkMergeChunks(m, a, b) // CORRUPT
                    beforeApply?.invoke()
                    try {
                        i.applyMerge(m, a, b, t, guards)
                    } catch (e: SQLiteException) {
                        // this copy passed its CHECK constraints when it was opened to write, so a value that breaks
                        // one came from the other copy, which a read-only open does not check (R10)
                        if (e.resultCode != SQLiteErrorCode.SQLITE_CONSTRAINT_CHECK) throw e
                        throw fail(Code.CORRUPT, "the other copy holds a value the schema does not allow")
                    }
                    m.conflicts.toList()
                }
            }
        done = true
        return result
    } finally {
        if (!done && tookKey) {
            mine.key?.wipe()
            mine.key = null
        }
    }
}

/**
 * `CORRUPT` unless every blob the merge copies from this copy (the other one) has all its chunks, as stored: numbered
 * 0, 1, 2, … without gaps, adding up to the blob's size, and each, unless compressed, as many bytes as its size says
 * (sealed: and the overhead of sealing). A damaged copy cannot give a blob without its content, and the writes never
 * meet this.
 */
internal fun Session.checkMergeChunks(m: MergeResult, a: MergeCopy, b: MergeCopy) {
    for ((hash, blob) in b.blobs) {
        if (hash in a.blobs || hash in m.droppedBlobs) continue
        // the stored length of a compressed chunk says nothing about its size
        val overhead = if (blob.compression !== SqlValue.Null) {
            null
        } else if (blob.sealed) {
            SEAL_OVERHEAD
        } else {
            0
        }
        val sound =
            flag(
                "SELECT count(*) = coalesce(max(seq), -1) + 1 AND coalesce(min(seq), 0) = 0 " +
                    "AND coalesce(sum(size), 0) = ?1 " +
                    "AND (?2 IS NULL OR coalesce(sum(length(data) != size + ?2), 0) = 0) " +
                    "FROM blob_chunks WHERE blob_hash = ?3",
                blob.size,
                overhead,
                hash,
            )
        ensure(sound, Code.CORRUPT) { "the chunks of $hash are incomplete or damaged in the other copy" }
    }
}
