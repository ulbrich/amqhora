package io.github.ulbrich.amqhora

import java.util.TreeMap
import java.util.TreeSet
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/**
 * The near-linear walks up version chains against the plain loops they replace, on random links with cycles and
 * missing parents, and pruning a long chain in time.
 */
class ChainsTest {
    private fun id(k: Long): Id = Id.of(0, k)

    /** A small deterministic generator, so that failures repeat. */
    private class Rng(var state: Long) {
        fun next(n: Long): Long {
            state = state * 6364136223846793005L + 1442695040888963407L
            return java.lang.Long.remainderUnsigned(state ushr 33, n)
        }
    }

    // Every walk ends where the loop with fuel ends.
    @Test
    fun skipWalkEndsWhereTheLoopEnds() {
        val rng = Rng(3)
        for (round in 0 until 400) {
            val n = 1 + rng.next(if (round % 10 == 0) 300 else 30)
            val parents = HashMap<Id, Id?>()
            for (k in 0 until n) {
                parents[id(k)] =
                    when (rng.next(6)) {
                        0L -> null
                        1L -> id(rng.next(n + 3))
                        else -> if (k > 0) id(k - 1) else id(rng.next(n))
                    }
            }
            val skipped = (0 until n).filter { rng.next(4) != 0L }.map(::id).toHashSet()
            val fuel = skipped.size + rng.next(5).toInt()
            val walk = SkipWalk({ parents[it] }, { it in skipped }, fuel)
            for (k in (0 until n + 3).reversed()) {
                var p: Id? = id(k)
                var f = fuel
                while (p != null && p in skipped && f > 0) {
                    p = parents[p]
                    f--
                }
                assertEquals(p, walk.end(id(k)), "round $round, start $k")
            }
            assertEquals(null, walk.end(null))
        }
    }

    // Many starts below one chain: what they keep together equals what walking each fully keeps.
    @Test
    fun budgetsKeepWhatFullWalksKeep() {
        val rng = Rng(5)
        repeat(300) {
            val n = 1 + rng.next(60)
            val up = HashMap<Id, Id?>()
            for (k in 0 until n) {
                up[id(k)] = if (rng.next(5) == 0L) {
                    id(rng.next(n))
                } else if (k > 0) {
                    id(k - 1)
                } else {
                    null
                }
            }
            val budgets = Budgets()
            val fast = TreeSet<Id>()
            val slow = TreeSet<Id>()
            repeat(rng.next(20).toInt()) {
                val start = id(rng.next(n))
                val steps = rng.next(n + 2)
                budgets.walk(start, steps, { up[it] }) { fast.add(it) }
                var x: Id? = start
                for (s in 0 until steps) {
                    val i = x ?: break
                    slow.add(i)
                    x = up[i]
                }
            }
            assertEquals(slow, fast)
        }
    }

    /** Pruning as it read before the speed-up: the reference. */
    private fun keptReference(links: Map<Id, Link>, keep: Long, head: Id?): TreeSet<Id> {
        fun liveAbove(start: Id?): Id? {
            var p = start
            var fuel = links.size
            while (p != null) {
                if (fuel == 0) return null
                fuel--
                val l = links[p] ?: return null
                if (!l.deleted) return p
                p = l.parent
            }
            return null
        }
        val notTip = HashSet<Id>()
        for (l in links.values) if (!l.deleted) liveAbove(l.parent)?.let { notTip.add(it) }
        val kept = TreeSet<Id>()
        for ((id, l) in links) {
            if (l.deleted || (id in notTip && head != id)) continue
            kept.add(id)
            var p = l.parent
            var steps = minOf(maxOf(keep, 0L), links.size.toLong())
            while (steps-- > 0) {
                val above = liveAbove(p) ?: break
                kept.add(above)
                p = links.getValue(above).parent
            }
        }
        return kept
    }

    private fun parentsReference(links: Map<Id, Link>, removed: Set<Id>): List<Pair<Id, Id?>> {
        val out = ArrayList<Pair<Id, Id?>>()
        for ((id, l) in links) {
            val first = l.parent
            if (first == null || id in removed || first !in removed) continue
            var p: Id? = first
            var fuel = links.size
            while (p != null && p in removed && fuel > 0) {
                p = links[p]?.parent
                fuel--
            }
            out.add(id to p)
        }
        return out
    }

    // Random version graphs (chains, branches, trash, cycles, missing parents): pruning keeps what it kept before,
    // and parents move up the same way.
    @Test
    fun pruningAsBefore() {
        val rng = Rng(29)
        var gone = 0
        for (round in 0 until 1000) {
            val n = 1 + rng.next(if (round % 10 == 0) 300 else 40)
            val links = TreeMap<Id, Link>()
            for (k in 0 until n) {
                val parent =
                    when (rng.next(12)) {
                        0L -> null
                        1L -> id(rng.next(n + 2))
                        2L -> if (k > 0) id(rng.next(k)) else null
                        else -> if (k > 0) id(k - 1) else null
                    }
                links[id(k)] = Link(parent, rng.next(3) == 0L)
            }
            val keep = rng.next(6) - 1
            val head = if (rng.next(4) == 0L) null else id(rng.next(n))
            val kept = keptVersions(links, keep, head)
            assertEquals(keptReference(links, keep, head), kept, "round $round")
            val removed = links.filter { (id, l) -> !l.deleted && id !in kept }.keys
            gone += removed.size
            assertEquals(parentsReference(links, removed), newParents(links, removed), "round $round")
        }
        assertTrue(gone > 1000, "only $gone versions pruned")
    }

    // A file with 20,000 versions in one chain, keeping every one, then keeping 3: pruning walks each version a
    // bounded number of times.
    @Test
    fun pruningALongChainIsFast() {
        val n = 20_000L
        val links = TreeMap<Id, Link>()
        for (k in 0 until n) links[id(k)] = Link(if (k > 0) id(k - 1) else null, k % 7 == 3L)
        val start = System.nanoTime()
        val kept = keptVersions(links, Long.MAX_VALUE, id(n - 1))
        val took = (System.nanoTime() - start) / 1_000_000
        assertEquals(links.count { !it.value.deleted }, kept.size)
        assertTrue(took < 10_000, "took $took ms")
        assertEquals(4, keptVersions(links, 3, id(n - 1)).size)
    }
}
