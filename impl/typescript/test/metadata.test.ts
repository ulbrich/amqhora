// What the conformance tests cannot reach about node properties and the
// register of extension tables: values another program stored that are not
// text, the limits, the time of a registration, what check finds about the
// app's own tables, and how merging treats the register.

import assert from "node:assert/strict";
import { join } from "node:path";
import { describe, it } from "node:test";
import { type Clock, Id, isValidExtensionName, memory, propertyTags, propertyTitle } from "../src/index.ts";
import { createForTesting, dumpForTesting, openForTesting } from "../src/testing.ts";
import { codeOf, tempDir } from "./helpers.ts";
import { rawSql } from "./raw.ts";

const dir = tempDir();
let n = 0;
const newPath = (): string => join(dir, `m${++n}.amqhora`);
const missing = Id.parse("0000000000000000000000000000ffff");

/** A clock that says what the test sets. */
class StepClock implements Clock {
  ms = 1000;
  now(): number {
    return this.ms;
  }
}

describe("node properties", () => {
  it("change no node; the root, read-only files and the trash carry them, copies copy them, purging removes them", () => {
    const c = createForTesting(memory);
    try {
      const props = c.nodeProperties;
      const f = c.createFile(Id.root, "a.txt");
      const before = c.node(f);
      props.set(f, propertyTitle, "A title");
      props.set(f, propertyTags, '["invoice","2026"]');
      assert.deepEqual(c.node(f), before);
      assert.equal(props.get(f, propertyTitle), "A title");
      assert.equal(props.get(f, "missing"), undefined);
      assert.deepEqual(
        props.all(f),
        new Map([
          ["tags", '["invoice","2026"]'],
          ["title", "A title"],
        ]),
      );
      props.remove(f, propertyTitle);
      props.remove(f, "never set");
      assert.equal(props.all(f).size, 1);
      props.set(Id.root, "k", "root");
      c.setWritable(f, false);
      props.set(f, "k", "read-only");
      c.trash.delete(f);
      props.set(f, "k", "in the trash");
      c.trash.restore(f);
      const cp = c.copy(f, Id.root, "b.txt");
      assert.equal(props.get(cp, "k"), "in the trash");
      c.trash.purge(f);
      assert.deepEqual(
        dumpForTesting(c).node_properties.filter((p) => p.node === f.hex),
        [],
      );
    } finally {
      c.close();
    }
  });

  it("are checked: NOT_FOUND first, then keys of 1 to 255 bytes and values of at most 64 KiB of Unicode", () => {
    const c = createForTesting(memory);
    try {
      const props = c.nodeProperties;
      const f = c.createFile(Id.root, "a.txt");
      for (const [node, key, value, want] of [
        [missing, "", "v".repeat(65537), "NOT_FOUND"],
        [f, "", "v".repeat(65537), "INVALID_PROPERTY"],
        [f, "k".repeat(256), "x", "INVALID_PROPERTY"],
        [f, "k".repeat(255), "v".repeat(65536), "ok"],
        [f, "k", "v".repeat(65537), "INVALID_PROPERTY"],
        [f, "k", "\ud800", "INVALID_PROPERTY"],
        [f, "\udc00", "x", "INVALID_PROPERTY"],
        [f, "é".repeat(128), "x", "INVALID_PROPERTY"],
      ] as const) {
        assert.equal(
          codeOf(() => props.set(node, key, value)),
          want,
          `${node.hex} ${key.slice(0, 10)}`,
        );
      }
      assert.equal(
        codeOf(() => props.remove(missing, "k")),
        "NOT_FOUND",
      );
      assert.equal(
        codeOf(() => props.get(missing, "k")),
        "NOT_FOUND",
      );
      assert.equal(
        codeOf(() => props.all(missing)),
        "NOT_FOUND",
      );
    } finally {
      c.close();
    }
  });

  it("that are not text read as not set and dump as null; setting the key replaces them", () => {
    const path = newPath();
    const c = createForTesting(path);
    const f = c.createFile(Id.root, "a.txt");
    c.close();
    const x = `x'${f.hex}'`;
    rawSql(
      path,
      `INSERT INTO node_properties VALUES (${x}, 'n', 42), (${x}, 'b', x'00ff'), (${x}, 'z', NULL), (${x}, 't', 'text')`,
    );
    const d = openForTesting(path);
    try {
      assert.equal(d.nodeProperties.get(f, "n"), undefined);
      assert.deepEqual(d.nodeProperties.all(f), new Map([["t", "text"]]));
      assert.deepEqual(
        dumpForTesting(d).node_properties.map((p) => [p.key, p.value]),
        [
          ["b", null],
          ["n", null],
          ["t", "text"],
          ["z", null],
        ],
      );
      d.nodeProperties.set(f, "b", "now text");
      assert.equal(d.nodeProperties.get(f, "b"), "now text");
    } finally {
      d.close();
    }
  });
});

describe("the register of extension tables", () => {
  it("checks names, purposes and owners, and changes nothing when registered again", () => {
    const clock = new StepClock();
    const c = createForTesting(memory, { clock });
    try {
      const ext = c.extensions;
      for (const [name, purpose, owner, want] of [
        ["", "", "o".repeat(1025), "INVALID_TABLE"],
        ["x_", "p", "", "INVALID_TABLE"],
        ["cache_", "p", "", "INVALID_TABLE"],
        ["X_app", "p", "", "INVALID_TABLE"],
        ["x_app-data", "p", "", "INVALID_TABLE"],
        ["app", "p", "", "INVALID_TABLE"],
        [`x_${"a".repeat(254)}`, "p", "", "INVALID_TABLE"],
        ["x_app", "", "o".repeat(1025), "INVALID_PROPERTY"],
        ["x_app", "p".repeat(65537), "", "INVALID_PROPERTY"],
        ["x_app", "p", "o".repeat(1025), "INVALID_PROPERTY"],
        [`x_${"a".repeat(253)}`, "p".repeat(65536), "o".repeat(1024), "ok"],
        ["cache_thumbs", "Thumbnails", "", "ok"],
        ["x_acme_log", "One row per change", "ACME Notes 2.1", "ok"],
      ] as const) {
        assert.equal(
          codeOf(() => ext.register(name, purpose, owner)),
          want,
          name.slice(0, 12),
        );
      }
      let e = ext.get("x_acme_log")!;
      assert.deepEqual([e.purpose, e.owner, e.changedAt], ["One row per change", "ACME Notes 2.1", 1000]);
      // the same again changes nothing; another owner replaces it
      clock.ms = 2000;
      ext.register("x_acme_log", "One row per change", "ACME Notes 2.1");
      assert.equal(ext.get("x_acme_log")!.changedAt, 1000);
      ext.register("x_acme_log", "One row per change", "");
      e = ext.get("x_acme_log")!;
      assert.deepEqual([e.changedAt, e.owner], [2000, ""]);
      const all = ext.all();
      assert.equal(all.length, 3);
      assert.deepEqual([all[0]!.name, all[2]!.name], ["cache_thumbs", "x_acme_log"]);
      ext.remove("x_acme_log");
      ext.remove("x_never");
      ext.remove("not valid");
      assert.equal(ext.get("x_acme_log"), undefined);
    } finally {
      c.close();
    }
  });

  it("takes x_ and cache_ names of lower-case ASCII letters, digits and _", () => {
    for (const [name, ok] of [
      ["x_a", true],
      ["x__", true],
      ["cache_search", true],
      ["x_", false],
      ["cache_", false],
      ["X_a", false],
      ["x_A", false],
      ["x-a", false],
      ["x_ä", false],
      ["xa", false],
      ["nodes", false],
      [`x_${"a".repeat(253)}`, true],
      [`x_${"a".repeat(254)}`, false],
    ] as const) {
      assert.equal(isValidExtensionName(name), ok, name);
    }
  });

  it("names tables check reports missing, and repair leaves the register as it is", () => {
    const c = createForTesting(memory);
    try {
      c.extensions.register("x_later", "Comes with the next migration");
      c.extensions.register("x_now", "Made below");
      const problems = c.maintenance.check();
      assert.equal(problems.length, 2);
      assert.deepEqual(problems[0], { kind: "missing_extension_table", detail: "table x_later" });
      assert.equal(c.maintenance.repair().length, 2);
    } finally {
      c.close();
    }
  });

  it("is compared with the app's tables: check and repair report unregistered tables and foreign keys that break R12", () => {
    const c = createForTesting(newPath());
    try {
      c.extensions.register("x_tasks", "One row per task");
      c.extensions.register("x_find", "Full-text search over the tasks");
      const db = c.openAppConnection();
      try {
        // the same in every implementation's tests
        db.exec(
          "CREATE TABLE x_tasks (id INTEGER PRIMARY KEY, node BLOB REFERENCES nodes(id) ON DELETE CASCADE, title TEXT)",
        );
        db.exec(`CREATE TABLE x_notes (
  node BLOB REFERENCES nodes ON DELETE CASCADE,
  parent BLOB REFERENCES nodes(parent_id) ON DELETE CASCADE,
  version BLOB REFERENCES versions(id),
  task INTEGER REFERENCES x_tasks)`);
        db.exec("CREATE VIRTUAL TABLE x_find USING fts5(text)");
      } finally {
        db.close();
      }
      const finds = [
        "foreign_key: x_notes has a foreign key to columns that are not unique",
        "unregistered_extension_table: table x_notes",
        "extension_foreign_key: table x_notes: foreign key (parent) to nodes",
        "extension_foreign_key: table x_notes: foreign key (version) to versions",
      ];
      for (const run of [() => c.maintenance.check(), () => c.maintenance.repair()]) {
        assert.deepEqual(
          run().map((p) => `${p.kind}: ${p.detail}`),
          finds,
        );
      }
    } finally {
      c.close();
    }
  });

  it("merges by name, the later entry winning; a removal is not merged", () => {
    const clock = new StepClock();
    const aPath = newPath();
    const bPath = newPath();
    const a = createForTesting(aPath, { clock });
    try {
      a.extensions.register("x_both", "base");
      a.extensions.register("x_gone", "removed in a");
      rawSql(aPath, `VACUUM INTO '${bPath}'`);
      const b = openForTesting(bPath, { clock });
      try {
        clock.ms = 2000;
        a.extensions.register("x_both", "from a", "A");
        a.extensions.remove("x_gone");
        clock.ms = 3000;
        b.extensions.register("x_both", "from b");
        b.extensions.register("cache_b", "only b", "B");
        a.merge(b);
        const got = a.extensions.all();
        assert.deepEqual(
          got.map((e) => [e.name, e.purpose, e.owner]),
          [
            ["cache_b", "only b", "B"],
            ["x_both", "from b", ""],
            ["x_gone", "removed in a", ""],
          ],
        );
        b.merge(a);
        assert.deepEqual(b.extensions.all(), got);
      } finally {
        b.close();
      }
    } finally {
      a.close();
    }
  });
});
