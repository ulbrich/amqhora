// Shared helpers of the unit tests.

import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after } from "node:test";
import { AmqhoraError, type Container, type ErrorCode } from "../src/index.ts";
import { coreOf } from "../src/container.ts";
import type { Db } from "../src/db.ts";

/** A new temporary directory, removed after the test file. */
export function tempDir(): string {
  const dir = mkdtempSync(join(tmpdir(), "amqhora-test-"));
  after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

/** The code of the AmqhoraError that run throws; anything else fails the test. */
export function codeOf(run: () => unknown): ErrorCode | "ok" {
  try {
    run();
    return "ok";
  } catch (e) {
    if (e instanceof AmqhoraError) return e.code;
    throw e;
  }
}

/** The container's own connection, for tests that look at or damage the file. */
export function dbOf(c: Container): Db {
  return coreOf(c).db;
}

export function bytes(s: string): Uint8Array {
  return new Uint8Array(Buffer.from(s, "utf8"));
}

export function text(b: Uint8Array | null): string | null {
  return b === null ? null : Buffer.from(b).toString("utf8");
}
