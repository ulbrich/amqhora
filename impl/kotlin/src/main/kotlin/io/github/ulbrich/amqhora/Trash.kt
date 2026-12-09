package io.github.ulbrich.amqhora

import java.util.TreeMap
import java.util.TreeSet

// The version trash, pruning, emptying the trash and unused content. The checks, and their order, follow
// `spec/Amqhora/Trash.lean` (README 3.3).

internal fun Session.softDeleteVersion(file: Id, version: Id, now: Long) {
    val n = file(file)
    val v = versionOf(n, version)
    if (v.isDeleted) throw fail(Code.IN_TRASH, "version $version is in the trash already")
    checkWritable(n)
    if (n.head == version) throw fail(Code.IS_HEAD, "version $version is the current one")
    execute("UPDATE versions SET deleted_at = ? WHERE id = ?", now, version)
}

internal fun Session.restoreVersion(file: Id, version: Id) {
    val n = file(file)
    val v = versionOf(n, version)
    if (!v.isDeleted) throw fail(Code.NOT_IN_TRASH, "version $version is not in the trash")
    checkWritable(n)
    execute("UPDATE versions SET deleted_at = NULL WHERE id = ?", version)
}

internal fun Session.setKeepCopies(file: Id, copies: Long?, now: Long) {
    val n = existing(file)
    if (n.isRoot) throw fail(Code.IS_ROOT, "the root has no versions")
    if (!n.isFile) throw fail(Code.NOT_A_FILE, "node $file is not a file")
    checkWritable(n)
    if (n.keepCopies == copies) return
    modify(file, "keep_copies = ?, changed_at = ?", copies, now)
    prune(file)
}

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
 * Removes the versions of [file] that its `keep_copies` no longer keeps ([keptVersions]); signed versions stay.
 */
internal fun Session.prune(file: Id) {
    val found =
        row(listOf("keep_copies", "head_version_id"), "FROM nodes WHERE id = ?", file) {
            it.longOrNull(0) to it.idOrNull(1)
        }
    val keep = found?.first ?: return
    val links = links(file)
    val kept = keptVersions(links, keep, found.second)
    kept.addAll(
        selectIds(
            "s.version_id",
            "FROM signatures s JOIN versions v ON v.id = s.version_id WHERE v.node_id = ? GROUP BY s.version_id",
            file,
        ),
    )
    removeVersions(file, links.filter { (id, l) -> !l.deleted && id !in kept }.keys.toList())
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
    if (gone.isEmpty()) return
    for ((id, parent) in newParents(links(file), gone.toHashSet())) {
        execute("UPDATE versions SET parent_id = ? WHERE id = ?", parent, id)
    }
    // detach first: a removed version may be the parent of another
    for (id in gone) execute("UPDATE versions SET parent_id = ? WHERE id = ?", null, id)
    for (id in gone) execute("DELETE FROM versions WHERE id = ?", id)
}
