// The public face of a container: one class with the tree and content
// operations, and groups (trash, properties, maintenance) as thin views.
// The work is in tree.ts, content.ts, trash.ts and the other files of their
// subject.

import * as content from "./content.ts";
import type { Content, ContentReader, ReadOptions, VersionOptions, WriteOptions } from "./content.ts";
import type { ContainerInfo, Core, Node, Version } from "./core.ts";
import { storedText } from "./core.ts";
import { checkProperty } from "./rows.ts";
import { ensure, invalidArgument } from "./errors.ts";
import { Id } from "./id.ts";
import {
  closeCore,
  type CreateOptions,
  createCore,
  defaultArgon2MemoryKiB,
  defaultArgon2Passes,
  type AppConnectionOptions,
  openAppConnection,
  type OpenOptions,
  openCore,
} from "./open.ts";
import type { DatabaseSync } from "node:sqlite";
import { secureRandom, systemClock, Uuidv7Source } from "./sources.ts";
import * as maintenance from "./maintenance.ts";
import type { Problem } from "./maintenance.ts";
import * as trash from "./trash.ts";
import * as exchange from "./exchange.ts";
import type { ArchiveFormat, ImportOptions } from "./exchange.ts";
import { copy as copyNode } from "./copy.ts";
import * as metadata from "./metadata.ts";
import type { Extension } from "./metadata.ts";
import * as searching from "./search.ts";
import type { SearchHit } from "./search.ts";
import * as encryption from "./encryption.ts";
import type { KeyInfo } from "./encryption.ts";
import * as sealedValues from "./values.ts";
import type { KeyPart } from "./values.ts";
import * as previews from "./previews.ts";
import type { Preview } from "./previews.ts";
import * as signatures from "./signatures.ts";
import type { Signature, SignatureStatus, Signer } from "./signatures.ts";
import * as tree from "./tree.ts";
import { type Conflict, merge as mergeCopies } from "./merge.ts";
import { maxPropertyKeyBytes, maxPropertyValueBytes, utf8Length } from "./validation.ts";

/** How a new file is made: its name sealed or not, and its first version, if any. */
export interface FileOptions extends WriteOptions {
  /** Seal the new node's name: it needs the container unlocked (NOT_ENCRYPTED without any key, LOCKED). */
  sealedName?: boolean;
  /**
   * The file's first version, made with the file in one transaction: if a
   * check of either fails, or the source of the pieces does, there is no new
   * file. Without it the file has no content, and the version options are
   * refused.
   */
  content?: Content;
}

/** How a new folder is made. */
export interface FolderOptions {
  /** Seal the new node's name: it needs the container unlocked. */
  sealedName?: boolean;
}

const containers = new WeakMap<Container, Core>();

/** @internal The core of a container, for the library's own modules. */
export function coreOf(c: Container): Core {
  return containers.get(c)!;
}

/** @internal */
export function wrap(core: Core): Container {
  return new (Container as unknown as new (core: Core) => Container)(core);
}

/** @internal The default sources of a container. */
export function defaultSources(): {
  clock: typeof systemClock;
  ids: Uuidv7Source;
  random: typeof secureRandom;
  argon2MemoryKiB: number;
  argon2Passes: number;
} {
  return {
    clock: systemClock,
    ids: new Uuidv7Source(systemClock),
    random: secureRandom,
    argon2MemoryKiB: defaultArgon2MemoryKiB,
    argon2Passes: defaultArgon2Passes,
  };
}

/**
 * An open Amqhora container: one SQLite database with a tree of folders and
 * versioned files. Every operation is synchronous and runs in a transaction
 * of its own; a failed one changes nothing and throws an AmqhoraError with
 * the format's code. Close it when done.
 */
export class Container {
  readonly #core: Core;

  private constructor(core: Core) {
    this.#core = core;
    containers.set(this, core);
  }

  /**
   * Creates a container at path, which must not exist (or `memory`); if
   * creating fails, nothing is left behind.
   */
  static create(path: string, options: CreateOptions = {}): Container {
    return new Container(createCore(path, options, defaultSources()));
  }

  /**
   * Opens the container at path: NOT_A_CONTAINER if the file is not one (also
   * a directory, or a schema with unknown triggers or views), CORRUPT if it
   * is damaged, UNSUPPORTED_VERSION if it needs a newer library.
   */
  static open(path: string, options: OpenOptions = {}): Container {
    return new Container(openCore(path, options, defaultSources()));
  }

  /** What the format records about this container. */
  get info(): ContainerInfo {
    return this.#core.info;
  }

  /**
   * Opens a new SQLite connection on this container's file for the app's
   * own tables (rule R12, `x_<vendor>_<name>`), with foreign keys on (R3),
   * trusted_schema off (R4) and a busy timeout of 5 s, read-only if the
   * container is. The library runs no SQL on those tables. A file operation
   * and the app's SQL are two transactions and cannot commit together; rows
   * that must commit with a new version go through the `transaction` option
   * of write. A container in memory has no file (InvalidArgumentError).
   * Close the connection when done.
   */
  openAppConnection(options: AppConnectionOptions = {}): DatabaseSync {
    this.#core.enter();
    return openAppConnection(this.#core, options);
  }

  /** Closes the container; closing it again does nothing. */
  close(): void {
    if (this.#core.inCallback) {
      this.#core.calledFromCallback = true;
      invalidArgument("the callback of a write must not close its container");
    }
    if (this.#core.reading > 0) invalidArgument("a read transaction must not close its container");
    closeCore(this.#core);
  }

  /** `using c = Container.open(…)` closes it at the end of the block. */
  [Symbol.dispose](): void {
    this.close();
  }

  get isClosed(): boolean {
    return this.#core.closed;
  }

  /** Whether the container was opened with `readOnly`: every write fails with SQLite's read-only error. */
  get isReadOnly(): boolean {
    return this.#core.readOnly;
  }

  /**
   * Runs body in one read transaction and returns its result: every read in
   * it sees the container as it was when it started, a consistent view
   * across several calls, and one transaction instead of one per call. A
   * write inside it is refused (InvalidArgumentError) and so is an async
   * body, whose awaited part would run after the transaction ended.
   */
  readTransaction<T>(body: () => T): T {
    const c = this.#core;
    c.enter();
    if (c.reading > 0) return body();
    return c.transaction(false, () => {
      c.reading++;
      try {
        const result = body();
        if (typeof (result as { then?: unknown } | null)?.then === "function") {
          invalidArgument("the body of a read transaction must not be async");
        }
        return result;
      } finally {
        c.reading--;
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Reading the tree

  /** The root folder. */
  get root(): Node {
    return this.node(Id.root);
  }

  /** The node with this ID, also in the trash; NOT_FOUND otherwise. */
  node(id: Id): Node {
    const c = this.#core;
    return strip(c.view(() => c.existing(id)));
  }

  /** The nodes directly inside parent, sorted by name (byte order); soft-deleted ones only with includeDeleted. */
  children(parent: Id, options: { includeDeleted?: boolean } = {}): Node[] {
    return tree.children(this.#core, parent, options.includeDeleted === true).map(strip);
  }

  /**
   * The node at a "/"-separated path from the root, e.g. "Docs/readme.md",
   * outside the trash; the empty path is the root, empty parts are skipped.
   * NOT_FOUND if there is none, LOCKED if it could be one with a sealed name.
   */
  nodeAt(path: string): Node {
    return strip(tree.nodeAt(this.#core, path));
  }

  /** The "/"-separated path of a node from the root; empty for the root. LOCKED for a sealed name while locked. */
  pathOf(id: Id): string {
    return tree.pathOf(this.#core, id);
  }

  /** A node's role, what it means to the app (nodes.role); null if it has none. */
  role(id: Id): string | null {
    return tree.role(this.#core, id);
  }

  // ---------------------------------------------------------------------------
  // Changing the tree

  /** Creates a folder in parent and returns its ID. */
  createFolder(parent: Id, name: string, options: FolderOptions = {}): Id {
    return tree.create(this.#core, "folder", parent, name, options.sealedName === true);
  }

  /**
   * Creates a file in parent and returns its ID. With `content`, the file and
   * its first version are made in one transaction, with the checks of
   * creating a file and then those of write.
   */
  createFile(parent: Id, name: string, options: FileOptions = {}): Id {
    const c = this.#core;
    const sealedName = options.sealedName === true;
    if (options.content === undefined) {
      if (
        options.mediaType !== undefined ||
        options.comment !== undefined ||
        options.author !== undefined ||
        (options.sealing !== undefined && options.sealing !== "likeCurrent") ||
        options.transaction !== undefined
      ) {
        invalidArgument("version options for a file without content");
      }
      return tree.create(c, "file", parent, name, sealedName);
    }
    if (content.isBytes(options.content)) {
      return content.createFileWithContent(c, parent, name, sealedName, options.content, options);
    }
    return content.createFileFrom(c, parent, name, sealedName, checkSource(options.content), options);
  }

  /** Renames a node. A soft-deleted node may take a name that is in use. */
  rename(id: Id, name: string): void {
    tree.rename(this.#core, id, name);
  }

  /** Moves a node into the folder `into`, which must not be in the trash. */
  move(id: Id, into: Id): void {
    tree.move(this.#core, id, into);
  }

  /**
   * Moves a node into the folder `into` under a new name, in one change: one
   * changedAt and one changeCount. Staying in the same folder is a rename;
   * keeping the name is a move, except that a sealed name needs the key.
   */
  moveAs(id: Id, into: Id, name: string): void {
    tree.moveAs(this.#core, id, into, name);
  }

  /** Protects a node against deletion, also through a folder above it, or lifts the protection. */
  setDeletable(id: Id, deletable: boolean): void {
    tree.setDeletable(this.#core, id, deletable);
  }

  /** Makes a file's content read-only, or writable again. Renaming and moving stay possible. */
  setWritable(id: Id, writable: boolean): void {
    tree.setWritable(this.#core, id, writable);
  }

  // ---------------------------------------------------------------------------
  // Content and versions

  /**
   * Stores content as a new version on top of the file's current one, which
   * it becomes, and returns the new version's ID. Content from a source of
   * pieces is read piece by piece, with the checks before the first piece
   * and again before the version is made.
   */
  write(file: Id, data: Content, options: WriteOptions = {}): Id {
    const c = this.#core;
    if (content.isBytes(data)) return content.write(c, file, data, options);
    return content.writeFrom(c, file, checkSource(data), options);
  }

  /**
   * write with content from an async source, such as a Node stream
   * (`fs.createReadStream`, a request): piece by piece, so it never has to
   * fit in memory. Until the version is made the content waits in a
   * temporary table of this connection, sealed content sealed with a
   * throw-away key of the call. The new version's ID and time are taken when
   * the call starts; every check of write runs before the first piece is
   * read, and again when the version is made, which may find what changed
   * meanwhile: other calls can run while the source is read. Without
   * `mediaType`, the version gets the media type of the version current when
   * it is made. If the source fails, its error comes through and nothing
   * changes; closing the container meanwhile ends it with a ClosedError.
   * Sealed content fails with LOCKED if the container is locked at the end
   * or holds another data key than at the start.
   */
  async writeFrom(
    file: Id,
    source: AsyncIterable<Uint8Array> | Iterable<Uint8Array>,
    options: WriteOptions = {},
  ): Promise<Id> {
    return content.writeFromAsync(this.#core, file, checkAsyncSource(source), options);
  }

  /**
   * createFile with content from an async source, staged as by writeFrom;
   * every check of createFile with content runs before the first piece is
   * read and again when the file is made. Whatever fails, no file is made.
   */
  async createFileFrom(
    parent: Id,
    name: string,
    source: AsyncIterable<Uint8Array> | Iterable<Uint8Array>,
    options: Omit<FileOptions, "content"> = {},
  ): Promise<Id> {
    return content.createFileFromAsync(
      this.#core,
      parent,
      name,
      options.sealedName === true,
      checkAsyncSource(source),
      options,
    );
  }

  /** The content of the file's current version; null if it has none yet. */
  read(file: Id): Uint8Array | null {
    return content.read(this.#core, file, null);
  }

  /** The content of one version of a file. */
  readVersion(file: Id, version: Id): Uint8Array {
    return content.read(this.#core, file, version) ?? new Uint8Array();
  }

  /**
   * A reader of the content of a version (the current one by default), from
   * `start` up to, not including, `end`. A range outside the content is an
   * InvalidArgumentError, checked after the lookups and the key.
   */
  openReader(file: Id, options: ReadOptions = {}): ContentReader {
    return content.openReader(this.#core, file, options);
  }

  /** One version, or NOT_FOUND. */
  version(id: Id): Version {
    return content.versionById(this.#core, id);
  }

  /** All versions of a file, oldest first. */
  versions(file: Id): Version[] {
    return content.versionsOf(this.#core, file);
  }

  /** Makes an older version the current one; the next write starts a branch from it. */
  setHead(file: Id, version: Id): void {
    content.setHead(this.#core, file, version);
  }

  /**
   * Writes the content and media type of an old version again, as a new
   * version on top of the current one, and returns the new version's ID.
   */
  revert(file: Id, version: Id, options: Omit<VersionOptions, "mediaType"> = {}): Id {
    return content.revert(this.#core, file, version, options);
  }

  /**
   * How many previous versions per branch a file keeps (null: every
   * version); prunes the others at once. A new file keeps 3.
   */
  setKeepCopies(file: Id, copies: number | bigint | null): void {
    trash.setKeepCopies(this.#core, file, copies);
  }

  /**
   * Copies a file, or a folder with what is inside it, into a folder, under
   * its own name or `name`, and returns the copy's ID. A copy is new: new
   * IDs, and a file's copy has one version, "1", with the content and media
   * type of the current version. Flags, keep copies, the role, app
   * properties, sealed names and previews are copied; older versions,
   * soft-deleted nodes and signatures are not. Sealed names and previews are
   * sealed again for their copies, which needs the container unlocked.
   */
  copy(id: Id, into: Id, name?: string): Id {
    return copyNode(this.#core, id, into, name ?? null);
  }

  /**
   * Merges `other`, another copy of this container, into this one, in one
   * transaction, and returns the conflicts it fixed that changed this copy,
   * sorted by kind and ID (SPECIFICATION section 6). `other` does not change;
   * it is read in one read transaction that lasts the whole merge. The result
   * does not depend on which copy merges which, and merging again changes
   * nothing and reports nothing. Throws, in this order, OTHER_CONTAINER for a
   * copy of another container, CORRUPT if in either copy the root is damaged,
   * WRONG_KEY if the copies have different data keys, and LOCKED if either
   * has keys but neither is unlocked. Afterwards this container is unlocked
   * if either was: it takes the other's key if needed.
   */
  merge(other: Container): Conflict[] {
    return mergeCopies(this.#core, coreOf(other));
  }

  // ---------------------------------------------------------------------------
  // Exchange (SPECIFICATION 2.13)

  /**
   * Writes the current content of everything in the folder `from` (the root
   * by default) that is not in the trash to path, which must not exist: a
   * folder with files and subfolders, a ZIP file or an SQLite Archive.
   * Returns the number of files written. A file without content becomes an
   * empty file; times are those of the current versions. Sealed names and
   * content need the key (LOCKED); `from` in the trash is IN_TRASH; a name
   * that is not valid or a node more than 255 levels deep, which only a
   * damaged file holds, is CORRUPT. To a folder, a name that is not portable,
   * or two names in one folder that differ only in case, throw an
   * UnportableNameError; to ZIP, what would need ZIP64 a TooLargeForZipError,
   * both before anything is written. On failure nothing is left at path.
   */
  exportTo(path: string, format: ArchiveFormat, from: Id = Id.root): number {
    return exchange.exportTo(this.#core, path, format, from);
  }

  /**
   * Adds what a folder of the file system, a ZIP file or an SQLite Archive
   * holds to a folder of the container, in one transaction: all of it or
   * nothing. Returns the number of files created or updated. Folders that
   * exist are reused; every file entry writes one version. A name that
   * breaks the rules is INVALID_NAME, a file whose name is taken NAME_TAKEN
   * (unless updateExisting). A damaged or unsupported archive throws a
   * DamagedArchiveError; one that cannot be read, the file system's error.
   * On a container opened read-only it fails with SQLite's read-only error
   * before anything else.
   */
  importFrom(path: string, format: ArchiveFormat, options: ImportOptions = {}): number {
    return exchange.importFrom(this.#core, path, format, options);
  }

  // ---------------------------------------------------------------------------
  // Groups

  /** Deleting, restoring and purging nodes and versions, and emptying the trash. */
  get trash(): Trash {
    return new Trash(this.#core);
  }

  /** The app's own key-value metadata of the container. */
  get properties(): Properties {
    return new Properties(this.#core);
  }

  /** Housekeeping: unused content. */
  get maintenance(): Maintenance {
    return new Maintenance(this.#core);
  }

  /** Passwords and keys, locking, sealing what is stored, and a new data key. */
  get encryption(): Encryption {
    return new Encryption(this.#core);
  }

  /** Preview images of nodes and of the container. */
  get previews(): Previews {
    return new Previews(this.#core);
  }

  /** Signing versions and the container, and verifying signatures. */
  get signatures(): Signatures {
    return new Signatures(this.#core);
  }

  /** Free key-value metadata of single folders and files. */
  get nodeProperties(): NodeProperties {
    return new NodeProperties(this.#core);
  }

  /** The register of the tables apps add to the container (R12). */
  get extensions(): Extensions {
    return new Extensions(this.#core);
  }

  /** Full-text search over names, some node properties and the content of text files. */
  get search(): Search {
    return new Search(this.#core);
  }
}

function strip(n: Node): Node {
  const { nameMac: _, ...node } = n as Node & { nameMac?: unknown };
  return node;
}

function checkSource(source: Iterable<Uint8Array>): Iterable<Uint8Array> {
  if (source === null || typeof (source as { [Symbol.iterator]?: unknown })[Symbol.iterator] !== "function") {
    invalidArgument("content is neither a Uint8Array nor an iterable of them");
  }
  return source;
}

function checkAsyncSource(
  source: AsyncIterable<Uint8Array> | Iterable<Uint8Array>,
): AsyncIterable<Uint8Array> | Iterable<Uint8Array> {
  const s = source as { [Symbol.iterator]?: unknown; [Symbol.asyncIterator]?: unknown } | null;
  if (s === null || (typeof s[Symbol.asyncIterator] !== "function" && typeof s[Symbol.iterator] !== "function")) {
    invalidArgument("content is neither an async iterable nor an iterable of Uint8Arrays");
  }
  return source;
}

/** The trash of a container; it holds no state of its own. */
export class Trash {
  readonly #core: Core;

  /** @internal */
  constructor(core: Core) {
    this.#core = core;
  }

  /** Moves a node to the trash with everything inside it. IN_TRASH if it is there itself already. */
  delete(id: Id): void {
    tree.softDelete(this.#core, id);
  }

  /** Takes a node out of the trash, under its old name or a new one. NOT_IN_TRASH unless it is soft-deleted itself. */
  restore(id: Id, newName?: string): void {
    tree.restore(this.#core, id, newName ?? null);
  }

  /** Deletes a node, everything inside it and all their versions for good; their IDs stay as tombstones. */
  purge(id: Id): void {
    tree.purge(this.#core, id);
  }

  /** Whether a node is soft-deleted itself or inside a soft-deleted folder. */
  contains(id: Id): boolean {
    const c = this.#core;
    return c.view(() => {
      c.existing(id);
      return c.inTrash(id);
    });
  }

  /** Moves one version of a file to the trash; IS_HEAD for the current one. */
  deleteVersion(file: Id, version: Id): void {
    trash.deleteVersion(this.#core, file, version);
  }

  /** Takes one version of a file out of the trash. */
  restoreVersion(file: Id, version: Id): void {
    trash.restoreVersion(this.#core, file, version);
  }

  /**
   * Deletes for good everything in the trash that can be: soft-deleted nodes
   * with what is inside them, then versions in the trash. Content stays until
   * maintenance.collectGarbage.
   */
  empty(): void {
    trash.emptyTrash(this.#core);
  }
}

/** The app's own container metadata; keys of 1 to 255 bytes, text values of at most 64 KiB. */
export class Properties {
  readonly #core: Core;

  /** @internal */
  constructor(core: Core) {
    this.#core = core;
  }

  /** The value of one property; undefined if it is not set. */
  get(key: string): string | undefined {
    const c = this.#core;
    return c.view(() => {
      const r = c.db.get("SELECT key, CAST(value AS BLOB) AS value FROM container_properties WHERE key = ?", key);
      if (r === undefined) return undefined;
      checkProperty(r.key ?? null, r.value ?? null, true);
      return storedText(r.value ?? null);
    });
  }

  /** All properties. */
  all(): Map<string, string> {
    const c = this.#core;
    return c.view(() => {
      const out = new Map<string, string>();
      for (const r of c.db.all(
        "SELECT CAST(key AS BLOB) AS key, CAST(value AS BLOB) AS value FROM container_properties",
      )) {
        checkProperty(r.key ?? null, r.value ?? null, true);
        out.set(storedText(r.key ?? null), storedText(r.value ?? null));
      }
      return out;
    });
  }

  /** Sets a property; INVALID_PROPERTY for a key outside 1 to 255 bytes, then a value over 64 KiB. */
  set(key: string, value: string): void {
    const c = this.#core;
    c.enter();
    ensure(
      typeof key === "string" && key.isWellFormed() && key !== "" && utf8Length(key) <= maxPropertyKeyBytes,
      "INVALID_PROPERTY",
      "invalid property key",
    );
    ensure(
      typeof value === "string" && value.isWellFormed() && utf8Length(value) <= maxPropertyValueBytes,
      "INVALID_PROPERTY",
      `invalid value for property ${JSON.stringify(key)}`,
    );
    c.change(() => c.db.run("INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)", key, value));
  }

  /** Removes a property; nothing happens if it is not set. */
  remove(key: string): void {
    const c = this.#core;
    c.change(() => c.db.run("DELETE FROM container_properties WHERE key = ?", key));
  }
}

/** Housekeeping. */
export class Maintenance {
  readonly #core: Core;

  /** @internal */
  constructor(core: Core) {
    this.#core = core;
  }

  /** Deletes the content no version uses any more, also no version in the trash. */
  collectGarbage(): void {
    trash.collectGarbage(this.#core);
  }

  /**
   * Looks for damage of the file, which the operations always keep valid but
   * a crash of the storage, a bug elsewhere or a hand edit can break; empty
   * means healthy. With content, every blob's chunks are read and its hash
   * checked. Sealed content is checked only while unlocked; locked, only its
   * chunk sizes are.
   */
  check(options: { content?: boolean } = {}): Problem[] {
    return maintenance.check(this.#core, options.content === true);
  }

  /**
   * Fixes what can be fixed without losing anything a user made: missing
   * optimisation indexes, the indexes, content no version uses and rows that
   * belong to nothing. Returns what check still finds.
   */
  repair(options: { content?: boolean } = {}): Problem[] {
    return maintenance.repair(this.#core, options.content === true);
  }

  /** Gives the space of deleted data back to the file system; returns how many bytes the file shrank by. */
  compact(): number {
    return maintenance.compact(this.#core);
  }

  /**
   * Writes a copy to share to path, which must not exist (R11): without the
   * trash, soft-deleted versions, tombstones, unused content, container
   * signatures and derived cache_ tables, and, unless history, without every
   * version but the current one of each file. The copy gets a new container
   * ID from the ID source: it has nothing to merge with. Deleted data is
   * overwritten and the copy vacuumed. Sealed values stay sealed with the
   * same keys. On failure nothing is left behind.
   */
  cleanCopy(path: string, options: { history?: boolean } = {}): void {
    exchange.cleanCopy(this.#core, path, options.history === true);
  }
}

/**
 * Field encryption (SPECIFICATION 2.11): passwords and raw 256-bit keys that
 * unlock the container's data key. Whether a connection is unlocked is not
 * stored: opening leaves a container locked. A password's key is derived
 * with Argon2id while no lock of the file is held (see `unlock` and
 * `addKey` in encryption.ts).
 */
export class Encryption {
  readonly #core: Core;

  /** @internal */
  constructor(core: Core) {
    this.#core = core;
  }

  /**
   * Adds a password (1 to 1,024 bytes of UTF-8, else INVALID_KEY) and returns
   * the ID of its wrapping. The first password or key creates the data key
   * and leaves the container unlocked; every later one needs it unlocked
   * (LOCKED). The label, at most 1 KiB, says what it is.
   */
  addPassword(password: string, label = ""): Id {
    return encryption.addKey(this.#core, encryption.passwordSecret(password), label);
  }

  /** addPassword for a 256-bit key from the app, e.g. one kept in the system's keychain. */
  addKey(key: Uint8Array, label = ""): Id {
    return encryption.addKey(this.#core, encryption.rawSecret(key), label);
  }

  /** Unlocks with a password: NOT_ENCRYPTED without any, WRONG_KEY if it unlocks nothing. */
  unlock(password: string): void {
    const c = this.#core;
    c.enter();
    const secret =
      typeof password === "string" && password.isWellFormed() ? new TextEncoder().encode(password) : new Uint8Array();
    encryption.unlock(c, secret, "argon2id");
  }

  /** Unlocks with a key added by addKey. */
  unlockWithKey(key: Uint8Array): void {
    const c = this.#core;
    c.enter();
    encryption.unlock(c, key instanceof Uint8Array ? Uint8Array.from(key) : new Uint8Array(), "raw");
  }

  /** Forgets the data key: sealed names, comments and authors read as empty, sealed content gives LOCKED. */
  lock(): void {
    encryption.lock(this.#core);
  }

  /** Whether this connection holds the data key; false after close. */
  get isUnlocked(): boolean {
    return encryption.isUnlocked(this.#core);
  }

  /** Removes one password or key; needs the container unlocked. The last one stays (LAST_KEY). */
  removeKey(id: Id): void {
    encryption.removeKey(this.#core, id);
  }

  /** The passwords and keys that unlock the container, by ID, without secrets. */
  keys(): KeyInfo[] {
    return encryption.keys(this.#core);
  }

  /**
   * Seals the names (never the root's), content, comments, authors and
   * previews of a node and everything below it, the trash included. A
   * version signed while plain blocks it (SIGNED); damaged content fails
   * with CORRUPT before anything is written.
   */
  seal(node: Id): void {
    encryption.seal(this.#core, node);
  }

  /**
   * Replaces the data key with a new one wrapped only with the password,
   * removes every other password and key and seals everything sealed again,
   * also the values of sealValue in the tables of any app. A signed sealed version blocks it (SIGNED). Returns the new wrapping's ID.
   */
  rekeyWithPassword(password: string, label = ""): Id {
    return encryption.rekey(this.#core, encryption.passwordSecret(password), label);
  }

  /** rekeyWithPassword with a 256-bit key from the app. */
  rekeyWithKey(key: Uint8Array, label = ""): Id {
    return encryption.rekey(this.#core, encryption.rawSecret(key), label);
  }

  /**
   * Seals `plain` for one place in the app's own table and returns what to
   * store there. Neither the password nor the data key leaves the library.
   * The value opens only for the same `table`, `column` and `row` (the row's
   * primary key, in the key's order), so nobody can move it to another row
   * unnoticed; after changing a key or renaming a table or column, seal the
   * value again.
   *
   * The table must exist, be STRICT and have a primary key of INTEGER, TEXT
   * or BLOB columns; the column must be BLOB or ANY and outside the key
   * (InvalidArgumentError). Then a rekey, by any program, finds the value and
   * seals it again. Store it as it is: a rekey does not find one inside other
   * data, such as JSON.
   *
   * Seal and store inside one write transaction of the app's connection
   * (BEGIN IMMEDIATE). Otherwise a rekey may come between the two, and
   * nothing opens the value any more.
   *
   * INVALID_TABLE for a name that is no extension table's, then
   * NOT_ENCRYPTED or LOCKED.
   */
  sealValue(table: string, column: string, row: readonly KeyPart[], plain: Uint8Array): Uint8Array {
    return sealedValues.sealValue(this.#core, table, column, row, plain);
  }

  /**
   * Opens a value that sealValue sealed for this place: INVALID_TABLE,
   * NOT_ENCRYPTED, LOCKED, and CORRUPT if it is damaged, from another place
   * or sealed with another data key.
   */
  openValue(table: string, column: string, row: readonly KeyPart[], sealed: Uint8Array): Uint8Array {
    return sealedValues.openValue(this.#core, table, column, row, sealed);
  }
}

/**
 * Preview images (SPECIFICATION 2.9): PNG, JPEG or WebP, one per size per
 * node; the root's stand for the container. Not versioned and not part of
 * the trash; a file with sealed content has sealed previews.
 */
export class Previews {
  readonly #core: Core;

  /** @internal */
  constructor(core: Core) {
    this.#core = core;
  }

  /** Stores an image whose longest side is maxPx (16 to 4,096) pixels, replacing the one of that size. */
  set(node: Id, image: Uint8Array, maxPx: number): void {
    previews.setPreview(this.#core, node, image, maxPx);
  }

  /** set for the container: the root's preview. */
  setContainer(image: Uint8Array, maxPx: number): void {
    this.set(Id.root, image, maxPx);
  }

  /** Makes the root's previews copies of the node's (none, if it has none). */
  useAsContainer(node: Id): void {
    previews.useAsContainerPreview(this.#core, node);
  }

  /** The smallest preview at least minPx large, else the largest; undefined if the node has none. */
  get(node: Id, minPx: number): Preview | undefined {
    const all = this.all(node);
    return all.find((p) => p.maxPx >= minPx) ?? all.at(-1);
  }

  /** get for the container. */
  container(minPx: number): Preview | undefined {
    return this.get(Id.root, minPx);
  }

  /** A node's previews, smallest first; sealed ones need the container unlocked. */
  all(node: Id): Preview[] {
    const c = this.#core;
    return c.view(() => previews.nodePreviews(c, node));
  }

  /** Removes every preview of a node. */
  remove(node: Id): void {
    previews.removePreviews(this.#core, node);
  }
}

/** Ed25519 signatures of versions and of the container (SPECIFICATION 2.10). */
export class Signatures {
  readonly #core: Core;

  /** @internal */
  constructor(core: Core) {
    this.#core = core;
  }

  /**
   * Signs one version of a file and returns the signature's ID; signer is a
   * display name (at most 1 KiB). The key runs outside any lock; if what it
   * signed changed meanwhile, SignedChangedError: sign again.
   */
  signVersion(file: Id, version: Id, key: Signer, signer = ""): Id {
    return signatures.signVersion(this.#core, file, version, key, signer);
  }

  /** Signs the container as it is now: every file outside the trash that has content. */
  signContainer(key: Signer, signer = ""): Id {
    return signatures.signContainer(this.#core, key, signer);
  }

  /** Checks a signature and compares what it covers with the container as it is now. */
  verify(id: Id): SignatureStatus {
    return signatures.verify(this.#core, id);
  }

  /** Every signature, oldest first. */
  all(): Signature[] {
    return signatures.allSignatures(this.#core);
  }

  /** The signatures of one version, oldest first. */
  of(version: Id): Signature[] {
    return signatures.signaturesOf(this.#core, version);
  }
}

/**
 * Free key-value metadata of single folders and files. Keys have 1 to 255
 * bytes, values at most 64 KiB; values are plain text, never encrypted.
 * Setting or removing a property changes no node, and is allowed in the
 * trash and on read-only files. Copies copy them; purging removes them.
 */
export class NodeProperties {
  readonly #core: Core;

  /** @internal */
  constructor(core: Core) {
    this.#core = core;
  }

  /** The value of one property of a node; undefined if not set (also for a stored value that is not text). */
  get(node: Id, key: string): string | undefined {
    return metadata.nodeProperty(this.#core, node, key);
  }

  /** The text properties of a node. */
  all(node: Id): Map<string, string> {
    return metadata.nodeProperties(this.#core, node);
  }

  /** Sets a property: NOT_FOUND, then INVALID_PROPERTY for the key, then for the value. */
  set(node: Id, key: string, value: string): void {
    metadata.setNodeProperty(this.#core, node, key, value);
  }

  /** Removes a property; nothing happens if it is not set. */
  remove(node: Id, key: string): void {
    metadata.removeNodeProperty(this.#core, node, key);
  }
}

/**
 * The register of extension tables (SPECIFICATION 2.14): what each table
 * x_… or cache_… an app adds is for. Registering is recommended, not
 * required, and does not need the table to exist yet.
 */
export class Extensions {
  readonly #core: Core;

  /** @internal */
  constructor(core: Core) {
    this.#core = core;
  }

  /**
   * Records what a table is for, replacing an earlier entry: INVALID_TABLE
   * for an invalid name, then INVALID_PROPERTY for a purpose outside 1 byte
   * to 64 KiB, then for an owner over 1 KiB. An empty owner is none.
   */
  register(name: string, purpose: string, owner = ""): void {
    metadata.registerExtension(this.#core, name, purpose, owner);
  }

  /** The entry of a table; undefined if there is none. */
  get(name: string): Extension | undefined {
    return metadata.extensions(this.#core, name)[0];
  }

  /** Every entry, by name. */
  all(): Extension[] {
    return metadata.extensions(this.#core, null);
  }

  /** Removes a table's entry; the table itself stays. */
  remove(name: string): void {
    metadata.removeExtension(this.#core, name);
  }
}

/**
 * Full-text search (SPECIFICATION 2.14) through the derived FTS5 table
 * cache_search, which a search first brings up to date. Sealed names and
 * content and nodes in the trash are never indexed. A container opened
 * read-only keeps its index in a temporary database of its own instead, and
 * never reads the file's.
 */
export class Search {
  readonly #core: Core;

  /** @internal */
  constructor(core: Core) {
    this.#core = core;
  }

  /**
   * The nodes that match the query (FTS5's MATCH syntax), best first, at
   * most `limit` (1 to 1,000) of them. INVALID_QUERY for a blank query, one
   * over 4,096 bytes, a limit out of range or a query FTS5 refuses.
   */
  query(query: string, limit: number = searching.defaultSearchLimit): SearchHit[] {
    return searching.search(this.#core, query, limit);
  }

  /** Brings the index up to date, creating it if needed. */
  refresh(): void {
    searching.refresh(this.#core);
  }

  /** Removes the index; the next search builds it again. Fails on a container opened read-only. */
  drop(): void {
    searching.drop(this.#core);
  }
}
