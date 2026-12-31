// Sealed values in the app's own tables, beyond what the conformance tests
// reach: places a rekey could not search, damage, other connections.

import assert from "node:assert/strict";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { afterEach, beforeEach, describe, it } from "node:test";
import { AsyncContainer, type Container, InvalidArgumentError, type KeyPart } from "../src/index.ts";
import { createForTesting, openForTesting } from "../src/testing.ts";
import { valueContext } from "../src/values.ts";
import { bytes, codeOf, tempDir } from "./helpers.ts";

const dir = tempDir();
const cheap = { argon2: { memoryKiB: 8, passes: 1 } };
const note = [bytes("n1")];
const tables = `
  CREATE TABLE x_acme_notes (id BLOB PRIMARY KEY, title TEXT, body BLOB) STRICT;
  CREATE TABLE x_acme_log (day TEXT, seq INT, a ANY, "odd ""name?" BLOB, PRIMARY KEY (seq, day)) STRICT;
  CREATE TABLE x_acme_loose (id INTEGER PRIMARY KEY, body BLOB);
  CREATE TABLE x_acme_real (id REAL PRIMARY KEY, body BLOB) STRICT;
  CREATE TABLE x_acme_keyless (id INTEGER, body BLOB) STRICT;
  CREATE VIRTUAL TABLE x_acme_find USING fts5(t);`;

describe("sealed values", () => {
  let n = 0;
  let path = "";
  let c: Container;
  let app: DatabaseSync;

  beforeEach(() => {
    path = join(dir, `v${++n}.amqhora`);
    c = createForTesting(path, cheap);
    app = new DatabaseSync(path);
    app.exec(tables);
    c.encryption.addPassword("old");
  });
  afterEach(() => {
    app.close();
    c.close();
  });

  const stored = (sql: string): Uint8Array => app.prepare(sql).get()!.v as Uint8Array;

  it("bind to the bytes of the format", () => {
    const row = [
      { kind: 4, value: Uint8Array.of(7, 8) },
      { kind: 1, value: -2n },
      { kind: 3, value: bytes("é") },
    ];
    const want =
      Buffer.from("x_acme_notes.body\0").toString("hex") +
      "0400000000000000020708" +
      "010000000000000008fffffffffffffffe" +
      "030000000000000002c3a9";
    assert.equal(Buffer.from(valueContext("x_acme_notes", "body", row)).toString("hex"), want);
  });

  it("are refused for a place that a rekey could not search", () => {
    for (const [table, column, row] of [
      ["x_acme_none", "body", note],
      ["x_acme_loose", "body", [1]],
      ["x_acme_real", "body", [1]],
      ["x_acme_real", "body", [1.5]],
      ["x_acme_keyless", "body", [1]],
      ["x_acme_find", "t", [1]],
      ["x_acme_notes", "title", note],
      ["x_acme_notes", "id", note],
      ["x_acme_notes", "gone", note],
      ["x_acme_notes", "body", [1]],
      ["x_acme_notes", "body", []],
      ["x_acme_log", "a", ["mon", 1]],
      ["x_acme_log", "a", [1, "\uD800"]],
      ["x_acme_log", "a", [2 ** 53, "mon"]],
      ["x_acme_log", "a", [2n ** 63n, "mon"]],
    ] as [string, string, KeyPart[]][]) {
      assert.throws(() => c.encryption.sealValue(table, column, row, bytes("x")), InvalidArgumentError, table);
    }
    // a table the app has just created is usable at once
    app.exec("CREATE TABLE x_acme_late (id INTEGER PRIMARY KEY, body BLOB) STRICT");
    c.encryption.sealValue("x_acme_late", "body", [1], bytes("x"));
  });

  it("are sealed again by a rekey of another program", () => {
    const e = c.encryption;
    const before = e.sealValue("x_acme_notes", "body", note, bytes("one"));
    app.prepare("INSERT INTO x_acme_notes VALUES (?, 't', ?)").run(note[0]!, before);
    // an integer beyond 2^53, and text with a byte order mark and a zero character
    const odd = [-(2n ** 60n) - 1n, "\uFEFFa\0b"];
    app
      .prepare("INSERT INTO x_acme_log VALUES (?, ?, ?, ?)")
      .run(
        odd[1]!,
        odd[0]!,
        e.sealValue("x_acme_log", "a", odd, bytes("")),
        e.sealValue("x_acme_log", 'odd "name?', odd, bytes("odd")),
      );
    const other = openForTesting(path, cheap);
    other.encryption.unlock("old");
    other.encryption.rekeyWithPassword("new");
    other.close();

    assert.equal(
      codeOf(() => e.openValue("x_acme_notes", "body", note, before)),
      "LOCKED",
    );
    e.unlock("new");
    assert.equal(
      codeOf(() => e.openValue("x_acme_notes", "body", note, before)),
      "CORRUPT",
    );
    const open = (table: string, column: string, row: KeyPart[], sealed: Uint8Array): string =>
      Buffer.from(e.openValue(table, column, row, sealed)).toString();
    assert.equal(open("x_acme_notes", "body", note, stored("SELECT body AS v FROM x_acme_notes")), "one");
    assert.equal(open("x_acme_log", "a", odd, stored("SELECT a AS v FROM x_acme_log")), "");
    assert.equal(open("x_acme_log", 'odd "name?', odd, stored('SELECT "odd ""name?" AS v FROM x_acme_log')), "odd");
  });

  it("stay as they are if one of them does not open", () => {
    const e = c.encryption;
    const sealed = e.sealValue("x_acme_notes", "body", note, bytes("one"));
    app.prepare("INSERT INTO x_acme_notes VALUES (x'6e31', 't', ?1), (x'6e32', 't', ?1)").run(sealed);
    assert.equal(
      codeOf(() => e.rekeyWithPassword("new")),
      "CORRUPT",
    );
    assert.deepEqual(stored("SELECT body AS v FROM x_acme_notes WHERE id = x'6e31'"), new Uint8Array(sealed));
    e.lock();
    e.unlock("old");
    assert.equal(Buffer.from(e.openValue("x_acme_notes", "body", note, sealed)).toString(), "one");
  });

  it("work on a worker, and keep a rekey waiting while one is stored", async () => {
    const other = await AsyncContainer.open(path);
    try {
      await other.encryption.unlock("old");
      app.exec("BEGIN IMMEDIATE");
      const sealed = c.encryption.sealValue("x_acme_notes", "body", note, bytes("one"));
      let done = false;
      const rekey = other.encryption.rekeyWithPassword("new").then(() => (done = true));
      await new Promise((resolve) => setTimeout(resolve, 400));
      assert.equal(done, false);
      app.prepare("INSERT INTO x_acme_notes VALUES (x'6e31', 't', ?)").run(sealed);
      app.exec("COMMIT");
      await rekey;
      const now = stored("SELECT body AS v FROM x_acme_notes");
      assert.equal(Buffer.from(await other.encryption.openValue("x_acme_notes", "body", note, now)).toString(), "one");
      await assert.rejects(other.encryption.sealValue("x_acme_none", "body", [1n], now), InvalidArgumentError);
    } finally {
      await other.close();
    }
  });
});
