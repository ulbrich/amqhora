// Merging two copies of a container (SPECIFICATION section 6,
// spec/Amqhora/Merge.lean). Both copies are read into memory, merged there
// step by step as the model does, and only what differs is written to this
// copy, in one transaction. IDs are kept as hex strings here: their order is
// the byte order of the IDs.

import { Budgets, SkipWalk } from "./chains.ts";
import { incrementLabel } from "./content.ts";
import { type Core, storedText, unhex, type Version } from "./core.ts";
import { be32, DataKey, openWith, sealContext, sealedOverhead } from "./crypto.ts";
import { decodeUtf8, type SqlValue } from "./db.ts";
import { ensure, fail } from "./errors.ts";
import { Id } from "./id.ts";
import {
  checkBlob,
  checkExtension,
  checkNode,
  checkPreview,
  checkProperty,
  checkSignature,
  checkTombstone,
  checkVersion,
  checkWrapping,
  isCheckFailure,
} from "./rows.ts";
import { versionPayload } from "./signatures.ts";
import { isValidName, maxDepth, maxNameBytes, maxVersionBytes, utf8Length } from "./validation.ts";

/** What a merge fixed, as every implementation names it. */
export type ConflictKind =
  "branch" | "renamed" | "cycle" | "too_deep" | "orphaned" | "renumbered" | "too_long" | "restored" | "unsigned";

/**
 * A conflict a merge fixed: what happened (`branch`: a file changed in both
 * copies, the other head stays a branch tip; `renamed`: a node got a suffix
 * such as " (2)"; `cycle`, `too_deep`, `orphaned`: a node moved to the root
 * because it closed a cycle, was too deep or lost its folder; `renumbered`: a
 * version got a new version string; `too_long`: the same, but the branch rule
 * would have given one longer than 255 bytes; `restored`: a head came back
 * from the trash; `unsigned`: a signature no longer matched and went), and to
 * which node, version or signature.
 */
export interface Conflict {
  readonly kind: ConflictKind;
  readonly id: Id;
}

const rootHex = "00000000000000000000000000000000";
const maxI64 = 0x7fffffffffffffffn;

/** The triggers that do not hold halfway through a merge; they come back, unchanged, before it commits. */
const guards = [
  "nodes_parent_insert",
  "nodes_parent_update",
  "versions_insert_check",
  "versions_immutable",
  "versions_soft_delete",
  "nodes_head_check",
  "nodes_soft_delete",
  "nodes_hard_delete",
];

// -----------------------------------------------------------------------------
// One copy as a merge sees it

/** Stored text as its bytes, which need not be valid UTF-8; compares as text, byte by byte. */
class RawText {
  readonly bytes: Uint8Array;
  constructor(bytes: Uint8Array) {
    this.bytes = bytes;
  }
}

/** A value of node_properties as stored: NULL, an integer, a real, text or a BLOB. */
type Value = null | bigint | number | RawText | Uint8Array;

interface MNode {
  readonly id: string;
  parent: string | null;
  readonly kind: string;
  /** Plain, also where it is sealed ("" for a sealed name without the key). */
  name: string;
  sealed: boolean;
  head: string | null;
  writable: boolean;
  deletable: boolean;
  keep: bigint | null;
  changeCount: bigint;
  createdAt: bigint;
  updatedAt: bigint;
  changedAt: bigint;
  deletedAt: bigint | null;
  /** The text of role as stored, as its bytes. */
  role: Uint8Array | null;
  /** The stored row's name, as loaded, and its stored form. */
  readonly loadedName: string;
  readonly storedName: string | Uint8Array;
  readonly storedMac: Uint8Array | null;
}

interface MVersion {
  readonly id: string;
  readonly node: string;
  parent: string | null;
  version: string;
  readonly hash: string;
  readonly size: number;
  readonly mediaType: string;
  /** Plain text; null if none, or sealed without the key. */
  readonly comment: string | null;
  readonly createdBy: string | null;
  /** As stored: text, sealed (a BLOB) or null. */
  readonly rawComment: string | Uint8Array | null;
  readonly rawCreatedBy: string | Uint8Array | null;
  readonly createdAt: bigint;
  deletedAt: bigint | null;
  readonly sealed: boolean;
}

interface MTombstone {
  readonly id: string;
  /** null for a node's tombstone. */
  readonly node: string | null;
  readonly version: string | null;
}

interface MPreview {
  readonly node: string;
  readonly maxPx: bigint;
  readonly mediaType: string;
  /** Plain. */
  readonly image: Uint8Array;
  readonly createdAt: bigint;
  readonly sealed: boolean;
  /** The stored row it came from. */
  readonly src: MPreview | null;
  readonly rawData: Uint8Array;
  readonly rawSealed: boolean;
}

interface MSignature {
  readonly id: string;
  readonly version: string | null;
  /** The exact signed bytes. */
  readonly payload: Uint8Array;
  readonly scope: string;
  readonly scheme: string;
  /** The text as stored, as its bytes. */
  readonly signer: Uint8Array | null;
  readonly publicKey: Uint8Array | null;
  readonly signature: Uint8Array;
  readonly createdAt: bigint;
}

interface MKey {
  readonly id: Uint8Array;
  readonly keyId: Uint8Array;
  readonly kdf: string;
  /** Text as stored, as its bytes. */
  readonly kdfParams: Uint8Array | null;
  readonly wrapped: Uint8Array;
  readonly label: Uint8Array | null;
  readonly createdAt: bigint;
}

interface MBlob {
  readonly size: bigint;
  readonly compression: string | null;
  readonly sealed: boolean;
}

interface MExtension {
  readonly purpose: string;
  readonly owner: string | null;
  readonly changedAt: bigint;
}

/** Everything of one copy a merge needs, plain where it is sealed. */
class MergeCopy {
  readonly nodes = new Map<string, MNode>();
  readonly versions = new Map<string, MVersion>();
  readonly nodeTombstones = new Set<string>();
  readonly versionTombstones = new Map<string, MTombstone>();
  readonly blobs = new Map<string, MBlob>();
  /** By previewKey. */
  readonly previews = new Map<string, MPreview>();
  readonly signatures = new Map<string, MSignature>();
  readonly properties = new Map<string, string>();
  /** By node ID (32 hex digits) followed by the key. */
  readonly nodeProperties = new Map<string, Value>();
  readonly extensions = new Map<string, MExtension>();
  readonly keys = new Map<string, MKey>();
}

const hexOf = (v: SqlValue): string => {
  if (!(v instanceof Uint8Array) || v.length !== 16) fail("CORRUPT", "an ID is not 16 bytes");
  return Buffer.from(v).toString("hex");
};
const hexOrNull = (v: SqlValue): string | null => (v === null ? null : hexOf(v));
const big = (v: SqlValue): bigint => {
  if (typeof v === "bigint") return v;
  fail("CORRUPT", "a value is not an integer");
};
const bigOrNull = (v: SqlValue): bigint | null => (v === null ? null : big(v));
const blob = (v: SqlValue): Uint8Array => {
  if (!(v instanceof Uint8Array)) fail("CORRUPT", "a value is not a BLOB");
  return v;
};
const blobOrNull = (v: SqlValue): Uint8Array | null => (v === null ? null : blob(v));
const text = (v: SqlValue): string => storedText(v ?? new Uint8Array());
const previewKey = (node: string, maxPx: bigint): string => `${node}${maxPx}`;

/** Opens a sealed value with key: LOCKED without one, CORRUPT if it does not open. */
function openWithKey(key: DataKey | null, context: Uint8Array, sealed: Uint8Array): Uint8Array {
  if (key === null) fail("LOCKED", "the container is locked");
  const plain = openWith(key.seal, key.id, context, sealed);
  if (plain === null) fail("CORRUPT", "a sealed value does not open");
  return plain;
}

/** Sealed text opened with key; null without one. */
function openTextWith(key: DataKey | null, context: Uint8Array, sealed: Uint8Array): string | null {
  if (key === null) return null;
  const s = decodeUtf8(openWithKey(key, context, sealed));
  if (s === undefined) fail("CORRUPT", "sealed text is not valid UTF-8");
  return s;
}

/** A text column read as CAST(… AS BLOB) with its type: the plain text, the sealed bytes or null. */
function rawColumn(value: SqlValue, type: SqlValue): string | Uint8Array | null {
  if (type === "null") return null;
  if (type === "text") return text(value);
  return blob(value);
}

/** Reads c, opening what is sealed with key (null: as locked), in a transaction the caller runs. */
function loadCopy(c: Core, key: DataKey | null): MergeCopy {
  const m = new MergeCopy();
  const db = c.db;
  for (const r of db.allBig(
    "SELECT id, parent_id, CAST(type AS BLOB) AS type, CAST(name AS BLOB) AS name, typeof(name) AS name_type, " +
      "typeof(name) = 'blob' AS sealed, " +
      "name_mac, CAST(role AS BLOB) AS role, head_version_id, is_writable, is_deletable, keep_copies, change_count, " +
      "created_at, updated_at, changed_at, deleted_at FROM nodes",
  )) {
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
    const id = hexOf(r.id ?? null);
    const sealed = r.sealed === 1n;
    let name: string;
    let stored: string | Uint8Array;
    if (sealed) {
      stored = blob(r.name ?? null);
      name = openTextWith(key, sealContext("nodes.name", unhex(id)), stored) ?? "";
      if (key !== null && !isValidName(name)) fail("CORRUPT", "a sealed name is not a valid name");
    } else {
      name = text(r.name ?? null);
      stored = name;
    }
    m.nodes.set(id, {
      id,
      parent: hexOrNull(r.parent_id ?? null),
      kind: text(r.type ?? null),
      name,
      sealed,
      head: hexOrNull(r.head_version_id ?? null),
      writable: r.is_writable !== 0n,
      deletable: r.is_deletable !== 0n,
      keep: bigOrNull(r.keep_copies ?? null),
      changeCount: big(r.change_count ?? null),
      createdAt: big(r.created_at ?? null),
      updatedAt: big(r.updated_at ?? null),
      changedAt: big(r.changed_at ?? null),
      deletedAt: bigOrNull(r.deleted_at ?? null),
      role: blobOrNull(r.role ?? null),
      loadedName: name,
      storedName: stored,
      storedMac: blobOrNull(r.name_mac ?? null),
    });
  }
  for (const r of db.allBig(
    "SELECT v.id, v.node_id, v.parent_id, CAST(v.version AS BLOB) AS version, v.blob_hash, " +
      "CAST(v.media_type AS BLOB) AS media_type, CAST(v.comment AS BLOB) AS comment, typeof(v.comment) AS comment_type, " +
      "CAST(v.created_by AS BLOB) AS created_by, typeof(v.created_by) AS created_by_type, v.created_at, v.deleted_at, " +
      "b.size, b.encryption IS NOT NULL AS sealed FROM versions v JOIN blobs b ON b.hash = v.blob_hash",
  )) {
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
    const id = hexOf(r.id ?? null);
    const raw = (column: string, value: string | Uint8Array | null): [string | Uint8Array | null, string | null] => {
      if (!(value instanceof Uint8Array)) return [value, value];
      return [value, openTextWith(key, sealContext(column, unhex(id)), value)];
    };
    const [rawComment, comment] = raw("versions.comment", rawColumn(r.comment ?? null, r.comment_type ?? null));
    const [rawCreatedBy, createdBy] = raw(
      "versions.created_by",
      rawColumn(r.created_by ?? null, r.created_by_type ?? null),
    );
    m.versions.set(id, {
      id,
      node: hexOf(r.node_id ?? null),
      parent: hexOrNull(r.parent_id ?? null),
      version: text(r.version ?? null),
      hash: Buffer.from(blob(r.blob_hash ?? null)).toString("hex"),
      size: Number(big(r.size ?? null)),
      mediaType: text(r.media_type ?? null),
      comment,
      createdBy,
      rawComment,
      rawCreatedBy,
      createdAt: big(r.created_at ?? null),
      deletedAt: bigOrNull(r.deleted_at ?? null),
      sealed: r.sealed === 1n,
    });
  }
  for (const r of db.allBig(
    "SELECT id, CAST(kind AS BLOB) AS kind, node_id, CAST(version AS BLOB) AS version FROM tombstones",
  )) {
    checkTombstone(r.id ?? null, r.kind ?? null, r.node_id ?? null, r.version ?? null);
    const id = hexOf(r.id ?? null);
    if (text(r.kind ?? null) === "node") {
      m.nodeTombstones.add(id);
    } else {
      m.versionTombstones.set(id, {
        id,
        node: hexOf(r.node_id ?? null),
        version: text(r.version ?? null),
      });
    }
  }
  for (const r of db.allBig(
    "SELECT hash, size, compression, encryption, encryption IS NOT NULL AS sealed FROM blobs",
  )) {
    checkBlob(r.hash ?? null, r.size ?? null, r.compression ?? null, r.encryption ?? null);
    m.blobs.set(Buffer.from(blob(r.hash ?? null)).toString("hex"), {
      size: big(r.size ?? null),
      compression: r.compression === null || r.compression === undefined ? null : String(r.compression),
      sealed: r.sealed === 1n,
    });
  }
  for (const r of db.allBig(
    "SELECT node_id, max_px, CAST(media_type AS BLOB) AS media_type, encryption, encryption IS NOT NULL AS sealed, " +
      "data, created_at FROM previews",
  )) {
    checkPreview(r.max_px ?? null, r.media_type ?? null, r.encryption ?? null);
    const node = hexOf(r.node_id ?? null);
    const maxPx = big(r.max_px ?? null);
    const sealed = r.sealed === 1n;
    const data = blob(r.data ?? null);
    const image = sealed
      ? openWithKey(key, sealContext("previews.data", unhex(node), be32(Number(maxPx))), data)
      : data;
    const p: { -readonly [K in keyof MPreview]: MPreview[K] } = {
      node,
      maxPx,
      mediaType: text(r.media_type ?? null),
      image,
      createdAt: big(r.created_at ?? null),
      sealed,
      src: null,
      rawData: data,
      rawSealed: sealed,
    };
    p.src = p;
    m.previews.set(previewKey(node, maxPx), p);
  }
  for (const r of db.allBig(
    // the signer as bytes: compared and copied as stored
    "SELECT id, CAST(scope AS BLOB) AS scope, version_id, CAST(scheme AS BLOB) AS scheme, " +
      "CAST(signer AS BLOB) AS signer, public_key, payload, signature, created_at FROM signatures",
  )) {
    checkSignature({
      id: r.id ?? null,
      scope: r.scope ?? null,
      version: r.version_id ?? null,
      scheme: r.scheme ?? null,
      signer: r.signer ?? null,
      publicKey: r.public_key ?? null,
      signature: r.signature ?? null,
    });
    const id = hexOf(r.id ?? null);
    m.signatures.set(id, {
      id,
      version: hexOrNull(r.version_id ?? null),
      payload: blob(r.payload ?? null),
      scope: text(r.scope ?? null),
      scheme: text(r.scheme ?? null),
      signer: blobOrNull(r.signer ?? null),
      publicKey: blobOrNull(r.public_key ?? null),
      signature: blob(r.signature ?? null),
      createdAt: big(r.created_at ?? null),
    });
  }
  for (const r of db.allBig(
    "SELECT CAST(key AS BLOB) AS key, CAST(value AS BLOB) AS value FROM container_properties",
  )) {
    checkProperty(r.key ?? null, r.value ?? null, true);
    m.properties.set(text(r.key ?? null), text(r.value ?? null));
  }
  for (const r of db.allBig(
    // a text value as its bytes: compared and copied as stored
    "SELECT node_id, CAST(key AS BLOB) AS key, CASE typeof(value) WHEN 'text' THEN CAST(value AS BLOB) " +
      "ELSE value END AS value, typeof(value) = 'text' AS is_text FROM node_properties",
  )) {
    const v = r.value ?? null;
    checkProperty(r.key ?? null, v, r.is_text === 1n);
    const value: Value =
      r.is_text === 1n ? new RawText(blob(v)) : typeof v === "string" ? new RawText(Buffer.from(v)) : v;
    m.nodeProperties.set(hexOf(r.node_id ?? null) + text(r.key ?? null), value);
  }
  for (const r of db.allBig(
    "SELECT CAST(name AS BLOB) AS name, CAST(purpose AS BLOB) AS purpose, CAST(owner AS BLOB) AS owner, changed_at " +
      "FROM extension_tables",
  )) {
    checkExtension(r.name ?? null, r.purpose ?? null, r.owner ?? null);
    m.extensions.set(text(r.name ?? null), {
      purpose: text(r.purpose ?? null),
      owner: r.owner === null || r.owner === undefined ? null : text(r.owner),
      changedAt: big(r.changed_at ?? null),
    });
  }
  for (const r of db.allBig(
    // label and kdf_params as bytes: copied as stored
    "SELECT id, key_id, CAST(kdf AS BLOB) AS kdf, CAST(kdf_params AS BLOB) AS kdf_params, wrapped_key, " +
      "CAST(label AS BLOB) AS label, created_at FROM encryption_keys",
  )) {
    checkWrapping(r.id ?? null, r.key_id ?? null, r.kdf ?? null, r.kdf_params ?? null, r.label ?? null);
    const id = hexOf(r.id ?? null);
    m.keys.set(id, {
      id: blob(r.id ?? null),
      keyId: blob(r.key_id ?? null),
      kdf: text(r.kdf ?? null),
      kdfParams: blobOrNull(r.kdf_params ?? null),
      wrapped: blob(r.wrapped_key ?? null),
      label: blobOrNull(r.label ?? null),
      createdAt: big(r.created_at ?? null),
    });
  }
  return m;
}

// -----------------------------------------------------------------------------
// Orders

const cmpBig = (x: bigint, y: bigint): number => (x < y ? -1 : x > y ? 1 : 0);
const cmpOptBig = (x: bigint | null, y: bigint | null): number =>
  x === null ? (y === null ? 0 : -1) : y === null ? 1 : cmpBig(x, y);
/** IDs in hex, and digit strings of one length: the order of their bytes. */
const cmpHex = (x: string, y: string): number => (x < y ? -1 : x > y ? 1 : 0);
const cmpOptHex = (x: string | null, y: string | null): number =>
  x === null ? (y === null ? 0 : -1) : y === null ? 1 : cmpHex(x, y);
const cmpBool = (x: boolean, y: boolean): number => Number(x) - Number(y);
const cmpBytes = (x: Uint8Array, y: Uint8Array): number => Buffer.compare(x, y);
const cmpOptBytes = (x: Uint8Array | null, y: Uint8Array | null): number =>
  x === null ? (y === null ? 0 : -1) : y === null ? 1 : cmpBytes(x, y);
const sameBytes = (x: Uint8Array, y: Uint8Array): boolean => Buffer.compare(x, y) === 0;

/** Strings by code point, which is the order of their UTF-8 bytes (JavaScript compares UTF-16 code units). */
function cmpStr(x: string, y: string): number {
  const n = Math.min(x.length, y.length);
  for (let i = 0; i < n; i++) {
    let a = x.charCodeAt(i);
    let b = y.charCodeAt(i);
    if (a === b) continue;
    if (a >= 0xd800) a = a >= 0xe000 ? a - 0x800 : a + 0x2000;
    if (b >= 0xd800) b = b >= 0xe000 ? b - 0x800 : b + 0x2000;
    return a - b;
  }
  return x.length - y.length;
}

/** Later time first, then the larger ID (Merge.later). */
const later = (t1: bigint, id1: string, t2: bigint, id2: string): boolean => t1 > t2 || (t1 === t2 && id1 > id2);

/** Ascending by time, then ID. */
const compareKeys = (t1: bigint, id1: string, t2: bigint, id2: string): number =>
  t1 !== t2 ? cmpBig(t1, t2) : cmpHex(id1, id2);

/** Digit strings as numbers of any size. */
const compareNumbers = (a: string, b: string): number => (a.length !== b.length ? a.length - b.length : cmpHex(a, b));

/** One change more, wrapping from 2^63 - 1 to -2^63. */
const plusOne = (n: bigint): bigint => (n === maxI64 ? -maxI64 - 1n : n + 1n);

/** An integer and a real compared exactly, without rounding the integer. */
function cmpIntDouble(i: bigint, f: number): number {
  if (Number.isNaN(f)) return 1;
  if (f >= 9223372036854775808) return -1;
  if (f < -9223372036854775808) return 1;
  const t = Math.trunc(f);
  const whole = cmpBig(i, BigInt(t));
  if (whole !== 0) return whole;
  const fraction = f - t;
  return fraction > 0 ? -1 : fraction < 0 ? 1 : 0;
}

/**
 * Values in SQLite's order: NULL, then numbers (an integer before an equal
 * real), then text byte by byte, then BLOBs byte by byte.
 */
function cmpValue(x: Value, y: Value): number {
  const rank = (v: Value): number =>
    v === null ? 0 : typeof v === "bigint" || typeof v === "number" ? 1 : v instanceof RawText ? 2 : 3;
  const rx = rank(x);
  const ry = rank(y);
  if (rx !== ry) return rx - ry;
  if (x instanceof RawText && y instanceof RawText) return cmpBytes(x.bytes, y.bytes);
  if (typeof x === "bigint" && typeof y === "bigint") return cmpBig(x, y);
  if (typeof x === "number" && typeof y === "number") return x < y ? -1 : x > y ? 1 : 0;
  if (typeof x === "bigint" && typeof y === "number") return cmpIntDouble(x, y) || -1;
  if (typeof x === "number" && typeof y === "bigint") return -cmpIntDouble(y, x) || 1;
  if (x instanceof Uint8Array && y instanceof Uint8Array) return cmpBytes(x, y);
  return 0;
}

/** A plain or sealed stored text as a value: text before BLOBs. */
function rawValue(v: string | Uint8Array | null): Value {
  return typeof v === "string" ? new RawText(Buffer.from(v, "utf8")) : v;
}

/** Merge.nodeOrder. */
function nodeOrder(x: MNode, y: MNode): number {
  return (
    cmpBig(x.changedAt, y.changedAt) ||
    cmpBig(x.changeCount, y.changeCount) ||
    cmpStr(x.name, y.name) ||
    cmpOptBig(x.deletedAt, y.deletedAt) ||
    cmpOptHex(x.parent, y.parent) ||
    cmpBool(x.deletable, y.deletable) ||
    cmpBool(x.writable, y.writable) ||
    cmpOptBig(x.keep, y.keep) ||
    cmpBool(x.sealed, y.sealed) ||
    cmpOptBytes(x.role, y.role) // outside the model
  );
}

function pickNode(x: MNode, y: MNode): MNode {
  const w = nodeOrder(x, y) < 0 ? y : x;
  return {
    ...w,
    changeCount: x.changeCount > y.changeCount ? x.changeCount : y.changeCount,
    updatedAt: x.updatedAt > y.updatedAt ? x.updatedAt : y.updatedAt,
    createdAt: x.createdAt < y.createdAt ? x.createdAt : y.createdAt,
    // a sealed name stays sealed, as sealed content does
    sealed: x.sealed || y.sealed,
  };
}

/** Whether the stored row of x, this node in the copy merged into, already holds what n holds. */
function sameNodeRow(n: MNode, x: MNode): boolean {
  return (
    x.parent === n.parent &&
    x.name === n.name &&
    x.sealed === n.sealed &&
    cmpOptBytes(x.role, n.role) === 0 &&
    x.keep === n.keep &&
    x.writable === n.writable &&
    x.deletable === n.deletable &&
    x.changeCount === n.changeCount &&
    x.createdAt === n.createdAt &&
    x.updatedAt === n.updatedAt &&
    x.changedAt === n.changedAt &&
    x.deletedAt === n.deletedAt
  );
}

function sameRaw(x: string | Uint8Array | null, y: string | Uint8Array | null): boolean {
  return cmpValue(rawValue(x), rawValue(y)) === 0;
}

function sameVersionRow(v: MVersion, x: MVersion): boolean {
  return (
    x.parent === v.parent &&
    x.version === v.version &&
    x.hash === v.hash &&
    x.deletedAt === v.deletedAt &&
    sameRaw(x.rawComment, v.rawComment) &&
    sameRaw(x.rawCreatedBy, v.rawCreatedBy)
  );
}

/** Of two strings for one version, the longer, then the larger. */
function laterString(x: string, y: string): string {
  const bx = utf8Length(x);
  const by = utf8Length(y);
  if (bx !== by) return bx > by ? x : y;
  return cmpStr(x, y) < 0 ? y : x;
}

function pickVersion(x: MVersion, y: MVersion, covered: (v: MVersion) => boolean): MVersion {
  let content = x;
  if (x.hash !== y.hash) {
    const [sealedRow, plainRow] = x.sealed ? [x, y] : [y, x];
    content = covered(plainRow) && !covered(sealedRow) ? plainRow : sealedRow;
  }
  return {
    ...content,
    deletedAt: cmpOptBig(x.deletedAt, y.deletedAt) < 0 ? y.deletedAt : x.deletedAt,
    version: laterString(x.version, y.version),
  };
}

function pickPreview(x: MPreview, y: MPreview): MPreview {
  const o = cmpBig(x.createdAt, y.createdAt) || cmpBool(x.sealed, y.sealed) || cmpBytes(x.image, y.image);
  return o < 0 ? y : x;
}

/** Whether x wins over y: the later change, then the larger purpose, then the larger owner (none first). */
function laterExtension(x: MExtension, y: MExtension): boolean {
  if (x.changedAt !== y.changedAt) return x.changedAt > y.changedAt;
  const p = cmpStr(x.purpose, y.purpose);
  if (p !== 0) return p > 0;
  if ((x.owner === null) !== (y.owner === null)) return y.owner === null;
  return x.owner !== null && y.owner !== null && cmpStr(x.owner, y.owner) > 0;
}

const sameExtension = (x: MExtension, y: MExtension): boolean => !laterExtension(x, y) && !laterExtension(y, x);

/** State.descendsFrom. */
function descendsFrom(parent: string | null, v: string): boolean {
  if (parent === null) return true;
  const ps = parent.split(".");
  const vs = v.split(".");
  const k = ps.length - 1;
  for (let i = 0; i < k; i++) {
    if (i >= vs.length || vs[i] !== ps[i]) return false;
  }
  if (ps.length > vs.length) return false;
  const order = compareNumbers(ps[k]!, vs[k]!);
  return ps.length === vs.length ? order < 0 : order <= 0;
}

/** "notes.md" with suffix 2: "notes (2).md" (Merge.suffixed), shortened to fit in 255 bytes. */
export function suffixed(name: string, k: number): string {
  const cs = Array.from(name);
  const dot = cs.lastIndexOf(".");
  const [base, ext] = dot > 0 ? [cs.slice(0, dot), cs.slice(dot)] : [cs, []];
  const tag = Array.from(` (${k})`);
  const size = (r: string[]): number => utf8Length(r.join(""));
  const fit = (b: string[], tail: string[]): string[] => {
    let total = size(b) + size(tail);
    for (let j = b.length; j >= 0; j--) {
      if (total <= maxNameBytes) return b.slice(0, j);
      if (j > 0) total -= utf8Length(b[j - 1]!);
    }
    return [];
  };
  return size([...tag, ...ext]) <= maxNameBytes
    ? [...fit(base, [...tag, ...ext]), ...tag, ...ext].join("")
    : [...fit(cs, tag), ...tag].join("");
}

// -----------------------------------------------------------------------------
// The version strings of one file during step 6

/**
 * The version strings of one file: the versions holding each, and those of
 * the file's tombstones.
 */
class FileStrings {
  readonly #stringOf: (id: string) => string;
  readonly #compare: (x: string, y: string) => number;
  /** Each string's holders, earliest first; a holder whose string has changed since stays until it is skipped. */
  readonly #held = new Map<string, string[]>();
  /** Where each list of holders starts: those before hold other strings. */
  readonly #first = new Map<string, number>();
  /** How many versions hold each string. */
  readonly #holders = new Map<string, number>();
  readonly buried = new Set<string>();
  /** For each prefix p and number b, how many held strings (one per holder) and tombstone strings start with "p.b.". */
  readonly #branches = new Map<string, number>();
  #sorted = false;

  constructor(stringOf: (id: string) => string, compare: (x: string, y: string) => number) {
    this.#stringOf = stringOf;
    this.#compare = compare;
  }

  /** Calls f with every prefix p and number b that s starts with as "p.b.". */
  static #eachBranch(s: string, f: (key: string) => void): void {
    for (let i = 0; i < s.length; i++) {
      if (s.charCodeAt(i) !== 0x2e) continue;
      const j = s.indexOf(".", i + 1);
      if (j >= 0) f(`${s.slice(0, i)}|${s.slice(i + 1, j)}`);
    }
  }

  #count(key: string, by: number): void {
    const n = (this.#branches.get(key) ?? 0) + by;
    if (n === 0) this.#branches.delete(key);
    else this.#branches.set(key, n);
  }

  hold(s: string, id: string): void {
    let h = this.#held.get(s);
    if (h === undefined) {
      h = [];
      this.#held.set(s, h);
    }
    // whoever the list still names holds another string now
    if ((this.#holders.get(s) ?? 0) === 0) {
      h.length = 0;
      this.#first.delete(s);
    }
    if (this.#sorted) {
      let lo = this.#first.get(s) ?? 0;
      let hi = h.length;
      while (lo < hi) {
        const mid = (lo + hi) >> 1;
        if (this.#compare(h[mid]!, id) < 0) lo = mid + 1;
        else hi = mid;
      }
      h.splice(lo, 0, id);
    } else {
      h.push(id);
    }
    this.#holders.set(s, (this.#holders.get(s) ?? 0) + 1);
    FileStrings.#eachBranch(s, (k) => this.#count(k, 1));
  }

  /** Sorts every list of holders, earliest first, and keeps them so from then on. */
  sortHolders(): void {
    for (const h of this.#held.values()) h.sort(this.#compare);
    this.#sorted = true;
  }

  release(s: string): void {
    const n = this.#holders.get(s)! - 1;
    if (n === 0) {
      this.#holders.delete(s);
      this.#held.delete(s);
      this.#first.delete(s);
    } else {
      this.#holders.set(s, n);
    }
    FileStrings.#eachBranch(s, (k) => this.#count(k, -1));
  }

  bury(s: string): void {
    if (this.buried.has(s)) return;
    this.buried.add(s);
    FileStrings.#eachBranch(s, (k) => this.#count(k, 1));
  }

  /** The earliest version that holds s. */
  earliest(s: string): string | null {
    const h = this.#held.get(s);
    if (h === undefined) return null;
    let first = this.#first.get(s) ?? 0;
    while (first < h.length && this.#stringOf(h[first]!) !== s) first++;
    this.#first.set(s, first);
    return first < h.length ? h[first]! : null;
  }

  /** Whether a tombstone or a version but one holding `own` holds s. */
  isUsed(s: string, own: string): boolean {
    return this.buried.has(s) || (this.#holders.get(s) ?? 0) - (own === s ? 1 : 0) > 0;
  }

  /** Whether a string a tombstone or a version but one holding `own` holds starts with "prefix.number.". */
  hasBranch(prefix: string, number: string, own: string): boolean {
    return (this.#branches.get(`${prefix}|${number}`) ?? 0) - (own.startsWith(`${prefix}.${number}.`) ? 1 : 0) > 0;
  }
}

// -----------------------------------------------------------------------------
// The merged state

/** A conflict while merging, by ID in hex. */
interface Found {
  kind: ConflictKind;
  id: string;
}

/**
 * The merged state and its conflicts, computed as `merge` in
 * spec/Amqhora/Merge.lean does, in the steps of SPECIFICATION section 6.
 * Every map is filled in the order of its keys, as the model's lists are.
 */
class MergeResult {
  readonly a: MergeCopy;
  readonly b: MergeCopy;
  /** The copy merged into, holding the data key that opens what either copy sealed. */
  readonly c: Core;

  readonly nodes = new Map<string, MNode>();
  readonly versions = new Map<string, MVersion>();
  readonly tombstones: MTombstone[] = [];
  previews: MPreview[] = [];
  readonly signatures = new Map<string, MSignature>();
  readonly properties = new Map<string, string>();
  readonly nodeProperties = new Map<string, Value>();
  readonly extensions = new Map<string, MExtension>();
  conflicts: Found[] = [];
  /** Content the merged copy no longer keeps. */
  readonly droppedBlobs = new Set<string>();

  /** The versions of each file, from step 6 on. */
  readonly #byFile = new Map<string, MVersion[]>();
  /** Step 2: hard-deleted nodes, and versions with their strings. */
  readonly #deadNodes = new Set<string>();
  readonly #deadVersions = new Map<string, MTombstone>();
  /** The version tombstones of the merged copy, from step 5 on, and their version strings by file. */
  readonly #versionTombstones: MTombstone[] = [];
  readonly buried = new Map<string, Set<string>>();
  /** Every signature of either copy (step 5), and by version. */
  readonly #allSignatures = new Map<string, MSignature>();
  readonly #signaturesOf = new Map<string, MSignature[]>();

  constructor(a: MergeCopy, b: MergeCopy, c: Core) {
    this.a = a;
    this.b = b;
    this.c = c;
  }

  run(): void {
    this.#mergeTombstones();
    this.#mergeNodes();
    this.fixTree();
    this.#mergeVersions();
    this.fixVersionStrings();
    this.#chooseHeads();
    this.conflicts = this.conflicts.filter((x) => this.#isNew(x));
    this.#prune();
    this.#mergePreviews();
    this.#mergeSignatures();
    this.#mergeProperties();
    this.#dropUnusedContent();
    for (const id of [...this.#deadNodes].sort()) this.tombstones.push({ id, node: null, version: null });
    this.tombstones.push(...this.#versionTombstones);
    this.conflicts.sort((x, y) => (x.kind !== y.kind ? (x.kind < y.kind ? -1 : 1) : cmpHex(x.id, y.id)));
  }

  conflict(kind: ConflictKind, id: string): void {
    this.conflicts.push({ kind, id });
  }

  /**
   * Whether x, which steps 4 to 7 found, is new to a, the copy merged into
   * (Merge.isNew): a merge reports only what it changed in a, so merging
   * again reports nothing. Called after step 7, before pruning.
   */
  #isNew(x: Found): boolean {
    switch (x.kind) {
      case "renamed":
      case "cycle":
      case "too_deep":
      case "orphaned": {
        const old = this.a.nodes.get(x.id);
        if (old === undefined) return true;
        const n = this.nodes.get(x.id);
        if (x.kind === "renamed") return n !== undefined && n.name !== old.name;
        return n !== undefined && n.parent !== old.parent;
      }
      case "renumbered":
      case "too_long": {
        const old = this.a.versions.get(x.id);
        if (old === undefined) return true;
        const v = this.versions.get(x.id);
        return v !== undefined && (v.version !== old.version || v.parent !== old.parent);
      }
      case "restored": {
        const old = this.a.versions.get(x.id);
        return old === undefined || old.deletedAt !== null;
      }
      case "branch": {
        const mine = this.a.nodes.get(x.id)?.head ?? null;
        const theirs = this.b.nodes.get(x.id)?.head ?? null;
        const head = this.nodes.get(x.id)?.head ?? null;
        // the merge added the second tip, or made a's head one
        return mine !== head || (theirs !== null && !this.a.versions.has(theirs));
      }
      case "unsigned":
        return true;
    }
  }

  #bury(t: MTombstone): void {
    this.#versionTombstones.push(t);
    let s = this.buried.get(t.node!);
    if (s === undefined) {
      s = new Set();
      this.buried.set(t.node!, s);
    }
    s.add(t.version!);
  }

  /** Step 2: the union of the tombstones; of two strings for one version, the later. */
  #mergeTombstones(): void {
    for (const id of this.a.nodeTombstones) this.#deadNodes.add(id);
    for (const id of this.b.nodeTombstones) this.#deadNodes.add(id);
    for (const id of sortedKeys(this.a.versionTombstones, this.b.versionTombstones)) {
      const x = this.a.versionTombstones.get(id);
      const y = this.b.versionTombstones.get(id);
      this.#deadVersions.set(
        id,
        x === undefined ? y! : y === undefined ? x : laterString(x.version!, y.version!) === x.version ? x : y,
      );
    }
  }

  /** Step 3: the union of the nodes; of two rows, the one changed later. */
  #mergeNodes(): void {
    for (const id of sortedKeys(this.a.nodes, this.b.nodes)) {
      if (this.#deadNodes.has(id)) continue;
      const x = this.a.nodes.get(id);
      const y = this.b.nodes.get(id);
      const n = x === undefined ? { ...y! } : y === undefined ? { ...x } : pickNode(x, y);
      n.head = null;
      this.nodes.set(id, n);
    }
  }

  /** Step 4: orphans, cycles and nodes too deep go to the root; clashing names get suffixes. */
  fixTree(): void {
    this.fixOrphans();
    this.fixCycles();
    this.fixDepth();
    this.fixNames();
  }

  /** A change a merge makes to a node counts as one. */
  modify(n: MNode): MNode {
    n.changeCount = plusOne(n.changeCount);
    return n;
  }

  /** A node whose folder the other copy hard-deleted goes to the root. */
  fixOrphans(): void {
    for (const n of this.nodes.values()) {
      if (n.kind !== "root" && n.parent !== null && !this.nodes.has(n.parent)) {
        this.modify(n).parent = rootHex;
        this.conflict("orphaned", n.id);
      }
    }
  }

  /**
   * Of each cycle, the node changed last goes to the root: the cycles in the
   * order of their first node. Cycles share no node, and moving one node
   * breaks only its own, so they are found in one walk.
   */
  fixCycles(): void {
    const ids = [...this.nodes.keys()];
    const order = new Map(ids.map((id, k) => [id, k]));
    // the walk that reached a node first
    const walkOf = new Map<string, number>();
    const cycles: string[][] = [];
    ids.forEach((start, walk) => {
      let x: string | null = start;
      while (x !== null && this.nodes.has(x) && !walkOf.has(x)) {
        walkOf.set(x, walk);
        x = this.nodes.get(x)!.parent;
      }
      // back at a node of this walk: a cycle through it
      if (x !== null && walkOf.get(x) === walk && this.nodes.has(x)) {
        const cycle = [x];
        for (let y = this.nodes.get(x)!.parent!; y !== x; y = this.nodes.get(y)!.parent!) cycle.push(y);
        cycles.push(cycle);
      }
    });
    const first = (cycle: string[]): number => cycle.reduce((k, i) => Math.min(k, order.get(i)!), ids.length);
    const firsts = new Map(cycles.map((c) => [c, first(c)]));
    cycles.sort((x, y) => firsts.get(x)! - firsts.get(y)!);
    for (const cycle of cycles) {
      const mover = this.changedLast(cycle);
      this.modify(this.nodes.get(mover)!).parent = rootHex;
      this.conflict("cycle", mover);
    }
  }

  changedLast(ids: string[]): string {
    let best = ids[0]!;
    for (const y of ids.slice(1)) {
      if (later(this.nodes.get(y)!.changedAt, y, this.nodes.get(best)!.changedAt, best)) best = y;
    }
    return best;
  }

  /**
   * Of a path deeper than the limit, the node changed last that is not in
   * the root goes to the root, until no path is deeper: the nodes in order,
   * the first one too deep first (see DepthIndex).
   */
  fixDepth(): void {
    const ids = [...this.nodes.keys()];
    const index = new Map(ids.map((id, k) => [id, k]));
    const n = ids.length;
    const parent = new Int32Array(n);
    const base = new Int32Array(n);
    for (let k = 0; k < n; k++) {
      const p = this.nodes.get(ids[k]!)!.parent;
      const i = p === null ? undefined : index.get(p);
      parent[k] = i ?? -1;
      // a missing parent counts as an ancestor
      base[k] = p !== null && i === undefined ? 1 : 0;
    }
    // the order of change: by time, then by ID, which is the index
    const order = Array.from({ length: n }, (_, k) => k).sort(
      (x, y) => cmpBig(this.nodes.get(ids[x]!)!.changedAt, this.nodes.get(ids[y]!)!.changedAt) || x - y,
    );
    const rank = new Int32Array(n);
    order.forEach((k, r) => (rank[k] = r));
    for (const k of DepthIndex.moves(parent, base, rank)) {
      const mover = ids[k]!;
      this.modify(this.nodes.get(mover)!).parent = rootHex;
      this.conflict("too_deep", mover);
    }
  }

  /** Of live nodes with the same name in a folder, all but the one changed first get the first free suffix. */
  fixNames(): void {
    const nodes = this.nodes;
    const byChange = [...nodes.values()]
      .filter((n) => n.kind !== "root" && n.deletedAt === null)
      .map((n) => n.id)
      .sort((x, y) => compareKeys(nodes.get(x)!.changedAt, x, nodes.get(y)!.changedAt, y));
    const keyOf = (parent: string | null, name: string): string => `${parent ?? "-"}\u0000${name}`;
    // the live names of each folder
    const named = new Map<string, Set<string>>();
    const add = (key: string, id: string): void => {
      let s = named.get(key);
      if (s === undefined) {
        s = new Set();
        named.set(key, s);
      }
      s.add(id);
    };
    for (const n of nodes.values()) if (n.deletedAt === null) add(keyOf(n.parent, n.name), n.id);
    const taken = (key: string, except: string): boolean => {
      for (const i of named.get(key) ?? []) if (i !== except) return true;
      return false;
    };
    // per folder and name, the first suffix that may be free: a name that is
    // taken stays taken, so the search goes on where it stopped
    const nextSuffix = new Map<string, number>();
    for (const id of byChange) {
      const n = nodes.get(id)!;
      const key = keyOf(n.parent, n.name);
      let clash = false;
      for (const i of named.get(key)!) {
        if (i !== n.id && later(n.changedAt, n.id, nodes.get(i)!.changedAt, i)) {
          clash = true;
          break;
        }
      }
      if (!clash) continue;
      let k = nextSuffix.get(key) ?? 2;
      while (k < nodes.size + 4 && taken(keyOf(n.parent, suffixed(n.name, k)), n.id)) k++;
      nextSuffix.set(key, k);
      named.get(key)!.delete(n.id);
      this.modify(n).name = suffixed(n.name, k);
      add(keyOf(n.parent, n.name), n.id);
      this.conflict("renamed", n.id);
    }
  }

  /** What a signature of v covers, as signed bytes. */
  #payload(v: MVersion): Uint8Array {
    const p: Version = {
      id: Id.parse(v.id),
      file: Id.parse(v.node),
      parent: v.parent === null ? null : Id.parse(v.parent),
      label: v.version,
      hash: v.hash,
      size: v.size,
      mediaType: v.mediaType,
      comment: v.comment,
      createdBy: v.createdBy,
      createdAt: Number(v.createdAt),
      deletedAt: v.deletedAt === null ? null : Number(v.deletedAt),
      sealed: v.sealed,
    };
    return versionPayload(this.c, p);
  }

  /** Step 5: the union of the versions, without those of hard-deleted files; parents follow what either copy pruned. */
  #mergeVersions(): void {
    const { a, b } = this;
    // every row counts, also both of a signature in both copies: which one stays depends on the merged version
    const signatureIds = sortedKeys(a.signatures, b.signatures);
    for (const id of signatureIds) {
      for (const g of [a.signatures.get(id), b.signatures.get(id)]) {
        if (g === undefined || g.version === null) continue;
        const list = this.#signaturesOf.get(g.version);
        if (list === undefined) this.#signaturesOf.set(g.version, [g]);
        else list.push(g);
      }
    }
    const covered = (v: MVersion): boolean => {
      const list = this.#signaturesOf.get(v.id);
      if (list === undefined) return false;
      const payload = this.#payload(v);
      return list.some((g) => sameBytes(g.payload, payload));
    };
    const rows: MVersion[] = [];
    for (const id of sortedKeys(a.versions, b.versions)) {
      const x = a.versions.get(id);
      const y = b.versions.get(id);
      const v = x === undefined ? { ...y! } : y === undefined ? { ...x } : pickVersion(x, y, covered);
      if (!this.#deadVersions.has(id)) rows.push(v);
    }
    const merged = new Map(rows.map((v) => [v.id, v]));
    for (const id of signatureIds) {
      const x = a.signatures.get(id);
      const y = b.signatures.get(id);
      this.#allSignatures.set(id, x === undefined ? y! : y === undefined ? x : this.#pickSignature(x, y, merged));
    }
    // the kept versions with their creation times
    const live = new Map<string, bigint>();
    const kept: MVersion[] = [];
    for (const v of rows) {
      if (!this.nodes.has(v.node)) continue;
      kept.push(v);
      live.set(v.id, v.createdAt);
    }
    const resolve = this.#parentResolver(live, a.versions.size + b.versions.size + 1);
    for (const v of kept) {
      let best: string | null = null;
      for (const r of [a.versions.get(v.id), b.versions.get(v.id)]) {
        if (r === undefined) continue;
        const p = resolve(r.parent);
        if (p !== null && (best === null || later(live.get(p)!, p, live.get(best)!, best))) best = p;
      }
      v.parent = best;
      this.versions.set(v.id, v);
    }
    for (const id of [...this.#deadVersions.keys()].sort()) this.#bury(this.#deadVersions.get(id)!);
    for (const v of rows) {
      if (!this.nodes.has(v.node)) this.#bury({ id: v.id, node: v.node, version: v.version });
    }
  }

  /**
   * The nearest of a parent and its ancestors in either copy that `live`
   * has; of two, the later. A walk of at most `fuel` steps, memoised, with
   * its own stack: a chain of pruned versions may be long.
   */
  #parentResolver(live: Map<string, bigint>, fuel: number): (p: string | null) => string | null {
    const { a, b } = this;
    const memo = new Map<string, string | null>();
    const createdOf = (i: string): bigint => (a.versions.get(i) ?? b.versions.get(i))?.createdAt ?? 0n;
    const better = (q: string | null, best: string | null): string | null =>
      q !== null && (best === null || later(createdOf(q), q, createdOf(best), best)) ? q : best;
    interface Frame {
      p: string;
      fuel: number;
      rows: MVersion[];
      i: number;
      best: string | null;
    }
    const frame = (p: string, f: number): Frame => ({
      p,
      fuel: f,
      rows: [a.versions.get(p), b.versions.get(p)].filter((r) => r !== undefined),
      i: 0,
      best: null,
    });
    // what a call gives without walking further, or undefined if it must walk
    const quick = (p: string | null, f: number): string | null | undefined => {
      if (f === 0 || p === null) return null;
      if (live.has(p)) return p;
      return memo.get(p);
    };
    return (p0) => {
      const known = quick(p0, fuel);
      if (known !== undefined) return known;
      const stack = [frame(p0!, fuel)];
      let result: string | null = null;
      let returning = false;
      while (stack.length > 0) {
        const f = stack[stack.length - 1]!;
        if (returning) {
          f.best = better(result, f.best);
          returning = false;
        }
        if (f.i < f.rows.length) {
          const q = f.rows[f.i++]!.parent;
          const r = quick(q, f.fuel - 1);
          if (r === undefined) {
            stack.push(frame(q!, f.fuel - 1));
            continue;
          }
          f.best = better(r, f.best);
          continue;
        }
        memo.set(f.p, f.best);
        result = f.best;
        returning = true;
        stack.pop();
      }
      return result;
    };
  }

  /** The versions above p, at most as many as there are. */
  #versionAncestors(p: string | null): Set<string> {
    const out = new Set<string>();
    for (let fuel = this.versions.size; fuel > 0 && p !== null; fuel--) {
      out.add(p);
      const v = this.versions.get(p);
      if (v === undefined) break;
      p = v.parent;
    }
    return out;
  }

  /** Step 6: a version whose string is taken, or that no longer descends from its parent's, gets a new one. */
  fixVersionStrings(): void {
    const versions = this.versions;
    for (const v of versions.values()) {
      const own = this.#byFile.get(v.node);
      if (own === undefined) this.#byFile.set(v.node, [v]);
      else own.push(v);
    }
    // parents before their children (device clocks may disagree), then the earliest
    const depth = this.#versionDepths();
    const order = [...versions.values()].sort(
      (x, y) => depth.get(x.id)! - depth.get(y.id)! || compareKeys(x.createdAt, x.id, y.createdAt, y.id),
    );
    // the strings of each file, and the children of each version within its file
    const files = new Map<string, FileStrings>();
    const children = new Map<string, number>();
    const childKey = (node: string, p: string): string => node + p;
    const count = (key: string, by: number): void => {
      children.set(key, (children.get(key) ?? 0) + by);
    };
    for (const [node, own] of this.#byFile) {
      const f = new FileStrings(
        (id) => versions.get(id)!.version,
        (x, y) => compareKeys(versions.get(x)!.createdAt, x, versions.get(y)!.createdAt, y),
      );
      files.set(node, f);
      for (const v of own) {
        f.hold(v.version, v.id);
        if (v.parent !== null) count(childKey(node, v.parent), 1);
      }
      for (const s of this.buried.get(node) ?? []) f.bury(s);
      f.sortHolders();
    }
    for (const v of order) {
      const f = files.get(v.node)!;
      // an earlier version holds the string, or a tombstone does
      const taken = f.buried.has(v.version) || f.earliest(v.version) !== v.id;
      const parentString = v.parent === null ? null : (versions.get(v.parent)?.version ?? null);
      if (!taken && descendsFrom(parentString, v.version)) continue;
      const [parent, renumbered, long] = this.#renumber(v, f, (p) => children.get(childKey(v.node, p)) ?? 0);
      f.release(v.version);
      v.version = renumbered;
      f.hold(renumbered, v.id);
      if (parent !== v.parent) {
        if (v.parent !== null) count(childKey(v.node, v.parent), -1);
        if (parent !== null) count(childKey(v.node, parent), 1);
        v.parent = parent;
      }
      this.conflict(long ? "too_long" : "renumbered", v.id);
    }
  }

  /**
   * The depth of every version: the number of versions above it (a parent
   * that is gone counts as one level), at most the number of versions; each
   * version is walked once.
   */
  #versionDepths(): Map<string, number> {
    const limit = this.versions.size;
    const depth = new Map<string, number>();
    for (const start of this.versions.keys()) {
      if (depth.has(start)) continue;
      // the chain up to a known depth, the top, a parent that is gone or a cycle
      const chain: string[] = [];
      const onChain = new Set<string>();
      let x = start;
      let base: number;
      for (;;) {
        const known = depth.get(x);
        if (known !== undefined) {
          base = known;
          break;
        }
        if (onChain.has(x)) {
          // a cycle: every walk from here runs out of fuel
          base = limit;
          for (const id of chain) depth.set(id, limit);
          chain.length = 0;
          break;
        }
        onChain.add(x);
        chain.push(x);
        const p = this.versions.get(x)!.parent;
        if (p === null) {
          base = -1;
          break;
        }
        if (!this.versions.has(p)) {
          base = 0;
          break;
        }
        x = p;
      }
      let d = base;
      for (let i = chain.length - 1; i >= 0; i--) {
        d = Math.min(limit, d + 1);
        depth.set(chain[i]!, d);
      }
    }
    return depth;
  }

  /**
   * How a merge renumbers v (Merge.renumber): its new parent, its new
   * string, and whether the branch rule gave one longer than 255 bytes
   * (`too_long`). The branch rule: the parent's incremented if free and the
   * parent has no other child, else the first free branch. If that is too
   * long: the first free string after the parent's at its level, then after
   * its parent's, and so on; the version where one fits becomes the parent.
   * If none does, the version loses its parent and takes the first free
   * number. Numbers are digit strings: they can have 255 digits.
   */
  #renumber(v: MVersion, f: FileStrings, childrenOf: (p: string) => number): [string | null, string, boolean] {
    // the first free number; one of the first used + 1 is free
    const top = (): string => {
      for (let n = 1; ; n++) if (!f.isUsed(String(n), v.version)) return String(n);
    };
    const p = v.parent === null || v.parent === v.id ? undefined : this.versions.get(v.parent);
    if (p === undefined) return [null, top(), false];
    const w = this.#branchString(p, f, childrenOf(p.id) >= 2, v.version);
    if (w.length <= maxVersionBytes) return [p.id, w, false];
    const seen = new Set<string>();
    for (let q: MVersion | undefined = p; q !== undefined && q.id !== v.id && !seen.has(q.id);) {
      seen.add(q.id);
      // the first free string after q's at its level; later ones are never shorter
      let x = incrementLabel(q.version);
      while (f.isUsed(x, v.version)) x = incrementLabel(x);
      if (x.length <= maxVersionBytes) return [q.id, x, true];
      q = q.parent === null ? undefined : this.versions.get(q.parent);
    }
    return [null, top(), true];
  }

  /**
   * The branch rule (nextVersion) for a child of p: p's string incremented
   * if free and p has no other child, else the first free branch. `own` is
   * the child's current string, which does not count as used.
   */
  #branchString(p: MVersion, f: FileStrings, hasChild: boolean, own: string): string {
    const inc = incrementLabel(p.version);
    if (!hasChild && !f.isUsed(inc, own)) return inc;
    let b = 1;
    while (f.hasBranch(p.version, String(b), own)) b++;
    return `${p.version}.${b}.1`;
  }

  /** Step 7: the head of the copy that changed the file later, if it is still there and not in the trash. */
  #chooseHeads(): void {
    for (const n of this.nodes.values()) {
      if (n.kind !== "file") continue;
      const own = this.#byFile.get(n.id) ?? [];
      const ownById = new Map(own.map((v) => [v.id, v]));
      const alive = (i: string): boolean => ownById.get(i)?.deletedAt === null;
      const heads: { updated: bigint; created: bigint; head: string }[] = [];
      for (const r of [this.a.nodes.get(n.id), this.b.nodes.get(n.id)]) {
        if (r !== undefined && r.head !== null && ownById.has(r.head)) {
          heads.push({ updated: r.updatedAt, created: this.versions.get(r.head)!.createdAt, head: r.head });
        }
      }
      heads.sort((x, y) =>
        x.updated !== y.updated ? cmpBig(y.updated, x.updated) : compareKeys(y.created, y.head, x.created, x.head),
      );
      const ranked = heads.map((h) => h.head);
      const latestOf = (vs: MVersion[]): string | null =>
        vs.length === 0 ? null : vs.reduce((x, y) => (later(x.createdAt, x.id, y.createdAt, y.id) ? x : y)).id;
      const choice =
        ranked.find(alive) ?? latestOf(own.filter((v) => v.deletedAt === null)) ?? ranked[0] ?? latestOf(own);
      const distinct = [...new Set(ranked)];
      if (distinct.length === 2) {
        const [x, y] = distinct as [string, string];
        if (
          !this.#versionAncestors(this.versions.get(x)!.parent).has(y) &&
          !this.#versionAncestors(this.versions.get(y)!.parent).has(x)
        ) {
          this.conflict("branch", n.id);
        }
      }
      n.head = choice;
      if (choice !== null && !alive(choice)) {
        this.versions.get(choice)!.deletedAt = null;
        this.conflict("restored", choice);
      }
    }
  }

  /** Step 8: pruning again, for every writable file. */
  #prune(): void {
    const signed = new Set<string>();
    for (const [id, g] of this.#allSignatures) {
      this.signatures.set(id, g);
      if (g.version !== null) signed.add(g.version);
    }
    for (const n of this.nodes.values()) {
      if (n.kind === "file" && n.writable) this.removeVersions(n.id, this.pruned(n, signed), signed);
    }
  }

  /**
   * The versions of n that pruning removes (State.pruned); signed versions
   * stay. The next live version above each one is found once, and the walks
   * that keep versions stop where an earlier one kept more.
   */
  pruned(n: MNode, signed: Set<string>): string[] {
    if (n.keep === null) return [];
    const versions = this.versions;
    // no walk is longer than the versions there are, whatever keep says
    const k = n.keep <= 0n ? 0 : n.keep >= BigInt(versions.size) ? versions.size : Number(n.keep);
    const live = (this.#byFile.get(n.id) ?? []).filter((v) => v.deletedAt === null);
    // the next live version from p up (a parent may be in another file)
    const skipDeleted = new SkipWalk(
      (id) => versions.get(id)?.parent ?? null,
      (id) => {
        const v = versions.get(id);
        return v !== undefined && v.deletedAt !== null;
      },
      versions.size,
    );
    const memo = new Map<string, string | null>();
    const up = (x: string): string | null => {
      const known = memo.get(x);
      if (known !== undefined) return known;
      // a missing version, or a cycle in the trash, ends the walk
      const above = skipDeleted.end(versions.get(x)?.parent ?? null);
      const v = above === null ? undefined : versions.get(above);
      const result = v !== undefined && v.deletedAt === null ? above : null;
      memo.set(x, result);
      return result;
    };
    // every live version above a live one of the file
    const below = new Set<string>();
    for (const w of live) {
      for (let x = up(w.id); x !== null && !below.has(x); x = up(x)) below.add(x);
    }
    const kept = new Set<string>();
    const budgets = new Budgets();
    for (const anchor of live) {
      if (below.has(anchor.id) && n.head !== anchor.id) continue;
      kept.add(anchor.id);
      budgets.walk(up(anchor.id), k, up, (x) => kept.add(x));
    }
    return live.filter((v) => !kept.has(v.id) && !signed.has(v.id)).map((v) => v.id);
  }

  /** State.removeVersions: tombstones, parents move up, signatures go. */
  removeVersions(file: string, gone: string[], signed: Set<string>): void {
    if (gone.length === 0) return;
    const own = this.#byFile.get(file)!;
    const out = new Set(gone);
    const before = new Map(own.map((v) => [v.id, v.parent]));
    const surviving = new SkipWalk(
      (id) => before.get(id) ?? null,
      (id) => out.has(id),
      before.size,
    );
    const remaining = own.filter((v) => !out.has(v.id));
    const parents = remaining.map((v) => surviving.end(v.parent));
    for (const id of gone) {
      const v = this.versions.get(id)!;
      this.versions.delete(id);
      this.#bury({ id, node: v.node, version: v.version });
    }
    this.#byFile.set(file, remaining);
    remaining.forEach((v, i) => (v.parent = parents[i]!));
    if (gone.some((id) => signed.has(id))) {
      for (const [id, g] of [...this.signatures]) {
        if (g.version !== null && out.has(g.version)) this.signatures.delete(id);
      }
    }
  }

  /** Step 9, previews: of two, the newer, then the sealed one, then the larger image; previews of sealed content are sealed. */
  #mergePreviews(): void {
    const { a, b } = this;
    const keys = new Map<string, [string, bigint]>();
    for (const p of [...a.previews.values(), ...b.previews.values()])
      keys.set(previewKey(p.node, p.maxPx), [p.node, p.maxPx]);
    const sorted = [...keys].sort(([, x], [, y]) => cmpHex(x[0], y[0]) || cmpBig(x[1], y[1]));
    const sealedNodes = new Set<string>();
    for (const v of this.versions.values()) if (v.sealed) sealedNodes.add(v.node);
    for (const [key] of sorted) {
      const x = a.previews.get(key);
      const y = b.previews.get(key);
      let p = x === undefined ? y! : y === undefined ? x : pickPreview(x, y);
      if (!this.nodes.has(p.node)) continue;
      if (sealedNodes.has(p.node) && !p.sealed) p = { ...p, sealed: true };
      this.previews.push(p);
    }
  }

  /** Step 9, signatures: those of versions that are gone go too; those whose payload no longer matches are removed (`unsigned`). */
  #mergeSignatures(): void {
    for (const [id, g] of [...this.signatures]) {
      if (g.version === null) continue;
      const v = this.versions.get(g.version);
      if (v === undefined) {
        this.signatures.delete(id);
      } else if (!sameBytes(this.#payload(v), g.payload)) {
        this.signatures.delete(id);
        // only what this merge changed in a (isNew)
        if (this.a.signatures.has(id)) this.conflict("unsigned", id);
      }
    }
  }

  /**
   * Step 9, app properties of the container and of every node that stays:
   * the union; of two values, the larger. The register of extension tables:
   * the union; of two entries of a name, the later.
   */
  #mergeProperties(): void {
    const { a, b } = this;
    for (const [k, x] of a.properties) this.properties.set(k, x);
    for (const [k, y] of b.properties) {
      const x = this.properties.get(k);
      if (x === undefined || cmpStr(x, y) < 0) this.properties.set(k, y);
    }
    for (const [k, x] of a.nodeProperties) if (this.nodes.has(k.slice(0, 32))) this.nodeProperties.set(k, x);
    for (const [k, y] of b.nodeProperties) {
      if (!this.nodes.has(k.slice(0, 32))) continue;
      if (!this.nodeProperties.has(k) || cmpValue(this.nodeProperties.get(k)!, y) < 0) this.nodeProperties.set(k, y);
    }
    // the register: per name, the later entry; a removal is not merged
    for (const [name, x] of a.extensions) this.extensions.set(name, x);
    for (const [name, y] of b.extensions) {
      const x = this.extensions.get(name);
      if (x === undefined || laterExtension(y, x)) this.extensions.set(name, y);
    }
  }

  /** Step 9, content: only what a merged version uses stays, so plain content that one copy sealed goes. */
  #dropUnusedContent(): void {
    const used = new Set<string>();
    for (const v of this.versions.values()) used.add(v.hash);
    for (const side of [this.a, this.b]) for (const h of side.blobs.keys()) if (!used.has(h)) this.droppedBlobs.add(h);
  }

  /**
   * Of two rows of one signature: the one whose payload is that of its
   * version as merged, if only one is; else the larger by payload,
   * signature, public key, signer (NULL first) and time; if they are equal
   * in all of these, x, the row of the copy merged into.
   */
  #pickSignature(x: MSignature, y: MSignature, merged: Map<string, MVersion>): MSignature {
    const matches = (g: MSignature): boolean => {
      const v = g.version === null ? undefined : merged.get(g.version);
      return v !== undefined && sameBytes(g.payload, this.#payload(v));
    };
    const mx = matches(x);
    const my = matches(y);
    if (mx !== my) return mx ? x : y;
    const r =
      cmpBytes(x.payload, y.payload) ||
      cmpBytes(x.signature, y.signature) ||
      cmpOptBytes(x.publicKey, y.publicKey) ||
      cmpOptBytes(x.signer, y.signer) ||
      cmpBig(x.createdAt, y.createdAt);
    return r < 0 ? y : x;
  }
}

/** The keys of the maps, sorted. */
function sortedKeys(x: Map<string, unknown>, y: Map<string, unknown>): string[] {
  return [...new Set([...x.keys(), ...y.keys()])].sort();
}

// -----------------------------------------------------------------------------
// The depth fix

/**
 * The tree before the depth fix moves anything, for the depth fix in
 * logarithmic time per move. The node to move for a node too deep is the
 * one changed last on its path below the nearest moved node, a path maximum,
 * which binary lifting finds; the nearest moved node is the deepest one
 * whose subtree, a range of the nodes in depth-first order, holds the node,
 * which a segment tree over that order finds.
 */
class DepthIndex {
  readonly depth: Int32Array;
  readonly enter: Int32Array;
  readonly leave: Int32Array;
  /** Position in the order of change, then of ID. */
  readonly rank: Int32Array;
  /** up[k][i]: the node 2^k above i, or -1; best[k][i]: the one changed last of i and the 2^k - 1 above it. */
  readonly up: Int32Array[] = [];
  readonly best: Int32Array[] = [];
  /** Per segment of positions, the deepest moved node whose subtree holds them all, or -1. */
  moved = new Int32Array(0);
  size = 1;

  constructor(depth: Int32Array, enter: Int32Array, leave: Int32Array, rank: Int32Array) {
    this.depth = depth;
    this.enter = enter;
    this.leave = leave;
    this.rank = rank;
  }

  /**
   * The moves of the depth fix in order, for an acyclic tree: each node's
   * parent (or -1), its depth if it has none (1 below a missing parent), and
   * its rank in the order of change.
   */
  static moves(parent: Int32Array, base: Int32Array, rank: Int32Array): number[] {
    const n = parent.length;
    // depth-first order, from every node without a parent
    const depth = Int32Array.from(base);
    const enter = new Int32Array(n);
    const leave = new Int32Array(n);
    const first = new Int32Array(n).fill(-1);
    const next = new Int32Array(n).fill(-1);
    for (let i = n - 1; i >= 0; i--) {
      const p = parent[i]!;
      if (p >= 0) {
        next[i] = first[p]!;
        first[p] = i;
      }
    }
    let deepest = 0;
    let pos = 0;
    const stack = new Int32Array(n);
    for (let r = 0; r < n; r++) {
      if (parent[r]! >= 0) continue;
      deepest = Math.max(deepest, depth[r]!);
      enter[r] = pos++;
      let top = 0;
      stack[top++] = r;
      while (top > 0) {
        const x = stack[top - 1]!;
        const c = first[x]!;
        if (c < 0) {
          leave[x] = pos;
          top--;
          continue;
        }
        first[x] = next[c]!;
        depth[c] = depth[x]! + 1;
        deepest = Math.max(deepest, depth[c]!);
        enter[c] = pos++;
        stack[top++] = c;
      }
    }
    if (deepest <= maxDepth) return [];
    const t = new DepthIndex(depth, enter, leave, rank);
    t.up.push(parent);
    t.best.push(Int32Array.from({ length: n }, (_, i) => i));
    for (let k = 1; 1 << k <= deepest; k++) {
      const pu = t.up[k - 1]!;
      const pb = t.best[k - 1]!;
      const u = new Int32Array(n).fill(-1);
      const b = Int32Array.from(pb);
      for (let i = 0; i < n; i++) {
        const mid = pu[i]!;
        if (mid >= 0) {
          u[i] = pu[mid]!;
          b[i] = t.#later(pb[i]!, pb[mid]!);
        }
      }
      t.up.push(u);
      t.best.push(b);
    }
    while (t.size < n) t.size *= 2;
    t.moved = new Int32Array(2 * t.size).fill(-1);
    const moves: number[] = [];
    for (let x = 0; x < n; x++) {
      const d = depth[x]!;
      // the path of x: x and the nodes above it at depth `top` or deeper
      const c = t.#nearestMoved(x);
      let now = c >= 0 ? d - depth[c]! + 1 : d;
      let top = c >= 0 ? depth[c]! + 1 : 2;
      while (now > maxDepth) {
        const y = t.#pathBest(x, d + 1 - top);
        moves.push(y);
        t.#markMoved(y);
        now = d - depth[y]! + 1;
        top = depth[y]! + 1;
      }
    }
    return moves;
  }

  /** Of two nodes, the one changed last. */
  #later(x: number, y: number): number {
    return this.rank[y]! > this.rank[x]! ? y : x;
  }

  /** The node changed last of x and the count - 1 nodes above it. */
  #pathBest(x: number, count: number): number {
    let result = x;
    for (let k = 0; count > 0; k++, count >>= 1) {
      if ((count & 1) === 1) {
        result = this.#later(result, this.best[k]![x]!);
        x = this.up[k]![x]!;
      }
    }
    return result;
  }

  #markMoved(y: number): void {
    for (let l = this.enter[y]! + this.size, r = this.leave[y]! + this.size; l < r; l >>= 1, r >>= 1) {
      if ((l & 1) === 1) this.#deeper(l++, y);
      if ((r & 1) === 1) this.#deeper(--r, y);
    }
  }

  #deeper(slot: number, y: number): void {
    const c = this.moved[slot]!;
    if (c < 0 || this.depth[y]! > this.depth[c]!) this.moved[slot] = y;
  }

  /** The deepest moved node of x and those above it, or -1. */
  #nearestMoved(x: number): number {
    let result = -1;
    for (let slot = this.enter[x]! + this.size; slot > 0; slot >>= 1) {
      const c = this.moved[slot]!;
      if (c >= 0 && (result < 0 || this.depth[c]! > this.depth[result]!)) result = c;
    }
    return result;
  }
}

// -----------------------------------------------------------------------------
// The operation

interface MergePlan {
  a: MergeCopy;
  b: MergeCopy;
  m: MergeResult;
  /** The SQL of the guards, to put them back. */
  guards: string[];
}

/**
 * merge: merges other, another copy of this container, into c, in one
 * transaction, and returns the conflicts it fixed that changed c, sorted by
 * kind and ID. other does not change; it is read in one read transaction
 * that lasts the whole merge. Order of the checks: SPECIFICATION 3.3, merge.
 * Afterwards c is unlocked if either copy was: it takes other's key if
 * needed, and drops it again if the merge fails.
 */
export function merge(c: Core, other: Core): Conflict[] {
  c.enter();
  other.enter();
  if (other === c) return [];
  const saved: { key: DataKey | null; armed: boolean } = { key: null, armed: false };
  try {
    const found = c.transaction(true, () => {
      saved.key = c.key; // once the transaction has dropped a stale one
      saved.armed = true;
      // one snapshot of other for the checks and the writes; it ends before c commits
      return other.transaction(false, () => {
        const plan = checkMerge(c, other);
        try {
          applyMerge(c, plan, other);
        } catch (e) {
          // c passed its CHECK constraints when it was opened to write, so a
          // value that breaks one came from other, opened read-only (R10)
          if (isCheckFailure(e)) fail("CORRUPT", "the other copy holds a value outside the schema's domain", e);
          throw e;
        }
        return plan.m.conflicts;
      });
    });
    return found.map((x) => ({ kind: x.kind, id: Id.parse(x.id) }));
  } catch (e) {
    if (saved.armed && c.key !== saved.key) {
      c.key?.wipe();
      c.key = saved.key;
    }
    throw e;
  }
}

/** The checks of merge, then both copies loaded and merged in memory. */
function checkMerge(c: Core, other: Core): MergePlan {
  ensure(
    c.info.containerId.equals(other.info.containerId),
    "OTHER_CONTAINER",
    "the copies belong to different containers",
  );
  for (const x of [c, other]) {
    // the node with the root's ID: there, no tombstone, of type root, no parent (State.rootSound)
    ensure(
      x.db.flag(
        "SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?1 AND type = 'root' AND parent_id IS NULL) " +
          "AND NOT EXISTS (SELECT 1 FROM tombstones WHERE id = ?1 AND kind = 'node')",
        Id.root.raw,
      ),
      "CORRUPT",
      "the root of a copy is damaged",
    );
  }
  const keyIdOf = (x: Core): Uint8Array | null =>
    (x.db.value("SELECT key_id FROM encryption_keys LIMIT 1") as Uint8Array | undefined) ?? null;
  const mine = keyIdOf(c);
  const theirs = keyIdOf(other);
  ensure(
    mine === null || theirs === null || sameBytes(mine, theirs),
    "WRONG_KEY",
    "the copies have different data keys",
  );
  const key = c.key ?? other.key;
  ensure((mine === null && theirs === null) || key !== null, "LOCKED", "both copies are locked");
  if (c.key === null && key !== null) c.key = new DataKey(Uint8Array.from(key.id), Uint8Array.from(key.key));
  // c's key opens what is sealed in either copy
  const a = loadCopy(c, c.key);
  const b = loadCopy(other, c.key);
  mergeHooks.loaded?.();
  const m = new MergeResult(a, b, c);
  m.run();
  checkChunks(m, a, b, other);
  const saved = c.db
    .all(
      `SELECT sql FROM sqlite_schema WHERE type = 'trigger' AND name IN (${guards.map(() => "?").join(", ")})`,
      ...guards,
    )
    .map((r) => String(r.sql));
  ensure(
    saved.length === guards.length,
    "CORRUPT",
    `${guards.length - saved.length} of the ${guards.length} triggers a merge suspends are missing`,
  );
  return { a, b, m, guards: saved };
}

/** For tests only: called once both copies are loaded. */
export const mergeHooks: { loaded?: () => void } = {};

/**
 * CORRUPT unless every blob the merge copies from other has all its chunks,
 * intact as far as can be told without opening them: seq 0, 1, 2, … without
 * gaps, whose sizes add up to the blob's, and, for a blob stored without
 * compression, each chunk's data as long as its size (plus the sealing's
 * overhead if sealed).
 */
function checkChunks(m: MergeResult, a: MergeCopy, b: MergeCopy, other: Core): void {
  for (const hash of [...b.blobs.keys()].sort()) {
    const blob = b.blobs.get(hash)!;
    if (a.blobs.has(hash) || m.droppedBlobs.has(hash)) continue;
    // -1: the length of compressed data says nothing
    const overhead = blob.compression !== null ? -1 : blob.sealed ? sealedOverhead : 0;
    const r = other.db.getBig(
      "SELECT count(*) AS n, coalesce(sum(size), 0) AS total, coalesce(max(seq), -1) AS last, " +
        "coalesce(sum(?1 >= 0 AND length(data) != size + ?1), 0) AS wrong FROM blob_chunks WHERE blob_hash = ?2",
      overhead,
      unhex(hash),
    )!;
    ensure(
      r.total === blob.size && r.last === (r.n as bigint) - 1n && r.wrong === 0n,
      "CORRUPT",
      `the chunks of ${hash} are incomplete or damaged in the other copy`,
    );
  }
}

// -----------------------------------------------------------------------------
// Writing the merged state

/** Writes the plan over c (a), only what differs; new content comes from other (b). */
function applyMerge(c: Core, p: MergePlan, other: Core): void {
  const { m, a, b } = p;
  const db = c.db;
  for (const g of guards) db.exec(`DROP TRIGGER IF EXISTS ${g}`);
  writeContent(c, m, a, b, other); // first: versions refer to it
  writeNodes(c, m, a);
  writeNodeProperties(c, m, a);
  writeVersions(c, m, a);
  for (const hash of [...m.droppedBlobs].sort()) {
    if (a.blobs.has(hash)) db.run("DELETE FROM blobs WHERE hash = ?", unhex(hash));
  }
  writePreviews(c, m, a);
  writeSignatures(c, m, a);
  for (const [k, v] of m.properties) {
    if (a.properties.get(k) === v) continue;
    db.run("INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)", k, v);
  }
  for (const [name, e] of m.extensions) {
    const x = a.extensions.get(name);
    if (x !== undefined && sameExtension(x, e)) continue;
    db.run(
      "INSERT OR REPLACE INTO extension_tables (name, purpose, owner, changed_at) VALUES (?, ?, ?, ?)",
      name,
      e.purpose,
      e.owner,
      e.changedAt,
    );
  }
  for (const id of [...b.keys.keys()].sort()) {
    const k = b.keys.get(id)!;
    const mine = a.keys.get(id);
    if (mine !== undefined) {
      // the same wrapping: the larger label by bytes wins (no label first), the same in both directions
      if (cmpOptBytes(k.label, mine.label) > 0) {
        db.run("UPDATE encryption_keys SET label = CAST(? AS TEXT) WHERE id = ?", k.label, k.id);
      }
      continue;
    }
    db.run(
      "INSERT INTO encryption_keys (id, key_id, kdf, kdf_params, wrapped_key, label, created_at) " +
        "VALUES (?, ?, ?, CAST(? AS TEXT), ?, CAST(? AS TEXT), ?)",
      k.id,
      k.keyId,
      k.kdf,
      k.kdfParams,
      k.wrapped,
      k.label,
      k.createdAt,
    );
  }
  writeTombstones(c, m, a);
  for (const sql of p.guards) db.exec(sql);
}

/** Step 9, content: what only b has, copied one chunk at a time and as stored (sealed, and with its compression). */
function writeContent(c: Core, m: MergeResult, a: MergeCopy, b: MergeCopy, other: Core): void {
  for (const hash of [...b.blobs.keys()].sort()) {
    const blob = b.blobs.get(hash)!;
    if (a.blobs.has(hash) || m.droppedBlobs.has(hash)) continue;
    const h = unhex(hash);
    c.db.run(
      "INSERT INTO blobs (hash, size, compression, encryption) VALUES (?, ?, ?, ?)",
      h,
      blob.size,
      blob.compression,
      blob.sealed ? "xchacha20poly1305" : null,
    );
    for (const r of other.db.iterate("SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", h)) {
      c.db.run("INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)", h, r.seq!, r.size!, r.data!);
    }
  }
}

/**
 * Steps 3 and 4: nodes. What moves, is renamed, changes its trash state or
 * goes is first taken out of the unique names (deleted_at -1, with the
 * guards off), so no step trips over them.
 */
function writeNodes(c: Core, m: MergeResult, a: MergeCopy): void {
  const db = c.db;
  for (const n of a.nodes.values()) {
    if (n.kind === "root") continue;
    const f = m.nodes.get(n.id);
    if (
      f === undefined ||
      f.parent !== n.parent ||
      f.name !== n.name ||
      f.deletedAt !== n.deletedAt ||
      f.sealed !== n.sealed
    ) {
      // out of the unique names until its final row is written
      db.run("UPDATE nodes SET deleted_at = -1 WHERE id = ?", unhex(n.id));
    }
  }
  // the merged tree is acyclic: depths from the top down, parents before children
  const depth = new Map<string, number>();
  const depthOf = (id: string): number => {
    const chain: string[] = [];
    let x: string | null = id;
    let d = -1;
    while (x !== null) {
      const known = depth.get(x);
      if (known !== undefined) {
        d = known;
        break;
      }
      chain.push(x);
      x = m.nodes.get(x)?.parent ?? null;
    }
    for (let i = chain.length - 1; i >= 0; i--) depth.set(chain[i]!, ++d);
    return depth.get(id)!;
  };
  const added = [...m.nodes.values()].filter((n) => !a.nodes.has(n.id));
  const depths = new Map(added.map((n) => [n.id, depthOf(n.id)]));
  added.sort((x, y) => depths.get(x.id)! - depths.get(y.id)!);
  for (const n of added) {
    db.run(
      "INSERT INTO nodes (id, parent_id, type, name, role, created_at, updated_at, changed_at, deleted_at) " +
        "VALUES (?, ?, ?, 'merge', CAST(? AS TEXT), ?, ?, ?, -1)",
      unhex(n.id),
      n.parent === null ? null : unhex(n.parent),
      n.kind,
      n.role,
      n.createdAt,
      n.updatedAt,
      n.changedAt,
    );
  }
  for (const n of m.nodes.values()) {
    const x = a.nodes.get(n.id);
    if (x !== undefined && sameNodeRow(n, x)) continue;
    // the stored row's own name if it did not change, else sealed anew (a nonce) or plain
    const same = n.name === n.loadedName && n.sealed === n.storedName instanceof Uint8Array;
    const [name, mac] = same ? [n.storedName, n.storedMac] : c.storedName(Id.parse(n.id), n.name, n.sealed);
    db.run(
      "UPDATE nodes SET parent_id = ?, name = ?, name_mac = ?, role = CAST(? AS TEXT), keep_copies = ?, is_writable = ?, " +
        "is_deletable = ?, change_count = ?, created_at = ?, updated_at = ?, changed_at = ?, deleted_at = ? WHERE id = ?",
      n.parent === null ? null : unhex(n.parent),
      name,
      mac,
      n.role,
      n.keep,
      n.writable,
      n.deletable,
      n.changeCount,
      n.createdAt,
      n.updatedAt,
      n.changedAt,
      n.deletedAt,
      unhex(n.id),
    );
  }
  for (const id of a.nodes.keys()) {
    if (!m.nodes.has(id)) db.run("DELETE FROM nodes WHERE id = ?", unhex(id));
  }
}

/** Step 9, node properties: what differs from this copy's. Those of removed nodes went with them. */
function writeNodeProperties(c: Core, m: MergeResult, a: MergeCopy): void {
  for (const [k, value] of m.nodeProperties) {
    if (a.nodeProperties.has(k) && cmpValue(a.nodeProperties.get(k)!, value) === 0) continue;
    // text as its bytes, as it was stored
    const isText = value instanceof RawText;
    c.db.run(
      "INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, CASE WHEN ? THEN CAST(? AS TEXT) ELSE ? END)",
      unhex(k.slice(0, 32)),
      k.slice(32),
      isText,
      isText ? value.bytes : null,
      isText ? null : value,
    );
  }
}

/**
 * Steps 5 to 8: versions and heads. A version string that changes or goes
 * first becomes one no final string can be (two numbers), so the unique
 * strings hold; then new versions; then the changes; then what goes.
 */
function writeVersions(c: Core, m: MergeResult, a: MergeCopy): void {
  const db = c.db;
  // two-part strings are never generated, but a damaged copy may hold some
  const stored = new Set<string>();
  for (const v of a.versions.values()) stored.add(v.version);
  for (const v of m.versions.values()) stored.add(v.version);
  let temporary = 0;
  for (const v of a.versions.values()) {
    if (m.versions.get(v.id)?.version === v.version) continue;
    do temporary++;
    while (stored.has(`1.${temporary}`));
    db.run("UPDATE versions SET version = ? WHERE id = ?", `1.${temporary}`, unhex(v.id));
  }
  // inserted without parents, which are set below, so in any order
  for (const v of m.versions.values()) {
    if (a.versions.has(v.id)) continue;
    db.run(
      "INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, " +
        "created_at, deleted_at) VALUES (?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)",
      unhex(v.id),
      unhex(v.node),
      v.version,
      unhex(v.hash),
      v.mediaType,
      v.rawComment,
      v.rawCreatedBy,
      v.createdAt,
      v.deletedAt,
    );
  }
  for (const v of m.versions.values()) {
    const x = a.versions.get(v.id);
    if (x !== undefined && sameVersionRow(v, x)) continue;
    db.run(
      "UPDATE versions SET parent_id = ?, version = ?, blob_hash = ?, comment = ?, created_by = ?, deleted_at = ? WHERE id = ?",
      v.parent === null ? null : unhex(v.parent),
      v.version,
      unhex(v.hash),
      v.rawComment,
      v.rawCreatedBy,
      v.deletedAt,
      unhex(v.id),
    );
  }
  for (const n of m.nodes.values()) {
    if (n.kind === "file" && n.head !== (a.nodes.get(n.id)?.head ?? null)) {
      db.run("UPDATE nodes SET head_version_id = ? WHERE id = ?", n.head === null ? null : unhex(n.head), unhex(n.id));
    }
  }
  const gone = [...a.versions.keys()].filter((id) => !m.versions.has(id));
  for (const id of gone) db.run("UPDATE versions SET parent_id = NULL WHERE id = ?", unhex(id));
  for (const id of gone) db.run("DELETE FROM versions WHERE id = ?", unhex(id));
}

/** Step 9, previews: what differs from this copy's; previews of sealed content are sealed (a nonce each). */
function writePreviews(c: Core, m: MergeResult, a: MergeCopy): void {
  const keep = new Set<string>();
  for (const p of m.previews) {
    const key = previewKey(p.node, p.maxPx);
    keep.add(key);
    const x = a.previews.get(key);
    if (x !== undefined && x.src === p.src && p.sealed === p.rawSealed) continue;
    let data = p.rawData;
    if (p.sealed && !p.rawSealed) {
      data = c.seal(sealContext("previews.data", unhex(p.node), be32(Number(p.maxPx))), p.image);
    }
    c.db.run(
      "INSERT OR REPLACE INTO previews (node_id, max_px, media_type, encryption, data, created_at) VALUES (?, ?, ?, ?, ?, ?)",
      unhex(p.node),
      p.maxPx,
      p.mediaType,
      p.sealed ? "xchacha20poly1305" : null,
      data,
      p.createdAt,
    );
  }
  for (const [key, x] of a.previews) {
    if (!keep.has(key)) c.db.run("DELETE FROM previews WHERE node_id = ? AND max_px = ?", unhex(x.node), x.maxPx);
  }
}

function writeSignatures(c: Core, m: MergeResult, a: MergeCopy): void {
  for (const id of a.signatures.keys()) {
    if (!m.signatures.has(id)) c.db.run("DELETE FROM signatures WHERE id = ?", unhex(id));
  }
  for (const g of m.signatures.values()) {
    if (a.signatures.get(g.id) === g) continue;
    c.db.run(
      "INSERT OR REPLACE INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, created_at) " +
        "VALUES (?, ?, ?, ?, CAST(? AS TEXT), ?, ?, ?, ?)",
      unhex(g.id),
      g.scope,
      g.version === null ? null : unhex(g.version),
      g.scheme,
      g.signer,
      g.publicKey,
      g.payload,
      g.signature,
      g.createdAt,
    );
  }
}

/**
 * Step 2, tombstones: those this copy does not have as they are. Removing
 * nodes and versions above wrote tombstones too (a trigger), possibly with a
 * temporary version string; those are written again here.
 */
function writeTombstones(c: Core, m: MergeResult, a: MergeCopy): void {
  for (const t of m.tombstones) {
    if (t.node === null) {
      if (a.nodeTombstones.has(t.id)) continue;
    } else {
      const x = a.versionTombstones.get(t.id);
      if (x !== undefined && x.node === t.node && x.version === t.version) continue;
    }
    c.db.run(
      "INSERT OR REPLACE INTO tombstones (id, kind, node_id, version) VALUES (?, ?, ?, ?)",
      unhex(t.id),
      t.node === null ? "node" : "version",
      t.node === null ? null : unhex(t.node),
      t.version,
    );
  }
}

// -----------------------------------------------------------------------------
// For tests only

/** A node as fixTreeForTesting takes it. */
export interface TestNode {
  id: Id;
  parent: Id | null;
  kind?: string;
  name: string;
  changedAt: number;
}

/** For tests only: the tree of fixTreeForTesting as a reference algorithm for cycles and depth sees and changes it. */
export interface TestTree {
  /** Every node, by ID in hex. */
  readonly ids: string[];
  has(id: string): boolean;
  parentOf(id: string): string | null;
  /** Of the nodes, the one changed last (equal: the larger ID). */
  changedLast(ids: string[]): string;
  /** Moves the node to the root, as a merge does for a conflict of this kind. */
  moveToRoot(id: string, kind: ConflictKind): void;
}

/**
 * For tests only: step 4 of a merge (orphans, cycles, depth, names) on
 * nodes, each a folder unless its kind is given. With cyclesAndDepth, that
 * function fixes cycles and depth instead of the merge's own code: a
 * reference algorithm of the tests. Returns the conflicts and each node's
 * parent, name and change count.
 */
export function fixTreeForTesting(
  c: Core,
  nodes: TestNode[],
  cyclesAndDepth?: (tree: TestTree) => void,
): { conflicts: { kind: ConflictKind; id: string }[]; nodes: Map<string, [string | null, string, bigint]> } {
  const m = new MergeResult(new MergeCopy(), new MergeCopy(), c);
  for (const n of [...nodes].sort((x, y) => x.id.compare(y.id))) {
    m.nodes.set(n.id.hex, {
      id: n.id.hex,
      parent: n.parent?.hex ?? null,
      kind: n.kind ?? "folder",
      name: n.name,
      sealed: false,
      head: null,
      writable: true,
      deletable: true,
      keep: 0n,
      changeCount: 0n,
      createdAt: 0n,
      updatedAt: 0n,
      changedAt: BigInt(n.changedAt),
      deletedAt: null,
      role: null,
      loadedName: n.name,
      storedName: n.name,
      storedMac: null,
    });
  }
  if (cyclesAndDepth === undefined) {
    m.fixTree();
  } else {
    m.fixOrphans();
    cyclesAndDepth({
      ids: [...m.nodes.keys()],
      has: (id) => m.nodes.has(id),
      parentOf: (id) => m.nodes.get(id)?.parent ?? null,
      changedLast: (ids) => m.changedLast(ids),
      moveToRoot: (id, kind) => {
        m.modify(m.nodes.get(id)!).parent = rootHex;
        m.conflict(kind, id);
      },
    });
    m.fixNames();
  }
  return {
    conflicts: m.conflicts,
    nodes: new Map([...m.nodes.values()].map((n) => [n.id, [n.parent, n.name, n.changeCount]])),
  };
}

/** A version as versionStepsForTesting takes it. */
export interface TestVersion {
  id: Id;
  node: Id;
  parent: Id | null;
  version: string;
  createdAt: number;
  deleted?: boolean;
}

/**
 * For tests only: merge step 6 on versions, with the version strings of
 * tombstones in buried, then pruning (step 8) of each of files in turn, with
 * signed versions kept. Returns each version's string and parent afterwards,
 * the conflicts and the versions each file's pruning removed.
 */
export function versionStepsForTesting(
  c: Core,
  versions: TestVersion[],
  options: {
    buried?: Map<string, string[]>;
    files?: { id: Id; keep: number | null; head: Id | null }[];
    signed?: Set<string>;
  } = {},
): {
  versions: Map<string, [string, string | null]>;
  conflicts: { kind: ConflictKind; id: string }[];
  pruned: string[][];
} {
  const m = new MergeResult(new MergeCopy(), new MergeCopy(), c);
  for (const v of [...versions].sort((x, y) => x.id.compare(y.id))) {
    m.versions.set(v.id.hex, {
      id: v.id.hex,
      node: v.node.hex,
      parent: v.parent?.hex ?? null,
      version: v.version,
      hash: "00".repeat(32),
      size: 0,
      mediaType: "text/plain",
      comment: null,
      createdBy: null,
      rawComment: null,
      rawCreatedBy: null,
      createdAt: BigInt(v.createdAt),
      deletedAt: v.deleted === true ? 1n : null,
      sealed: false,
    });
  }
  for (const [node, strings] of options.buried ?? []) m.buried.set(node, new Set(strings));
  m.fixVersionStrings();
  const pruned: string[][] = [];
  const signed = options.signed ?? new Set<string>();
  for (const f of options.files ?? []) {
    const n: MNode = {
      id: f.id.hex,
      parent: rootHex,
      kind: "file",
      name: "f",
      sealed: false,
      head: f.head?.hex ?? null,
      writable: true,
      deletable: true,
      keep: f.keep === null ? null : BigInt(f.keep),
      changeCount: 0n,
      createdAt: 0n,
      updatedAt: 0n,
      changedAt: 0n,
      deletedAt: null,
      role: null,
      loadedName: "f",
      storedName: "f",
      storedMac: null,
    };
    const gone = m.pruned(n, signed);
    pruned.push(gone);
    m.removeVersions(n.id, gone, signed);
  }
  return {
    versions: new Map([...m.versions.values()].map((v) => [v.id, [v.version, v.parent]])),
    conflicts: m.conflicts,
    pruned,
  };
}
