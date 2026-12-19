// The runner of conformance/crypto.json: the published test vectors of the
// primitives the format uses, and the derived keys and sealed values of
// SPECIFICATION 2.11, against this library's own cryptography.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { after, describe, it } from "node:test";
import {
  argon2id,
  DataKey,
  ed25519PublicKey,
  ed25519Sign,
  ed25519Verify,
  hkdfSha256,
  hmacSha256,
  openWith,
  sealContext,
  sealWith,
  xchacha20poly1305Open,
  xchacha20poly1305Seal,
} from "../../src/crypto.ts";
import { conformanceDir } from "../harness.ts";

type Hex = string;
const b = (h: Hex): Uint8Array => Uint8Array.from(Buffer.from(h, "hex"));
const h = (x: Uint8Array): Hex => Buffer.from(x).toString("hex");

interface Vectors {
  format: string;
  xchacha20poly1305: { source: string; key: Hex; nonce: Hex; plaintext: Hex; aad: Hex; ciphertext: Hex }[];
  hmac_sha256: { source: string; key: Hex; message: Hex; mac: Hex }[];
  hkdf_sha256: { source: string; ikm: Hex; salt: Hex; info: Hex; length: number; okm: Hex }[];
  ed25519: { source: string; private_key: Hex; public_key: Hex; message: Hex; signature: Hex }[];
  ed25519_verify: { source: string; case: string; public_key: Hex; message: Hex; signature: Hex; valid: boolean }[];
  argon2id: {
    source: string;
    password: string;
    salt: Hex;
    memory_kib: number;
    passes: number;
    lanes: number;
    output: Hex;
  }[];
  amqhora: {
    data_key: Hex;
    key_id: Hex;
    seal_key: Hex;
    name_key: Hex;
    content_key: Hex;
    name: string;
    name_mac: Hex;
    content: string;
    content_mac: Hex;
    sealed_name: { node: Hex; nonce: Hex; context: Hex; sealed: Hex };
    wrapped_key: {
      id: Hex;
      password: string;
      salt: Hex;
      memory_kib: number;
      passes: number;
      kek: Hex;
      nonce: Hex;
      context: Hex;
      wrapped: Hex;
    };
  };
}

const v = JSON.parse(readFileSync(join(conformanceDir, "crypto.json"), "utf8")) as Vectors;
assert.equal(v.format, "amqhora-crypto/1");

let total = 0;
describe("crypto.json", () => {
  after((t) => t.diagnostic(`crypto: ${total}/${total} run`));

  for (const c of v.xchacha20poly1305) {
    total++;
    it(`xchacha20poly1305: ${c.source}`, () => {
      const sealed = xchacha20poly1305Seal(b(c.key), b(c.nonce), b(c.plaintext), b(c.aad));
      assert.equal(h(sealed), c.ciphertext);
      assert.equal(h(xchacha20poly1305Open(b(c.key), b(c.nonce), sealed, b(c.aad))!), c.plaintext);
      const tampered = Uint8Array.from(sealed);
      tampered[0]! ^= 1;
      assert.equal(xchacha20poly1305Open(b(c.key), b(c.nonce), tampered, b(c.aad)), null);
    });
  }
  for (const c of v.hmac_sha256) {
    total++;
    it(`hmac_sha256: ${c.source}`, () => assert.equal(h(hmacSha256(b(c.key), b(c.message))), c.mac));
  }
  for (const c of v.hkdf_sha256) {
    total++;
    it(`hkdf_sha256: ${c.source}`, () => assert.equal(h(hkdfSha256(b(c.ikm), b(c.salt), b(c.info), c.length)), c.okm));
  }
  for (const c of v.ed25519) {
    total++;
    it(`ed25519: ${c.source}`, () => {
      assert.equal(h(ed25519PublicKey(b(c.private_key))), c.public_key);
      assert.equal(h(ed25519Sign(b(c.private_key), b(c.message))), c.signature);
      assert.equal(ed25519Verify(b(c.public_key), b(c.message), b(c.signature)), true);
    });
  }
  for (const c of v.ed25519_verify) {
    total++;
    it(`ed25519_verify: ${c.source} (${c.case})`, () =>
      assert.equal(ed25519Verify(b(c.public_key), b(c.message), b(c.signature)), c.valid));
  }
  for (const c of v.argon2id) {
    total++;
    it(`argon2id: ${c.source}, ${c.memory_kib} KiB`, () => {
      assert.equal(c.lanes, 1);
      const out = argon2id(new TextEncoder().encode(c.password), b(c.salt), c.memory_kib, c.passes);
      assert.equal(h(out), c.output);
    });
  }
  total++;
  it("amqhora: derived keys, MACs and sealed values", () => {
    const a = v.amqhora;
    const key = new DataKey(b(a.key_id), b(a.data_key));
    assert.equal(h(key.seal), a.seal_key);
    assert.equal(h(key.name), a.name_key);
    assert.equal(h(key.content), a.content_key);
    assert.equal(h(hmacSha256(key.name, new TextEncoder().encode(a.name))), a.name_mac);
    assert.equal(h(hmacSha256(key.content, new TextEncoder().encode(a.content))), a.content_mac);

    const s = a.sealed_name;
    const nameContext = sealContext("nodes.name", b(s.node));
    assert.equal(h(nameContext), s.context);
    const sealed = sealWith(b(s.nonce), key.seal, key.id, nameContext, new TextEncoder().encode(a.name));
    assert.equal(h(sealed), s.sealed);
    assert.equal(new TextDecoder().decode(openWith(key.seal, key.id, nameContext, sealed)!), a.name);
    assert.equal(openWith(key.seal, key.id, sealContext("nodes.name", b(a.key_id)), sealed), null);

    const w = a.wrapped_key;
    const kek = argon2id(new TextEncoder().encode(w.password), b(w.salt), w.memory_kib, w.passes);
    assert.equal(h(kek), w.kek);
    const wrapContext = sealContext("encryption_keys.wrapped_key", b(w.id));
    assert.equal(h(wrapContext), w.context);
    const wrapped = sealWith(b(w.nonce), kek, key.id, wrapContext, key.key);
    assert.equal(h(wrapped), w.wrapped);
    assert.equal(h(openWith(kek, key.id, wrapContext, wrapped)!), a.data_key);
  });
});
