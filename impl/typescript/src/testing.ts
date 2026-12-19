/**
 * The testing entry point of Amqhora (`amqhora/testing`), for tests,
 * benchmarks and the runner of the conformance tests; apps use `amqhora`
 * alone. It creates and opens containers with the clock, the ID source, the
 * random source and the Argon2id cost of new passwords fixed: with them
 * fixed, the same steps give the same bytes in every implementation. It also
 * gives a container's state in the canonical form the conformance tests
 * compare.
 *
 * @module
 */

import { type Container, coreOf, defaultSources, wrap } from "./container.ts";
import type { Sources } from "./core.ts";
import { type Dump, dump, rawDump } from "./dump.ts";
import { type CreateOptions, createCore, type OpenOptions, openCore } from "./open.ts";
import type { Clock, IdSource, RandomSource } from "./sources.ts";
import { Uuidv7Source } from "./sources.ts";

export type { Dump, DumpNode, DumpVersion } from "./dump.ts";

/** The sources a test fixes; each is the default of the library if left out. */
export interface TestingOptions {
  clock?: Clock;
  /** By default UUIDv7 IDs from the clock. Creating a container takes its first ID for the container's. */
  ids?: IdSource;
  random?: RandomSource;
  /** The cost of new passwords: memory in KiB (8 to 1,048,576) and passes (1 to 16). */
  argon2?: { memoryKiB: number; passes: number };
}

function sources(o: TestingOptions): Sources {
  const d = defaultSources();
  const clock = o.clock ?? d.clock;
  return {
    clock,
    ids: o.ids ?? new Uuidv7Source(clock),
    random: o.random ?? d.random,
    argon2MemoryKiB: o.argon2?.memoryKiB ?? d.argon2MemoryKiB,
    argon2Passes: o.argon2?.passes ?? d.argon2Passes,
  };
}

/** Container.create with fixed sources. */
export function createForTesting(path: string, options: CreateOptions & TestingOptions = {}): Container {
  return wrap(createCore(path, options, sources(options)));
}

/** Container.open with fixed sources. */
export function openForTesting(path: string, options: OpenOptions & TestingOptions = {}): Container {
  return wrap(openCore(path, options, sources(options)));
}

/** The container's state in canonical form, read in one transaction. */
export function dumpForTesting(c: Container): Dump {
  const core = coreOf(c);
  return core.view(() => dump(core));
}

/** The raw dump that `make conformance-cross` compares (conformance/README.md, "Raw dump"). */
export function rawDumpForTesting(c: Container): Uint8Array {
  const core = coreOf(c);
  return core.view(() => rawDump(core));
}
