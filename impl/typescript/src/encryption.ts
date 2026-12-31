// Field encryption (SPECIFICATION 2.11): one random data key per container,
// stored only wrapped, once per password or app key that unlocks it; sealing
// what is stored already, and replacing the data key.
//
// add_password and rekey derive a password's key without holding a lock of
// the file: the checks and the draws up to the salt in a read transaction,
// then Argon2id, then the checks again and the writes in one write
// transaction. unlock derives with no lock held, and in one read
// transaction only when the wrappings changed twice under it (see unlock).

import { createHash, createHmac } from "node:crypto";
import { type Core, countChange, hex, idOf, type NodeRow, storedText, time } from "./core.ts";
import {
  argon2id,
  be32,
  be64,
  DataKey,
  dataKeySize,
  keyIdSize,
  nonceSize,
  openWith,
  saltSize,
  sealContext,
  sealWith,
} from "./crypto.ts";
import { decodeUtf8, type Row, type SqlValue } from "./db.ts";
import { ensure, fail, invalidArgument } from "./errors.ts";
import { Id } from "./id.ts";
import { previewRows, sealPreviews } from "./previews.ts";
import { checkWrapping } from "./rows.ts";
import { isValidName, maxCreatedByBytes, utf8, utf8Length } from "./validation.ts";
import { checkValues, resealValues, type StoredValue } from "./values.ts";

/** The longest password, in UTF-8 bytes. */
export const maxPasswordBytes = 1024;
/** What a reader accepts from a file before running Argon2id. */
const maxArgon2MemoryKiB = 1 << 20;
const maxArgon2Passes = 16;

export { dataKeySize };

/** One way of unlocking the data key, without any secret. */
export interface KeyInfo {
  readonly id: Id;
  /** The data key it unlocks. */
  readonly keyId: Id;
  /** "argon2id" (a password) or "raw" (a key from the app). */
  readonly kdf: string;
  /** e.g. "recovery key"; empty if none. */
  readonly label: string;
  readonly createdAt: number;
}

/** A password or raw key as the checks see it: null if it is not a valid one (INVALID_KEY). */
interface Secret {
  password: Uint8Array | null;
  raw: Uint8Array | null;
}

export function passwordSecret(password: string): Secret {
  if (typeof password !== "string" || !password.isWellFormed()) return { password: null, raw: null };
  const b = utf8(password);
  return { password: b.length === 0 || b.length > maxPasswordBytes ? null : b, raw: null };
}

export function rawSecret(key: Uint8Array): Secret {
  return { password: null, raw: key instanceof Uint8Array && key.length === dataKeySize ? Uint8Array.from(key) : null };
}

/** INVALID_KEY without a valid password or key, INVALID_TEXT for a label over 1 KiB. */
function checkSecret(s: Secret, label: string): void {
  ensure(
    s.password !== null || s.raw !== null,
    "INVALID_KEY",
    `a password has 1 to ${maxPasswordBytes} bytes, a key ${dataKeySize}`,
  );
  ensure(
    typeof label === "string" && label.isWellFormed() && utf8Length(label) <= maxCreatedByBytes,
    "INVALID_TEXT",
    `the label is longer than ${maxCreatedByBytes} bytes or not valid Unicode`,
  );
}

/** A new data key from the random source: the key, then its key ID. */
function newDataKey(c: Core): DataKey {
  const key = Uint8Array.from(c.random.randomBytes(dataKeySize));
  const id = Uint8Array.from(c.random.randomBytes(keyIdSize));
  return new DataKey(id, key);
}

const wrappingContext = (wid: Uint8Array): Uint8Array => sealContext("encryption_keys.wrapped_key", wid);

/** A password's key-encryption key and the salt it was derived with. */
interface Derived {
  salt: Uint8Array;
  kek: Uint8Array;
}

/** Draws a new salt and derives the password's key with it at the container's cost; no lock is held. */
function derive(c: Core, password: Uint8Array): Derived {
  const salt = c.random.randomBytes(saltSize);
  return { salt, kek: argon2id(password, salt, c.argon2MemoryKiB, c.argon2Passes) };
}

/** The kdf and kdf_params of a wrapping, and the key it is sealed with. */
function wrappingKdf(
  c: Core,
  s: Secret,
  derived: Derived | null,
): { kdf: string; params: string | null; kek: Uint8Array } {
  if (derived === null) return { kdf: "raw", params: null, kek: s.raw! };
  const params = JSON.stringify({
    salt: hex(derived.salt),
    memory_kib: c.argon2MemoryKiB,
    passes: c.argon2Passes,
    lanes: 1,
  });
  return { kdf: "argon2id", params, kek: derived.kek };
}

/** Stores key wrapped with the secret (a password's key derived already); the wrapping draws its nonce. */
function storeWrapping(
  c: Core,
  wid: Id,
  key: DataKey,
  s: Secret,
  derived: Derived | null,
  label: string,
  now: number,
): void {
  const { kdf, params, kek } = wrappingKdf(c, s, derived);
  const wrapped = sealWith(c.random.randomBytes(nonceSize), kek, key.id, wrappingContext(wid.raw), key.key);
  c.db.run(
    "INSERT INTO encryption_keys (id, key_id, kdf, kdf_params, wrapped_key, label, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
    wid.raw,
    key.id,
    kdf,
    params,
    wrapped,
    label === "" ? null : label,
    now,
  );
}

/** Every call that writes in two passes starts here: refused in a read transaction before anything is drawn. */
function enterWrite(c: Core): void {
  c.enter();
  if (c.reading > 0) invalidArgument("a read transaction cannot write");
}

/** The checks of add_password and add_key (SPECIFICATION 3.3); whether the wrapping creates the data key. */
function checkAddKey(c: Core, wid: Id, s: Secret, label: string): boolean {
  c.checkNewId(wid); // ID_TAKEN, HARD_DELETED
  checkSecret(s, label); // INVALID_KEY, INVALID_TEXT
  if (c.key !== null) return false;
  ensure(!c.encrypted(), "LOCKED", "the container is locked");
  return true;
}

/**
 * add_password and add_key. A password runs in two passes, so that no lock
 * is held while Argon2id runs: the checks in a read transaction and the
 * draws up to the salt (the data key and its key ID if new, the salt), the
 * derivation, then in one write transaction the checks again, the nonce of
 * the wrapping and the write. The data key to wrap is the one the container
 * has in the write transaction: if another connection replaced it
 * meanwhile, the checks fail with LOCKED.
 */
export function addKey(c: Core, s: Secret, label: string): Id {
  enterWrite(c);
  const wid = c.ids.nextId();
  const now = c.now();
  let created: DataKey | null = null;
  let derived: Derived | null = null;
  try {
    if (s.password !== null) {
      c.transaction(false, () => {
        if (checkAddKey(c, wid, s, label)) created = newDataKey(c);
      });
      derived = derive(c, s.password);
    }
    let install = false;
    c.transaction(true, () => {
      let key = c.key;
      if (checkAddKey(c, wid, s, label)) {
        key = created ??= newDataKey(c);
        install = true;
      }
      storeWrapping(c, wid, key!, s, derived, label, now);
    });
    if (install) {
      c.key = created;
      created = null;
    }
    return wid;
  } finally {
    (created as DataKey | null)?.wipe();
    (derived as Derived | null)?.kek.fill(0);
  }
}

/** kdf_params of a password: the four members exactly typed and in range (R10), else CORRUPT. */
function parseArgon2Params(stored: SqlValue): { salt: Uint8Array; memoryKiB: number; passes: number } {
  const corrupt = (): never => fail("CORRUPT", "invalid kdf_params");
  const text = stored instanceof Uint8Array ? decodeUtf8(stored) : typeof stored === "string" ? stored : undefined;
  if (text === undefined) return corrupt();
  // the literals of numbers by the object that holds them, so that 8.0 or 8e0 is no integer
  const literals = new WeakMap<object, Map<string, string>>();
  let parsed: unknown;
  try {
    parsed = JSON.parse(text, function (this: object, k, v, context?: { source?: string }) {
      if (typeof v === "number") {
        let m = literals.get(this);
        if (m === undefined) literals.set(this, (m = new Map()));
        m.set(k, context?.source ?? "");
      }
      return v;
    });
  } catch {
    return corrupt();
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) return corrupt();
  const o = parsed as Record<string, unknown>;
  const integer = (k: string): number => {
    const literal = literals.get(o)?.get(k);
    if (typeof o[k] !== "number" || literal === undefined || !/^-?(0|[1-9][0-9]*)$/.test(literal)) return corrupt();
    return Number(literal);
  };
  if (typeof o.salt !== "string") return corrupt();
  const memoryKiB = integer("memory_kib");
  const passes = integer("passes");
  const lanes = integer("lanes");
  if (!/^([0-9a-fA-F]{2})*$/.test(o.salt)) return corrupt();
  const salt = Uint8Array.from(Buffer.from(o.salt, "hex"));
  if (
    salt.length !== saltSize ||
    lanes !== 1 ||
    memoryKiB < 8 ||
    memoryKiB > maxArgon2MemoryKiB ||
    passes < 1 ||
    passes > maxArgon2Passes
  )
    return corrupt();
  return { salt, memoryKiB, passes };
}

/** The wrappings of the data key, kdf_params as bytes (all of it must be UTF-8, D1); NOT_ENCRYPTED without any. */
function wrappings(c: Core): Row[] {
  const all = c.db.all(
    "SELECT id, key_id, CAST(kdf AS BLOB) AS kdf, CAST(kdf_params AS BLOB) AS kdf_params, wrapped_key, " +
      "CAST(label AS BLOB) AS label FROM encryption_keys ORDER BY id",
  );
  ensure(all.length > 0, "NOT_ENCRYPTED", "the container has no key");
  for (const w of all)
    checkWrapping(w.id ?? null, w.key_id ?? null, w.kdf ?? null, w.kdf_params ?? null, w.label ?? null);
  return all;
}

/**
 * The data key the secret unwraps from the first of the wrappings of its
 * kind it opens, and that wrapping: CORRUPT for damaged kdf_params or a
 * data key of the wrong size met on the way, WRONG_KEY if none opens.
 */
function unwrap(rows: Row[], secret: Uint8Array, kdf: "argon2id" | "raw"): [DataKey, Row] {
  for (const w of rows) {
    const keyId = w.key_id as Uint8Array;
    if (decodeUtf8(w.kdf as Uint8Array) !== kdf || !(keyId instanceof Uint8Array) || keyId.length !== keyIdSize)
      continue;
    let kek = secret;
    if (kdf === "argon2id") {
      const p = parseArgon2Params(w.kdf_params ?? null);
      if (secret.length === 0 || secret.length > maxPasswordBytes) continue;
      kek = argon2id(secret, p.salt, p.memoryKiB, p.passes);
    } else if (secret.length !== dataKeySize) {
      continue;
    }
    const wid = w.id as Uint8Array;
    const key = openWith(kek, keyId, wrappingContext(wid), w.wrapped_key as Uint8Array);
    if (kdf === "argon2id") kek.fill(0);
    if (key === null) continue;
    if (key.length !== dataKeySize) {
      key.fill(0);
      fail("CORRUPT", `the data key has ${key.length} bytes`);
    }
    return [new DataKey(Uint8Array.from(keyId), key), w];
  }
  return fail("WRONG_KEY", "the password or key unlocks nothing");
}

function install(c: Core, key: DataKey): void {
  c.key?.wipe();
  c.key = key;
}

/**
 * unlock with a password or a raw key. It reads the wrappings in a short
 * read transaction, derives and unwraps with no lock of the file held (a
 * read transaction would keep other connections from committing), and
 * installs the data key if its wrapping (id, key_id, wrapped_key) is still
 * stored as it was read. If it changed both times, the third attempt runs
 * in one read transaction: it holds the lock for one derivation, and ends
 * with the key or an error code.
 */
export function unlock(c: Core, secret: Uint8Array, kdf: "argon2id" | "raw"): void {
  c.enter();
  for (let attempt = 1; attempt <= 2; attempt++) {
    const [found, w] = unwrap(
      c.transaction(false, () => wrappings(c)),
      secret,
      kdf,
    );
    const unchanged = c.transaction(false, () =>
      c.db.flag(
        "SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ? AND key_id = ? AND wrapped_key = ?)",
        w.id ?? null,
        w.key_id ?? null,
        w.wrapped_key ?? null,
      ),
    );
    if (unchanged) return install(c, found);
    found.wipe();
  }
  install(
    c,
    c.transaction(false, () => unwrap(wrappings(c), secret, kdf)[0]),
  );
}

/** Forgets the data key; after close it does nothing. */
export function lock(c: Core): void {
  if (c.closed) return;
  c.key?.wipe();
  c.key = null;
}

/** Whether this connection holds the data key, after forgetting one another connection rekeyed away. */
export function isUnlocked(c: Core): boolean {
  if (c.closed) return false;
  try {
    c.view(() => c.dropStaleKey());
  } catch {
    // the file cannot be read: report the key held
  }
  return c.key !== null;
}

/** remove_key. Order: SPECIFICATION 3.3. */
export function removeKey(c: Core, id: Id): void {
  c.change(() => {
    const count = Number(c.db.value("SELECT count(*) FROM encryption_keys"));
    ensure(
      c.db.flag("SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?)", id.raw),
      "NOT_FOUND",
      `no key ${id}`,
    );
    ensure(c.key !== null, "LOCKED", "the container is locked");
    ensure(count > 1, "LAST_KEY", "the last password or key cannot be removed");
    c.db.run("DELETE FROM encryption_keys WHERE id = ?", id.raw);
  });
}

/** The passwords and keys that unlock the container, by ID. */
export function keys(c: Core): KeyInfo[] {
  return c.view(() =>
    c.db
      .allBig(
        "SELECT id, key_id, CAST(kdf AS BLOB) AS kdf, CAST(kdf_params AS BLOB) AS kdf_params, " +
          "CAST(label AS BLOB) AS label, created_at FROM encryption_keys ORDER BY id",
      )
      .map((r) => {
        checkWrapping(r.id ?? null, r.key_id ?? null, r.kdf ?? null, r.kdf_params ?? null, r.label ?? null);
        return {
          id: idOf(r.id ?? null),
          keyId: idOf(r.key_id ?? null),
          kdf: storedText(r.kdf ?? null),
          label: r.label === null ? "" : storedText(r.label!),
          createdAt: time(r.created_at ?? null),
        };
      }),
  );
}

// ---------------------------------------------------------------------------
// Checking content before it is sealed (again)

interface CheckedBlob {
  hash: Uint8Array;
  size: number;
  /** The key the blob is sealed with now; null if plain. */
  from: DataKey | null;
  chunks: { seq: number; size: number }[];
  newHash: Uint8Array | null;
}

function damaged(b: CheckedBlob): never {
  return fail("CORRUPT", `the content ${hex(b.hash)} does not match its hash`);
}

/** The plain content of chunk k of b, as long as its size; else CORRUPT. */
function checkedChunk(c: Core, b: CheckedBlob, k: { seq: number; size: number }): Uint8Array {
  const row = c.db.get("SELECT data FROM blob_chunks WHERE blob_hash = ? AND seq = ?", b.hash, k.seq);
  if (row === undefined) damaged(b);
  let data = row.data as Uint8Array;
  if (b.from !== null) {
    const opened = openWith(b.from.seal, b.from.id, sealContext("blob_chunks.data", b.hash, be64(k.seq)), data);
    if (opened === null) fail("CORRUPT", "a sealed value does not open");
    data = opened;
  }
  if (data.length !== k.size) damaged(b);
  return data;
}

/**
 * Checks the content of the blob `hash`, one chunk at a time, writing
 * nothing: chunks 0, 1, 2, … without gaps, each as long as its size,
 * together as long as the blob, and the hash recomputed equal; else CORRUPT.
 * Compressed content is UNSUPPORTED_VERSION. With `to`, also the hash the
 * content gets sealed with it.
 */
function checkBlob(c: Core, hash: Uint8Array, from: DataKey | null, to: DataKey | null): CheckedBlob {
  const row = c.db.get("SELECT size, compression IS NOT NULL AS compressed FROM blobs WHERE hash = ?", hash);
  if (row === undefined) fail("CORRUPT", `the content ${hex(hash)} is missing`);
  if (row.compressed === 1) fail("UNSUPPORTED_VERSION", "compressed content needs a newer version of this library");
  const b: CheckedBlob = {
    hash,
    size: Number(row.size),
    from,
    chunks: c.db
      .all("SELECT seq, size FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", hash)
      .map((r) => ({ seq: Number(r.seq), size: Number(r.size) })),
    newHash: null,
  };
  const old = from === null ? createHash("sha256") : createHmac("sha256", from.content);
  const hashing = to === null ? null : createHmac("sha256", to.content);
  let total = 0;
  b.chunks.forEach((k, i) => {
    if (k.seq !== i) damaged(b);
    const data = checkedChunk(c, b, k);
    total += k.size;
    old.update(data);
    hashing?.update(data);
  });
  if (total !== b.size || Buffer.compare(old.digest(), hash) !== 0) damaged(b);
  if (hashing !== null) b.newHash = new Uint8Array(hashing.digest());
  return b;
}

/** Stores checked content again under its new hash, sealed with the current key, in the same chunks. */
function storeResealed(c: Core, b: CheckedBlob): void {
  const newHash = b.newHash!;
  if (c.db.flag("SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)", newHash)) return;
  c.db.run("INSERT INTO blobs (hash, size, encryption) VALUES (?, ?, 'xchacha20poly1305')", newHash, b.size);
  for (const k of b.chunks) {
    const data = checkedChunk(c, b, k);
    c.db.run(
      "INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)",
      newHash,
      k.seq,
      data.length,
      c.seal(sealContext("blob_chunks.data", newHash, be64(k.seq)), data),
    );
  }
}

/** The node and everything below it, also what is in the trash, by ID. */
function subtreeIds(c: Core, id: Id): Id[] {
  return c
    .selectIds(
      "WITH RECURSIVE down(id) AS (SELECT ? UNION SELECT n.id FROM nodes n JOIN down ON n.parent_id = down.id) SELECT id FROM down",
      id.raw,
    )
    .sort((a, b) => a.compare(b));
}

/**
 * A version's comment or author as stored, checked: plain text must be valid
 * UTF-8 (a string, sealed later), a sealed value must open as text (kept as
 * it is); CORRUPT otherwise.
 */
function checkColumn(c: Core, column: string, version: Uint8Array, value: SqlValue, type: SqlValue): SqlValue {
  if (value === null) return null;
  if (type === "text") return storedText(value);
  c.openText(sealContext(`versions.${column}`, version), value as Uint8Array);
  return value;
}

/** seal: the names, content, comments, authors and previews of a node and everything below it. */
export function seal(c: Core, id: Id): void {
  c.change(() => {
    c.existing(id); // NOT_FOUND
    c.requireKey(); // NOT_ENCRYPTED, LOCKED
    const sub = subtreeIds(c, id);
    const versions: { id: Uint8Array; node: Id; hash: Uint8Array; comment: SqlValue; createdBy: SqlValue }[] = [];
    for (const n of sub) {
      for (const r of c.db.all(
        "SELECT v.id, v.blob_hash FROM versions v JOIN blobs b ON b.hash = v.blob_hash WHERE v.node_id = ? AND b.encryption IS NULL",
        n.raw,
      )) {
        versions.push({
          id: r.id as Uint8Array,
          node: n,
          hash: r.blob_hash as Uint8Array,
          comment: null,
          createdBy: null,
        });
      }
    }
    versions.sort((a, b) => Buffer.compare(a.id, b.id));
    for (const v of versions) {
      ensure(
        !c.db.flag("SELECT EXISTS (SELECT 1 FROM signatures WHERE version_id = ?)", v.id),
        "SIGNED",
        `version ${hex(v.id)} is signed`,
      );
    }
    // the content, then the comments and authors, then the names: CORRUPT before anything is written
    const blobs = new Map<string, CheckedBlob>();
    for (const v of versions) {
      const k = hex(v.hash);
      if (!blobs.has(k)) blobs.set(k, checkBlob(c, v.hash, null, c.key)); // CORRUPT, UNSUPPORTED_VERSION
    }
    for (const v of versions) {
      const r = c.db.get(
        "SELECT CAST(comment AS BLOB) AS comment, typeof(comment) AS ct, CAST(created_by AS BLOB) AS created_by, " +
          "typeof(created_by) AS bt FROM versions WHERE id = ?",
        v.id,
      )!;
      v.comment = checkColumn(c, "comment", v.id, r.comment ?? null, r.ct ?? null);
      v.createdBy = checkColumn(c, "created_by", v.id, r.created_by ?? null, r.bt ?? null);
    }
    const nodes: NodeRow[] = sub.map((n) => c.existing(n)); // CORRUPT for a damaged sealed name
    const withPlainPreviews = sub.filter((n) => previewRows(c, n).some((p) => !p.sealed));

    // the writes, in the order of the random draws
    const sealColumn = (column: string, vid: Uint8Array, value: SqlValue): SqlValue =>
      typeof value === "string" ? c.seal(sealContext(`versions.${column}`, vid), utf8(value)) : value;
    const texts = versions.map((v) => ({
      comment: sealColumn("comment", v.id, v.comment),
      createdBy: sealColumn("created_by", v.id, v.createdBy),
    }));
    const changed = new Map<string, Id>();
    for (const n of nodes) {
      if (n.kind === "root" || n.nameSealed) continue;
      const [value, mac] = c.storedName(n.id, n.name, true);
      c.db.run("UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?", value, mac, n.id.raw);
      changed.set(n.id.hex, n.id);
    }
    const hashes = [...blobs.values()].sort((a, b) => Buffer.compare(a.hash, b.hash));
    for (const b of hashes) storeResealed(c, b);
    versions.forEach((v, i) => {
      c.db.run(
        "UPDATE versions SET blob_hash = ?, comment = ?, created_by = ? WHERE id = ?",
        blobs.get(hex(v.hash))!.newHash,
        texts[i]!.comment,
        texts[i]!.createdBy,
        v.id,
      );
      changed.set(v.node.hex, v.node);
    });
    for (const b of hashes) {
      c.db.run(
        "DELETE FROM blobs WHERE hash = ?1 AND NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = ?1)",
        b.hash,
      );
    }
    for (const n of withPlainPreviews) {
      sealPreviews(c, n);
      changed.set(n.hex, n);
    }
    for (const n of changed.values()) c.db.run(`UPDATE nodes SET ${countChange} WHERE id = ?`, n.raw);
  });
}

// ---------------------------------------------------------------------------
// Replacing the data key

interface Opened {
  row: Uint8Array;
  column: string;
  maxPx: number;
  place: Uint8Array;
  plain: Uint8Array;
}

function openSealed(from: DataKey, place: Uint8Array, value: Uint8Array, text: boolean): Uint8Array {
  const plain = openWith(from.seal, from.id, place, value);
  if (plain === null) fail("CORRUPT", "a sealed value does not open");
  if (text && decodeUtf8(plain) === undefined) fail("CORRUPT", "sealed text is not valid UTF-8");
  return plain;
}

/** A checked rekey: everything sealed, opened with the old key. */
interface RekeyPlan {
  blobs: CheckedBlob[];
  names: Opened[];
  texts: Opened[];
  previews: Opened[];
  values: StoredValue[];
}

/**
 * The checks of rekey: SPECIFICATION 3.3, then the damage sealing again
 * would meet (CORRUPT, UNSUPPORTED_VERSION), before anything is written: the
 * content, the names, the comments and authors, the previews, the values in
 * the apps' tables.
 */
function checkRekey(c: Core, wid: Id, s: Secret, label: string): RekeyPlan {
  c.checkNewId(wid); // ID_TAKEN, HARD_DELETED
  checkSecret(s, label); // INVALID_KEY, INVALID_TEXT
  c.requireKey(); // NOT_ENCRYPTED, LOCKED
  ensure(
    !c.db.flag(
      "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash " +
        "JOIN signatures g ON g.version_id = v.id WHERE b.encryption IS NOT NULL)",
    ),
    "SIGNED",
    "a sealed version is signed",
  );
  const old = c.key!;
  const blobs = c.db
    .all("SELECT hash FROM blobs WHERE encryption IS NOT NULL ORDER BY hash")
    .map((r) => checkBlob(c, r.hash as Uint8Array, old, null)); // CORRUPT, UNSUPPORTED_VERSION
  const names: Opened[] = c.db.all("SELECT id, name FROM nodes WHERE typeof(name) = 'blob' ORDER BY id").map((r) => {
    const place = sealContext("nodes.name", r.id as Uint8Array);
    const plain = openWith(old.seal, old.id, place, r.name as Uint8Array);
    const name = plain === null ? undefined : decodeUtf8(plain);
    if (name === undefined || !isValidName(name)) fail("CORRUPT", "a sealed name does not open or is not a valid name");
    return { row: r.id as Uint8Array, column: "name", maxPx: 0, place, plain: plain! };
  });
  const texts: Opened[] = [];
  for (const r of c.db.all(
    "SELECT id, comment, created_by FROM versions WHERE typeof(comment) = 'blob' OR typeof(created_by) = 'blob' ORDER BY id",
  )) {
    for (const column of ["comment", "created_by"]) {
      const value = r[column];
      if (!(value instanceof Uint8Array)) continue;
      const place = sealContext(`versions.${column}`, r.id as Uint8Array);
      texts.push({ row: r.id as Uint8Array, column, maxPx: 0, place, plain: openSealed(old, place, value, true) });
    }
  }
  const previews: Opened[] = c.db
    .all("SELECT node_id, max_px, data FROM previews WHERE encryption IS NOT NULL ORDER BY node_id, max_px")
    .map((r) => {
      const place = sealContext("previews.data", r.node_id as Uint8Array, be32(Number(r.max_px)));
      return {
        row: r.node_id as Uint8Array,
        column: "data",
        maxPx: Number(r.max_px),
        place,
        plain: openSealed(old, place, r.data as Uint8Array, false),
      };
    });
  return { blobs, names, texts, previews, values: checkValues(c, old) };
}

/** The writes of rekey with the new key: the wrapping (its nonce first), then everything sealed again. */
function applyRekey(
  c: Core,
  p: RekeyPlan,
  old: DataKey,
  key: DataKey,
  wid: Id,
  s: Secret,
  derived: Derived | null,
  label: string,
  now: number,
): void {
  const { kdf, params, kek } = wrappingKdf(c, s, derived);
  const wrapped = sealWith(c.random.randomBytes(nonceSize), kek, key.id, wrappingContext(wid.raw), key.key);
  c.key = key;
  try {
    for (const n of p.names) {
      c.db.run(
        "UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?",
        c.seal(n.place, n.plain),
        c.nameMac(decodeUtf8(n.plain)!), // checked to be UTF-8; a leading U+FEFF is part of the name
        n.row,
      );
    }
    for (const t of p.texts)
      c.db.run(`UPDATE versions SET ${t.column} = ? WHERE id = ?`, c.seal(t.place, t.plain), t.row);
    for (const b of p.blobs) {
      b.newHash = checkBlob(c, b.hash, old, key).newHash;
      if (Buffer.compare(b.newHash!, b.hash) === 0) continue; // the same key again
      storeResealed(c, b);
      c.db.run("UPDATE versions SET blob_hash = ? WHERE blob_hash = ?", b.newHash, b.hash);
      c.db.run("DELETE FROM blobs WHERE hash = ?", b.hash);
    }
    for (const v of p.previews) {
      c.db.run(
        "UPDATE previews SET data = ? WHERE node_id = ? AND max_px = ?",
        c.seal(v.place, v.plain),
        v.row,
        v.maxPx,
      );
    }
    resealValues(c, p.values, old);
    c.db.run("DELETE FROM encryption_keys");
    c.db.run(
      "INSERT INTO encryption_keys (id, key_id, kdf, kdf_params, wrapped_key, label, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
      wid.raw,
      key.id,
      kdf,
      params,
      wrapped,
      label === "" ? null : label,
      now,
    );
  } finally {
    c.key = old;
  }
}

/**
 * rekey: a new data key, wrapped only with the given secret; every other
 * wrapping is removed and everything sealed is sealed again. With a
 * password it runs in two passes, as addKey: the checks and the draws up to
 * the salt (the data key, its key ID, the salt) in a read transaction,
 * Argon2id without a lock, then the checks again and the writes (the
 * wrapping's nonce, then the nonces of sealing again) in one write
 * transaction.
 */
export function rekey(c: Core, s: Secret, label: string): Id {
  enterWrite(c);
  const wid = c.ids.nextId();
  const now = c.now();
  let fresh: DataKey | null = null;
  let derived: Derived | null = null;
  try {
    if (s.password !== null) {
      c.transaction(false, () => {
        checkRekey(c, wid, s, label);
        fresh = newDataKey(c);
      });
      derived = derive(c, s.password);
    }
    let old: DataKey | null = null;
    c.transaction(true, () => {
      old = c.key; // after the transaction dropped a stale one
      const plan = checkRekey(c, wid, s, label);
      fresh ??= newDataKey(c);
      applyRekey(c, plan, old!, fresh, wid, s, derived, label, now);
    });
    c.key = fresh;
    fresh = null;
    (old as DataKey | null)?.wipe();
    return wid;
  } finally {
    (fresh as DataKey | null)?.wipe();
    (derived as Derived | null)?.kek.fill(0);
  }
}
