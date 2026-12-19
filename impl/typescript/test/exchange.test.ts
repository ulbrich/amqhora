// Exchange beyond the conformance tests: round trips of large content in
// small chunks, what a folder import skips or refuses, read-only containers,
// paths that exist or appear meanwhile, file times and permissions of a
// folder export, portable names, damaged content and deflate data, and clean
// copies, also failing ones.

import assert from "node:assert/strict";
import { existsSync, mkdirSync, readdirSync, readFileSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, it } from "node:test";
import { deflateRawSync, deflateSync } from "node:zlib";
import { Container, DamagedArchiveError, Id, memory, UnportableNameError, Uuidv7Source } from "../src/index.ts";
import { portableName, portableNameKey, renameNew } from "../src/exchange.ts";
import { inflate } from "../src/inflate.ts";
import { createForTesting, dumpForTesting } from "../src/testing.ts";
import { bytes, codeOf, dbOf, tempDir, text } from "./helpers.ts";

const dir = tempDir();
let n = 0;
const next = (name: string): string => join(dir, `${++n}-${name}`);

/** Content of a given size that deflates well but not to nothing. */
function sample(size: number): Uint8Array {
  const out = new Uint8Array(size);
  for (let i = 0; i < size; i++) out[i] = (i * 7 + (i >> 5)) & 0xff;
  return out;
}

function withContainer(f: (c: Container) => void, chunkSize = 16): void {
  const c = Container.create(memory, { chunkSize });
  try {
    f(c);
  } finally {
    c.close();
  }
}

describe("export and import", () => {
  for (const format of ["zip", "sqlar", "folder"] as const) {
    it(`round-trips content larger than a chunk through ${format}`, () =>
      withContainer((c) => {
        const docs = c.createFolder(Id.root, "Docs");
        c.createFile(docs, "big.bin", { content: sample(1000) });
        c.createFile(docs, "empty.txt");
        c.createFolder(docs, "Sub");
        const path = next(`export.${format}`);
        assert.equal(c.exportTo(path, format), 2);
        const into = c.createFolder(Id.root, "Back");
        assert.equal(c.importFrom(path, format, { into }), 2);
        const back = c.nodeAt("Back/Docs/big.bin");
        assert.ok(Buffer.from(sample(1000)).equals(c.read(back.id)!));
        assert.equal(c.read(c.nodeAt("Back/Docs/empty.txt").id)!.length, 0);
        assert.equal(c.nodeAt("Back/Docs/Sub").kind, "folder");
      }));
  }

  it("gives a file in a folder export the time of its version, to the millisecond", () =>
    withContainer((c) => {
      const f = c.createFile(Id.root, "a.txt", { content: bytes("a") });
      const path = next("folder");
      c.exportTo(path, "folder");
      const ns = statSync(join(path, "a.txt"), { bigint: true }).mtimeNs;
      assert.equal(ns / 1_000_000n, BigInt(c.version(c.node(f).head!).createdAt));
    }));

  it("never writes to a path that exists", () =>
    withContainer((c) => {
      for (const format of ["zip", "sqlar", "folder"] as const) {
        const path = next(format);
        writeFileSync(path, "keep");
        assert.throws(() => c.exportTo(path, format), { code: "EEXIST" });
        assert.equal(readFileSync(path, "utf8"), "keep");
      }
    }));

  it("leaves nothing behind when a sealed file cannot be read", () =>
    withContainer((c) => {
      c.encryption.addPassword("pw");
      c.createFile(Id.root, "a", { content: bytes("secret"), sealing: "sealed" });
      c.encryption.lock();
      for (const format of ["zip", "sqlar", "folder"] as const) {
        const path = next(format);
        assert.equal(
          codeOf(() => c.exportTo(path, format)),
          "LOCKED",
        );
        assert.equal(existsSync(path), false);
      }
    }));

  it("skips symbolic links of a folder and reads files by the bytes of their names", () =>
    withContainer((c) => {
      const path = next("in");
      mkdirSync(path);
      writeFileSync(join(path, "b.txt"), "b");
      writeFileSync(join(path, "a.txt"), "a");
      symlinkSync("a.txt", join(path, "link"));
      symlinkSync("/", join(path, "outside"));
      assert.equal(c.importFrom(path, "folder"), 2);
      assert.deepEqual(
        c.children(Id.root).map((x) => x.name),
        ["a.txt", "b.txt"],
      );
    }));

  it("refuses a name in a folder that is not UTF-8 as INVALID_NAME", (t) =>
    withContainer((c) => {
      const path = next("in");
      mkdirSync(path);
      try {
        writeFileSync(Buffer.concat([Buffer.from(`${path}/`), Buffer.from([0x61, 0xff])]), "x");
      } catch (e) {
        // macOS (APFS) refuses a name that is not UTF-8, so no folder there can hold one
        if ((e as NodeJS.ErrnoException).code !== "EILSEQ") throw e;
        t.skip("the file system refuses names that are not UTF-8");
        return;
      }
      assert.equal(
        codeOf(() => c.importFrom(path, "folder")),
        "INVALID_NAME",
      );
    }));

  it("fails with the file system's error for a folder that is missing or a file", () =>
    withContainer((c) => {
      assert.throws(() => c.importFrom(next("missing"), "folder"), { code: "ENOENT" });
      const file = next("file");
      writeFileSync(file, "x");
      assert.throws(() => c.importFrom(file, "folder"), { code: "ENOTDIR" });
      assert.throws(() => c.importFrom(dir, "zip"), { code: "EISDIR" });
      assert.throws(() => c.importFrom(dir, "sqlar"), { code: "EISDIR" });
    }));

  it("refuses a file that is no SQLite database as a damaged archive", () =>
    withContainer((c) => {
      const file = next("not.sqlar");
      writeFileSync(file, "this is not a database, just some text that is long enough to be read");
      assert.throws(() => c.importFrom(file, "sqlar"), DamagedArchiveError);
    }));

  it("fails on a read-only container before it reads the archive", () => {
    const path = next("ro.amqhora");
    Container.create(path).close();
    const c = Container.open(path, { readOnly: true });
    try {
      assert.throws(
        () => c.importFrom(next("missing.zip"), "zip"),
        (e: Error & { errcode?: number }) => (e.errcode! & 0xff) === 8, // SQLITE_READONLY
      );
    } finally {
      c.close();
    }
  });

  it("runs the media-type callback before the import, and it may read the container", () =>
    withContainer((c) => {
      const zip = next("a.zip");
      c.createFile(Id.root, "a.txt", { content: bytes("a") });
      c.exportTo(zip, "zip");
      const into = c.createFolder(Id.root, "In");
      const seen: string[] = [];
      c.importFrom(zip, "zip", {
        into,
        mediaTypeOf: (p) => {
          seen.push(`${p} ${c.children(into).length}`);
          return "text/plain";
        },
      });
      assert.deepEqual(seen, ["a.txt 0"]);
      assert.equal(c.version(c.nodeAt("In/a.txt").head!).mediaType, "text/plain");
    }));
});

describe("inflating", () => {
  const data = sample(200_000);
  const collect = (input: Uint8Array, raw: boolean, size: number): Uint8Array =>
    Buffer.concat([...inflate([input], raw, size)]);

  it("gives what was deflated, raw and in the zlib format", () => {
    assert.deepEqual(new Uint8Array(collect(deflateRawSync(data), true, data.length)), data);
    assert.deepEqual(new Uint8Array(collect(deflateSync(data), false, data.length)), data);
  });

  it("refuses data after the end, data cut off, a wrong checksum and more than declared", () => {
    const raw = deflateRawSync(data);
    assert.throws(() => collect(Buffer.concat([raw, Buffer.from([0])]), true, data.length), DamagedArchiveError);
    assert.throws(() => collect(raw.subarray(0, raw.length - 3), true, data.length), DamagedArchiveError);
    assert.throws(() => collect(raw, true, data.length - 1), DamagedArchiveError);
    assert.throws(() => collect(raw, true, data.length + 1), DamagedArchiveError);
    const z = Buffer.from(deflateSync(data));
    z[z.length - 1] ^= 1;
    assert.throws(() => collect(z, false, data.length), DamagedArchiveError);
  });
});

describe("clean copies", () => {
  it("leave out the trash, old versions, tombstones and container signatures, with a new ID", () => {
    const path = next("source.amqhora");
    const c = Container.create(path, { chunkSize: 16 });
    try {
      const f = c.createFile(Id.root, "f", { content: bytes("one") });
      c.write(f, bytes("two"));
      const gone = c.createFile(Id.root, "gone", { content: bytes("in the trash") });
      c.trash.delete(gone);
      c.setDeletable(gone, false);
      const purged = c.createFolder(Id.root, "purged");
      c.trash.delete(purged);
      c.trash.purge(purged);
      const copy = next("clean.amqhora");
      c.maintenance.cleanCopy(copy);
      assert.throws(() => c.maintenance.cleanCopy(copy), { code: "EEXIST" });
      const d = Container.open(copy);
      try {
        const dump = dumpForTesting(d);
        assert.notEqual(d.info.containerId.hex, c.info.containerId.hex);
        assert.deepEqual(
          dump.nodes.map((x) => x.name),
          ["", "f"],
        );
        assert.equal(dump.versions.length, 1);
        assert.equal(text(d.read(f)), "two");
        assert.deepEqual(dump.tombstones, []);
      } finally {
        d.close();
      }
      const history = next("history.amqhora");
      c.maintenance.cleanCopy(history, { history: true });
      const h = Container.open(history);
      try {
        assert.equal(h.versions(f).length, 2);
      } finally {
        h.close();
      }
      assert.deepEqual(
        readdirSync(dir).filter((x) => x.endsWith(".tmp")),
        [],
      );
    } finally {
      c.close();
    }
  });
});

/** A new empty folder, to see what an operation leaves in it. */
function folder(): string {
  const path = next("dir");
  mkdirSync(path);
  return path;
}

const formats = ["folder", "zip", "sqlar"] as const;

describe("export targets", () => {
  // Rust rename_does_not_replace, Go TestFolderExportDoesNotReplaceAFolderMadeMeanwhile
  it("never replace a folder made after the check, not even an empty one", () => {
    const d = folder();
    const from = join(d, "from");
    const to = join(d, "to");
    mkdirSync(from);
    writeFileSync(join(from, "f"), "new");
    mkdirSync(to); // made after the check
    assert.throws(() => renameNew(from, to), { code: "EEXIST" });
    assert.deepEqual(readdirSync(to), []);
    assert.equal(readFileSync(join(from, "f"), "utf8"), "new");
    writeFileSync(join(d, "file"), "mine");
    assert.throws(() => renameNew(from, join(d, "file")), { code: "EEXIST" });
    assert.equal(readFileSync(join(d, "file"), "utf8"), "mine");
    // a failed rename leaves no claim behind
    assert.throws(() => renameNew(join(d, "missing"), join(d, "claim")), { code: "ENOENT" });
    assert.equal(existsSync(join(d, "claim")), false);
    renameNew(from, join(d, "new"));
    assert.equal(readFileSync(join(d, "new", "f"), "utf8"), "new");
  });

  // Rust export_target_survives
  it("that exist fail with EEXIST, below a file with ENOTDIR, and stay as they were", () =>
    withContainer((c) => {
      c.createFile(Id.root, "a", { content: bytes("a") });
      const d = folder();
      const out = join(d, "out");
      mkdirSync(out);
      writeFileSync(join(out, "keep.txt"), "mine");
      const taken = join(d, "taken.zip");
      writeFileSync(taken, "mine");
      for (const format of formats) {
        for (const target of [out, taken]) assert.throws(() => c.exportTo(target, format), { code: "EEXIST" });
        // a path below a file cannot be checked: the file system's error
        assert.throws(() => c.exportTo(join(taken, "x"), format), { code: "ENOTDIR" }, format);
        assert.equal(readFileSync(join(out, "keep.txt"), "utf8"), "mine");
        assert.equal(readFileSync(taken, "utf8"), "mine");
      }
      assert.deepEqual(readdirSync(d).sort(), ["out", "taken.zip"]);
    }));

  // Rust exported_folder_has_the_usual_permissions
  it("of a folder export get the usual permissions, and nothing temporary stays", () =>
    withContainer((c) => {
      c.createFolder(Id.root, "sub");
      const d = folder();
      c.exportTo(join(d, "out"), "folder");
      mkdirSync(join(d, "usual"));
      const mode = (p: string): number => statSync(join(d, p)).mode & 0o7777;
      for (const p of ["out", "out/sub"]) assert.equal(mode(p), mode("usual"), p);
      assert.deepEqual(readdirSync(d).sort(), ["out", "usual"]);
    }));

  // Rust export_unportable_names, export_names_differing_in_case, export_names_differing_in_simple_case
  it("of a folder export refuse unportable names and names that differ only in case, leaving nothing", () => {
    const cases: string[][] = [
      ...["a:b", "a\\b", "what?", "star*", 'q"', "<", ">", "pipe|", "dot.", "space ", "CON", "nul.txt"].map((x) => [x]),
      ["Read.me", "read.ME"],
      ["\u0130", "i"],
      ["\u1e9e", "\u00df"],
    ];
    for (const names of cases) {
      withContainer((c) => {
        const docs = c.createFolder(Id.root, "Docs");
        for (const name of names) c.createFile(docs, name, { content: bytes(name) });
        const d = folder();
        assert.throws(() => c.exportTo(join(d, "out"), "folder"), UnportableNameError, names.join(", "));
        assert.deepEqual(readdirSync(d), [], `${names.join(", ")}: left behind`);
        // an archive keeps any name
        c.exportTo(join(d, "out.zip"), "zip");
        c.exportTo(join(d, "out.sqlar"), "sqlar");
      });
    }
  });

  // Rust zip_export_of_damaged_content: content that does not match its hash
  // shows only after it was written; the export is CORRUPT and leaves nothing.
  it("are removed again when content turns out damaged", () =>
    withContainer((c) => {
      c.createFile(Id.root, "a", { content: bytes("abcd".repeat(100)) });
      dbOf(c).run("UPDATE blob_chunks SET data = CAST('abce' AS BLOB) WHERE seq = 99");
      const d = folder();
      for (const format of formats) {
        assert.equal(
          codeOf(() => c.exportTo(join(d, `out.${format}`), format)),
          "CORRUPT",
          format,
        );
      }
      assert.deepEqual(readdirSync(d), []);
    }, 4));
});

describe("export times", () => {
  // Rust export_times
  it("are the time of the version: MS-DOS time and Unix time in a ZIP file, seconds in an SQLite Archive", () => {
    const ms = 1_714_979_290_000; // 2024-05-06 07:08:10 UTC
    const c = createForTesting(memory, { clock: { now: () => ms } });
    try {
      c.createFile(Id.root, "f", { content: bytes("x") });
      const d = folder();
      c.exportTo(join(d, "out"), "folder");
      assert.equal(statSync(join(d, "out", "f"), { bigint: true }).mtimeNs, BigInt(ms) * 1_000_000n);
      c.exportTo(join(d, "out.sqlar"), "sqlar");
      const db = new DatabaseSync(join(d, "out.sqlar"), { readOnly: true });
      try {
        assert.deepEqual(
          { ...db.prepare("SELECT mode, mtime, sz, data FROM sqlar WHERE name = 'f'").get() },
          { mode: 0o100644, mtime: ms / 1000, sz: 1, data: new Uint8Array(bytes("x")) },
        );
      } finally {
        db.close();
      }
    } finally {
      c.close();
    }
  });

  // Rust file_times_of_any_millisecond: any time becomes a file time, to the
  // millisecond where the file system holds it, also before 1970 (Node takes
  // a negative number of seconds for the current time).
  it("of a folder export hold any millisecond, also before 1970", () => {
    for (const ms of [0, 1, -1, -1877, 999, 1_700_000_000_123, 4_102_444_800_123, -2_147_483_648_000]) {
      const c = createForTesting(memory, { clock: { now: () => ms } });
      try {
        c.createFile(Id.root, "f", { content: bytes("x") });
        const out = join(folder(), "out");
        c.exportTo(out, "folder");
        const ns = statSync(join(out, "f"), { bigint: true }).mtimeNs;
        const floor = ns >= 0n ? ns / 1_000_000n : -((-ns + 999_999n) / 1_000_000n);
        assert.equal(floor, BigInt(ms), `${ms}: ${ns} ns`);
      } finally {
        c.close();
      }
    }
    // beyond what a file system holds: no failure
    for (const ms of [8.64e15, -8.64e15]) {
      const c = createForTesting(memory, { clock: { now: () => ms } });
      try {
        c.createFile(Id.root, "f", { content: bytes("x") });
        c.exportTo(join(folder(), "out"), "folder");
      } finally {
        c.close();
      }
    }
  });
});

describe("portable names", () => {
  // Go TestPortableName, Rust reserved_names
  it("leave out what Windows refuses or reserves", () => {
    const want: Record<string, boolean> = {
      "a.txt": true,
      "Read me": true,
      über: true,
      ".hidden": true,
      "a:b": false,
      "a\\b": false,
      "what?": false,
      "star*": false,
      'q"': false,
      "<": false,
      ">": false,
      "pipe|": false,
      "dot.": false,
      "space ": false,
      CON: false,
      "nul.txt": false,
      Com1: false,
      "lpt\u00b9.x": false,
      "aux.": false,
      "con.a\nb": false,
      COM: true,
      com10: true,
      console: true,
      "x.con": true,
      com: true,
      lpt0: false,
      "lpt\u00b9\u00b2": true,
    };
    for (const [name, portable] of Object.entries(want)) assert.equal(portableName(name), portable, name);
  });

  // Go TestPortableNameKey, Rust simple_lowercase_mapping (decision D4)
  it("compare by the simple lowercase mapping of each character", () => {
    const want: Record<string, string> = {
      ABC: "abc",
      "\u0130": "i", // one character, not two
      "\u039f\u0394\u039f\u03a3": "\u03bf\u03b4\u03bf\u03c3", // no final sigma
      "\u03c2": "\u03c2",
      "\u1e9e": "\u00df",
      "Read.ME": "read.me",
    };
    for (const [name, key] of Object.entries(want)) assert.equal(portableNameKey(name), key, name);
    assert.notEqual(portableNameKey("\u00df"), portableNameKey("ss"));
  });
});

describe("clean copies, beyond the first", () => {
  // Rust export_clean_copy: the protection of a node outside the trash stays,
  // and no byte of deleted content is in the file.
  it("keep protections and hold no deleted content", () => {
    const d = folder();
    const c = Container.create(join(d, "c.amqhora"), { chunkSize: 4 });
    try {
      const f = c.createFile(Id.root, "a.bin", { content: bytes("first") });
      c.write(f, bytes("second"));
      c.setDeletable(f, false);
      const gone = c.createFile(Id.root, "gone", { content: bytes("GONEGONE") });
      c.trash.delete(gone);
      const clean = join(d, "clean.amqhora");
      c.maintenance.cleanCopy(clean);
      const k = Container.open(clean);
      try {
        assert.equal(k.node(f).isDeletable, false);
        assert.equal(k.versions(f)[0]!.parent, null);
        assert.deepEqual(k.maintenance.check({ content: true }), []);
      } finally {
        k.close();
      }
      assert.equal(readFileSync(clean).includes("GONE"), false, "the copy holds deleted content");
    } finally {
      c.close();
    }
  });

  // Go and Rust failed_clean_copy_leaves_nothing
  it("that fail leave nothing behind, and a path that exists takes no ID", () => {
    const d = folder();
    let count = 0;
    let failing = false;
    const inner = new Uuidv7Source();
    const ids = {
      nextId(): Id {
        if (failing) throw new Error("no IDs today");
        count++;
        return inner.nextId();
      },
    };
    const c = createForTesting(join(d, "c.amqhora"), { ids });
    try {
      c.createFile(Id.root, "a", { content: bytes("a") });
      writeFileSync(join(d, "taken"), "mine");
      const before = count;
      assert.throws(() => c.maintenance.cleanCopy(join(d, "taken")), { code: "EEXIST" });
      assert.equal(count, before, "a failed check took an ID");
      // fails halfway: the new container ID is taken after the copy is written
      failing = true;
      assert.throws(() => c.maintenance.cleanCopy(join(d, "copy.amqhora")), /no IDs today/);
      failing = false;
      assert.deepEqual(readdirSync(d).sort(), ["c.amqhora", "taken"]);
      c.maintenance.cleanCopy(join(d, "copy.amqhora"));
      assert.deepEqual(readdirSync(d).sort(), ["c.amqhora", "copy.amqhora", "taken"]);
      const copy = Container.open(join(d, "copy.amqhora"));
      try {
        assert.deepEqual(copy.maintenance.check({ content: true }), []);
      } finally {
        copy.close();
      }
      assert.equal(readFileSync(join(d, "taken"), "utf8"), "mine");
    } finally {
      c.close();
    }
  });
});
