// The cryptography of the format (SPECIFICATION 2.10, 2.11), all on
// node:crypto: XChaCha20-Poly1305 (HChaCha20 here, then OpenSSL's
// ChaCha20-Poly1305), HMAC-SHA-256, HKDF-SHA-256, Argon2id and Ed25519.
// OpenSSL's Ed25519 verification is the strict one the format needs: it
// rejects S ≥ L, non-canonical and small-order points, and checks the
// cofactorless equation (conformance/crypto.json, ed25519_verify).

import {
  argon2Sync,
  createCipheriv,
  createDecipheriv,
  createHmac,
  createPrivateKey,
  createPublicKey,
  hkdfSync,
  sign,
  verify,
} from "node:crypto";

export const keyIdSize = 16;
export const nonceSize = 24;
export const tagSize = 16;
export const sealedVersion = 0x01;
/** Version byte, key ID, nonce and tag: 57 bytes. */
export const sealedOverhead = 1 + keyIdSize + nonceSize + tagSize;
/** The size of the data key and of raw app keys: 256 bits. */
export const dataKeySize = 32;
export const saltSize = 16;

const u32 = (b: Uint8Array, i: number): number =>
  (b[i]! | (b[i + 1]! << 8) | (b[i + 2]! << 16) | (b[i + 3]! << 24)) >>> 0;

const rotl = (x: number, n: number): number => ((x << n) | (x >>> (32 - n))) >>> 0;

/** HChaCha20 (draft-irtf-cfrg-xchacha-03, 2.2): a subkey from the key and the first 16 bytes of the nonce. */
function hchacha20(key: Uint8Array, nonce16: Uint8Array): Uint8Array {
  const s = new Uint32Array(16);
  s[0] = 0x61707865;
  s[1] = 0x3320646e;
  s[2] = 0x79622d32;
  s[3] = 0x6b206574;
  for (let i = 0; i < 8; i++) s[4 + i] = u32(key, 4 * i);
  for (let i = 0; i < 4; i++) s[12 + i] = u32(nonce16, 4 * i);
  const qr = (a: number, b: number, c: number, d: number): void => {
    s[a] = (s[a]! + s[b]!) >>> 0;
    s[d] = rotl(s[d]! ^ s[a]!, 16);
    s[c] = (s[c]! + s[d]!) >>> 0;
    s[b] = rotl(s[b]! ^ s[c]!, 12);
    s[a] = (s[a]! + s[b]!) >>> 0;
    s[d] = rotl(s[d]! ^ s[a]!, 8);
    s[c] = (s[c]! + s[d]!) >>> 0;
    s[b] = rotl(s[b]! ^ s[c]!, 7);
  };
  for (let i = 0; i < 10; i++) {
    qr(0, 4, 8, 12);
    qr(1, 5, 9, 13);
    qr(2, 6, 10, 14);
    qr(3, 7, 11, 15);
    qr(0, 5, 10, 15);
    qr(1, 6, 11, 12);
    qr(2, 7, 8, 13);
    qr(3, 4, 9, 14);
  }
  const out = new Uint8Array(32);
  const view = new DataView(out.buffer);
  for (let i = 0; i < 4; i++) {
    view.setUint32(4 * i, s[i]!, true);
    view.setUint32(16 + 4 * i, s[12 + i]!, true);
  }
  return out;
}

function ietf(key: Uint8Array, nonce: Uint8Array): [Uint8Array, Uint8Array] {
  if (key.length !== 32 || nonce.length !== nonceSize)
    throw new RangeError("XChaCha20 takes a 32-byte key and a 24-byte nonce");
  const sub = hchacha20(key, nonce.subarray(0, 16));
  const n = new Uint8Array(12);
  n.set(nonce.subarray(16), 4);
  return [sub, n];
}

/** XChaCha20-Poly1305: the ciphertext followed by its 16-byte tag. */
export function xchacha20poly1305Seal(
  key: Uint8Array,
  nonce: Uint8Array,
  plain: Uint8Array,
  aad: Uint8Array,
): Uint8Array {
  const [sub, n] = ietf(key, nonce);
  const cipher = createCipheriv("chacha20-poly1305", sub, n, { authTagLength: tagSize });
  cipher.setAAD(aad, { plaintextLength: plain.length });
  const out = Buffer.concat([cipher.update(plain), cipher.final(), cipher.getAuthTag()]);
  sub.fill(0);
  return new Uint8Array(out.buffer, out.byteOffset, out.length);
}

/** Opens what xchacha20poly1305Seal sealed; null if it does not open. */
export function xchacha20poly1305Open(
  key: Uint8Array,
  nonce: Uint8Array,
  sealed: Uint8Array,
  aad: Uint8Array,
): Uint8Array | null {
  if (sealed.length < tagSize) return null;
  const [sub, n] = ietf(key, nonce);
  try {
    const decipher = createDecipheriv("chacha20-poly1305", sub, n, { authTagLength: tagSize });
    decipher.setAAD(aad, { plaintextLength: sealed.length - tagSize });
    decipher.setAuthTag(sealed.subarray(sealed.length - tagSize));
    const out = Buffer.concat([decipher.update(sealed.subarray(0, sealed.length - tagSize)), decipher.final()]);
    return new Uint8Array(out.buffer, out.byteOffset, out.length);
  } catch {
    return null;
  } finally {
    sub.fill(0);
  }
}

export function hmacSha256(key: Uint8Array, data: Uint8Array): Uint8Array {
  return new Uint8Array(createHmac("sha256", key).update(data).digest());
}

export function hkdfSha256(ikm: Uint8Array, salt: Uint8Array, info: Uint8Array, length: number): Uint8Array {
  return new Uint8Array(hkdfSync("sha256", ikm, salt, info, length));
}

/** Argon2id (RFC 9106, version 0x13), one lane, 32 bytes. */
export function argon2id(password: Uint8Array, salt: Uint8Array, memoryKiB: number, passes: number): Uint8Array {
  return new Uint8Array(
    argon2Sync("argon2id", {
      message: password,
      nonce: salt,
      parallelism: 1,
      tagLength: 32,
      memory: memoryKiB,
      passes,
    }),
  );
}

const pkcs8Ed25519 = Buffer.from("302e020100300506032b657004220420", "hex");
const spkiEd25519 = Buffer.from("302a300506032b6570032100", "hex");

function privateKey(seed: Uint8Array): ReturnType<typeof createPrivateKey> {
  if (seed.length !== 32) throw new RangeError("an Ed25519 private key has 32 bytes");
  return createPrivateKey({ key: Buffer.concat([pkcs8Ed25519, seed]), format: "der", type: "pkcs8" });
}

/** The public key of an Ed25519 private key (its 32-byte seed). */
export function ed25519PublicKey(seed: Uint8Array): Uint8Array {
  const der = createPublicKey(privateKey(seed)).export({ format: "der", type: "spki" });
  return new Uint8Array(der.subarray(der.length - 32));
}

export function ed25519Sign(seed: Uint8Array, message: Uint8Array): Uint8Array {
  return new Uint8Array(sign(null, message, privateKey(seed)));
}

/** Strict Ed25519 verification; false for a key that is no point or of the wrong size. */
export function ed25519Verify(publicKey: Uint8Array, message: Uint8Array, signature: Uint8Array): boolean {
  if (publicKey.length !== 32 || signature.length !== 64) return false;
  try {
    const key = createPublicKey({ key: Buffer.concat([spkiEd25519, publicKey]), format: "der", type: "spki" });
    return verify(null, message, key, signature);
  } catch {
    return false;
  }
}

const utf8 = (s: string): Uint8Array => new TextEncoder().encode(s);

/** The unlocked data key with the keys HKDF derives from it (SPECIFICATION 2.11). */
export class DataKey {
  readonly id: Uint8Array;
  readonly key: Uint8Array;
  readonly seal: Uint8Array;
  readonly name: Uint8Array;
  readonly content: Uint8Array;

  constructor(id: Uint8Array, key: Uint8Array) {
    this.id = id;
    this.key = key;
    const empty = new Uint8Array();
    this.seal = hkdfSha256(key, empty, utf8("amqhora/1 seal"), 32);
    this.name = hkdfSha256(key, empty, utf8("amqhora/1 name"), 32);
    this.content = hkdfSha256(key, empty, utf8("amqhora/1 content"), 32);
  }

  wipe(): void {
    for (const b of [this.key, this.seal, this.name, this.content]) b.fill(0);
  }
}

/** The associated data that binds a sealed value to its place: "table.column", a zero byte, then the row's key. */
export function sealContext(column: string, ...row: Uint8Array[]): Uint8Array {
  return Buffer.concat([Buffer.from(column, "utf8"), Buffer.from([0]), ...row]);
}

export function be64(n: number | bigint): Uint8Array {
  const b = Buffer.alloc(8);
  b.writeBigInt64BE(BigInt(n));
  return b;
}

export function be32(n: number): Uint8Array {
  const b = Buffer.alloc(4);
  b.writeUInt32BE(n >>> 0);
  return b;
}

/** A sealed value: version byte, key ID, nonce, then the ciphertext with its tag; header and context are the associated data. */
export function sealWith(
  nonce: Uint8Array,
  key: Uint8Array,
  keyId: Uint8Array,
  context: Uint8Array,
  plain: Uint8Array,
): Uint8Array {
  const header = new Uint8Array(1 + keyIdSize);
  header[0] = sealedVersion;
  header.set(keyId, 1);
  const sealed = xchacha20poly1305Seal(key, nonce, plain, Buffer.concat([header, context]));
  return new Uint8Array(Buffer.concat([header, nonce, sealed]));
}

/** The plain bytes of a sealed value; null if it is damaged, sealed with another key or for another place. */
export function openWith(
  key: Uint8Array,
  keyId: Uint8Array,
  context: Uint8Array,
  sealed: Uint8Array,
): Uint8Array | null {
  if (sealed.length < sealedOverhead || sealed[0] !== sealedVersion) return null;
  for (let i = 0; i < keyIdSize; i++) if (sealed[1 + i] !== keyId[i]) return null;
  const header = sealed.subarray(0, 1 + keyIdSize);
  const nonce = sealed.subarray(1 + keyIdSize, 1 + keyIdSize + nonceSize);
  return xchacha20poly1305Open(
    key,
    nonce,
    sealed.subarray(1 + keyIdSize + nonceSize),
    Buffer.concat([header, context]),
  );
}
