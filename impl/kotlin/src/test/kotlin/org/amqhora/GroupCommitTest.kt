package org.amqhora

import java.io.ByteArrayInputStream
import java.util.concurrent.CyclicBarrier
import kotlin.concurrent.thread
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/** Group commit: writes of threads at the same time share a commit. */
class GroupCommitTest {
    /**
     * Makes a file whose first write holds the lock for [holdMs], inside its transaction, while [others] threads each
     * make a folder named [name]; returns what they returned or threw.
     */
    private fun crowd(c: Container, others: Int, holdMs: Long, name: (Int) -> String): List<Result<Id>> {
        val f = c.createFile(Id.ROOT, "slow")
        val start = CyclicBarrier(others + 1)
        val results = arrayOfNulls<Result<Id>>(others)
        val slow =
            thread {
                c.writeFromWith(f, ByteArrayInputStream("x".toByteArray()), "text/plain") { _, _ ->
                    start.await()
                    // the others now wait for the lock
                    Thread.sleep(holdMs)
                }
            }
        val threads =
            (0 until others).map { n ->
                thread {
                    start.await()
                    results[n] = runCatching { c.createFolder(Id.ROOT, name(n)) }
                }
            }
        slow.join()
        threads.forEach { it.join() }
        return results.map { it!! }
    }

    @Test
    fun writesAtTheSameTimeShareCommits() {
        val (c, path) = testContainer(tempPath("g.amqhora"), chunkSize = 4)
        c.use {
            val before = c.groupCommits()
            val ids = crowd(c, 8, 100) { "f$it" }.map { it.getOrThrow() }
            val (writes, commits) = c.groupCommits()
            assertEquals(10, writes - before.first, "a file, its version and 8 folders")
            assertTrue(commits - before.second < 5, "${commits - before.second} commits for 10 writes")
            // all of it is there, also for another connection
            Container.open(path).use { other ->
                for ((n, id) in ids.withIndex()) assertEquals("f$n", other.node(id).name)
            }
            // one write alone commits at once
            val alone = c.groupCommits()
            c.createFolder(Id.ROOT, "alone")
            assertEquals(alone.first + 1 to alone.second + 1, c.groupCommits())
        }
    }

    @Test
    fun aFailedWriteLeavesTheOthersOfItsGroup() {
        Container.createInMemory(CreateOptions(chunkSize = 4)).use { c ->
            // two of them want the same name: one of the two fails
            val made = crowd(c, 6, 50) { if (it < 2) "same" else "f$it" }
            val failed = made.mapNotNull { it.exceptionOrNull() }
            assertEquals(1, failed.size, "$made")
            assertEquals(Code.NAME_TAKEN, (failed[0] as FormatException).formatCode)
            val names = c.children(Id.ROOT).mapNotNull { it.name }.filter { it != "slow" }
            assertEquals(5, names.size, "$names")
            for (r in made) r.getOrNull()?.let { c.node(it) }
        }
    }

    @Test
    fun anExceptionInAWriteLeavesTheOthersOfItsGroup() {
        val (c, _) = testContainer(tempPath("p.amqhora"), chunkSize = 4)
        c.use {
            val f = c.createFile(Id.ROOT, "a")
            val start = CyclicBarrier(5)
            var thrown: Throwable? = null
            val throwing =
                thread {
                    thrown =
                        runCatching {
                            c.writeFromWith(f, ByteArrayInputStream("x".toByteArray()), "text/plain") { _, _ ->
                                start.await()
                                Thread.sleep(50)
                                throw IllegalStateException("in the transaction")
                            }
                        }.exceptionOrNull()
                }
            val results = arrayOfNulls<Result<Id>>(4)
            val others =
                (0 until 4).map { n ->
                    thread {
                        start.await()
                        results[n] = runCatching { c.createFolder(Id.ROOT, "f$n") }
                    }
                }
            throwing.join()
            others.forEach { it.join() }
            assertEquals("in the transaction", thrown?.message)
            for (r in results) c.node(r!!.getOrThrow())
            assertEquals(null, c.node(f).head, "the throwing write left nothing")
            // and the container works on
            c.write(f, "after".toByteArray(), "text/plain")
        }
    }
}
