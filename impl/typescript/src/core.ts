// The state of an open container and the helpers its operations share. The
// operations themselves are in tree.ts, content.ts, trash.ts and the other
// files of their subject; container.ts is the public face. Every helper here
// runs inside a transaction the caller opened.

import { DataKey, hmacSha256, openWith, sealContext, sealWith, nonceSize } from "./crypto.ts";
import { ClosedError, ensure, fail, InvalidArgumentError } from "./errors.ts";
import { Db, decodeUtf8, type Row, type SqlValue } from "./db.ts";
import type { GuardState } from "./guard.ts";
import { Id } from "./id.ts";
import type { Clock, IdSource, RandomSource } from "./sources.ts";
import { checkBlob, checkNode, checkVersion } from "./rows.ts";
import { isValidName, maxDepth, utf8 } from "./validation.ts";

/** What a node is. */
export type NodeKind = "root" | "folder" | "file";

/** One entry of the tree: the root, a folder or a file. */
export interface Node {
  readonly id: Id;
  /** null only for the root. */
  readonly parent: Id | null;
  readonly kind: NodeKind;
  /** Empty for the root, and for a sealed name while the container is locked. */
  readonly name: string;
  /** Whether the name is sealed (stored encrypted). */
  readonly nameSealed: boolean;
  /** Files only: the current version; null while the file has no content. */
  readonly head: Id | null;
  /** Whether the content may change; renaming and moving are always allowed. */
  readonly isWritable: boolean;
  readonly isDeletable: boolean;
  /**
   * Files only: previous versions kept per branch when pruning; null keeps
   * every version. A bigint only for a value beyond Number.MAX_SAFE_INTEGER.
   */
  readonly keepCopies: number | bigint | null;
  /** Counts every change to this node; wraps from 2^63 - 1 to -2^63. */
  readonly changeCount: bigint;
  /** Unix milliseconds, UTC. */
  readonly createdAt: number;
  /** The last content change. */
  readonly updatedAt: number;
  /** The last change of name, parent, flags or trash state. */
  readonly changedAt: number;
  /** null unless the node itself is in the trash. */
  readonly deletedAt: number | null;
}

/** A node as the library reads it, with what the format keeps of a sealed name. */
export interface NodeRow extends Node {
  readonly nameMac: Uint8Array | null;
}

/** One version of a file. Once written, only `deletedAt` can change. */
export interface Version {
  readonly id: Id;
  readonly file: Id;
  /** The version this one was written on top of; null for the first. */
  readonly parent: Id | null;
  /** Generated, like RCS: "1", "2", "2.1.1", … */
  readonly label: string;
  /** SHA-256 of the content in 64 lowercase hex digits; for sealed content an HMAC. */
  readonly hash: string;
  readonly size: number;
  /** e.g. "text/plain; charset=utf-8". */
  readonly mediaType: string;
  /** null if none, and for a sealed comment while locked. */
  readonly comment: string | null;
  /** Who wrote it, e.g. "Jane Doe <jane@example.com>"; null if none, and while locked if sealed. */
  readonly createdBy: string | null;
  readonly createdAt: number;
  /** null unless the version is in the trash. */
  readonly deletedAt: number | null;
  /** Content, comment and author are encrypted. */
  readonly sealed: boolean;
}

/** What the format records about a container (the table meta). It never changes. */
export interface ContainerInfo {
  /** The identity of this container; copies of it share it. */
  readonly containerId: Id;
  /** The specification version it was written for, e.g. "1.0". */
  readonly formatVersion: string;
  /** The oldest specification version a reader needs. */
  readonly minReaderVersion: string;
  /** Unix milliseconds, UTC. */
  readonly createdAt: number;
  /** The app or library that created it, e.g. "ExampleApp 2.3.0". */
  readonly createdBy: string;
  /** e.g. "application/vnd.example.project"; null if not set. */
  readonly documentType: string | null;
  /** The size in bytes of the chunks new content is split into. */
  readonly chunkSize: number;
}

/** The SQL assignment that counts one change of a node, wrapping instead of overflowing. */
export const countChange =
  "change_count = CASE change_count WHEN 9223372036854775807 THEN -9223372036854775807 - 1 ELSE change_count + 1 END";

export const nodeSelect =
  "SELECT id, parent_id, type, CAST(name AS BLOB) AS name, typeof(name) AS name_type, typeof(name) = 'blob' AS sealed, " +
  "head_version_id, " +
  "is_writable, is_deletable, keep_copies, change_count, created_at, updated_at, changed_at, deleted_at, name_mac FROM nodes";

/** Joins blobs with LEFT JOIN, so that a missing blob shows as CORRUPT instead of a missing version. */
export const versionSelect =
  "SELECT v.id, v.node_id, v.parent_id, CAST(v.version AS BLOB) AS version, v.blob_hash, b.size, " +
  "CAST(v.media_type AS BLOB) AS media_type, CAST(v.comment AS BLOB) AS comment, typeof(v.comment) = 'blob' AS comment_sealed, " +
  "CAST(v.created_by AS BLOB) AS created_by, typeof(v.created_by) = 'blob' AS created_by_sealed, v.created_at, " +
  "v.deleted_at, b.encryption IS NOT NULL AS sealed, typeof(v.comment) AS comment_type, " +
  "typeof(v.created_by) AS created_by_type, b.hash, b.compression, b.encryption " +
  "FROM versions v LEFT JOIN blobs b ON b.hash = v.blob_hash";

/** A 64-bit integer as a number if it is one exactly, else as a bigint. */
export function safe(v: bigint): number | bigint {
  return v >= BigInt(Number.MIN_SAFE_INTEGER) && v <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(v) : v;
}

/** A time read as a bigint, as a number (a reader takes any 64-bit value and hands it on, R10). */
export function time(v: SqlValue): number {
  return Number(v);
}

export function timeOrNull(v: SqlValue): number | null {
  return v === null ? null : Number(v);
}

export function bytes(v: SqlValue): Uint8Array {
  if (!(v instanceof Uint8Array)) fail("CORRUPT", "a value is not a BLOB");
  return v;
}

export function idOf(v: SqlValue): Id {
  const b = bytes(v);
  if (b.length !== 16) fail("CORRUPT", "an ID is not 16 bytes");
  return Id.fromBytes(b);
}

export function idOrNull(v: SqlValue): Id | null {
  return v === null ? null : idOf(v);
}

/** Text read as a BLOB that must be valid UTF-8 (R10): CORRUPT otherwise. */
export function storedText(v: SqlValue): string {
  if (typeof v === "string") return v;
  const s = decodeUtf8(bytes(v));
  if (s === undefined) fail("CORRUPT", "stored text is not valid UTF-8");
  return s;
}

export function hex(b: Uint8Array): string {
  return Buffer.from(b).toString("hex");
}

export function unhex(s: string): Uint8Array {
  return Uint8Array.from(Buffer.from(s, "hex"));
}

/** The options a container is opened or created with that only tests change. */
export interface Sources {
  clock: Clock;
  ids: IdSource;
  random: RandomSource;
  argon2MemoryKiB: number;
  argon2Passes: number;
}

export { DataKey };

export class Core {
  readonly db: Db;
  readonly clock: Clock;
  readonly ids: IdSource;
  readonly random: RandomSource;
  readonly argon2MemoryKiB: number;
  readonly argon2Passes: number;
  /** The absolute path of the file; null in memory. */
  readonly path: string | null;
  readonly readOnly: boolean;
  /** PRAGMA fullfsync and checkpoint_fullfsync on every connection. */
  readonly fullSync: boolean;
  info!: ContainerInfo;
  key: DataKey | null = null;
  closed = false;
  /** Set while a callback of a write runs: a call of the container is refused. */
  inCallback = false;
  /** Set when the callback of a write called its container: the write fails, also if the callback caught it. */
  calledFromCallback = false;
  /** The guard of the statements of a write's callback (guard.ts). */
  readonly guard: GuardState = { on: false, tables: new Set(), views: new Set(), writes: false };
  /**
   * On a container opened read-only, the temporary database that holds the search index in place of the file's
   * cache_search; opened by the first search (search.ts), closed with the container.
   */
  searchIndex: Db | null = null;

  constructor(db: Db, sources: Sources, path: string | null, readOnly: boolean, fullSync: boolean) {
    this.db = db;
    this.clock = sources.clock;
    this.ids = sources.ids;
    this.random = sources.random;
    this.argon2MemoryKiB = sources.argon2MemoryKiB;
    this.argon2Passes = sources.argon2Passes;
    this.path = path;
    this.readOnly = readOnly;
    this.fullSync = fullSync;
  }

  /** Every public call starts here: refused after close and from a write's callback. */
  enter(): void {
    if (this.closed) throw new ClosedError();
    if (this.inCallback) {
      this.calledFromCallback = true;
      throw new InvalidArgumentError("the callback of a write must not call its container");
    }
  }

  now(): number {
    const ms = this.clock.now();
    return Math.trunc(ms);
  }

  /** Set while the body of Container.readTransaction runs: reads join its transaction, writes are refused. */
  reading = 0;

  /** Runs body in BEGIN IMMEDIATE (write) or BEGIN DEFERRED; rolls back on an error. */
  transaction<T>(write: boolean, body: () => T): T {
    if (this.reading > 0) {
      if (write) throw new InvalidArgumentError("a read transaction cannot write");
      return body();
    }
    this.db.exec(write ? "BEGIN IMMEDIATE" : "BEGIN DEFERRED");
    let committed = false;
    try {
      this.dropStaleKey();
      const result = body();
      this.db.exec("COMMIT");
      committed = true;
      return result;
    } finally {
      if (!committed && this.db.inTransaction) this.db.exec("ROLLBACK");
    }
  }

  /** A read transaction, so that body sees one state of the container. */
  view<T>(body: () => T): T {
    this.enter();
    return this.transaction(false, body);
  }

  /** A write transaction with the time of the call. */
  change<T>(body: (now: number) => T): T {
    this.enter();
    return this.transaction(true, () => body(this.now()));
  }

  /** Forgets the data key if no wrapping holds it any more: another connection rekeyed (SPECIFICATION 2.11). */
  dropStaleKey(): void {
    if (this.key === null) return;
    if (!this.db.flag("SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE key_id = ?)", this.key.id)) {
      this.key.wipe();
      this.key = null;
    }
  }

  // ---------------------------------------------------------------------------
  // Reading rows

  nodes(sql: string, ...params: (SqlValue | boolean)[]): NodeRow[] {
    return this.db.allBig(sql, ...params).map((r) => this.nodeRow(r));
  }

  nodeRow(r: Row): NodeRow {
    checkNode({
      id: r.id ?? null,
      parent: r.parent_id ?? null,
      type: r.type ?? null,
      name: r.name ?? null,
      nameType: r.name_type ?? null,
      nameMac: r.name_mac ?? null,
      head: r.head_version_id ?? null,
      isWritable: r.is_writable ?? null,
      isDeletable: r.is_deletable ?? null,
      keepCopies: r.keep_copies ?? null,
      deletedAt: r.deleted_at ?? null,
    });
    const sealed = r.sealed === 1n;
    const name = sealed ? this.openName(bytes(r.id), bytes(r.name)) : storedText(r.name ?? new Uint8Array());
    const kind = storedText(r.type) as NodeKind;
    return {
      id: idOf(r.id),
      parent: idOrNull(r.parent_id),
      kind,
      name,
      nameSealed: sealed,
      head: idOrNull(r.head_version_id),
      isWritable: r.is_writable !== 0n,
      isDeletable: r.is_deletable !== 0n,
      keepCopies: r.keep_copies === null ? null : safe(r.keep_copies as bigint),
      changeCount: r.change_count as bigint,
      createdAt: time(r.created_at),
      updatedAt: time(r.updated_at),
      changedAt: time(r.changed_at),
      deletedAt: timeOrNull(r.deleted_at),
      nameMac: (r.name_mac as Uint8Array | null) ?? null,
    };
  }

  /** A sealed name: empty while locked; opened and checked as a name while unlocked. */
  openName(id: Uint8Array, stored: Uint8Array): string {
    if (this.key === null) return "";
    const name = this.openText(sealContext("nodes.name", id), stored);
    if (!isValidName(name)) fail("CORRUPT", "a sealed name is not a valid name");
    return name;
  }

  /** Seals a value with the data key and a nonce from the random source; the caller has checked the key. */
  seal(context: Uint8Array, plain: Uint8Array): Uint8Array {
    const key = this.key;
    if (key === null) fail("LOCKED", "the container is locked");
    return sealWith(this.random.randomBytes(nonceSize), key.seal, key.id, context, plain);
  }

  /** Opens a value sealed with the data key: LOCKED without the key, CORRUPT if it does not open. */
  open(context: Uint8Array, sealed: Uint8Array): Uint8Array {
    const key = this.key;
    if (key === null) fail("LOCKED", "the container is locked");
    const plain = openWith(key.seal, key.id, context, sealed);
    if (plain === null) fail("CORRUPT", "a sealed value does not open");
    return plain;
  }

  /** Opens sealed text: CORRUPT unless it opens to valid UTF-8. */
  openText(context: Uint8Array, sealed: Uint8Array): string {
    const s = decodeUtf8(this.open(context, sealed));
    if (s === undefined) fail("CORRUPT", "sealed text is not valid UTF-8");
    return s;
  }

  /** Text for a column of a row: null if empty, sealed or as it is. */
  sealText(sealed: boolean, context: Uint8Array, text: string): SqlValue {
    if (text === "") return null;
    if (!sealed) return text;
    return this.seal(context, utf8(text));
  }

  versions(sql: string, ...params: (SqlValue | boolean)[]): Version[] {
    return this.db.allBig(sql, ...params).map((r) => {
      const id = idOf(r.id);
      if (r.size === null) fail("CORRUPT", `the content of version ${id} is missing`);
      checkVersion({
        id: r.id ?? null,
        node: r.node_id ?? null,
        parent: r.parent_id ?? null,
        label: r.version ?? null,
        blobHash: r.blob_hash ?? null,
        mediaType: r.media_type ?? null,
        comment: r.comment ?? null,
        commentType: r.comment_type ?? null,
        createdBy: r.created_by ?? null,
        createdByType: r.created_by_type ?? null,
      });
      checkBlob(r.hash ?? null, r.size ?? null, r.compression ?? null, r.encryption ?? null);
      const text = (v: SqlValue, sealed: boolean, column: string): string | null => {
        if (v === null) return null;
        if (sealed) return this.key === null ? null : this.openText(sealContext(column, bytes(r.id)), bytes(v));
        return storedText(v);
      };
      return {
        id,
        file: idOf(r.node_id),
        parent: idOrNull(r.parent_id),
        label: storedText(r.version),
        hash: hex(bytes(r.blob_hash)),
        size: Number(r.size),
        mediaType: storedText(r.media_type),
        comment: text(r.comment, r.comment_sealed === 1n, "versions.comment"),
        createdBy: text(r.created_by, r.created_by_sealed === 1n, "versions.created_by"),
        createdAt: time(r.created_at),
        deletedAt: timeOrNull(r.deleted_at),
        sealed: r.sealed === 1n,
      };
    });
  }

  /** The node with this ID, also in the trash; NOT_FOUND otherwise. */
  existing(id: Id): NodeRow {
    const found = this.nodes(nodeSelect + " WHERE id = ?", id.raw);
    if (found.length === 0) fail("NOT_FOUND", `no node ${id}`);
    return found[0]!;
  }

  /** The first checks of every content operation: the node exists and is a file. */
  file(id: Id): NodeRow {
    const n = this.existing(id);
    ensure(n.kind === "file", "NOT_A_FILE", `node ${id} is not a file`);
    return n;
  }

  version(id: Id): Version {
    const found = this.versions(versionSelect + " WHERE v.id = ?", id.raw);
    if (found.length === 0) fail("NOT_FOUND", `no version ${id}`);
    return found[0]!;
  }

  /** The version `id` of the file n; NOT_FOUND for another file's. */
  versionOf(n: Node, id: Id): Version {
    const v = this.version(id);
    ensure(v.file.equals(n.id), "NOT_FOUND", `no version ${id} of ${n.id}`);
    return v;
  }

  /** The last checks of every content change: outside the trash (IN_TRASH) and writable (NOT_WRITABLE). */
  checkWritable(n: Node): void {
    ensure(!this.inTrash(n.id), "IN_TRASH", "the file is in the trash");
    ensure(n.isWritable, "NOT_WRITABLE", `file ${n.id} is read-only`);
  }

  // ---------------------------------------------------------------------------
  // Checks shared by the operations

  /** ID_TAKEN, then HARD_DELETED. */
  checkNewId(id: Id): void {
    ensure(
      !this.db.flag(
        "SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?1) OR EXISTS (SELECT 1 FROM versions WHERE id = ?1) " +
          "OR EXISTS (SELECT 1 FROM signatures WHERE id = ?1) OR EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?1)",
        id.raw,
      ),
      "ID_TAKEN",
      `ID ${id} is in use`,
    );
    ensure(
      !this.db.flag("SELECT EXISTS (SELECT 1 FROM tombstones WHERE id = ?)", id.raw),
      "HARD_DELETED",
      `ID ${id} was hard-deleted`,
    );
  }

  /** Whether the node is soft-deleted itself or inside a soft-deleted folder. */
  inTrash(id: Id): boolean {
    return this.db.flag(
      `WITH RECURSIVE up(id) AS (
         SELECT ?
         UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL
       ) SELECT EXISTS (SELECT 1 FROM up JOIN nodes n ON n.id = up.id WHERE n.deleted_at IS NOT NULL)`,
      id.raw,
    );
  }

  /** Whether the node or anything below it, also in the trash, is protected. */
  subtreeHasNonDeletable(id: Id): boolean {
    return this.db.flag(
      `WITH RECURSIVE down(id) AS (
         SELECT ?
         UNION SELECT n.id FROM nodes n JOIN down ON n.parent_id = down.id
       ) SELECT EXISTS (SELECT 1 FROM down JOIN nodes n ON n.id = down.id WHERE n.is_deletable = 0)`,
      id.raw,
    );
  }

  /** Whether `id` is `target` or one of its ancestors. */
  isAncestorOrSelf(id: Id, target: Id): boolean {
    return this.db.flag(
      `WITH RECURSIVE up(id) AS (
         SELECT ?1
         UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL
       ) SELECT EXISTS (SELECT 1 FROM up WHERE id = ?2)`,
      target.raw,
      id.raw,
    );
  }

  /** How many ancestors `id` has; counting stops past maxDepth. */
  depth(id: Id): number {
    return Number(
      this.db.value(
        `WITH RECURSIVE up(id, depth) AS (
           SELECT ?, 0
           UNION ALL SELECT n.parent_id, up.depth + 1 FROM nodes n JOIN up ON n.id = up.id
           WHERE n.parent_id IS NOT NULL AND up.depth <= ?
         ) SELECT max(depth) FROM up`,
        id.raw,
        maxDepth,
      ),
    );
  }

  /** How many levels the subtree of `id` reaches below it; counting stops past maxDepth. */
  height(id: Id): number {
    return Number(
      this.db.value(
        `WITH RECURSIVE down(id, depth) AS (
           SELECT ?, 0
           UNION ALL SELECT n.id, down.depth + 1 FROM nodes n JOIN down ON n.parent_id = down.id
           WHERE down.depth <= ?
         ) SELECT max(depth) FROM down`,
        id.raw,
        maxDepth,
      ),
    );
  }

  /** NESTED_TOO_DEEP: the node moved (null for a new one) with everything below it fits inside `into`. */
  checkDepth(into: Id, moved: Id | null): void {
    const d = this.depth(into);
    const h = moved === null ? 0 : this.height(moved);
    ensure(d + 1 + h <= maxDepth, "NESTED_TOO_DEEP", `more than ${maxDepth} levels deep`);
  }

  /**
   * Whether a node in `parent` that is not soft-deleted, other than `except`,
   * has the plain name or, sealed, the MAC. Either may be null: while locked
   * only sealed names compare, by their MACs.
   */
  nameTaken(parent: Id, plain: string | null, mac: Uint8Array | null, except: Id): boolean {
    return this.db.flag(
      "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? " +
        "AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?))",
      parent.raw,
      except.raw,
      plain,
      mac,
    );
  }

  /** What nameTaken compares for a node's own name. */
  ownName(n: NodeRow): [string | null, Uint8Array | null] {
    if (!n.nameSealed) return [n.name, this.nameMac(n.name)];
    if (this.key === null) return [null, n.nameMac];
    return [n.name, n.nameMac];
  }

  /**
   * Requires the key to seal a name (`seal`), or to compare a name that is
   * sealed (or not, `sealed`) with the names in `parent`: when one there,
   * other than `except` and not soft-deleted, is of the other kind.
   */
  keyForName(seal: boolean, parent: Id, sealed: boolean, except: Id): void {
    if (!seal) {
      const mixed = this.db.flag(
        "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? " +
          "AND (typeof(name) = 'blob') <> ?)",
        parent.raw,
        except.raw,
        sealed,
      );
      if (!mixed) return;
    }
    this.requireKey();
  }

  /** NOT_ENCRYPTED without any key, then LOCKED without the data key. */
  requireKey(): void {
    if (this.key !== null) return;
    ensure(this.encrypted(), "NOT_ENCRYPTED", "the container has no key");
    fail("LOCKED", "the container is locked");
  }

  /** The MAC of a name with the name MAC key; null while locked. */
  nameMac(name: string): Uint8Array | null {
    if (this.key === null) return null;
    return hmacSha256(this.key.name, utf8(name));
  }

  /** The name and name_mac columns of a node's name; sealing draws a nonce. */
  storedName(id: Id, name: string, sealed: boolean): [SqlValue, Uint8Array | null] {
    if (!sealed) return [name, null];
    return [this.seal(sealContext("nodes.name", id.raw), utf8(name)), this.nameMac(name)];
  }

  /** Whether the container has a password or key. */
  encrypted(): boolean {
    return this.db.flag("SELECT EXISTS (SELECT 1 FROM encryption_keys)");
  }

  /** Changes columns of one node and counts the change. */
  modify(id: Id, assignments: string, ...params: (SqlValue | boolean)[]): void {
    this.db.run(`UPDATE nodes SET ${assignments}, ${countChange} WHERE id = ?`, ...params, id.raw);
  }

  /** The IDs a query selects. */
  selectIds(sql: string, ...params: (SqlValue | boolean)[]): Id[] {
    return this.db.all(sql, ...params).map((r) => idOf(Object.values(r)[0] ?? null));
  }
}
