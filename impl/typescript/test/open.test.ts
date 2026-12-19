// Creating and opening beyond test/container.test.ts: what the info and the
// options record, damaged and foreign files (rules R8–R10), read-only
// opening, full sync, file names, another writer, and misuse that is an
// InvalidArgumentError (Go's container_test.go, robustness_test.go,
// readonly_test.go, fullsync_internal_test.go, errors_internal_test.go;
// Rust's tests/container.rs and tests/robustness.rs).

import assert from "node:assert/strict";
import { existsSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, it } from "node:test";
import { Worker } from "node:worker_threads";
import {
  AmqhoraError,
  Container,
  defaultChunkSize,
  formatVersion,
  Id,
  InvalidArgumentError,
  maxChunkSize,
  memory,
  packageVersion,
} from "../src/index.ts";
import { coreOf } from "../src/container.ts";
import { createForTesting, openForTesting } from "../src/testing.ts";
import { bytes, codeOf, dbOf, tempDir, text } from "./helpers.ts";

const dir = tempDir();
let n = 0;
const newPath = (): string => join(dir, `o${++n}.amqhora`);
const cheap = { argon2: { memoryKiB: 8, passes: 1 } };

/** Runs sql on a plain connection to the file, as another program would. */
function rawSql(path: string, sql: string): void {
  const db = new DatabaseSync(path, { enableForeignKeyConstraints: false, defensive: false });
  try {
    db.exec(sql);
  } finally {
    db.close();
  }
}

function createClosed(): string {
  const path = newPath();
  Container.create(path).close();
  return path;
}

function openCode(path: string): string {
  return codeOf(() => Container.open(path).close());
}

/** Whether e is SQLite's read-only error (SQLITE_READONLY, 8). */
function readOnlyError(run: () => unknown): boolean {
  try {
    run();
  } catch (e) {
    const code = (e as { errcode?: unknown }).errcode;
    return typeof code === "number" && (code & 0xff) === 8 && !(e instanceof AmqhoraError);
  }
  return false;
}

function one(db: DatabaseSync, sql: string): unknown {
  return Object.values(db.prepare(sql).get() ?? {})[0];
}

/** A source that fails the test if it is read. */
function unreadable(): Iterable<Uint8Array> {
  return {
    [Symbol.iterator]() {
      assert.fail("the source was read");
    },
  };
}

describe("creating", () => {
  it("records the info: the clock's time, the creator, the document type, the chunk size", () => {
    const created = 1_796_725_800_000; // 2026-12-08 10:30 UTC
    const c = createForTesting(memory, {
      clock: { now: () => created },
      createdBy: "ExampleApp 2.3.0",
      documentType: "application/vnd.example.project",
    });
    try {
      const info = c.info;
      assert.deepEqual(
        { ...info, containerId: null },
        {
          containerId: null,
          formatVersion,
          minReaderVersion: formatVersion,
          createdAt: created,
          createdBy: "ExampleApp 2.3.0",
          documentType: "application/vnd.example.project",
          chunkSize: defaultChunkSize,
        },
      );
      assert.equal(info.containerId.hex.slice(0, 12), created.toString(16).padStart(12, "0"));
    } finally {
      c.close();
    }
    const plain = Container.create(memory);
    try {
      assert.equal(plain.info.documentType, null);
      assert.equal(plain.info.createdBy, `amqhora-typescript ${packageVersion}`);
      assert.equal(plain.isReadOnly, false);
    } finally {
      plain.close();
    }
  });

  it("refuses options no container can have, and leaves no file", () => {
    const path = newPath();
    for (const options of [
      { chunkSize: maxChunkSize + 1 },
      { chunkSize: 1.5 },
      { createdBy: "\ud800" },
      { createdBy: "x".repeat(1025) },
      { documentType: "no type" },
    ]) {
      assert.throws(() => Container.create(path, options), InvalidArgumentError, JSON.stringify(options));
      assert.throws(() => Container.create(memory, options), InvalidArgumentError, JSON.stringify(options));
    }
    assert.throws(() => openForTesting(createClosed(), { argon2: { memoryKiB: 8, passes: 0 } }), InvalidArgumentError);
    assert.ok(!existsSync(path));
    Container.create(path, { chunkSize: maxChunkSize, createdBy: "x".repeat(1024) }).close();
  });

  it("leaves nothing when it fails after the file exists", () => {
    const sub = join(dir, "failing");
    mkdirSync(sub);
    const failing = {
      nextId(): Id {
        throw new Error("no IDs");
      },
    };
    assert.throws(() => createForTesting(join(sub, "c.amqhora"), { ids: failing }), /no IDs/);
    assert.deepEqual(readdirSync(sub), []);
  });

  it("takes a path with URI characters as a plain path", () => {
    const sub = join(dir, "uri");
    mkdirSync(sub);
    const path = join(sub, "q?#% a.amqhora");
    Container.create(path).close();
    Container.open(path).close();
    assert.deepEqual(readdirSync(sub), ["q?#% a.amqhora"]);
    const uri = join(sub, "file:x.amqhora");
    Container.create(uri).close();
    assert.ok(existsSync(uri));
  });
});

describe("opening a damaged or foreign file", () => {
  it("finds damaged meta: not a container", () => {
    for (const sql of [
      "UPDATE meta SET value = 'x' WHERE key = 'chunk_size'",
      "UPDATE meta SET value = '67108865' WHERE key = 'chunk_size'",
      "DELETE FROM meta WHERE key = 'container_id'",
      "UPDATE meta SET value = 'soon' WHERE key = 'created_at'",
      "UPDATE meta SET value = '8640000000000001' WHERE key = 'created_at'",
      "UPDATE meta SET value = ' 1' WHERE key = 'created_at'",
      "UPDATE meta SET value = 'one' WHERE key = 'min_reader_version'",
      "UPDATE meta SET value = '1.' WHERE key = 'format_version'",
      "UPDATE meta SET value = 'Amqhora' WHERE key = 'format'",
      "DROP TABLE meta",
    ]) {
      const path = createClosed();
      rawSql(path, sql);
      assert.equal(openCode(path), "NOT_A_CONTAINER", sql);
    }
    // extra keys, also ones that only look like a known key, do not count
    const path = createClosed();
    rawSql(path, "INSERT INTO meta (key, value) VALUES ('﻿min_reader_version', '99')");
    assert.equal(openCode(path), "ok");
  });

  it("checks the header", () => {
    for (const [sql, want] of [
      ["PRAGMA application_id = 1", "NOT_A_CONTAINER"],
      ["PRAGMA user_version = 2", "UNSUPPORTED_VERSION"],
      ["PRAGMA user_version = 0", "NOT_A_CONTAINER"],
    ]) {
      const path = createClosed();
      rawSql(path, sql!);
      assert.equal(openCode(path), want, sql);
    }
  });

  it("refuses schema objects of others and a changed schema (R9, R12)", () => {
    for (const sql of [
      "CREATE TRIGGER evil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END",
      "DROP TABLE encryption_keys",
      "DROP TRIGGER nodes_tombstone",
      "CREATE TRIGGER sqliteXevil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END",
      "PRAGMA writable_schema = ON; INSERT INTO sqlite_schema VALUES ('trigger', 'sqlite_evil', 'nodes', 0, " +
        "'CREATE TRIGGER sqlite_evil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END')",
      "ALTER TABLE nodes ADD COLUMN extra TEXT",
      "CREATE INDEX x_nodes_created ON nodes(created_at)",
      "CREATE TABLE app_data (k TEXT)",
      "DROP TABLE extension_tables",
      "CREATE INDEX cache_nodes_created ON nodes(created_at)",
      "DROP TRIGGER nodes_tombstone; CREATE TRIGGER nodes_tombstone AFTER DELETE ON nodes BEGIN SELECT 1; END",
      // U+00A0 instead of a space: one unknown column name to SQLite, so blob_hash is no longer guarded
      "PRAGMA writable_schema = ON; UPDATE sqlite_schema SET sql = replace(sql, 'node_id, blob_hash', " +
        "'node_id,' || char(160) || 'blob_hash') WHERE name = 'versions_immutable'",
    ]) {
      const path = createClosed();
      rawSql(path, sql);
      assert.equal(openCode(path), "NOT_A_CONTAINER", sql);
    }
    const path = createClosed();
    rawSql(
      path,
      "CREATE TABLE x_app_data (k TEXT); CREATE INDEX x_app_data_k ON x_app_data(k); " +
        "CREATE TABLE x_app_log (id INTEGER PRIMARY KEY AUTOINCREMENT, t TEXT); INSERT INTO x_app_log (t) VALUES ('x'); ANALYZE; " +
        "CREATE TABLE cache_thumbs (k TEXT); CREATE INDEX cache_thumbs_k ON cache_thumbs(k); " +
        "CREATE VIRTUAL TABLE cache_search USING fts5(name, title, description, purpose, tags, content, node_id UNINDEXED, " +
        "version_id UNINDEXED, tokenize = 'unicode61 remove_diacritics 2'); INSERT INTO cache_search (name) VALUES ('x')",
    );
    assert.equal(openCode(path), "ok");
  });

  it("finds damaged pages: CORRUPT, with SQLite's error as the cause", () => {
    const path = newPath();
    const c = Container.create(path);
    for (let i = 0; i < 200; i++) c.createFolder(Id.root, `folder ${i}`);
    c.close();
    const b = readFileSync(path);
    const pageSize = (b[16]! << 8) | b[17]!;
    // every other page after the first, past its header
    for (let page = 2; page * pageSize <= b.length - pageSize; page += 2) {
      b.fill(0xab, (page - 1) * pageSize + 100, page * pageSize);
    }
    writeFileSync(path, b);
    try {
      Container.open(path).close();
      assert.fail("opened");
    } catch (e) {
      assert.ok(e instanceof AmqhoraError && e.code === "CORRUPT", String(e));
      assert.equal(
        typeof (e.cause as { errcode?: unknown } | undefined)?.errcode,
        "number",
        "no SQLite error as the cause",
      );
    }
  });

  it("finds a broken CHECK constraint behind a trigger: CORRUPT", () => {
    const path = newPath();
    const c = Container.create(path);
    c.createFile(Id.root, "a.txt", { content: bytes("x"), mediaType: "text/plain" });
    c.close();
    const db = new DatabaseSync(path);
    const trigger = one(db, "SELECT sql FROM sqlite_schema WHERE name = 'versions_immutable'") as string;
    db.close();
    rawSql(
      path,
      `PRAGMA ignore_check_constraints = ON; DROP TRIGGER versions_immutable; UPDATE versions SET version = '1.0'; ${trigger}`,
    );
    assert.equal(openCode(path), "CORRUPT");
  });
});

describe("read-only opening", () => {
  it("reads and unlocks, refuses every change, and never touches the file", () => {
    const path = newPath();
    const c = createForTesting(path, { chunkSize: 4, ...cheap });
    const f = c.createFile(Id.root, "a", { content: bytes("text"), mediaType: "text/plain" });
    c.encryption.addPassword("pw");
    const s = c.createFile(Id.root, "s", { content: bytes("sealed text"), sealing: "sealed" });
    const app = c.openAppConnection();
    app.exec("CREATE TABLE x_t (v TEXT)");
    app.close();
    c.close();
    const before = readFileSync(path);
    const mtime = statSync(path).mtimeMs;

    const r = Container.open(path, { readOnly: true });
    assert.equal(r.isReadOnly, true);
    assert.equal(text(r.read(f)), "text");
    assert.equal(r.children(Id.root).length, 2);
    for (const [what, run] of [
      ["rename", () => r.rename(f, "b")],
      ["createFolder", () => r.createFolder(Id.root, "x")],
      ["properties", () => r.properties.set("k", "v")],
      ["write", () => r.write(f, bytes("new"), { mediaType: "text/plain" })],
      ["setKeepCopies", () => r.setKeepCopies(f, 1)],
      ["trash", () => r.trash.delete(f)],
      ["copy", () => r.copy(f, Id.root, "c")],
      ["compact", () => r.maintenance.compact()],
    ] as const) {
      assert.ok(readOnlyError(run), what);
    }
    r.encryption.unlock("pw");
    assert.equal(text(r.read(s)), "sealed text");
    assert.equal(text(r.openReader(s).readAll()), "sealed text");
    // the app's connection is read-only too, and cannot switch to WAL
    const ro = r.openAppConnection();
    assert.equal(one(ro, "SELECT count(*) FROM x_t"), 0);
    assert.ok(readOnlyError(() => ro.exec("INSERT INTO x_t VALUES ('a')")));
    assert.ok(readOnlyError(() => ro.exec("CREATE TABLE x_u (a)")));
    ro.close();
    assert.throws(() => r.openAppConnection({ wal: true }), InvalidArgumentError);
    r.close();
    assert.deepEqual(readFileSync(path), before);
    assert.equal(statSync(path).mtimeMs, mtime);
    for (const extra of ["-journal", "-wal", "-shm"]) assert.ok(!existsSync(path + extra), extra);
  });

  it("fails a write with SQLite's error before its own checks and before it reads the source", () => {
    const path = newPath();
    const c = Container.create(path);
    const f = c.createFile(Id.root, "a.txt");
    c.close();
    const r = Container.open(path, { readOnly: true });
    try {
      const missing = Id.parse("00000000-0000-0000-0000-0000000000ff");
      const cases: [string, () => unknown][] = [
        ["streamed write", () => r.write(f, unreadable(), { mediaType: "text/plain" })],
        ["streamed createFile", () => r.createFile(Id.root, "c", { content: unreadable() })],
        ["write to a missing file", () => r.write(missing, unreadable(), { mediaType: "text/plain" })],
        ["write with a bad media type", () => r.write(f, unreadable(), { mediaType: "bad" })],
        ["create in a missing folder", () => r.createFile(missing, "c", { content: unreadable() })],
        ["create with a taken name", () => r.createFile(Id.root, "a.txt", { content: unreadable(), mediaType: "bad" })],
        ["write from memory to a missing file", () => r.write(missing, bytes("x"), { mediaType: "bad" })],
        ["create from memory in a missing folder", () => r.createFile(missing, "c", { content: bytes("x") })],
        ["createFolder with a bad name", () => r.createFolder(Id.root, "a/b")],
      ];
      for (const [what, run] of cases) assert.ok(readOnlyError(run), what);
    } finally {
      r.close();
    }
  });

  it("fails writeFrom and createFileFrom before they read", async () => {
    const path = createClosed();
    const r = Container.open(path, { readOnly: true });
    try {
      const source = (async function* () {
        assert.fail("the source was read");
        yield new Uint8Array();
      })();
      await assert.rejects(r.createFileFrom(Id.root, "a", source), { errcode: 8 });
    } finally {
      r.close();
    }
  });

  it("fails an import with SQLite's error before it looks at its source or target", () => {
    const path = newPath();
    const c = Container.create(path);
    const f = c.createFile(Id.root, "a.txt", { content: bytes("x") });
    const sources = join(dir, `sources${n}`);
    mkdirSync(sources);
    const valid = {
      folder: join(sources, "folder"),
      zip: join(sources, "a.zip"),
      sqlar: join(sources, "a.sqlar"),
    } as const;
    for (const format of ["folder", "zip", "sqlar"] as const) c.exportTo(valid[format], format);
    c.close();
    const notArchive = join(sources, "text");
    writeFileSync(notArchive, "neither a ZIP file nor an SQLite database");
    const r = Container.open(path, { readOnly: true });
    try {
      const missing = Id.parse("00000000-0000-0000-0000-0000000000ff");
      for (const format of ["folder", "zip", "sqlar"] as const) {
        for (const from of [valid[format], join(sources, "missing"), notArchive]) {
          for (const into of [Id.root, missing, f]) {
            assert.ok(
              readOnlyError(() => r.importFrom(from, format, { into })),
              `${format} from ${from} into ${into}`,
            );
          }
        }
      }
    } finally {
      r.close();
    }
  });

  it("leaves a file in WAL mode as it is", () => {
    const path = createClosed();
    rawSql(path, "PRAGMA journal_mode = WAL");
    const before = readFileSync(path);
    // bytes 18 and 19 of the header: 2 in WAL mode
    assert.deepEqual([before[18], before[19]], [2, 2]);
    const r = Container.open(path, { readOnly: true });
    assert.equal(r.children(Id.root).length, 0);
    r.close();
    assert.deepEqual(readFileSync(path), before);
    Container.open(path).close();
    assert.equal(readFileSync(path)[18], 1, "the container did not switch the file back (R6)");
  });

  it("fails for a missing file with the file system's error", () => {
    assert.throws(() => Container.open(join(dir, "missing.amqhora"), { readOnly: true }), { code: "ENOENT" });
  });
});

describe("full sync", () => {
  it("reaches the container's connection and every app connection", () => {
    for (const on of [false, true]) {
      const path = newPath();
      const check = (c: Container, what: string): void => {
        const app = c.openAppConnection();
        try {
          for (const pragma of ["fullfsync", "checkpoint_fullfsync"]) {
            assert.equal(dbOf(c).value(`PRAGMA ${pragma}`), on ? 1 : 0, `${what}: ${pragma}`);
            assert.equal(one(app, `PRAGMA ${pragma}`), on ? 1 : 0, `${what}, app: ${pragma}`);
          }
        } finally {
          app.close();
        }
      };
      const c = Container.create(path, { fullSync: on });
      check(c, "create");
      c.close();
      const o = Container.open(path, { fullSync: on });
      check(o, "open");
      o.close();
    }
  });
});

describe("another connection", () => {
  it("is waited for while it writes", async () => {
    const path = createClosed();
    const worker = new Worker(
      `const { DatabaseSync } = require("node:sqlite");
       const { parentPort, workerData } = require("node:worker_threads");
       const db = new DatabaseSync(workerData);
       db.exec("BEGIN IMMEDIATE");
       parentPort.postMessage("locked");
       Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 300);
       db.exec("COMMIT");
       db.close();`,
      { eval: true, workerData: path },
    );
    const exited = new Promise((resolve) => worker.once("exit", resolve));
    await new Promise((resolve) => worker.once("message", resolve));
    const c = Container.open(path);
    try {
      const started = Date.now();
      c.createFolder(Id.root, "after the lock");
      assert.ok(Date.now() - started >= 100, "did not wait");
    } finally {
      c.close();
    }
    await exited;
  });
});

describe("closing", () => {
  it("forgets and wipes the data key", () => {
    const c = createForTesting(memory, cheap);
    c.encryption.addKey(new Uint8Array(32).fill(7));
    const key = coreOf(c).key!;
    assert.ok(key !== null);
    c.close();
    assert.equal(coreOf(c).key, null);
    for (const part of [key.key, key.seal, key.name, key.content]) assert.ok(part.every((b) => b === 0));
  });

  it("happens at the end of a using block", () => {
    const path = newPath();
    let kept: Container | null = null;
    {
      using c = Container.create(path);
      c.createFolder(Id.root, "a");
      kept = c;
    }
    assert.equal(kept.isClosed, true);
    using again = Container.open(path);
    assert.equal(again.children(Id.root).length, 1);
  });

  it("leaves WAL mode to the last connection to close (R6)", () => {
    const path = newPath();
    const c = Container.create(path);
    const app = c.openAppConnection();
    assert.equal(one(app, "PRAGMA journal_mode = WAL"), "wal");
    c.createFile(Id.root, "a.txt");
    // another connection still has the file: closing leaves it as it is
    c.close();
    assert.equal(one(app, "PRAGMA journal_mode"), "wal");
    app.close();
    Container.open(path).close();
    const probe = new DatabaseSync(path);
    assert.equal(one(probe, "PRAGMA journal_mode"), "delete");
    probe.close();
    assert.ok(!existsSync(`${path}-wal`));
  });

  it("gives app connections foreign keys, trusted_schema off and a busy timeout of 5 s", () => {
    const c = Container.create(newPath());
    const app = c.openAppConnection();
    try {
      assert.deepEqual(
        [one(app, "PRAGMA foreign_keys"), one(app, "PRAGMA trusted_schema"), one(app, "PRAGMA busy_timeout")],
        [1, 0, 5000],
      );
    } finally {
      app.close();
      c.close();
    }
  });
});

describe("misuse", () => {
  it("is an InvalidArgumentError, never an AmqhoraError", () => {
    const c = Container.create(memory);
    try {
      const f = c.createFile(Id.root, "f", { content: bytes("abc"), mediaType: "text/plain" });
      const empty = c.createFile(Id.root, "e");
      const calls: [string, () => unknown][] = [
        ["keep copies", () => c.setKeepCopies(f, -2)],
        ["keep copies, a fraction", () => c.setKeepCopies(f, 1.5)],
        ["start", () => c.openReader(f, { start: 4 })],
        ["end", () => c.openReader(f, { start: 1, end: 4 })],
        ["start empty", () => c.openReader(empty, { start: 1 })],
        ["end empty", () => c.openReader(empty, { start: 0, end: 1 })],
        ["import format", () => c.importFrom(join(dir, "x"), "tar" as "zip")],
        ["export format", () => c.exportTo(join(dir, "x"), "tar" as "zip")],
        ["revert with a callback", () => c.revert(f, c.node(f).head!, { transaction: () => {} } as object)],
        ["createFile with content that is no content", () => c.createFile(Id.root, "g", { content: 7 as never })],
        ["ID", () => Id.parse("nope")],
      ];
      for (const [what, call] of calls) {
        assert.throws(call, InvalidArgumentError, what);
      }
      assert.equal(c.children(Id.root).length, 2);
    } finally {
      c.close();
    }
  });
});
