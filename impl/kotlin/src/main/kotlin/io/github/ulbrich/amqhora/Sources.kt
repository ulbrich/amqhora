package io.github.ulbrich.amqhora

import java.security.SecureRandom

/**
 * Where a container gets the current time from, in Unix milliseconds (UTC). Replaceable, so that tests can expect
 * exact results (requirement I3).
 */
public fun interface Clock {
    /** The current time in Unix milliseconds. */
    public fun nowMillis(): Long
}

/** The system clock. */
public object SystemClock : Clock {
    override fun nowMillis(): Long = System.currentTimeMillis()
}

/** Where a container gets new IDs from (requirement I3). */
public fun interface IdSource {
    /** The next new ID. */
    public fun nextId(): Id
}

/** Where a container gets random bytes from: data keys, salts and nonces (requirement I3). */
public fun interface RandomSource {
    /** Fills [buf] with random bytes. */
    public fun fill(buf: ByteArray)
}

/** The operating system's random numbers, through [SecureRandom]. */
public object OsRandom : RandomSource {
    private val random = SecureRandom()

    override fun fill(buf: ByteArray) {
        random.nextBytes(buf)
    }
}

/**
 * Makes UUIDv7 IDs (RFC 9562): 48 bits of Unix milliseconds, then random bits. Its IDs only grow: within one
 * millisecond, or if the clock goes back, the next ID is the last one plus one (RFC 9562, section 6.2), so IDs sort
 * in the order they were made.
 */
public class UuidV7Source(private val clock: Clock = SystemClock) : IdSource {
    private var last: Id = Id.ROOT
    private val random = SecureRandom()

    override fun nextId(): Id {
        val ms = clock.nowMillis()
        val b = ByteArray(16)
        random.nextBytes(b)
        for (i in 0 until 6) b[i] = (ms ushr (8 * (5 - i))).toByte()
        b[6] = (0x70 or (b[6].toInt() and 0x0f)).toByte() // version 7
        b[8] = (0x80 or (b[8].toInt() and 0x3f)).toByte() // variant 10
        synchronized(this) {
            var id = Id.of(b)
            if (id <= last) id = last.nextV7()
            last = id
            return id
        }
    }
}
