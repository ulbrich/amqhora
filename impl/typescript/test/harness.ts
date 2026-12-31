// Runs the conformance tests generated from the Lean specification
// (conformance/*.json) against this implementation. Every case runs and must
// give exactly the expected results; a case that uses an operation this
// library does not have yet is reported as a to-do (pendingOps), and a file
// whose runner does not exist yet as pending (pendingFiles), each with its
// count, so that nothing is skipped silently.

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { isDeepStrictEqual } from "node:util";
import { after, describe, it } from "node:test";
import { DatabaseSync } from "node:sqlite";
import { lstatSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import {
  AmqhoraError,
  type Container,
  DamagedArchiveError,
  ed25519Signer,
  Id,
  InvalidArgumentError,
  memory,
  TooLargeForZipError,
  UnportableNameError,
} from "../src/index.ts";
import type { KeyPart, Sealing, VersionOptions } from "../src/index.ts";
import { createForTesting, dumpForTesting, rawDumpForTesting } from "../src/testing.ts";

export const conformanceDir = join(import.meta.dirname, "..", "..", "..", "conformance");

/**
 * The operations of the conformance files this library does not have yet. A
 * case with one of them is a to-do, listed with its count; the list shrinks
 * loop by loop until it is empty.
 */
export const pendingOps = new Set<string>();

/** The conformance files whose runner does not exist yet, with the reason. */
export const pendingFiles = new Map<string, string>();

/** The clock the test sets before every step. */
export class ScriptedClock {
  ms: number;
  constructor(ms: number) {
    this.ms = ms;
  }
  now(): number {
    return this.ms;
  }
}

/** Hands out exactly the IDs the test queues; with rootWhenEmpty, as for copies, a missing ID is the root's. */
export class ScriptedIds {
  queue: Id[] = [];
  rootWhenEmpty = false;
  nextId(): Id {
    const id = this.queue.shift();
    if (id !== undefined) return id;
    if (this.rootWhenEmpty) return Id.root;
    throw new Error("the test did not provide an ID");
  }
}

/**
 * Gives the bytes the test queues first, then those of the deterministic
 * stream of the step (conformance/README.md, "Random bytes"): SHA-256 of the
 * step's number and a block counter, 8 bytes big-endian each.
 */
export class ScriptedRandom {
  queue: Uint8Array[] = [];
  #step = 0n;
  #block = 0n;
  #stream: Uint8Array = new Uint8Array();

  startStep(n: number): void {
    this.#step = BigInt(n);
    this.#block = 0n;
    this.#stream = new Uint8Array();
  }

  randomBytes(n: number): Uint8Array {
    const queued = this.queue.shift();
    if (queued !== undefined) {
      if (queued.length !== n) throw new Error(`the test queued ${queued.length} random bytes, ${n} were asked for`);
      return queued;
    }
    const out = new Uint8Array(n);
    for (let i = 0; i < n;) {
      if (this.#stream.length === 0) {
        const seed = Buffer.alloc(16);
        seed.writeBigUInt64BE(this.#step, 0);
        seed.writeBigUInt64BE(this.#block, 8);
        this.#stream = createHash("sha256").update(seed).digest();
        this.#block++;
      }
      const m = Math.min(n - i, this.#stream.length);
      out.set(this.#stream.subarray(0, m), i);
      this.#stream = this.#stream.subarray(m);
      i += m;
    }
    return out;
  }
}

// eslint-disable-next-line @typescript-eslint/no-explicit-any
export type Step = Record<string, any>;

export interface TestCase {
  name: string;
  created_at: number;
  chunk_size: number;
  steps: Step[];
  final: unknown;
  reads?: Step[];
}

const id = (hex: string): Id => Id.parse(hex);

function sealing(s: Step): Sealing {
  switch (s.sealing ?? "like_current") {
    case "sealed":
      return "sealed";
    case "plain":
      return "plain";
    case "like_current":
      return "likeCurrent";
    default:
      throw new Error(`unknown sealing ${s.sealing}`);
  }
}

function versionOptions(s: Step): VersionOptions {
  const o: VersionOptions = { sealing: sealing(s) };
  if (s.media_type !== undefined) o.mediaType = s.media_type;
  if (s.comment !== null && s.comment !== undefined) o.comment = s.comment;
  if (s.created_by !== null && s.created_by !== undefined) o.author = s.created_by;
  return o;
}

/** The content of a write step: one piece per read of its source, if it has pieces, else in memory. */
function content(s: Step): Uint8Array | Iterable<Uint8Array> {
  if (Array.isArray(s.pieces)) return (s.pieces as string[]).map((p) => new Uint8Array(Buffer.from(p, "utf8")));
  return new Uint8Array(Buffer.from(s.content as string, "utf8"));
}

/** The code of an error as the tests write it, "ok" without one. */
export function codeOf(run: () => void): string {
  try {
    run();
    return "ok";
  } catch (e) {
    if (e instanceof AmqhoraError) return e.code;
    if (e instanceof DamagedArchiveError || e instanceof UnportableNameError || e instanceof TooLargeForZipError)
      return e.code;
    return `unexpected error: ${e instanceof Error ? e.stack : String(e)}`;
  }
}

/** Runs every read of a case on its final state (conformance/README.md, "Reads"). */
export function checkReads(c: Container, reads: Step[]): void {
  const ids = (list: { id: Id }[]): string[] => list.map((x) => x.id.hex);
  for (const r of reads) {
    let got: unknown;
    let key = "ids";
    const code = codeOf(() => {
      switch (r.read) {
        case "children":
          got = ids(c.children(id(r.id)));
          break;
        case "is_in_trash":
          [got, key] = [c.trash.contains(id(r.id)), "value"];
          break;
        case "path_of":
          [got, key] = [c.pathOf(id(r.id)), "path"];
          break;
        case "node_at":
          [got, key] = [c.nodeAt(r.path).id.hex, "id"];
          break;
        case "versions":
          got = ids(c.versions(id(r.id)));
          break;
        case "get_preview":
          [got, key] = [c.previews.get(id(r.id), r.min_px)?.maxPx ?? null, "max_px"];
          break;
        case "signatures":
          got = ids(c.signatures.all());
          break;
        case "open_value":
          [got, key] = [openValue(c, r), "plain"];
          break;
        default:
          throw new Error(`unknown read ${r.read}`);
      }
    });
    const what = `${r.read} ${r.id ?? ""}${r.path ?? ""}`;
    assert.equal(code, r.expect, what);
    if (code === "ok") assert.deepEqual(got, r[key], what);
  }
}

/** The file of the container of a case, for its sql steps; null in memory. */
export let containerPath: string | null = null;

/** Where a case's archives go, how many there are, and what its last export wrote. */
let exchangeDir: string | null = null;
let archiveCount = 0;
let lastExport: string | null = null;

function nextArchive(format: string): string {
  if (exchangeDir === null) throw new Error("no folder for archives");
  archiveCount++;
  return join(exchangeDir, `archive-${archiveCount}.${format}`);
}

function testKey(s: Step): ReturnType<typeof ed25519Signer> {
  const key = ed25519Signer(unhex(s.private_key));
  if (Buffer.from(key.publicKey).toString("hex") !== s.public_key)
    throw new Error("the test key does not match its public key");
  return key;
}

const unhex = (h: string): Uint8Array => Uint8Array.from(Buffer.from(h, "hex"));

/** Runs one step and returns "ok" or the error code. */
export function runStep(c: Container, ids: ScriptedIds, random: ScriptedRandom, s: Step): string {
  try {
    switch (s.op) {
      case "read_range":
        return readRange(c, s);
      case "verify": {
        let status = "";
        const code = codeOf(() => {
          status = c.signatures.verify(id(s.id));
        });
        if (code === "ok" && status !== s.result) return `verify gives ${status}, not ${s.result}`;
        return code;
      }
      case "search": {
        let hits: unknown[] = [];
        const code = codeOf(() => {
          hits = c.search
            .query(s.query, s.limit)
            .map((h) => ({ id: h.node.hex, version_id: h.version?.hex ?? null, path: h.path }))
            .sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0));
        });
        if (code === "ok" && !isDeepStrictEqual(hits, plain(s.hits))) {
          return `hits ${JSON.stringify(hits)}, not ${JSON.stringify(s.hits)}`;
        }
        return code;
      }
      case "open_value": {
        let opened = "";
        const code = codeOf(() => {
          opened = openValue(c, s);
        });
        return code === "ok" && opened !== s.plain ? `opened ${opened}` : code;
      }
      case "import":
        for (const i of s.new_ids as string[]) ids.queue.push(id(i));
        ids.rootWhenEmpty = true;
        return importStep(c, s);
      case "export":
        return exportStep(c, s);
      case "sql": {
        if (containerPath === null) throw new Error("an sql step on a container in memory");
        const db = new DatabaseSync(containerPath, { defensive: false });
        try {
          db.exec(s.sql);
        } finally {
          db.close();
        }
        return "ok";
      }
    }
    return codeOf(() => applyStep(c, ids, random, s));
  } finally {
    ids.queue = [];
    ids.rootWhenEmpty = false;
    random.queue = [];
  }
}

/** Runs `use` on a connection of its own to the case's file. */
function onFile<T>(use: (db: DatabaseSync) => T): T {
  if (containerPath === null) throw new Error("a container in memory");
  const db = new DatabaseSync(containerPath);
  try {
    return use(db);
  } finally {
    db.close();
  }
}

/** The row of a seal_value or open_value: the primary key, in its order. */
function rowOf(s: Step): KeyPart[] {
  return (s.row as Step[]).map((p) => {
    if (p.integer !== undefined) return BigInt(p.integer);
    return p.text !== undefined ? p.text : unhex(p.blob);
  });
}

/** Opens, for the step's place, the value the step's query gives. */
function openValue(c: Container, s: Step): string {
  const sealed = onFile((db) => Object.values(db.prepare(s.sql).get()!)[0] as Uint8Array);
  return Buffer.from(c.encryption.openValue(s.table, s.column, rowOf(s), sealed)).toString("utf8");
}

function applyStep(c: Container, ids: ScriptedIds, random: ScriptedRandom, s: Step): void {
  switch (s.op) {
    case "seal_value": {
      const sealed = c.encryption.sealValue(s.table, s.column, rowOf(s), Buffer.from(s.plain, "utf8"));
      onFile((db) => db.prepare(s.sql).run(sealed));
      break;
    }
    case "create_folder":
      ids.queue.push(id(s.id));
      c.createFolder(id(s.parent), s.name, { sealedName: s.sealed === true });
      return;
    case "create_file":
      ids.queue.push(id(s.id));
      c.createFile(id(s.parent), s.name, { sealedName: s.sealed === true });
      return;
    case "rename":
      c.rename(id(s.id), s.name);
      return;
    case "move":
      c.move(id(s.id), id(s.parent));
      return;
    case "move_as":
      c.moveAs(id(s.id), id(s.parent), s.name);
      return;
    case "soft_delete":
      c.trash.delete(id(s.id));
      return;
    case "restore":
      c.trash.restore(id(s.id), s.name ?? undefined);
      return;
    case "purge":
      c.trash.purge(id(s.id));
      return;
    case "set_deletable":
      c.setDeletable(id(s.id), s.value);
      return;
    case "set_writable":
      c.setWritable(id(s.id), s.value);
      return;
    case "set_property":
      c.properties.set(s.key, s.value);
      return;
    case "remove_property":
      c.properties.remove(s.key);
      return;
    case "write":
      ids.queue.push(id(s.new_version_id));
      c.write(id(s.id), content(s), versionOptions(s));
      return;
    case "create_file_with_content":
      ids.queue.push(id(s.id), id(s.new_version_id));
      c.createFile(id(s.parent), s.name, {
        ...versionOptions(s),
        sealedName: s.sealed_name === true,
        content: content(s),
      });
      return;
    case "set_head":
      c.setHead(id(s.id), id(s.version_id));
      return;
    case "revert": {
      ids.queue.push(id(s.new_version_id));
      const { mediaType: _, ...o } = versionOptions(s);
      c.revert(id(s.id), id(s.version_id), o);
      return;
    }
    case "soft_delete_version":
      c.trash.deleteVersion(id(s.id), id(s.version_id));
      return;
    case "restore_version":
      c.trash.restoreVersion(id(s.id), id(s.version_id));
      return;
    case "set_keep_copies":
      c.setKeepCopies(id(s.id), s.value);
      return;
    case "empty_trash":
      c.trash.empty();
      return;
    case "gc_blobs":
      c.maintenance.collectGarbage();
      return;
    case "copy":
      for (const i of s.new_ids as string[]) ids.queue.push(id(i));
      ids.rootWhenEmpty = true;
      c.copy(id(s.id), id(s.parent), s.name ?? undefined);
      return;
    case "set_node_property":
      c.nodeProperties.set(id(s.id), s.key, s.value);
      return;
    case "remove_node_property":
      c.nodeProperties.remove(id(s.id), s.key);
      return;
    case "register_extension":
      c.extensions.register(s.name, s.purpose, s.owner ?? "");
      return;
    case "remove_extension":
      c.extensions.remove(s.name);
      return;
    case "set_preview":
      c.previews.set(id(s.id), unhex(s.image), s.max_px);
      return;
    case "use_as_container_preview":
      c.previews.useAsContainer(id(s.id));
      return;
    case "remove_previews":
      c.previews.remove(id(s.id));
      return;
    case "sign_version":
      ids.queue.push(id(s.new_signature_id));
      c.signatures.signVersion(id(s.id), id(s.version_id), testKey(s), s.signer ?? "");
      return;
    case "sign_container":
      ids.queue.push(id(s.new_signature_id));
      c.signatures.signContainer(testKey(s), s.signer ?? "");
      return;
    case "add_password":
    case "add_key":
      ids.queue.push(id(s.id));
      if (s.data_key !== undefined && s.data_key !== null) random.queue.push(unhex(s.data_key), id(s.key_id).raw);
      if (s.op === "add_password") c.encryption.addPassword(s.password, s.label ?? "");
      else c.encryption.addKey(unhex(s.raw_key), s.label ?? "");
      return;
    case "unlock":
      if (s.password !== undefined && s.password !== null) c.encryption.unlock(s.password);
      else c.encryption.unlockWithKey(unhex(s.raw_key));
      return;
    case "lock":
      c.encryption.lock();
      return;
    case "remove_key":
      c.encryption.removeKey(id(s.id));
      return;
    case "seal":
      c.encryption.seal(id(s.id));
      return;
    case "rekey":
      ids.queue.push(id(s.id));
      random.queue.push(unhex(s.data_key), id(s.key_id).raw);
      if (s.password !== undefined && s.password !== null) c.encryption.rekeyWithPassword(s.password, s.label ?? "");
      else c.encryption.rekeyWithKey(unhex(s.raw_key), s.label ?? "");
      return;
    default:
      throw new Error(`unknown operation ${s.op}`);
  }
}

/** Writes an import step's archive to a file (or takes the last export) and imports it. */
function importStep(c: Container, s: Step): string {
  let path: string;
  if (s.archive === null) {
    path = lastExport!;
  } else if (s.format === "folder") {
    path = nextArchive("folder");
    mkdirSync(path);
    for (const e of s.archive as { path: string; folder?: boolean; content?: string; link?: string }[]) {
      const at = join(path, e.path);
      if (e.folder === true) mkdirSync(at);
      else if (e.link !== undefined) symlinkSync(e.link, at);
      else writeFileSync(at, e.content!);
    }
  } else if (s.format === "zip") {
    path = nextArchive("zip");
    writeFileSync(path, unhex(s.archive as string));
  } else {
    path = nextArchive("sqlar");
    const db = new DatabaseSync(path);
    try {
      for (const q of s.archive as string[]) db.exec(q);
    } finally {
      db.close();
    }
  }
  let files = 0;
  const code = codeOf(() => {
    files = c.importFrom(path, s.format, {
      into: id(s.into),
      ...(s.sealed === true ? { sealed: true } : {}),
      ...(s.update_existing === true ? { updateExisting: true } : {}),
      sealing: sealing(s),
      ...(s.comment !== undefined && s.comment !== null ? { comment: s.comment } : {}),
      ...(s.created_by !== undefined && s.created_by !== null ? { author: s.created_by } : {}),
      ...(s.media_type !== undefined && s.media_type !== null ? { mediaTypeOf: () => s.media_type } : {}),
    });
  });
  if (code === "ok" && files !== s.files) return `imported ${files} files, not ${s.files}`;
  return code;
}

/** Exports, compares the entries of the archive with the step's, and checks that a failed export leaves nothing behind. */
function exportStep(c: Container, s: Step): string {
  const path = nextArchive(s.format);
  let files = 0;
  const code = codeOf(() => {
    files = c.exportTo(path, s.format, id(s.from));
  });
  if (code !== "ok") {
    if (lstatSync(path, { throwIfNoEntry: false }) !== undefined) return `a failed export left ${path} behind`;
    return code;
  }
  if (files !== s.files) return `exported ${files} files, not ${s.files}`;
  const want = s.entries as Record<string, unknown>[] | null;
  if (want !== null && want !== undefined) {
    const got = s.format === "zip" ? zipEntries(readFileSync(path)) : sqlarEntries(path);
    if (got.length !== want.length) return `${got.length} entries, not ${want.length}: ${JSON.stringify(got)}`;
    for (let i = 0; i < want.length; i++) {
      for (const [k, v] of Object.entries(want[i]!)) {
        if (v !== null && String(got[i]![k]) !== String(v)) {
          return `entry ${i + 1} (${String(got[i]!.name)}): ${k} is ${String(got[i]![k])}, not ${String(v)}`;
        }
      }
    }
  }
  lastExport = path;
  return "ok";
}

/** A ZIP file's central directory (no comment, no ZIP64); a name that is not plain ASCII must have the UTF-8 flag. */
function zipEntries(zip: Buffer): Record<string, unknown>[] {
  const end = zip.length - 22;
  if (zip.readUInt32LE(end) !== 0x06054b50) throw new Error("the end record does not end the file");
  const entries: Record<string, unknown>[] = [];
  let at = zip.readUInt32LE(end + 16);
  for (let i = 0; i < zip.readUInt16LE(end + 10); i++) {
    if (zip.readUInt32LE(at) !== 0x02014b50) throw new Error("damaged directory");
    const nameLength = zip.readUInt16LE(at + 28);
    const extraLength = zip.readUInt16LE(at + 30);
    const name = zip.subarray(at + 46, at + 46 + nameLength);
    if (name.some((b) => b >= 0x80) && (zip.readUInt16LE(at + 8) & 0x800) === 0)
      throw new Error(`${name.toString()} lacks the UTF-8 flag`);
    let unix: number | null = null;
    let extra = zip.subarray(at + 46 + nameLength, at + 46 + nameLength + extraLength);
    while (extra.length >= 4) {
      const tag = extra.readUInt16LE(0);
      const size = extra.readUInt16LE(2);
      if (tag === 0x5455 && size >= 5) unix = extra.readUInt32LE(5);
      extra = extra.subarray(Math.min(4 + size, extra.length));
    }
    entries.push({
      name: name.toString("utf8"),
      folder: name.length > 0 && name[name.length - 1] === 0x2f,
      size: zip.readUInt32LE(at + 24),
      crc32: zip.readUInt32LE(at + 16),
      dos_date: zip.readUInt16LE(at + 14),
      dos_time: zip.readUInt16LE(at + 12),
      unix_time: unix,
    });
    at += 46 + nameLength + extraLength + zip.readUInt16LE(at + 32);
  }
  return entries;
}

/** The rows of an SQLite Archive by name. */
function sqlarEntries(path: string): Record<string, unknown>[] {
  const db = new DatabaseSync(path, { readOnly: true });
  try {
    const st = db.prepare("SELECT name, mode, mtime, sz FROM sqlar ORDER BY name");
    st.setReadBigInts(true);
    return (st.all() as { name: string; mode: bigint; mtime: bigint; sz: bigint }[]).map((r) => ({
      name: r.name,
      folder: (r.mode & 0xf000n) === 0x4000n,
      size: r.sz,
      mtime: r.mtime,
    }));
  } finally {
    db.close();
  }
}

/** A read_range step: "ok" if it gives the expected bytes, INVALID_RANGE for a range outside the content. */
function readRange(c: Container, s: Step): string {
  try {
    const r = c.openReader(id(s.id), {
      ...(s.version_id === null ? {} : { version: id(s.version_id) }),
      start: s.start,
      ...(s.end === null ? {} : { end: s.end }),
    });
    const got = Buffer.from(r.readAll()).toString("hex");
    return got === s.bytes ? "ok" : `read ${got}, not ${s.bytes}`;
  } catch (e) {
    if (e instanceof AmqhoraError) return e.code;
    if (e instanceof InvalidArgumentError) return "INVALID_RANGE";
    return `unexpected error: ${e instanceof Error ? e.stack : String(e)}`;
  }
}

/** A value as JSON gives it: key order does not matter, bigints become numbers. */
export function plain(v: unknown): unknown {
  return JSON.parse(JSON.stringify(v, (_k, x) => (typeof x === "bigint" ? { bigint: String(x) } : x)));
}

/** JSON.parse with integers beyond Number.MAX_SAFE_INTEGER as bigints, exactly. */
export function parseJson(text: string): unknown {
  return JSON.parse(text, (_k, v, context?: { source?: string }) =>
    typeof v === "number" && !Number.isSafeInteger(v) && /^-?[0-9]+$/.test(context?.source ?? "")
      ? BigInt(context!.source!)
      : v,
  );
}

/** The operations a case uses that this library does not have yet. */
export function missingOps(steps: Step[]): string[] {
  return [...new Set(steps.map((s) => s.op as string).filter((op) => pendingOps.has(op)))].sort();
}

/**
 * Runs steps on a container, the first with the random stream of step
 * `first`; a failing step must change nothing.
 */
export function runSteps(
  c: Container,
  clock: ScriptedClock,
  ids: ScriptedIds,
  random: ScriptedRandom,
  steps: Step[],
  first: number,
  label: string,
): void {
  steps.forEach((s, i) => {
    if (s.now !== undefined && s.now !== null) clock.ms = s.now;
    random.startStep(first + i);
    // a failing step must change nothing, also nothing a later step would hide
    const before = s.expect === "ok" ? null : plain(dumpForTesting(c));
    const got = runStep(c, ids, random, s);
    assert.equal(got, s.expect, `${label} ${i + 1} (${s.op} ${s.id ?? ""})`);
    if (before !== null) {
      assert.deepEqual(plain(dumpForTesting(c)), before, `${label} ${i + 1} (${s.op}) failed but changed the state`);
    }
  });
}

/** Runs a case of the common format; rawPath is where its raw dump goes, if anywhere. */
export function runCase(tc: TestCase, rawPath: string | null): void {
  const clock = new ScriptedClock(tc.created_at);
  const ids = new ScriptedIds();
  ids.queue.push(id("ffffffffffffffffffffffffffffffff"));
  const random = new ScriptedRandom();
  const dir = tc.steps.some((s) => s.op === "sql") ? mkdtempSync(join(tmpdir(), "amqhora-case-")) : null;
  containerPath = dir === null ? null : join(dir, "case.amqhora");
  exchangeDir = tc.steps.some((s) => s.op === "import" || s.op === "export")
    ? mkdtempSync(join(tmpdir(), "amqhora-archives-"))
    : null;
  archiveCount = 0;
  lastExport = null;
  const c = createForTesting(containerPath ?? memory, {
    clock,
    ids,
    random,
    chunkSize: tc.chunk_size,
    argon2: { memoryKiB: 8, passes: 1 },
  });
  try {
    runSteps(c, clock, ids, random, tc.steps, 1, "step");
    const dump = dumpForTesting(c);
    assert.deepEqual(plain(dump), plain(tc.final), "final state");
    checkReads(c, tc.reads ?? []);
    for (const g of dump.signatures) {
      let status = "";
      const code = codeOf(() => {
        status = c.signatures.verify(id(g.id));
      });
      if (code === "LOCKED" || (g.scheme !== "ed25519" && code === "UNSUPPORTED_VERSION")) continue;
      assert.ok(code === "ok" && status !== "invalid", `signature ${g.id} is ${status} (${code})`);
    }
    for (const v of dump.versions) {
      if (v.sealed && !dump.unlocked) continue;
      const data = c.readVersion(id(v.node), id(v.id));
      if (!v.sealed) {
        assert.equal(
          createHash("sha256").update(data).digest("hex"),
          v.blob,
          `version ${v.id} reads back other content`,
        );
      }
      const streamed = c.openReader(id(v.node), { version: id(v.id) }).readAll();
      assert.deepEqual(Buffer.from(streamed), Buffer.from(data), `version ${v.id} streams other content`);
    }
    if (rawPath !== null) {
      const raw = rawDumpForTesting(c);
      writeFileSync(rawPath, Buffer.concat([Buffer.from(`${tc.name}\n`, "utf8"), raw]));
    }
  } finally {
    c.close();
    if (dir !== null) rmSync(dir, { recursive: true, force: true });
    if (exchangeDir !== null) rmSync(exchangeDir, { recursive: true, force: true });
    containerPath = null;
    exchangeDir = null;
  }
}

/** The slices whose raw dump `make conformance-cross` compares. */
const rawSlices = new Set([
  "tree",
  "content",
  "history",
  "previews",
  "signatures",
  "encryption",
  "copy",
  "exchange",
  "metadata",
  "values",
]);

function rawDumpPath(slice: string, i: number): string | null {
  const dir = process.env.AMQHORA_RAW_DUMP_DIR;
  if (dir === undefined || dir === "" || !rawSlices.has(slice)) return null;
  mkdirSync(dir, { recursive: true });
  return join(dir, `${slice}-${String(i + 1).padStart(3, "0")}.txt`);
}

/** Registers the tests of one conformance file of the common format, and prints its counts at the end. */
export function conformanceFile(file: string, runner: (tc: TestCase, rawPath: string | null) => void = runCase): void {
  const slice = file.replace(/\.json$/, "");
  const doc = parseJson(readFileSync(join(conformanceDir, file), "utf8")) as { format: string; cases: TestCase[] };
  assert.equal(doc.format, "amqhora-conformance/1");
  assert.ok(doc.cases.length > 0, "no cases");
  const pending = new Map<string, number>();
  let running = 0;
  describe(file, () => {
    after((t) => {
      const todo = doc.cases.length - running;
      const ops = [...pending].map(([op, n]) => `${op} ${n}`).join(", ");
      t.diagnostic(`${slice}: ${running}/${doc.cases.length} run${todo > 0 ? `, ${todo} pending (${ops})` : ""}`);
    });
    doc.cases.forEach((tc, i) => {
      const missing = missingOps(tc.steps);
      if (missing.length > 0) {
        for (const op of missing) pending.set(op, (pending.get(op) ?? 0) + 1);
        it.todo(`${tc.name} (needs ${missing.join(", ")})`);
        return;
      }
      running++;
      it(tc.name, () => runner(tc, rawDumpPath(slice, i)));
    });
  });
}

/** Registers a pending conformance file: its cases are counted, not run. */
export function pendingFile(file: string): void {
  const doc = JSON.parse(readFileSync(join(conformanceDir, file), "utf8")) as { cases?: unknown[] };
  const n = Array.isArray(doc.cases) ? doc.cases.length : Object.keys(doc).length;
  describe(file, () => {
    after((t) => t.diagnostic(`${file.replace(/\.json$/, "")}: 0/${n} run, all pending (${pendingFiles.get(file)})`));
    it.todo(`${n} cases pending (${pendingFiles.get(file)})`);
  });
}
