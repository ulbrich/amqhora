// Cases where this library once differed from Go's, found by running the same
// damaged files, statements and arguments through both: a stray chunk of
// empty content, integers beyond 2^53 in a damaged file, and double-quoted
// strings in the statements of a write callback.

import assert from "node:assert/strict";
import { copyFileSync, existsSync } from "node:fs";
import { join } from "node:path";
import { describe, it } from "node:test";
import { Container, Id } from "../src/index.ts";
import { createForTesting, openForTesting } from "../src/testing.ts";
import { rawSql } from "./raw.ts";
import { bytes, codeOf, tempDir, text } from "./helpers.ts";

const dir = tempDir();
let n = 0;
const newPath = (): string => join(dir, `p${++n}.amqhora`);
const cheap = { argon2: { memoryKiB: 8, passes: 1 } };

/** A container with a file "f" of 100 bytes in chunks of 16, closed; its path and the file's blob hash in hex. */
function fixture(): { path: string; f: Id; hash: string } {
  const path = newPath();
  const c = Container.create(path, { chunkSize: 16 });
  const f = c.createFile(Id.root, "f", { content: new Uint8Array(100).fill(7) });
  const hash = c.version(c.node(f).head!).hash;
  c.close();
  return { path, f, hash };
}

describe("empty content", () => {
  it("is damaged with a chunk, for every way of reading it", () => {
    const path = newPath();
    const c = Container.create(path);
    const e = c.createFile(Id.root, "e", { content: new Uint8Array() });
    const hash = c.version(c.node(e).head!).hash;
    c.close();
    rawSql(path, `INSERT INTO blob_chunks VALUES (x'${hash}', 0, 1, x'00')`);
    const d = Container.open(path);
    try {
      assert.equal(
        codeOf(() => d.read(e)),
        "CORRUPT",
      );
      assert.equal(
        codeOf(() => d.openReader(e).readAll()),
        "CORRUPT",
      );
      assert.deepEqual(
        d.maintenance.check({ content: true }).map((p) => p.kind),
        ["damaged_content"],
      );
    } finally {
      d.close();
    }
  });

  it("hands out its hash check like any other content", () => {
    const c = Container.create(newPath());
    try {
      const e = c.createFile(Id.root, "e", { content: new Uint8Array() });
      const check = c.openReader(e).takeCheck();
      assert.ok(check !== null);
      check.finish();
    } finally {
      c.close();
    }
  });

  it("reads an empty range through the chunk it lies in", () => {
    const { path, f, hash } = fixture();
    rawSql(path, `DELETE FROM blob_chunks WHERE blob_hash = x'${hash}' AND seq = 0`);
    const c = Container.open(path);
    try {
      assert.equal(
        codeOf(() => c.openReader(f, { start: 5, end: 5 }).readAll()),
        "CORRUPT",
      );
      assert.equal(c.openReader(f, { start: 40, end: 40 }).readAll().length, 0);
    } finally {
      c.close();
    }
  });
});

describe("integers beyond 2^53 in a damaged file", () => {
  it("are a missing chunk, not a failure of the reader", () => {
    const { path, f, hash } = fixture();
    rawSql(path, `INSERT INTO blob_chunks VALUES (x'${hash}', 4611686018427387904, 1, x'07')`);
    const c = Container.open(path);
    try {
      assert.deepEqual(c.maintenance.check({ content: true }), [
        { kind: "damaged_content", detail: `blob ${hash}: chunk 7 is missing` },
      ]);
      assert.equal(
        codeOf(() => c.read(f)),
        "CORRUPT",
      );
      assert.equal(
        codeOf(() => c.openReader(f).readAll()),
        "CORRUPT",
      );
    } finally {
      c.close();
    }
  });

  it("show in check as SQLite holds them", () => {
    const { path, hash } = fixture();
    rawSql(path, `UPDATE blobs SET size = 9007199254740993 WHERE hash = x'${hash}'`);
    const c = Container.open(path);
    try {
      assert.deepEqual(c.maintenance.check({ content: true }), [
        { kind: "damaged_content", detail: `blob ${hash}: the chunks hold 100 bytes, not 9007199254740993` },
      ]);
    } finally {
      c.close();
    }
  });

  it("read as the nearest number elsewhere", () => {
    const { path, f } = fixture();
    const png = "89504e470d0a1a0a0000000d494844520000001000000010080600000000000000";
    rawSql(
      path,
      `INSERT INTO previews VALUES (4611686018427387904, x'${f.hex}', 16, 'image/png', NULL, x'${png}', ` +
        "4611686018427387904)",
    );
    const c = Container.open(path);
    try {
      const [p] = c.previews.all(f);
      assert.equal(p!.createdAt, 4611686018427387904);
      assert.equal(p!.maxPx, 16);
    } finally {
      c.close();
    }
  });
});

describe("a merge with a sealed name in a copy without keys", () => {
  it("is LOCKED (Go's merge fails at a nil key here)", () => {
    const { path } = fixture();
    const other = join(dir, "other.amqhora");
    copyFileSync(path, other);
    const o = Container.open(other);
    const f = o.nodeAt("f").id;
    o.close();
    rawSql(other, `UPDATE nodes SET name = x'61', name_mac = zeroblob(32) WHERE id = x'${f.hex}'`);
    const a = Container.open(path);
    const b = Container.open(other, { readOnly: true });
    try {
      assert.equal(
        codeOf(() => a.merge(b)),
        "LOCKED",
      );
    } finally {
      b.close();
      a.close();
    }
  });
});

describe("double-quoted text in a write callback", () => {
  it("is a string where no column has the name, as in SQLite's default build", () => {
    const c = createForTesting(newPath(), cheap);
    const app = c.openAppConnection();
    try {
      app.exec('CREATE TABLE x_app (a, b); INSERT INTO x_app VALUES ("app", 1)');
      const f = c.createFile(Id.root, "f");
      c.write(f, bytes("x"), {
        transaction: (tx) => assert.equal(tx.execute('INSERT INTO "x_app" VALUES ("a;b", 2)'), 1),
      });
      const rows = app.prepare("SELECT a FROM x_app ORDER BY b").all();
      assert.deepEqual(
        rows.map((r) => r.a),
        ["app", "a;b"],
      );
      assert.equal(text(c.read(f)), "x");
    } finally {
      app.close();
      c.close();
    }
  });

  it("is a string in the app's connection too, and the file opens again", () => {
    const path = newPath();
    const made = createForTesting(path, cheap);
    const app = made.openAppConnection();
    app.exec('CREATE TABLE x_q (a DEFAULT "x", b CHECK (b <> "y"))');
    app.close();
    made.close();
    const c = openForTesting(path, cheap);
    try {
      const f = c.createFile(Id.root, "f");
      c.write(f, bytes("x"), { transaction: (tx) => tx.execute("INSERT INTO x_q (b) VALUES (1)") });
      assert.deepEqual(c.maintenance.check(), [{ kind: "unregistered_extension_table", detail: "table x_q" }]);
    } finally {
      c.close();
    }
  });
});

describe("an export of damaged content", () => {
  const damages: [string, (hash: string) => string][] = [
    ["a chunk too many", (h) => `INSERT INTO blob_chunks VALUES (x'${h}', 7, 1, x'07')`],
    ["a size too small", (h) => `UPDATE blobs SET size = 99 WHERE hash = x'${h}'`],
    ["a negative size", (h) => `PRAGMA ignore_check_constraints = ON; UPDATE blobs SET size = -1 WHERE hash = x'${h}'`],
    [
      "a longer chunk",
      (h) =>
        `UPDATE blob_chunks SET size = 17, data = CAST(data || x'07' AS BLOB) WHERE blob_hash = x'${h}' AND seq = 0`,
    ],
  ];
  for (const [what, damage] of damages) {
    it(`is CORRUPT in every format with ${what}, and leaves nothing behind`, () => {
      const { path, hash } = fixture();
      rawSql(path, damage(hash));
      // read-only: on a read-only connection SQLite's quick_check skips CHECK constraints, so the file
      // with a negative size (a broken one) opens, in Go too
      const c = Container.open(path, { readOnly: true });
      try {
        for (const format of ["zip", "sqlar", "folder"] as const) {
          const target = join(dir, `export-${++n}`);
          assert.equal(
            codeOf(() => c.exportTo(target, format)),
            "CORRUPT",
            format,
          );
          assert.equal(existsSync(target), false, format);
        }
      } finally {
        c.close();
      }
    });
  }

  it("is CORRUPT for empty content with a chunk", () => {
    const path = newPath();
    const c = Container.create(path);
    const e = c.createFile(Id.root, "e", { content: new Uint8Array() });
    const hash = c.version(c.node(e).head!).hash;
    c.close();
    rawSql(path, `INSERT INTO blob_chunks VALUES (x'${hash}', 0, 1, x'00')`);
    const d = Container.open(path);
    try {
      for (const format of ["zip", "sqlar", "folder"] as const) {
        assert.equal(
          codeOf(() => d.exportTo(join(dir, `export-${++n}`), format)),
          "CORRUPT",
          format,
        );
      }
    } finally {
      d.close();
    }
  });
});
