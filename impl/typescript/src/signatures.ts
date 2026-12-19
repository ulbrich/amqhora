// Signatures (SPECIFICATION 2.10): Ed25519 signatures of one version or of
// the whole container, over a payload in RFC 8785 canonical JSON.

import { type Core, hex, idOf, idOrNull, storedText, time, type Version } from "./core.ts";
import { ed25519PublicKey, ed25519Sign, ed25519Verify, hmacSha256 } from "./crypto.ts";
import { ensure, fail, invalidArgument } from "./errors.ts";
import type { Id } from "./id.ts";
import { checkSignature } from "./rows.ts";
import { maxCreatedByBytes, utf8, utf8Length } from "./validation.ts";

/** What verify finds: correct and current; correct, of a container that changed since; or wrong. */
export type SignatureStatus = "valid" | "changed" | "invalid";

/**
 * An Ed25519 key that signs. It may be slow (a card, a remote service): it
 * never runs while the library holds a lock of the file.
 */
export interface Signer {
  /** The 32-byte public key. */
  readonly publicKey: Uint8Array;
  /** The 64-byte Ed25519 signature of the message. */
  sign(message: Uint8Array): Uint8Array;
}

/** A signer from an Ed25519 private key, its 32-byte seed (RFC 8032). */
export function ed25519Signer(privateKey: Uint8Array): Signer {
  const seed = Uint8Array.from(privateKey);
  if (seed.length !== 32) invalidArgument("an Ed25519 private key has 32 bytes");
  return { publicKey: ed25519PublicKey(seed), sign: (m) => ed25519Sign(seed, m) };
}

/** Strict Ed25519 verification, as libsodium's crypto_sign_verify_detached (SPECIFICATION 2.10). */
export function verifyEd25519(publicKey: Uint8Array, message: Uint8Array, signature: Uint8Array): boolean {
  return ed25519Verify(publicKey, message, signature);
}

/** A signature of one version or of the whole container; whether its key is trusted is the app's decision. */
export interface Signature {
  readonly id: Id;
  /** null for a signature of the container. */
  readonly version: Id | null;
  /** "ed25519"; "cms" is reserved: verify gives UNSUPPORTED_VERSION. */
  readonly scheme: string;
  /** Display name; empty if none. */
  readonly signer: string;
  /** null for a scheme without one. */
  readonly publicKey: Uint8Array | null;
  /** The exact signed bytes: RFC 8785 JSON. */
  readonly payload: Uint8Array;
  readonly signature: Uint8Array;
  readonly createdAt: number;
}

/** Thrown by signVersion and signContainer if what they signed changed while the signer ran: sign again. */
export class SignedChangedError extends Error {
  constructor() {
    super("the container changed while signing; sign again");
    this.name = "SignedChangedError";
  }
}

type Json = string | number | Json[] | { [key: string]: Json };

/** RFC 8785 for strings, integers, arrays and objects with ASCII keys (JSON.stringify writes strings as it says). */
function jcs(v: Json): string {
  if (typeof v === "string") return JSON.stringify(v);
  if (typeof v === "number") {
    if (!Number.isSafeInteger(v)) throw new Error("internal error: no canonical JSON for a number that is no integer");
    return String(v);
  }
  if (Array.isArray(v)) return `[${v.map(jcs).join(",")}]`;
  const keys = Object.keys(v).sort();
  return `{${keys.map((k) => `${JSON.stringify(k)}:${jcs(v[k]!)}`).join(",")}}`;
}

function checkSigner(signer: string): void {
  ensure(
    typeof signer === "string" && signer.isWellFormed() && utf8Length(signer) <= maxCreatedByBytes,
    "INVALID_TEXT",
    `the signer's name is longer than ${maxCreatedByBytes} bytes or not valid Unicode`,
  );
}

/** Whether a version stores a comment or an author. */
function hasText(c: Core, v: Version): boolean {
  return c.db.flag("SELECT comment IS NOT NULL OR created_by IS NOT NULL FROM versions WHERE id = ?", v.id.raw);
}

/**
 * What a signature of v covers: of a sealed version's comment and author
 * only their MACs, which need the key (LOCKED without it).
 */
export function versionPayload(c: Core, v: Version): Uint8Array {
  const fields: { [key: string]: Json } = {
    scope: "version",
    node_id: v.file.toString(),
    version_id: v.id.toString(),
    blob_hash: v.hash,
    size: v.size,
    media_type: v.mediaType,
    created_at: v.createdAt,
  };
  for (const [key, text] of [
    ["comment", v.comment],
    ["created_by", v.createdBy],
  ] as const) {
    if (text === null || text === "") continue;
    if (v.sealed) {
      if (c.key === null) fail("LOCKED", "the container is locked");
      fields[`${key}_mac`] = hex(hmacSha256(c.key.content, utf8(text)));
    } else {
      fields[key] = text;
    }
  }
  return utf8(jcs(fields));
}

/** What a signature of the container at the time `now` covers: every file outside the trash with content, by node ID. */
function containerPayload(c: Core, now: number): Uint8Array {
  const files: Json[] = [];
  for (const r of c.db.all(
    "SELECT n.id, n.head_version_id, v.blob_hash FROM nodes n JOIN versions v ON v.id = n.head_version_id " +
      "WHERE n.type = 'file' ORDER BY n.id",
  )) {
    const node = idOf(r.id ?? null);
    const head = idOf(r.head_version_id ?? null);
    if (c.inTrash(node)) continue;
    files.push({ node_id: node.toString(), version_id: head.toString(), blob_hash: hex(r.blob_hash as Uint8Array) });
  }
  return utf8(jcs({ scope: "container", container_id: c.info.containerId.toString(), signed_at: now, files }));
}

function checkSignVersion(c: Core, file: Id, version: Id, signer: string): Uint8Array {
  checkSigner(signer); // INVALID_TEXT
  const n = c.file(file); // NOT_FOUND, NOT_A_FILE
  const v = c.versionOf(n, version); // NOT_FOUND
  ensure(v.deletedAt === null, "IN_TRASH", `version ${version} is in the trash`);
  if (v.sealed && hasText(c, v)) c.requireKey(); // NOT_ENCRYPTED, LOCKED
  return versionPayload(c, v);
}

function signerKey(key: Signer): Uint8Array {
  if (key === null || typeof key !== "object" || typeof key.sign !== "function") invalidArgument("no signing key");
  const pub = key.publicKey;
  if (!(pub instanceof Uint8Array) || pub.length !== 32) invalidArgument("the signing key is not an Ed25519 key");
  return Uint8Array.from(pub);
}

/**
 * Runs the checks in a read transaction, signs without a lock, then runs
 * the same checks again in the write transaction before storing. The ID and
 * the time are drawn once, before the first check.
 */
function signTwice(c: Core, version: Id | null, signer: string, key: Signer, checks: (now: number) => Uint8Array): Id {
  c.enter();
  const pub = signerKey(key);
  let sid: Id | undefined;
  let now = 0;
  const check = (): Uint8Array => {
    c.checkNewId(sid!); // ID_TAKEN, HARD_DELETED
    return checks(now);
  };
  const payload = c.view(() => {
    sid = c.ids.nextId();
    now = c.now();
    return check();
  });
  const sig = key.sign(payload);
  if (!(sig instanceof Uint8Array) || !ed25519Verify(pub, payload, sig))
    invalidArgument("the signer's signature does not verify with its public key");
  c.change(() => {
    const again = check();
    if (Buffer.compare(again, payload) !== 0) throw new SignedChangedError();
    c.db.run(
      "INSERT INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, created_at) " +
        "VALUES (?, ?, ?, 'ed25519', ?, ?, ?, ?, ?)",
      sid!.raw,
      version === null ? "container" : "version",
      version?.raw ?? null,
      signer === "" ? null : signer,
      pub,
      payload,
      Uint8Array.from(sig),
      now,
    );
  });
  return sid!;
}

export function signVersion(c: Core, file: Id, version: Id, key: Signer, signer: string): Id {
  return signTwice(c, version, signer, key, () => checkSignVersion(c, file, version, signer));
}

export function signContainer(c: Core, key: Signer, signer: string): Id {
  return signTwice(c, null, signer, key, (now) => {
    checkSigner(signer); // INVALID_TEXT
    return containerPayload(c, now);
  });
}

function signatures(c: Core, where: string, ...params: Uint8Array[]): Signature[] {
  return c.db
    .allBig(
      "SELECT id, CAST(scope AS BLOB) AS scope, version_id, CAST(scheme AS BLOB) AS scheme, " +
        "CAST(signer AS BLOB) AS signer, public_key, payload, " +
        `signature, created_at FROM signatures ${where}`,
      ...params,
    )
    .map((r) => {
      checkSignature({
        id: r.id ?? null,
        scope: r.scope ?? null,
        version: r.version_id ?? null,
        scheme: r.scheme ?? null,
        signer: r.signer ?? null,
        publicKey: r.public_key ?? null,
        signature: r.signature ?? null,
      });
      return {
        id: idOf(r.id ?? null),
        version: idOrNull(r.version_id ?? null),
        scheme: storedText(r.scheme ?? null),
        signer: r.signer === null ? "" : storedText(r.signer!),
        publicKey: (r.public_key as Uint8Array | null) ?? null,
        payload: r.payload as Uint8Array,
        signature: r.signature as Uint8Array,
        createdAt: time(r.created_at ?? null),
      };
    });
}

export function verify(c: Core, id: Id): SignatureStatus {
  return c.view(() => {
    const found = signatures(c, "WHERE id = ?", id.raw);
    if (found.length === 0) fail("NOT_FOUND", `no signature ${id}`);
    const g = found[0]!;
    let v: Version | null = null;
    if (g.version !== null) {
      v = c.version(g.version);
      if (v.sealed && hasText(c, v)) c.requireKey(); // NOT_ENCRYPTED, LOCKED
    }
    if (g.scheme !== "ed25519")
      fail("UNSUPPORTED_VERSION", `${g.scheme} signatures need a newer version of this library`);
    if (!ed25519Verify(g.publicKey ?? new Uint8Array(), g.payload, g.signature)) return "invalid";
    const now = v === null ? containerPayload(c, g.createdAt) : versionPayload(c, v);
    if (Buffer.compare(now, g.payload) === 0) return "valid";
    return v === null ? "changed" : "invalid";
  });
}

/** Every signature, oldest first. */
export function allSignatures(c: Core): Signature[] {
  return c.view(() => signatures(c, "ORDER BY created_at, id"));
}

/** The signatures of one version, oldest first. */
export function signaturesOf(c: Core, version: Id): Signature[] {
  return c.view(() => {
    c.version(version);
    return signatures(c, "WHERE version_id = ? ORDER BY created_at, id", version.raw);
  });
}

/** The signatures of the dump. */
export function dumpSignatures(c: Core): {
  id: string;
  scope: string;
  version: string | null;
  scheme: string;
  signer: string | null;
  public_key: string | null;
  payload: string;
  created_at: number;
}[] {
  return c.db
    .allBig(
      "SELECT id, CAST(scope AS BLOB) AS scope, version_id, CAST(scheme AS BLOB) AS scheme, " +
        "CAST(signer AS BLOB) AS signer, public_key, CAST(payload AS BLOB) AS payload, created_at FROM signatures ORDER BY id",
    )
    .map((r) => ({
      id: hex(r.id as Uint8Array),
      scope: storedText(r.scope ?? null),
      version: r.version_id === null ? null : hex(r.version_id as Uint8Array),
      scheme: storedText(r.scheme ?? null),
      signer: r.signer === null ? null : storedText(r.signer!),
      public_key: r.public_key === null ? null : hex(r.public_key as Uint8Array),
      payload: storedText(r.payload ?? null),
      created_at: Number(r.created_at),
    }));
}
