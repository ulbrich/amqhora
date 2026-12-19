// Reading content chunk by chunk and writing it piece by piece: ranges,
// nextChunk, takeCheck, sealed content, a lock or a new data key while
// content is staged, content that goes while it is read, the source's own
// errors, and writeFrom/createFileFrom with async sources (Go's
// streaming_test.go, Rust's tests/streaming.rs).

import assert from "node:assert/strict";
import { join } from "node:path";
import { Readable } from "node:stream";
import { describe, it } from "node:test";
import {
  AmqhoraError,
  ClosedError,
  type Container,
  ContentChangedError,
  type ContentReader,
  Id,
  InvalidArgumentError,
  type RandomSource,
} from "../src/index.ts";
import { createForTesting, dumpForTesting } from "../src/testing.ts";
import { bytes, codeOf, dbOf, tempDir, text } from "./helpers.ts";

const streamText = "0123456789abcdefghij!"; // 21 bytes, 6 chunks of 4
const plain = { mediaType: "text/plain" } as const;
const sealed = { mediaType: "text/plain", sealing: "sealed" } as const;

const dir = tempDir();
let n = 0;

function newContainer(random?: RandomSource): Container {
  return createForTesting(join(dir, `s${++n}.amqhora`), {
    chunkSize: 4,
    argon2: { memoryKiB: 8, passes: 1 },
    ...(random === undefined ? {} : { random }),
  });
}

function withContainer(f: (c: Container) => void): void {
  const c = newContainer();
  try {
    f(c);
  } finally {
    c.close();
  }
}

async function withContainerAsync(f: (c: Container) => Promise<void>): Promise<void> {
  const c = newContainer();
  try {
    await f(c);
  } finally {
    c.close();
  }
}

/** A source that fails the test if it is read. */
function unreadable(): Iterable<Uint8Array> {
  return {
    [Symbol.iterator]() {
      assert.fail("the source was read");
    },
  };
}

/** streamText in pieces of 3 bytes; change runs before the second piece. */
function* meddler(change: () => void, content = streamText): Generator<Uint8Array> {
  for (let i = 0; i < content.length; i += 3) {
    if (i === 3) change();
    yield bytes(content.slice(i, i + 3));
  }
}

/** What nextChunk gives until the end. */
function chunks(r: ContentReader): string[] {
  const out: string[] = [];
  for (let part = r.nextChunk(); part !== null; part = r.nextChunk()) {
    assert.ok(part.length > 0, "an empty part");
    out.push(text(part)!);
  }
  return out;
}

/** The error that run throws. */
function errorOf(run: () => unknown): unknown {
  try {
    run();
  } catch (e) {
    return e;
  }
  assert.fail("no error");
}

/** Gives 0, 1, 2, … and counts what it gave. */
class CountingRandom implements RandomSource {
  n = 0;
  randomBytes(k: number): Uint8Array {
    const out = new Uint8Array(k);
    for (let i = 0; i < k; i++) out[i] = this.n++ & 0xff;
    return out;
  }
}

describe("a reader", () => {
  it("gives one part per chunk, and refuses a version of another file", () =>
    withContainer((c) => {
      const f = c.createFile(Id.root, "a", { content: bytes(streamText), ...plain });
      const parts = [...c.openReader(f)].map((p) => text(p));
      assert.deepEqual(parts, ["0123", "4567", "89ab", "cdef", "ghij", "!"]);
      assert.equal(text(c.openReader(f, { start: 20 }).readAll()), "!");
      assert.equal(text(c.openReader(f, { start: 21 }).readAll()), "");
      assert.equal(text(c.openReader(f, { start: 5, end: 5 }).readAll()), "");
      assert.equal(
        codeOf(() => c.openReader(f, { version: Id.root })),
        "NOT_FOUND",
      );
    }));

  it("gives the size of the whole content, also for a range and an older version", () =>
    withContainer((c) => {
      const f = c.createFile(Id.root, "a");
      assert.equal(c.openReader(f).contentSize, 0);
      c.setKeepCopies(f, null);
      const v = c.write(f, bytes(streamText), plain);
      c.write(f, bytes("short"), plain);
      for (const [options, want] of [
        [{}, 5],
        [{ start: 1, end: 2 }, 5],
        [{ version: v }, 21],
        [{ version: v, start: 20 }, 21],
      ] as const) {
        const r = c.openReader(f, options);
        assert.equal(r.contentSize, want);
        r.close();
      }
      assert.equal(text(c.openReader(f, { version: v, start: 1, end: 5 }).readAll()), "1234");
    }));

  it("gives the chunks within the range with nextChunk, and the same error after a failure", () =>
    withContainer((c) => {
      const f = c.createFile(Id.root, "a", { content: bytes(streamText), ...plain });
      const r = c.openReader(f);
      assert.deepEqual(chunks(r), ["0123", "4567", "89ab", "cdef", "ghij", "!"]);
      assert.equal(r.nextChunk(), null, "the end again");
      assert.deepEqual(chunks(c.openReader(f, { start: 3, end: 9 })), ["3", "4567", "8"]);
      // the hash check at the end, and the same error after it
      dbOf(c).run("UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0");
      const damaged = c.openReader(f);
      const first = errorOf(() => chunks(damaged));
      assert.ok(first instanceof AmqhoraError && first.code === "CORRUPT");
      for (let attempt = 0; attempt < 3; attempt++) {
        assert.equal(
          errorOf(() => damaged.nextChunk()),
          first,
        );
      }
      assert.throws(() => [...damaged], { code: "CORRUPT" });
    }));

  it("is read once: a second iteration gives nothing more", () =>
    withContainer((c) => {
      const f = c.createFile(Id.root, "a", { content: bytes(streamText), ...plain });
      const r = c.openReader(f);
      assert.equal(text(r.nextChunk()), "0123");
      assert.equal(text(r.readAll()), "456789abcdefghij!");
      assert.deepEqual([...r], []);
      const closed = c.openReader(f);
      closed.nextChunk();
      closed.close();
      assert.throws(() => closed.nextChunk());
    }));

  it("lets the caller take the hash check", () =>
    withContainer((c) => {
      const f = c.createFile(Id.root, "a", { content: bytes(streamText), ...plain });
      let r = c.openReader(f);
      let sum = r.takeCheck();
      assert.ok(sum !== null);
      assert.equal(r.takeCheck(), null, "taken once");
      for (const part of r) sum.update(part);
      sum.finish();
      // only before the first read, and only for the whole content
      r = c.openReader(f);
      r.nextChunk();
      assert.equal(r.takeCheck(), null, "after a read");
      assert.equal(c.openReader(f, { start: 0, end: 4 }).takeCheck(), null, "a range");
      const empty = c.createFile(Id.root, "empty");
      assert.equal(c.openReader(empty).takeCheck(), null, "no content");
      // empty content is checked too, as in Go, Rust and Kotlin
      const zero = c.createFile(Id.root, "zero", { content: new Uint8Array() });
      c.openReader(zero).takeCheck()!.finish();
      // too little, or other bytes, is CORRUPT
      sum = c.openReader(f).takeCheck()!;
      sum.update(bytes(streamText.slice(0, 20)));
      assert.equal(
        codeOf(() => sum!.finish()),
        "CORRUPT",
      );
      // damaged content: the reader no longer notices, the check does
      dbOf(c).run("UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0");
      r = c.openReader(f);
      sum = r.takeCheck()!;
      for (const part of r) sum.update(part);
      assert.equal(
        codeOf(() => sum!.finish()),
        "CORRUPT",
      );
    }));

  it("of sealed content gives the plain bytes to a check taken out of it", () =>
    withContainer((c) => {
      c.encryption.addPassword("pw");
      const f = c.createFile(Id.root, "a", { content: bytes(streamText), ...sealed });
      const r = c.openReader(f);
      const sum = r.takeCheck()!;
      const parts = [...r];
      assert.equal(text(Buffer.concat(parts)), streamText);
      for (const part of parts) sum.update(part);
      sum.finish();
    }));

  it("ends with ContentChangedError when the content goes while it is read", () =>
    withContainer((c) => {
      const f = c.createFile(Id.root, "a", { content: bytes(streamText), ...plain });
      const r = c.openReader(f);
      assert.equal(text(r.nextChunk()), "0123");
      c.encryption.addPassword("pw");
      c.encryption.seal(Id.root);
      const e = errorOf(() => r.readAll());
      assert.ok(e instanceof ContentChangedError && !(e instanceof AmqhoraError), String(e));
    }));

  it("does not keep other calls from running", () =>
    withContainer((c) => {
      const f = c.createFile(Id.root, "a", { content: bytes(streamText), ...plain });
      const r = c.openReader(f);
      assert.equal(text(r.nextChunk()), "0123");
      c.createFolder(Id.root, "x");
      c.write(f, bytes("new"), plain);
      assert.equal(text(r.readAll()), "456789abcdefghij!");
    }));
});

describe("sealed content", () => {
  it("streams both ways, and needs the key", () =>
    withContainer((c) => {
      c.encryption.addPassword("pw");
      const f = c.createFile(Id.root, "a");
      c.write(
        f,
        meddler(() => {}),
        sealed,
      );
      assert.equal(text(c.openReader(f, { start: 2, end: 6 }).readAll()), "2345");
      assert.equal(text(c.openReader(f).readAll()), streamText);
      assert.equal(text(c.read(f)), streamText);
      c.encryption.lock();
      assert.equal(
        codeOf(() => c.openReader(f)),
        "LOCKED",
      );
      assert.equal(
        codeOf(() => c.write(f, unreadable(), sealed)),
        "LOCKED",
      );
    }));

  it("fails with LOCKED when the container is locked while it is staged, unless it is unlocked again", () => {
    for (const unlock of [false, true]) {
      withContainer((c) => {
        c.encryption.addPassword("pw");
        const f = c.createFile(Id.root, "a");
        const source = meddler(() => {
          c.encryption.lock();
          if (unlock) c.encryption.unlock("pw");
        });
        if (!unlock) {
          assert.equal(
            codeOf(() => c.write(f, source, sealed)),
            "LOCKED",
          );
          assert.deepEqual(c.versions(f), []);
          return;
        }
        c.write(f, source, sealed);
        assert.equal(text(c.read(f)), streamText);
      });
    }
  });

  it("fails with LOCKED when the data key changes while it is staged, before VERSION_TOO_LONG", () =>
    withContainer((c) => {
      c.encryption.addPassword("pw");
      const f = c.createFile(Id.root, "a");
      const v = c.write(f, bytes("x"), sealed);
      assert.equal(
        codeOf(() =>
          c.write(
            f,
            meddler(() => c.encryption.rekeyWithPassword("pw2")),
            sealed,
          ),
        ),
        "LOCKED",
      );
      // while the content is staged: a new data key, and the next version
      // string would be 256 bytes long
      const app = c.openAppConnection();
      try {
        const long = (): void => {
          app.prepare("UPDATE versions SET version = ? WHERE id = ?").run(`${"1.".repeat(127)}9`, v.bytes);
        };
        assert.equal(
          codeOf(() =>
            c.write(
              f,
              meddler(() => {
                c.encryption.rekeyWithPassword("pw3");
                long();
              }),
              sealed,
            ),
          ),
          "LOCKED",
        );
        assert.equal(
          codeOf(() => c.write(f, [bytes("y")], sealed)),
          "VERSION_TOO_LONG",
          "without a new data key",
        );
      } finally {
        app.close();
      }
    }));
});

describe("a streamed write", () => {
  it("draws what a write in memory draws from the random source", () => {
    const drawn = (stream: boolean, create: boolean): number => {
      const random = new CountingRandom();
      const c = newContainer(random);
      try {
        c.encryption.addPassword("pw");
        const before = random.n;
        const content = stream ? meddler(() => {}) : bytes(streamText);
        if (create) {
          c.createFile(Id.root, "s", { content, sealedName: true, ...sealed });
        } else {
          c.write(c.createFile(Id.root, "a"), content, sealed);
        }
        const got = random.n - before;
        assert.equal(text(c.read(c.children(Id.root)[0]!.id)), streamText);
        return got;
      } finally {
        c.close();
      }
    };
    for (const create of [false, true]) {
      const inMemory = drawn(false, create);
      assert.ok(inMemory > 0);
      assert.equal(drawn(true, create), inMemory, create ? "createFile" : "write");
    }
  });

  it("fails with the error of its source as it is, and changes nothing", () => {
    const other = newContainer();
    try {
      withContainer((c) => {
        const f = c.createFile(Id.root, "a");
        const notFound = errorOf(() => c.node(Id.parse("01".padEnd(32, "0"))));
        assert.ok(notFound instanceof AmqhoraError && notFound.code === "NOT_FOUND");
        for (const want of [notFound, new ContentChangedError(), new Error("broken")]) {
          const failing = function* (): Generator<Uint8Array> {
            yield bytes("abcdefgh");
            throw want;
          };
          assert.equal(
            errorOf(() => c.write(f, failing(), plain)),
            want,
          );
          assert.equal(
            errorOf(() => c.createFile(Id.root, "b", { content: failing(), ...plain })),
            want,
          );
        }
        // a reader of the library as the source: content that is damaged, or goes
        const damaged = other.createFile(Id.root, "damaged", { content: bytes(streamText), ...plain });
        dbOf(other).run("UPDATE blob_chunks SET data = x'00' WHERE seq = 1");
        assert.equal(
          codeOf(() => c.write(f, other.openReader(damaged), plain)),
          "CORRUPT",
        );
        assert.equal(
          codeOf(() => c.createFile(Id.root, "h", { content: other.openReader(damaged), ...plain })),
          "CORRUPT",
        );
        const going = other.createFile(Id.root, "going", { content: bytes("other content of a few chunks"), ...plain });
        other.encryption.addPassword("pw");
        const r = other.openReader(going);
        const source = (function* () {
          let first = true;
          for (const part of r) {
            yield part;
            if (first) other.encryption.seal(going);
            first = false;
          }
        })();
        assert.ok(errorOf(() => c.write(f, source, plain)) instanceof ContentChangedError);
        assert.deepEqual(c.versions(f), []);
        assert.equal(c.children(Id.root).length, 1);
        assert.equal(dumpForTesting(c).blobs.length, 0);
      });
    } finally {
      other.close();
    }
  });

  it("refuses a piece that is not a Uint8Array", () =>
    withContainer((c) => {
      const f = c.createFile(Id.root, "a");
      assert.throws(() => c.write(f, ["text" as unknown as Uint8Array], plain), InvalidArgumentError);
      assert.deepEqual(c.versions(f), []);
    }));
});

describe("a streamed createFile", () => {
  it("stores what createFile with content in memory stores", () =>
    withContainer((c) => {
      const a = c.createFile(Id.root, "a", { content: bytes(streamText), ...plain });
      const pieces = [streamText.slice(0, 1), streamText.slice(1, 10), "", ...streamText.slice(10)].map(bytes);
      const b = c.createFile(Id.root, "a b ü", { content: pieces, ...plain, comment: "c" });
      assert.ok(c.nodeAt("a b ü").id.equals(b));
      const [v] = c.versions(b);
      assert.ok(c.node(b).head!.equals(v!.id));
      assert.equal(v!.label, "1");
      assert.equal(v!.comment, "c");
      assert.equal(text(c.read(b)), streamText);
      assert.equal(dumpForTesting(c).blobs.length, 1);
      assert.equal(c.version(c.node(a).head!).hash, v!.hash);
    }));

  it("checks in the order of createFile with content before it reads", () =>
    withContainer((c) => {
      const file = c.createFile(Id.root, "taken");
      const cases: [Id, string, object, string][] = [
        [Id.root, "x/y", { mediaType: "nope" }, "INVALID_NAME"],
        [Id.root, "", { mediaType: "nope" }, "INVALID_NAME"],
        [file, "y", { mediaType: "nope" }, "NOT_A_FOLDER"],
        [Id.root, "taken", { mediaType: "nope" }, "NAME_TAKEN"],
        [Id.root, "new", { mediaType: "nope" }, "INVALID_MEDIA_TYPE"],
        [Id.root, "new", sealed, "NOT_ENCRYPTED"],
      ];
      for (const [parent, name, options, want] of cases) {
        assert.equal(
          codeOf(() => c.createFile(parent, name, { content: unreadable(), ...options })),
          want,
          name,
        );
      }
      assert.equal(c.children(Id.root).length, 1);
    }));

  it("leaves no file when the source fails, and the name stays free", () =>
    withContainer((c) => {
      const broken = (function* () {
        yield bytes(streamText);
        throw new Error("broken");
      })();
      assert.throws(() => c.createFile(Id.root, "a", { content: broken, ...plain }), /broken/);
      const d = dumpForTesting(c);
      assert.equal(d.nodes.length, 1);
      assert.equal(d.blobs.length, 0);
      c.createFile(Id.root, "a", { content: [bytes(streamText)], ...plain });
    }));
});

describe("writeFrom and createFileFrom", () => {
  async function* slowly(content: string, between: () => void = () => {}): AsyncGenerator<Uint8Array> {
    for (let i = 0; i < content.length; i += 3) {
      await new Promise((r) => setImmediate(r));
      if (i === 3) between();
      yield bytes(content.slice(i, i + 3));
    }
  }

  it("store what write stores, from an async source or a Node stream", () =>
    withContainerAsync(async (c) => {
      const f = c.createFile(Id.root, "a");
      const v = await c.writeFrom(f, slowly(streamText), plain);
      assert.ok(c.node(f).head!.equals(v));
      assert.equal(text(c.read(f)), streamText);
      const g = await c.createFileFrom(Id.root, "b", Readable.from([Buffer.from("ab"), Buffer.from("cd")]), {
        ...plain,
        comment: "c",
      });
      assert.equal(text(c.read(g)), "abcd");
      assert.equal(c.versions(g)[0]!.comment, "c");
      // an ordinary iterable works too
      await c.writeFrom(f, [bytes("sync")], plain);
      assert.equal(text(c.read(f)), "sync");
    }));

  it("let other calls run while the source is read, and check again at the end", () =>
    withContainerAsync(async (c) => {
      const f = c.createFile(Id.root, "a");
      const v = await c.writeFrom(
        f,
        slowly(streamText, () => c.createFolder(Id.root, "meanwhile")),
        plain,
      );
      assert.equal(c.version(v).label, "1");
      assert.equal(c.children(Id.root).length, 2);
      // the name is taken while the source is read
      await assert.rejects(
        c.createFileFrom(
          Id.root,
          "b",
          slowly(streamText, () => c.createFolder(Id.root, "b")),
          plain,
        ),
        { code: "NAME_TAKEN" },
      );
      // the file goes to the trash while the source is read
      await assert.rejects(
        c.writeFrom(
          f,
          slowly(streamText, () => c.trash.delete(f)),
          plain,
        ),
        { code: "IN_TRASH" },
      );
      assert.equal(c.versions(f).length, 1);
      assert.equal(dumpForTesting(c).blobs.length, 1);
    }));

  it("check before they read, and leave nothing when the source fails", () =>
    withContainerAsync(async (c) => {
      const folder = c.createFolder(Id.root, "f");
      let read = false;
      const source = (async function* () {
        read = true;
        yield bytes("x");
      })();
      await assert.rejects(c.writeFrom(folder, source, plain), { code: "NOT_A_FILE" });
      await assert.rejects(c.createFileFrom(Id.root, "f", source, plain), { code: "NAME_TAKEN" });
      assert.equal(read, false);
      const failing = (async function* () {
        yield bytes(streamText);
        throw new Error("broken");
      })();
      await assert.rejects(c.createFileFrom(Id.root, "a", failing, plain), /broken/);
      assert.equal(dumpForTesting(c).nodes.length, 2);
      assert.equal(dumpForTesting(c).blobs.length, 0);
    }));

  it("end with ClosedError when the container is closed while the source is read", async () => {
    const c = newContainer();
    const f = c.createFile(Id.root, "a");
    await assert.rejects(
      c.writeFrom(
        f,
        slowly(streamText, () => c.close()),
        plain,
      ),
      ClosedError,
    );
    assert.equal(c.isClosed, true);
  });

  it("run side by side, each with its own staged content", () =>
    withContainerAsync(async (c) => {
      const files = ["a", "b", "c", "d", "e"].map((name) => c.createFile(Id.root, name));
      const contents = files.map((_, i) => `${i}`.repeat(10 + i));
      await Promise.all(files.map((f, i) => c.writeFrom(f, slowly(contents[i]!), plain)));
      await Promise.all([
        c.createFileFrom(Id.root, "x", slowly("first new file")),
        c.createFileFrom(Id.root, "y", slowly("second new file")),
      ]);
      files.forEach((f, i) => assert.equal(text(c.read(f)), contents[i]));
      assert.equal(text(c.read(c.nodeAt("x").id)), "first new file");
      assert.equal(text(c.read(c.nodeAt("y").id)), "second new file");
      // two for the same new name: one of them finds it taken at the end
      const results = await Promise.allSettled([
        c.createFileFrom(Id.root, "z", slowly("one")),
        c.createFileFrom(Id.root, "z", slowly("two")),
      ]);
      assert.deepEqual(
        results.map((r) => r.status),
        ["fulfilled", "rejected"],
      );
      assert.equal((results[1] as PromiseRejectedResult).reason.code, "NAME_TAKEN");
      assert.equal(dbOf(c).value("SELECT count(*) FROM temp.amqhora_stage"), 0);
    }));

  it("take a reader of another container, and a reader is a Node stream", () =>
    withContainerAsync(async (c) => {
      const f = c.createFile(Id.root, "a", { content: bytes(streamText), ...plain });
      const g = await c.createFileFrom(Id.root, "b", c.openReader(f));
      assert.equal(text(c.read(g)), streamText);
      const parts: Buffer[] = [];
      for await (const part of Readable.from(c.openReader(f, { start: 2, end: 9 }))) parts.push(part as Buffer);
      assert.equal(Buffer.concat(parts).toString(), "2345678");
    }));

  it("refuses a source that is not iterable", () =>
    withContainerAsync(async (c) => {
      const f = c.createFile(Id.root, "a");
      await assert.rejects(c.writeFrom(f, 42 as unknown as Iterable<Uint8Array>), InvalidArgumentError);
      await assert.rejects(
        c.createFileFrom(Id.root, "b", null as unknown as Iterable<Uint8Array>),
        InvalidArgumentError,
      );
    }));
});
