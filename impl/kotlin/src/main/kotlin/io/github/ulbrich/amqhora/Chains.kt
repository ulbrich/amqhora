package io.github.ulbrich.amqhora

// Walks up chains of parent links (versions above versions) for many starting points at once, in near-linear time
// in all. Untrusted files may hold cycles; every walk here ends where a walk with a fuel bound would end, so results
// do not depend on the shortcut.

/**
 * Where a walk ends that goes up while the node is one to skip, for at most [fuel] steps: the result of
 *
 * ```
 * while (p != null && skip(p) && fuel > 0) { p = parent(p); fuel-- }
 * ```
 *
 * for every start, with each node visited once over all starts. [fuel] must be at least the number of nodes [skip]
 * holds for, so only a cycle of skipped nodes runs out of it.
 */
internal class SkipWalk(private val parent: (Id) -> Id?, private val skip: (Id) -> Boolean, private val fuel: Int) {
    /** What is known about a node the walk skips. */
    private sealed class Seen {
        /** The walk from here leaves the skipped nodes at [end] (`null`: at the top of the chain). */
        class Exit(val end: Id?) : Seen()

        /** The walk from here reaches [cycle] at its node [index] after [dist] steps and never leaves it. */
        class Cycle(val cycle: List<Id>, val index: Int, val dist: Int) : Seen()
    }

    private val seen = HashMap<Id, Seen>()

    /** Where the walk from [start] ends. */
    fun end(start: Id?): Id? {
        if (start == null || !skip(start) || fuel <= 0) return start
        if (start !in seen) explore(start)
        return when (val s = seen.getValue(start)) {
            is Seen.Exit -> s.end
            // `fuel` steps from `start`: `dist` of them reach the cycle
            is Seen.Cycle -> s.cycle[((s.index.toLong() + fuel - minOf(s.dist, fuel)) % s.cycle.size).toInt()]
        }
    }

    private fun explore(start: Id) {
        val path = ArrayList<Id>()
        val onPath = HashMap<Id, Int>()
        var x: Id? = start
        // how the walk ended: it left the skipped nodes (at `left`), met a node an earlier walk saw, or came back to
        // the node at index `loop` of its own path
        var left: Id? = null
        var known: Id? = null
        var loop = -1
        while (true) {
            val id = x
            if (id == null || !skip(id)) {
                left = id
                break
            }
            if (id in seen) {
                known = id
                break
            }
            val i = onPath[id]
            if (i != null) {
                loop = i
                break
            }
            onPath[id] = path.size
            path.add(id)
            x = parent(id)
        }
        val n = path.size
        when {
            known != null ->
                when (val k = seen.getValue(known)) {
                    is Seen.Exit -> for (id in path) seen[id] = k
                    is Seen.Cycle -> for ((i, id) in path.withIndex()) {
                        seen[id] =
                            Seen.Cycle(k.cycle, k.index, k.dist + (n - i))
                    }
                }
            loop >= 0 -> {
                val cycle = path.subList(loop, n).toList()
                for ((i, id) in path.withIndex()) {
                    seen[id] = if (i >= loop) Seen.Cycle(cycle, i - loop, 0) else Seen.Cycle(cycle, 0, loop - i)
                }
            }
            else -> {
                val exit = Seen.Exit(left)
                for (id in path) seen[id] = exit
            }
        }
    }
}

/**
 * Marks up to a number of nodes above a start, following `up`, for many starts: a walk stops where an earlier one
 * passed with at least as many steps left, so each node is passed only when that count grows.
 */
internal class Budgets {
    private val best = HashMap<Id, Long>()

    /** Passes to [keep] the first [steps] nodes of the walk [first], `up(first)`, … (fewer if it ends). */
    inline fun walk(first: Id?, steps: Long, up: (Id) -> Id?, keep: (Id) -> Unit) {
        var x = first
        var left = steps
        while (x != null && left > 0) {
            if (!improve(x, left)) return
            keep(x)
            left--
            x = up(x)
        }
    }

    /** Records that a walk passes [id] with [steps] left; `false` if an earlier one passed with at least as many. */
    fun improve(id: Id, steps: Long): Boolean {
        if ((best[id] ?: 0L) >= steps) return false
        best[id] = steps
        return true
    }
}
