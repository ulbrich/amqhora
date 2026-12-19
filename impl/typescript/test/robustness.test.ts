// Failures inside operations and damaged files: every statement of an
// operation failing in turn, sources that throw, damaged sizes, blobs and
// chains, untrusted depth, and the limits the schema holds against an app's
// own connection (Go's faults_internal_test.go, robustness_test.go,
// hardening_test.go, transaction_internal_test.go, labels_internal_test.go;
// Rust's tests/robustness.rs, tests/content.rs, tests/container.rs and
// src/tests.rs).

import assert from "node:assert/strict";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, it } from "node:test";
import { Container, Id, memory } from "../src/index.ts";
import { Budgets, SkipWalk } from "../src/chains.ts";
import { incrementLabel } from "../src/content.ts";
import { decodeUtf8Lossy, setStatementFault } from "../src/db.ts";
import { canonicalSchema, compareVersions, normalizeSql } from "../src/open.ts";
import { keptVersions } from "../src/trash.ts";
import { createForTesting, dumpForTesting, openForTesting, rawDumpForTesting } from "../src/testing.ts";
import { bytes, codeOf, dbOf, tempDir, text } from "./helpers.ts";

const dir = tempDir();
let n = 0;
const newPath = (): string => join(dir, `r${++n}.amqhora`);
const cheap = { argon2: { memoryKiB: 8, passes: 1 } };
const plain = { mediaType: "text/plain" } as const;

/** Runs sql on a plain connection to the file, without foreign keys, as another program would. */
function rawSql(path: string, sql: string): void {
  const db = new DatabaseSync(path, { enableForeignKeyConstraints: false, defensive: false });
  try {
    db.exec(sql);
  } finally {
    db.close();
  }
}

function sameBytes(a: Uint8Array, b: Uint8Array): boolean {
  return Buffer.from(a).equals(Buffer.from(b));
}

// ---------------------------------------------------------------------------
// Every failing statement

/** A container with content of every kind of this subject, fresh for each run of an operation. */
interface Fixture {
  c: Container;
  docs: Id;
  a: Id;
  b: Id;
  sealed: Id;
  gone: Id;
  v1: Id;
  v2: Id;
}

function fixture(): Fixture {
  const c = createForTesting(memory, { chunkSize: 4, ...cheap });
  c.encryption.addPassword("pw", "main");
  const docs = c.createFolder(Id.root, "Docs");
  const a = c.createFile(docs, "a.txt");
  const v1 = c.write(a, bytes("first version"), plain);
  const v2 = c.write(a, bytes("second version, longer"), { comment: "c", author: "me" });
  const b = c.createFile(Id.root, "b.txt", { content: bytes("bee") });
  const sealed = c.createFile(docs, "secret.txt", {
    sealedName: true,
    content: bytes("sealed content"),
    sealing: "sealed",
  });
  const gone = c.createFile(Id.root, "gone.txt", { content: bytes("gone") });
  c.trash.delete(gone);
  c.nodeProperties.set(b, "color", "blue");
  c.properties.set("title", "faults");
  dbOf(c).exec("CREATE TABLE x_t (v TEXT)");
  return { c, docs, a, b, sealed, gone, v1, v2 };
}

async function* slowly(content: string): AsyncGenerator<Uint8Array> {
  for (let i = 0; i < content.length; i += 3) {
    await new Promise((r) => setImmediate(r));
    yield bytes(content.slice(i, i + 3));
  }
}

const faultOps: [string, (f: Fixture) => unknown][] = [
  ["createFolder", (f) => f.c.createFolder(f.docs, "new")],
  ["createFolder with a sealed name", (f) => f.c.createFolder(f.docs, "new", { sealedName: true })],
  ["createFile", (f) => f.c.createFile(f.docs, "new")],
  ["createFile with content", (f) => f.c.createFile(f.docs, "new", { content: bytes("new content"), ...plain })],
  ["createFile streamed", (f) => f.c.createFile(f.docs, "new", { content: [bytes("new "), bytes("content")] })],
  ["createFileFrom", (f) => f.c.createFileFrom(f.docs, "new", slowly("new content"), plain)],
  [
    "write with a transaction",
    (f) =>
      f.c.write(f.a, bytes("third version"), {
        transaction: (tx) => {
          tx.execute("INSERT INTO x_t VALUES (?)", ["x"]);
          tx.setKeepCopies(f.a, 1);
        },
      }),
  ],
  ["write streamed, sealed", (f) => f.c.write(f.sealed, [bytes("new "), bytes("sealed content")])],
  ["writeFrom, sealed", (f) => f.c.writeFrom(f.a, slowly("sealed now"), { sealing: "sealed" })],
  ["setHead", (f) => f.c.setHead(f.a, f.v1)],
  ["revert", (f) => f.c.revert(f.a, f.v1, { comment: "back" })],
  ["rename", (f) => f.c.rename(f.b, "c.txt")],
  ["rename a sealed name", (f) => f.c.rename(f.sealed, "still secret.txt")],
  ["move", (f) => f.c.move(f.b, f.docs)],
  ["moveAs", (f) => f.c.moveAs(f.b, f.docs, "c.txt")],
  ["copy", (f) => f.c.copy(f.docs, Id.root, "Docs copy")],
  ["setWritable", (f) => f.c.setWritable(f.b, false)],
  ["setDeletable", (f) => f.c.setDeletable(f.b, false)],
  ["setKeepCopies", (f) => f.c.setKeepCopies(f.a, 0)],
  ["trash delete", (f) => f.c.trash.delete(f.docs)],
  ["trash restore", (f) => f.c.trash.restore(f.gone, "back.txt")],
  ["trash deleteVersion", (f) => f.c.trash.deleteVersion(f.a, f.v1)],
  ["trash purge", (f) => f.c.trash.purge(f.gone)],
  ["trash empty", (f) => f.c.trash.empty()],
  ["collectGarbage", (f) => f.c.maintenance.collectGarbage()],
  ["properties set", (f) => f.c.properties.set("title", "other")],
  ["properties remove", (f) => f.c.properties.remove("title")],
  ["nodeProperties set", (f) => f.c.nodeProperties.set(f.b, "color", "red")],
  ["nodeProperties remove", (f) => f.c.nodeProperties.remove(f.b, "color")],
  ["nodeAt", (f) => f.c.nodeAt("Docs/secret.txt")],
  ["pathOf", (f) => f.c.pathOf(f.sealed)],
  ["children with the trash", (f) => f.c.children(Id.root, { includeDeleted: true })],
  ["versions", (f) => f.c.versions(f.a)],
  ["readVersion", (f) => f.c.readVersion(f.a, f.v1)],
  ["read sealed", (f) => f.c.read(f.sealed)],
  ["openReader", (f) => f.c.openReader(f.a).readAll()],
  ["trash contains", (f) => f.c.trash.contains(f.a)],
  ["role", (f) => f.c.role(f.a)],
  ["readTransaction", (f) => f.c.readTransaction(() => [f.c.node(f.a), f.c.read(f.b)])],
  ["the canonical dump", (f) => dumpForTesting(f.c)],
];

/** Makes statement `at` (counted from 1, ROLLBACK aside) fail; reports which one failed, if any. */
function failAt(at: number): { failed: string | null } {
  const out: { failed: string | null } = { failed: null };
  let count = 0;
  setStatementFault((sql) => {
    if (sql.startsWith("ROLLBACK")) return false;
    if (++count !== at) return false;
    out.failed = sql;
    return true;
  });
  return out;
}

describe("every failing statement", () => {
  for (const [name, op] of faultOps) {
    it(`of ${name} changes nothing, and the operation succeeds again`, async () => {
      let tolerated = 0;
      for (let at = 1; ; at++) {
        const f = fixture();
        try {
          const before = rawDumpForTesting(f.c);
          const fault = failAt(at);
          let error: unknown = null;
          try {
            await op(f);
          } catch (e) {
            error = e;
          } finally {
            setStatementFault(null);
          }
          if (fault.failed === null) {
            assert.equal(error, null);
            assert.ok(tolerated < at - 1 || at === 1, "no failing statement made the operation fail");
            break;
          }
          if (error === null) {
            // a statement whose failure does not matter
            tolerated++;
            continue;
          }
          assert.ok(!dbOf(f.c).inTransaction, `statement ${at} (${fault.failed}): a transaction is still open`);
          assert.ok(
            sameBytes(rawDumpForTesting(f.c), before),
            `statement ${at} failed (${fault.failed}): ${String(error)}, and the container changed`,
          );
          await op(f);
        } finally {
          setStatementFault(null);
          f.c.close();
        }
      }
    });
  }
});

describe("create and open failing at every statement", () => {
  it("leave no file, or a container that opens as before", () => {
    const path = newPath();
    const c = createForTesting(path, cheap);
    c.encryption.addPassword("pw");
    c.createFile(Id.root, "a.txt", { content: bytes("a") });
    const want = rawDumpForTesting(c);
    c.close();
    const steps: [string, (at: number) => Container][] = [
      ["create", (at) => createForTesting(join(dir, `new-${n}-${at}.amqhora`), cheap)],
      ["open", () => openForTesting(path, cheap)],
      ["open read-only", () => openForTesting(path, { ...cheap, readOnly: true })],
    ];
    for (const [name, run] of steps) {
      for (let at = 1; ; at++) {
        const fault = failAt(at);
        let opened: Container | null = null;
        let error: unknown = null;
        try {
          opened = run(at);
        } catch (e) {
          error = e;
        } finally {
          setStatementFault(null);
        }
        if (opened !== null) {
          opened.close();
          if (fault.failed === null) {
            assert.ok(at > 1, `${name}: no statement ran`);
            break;
          }
          continue;
        }
        assert.ok(error !== null);
        if (name === "create") {
          assert.throws(
            () => Container.open(join(dir, `new-${n}-${at}.amqhora`)),
            { code: "ENOENT" },
            `${name}: statement ${at} (${fault.failed}) failed, and the file was left`,
          );
          continue;
        }
        const again = openForTesting(path, cheap);
        try {
          assert.ok(sameBytes(rawDumpForTesting(again), want), `${name}: statement ${at} (${fault.failed})`);
        } finally {
          again.close();
        }
      }
    }
  });
});

// ---------------------------------------------------------------------------
// Failures and sources that throw

describe("a failure inside an operation", () => {
  it("after a write rolls everything back, and the container stays usable", () => {
    const c = Container.create(memory);
    try {
      const f = c.createFile(Id.root, "f");
      const before = rawDumpForTesting(c);
      // the blob is stored first, then the version fails
      dbOf(c).exec("CREATE TEMP TRIGGER fail BEFORE INSERT ON main.versions BEGIN SELECT RAISE(ABORT, 'boom'); END");
      assert.throws(() => c.write(f, bytes("content"), plain), /boom/);
      assert.throws(() => c.createFile(Id.root, "g", { content: bytes("x"), comment: "first" }), /boom/);
      assert.throws(() => c.createFile(Id.root, "g", { content: [bytes("x")] }), /boom/);
      assert.ok(sameBytes(rawDumpForTesting(c), before), "a failed write left changes");
      assert.ok(!dbOf(c).inTransaction);
      dbOf(c).exec("DROP TRIGGER temp.fail");
      const g = c.createFile(Id.root, "g", { content: bytes("x"), comment: "first" });
      const v = c.version(c.node(g).head!);
      assert.equal(v.label, "1");
      assert.equal(v.comment, "first");
      c.createFolder(Id.root, "still works");
    } finally {
      c.close();
    }
  });

  it("in the clock, the ID source or the random source changes nothing", () => {
    let throwing = false;
    const check = (): void => {
      if (throwing) throw new Error("a source failed");
    };
    let last = 0n;
    const ids = {
      nextId: (): Id => {
        check();
        last++;
        return Id.parse(`0190f5e27b1c7d3e8f00${last.toString(16).padStart(12, "0")}`);
      },
    };
    const c = createForTesting(memory, {
      ...cheap,
      clock: {
        now: () => {
          check();
          return 1_700_000_000_000;
        },
      },
      ids,
      random: {
        randomBytes: (k) => {
          check();
          return new Uint8Array(k).fill(7);
        },
      },
    });
    try {
      c.encryption.addPassword("pw");
      const f = c.createFile(Id.root, "f");
      const before = rawDumpForTesting(c);
      throwing = true;
      for (const run of [
        () => c.createFolder(Id.root, "x"),
        () => c.write(f, bytes("x"), { sealing: "sealed" }),
        () => c.write(f, [bytes("x")], { sealing: "sealed" }),
        () => c.rename(f, "g"),
        () => c.trash.delete(f),
      ]) {
        assert.throws(run, /a source failed/);
        assert.ok(!dbOf(c).inTransaction);
      }
      throwing = false;
      assert.ok(sameBytes(rawDumpForTesting(c), before));
      c.createFolder(Id.root, "x");
      c.write(f, bytes("x"), { sealing: "sealed" });
    } finally {
      c.close();
    }
  });
});

// ---------------------------------------------------------------------------
// Damaged values

describe("damaged content", () => {
  it("of a size beyond the content is CORRUPT, without reading that much", () => {
    const c = Container.create(memory);
    try {
      const f = c.createFile(Id.root, "f", { content: bytes("x"), ...plain });
      dbOf(c).exec("UPDATE blobs SET size = 1 << 50");
      assert.equal(
        codeOf(() => c.read(f)),
        "CORRUPT",
      );
    } finally {
      c.close();
    }
  });

  it("of a missing blob is CORRUPT", () => {
    const c = Container.create(memory);
    try {
      const f = c.createFile(Id.root, "f", { content: bytes("x"), ...plain });
      dbOf(c).exec("PRAGMA foreign_keys = OFF; DELETE FROM blobs; PRAGMA foreign_keys = ON");
      assert.equal(
        codeOf(() => c.versions(f)),
        "CORRUPT",
      );
      assert.equal(
        codeOf(() => c.read(f)),
        "CORRUPT",
      );
      assert.equal(
        codeOf(() => c.openReader(f)),
        "CORRUPT",
      );
    } finally {
      c.close();
    }
  });

  it("that is compressed needs a newer library", () => {
    const path = newPath();
    const c = Container.create(path);
    try {
      const f = c.createFile(Id.root, "f", { content: bytes("x"), ...plain });
      rawSql(path, "UPDATE blobs SET compression = 'deflate'");
      assert.equal(
        codeOf(() => c.read(f)),
        "UNSUPPORTED_VERSION",
      );
      assert.equal(
        codeOf(() => c.openReader(f)),
        "UNSUPPORTED_VERSION",
      );
    } finally {
      c.close();
    }
  });
});

describe("a sealed name", () => {
  it("reads as empty while the container is locked", () => {
    const path = newPath();
    const c = Container.create(path);
    const f = c.createFile(Id.root, "a");
    c.close();
    rawSql(
      path,
      "INSERT INTO encryption_keys (id, key_id, kdf, wrapped_key, created_at) " +
        "VALUES (randomblob(16), randomblob(16), 'raw', x'00', 0); " +
        "UPDATE nodes SET name = randomblob(70), name_mac = randomblob(32) WHERE type = 'file'",
    );
    const r = Container.open(path);
    try {
      const node = r.node(f);
      assert.ok(node.nameSealed);
      assert.equal(node.name, "");
      for (const [what, run] of [
        ["pathOf", () => r.pathOf(f)],
        ["nodeAt", () => r.nodeAt("a")],
        ["createFile", () => r.createFile(Id.root, "b")],
        ["rename", () => r.rename(f, "b")],
      ] as const) {
        assert.equal(codeOf(run), "LOCKED", what);
      }
      const d = dumpForTesting(r);
      assert.ok(d.nodes.some((x) => x.name_sealed && x.name === null && x.name_mac !== null));
    } finally {
      r.close();
    }
  });
});

// ---------------------------------------------------------------------------
// Untrusted depth and counts

/** The ID of node k of a deep chain. */
function deepId(k: number): Id {
  const b = new Uint8Array(16);
  b[0] = 0x7f;
  new DataView(b.buffer).setUint32(12, k);
  return Id.fromBytes(b);
}

/** Adds a chain of n folders below the root of the container at path: node k is k levels deep. */
function deepChainInto(path: string, levels: number): void {
  const db = new DatabaseSync(path, { enableForeignKeyConstraints: false });
  try {
    db.exec("BEGIN");
    const insert = db.prepare(
      "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) VALUES (?, ?, 'folder', 'd', 0, 0, 0)",
    );
    for (let k = levels; k >= 1; k--) insert.run(deepId(k).bytes, k === 1 ? Id.root.bytes : deepId(k - 1).bytes);
    db.exec("COMMIT");
  } finally {
    db.close();
  }
}

describe("an untrusted tree", () => {
  it("10,000 levels deep fails a copy with NESTED_TOO_DEEP and changes nothing", () => {
    const path = newPath();
    Container.create(path).close();
    deepChainInto(path, 10_000);
    const c = Container.open(path);
    try {
      const before = rawDumpForTesting(c);
      assert.equal(
        codeOf(() => c.copy(deepId(1), Id.root, "copy")),
        "NESTED_TOO_DEEP",
      );
      assert.ok(sameBytes(rawDumpForTesting(c), before), "a failed copy changed something");
      // walks down the tree end on such a tree too
      c.trash.delete(deepId(1));
      assert.ok(c.trash.contains(deepId(10_000)));
    } finally {
      c.close();
    }
  });

  it("whose chain of parents does not end has no path: CORRUPT", () => {
    const path = newPath();
    Container.create(path).close();
    deepChainInto(path, 257);
    // a cycle of two folders, away from the root
    rawSql(
      path,
      "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) VALUES " +
        "(X'7f0000000000000000000000ffff0001', X'7f0000000000000000000000ffff0002', 'folder', 'a', 0, 0, 0), " +
        "(X'7f0000000000000000000000ffff0002', X'7f0000000000000000000000ffff0001', 'folder', 'b', 0, 0, 0)",
    );
    const c = Container.open(path);
    try {
      assert.equal(c.pathOf(deepId(255)).split("/").length, 255);
      assert.equal(
        codeOf(() => c.pathOf(deepId(256))),
        "CORRUPT",
      );
      assert.equal(
        codeOf(() => c.pathOf(deepId(257))),
        "CORRUPT",
      );
      const cycle = Id.parse("7f0000000000000000000000ffff0001");
      assert.equal(
        codeOf(() => c.pathOf(cycle)),
        "CORRUPT",
      );
      // a copy walks down without recursion and finds the loop
      assert.equal(
        codeOf(() => c.copy(cycle, Id.root, "copy")),
        "CORRUPT",
      );
    } finally {
      c.close();
    }
  });

  it("with a version that is its own parent prunes as keeping every version does", () => {
    const kept: boolean[][] = [];
    for (const keep of ["NULL", "9223372036854775807"]) {
      const path = newPath();
      const c = Container.create(path);
      const f = c.createFile(Id.root, "f");
      c.setKeepCopies(f, null);
      const v: Id[] = [];
      for (let k = 0; k < 4; k++) v.push(c.write(f, bytes(`v${k}`), plain));
      c.close();
      rawSql(
        path,
        `UPDATE versions SET parent_id = id WHERE id = X'${v[1]!.hex}'; ` +
          `UPDATE nodes SET keep_copies = ${keep} WHERE id = X'${f.hex}'`,
      );
      const r = Container.open(path);
      try {
        r.write(f, bytes("new"), plain);
        const now = r.versions(f).map((x) => x.id);
        kept.push(v.map((id) => now.some((x) => x.equals(id))));
      } finally {
        r.close();
      }
    }
    assert.deepEqual(kept[0], kept[1], "a huge keep_copies keeps other versions than keeping all");
  });
});

describe("version strings", () => {
  it("are found next to many tombstones, and those of hard-deleted versions are never used again", () => {
    const c = Container.create(memory);
    try {
      const file = c.createFile(Id.root, "a.txt");
      const label = (v: Id): string => c.version(v).label;
      const write = (s: string): Id => c.write(file, bytes(s), plain);
      c.setKeepCopies(file, 0);
      let head = write("0");
      // keep_copies 0: every write leaves a tombstone of the version before
      for (let i = 2; i <= 1000; i++) {
        head = write(String(i));
        assert.equal(label(head), String(i));
      }
      assert.equal(dumpForTesting(c).tombstones.length, 999);
      c.setKeepCopies(file, null);
      const next = write("next");
      assert.equal(label(next), "1001");
      c.setHead(file, head);
      const b1 = write("b1");
      c.setHead(file, head);
      const b2 = write("b2");
      assert.deepEqual([label(b1), label(b2)], ["1000.1.1", "1000.2.1"]);
      c.setHead(file, head);
      c.trash.deleteVersion(file, b1);
      c.trash.deleteVersion(file, b2);
      c.trash.empty();
      assert.equal(label(write("b3")), "1000.3.1", "branches of hard-deleted versions count");
      // the incremented string of a head without a child, but hard-deleted
      c.setHead(file, next);
      const after = write("after");
      assert.equal(label(after), "1002");
      c.setHead(file, next);
      c.trash.deleteVersion(file, after);
      c.trash.empty();
      const branch = write("branch");
      assert.equal(label(branch), "1001.1.1");
      assert.equal(label(write("on")), "1001.1.2");
      // a head with a child branches below it
      c.setHead(file, branch);
      assert.equal(label(write("again")), "1001.1.1.1.1");
    } finally {
      c.close();
    }
  });
});

describe("an app's own connection", () => {
  it("cannot break the limits of the format's tables (R13)", () => {
    const path = newPath();
    const c = Container.create(path);
    const app = c.openAppConnection();
    try {
      const f = c.createFile(Id.root, "a.txt", { content: bytes("a"), ...plain });
      const hash = (app.prepare("SELECT blob_hash FROM versions").get() as { blob_hash: Uint8Array }).blob_hash;
      const insert = app.prepare(
        "INSERT INTO versions (id, node_id, version, blob_hash, media_type, comment, created_by, created_at) " +
          "VALUES (randomblob(16), ?, '9', ?, ?, ?, ?, 0)",
      );
      const long = (k: number): string => "x".repeat(k);
      for (const [mediaType, comment, author] of [
        [`text/${long(251)}`, "", ""],
        ["plain", "", ""],
        ["text/plain", long(65_537), ""],
        ["text/plain", "", long(1025)],
      ]) {
        assert.throws(() => insert.run(f.bytes, hash, mediaType!, comment!, author!), /CHECK constraint failed/);
      }
      insert.run(f.bytes, hash, `text/${long(250)}`, long(65_536), long(1024));
      assert.throws(
        () =>
          app
            .prepare(
              "INSERT INTO encryption_keys (id, key_id, kdf, wrapped_key, label, created_at) " +
                "VALUES (randomblob(16), randomblob(16), 'raw', x'00', ?, 0)",
            )
            .run(long(1025)),
        /CHECK constraint failed/,
      );
      assert.throws(
        () =>
          app
            .prepare(
              "INSERT INTO signatures (id, scope, scheme, signer, payload, signature, created_at) " +
                "VALUES (randomblob(16), 'container', 'cms', ?, x'00', x'00', 0)",
            )
            .run(long(1025)),
        /CHECK constraint failed/,
      );
      assert.equal(text(c.read(f)), "a");
    } finally {
      app.close();
      c.close();
    }
  });

  it("loses its rows with the node they reference when it is purged", () => {
    const path = newPath();
    const c = Container.create(path);
    const app = c.openAppConnection();
    try {
      app.exec(
        "CREATE TABLE x_acme_uploads (node_id BLOB PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE, owner TEXT NOT NULL) STRICT",
      );
      const file = c.createFile(Id.root, "report.pdf");
      app.prepare("INSERT INTO x_acme_uploads VALUES (?, ?)").run(file.bytes, "jane");
      c.close();
      const r = Container.open(path);
      try {
        r.trash.delete(file);
        r.trash.purge(file);
      } finally {
        r.close();
      }
      assert.equal((app.prepare("SELECT count(*) AS n FROM x_acme_uploads").get() as { n: number }).n, 0);
    } finally {
      app.close();
    }
  });
});

// ---------------------------------------------------------------------------
// Internals

describe("the connection", () => {
  it("runs a query again while its own rows are still being read", () => {
    const c = Container.create(memory);
    try {
      for (const name of ["a", "b", "c"]) c.createFolder(Id.root, name);
      const db = dbOf(c);
      const query = "SELECT id FROM nodes WHERE parent_id = ? ORDER BY id";
      let outer = 0;
      let inner = 0;
      for (const _ of db.iterate(query, Id.root.raw)) {
        outer++;
        inner += db.all(query, Id.root.raw).length;
        for (const __ of db.iterate(query, Id.root.raw)) inner++;
      }
      assert.deepEqual([outer, inner], [3, 18]);
      // the cached statement is free again
      assert.equal(db.all(query, Id.root.raw).length, 3);
    } finally {
      c.close();
    }
  });
});

describe("a streamed write", () => {
  it("draws its IDs before the checks", () => {
    let drawn = 0;
    let last = 0n;
    const ids = {
      nextId: (): Id => {
        drawn++;
        last++;
        return Id.parse(`0190f5e27b1c7d3e8f00${last.toString(16).padStart(12, "0")}`);
      },
    };
    const c = createForTesting(memory, { ids });
    try {
      const missing = Id.parse("0190f5e27b1c7d3e8f00ffffffffffff");
      let before = drawn;
      assert.equal(
        codeOf(() => c.createFile(missing, "f", { content: [bytes("x")], ...plain })),
        "NOT_FOUND",
      );
      assert.equal(drawn - before, 2, "streamed createFile");
      before = drawn;
      assert.equal(
        codeOf(() => c.write(missing, [bytes("x")], plain)),
        "NOT_FOUND",
      );
      assert.equal(drawn - before, 1, "streamed write");
    } finally {
      c.close();
    }
  });

  it("leaves no staged rows when its source fails", async () => {
    const c = Container.create(memory, { chunkSize: 2 });
    try {
      const f = c.createFile(Id.root, "f");
      const failing = function* (): Generator<Uint8Array> {
        yield bytes("abcdefgh");
        throw new Error("broken");
      };
      assert.throws(() => c.write(f, failing(), plain), /broken/);
      assert.throws(() => c.createFile(Id.root, "g", { content: failing() }), /broken/);
      await assert.rejects(c.writeFrom(f, failing(), plain), /broken/);
      assert.equal(dbOf(c).value("SELECT count(*) FROM temp.amqhora_stage"), 0);
      c.write(f, [bytes("ok")], plain);
      assert.equal(dbOf(c).value("SELECT count(*) FROM temp.amqhora_stage"), 0);
    } finally {
      c.close();
    }
  });
});

describe("helpers", () => {
  it("normalise SQL: comments and runs of SQLite's white space only", () => {
    for (const [input, want] of [
      [" \t\n\f\rCREATE  TABLE x(a) -- note\n", "CREATE TABLE x(a)"],
      [" CREATE TABLE x(a)\u0085", " CREATE TABLE x(a)\u0085"],
      ["CREATE TABLE x(a) ", "CREATE TABLE x(a) "],
      ["\vCREATE TABLE x(a)", "\vCREATE TABLE x(a)"], // not white space to SQLite
      ["CREATE INDEX   a\r\n  ON t(x) -- why; note\r\n", "CREATE INDEX a ON t(x)"],
      ["a b", "a b"],
      ["  a -- x\nb  ", "a b"],
    ]) {
      assert.equal(normalizeSql(input!), want, JSON.stringify(input));
    }
    const schema = canonicalSchema();
    for (const name of ["nodes", "versions_immutable", "live_nodes"]) assert.ok(schema.has(name), name);
  });

  it("compare format versions by number", () => {
    for (const [a, b, sign] of [
      ["1.0", "1.0", 0],
      ["1.0", "1", 0],
      ["1.2", "1.10", -1],
      ["99999999999999999999", "1.0", 1],
      ["01.0", "1.0", 0],
    ] as const) {
      assert.equal(Math.sign(compareVersions(a, b)), sign, `${a} ${b}`);
    }
  });

  it("increment the last number of a version string", () => {
    for (const [a, b] of [
      ["1", "2"],
      ["9", "10"],
      ["1.2.99", "1.2.100"],
      ["99999999999999999999", "100000000000000000000"],
    ]) {
      assert.equal(incrementLabel(a!), b);
    }
  });

  it("decode text for people with one U+FFFD per maximal subpart", () => {
    const r = "�";
    for (const [input, want] of [
      [[0xff], r],
      [[0xe2, 0x82, 0x41], `${r}A`],
      [[0xf0, 0x9f, 0x98], r],
      [[0xed, 0xa0, 0x80], r + r + r],
      [[0xc0, 0xaf], r + r],
      [[0xf4, 0x90, 0x80, 0x80], r + r + r + r],
      [[0x61, 0x80, 0x62], `a${r}b`],
      [[0xe0, 0x80, 0x80], r + r + r],
      [[0xf0, 0x9f, 0x98, 0x80, 0xff], `\u{1F600}${r}`],
      [[...Buffer.from("ok ✓")], "ok ✓"],
      [[], ""],
    ] as const) {
      assert.equal(decodeUtf8Lossy(Uint8Array.from(input)), want, String(input));
    }
  });
});

/** Rust's test generator: an LCG of 64 bits. */
class Rng {
  #s: bigint;
  constructor(seed: number) {
    this.#s = BigInt(seed);
  }
  next(n: number): number {
    this.#s = (this.#s * 6364136223846793005n + 1442695040888963407n) & 0xffffffffffffffffn;
    return Number((this.#s >> 33n) % BigInt(n));
  }
}

describe("walks up chains of parents", () => {
  it("end where the loop with fuel ends, also with cycles and missing nodes", () => {
    const rng = new Rng(3);
    for (let round = 0; round < 400; round++) {
      const count = 1 + rng.next(round % 10 === 0 ? 300 : 30);
      const parents = new Map<string, string | null>();
      for (let k = 0; k < count; k++) {
        const choice = rng.next(6);
        const p =
          choice === 0 ? null : choice === 1 ? `n${rng.next(count + 3)}` : k > 0 ? `n${k - 1}` : `n${rng.next(count)}`;
        parents.set(`n${k}`, p);
      }
      const skipped = new Set<string>();
      for (let k = 0; k < count; k++) if (rng.next(4) !== 0) skipped.add(`n${k}`);
      const fuel = skipped.size + rng.next(5);
      const parent = (x: string): string | null => parents.get(x) ?? null;
      const skip = (x: string): boolean => skipped.has(x);
      const walk = new SkipWalk(parent, skip, fuel);
      for (let k = count + 2; k >= 0; k--) {
        let p: string | null = `n${k}`;
        let f = fuel;
        while (p !== null && skip(p) && f > 0) {
          p = parent(p);
          f--;
        }
        assert.equal(walk.end(`n${k}`), p, `round ${round}, start ${k}`);
      }
      assert.equal(walk.end(null), null);
    }
  });

  it("with budgets keep what full walks keep", () => {
    const rng = new Rng(5);
    for (let round = 0; round < 300; round++) {
      const count = 1 + rng.next(60);
      const up = new Map<string, string | null>();
      for (let k = 0; k < count; k++)
        up.set(`n${k}`, rng.next(5) === 0 ? `n${rng.next(count)}` : k > 0 ? `n${k - 1}` : null);
      const step = (x: string): string | null => up.get(x)!;
      const b = new Budgets();
      const fast = new Set<string>();
      const slow = new Set<string>();
      for (let i = rng.next(20); i > 0; i--) {
        const start = `n${rng.next(count)}`;
        const steps = rng.next(count + 2);
        b.walk(start, steps, step, (x) => fast.add(x));
        let x: string | null = start;
        for (let s = 0; s < steps && x !== null; s++) {
          slow.add(x);
          x = step(x);
        }
      }
      assert.deepEqual([...fast].sort(), [...slow].sort(), `round ${round}`);
    }
  });

  it("prune many tips under a long chain in the trash quickly", () => {
    const m = 8000;
    const links = new Map<string, { parent: string | null; deleted: boolean }>([
      ["v0", { parent: null, deleted: false }],
    ]);
    for (let k = 1; k <= m; k++) links.set(`v${k}`, { parent: `v${k - 1}`, deleted: true });
    for (let k = 0; k < m; k++) links.set(`t${k}`, { parent: `v${m}`, deleted: false });
    const started = Date.now();
    const kept = keptVersions(links, 1, "t0");
    assert.ok(Date.now() - started < 2000, `took ${Date.now() - started} ms`);
    // every tip and the version at the top
    assert.equal(kept.size, m + 1);
    assert.ok(kept.has("v0"));
  });
});
