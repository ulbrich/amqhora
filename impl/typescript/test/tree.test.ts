// The tree and IDs beyond the conformance tests: paths, node fields, the
// subject of errors, IDs used once, a leading byte order mark, roles, and
// the forms and order of IDs (Go's container_test.go, id_internal_test.go,
// sources_internal_test.go; Rust's tests/container.rs and src/id.rs).

import assert from "node:assert/strict";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, it } from "node:test";
import {
  AmqhoraError,
  Container,
  Id,
  type IdSource,
  InvalidArgumentError,
  isValidName,
  memory,
  Uuidv7Source,
} from "../src/index.ts";
import { createForTesting } from "../src/testing.ts";
import { codeOf, tempDir } from "./helpers.ts";

const dir = tempDir();
let n = 0;

function withContainer(f: (c: Container) => void): void {
  const c = Container.create(memory);
  try {
    f(c);
  } finally {
    c.close();
  }
}

function errorOf(run: () => unknown): AmqhoraError {
  try {
    run();
  } catch (e) {
    if (e instanceof AmqhoraError) return e;
    throw e;
  }
  assert.fail("no error");
}

describe("the tree", () => {
  it("finds nodes by path, also with slashes around it, and not in the trash", () =>
    withContainer((c) => {
      const docs = c.createFolder(Id.root, "Docs");
      const readme = c.createFile(docs, "readme.md");
      for (const path of ["Docs/readme.md", "/Docs/readme.md/"]) assert.ok(c.nodeAt(path).id.equals(readme), path);
      assert.equal(c.nodeAt("").kind, "root");
      assert.equal(c.pathOf(readme), "Docs/readme.md");
      c.trash.delete(docs);
      assert.equal(
        codeOf(() => c.nodeAt("Docs/readme.md")),
        "NOT_FOUND",
      );
      assert.ok(c.trash.contains(readme));
      const all = c.children(Id.root, { includeDeleted: true });
      assert.equal(all.length, 1);
      assert.notEqual(all[0]!.deletedAt, null);
    }));

  it("gives the fields of a node", () =>
    withContainer((c) => {
      const docs = c.node(c.createFolder(Id.root, "Docs"));
      assert.equal(docs.kind, "folder");
      assert.equal(docs.deletedAt, null);
      assert.ok(docs.parent!.equals(Id.root));
      assert.equal(docs.keepCopies, 0, "a folder keeps no copies");
      assert.equal(docs.changeCount, 0n);
      assert.equal(docs.head, null);
      const file = c.node(c.createFile(Id.root, "a"));
      assert.equal(file.keepCopies, 3);
      assert.equal(c.root.kind, "root");
      assert.equal(c.root.parent, null);
      assert.equal(c.root.name, "");
      assert.equal(
        codeOf(() => c.node(Id.parse("ffffffffffffffffffffffffffffffff"))),
        "NOT_FOUND",
      );
    }));

  it("names nodes in errors by ID, never by name, and starts the message with the code", () =>
    withContainer((c) => {
      const docs = c.createFolder(Id.root, "Docs");
      c.createFile(docs, "secret name");
      const e = errorOf(() => c.createFile(docs, "secret name"));
      assert.equal(e.code, "NAME_TAKEN");
      assert.ok(e.message.startsWith("NAME_TAKEN"), e.message);
      assert.ok(!e.message.includes("secret name") && e.message.includes(docs.toString()), e.message);
      const missing = Id.parse("00000000000000000000000000000042");
      for (const run of [() => c.rename(missing, "b"), () => c.move(docs, missing)]) {
        const m = errorOf(run);
        assert.equal(m.code, "NOT_FOUND");
        assert.ok(m.message.includes(missing.toString()), m.message);
      }
      const w = errorOf(() => c.write(docs, new Uint8Array(1), { mediaType: "text/plain" }));
      assert.equal(w.code, "NOT_A_FILE");
      assert.ok(w.message.includes(docs.toString()), w.message);
    }));

  it("moves and renames in one change with moveAs", () =>
    withContainer((c) => {
      const a = c.createFolder(Id.root, "A");
      const f = c.createFile(Id.root, "f.txt");
      c.moveAs(f, a, "g.txt");
      let node = c.node(f);
      assert.ok(node.parent!.equals(a));
      assert.equal(node.name, "g.txt");
      assert.equal(node.changeCount, 1n);
      c.moveAs(f, a, "g.txt");
      node = c.node(f);
      assert.equal(node.changeCount, 1n, "the same folder and name change nothing");
      assert.equal(
        codeOf(() => c.moveAs(a, a, "B")),
        "CYCLE",
      );
      assert.equal(
        codeOf(() => c.moveAs(f, Id.root, "a/b")),
        "INVALID_NAME",
      );
    }));

  it("changes nothing and counts nothing for a head that is already current", () =>
    withContainer((c) => {
      const d = c.createFolder(Id.root, "d");
      const f = c.createFile(d, "f");
      const v = c.write(f, new Uint8Array([1]), { mediaType: "text/plain" });
      const before = c.node(f);
      c.setHead(f, v);
      c.move(f, d);
      assert.deepEqual(c.node(f), before);
      assert.equal(
        codeOf(() => c.setWritable(d, false)),
        "NOT_A_FILE",
      );
    }));

  it("uses every ID once: one taken, or of a purged node, is refused", () => {
    const same: IdSource = { nextId: () => Id.parse("0190f5e27b1c7d3e8f000123456789ab") };
    const c = createForTesting(memory, { ids: same });
    try {
      // the container's own ID is no node's
      const f = c.createFolder(Id.root, "a");
      assert.equal(
        codeOf(() => c.createFolder(Id.root, "b")),
        "ID_TAKEN",
      );
      c.trash.purge(f);
      assert.equal(
        codeOf(() => c.createFolder(Id.root, "b")),
        "HARD_DELETED",
      );
    } finally {
      c.close();
    }
  });

  it("keeps a leading byte order mark as part of a text", () =>
    withContainer((c) => {
      const bom = "﻿";
      const marked = c.createFile(Id.root, `${bom}plain`);
      const plain = c.createFile(Id.root, "plain");
      assert.equal(c.node(marked).name, `${bom}plain`);
      assert.ok(c.nodeAt(`${bom}plain`).id.equals(marked));
      assert.ok(c.nodeAt("plain").id.equals(plain));
      assert.equal(c.pathOf(marked), `${bom}plain`);
      assert.deepEqual(
        c.children(Id.root).map((x) => x.name),
        ["plain", `${bom}plain`],
      );
      assert.equal(
        codeOf(() => c.rename(plain, `${bom}plain`)),
        "NAME_TAKEN",
      );
      c.properties.set(`${bom}key`, `${bom}value`);
      assert.equal(c.properties.get(`${bom}key`), `${bom}value`);
      assert.equal(c.properties.get("key"), undefined);
      const v = c.version(c.write(marked, new Uint8Array(1), { comment: `${bom}note`, author: bom }));
      assert.equal(v.comment, `${bom}note`);
      assert.equal(v.createdBy, bom);
    }));

  it("reads a node's role, which only plain SQL sets", () => {
    const path = join(dir, `role${++n}.amqhora`);
    const c = Container.create(path);
    const f = c.createFile(Id.root, "main");
    assert.equal(c.role(f), null);
    assert.equal(c.role(Id.root), null);
    c.close();
    const set = (sql: string): void => {
      const db = new DatabaseSync(path);
      db.exec(sql);
      db.close();
    };
    set("UPDATE nodes SET role = 'main-document' WHERE name = 'main'");
    let r = Container.open(path);
    try {
      assert.equal(r.role(f), "main-document");
      assert.equal(
        codeOf(() => r.role(Id.fromBytes(new Uint8Array(16).fill(9)))),
        "NOT_FOUND",
      );
    } finally {
      r.close();
    }
    // nodes is STRICT: only text or NULL, but the text need not be UTF-8
    set("UPDATE nodes SET role = CAST(x'ff' AS TEXT) WHERE name = 'main'");
    r = Container.open(path);
    try {
      assert.equal(
        codeOf(() => r.role(f)),
        "CORRUPT",
      );
      assert.equal(r.role(Id.root), null);
    } finally {
      r.close();
    }
  });

  it("allows the names of the format", () => {
    for (const [name, want] of [
      ["Ünïcödé ✓", true],
      ["ä".repeat(127), true],
      ["ä".repeat(128), false],
      ["tab\there", false],
      ["del\x7f", false],
      ["...", true],
    ] as const) {
      assert.equal(isValidName(name), want, name);
    }
  });
});

describe("readTransaction", () => {
  it("reads in one transaction, refuses writes and async bodies, and nests", () =>
    withContainer((c) => {
      const f = c.createFile(Id.root, "a", { content: new Uint8Array([1]) });
      const [node, children] = c.readTransaction(() => [c.node(f), c.readTransaction(() => c.children(Id.root))]);
      assert.ok(node.id.equals(f));
      assert.equal(children.length, 1);
      assert.throws(() => c.readTransaction(() => c.createFolder(Id.root, "x")), InvalidArgumentError);
      assert.throws(() => c.readTransaction(() => c.write(f, new Uint8Array([2]))), InvalidArgumentError);
      assert.throws(() => c.readTransaction(async () => c.node(f)), InvalidArgumentError);
      assert.throws(() => c.readTransaction(() => c.close()), InvalidArgumentError);
      assert.throws(
        () =>
          c.readTransaction(() => {
            throw new Error("body");
          }),
        /body/,
      );
      // nothing of it is left: writes work again
      c.createFolder(Id.root, "x");
      assert.equal(c.versions(f).length, 1);
    }));
});

describe("IDs", () => {
  it("parse strictly", () => {
    const id = Id.parse("0123456789abcdef0123456789abcdef");
    assert.equal(id.toString(), "01234567-89ab-cdef-0123-456789abcdef");
    assert.ok(Id.parse(id.toString()).equals(id));
    for (const bad of [
      "-0123456789abcdef0123456789abcdef",
      "01-23456789abcdef0123456789abcdef",
      "0123456789abcdef",
      "0190f5e27-b1c-7d3e-8f00-0123456789ab",
      "0190f5e2_7b1c_7d3e_8f00_0123456789ab",
      " 0123456789abcdef0123456789abcdef",
      "0123456789abcdef0123456789abcde٠",
    ]) {
      assert.throws(() => Id.parse(bad), InvalidArgumentError, bad);
    }
    assert.throws(() => Id.fromBytes(new Uint8Array(15)), InvalidArgumentError);
  });

  it("are JSON text in their usual form, and copy their bytes", () => {
    const id = Id.parse("0190f5e2-7b1c-7d3e-8f00-0123456789ab");
    assert.equal(JSON.stringify({ id }), '{"id":"0190f5e2-7b1c-7d3e-8f00-0123456789ab"}');
    const raw = new Uint8Array(16).fill(1);
    const made = Id.fromBytes(raw);
    raw[0] = 2;
    const bytes = made.bytes;
    bytes[1] = 3;
    assert.equal(made.hex, "01".repeat(16));
  });

  it("are UUIDv7 of the clock's time", () => {
    const h = new Uuidv7Source({ now: () => 0x0123456789ab }).nextId().hex;
    assert.equal(h.slice(0, 12), "0123456789ab");
    assert.equal(h[12], "7");
    assert.ok("89ab".includes(h[16]!), h);
  });

  it("only grow with a clock that stands still", () => {
    const source = new Uuidv7Source({ now: () => 1 });
    let last = source.nextId();
    for (let i = 0; i < 10_000; i++) {
      const id = source.nextId();
      assert.ok(id.hex > last.hex && id.hex[12] === "7", `${id} follows ${last}`);
      last = id;
    }
  });

  it("count on into the time, and wrap at the end", () => {
    assert.equal(Id.parse("0000000000017fffbfffffffffffffff").next().hex, "00000000000270008000000000000000");
    assert.equal(Id.parse("000000000001700080000000000000ff").next().hex, "00000000000170008000000000000100");
    assert.equal(Id.fromBytes(new Uint8Array(16).fill(0xff)).next().hex, "000000000000f000c000000000000000");
  });
});
