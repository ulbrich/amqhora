import { randomFillSync } from "node:crypto";
import { Id, uuidv7 } from "./id.ts";

/**
 * Where a container gets the current time from, in Unix milliseconds (UTC).
 * Replaceable through `amqhora/testing`, so that tests can expect exact
 * results (SPECIFICATION 8.3, I3).
 */
export interface Clock {
  now(): number;
}

/** Where a container gets new IDs from; replaceable through `amqhora/testing`. */
export interface IdSource {
  nextId(): Id;
}

/**
 * Where a container gets random bytes from: data keys, salts and nonces.
 * Which bytes an operation draws, and in which order, is part of the format
 * (conformance/README.md, "Random bytes"). Replaceable through `amqhora/testing`.
 */
export interface RandomSource {
  /** `n` random bytes. */
  randomBytes(n: number): Uint8Array;
}

/** The system clock. */
export const systemClock: Clock = { now: () => Date.now() };

/** The operating system's secure random numbers. */
export const secureRandom: RandomSource = {
  randomBytes(n: number): Uint8Array {
    const out = new Uint8Array(n);
    randomFillSync(out);
    return out;
  },
};

/**
 * UUIDv7 IDs (RFC 9562) from a clock. Its IDs only grow: within one
 * millisecond, or if the clock goes back, the next ID is the last one plus
 * one (RFC 9562, 6.2), so IDs sort in the order they were made.
 */
export class Uuidv7Source implements IdSource {
  readonly #clock: Clock;
  #last: Id = Id.root;

  constructor(clock: Clock = systemClock) {
    this.#clock = clock;
  }

  nextId(): Id {
    let id = uuidv7(this.#clock.now());
    if (id.compare(this.#last) <= 0) id = this.#last.next();
    this.#last = id;
    return id;
  }
}
