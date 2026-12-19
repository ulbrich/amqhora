// What the conformance tests cannot reach about maintenance: check and
// repair on damaged files (text that is not UTF-8, orphans, damaged content,
// nodes outside the tree, missing optimisation indexes), and compact.

import assert from "node:assert/strict";
import { join } from "node:path";
import { describe, it } from "node:test";
import { type Container, Id, type Problem } from "../src/index.ts";
import { createForTesting, openForTesting } from "../src/testing.ts";
import { bytes, codeOf, tempDir } from "./helpers.ts";
import { rawSql, schemaSql, withoutTrigger } from "./raw.ts";

const dir = tempDir();
let n = 0;
const cheap = { argon2: { memoryKiB: 8, passes: 1 } };

/** A container with chunks of 4 bytes, and its path. */
function newContainer(): [Container, string] {
  const path = join(dir, `m${++n}.amqhora`);
  return [createForTesting(path, { ...cheap, chunkSize: 4 }), path];
}

const kinds = (problems: Problem[]): string[] => problems.map((p) => p.kind);

describe("check and repair", () => {
  it("find nothing in a healthy container", () => {
    const [c] = newContainer();
    try {
      c.createFile(Id.root, "a.txt", { content: bytes("hello world"), mediaType: "text/plain" });
      assert.deepEqual(c.maintenance.check({ content: true }), []);
    } finally {
      c.close();
    }
  });

  it("find text that is not UTF-8 once, and repair leaves it; U+FEFF first is text", () => {
    const [c, path] = newContainer();
    try {
      const f = c.createFile(Id.root, "﻿é ✓ 😀.txt");
      c.nodeProperties.set(f, "title", "naïve");
      assert.deepEqual(c.maintenance.check(), []);
      rawSql(path, "UPDATE node_properties SET value = CAST(x'eda080' AS TEXT)");
      const problems = c.maintenance.check();
      assert.deepEqual(problems, [
        { kind: "invalid_text", detail: `node_properties.value of ${f.hex} 7469746c65 is not UTF-8` },
      ]);
      assert.deepEqual(kinds(c.maintenance.repair()), ["invalid_text"]);
    } finally {
      c.close();
    }
  });

  it("find orphans, and repair removes them", () => {
    const [c, path] = newContainer();
    try {
      const empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
      rawSql(path, `INSERT INTO blobs (hash, size) VALUES (x'${empty}', 0)`);
      rawSql(
        path,
        "INSERT INTO node_properties (node_id, key, value) VALUES (x'0102030405060708090a0b0c0d0e0f10', 'k', 1)",
      );
      const problems = c.maintenance.check({ content: true });
      assert.deepEqual(kinds(problems), ["foreign_key", "orphaned_blob"]);
      assert.equal(problems[1]!.detail, `blob ${empty}`);
      assert.match(problems[0]!.detail, /^node_properties row .* refers to a missing nodes$/);
      assert.deepEqual(c.maintenance.repair({ content: true }), []);
      assert.deepEqual(c.maintenance.check({ content: true }), []);
    } finally {
      c.close();
    }
  });

  it("find damaged content only when asked to read it, and repair leaves it", () => {
    const [c, path] = newContainer();
    try {
      c.createFile(Id.root, "a.txt", { content: bytes("hello world"), mediaType: "text/plain" });
      rawSql(path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0");
      let problems = c.maintenance.check({ content: true });
      assert.deepEqual(kinds(problems), ["damaged_content"]);
      assert.match(problems[0]!.detail, /: the content does not match its hash$/);
      assert.deepEqual(c.maintenance.check(), []);
      rawSql(path, "DELETE FROM blob_chunks WHERE seq = 1");
      problems = c.maintenance.repair({ content: true });
      assert.deepEqual(kinds(problems), ["damaged_content"]);
      assert.match(problems[0]!.detail, /chunk 1 is missing/);
    } finally {
      c.close();
    }
  });

  it("find a node outside the tree", () => {
    const [c, path] = newContainer();
    try {
      const a = c.createFolder(Id.root, "a");
      withoutTrigger(path, "nodes_parent_update", `UPDATE nodes SET parent_id = id WHERE id = x'${a.hex}'`);
      assert.deepEqual(c.maintenance.check({ content: true }), [
        { kind: "unreachable_node", detail: `node ${a.toString()}` },
      ]);
    } finally {
      c.close();
    }
  });

  it("check sealed content while unlocked: a changed tag does not open", () => {
    const [c, path] = newContainer();
    try {
      c.encryption.addPassword("pw");
      c.createFile(Id.root, "a", { content: bytes("secret!!"), mediaType: "text/plain", sealing: "sealed" });
      assert.deepEqual(c.maintenance.check({ content: true }), []);
      rawSql(
        path,
        "UPDATE blob_chunks SET data = CAST(substr(data, 1, length(data) - 1) || " +
          "CASE WHEN substr(data, -1) = x'00' THEN x'01' ELSE x'00' END AS BLOB) WHERE seq = 0",
      );
      const problems = c.maintenance.check({ content: true });
      assert.deepEqual(kinds(problems), ["damaged_content"]);
      assert.match(problems[0]!.detail, /chunk 0 does not open/);
      c.encryption.lock();
      assert.deepEqual(c.maintenance.check({ content: true }), []);
    } finally {
      c.close();
    }
  });
});

describe("the optimisation indexes", () => {
  for (const dropped of [["nodes_parent"], ["nodes_head"], ["nodes_parent", "nodes_head"]]) {
    it(`may be missing (${dropped.join(", ")}): check reports each, repair creates it as a new file has it`, () => {
      const [c, path] = newContainer();
      const f = c.createFile(Id.root, "a.txt", { content: bytes("hello"), mediaType: "text/plain" });
      c.close();
      const fresh = schemaSql(path);
      for (const name of dropped) rawSql(path, `DROP INDEX ${name}`);
      let d = openForTesting(path);
      try {
        assert.deepEqual(
          d.maintenance.check({ content: true }),
          dropped.map((name) => ({ kind: "missing_index", detail: `index ${name}` })),
        );
        // the file works without them
        d.write(f, bytes("again"), { mediaType: "text/plain" });
        const folder = d.createFolder(Id.root, "a");
        d.createFolder(folder, "b");
        d.trash.delete(folder);
        d.trash.empty();
        d.trash.purge(f);
        assert.deepEqual(d.children(Id.root), []);
        assert.deepEqual(d.maintenance.repair({ content: true }), []);
      } finally {
        d.close();
      }
      const repaired = schemaSql(path);
      const spaced = (s: string | undefined): string => (s ?? "").split(/\s+/).join(" ");
      for (const name of ["nodes_parent", "nodes_head"]) {
        assert.equal(spaced(repaired.get(name)), spaced(fresh.get(name)), name);
      }
      assert.equal(spaced(repaired.get("nodes_head")), "CREATE INDEX nodes_head ON nodes(head_version_id)");
      assert.equal(spaced(repaired.get("nodes_parent")), "CREATE INDEX nodes_parent ON nodes(parent_id)");
      d = openForTesting(path);
      try {
        assert.deepEqual(d.maintenance.check(), []);
      } finally {
        d.close();
      }
    });
  }

  for (const change of [
    "DROP INDEX nodes_trash",
    "DROP INDEX nodes_parent; DROP INDEX nodes_trash",
    "DROP INDEX nodes_parent; CREATE INDEX nodes_parent ON nodes(parent_id, type)",
    "DROP INDEX nodes_head; CREATE INDEX nodes_head ON nodes(head_version_id) WHERE head_version_id IS NOT NULL",
    "DROP INDEX nodes_parent; CREATE INDEX nodes_parent2 ON nodes(parent_id)",
    "DROP INDEX nodes_head; CREATE INDEX nodes_head ON versions(node_id)",
  ]) {
    it(`are the only difference of the schema that opens: ${change} is NOT_A_CONTAINER`, () => {
      const [c, path] = newContainer();
      c.close();
      rawSql(path, change);
      assert.equal(
        codeOf(() => openForTesting(path).close()),
        "NOT_A_CONTAINER",
      );
    });
  }
});

describe("compact", () => {
  it("gives back the space of purged content, once", () => {
    const [c] = newContainer();
    try {
      const f = c.createFile(Id.root, "big.bin", {
        content: new Uint8Array(200_000),
        mediaType: "application/octet-stream",
      });
      c.trash.purge(f);
      c.maintenance.collectGarbage();
      assert.ok(c.maintenance.compact() > 100_000);
      assert.equal(c.maintenance.compact(), 0);
      assert.deepEqual(c.maintenance.check({ content: true }), []);
    } finally {
      c.close();
    }
  });
});
