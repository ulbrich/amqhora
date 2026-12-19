// The ZIP reader and writer below export and import: the deflate stream of
// an entry, written as it is made with its history across pieces, MS-DOS
// times, ZIP64 markers, the most entries, and the bytes of the headers.

import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { describe, it } from "node:test";
import { crc32, deflateRawSync, inflateRawSync } from "node:zlib";
import { DamagedArchiveError, Id, TooLargeForZipError } from "../src/index.ts";
import { type ExportItem, exportZip } from "../src/exchange.ts";
import { createForTesting } from "../src/testing.ts";
import { civilFromDays, dosTime, hasZip64, zipMaxEntries, zipMaxName, ZipReader, ZipWriter } from "../src/zip.ts";
import { tempDir } from "./helpers.ts";

const dir = tempDir();
let n = 0;
const next = (name: string): string => join(dir, `${++n}-${name}`);

/** Bytes that hardly compress, the same each run (xorshift). */
function noise(size: number, seed = 1): Uint8Array {
  const out = new Uint8Array(size);
  let x = seed >>> 0 || 1;
  for (let i = 0; i < size; i++) {
    x ^= x << 13;
    x >>>= 0;
    x ^= x >>> 17;
    x ^= x << 5;
    x >>>= 0;
    out[i] = x & 0xff;
  }
  return out;
}

/** content in pieces of size bytes, the last shorter. */
function piecesOf(content: Uint8Array, size: number): () => Iterable<Uint8Array> {
  return function* () {
    for (let at = 0; at < content.length; at += size) yield content.slice(at, at + size);
  };
}

/** One entry of a ZIP file as a ZipReader finds it, with its raw data. */
function entryOf(path: string, name: string): { method: number; data: Uint8Array; crc: number; size: number } {
  const zip = new ZipReader(path);
  try {
    const e = zip.entries.find((x) => x.name === name)!;
    const file = readFileSync(path);
    const local = e.offset;
    const nameLength = file.readUInt16LE(local + 26);
    const extraLength = file.readUInt16LE(local + 28);
    const start = local + 30 + nameLength + extraLength;
    return { method: e.method, data: file.subarray(start, start + e.compressed), crc: e.crc, size: e.size };
  } finally {
    zip.close();
  }
}

/** Writes one file entry with ZipWriter and returns what was stored. */
function written(content: Uint8Array, pieceSize: number): { method: number; data: Uint8Array } {
  const path = next("one.zip");
  const w = new ZipWriter(path);
  w.add("f", 0, content.length, piecesOf(content, pieceSize));
  w.close();
  const e = entryOf(path, "f");
  assert.equal(e.size, content.length);
  assert.equal(e.crc, crc32(content) >>> 0);
  // the reader gives the content back, checked against size and CRC-32
  const zip = new ZipReader(path);
  try {
    zip.check();
    assert.ok(Buffer.from(content).equals(Buffer.concat([...zip.read(zip.entries[0]!)])));
  } finally {
    zip.close();
  }
  return e;
}

describe("ZIP export", () => {
  const text = new Uint8Array(Buffer.from("the quick brown fox jumps over the lazy dog\n".repeat(20_000)));

  // Go's TestZIPExportStreamsTheSameBytes holds the export to the bytes of
  // one deflate stream of the whole content. node:zlib deflates
  // synchronously only whole buffers, so the bytes differ from one stream by
  // the parts' block headers; what must hold is one stream with its history.
  it("deflates an entry as one stream whose matches reach across pieces", () => {
    // 20 KiB of noise ten times: only matches across pieces of 4 KiB compress it
    const block = noise(20 * 1024);
    const repeated = new Uint8Array(block.length * 10);
    for (let k = 0; k < 10; k++) repeated.set(block, k * block.length);
    for (const piece of [4096, 1000, 77_777]) {
      const e = written(repeated, piece);
      assert.equal(e.method, 8, `pieces of ${piece}`);
      assert.ok(e.data.length < block.length * 1.2, `pieces of ${piece}: ${e.data.length} bytes`);
      assert.ok(Buffer.from(repeated).equals(inflateRawSync(e.data)));
    }
  });

  it("costs a few dozen bytes per 64 KiB over one deflate stream of the whole content", () => {
    const one = deflateRawSync(text).length;
    const parts = Math.ceil(text.length / (64 * 1024));
    for (const piece of [16, 1000, 64 * 1024, 77_777]) {
      const e = written(text, piece);
      assert.equal(e.method, 8);
      assert.ok(e.data.length <= one + 40 * parts, `pieces of ${piece}: ${e.data.length} bytes, one stream ${one}`);
    }
  });

  it("stores what deflating does not make smaller: noise, one byte, two bytes", () => {
    for (const content of [noise(300 * 1024), new Uint8Array([0x78]), new Uint8Array(Buffer.from("ab"))]) {
      const e = written(content, 64 * 1024);
      assert.equal(e.method, 0, `${content.length} bytes`);
      assert.ok(Buffer.from(content).equals(e.data));
    }
    // and the same content again in the next entry is unaffected
    const path = next("two.zip");
    const w = new ZipWriter(path);
    w.add("noise", 0, 200_000, piecesOf(noise(200_000), 4096));
    w.add("text", 0, text.length, piecesOf(text, 4096));
    w.close();
    assert.equal(entryOf(path, "noise").method, 0);
    assert.equal(entryOf(path, "text").method, 8);
    assert.ok(Buffer.from(text).equals(inflateRawSync(entryOf(path, "text").data)));
  });

  it("stores content that does not shrink even when it comes in one piece", () => {
    // the first part deflated is the whole content, and no smaller: stored at once
    const path = next("one-piece.zip");
    const content = noise(100_000, 7);
    const w = new ZipWriter(path);
    w.add("one", 0, content.length, piecesOf(content, content.length));
    w.close();
    const e = entryOf(path, "one");
    assert.equal(e.method, 0);
    assert.ok(Buffer.from(content).equals(e.data));
  });

  it("refuses content that is not as long as it declares", () => {
    for (const declared of [text.length - 1, text.length + 1]) {
      const w = new ZipWriter(next("short.zip"));
      try {
        assert.throws(() => w.add("f", 0, declared, piecesOf(text, 4096)), /is not \d+ bytes long/);
      } finally {
        w.abort();
      }
    }
  });

  // Rust export_too_large_for_zip: what needs ZIP64 fails before anything is written.
  it("fails before writing anything when it would need ZIP64", () => {
    const item = (path: string, size: number, file: boolean): ExportItem => ({
      id: Id.root,
      path,
      modified: 0,
      size,
      pieces: file ? () => [] : null,
    });
    const many = Array.from({ length: zipMaxEntries }, (_, k) => item(String(k), 0, false));
    for (const [what, items] of [
      ["65,535 entries", many],
      ["an entry of 4 GiB", [item("a", 0xffffffff, true)]],
      ["a long folder name", [item("a".repeat(zipMaxName), 0, false)]], // a folder's name gets a "/"
      ["a long file name", [item("a".repeat(zipMaxName + 1), 0, true)]],
    ] as const) {
      const path = next("big.zip");
      assert.throws(() => exportZip(path, [...items]), TooLargeForZipError, what);
      assert.throws(() => readFileSync(path), { code: "ENOENT" }, `${what}: the file was written`);
    }
    exportZip(next("most.zip"), many.slice(0, zipMaxEntries - 1));
    exportZip(next("longest.zip"), [item("a".repeat(zipMaxName), 0, true)]);
  });

  // Rust export_times, export_zip_utf8_flag; the header bytes Go, Rust and Kotlin write.
  it("writes UTC MS-DOS times, the Unix time, the UTF-8 flag only where needed, and Unix modes", () => {
    const ms = 1_714_979_290_000; // 2024-05-06 07:08:10 UTC
    const c = createForTesting(next("c.amqhora"), { clock: { now: () => ms } });
    const path = next("out.zip");
    try {
      const d = c.createFolder(Id.root, "Dokumente");
      c.createFile(d, "plain.txt", { content: new Uint8Array([1]) });
      c.createFile(d, "Grüße.txt");
      c.exportTo(path, "zip");
    } finally {
      c.close();
    }
    const zip = readFileSync(path);
    const records: { name: string; at: number }[] = [];
    for (let i = 0; i + 4 <= zip.length; i++) {
      if (zip.readUInt32LE(i) === 0x02014b50) {
        records.push({ name: zip.subarray(i + 46, i + 46 + zip.readUInt16LE(i + 28)).toString("utf8"), at: i });
      }
    }
    assert.deepEqual(
      records.map((r) => [r.name, zip.readUInt16LE(r.at + 8)]),
      [
        ["Dokumente/", 0],
        ["Dokumente/Grüße.txt", 0x800],
        ["Dokumente/plain.txt", 0],
      ],
    );
    for (const { name, at } of records) {
      assert.equal(zip.readUInt16LE(at + 4), 0x031e, `${name}: made by Unix, ZIP 3.0`);
      assert.equal(zip.readUInt16LE(at + 6), 20, `${name}: needed to extract`);
      assert.equal(zip.readUInt16LE(at + 12), (7 << 11) | (8 << 5) | 5, `${name}: MS-DOS time`);
      assert.equal(zip.readUInt16LE(at + 14), (44 << 9) | (5 << 5) | 6, `${name}: MS-DOS date`);
      // drwxr-xr-x with the MS-DOS directory bit, or -rw-r--r--
      assert.equal(zip.readUInt32LE(at + 38), name.endsWith("/") ? 0x41ed0010 : 0x81a40000, name);
      const extra = at + 46 + zip.readUInt16LE(at + 28);
      assert.equal(zip.readUInt16LE(extra), 0x5455);
      assert.equal(zip.readUInt32LE(extra + 5), ms / 1000);
      const local = zip.readUInt32LE(at + 42);
      assert.equal(zip.readUInt16LE(local + 4), 20, `${name}: local header, needed to extract`);
    }
  });
});

describe("ZIP times", () => {
  // Rust dos_times
  it("are MS-DOS times in UTC from 1980 to 2107", () => {
    const [time, date] = dosTime(1_714_979_290_000);
    assert.deepEqual([date, time], [(44 << 9) | (5 << 5) | 6, (7 << 11) | (8 << 5) | 5]);
    assert.deepEqual(dosTime(0), [0, (1 << 5) | 1]);
    assert.deepEqual(dosTime(-1), [0, (1 << 5) | 1]);
    // 2107-12-31 23:59:58 is the last time MS-DOS holds
    const last = [(23 << 11) | (59 << 5) | 29, (127 << 9) | (12 << 5) | 31];
    assert.deepEqual(dosTime(4_354_819_198_000), last);
    assert.deepEqual(dosTime(4_354_819_200_000), last);
    assert.deepEqual(dosTime(8.64e15), last);
    assert.deepEqual(dosTime(-8.64e15), [0, (1 << 5) | 1]);
    assert.deepEqual(civilFromDays(0), [1970, 1, 1]);
    assert.deepEqual(civilFromDays(-1), [1969, 12, 31]);
    assert.deepEqual(civilFromDays(11_016), [2000, 2, 29]);
  });
});

/** A ZIP file of count empty stored entries named by number, and between the directory and the end record. */
function manyEntries(count: number, between: Uint8Array): Uint8Array {
  const out: Buffer[] = [];
  const directory: Buffer[] = [];
  let offset = 0;
  let directorySize = 0;
  for (let i = 0; i < count; i++) {
    const name = Buffer.from(String(i));
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(0x21, 12);
    local.writeUInt16LE(name.length, 26);
    out.push(local, name);
    const central = Buffer.alloc(46);
    central.writeUInt32LE(0x02014b50, 0);
    central.writeUInt16LE(0x0314, 4);
    central.writeUInt16LE(20, 6);
    central.writeUInt16LE(0x21, 14);
    central.writeUInt16LE(name.length, 28);
    central.writeUInt32LE((0o100644 << 16) >>> 0, 38);
    central.writeUInt32LE(offset, 42);
    directory.push(central, name);
    offset += 30 + name.length;
    directorySize += 46 + name.length;
  }
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(count, 8);
  end.writeUInt16LE(count, 10);
  end.writeUInt32LE(directorySize, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...out, ...directory, between, end]);
}

describe("ZIP import", () => {
  // Go TestZIPOf65535Entries, Rust sixty_five_thousand_five_hundred_thirty_five_entries
  it("reads an end record of 65,535 entries as that many, and refuses one after ZIP64 records", () => {
    const path = next("many.zip");
    writeFileSync(path, manyEntries(zipMaxEntries, new Uint8Array()));
    const zip = new ZipReader(path);
    try {
      assert.equal(zip.entries.length, zipMaxEntries);
      zip.check();
    } finally {
      zip.close();
    }
    const zip64 = Buffer.alloc(56 + 20);
    zip64.writeUInt32LE(0x06064b50, 0);
    zip64.writeUInt32LE(0x07064b50, 56);
    writeFileSync(path, manyEntries(zipMaxEntries, zip64));
    assert.throws(() => new ZipReader(path), DamagedArchiveError);
  });

  // Rust zip64_extra
  it("finds a ZIP64 record in an extra field", () => {
    assert.equal(hasZip64(new Uint8Array([1, 0, 0, 0])), true);
    assert.equal(hasZip64(new Uint8Array([0x75, 0x78, 4, 0, 0, 0, 0, 0])), false);
    assert.equal(hasZip64(new Uint8Array([0x75, 0x78, 0, 0, 1, 0, 0, 0])), true);
    assert.equal(hasZip64(new Uint8Array([1])), false);
  });
});
