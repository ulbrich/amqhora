// Content and versions beyond the conformance tests: chunks, reading ranges,
// damaged content, streamed writes and their sources, and options that do not
// apply.

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { describe, it } from "node:test";
import { Container, Id, InvalidArgumentError, memory } from "../src/index.ts";
import { dumpForTesting } from "../src/testing.ts";
import { bytes, codeOf, dbOf, text } from "./helpers.ts";

function withContainer(chunkSize: number, f: (c: Container) => void): void {
  const c = Container.create(memory, { chunkSize });
  try {
    f(c);
  } finally {
    c.close();
  }
}

function* pieces(...parts: string[]): Generator<Uint8Array> {
  for (const p of parts) yield bytes(p);
}

describe("content", () => {
  it("is stored once, in chunks of the chunk size", () =>
    withContainer(4, (c) => {
      const a = c.createFile(Id.root, "a", { content: bytes("0123456789") });
      const b = c.createFile(Id.root, "b", { content: bytes("0123456789") });
      const d = dumpForTesting(c);
      assert.equal(d.blobs.length, 1);
      assert.deepEqual(d.blobs[0]!.chunks, [4, 4, 2]);
      assert.equal(d.blobs[0]!.hash, createHash("sha256").update("0123456789").digest("hex"));
      assert.equal(text(c.read(a)), "0123456789");
      assert.equal(text(c.read(b)), "0123456789");
    }));

  it("reads null without content and empty for empty content", () =>
    withContainer(4, (c) => {
      const file = c.createFile(Id.root, "a");
      assert.equal(c.read(file), null);
      assert.equal(c.openReader(file).readAll().length, 0);
      assert.throws(() => c.openReader(file, { start: 1 }), InvalidArgumentError);
      c.write(file, new Uint8Array());
      assert.equal(c.read(file)?.length, 0);
      assert.equal(dumpForTesting(c).blobs[0]!.chunks.length, 0);
    }));

  it("reads any range across chunks, and refuses one outside the content", () =>
    withContainer(3, (c) => {
      const content = "abcdefghijk";
      const file = c.createFile(Id.root, "a", { content: bytes(content) });
      for (let start = 0; start <= content.length; start++) {
        for (let end = start; end <= content.length; end++) {
          const r = c.openReader(file, { start, end });
          assert.equal(r.length, end - start);
          assert.equal(text(r.readAll()), content.slice(start, end), `${start}..${end}`);
        }
      }
      assert.equal(text(c.openReader(file, { start: 4 }).readAll()), "efghijk");
      for (const range of [{ start: -1 }, { start: 12 }, { start: 5, end: 4 }, { end: 12 }, { start: 0.5 }]) {
        assert.throws(() => c.openReader(file, range), InvalidArgumentError, JSON.stringify(range));
      }
      assert.equal(
        codeOf(() => c.openReader(Id.root)),
        "NOT_A_FILE",
      );
    }));

  it("reads an older version", () =>
    withContainer(4, (c) => {
      const file = c.createFile(Id.root, "a", { content: bytes("one") });
      const first = c.node(file).head!;
      c.write(file, bytes("two"));
      assert.equal(text(c.readVersion(file, first)), "one");
      assert.equal(text(c.openReader(file, { version: first }).readAll()), "one");
      const other = c.createFile(Id.root, "b", { content: bytes("x") });
      assert.equal(
        codeOf(() => c.readVersion(other, first)),
        "NOT_FOUND",
      );
    }));

  it("finds damaged content when it reads all of it", () =>
    withContainer(4, (c) => {
      const file = c.createFile(Id.root, "a", { content: bytes("0123456789") });
      dbOf(c).run("UPDATE blob_chunks SET data = x'78787878' WHERE seq = 1");
      assert.equal(
        codeOf(() => c.read(file)),
        "CORRUPT",
      );
      assert.equal(
        codeOf(() => c.openReader(file).readAll()),
        "CORRUPT",
      );
      // a part is not checked against the hash
      assert.equal(text(c.openReader(file, { start: 4, end: 8 }).readAll()), "xxxx");
      dbOf(c).run("DELETE FROM blob_chunks WHERE seq = 2");
      assert.equal(
        codeOf(() => c.read(file)),
        "CORRUPT",
      );
    }));

  it("takes the media type of the current version by default", () =>
    withContainer(4, (c) => {
      const file = c.createFile(Id.root, "a", { content: bytes("x") });
      assert.equal(c.version(c.node(file).head!).mediaType, "application/octet-stream");
      c.write(file, bytes("y"), { mediaType: "text/markdown" });
      c.write(file, bytes("z"));
      assert.equal(c.version(c.node(file).head!).mediaType, "text/markdown");
      assert.deepEqual(
        c.versions(file).map((v) => v.label),
        ["1", "2", "3"],
      );
    }));

  it("refuses options that do not apply", () =>
    withContainer(4, (c) => {
      assert.throws(() => c.createFile(Id.root, "a", { mediaType: "text/plain" }), InvalidArgumentError);
      assert.throws(() => c.createFile(Id.root, "a", { comment: "c" }), InvalidArgumentError);
      const file = c.createFile(Id.root, "a", { content: bytes("x") });
      const v = c.node(file).head!;
      assert.throws(
        () => c.revert(file, v, { mediaType: "text/plain" } as unknown as Record<string, never>),
        InvalidArgumentError,
      );
      assert.throws(() => c.write(file, 42 as unknown as Uint8Array), InvalidArgumentError);
      assert.throws(() => c.write(file, bytes("x"), { sealing: "sometimes" as "sealed" }), InvalidArgumentError);
      assert.equal(c.versions(file).length, 1);
    }));
});

describe("streamed writes", () => {
  it("store what a write in memory stores, whatever the pieces", () => {
    const parts = ["", "ab", "", "cdefg", "h", "", "ijklmnopq", ""];
    withContainer(3, (streamed) =>
      withContainer(3, (whole) => {
        const a = streamed.createFile(Id.root, "a", { content: pieces(...parts) });
        streamed.write(a, pieces("xy", "z"));
        const b = whole.createFile(Id.root, "a", { content: bytes(parts.join("")) });
        whole.write(b, bytes("xyz"));
        const da = dumpForTesting(streamed);
        const db = dumpForTesting(whole);
        assert.deepEqual(da.blobs, db.blobs);
        assert.deepEqual(
          da.versions.map((v) => [v.version, v.blob]),
          db.versions.map((v) => [v.version, v.blob]),
        );
        assert.equal(text(streamed.readVersion(a, streamed.versions(a)[0]!.id)), "abcdefghijklmnopq");
      }),
    );
  });

  it("fail before reading the source when a check fails", () =>
    withContainer(4, (c) => {
      const folder = c.createFolder(Id.root, "f");
      let read = false;
      const source = (function* () {
        read = true;
        yield bytes("x");
      })();
      assert.equal(
        codeOf(() => c.write(folder, source)),
        "NOT_A_FILE",
      );
      assert.equal(
        codeOf(() => c.createFile(Id.root, "f", { content: source })),
        "NAME_TAKEN",
      );
      assert.equal(read, false);
    }));

  it("check again at the end and leave nothing when the source fails", () =>
    withContainer(4, (c) => {
      const before = dumpForTesting(c);
      const failing = (function* () {
        yield bytes("abcdef");
        throw new Error("the source failed");
      })();
      assert.throws(() => c.createFile(Id.root, "a", { content: failing }), /the source failed/);
      assert.deepEqual(dumpForTesting(c), before);
      // the source makes the name taken while it is read: the second run of the checks finds it
      const racing = (function* () {
        yield bytes("abc");
        c.createFolder(Id.root, "b");
      })();
      assert.equal(
        codeOf(() => c.createFile(Id.root, "b", { content: racing })),
        "NAME_TAKEN",
      );
      assert.equal(c.children(Id.root).length, 1);
      assert.equal(dumpForTesting(c).blobs.length, 0);
    }));
});

describe("versions", () => {
  it("branch, revert and keep who wrote them", () =>
    withContainer(4, (c) => {
      const file = c.createFile(Id.root, "a.txt");
      c.setKeepCopies(file, null);
      const v1 = c.write(file, bytes("one"), { mediaType: "text/plain", author: "Jane" });
      const v2 = c.write(file, bytes("two"), { comment: "" });
      c.setHead(file, v1);
      const v3 = c.write(file, bytes("branch"));
      assert.deepEqual(
        c.versions(file).map((v) => v.label),
        ["1", "2", "1.1.1"],
      );
      assert.ok(c.node(file).head!.equals(v3));
      assert.equal(text(c.readVersion(file, v2)), "two");
      assert.equal(c.version(v1).createdBy, "Jane");
      assert.equal(c.version(v1).parent, null);
      assert.equal(c.version(v2).comment, null, "an empty comment is none");
      const v4 = c.revert(file, v2, { comment: "Back to two" });
      assert.equal(text(c.read(file)), "two");
      assert.ok(c.version(v4).parent!.equals(v3));
      assert.equal(c.version(v4).comment, "Back to two");
      assert.equal(c.version(v4).mediaType, "text/plain");
    }));

  it("of another file are not found", () =>
    withContainer(4, (c) => {
      const a = c.createFile(Id.root, "a", { content: bytes("A") });
      const b = c.createFile(Id.root, "b", { content: bytes("B") });
      const vb = c.node(b).head!;
      for (const [what, run] of [
        ["setHead", () => c.setHead(a, vb)],
        ["readVersion", () => c.readVersion(a, vb)],
        ["revert", () => c.revert(a, vb)],
        ["openReader", () => c.openReader(a, { version: vb })],
        ["deleteVersion", () => c.trash.deleteVersion(a, vb)],
      ] as const) {
        assert.equal(codeOf(run), "NOT_FOUND", what);
      }
    }));

  it("are pruned to the copies a file keeps", () =>
    withContainer(4, (c) => {
      const file = c.createFile(Id.root, "a.txt");
      assert.equal(c.node(file).keepCopies, 3);
      assert.equal(c.node(c.createFolder(Id.root, "F")).keepCopies, 0);
      // the head and three previous versions stay; the fifth write prunes the first
      const ids = ["one", "two", "three", "four"].map((s) => c.write(file, bytes(s)));
      assert.equal(c.version(ids[0]!).label, "1");
      c.write(file, bytes("five"));
      assert.equal(
        codeOf(() => c.version(ids[0]!)),
        "NOT_FOUND",
      );
      c.setKeepCopies(file, 0);
      assert.equal(
        codeOf(() => c.version(ids[3]!)),
        "NOT_FOUND",
      );
      assert.equal(c.versions(file).length, 1);
      c.setKeepCopies(file, null);
      assert.equal(c.node(file).keepCopies, null);
      c.setKeepCopies(file, 9007199254740993n);
      assert.equal(c.node(file).keepCopies, 9007199254740993n);
      for (const bad of [-2, -1n, 1.5, Number.NaN, 1n << 63n]) {
        assert.throws(() => c.setKeepCopies(file, bad), InvalidArgumentError, String(bad));
      }
      assert.equal(
        codeOf(() => c.setKeepCopies(c.nodeAt("F").id, 1)),
        "NOT_A_FILE",
      );
    }));

  it("in the trash can be read, and go for good with their content", () =>
    withContainer(4, (c) => {
      const file = c.createFile(Id.root, "a.txt");
      c.setKeepCopies(file, null);
      const v1 = c.write(file, bytes("one"));
      const v2 = c.write(file, bytes("two"));
      assert.equal(
        codeOf(() => c.trash.deleteVersion(file, v2)),
        "IS_HEAD",
      );
      c.trash.deleteVersion(file, v1);
      assert.notEqual(c.version(v1).deletedAt, null);
      assert.equal(text(c.readVersion(file, v1)), "one");
      c.trash.empty();
      assert.equal(c.version(v2).parent, null, "the child of a hard-deleted version keeps its parent");
      c.maintenance.collectGarbage();
      assert.equal(dumpForTesting(c).blobs.length, 1);
    }));

  it("refuse an empty media type, and a write to a folder", () =>
    withContainer(4, (c) => {
      const f = c.createFile(Id.root, "a");
      assert.equal(
        codeOf(() => c.write(f, new Uint8Array(), { mediaType: "" })),
        "INVALID_MEDIA_TYPE",
      );
      const folder = c.createFolder(Id.root, "F");
      assert.equal(
        codeOf(() => c.read(folder)),
        "NOT_A_FILE",
      );
      assert.equal(
        codeOf(() => c.write(folder, bytes("x"))),
        "NOT_A_FILE",
      );
    }));
});
