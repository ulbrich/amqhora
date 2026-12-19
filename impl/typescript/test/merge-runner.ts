// Runs conformance/merge.json (conformance/README.md, "merge.json"): copies
// of one container, steps on each, merges between them, both directions.

import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, describe, it } from "node:test";
import { type Conflict, type Container, Id, memory } from "../src/index.ts";
import { coreOf } from "../src/container.ts";
import { createForTesting, dumpForTesting, openForTesting, rawDumpForTesting } from "../src/testing.ts";
import {
  codeOf,
  conformanceDir,
  parseJson,
  plain,
  runSteps,
  ScriptedClock,
  ScriptedIds,
  ScriptedRandom,
  type Step,
} from "./harness.ts";

interface MergeStep extends Step {
  copy: "a" | "b" | "c";
  from?: "a" | "b" | "c";
  conflicts?: unknown;
  merged?: unknown;
}

export interface MergeCase {
  name: string;
  created_at: number;
  chunk_size: number;
  base: Step[];
  a: Step[];
  b: Step[];
  between?: MergeStep[] | null;
  other_container?: boolean;
  expect: string;
  merged?: unknown;
  conflicts?: unknown;
  conflicts_b?: unknown;
}

/** One copy in a merge case, with its scripted clock, IDs and random bytes. */
class Side {
  readonly c: Container;
  readonly clock: ScriptedClock;
  readonly ids: ScriptedIds;
  readonly random: ScriptedRandom;

  constructor(c: Container, clock: ScriptedClock, ids: ScriptedIds, random: ScriptedRandom) {
    this.c = c;
    this.clock = clock;
    this.ids = ids;
    this.random = random;
  }

  static create(mc: MergeCase, containerId: string): Side {
    const clock = new ScriptedClock(mc.created_at);
    const ids = new ScriptedIds();
    ids.queue.push(Id.parse(containerId));
    const random = new ScriptedRandom();
    const c = createForTesting(memory, { clock, ids, random, chunkSize: mc.chunk_size, argon2 });
    return new Side(c, clock, ids, random);
  }

  /** A copy of the side's file, opened anew: locked. */
  copyTo(path: string): Side {
    coreOf(this.c).db.run("VACUUM INTO ?", path);
    const clock = new ScriptedClock(this.clock.ms);
    const ids = new ScriptedIds();
    const random = new ScriptedRandom();
    return new Side(openForTesting(path, { clock, ids, random, argon2 }), clock, ids, random);
  }
}

const argon2 = { memoryKiB: 8, passes: 1 };

const conflictList = (conflicts: Conflict[]): { kind: string; id: string }[] =>
  conflicts.map((x) => ({ kind: x.kind, id: x.id.hex }));

/** Merges from into into: "ok" with the conflicts, or the error code. */
function mergeOf(into: Side, from: Side): [string, Conflict[]] {
  let conflicts: Conflict[] = [];
  const code = codeOf(() => {
    conflicts = into.c.merge(from.c);
  });
  return [code, conflicts];
}

/**
 * Runs a merge case in one direction from scratch: A merges B (aFirst, which
 * also merges twice) or B merges A; rawPath is where the raw dump of the copy
 * merged into goes, if anywhere.
 */
export function runMergeCase(mc: MergeCase, aFirst: boolean, rawPath: string | null): void {
  const dir = mkdtempSync(join(tmpdir(), "amqhora-merge-"));
  const open: Side[] = [];
  try {
    let n = 0; // the steps of the case so far, the merges included
    const run = (s: Side, steps: Step[], label: string): void => {
      runSteps(s.c, s.clock, s.ids, s.random, steps, n + 1, label);
      n += steps.length;
    };
    const a = Side.create(mc, "ffffffffffffffffffffffffffffffff");
    open.push(a);
    run(a, mc.base, "base");
    const b =
      mc.other_container === true
        ? Side.create(mc, "fffffffffffffffffffffffffffffffe")
        : a.copyTo(join(dir, "b.amqhora"));
    open.push(b);
    const sides = new Map<string, Side>([
      ["a", a],
      ["b", b],
    ]);
    const between = mc.between ?? [];
    if (between.some((s) => s.copy === "c" || s.from === "c")) {
      const c = a.copyTo(join(dir, "c.amqhora"));
      open.push(c);
      sides.set("c", c);
    }
    between.forEach((s, i) => {
      const label = `between, step ${i + 1} (${s.copy}: ${s.op})`;
      const into = sides.get(s.copy)!;
      if (s.op !== "merge") {
        run(into, [s], label);
        return;
      }
      n++;
      into.random.startStep(n);
      const from = sides.get(s.from!)!;
      const fromBefore = plain(dumpForTesting(from.c));
      const before = plain(dumpForTesting(into.c));
      const [code, conflicts] = mergeOf(into, from);
      assert.equal(code, s.expect, label);
      if (code === "ok") {
        assert.deepEqual(plain(dumpForTesting(into.c)), plain(s.merged), label);
        assert.deepEqual(conflictList(conflicts), plain(s.conflicts), `${label}: conflicts`);
      } else {
        assert.deepEqual(plain(dumpForTesting(into.c)), before, `${label}: a failed merge changed the state`);
      }
      assert.deepEqual(plain(dumpForTesting(from.c)), fromBefore, `${label}: the other copy changed`);
    });
    run(a, mc.a, "A");
    run(b, mc.b, "B");
    const [into, from, direction, want] = aFirst
      ? [a, b, "A merges B", mc.conflicts]
      : [b, a, "B merges A", mc.conflicts_b];
    n++;
    into.random.startStep(n);
    const before = plain(dumpForTesting(into.c));
    const fromBefore = plain(dumpForTesting(from.c));
    const [code, conflicts] = mergeOf(into, from);
    assert.equal(code, mc.expect, direction);
    const after = plain(dumpForTesting(into.c));
    if (code === "ok") {
      assert.deepEqual(after, plain(mc.merged), direction);
      assert.deepEqual(conflictList(conflicts), plain(want), `${direction}: conflicts`);
      if (aFirst) {
        // a merge that changes nothing reports nothing
        const [again, more] = mergeOf(into, from);
        assert.equal(again, "ok", "merging again");
        assert.deepEqual(conflictList(more), [], "merging again reports nothing");
        assert.deepEqual(plain(dumpForTesting(into.c)), plain(mc.merged), "merging again changes nothing");
        const itself = into.copyTo(join(dir, "itself.amqhora"));
        try {
          const [same, none] = mergeOf(into, itself);
          assert.equal(same, "ok", "merging with itself");
          assert.deepEqual(conflictList(none), [], "merging with itself reports nothing");
        } finally {
          itself.c.close();
        }
        assert.deepEqual(plain(dumpForTesting(into.c)), plain(mc.merged), "merging with itself changes nothing");
      }
    } else {
      assert.deepEqual(after, before, `${direction}: a failed merge changed the state`);
    }
    assert.deepEqual(plain(dumpForTesting(from.c)), fromBefore, `${direction}: the other copy changed`);
    if (rawPath !== null) {
      const raw = rawDumpForTesting(into.c);
      writeFileSync(rawPath, Buffer.concat([Buffer.from(`${mc.name}\n`, "utf8"), raw]));
    }
  } finally {
    for (const s of open) s.c.close();
    rmSync(dir, { recursive: true, force: true });
  }
}

/** Where the raw dump of case i goes for the copy merged into, a or b; null without AMQHORA_RAW_DUMP_DIR. */
function mergeRawDumpPath(i: number, aFirst: boolean): string | null {
  const dir = process.env.AMQHORA_RAW_DUMP_DIR;
  if (dir === undefined || dir === "") return null;
  mkdirSync(dir, { recursive: true });
  return join(dir, `merge-${String(i + 1).padStart(3, "0")}-${aFirst ? "a" : "b"}.txt`);
}

/** Registers the cases of merge.json, both directions each. */
export function mergeFile(): void {
  const doc = parseJson(readFileSync(join(conformanceDir, "merge.json"), "utf8")) as {
    format: string;
    cases: MergeCase[];
  };
  assert.equal(doc.format, "amqhora-conformance/1");
  assert.ok(doc.cases.length > 0, "no cases");
  describe("merge.json", () => {
    after((t) => t.diagnostic(`merge: ${doc.cases.length}/${doc.cases.length} run`));
    doc.cases.forEach((mc, i) => {
      it(mc.name, () => {
        // both directions, each from scratch; the first also merges twice
        for (const aFirst of [true, false]) runMergeCase(mc, aFirst, mergeRawDumpPath(i, aFirst));
      });
    });
  });
}
