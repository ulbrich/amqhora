// Creating, opening and closing containers, the file they leave, and what
// the conformance tests cannot reach: damaged and foreign files, read-only
// opening, closed containers, IDs, names and properties.

import assert from "node:assert/strict";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, it } from "node:test";
import {
  ClosedError,
  Container,
  Id,
  InvalidArgumentError,
  isValidMediaType,
  isValidName,
  memory,
  Uuidv7Source,
} from "../src/index.ts";
import { createForTesting } from "../src/testing.ts";
import { bytes, codeOf, dbOf, tempDir } from "./helpers.ts";

const dir = tempDir();
let n = 0;
const newPath = (): string => join(dir, `c${++n}.amqhora`);

/** A plain connection to a file, as another program would open it. */
function plainDb(path: string): DatabaseSync {
  return new DatabaseSync(path, { enableForeignKeyConstraints: false, defensive: false });
}

describe("the file", () => {
  it("has the header, the journal mode and the auto-vacuum of the format (R1, R5, R6)", () => {
    const path = newPath();
    const c = Container.create(path);
    c.close();
    const head = readFileSync(path).subarray(68, 72);
    assert.equal(head.toString("latin1"), "AMQ1");
    const db = plainDb(path);
    try {
      assert.equal(db.prepare("PRAGMA user_version").get()!.user_version, 1);
      assert.equal(db.prepare("PRAGMA journal_mode").get()!.journal_mode, "delete");
      assert.equal(db.prepare("PRAGMA auto_vacuum").get()!.auto_vacuum, 2);
    } finally {
      db.close();
    }
    assert.ok(!existsSync(`${path}-wal`) && !existsSync(`${path}-journal`));
  });

  it("keeps the tree and the info when opened again", () => {
    const path = newPath();
    const c = Container.create(path, { chunkSize: 1000, createdBy: "Test 1.0", documentType: "application/x-test" });
    const docs = c.createFolder(Id.root, "Docs");
    const file = c.createFile(docs, "a.txt", { content: bytes("hello") });
    const info = c.info;
    c.close();
    const d = Container.open(path);
    try {
      assert.deepEqual(d.info, info);
      assert.equal(d.info.chunkSize, 1000);
      assert.equal(d.info.createdBy, "Test 1.0");
      assert.equal(d.info.documentType, "application/x-test");
      assert.equal(d.pathOf(file), "Docs/a.txt");
      assert.deepEqual(Buffer.from(d.read(file)!), Buffer.from("hello"));
    } finally {
      d.close();
    }
  });

  it("is not made over an existing file, and a failed create leaves nothing", () => {
    const path = newPath();
    writeFileSync(path, "x");
    assert.throws(() => Container.create(path), { code: "EEXIST" });
    assert.equal(readFileSync(path, "utf8"), "x");
    const other = newPath();
    assert.throws(() => Container.create(other, { chunkSize: 0 }), InvalidArgumentError);
    assert.throws(() => Container.create(other, { documentType: "not a media type" }), InvalidArgumentError);
    assert.throws(() => Container.create(other, { createdBy: "x".repeat(1025) }), InvalidArgumentError);
    assert.ok(!existsSync(other));
  });

  it("refuses an Argon2id cost outside what every reader accepts", () => {
    for (const argon2 of [
      { memoryKiB: 7, passes: 1 },
      { memoryKiB: (1 << 20) + 1, passes: 1 },
      { memoryKiB: 8, passes: 0 },
      { memoryKiB: 8, passes: 17 },
    ]) {
      assert.throws(() => createForTesting(memory, { argon2 }), InvalidArgumentError);
    }
  });
});

describe("opening", () => {
  it("fails for a missing file with the file system's error", () => {
    assert.throws(() => Container.open(join(dir, "missing.amqhora")), { code: "ENOENT" });
  });

  it("finds that a directory, an empty file, text and an ordinary database are not containers", () => {
    const sub = join(dir, "a-directory");
    mkdirSync(sub);
    assert.equal(
      codeOf(() => Container.open(sub)),
      "NOT_A_CONTAINER",
    );
    const empty = newPath();
    writeFileSync(empty, "");
    assert.equal(
      codeOf(() => Container.open(empty)),
      "NOT_A_CONTAINER",
    );
    const textFile = newPath();
    writeFileSync(textFile, "this is not a database file, ".repeat(40));
    assert.equal(
      codeOf(() => Container.open(textFile)),
      "NOT_A_CONTAINER",
    );
    const ordinary = newPath();
    const db = new DatabaseSync(ordinary);
    db.exec("CREATE TABLE t (x)");
    db.close();
    assert.equal(
      codeOf(() => Container.open(ordinary)),
      "NOT_A_CONTAINER",
    );
  });

  it("needs a newer library for a newer schema or min_reader_version", () => {
    const newer = newPath();
    Container.create(newer).close();
    let db = plainDb(newer);
    db.exec("PRAGMA user_version = 2");
    db.close();
    assert.equal(
      codeOf(() => Container.open(newer)),
      "UNSUPPORTED_VERSION",
    );
    const reader = newPath();
    Container.create(reader).close();
    db = plainDb(reader);
    db.exec("UPDATE meta SET value = '1.10' WHERE key = 'min_reader_version'");
    db.close();
    assert.equal(
      codeOf(() => Container.open(reader)),
      "UNSUPPORTED_VERSION",
    );
  });

  it("refuses foreign triggers and views, and accepts extension tables (R9, R12)", () => {
    for (const [sql, expect] of [
      ["CREATE VIEW v AS SELECT 1", "NOT_A_CONTAINER"],
      ["CREATE TRIGGER t AFTER INSERT ON meta BEGIN SELECT 1; END", "NOT_A_CONTAINER"],
      ["CREATE TABLE other (x)", "NOT_A_CONTAINER"],
      ["CREATE INDEX extra ON nodes(name)", "NOT_A_CONTAINER"],
      [
        "CREATE TABLE x_app (id INTEGER PRIMARY KEY AUTOINCREMENT, node BLOB REFERENCES nodes(id) ON DELETE CASCADE)",
        "ok",
      ],
      ["CREATE TABLE cache_thumbs (x); CREATE INDEX cache_thumbs_x ON cache_thumbs(x)", "ok"],
      ["DROP INDEX nodes_parent; DROP INDEX nodes_head; DROP INDEX tombstones_version", "ok"],
      ["DROP INDEX versions_blob", "NOT_A_CONTAINER"],
    ] as const) {
      const path = newPath();
      Container.create(path).close();
      const db = plainDb(path);
      db.exec(sql);
      db.close();
      assert.equal(
        codeOf(() => Container.open(path).close()),
        expect,
        sql,
      );
    }
  });

  it("finds damage: a broken CHECK constraint is CORRUPT", () => {
    const path = newPath();
    Container.create(path).close();
    const db = plainDb(path);
    db.exec("PRAGMA ignore_check_constraints = ON; UPDATE nodes SET is_writable = 7");
    db.close();
    assert.equal(
      codeOf(() => Container.open(path)),
      "CORRUPT",
    );
  });

  it("finds damaged meta: not a container", () => {
    for (const sql of [
      "UPDATE meta SET value = 'other' WHERE key = 'format'",
      "UPDATE meta SET value = '+5' WHERE key = 'chunk_size'",
      "UPDATE meta SET value = '0' WHERE key = 'chunk_size'",
      "UPDATE meta SET value = '9000000000000000' WHERE key = 'created_at'",
      "UPDATE meta SET value = 'x' WHERE key = 'container_id'",
      "UPDATE meta SET value = CAST(x'ff' AS TEXT) WHERE key = 'created_by'",
      "DELETE FROM meta WHERE key = 'format_version'",
    ]) {
      const path = newPath();
      Container.create(path).close();
      const db = plainDb(path);
      db.exec(sql);
      db.close();
      assert.equal(
        codeOf(() => Container.open(path)),
        "NOT_A_CONTAINER",
        sql,
      );
    }
  });
});

describe("read-only opening", () => {
  it("fails every write with SQLite's read-only error and never writes the file", () => {
    const path = newPath();
    const c = Container.create(path);
    const file = c.createFile(Id.root, "a.txt", { content: bytes("abc") });
    c.close();
    const before = readFileSync(path);
    const r = Container.open(path, { readOnly: true });
    try {
      assert.deepEqual(Buffer.from(r.read(file)!), Buffer.from("abc"));
      assert.throws(() => r.createFolder(Id.root, "x"), /readonly/);
      assert.throws(() => r.write(file, bytes("new")), /readonly/);
      assert.throws(() => r.properties.set("k", "v"), /readonly/);
      let read = false;
      assert.throws(
        () =>
          r.write(
            file,
            (function* () {
              read = true;
              yield bytes("x");
            })(),
          ),
        /readonly/,
      );
      assert.equal(read, false, "the source was read");
    } finally {
      r.close();
    }
    assert.deepEqual(readFileSync(path), before);
  });
});

describe("a closed container", () => {
  it("closes once and then throws ClosedError", () => {
    const c = Container.create(memory);
    c.close();
    c.close();
    assert.throws(() => c.root, ClosedError);
    assert.throws(() => c.createFolder(Id.root, "x"), ClosedError);
    assert.throws(() => c.properties.set("k", "v"), ClosedError);
    assert.equal(c.isClosed, true);
  });
});

describe("a closed container", () => {
  it("fails every call with ClosedError, also of a reader and of a streamed write", async () => {
    const c = Container.create(memory);
    const f = c.createFile(Id.root, "f", { content: bytes("x"), mediaType: "text/plain" });
    const r = c.openReader(f);
    c.close();
    const never = (function* () {
      throw new Error("never read");
    })();
    const calls: [string, () => unknown][] = [
      ["root", () => c.root],
      ["node", () => c.node(f)],
      ["children", () => c.children(Id.root)],
      ["createFile", () => c.createFile(Id.root, "g")],
      ["rename", () => c.rename(f, "h")],
      ["write", () => c.write(f, bytes("y"))],
      ["streamed write", () => c.write(f, never)],
      ["read", () => c.read(f)],
      ["openReader", () => c.openReader(f)],
      ["version", () => c.version(f)],
      ["properties", () => c.properties.all()],
      ["addPassword", () => c.encryption.addPassword("pw")],
      ["unlock", () => c.encryption.unlock("pw")],
      ["keys", () => c.encryption.keys()],
      ["search", () => c.search.query("x", 1)],
      ["readTransaction", () => c.readTransaction(() => 1)],
      ["reader", () => r.nextChunk()],
    ];
    for (const [name, call] of calls) {
      assert.throws(call, ClosedError, name);
    }
    await assert.rejects(c.writeFrom(f, [bytes("y")]), ClosedError);
    await assert.rejects(c.createFileFrom(Id.root, "g", [bytes("y")]), ClosedError);
  });
});

describe("the connection", () => {
  it("has the settings of R3, R4 and R10", () => {
    const c = Container.create(memory);
    try {
      const db = dbOf(c);
      assert.equal(db.value("PRAGMA foreign_keys"), 1);
      assert.equal(db.value("PRAGMA trusted_schema"), 0);
      assert.equal(db.value("PRAGMA secure_delete"), 1);
      // defensive: writable_schema cannot be turned on
      db.exec("PRAGMA writable_schema = ON");
      assert.equal(db.value("PRAGMA writable_schema"), 0);
      assert.throws(() => db.exec("UPDATE sqlite_schema SET sql = sql WHERE name = 'nodes'"));
      // the limits: a value over 256 MiB and a statement over 1 MiB are refused
      assert.throws(() => db.value("SELECT zeroblob(268435457)"), /too big/);
      assert.throws(() => db.value(`SELECT '${"x".repeat(1 << 20)}'`), /too big|too long/);
    } finally {
      c.close();
    }
  });
});

describe("IDs", () => {
  it("parse in their forms and print as UUIDs", () => {
    const id = Id.parse("0189ABCD-0000-7000-8000-000000000001");
    assert.equal(id.hex, "0189abcd000070008000000000000001");
    assert.equal(id.toString(), "0189abcd-0000-7000-8000-000000000001");
    assert.ok(Id.parse(id.hex).equals(id));
    for (const bad of [
      "",
      "xyz",
      "0189abcd00007000800000000000000",
      "0189abcd-0000-7000-8000-00000000000g",
      "0189abcd0-000-7000-8000-000000000001",
    ]) {
      assert.throws(() => Id.parse(bad), InvalidArgumentError, bad);
    }
    assert.ok(Id.root.isRoot);
  });

  it("are UUIDv7 that only grow, also within a millisecond and when the clock goes back", () => {
    let ms = 1_700_000_000_000;
    const source = new Uuidv7Source({ now: () => ms });
    let last = source.nextId();
    for (let i = 0; i < 1000; i++) {
      if (i === 500) ms -= 10_000;
      const id = source.nextId();
      assert.ok(id.compare(last) > 0);
      assert.equal(id.raw[6]! >> 4, 7);
      assert.equal(id.raw[8]! >> 6, 2);
      last = id;
    }
  });
});

describe("names and media types", () => {
  it("allow 1 to 255 bytes without /, control characters, . and ..", () => {
    for (const name of ["a", "Avatar.png", "x".repeat(255), "ü".repeat(127), "﻿bom", " leading space", "CON", "a\\b"]) {
      assert.ok(isValidName(name), name);
    }
    for (const name of [
      "",
      ".",
      "..",
      "a/b",
      "a\u0000",
      "a\u001f",
      "a\u007f",
      "x".repeat(256),
      "ü".repeat(128),
      "a\ud800",
    ]) {
      assert.ok(!isValidName(name), JSON.stringify(name));
    }
  });

  it("allow media types like text/plain; charset=utf-8", () => {
    for (const t of ["text/plain", "text/plain; charset=utf-8", "application/vnd.example+json", "a/b"]) {
      assert.ok(isValidMediaType(t), t);
    }
    for (const t of [
      "",
      "text",
      "/plain",
      "text/",
      "text/pl ain",
      "tëxt/plain",
      "text/plain;\u0001",
      "a/b/c",
      `a/${"b".repeat(254)}`,
    ]) {
      assert.ok(!isValidMediaType(t), t);
    }
  });
});

describe("app properties", () => {
  it("set, replace, list and remove", () => {
    const c = Container.create(memory);
    try {
      c.properties.set("title", "One");
      c.properties.set("title", "Two");
      c.properties.set("ü", "");
      assert.equal(c.properties.get("title"), "Two");
      assert.equal(c.properties.get("missing"), undefined);
      assert.deepEqual(
        c.properties.all(),
        new Map([
          ["title", "Two"],
          ["ü", ""],
        ]),
      );
      c.properties.remove("title");
      c.properties.remove("title");
      assert.equal(c.properties.get("title"), undefined);
      assert.equal(
        codeOf(() => c.properties.set("", "v")),
        "INVALID_PROPERTY",
      );
      assert.equal(
        codeOf(() => c.properties.set("k".repeat(256), "v")),
        "INVALID_PROPERTY",
      );
      assert.equal(
        codeOf(() => c.properties.set("k", "v".repeat(65537))),
        "INVALID_PROPERTY",
      );
      assert.equal(
        codeOf(() => c.properties.set("k", "\ud800")),
        "INVALID_PROPERTY",
      );
    } finally {
      c.close();
    }
  });
});

describe("the tree", () => {
  it("finds nodes by path, sorts children by bytes and gives paths", () => {
    const c = Container.create(memory);
    try {
      const docs = c.createFolder(Id.root, "Docs");
      const b = c.createFile(docs, "b");
      const upper = c.createFile(docs, "B");
      const emoji = c.createFile(docs, "\u{1F600}");
      const private_ = c.createFile(docs, "");
      assert.deepEqual(
        c.children(docs).map((x) => x.name),
        ["B", "b", "", "\u{1F600}"],
      );
      assert.ok(c.nodeAt("/Docs//b").id.equals(b));
      assert.ok(c.nodeAt("").id.equals(Id.root));
      assert.equal(c.pathOf(upper), "Docs/B");
      assert.equal(c.pathOf(Id.root), "");
      assert.equal(
        codeOf(() => c.nodeAt("Docs/c")),
        "NOT_FOUND",
      );
      c.trash.delete(docs);
      assert.ok(c.trash.contains(emoji));
      assert.equal(
        codeOf(() => c.nodeAt("Docs")),
        "NOT_FOUND",
      );
      assert.deepEqual(c.children(Id.root), []);
      assert.equal(c.children(Id.root, { includeDeleted: true }).length, 1);
      assert.equal(c.role(private_), null);
    } finally {
      c.close();
    }
  });

  it("changes nothing for an operation that would change nothing", () => {
    const c = Container.create(memory);
    try {
      const docs = c.createFolder(Id.root, "Docs");
      const file = c.createFile(docs, "a");
      const before = c.node(file);
      c.rename(file, "a");
      c.move(file, docs);
      c.moveAs(file, docs, "a");
      c.setWritable(file, true);
      c.setDeletable(file, true);
      c.setKeepCopies(file, 3);
      assert.deepEqual(c.node(file), before);
    } finally {
      c.close();
    }
  });

  it("counts changes with wrapping, also in SQL", () => {
    const c = Container.create(memory);
    try {
      const file = c.createFile(Id.root, "a");
      dbOf(c).run("UPDATE nodes SET change_count = 9223372036854775807 WHERE id = ?", file.raw);
      assert.equal(c.node(file).changeCount, 9223372036854775807n);
      c.rename(file, "b");
      assert.equal(c.node(file).changeCount, -9223372036854775808n);
      c.moveAs(file, Id.root, "c");
      assert.equal(c.node(file).changeCount, -9223372036854775807n);
    } finally {
      c.close();
    }
  });

  it("reports a damaged chain of parents that loops as CORRUPT", () => {
    const c = Container.create(memory);
    try {
      const a = c.createFolder(Id.root, "a");
      const b = c.createFolder(a, "b");
      const db = dbOf(c);
      db.exec("PRAGMA foreign_keys = OFF; DROP TRIGGER nodes_parent_update");
      db.run("UPDATE nodes SET parent_id = ? WHERE id = ?", b.raw, a.raw);
      assert.equal(
        codeOf(() => c.pathOf(b)),
        "CORRUPT",
      );
    } finally {
      c.close();
    }
  });

  it("reads stored text that is not UTF-8 as CORRUPT", () => {
    const c = Container.create(memory);
    try {
      const file = c.createFile(Id.root, "a");
      const db = dbOf(c);
      db.run("UPDATE nodes SET name = CAST(x'61ff' AS TEXT) WHERE id = ?", file.raw);
      assert.equal(
        codeOf(() => c.node(file)),
        "CORRUPT",
      );
      db.run("UPDATE nodes SET name = 'a', role = CAST(x'ff' AS TEXT) WHERE id = ?", file.raw);
      assert.equal(c.node(file).name, "a");
      assert.equal(
        codeOf(() => c.role(file)),
        "CORRUPT",
      );
      db.run("UPDATE nodes SET role = '﻿main' WHERE id = ?", file.raw);
      assert.equal(c.role(file), "﻿main");
      db.run("INSERT INTO container_properties VALUES ('k', CAST(x'c3' AS TEXT))");
      assert.equal(
        codeOf(() => c.properties.get("k")),
        "CORRUPT",
      );
    } finally {
      c.close();
    }
  });
});
