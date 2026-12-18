package org.amqhora

import java.sql.SQLException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

// Group commit: the writes of several threads on one container share one commit, and so one sync of the disk.
//
// A commit costs a sync: microseconds where the drive's cache absorbs it, milliseconds where it does not
// (OpenOptions.fullSync, or a disk without a cache). Writes on one container run one at a time behind its lock, so
// without grouping, threads that write at the same time wait for one sync each.
//
// A write that finishes while other writes are coming (waiting for the lock, or still reading their content) leaves
// its transaction open for them. Each write runs in a savepoint of it, so a write that fails rolls back only itself.
// The last write of a group commits, or any other call that takes the lock, or a write of the group that has waited
// as long as a commit takes; the writes of the group return only then: a write that returns is committed. If the
// commit fails, every write of the group fails; so do they once SQLite rolls back the group's transaction by itself
// (SQLITE_FULL, IOERR, NOMEM, BUSY, an interrupt, `OR ROLLBACK`), which its rollback hook tells (Session.rollbacks):
// the group ends at once, and the next write begins a new one instead of running outside a transaction. A write that
// fails while others are in its group commits them first: its checks saw their changes, so its error holds only if
// they commit, and it fails with the commit's error if they do not. Waiting for the group's commit cannot be
// interrupted: a write that returned early would not know whether it committed; an interrupt is kept for afterwards.
// A read through the library's own connection sees only committed state, since it commits an open group first.
// Container.grouped, Container.settle and Container.waitFor run it.

/** The most writes one commit takes. */
internal const val MAX_GROUP: Int = 64

/** How many failed commits are remembered for the writes waiting on them. */
private const val FAILURES_KEPT = 64

/** The shortest a write waits for others to join its group before it commits the group itself. */
private const val MIN_WAIT_NANOS = 50_000L

/** The longest a write waits for others to join its group before it commits the group itself, whatever commits cost. */
private const val MAX_WAIT_NANOS = 10_000_000L

/** The open group of a container, inside its lock. */
internal class OpenGroup(val number: Long) {
    /** The writes in it that succeeded. */
    var members: Int = 0
}

/** Whether a group is committed: [failure] is its commit's error, if any. */
internal class Settled(val failure: Throwable?)

/**
 * A write that reads its content before it writes: other writes leave their group open for it. Closing it, or
 * passing it to [Container.grouped], ends that; closing twice does nothing.
 */
internal class Coming(private val groups: Groups) : AutoCloseable {
    private val open = AtomicBoolean(true)

    init {
        groups.coming.incrementAndGet()
    }

    override fun close() {
        if (open.compareAndSet(true, false)) groups.coming.decrementAndGet()
    }
}

/**
 * The group commit state of a container, outside its lock. The times measure only how long commits take, to bound how
 * long a write waits; nothing stored depends on them, so they come from the system's monotonic clock, not the
 * container's [Clock].
 */
internal class Groups {
    /** Threads about to take the lock to write. */
    val waiting = AtomicInteger()

    /** Writes reading their content, which take the lock to write next. */
    val coming = AtomicInteger()

    /** How long a commit takes, in nanoseconds: a moving average. */
    val commitNanos = AtomicLong()

    /** The number of the last group begun. */
    val begun = AtomicLong()

    /** Writes and commits so far, for the tests. */
    val writes = AtomicLong()
    val commits = AtomicLong()

    private val settledLock = ReentrantLock()
    private val done = settledLock.newCondition()

    /** Every group up to this one is settled. */
    private var through = 0L

    /** The recent groups whose commit failed, with the error. */
    private val failed = ArrayDeque<Pair<Long, Throwable>>()

    /** Whether writes other than the caller's are waiting for the lock or reading their content. */
    fun others(): Boolean = waiting.get() + coming.get() > 0

    /** Counts a commit that took [nanos] into the moving average. */
    fun took(nanos: Long) {
        val average = commitNanos.get()
        commitNanos.set(if (average == 0L) nanos else average - average / 8 + nanos / 8)
    }

    /** Group [number] is settled: committed, or failed with [failure]. */
    fun publish(number: Long, failure: Throwable?) {
        settledLock.withLock {
            through = maxOf(through, number)
            if (failure != null) {
                failed.addLast(number to failure)
                if (failed.size > FAILURES_KEPT) failed.removeFirst()
            }
            done.signalAll()
        }
    }

    /**
     * How long a write waits for its group's commit before it commits the group itself: as long as a commit takes,
     * so that waiting costs at most what one more commit would.
     */
    fun patienceNanos(): Long = commitNanos.get().coerceIn(MIN_WAIT_NANOS, MAX_WAIT_NANOS)

    /**
     * Waits up to [limitNanos] for group [number] to be settled: `null` if it is not yet. An interrupt does not end
     * the wait, as a write that returned early would leave its group's commit undecided: it calls [interrupted], and
     * the thread's flag stays cleared until the caller sets it again once it is done waiting.
     */
    fun await(number: Long, limitNanos: Long, interrupted: () -> Unit): Settled? = settledLock.withLock {
        val deadline = System.nanoTime() + limitNanos
        while (through < number) {
            val left = deadline - System.nanoTime()
            if (left <= 0) return null
            try {
                done.awaitNanos(left)
            } catch (_: InterruptedException) {
                interrupted()
            }
        }
        Settled(failed.firstOrNull { it.first == number }?.second)
    }
}

/** The error a write of a group gets when the group's commit failed with [failure]: a new one for each write. */
internal fun groupFailure(failure: Throwable): AmqhoraException = when (failure) {
    is SQLException -> DatabaseException(failure)
    else -> InternalException("the commit of a group of writes failed", failure)
}
