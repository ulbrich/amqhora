package io.github.ulbrich.amqhora

import java.util.TreeSet

// Step 4 of a merge, the part that moves nodes: cycles and nodes too deep go to the root (`fixCycles` and `fixDepth`
// in `spec/Amqhora/Merge.lean`).
//
// The model finds, on every pass, the first node in ID order on a cycle (or too deep) by walking the ancestors of
// every node. That costs time with the cube of a long chain's length. This computes the same moves, in the same
// order, from a dense copy of the tree: which nodes are on a cycle is computed once, and each node too deep is found
// with one walk up (decision F4).

/** One node as the tree fixes see it. */
internal class TreeNode(val id: Id, val parent: Id?, val changedAt: Long)

/** Where a node's parent link leads: [TOP] (no parent), [MISSING] (an ID no node has), or a node's index. */
private const val TOP = -1
private const val MISSING = -2

/**
 * The moves to the root that break cycles, then those that make no node more than 255 levels deep, in the order the
 * model makes them. [nodes] is sorted by ID and holds the root, without a parent: merge refuses a copy whose root is
 * damaged (`State.rootSound`), so a node moved to the root is at depth 1 and on no cycle. Each move sets the node's
 * parent to [Id.ROOT].
 */
internal fun treeMoves(nodes: List<TreeNode>): List<Pair<ConflictKind, Id>> {
    val t = Tree(nodes)
    val moves = ArrayList<Pair<ConflictKind, Id>>()
    t.fixCycles(moves)
    t.fixDepth(moves)
    return moves
}

private class Tree(val nodes: List<TreeNode>) {
    val up: IntArray

    /** Where a move sends a node. */
    val toRoot: Int

    init {
        val index = HashMap<Id, Int>(nodes.size * 2)
        for ((k, n) in nodes.withIndex()) index[n.id] = k

        fun link(p: Id?): Int = if (p == null) TOP else index[p] ?: MISSING
        up = IntArray(nodes.size) { link(nodes[it].parent) }
        toRoot = link(Id.ROOT)
        if (toRoot < 0 || up[toRoot] != TOP) throw InternalException("the merged root is missing or has a parent")
    }

    val size: Int get() = nodes.size

    /** The later time, then the larger ID (`Merge.later`). */
    private fun later(x: Int, y: Int): Boolean {
        val a = nodes[x]
        val b = nodes[y]
        return a.changedAt > b.changedAt || (a.changedAt == b.changedAt && a.id > b.id)
    }

    /** The node of [ids] changed last (`Merge.changedLast`). */
    private fun changedLast(ids: List<Int>): Int {
        var best = ids[0]
        for (k in 1 until ids.size) if (later(ids[k], best)) best = ids[k]
        return best
    }

    /** Whether each node is on a cycle: one walk per chain, each node visited once. */
    fun onCycles(): BooleanArray {
        val new = 0
        val onWay = 1
        val done = 2
        val state = IntArray(size)
        val on = BooleanArray(size)
        val way = ArrayList<Int>()
        for (start in 0 until size) {
            var x = start
            while (true) {
                if (state[x] != new) {
                    if (state[x] == onWay) {
                        // the way came back to `x`: from it on, a cycle
                        val from = way.indexOf(x)
                        for (i in from until way.size) on[way[i]] = true
                    }
                    break
                }
                state[x] = onWay
                way.add(x)
                val p = up[x]
                if (p < 0) break
                x = p
            }
            for (w in way) state[w] = done
            way.clear()
        }
        return on
    }

    fun fixCycles(moves: MutableList<Pair<ConflictKind, Id>>) {
        val on = onCycles()
        val cyclic = TreeSet<Int>()
        for (k in 0 until size) if (on[k]) cyclic.add(k)
        repeat(size + 1) {
            // the first node in ID order whose ancestors hold it
            if (cyclic.isEmpty()) return
            val found = cyclic.first()
            val cycle = arrayListOf(found)
            var x = up[found]
            while (x >= 0 && x != found) {
                cycle.add(x)
                x = up[x]
            }
            val mover = changedLast(cycle)
            // a node is on one cycle at most: moving one of its nodes breaks this one and no other, and the root is on
            // none
            cyclic.removeAll(cycle.toSet())
            up[mover] = toRoot
            moves.add(ConflictKind.CYCLE to nodes[mover].id)
        }
    }

    /**
     * Moves, of a path deeper than 255 levels, the node changed last that is not in the root to the root, until no
     * path is deeper: the nodes in order, the first one too deep first (Go's `fixDepth`).
     *
     * A move sends a node to depth 1, so moves only make paths shorter: a node that is not too deep stays so, and the
     * nodes are checked once each, in order. For a node too deep, the nodes the moves take are those changed later
     * than every node below them on its path, from the top: one walk up finds them all. This holds as the root, where
     * a move sends a node, is at depth 0.
     */
    fun fixDepth(moves: MutableList<Pair<ConflictKind, Id>>) {
        val n = size
        val max = MAX_DEPTH.toInt()
        // a node and its ancestors, up to the root or a missing one; path[i] is at depth `depth - i`
        val path = ArrayList<Int>()
        // of the nodes not in the root, those changed later than every node below them, as indices into `path`
        val marks = ArrayList<Int>()
        for (start in 0 until n) {
            path.clear()
            path.add(start)
            var x = up[start]
            // no cycle is left; the bound only guards against one
            while (path.size <= n && x >= 0) {
                path.add(x)
                x = up[x]
            }
            var depth = path.size - 1 + if (x == MISSING) 1 else 0
            if (depth <= max) continue
            marks.clear()
            for (i in 0 until depth - 1) {
                if (marks.isEmpty() || later(path[i], path[marks.last()])) marks.add(i)
            }
            // the one changed last goes to the root (depth 1), then the one changed last below it, until the node is
            // no longer too deep
            while (depth > max) {
                val i = marks.removeAt(marks.size - 1)
                val mover = path[i]
                up[mover] = toRoot
                moves.add(ConflictKind.TOO_DEEP to nodes[mover].id)
                depth = i + 1
            }
        }
    }
}
