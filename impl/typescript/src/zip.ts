// A small ZIP reader and writer for export and import: stored and deflated
// entries, UTF-8 names, no ZIP64 and no encryption (SPECIFICATION 2.13).

import { closeSync, fstatSync, ftruncateSync, openSync, readSync, writeSync } from "node:fs";
import { constants as zlibConstants, crc32, deflateRawSync } from "node:zlib";
import { decodeUtf8 } from "./db.ts";
import { DamagedArchiveError, TooLargeForZipError } from "./errors.ts";
import { inflate } from "./inflate.ts";

const localHeader = 0x04034b50;
const centralHeader = 0x02014b50;
const endRecord = 0x06054b50;
const descriptor = 0x08074b50;
const utf8Flag = 0x800;
/** The flags a local header must repeat: encrypted, data descriptor, UTF-8. */
const sameFlags = 1 | 8 | utf8Flag;
const stored = 0;
const deflated = 8;
/** The ZIP64 markers: sizes, offsets and the entry count stay below them. */
export const zipMaxSize = 0xffffffff;
export const zipMaxEntries = 0xffff;
/** The longest name, in bytes (a 16-bit length). */
export const zipMaxName = 0xffff;
/** How much is read from the file at a time. */
const step = 64 * 1024;

/** Little-endian reading that fails as damage past the end. */
class In {
  readonly data: Uint8Array;
  at: number;

  constructor(data: Uint8Array, at = 0) {
    this.data = data;
    this.at = at;
  }
  get remaining(): number {
    return this.data.length - this.at;
  }
  #need(n: number): void {
    if (this.at + n > this.data.length) throw new DamagedArchiveError("damaged ZIP file");
  }
  u16(): number {
    this.#need(2);
    const v = this.data[this.at]! | (this.data[this.at + 1]! << 8);
    this.at += 2;
    return v;
  }
  u32(): number {
    this.#need(4);
    const d = this.data;
    const v = (d[this.at]! | (d[this.at + 1]! << 8) | (d[this.at + 2]! << 16) | (d[this.at + 3]! << 24)) >>> 0;
    this.at += 4;
    return v;
  }
  skip(n: number): void {
    this.at += n;
  }
  bytes(n: number): Uint8Array {
    this.#need(n);
    const b = this.data.subarray(this.at, this.at + n);
    this.at += n;
    return b;
  }
}

function u32At(d: Uint8Array, at: number): number {
  return new In(d, at).u32();
}

class Out {
  readonly #parts: number[] = [];
  u8(v: number): this {
    this.#parts.push(v & 0xff);
    return this;
  }
  u16(v: number): this {
    this.#parts.push(v & 0xff, (v >>> 8) & 0xff);
    return this;
  }
  u32(v: number): this {
    this.#parts.push(v & 0xff, (v >>> 8) & 0xff, (v >>> 16) & 0xff, (v >>> 24) & 0xff);
    return this;
  }
  take(): Uint8Array {
    return Uint8Array.from(this.#parts);
  }
}

/** Whether an extra field holds a ZIP64 record (tag 0x0001). */
export function hasZip64(extra: Uint8Array): boolean {
  const r = new In(extra);
  while (r.remaining >= 4) {
    const id = r.u16();
    const size = r.u16();
    if (id === 0x0001) return true;
    r.skip(size);
  }
  return false;
}

/** Reads up to n bytes at a position; fewer at the end of the file. */
function readAt(fd: number, position: number, n: number): Uint8Array {
  const buf = Buffer.alloc(n);
  let done = 0;
  while (done < n) {
    const got = readSync(fd, buf, done, n - done, position + done);
    if (got === 0) break;
    done += got;
  }
  return new Uint8Array(buf.buffer, buf.byteOffset, done);
}

/** An entry a ZipReader read from the directory: a folder (its name without the "/") or a file. */
export interface ZipEntry {
  readonly name: string;
  readonly isFolder: boolean;
  /** The declared size of a file's content. */
  readonly size: number;
  readonly method: number;
  readonly crc: number;
  readonly compressed: number;
  readonly offset: number;
  readonly flags: number;
  readonly rawName: Uint8Array;
}

/**
 * Reads a ZIP file: the directory at once, the content of each entry on
 * demand and piece by piece, so a large entry never has to fit in memory.
 * Throws a DamagedArchiveError for a damaged file or one it does not support.
 */
export class ZipReader {
  readonly #fd: number;
  /** Where the central directory starts: every entry's data ends before it. */
  #directory = 0;
  readonly entries: ZipEntry[];

  constructor(path: string) {
    this.#fd = openSync(path, "r");
    try {
      this.entries = this.#readDirectory();
    } catch (e) {
      closeSync(this.#fd);
      throw e;
    }
  }

  close(): void {
    closeSync(this.#fd);
  }

  #readDirectory(): ZipEntry[] {
    const length = fstatSync(this.#fd).size;
    // the end record is in the last 22 bytes plus a comment of up to 64 KiB
    const tailLength = Math.min(length, 22 + 0xffff);
    const tail = readAt(this.#fd, length - tailLength, tailLength);
    let end = -1;
    for (let i = tail.length - 22; i >= 0; i--) {
      if (u32At(tail, i) === endRecord) {
        end = i;
        break;
      }
    }
    if (end < 0) throw new DamagedArchiveError("not a ZIP file");
    const e = new In(tail, end + 10);
    const count = e.u16();
    const size = e.u32();
    const start = (this.#directory = e.u32());
    const commentLength = e.u16();
    // one layout only, so that every reader sees the same entries: the end
    // record's comment reaches the end of the file, the directory ends where
    // the end record starts, and (below) the first entry starts the file
    if (end + 22 + commentLength !== tail.length) throw new DamagedArchiveError("damaged ZIP end record");
    if (start + size !== length - tailLength + end) throw new DamagedArchiveError("the ZIP directory is out of range");
    const central = new In(readAt(this.#fd, start, size));
    const entries: ZipEntry[] = [];
    let first = start; // the smallest local header offset
    for (let i = 0; i < count; i++) {
      if (central.u32() !== centralHeader) throw new DamagedArchiveError("damaged ZIP directory");
      central.skip(4);
      const flags = central.u16();
      const method = central.u16();
      central.skip(4); // time, date: imports do not keep times
      const crc = central.u32();
      const compressed = central.u32();
      const uncompressed = central.u32();
      const nameLength = central.u16();
      const extraLength = central.u16();
      const entryComment = central.u16();
      central.skip(8);
      const offset = central.u32();
      if (offset < first) first = offset;
      const rawName = central.bytes(nameLength);
      const extra = central.bytes(extraLength);
      central.skip(entryComment);
      if (central.remaining < 0) throw new DamagedArchiveError("damaged ZIP directory");
      if ((flags & 1) !== 0) throw new DamagedArchiveError("encrypted ZIP entries are not supported");
      if (compressed === zipMaxSize || uncompressed === zipMaxSize || offset === zipMaxSize || hasZip64(extra)) {
        throw new DamagedArchiveError("ZIP64 is not supported");
      }
      // without the flag: UTF-8 if it is valid (many tools omit the flag), else Latin-1
      let name = decodeUtf8(rawName);
      if (name === undefined) {
        if ((flags & utf8Flag) !== 0)
          throw new DamagedArchiveError("a ZIP entry name is not valid UTF-8 despite its flag");
        name = Buffer.from(rawName).toString("latin1");
      }
      if (name.endsWith("/")) {
        // a folder holds no data, and no reader may see a method it lacks
        if ((method !== stored && method !== deflated) || compressed !== 0 || uncompressed !== 0) {
          throw new DamagedArchiveError("a ZIP folder entry has data");
        }
        entries.push({
          name: name.slice(0, -1),
          isFolder: true,
          size: 0,
          method,
          crc,
          compressed: 0,
          offset,
          flags,
          rawName,
        });
        continue;
      }
      // what the entry declares is checked before anything is read; its sizes by check()
      if (method !== stored && method !== deflated) {
        throw new DamagedArchiveError(`ZIP compression method ${method} is not supported`);
      }
      entries.push({ name, isFolder: false, size: uncompressed, method, crc, compressed, offset, flags, rawName });
    }
    // the directory holds exactly the entries the end record counts: a
    // reader that goes by the directory would see other entries
    if (central.remaining !== 0) throw new DamagedArchiveError("the ZIP directory holds more than its entries");
    // nothing in front of the first entry: no prepended data whose offsets other readers would shift
    if (first !== 0 && count > 0) throw new DamagedArchiveError("the ZIP file has data before its first entry");
    return entries;
  }

  /**
   * Checks what the directory declares of each entry, before an import
   * writes anything and after it checked its target: a stored entry as long
   * as its content, data inside the file and before the directory, a CRC-32
   * of 0 only for empty content, a local header (and data descriptor) that
   * repeats the directory, and no entry reaching into the next one (also two
   * entries that share a local header).
   */
  check(): void {
    for (const e of this.entries) {
      if (e.isFolder) continue;
      if (e.method === stored && e.compressed !== e.size)
        throw new DamagedArchiveError(`the ZIP entry "${e.name}" is damaged`);
      if (e.offset + 30 + e.compressed > this.#directory)
        throw new DamagedArchiveError(`the ZIP entry "${e.name}" is out of range`);
      if (e.crc === 0 && e.size > 0) throw new DamagedArchiveError(`the ZIP entry "${e.name}" has no CRC-32`);
    }
    const order = [...this.entries].sort((a, b) => a.offset - b.offset);
    order.forEach((e, k) => {
      const next = k + 1 < order.length ? order[k + 1]!.offset : this.#directory;
      if (this.#localEnd(e, next) > next) throw new DamagedArchiveError(`the ZIP entry "${e.name}" overlaps another`);
    });
  }

  /**
   * Where an entry ends: its local header, data and data descriptor. Damage
   * if its local header does not repeat what the directory says (name,
   * method, the flags of sameFlags, and, without a data descriptor, CRC-32 and
   * sizes), or its data descriptor does not. Reads at most up to limit.
   */
  #localEnd(entry: ZipEntry, limit: number): number {
    const differs = (): never => {
      throw new DamagedArchiveError(`the local header of the ZIP entry "${entry.name}" differs`);
    };
    const h = new In(readAt(this.#fd, entry.offset, 30));
    if (h.u32() !== localHeader) throw new DamagedArchiveError("damaged ZIP entry");
    h.skip(2);
    const flags = h.u16();
    const method = h.u16();
    h.skip(4);
    const crc = h.u32();
    const compressed = h.u32();
    const uncompressed = h.u32();
    const nameLength = h.u16();
    const extraLength = h.u16();
    if ((flags & sameFlags) !== (entry.flags & sameFlags) || method !== entry.method) differs();
    if (nameLength !== entry.rawName.length) differs();
    const local = readAt(this.#fd, entry.offset + 30, nameLength);
    if (local.length !== nameLength || Buffer.compare(local, entry.rawName) !== 0) differs();
    const end = entry.offset + 30 + nameLength + extraLength + entry.compressed;
    const declared = entry.isFolder ? 0 : entry.size;
    if ((flags & 8) === 0) {
      if (crc !== entry.crc || compressed !== entry.compressed || uncompressed !== declared) differs();
      return end;
    }
    // the descriptor, with or without its signature, repeats the directory
    if (end >= limit) differs();
    const d = readAt(this.#fd, end, Math.min(16, limit - end));
    const repeats = (at: number): boolean =>
      d.length >= at + 12 &&
      u32At(d, at) === entry.crc &&
      u32At(d, at + 4) === entry.compressed &&
      u32At(d, at + 8) === declared;
    if (d.length >= 16 && u32At(d, 0) === descriptor && repeats(4)) return end + 16;
    if (repeats(0)) return end + 12;
    return differs();
  }

  /**
   * The content of a file entry, in pieces. Throws a DamagedArchiveError as
   * soon as it would be longer than the entry declares, and at the end if it
   * is shorter or its CRC-32 does not match.
   */
  *read(entry: ZipEntry): Generator<Uint8Array> {
    if (entry.isFolder) return;
    const header = new In(readAt(this.#fd, entry.offset, 30));
    if (header.u32() !== localHeader) throw new DamagedArchiveError("damaged ZIP entry");
    header.skip(22);
    const nameLength = header.u16();
    const extraLength = header.u16();
    const extraAt = entry.offset + 30 + nameLength;
    const start = extraAt + extraLength;
    if (hasZip64(readAt(this.#fd, extraAt, extraLength))) throw new DamagedArchiveError("ZIP64 is not supported");
    // the shortest deflate stream, of empty content, takes 2 bytes
    if (entry.method === deflated && entry.compressed < 2)
      throw new DamagedArchiveError(`the ZIP entry "${entry.name}" is damaged`);
    if (start + entry.compressed > this.#directory)
      throw new DamagedArchiveError(`the ZIP entry "${entry.name}" is out of range`);
    const fd = this.#fd;
    function* raw(): Generator<Uint8Array> {
      for (let at = start, left = entry.compressed; left > 0;) {
        const piece = readAt(fd, at, Math.min(left, step));
        if (piece.length === 0) throw new DamagedArchiveError(`the ZIP entry "${entry.name}" is cut off`);
        at += piece.length;
        left -= piece.length;
        yield piece;
      }
    }
    const pieces = entry.method === deflated ? inflate(raw(), true, entry.size) : raw();
    let crc = 0;
    let total = 0;
    for (const piece of pieces) {
      crc = crc32(piece, crc);
      total += piece.length;
      if (total > entry.size) throw new DamagedArchiveError(`the ZIP entry "${entry.name}" is longer than it declares`);
      yield piece;
    }
    if (total !== entry.size || crc >>> 0 !== entry.crc)
      throw new DamagedArchiveError(`the ZIP entry "${entry.name}" is damaged`);
  }
}

/** a divided by b > 0, rounded down (also for negative a). */
export function floorDiv(a: number, b: number): number {
  return Math.floor(a / b);
}

/** The days since 1970-01-01 as a date of the proleptic Gregorian calendar. */
export function civilFromDays(days: number): [number, number, number] {
  const z = days + 719468;
  const era = floorDiv(z, 146097);
  const doe = z - era * 146097;
  const yoe = Math.trunc((doe - Math.trunc(doe / 1460) + Math.trunc(doe / 36524) - Math.trunc(doe / 146096)) / 365);
  const doy = doe - (365 * yoe + Math.trunc(yoe / 4) - Math.trunc(yoe / 100));
  const mp = Math.trunc((5 * doy + 2) / 153);
  const day = doy - Math.trunc((153 * mp + 2) / 5) + 1;
  const month = mp < 10 ? mp + 3 : mp - 9;
  return [yoe + era * 400 + (month <= 2 ? 1 : 0), month, day];
}

/**
 * MS-DOS time and date of Unix milliseconds in UTC. MS-DOS holds the years
 * 1980 to 2107 only, so earlier times are its first moment and later ones its
 * last.
 */
export function dosTime(ms: number): [number, number] {
  const secs = floorDiv(ms, 1000);
  const [year, month, day] = civilFromDays(floorDiv(secs, 86400));
  if (year < 1980) return [0, (1 << 5) | 1];
  if (year > 2107) return [(23 << 11) | (59 << 5) | 29, (127 << 9) | (12 << 5) | 31];
  const s = secs - floorDiv(secs, 86400) * 86400;
  return [
    (Math.trunc(s / 3600) << 11) | ((Math.trunc(s / 60) % 60) << 5) | Math.trunc((s % 60) / 2),
    ((year - 1980) << 9) | (month << 5) | day,
  ];
}

/** The low 32 bits of the Unix seconds of ms, rounded down. */
function unixSeconds32(ms: number): number {
  const s = floorDiv(ms, 1000);
  return ((s % 2 ** 32) + 2 ** 32) % 2 ** 32;
}

/** The "extended timestamp" extra field (0x5455) with the Unix time; it keeps the low 32 bits. */
function timestampExtra(ms: number): Uint8Array {
  return new Out().u16(0x5455).u16(5).u8(1).u32(unixSeconds32(ms)).take();
}

/** The size of a central directory record of an entry whose name has n bytes. */
export function centralRecordSize(nameBytes: number): number {
  return 46 + nameBytes + 9;
}

/** How far back a deflate match reaches. */
const deflateWindow = 32 * 1024;

/** The last 32 KiB of window followed by piece, as a copy. */
function deflateWindowAfter(window: Uint8Array, piece: Uint8Array): Uint8Array {
  if (piece.length >= deflateWindow) return piece.slice(piece.length - deflateWindow);
  const keep = Math.min(window.length, deflateWindow - piece.length);
  const next = new Uint8Array(keep + piece.length);
  next.set(window.subarray(window.length - keep));
  next.set(piece, keep);
  return next;
}

function isAscii(b: Uint8Array): boolean {
  for (const x of b) if (x >= 0x80) return false;
  return true;
}

/** Writes ZIP files entry by entry. */
export class ZipWriter {
  readonly #fd: number;
  #position = 0;
  readonly #central: Uint8Array[] = [];
  #centralSize = 0;
  #count = 0;
  #closed = false;

  /** Creates the file at path; fails if it exists. */
  constructor(path: string) {
    this.#fd = openSync(path, "wx");
  }

  #write(b: Uint8Array): void {
    let done = 0;
    while (done < b.length) done += writeSync(this.#fd, b, done, b.length - done, this.#position + done);
    this.#position += b.length;
  }

  /**
   * Adds a folder (no pieces) or a file of size bytes that pieces gives,
   * deflated when that makes it smaller. The local header is written first
   * and filled in at the end. pieces may be called twice: if deflating does
   * not make the content smaller, it is written again, stored.
   */
  add(name: string, modified: number, size: number, pieces: (() => Iterable<Uint8Array>) | null): void {
    const isFolder = pieces === null;
    const nameBytes = Buffer.from(isFolder ? `${name}/` : name, "utf8");
    if (nameBytes.length > zipMaxName)
      throw new TooLargeForZipError("a name is too long for a ZIP file (more than 65,535 bytes)");
    if (size >= zipMaxSize || ++this.#count >= zipMaxEntries)
      throw new TooLargeForZipError("the export is too large for a ZIP file without ZIP64");
    const [time, date] = dosTime(modified);
    const offset = this.#position;
    if (offset >= zipMaxSize) throw new TooLargeForZipError("the export is too large for a ZIP file without ZIP64");
    const extra = timestampExtra(modified);
    const flags = isAscii(nameBytes) ? 0 : utf8Flag;
    const header = (signature: number, central: boolean, method: number, crc: number, data: number): Uint8Array => {
      const b = new Out().u32(signature).u16(central ? 0x031e : 20); // made by: Unix, ZIP 3.0
      if (central) b.u16(20); // needed to extract
      b.u16(flags).u16(method).u16(time).u16(date).u32(crc).u32(data).u32(size).u16(nameBytes.length).u16(extra.length);
      if (central) {
        b.u16(0) // comment
          .u16(0) // disk
          .u16(0) // internal attributes
          // Unix mode drwxr-xr-x (and the MS-DOS directory bit) or -rw-r--r--
          .u32(isFolder ? ((0x41ed << 16) | 0x10) >>> 0 : (0x81a4 << 16) >>> 0)
          .u32(offset);
      }
      return Buffer.concat([b.take(), nameBytes, extra]);
    };
    // a placeholder of the same length, filled in below
    const local = header(localHeader, false, stored, 0, 0);
    this.#write(local);
    const start = offset + local.length;
    let method = stored;
    let crc = 0;
    let written = 0;
    // pieces are read to their end even past size: they check the content at the end (CORRUPT), as Go's export does
    const wrongSize = (): never => {
      throw new Error(`the content of ${name} is not ${size} bytes long`);
    };
    if (size <= 0 && pieces !== null) {
      let read = 0;
      for (const piece of pieces()) read += piece.length;
      if (read !== size) wrongSize();
    } else if (pieces !== null) {
      // One deflate stream, written as it is made, until it is clearly no
      // smaller than the content. node:zlib has no synchronous stream, so
      // the content is deflated in parts of at least 64 KiB (pieces are
      // gathered up to that), each flushed to a byte boundary and the last
      // finishing the stream, each with the last 32 KiB of content before it
      // as its dictionary: that is the window an inflater holds at that
      // point, so matches reach back across parts as in one stream. A part
      // costs a block header and a flush marker, a few dozen bytes.
      let read = 0;
      let full = false;
      let window: Uint8Array = new Uint8Array(0);
      let pending: Uint8Array[] = [];
      let pendingSize = 0;
      /** Deflates and writes what is pending; false if that makes the entry no smaller than the content. */
      const deflatePart = (finish: boolean): boolean => {
        const part = pending.length === 1 ? pending[0]! : new Uint8Array(Buffer.concat(pending));
        pending = [];
        pendingSize = 0;
        const finishFlush = finish ? zlibConstants.Z_FINISH : zlibConstants.Z_SYNC_FLUSH;
        const out = deflateRawSync(part, window.length === 0 ? { finishFlush } : { finishFlush, dictionary: window });
        if (written + out.length >= size) return false;
        this.#write(out);
        written += out.length;
        window = deflateWindowAfter(window, part);
        return true;
      };
      for (const piece of pieces()) {
        read += piece.length;
        if (read > size) continue;
        crc = crc32(piece, crc);
        pending.push(piece);
        pendingSize += piece.length;
        if (pendingSize >= step && !deflatePart(false)) {
          full = true;
          break;
        }
      }
      if (!full) {
        if (read !== size) wrongSize();
        if (deflatePart(true)) method = deflated;
        else full = true;
      }
      if (full) {
        // stored after all: the content again, over what was deflated
        ftruncateSync(this.#fd, start);
        this.#position = start;
        crc = 0;
        read = 0;
        for (const piece of pieces()) {
          read += piece.length;
          if (read > size) continue;
          crc = crc32(piece, crc);
          this.#write(piece);
        }
        if (read !== size) wrongSize();
        written = size;
      }
    }
    const end = this.#position;
    this.#position = offset;
    this.#write(header(localHeader, false, method, crc >>> 0, written));
    this.#position = end;
    const record = header(centralHeader, true, method, crc >>> 0, written);
    this.#central.push(record);
    this.#centralSize += record.length;
  }

  /** Writes the central directory and closes the file. */
  close(): void {
    if (this.#closed) return;
    try {
      const start = this.#position;
      if (start >= zipMaxSize || this.#centralSize >= zipMaxSize) {
        throw new TooLargeForZipError("the export is too large for a ZIP file without ZIP64");
      }
      for (const r of this.#central) this.#write(r);
      this.#write(
        new Out()
          .u32(endRecord)
          .u16(0)
          .u16(0)
          .u16(this.#count)
          .u16(this.#count)
          .u32(this.#centralSize)
          .u32(start)
          .u16(0)
          .take(),
      );
    } finally {
      this.abort();
    }
  }

  /** Closes the file without finishing it, after a failure; the caller deletes it. */
  abort(): void {
    if (this.#closed) return;
    this.#closed = true;
    closeSync(this.#fd);
  }
}
