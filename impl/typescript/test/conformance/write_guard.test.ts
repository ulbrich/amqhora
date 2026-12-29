// The runner of conformance/write_guard.json: each statement in the callback
// of a write, which either runs and commits with the new version or is
// refused, and then changes nothing, also when the callback ignores the error.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, it } from "node:test";
import { Container, Id, InvalidArgumentError } from "../../src/index.ts";
import { dumpForTesting } from "../../src/testing.ts";
import { conformanceDir, parseJson, plain } from "../harness.ts";
import { bytes, tempDir } from "../helpers.ts";

interface Doc {
  format: string;
  setup: string[];
  cases: { name: string; sql: string; values: string[]; expect: string }[];
  final: { sql: string; value: string }[];
}

describe("write_guard.json", () => {
  it("runs or refuses each statement of the callback", () => {
    const doc = parseJson(readFileSync(join(conformanceDir, "write_guard.json"), "utf8")) as Doc;
    assert.equal(doc.format, "amqhora-conformance/1");
    const c = Container.create(join(tempDir(), "guard.amqhora"));
    const app = c.openAppConnection();
    const problems: string[] = [];
    try {
      for (const s of doc.setup) app.exec(s);
      const f = c.createFile(Id.root, "a");
      c.setKeepCopies(f, null);
      c.search.query("a", 10);
      for (const tc of doc.cases) {
        const what = `${tc.name}: ${JSON.stringify(tc.sql)}`;
        const run = (ignore: boolean): unknown => {
          try {
            c.write(f, [bytes("x")], {
              mediaType: "text/plain",
              transaction: (tx) => {
                try {
                  tx.execute(tc.sql, tc.values);
                } catch (e) {
                  if (!ignore) throw e;
                }
              },
            });
            return null;
          } catch (e) {
            return e;
          }
        };
        if (tc.expect === "ok") {
          const e = run(false);
          if (e !== null) problems.push(`${what}: ${String(e)}`);
          continue;
        }
        const before = plain(dumpForTesting(c));
        for (const ignore of [false, true]) {
          const e = run(ignore);
          if (!(e instanceof InvalidArgumentError)) problems.push(`${what} (ignored: ${ignore}): ${String(e)}`);
          else if (!isDeepEqual(plain(dumpForTesting(c)), before))
            problems.push(`${what} (ignored: ${ignore}) changed the container`);
        }
      }
      for (const q of doc.final) {
        const got = Object.values(app.prepare(q.sql).get() ?? {})[0];
        if (got !== q.value) problems.push(`${q.sql}: ${String(got)}, want ${q.value}`);
      }
    } finally {
      app.close();
      c.close();
    }
    assert.deepEqual(problems, []);
  });
});

function isDeepEqual(a: unknown, b: unknown): boolean {
  try {
    assert.deepEqual(a, b);
    return true;
  } catch {
    return false;
  }
}
