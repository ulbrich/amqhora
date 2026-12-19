// What the conformance tests cannot reach about search: what gets indexed,
// the limits of a query, and a search index that another program wrote or
// damaged, also while a search waits for the write lock.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, it } from "node:test";
import { Worker } from "node:worker_threads";
import {
  type Container,
  Id,
  isTextualMediaType,
  maxSearchLimit,
  memory,
  propertyPurpose,
  propertyTitle,
} from "../src/index.ts";
import { createForTesting, openForTesting } from "../src/testing.ts";
import { bytes, codeOf, dbOf, tempDir } from "./helpers.ts";
import { rawSql } from "./raw.ts";

const dir = tempDir();
let n = 0;
const newPath = (): string => join(dir, `s${++n}.amqhora`);

/** The paths of the hits of a query. */
const paths = (c: Container, query: string): string[] => c.search.query(query).map((h) => h.path);

/** A closed container with report.txt holding "quarterly figures", its index built. */
function withReport(path: string): Id {
  const c = createForTesting(path);
  const f = c.createFile(Id.root, "report.txt", { content: bytes("quarterly figures"), mediaType: "text/plain" });
  c.search.refresh();
  c.close();
  return f;
}

const damageBlocks = "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1";

describe("search", () => {
  it("finds names, properties and content, follows changes at once, and checks the query", () => {
    const c = createForTesting(memory);
    try {
      const docs = c.createFolder(Id.root, "Docs");
      const f = c.createFile(docs, "notes.md");
      const v = c.write(f, bytes("Meeting about the invoice"), { mediaType: "text/markdown; charset=utf-8" });
      c.nodeProperties.set(docs, propertyPurpose, "Where Café Über keeps its papers");
      const hits = c.search.query("invoice", 10);
      assert.equal(hits.length, 1);
      assert.ok(hits[0]!.node.equals(f));
      assert.ok(hits[0]!.version!.equals(v));
      assert.equal(hits[0]!.path, "Docs/notes.md");
      assert.match(hits[0]!.snippet, /\[invoice\]/);
      assert.deepEqual(paths(c, "cafe uber"), ["Docs"], "diacritics");
      // a rename, a new version and the trash show at once
      c.rename(f, "minutes.md");
      c.write(f, bytes("nothing to pay"), { mediaType: "text/plain" });
      assert.deepEqual(paths(c, "invoice"), []);
      assert.deepEqual(paths(c, "minutes pay"), ["Docs/minutes.md"]);
      c.trash.delete(docs);
      assert.deepEqual(paths(c, "pay"), []);
      for (const [query, limit] of [
        ["", 1],
        ["   ", 1],
        ["a".repeat(4097), 1],
        ['"unclosed', 1],
        ["a.b", 1],
        ["(a", 1],
        ["a:b", 1],
        ["\ud800", 1],
        ["a", 0],
        ["a", 1001],
        ["a", 1.5],
      ] as const) {
        assert.equal(
          codeOf(() => c.search.query(query, limit)),
          "INVALID_QUERY",
          `${query.slice(0, 12)} ${limit}`,
        );
      }
      for (const query of ["a".repeat(4096), '"a phrase"', "a OR b", "pre*"]) {
        c.search.query(query, maxSearchLimit);
      }
      c.search.drop();
      c.search.drop();
      assert.deepEqual(paths(c, "nothing"), []);
    } finally {
      c.close();
    }
  });

  it("indexes only plain text content of a textual media type, of at most 16 MiB in UTF-8", () => {
    const c = createForTesting(memory);
    try {
      const add = (name: string, mediaType: string, content: Uint8Array): void => {
        c.createFile(Id.root, name, { content, mediaType });
      };
      add("json", "application/ld+json", bytes('{"word": "needle"}'));
      add("toml", "Application/TOML", bytes('word = "needle"'));
      add("binary", "application/octet-stream", bytes("needle"));
      add("bad utf-8", "text/plain", Uint8Array.from([...bytes("needle "), 0xff]));
      const limit = Buffer.alloc(16 << 20, "x ");
      add("16 MiB", "text/plain", Buffer.concat([limit.subarray(0, limit.length - 7), bytes(" needle")]));
      add("16 MiB + 1", "text/plain", Buffer.concat([limit.subarray(0, limit.length - 6), bytes(" needle")]));
      assert.deepEqual(paths(c, "needle").sort(), ["16 MiB", "json", "toml"]);
    } finally {
      c.close();
    }
  });

  it("knows the textual media types", () => {
    for (const [t, ok] of [
      ["text/plain", true],
      ["TEXT/Markdown; charset=utf-8", true],
      ["application/ld+json", true],
      ["image/svg+xml", true],
      ["application/toml", true],
      ["application/octet-stream", false],
      ["image/png", false],
    ] as const) {
      assert.equal(isTextualMediaType(t), ok, t);
    }
  });

  it("works under the settings of R10: trusted_schema off, shadow tables not writable with SQL", () => {
    const c = createForTesting(memory);
    try {
      const f = c.createFile(Id.root, "a.txt", { content: bytes("hello world"), mediaType: "text/plain" });
      assert.equal(dbOf(c).value("PRAGMA trusted_schema"), 0);
      const hits = c.search.query("world");
      assert.equal(hits.length, 1);
      assert.ok(hits[0]!.node.equals(f));
      assert.throws(() => dbOf(c).exec("UPDATE cache_search_data SET block = x'00'"), /may not be modified/);
    } finally {
      c.close();
    }
  });
});

describe("a search index another program wrote", () => {
  for (const damage of [
    damageBlocks,
    "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead')",
    "UPDATE cache_search_content SET c0 = 'ghost'",
    "DROP TABLE cache_search; CREATE TABLE cache_search (name TEXT, ghost TEXT)",
    "DROP TABLE cache_search; CREATE VIRTUAL TABLE cache_search USING fts5(name, ghost)",
    "DROP TABLE cache_search; CREATE TABLE cache_search_data (ghost)",
  ]) {
    it(`is built again before the first search: ${damage}`, () => {
      const path = newPath();
      withReport(path);
      rawSql(path, damage);
      const c = openForTesting(path);
      try {
        assert.deepEqual(paths(c, "figures"), ["report.txt"]);
        assert.deepEqual(paths(c, "ghost"), []);
      } finally {
        c.close();
      }
    });
  }

  it("is built again after another connection's commit, also with damaged blocks", () => {
    const path = newPath();
    withReport(path);
    const c = openForTesting(path);
    try {
      c.search.refresh();
      rawSql(path, "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead')");
      assert.deepEqual(paths(c, "ghost"), []);
      assert.deepEqual(paths(c, "report"), ["report.txt"]);
      rawSql(path, damageBlocks);
      assert.deepEqual(c.maintenance.check(), [], "check read the index");
      assert.deepEqual(paths(c, "report"), ["report.txt"]);
      // a refused query rolls the refresh back, and the next search still works
      rawSql(path, damageBlocks);
      assert.equal(
        codeOf(() => c.search.query("(a", 1)),
        "INVALID_QUERY",
      );
      assert.deepEqual(paths(c, "quarterly"), ["report.txt"]);
    } finally {
      c.close();
    }
  });

  it("is built again when the damage is committed while the search waits for the write lock", async () => {
    const path = newPath();
    withReport(path);
    const c = openForTesting(path);
    try {
      c.search.refresh();
      const flag = new Int32Array(new SharedArrayBuffer(8));
      const worker = new Worker(
        `const { workerData } = require("node:worker_threads");
const { DatabaseSync } = require("node:sqlite");
const flag = workerData.flag;
const db = new DatabaseSync(workerData.path, { defensive: false });
db.exec("BEGIN IMMEDIATE");
db.exec(workerData.damage);
Atomics.store(flag, 0, 1);
Atomics.notify(flag, 0);
Atomics.wait(flag, 1, 0, 300);
db.exec("COMMIT");
db.close();`,
        { eval: true, workerData: { path, flag, damage: damageBlocks } },
      );
      const exited = new Promise<number>((resolve, reject) => {
        worker.on("exit", resolve);
        worker.on("error", reject);
      });
      assert.equal(Atomics.wait(flag, 0, 0, 10_000), "ok", "the other connection holds no lock");
      assert.deepEqual(paths(c, "figures"), ["report.txt"]);
      assert.equal(await exited, 0);
    } finally {
      c.close();
    }
  });

  it("is not read by check, which reports nothing, though FTS5's own check finds the damage", () => {
    const path = newPath();
    withReport(path);
    rawSql(path, damageBlocks);
    const db = new DatabaseSync(path, { readOnly: true });
    let line: unknown;
    try {
      line = db.prepare("PRAGMA integrity_check").get()?.integrity_check;
    } catch {
      line = "an error";
    } finally {
      db.close();
    }
    assert.notEqual(line, "ok", "the damage is not visible to FTS5's check");
    const c = openForTesting(path);
    try {
      assert.deepEqual(c.maintenance.check({ content: true }), []);
      assert.deepEqual(paths(c, "figures"), ["report.txt"]);
    } finally {
      c.close();
    }
  });

  it("is left out of a clean copy", () => {
    const c = createForTesting(newPath());
    try {
      c.createFile(Id.root, "secret.txt", { content: bytes("password hunter2"), mediaType: "text/plain" });
      c.search.refresh();
      const path = newPath();
      c.maintenance.cleanCopy(path);
      const db = new DatabaseSync(path, { readOnly: true });
      try {
        assert.equal(db.prepare("SELECT count(*) AS n FROM sqlite_schema WHERE name LIKE 'cache%'").get()!.n, 0);
      } finally {
        db.close();
      }
      const cp = openForTesting(path);
      try {
        assert.equal(paths(cp, "hunter2").length, 1);
      } finally {
        cp.close();
      }
    } finally {
      c.close();
    }
  });

  // A container opened read-only searches an index of its own in a temporary database: the same hits in the same
  // order as a read-write open, the file unchanged, the file's own cache_search (forged and damaged here) never read,
  // and a change by another connection found by the next search.
  it("is never read by a container opened read-only, which searches an index of its own", () => {
    const path = newPath();
    const c = createForTesting(path);
    const docs = c.createFolder(Id.root, "Docs");
    c.nodeProperties.set(docs, propertyTitle, "Quarterly papers");
    const f = c.createFile(docs, "report.txt", { content: bytes("quarterly figures"), mediaType: "text/plain" });
    const g = c.createFile(docs, "notes.md", {
      content: bytes("figures, more figures and a report"),
      mediaType: "text/markdown",
    });
    const queries = ["figures", "quarterly", "report OR papers", "fig*", "title: papers"];
    const expected = queries.map((q) => c.search.query(q));
    c.close();
    rawSql(
      path,
      "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead'); " +
        "UPDATE cache_search SET name = 'ghost' WHERE name = 'report.txt'; " +
        damageBlocks,
    );
    const before = readFileSync(path);

    let r = openForTesting(path, { readOnly: true });
    try {
      queries.forEach((q, i) => assert.deepEqual(r.search.query(q), expected[i], q));
      assert.deepEqual(paths(r, "ghost"), []);
      r.search.refresh();
      assert.throws(() => r.search.drop(), /readonly/);
      assert.deepEqual(paths(r, "quarterly").sort(), ["Docs", "Docs/report.txt"]);
    } finally {
      r.close();
    }
    assert.deepEqual(readFileSync(path), before, "a read-only search wrote the file");

    r = openForTesting(path, { readOnly: true });
    try {
      assert.deepEqual(paths(r, "figures").sort(), ["Docs/notes.md", "Docs/report.txt"]);
      const w = openForTesting(path);
      try {
        w.rename(f, "summary.txt");
        w.write(g, bytes("nothing left"), { mediaType: "text/plain" });
        w.trash.delete(docs);
        w.createFile(Id.root, "new.txt", { content: bytes("fresh figures"), mediaType: "text/plain" });
      } finally {
        w.close();
      }
      assert.deepEqual(paths(r, "figures"), ["new.txt"]);
      assert.deepEqual(paths(r, "summary"), []);
    } finally {
      r.close();
    }
  });

  it("does not keep quick_check from finding damage elsewhere", () => {
    const path = newPath();
    withReport(path);
    rawSql(path, "PRAGMA ignore_check_constraints = ON; UPDATE nodes SET is_writable = 5 WHERE type = 'file'");
    assert.equal(
      codeOf(() => openForTesting(path).close()),
      "CORRUPT",
    );
  });
});
