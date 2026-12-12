package io.github.ulbrich.amqhora

import java.util.TreeMap
import java.util.TreeSet

// The version trash, pruning, emptying the trash and unused content. The checks, and their order, follow
// `spec/Amqhora/Trash.lean` (SPECIFICATION 3.3).

/** The checks of `soft_delete_version`, in the order of SPECIFICATION 3.3. */
internal fun Session.checkSoftDeleteVersion(file: Id, version: Id) {
    val n = file(file) // NOT_FOUND, NOT_A_FILE
    val v = versionOf(n, version) // NOT_FOUND
    ensure(!v.isDeleted, Code.IN_TRASH) { "version $version is in the trash already" }
    checkWritable(n) // IN_TRASH, NOT_WRITABLE
    ensure(n.head != version, Code.IS_HEAD) { "version $version is the current one" }
}

internal fun Session.applySoftDeleteVersion(version: Id, now: Long) {
    execute("UPDATE versions SET deleted_at = ? WHERE id = ?", now, version)
}

/** The checks of `restore_version`, in the order of SPECIFICATION 3.3. */
internal fun Session.checkRestoreVersion(file: Id, version: Id) {
    val n = file(file) // NOT_FOUND, NOT_A_FILE
    val v = versionOf(n, version) // NOT_FOUND
    ensure(v.isDeleted, Code.NOT_IN_TRASH) { "version $version is not in the trash" }
    checkWritable(n) // IN_TRASH, NOT_WRITABLE
}

internal fun Session.applyRestoreVersion(version: Id) {
    execute("UPDATE versions SET deleted_at = NULL WHERE id = ?", version)
}

/**
 * The checks of `set_keep_copies`, in the order of SPECIFICATION 3.3; what pruning then reads, or `null` if it changes
 * nothing.
 */
internal fun Session.checkSetKeepCopies(file: Id, copies: Long?): PruneInput? {
    val n = need(nodeOrNull(file), Code.NOT_FOUND) { "no node $file" }
    ensure(!n.isRoot, Code.IS_ROOT) { "the root has no versions" }
    ensure(n.isFile, Code.NOT_A_FILE) { "node $file is not a file" }
    checkWritable(n) // IN_TRASH, NOT_WRITABLE
    return if (n.keepCopies == copies) null else pruneInput(file, copies, n.head)
}

internal fun Session.applySetKeepCopies(file: Id, copies: Long?, now: Long, prune: PruneInput) {
    modify(file, "keep_copies = ?, changed_at = ?", copies, now)
    applyPrune(file, prune)
}

/** Empties the trash; it has no checks: what cannot go stays. */
internal fun Session.emptyTrash() {
    for (id in selectIds("id", "FROM nodes WHERE deleted_at IS NOT NULL")) {
        if (subtreeHasNonDeletable(id)) continue
        // ON DELETE CASCADE removes the subtree; a node inside that was deleted already is gone, which is fine
        execute("DELETE FROM nodes WHERE id = ?", id)
    }
    val files =
        selectIds(
            "v.node_id",
            "FROM versions v JOIN nodes n ON n.id = v.node_id WHERE v.deleted_at IS NOT NULL AND n.is_writable = 1 " +
                "GROUP BY v.node_id",
        )
    for (file in files) {
        if (inTrash(file)) continue
        removeVersions(file, selectIds("id", "FROM versions WHERE node_id = ? AND deleted_at IS NOT NULL", file))
    }
}

internal fun Session.gcBlobs() {
    execute("DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)")
}

/** What pruning needs to know about a version. */
internal class Link(val parent: Id?, val deleted: Boolean)

/**
 * What pruning a file reads, so that its writes look nothing up: the parent and trash state of every version, the
 * signed versions, how many versions it keeps (`null`: all) and its current version.
 */
internal class PruneInput(val links: TreeMap<Id, Link>, val signed: Set<Id>, val keep: Long?, val head: Id?) {
    /** The input once a new version [vid], on top of [head], has become the current one. */
    fun withNewHead(vid: Id): PruneInput {
        val more = TreeMap(links)
        more[vid] = Link(head, false)
        return PruneInput(more, signed, keep, vid)
    }
}

/** Reads what pruning [file] needs when it keeps [keep] versions per branch and its current version is [head]. */
internal fun Session.pruneInput(file: Id, keep: Long?, head: Id?): PruneInput {
    if (keep == null) return PruneInput(TreeMap(), emptySet(), null, head)
    val signed =
        selectIds(
            "s.version_id",
            "FROM signatures s JOIN versions v ON v.id = s.version_id WHERE v.node_id = ? GROUP BY s.version_id",
            file,
        ).toHashSet()
    return PruneInput(links(file), signed, keep, head)
}

/** The parent and trash state of every version of [file]. */
private fun Session.links(file: Id): TreeMap<Id, Link> {
    val links = TreeMap<Id, Link>()
    each(listOf("id", "parent_id", "deleted_at IS NOT NULL"), "FROM versions WHERE node_id = ?", file) {
        links[it.id(0)] = Link(it.idOrNull(1), it.bool(2))
    }
    return links
}

/**
 * The versions pruning keeps, but the signed ones: the current version and the branch tips, each with up to [keep]
 * versions above it that are not in the trash. Versions in the trash neither count nor go. The next such version
 * above each one is found once, and the walks that keep versions stop where an earlier one kept more, so no version
 * is passed more often than there are versions (decision D5).
 */
internal fun keptVersions(links: Map<Id, Link>, keep: Long, head: Id?): TreeSet<Id> {
    // the next version from p up that is not in the trash; a missing version, or a cycle in the trash, ends the walk
    val skipDeleted = SkipWalk({ links[it]?.parent }, { links[it]?.deleted == true }, links.size)

    fun liveAbove(p: Id?): Id? = skipDeleted.end(p)?.takeIf { links[it]?.deleted == false }
    val up = HashMap<Id, Id?>()
    for ((id, l) in links) if (!l.deleted) up[id] = liveAbove(l.parent)
    // a version is a tip unless it is the next live version above another live one
    val notTip = up.values.filterNotNullTo(HashSet())
    val kept = TreeSet<Id>()
    val budgets = Budgets()
    // no walk is longer than the versions there are, whatever keep says
    val steps = minOf(maxOf(keep, 0L), links.size.toLong())
    for ((id, l) in links) {
        if (l.deleted || (id in notTip && head != id)) continue
        kept.add(id)
        budgets.walk(up[id], steps, { up[it] }) { kept.add(it) }
    }
    return kept
}

/**
 * Removes the versions of [file] that its `keep_copies` no longer keeps ([keptVersions]); signed versions stay. It
 * only writes: [input] holds what it needs.
 */
internal fun Session.applyPrune(file: Id, input: PruneInput) {
    val keep = input.keep ?: return
    val kept = keptVersions(input.links, keep, input.head)
    kept.addAll(input.signed)
    removeVersions(file, input.links.filter { (id, l) -> !l.deleted && id !in kept }.keys.toList(), input.links)
}

/**
 * The new parent of each version that stays and whose parent goes: the nearest version above that stays, each
 * version walked once.
 */
internal fun newParents(links: Map<Id, Link>, removed: Set<Id>): List<Pair<Id, Id?>> {
    val surviving = SkipWalk({ links[it]?.parent }, { it in removed }, links.size)
    val out = ArrayList<Pair<Id, Id?>>()
    for ((id, l) in links) {
        val first = l.parent
        if (first == null || id in removed || first !in removed) continue
        out.add(id to surviving.end(first))
    }
    return out
}

/**
 * Deletes versions of [file] for good. Their children move up to the nearest version above that stays; the
 * tombstones record the IDs and version strings.
 */
internal fun Session.removeVersions(file: Id, gone: List<Id>) {
    if (gone.isNotEmpty()) removeVersions(file, gone, links(file))
}

/** [removeVersions] with the [links] of [file] read before. */
private fun Session.removeVersions(file: Id, gone: List<Id>, links: Map<Id, Link>) {
    if (gone.isEmpty()) return
    for ((id, parent) in newParents(links, gone.toHashSet())) {
        execute("UPDATE versions SET parent_id = ? WHERE id = ?", parent, id)
    }
    // detach first: a removed version may be the parent of another
    for (id in gone) execute("UPDATE versions SET parent_id = ? WHERE id = ?", null, id)
    for (id in gone) execute("DELETE FROM versions WHERE id = ?", id)
}

/**
 * The trash of a container, reached through [Container.trash]: soft-deleting and restoring nodes and versions, and
 * deleting them for good. It holds no state of its own.
 */
public class Trash internal constructor(private val container: Container) {
    /** Moves a node to the trash; everything inside it goes with it. `IN_TRASH` only if the node itself is there. */
    public fun delete(id: Id): Unit = container.change { s, now ->
        s.checkSoftDelete(id)
        s.applySoftDelete(id, now)
    }

    /**
     * Undoes a soft delete, under the node's old name or, if [name] is given, a new one. `NOT_IN_TRASH` unless the
     * node itself is soft-deleted.
     */
    @JvmOverloads
    public fun restore(id: Id, name: String? = null): Unit =
        container.change { s, now -> s.applyRestore(s.checkRestore(id, name), now) }

    /**
     * Deletes a node, everything inside it and all their versions for good. Their IDs are kept as tombstones and can
     * never be used again.
     */
    public fun purge(id: Id): Unit = container.change { s, _ ->
        s.checkPurge(id)
        s.applyPurge(id)
    }

    /**
     * Deletes for good everything in the trash that can be: every soft-deleted node with everything inside it
     * (unless something inside was made non-deletable), then every soft-deleted version of a writable file outside
     * the trash. Their IDs are kept as tombstones. Content stays until [Maintenance.collectGarbage].
     */
    public fun empty(): Unit = container.change { s, _ -> s.emptyTrash() }

    /** Whether a node is soft-deleted itself or inside a soft-deleted folder; `NOT_FOUND` for an unknown ID. */
    public fun contains(id: Id): Boolean = container.view {
        it.existing(id)
        it.inTrash(id)
    }

    /**
     * Moves one version of a file to the trash. `IN_TRASH` if the version is there already or the file is in the
     * trash, `NOT_WRITABLE` for a read-only file, `IS_HEAD` for the current version.
     */
    public fun deleteVersion(file: Id, version: Id): Unit = container.change { s, now ->
        s.checkSoftDeleteVersion(file, version)
        s.applySoftDeleteVersion(version, now)
    }

    /** Takes one version of a file out of the trash. `NOT_IN_TRASH` unless the version is soft-deleted. */
    public fun restoreVersion(file: Id, version: Id): Unit = container.change { s, _ ->
        s.checkRestoreVersion(file, version)
        s.applyRestoreVersion(version)
    }
}
