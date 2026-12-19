// The runner of conformance/open.json: opening damaged and foreign files
// (rules R8 to R10 and R12).

import assert from "node:assert/strict";
import { mkdtempSync, rmSync, truncateSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { after, describe, it } from "node:test";
import { readFileSync } from "node:fs";
import { AmqhoraError, type Container, Id } from "../../src/index.ts";
import { createForTesting, dumpForTesting, openForTesting } from "../../src/testing.ts";
import {
  conformanceDir,
  missingOps,
  parseJson,
  plain,
  runSteps,
  ScriptedClock,
  ScriptedIds,
  ScriptedRandom,
  type Step,
} from "../harness.ts";

interface Damage {
  sql?: string;
  file?: string;
  truncate?: number;
}

interface OpenCase {
  name: string;
  created_at: number;
  chunk_size: number;
  setup: Step[];
  damage: Damage[];
  expect: string;
  check?: string[];
  after?: Step[];
  final?: unknown;
  dump?: string;
}

/**
 * Does to the closed file what the case's damage says: its SQL statements in
 * order on one plain connection, as another program would (no foreign keys,
 * no defensive mode, which Node turns on by default), then the file's new content or its new length.
 */
function damageFile(path: string, items: Damage[]): void {
  let db: DatabaseSync | null = null;
  try {
    for (const d of items) {
      if (d.sql !== undefined) {
        db ??= new DatabaseSync(path, {
          enableForeignKeyConstraints: false,
          enableDoubleQuotedStringLiterals: true,
          defensive: false,
        });
        db.exec(d.sql);
        continue;
      }
      db?.close();
      db = null;
      if (d.file !== undefined) writeFileSync(path, Buffer.from(d.file, "hex"));
      else if (d.truncate !== undefined) truncateSync(path, d.truncate);
      else throw new Error("a damage item with nothing to do");
    }
  } finally {
    db?.close();
  }
}

function errorCode(run: () => void): string {
  try {
    run();
    return "ok";
  } catch (e) {
    if (e instanceof AmqhoraError) return e.code;
    return `unexpected error: ${e instanceof Error ? e.stack : String(e)}`;
  }
}

function runOpenCase(tc: OpenCase): void {
  const dir = mkdtempSync(join(tmpdir(), "amqhora-open-"));
  const path = join(dir, "case.amqhora");
  const clock = new ScriptedClock(tc.created_at);
  const ids = new ScriptedIds();
  ids.queue.push(Id.parse("ffffffffffffffffffffffffffffffff"));
  const random = new ScriptedRandom();
  const sources = { clock, ids, random, argon2: { memoryKiB: 8, passes: 1 } };
  let c: Container | null = null;
  try {
    c = createForTesting(path, { ...sources, chunkSize: tc.chunk_size });
    runSteps(c, clock, ids, random, tc.setup, 1, "setup step");
    c.close();
    c = null;
    damageFile(path, tc.damage);
    const code = errorCode(() => {
      c = openForTesting(path, sources);
    });
    assert.equal(code, tc.expect, "open");
    if (c === null) return;
    const opened = c as Container;
    const kinds = opened.maintenance
      .check({ content: true })
      .map((p) => p.kind)
      .sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
    assert.deepEqual(kinds, tc.check, "check");
    runSteps(opened, clock, ids, random, tc.after ?? [], tc.setup.length + 1, "step after opening");
    if (tc.dump !== undefined) {
      // text that is not UTF-8 where the dump reads it strictly makes it fail
      assert.equal(
        errorCode(() => dumpForTesting(opened)),
        tc.dump,
        "dump",
      );
      return;
    }
    assert.deepEqual(plain(dumpForTesting(opened)), plain(tc.final), "final state");
  } finally {
    (c as Container | null)?.close();
    rmSync(dir, { recursive: true, force: true });
  }
}

const doc = parseJson(readFileSync(join(conformanceDir, "open.json"), "utf8")) as { format: string; cases: OpenCase[] };
assert.equal(doc.format, "amqhora-conformance/1");
const pending = new Map<string, number>();
let running = 0;
describe("open.json", () => {
  after((t) => {
    const todo = doc.cases.length - running;
    const ops = [...pending].map(([op, n]) => `${op} ${n}`).join(", ");
    t.diagnostic(`open: ${running}/${doc.cases.length} run${todo > 0 ? `, ${todo} pending (${ops})` : ""}`);
  });
  for (const tc of doc.cases) {
    const missing = missingOps([...tc.setup, ...(tc.after ?? [])]);
    if (missing.length > 0) {
      for (const op of missing) pending.set(op, (pending.get(op) ?? 0) + 1);
      it.todo(`${tc.name} (needs ${missing.join(", ")})`);
      continue;
    }
    running++;
    it(tc.name, () => runOpenCase(tc));
  }
});
