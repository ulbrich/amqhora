// Exchange (SPECIFICATION 2.13): export to a folder, a ZIP file or an SQLite
// Archive, import from them, and clean copies to share (R11).

import { randomBytes } from "node:crypto";
import {
  closeSync,
  constants as fsConstants,
  type Dirent,
  fstatSync,
  fsyncSync,
  lstatSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readdirSync,
  readSync,
  realpathSync,
  renameSync,
  rmdirSync,
  rmSync,
  type Stats,
  statSync,
  utimesSync,
  writeSync,
} from "node:fs";
import { dirname, join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { deflateSync } from "node:zlib";
import {
  applyWrite,
  blobChunks,
  type ContentSource,
  checkWrite,
  hasher,
  memorySource,
  noteOf,
  type Note,
  octetStream,
  type Sealing,
} from "./content.ts";
import { type Core, hex, type NodeRow, nodeSelect } from "./core.ts";
import { decodeUtf8, decodeUtf8Lossy, type Row, type SqlValue } from "./db.ts";
import {
  DamagedArchiveError,
  ensure,
  fail,
  invalidArgument,
  TooLargeForZipError,
  UnportableNameError,
} from "./errors.ts";
import { Id } from "./id.ts";
import { inflate } from "./inflate.ts";
import { connectCopy } from "./open.ts";
import { removeVersions } from "./trash.ts";
import { applyCreate, checkCreate, checkName } from "./tree.ts";
import { compareUtf8, isValidName, maxDepth } from "./validation.ts";
import { centralRecordSize, floorDiv, zipMaxEntries, zipMaxName, zipMaxSize, ZipReader, ZipWriter } from "./zip.ts";

/**
 * The formats of export and import: a folder of the file system, a ZIP file
 * (stored or deflated entries, UTF-8 names, no ZIP64) or an SQLite Archive
 * (`sqlar`, as `sqlite3 -A` reads and writes it).
 */
export type ArchiveFormat = "folder" | "zip" | "sqlar";

/** How import adds what an archive holds. */
export interface ImportOptions {
  /** The folder to import into; the root by default. */
  into?: Id;
  /**
   * Seal the names of the folders and files the import makes and the
   * content, comment and author of every version it writes; it needs the
   * container unlocked. It takes precedence over `sealing`.
   */
  sealed?: boolean;
  /**
   * A file entry whose name a file in its folder holds (one not in the
   * trash) gives that file a new version, exactly as write does, instead of
   * failing with NAME_TAKEN. The updated file keeps its name as it is stored.
   */
  updateExisting?: boolean;
  /** How every version is sealed, as for write; "likeCurrent" by default (a new file's version is plain). */
  sealing?: Sealing;
  /** The comment of every version (at most 64 KiB); none by default. */
  comment?: string;
  /** The author of every version (at most 1 KiB); none by default. */
  author?: string;
  /**
   * The media type of the version each file entry writes, from its path in
   * the archive ("/" between the parts), for new and updated files alike;
   * "application/octet-stream" without it. It runs for every file before the
   * import's transaction starts, so it may call the container but sees it as
   * it was before the import.
   */
  mediaTypeOf?: (path: string) => string;
}

/** The Unix modes `sqlite3 -A` writes for directories and files. */
const sqlarDirectory = 0o40755;
const sqlarFile = 0o100644;

function checkFormat(format: ArchiveFormat): void {
  if (format !== "folder" && format !== "zip" && format !== "sqlar")
    invalidArgument(`unknown archive format ${String(format)}`);
}

function existsError(path: string): Error {
  return Object.assign(new Error(`EEXIST: file already exists, export '${path}'`), {
    code: "EEXIST",
    errno: -17,
    syscall: "export",
    path,
  });
}

function exists(path: string): boolean {
  return lstatSync(path, { throwIfNoEntry: false }) !== undefined;
}

/**
 * How an exported file reaches the device: with a plain fsync. On macOS
 * Node's fsync also empties the drive's cache (F_FULLFSYNC), about 4 ms a
 * file, also with fullSync: an export is a copy, and a power failure costs
 * at most the copy, never the container's data. Node has no plain fsync
 * there, so on macOS the files are opened with O_SYNC, whose writes each end
 * in one.
 */
const syncedWrites = process.platform === "darwin";
const newFileFlags = syncedWrites
  ? fsConstants.O_WRONLY | fsConstants.O_CREAT | fsConstants.O_EXCL | fsConstants.O_SYNC
  : "wx";

function mustNotExist(path: string): void {
  if (exists(path)) throw existsError(path);
}

/**
 * Renames the folder from to to, which must not exist, without replacing
 * anything there, not even an empty folder made after the check. Node has
 * no rename that refuses to replace (Go and Rust use renameat2 with
 * RENAME_NOREPLACE and renamex_np with RENAME_EXCL), so to is claimed first
 * by making it, which fails with EEXIST if anything is there, and the rename
 * then replaces that empty folder. Only a folder put there after someone
 * removed the claim could still be replaced, and only if it is empty. If the
 * rename fails, the claim goes again unless something was put in it.
 */
export function renameNew(from: string, to: string): void {
  mkdirSync(to);
  try {
    renameSync(from, to);
  } catch (e) {
    try {
      rmdirSync(to);
    } catch {
      // something was put in it: it stays
    }
    throw e;
  }
}

/**
 * The seconds since 1970 to give fs.utimesSync so that a file's time is ms,
 * to the millisecond. Node passes seconds as a double, which libuv cuts to
 * whole nanoseconds; ms / 1000 can fall just short of the millisecond, so
 * the nearest double that does not is taken. Node takes a negative number
 * for the current time, but a numeric string as it is: times before 1970
 * are passed as strings.
 */
export function fileTime(ms: number): number | string {
  const target = BigInt(ms) * 1_000_000n;
  const nanoseconds = (s: number): bigint => {
    const whole = Math.trunc(s);
    return BigInt(whole) * 1_000_000_000n + BigInt(Math.trunc((s - whole) * 1e9));
  };
  let s = ms / 1000;
  for (let i = 0; i < 16; i++) {
    const ns = nanoseconds(s);
    if (ns < target) s = nextDouble(s, 1);
    else if (ns >= target + 1_000_000n) s = nextDouble(s, -1);
    else break;
  }
  return s < 0 ? String(s) : s;
}

/** The double next to x towards +Infinity (direction 1) or -Infinity (-1). */
function nextDouble(x: number, direction: 1 | -1): number {
  if (x === 0) return direction * Number.MIN_VALUE;
  const bits = new BigInt64Array(new Float64Array([x]).buffer);
  bits[0] = bits[0]! + (x > 0 === direction > 0 ? 1n : -1n);
  return new Float64Array(bits.buffer)[0]!;
}

/** Removes an SQLite file and its journals. */
function removeDatabaseFiles(path: string): void {
  for (const f of [path, `${path}-journal`, `${path}-wal`, `${path}-shm`]) rmSync(f, { force: true });
}

// ---------------------------------------------------------------------------
// Export

/** One entry of an export, a folder before what is inside it: a folder if pieces is null. */
export interface ExportItem {
  id: Id;
  /** "/" between the parts. */
  path: string;
  /** Unix milliseconds. */
  modified: number;
  size: number;
  /** The content chunk by chunk, checked against its hash at the end; null for a folder. */
  pieces: (() => Iterable<Uint8Array>) | null;
}

/** The nodes in a folder that are not in the trash, by name (byte order) and ID. */
function sortedChildren(c: Core, parent: Id): NodeRow[] {
  return c
    .nodes(nodeSelect + " WHERE parent_id = ? AND deleted_at IS NULL", parent.raw)
    .sort((a, b) => compareUtf8(a.name, b.name) || a.id.compare(b.id));
}

/**
 * What export writes of a folder, a folder before what is inside it. It
 * walks with a stack of its own, not by recursion. A node more than maxDepth
 * levels below the root, which only a damaged file can hold, is CORRUPT: that
 * bounds every path.
 */
function exportItems(c: Core, folder: Id): ExportItem[] {
  const top = c.depth(folder);
  const tooDeep = (id: Id): never => fail("CORRUPT", `node ${id} is more than ${maxDepth} levels deep`);
  if (top > maxDepth) tooDeep(folder);
  const first = sortedChildren(c, folder);
  if (first.length > 0 && top + 1 > maxDepth) tooDeep(first[0]!.id);
  // per folder on the way down: its path and the children still to go; the
  // children of the last folder are stack.length levels below folder
  const stack: { prefix: string; children: NodeRow[]; next: number }[] = [{ prefix: "", children: first, next: 0 }];
  const items: ExportItem[] = [];
  while (stack.length > 0) {
    const last = stack[stack.length - 1]!;
    if (last.next === last.children.length) {
      stack.pop();
      continue;
    }
    const n = last.children[last.next++]!;
    if (n.nameSealed && c.key === null) fail("LOCKED", "a name is sealed");
    // names are checked when they are read; this keeps an export inside its target even if one slipped through
    if (!isValidName(n.name)) fail("CORRUPT", `node ${n.id} has an invalid name`);
    const path = last.prefix + n.name;
    const item: ExportItem = { id: n.id, path, modified: n.updatedAt, size: 0, pieces: null };
    if (n.head !== null) {
      const v = c.version(n.head);
      item.modified = v.createdAt;
      item.size = v.size;
      item.pieces = () => blobChunks(c, v);
    } else if (n.kind === "file") {
      item.pieces = () => [];
    }
    items.push(item);
    if (n.kind !== "file") {
      const below = sortedChildren(c, n.id);
      // n is top + stack.length levels below the root
      if (below.length > 0 && top + stack.length + 1 > maxDepth) tooDeep(below[0]!.id);
      stack.push({ prefix: `${path}/`, children: below, next: 0 });
    }
  }
  return items;
}

/** Names Windows reserves, also with an extension: "CON", "nul.txt", "Com1", "lpt¹.x". */
const reservedName = /^(con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³])(\..*)?$/is;
const unportable = /[\\:*?"<>|]/;

/**
 * Whether a name can be a file name everywhere, as an export to a folder
 * requires: none of `\ : * ? " < > |`, no dot or space at the end, not a name
 * Windows reserves such as CON or nul.txt. The rule is the same on every
 * platform. Two names in one folder must also differ in portableNameKey.
 */
export function portableName(name: string): boolean {
  return !unportable.test(name) && !name.endsWith(".") && !name.endsWith(" ") && !reservedName.test(name);
}

/**
 * The name with every character replaced by its simple lowercase mapping
 * (UnicodeData.txt, field 13): one character for one, without the rule for a
 * final sigma, so U+0130 (İ) becomes i. Two names in one folder with the same
 * key clash in an export to a folder.
 */
export function portableNameKey(name: string): string {
  let out = "";
  for (const ch of name) {
    if (ch === "İ") {
      out += "i";
      continue;
    }
    const lower = ch.toLowerCase();
    // a mapping to several code points is not a simple one
    out += [...lower].length === 1 ? lower : ch;
  }
  return out;
}

/** Writes items to a new folder at path: under a temporary name next to it first, then renamed. */
function exportFolder(path: string, items: ExportItem[]): void {
  const seen = new Set<string>();
  for (const item of items) {
    const name = item.path.slice(item.path.lastIndexOf("/") + 1);
    if (!portableName(name))
      throw new UnportableNameError(`the name of node ${item.id} is not a portable file name`, path);
    // the parent's path is checked already, so a clash is between siblings
    const key = portableNameKey(item.path);
    if (seen.has(key))
      throw new UnportableNameError(`the name of node ${item.id} differs from another only in case`, path);
    seen.add(key);
  }
  // a temporary folder is private (0700); the export inside it gets the usual permissions and is renamed into place
  const temporary = mkdtempSync(join(dirname(path), ".amqhora-export-"));
  try {
    const out = join(temporary, "out");
    mkdirSync(out);
    for (const item of items) {
      const parts = item.path.split("/");
      if (parts.some((p) => !isValidName(p))) fail("CORRUPT", `node ${item.id} has an invalid name`);
      const target = join(out, ...parts);
      // a file system that folds case or normalises names otherwise
      if (exists(target)) {
        throw new UnportableNameError(`the name of node ${item.id} clashes with another in the file system`, path);
      }
      if (item.pieces === null) {
        mkdirSync(target);
        continue;
      }
      const fd = openSync(target, newFileFlags);
      try {
        for (const piece of item.pieces()) {
          for (let done = 0; done < piece.length;) done += writeSync(fd, piece, done, piece.length - done);
        }
        if (!syncedWrites) fsyncSync(fd);
      } finally {
        closeSync(fd);
      }
      // the time to the millisecond; the access time stays
      utimesSync(target, statSync(target).atimeMs / 1000, fileTime(item.modified));
    }
    // never onto something put there meanwhile
    mustNotExist(path);
    renameNew(out, path);
  } finally {
    rmSync(temporary, { recursive: true, force: true });
  }
}

export function exportZip(path: string, items: ExportItem[]): void {
  // what needs ZIP64 fails before anything is written or read
  const tooLarge = (what: string): never => {
    throw new TooLargeForZipError(`the export is too large for a ZIP file without ZIP64: ${what}`);
  };
  if (items.length >= zipMaxEntries) tooLarge(`${items.length} entries`);
  let directory = 0;
  for (const item of items) {
    if (item.size >= zipMaxSize) tooLarge(`node ${item.id} has ${item.size} bytes`);
    // a folder's name ends with "/"
    const name = Buffer.byteLength(item.path, "utf8") + (item.pieces === null ? 1 : 0);
    if (name > zipMaxName) tooLarge(`the path of node ${item.id} has ${name} bytes`);
    directory += centralRecordSize(name);
  }
  if (directory >= zipMaxSize) tooLarge("the directory is too large");
  const zip = new ZipWriter(path); // fails if the file exists
  try {
    for (const item of items) zip.add(item.path, item.modified, item.size, item.pieces);
    zip.close();
  } catch (e) {
    zip.abort();
    rmSync(path, { force: true });
    throw e;
  }
}

function exportSqlar(path: string, items: ExportItem[]): void {
  closeSync(openSync(path, "wx"));
  let done = false;
  try {
    const archive = new DatabaseSync(path);
    try {
      archive.exec("CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)");
      archive.exec("BEGIN");
      const insert = archive.prepare("INSERT INTO sqlar (name, mode, mtime, sz, data) VALUES (?, ?, ?, ?, ?)");
      for (const item of items) {
        const content = item.pieces === null ? null : new Uint8Array(Buffer.concat([...item.pieces()]));
        const deflated = content === null || content.length === 0 ? null : deflateSync(content);
        insert.run(
          item.path,
          content === null ? sqlarDirectory : sqlarFile,
          BigInt(floorDiv(item.modified, 1000)), // also before 1970
          content?.length ?? 0,
          // stored as is when compressing does not make it smaller
          deflated !== null && deflated.length < content!.length ? deflated : content,
        );
      }
      archive.exec("COMMIT");
      done = true;
    } finally {
      archive.close();
    }
  } finally {
    if (!done) removeDatabaseFiles(path);
  }
}

/** Container.exportTo. */
export function exportTo(c: Core, path: string, format: ArchiveFormat, from: Id): number {
  checkFormat(format);
  let written = false;
  try {
    return c.view(() => {
      const folder = c.existing(from); // NOT_FOUND
      ensure(folder.kind !== "file", "NOT_A_FOLDER", `node ${folder.id} is a file`);
      ensure(!c.inTrash(folder.id), "IN_TRASH", `node ${folder.id} is in the trash`);
      const items = exportItems(c, folder.id);
      mustNotExist(path);
      if (format === "folder") exportFolder(path, items);
      else if (format === "zip") exportZip(path, items);
      else exportSqlar(path, items);
      written = true;
      return items.filter((i) => i.pieces !== null).length;
    });
  } catch (e) {
    // the read transaction failed to end: path is what this call made, as it did not exist before
    if (written) rmSync(path, { recursive: true, force: true });
    throw e;
  }
}

// ---------------------------------------------------------------------------
// Import

/** A file or folder to import: a folder has no pieces; a file has size bytes that pieces gives, each time it is called. */
interface ImportItem {
  path: string;
  size: number;
  pieces: (() => Iterable<Uint8Array>) | null;
}

/** What an archive holds; check finds the damage it declares, before anything is written and after the target is checked. */
interface ImportSource {
  items: ImportItem[];
  check(): void;
  close(): void;
}

/** Marks a name that is not UTF-8: a lone surrogate makes it not valid, so creating it fails with INVALID_NAME. */
const notUtf8 = "\uD800";

/** A name's bytes decoded as UTF-8; bytes that are not UTF-8 become a name that is not valid. */
function decodeName(raw: Uint8Array): string {
  return decodeUtf8(raw) ?? notUtf8 + decodeUtf8Lossy(raw);
}

/** A "/"-separated path of bytes, each name decoded by decodeName. */
function decodePath(raw: Uint8Array): string {
  const names: string[] = [];
  let start = 0;
  for (let i = 0; i <= raw.length; i++) {
    if (i === raw.length || raw[i] === 0x2f) {
      names.push(decodeName(raw.subarray(start, i)));
      start = i + 1;
    }
  }
  return names.join("/");
}

function zipSource(path: string): ImportSource {
  const zip = new ZipReader(path);
  return {
    items: zip.entries.map((e) => ({
      path: e.name,
      size: e.size,
      pieces: e.isFolder ? null : () => zip.read(e),
    })),
    check: () => zip.check(),
    close: () => zip.close(),
  };
}

/** A folder that a folder import listed: the root (parent null) or a folder in it, as lstat saw it. */
interface ListedFolder {
  readonly parent: ListedFolder | null;
  readonly path: Buffer;
  /** The last part of path. */
  readonly name: Buffer;
  readonly st: Stats;
}

/** A file or folder put in place of one listed: content that changed. */
function entryChanged(): DamagedArchiveError {
  return new DamagedArchiveError("content changed or is not as long as declared");
}

/** Whether st is the file or folder listed as listed (device and inode). */
function sameListed(st: Stats, listed: Stats): boolean {
  return st.ino === listed.ino && st.dev === listed.dev;
}

/**
 * Opens path with flags, path shown as shown in an error. A link where a
 * folder or file was listed (ELOOP) or a file where a folder was (ENOTDIR)
 * is content that changed.
 */
function openListedPart(path: Buffer, flags: number, shown: Buffer): number {
  try {
    return openSync(path, flags);
  } catch (e) {
    const code = (e as NodeJS.ErrnoException).code;
    if (code === "ELOOP" || code === "ENOTDIR") throw entryChanged();
    if (path !== shown && e instanceof Error) {
      (e as NodeJS.ErrnoException).path = shown.toString();
      e.message = e.message.replace(path.toString(), shown.toString());
    }
    throw e;
  }
}

/**
 * Whether a folder can be opened relative to an open folder, as openat does:
 * on Linux through /proc/self/fd, whose entries lead to the folder opened
 * itself, wherever it is now, and not to its path.
 */
let relativeOpen: boolean | undefined;
function canOpenRelative(): boolean {
  relativeOpen ??=
    process.platform === "linux" && lstatSync("/proc/self/fd", { throwIfNoEntry: false })?.isDirectory() === true;
  return relativeOpen;
}

/** For tests: open through /proc/self/fd (true), check with lstat (false), or as the platform allows (undefined). */
export function relativeOpenForTesting(on: boolean | undefined): void {
  relativeOpen = on;
}

/** The folders from the root of the import down to folder. */
function chainOf(folder: ListedFolder): ListedFolder[] {
  const chain: ListedFolder[] = [];
  for (let f: ListedFolder | null = folder; f !== null; f = f.parent) chain.push(f);
  return chain.reverse();
}

const folderFlags = fsConstants.O_RDONLY | fsConstants.O_DIRECTORY | fsConstants.O_NOFOLLOW;
// a FIFO swapped in does not block the open; fstat then refuses it
const fileFlags = fsConstants.O_RDONLY | fsConstants.O_NOFOLLOW | fsConstants.O_NONBLOCK;

/**
 * Opens the file at path that a folder import listed as listed in folder,
 * as Go and Rust do with openat: from the root of the import, part by
 * part, each folder without following a link and checked to be the folder
 * listed (device and inode), then the file the same way, which must be a
 * regular file. A link or another folder or file put anywhere on the way
 * since the listing is content that changed.
 *
 * Node has no openat. On Linux /proc/self/fd stands in for it, with the
 * same result. Elsewhere every folder on the way is checked with lstat
 * before the file is opened and again after: a folder swapped for a link
 * and back between the two checks goes unnoticed there, but the file read
 * is still the file listed, as its device and inode must match.
 */
function openListed(folder: ListedFolder, path: Buffer, name: Buffer, listed: Stats): number {
  const chain = chainOf(folder);
  let fd: number;
  if (canOpenRelative()) {
    let dir = -1;
    try {
      for (const f of chain) {
        const at = dir < 0 ? f.path : Buffer.concat([Buffer.from(`/proc/self/fd/${dir}/`), f.name]);
        const next = openListedPart(at, folderFlags, f.path);
        if (dir >= 0) closeSync(dir);
        dir = next;
        const st = fstatSync(dir);
        if (!st.isDirectory() || !sameListed(st, f.st)) throw entryChanged();
      }
      fd = openListedPart(Buffer.concat([Buffer.from(`/proc/self/fd/${dir}/`), name]), fileFlags, path);
    } finally {
      if (dir >= 0) closeSync(dir);
    }
  } else {
    const checkChain = (): void => {
      for (const f of chain) {
        const st = lstatSync(f.path, { throwIfNoEntry: false });
        if (st === undefined || !st.isDirectory() || !sameListed(st, f.st)) throw entryChanged();
      }
    };
    checkChain();
    fd = openListedPart(path, fileFlags, path);
    try {
      checkChain();
    } catch (e) {
      closeSync(fd);
      throw e;
    }
  }
  try {
    const st = fstatSync(fd);
    if (!st.isFile() || !sameListed(st, listed)) throw entryChanged();
    return fd;
  } catch (e) {
    closeSync(fd);
    throw e;
  }
}

/** Reads a file of a folder import, only if it is still the file listed, reached through the folders listed. */
function* readListedFile(folder: ListedFolder, path: Buffer, name: Buffer, listed: Stats): Generator<Uint8Array> {
  const fd = openListed(folder, path, name, listed);
  try {
    for (;;) {
      const buf = Buffer.alloc(1 << 20);
      const n = readSync(fd, buf, 0, buf.length, null);
      if (n === 0) return;
      yield new Uint8Array(buf.buffer, buf.byteOffset, n);
    }
  } finally {
    closeSync(fd);
  }
}

/** The entries of a folder by the bytes of their names. */
function sortedEntries(path: Buffer): Dirent<Buffer>[] {
  return readdirSync(path, { withFileTypes: true, encoding: "buffer" }).sort((a, b) => Buffer.compare(a.name, b.name));
}

/**
 * The entries of a folder of the file system that are regular files or
 * folders, without following links (links, FIFOs, sockets and devices are
 * left out), each folder before what is inside it and a folder's entries by
 * the bytes of their names; files are read when they are imported.
 */
function folderSource(root: string): ImportSource {
  // a path that is missing or not a folder fails as listing it does
  if (!statSync(root).isDirectory()) readdirSync(root);
  const base = Buffer.from(realpathSync(root));
  const items: ImportItem[] = [];
  const top: ListedFolder = { parent: null, path: base, name: base, st: lstatSync(base) };
  const stack: { prefix: string; folder: ListedFolder; entries: Dirent<Buffer>[]; next: number }[] = [
    { prefix: "", folder: top, entries: sortedEntries(base), next: 0 },
  ];
  const slash = Buffer.from("/");
  while (stack.length > 0) {
    const last = stack[stack.length - 1]!;
    if (last.next === last.entries.length) {
      stack.pop();
      continue;
    }
    const e = last.entries[last.next++]!;
    const full = Buffer.concat([last.folder.path, slash, e.name]);
    const name = decodeName(e.name);
    const path = last.prefix + name;
    const st = lstatSync(full);
    if (st.isDirectory()) {
      items.push({ path, size: 0, pieces: null });
      // what is inside a folder whose name is not valid is not listed: the import fails at the folder
      if (isValidName(name)) {
        const folder: ListedFolder = { parent: last.folder, path: full, name: e.name, st };
        stack.push({ prefix: `${path}/`, folder, entries: sortedEntries(full), next: 0 });
      }
    } else if (st.isFile()) {
      const folder = last.folder;
      items.push({ path, size: st.size, pieces: () => readListedFile(folder, full, e.name, st) });
    }
    // links and special files are left out
  }
  return { items, check: () => {}, close: () => {} };
}

/**
 * The error of opening path and reading its first byte, as an import of a
 * ZIP file gets it: an archive that cannot be read (no permission, a
 * directory) fails with this I/O error, whatever its format.
 */
function readable(path: string): void {
  const fd = openSync(path, "r");
  try {
    readSync(fd, Buffer.alloc(1), 0, 1, 0);
  } finally {
    closeSync(fd);
  }
}

/** A name of the rowid of sqlar that no column of it takes, or null for a table without rowid or with all three taken. */
function sqlarRowid(archive: DatabaseSync): string | null {
  const wr = archive
    .prepare("SELECT wr FROM pragma_table_list WHERE schema = 'main' AND name = 'sqlar' COLLATE NOCASE")
    .get() as { wr?: SqlValue } | undefined;
  if (wr?.wr === 1) return null;
  const taken = new Set<string>();
  for (const row of archive.prepare("SELECT name FROM pragma_table_xinfo('sqlar')").all() as { name: SqlValue }[]) {
    if (typeof row.name === "string") taken.add(row.name.toLowerCase());
  }
  return ["rowid", "_rowid_", "oid"].find((alias) => !taken.has(alias)) ?? null;
}

/**
 * The entries of an SQLite Archive, opened read-only and without trusting its
 * schema; the content of one row at a time. A file that cannot be read is the
 * error a ZIP file gives; one that can be read but is not an SQLite Archive is
 * a DamagedArchiveError.
 */
function sqlarSource(path: string): ImportSource {
  readable(path);
  let archive: DatabaseSync;
  try {
    archive = new DatabaseSync(path, { readOnly: true, defensive: true });
  } catch (e) {
    throw new DamagedArchiveError(`not an SQLite Archive: ${(e as Error).message}`);
  }
  const guarded = <T>(body: () => T): T => {
    try {
      return body();
    } catch (e) {
      if (e instanceof DamagedArchiveError) throw e;
      throw new DamagedArchiveError(`not an SQLite Archive: ${(e as Error).message}`);
    }
  };
  try {
    const items = guarded(() => {
      archive.exec("PRAGMA trusted_schema = OFF");
      const type = archive.prepare("SELECT type FROM sqlite_schema WHERE name = 'sqlar' COLLATE NOCASE").get() as
        { type?: SqlValue } | undefined;
      if (type?.type !== "table") throw new DamagedArchiveError("not an SQLite Archive: no table sqlar");
      const rowid = sqlarRowid(archive);
      // in the order of the names' bytes, whatever collation the archive declares: the IDs are drawn in this order
      const listing = archive.prepare(
        "SELECT CASE typeof(name) WHEN 'text' THEN CAST(name AS BLOB) ELSE name END AS name, " +
          "typeof(name) = 'text' AS name_is_text, mode, mtime, sz, typeof(data) AS data_type, " +
          `${rowid ?? "NULL"} AS row_key FROM sqlar ORDER BY name COLLATE BINARY`,
      );
      listing.setReadBigInts(true);
      const out: ImportItem[] = [];
      for (const row of listing.all() as Row[]) {
        const item = sqlarItem(archive, row, rowid, guarded);
        if (item !== null) out.push(item);
      }
      return out;
    });
    return { items, check: () => {}, close: () => archive.close() };
  } catch (e) {
    archive.close();
    throw e;
  }
}

/** One row of sqlar as an item, null for a link or another kind; damage for a value of the wrong type. */
function sqlarItem(
  archive: DatabaseSync,
  row: Row,
  rowid: string | null,
  guarded: <T>(body: () => T) => T,
): ImportItem | null {
  const { name: raw, mode, mtime, sz: size, data_type: dataType, row_key: key } = row;
  if (
    row.name_is_text !== 1n ||
    !(raw instanceof Uint8Array) ||
    typeof mode !== "bigint" ||
    typeof mtime !== "bigint" ||
    typeof size !== "bigint" ||
    size < 0n
  ) {
    throw new DamagedArchiveError("an SQLite Archive row has a value of the wrong type");
  }
  // a name that is not UTF-8 fails at its entry
  const name = decodePath(raw);
  if (dataType !== "blob" && dataType !== "null")
    throw new DamagedArchiveError(`the archive entry "${name}" is not a BLOB`);
  // ±8.64e15 ms, as every implementation reads it
  if (mtime > 8640000000000n || mtime < -8640000000000n) {
    throw new DamagedArchiveError(`the archive entry "${name}" has an invalid time`);
  }
  const kind = Number(mode & 0xf000n);
  if (kind === 0x4000) return { path: name, size: 0, pieces: null };
  if (kind !== 0x8000) return null;
  const declared = Number(size);
  return {
    path: name,
    size: declared,
    *pieces(): Generator<Uint8Array> {
      const data = guarded(() => sqlarData(archive, name, rowid, key));
      if (data !== null && !(data instanceof Uint8Array))
        throw new DamagedArchiveError(`the archive entry "${name}" is not a BLOB`);
      const stored = data ?? new Uint8Array();
      // zlib-compressed unless it is as long as the file
      if (stored.length === declared) {
        yield stored;
        return;
      }
      try {
        yield* inflate([stored], false, declared);
      } catch (e) {
        if (e instanceof DamagedArchiveError) throw new DamagedArchiveError(`the archive entry "${name}" is damaged`);
        throw e;
      }
    },
  };
}

/**
 * The stored data of one row of sqlar: by the rowid the listing read, so that
 * a crafted name column that compares without case cannot give one entry
 * another's data; or, in a table without rowid, by the exact bytes of its
 * name, where two rows with that name are a damaged archive.
 */
function sqlarData(archive: DatabaseSync, name: string, rowid: string | null, key: SqlValue | undefined): SqlValue {
  if (rowid !== null && typeof key === "bigint") {
    const found = archive.prepare(`SELECT data FROM sqlar WHERE ${rowid} = ?`).all(key) as { data: SqlValue }[];
    if (found.length === 0) throw new DamagedArchiveError(`the archive entry "${name}" is not a BLOB`);
    return found[0]!.data;
  }
  // the exact bytes, whatever collation the column has
  const found = archive.prepare("SELECT data FROM sqlar WHERE name = ? COLLATE BINARY").all(name) as {
    data: SqlValue;
  }[];
  if (found.length === 0) throw new DamagedArchiveError(`the archive entry "${name}" is not a BLOB`);
  if (found.length > 1) throw new DamagedArchiveError(`two archive entries are named "${name}"`);
  return found[0]!.data;
}

/** The pieces of an item, failing once they are longer, or at the end shorter, than declared. */
function* checkedPieces(item: ImportItem): Generator<Uint8Array> {
  let total = 0;
  for (const piece of item.pieces!()) {
    total += piece.length;
    if (total > item.size) throw new DamagedArchiveError("content changed or is not as long as declared");
    if (piece.length > 0) yield piece;
  }
  if (total !== item.size) throw new DamagedArchiveError("content changed or is not as long as declared");
}

/**
 * The content of a large item for write: read once for its hash, as the last
 * check of write, and again to store it chunk by chunk, checked against that
 * hash.
 */
function streamSource(c: Core, item: ImportItem): ContentSource {
  let first: { sealed: boolean; hash: Uint8Array } | null = null;
  const hashOf = (sealed: boolean, each: (chunk: Uint8Array) => void): Uint8Array => {
    const h = hasher(c, sealed);
    const chunkSize = c.info.chunkSize;
    let pending: Uint8Array[] = [];
    let pendingSize = 0;
    for (const piece of checkedPieces(item)) {
      h.update(piece);
      pending.push(piece);
      pendingSize += piece.length;
      while (pendingSize >= chunkSize) {
        const joined = Buffer.concat(pending);
        each(joined.subarray(0, chunkSize));
        pending = joined.length > chunkSize ? [joined.subarray(chunkSize)] : [];
        pendingSize = joined.length - chunkSize;
      }
    }
    if (pendingSize > 0) each(Buffer.concat(pending));
    return new Uint8Array(h.digest());
  };
  return {
    size: item.size,
    hash(sealed: boolean): Uint8Array {
      const hash = hashOf(sealed, () => {});
      first = { sealed, hash };
      return hash;
    },
    chunks(emit): void {
      // the second pass must read what the first one hashed; if not, the transaction rolls back what it stored
      const hash = hashOf(first!.sealed, emit);
      if (Buffer.compare(hash, first!.hash) !== 0)
        throw new DamagedArchiveError("content changed or is not as long as declared");
    },
  };
}

/** Container.importFrom. */
export function importFrom(c: Core, path: string, format: ArchiveFormat, o: ImportOptions): number {
  checkFormat(format);
  c.enter();
  // a connection that refuses writes fails first, before the archive is read and before the target is checked
  if (c.readOnly) c.transaction(true, () => {});
  const into = o.into ?? Id.root;
  const sealed = o.sealed === true;
  const note: Note = noteOf({
    sealing: sealed ? "sealed" : (o.sealing ?? "likeCurrent"),
    ...(o.comment === undefined ? {} : { comment: o.comment }),
    ...(o.author === undefined ? {} : { author: o.author }),
  });
  const source = format === "folder" ? folderSource(path) : format === "zip" ? zipSource(path) : sqlarSource(path);
  try {
    // before the transaction: the callback may call the container
    const mediaTypes = source.items.map((item) =>
      item.pieces === null ? octetStream : o.mediaTypeOf === undefined ? octetStream : o.mediaTypeOf(item.path),
    );
    c.enter();
    return c.transaction(true, () => {
      const top = c.existing(into); // NOT_FOUND
      ensure(top.kind !== "file", "NOT_A_FOLDER", `node ${top.id} is a file`);
      // damage the archive declares, before anything is written
      source.check();
      // each folder by its parent and name; walked down from the top, not recursively
      const folders = new Map<string, Id>();
      const folderAt = (parts: string[]): Id => {
        let parent = top.id;
        parts.forEach((name, k) => {
          // a leading "/" names the target itself: "/a" is "a", "/" is the target
          if (k === 0 && name === "") return;
          const key = `${parent.hex}/${name}`;
          let id = folders.get(key);
          if (id === undefined) {
            // a name that is not valid names no folder: creating it fails with INVALID_NAME
            const existing = !isValidName(name)
              ? []
              : c.selectIds(
                  "SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND type = 'folder' " +
                    "AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?)",
                  parent.raw,
                  name,
                  c.nameMac(name),
                );
            id = existing[0] ?? createNode(c, "folder", parent, name, sealed);
            folders.set(key, id);
          }
          parent = id;
        });
        return parent;
      };
      let files = 0;
      source.items.forEach((item, i) => {
        const parts = item.path.split("/");
        if (item.pieces === null) {
          folderAt(parts);
          return;
        }
        const parent = folderAt(parts.slice(0, -1));
        const name = parts[parts.length - 1]!;
        let file: Id | null = null;
        if (o.updateExisting === true) file = importedFile(c, parent, name, sealed);
        file ??= createNode(c, "file", parent, name, sealed);
        writeItem(c, file, item, mediaTypes[i]!, note);
        files++;
      });
      return files;
    });
  } finally {
    source.close();
  }
}

/** create_folder or create_file inside the import's transaction. */
function createNode(c: Core, kind: "folder" | "file", parent: Id, name: string, sealed: boolean): Id {
  const id = c.ids.nextId();
  applyCreate(c, checkCreate(c, id, kind, parent, name, sealed, c.now()));
  return id;
}

/**
 * The file a file entry updates with updateExisting: one not soft-deleted,
 * or null. It first runs the checks of create_file before its name check,
 * without those of the new ID, as an update draws none: comparing a plain
 * name with a sealed one needs the key.
 */
function importedFile(c: Core, parent: Id, name: string, sealed: boolean): Id | null {
  checkName(name); // INVALID_NAME
  const folder = c.existing(parent); // NOT_FOUND
  ensure(folder.kind !== "file", "NOT_A_FOLDER", `node ${parent} is a file`);
  ensure(!c.inTrash(parent), "IN_TRASH", "the parent is in the trash");
  // no node is the root's sibling: nothing in parent is excepted
  c.keyForName(sealed, parent, sealed, Id.root); // NOT_ENCRYPTED, LOCKED
  const found = c.selectIds(
    "SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND type = 'file' " +
      "AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?)",
    parent.raw,
    name,
    c.nameMac(name),
  );
  return found[0] ?? null;
}

/**
 * write of a new or updated file with an item's content: content of at most
 * a chunk is read first, so its damage comes before the checks of write;
 * longer content is hashed as their last.
 */
function writeItem(c: Core, file: Id, item: ImportItem, mediaType: string, note: Note): void {
  const src =
    item.size <= c.info.chunkSize
      ? memorySource(c, new Uint8Array(Buffer.concat([...checkedPieces(item)])))
      : streamSource(c, item);
  const vid = c.ids.nextId();
  applyWrite(c, checkWrite(c, vid, file, null, mediaType, note, src, c.now()));
}

// ---------------------------------------------------------------------------
// Clean copies

/**
 * Maintenance.cleanCopy: a copy of the container at path without what should
 * not travel with a shared file (R11). Built under a temporary name next to
 * path, which holds an empty file meanwhile, and renamed at the end; on
 * failure nothing is left behind.
 */
export function cleanCopy(c: Core, path: string, history: boolean): void {
  c.enter();
  if (c.db.inTransaction) invalidArgument("make a clean copy outside a transaction");
  closeSync(openSync(path, "wx")); // the name is ours from now on
  const temporary = `${path}.${randomBytes(8).toString("hex")}.tmp`;
  let copy: Core | null = null;
  try {
    c.db.run("VACUUM INTO ?", temporary);
    copy = connectCopy(c, temporary);
    const k = copy;
    k.transaction(true, () => clean(k, history));
    k.db.exec("VACUUM");
    copy = null;
    k.db.close();
    renameSync(temporary, path);
  } catch (e) {
    copy?.db.close();
    removeDatabaseFiles(temporary);
    rmSync(path, { force: true });
    throw e;
  }
}

/** Removes from a copy what a clean copy leaves out and gives it a new container ID. */
function clean(c: Core, history: boolean): void {
  const db = c.db;
  // the trash goes as a whole, also what was protected inside it
  const protectedIds = c.selectIds("SELECT id FROM nodes WHERE is_deletable = 0");
  db.run("UPDATE nodes SET is_deletable = 1 WHERE is_deletable = 0");
  db.run("DELETE FROM nodes WHERE deleted_at IS NOT NULL");
  for (const id of protectedIds) db.run("UPDATE nodes SET is_deletable = 0 WHERE id = ?", id.raw);
  for (const file of c.selectIds("SELECT id FROM nodes WHERE type = 'file' ORDER BY id")) {
    const gone = db
      .all(
        "SELECT v.id FROM versions v JOIN nodes n ON n.id = v.node_id " +
          "WHERE v.node_id = ? AND (v.deleted_at IS NOT NULL OR (? AND v.id IS NOT n.head_version_id))",
        file.raw,
        !history,
      )
      .map((r) => hex(r.id as Uint8Array));
    removeVersions(c, file, gone);
  }
  db.run("DELETE FROM signatures WHERE scope = 'container'");
  db.run("DELETE FROM tombstones");
  db.run("DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)");
  // derived data may hold text of what a clean copy leaves out (R11); virtual tables first, with their shadow tables
  for (;;) {
    const row = db.get(
      "SELECT name FROM sqlite_schema WHERE type = 'table' AND name LIKE 'cache\\_%' ESCAPE '\\' " +
        "ORDER BY sql NOT LIKE 'CREATE VIRTUAL%', name LIMIT 1",
    );
    if (row === undefined) break;
    db.exec(`DROP TABLE "${String(row.name).replaceAll('"', '""')}"`);
  }
  db.run("UPDATE meta SET value = ? WHERE key = 'container_id'", c.ids.nextId().toString());
}
