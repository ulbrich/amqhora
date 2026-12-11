package io.github.ulbrich.amqhora

// Merging two copies of a container (SPECIFICATION section 6, `spec/Amqhora/Merge.lean`): a pure computation of the merged
// state from the rows of both copies, then one transaction that writes only what differs. MergeValues.kt holds the
// rows of one copy as a merge sees them, MergeLoad.kt reads them, MergeCompute.kt and MergeTreeFix.kt compute the
// merged state and MergeApply.kt writes it.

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
public data class Conflict(val kind: ConflictKind, val id: Id) {
    override fun toString(): String = "$kind $id"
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
internal fun mergeSessions(mine: Session, theirs: Session, sameContainer: Boolean): List<Conflict> {
    val theirKey = theirs.key
    val tookKey = mine.key == null && theirKey != null
    if (tookKey) mine.key = DataKey.of(theirKey.id, theirKey.key)
    var done = false
    try {
        val result =
            mine.write { i ->
                if (!sameContainer) throw fail(Code.OTHER_CONTAINER, "the copies belong to different containers")
                if (!i.mergeRootSound() || !theirs.read { it.mergeRootSound() }) {
                    throw fail(Code.CORRUPT, "the root of a copy is damaged")
                }
                val ours = i.mergeKeyId()
                val otherKey = theirs.mergeKeyId()
                if (ours != null && otherKey != null && !ours.contentEquals(otherKey)) {
                    throw fail(Code.WRONG_KEY, "the copies have different data keys")
                }
                if ((ours != null || otherKey != null) && i.key == null) {
                    throw fail(Code.LOCKED, "both copies are locked")
                }
                val a = i.loadMergeCopy()
                // opens what is sealed in either copy
                val own = theirs.key
                theirs.key = i.key?.let { DataKey.of(it.id, it.key) }
                val b =
                    try {
                        theirs.read { t -> t.loadMergeCopy().asOther() }
                    } finally {
                        theirs.key?.wipe()
                        theirs.key = own
                    }
                val m = MergeResult(a, b, i.key?.content)
                m.run()
                i.applyMerge(m, a, b, theirs)
                m.conflicts.toList()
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
