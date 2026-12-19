// Runs one workload of the Amqhora benchmark on the TypeScript implementation
// and prints the result as one line of JSON. The protocol and the workloads
// are described in ../README.md; the other programs do exactly the same. Node
// runs this file and the library's sources as they are (type stripping), with
// the synchronous API, as the Go and Rust programs use theirs.

import { createHash } from "node:crypto";
import { copyFileSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import {
  type Clock,
  type Container,
  type IdSource,
  type RandomSource,
  ed25519Signer,
  Id,
} from "../../impl/typescript/src/index.ts";
import { createForTesting, dumpForTesting, openForTesting } from "../../impl/typescript/src/testing.ts";

// ---------------------------------------------------------------------------
// Deterministic sources, identical in every language

const seed = 0x416d71686f7261n; // "Amqhora"
/** The fixed time of the clock, in Unix milliseconds. */
const t0 = 1_700_000_000_000;
const mediaType = "application/octet-stream";
const password = "correct horse battery staple";
const mask = (1n << 64n) - 1n;

/** The next SplitMix64 output of a state, and the state after it. */
function splitmix(state: bigint): [bigint, bigint] {
  state = (state + 0x9e3779b97f4a7c15n) & mask;
  let z = state;
  z = ((z ^ (z >> 30n)) * 0xbf58476d1ce4e5b9n) & mask;
  z = ((z ^ (z >> 27n)) * 0x94d049bb133111ebn) & mask;
  return [z ^ (z >> 31n), state];
}

/** n SplitMix64 outputs of a state, little-endian, and the state after them. */
function outputs(state: bigint, n: number): [Uint8Array, bigint] {
  const b = new Uint8Array(8 * n);
  const view = new DataView(b.buffer);
  for (let off = 0; off < b.length; off += 8) {
    let v: bigint;
    [v, state] = splitmix(state);
    view.setBigUint64(off, v, true);
  }
  return [b, state];
}

/** size bytes of the stream seed ^ tag << 48 ^ i: SplitMix64 outputs, little-endian. */
function content(tag: number, i: number, size: number): Uint8Array {
  const [b] = outputs(seed ^ (BigInt(tag) << 48n) ^ BigInt(i), Math.ceil(size / 8));
  return b.subarray(0, size);
}

/** The container's source of random bytes: one SplitMix64 stream. */
class Rng implements RandomSource {
  state = seed ^ (0xffffn << 48n);
  buf = new Uint8Array(0);

  randomBytes(n: number): Uint8Array {
    if (this.buf.length < n) {
      const [more, state] = outputs(this.state, Math.ceil((n - this.buf.length) / 8));
      const buf = new Uint8Array(this.buf.length + more.length);
      buf.set(this.buf);
      buf.set(more, this.buf.length);
      this.buf = buf;
      this.state = state;
    }
    const out = this.buf.slice(0, n);
    this.buf = this.buf.subarray(n);
    return out;
  }
}

/** The IDs stream‖n, 8 bytes each, big-endian, n from 1. */
class Ids implements IdSource {
  readonly stream: bigint;
  n = 0n;

  constructor(stream: number) {
    this.stream = BigInt(stream);
  }

  nextId(): Id {
    this.n++;
    const b = new Uint8Array(16);
    const view = new DataView(b.buffer);
    view.setBigUint64(0, this.stream);
    view.setBigUint64(8, this.n);
    return Id.fromBytes(b);
  }
}

/** What a container is created and opened with. */
interface Sources {
  clock: Clock;
  ids: IdSource;
  random: RandomSource;
}

function sources(stream: number, ms: number): Sources {
  return { clock: { now: () => ms }, ids: new Ids(stream), random: new Rng() };
}

const create = (path: string, s: Sources): Container => createForTesting(path, s);
const open = (path: string, s: Sources): Container => openForTesting(path, s);

const folderName = (i: number): string => `folder-${String(i).padStart(3, "0")}`;
const fileName = (i: number): string => `file-${String(i).padStart(4, "0")}.bin`;

// ---------------------------------------------------------------------------
// The result

interface Phase {
  name: string;
  seconds: number;
  ops: number;
  bytes?: number;
}

const result = {
  lang: "typescript",
  workload: "",
  scale: 1,
  phases: [] as Phase[],
  sizes: {} as Record<string, number>,
  check: [] as string[],
};
let dir = "";
let dump = ""; // where to write the dumps; empty: none
const dumps: Record<string, unknown> = {};

/** n times the scale factor, rounded, at least min. */
function scaled(n: number, min: number): number {
  return Math.max(Math.floor(n * result.scale + 0.5), min);
}

/** Runs f, records it as a phase and returns its result. */
function timed<T>(name: string, ops: number, bytes: number, f: () => T): T {
  const start = process.hrtime.bigint();
  const r = f();
  const seconds = Number(process.hrtime.bigint() - start) / 1e9;
  result.phases.push(bytes ? { name, seconds, ops, bytes } : { name, seconds, ops });
  return r;
}

const check = (text: string): void => void result.check.push(text);

function size(name: string, path: string): void {
  result.sizes[name] = statSync(path).size;
}

function takeDump(name: string, c: Container): void {
  if (dump) dumps[name] = dumpForTesting(c);
}

function hashAll(parts: Uint8Array[]): string {
  const h = createHash("sha256");
  for (const p of parts) h.update(p);
  return h.digest("hex");
}

// ---------------------------------------------------------------------------
// Workloads

/**
 * Makes n files of 4 KiB with one version each: in the root, or in folders
 * of 100 if folders is set. Returns the files and versions.
 */
function fillFiles(c: Container, n: number, folders: boolean): [Id[], Id[]] {
  const files: Id[] = [];
  const versions: Id[] = [];
  let parent = Id.root;
  for (let i = 0; i < n; i++) {
    if (folders && i % 100 === 0) parent = c.createFolder(Id.root, folderName(i / 100));
    const f = c.createFile(parent, fileName(i));
    files.push(f);
    versions.push(c.write(f, content(1, i, 4096), { mediaType }));
  }
  return [files, versions];
}

function workloadTree(): void {
  const path = join(dir, "tree.amqhora");
  const c = create(path, sources(1, t0));
  const folders = scaled(100, 1);
  timed("create", folders * 100, 0, () => {
    for (let f = 0; f < folders; f++) {
      const id = c.createFolder(Id.root, folderName(f));
      for (let j = 0; j < 99; j++) c.createFile(id, fileName(j));
    }
  });
  takeDump("tree", c);
  c.close();
  size("container", path);
}

function workloadSmallWrites(): void {
  const path = join(dir, "small.amqhora");
  const c = create(path, sources(1, t0));
  const n = scaled(1000, 1);
  const files: Id[] = [];
  const data: Uint8Array[] = [];
  for (let i = 0; i < n; i++) {
    files.push(c.createFile(Id.root, fileName(i)));
    data.push(content(1, i, 4096));
  }
  timed("write", n, n * 4096, () => {
    for (let i = 0; i < n; i++) c.write(files[i]!, data[i]!, { mediaType });
  });
  takeDump("small", c);
  c.close();
  size("container", path);
}

function workloadHistory(): void {
  const path = join(dir, "history.amqhora");
  const c = create(path, sources(1, t0));
  const f = c.createFile(Id.root, "history.bin");
  c.setKeepCopies(f, 10);
  const n = scaled(500, 12);
  const data: Uint8Array[] = [];
  for (let i = 0; i < n; i++) data.push(content(3, i, 16384));
  timed("write", n, n * 16384, () => {
    for (let i = 0; i < n; i++) c.write(f, data[i]!, { mediaType });
  });
  check(`versions=${c.versions(f).length}`);
  takeDump("history", c);
  c.close();
  size("container", path);
}

/** The block mib times, in pieces of 64 KiB. */
function* repeated(block: Uint8Array, mib: number): Generator<Uint8Array> {
  for (let i = 0; i < mib; i++) {
    for (let off = 0; off < block.length; off += 64 << 10) yield block.subarray(off, off + (64 << 10));
  }
}

function workloadLarge(): void {
  const path = join(dir, "large.amqhora");
  const c = create(path, sources(1, t0));
  const mib = scaled(256, 1);
  const block = content(4, 0, 1 << 20);
  const total = mib * (1 << 20);
  const f = c.createFile(Id.root, "large.bin");
  timed("write", 1, total, () => c.write(f, repeated(block, mib), { mediaType }));
  const read = timed("read", 1, total, () => {
    const r = c.openReader(f);
    let read = 0;
    for (const chunk of r) read += chunk.length;
    r.close();
    return read;
  });
  check(`read_bytes=${read}`);
  takeDump("large", c);
  c.close();
  size("container", path);
}

function workloadReads(): void {
  const path = join(dir, "reads.amqhora");
  const c = create(path, sources(1, t0));
  const n = scaled(1000, 1);
  const [files] = fillFiles(c, n, false);
  const got: Uint8Array[] = [];
  timed("read", 3 * n, 3 * n * 4096, () => {
    for (let pass = 0; pass < 3; pass++) for (const f of files) got.push(c.read(f)!);
  });
  check(`read=${hashAll(got)}`);
  takeDump("reads", c);
  c.close();
}

const rawKey = (): Uint8Array => content(5, 0, 32);

function workloadEncryption(): void {
  const path = join(dir, "encryption.amqhora");
  const c = create(path, sources(1, t0));
  c.encryption.addKey(rawKey(), "bench");
  const n = scaled(1000, 1);
  const data: Uint8Array[] = [];
  for (let i = 0; i < n; i++) data.push(content(1, i, 4096));
  const files: Id[] = [];
  timed("write", n, n * 4096, () => {
    for (let i = 0; i < n; i++) {
      files.push(c.createFile(Id.root, fileName(i), { sealedName: true }));
      c.write(files[i]!, data[i]!, { mediaType, sealing: "sealed" });
    }
  });
  const got: Uint8Array[] = [];
  timed("read", n, n * 4096, () => {
    for (const f of files) got.push(c.read(f)!);
  });
  check(`read=${hashAll(got)}`);
  takeDump("encryption", c);
  c.close();
  size("container", path);
}

function workloadUnlock(): void {
  const path = join(dir, "unlock.amqhora");
  const s = sources(1, t0);
  let c = create(path, s);
  c.encryption.addPassword(password, "bench");
  c.close();
  c = open(path, s);
  timed("unlock", 1, 0, () => c.encryption.unlock(password));
  check(`unlocked=${c.encryption.isUnlocked}`);
  takeDump("unlock", c);
  c.close();
}

function workloadSeal(): void {
  const path = join(dir, "seal.amqhora");
  const c = create(path, sources(1, t0));
  const n = scaled(1000, 1);
  fillFiles(c, n, false);
  c.encryption.addKey(rawKey(), "bench");
  timed("seal", 1, n * 4096, () => c.encryption.seal(Id.root));
  takeDump("seal", c);
  c.close();
  size("container", path);
}

function workloadSignatures(): void {
  const path = join(dir, "signatures.amqhora");
  const c = create(path, sources(1, t0));
  const n = scaled(1000, 1);
  const [files, versions] = fillFiles(c, n, false);
  const key = ed25519Signer(Uint8Array.from({ length: 32 }, (_, i) => i));
  const sigs: Id[] = [];
  timed("sign", n, 0, () => {
    for (let i = 0; i < n; i++) sigs.push(c.signatures.signVersion(files[i]!, versions[i]!, key, "Bench Signer"));
  });
  let valid = 0;
  timed("verify", n, 0, () => {
    for (const g of sigs) if (c.signatures.verify(g) === "valid") valid++;
  });
  check(`valid=${valid}`);
  takeDump("signatures", c);
  c.close();
  size("container", path);
}

function workloadExchange(): void {
  const path = join(dir, "source.amqhora");
  const c = create(path, sources(1, t0));
  const n = scaled(1000, 1);
  fillFiles(c, n, true);
  const formats = [
    ["zip", "export.zip"],
    ["sqlar", "export.sqlar"],
    ["folder", "export"],
  ] as const;
  formats.forEach(([format, file], k) => {
    const out = join(dir, file);
    const exported = timed(`export-${format}`, n, n * 4096, () => c.exportTo(out, format, Id.root));
    if (format !== "folder") size(format, out);
    const d = create(join(dir, `import-${format}.amqhora`), sources(10 + k, t0));
    const imported = timed(`import-${format}`, n, n * 4096, () => d.importFrom(out, format, { into: Id.root }));
    check(`${format}=${exported}/${imported}`);
    takeDump(`import-${format}`, d);
    d.close();
  });
  c.close();
}

function workloadMerge(): void {
  const base = join(dir, "base.amqhora");
  const c = create(base, sources(1, t0));
  const n = scaled(2000, 4);
  const changed = scaled(500, 1);
  const renamed = scaled(100, 1);
  const [files] = fillFiles(c, n, true);
  c.close();
  const pathA = join(dir, "a.amqhora");
  const pathB = join(dir, "b.amqhora");
  copyFileSync(base, pathA);
  copyFileSync(base, pathB);
  const edit = (path: string, stream: number, ms: number, from: number, suffix: string): Container => {
    const c = open(path, sources(stream, ms));
    for (let i = from; i < from + changed; i++) c.write(files[i]!, content(2, i, 4096), { mediaType });
    const start = 2 * changed + Math.floor(from / changed) * renamed;
    for (let i = start; i < start + renamed; i++) {
      c.rename(files[i]!, `file-${String(i).padStart(4, "0")}-${suffix}.bin`);
    }
    return c;
  };
  const a = edit(pathA, 2, t0 + 1000, 0, "a");
  const b = edit(pathB, 3, t0 + 2000, changed, "b");
  const conflicts = timed("merge", 1, 0, () => a.merge(b));
  check(`conflicts=${conflicts.length}`);
  takeDump("merged", a);
  a.close();
  b.close();
  size("container", pathA);
}

function workloadOpen(): void {
  const path = join(dir, "open.amqhora");
  const s = sources(1, t0);
  let c = create(path, s);
  const folders = scaled(100, 1);
  const versions = scaled(1000, 1);
  let written = 0;
  for (let f = 0; f < folders; f++) {
    const id = c.createFolder(Id.root, folderName(f));
    for (let j = 0; j < 99; j++) {
      const file = c.createFile(id, fileName(j));
      if (written < versions) {
        c.write(file, content(1, written, 4096), { mediaType });
        written++;
      }
    }
  }
  c.close();
  const times = 20;
  timed("open", times, 0, () => {
    for (let i = 0; i < times; i++) open(path, s).close();
  });
  c = open(path, s);
  takeDump("open", c);
  c.close();
  size("container", path);
}

function workloadCheck(): void {
  const path = join(dir, "check.amqhora");
  const c = create(path, sources(1, t0));
  const n = scaled(1000, 1);
  fillFiles(c, n, false);
  const problems = timed("check", 1, n * 4096, () => c.maintenance.check({ content: true }));
  check(`problems=${problems.length}`);
  takeDump("check", c);
  c.close();
}

const workloads: Record<string, () => void> = {
  tree: workloadTree,
  "small-writes": workloadSmallWrites,
  history: workloadHistory,
  large: workloadLarge,
  reads: workloadReads,
  encryption: workloadEncryption,
  unlock: workloadUnlock,
  seal: workloadSeal,
  signatures: workloadSignatures,
  exchange: workloadExchange,
  merge: workloadMerge,
  open: workloadOpen,
  check: workloadCheck,
};

function usage(): never {
  process.stderr.write("usage: bench [-scale f] [-dump file] <workload> <empty folder>\n");
  process.exit(2);
}

const rest: string[] = [];
const args = process.argv.slice(2);
for (let i = 0; i < args.length; i++) {
  if (args[i] === "-scale" && i + 1 < args.length) {
    result.scale = Number(args[++i]);
    if (!Number.isFinite(result.scale)) usage();
  } else if (args[i] === "-dump" && i + 1 < args.length) {
    dump = args[++i]!;
  } else {
    rest.push(args[i]!);
  }
}
if (rest.length !== 2) usage();
const run = workloads[rest[0]!];
if (!run) {
  process.stderr.write(`bench: unknown workload ${JSON.stringify(rest[0])}\n`);
  process.exit(2);
}
result.workload = rest[0]!;
dir = rest[1]!;
run();
// change_count and the like are bigints in the library; the dump's values are small
const bigints = (_key: string, v: unknown): unknown => (typeof v === "bigint" ? Number(v) : v);
if (dump) writeFileSync(dump, JSON.stringify(dumps, bigints));
process.stdout.write(JSON.stringify(result) + "\n");
