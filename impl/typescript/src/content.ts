// Content and versions: write, create_file_with_content, set_head, revert,
// reading whole versions and byte ranges, and streamed writes. Each operation
// runs its checks in the order of SPECIFICATION 3.3 before its first write.

import { createHash, createHmac, type Hash, randomBytes } from "node:crypto";
import { be64, sealContext, xchacha20poly1305Open, xchacha20poly1305Seal } from "./crypto.ts";
import { type Core, type NodeRow, type Version, unhex, versionSelect } from "./core.ts";
import { checkBlob } from "./rows.ts";
import { ClosedError, ContentChangedError, ensure, fail, invalidArgument } from "./errors.ts";
import type { Id } from "./id.ts";
import { runThen, type WriteCallback } from "./guard.ts";
import { sealPreviews } from "./previews.ts";
import { prune } from "./trash.ts";
import { applyCreate, checkCreate, type CreatePlan } from "./tree.ts";
import { isValidMediaType, maxCommentBytes, maxCreatedByBytes, maxVersionBytes, utf8Length } from "./validation.ts";

/** The media type of content of no known type. */
export const octetStream = "application/octet-stream";

/**
 * How a new version's content, comment and author are sealed (SPECIFICATION
 * 2.11). Sealing is sticky: by default a new version is sealed like the
 * file's current version.
 */
export type Sealing = "likeCurrent" | "sealed" | "plain";

/** The options of a new version. */
export interface VersionOptions {
  /** Without it, the current version's media type, or "application/octet-stream" for the first. */
  mediaType?: string;
  /** At most 64 KiB; empty means none. */
  comment?: string;
  /** Who wrote it, at most 1 KiB; empty means none. */
  author?: string;
  /** "likeCurrent" by default. */
  sealing?: Sealing;
}

/** The options of write and of createFile with content. */
export interface WriteOptions extends VersionOptions {
  /**
   * Runs in the transaction that makes the version, after it, so that the
   * app's rows and the version commit together or not at all (see
   * WriteTransaction for what its statements may do). It must not call the
   * container, and must not be asynchronous.
   */
  transaction?: WriteCallback;
}

/** The callback of a write, if any; InvalidArgumentError for one that is not a function. */
function callbackOf(o: WriteOptions): WriteCallback | null {
  if (o.transaction === undefined) return null;
  if (typeof o.transaction !== "function") invalidArgument("the transaction option is not a function");
  return o.transaction;
}

/**
 * New content: bytes in memory, or a source of pieces that is read piece by
 * piece, so that the content never has to fit in memory.
 */
export type Content = Uint8Array | Iterable<Uint8Array>;

function resolve(s: Sealing, current: boolean): boolean {
  return s === "sealed" ? true : s === "plain" ? false : current;
}

/** The note of a version: its comment and author, and how it is sealed. */
export interface Note {
  comment: string;
  createdBy: string;
  sealing: Sealing;
  /** What sealing resolves to, set by the checks. */
  sealed: boolean;
}

export function noteOf(o: VersionOptions): Note {
  const sealing = o.sealing ?? "likeCurrent";
  if (sealing !== "likeCurrent" && sealing !== "sealed" && sealing !== "plain") {
    invalidArgument(`unknown sealing ${String(sealing)}`);
  }
  return { comment: o.comment ?? "", createdBy: o.author ?? "", sealing, sealed: false };
}

/** INVALID_TEXT: a comment over 64 KiB, an author over 1 KiB, or text that is not valid Unicode. */
function checkNote(n: Note): void {
  ensure(
    typeof n.comment === "string" &&
      typeof n.createdBy === "string" &&
      n.comment.isWellFormed() &&
      n.createdBy.isWellFormed() &&
      utf8Length(n.comment) <= maxCommentBytes &&
      utf8Length(n.createdBy) <= maxCreatedByBytes,
    "INVALID_TEXT",
    "comment or author too long or not valid Unicode",
  );
}

/** New content for a version: its size, its hash and its chunks. */
export interface ContentSource {
  size: number;
  /** The hash of the plain content, keyed if sealed. */
  hash(sealed: boolean): Uint8Array;
  /** Emits the content in chunks of the container's chunk size; called only if the content is not stored yet. */
  chunks(emit: (chunk: Uint8Array) => void): void;
}

/** The source of content in memory; it hashes now. */
export function memorySource(c: Core, content: Uint8Array): ContentSource {
  const sum = createHash("sha256").update(content).digest();
  return {
    size: content.length,
    hash(sealed: boolean): Uint8Array {
      if (sealed) return new Uint8Array(hasher(c, true).update(content).digest());
      return new Uint8Array(sum);
    },
    chunks(emit): void {
      const size = c.info.chunkSize;
      for (let off = 0; off < content.length; off += size)
        emit(content.subarray(off, Math.min(off + size, content.length)));
    },
  };
}

/** A checked write: what the version is made of. */
export interface WritePlan {
  vid: Id;
  file: NodeRow;
  label: string;
  hash: Uint8Array | null;
  /** The current version's media type is copied as stored, as bytes, also if they are not UTF-8. */
  mediaType: string | Uint8Array;
  likeHead: boolean;
  note: Note;
  src: ContentSource | null;
  now: number;
  /** The file is made in the same transaction: it has no previews to seal. */
  isNew: boolean;
}

/**
 * The checks of write with the new version's ID; `newFile` is the file
 * create_file_with_content makes in the same transaction. `src` is null for
 * the checks before streamed content is read.
 */
export function checkWrite(
  c: Core,
  vid: Id,
  file: Id,
  newFile: NodeRow | null,
  mediaType: string | undefined,
  note: Note,
  src: ContentSource | null,
  now: number,
): WritePlan {
  c.checkNewId(vid); // ID_TAKEN, HARD_DELETED
  if (newFile !== null) ensure(!vid.equals(newFile.id), "ID_TAKEN", `ID ${vid} is in use`);
  const likeHead = mediaType === undefined;
  if (!likeHead)
    ensure(isValidMediaType(mediaType), "INVALID_MEDIA_TYPE", `invalid media type ${JSON.stringify(mediaType)}`);
  checkNote(note); // INVALID_TEXT
  let current = false; // a new file has no current version
  let n: NodeRow;
  if (newFile !== null) {
    n = newFile;
  } else {
    n = c.file(file); // NOT_FOUND, NOT_A_FILE
    c.checkWritable(n); // IN_TRASH, NOT_WRITABLE
    current = headSealed(c, n);
  }
  const type = likeHead ? headMediaType(c, n) : mediaType;
  const sealed = resolve(note.sealing, current);
  const resolved = { ...note, sealed };
  if (sealed) c.requireKey(); // NOT_ENCRYPTED, LOCKED
  const hash = src === null ? null : src.hash(sealed);
  const label = nextLabel(c, n); // VERSION_TOO_LONG
  return { vid, file: n, label, hash, mediaType: type, likeHead, note: resolved, src, now, isNew: newFile !== null };
}

/** Whether the current version of the file n is sealed; false for a file without content. */
function headSealed(c: Core, n: NodeRow): boolean {
  if (n.head === null) return false;
  return c.db.flag(
    "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash WHERE v.id = ? AND b.encryption IS NOT NULL)",
    n.head.raw,
  );
}

/** The media type of the current version of the file n, or "application/octet-stream" without one. */
function headMediaType(c: Core, n: NodeRow): string | Uint8Array {
  if (n.head === null) return octetStream;
  const row = c.db.get("SELECT CAST(media_type AS BLOB) AS t FROM versions WHERE id = ?", n.head.raw);
  if (row === undefined) return octetStream;
  return row.t as Uint8Array;
}

/** Makes the version of a checked write and prunes. */
export function applyWrite(c: Core, p: WritePlan): void {
  storeBlob(c, p.hash!, p.src!, p.note.sealed);
  addVersion(c, p.file, p.vid, p.label, p.hash!, p.mediaType, p.note, p.now, p.isNew);
  prune(c, p.file.id);
}

/** Stores content once per hash, in chunks of the container's chunk size. */
export function storeBlob(c: Core, hash: Uint8Array, src: ContentSource, sealed: boolean): void {
  if (c.db.flag("SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", hash)) return;
  c.db.run(
    "INSERT INTO blobs (hash, size, encryption) VALUES (?, ?, ?)",
    hash,
    src.size,
    sealed ? "xchacha20poly1305" : null,
  );
  let seq = 0;
  src.chunks((chunk) => {
    const data = sealed ? c.seal(sealContext("blob_chunks.data", hash, be64(seq)), chunk) : chunk;
    c.db.run("INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)", hash, seq, chunk.length, data);
    seq++;
  });
}

/** Adds the version on top of the file's head and makes it the head. */
function addVersion(
  c: Core,
  file: NodeRow,
  vid: Id,
  label: string,
  hash: Uint8Array,
  mediaType: string | Uint8Array,
  note: Note,
  now: number,
  isNew: boolean,
): void {
  // the draws: the comment, then the author, then the file's plain previews
  const comment = c.sealText(note.sealed, sealContext("versions.comment", vid.raw), note.comment);
  const createdBy = c.sealText(note.sealed, sealContext("versions.created_by", vid.raw), note.createdBy);
  c.db.run(
    "INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, created_at) " +
      "VALUES (?, ?, ?, ?, ?, CAST(? AS TEXT), ?, ?, ?)",
    vid.raw,
    file.id.raw,
    file.head?.raw ?? null,
    label,
    hash,
    mediaType,
    comment,
    createdBy,
    now,
  );
  if (note.sealed && !isNew) sealPreviews(c, file.id);
  c.modify(file.id, "head_version_id = ?, updated_at = ?", vid.raw, now);
}

/** The digits of the last number of a version string, increased by one. */
export function incrementLabel(label: string): string {
  const dot = label.lastIndexOf(".");
  const digits = label.slice(dot + 1).split("");
  let i = digits.length - 1;
  for (; i >= 0 && digits[i] === "9"; i--) digits[i] = "0";
  if (i < 0) digits.unshift("1");
  else digits[i] = String.fromCharCode(digits[i]!.charCodeAt(0) + 1);
  return label.slice(0, dot + 1) + digits.join("");
}

/** The version string of a new version on top of the file's head; VERSION_TOO_LONG beyond 255 bytes. */
function nextLabel(c: Core, file: NodeRow): string {
  const label = nextLabelOf(c, file);
  ensure(label.length <= maxVersionBytes, "VERSION_TOO_LONG", `version string longer than ${maxVersionBytes} bytes`);
  return label;
}

/**
 * The head's string with its last number increased if that was never used
 * and the head has no child yet, else a new branch "head.b.1" with the
 * smallest b no string starts with, counting the strings of hard-deleted
 * versions too.
 */
function nextLabelOf(c: Core, file: NodeRow): string {
  if (file.head === null) return "1";
  const row = c.db.get(
    "SELECT CAST(version AS BLOB) AS v FROM versions WHERE id = ? AND node_id = ?",
    file.head.raw,
    file.id.raw,
  );
  // the schema allows only digits and dots: ASCII, decoded exactly
  const parent = row === undefined ? "" : Buffer.from(row.v as Uint8Array).toString("latin1");
  const hasChild = c.db.flag(
    "SELECT EXISTS (SELECT 1 FROM versions WHERE parent_id = ? AND node_id = ?)",
    file.head.raw,
    file.id.raw,
  );
  const next = incrementLabel(parent);
  if (
    !hasChild &&
    !c.db.flag(
      "SELECT EXISTS (SELECT 1 FROM versions WHERE node_id = ?1 AND version = ?2) " +
        "OR EXISTS (SELECT 1 FROM tombstones WHERE node_id = ?1 AND version = ?2)",
      file.id.raw,
      next,
    )
  ) {
    return next;
  }
  for (let b = 1; ; b++) {
    // the strings that start with prefix sort from it to the same with '/', the byte after '.', in its place
    const prefix = `${parent}.${b}.`;
    if (!labelUsed(c, file.id, prefix, `${parent}.${b}/`)) return prefix + "1";
  }
}

/** Whether a version of the file, or a hard-deleted one, has a string from `from` up to, not including, `to`. */
function labelUsed(c: Core, file: Id, from: string, to: string): boolean {
  return c.db.flag(
    "SELECT EXISTS (SELECT 1 FROM versions WHERE node_id = ?1 AND version >= ?2 AND version < ?3) " +
      "OR EXISTS (SELECT 1 FROM tombstones WHERE node_id = ?1 AND version >= ?2 AND version < ?3)",
    file.raw,
    from,
    to,
  );
}

/** write with content in memory. */
export function write(c: Core, file: Id, content: Uint8Array, o: WriteOptions): Id {
  const note = noteOf(o);
  const then = callbackOf(o);
  c.enter();
  const src = memorySource(c, content);
  return c.change((now) => {
    const vid = c.ids.nextId();
    applyWrite(c, checkWrite(c, vid, file, null, o.mediaType, note, src, now));
    if (then !== null) runThen(c, now, file, vid, then);
    return vid;
  });
}

/** A checked create_file_with_content. */
interface CreateWithContentPlan {
  create: CreatePlan;
  write: WritePlan;
}

/** The checks of create_file, then those of write for the new file. */
function checkCreateWithContent(
  c: Core,
  id: Id,
  vid: Id,
  parent: Id,
  name: string,
  sealedName: boolean,
  o: VersionOptions,
  note: Note,
  src: ContentSource | null,
  now: number,
): CreateWithContentPlan {
  const create = checkCreate(c, id, "file", parent, name, sealedName, now);
  // the new file: outside the trash (as its parent), writable, no versions
  const file: NodeRow = {
    id,
    parent,
    kind: "file",
    name,
    nameSealed: sealedName,
    head: null,
    isWritable: true,
    isDeletable: true,
    keepCopies: 3,
    changeCount: 0n,
    createdAt: now,
    updatedAt: now,
    changedAt: now,
    deletedAt: null,
    nameMac: null,
  };
  const w = checkWrite(c, vid, id, file, o.mediaType, note, src, now);
  return { create, write: w };
}

/** create_file_with_content with content in memory. */
export function createFileWithContent(
  c: Core,
  parent: Id,
  name: string,
  sealedName: boolean,
  content: Uint8Array,
  o: WriteOptions,
): Id {
  const note = noteOf(o);
  const then = callbackOf(o);
  c.enter();
  const src = memorySource(c, content);
  return c.change((now) => {
    const id = c.ids.nextId();
    const vid = c.ids.nextId();
    const p = checkCreateWithContent(c, id, vid, parent, name, sealedName, o, note, src, now);
    applyCreate(c, p.create);
    applyWrite(c, p.write);
    if (then !== null) runThen(c, now, id, vid, then);
    return id;
  });
}

export function setHead(c: Core, file: Id, to: Id): void {
  c.change((now) => {
    const n = c.file(file); // NOT_FOUND, NOT_A_FILE
    const v = c.versionOf(n, to); // NOT_FOUND
    c.checkWritable(n); // IN_TRASH, NOT_WRITABLE
    ensure(v.deletedAt === null, "IN_TRASH", `version ${to} is in the trash`);
    if (n.head !== null && n.head.equals(to)) return;
    c.modify(file, "head_version_id = ?, updated_at = ?", to.raw, now);
  });
}

export function revert(c: Core, file: Id, to: Id, o: VersionOptions): Id {
  if (o.mediaType !== undefined) invalidArgument("revert copies the old version's media type");
  if ((o as WriteOptions).transaction !== undefined) invalidArgument("revert takes no transaction callback");
  const note = noteOf(o);
  return c.change((now) => {
    const vid = c.ids.nextId();
    c.checkNewId(vid); // ID_TAKEN, HARD_DELETED
    checkNote(note); // INVALID_TEXT
    const n = c.file(file); // NOT_FOUND, NOT_A_FILE
    const old = c.versionOf(n, to); // NOT_FOUND
    c.checkWritable(n); // IN_TRASH, NOT_WRITABLE
    const sealed = resolve(note.sealing, headSealed(c, n) || old.sealed);
    if (old.sealed || sealed) c.requireKey(); // NOT_ENCRYPTED, LOCKED
    const label = nextLabel(c, n); // VERSION_TOO_LONG
    let hash: Uint8Array;
    if (sealed === old.sealed) {
      hash = unhex(old.hash);
    } else {
      // the content in the other form: stored again, as write stores it
      const src = memorySource(c, readBlob(c, old));
      hash = src.hash(sealed);
      storeBlob(c, hash, src, sealed);
    }
    addVersion(c, n, vid, label, hash, old.mediaType, { ...note, sealed }, now, false);
    prune(c, n.id);
    return vid;
  });
}

// ---------------------------------------------------------------------------
// Reading

/** The content of a file's current version (null without content), or of one version. */
export function read(c: Core, file: Id, version: Id | null): Uint8Array | null {
  return c.view(() => {
    const n = c.file(file);
    const id = version ?? n.head;
    if (id === null) return null;
    return readBlob(c, c.versionOf(n, id));
  });
}

export function versionById(c: Core, id: Id): Version {
  return c.view(() => c.version(id));
}

/** All versions of a file, oldest first (by time, then ID). */
export function versionsOf(c: Core, file: Id): Version[] {
  return c.view(() => {
    c.file(file);
    return c.versions(versionSelect + " WHERE v.node_id = ? ORDER BY v.created_at, v.id", file.raw);
  });
}

/**
 * The checks of every read of v's content: content this library can read
 * (UNSUPPORTED_VERSION) and the key for sealed content (LOCKED). Returns the
 * blob's hash and whether it is sealed.
 */
function blobOf(c: Core, v: Version): [Uint8Array, boolean] {
  if (v.size < 0) fail("CORRUPT", `content ${v.hash} has a negative size`);
  const hash = unhex(v.hash);
  const row = c.db.get("SELECT hash, size, compression, encryption FROM blobs WHERE hash = ?", hash);
  if (row === undefined) fail("CORRUPT", `the content of version ${v.id} is missing`);
  checkBlob(row.hash ?? null, row.size ?? null, row.compression ?? null, row.encryption ?? null);
  if (row.compression !== null) fail("UNSUPPORTED_VERSION", "compressed content needs a newer version of this library");
  const sealed = row.encryption !== null;
  if (sealed && c.key === null) fail("LOCKED", "the content is sealed and the container locked");
  return [hash, sealed];
}

/** SHA-256 for plain content, HMAC-SHA-256 with the content key for sealed content. */
export function hasher(c: Core, sealed: boolean): Hash {
  if (!sealed) return createHash("sha256");
  if (c.key === null) fail("LOCKED", "the container is locked");
  return createHmac("sha256", c.key.content) as unknown as Hash;
}

/** The plain data of chunk seq of the blob hash. */
export function openChunk(c: Core, hash: Uint8Array, seq: number, data: Uint8Array, sealed: boolean): Uint8Array {
  if (!sealed) return data;
  return c.open(sealContext("blob_chunks.data", hash, be64(seq)), data);
}

/** The content of v, checked against its size and hash (CORRUPT). */
export function readBlob(c: Core, v: Version): Uint8Array {
  const [hash, sealed] = blobOf(c, v);
  const h = hasher(c, sealed);
  const parts: Uint8Array[] = [];
  let i = 0;
  let size = 0;
  for (const row of c.db.iterate("SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", hash)) {
    const data = openChunk(c, hash, Number(row.seq), row.data as Uint8Array, sealed);
    if (Number(row.seq) !== i || data.length !== Number(row.size))
      fail("CORRUPT", `chunk ${i} of ${v.hash} is damaged`);
    h.update(data);
    parts.push(data);
    size += data.length;
    i++;
  }
  if (size !== v.size || h.digest("hex") !== v.hash) fail("CORRUPT", `content ${v.hash} does not match its hash`);
  return Buffer.concat(parts);
}

/**
 * The content of v chunk by chunk, inside the caller's transaction, checked
 * against its size and hash at the end (CORRUPT); one chunk in memory at a
 * time.
 */
export function* blobChunks(c: Core, v: Version): Generator<Uint8Array> {
  const [hash, sealed] = blobOf(c, v);
  const h = hasher(c, sealed);
  const seqs = c.db.all("SELECT seq FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", hash).map((r) => Number(r.seq));
  let size = 0;
  for (let i = 0; i < seqs.length; i++) {
    if (seqs[i] !== i) fail("CORRUPT", `chunk ${i} of ${v.hash} is missing`);
    const row = c.db.get("SELECT size, data FROM blob_chunks WHERE blob_hash = ? AND seq = ?", hash, i)!;
    const data = openChunk(c, hash, i, row.data as Uint8Array, sealed);
    if (data.length !== Number(row.size)) fail("CORRUPT", `chunk ${i} of ${v.hash} is damaged`);
    h.update(data);
    size += data.length;
    yield data;
  }
  if (size !== v.size || h.digest("hex") !== v.hash) fail("CORRUPT", `content ${v.hash} does not match its hash`);
}

/** Where a read starts and ends, and which version it reads. */
export interface ReadOptions {
  /** The version to read; the current one by default. */
  version?: Id;
  /** The first byte, 0 by default. */
  start?: number;
  /** The byte after the last one; the end of the content by default. */
  end?: number;
}

/**
 * Content read chunk by chunk, each chunk in a read transaction of its own,
 * so that a large version never has to fit in memory and other operations
 * can run between reads. Iterate it (once) for the pieces of the range, call
 * nextChunk, or readAll; `Readable.from(reader)` makes it a Node stream. A
 * whole read checks the content against its hash at the end (CORRUPT),
 * unless takeCheck took the check. If an operation replaces or removes the
 * content while it is read (seal, rekey, collectGarbage after a change), the
 * reader fails with a ContentChangedError; a chunk missing from content that
 * is still there is CORRUPT. Once a read fails, every later read fails with
 * the same error.
 */
export class ContentReader implements Iterable<Uint8Array> {
  readonly #c: Core | null;
  readonly #hash: Uint8Array;
  readonly #sealed: boolean;
  readonly #sizes: number[];
  readonly #start: number;
  readonly #stop: number;
  readonly #size: number;
  readonly #expected: string;
  /** null unless the whole content is read and the check was not taken. */
  #hashing: Hash | null;
  #seq = 0;
  #offset = 0;
  #read = 0;
  #done = false;
  #error: unknown = null;

  /** @internal */
  constructor(
    c: Core | null,
    hash: Uint8Array,
    sealed: boolean,
    sizes: number[],
    size: number,
    expected: string,
    start: number,
    stop: number,
  ) {
    this.#c = c;
    this.#hash = hash;
    this.#sealed = sealed;
    this.#sizes = sizes;
    this.#size = size;
    this.#expected = expected;
    this.#start = start;
    this.#stop = stop;
    // as in Go and Rust, a whole read of empty content checks it too (stray
    // chunks are damage), and an empty range still reads the chunk it lies in
    this.#hashing = c !== null && start === 0 && stop === size ? hasher(c, sealed) : null;
    this.#done = c === null;
  }

  /** The number of bytes the reader gives: the length of the range. */
  get length(): number {
    return this.#stop - this.#start;
  }

  /** The size of the whole content in bytes, as the version records it. */
  get contentSize(): number {
    return this.#size;
  }

  /**
   * Takes the hash check out of a reader that reads the whole content and
   * has not read yet: the reader then ends without checking, and the caller
   * feeds every byte it read to the ContentCheck instead, in order. For
   * streaming to a server or a hasher of its own; an ordinary read keeps the
   * check in the reader. null for a range, for a file without content, and
   * once the reader has read.
   */
  takeCheck(): ContentCheck | null {
    if (this.#seq !== 0 || this.#done || this.#error !== null || this.#hashing === null) return null;
    const h = this.#hashing;
    this.#hashing = null;
    return new ContentCheck(h, this.#expected, this.#size);
  }

  /**
   * The next part of the range: the next chunk's part within it, as read;
   * null at the end. The last call checks the hash of a whole read.
   */
  nextChunk(): Uint8Array | null {
    if (this.#error !== null) throw this.#error;
    try {
      while (!this.#done) {
        const part = this.#next();
        if (part !== null) return part;
      }
      return null;
    } catch (e) {
      this.#error = e;
      this.#hashing = null;
      throw e;
    }
  }

  /** The next part, or null if the chunk lies outside the range; sets done at the end. */
  #next(): Uint8Array | null {
    const c = this.#c!;
    if (this.#seq >= this.#sizes.length || (this.#hashing === null && this.#offset >= this.#stop)) {
      this.#finish();
      return null;
    }
    const seq = this.#seq;
    const size = this.#sizes[seq]!;
    const from = this.#offset;
    const end = from + size;
    let part: Uint8Array | null = null;
    if (end > this.#start && from < this.#stop) {
      const data = this.#chunk(c, seq, size);
      this.#hashing?.update(data);
      part = data.subarray(Math.max(0, this.#start - from), Math.min(size, this.#stop - from));
    }
    this.#offset = end;
    this.#read += size;
    this.#seq++;
    return part;
  }

  /** One chunk in a read transaction of its own: ContentChangedError if the content is gone, CORRUPT if only the chunk is. */
  #chunk(c: Core, seq: number, size: number): Uint8Array {
    const data = c.view(() => {
      const row = c.db.get("SELECT data FROM blob_chunks WHERE blob_hash = ? AND seq = ?", this.#hash, seq);
      if (row === undefined) {
        if (!c.db.flag("SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", this.#hash)) {
          throw new ContentChangedError();
        }
        fail("CORRUPT", `chunk ${seq} of ${this.#expected} is missing`);
      }
      if (this.#sealed && c.key === null) fail("LOCKED", "the container is locked");
      return openChunk(c, this.#hash, seq, row.data as Uint8Array, this.#sealed);
    });
    if (data.length !== size) fail("CORRUPT", `chunk ${seq} of ${this.#expected} is damaged`);
    return data;
  }

  #finish(): void {
    const h = this.#hashing;
    this.#hashing = null;
    this.#done = true;
    if (h !== null && (this.#read !== this.#size || h.digest("hex") !== this.#expected)) {
      fail("CORRUPT", `content ${this.#expected} does not match its hash`);
    }
  }

  /** Ends reading: later reads fail. Reading to the end needs no close. */
  close(): void {
    this.#hashing = null;
    if (!this.#done && this.#error === null) this.#error = new Error("read from a closed content reader");
  }

  *[Symbol.iterator](): Iterator<Uint8Array> {
    for (let part = this.nextChunk(); part !== null; part = this.nextChunk()) yield part;
  }

  /** What is left of the range in one array. */
  readAll(): Uint8Array {
    return new Uint8Array(Buffer.concat([...this]));
  }
}

/** The hash check of a whole read, taken out of a ContentReader with takeCheck. */
export class ContentCheck {
  readonly #hash: Hash;
  readonly #expected: string;
  readonly #size: number;
  #seen = 0;
  #finished = false;

  /** @internal */
  constructor(hash: Hash, expected: string, size: number) {
    this.#hash = hash;
    this.#expected = expected;
    this.#size = size;
  }

  /** Adds the next bytes the reader returned, in order. */
  update(data: Uint8Array): void {
    if (this.#finished) throw new Error("the check is finished");
    this.#hash.update(data);
    this.#seen += data.length;
  }

  /** CORRUPT unless the bytes added are the whole content and match its hash. */
  finish(): void {
    if (this.#finished) throw new Error("the check is finished");
    this.#finished = true;
    if (this.#seen !== this.#size || this.#hash.digest("hex") !== this.#expected) {
      fail("CORRUPT", `content ${this.#expected} does not match its hash`);
    }
  }
}

export function openReader(c: Core, file: Id, o: ReadOptions): ContentReader {
  const found = c.view(() => {
    const n = c.file(file);
    const id = o.version ?? n.head;
    if (id === null) return null;
    const v = c.versionOf(n, id);
    const [hash, sealed] = blobOf(c, v);
    const sizes = c.db
      .all("SELECT size FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", hash)
      .map((r) => Number(r.size));
    return { v, hash, sealed, sizes };
  });
  const start = o.start ?? 0;
  if (found === null) {
    // no content reads like empty content
    if (start !== 0) invalidArgument(`start ${start} is not 0 for a file without content`);
    if (o.end !== undefined && o.end !== 0) invalidArgument(`end ${o.end} is not 0 for a file without content`);
    return new ContentReader(null, new Uint8Array(), false, [], 0, "", 0, 0);
  }
  const { v, hash, sealed, sizes } = found;
  const stop = o.end ?? v.size;
  if (!Number.isInteger(start) || start < 0 || start > v.size)
    invalidArgument(`start ${start} is not between 0 and ${v.size}`);
  if (!Number.isInteger(stop) || stop < start || stop > v.size)
    invalidArgument(`end ${stop} is not between ${start} and ${v.size}`);
  return new ContentReader(c, hash, sealed, sizes, v.size, v.hash, start, stop);
}

// ---------------------------------------------------------------------------
// Streamed writes

let stages = 0;

/**
 * How content is staged: plain, or for a sealed version sealed with a
 * throw-away key of the call (temporary tables can reach the disk) and hashed
 * with the content key of the data key `keyId`.
 */
interface StagingKey {
  sealed: boolean;
  keyId: Uint8Array | null;
  mac: Uint8Array | null;
}

function stagingKey(c: Core, sealed: boolean): StagingKey {
  if (!sealed || c.key === null) return { sealed: false, keyId: null, mac: null };
  return { sealed: true, keyId: Uint8Array.from(c.key.id), mac: Uint8Array.from(c.key.content) };
}

/** The nonce of staged chunk seq: the staging key seals for one stage only, so a counter is safe. */
function stagingNonce(seq: number): Uint8Array {
  const n = new Uint8Array(24);
  n.set(be64(seq), 16);
  return n;
}

/**
 * Stages pieces of content in chunks of the container's chunk size in a
 * temporary table of the connection, hashing them; `done` gives a content
 * source that copies them into blob_chunks. Staging draws nothing from the
 * container's random source. The caller removes the stage.
 */
class Stager {
  readonly #c: Core;
  readonly #stageId: number;
  readonly #key: StagingKey;
  readonly #chunkSize: number;
  readonly #throwAway: Uint8Array | null;
  readonly #h: Hash;
  #size = 0;
  #seq = 0;
  #pending: Uint8Array[] = [];
  #pendingSize = 0;

  constructor(c: Core, stageId: number, key: StagingKey) {
    this.#c = c;
    this.#stageId = stageId;
    this.#key = key;
    c.db.exec(
      "CREATE TEMP TABLE IF NOT EXISTS amqhora_stage (stage INTEGER, seq INTEGER, data BLOB, PRIMARY KEY (stage, seq))",
    );
    this.#chunkSize = c.info.chunkSize;
    this.#throwAway = key.sealed ? new Uint8Array(randomBytes(32)) : null;
    this.#h = key.sealed ? (createHmac("sha256", key.mac!) as unknown as Hash) : createHash("sha256");
  }

  add(piece: Uint8Array): void {
    if (!(piece instanceof Uint8Array)) invalidArgument("a piece of content is not a Uint8Array");
    // a container closed while an async source was read
    if (this.#c.closed) throw new ClosedError();
    this.#h.update(piece);
    this.#size += piece.length;
    this.#pending.push(Uint8Array.from(piece));
    this.#pendingSize += piece.length;
    this.#flush(false);
  }

  #flush(all: boolean): void {
    while (this.#pendingSize >= this.#chunkSize || (all && this.#pendingSize > 0)) {
      const joined = Buffer.concat(this.#pending);
      const n = Math.min(this.#chunkSize, joined.length);
      let data: Uint8Array = joined.subarray(0, n);
      if (this.#throwAway !== null)
        data = xchacha20poly1305Seal(this.#throwAway, stagingNonce(this.#seq), data, new Uint8Array());
      this.#c.db.run(
        "INSERT INTO temp.amqhora_stage (stage, seq, data) VALUES (?, ?, ?)",
        this.#stageId,
        this.#seq++,
        data,
      );
      this.#pending = n < joined.length ? [joined.subarray(n)] : [];
      this.#pendingSize = joined.length - n;
    }
  }

  done(): ContentSource {
    if (this.#c.closed) throw new ClosedError();
    this.#flush(true);
    const c = this.#c;
    const key = this.#key;
    const stageId = this.#stageId;
    const count = this.#seq;
    const throwAway = this.#throwAway;
    const sum = new Uint8Array(this.#h.digest());
    return {
      size: this.#size,
      hash(sealed: boolean): Uint8Array {
        if (sealed !== key.sealed) throw new Error("internal error: content staged in the other form");
        if (sealed) {
          // LOCKED if the data key changed since the content was staged: part of the key check
          const now = c.key;
          if (now === null || Buffer.compare(now.id, key.keyId!) !== 0) fail("LOCKED", "the data key changed");
        }
        return sum;
      },
      chunks(emit): void {
        // one chunk in memory at a time
        for (let i = 0; i < count; i++) {
          const row = c.db.get("SELECT data FROM temp.amqhora_stage WHERE stage = ? AND seq = ?", stageId, i);
          if (row === undefined) throw new Error(`internal error: staged chunk ${i} is missing`);
          let data = row.data as Uint8Array;
          if (throwAway !== null) {
            const opened = xchacha20poly1305Open(throwAway, stagingNonce(i), data, new Uint8Array());
            if (opened === null) throw new Error("internal error: a staged chunk does not open");
            data = opened;
          }
          emit(data);
        }
        throwAway?.fill(0);
      },
    };
  }

  /** Wipes the throw-away key: also when staging failed. */
  wipe(): void {
    this.#throwAway?.fill(0);
  }
}

function stage(c: Core, source: Iterable<Uint8Array>, stageId: number, key: StagingKey): ContentSource {
  const s = new Stager(c, stageId, key);
  try {
    for (const piece of source) s.add(piece);
    return s.done();
  } catch (e) {
    s.wipe();
    throw e;
  }
}

async function stageAsync(
  c: Core,
  source: AsyncIterable<Uint8Array> | Iterable<Uint8Array>,
  stageId: number,
  key: StagingKey,
): Promise<ContentSource> {
  const s = new Stager(c, stageId, key);
  try {
    for await (const piece of source) s.add(piece);
    return s.done();
  } catch (e) {
    s.wipe();
    throw e;
  }
}

/**
 * Removes a stage's rows; an error is ignored, as in Go: the write has
 * committed or failed with its own error by then, and the temporary table
 * goes with the connection.
 */
function dropStage(c: Core, stageId: number): void {
  if (c.closed) return;
  try {
    c.db.run("DELETE FROM temp.amqhora_stage WHERE stage = ?", stageId);
  } catch {
    // only staged rows are left behind
  }
}

/** A note whose sealing the first run of the checks fixed. */
function pinned(note: Note, sealed: boolean): Note {
  return { ...note, sealing: sealed ? "sealed" : "plain", sealed };
}

type Pieces = Iterable<Uint8Array>;
type AsyncPieces = AsyncIterable<Uint8Array> | Iterable<Uint8Array>;

/** A streamed write between its first checks and the transaction that makes the version. */
interface Streamed {
  stageId: number;
  key: StagingKey;
  finish(src: ContentSource): Id;
}

/** The first run of write's checks, before the first piece is read; it decides whether the content is sealed. */
function beginWrite(c: Core, file: Id, o: WriteOptions): Streamed {
  const note = noteOf(o);
  const then = callbackOf(o);
  c.enter();
  const vid = c.ids.nextId();
  const now = c.now();
  const first = c.transaction(true, () => checkWrite(c, vid, file, null, o.mediaType, note, null, now));
  return {
    stageId: ++stages,
    key: stagingKey(c, first.note.sealed),
    finish(src) {
      c.enter();
      return c.transaction(true, () => {
        applyWrite(c, checkWrite(c, vid, file, null, o.mediaType, pinned(note, first.note.sealed), src, now));
        if (then !== null) runThen(c, now, file, vid, then);
        return vid;
      });
    },
  };
}

/** The first run of the checks of create_file_with_content, as beginWrite. */
function beginCreate(c: Core, parent: Id, name: string, sealedName: boolean, o: WriteOptions): Streamed {
  const note = noteOf(o);
  const then = callbackOf(o);
  c.enter();
  const id = c.ids.nextId();
  const vid = c.ids.nextId();
  const now = c.now();
  const first = c.transaction(true, () =>
    checkCreateWithContent(c, id, vid, parent, name, sealedName, o, note, null, now),
  );
  const sealed = first.write.note.sealed;
  return {
    stageId: ++stages,
    key: stagingKey(c, sealed),
    finish(src) {
      c.enter();
      return c.transaction(true, () => {
        const p = checkCreateWithContent(c, id, vid, parent, name, sealedName, o, pinned(note, sealed), src, now);
        applyCreate(c, p.create);
        applyWrite(c, p.write);
        if (then !== null) runThen(c, now, id, vid, then);
        return id;
      });
    },
  };
}

function streamed(c: Core, w: Streamed, source: Pieces): Id {
  try {
    return w.finish(stage(c, source, w.stageId, w.key));
  } finally {
    dropStage(c, w.stageId);
  }
}

async function streamedAsync(c: Core, w: Streamed, source: AsyncPieces): Promise<Id> {
  try {
    return w.finish(await stageAsync(c, source, w.stageId, w.key));
  } finally {
    dropStage(c, w.stageId);
  }
}

/**
 * write with content from a source of pieces: the checks run before the
 * first piece is read and again when the version is made; the first run
 * decides whether the content is sealed.
 */
export function writeFrom(c: Core, file: Id, source: Pieces, o: WriteOptions): Id {
  return streamed(c, beginWrite(c, file, o), source);
}

/** writeFrom with an async source, such as a Node stream; other calls may run while it is read. */
export async function writeFromAsync(c: Core, file: Id, source: AsyncPieces, o: WriteOptions): Promise<Id> {
  return streamedAsync(c, beginWrite(c, file, o), source);
}

/** create_file_with_content with content from a source of pieces, checked as writeFrom is. */
export function createFileFrom(
  c: Core,
  parent: Id,
  name: string,
  sealedName: boolean,
  source: Pieces,
  o: WriteOptions,
): Id {
  return streamed(c, beginCreate(c, parent, name, sealedName, o), source);
}

/** createFileFrom with an async source. */
export async function createFileFromAsync(
  c: Core,
  parent: Id,
  name: string,
  sealedName: boolean,
  source: AsyncPieces,
  o: WriteOptions,
): Promise<Id> {
  return streamedAsync(c, beginCreate(c, parent, name, sealedName, o), source);
}

/** Whether content is in memory rather than a source of pieces. */
export function isBytes(content: Content): content is Uint8Array {
  return content instanceof Uint8Array;
}
