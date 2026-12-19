// Merging beyond the conformance tests: what the model does not cover
// (node properties, compression, damaged copies, opaque values), writing
// nothing when nothing differs, a key taken from the other copy, the guards
// put back, and speed on deep and large copies.

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { join } from "node:path";
import { after, describe, it } from "node:test";
import { ClosedError, type Container, ed25519Signer, Id, memory } from "../src/index.ts";
import { coreOf } from "../src/container.ts";
import { fixTreeForTesting, suffixed, type TestNode, type TestTree, versionStepsForTesting } from "../src/merge.ts";
import { createForTesting, dumpForTesting, openForTesting, rawDumpForTesting } from "../src/testing.ts";
import { maxDepth } from "../src/validation.ts";
import { bytes, codeOf, dbOf, tempDir, text } from "./helpers.ts";

const dir = tempDir();
let n = 0;
const cheap = { argon2: { memoryKiB: 8, passes: 1 } };
const key = ed25519Signer(new Uint8Array(32));
const raw = (c: Container): string => Buffer.from(rawDumpForTesting(c)).toString("hex");
const plain = (c: Container): string =>
  JSON.stringify(dumpForTesting(c), (_k, x) => (typeof x === "bigint" ? `${x}n` : x));

/** A copy of c's file, opened anew (locked); closed after the test file. */
const opened: Container[] = [];
after(() => {
  for (const x of opened) x.close();
});
function copyOf(c: Container): Container {
  const path = join(dir, `m${++n}.amqhora`);
  dbOf(c).run("VACUUM INTO ?", path);
  const copy = openForTesting(path, cheap);
  opened.push(copy);
  return copy;
}

function totalChanges(c: Container): number {
  return Number(dbOf(c).value("SELECT total_changes()"));
}

/** The SQLite type and hex bytes of the value a query selects as v. */
function rawValue(c: Container, query: string): string {
  const r = dbOf(c).get(`SELECT typeof(v) AS t, hex(v) AS h FROM (${query})`)!;
  return `${String(r.t)} ${String(r.h)}`;
}

/** Runs statements on c behind the library's back, with CHECK constraints off and the trigger on moves dropped. */
function damage(c: Container, ...stmts: string[]): void {
  const db = dbOf(c);
  const trigger = String(db.value("SELECT sql FROM sqlite_schema WHERE name = 'nodes_parent_update'"));
  for (const q of [
    "PRAGMA foreign_keys = 0",
    "PRAGMA ignore_check_constraints = 1",
    "DROP TRIGGER nodes_parent_update",
    ...stmts,
    trigger,
    "PRAGMA ignore_check_constraints = 0",
    "PRAGMA foreign_keys = 1",
  ]) {
    db.exec(q);
  }
}

const hexId = (k: number, tag = 0x7f): Id => {
  const b = new Uint8Array(16);
  b[0] = tag;
  new DataView(b.buffer).setUint32(12, k);
  return Id.fromBytes(b);
};

describe("merge", () => {
  it("writes nothing when merging itself or an identical copy", () => {
    const c = createForTesting(memory);
    try {
      const png = Uint8Array.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, ...bytes("0123456789")]);
      for (let i = 0; i < 5; i++) {
        const f = c.createFile(Id.root, `f${i}`);
        for (let w = 0; w < 4; w++) c.write(f, bytes(`${i} ${w}`), { mediaType: "text/plain" });
        c.previews.set(f, png, 16);
      }
      c.trash.purge(c.createFile(Id.root, "gone"));
      c.properties.set("k", "v");
      c.maintenance.collectGarbage(); // a merge keeps only content a version uses
      const a = copyOf(c);
      const b = copyOf(c);
      const before = totalChanges(a);
      const dump = plain(a);
      assert.deepEqual(a.merge(a), []);
      assert.deepEqual(a.merge(b), []);
      assert.equal(totalChanges(a), before);
      assert.equal(plain(a), dump);
    } finally {
      c.close();
    }
  });

  it("merges edited copies: the locked one takes the key, and the guards are back after it", () => {
    const base = join(dir, "base.amqhora");
    const c = createForTesting(base, cheap);
    c.encryption.addPassword("pw");
    const f = c.createFile(Id.root, "notes.md", { sealedName: true });
    c.write(f, bytes("base"), { mediaType: "text/markdown", sealing: "sealed" });
    const folder = c.createFolder(Id.root, "Plain");
    const x = copyOf(c);
    const y = copyOf(c); // stays locked
    c.close();
    x.encryption.unlock("pw");
    x.write(f, bytes("from X"), { mediaType: "text/markdown", sealing: "sealed" });
    x.createFile(folder, "a.txt");
    y.createFile(folder, "a.txt");

    const conflicts = y.merge(x);
    assert.deepEqual(
      conflicts.map((k) => k.kind),
      ["renamed"],
    );
    assert.ok(y.encryption.isUnlocked, "y did not take the key of x");
    assert.equal(text(y.read(f)), "from X");
    assert.deepEqual(
      y
        .children(folder)
        .map((k) => k.name)
        .sort(),
      ["a (2).txt", "a.txt"],
    );
    assert.equal(y.node(conflicts[0]!.id).name, "a (2).txt");
    assert.deepEqual(y.merge(x), []);

    const other = createForTesting(memory);
    try {
      assert.equal(
        codeOf(() => y.merge(other)),
        "OTHER_CONTAINER",
      );
    } finally {
      other.close();
    }
    const path = coreOf(y).path!;
    y.close();
    opened.splice(opened.indexOf(y), 1);
    // the guards the merge set aside are back: the schema check on open passes
    const z = openForTesting(path, cheap);
    try {
      z.encryption.unlock("pw");
      assert.deepEqual(z.maintenance.check({ content: true }), []);
    } finally {
      z.close();
    }
  });

  it("refuses two locked copies and two data keys, and drops a key it took when it fails", () => {
    const c = createForTesting(memory, cheap);
    try {
      const f = c.createFile(Id.root, "f");
      const a = copyOf(c);
      const b = copyOf(c);
      a.encryption.addPassword("pw");
      a.encryption.lock();
      assert.equal(
        codeOf(() => b.merge(a)),
        "LOCKED",
      );
      b.encryption.addPassword("pw"); // a data key of its own
      assert.equal(
        codeOf(() => b.merge(a)),
        "WRONG_KEY",
      );
      a.encryption.unlock("pw");
      b.encryption.lock();
      assert.equal(
        codeOf(() => b.merge(a)),
        "WRONG_KEY",
      );
      assert.ok(!b.encryption.isUnlocked, "a failed merge left b unlocked");

      // the same key, but content in a that the merge cannot copy: b takes a's key, then gives it back
      const d = copyOf(a);
      d.encryption.unlock("pw");
      const e = copyOf(a); // locked
      d.write(f, bytes("only in d"), { mediaType: "text/plain" });
      damage(d, "DELETE FROM blob_chunks");
      const before = plain(e);
      assert.equal(
        codeOf(() => e.merge(d)),
        "CORRUPT",
      );
      assert.ok(!e.encryption.isUnlocked, "a failed merge left e unlocked");
      assert.equal(plain(e), before);
    } finally {
      c.close();
    }
  });

  it("refuses a copy whose root is damaged, after OTHER_CONTAINER and before WRONG_KEY", () => {
    const cases: [string, string][] = [
      ["tombstone", "INSERT INTO tombstones (id, kind) VALUES (zeroblob(16), 'node')"],
      ["missing", "UPDATE nodes SET id = x'01000000000000000000000000000099' WHERE id = zeroblob(16)"],
      [
        "not root",
        "UPDATE nodes SET type = 'folder', parent_id = x'01000000000000000000000000000001' WHERE id = zeroblob(16)",
      ],
      ["parent", "UPDATE nodes SET parent_id = x'01000000000000000000000000000001' WHERE id = zeroblob(16)"],
    ];
    for (const [name, stmt] of cases) {
      const c = createForTesting(memory, cheap);
      try {
        const f = c.createFile(Id.root, "f");
        c.write(f, bytes("x"), { mediaType: "text/plain" });
        if (name === "not root" || name === "parent") {
          // a folder for the root to hang from
          dbOf(c).exec(
            "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) " +
              "VALUES (x'01000000000000000000000000000001', zeroblob(16), 'folder', 'up', 1, 1, 1)",
          );
        }
        const a = copyOf(c);
        const b = copyOf(c);
        damage(b, stmt);
        // the raw dump: the dump reads b's damaged root as CORRUPT
        const dumpA = raw(a);
        const dumpB = raw(b);
        assert.equal(
          codeOf(() => a.merge(b)),
          "CORRUPT",
          name,
        );
        assert.equal(
          codeOf(() => b.merge(a)),
          "CORRUPT",
          name,
        );
        assert.equal(raw(a), dumpA, name);
        assert.equal(raw(b), dumpB, name);
        const other = createForTesting(memory);
        try {
          assert.equal(
            codeOf(() => b.merge(other)),
            "OTHER_CONTAINER",
            name,
          );
        } finally {
          other.close();
        }
        a.encryption.addPassword("pw");
        b.encryption.addPassword("pw");
        assert.equal(
          codeOf(() => a.merge(b)),
          "CORRUPT",
          name,
        );
        assert.equal(
          codeOf(() => b.merge(a)),
          "CORRUPT",
          name,
        );
      } finally {
        c.close();
      }
    }
  });

  it("merges node properties of any type the same way in both directions", () => {
    const c = createForTesting(memory);
    try {
      const f = c.createFile(Id.root, "f");
      const g = c.createFile(Id.root, "g");
      const a = copyOf(c);
      const b = copyOf(c);
      const prop = (x: Container, node: Id, k: string, v: string | number | bigint | Uint8Array): void =>
        dbOf(x).run("INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)", node.raw, k, v);
      prop(a, f, "k", "1");
      prop(a, f, "only-a", "a");
      prop(a, f, "n", 7n);
      prop(a, f, "mixed", Uint8Array.of(1));
      prop(a, g, "k", "a");
      prop(b, f, "k", "2");
      prop(b, f, "only-b", "b");
      prop(b, f, "n", 6.5);
      prop(b, f, "mixed", "text");
      prop(b, g, "k", "b");
      b.trash.purge(g);
      const x = copyOf(a);
      const y = copyOf(b);
      x.merge(b);
      y.merge(a);
      const props = (k: Container): string[] =>
        dbOf(k)
          .all("SELECT lower(hex(node_id)) AS n, key AS k, quote(value) AS v FROM node_properties ORDER BY 1, 2")
          .map((r) => `${String(r.n)} ${String(r.k)}=${String(r.v)}`);
      const want = [
        `${f.hex} k='2'`,
        `${f.hex} mixed=X'01'`,
        `${f.hex} n=7`,
        `${f.hex} only-a='a'`,
        `${f.hex} only-b='b'`,
      ];
      assert.deepEqual(props(x), want);
      assert.deepEqual(props(y), want);
    } finally {
      c.close();
    }
  });

  it("keeps the compression of content it copies", () => {
    const c = createForTesting(memory);
    try {
      const f = c.createFile(Id.root, "f");
      const a = copyOf(c);
      const b = copyOf(c);
      b.write(f, bytes("abc"), { mediaType: "text/plain" });
      dbOf(b).exec("UPDATE blobs SET compression = 'deflate'");
      a.merge(b);
      assert.equal(dbOf(a).value("SELECT compression FROM blobs"), "deflate");
      assert.equal(
        codeOf(() => a.read(f)),
        "UNSUPPORTED_VERSION",
      );
    } finally {
      c.close();
    }
  });

  it("drops a signature whose payload is not UTF-8", () => {
    const c = createForTesting(memory);
    try {
      const f = c.createFile(Id.root, "f");
      const v = c.write(f, bytes("abc"), { mediaType: "text/plain" });
      const a = copyOf(c);
      const b = copyOf(c);
      const sid = b.signatures.signVersion(f, v, key);
      dbOf(b).exec("UPDATE signatures SET payload = x'ff'");
      // a never had the signature: nothing to report there; b loses it
      assert.deepEqual(a.merge(b), []);
      assert.deepEqual(a.signatures.all(), []);
      assert.deepEqual(
        b.merge(a).map((k) => [k.kind, k.id.hex]),
        [["unsigned", sid.hex]],
      );
      assert.deepEqual(b.signatures.all(), []);
    } finally {
      c.close();
    }
  });

  it("keeps the intact row of a signature in both copies, whichever way it merges", () => {
    const c = createForTesting(memory);
    try {
      const f = c.createFile(Id.root, "f");
      const v = c.write(f, bytes("abc"), { mediaType: "text/plain" });
      const sid = c.signatures.signVersion(f, v, key, "signer");
      const want = c.signatures.all();
      for (const intactInto of [true, false]) {
        const intact = copyOf(c);
        const damaged = copyOf(c);
        dbOf(damaged).run("UPDATE signatures SET payload = CAST(x'ff' || payload AS BLOB) WHERE id = ?", sid.raw);
        const [into, from] = intactInto ? [intact, damaged] : [damaged, intact];
        assert.deepEqual(into.merge(from), []);
        assert.deepEqual(into.signatures.all(), want);
        const changes = totalChanges(into);
        assert.deepEqual(into.merge(from), []);
        assert.equal(totalChanges(into), changes, "merging again wrote");
      }
    } finally {
      c.close();
    }
  });

  it("copies opaque values byte for byte in both directions", () => {
    const c = createForTesting(memory, cheap);
    try {
      const f = c.createFile(Id.root, "f");
      const v = c.write(f, bytes("abc"), { mediaType: "text/plain" });
      c.encryption.addPassword("pw");
      const bad = "CAST(x'61ff' AS TEXT)";
      const cases: [string, (b: Container) => void, string][] = [
        [
          "role",
          (b) => dbOf(b).run(`UPDATE nodes SET role = ${bad}, changed_at = changed_at + 1000 WHERE id = ?`, f.raw),
          `SELECT role AS v FROM nodes WHERE id = x'${f.hex}'`,
        ],
        [
          "node property value",
          (b) => dbOf(b).run(`INSERT INTO node_properties VALUES (?, 'k', ${bad})`, f.raw),
          "SELECT value AS v FROM node_properties",
        ],
        [
          "signer",
          (b) => {
            b.signatures.signVersion(f, v, key, "s");
            dbOf(b).exec(`UPDATE signatures SET signer = ${bad}`);
          },
          "SELECT signer AS v FROM signatures",
        ],
        [
          "label",
          (b) => dbOf(b).exec(`UPDATE encryption_keys SET label = ${bad}`),
          "SELECT label AS v FROM encryption_keys",
        ],
        [
          "kdf_params",
          (b) => {
            b.encryption.addPassword("pw2", "second");
            dbOf(b).exec(
              "UPDATE encryption_keys SET kdf_params = substr(kdf_params, 1, length(kdf_params) - 1) || " +
                `', "x": "' || ${bad} || '"}' WHERE label = 'second'`,
            );
          },
          "SELECT kdf_params AS v FROM encryption_keys WHERE label = 'second'",
        ],
      ];
      for (const [name, damageIt, query] of cases) {
        const a = copyOf(c);
        const b = copyOf(c);
        a.encryption.unlock("pw");
        b.encryption.unlock("pw");
        damageIt(b);
        const want = rawValue(b, query);
        a.merge(b);
        assert.equal(rawValue(a, query), want, `${name}: merged in`);
        // and the other way: the damaged copy takes the intact one in
        const r = copyOf(c);
        r.encryption.unlock("pw");
        b.merge(r);
        assert.equal(rawValue(b, query), want, `${name}: kept`);
      }
    } finally {
      c.close();
    }
  });

  it("keeps the larger key label in both directions", () => {
    const c = createForTesting(memory, cheap);
    try {
      c.encryption.addPassword("pw");
      for (const [x, y, want] of [
        ["'a'", "'b'", "text 62"],
        ["'b'", "'ab'", "text 62"],
        ["NULL", "''", "text "],
        ["CAST(x'ff' AS TEXT)", "'z'", "text FF"],
      ] as const) {
        for (const flip of [false, true]) {
          const a = copyOf(c);
          const b = copyOf(c);
          a.encryption.unlock("pw");
          b.encryption.unlock("pw");
          dbOf(a).exec(`UPDATE encryption_keys SET label = ${flip ? y : x}`);
          dbOf(b).exec(`UPDATE encryption_keys SET label = ${flip ? x : y}`);
          a.merge(b);
          assert.equal(rawValue(a, "SELECT label AS v FROM encryption_keys"), want, `${x} ${y} flip ${flip}`);
          const changes = totalChanges(a);
          a.merge(b);
          assert.equal(totalChanges(a), changes, "merging again wrote");
        }
      }
    } finally {
      c.close();
    }
  });

  it("finds a version tombstone with a short node ID damaged, in either direction", () => {
    const c = createForTesting(memory);
    try {
      c.createFile(Id.root, "f");
      const a = copyOf(c);
      const b = copyOf(c);
      dbOf(b).exec("INSERT INTO tombstones VALUES (x'0b000000000000000000000000000001', 'version', x'0102', '1')");
      assert.equal(
        codeOf(() => a.merge(b)),
        "CORRUPT",
      );
      assert.equal(
        codeOf(() => b.merge(a)),
        "CORRUPT",
      );
    } finally {
      c.close();
    }
  });

  it("fails if a guard it sets aside is missing", () => {
    const x = createForTesting(memory);
    try {
      x.createFile(Id.root, "a.txt");
      const y = copyOf(x);
      x.createFile(Id.root, "b.txt");
      dbOf(y).exec("DROP TRIGGER nodes_hard_delete");
      assert.equal(
        codeOf(() => y.merge(x)),
        "CORRUPT",
      );
    } finally {
      x.close();
    }
  });

  it("refuses content with missing chunks before writing anything", () => {
    const c = createForTesting(memory);
    try {
      const f = c.createFile(Id.root, "f");
      const a = copyOf(c);
      const b = copyOf(c);
      b.write(f, bytes("only in b"), { mediaType: "text/plain" });
      damage(b, "DELETE FROM blob_chunks");
      const before = totalChanges(a);
      assert.equal(
        codeOf(() => a.merge(b)),
        "CORRUPT",
      );
      assert.equal(totalChanges(a), before, "a failed merge wrote");
    } finally {
      c.close();
    }
  });

  it("refuses a closed copy on either side", () => {
    const c = createForTesting(memory);
    const d = createForTesting(memory);
    d.close();
    try {
      assert.throws(() => c.merge(d), ClosedError);
      assert.throws(() => d.merge(c), ClosedError);
    } finally {
      c.close();
    }
  });

  it("merges a chain of 10,000 folders, moving one folder per 255 levels", () => {
    const a = createForTesting(join(dir, "deep.amqhora"));
    try {
      const b = copyOf(a);
      const count = 10000;
      const db = dbOf(b);
      db.exec("BEGIN");
      db.exec("PRAGMA defer_foreign_keys = ON");
      // bottom up, so that the triggers find no ancestors to walk
      for (let k = 1; k <= count; k++) {
        db.run(
          "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) " +
            "VALUES (?, ?, 'folder', 'd', 0, 0, 0)",
          hexId(k).raw,
          (k < count ? hexId(k + 1) : Id.root).raw,
        );
      }
      db.exec("COMMIT");
      const start = Date.now();
      const conflicts = a.merge(b);
      const took = Date.now() - start;
      const kinds = new Map<string, number>();
      for (const x of conflicts) kinds.set(x.kind, (kinds.get(x.kind) ?? 0) + 1);
      // every move but the first leaves a folder named "d" in the root
      assert.deepEqual([...kinds].sort(), [
        ["renamed", count - maxDepth],
        ["too_deep", count - maxDepth],
      ]);
      assert.ok(took < 10000, `merging took ${took} ms`);
      assert.deepEqual(a.maintenance.check({ content: true }), []);
    } finally {
      a.close();
    }
  });

  it("merges 4,000 files with 20 versions each in a few seconds", () => {
    const files = 4000;
    const writes = 20;
    const c = createForTesting(memory);
    try {
      const db = dbOf(c);
      const id = (k: number): Uint8Array => bytes(String(k).padStart(16, "0"));
      const ids: Id[] = [];
      db.exec("BEGIN");
      for (let i = 0; i < files; i++) {
        const f = id(i + 1);
        ids.push(Id.fromBytes(f));
        db.run(
          "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at, change_count) " +
            "VALUES (?, ?, 'file', ?, 0, ?, 0, ?)",
          f,
          Id.root.raw,
          `f${i}`,
          writes,
          writes,
        );
        for (let w = 1; w < writes; w++) {
          db.run("INSERT INTO tombstones VALUES (?, 'version', ?, ?)", id(files + i * writes + w), f, String(w));
        }
        const content = bytes(`${i} ${writes}`);
        const hash = createHash("sha256").update(content).digest();
        const v = id(files + i * writes + writes);
        db.run("INSERT INTO blobs (hash, size) VALUES (?, ?)", hash, content.length);
        db.run("INSERT INTO blob_chunks VALUES (?, 0, ?, ?)", hash, content.length, content);
        db.run(
          "INSERT INTO versions (id, node_id, version, blob_hash, media_type, created_at) VALUES (?, ?, ?, ?, 'text/plain', ?)",
          v,
          f,
          String(writes),
          hash,
          writes,
        );
        db.run("UPDATE nodes SET head_version_id = ? WHERE id = ?", v, f);
      }
      db.exec("COMMIT");
      const a = copyOf(c);
      const b = copyOf(c);
      ids.forEach((f, i) => (i % 2 === 0 ? a : b).write(f, bytes(`${i} new`), { mediaType: "text/plain" }));
      const start = Date.now();
      const conflicts = a.merge(b);
      const took = Date.now() - start;
      assert.deepEqual(conflicts, []);
      assert.ok(took < 10000, `merging took ${took} ms`);
      assert.deepEqual(a.maintenance.check({ content: true }), []);
    } finally {
      c.close();
    }
  });
});

describe("merge step 4, the tree", () => {
  const core = createForTesting(memory);
  after(() => core.close());
  const c = coreOf(core);

  /** A chain of folders changed later the deeper they are, and files with smaller IDs under its lowest folders. */
  function deepChainWithLeaves(depth: number, leaves: number): TestNode[] {
    const nodes: TestNode[] = [{ id: Id.root, parent: null, kind: "root", name: "", changedAt: 0 }];
    for (let k = 1; k <= depth; k++) {
      nodes.push({ id: hexId(k), parent: k > 1 ? hexId(k - 1) : Id.root, name: String(k), changedAt: k });
    }
    for (let j = 0; j < leaves; j++) {
      nodes.push({ id: hexId(j, 0x10), parent: hexId(depth - j), kind: "file", name: "f", changedAt: 0 });
    }
    return nodes;
  }

  it("fixes the depth of a deep chain with leaves in less than quadratic time", () => {
    const depth = 20000;
    const leaves = 10000;
    const start = Date.now();
    const r = fixTreeForTesting(c, deepChainWithLeaves(depth, leaves));
    const took = Date.now() - start;
    // one per file, then every 255th of the rest of the chain
    assert.equal(
      r.conflicts.filter((x) => x.kind === "too_deep").length,
      leaves + Math.floor((depth - leaves - 1) / maxDepth),
    );
    assert.ok(took < 5000, `fixing the tree took ${took} ms`);
  });

  /** A pseudo-random generator for the trees (xorshift). */
  function random(seed: number): (n: number) => number {
    let s = BigInt(seed) * 0x9e3779b97f4a7c15n + 1n;
    return (n) => {
      s ^= (s << 13n) & 0xffffffffffffffffn;
      s ^= s >> 7n;
      s ^= (s << 17n) & 0xffffffffffffffffn;
      return Number(s % BigInt(n));
    };
  }

  /** Step 4's input: a random tree with cycles, orphans, chains deeper than maxDepth and clashing names. */
  function randomTree(seed: number): TestNode[] {
    const r = random(seed);
    const size = 1 + r(1200);
    const order = r(3); // changed at random, as the chain goes, or against it
    const nodes = new Map<string, TestNode>([
      [Id.root.hex, { id: Id.root, parent: null, kind: "root", name: "", changedAt: 0 }],
    ]);
    const ids: Id[] = [Id.root];
    for (let i = 0; i < size; i++) {
      const b = new Uint8Array(16);
      b[0] = 1;
      for (let j = 8; j < 16; j++) b[j] = r(256);
      const id = Id.fromBytes(b);
      if (nodes.has(id.hex)) continue;
      ids.push(id);
      const at = [r(5), ids.length, -ids.length][order]!;
      nodes.set(id.hex, { id, parent: null, name: ["a", "b", "a (2)"][r(3)]!, changedAt: at });
    }
    // chains, with jumps back to a random node (cycles or branches) and parents that are not there (orphans)
    let prev = Id.root;
    const jumps = [1, 5, 30][r(3)]!;
    const gone = Id.fromBytes(Uint8Array.of(2, ...new Uint8Array(15)));
    for (const id of ids.slice(1)) {
      const x = r(1000);
      const p = x < jumps ? ids[r(ids.length)]! : x < jumps + 3 ? gone : x < jumps + 6 ? Id.root : prev;
      nodes.get(id.hex)!.parent = p;
      prev = id;
    }
    return [...nodes.values()];
  }

  /** Every node above id, at most as many as there are. */
  function ancestors(t: TestTree, id: string): string[] {
    const out: string[] = [];
    let p = t.parentOf(id);
    for (let fuel = t.ids.length; fuel > 0 && p !== null; fuel--) {
      out.push(p);
      if (!t.has(p)) break;
      p = t.parentOf(p);
    }
    return out;
  }

  /**
   * The oracle: moves the nodes on cycles, then those too deep, to the root,
   * one per pass, walking every node's ancestors on each pass, as the model
   * does.
   */
  function byWalking(t: TestTree): void {
    for (let fuel = t.ids.length + 1; fuel > 0; fuel--) {
      let found: string | null = null;
      let up: string[] = [];
      for (const id of t.ids) {
        const a = ancestors(t, id);
        if (a.includes(id)) {
          found = id;
          up = a;
          break;
        }
      }
      if (found === null) break;
      const cycle = [found];
      for (const i of up) {
        if (i === found) break;
        cycle.push(i);
      }
      t.moveToRoot(t.changedLast(cycle), "cycle");
    }
    for (let fuel = t.ids.length + 1; fuel > 0; fuel--) {
      let path: string[] = [];
      let found = false;
      for (const id of t.ids) {
        const a = ancestors(t, id);
        if (a.length > maxDepth) {
          found = true;
          path = [id, ...a].filter((i) => ancestors(t, i).length >= 2);
          break;
        }
      }
      if (!found || path.length === 0) break;
      t.moveToRoot(t.changedLast(path), "too_deep");
    }
  }

  it("decides cycles and depth as walking every node's ancestors does", () => {
    const kinds = new Map<string, number>();
    for (let seed = 0; seed < 60; seed++) {
      const nodes = randomTree(seed);
      const fast = fixTreeForTesting(c, nodes);
      const slow = fixTreeForTesting(c, nodes, byWalking);
      assert.deepEqual(fast.conflicts, slow.conflicts, `seed ${seed}`);
      assert.deepEqual(fast.nodes, slow.nodes, `seed ${seed}`);
      for (const x of fast.conflicts) kinds.set(x.kind, (kinds.get(x.kind) ?? 0) + 1);
    }
    for (const k of ["orphaned", "cycle", "too_deep", "renamed"])
      assert.ok((kinds.get(k) ?? 0) > 0, `no ${k} conflicts`);
  });

  // Rust falling_chain: a chain whose IDs fall with depth, all changed at
  // once: every pass moves the node at depth 2.
  it("moves one node per pass of a chain whose IDs fall with depth", () => {
    const count = 600;
    const nodes: TestNode[] = [{ id: Id.root, parent: null, kind: "root", name: "", changedAt: 0 }];
    for (let k = 1; k <= count; k++) {
      nodes.push({ id: hexId(k), parent: k === count ? Id.root : hexId(k + 1), name: String(k), changedAt: 0 });
    }
    const fast = fixTreeForTesting(c, nodes);
    assert.equal(fast.conflicts.length, count - maxDepth);
    assert.ok(fast.conflicts.every((x) => x.kind === "too_deep"));
    assert.deepEqual(fast.conflicts, fixTreeForTesting(c, nodes, byWalking).conflicts);
  });

  it("shortens a suffixed name to 255 bytes, keeping the extension if it can", () => {
    assert.equal(suffixed("x".repeat(255), 2), `${"x".repeat(251)} (2)`);
    assert.equal(Buffer.byteLength(suffixed(`a.${"y".repeat(252)}`, 2)), 255);
    assert.equal(suffixed("notes.md", 2), "notes (2).md");
    assert.equal(suffixed(".profile", 2), ".profile (2)");
    assert.equal(suffixed("a", 10), "a (10)");
    const long = `${"é".repeat(127)}.txt`; // 258 bytes
    const s = suffixed(long, 2);
    assert.ok(Buffer.byteLength(s) <= 255 && s.endsWith(" (2).txt"), s);
    const ext = `x.${"y".repeat(253)}`;
    assert.equal(suffixed(ext, 2), `${ext.slice(0, 251)} (2)`);
  });
});

describe("merge step 6, version strings", () => {
  const core = createForTesting(memory);
  after(() => core.close());
  const c = coreOf(core);
  const v = (k: number): Id => hexId(k, 0x20);
  const file = hexId(1, 0x30);

  it("renumbers by the branch rule, with numbers of any size", () => {
    const big = "99999999999999999999"; // more than 64 bits
    const other = hexId(2, 0x30);
    const r = versionStepsForTesting(c, [
      { id: v(1), node: file, parent: null, version: big, createdAt: 1 },
      // no longer descends from its parent's string: the parent's, incremented
      { id: v(2), node: file, parent: v(1), version: "1", createdAt: 2 },
      { id: v(11), node: other, parent: null, version: "1", createdAt: 1 },
      // taken, and its parent has another child: a branch
      { id: v(12), node: other, parent: v(11), version: "1", createdAt: 2 },
      { id: v(13), node: other, parent: v(11), version: "2", createdAt: 3 },
    ]);
    assert.deepEqual(r.versions.get(v(2).hex), ["100000000000000000000", v(1).hex]);
    assert.deepEqual(r.versions.get(v(12).hex), ["1.1.1", v(11).hex]);
    assert.deepEqual(r.versions.get(v(13).hex), ["2", v(11).hex]);
    assert.deepEqual(
      r.conflicts.map((x) => [x.kind, x.id]),
      [
        ["renumbered", v(2).hex],
        ["renumbered", v(12).hex],
      ],
    );
  });

  it("takes the next free number at an ancestor's level when the branch would be too long", () => {
    const deep = `1${".1.1".repeat(63)}`; // 253 bytes
    const r = versionStepsForTesting(c, [
      { id: v(1), node: file, parent: null, version: deep, createdAt: 1 },
      { id: v(2), node: file, parent: v(1), version: incremented(deep), createdAt: 2 },
      { id: v(3), node: file, parent: v(1), version: incremented(deep), createdAt: 3 },
    ]);
    // the branch deep.1.1 is too long: the next free string at deep's level
    assert.deepEqual(r.versions.get(v(3).hex), [incremented(incremented(deep)), v(1).hex]);
    assert.deepEqual(
      r.conflicts.map((x) => [x.kind, x.id]),
      [["too_long", v(3).hex]],
    );
  });

  it("does not reuse the string of a tombstone, and prunes what keep_copies does not keep", () => {
    const r = versionStepsForTesting(
      c,
      [
        { id: v(1), node: file, parent: null, version: "1", createdAt: 1 },
        { id: v(2), node: file, parent: v(1), version: "2", createdAt: 2 },
        { id: v(3), node: file, parent: v(2), version: "3", createdAt: 3 },
      ],
      { buried: new Map([[file.hex, ["3"]]]), files: [{ id: file, keep: 1, head: v(3) }] },
    );
    // "3" is a tombstone's, and "2" has no other child: a branch, as write does
    assert.deepEqual(r.versions.get(v(3).hex), ["2.1.1", v(2).hex]);
    assert.deepEqual(r.pruned, [[v(1).hex]]);
    assert.deepEqual(r.versions.get(v(2).hex), ["2", null]);
    assert.ok(!r.versions.has(v(1).hex));
  });
});

function incremented(label: string): string {
  const dot = label.lastIndexOf(".");
  return label.slice(0, dot + 1) + String(BigInt(label.slice(dot + 1)) + 1n);
}

describe("merge, beyond the first", () => {
  // Rust merge_checks_the_length_of_sealed_chunks: a sealed chunk stored
  // uncompressed is its size plus the sealing's overhead long; one of
  // another length is CORRUPT for a merge, which then writes nothing.
  it("refuses a sealed chunk of the wrong length", () => {
    const base = createForTesting(join(dir, "sealed-base.amqhora"), { chunkSize: 4, ...cheap });
    try {
      base.encryption.addPassword("pw");
      const f = base.createFile(Id.root, "f");
      const x = copyOf(base);
      x.encryption.unlock("pw");
      base.write(f, bytes("abcdefghij"), { mediaType: "text/plain", sealing: "sealed" });
      const y = copyOf(base);
      damage(y, "UPDATE blob_chunks SET data = substr(data, 2) WHERE seq = 1");
      const before = totalChanges(x);
      assert.equal(
        codeOf(() => x.merge(y)),
        "CORRUPT",
      );
      assert.equal(totalChanges(x), before, "a failed merge wrote");
      assert.deepEqual(x.merge(copyOf(base)), []);
      assert.equal(text(x.read(f)), "abcdefghij");
    } finally {
      base.close();
    }
  });

  // Rust merge_a_long_pruned_chain: every parent resolves through a chain of
  // 3,000 versions the other copy pruned, without recursion per version.
  it("merges a copy that pruned a long chain of versions", () => {
    const a = createForTesting(memory);
    try {
      const f = a.createFile(Id.root, "f");
      a.setKeepCopies(f, null);
      for (let k = 0; k < 3000; k++) a.write(f, bytes(String(k)), { mediaType: "text/plain" });
      const b = copyOf(a);
      b.setKeepCopies(f, 0);
      assert.equal(b.versions(f).length, 1);
      assert.deepEqual(a.merge(b), []);
      assert.equal(a.versions(f).length, 1);
      assert.equal(text(a.read(f)), "2999");
    } finally {
      a.close();
    }
  });

  // Go TestWriteAfterAHugeVersionString: the next version string counts on
  // from a number of any size.
  it("numbers a write after a version string beyond 64 bits", () => {
    const c = createForTesting(memory);
    try {
      const f = c.createFile(Id.root, "f");
      c.setKeepCopies(f, null);
      c.write(f, bytes("1"), { mediaType: "text/plain" });
      dbOf(c).run("UPDATE versions SET version = '99999999999999999999'");
      c.write(f, bytes("2"), { mediaType: "text/plain" });
      const vs = c.versions(f);
      assert.equal(vs[vs.length - 1]!.label, "100000000000000000000");
    } finally {
      c.close();
    }
  });
});
