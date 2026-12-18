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
                c.write(
                    f,
                    ByteArrayInputStream("x".toByteArray()),
                    VersionOptions(mediaType = "text/plain") { _ ->
                        start.await()
                        // the others now wait for the lock
                        Thread.sleep(holdMs)
                    },
                )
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
                            c.write(
                                f,
                                ByteArrayInputStream("x".toByteArray()),
                                VersionOptions(mediaType = "text/plain") { _ ->
                                    start.await()
                                    Thread.sleep(50)
                                    throw IllegalStateException("in the transaction")
                                },
                            )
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
            c.write(f, "after".toByteArray(), VersionOptions(mediaType = "text/plain"))
        }
    }

    /**
     * A statement that makes SQLite roll back the whole transaction of a group (here `INSERT OR ROLLBACK`; also
     * SQLITE_FULL, IOERR, NOMEM, BUSY or an interrupt) fails every write of the group, and the next write starts a
     * new group: it neither runs outside a transaction nor reports an error though committed.
     */
    @Test
    fun aRolledBackGroupFailsItsWritesAndTheNextStartsAnew() {
        val (c, path) = testContainer(tempPath("r.amqhora"), chunkSize = 4)
        c.use {
            c.openAppConnection().use { app ->
                app.createStatement().use {
                    it.execute("CREATE TABLE x_t(v TEXT UNIQUE)")
                    it.execute("INSERT INTO x_t VALUES ('dup')")
                }
            }
            val slowFile = c.createFile(Id.ROOT, "slow")
            val breakingFile = c.createFile(Id.ROOT, "breaking")
            // writes leave their group open while one is coming; patience as long as it gets
            val coming = Coming(c.groups)
            c.groups.commitNanos.set(Long.MAX_VALUE / 2)
            val start = CyclicBarrier(3)
            var slow: Result<Id>? = null
            var joining: Result<Id>? = null
            var breaking: Result<Id>? = null
            var swallowed: Throwable? = null
            val threads =
                listOf(
                    thread {
                        slow =
                            runCatching {
                                c.write(
                                    slowFile,
                                    ByteArrayInputStream("x".toByteArray()),
                                    VersionOptions(mediaType = "text/plain") { _ ->
                                        start.await()
                                        // the others now wait for the lock
                                        Thread.sleep(100)
                                    },
                                )
                            }
                    },
                    thread {
                        start.await()
                        joining = runCatching { c.createFolder(Id.ROOT, "joining") }
                    },
                    thread {
                        start.await()
                        Thread.sleep(30)
                        breaking =
                            runCatching {
                                c.write(
                                    breakingFile,
                                    ByteArrayInputStream("y".toByteArray()),
                                    VersionOptions(mediaType = "text/plain") { tx ->
                                        runCatching { tx.execute("INSERT OR ROLLBACK INTO x_t VALUES ('dup')") }
                                        // the transaction is gone: what the callback runs next must not commit alone
                                        swallowed =
                                            runCatching {
                                                tx.execute("INSERT INTO x_t VALUES ('alone')")
                                            }.exceptionOrNull()
                                    },
                                )
                            }
                    },
                )
            threads[2].join()
            // a write after the broken group, while the group would still be left open for one coming
            val after = runCatching { c.createFolder(Id.ROOT, "after") }
            coming.close()
            threads.forEach { it.join() }
            assertTrue(breaking!!.isFailure, "$breaking")
            assertTrue(swallowed is InvalidArgumentException, "$swallowed")
            assertTrue(slow!!.isFailure, "the slow write was in the rolled back group: $slow")
            assertTrue(after.isSuccess, "$after")
            Container.open(path).use { other ->
                assertEquals(null, other.node(slowFile).head)
                assertEquals(null, other.node(breakingFile).head)
                val names = other.children(Id.ROOT).mapNotNull { it.name }.toSet()
                assertTrue("after" in names, "$names")
                assertEquals(joining!!.isSuccess, "joining" in names, "$joining, $names")
                other.locked { s ->
                    assertEquals(1, s.long("SELECT count(*) FROM x_t"), "only the row that was there")
                }
            }
        }
    }

    /** Runs [body] on a new thread and returns at once, once the thread has had 30 ms to start: it waits for the lock. */
    private fun queued(body: () -> Unit): Thread = thread { body() }.also { Thread.sleep(30) }

    /**
     * A write that fails inside a group saw the writes of the others, which are not committed yet: its error holds
     * only if they commit. Here the group's commit fails (a deferred foreign key), so a second write that found the
     * name taken by the first fails with the commit's error, not NAME_TAKEN; a streamed one checks again, outside the
     * group, and goes on.
     */
    @Test
    fun aFailedCheckHoldsOnlyIfTheGroupCommits() {
        for (streamed in listOf(false, true)) {
            val (c, _) = testContainer(tempPath("n.amqhora"), chunkSize = 4)
            c.use {
                c.openAppConnection().use { app ->
                    app.createStatement().use {
                        it.execute("CREATE TABLE x_p (id INTEGER PRIMARY KEY)")
                        it.execute("CREATE TABLE x_c (p INTEGER REFERENCES x_p(id) DEFERRABLE INITIALLY DEFERRED)")
                    }
                }
                var second: Result<Id>? = null
                var waiting: Thread? = null
                val first =
                    runCatching {
                        c.createFile(
                            Id.ROOT,
                            "foo",
                            FileOptions(
                                content = Content.of(ByteArrayInputStream("x".toByteArray())),
                                version = VersionOptions(mediaType = "text/plain") { tx ->
                                    tx.execute("INSERT INTO x_c VALUES (1)")
                                    waiting =
                                        queued {
                                            second =
                                                runCatching {
                                                    if (streamed) {
                                                        c.createFile(
                                                            Id.ROOT,
                                                            "foo",
                                                            FileOptions(
                                                                content = Content.of(
                                                                    ByteArrayInputStream("y".toByteArray()),
                                                                ),
                                                                version = VersionOptions(mediaType = "text/plain"),
                                                            ),
                                                        )
                                                    } else {
                                                        c.createFolder(Id.ROOT, "foo")
                                                    }
                                                }
                                        }
                                },
                            ),
                        )
                    }
                waiting!!.join()
                assertTrue(first.isFailure, "streamed=$streamed: the group committed")
                val secondCode = (second!!.exceptionOrNull() as? FormatException)?.formatCode
                assertTrue(secondCode != Code.NAME_TAKEN, "streamed=$streamed: NAME_TAKEN for a name never committed")
                val foo = runCatching { c.nodeAt("foo") }
                if (streamed) {
                    // checked again once the group failed, so it went on
                    assertEquals(second!!.getOrThrow(), foo.getOrThrow().id)
                } else {
                    assertTrue(second!!.isFailure, "$second")
                    assertEquals(Code.NOT_FOUND, (foo.exceptionOrNull() as? FormatException)?.formatCode, "$foo")
                }
            }
        }
    }

    /**
     * Waiting for the group's commit cannot be interrupted: an interrupted thread's write returns once the group is
     * committed, as any other, and the thread is still interrupted afterwards.
     */
    @Test
    fun anInterruptDoesNotEndTheWaitForTheCommit() {
        val (c, path) = testContainer(tempPath("i.amqhora"), chunkSize = 4)
        c.use {
            // another write is coming, so a write leaves its group open and waits for its commit
            val coming = Coming(c.groups)
            var made: Result<Id>? = null
            var stillInterrupted = false
            val writer =
                thread {
                    Thread.currentThread().interrupt()
                    made = runCatching { c.createFolder(Id.ROOT, "interrupted") }
                    stillInterrupted = Thread.interrupted()
                }
            writer.join()
            coming.close()
            assertTrue(made!!.isSuccess, "$made")
            assertTrue(stillInterrupted, "the interrupt was lost")
            Container.open(path).use { other -> assertEquals("interrupted", other.node(made!!.getOrThrow()).name) }
        }
    }
}
