package io.github.ulbrich.amqhora

import java.util.TreeMap
import java.util.TreeSet

// The merged state, computed from the rows of both copies alone.

/** The later time, then the larger ID (`Merge.later`). */
private fun later(t1: Long, id1: Id, t2: Long, id2: Id): Boolean = t1 > t2 || (t1 == t2 && id1 > id2)

/** A version's creation time and ID: the order in which versions hold a version string. */
private data class VersionKey(val createdAt: Long, val id: Id) : Comparable<VersionKey> {
    override fun compareTo(other: VersionKey): Int = compareKeys(createdAt, id, other.createdAt, other.id)
}

/** The version strings of one file during step 6: the merged versions holding each, and those of its tombstones. */
private class FileStrings {
    /** Each string with the versions holding it, earliest first. */
    private val held = TreeMap<String, TreeSet<VersionKey>>()
    val buried = TreeSet<String>()

    fun hold(s: String, key: VersionKey) {
        held.getOrPut(s) { TreeSet() }.add(key)
    }

    fun release(s: String, key: VersionKey) {
        val h = held[s] ?: return
        h.remove(key)
        if (h.isEmpty()) held.remove(s)
    }

    /** The earliest holder of [s]. */
    fun earliest(s: String): VersionKey? = held[s]?.first()

    /** Whether a version other than [except] holds the set [h]. */
    private fun heldByOther(h: TreeSet<VersionKey>, except: VersionKey): Boolean = h.size > 1 || h.first() != except

    /** Whether a tombstone or a version but [except] holds [s]. */
    fun isUsed(s: String, except: VersionKey): Boolean = s in buried || held[s]?.let { heldByOther(it, except) } == true

    /** Whether a string a tombstone or a version but [except] holds starts with [prefix]. */
    fun hasPrefix(prefix: String, except: VersionKey): Boolean {
        if (buried.ceiling(prefix)?.startsWith(prefix) == true) return true
        for ((u, h) in held.tailMap(prefix, true)) {
            if (!u.startsWith(prefix)) break
            if (heldByOther(h, except)) return true
        }
        return false
    }
}

/** Orders by time, then ID. */
internal fun compareKeys(t1: Long, id1: Id, t2: Long, id2: Id): Int {
    val c = t1.compareTo(t2)
    return if (c != 0) c else id1.compareTo(id2)
}

/** A node's time of change and ID: the order in which nodes of one name keep it. */
private data class ChangeKey(val changedAt: Long, val id: Id) : Comparable<ChangeKey> {
    override fun compareTo(other: ChangeKey): Int = compareKeys(changedAt, id, other.changedAt, other.id)
}

/** A name in a folder. */
private data class NameKey(val parent: Id?, val name: String)

/** `null` before any value, as Rust's `Option` orders. */
private fun <T : Comparable<T>> compareNullable(a: T?, b: T?): Int = when {
    a == null && b == null -> 0
    a == null -> -1
    b == null -> 1
    else -> a.compareTo(b)
}

/**
 * The merged state and its conflicts, computed as `merge` in `spec/Amqhora/Merge.lean` does, in the steps of SPECIFICATION
 * section 6. Every list is sorted by ID, like every list the model builds.
 */
internal class MergeResult(
    val a: MergeCopy,
    val b: MergeCopy,
    /** The content MAC key, for the payloads of sealed versions. */
    private val contentKey: ByteArray?,
) {
    val nodes = TreeMap<Id, MNode>()
    val versions = TreeMap<Id, MVersion>()
    val tombstones = ArrayList<MTombstone>()
    val previews = ArrayList<MPreview>()
    val signatures = TreeMap<Id, MSignature>()
    var properties = TreeMap<String, String>(::compareUtf8)
    val nodeProperties = TreeMap<PropertyKey, SqlValue>()
    val extensions = TreeMap<String, MExtension>(::compareUtf8)
    val conflicts = ArrayList<Conflict>()

    /** Content no merged version uses. */
    val droppedBlobs = HashSet<ContentHash>()

    /** The versions of each file, from step 6 on. */
    private val byFile = HashMap<Id, MutableList<Id>>()

    // step 2: hard-deleted nodes, and versions with their strings
    private val deadNodes = TreeSet<Id>()
    private val deadVersions = TreeMap<Id, MTombstone>()

    /** The version tombstones of the merged copy, from step 5 on, and their version strings by file. */
    private val versionTombstones = ArrayList<MTombstone>()
    private val buried = HashMap<Id, HashSet<String>>()

    /** Every signature of either copy (step 5), and every row of them by version. */
    private val allSignatures = TreeMap<Id, MSignature>()
    private val signaturesOf = HashMap<Id, MutableList<MSignature>>()

    fun run() {
        mergeTombstones()
        mergeNodes()
        fixTree()
        mergeVersions()
        fixVersionStrings()
        chooseHeads()
        conflicts.removeAll { !isNew(it) }
        prune()
        mergePreviews()
        mergeSignatures()
        mergeProperties()
        dropUnusedContent()
        for (id in deadNodes) tombstones.add(MTombstone(id, null, ""))
        tombstones.addAll(versionTombstones)
        conflicts.sortWith { x, y ->
            val c = x.kind.text.compareTo(y.kind.text)
            if (c != 0) c else x.id.compareTo(y.id)
        }
    }

    /**
     * Whether [x], which the fix-ups of steps 4 to 7 found, is new to [a], the copy merged into (`Merge.isNew`): a
     * merge reports only what it changed in [a], so merging again reports nothing. Called after step 7, before pruning.
     */
    private fun isNew(x: Conflict): Boolean = when (x.kind) {
        ConflictKind.RENAMED, ConflictKind.CYCLE, ConflictKind.TOO_DEEP, ConflictKind.ORPHANED -> {
            val old = a.nodes[x.id]
            val n = nodes[x.id]
            when {
                old == null -> true
                n == null -> false
                x.kind == ConflictKind.RENAMED -> n.name != old.name
                else -> n.parent != old.parent
            }
        }
        ConflictKind.RENUMBERED, ConflictKind.TOO_LONG -> {
            val old = a.versions[x.id]
            val v = versions[x.id]
            old == null || v != null && (v.version != old.version || v.parent != old.parent)
        }
        ConflictKind.RESTORED -> a.versions[x.id].let { it == null || it.deletedAt != null }
        ConflictKind.BRANCH -> {
            val theirs = b.nodes[x.id]?.head
            // the merge added the second tip, or made a's head one
            a.nodes[x.id]?.head != nodes[x.id]?.head || theirs != null && theirs !in a.versions
        }
        ConflictKind.UNSIGNED -> true
    }

    private fun conflict(kind: ConflictKind, id: Id) {
        conflicts.add(Conflict(kind, id))
    }

    private fun bury(t: MTombstone) {
        if (t.node != null) buried.getOrPut(t.node) { HashSet() }.add(t.version)
        versionTombstones.add(t)
    }

    private fun payload(v: MVersion): ByteArray = versionPayload(contentKey, v.public())

    /** The union of the keys of two maps, sorted. */
    private fun <K : Comparable<K>> union(x: Map<K, *>, y: Map<K, *>): TreeSet<K> =
        TreeSet<K>(x.keys).also { it.addAll(y.keys) }

    /** Step 2: the union of the tombstones; of two strings for one version, the later. */
    private fun mergeTombstones() {
        deadNodes.addAll(a.nodeTombstones)
        deadNodes.addAll(b.nodeTombstones)
        val merged =
            mergeMaps(a.versionTombstones, b.versionTombstones) { x, y ->
                if (laterString(x.version, y.version) == x.version) x else y
            }
        deadVersions.putAll(merged)
    }

    /** Step 3: the union of the nodes; of two rows, the one changed later. */
    private fun mergeNodes() {
        for ((id, n) in mergeMaps(a.nodes, b.nodes, ::pickNode)) {
            if (id in deadNodes) continue
            nodes[id] = n.copy(head = null)
        }
    }

    /** Counts a change a merge makes to a node as one. */
    private fun modify(id: Id): MNode {
        val n = nodes.getValue(id)
        // as every change counts: past the largest count it wraps
        n.changeCount += 1
        return n
    }

    /** Step 4: orphans, cycles and nodes too deep go to the root; clashing names get suffixes. */
    private fun fixTree() {
        val order = nodes.keys.toList()
        for (id in order) {
            val n = nodes.getValue(id)
            val p = n.parent
            if (!n.isRoot && p != null && p !in nodes) {
                modify(id).parent = Id.ROOT
                conflict(ConflictKind.ORPHANED, id)
            }
        }
        val tree = order.map { TreeNode(it, nodes.getValue(it).parent, nodes.getValue(it).changedAt) }
        for ((kind, mover) in treeMoves(tree)) {
            modify(mover).parent = Id.ROOT
            conflict(kind, mover)
        }
        // the live nodes of each name in each folder, by the time they changed and then ID: the first one keeps the
        // name
        val byChange = ArrayList<Id>()
        val named = HashMap<NameKey, TreeSet<ChangeKey>>()
        for (id in order) {
            val n = nodes.getValue(id)
            if (n.deletedAt != null) continue
            if (!n.isRoot) byChange.add(id)
            named.getOrPut(NameKey(n.parent, n.name)) { TreeSet() }.add(ChangeKey(n.changedAt, id))
        }
        byChange.sortWith { x, y ->
            compareKeys(nodes.getValue(x).changedAt, x, nodes.getValue(y).changedAt, y)
        }
        // per name in a folder, the first suffix that may be free: a name in use stays in use, as a node leaves a
        // name only while another that changed earlier keeps it
        val nextSuffix = HashMap<NameKey, Int>()
        val limit = nodes.size + 4
        for (id in byChange) {
            val n = nodes.getValue(id)
            val parent = n.parent
            val name = n.name
            val me = ChangeKey(n.changedAt, id)
            val k = NameKey(parent, name)
            // another node of the name changed earlier
            val clash = named.getValue(k).first() != me
            if (!clash) continue

            fun taken(key: NameKey): Boolean {
                val s = named[key] ?: return false
                return s.size > 1 || (s.isNotEmpty() && s.first() != me)
            }
            var s = minOf(nextSuffix[k] ?: 2, limit)
            while (s < limit && taken(NameKey(parent, suffixed(name, s)))) s++
            nextSuffix[k] = s + 1
            named.getValue(k).remove(me)
            val newName = suffixed(name, s)
            modify(id).name = newName
            named.getOrPut(NameKey(parent, newName)) { TreeSet() }.add(me)
            conflict(ConflictKind.RENAMED, id)
        }
    }

    /** Whether a signature row of either copy covers [v] as it is. */
    private fun covered(v: MVersion): Boolean {
        val rows = signaturesOf[v.id] ?: return false
        for (g in rows) {
            val p = g.payload ?: continue
            if (p.contentEquals(payload(v))) return true
        }
        return false
    }

    /** Step 5: the union of the versions, without those of hard-deleted files; parents follow what either pruned. */
    private fun mergeVersions() {
        // Every row counts here, also both of a signature in both copies: which one stays depends on the merged
        // version.
        val signatureIds = union(a.signatures, b.signatures)
        for (id in signatureIds) {
            for (g in listOfNotNull(a.signatures[id], b.signatures[id])) {
                val v = g.version ?: continue
                signaturesOf.getOrPut(v) { ArrayList() }.add(g)
            }
        }
        val rows = mergeMaps(a.versions, b.versions, ::pickVersion).values.filter { it.id !in deadVersions }
        val merged = HashMap<Id, MVersion>()
        for (v in rows) merged[v.id] = v
        allSignatures.putAll(mergeMaps(a.signatures, b.signatures) { x, y -> pickSignature(x, y, merged) })
        // the kept versions with their creation times
        val live = HashMap<Id, Long>()
        for (v in rows) if (v.node in nodes) live[v.id] = v.createdAt
        val fuel = a.versions.size + b.versions.size + 1
        val memo = HashMap<Id, Id?>()
        for (v in rows) {
            if (v.node !in nodes) continue
            var best: Id? = null
            for (r in listOfNotNull(a.versions[v.id], b.versions[v.id])) {
                val p = resolveParent(live, memo, fuel, r.parent) ?: continue
                val bb = best
                if (bb == null || later(live.getValue(p), p, live.getValue(bb), bb)) best = p
            }
            val c = v.copy()
            c.parent = best
            versions[c.id] = c
        }
        for (t in deadVersions.values.toList()) bury(t)
        for (v in rows) {
            if (v.node !in nodes) bury(MTombstone(v.id, v.node, v.version))
        }
    }

    /** A version not in `live` whose parents in either copy are being resolved. */
    private class Frame(val id: Id, val fuel: Int, val parents: List<Id?>, var next: Int = 0, var best: Id? = null)

    /**
     * The nearest of [p] and its ancestors in either copy that [live] has; of two, the later one. [fuel] bounds how
     * far up it goes. This is the recursion of the model, step for step, with a stack of its own: a damaged copy can
     * hold a chain of any length. A result is remembered once all parents of a frame are resolved.
     */
    private fun resolveParent(live: Map<Id, Long>, memo: HashMap<Id, Id?>, fuel: Int, p: Id?): Id? {
        fun createdOf(i: Id): Long = (a.versions[i] ?: b.versions[i])?.createdAt ?: 0

        // a result at once (as the first), or a frame for `q` that needs its parents first
        fun start(q: Id?, f: Int): Pair<Id?, Frame?> {
            if (q == null || f == 0) return null to null
            if (q in live) return q to null
            if (memo.containsKey(q)) return memo[q] to null
            val parents = listOfNotNull(a.versions[q], b.versions[q]).map { it.parent }
            return null to Frame(q, f, parents)
        }

        fun take(f: Frame, q: Id?) {
            if (q == null) return
            val best = f.best
            if (best == null || later(createdOf(q), q, createdOf(best), best)) f.best = q
        }
        val (first, frame) = start(p, fuel)
        if (frame == null) return first
        val stack = ArrayList<Frame>()
        stack.add(frame)
        while (true) {
            val top = stack.last()
            if (top.next < top.parents.size) {
                val parent = top.parents[top.next]
                top.next++
                val (r, f) = start(parent, top.fuel - 1)
                if (f == null) take(top, r) else stack.add(f)
                continue
            }
            val done = stack.removeAt(stack.size - 1)
            memo[done.id] = done.best
            if (stack.isEmpty()) return done.best
            take(stack.last(), done.best)
        }
    }

    /** Every version above [start], starting with it. */
    private fun versionAncestors(start: Id?): List<Id> {
        val out = ArrayList<Id>()
        var p = start
        var fuel = versions.size
        while (p != null && fuel > 0) {
            fuel--
            out.add(p)
            val v = versions[p] ?: break
            p = v.parent
        }
        return out
    }

    /** The depth of every version: 0 without a parent; a parent that is gone counts as one level. Bounded. */
    private fun versionDepths(): HashMap<Id, Int> {
        val limit = versions.size
        val depth = HashMap<Id, Int>()
        for (start in versions.keys) {
            // the chain up to a known depth, the top, or the end of the fuel
            val chain = ArrayList<Id>()
            var id = start
            var fuel = limit
            var base: Int?
            while (true) {
                val known = depth[id]
                if (known != null) {
                    base = known
                    break
                }
                chain.add(id)
                val p = versions.getValue(id).parent
                if (p == null) {
                    base = null
                    break
                }
                if (p !in versions || fuel == 0) {
                    depth[id] = minOf(1, limit)
                    chain.removeAt(chain.size - 1)
                    base = minOf(1, limit)
                    break
                }
                id = p
                fuel--
            }
            var d =
                base ?: run {
                    val top = chain.removeAt(chain.size - 1)
                    depth[top] = 0
                    0
                }
            for (i in chain.indices.reversed()) {
                d = minOf(d + 1, limit)
                depth[chain[i]] = d
            }
        }
        return depth
    }

    /**
     * Step 6: a version whose string is taken, or that no longer descends from its parent's, gets a new one
     * (`renumbered`); one for which the branch rule gives more than 255 bytes gets one by the fallback of [renumber],
     * maybe with a new parent (`too_long`).
     */
    private fun fixVersionStrings() {
        for ((id, v) in versions) byFile.getOrPut(v.node) { ArrayList() }.add(id)
        // parents before their children (device clocks may disagree), then the earliest
        val depth = versionDepths()
        val order = versions.keys.toMutableList()
        order.sortWith { x, y ->
            val c = depth.getValue(x).compareTo(depth.getValue(y))
            if (c != 0) {
                c
            } else {
                compareKeys(versions.getValue(x).createdAt, x, versions.getValue(y).createdAt, y)
            }
        }
        val strings = HashMap<Id, FileStrings>()
        // the children of each version within its file
        val children = HashMap<Pair<Id, Id>, Int>()
        for (v in versions.values) {
            strings.getOrPut(v.node) { FileStrings() }.hold(v.version, VersionKey(v.createdAt, v.id))
            v.parent?.let { p -> children.merge(v.node to p, 1, Int::plus) }
        }
        for ((node, gone) in buried) strings.getOrPut(node) { FileStrings() }.buried.addAll(gone)
        for (id in order) {
            val v = versions.getValue(id)
            val key = VersionKey(v.createdAt, v.id)
            val file = strings.getValue(v.node)
            // an earlier version holds the string, or a tombstone does
            val taken = v.version in file.buried || file.earliest(v.version) != key
            val parentString = v.parent?.let { versions[it] }?.version
            if (!taken && descendsFrom(parentString, v.version)) continue
            val (parent, renumbered, tooLong) = renumber(v, file, children)
            file.release(v.version, key)
            file.hold(renumbered, key)
            v.version = renumbered
            if (parent != v.parent) {
                v.parent?.let { children.merge(v.node to it, -1, Int::plus) }
                parent?.let { children.merge(v.node to it, 1, Int::plus) }
                v.parent = parent
            }
            conflict(if (tooLong) ConflictKind.TOO_LONG else ConflictKind.RENUMBERED, id)
        }
    }

    /**
     * A new parent and string for [v] (`Merge.renumber`), and whether the branch rule gave a string longer than 255
     * bytes. Without a parent: the smallest free number. With one: the parent's string incremented if free and the
     * parent has no other child, else the first free branch. If that is too long: the smallest free string with the
     * numbers of the parent, or of the nearest ancestor where one fits, and a larger last number; that ancestor
     * becomes the parent. If none has room, the version loses its parent. [file] holds the strings of [v]'s file,
     * [children] how many children each version has in its file. Numbers are digit strings of any length.
     */
    private fun renumber(
        v: MVersion,
        file: FileStrings,
        children: Map<Pair<Id, Id>, Int>,
    ): Triple<Id?, String, Boolean> {
        val except = VersionKey(v.createdAt, v.id)

        // one of the first `used + 1` strings is free, so looking on until one is gives what a search bounded by the
        // count of the strings in use gives
        fun top(): String = generateSequence(1L) { it + 1 }.map { it.toString() }.first { !file.isUsed(it, except) }
        val p = v.parent?.let { versions[it] }?.takeIf { it.id != v.id } ?: return Triple(null, top(), false)
        // `v` is a child of `p` in the same file; another one makes it a branch
        val hasChild = (children[v.node to p.id] ?: 0) >= 2
        val inc = incrementLabel(p.version)
        val branch =
            if (!hasChild && !file.isUsed(inc, except)) {
                inc
            } else {
                val b = generateSequence(1L) { it + 1 }.first { !file.hasPrefix("${p.version}.$it.", except) }
                "${p.version}.$b.1"
            }
        if (branch.length <= MAX_VERSION_BYTES) return Triple(p.id, branch, false)
        // the ancestors from `p` up, without `v`, at most one per other version
        var q: MVersion? = p
        var fuel = versions.size - 1
        while (q != null && fuel > 0) {
            fuel--
            // the smallest free string after `q`'s; a larger one is never shorter
            var x = incrementLabel(q.version)
            while (file.isUsed(x, except)) x = incrementLabel(x)
            if (x.length <= MAX_VERSION_BYTES) return Triple(q.id, x, true)
            q = q.parent?.let { versions[it] }?.takeIf { it.id != v.id }
        }
        return Triple(null, top(), true)
    }

    /** One head a copy names for a file: when the copy changed the file, and the head's creation time. */
    private class Head(val updatedAt: Long, val createdAt: Long, val id: Id)

    /** Step 7: the head of the copy that changed the file later, if it is still there and not in the trash. */
    private fun chooseHeads() {
        for (id in nodes.keys.toList()) {
            val node = nodes.getValue(id)
            if (!node.isFile) continue
            val own: List<Id> = byFile[id] ?: emptyList()
            val ownSet = own.toHashSet()

            fun alive(i: Id): Boolean = i in ownSet && versions.getValue(i).deletedAt == null
            val heads = ArrayList<Head>()
            for (r in listOfNotNull(a.nodes[id], b.nodes[id])) {
                val h = r.head ?: continue
                if (h in ownSet) heads.add(Head(r.updatedAt, versions.getValue(h).createdAt, h))
            }
            heads.sortWith { x, y ->
                val c = y.updatedAt.compareTo(x.updatedAt)
                if (c != 0) c else compareKeys(y.createdAt, y.id, x.createdAt, x.id)
            }

            fun latestOf(aliveOnly: Boolean): Id? {
                var best: MVersion? = null
                for (i in own) {
                    val v = versions.getValue(i)
                    if (aliveOnly && v.deletedAt != null) continue
                    val bb = best
                    if (bb == null || !later(bb.createdAt, bb.id, v.createdAt, v.id)) best = v
                }
                return best?.id
            }
            var choice = heads.firstOrNull { alive(it.id) }?.id
            if (choice == null) choice = latestOf(true)
            if (choice == null) choice = heads.firstOrNull()?.id
            if (choice == null) choice = latestOf(false)
            if (heads.size == 2 && heads[0].id != heads[1].id) {
                val x = heads[0].id
                val y = heads[1].id
                if (y !in versionAncestors(versions.getValue(x).parent) &&
                    x !in versionAncestors(versions.getValue(y).parent)
                ) {
                    conflict(ConflictKind.BRANCH, id)
                }
            }
            node.head = choice
            if (choice != null && !alive(choice)) {
                versions.getValue(choice).deletedAt = null
                conflict(ConflictKind.RESTORED, choice)
            }
        }
    }

    /** Step 8: pruning again, for every writable file. */
    private fun prune() {
        val signed = HashSet<Id>()
        for ((id, g) in allSignatures) {
            signatures[id] = g
            g.version?.let { signed.add(it) }
        }
        for (id in nodes.keys.toList()) {
            val n = nodes.getValue(id)
            if (n.isFile && n.writable) removeVersions(id, pruned(n, signed), signed)
        }
    }

    /**
     * The versions of [n] that pruning removes (`State.pruned`); signed versions stay. The model walks the live
     * versions above every live version; here the next live version above each one is found once, and the walks
     * that keep versions stop where an earlier one kept more.
     */
    private fun pruned(n: MNode, signed: Set<Id>): List<Id> {
        val keep = n.keep ?: return emptyList()
        val k = maxOf(keep, 0L)
        val live = (byFile[n.id] ?: emptyList()).map { versions.getValue(it) }.filter { it.deletedAt == null }
        // the next live version from p up (a parent may be in another file); a missing version, or a cycle in the
        // trash, ends the walk
        val skipDeleted =
            SkipWalk({ versions[it]?.parent }, { versions[it]?.deletedAt != null }, versions.size)
        val upMemo = HashMap<Id, Id?>()

        fun up(x: Id): Id? = upMemo.getOrPut(x) {
            skipDeleted.end(versions[x]?.parent)?.takeIf { versions[it]?.let { v -> v.deletedAt == null } == true }
        }
        // every live version above a live one of the file
        val below = HashSet<Id>()
        for (w in live) {
            var x = up(w.id)
            while (x != null && below.add(x)) x = up(x)
        }
        val kept = HashSet<Id>()
        val budgets = Budgets()
        for (anchor in live) {
            if (anchor.id in below && n.head != anchor.id) continue
            kept.add(anchor.id)
            budgets.walk(up(anchor.id), k, ::up) { kept.add(it) }
        }
        return live.filter { it.id !in kept && it.id !in signed }.map { it.id }
    }

    /** `State.removeVersions`: tombstones, parents move up, signatures go. */
    private fun removeVersions(file: Id, gone: List<Id>, signed: Set<Id>) {
        if (gone.isEmpty()) return
        val own = byFile[file] ?: emptyList()
        val out = gone.toHashSet()
        val before = HashMap<Id, Id?>()
        for (i in own) before[i] = versions.getValue(i).parent
        val surviving = SkipWalk({ before[it] }, { it in out }, before.size)
        val left = own.filter { it !in out }
        val parents = left.map { surviving.end(versions.getValue(it).parent) }
        for (id in gone) {
            val v = versions.remove(id) ?: throw InternalException("a pruned version is gone")
            bury(MTombstone(id, v.node, v.version))
        }
        for ((i, p) in left.zip(parents)) versions.getValue(i).parent = p
        byFile[file] = left.toMutableList()
        if (gone.any { it in signed }) {
            signatures.entries.removeIf { (_, g) -> g.version != null && g.version in out }
        }
    }

    /** Step 9, previews: of two, the newer, then the sealed one, then the larger image; of sealed content, sealed. */
    private fun mergePreviews() {
        val sealedNodes =
            versions.values
                .filter { it.sealed }
                .map { it.node }
                .toHashSet()
        for (p in mergeMaps(a.previews, b.previews, ::pickPreview).values) {
            if (p.node !in nodes) continue
            previews.add(p.copy(sealed = p.sealed || p.node in sealedNodes))
        }
    }

    /** Step 9, signatures: those of versions that are gone go too; those whose payload no longer matches, unsigned. */
    private fun mergeSignatures() {
        for (id in allSignatures.keys) {
            val g = signatures[id] ?: continue
            val vid = g.version ?: continue
            val v = versions[vid]
            if (v == null) {
                signatures.remove(id)
                continue
            }
            val matches = g.payload?.contentEquals(payload(v)) == true
            if (!matches) {
                signatures.remove(id)
                // only what this merge changed in a (`Merge.isNew`)
                if (id in a.signatures) conflict(ConflictKind.UNSIGNED, id)
            }
        }
    }

    /**
     * Step 9, app properties of the container and of every node that stays: the union; of two values, the larger. The
     * register of extension tables: the union; of two entries of a name, the later ([MExtension.laterThan]); a removal
     * is not merged.
     */
    private fun mergeProperties() {
        properties = TreeMap<String, String>(::compareUtf8).also { it.putAll(a.properties) }
        for ((k, y) in b.properties) {
            val x = properties[k]
            // byte order is code point order
            if (x == null || compareUtf8(x, y) < 0) properties[k] = y
        }
        extensions.putAll(a.extensions)
        for ((name, y) in b.extensions) {
            val x = extensions[name]
            if (x == null || y.laterThan(x)) extensions[name] = y
        }
        for ((k, x) in a.nodeProperties) if (k.node in nodes) nodeProperties[k] = x
        for ((k, y) in b.nodeProperties) {
            if (k.node !in nodes) continue
            val x = nodeProperties[k]
            if (x == null || sqliteCompare(x, y) < 0) nodeProperties[k] = y
        }
    }

    /**
     * Step 9, content: only content a merged version uses stays, so plain content that one copy sealed goes, and
     * merging again brings back nothing.
     */
    private fun dropUnusedContent() {
        val used = versions.values.map { it.hash }.toHashSet()
        for (hash in a.blobs.keys + b.blobs.keys) if (hash !in used) droppedBlobs.add(hash)
    }

    private fun pickVersion(x: MVersion, y: MVersion): MVersion {
        var content = x
        if (x.hash != y.hash) {
            val sealedRow = if (x.sealed) x else y
            val plainRow = if (x.sealed) y else x
            content = sealedRow
            if (covered(plainRow) && !covered(sealedRow)) content = plainRow
        }
        val v = content.copy()
        v.deletedAt = if (compareNullable(x.deletedAt, y.deletedAt) < 0) y.deletedAt else x.deletedAt
        v.version = laterString(x.version, y.version)
        return v
    }

    /**
     * Chooses between the rows of a signature in both copies, by data, not by side: the one whose payload matches
     * the merged version, if exactly one does; otherwise the larger by payload, signature, public key, signer (none
     * first) and creation time. Of two equal rows, [x].
     */
    private fun pickSignature(x: MSignature, y: MSignature, merged: Map<Id, MVersion>): MSignature {
        fun matches(g: MSignature): Boolean {
            val vid = g.version ?: return false
            val p = g.payload ?: return false
            val v = merged[vid] ?: return false
            return p.contentEquals(payload(v))
        }
        val mx = matches(x)
        val my = matches(y)
        if (mx != my) return if (mx) x else y
        var o = compareBytes(x.rawPayload, y.rawPayload)
        if (o == 0) o = compareBytes(x.signature, y.signature)
        if (o == 0) o = compareBytes(bytesOf(x.publicKey), bytesOf(y.publicKey))
        if (o == 0) o = (x.signer != SqlValue.Null).compareTo(y.signer != SqlValue.Null)
        if (o == 0) o = compareBytes(bytesOf(x.signer), bytesOf(y.signer))
        if (o == 0) o = x.createdAt.compareTo(y.createdAt)
        return if (o < 0) y else x
    }
}

/**
 * Every key of [x] or [y] with its value, sorted by key: the value of the one map that has the key, or [pick] of
 * both values (`x`'s first).
 */
private inline fun <K : Comparable<K>, V : Any> mergeMaps(
    x: Map<K, V>,
    y: Map<K, V>,
    pick: (V, V) -> V,
): TreeMap<K, V> {
    val out = TreeMap<K, V>(x)
    for ((k, w) in y) out[k] = x[k]?.let { pick(it, w) } ?: w
    return out
}

/** `Merge.nodeOrder`, then the role. */
private fun nodeOrder(x: MNode, y: MNode): Int {
    var c = x.changedAt.compareTo(y.changedAt)
    if (c == 0) c = x.changeCount.compareTo(y.changeCount)
    if (c == 0) c = compareUtf8(x.name, y.name)
    if (c == 0) c = compareNullable(x.deletedAt, y.deletedAt)
    if (c == 0) c = compareNullable(x.parent, y.parent)
    if (c == 0) c = x.deletable.compareTo(y.deletable)
    if (c == 0) c = x.writable.compareTo(y.writable)
    if (c == 0) c = compareNullable(x.keep, y.keep)
    if (c == 0) c = x.sealed.compareTo(y.sealed)
    if (c == 0) c = sqliteCompare(x.role, y.role) // outside the model
    return c
}

private fun pickNode(x: MNode, y: MNode): MNode {
    val w = (if (nodeOrder(x, y) < 0) y else x).copy()
    w.changeCount = maxOf(x.changeCount, y.changeCount)
    w.updatedAt = maxOf(x.updatedAt, y.updatedAt)
    w.createdAt = minOf(x.createdAt, y.createdAt)
    w.sealed = x.sealed || y.sealed // a sealed name stays sealed, as sealed content does
    return w
}

/** Of two strings for one version, the longer (in bytes), then the larger. */
private fun laterString(x: String, y: String): String {
    val xl = x.toByteArray(Charsets.UTF_8).size
    val yl = y.toByteArray(Charsets.UTF_8).size
    if (xl != yl) return if (xl > yl) x else y
    return if (compareUtf8(x, y) < 0) y else x
}

private fun pickPreview(x: MPreview, y: MPreview): MPreview {
    var o = x.createdAt.compareTo(y.createdAt)
    if (o == 0) o = x.sealed.compareTo(y.sealed)
    if (o == 0) o = compareBytes(x.image, y.image)
    return if (o < 0) y else x
}

/** Compares two numbers written as digit strings without leading zeros, of any length. */
private fun compareNumbers(a: String, b: String): Int {
    val c = a.length.compareTo(b.length)
    return if (c != 0) c else compareUtf8(a, b)
}

/** `State.descendsFrom`: whether version string [v] can be a child of [parent]. */
internal fun descendsFrom(parent: String?, v: String): Boolean {
    if (parent == null) return true
    val ps = parent.split('.')
    val vs = v.split('.')
    val k = ps.size - 1
    for (i in 0 until k) {
        if (i >= vs.size || vs[i] != ps[i]) return false
    }
    if (ps.size > vs.size) return false
    val order = compareNumbers(ps[k], vs[k])
    return if (ps.size == vs.size) order < 0 else order <= 0
}

/**
 * `Merge.suffixed`: `notes.md` with suffix 2 is `notes (2).md`. Too long a name loses characters at the end of the
 * part before the extension, or, if that is not enough, of the whole name.
 */
internal fun suffixed(name: String, k: Int): String {
    val cs = name.codePoints().toArray()
    val dot = cs.lastIndexOf('.'.code)
    val base = if (dot > 0) cs.copyOfRange(0, dot) else cs
    val ext = if (dot > 0) cs.copyOfRange(dot, cs.size) else IntArray(0)
    val tag = " ($k)".codePoints().toArray()

    fun size(vararg parts: IntArray): Int = parts.sumOf { p -> p.sumOf { utf8Length(it) } }

    fun fit(b: IntArray, tail: IntArray): String {
        for (j in b.size downTo 0) {
            if (size(b.copyOfRange(0, j), tail) <= MAX_NAME_BYTES) return String(b, 0, j)
        }
        return ""
    }
    if (size(tag, ext) <= MAX_NAME_BYTES) {
        val tail = tag + ext
        return fit(base, tail) + String(tail, 0, tail.size)
    }
    return fit(cs, tag) + String(tag, 0, tag.size)
}

/** The number of bytes of a code point in UTF-8. */
private fun utf8Length(c: Int): Int = when {
    c < 0x80 -> 1
    c < 0x800 -> 2
    c < 0x10000 -> 3
    else -> 4
}
