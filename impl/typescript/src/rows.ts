// The domain of the core tables' columns, as the schema's CHECK constraints
// state it. SQLite skips CHECK constraints on a connection opened read-only
// (SPECIFICATION R10), so a damaged file can hand any value to a read: each
// row is checked here where it is decoded, and a value outside its domain is
// CORRUPT, never handed on as if it were valid.

import type { SqlValue } from "./db.ts";
import { fail } from "./errors.ts";
import { maxCommentBytes, maxCreatedByBytes, maxPropertyKeyBytes, maxPropertyValueBytes } from "./validation.ts";

const maxChunkBytes = 64 << 20;
const sealing = "xchacha20poly1305";

function damaged(what: string): never {
  fail("CORRUPT", `${what} is outside the schema's domain`);
}

/** The length in bytes of a value read as text or as a BLOB. */
function byteLength(v: SqlValue): number {
  if (v instanceof Uint8Array) return v.length;
  if (typeof v === "string") return Buffer.byteLength(v, "utf8");
  return -1;
}

function blobOfLength(v: SqlValue, n: number): boolean {
  return v instanceof Uint8Array && v.length === n;
}

function optionalId(v: SqlValue): boolean {
  return v === null || blobOfLength(v, 16);
}

/** The text of a value read as text or CAST to a BLOB; binary bytes become U+FFFD, which no domain holds. */
function textOf(v: SqlValue): string | null {
  if (typeof v === "string") return v;
  if (v instanceof Uint8Array) return Buffer.from(v).toString("utf8");
  return null;
}

function isBool(v: SqlValue): boolean {
  return v === 0 || v === 1 || v === 0n || v === 1n;
}

function isInt(v: SqlValue): v is number | bigint {
  return typeof v === "bigint" || (typeof v === "number" && Number.isInteger(v));
}

/** The bytes 1 to 31 and 127 (SQLite's GLOB of the name CHECK), NUL, and "/". */
function isNameByte(b: number): boolean {
  return b !== 0x2f && b >= 0x20 && b !== 0x7f;
}

/** A plain name as the CHECK of nodes allows it: 1 to 255 bytes, none of them a control character or "/", not "." or "..". */
function isStoredName(name: Uint8Array): boolean {
  if (name.length < 1 || name.length > 255) return false;
  if ((name.length === 1 && name[0] === 0x2e) || (name.length === 2 && name[0] === 0x2e && name[1] === 0x2e))
    return false;
  return name.every(isNameByte);
}

/** A node row: `name` as stored (text or BLOB), `nameType` its typeof. */
export interface NodeColumns {
  readonly id: SqlValue;
  readonly parent: SqlValue;
  readonly type: SqlValue;
  readonly name: SqlValue;
  readonly nameType: SqlValue;
  readonly nameMac: SqlValue;
  readonly head: SqlValue;
  readonly isWritable: SqlValue;
  readonly isDeletable: SqlValue;
  readonly keepCopies: SqlValue;
  readonly deletedAt: SqlValue;
}

export function checkNode(r: NodeColumns): void {
  if (!blobOfLength(r.id, 16) || !optionalId(r.parent) || !optionalId(r.head)) damaged("a node's ID");
  const type = textOf(r.type);
  if (type !== "root" && type !== "folder" && type !== "file") damaged("a node's type");
  if ((type === "root") !== (r.parent === null)) damaged("a node's parent");
  if (!isBool(r.isWritable) || !isBool(r.isDeletable)) damaged("a node's flag");
  if (r.keepCopies !== null && !(isInt(r.keepCopies) && r.keepCopies >= 0)) damaged("a node's keep_copies");
  if (type !== "file" && (r.head !== null || !(r.keepCopies === 0 || r.keepCopies === 0n)))
    damaged("a folder's head or keep_copies");
  if (type === "root") {
    if (r.nameType !== "text" || byteLength(r.name) !== 0 || r.deletedAt !== null) damaged("the root's row");
    return;
  }
  if (r.nameType === "text") {
    const name = r.name instanceof Uint8Array ? r.name : Buffer.from(String(r.name), "utf8");
    if (!isStoredName(name) || r.nameMac !== null) damaged("a node's name");
  } else if (r.nameType !== "blob" || !blobOfLength(r.nameMac, 32)) {
    damaged("a node's name");
  }
}

/** A version string as the CHECK of versions allows it: "1", "2.1.1", … */
function isStoredLabel(v: string): boolean {
  return (
    Buffer.byteLength(v, "utf8") <= 255 &&
    /^[1-9][0-9.]*$/.test(v) &&
    !v.includes("..") &&
    !v.includes(".0") &&
    !v.endsWith(".")
  );
}

function isAsciiAlnum(c: number): boolean {
  return (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a);
}

/** A media type as the CHECK of versions allows it: at most 255 bytes, GLOB '[A-Za-z0-9]*' '/[A-Za-z0-9]*'. */
function isStoredMediaType(m: Uint8Array): boolean {
  if (m.length > 255 || m.length === 0 || !isAsciiAlnum(m[0]!)) return false;
  for (let i = 1; i + 1 < m.length; i++) if (m[i] === 0x2f && isAsciiAlnum(m[i + 1]!)) return true;
  return false;
}

function bytesOf(v: SqlValue): Uint8Array {
  if (v instanceof Uint8Array) return v;
  return Buffer.from(String(v), "utf8");
}

/** Optional text of at most `max` bytes, or a sealed BLOB. */
function isNote(v: SqlValue, type: SqlValue, max: number): boolean {
  if (type === "null") return true;
  if (type === "blob") return true;
  return type === "text" && byteLength(v) <= max;
}

/** A version row; `commentType` and `createdByType` are the typeof of those columns. */
export interface VersionColumns {
  readonly id: SqlValue;
  readonly node: SqlValue;
  readonly parent: SqlValue;
  readonly label: SqlValue;
  readonly blobHash: SqlValue;
  readonly mediaType: SqlValue;
  readonly comment: SqlValue;
  readonly commentType: SqlValue;
  readonly createdBy: SqlValue;
  readonly createdByType: SqlValue;
}

export function checkVersion(r: VersionColumns): void {
  if (!blobOfLength(r.id, 16) || !blobOfLength(r.node, 16) || !optionalId(r.parent)) damaged("a version's ID");
  if (!blobOfLength(r.blobHash, 32)) damaged("a version's hash");
  if (r.label === null || !isStoredLabel(textOf(r.label)!)) damaged("a version string");
  if (r.mediaType === null || !isStoredMediaType(bytesOf(r.mediaType))) damaged("a version's media type");
  if (!isNote(r.comment, r.commentType, maxCommentBytes)) damaged("a version's comment");
  if (!isNote(r.createdBy, r.createdByType, maxCreatedByBytes)) damaged("a version's author");
}

/** A blob row: its size and how it is stored. */
export function checkBlob(hash: SqlValue, size: SqlValue, compression: SqlValue, encryption: SqlValue): void {
  if (!blobOfLength(hash, 32)) damaged("a blob's hash");
  if (!isInt(size) || size < 0) damaged("a blob's size");
  if (compression !== null && textOf(compression) !== "deflate") damaged("a blob's compression");
  if (encryption !== null && textOf(encryption) !== sealing) damaged("a blob's encryption");
}

/** A chunk row: its number and plain size. */
export function checkChunk(seq: SqlValue, size: SqlValue): void {
  if (!isInt(seq) || seq < 0) damaged("a chunk's number");
  if (!isInt(size) || size < 1 || size > maxChunkBytes) damaged("a chunk's size");
}

/** A node or container property: a key of 1 to 255 bytes, a text value of at most 64 KiB. */
export function checkProperty(key: SqlValue, value: SqlValue, valueIsText: boolean): void {
  const n = byteLength(key);
  if (n < 1 || n > maxPropertyKeyBytes) damaged("a property's key");
  if (valueIsText && byteLength(value) > maxPropertyValueBytes) damaged("a property's value");
}

const previewTypes = new Set(["image/png", "image/jpeg", "image/webp"]);

export function checkPreview(maxPx: SqlValue, mediaType: SqlValue, encryption: SqlValue): void {
  if (!isInt(maxPx) || maxPx < 16 || maxPx > 4096) damaged("a preview's size");
  if (!previewTypes.has(textOf(mediaType) ?? "")) damaged("a preview's media type");
  if (encryption !== null && textOf(encryption) !== sealing) damaged("a preview's encryption");
}

export interface SignatureColumns {
  readonly id: SqlValue;
  readonly scope: SqlValue;
  readonly version: SqlValue;
  readonly scheme: SqlValue;
  readonly signer: SqlValue;
  readonly publicKey: SqlValue;
  readonly signature: SqlValue;
}

export function checkSignature(r: SignatureColumns): void {
  if (!blobOfLength(r.id, 16) || !optionalId(r.version)) damaged("a signature's ID");
  const scope = textOf(r.scope);
  const scheme = textOf(r.scheme);
  if (scope !== "version" && scope !== "container") damaged("a signature's scope");
  if (scheme !== "ed25519" && scheme !== "cms") damaged("a signature's scheme");
  if ((scope === "version") !== (r.version !== null)) damaged("a signature's version");
  if (scheme === "ed25519" && (!blobOfLength(r.publicKey, 32) || !blobOfLength(r.signature, 64)))
    damaged("an Ed25519 signature");
  if (r.signer !== null && byteLength(r.signer) > 1024) damaged("a signer");
}

export function checkTombstone(id: SqlValue, kind: SqlValue, node: SqlValue, version: SqlValue): void {
  if (!blobOfLength(id, 16)) damaged("a tombstone's ID");
  const k = textOf(kind);
  if (k === "node") {
    if (node !== null || version !== null) damaged("a node tombstone");
  } else if (k === "version") {
    if (!blobOfLength(node, 16) || version === null) damaged("a version tombstone");
  } else {
    damaged("a tombstone's kind");
  }
}

export function checkExtension(name: SqlValue, purpose: SqlValue, owner: SqlValue): void {
  const n = textOf(name) ?? "";
  if (!/^(x_|cache_)[a-z0-9_]+$/.test(n) || byteLength(name) > 255) damaged("an extension table's name");
  const p = byteLength(purpose);
  if (p < 1 || p > 65536) damaged("an extension table's purpose");
  if (owner !== null) {
    const o = byteLength(owner);
    if (o < 1 || o > 1024) damaged("an extension table's owner");
  }
}

export function checkWrapping(
  id: SqlValue,
  keyId: SqlValue,
  kdf: SqlValue,
  kdfParams: SqlValue,
  label: SqlValue,
): void {
  if (!blobOfLength(id, 16) || !blobOfLength(keyId, 16)) damaged("a key wrapping's ID");
  const k = textOf(kdf);
  if (k !== "argon2id" && k !== "raw") damaged("a key wrapping's kdf");
  if ((k === "argon2id") !== (kdfParams !== null)) damaged("a key wrapping's kdf_params");
  if (label !== null && byteLength(label) > 1024) damaged("a key wrapping's label");
}

/** SQLite's extended result code of a broken CHECK constraint. */
const constraintCheck = 275;

/** Whether e is SQLite's error for a broken CHECK constraint (extended result code SQLITE_CONSTRAINT_CHECK). */
export function isCheckFailure(e: unknown): boolean {
  return e instanceof Error && (e as { errcode?: unknown }).errcode === constraintCheck;
}
