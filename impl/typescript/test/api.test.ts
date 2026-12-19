// The parts of the API beyond the conformance tests that loop 4 added: the
// full-sync option, read-only state, read transactions, async sources of
// content, and the reader's chunks, hash check and end.

import assert from "node:assert/strict";
import { Readable } from "node:stream";
import { join } from "node:path";
import { describe, it } from "node:test";
import {
  AmqhoraError,
  ClosedError,
  Container,
  ContentChangedError,
  Id,
  InvalidArgumentError,
  memory,
} from "../src/index.ts";
import { createForTesting, dumpForTesting } from "../src/testing.ts";
import { bytes, codeOf, dbOf, tempDir, text } from "./helpers.ts";

function pragma(db: { prepare(sql: string): { get(): unknown } }, name: string): number {
  return Number(Object.values(db.prepare(`PRAGMA ${name}`).get() as object)[0]);
}

async function* asyncPieces(...parts: string[]): AsyncGenerator<Uint8Array> {
  for (const p of parts) {
    await new Promise((r) => setImmediate(r));
    yield bytes(p);
  }
}

describe("fullSync", () => {
  // fullfsync and checkpoint_fullfsync on the library's connection and on every app connection; off without it
  it("sets fullfsync on every connection", () => {
    const dir = tempDir();
    for (const on of [false, true]) {
      const path = join(dir, `f-${on}.amqhora`);
      const check = (c: Container): void => {
        for (const p of ["fullfsync", "checkpoint_fullfsync"]) {
          assert.equal(pragma(dbOf(c).raw, p), on ? 1 : 0, p);
          const app = c.openAppConnection();
          try {
            assert.equal(pragma(app, p), on ? 1 : 0, `app ${p}`);
          } finally {
            app.close();
          }
        }
      };
      const c = Container.create(path, { fullSync: on });
      check(c);
      c.close();
      const o = Container.open(path, { fullSync: on });
      check(o);
      o.close();
    }
  });
});

describe("isReadOnly", () => {
  it("tells how the container was opened", () => {
    const path = join(tempDir(), "f.amqhora");
    Container.create(path).close();
    const w = Container.open(path);
    assert.equal(w.isReadOnly, false);
    w.close();
    const r = Container.open(path, { readOnly: true });
    assert.equal(r.isReadOnly, true);
    r.close();
  });
});

describe("dispose", () => {
  it("closes the container at the end of the block", () => {
    let kept: Container;
    {
      using c = Container.create(memory);
      kept = c;
      assert.equal(c.isClosed, false);
    }
    assert.equal(kept.isClosed, true);
  });
});

describe("readTransaction", () => {
  it("sees one state across several calls and returns the body's result", () => {
    const path = join(tempDir(), "f.amqhora");
    const c = Container.create(path);
    const file = c.createFile(Id.root, "a", { content: bytes("one") });
    // in WAL mode the other connection commits while this one reads
    const app = c.openAppConnection({ wal: true });
    const other = Container.open(path);
    try {
      const seen = c.readTransaction(() => {
        const before = text(c.read(file));
        other.write(file, bytes("two"));
        return [before, text(c.read(file))];
      });
      assert.deepEqual(seen, ["one", "one"]);
      assert.equal(text(c.read(file)), "two");
    } finally {
      other.close();
      app.close();
      c.close();
    }
  });

  it("refuses writes, compacting, closing and async bodies; nests", () => {
    const c = Container.create(memory);
    try {
      const file = c.createFile(Id.root, "a", { content: bytes("x") });
      assert.throws(() => c.readTransaction(() => c.write(file, bytes("y"))), InvalidArgumentError);
      assert.throws(() => c.readTransaction(() => c.maintenance.compact()), InvalidArgumentError);
      assert.throws(() => c.readTransaction(() => c.close()), InvalidArgumentError);
      assert.throws(() => c.readTransaction(async () => c.read(file)), InvalidArgumentError);
      assert.equal(
        c.readTransaction(() => c.readTransaction(() => text(c.read(file)))),
        "x",
      );
      // nothing changed, and the container still works
      assert.equal(text(c.read(file)), "x");
      assert.equal(c.versions(file).length, 1);
      c.write(file, bytes("z"));
      assert.equal(
        codeOf(() => c.readTransaction(() => c.node(Id.parse("0".repeat(31) + "1")))),
        "NOT_FOUND",
      );
    } finally {
      c.close();
    }
  });
});

describe("writeFrom and createFileFrom", () => {
  it("write content from an async source in chunks", async () => {
    const c = Container.create(memory, { chunkSize: 4 });
    try {
      const file = await c.createFileFrom(Id.root, "a", asyncPieces("01", "2345", "6789"), {
        mediaType: "text/plain",
      });
      assert.equal(text(c.read(file)), "0123456789");
      assert.deepEqual(dumpForTesting(c).blobs[0]!.chunks, [4, 4, 2]);
      const v = await c.writeFrom(file, Readable.from([Buffer.from("ab"), Buffer.from("cd")]));
      assert.equal(text(c.read(file)), "abcd");
      assert.equal(c.version(v).mediaType, "text/plain");
      // a synchronous iterable works too
      await c.writeFrom(file, [bytes("sync")]);
      assert.equal(text(c.read(file)), "sync");
    } finally {
      c.close();
    }
  });

  it("reject with the first check before reading, and change nothing when the source fails", async () => {
    const c = Container.create(memory);
    try {
      const file = c.createFile(Id.root, "a", { content: bytes("x") });
      let read = false;
      async function* source(): AsyncGenerator<Uint8Array> {
        read = true;
        yield bytes("y");
      }
      await assert.rejects(c.writeFrom(Id.root, source()), (e: unknown) => (e as AmqhoraError).code === "NOT_A_FILE");
      await assert.rejects(
        c.createFileFrom(Id.root, "a", source()),
        (e: unknown) => (e as AmqhoraError).code === "NAME_TAKEN",
      );
      assert.equal(read, false);
      const before = dumpForTesting(c);
      async function* failing(): AsyncGenerator<Uint8Array> {
        yield bytes("part");
        throw new Error("source failed");
      }
      await assert.rejects(c.writeFrom(file, failing()), /source failed/);
      await assert.rejects(c.createFileFrom(Id.root, "b", failing()), /source failed/);
      await assert.rejects(c.writeFrom(file, 42 as never), InvalidArgumentError);
      assert.deepEqual(dumpForTesting(c), before);
    } finally {
      c.close();
    }
  });

  it("run the checks again at the end: what changed meanwhile counts", async () => {
    const c = Container.create(memory);
    try {
      const file = c.createFile(Id.root, "a", { content: bytes("x") });
      let release!: () => void;
      const gate = new Promise<void>((r) => (release = r));
      async function* slow(): AsyncGenerator<Uint8Array> {
        yield bytes("y");
        await gate;
      }
      const pending = c.writeFrom(file, slow());
      c.setWritable(file, false);
      release();
      await assert.rejects(pending, (e: unknown) => (e as AmqhoraError).code === "NOT_WRITABLE");
      assert.equal(c.versions(file).length, 1);
    } finally {
      c.close();
    }
  });

  it("ends with a ClosedError when the container closes while the source is read", async () => {
    const c = Container.create(memory);
    const file = c.createFile(Id.root, "a");
    let release!: () => void;
    const gate = new Promise<void>((r) => (release = r));
    async function* slow(): AsyncGenerator<Uint8Array> {
      await gate;
      yield bytes("y");
    }
    const pending = c.writeFrom(file, slow());
    c.close();
    release();
    await assert.rejects(pending, ClosedError);
  });

  it("seal with the key of the start: LOCKED if it went meanwhile", async () => {
    const c = createForTesting(memory, { argon2: { memoryKiB: 8, passes: 1 } });
    try {
      c.encryption.addPassword("pw");
      const file = c.createFile(Id.root, "a", { content: bytes("x"), sealing: "sealed" });
      let release!: () => void;
      const gate = new Promise<void>((r) => (release = r));
      async function* slow(): AsyncGenerator<Uint8Array> {
        yield bytes("secret");
        await gate;
      }
      const pending = c.writeFrom(file, slow());
      c.encryption.lock();
      release();
      await assert.rejects(pending, (e: unknown) => (e as AmqhoraError).code === "LOCKED");
      c.encryption.unlock("pw");
      const v = await c.writeFrom(file, asyncPieces("sec", "ret"));
      assert.equal(c.version(v).sealed, true);
      assert.equal(text(c.read(file)), "secret");
    } finally {
      c.close();
    }
  });
});

describe("ContentReader", () => {
  it("gives chunks, its content size, and ends with null", () => {
    const c = Container.create(memory, { chunkSize: 4 });
    try {
      const file = c.createFile(Id.root, "a", { content: bytes("0123456789") });
      const r = c.openReader(file, { start: 3, end: 9 });
      assert.equal(r.contentSize, 10);
      assert.equal(r.length, 6);
      const parts: string[] = [];
      for (let p = r.nextChunk(); p !== null; p = r.nextChunk()) parts.push(text(p)!);
      assert.deepEqual(parts, ["3", "4567", "8"]);
      assert.equal(r.nextChunk(), null);
      // single pass: iterating again gives nothing
      assert.deepEqual([...r], []);
      const empty = c.openReader(c.createFile(Id.root, "e"));
      assert.equal(empty.contentSize, 0);
      assert.equal(empty.nextChunk(), null);
    } finally {
      c.close();
    }
  });

  it("hands the hash check to the caller with takeCheck", () => {
    const c = Container.create(memory, { chunkSize: 4 });
    try {
      const file = c.createFile(Id.root, "a", { content: bytes("0123456789") });
      assert.equal(c.openReader(file, { start: 1 }).takeCheck(), null);
      assert.equal(c.openReader(c.createFile(Id.root, "e")).takeCheck(), null);
      const r = c.openReader(file);
      const check = r.takeCheck()!;
      assert.notEqual(check, null);
      assert.equal(r.takeCheck(), null);
      for (const p of r) check.update(p);
      check.finish();
      // a check that misses bytes, or sees other bytes, is CORRUPT
      const short = c.openReader(file).takeCheck()!;
      short.update(bytes("0123"));
      assert.equal(
        codeOf(() => short.finish()),
        "CORRUPT",
      );
      const wrong = c.openReader(file).takeCheck()!;
      wrong.update(bytes("0123456780"));
      assert.equal(
        codeOf(() => wrong.finish()),
        "CORRUPT",
      );
      // once read, no check to take
      const read = c.openReader(file);
      read.nextChunk();
      assert.equal(read.takeCheck(), null);
    } finally {
      c.close();
    }
  });

  it("fails with ContentChangedError when the content goes, CORRUPT when only a chunk does, and keeps failing", () => {
    const c = Container.create(memory, { chunkSize: 4 });
    try {
      const file = c.createFile(Id.root, "a", { content: bytes("0123456789") });
      const r = c.openReader(file);
      assert.equal(text(r.nextChunk()), "0123");
      c.trash.delete(file);
      c.trash.purge(file);
      c.maintenance.collectGarbage();
      assert.throws(() => r.nextChunk(), ContentChangedError);
      assert.throws(() => r.nextChunk(), ContentChangedError);

      const g = c.createFile(Id.root, "g", { content: bytes("abcdefgh") });
      const hash = c.version(c.node(g).head!).hash;
      const s = c.openReader(g);
      dbOf(c).run("DELETE FROM blob_chunks WHERE blob_hash = ? AND seq = 1", Buffer.from(hash, "hex"));
      assert.equal(text(s.nextChunk()), "abcd");
      assert.equal(
        codeOf(() => s.nextChunk()),
        "CORRUPT",
      );
      assert.equal(
        codeOf(() => s.nextChunk()),
        "CORRUPT",
      );
    } finally {
      c.close();
    }
  });

  it("refuses reads after close", () => {
    const c = Container.create(memory);
    try {
      const file = c.createFile(Id.root, "a", { content: bytes("x") });
      const r = c.openReader(file);
      r.close();
      assert.throws(() => r.nextChunk(), /closed/);
    } finally {
      c.close();
    }
  });

  it("feeds a write of the same container", () => {
    const c = Container.create(memory, { chunkSize: 2 });
    try {
      const a = c.createFile(Id.root, "a", { content: bytes("abcdef") });
      const b = c.createFile(Id.root, "b", { content: c.openReader(a) });
      assert.equal(text(c.read(b)), "abcdef");
    } finally {
      c.close();
    }
  });
});

describe("write", () => {
  // the current version's media type is copied as stored, also bytes that are not UTF-8 (as Go copies them)
  it("copies the current media type byte for byte", () => {
    const c = Container.create(memory);
    try {
      const file = c.createFile(Id.root, "a", { content: bytes("x"), mediaType: "text/plain" });
      const db = dbOf(c);
      db.exec("DROP TRIGGER versions_immutable");
      db.run(
        "UPDATE versions SET media_type = CAST(X'746578742F706C61696E3B20783DFF' AS TEXT) WHERE node_id = ?",
        file.raw,
      );
      const v = c.write(file, bytes("y"));
      const row = db.get("SELECT hex(media_type) AS h, typeof(media_type) AS t FROM versions WHERE id = ?", v.raw)!;
      assert.equal(row.h, "746578742F706C61696E3B20783DFF");
      assert.equal(row.t, "text");
    } finally {
      c.close();
    }
  });
});
