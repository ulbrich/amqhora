package io.github.ulbrich.amqhora

import java.util.TreeSet

// Step 4 of a merge, the part that moves nodes: cycles and nodes too deep go to the root (`fixCycles` and `fixDepth`
// in `spec/Amqhora/Merge.lean`).
//
// The model finds, on every pass, the first node in ID order on a cycle (or too deep) by walking the ancestors of
// every node. That costs time with the cube of a long chain's length. This computes the same moves, in the same
// order, from a dense copy of the tree: which nodes are on a cycle is computed once, and the moves that make each node
// shallow enough are found with a path maximum in logarithmic time ([DepthIndex]).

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
     * nodes are checked once each, in order. A move keeps the moved node's subtree, so a node's path is its path in
     * the tree before the first move, up to the nearest node above it (or itself) that moved: see [DepthIndex].
     */
    fun fixDepth(moves: MutableList<Pair<ConflictKind, Id>>) {
        val n = size
        val parent = IntArray(n) { if (up[it] >= 0) up[it] else -1 }
        val base = IntArray(n) { if (up[it] == MISSING) 1 else 0 }
        // the order of change: by time, then by ID, which is the index
        val order = (0 until n).sortedWith(compareBy<Int> { nodes[it].changedAt }.thenBy { it })
        val rank = IntArray(n)
        for ((r, k) in order.withIndex()) rank[k] = r
        for (mover in DepthIndex.moves(parent, base, rank)) {
            up[mover] = toRoot
            moves.add(ConflictKind.TOO_DEEP to nodes[mover].id)
        }
    }
}

/**
 * The tree before the depth fix moves anything, for the depth fix in logarithmic time per move. The node to move for
 * a node too deep is the one changed last on its path below the nearest moved node, a path maximum, which binary
 * lifting finds; the nearest moved node is the deepest one whose subtree, a range of the nodes in depth-first order,
 * holds the node, which a segment tree over that order finds.
 */
private class DepthIndex(
    val depth: IntArray,
    val enter: IntArray,
    val leave: IntArray,
    /** Position in the order of change, then of ID. */
    val rank: IntArray,
) {
    /** `up[k][i]`: the node 2^k above `i`, or -1; `best[k][i]`: the one changed last of `i` and the 2^k - 1 above it. */
    val up = ArrayList<IntArray>()
    val best = ArrayList<IntArray>()

    /** Per segment of positions, the deepest moved node whose subtree holds them all, or -1. */
    var moved = IntArray(0)
    var size = 1

    /** Of two nodes, the one changed last. */
    fun later(x: Int, y: Int): Int = if (rank[y] > rank[x]) y else x

    /** The node changed last of [x] and the [count] - 1 nodes above it. */
    fun pathBest(x: Int, count: Int): Int {
        var at = x
        var left = count
        var result = x
        var k = 0
        while (left > 0) {
            if (left and 1 == 1) {
                result = later(result, best[k][at])
                at = up[k][at]
            }
            left = left shr 1
            k++
        }
        return result
    }

    fun markMoved(y: Int) {
        var l = enter[y] + size
        var r = leave[y] + size
        while (l < r) {
            if (l and 1 == 1) deeper(l++, y)
            if (r and 1 == 1) deeper(--r, y)
            l = l shr 1
            r = r shr 1
        }
    }

    private fun deeper(slot: Int, y: Int) {
        val c = moved[slot]
        if (c < 0 || depth[y] > depth[c]) moved[slot] = y
    }

    /** The deepest moved node of [x] and those above it, or -1. */
    fun nearestMoved(x: Int): Int {
        var result = -1
        var slot = enter[x] + size
        while (slot > 0) {
            val c = moved[slot]
            if (c >= 0 && (result < 0 || depth[c] > depth[result])) result = c
            slot = slot shr 1
        }
        return result
    }

    companion object {
        /**
         * The moves of the depth fix in order, for an acyclic tree: each node's parent (or -1), its depth if it has
         * none (1 below a missing parent), and its [rank] in the order of change.
         */
        fun moves(parent: IntArray, base: IntArray, rank: IntArray): List<Int> {
            val n = parent.size
            val max = MAX_DEPTH.toInt()
            // depth-first order, from every node without a parent
            val depth = base.copyOf()
            val enter = IntArray(n)
            val leave = IntArray(n)
            val first = IntArray(n) { -1 }
            val next = IntArray(n) { -1 }
            for (i in n - 1 downTo 0) {
                val p = parent[i]
                if (p >= 0) {
                    next[i] = first[p]
                    first[p] = i
                }
            }
            var deepest = 0
            var pos = 0
            val stack = IntArray(n)
            for (r in 0 until n) {
                if (parent[r] >= 0) continue
                deepest = maxOf(deepest, depth[r])
                enter[r] = pos++
                var top = 0
                stack[top++] = r
                while (top > 0) {
                    val x = stack[top - 1]
                    val c = first[x]
                    if (c < 0) {
                        leave[x] = pos
                        top--
                        continue
                    }
                    first[x] = next[c]
                    depth[c] = depth[x] + 1
                    deepest = maxOf(deepest, depth[c])
                    enter[c] = pos++
                    stack[top++] = c
                }
            }
            if (deepest <= max) return emptyList()
            val t = DepthIndex(depth, enter, leave, rank)
            t.up.add(parent)
            t.best.add(IntArray(n) { it })
            var k = 1
            while (1L shl k <= deepest) {
                val pu = t.up[k - 1]
                val pb = t.best[k - 1]
                val u = IntArray(n) { -1 }
                val b = pb.copyOf()
                for (i in 0 until n) {
                    val mid = pu[i]
                    if (mid >= 0) {
                        u[i] = pu[mid]
                        b[i] = t.later(pb[i], pb[mid])
                    }
                }
                t.up.add(u)
                t.best.add(b)
                k++
            }
            while (t.size < n) t.size *= 2
            t.moved = IntArray(2 * t.size) { -1 }
            val moves = ArrayList<Int>()
            for (x in 0 until n) {
                val d = depth[x]
                // the path of x: x and the nodes above it at depth `top` or deeper
                val c = t.nearestMoved(x)
                var now = if (c >= 0) d - depth[c] + 1 else d
                var top = if (c >= 0) depth[c] + 1 else 2
                while (now > max) {
                    val y = t.pathBest(x, d + 1 - top)
                    moves.add(y)
                    t.markMoved(y)
                    now = d - depth[y] + 1
                    top = depth[y] + 1
                }
            }
            return moves
        }
    }
}
