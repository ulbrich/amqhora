/**
 * Hooks for tests and benchmarks: a fixed clock, ID source, random source and Argon2id cost, and the canonical dump.
 * With them fixed, the same steps give the same bytes in every implementation of the format, which the conformance
 * tests compare. Apps do not need them.
 */
@file:JvmName("Testing")

package org.amqhora.testing

import org.amqhora.Clock
import org.amqhora.CreateOptions
import org.amqhora.DEFAULT_ARGON2_MEMORY_KIB
import org.amqhora.DEFAULT_ARGON2_PASSES
import org.amqhora.IdSource
import org.amqhora.InvalidArgumentException
import org.amqhora.Maintenance
import org.amqhora.OpenOptions
import org.amqhora.RandomSource
import org.amqhora.TestSources

/**
 * These options with a fixed clock, ID source, random source and Argon2id cost of new passwords; `null` keeps the
 * default ([org.amqhora.SystemClock], a [org.amqhora.UuidV7Source] with the container's clock,
 * [org.amqhora.OsRandom]). Creating a container takes the first ID of [idSource] for the container's.
 *
 * The Argon2id cost is memory in KiB, 8 to 1,048,576, and passes, 1 to 16 (rule R10); out of range, creating or
 * opening fails with [InvalidArgumentException]. Lower it only in tests: the cost is stored with each password, so any
 * reader can unlock.
 */
@JvmOverloads
public fun OpenOptions.withSources(
    clock: Clock? = null,
    idSource: IdSource? = null,
    random: RandomSource? = null,
    argon2MemoryKib: Int = DEFAULT_ARGON2_MEMORY_KIB,
    argon2Passes: Int = DEFAULT_ARGON2_PASSES,
): OpenOptions = OpenOptions(fullSync, readOnly, TestSources(clock, idSource, random, argon2MemoryKib, argon2Passes))

/** These options with the [OpenOptions] of [withSources] applied to [CreateOptions.open]. */
@JvmOverloads
public fun CreateOptions.withSources(
    clock: Clock? = null,
    idSource: IdSource? = null,
    random: RandomSource? = null,
    argon2MemoryKib: Int = DEFAULT_ARGON2_MEMORY_KIB,
    argon2Passes: Int = DEFAULT_ARGON2_PASSES,
): CreateOptions = CreateOptions(
    open.withSources(clock, idSource, random, argon2MemoryKib, argon2Passes),
    createdBy,
    documentType,
    chunkSize,
)

/**
 * The container's state as JSON text, in the canonical form of the conformance tests (I4, `conformance/README.md`):
 * IDs as 32 hex digits, times as Unix milliseconds, every table sorted. The tests compare it, also across
 * implementations.
 */
public fun Maintenance.dumpJson(): String = dump().toJson()
