// Import beyond the conformance tests: files and folders swapped or changed
// between the listing and the reading of a folder import, archives that
// inflate beyond what they declare or cannot be read, large entries, updates
// of sealed and plain files, keys that change in the media-type callback,
// SQLite Archives with crafted tables, and paths too deep to import.

import assert from "node:assert/strict";
import {
  appendFileSync,
  chmodSync,
  mkdirSync,
  readFileSync,
  renameSync,
  rmSync,
  symlinkSync,
  truncateSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { execFileSync } from "node:child_process";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { afterEach, describe, it } from "node:test";
import { crc32, deflateRawSync, deflateSync } from "node:zlib";
import { type Container, DamagedArchiveError, Id, memory } from "../src/index.ts";
import { relativeOpenForTesting } from "../src/exchange.ts";
import { createForTesting, dumpForTesting } from "../src/testing.ts";
import { bytes, codeOf, tempDir, text } from "./helpers.ts";

const dir = tempDir();
let n = 0;
const next = (name: string): string => join(dir, `${++n}-${name}`);
const cheap = { argon2: { memoryKiB: 8, passes: 1 } };

function withContainer(f: (c: Container) => void, chunkSize = 4): void {
  const c = createForTesting(memory, { chunkSize, ...cheap });
  try {
    f(c);
  } finally {
    c.close();
  }
}

/** A new folder holding the files, by "/"-separated path. */
function folderOf(files: Record<string, string | Uint8Array>): string {
  const root = next("src");
  mkdirSync(root);
  for (const [path, content] of Object.entries(files)) {
    mkdirSync(join(root, path, ".."), { recursive: true });
    writeFileSync(join(root, path), content);
  }
  return root;
}

/** One entry of rawZip. */
interface RawEntry {
  name: string | Uint8Array;
  data?: Uint8Array;
  deflate?: boolean;
  localExtra?: Uint8Array;
  centralExtra?: Uint8Array;
}

/** A ZIP file of the entries, byte by byte; a local header's extra field may differ from its directory record's. */
function rawZip(entries: RawEntry[]): Uint8Array {
  const out: Buffer[] = [];
  const central: Buffer[] = [];
  let offset = 0;
  let centralSize = 0;
  for (const e of entries) {
    const name = typeof e.name === "string" ? Buffer.from(e.name) : Buffer.from(e.name);
    const data = e.data ?? new Uint8Array();
    const stored = e.deflate === true ? deflateRawSync(data) : Buffer.from(data);
    const localExtra = Buffer.from(e.localExtra ?? []);
    const centralExtra = Buffer.from(e.centralExtra ?? []);
    const crc = crc32(data) >>> 0;
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(e.deflate === true ? 8 : 0, 8);
    local.writeUInt16LE(0x21, 12);
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(stored.length, 18);
    local.writeUInt32LE(data.length, 22);
    local.writeUInt16LE(name.length, 26);
    local.writeUInt16LE(localExtra.length, 28);
    out.push(local, name, localExtra, stored);
    const record = Buffer.alloc(46);
    record.writeUInt32LE(0x02014b50, 0);
    record.writeUInt16LE(20, 4);
    record.writeUInt16LE(20, 6);
    record.writeUInt16LE(e.deflate === true ? 8 : 0, 10);
    record.writeUInt16LE(0x21, 14);
    record.writeUInt32LE(crc, 16);
    record.writeUInt32LE(stored.length, 20);
    record.writeUInt32LE(data.length, 24);
    record.writeUInt16LE(name.length, 28);
    record.writeUInt16LE(centralExtra.length, 30);
    record.writeUInt32LE(offset, 42);
    central.push(record, name, centralExtra);
    offset += 30 + name.length + localExtra.length + stored.length;
    centralSize += 46 + name.length + centralExtra.length;
  }
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(entries.length, 8);
  end.writeUInt16LE(entries.length, 10);
  end.writeUInt32LE(centralSize, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...out, ...central, end]);
}

/** Changes every local header (signature 0x04034b50) and directory record (0x02014b50) of a ZIP file. */
function patchZip(zip: Uint8Array, f: (signature: number, b: Buffer, at: number) => void): Uint8Array {
  const b = Buffer.from(zip);
  for (let i = 0; i + 4 <= b.length; i++) {
    const signature = b.readUInt32LE(i);
    if (signature === 0x04034b50 || signature === 0x02014b50) f(signature, b, i);
  }
  return b;
}

/** A new SQLite Archive made by the statements. */
function sqlarOf(...statements: [string, ...unknown[]][]): string {
  const path = next("a.sqlar");
  const db = new DatabaseSync(path);
  try {
    for (const [sql, ...values] of statements) db.prepare(sql).run(...(values as never[]));
  } finally {
    db.close();
  }
  return path;
}

const sqlarTable = "CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)";

describe("folder import", () => {
  afterEach(() => relativeOpenForTesting(undefined));

  // On Linux the files are opened through /proc/self/fd, as openat does;
  // elsewhere the folders on the way are checked with lstat. Both run here.
  for (const [mode, relative] of [
    ["through the folders opened", true],
    ["with the folders checked", false],
  ] as const) {
    // Go TestFolderImportRefusesAFileSwappedAfterTheListing, Rust folder_import_reads_only_the_files_it_listed
    // /proc/self/fd exists on Linux only
    const skip = relative && process.platform !== "linux";
    it(`reads only the files it listed, ${mode}`, { skip }, () => {
      relativeOpenForTesting(relative);
      const secret = next("secret");
      writeFileSync(secret, "secret");
      const swaps: [string, (path: string) => void][] = [
        [
          "a link",
          (p) => {
            unlinkSync(p);
            symlinkSync(secret, p);
          },
        ],
        [
          "another file",
          (p) => {
            // the old file stays, so that the new one cannot get its inode
            renameSync(p, `${p}.old`);
            writeFileSync(p, "mine");
          },
        ],
        [
          "a FIFO",
          (p) => {
            unlinkSync(p);
            execFileSync("mkfifo", [p]);
          },
        ],
      ];
      for (const [what, swap] of swaps) {
        withContainer((c) => {
          const root = folderOf({ a: "mine", b: "mine" });
          const err = (() => {
            try {
              c.importFrom(root, "folder", {
                mediaTypeOf: (p) => {
                  if (p === "a") swap(join(root, "a"));
                  return "text/plain";
                },
              });
              return null;
            } catch (e) {
              return e;
            }
          })();
          assert.ok(err instanceof DamagedArchiveError, `${what}: ${String(err)}`);
          assert.deepEqual(c.children(Id.root), [], `${what}: imported`);
        });
      }
      // a file that is still the one listed is read
      withContainer((c) => {
        const root = folderOf({ a: "mine" });
        assert.equal(c.importFrom(root, "folder"), 1);
        assert.equal(text(c.read(c.nodeAt("a").id)), "mine");
      });
    });

    // Go TestFolderImportRefusesAFolderSwappedAfterTheListing, Rust folder_import_refuses_a_folder_swapped_after_the_listing
    it(`refuses a folder on the way swapped after the listing, ${mode}`, { skip }, () => {
      relativeOpenForTesting(relative);
      for (const swap of ["link to the moved folder", "link elsewhere", "other folder"]) {
        withContainer((c) => {
          const base = next("swap");
          const root = join(base, "in");
          mkdirSync(join(root, "a", "b"), { recursive: true });
          writeFileSync(join(root, "a", "b", "f"), "plain");
          mkdirSync(join(base, "outside", "b"), { recursive: true });
          writeFileSync(join(base, "outside", "b", "f"), "secret");
          let swapped = false;
          const err = (() => {
            try {
              c.importFrom(root, "folder", {
                mediaTypeOf: () => {
                  if (!swapped) {
                    swapped = true;
                    const a = join(root, "a");
                    const moved = join(base, "moved");
                    renameSync(a, moved);
                    // a link to the moved folder leads to the very file listed
                    if (swap === "link to the moved folder") symlinkSync(moved, a);
                    else if (swap === "link elsewhere") symlinkSync(join(base, "outside"), a);
                    else renameSync(join(base, "outside"), a);
                  }
                  return "text/plain";
                },
              });
              return null;
            } catch (e) {
              return e;
            }
          })();
          assert.ok(err instanceof DamagedArchiveError, `${swap}: ${String(err)}`);
          assert.deepEqual(c.children(Id.root), [], `${swap}: imported`);
        });
      }
    });
  }

  // Rust imported_content_of_another_length_fails: a file longer or shorter
  // than listed, within a chunk or beyond, fails, and nothing is stored.
  it("refuses a file that grew or shrank after the listing", () => {
    for (const [what, change] of [
      ["one byte more", (p: string) => appendFileSync(p, "x")],
      ["a chunk more", (p: string) => appendFileSync(p, "0123456789")],
      ["one byte less", (p: string) => truncateSync(p, 9)],
      ["a chunk less", (p: string) => truncateSync(p, 3)],
    ] as const) {
      withContainer((c) => {
        const root = folderOf({ f: "0123456789" });
        const before = dumpForTesting(c);
        assert.throws(
          () =>
            c.importFrom(root, "folder", {
              mediaTypeOf: () => {
                change(join(root, "f"));
                return "text/plain";
              },
            }),
          DamagedArchiveError,
          what,
        );
        assert.deepEqual(dumpForTesting(c), before, `${what}: the failed import left changes`);
      });
    }
  });

  // Rust import_unreadable_archives (the folder part), import_skips_symlinks: a folder import of what is no folder
  it("lists a link as the root, and fails on a missing one", () =>
    withContainer((c) => {
      const root = folderOf({ "x/y.txt": "y" });
      const link = next("link");
      symlinkSync(root, link);
      assert.equal(c.importFrom(link, "folder"), 1);
      rmSync(root, { recursive: true });
      assert.throws(() => c.importFrom(link, "folder"), { code: "ENOENT" });
    }));

  // Rust import_empty_media_type_fails
  it("fails with INVALID_MEDIA_TYPE for an empty media type from the callback", () =>
    withContainer((c) => {
      const root = folderOf({ a: "x" });
      assert.equal(
        codeOf(() => c.importFrom(root, "folder", { mediaTypeOf: () => "" })),
        "INVALID_MEDIA_TYPE",
      );
      assert.deepEqual(c.children(Id.root), []);
    }));
});

describe("untrusted archives", () => {
  // Go TestImportZIPLargerThanDeclared, TestImportSQLarLargerThanDeclared; Rust import_*_larger_than_declared
  it("stop inflating at the declared size: a ZIP bomb and an SQLite Archive bomb", () =>
    withContainer((c) => {
      const zeros = new Uint8Array(32 << 20);
      const zip = next("bomb.zip");
      writeFileSync(
        zip,
        patchZip(rawZip([{ name: "zeros", data: zeros, deflate: true }]), (sig, b, at) =>
          b.writeUInt32LE(1000, at + (sig === 0x04034b50 ? 22 : 24)),
        ),
      );
      assert.throws(() => c.importFrom(zip, "zip"), DamagedArchiveError);
      const sqlar = sqlarOf(
        [sqlarTable],
        ["INSERT INTO sqlar VALUES ('zeros', 33188, 0, 1000, ?)", deflateSync(zeros)],
      );
      assert.throws(() => c.importFrom(sqlar, "sqlar"), DamagedArchiveError);
      assert.deepEqual(c.children(Id.root), []);
    }));

  // Go TestImportZIPDataOutsideTheFile, Rust import_zip_data_outside_the_file
  it("refuse a ZIP entry whose data lies outside the file", () =>
    withContainer((c) => {
      const zip = next("lie.zip");
      writeFileSync(
        zip,
        patchZip(rawZip([{ name: "a", data: bytes("hello hello hello") }]), (sig, b, at) => {
          if (sig === 0x02014b50) b.writeUInt32LE(0xf0000000, at + 20);
        }),
      );
      assert.throws(() => c.importFrom(zip, "zip"), DamagedArchiveError);
      assert.deepEqual(c.children(Id.root), []);
    }));

  // Go TestImportZIP64InLocalHeaderRefused, Rust import_zip64_in_local_header_refused
  it("refuse a ZIP64 extra field only in a local header, first or second; another field is ignored", () => {
    const zip64 = Buffer.alloc(20);
    zip64.writeUInt16LE(1, 0);
    zip64.writeUInt16LE(16, 2);
    zip64.writeBigUInt64LE(1n, 4);
    zip64.writeBigUInt64LE(1n, 12);
    const other = new Uint8Array([0x75, 0x78, 4, 0, 0, 0, 0, 0]);
    const f = (extra: Uint8Array): RawEntry => ({ name: "f", data: bytes("x"), localExtra: extra });
    for (const [what, entries, refused] of [
      ["first", [f(zip64)], true],
      ["second", [{ name: "a", data: bytes("aa") }, f(zip64)], true],
      ["another extra field", [f(other)], false],
    ] as const) {
      withContainer((c) => {
        const path = next("a.zip");
        writeFileSync(path, rawZip([...entries]));
        if (!refused) {
          assert.equal(c.importFrom(path, "zip"), 1);
          assert.equal(text(c.read(c.nodeAt("f").id)), "x");
          return;
        }
        assert.throws(() => c.importFrom(path, "zip"), /ZIP64/, what);
        assert.deepEqual(c.children(Id.root), [], what);
      });
    }
  });

  // Go TestImportSQLarThatCannotBeRead, Rust import_unreadable_archives: the
  // same I/O error for a ZIP file and an SQLite Archive; a readable file that
  // is neither is damaged.
  it("that cannot be read fail with the I/O error, whatever their format", () =>
    withContainer((c) => {
      const folder = next("folder");
      mkdirSync(folder);
      const unreadable: [string, string][] = [
        [next("missing"), "ENOENT"],
        [folder, "EISDIR"],
      ];
      const locked = sqlarOf([sqlarTable]);
      chmodSync(locked, 0);
      // the superuser reads it anyway
      let readable = true;
      try {
        readFileSync(locked);
      } catch {
        readable = false;
      }
      if (!readable) unreadable.push([locked, "EACCES"]);
      for (const [path, code] of unreadable) {
        for (const format of ["zip", "sqlar"] as const) {
          assert.throws(() => c.importFrom(path, format), { code }, `${format} from ${path}`);
        }
      }
      const textFile = next("text");
      writeFileSync(
        textFile,
        "neither a ZIP file nor an SQLite database, but long enough to be taken for one ".repeat(20),
      );
      for (const format of ["zip", "sqlar"] as const) {
        assert.throws(() => c.importFrom(textFile, format), DamagedArchiveError, format);
      }
      assert.deepEqual(c.children(Id.root), []);
    }));

  // Rust import_sqlar_with_names_that_compare_without_case: each entry gets
  // its own row's data, by rowid or, without one, by the exact name; columns
  // named like the rowid do not get in the way.
  it("give each SQLite Archive entry its own row, also when names compare without case", () => {
    for (const table of [
      "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB)",
      "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, rowid INT, oid INT)",
      "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, " +
        "rowid INT, oid INT, _rowid_ INT)",
      "CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, " +
        "k INTEGER PRIMARY KEY) WITHOUT ROWID",
    ]) {
      const withoutRowid = table.includes("WITHOUT ROWID");
      const rows = [
        ["a.txt", "lower"],
        ["A.TXT", "UPPER"],
        ["A.txt", "mixed"],
      ].map(([name, data], k): [string, ...unknown[]] =>
        withoutRowid
          ? ["INSERT INTO sqlar (name, mode, mtime, sz, data, k) VALUES (?, 33188, 0, 5, ?, ?)", name, bytes(data!), k]
          : ["INSERT INTO sqlar (name, mode, mtime, sz, data) VALUES (?, 33188, 0, 5, ?)", name, bytes(data!)],
      );
      const misleading: [string, ...unknown[]][] = table.includes(" oid INT")
        ? [["UPDATE sqlar SET rowid = 1, oid = 1"]]
        : [];
      const path = sqlarOf([table], ...rows, ...misleading);
      withContainer((c) => {
        assert.equal(c.importFrom(path, "sqlar"), 3, table);
        assert.deepEqual(
          Object.fromEntries(c.children(Id.root).map((x) => [x.name, text(c.read(x.id))])),
          { "a.txt": "lower", "A.TXT": "UPPER", "A.txt": "mixed" },
          table,
        );
      });
    }
    // two rows of one name in a table without rowid: a damaged archive
    const twice = sqlarOf([
      "CREATE TABLE sqlar(name TEXT, mode INT, mtime INT, sz INT, data BLOB, k INTEGER PRIMARY KEY) WITHOUT ROWID",
    ]);
    const db = new DatabaseSync(twice);
    db.exec("INSERT INTO sqlar VALUES ('a', 33188, 0, 1, x'41', 1), ('a', 33188, 0, 1, x'42', 2)");
    db.close();
    withContainer((c) => assert.throws(() => c.importFrom(twice, "sqlar"), DamagedArchiveError));
  });

  // Rust import_deep_zip_path: folders are made from the top down until one
  // would be too deep, then all of it rolls back; no recursion per level.
  it("refuse a ZIP path of 32,000 levels with NESTED_TOO_DEEP and change nothing", () =>
    withContainer((c) => {
      const path = next("deep.zip");
      writeFileSync(path, rawZip([{ name: `${"a/".repeat(32_000)}f`, data: bytes("x") }]));
      const before = dumpForTesting(c);
      assert.equal(
        codeOf(() => c.importFrom(path, "zip")),
        "NESTED_TOO_DEEP",
      );
      assert.deepEqual(dumpForTesting(c), before);
    }));
});

describe("import of large content", () => {
  // Go TestImportLargeEntriesChunkByChunk, Rust import_large_entries_chunk_by_chunk
  it("stores entries of many chunks, deflated from a ZIP file and sealed from a folder", () =>
    withContainer((c) => {
      const content = new Uint8Array(300_000);
      for (let i = 0; i < content.length; i++) content[i] = (i * 31) % 251;
      const zip = next("big.zip");
      writeFileSync(zip, rawZip([{ name: "d/big.bin", data: content, deflate: true }]));
      assert.equal(c.importFrom(zip, "zip"), 1);
      assert.ok(Buffer.from(content).equals(c.read(c.nodeAt("d/big.bin").id)!));
      c.encryption.addPassword("pw");
      const root = folderOf({ "x/big.bin": content });
      c.importFrom(root, "folder", { sealed: true });
      const sealed = c.nodeAt("x/big.bin");
      assert.ok(Buffer.from(content).equals(c.read(sealed.id)!));
      assert.equal(c.version(sealed.head!).sealed, true);
      assert.deepEqual(c.maintenance.check({ content: true }), []);
    }, 1 << 16));
});

describe("import with updateExisting", () => {
  // Rust import_updates_sealed_and_plain_files, Go TestImportUpdateBothForms:
  // like the current version, an update of sealed content is sealed, one of
  // plain content and a new file plain, each with the hash of its form.
  it("seals updates of sealed content only, and needs the key for them", () =>
    withContainer((c) => {
      c.encryption.addPassword("pw");
      const plain = c.createFile(Id.root, "plain.txt", { content: bytes("old plain") });
      const sealed = c.createFile(Id.root, "sealed.txt", { content: bytes("old sealed"), sealing: "sealed" });
      const root = folderOf({
        "plain.txt": "new plain content",
        "sealed.txt": "new sealed content",
        "new.txt": "new file",
      });
      assert.equal(c.importFrom(root, "folder", { updateExisting: true, comment: "sync", author: "me" }), 3);
      const head = (id: Id) => c.version(c.node(id).head!);
      const created = c.nodeAt("new.txt").id;
      for (const [id, content, isSealed] of [
        [plain, "new plain content", false],
        [sealed, "new sealed content", true],
        [created, "new file", false],
      ] as const) {
        const v = head(id);
        assert.deepEqual(
          [v.sealed, v.comment, v.createdBy, v.mediaType],
          [isSealed, "sync", "me", "application/octet-stream"],
        );
        assert.equal(text(c.read(id)), content);
      }
      assert.equal(c.versions(sealed).length, 2);
      assert.deepEqual(c.maintenance.check({ content: true }), []);
      // locked, the sealed file fails, and the plain one before it stays as it was
      c.encryption.lock();
      assert.equal(
        codeOf(() => c.importFrom(root, "folder", { updateExisting: true })),
        "LOCKED",
      );
      assert.equal(c.versions(plain).length, 2);
      // plain on purpose needs no key, and unseals the file
      assert.equal(c.importFrom(root, "folder", { updateExisting: true, sealing: "plain" }), 3);
      assert.equal(head(sealed).sealed, false);
    }));

  // Go TestImportUpdateUnlockedWhileReading, TestImportUpdateRekeyedWhileReading.
  // Go reads (stages) content before its write transaction, so a key that
  // changes in between fails the import with LOCKED. TypeScript reads content
  // inside the write transaction: the callback, the last thing before it, may
  // lock, unlock or rekey, and the import goes by the key it then finds.
  it("goes by the key the container has after the media-type callback", () => {
    const fixture = (c: Container): { file: Id; root: string } => {
      c.encryption.addPassword("pw");
      const file = c.createFile(Id.root, "a.txt", { content: bytes("old"), sealing: "sealed" });
      return { file, root: folderOf({ "a.txt": "new", "b.txt": "b" }) };
    };
    withContainer((c) => {
      const { root } = fixture(c);
      const before = dumpForTesting(c);
      const locking = () => {
        c.encryption.lock();
        return "application/octet-stream";
      };
      assert.equal(
        codeOf(() => c.importFrom(root, "folder", { updateExisting: true, mediaTypeOf: locking })),
        "LOCKED",
      );
      c.encryption.unlock("pw");
      assert.deepEqual(dumpForTesting(c), before, "the failed import left changes");
    });
    withContainer((c) => {
      const { file, root } = fixture(c);
      c.encryption.lock();
      let unlocked = false;
      const unlocking = () => {
        if (!unlocked) c.encryption.unlock("pw");
        unlocked = true;
        return "application/octet-stream";
      };
      assert.equal(c.importFrom(root, "folder", { updateExisting: true, mediaTypeOf: unlocking }), 2);
      assert.equal(text(c.read(file)), "new");
      assert.equal(c.version(c.node(file).head!).sealed, true);
    });
    withContainer((c) => {
      const { file, root } = fixture(c);
      let rekeyed = false;
      const rekeying = () => {
        if (!rekeyed) c.encryption.rekeyWithPassword("pw2");
        rekeyed = true;
        return "application/octet-stream";
      };
      assert.equal(c.importFrom(root, "folder", { updateExisting: true, mediaTypeOf: rekeying }), 2);
      assert.equal(text(c.read(file)), "new");
      assert.deepEqual(c.maintenance.check({ content: true }), []);
    });
  });
});
