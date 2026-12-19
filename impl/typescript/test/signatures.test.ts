// What the conformance tests cannot reach about signatures: forged
// signatures and payloads, rows of the reserved scheme cms, signers that
// fail, sign wrongly or are slow while another connection writes, the MACs
// a sealed version's payload holds, and the bytes of the canonical JSON.

import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { join } from "node:path";
import { describe, it } from "node:test";
import {
  type Container,
  ed25519Signer,
  Id,
  InvalidArgumentError,
  memory,
  type Signer,
  verifyEd25519,
} from "../src/index.ts";
import { createForTesting, dumpForTesting, openForTesting } from "../src/testing.ts";
import { bytes, codeOf, tempDir, text } from "./helpers.ts";
import { rawSql } from "./raw.ts";

const dir = tempDir();
let n = 0;
const newPath = (): string => join(dir, `s${++n}.amqhora`);
const cheap = { argon2: { memoryKiB: 8, passes: 1 } };
const newKey = (): Signer => ed25519Signer(randomBytes(32));

/** A container with a file "a.txt" whose version holds "hello". */
function withFile(path: string = memory): [Container, Id, Id] {
  const c = createForTesting(path, cheap);
  const file = c.createFile(Id.root, "a.txt");
  const v = c.write(file, bytes("hello"), { mediaType: "text/plain" });
  return [c, file, v];
}

describe("signatures", () => {
  it("sign versions and the container, and see the container change", () => {
    const key = newKey();
    const [c, file, v] = withFile();
    try {
      const sig = c.signatures.signVersion(file, v, key, "Jane");
      const whole = c.signatures.signContainer(key);
      assert.equal(c.signatures.verify(sig), "valid");
      assert.equal(c.signatures.verify(whole), "valid");
      const all = c.signatures.all();
      assert.equal(all.length, 2);
      assert.equal(all[0]!.signer, "Jane");
      assert.equal(all[1]!.version, null);
      assert.equal(all[1]!.signer, "");
      assert.deepEqual(
        c.signatures.of(v).map((s) => s.id.hex),
        [sig.hex],
      );
      c.write(file, bytes("changed"), { mediaType: "text/plain" });
      assert.equal(c.signatures.verify(whole), "changed");
      assert.equal(c.signatures.verify(sig), "valid");
    } finally {
      c.close();
    }
  });

  it("are checked: INVALID_TEXT, NOT_A_FILE, NOT_FOUND, IN_TRASH", () => {
    const key = newKey();
    const [c, file, v] = withFile();
    try {
      const long = "x".repeat(1025);
      assert.equal(
        codeOf(() => c.signatures.signVersion(file, v, key, long)),
        "INVALID_TEXT",
      );
      assert.equal(
        codeOf(() => c.signatures.signContainer(key, long)),
        "INVALID_TEXT",
      );
      assert.equal(
        codeOf(() => c.signatures.signVersion(Id.root, v, key)),
        "NOT_A_FILE",
      );
      assert.equal(
        codeOf(() => c.signatures.signVersion(file, Id.root, key)),
        "NOT_FOUND",
      );
      c.setKeepCopies(file, null);
      c.write(file, bytes("two"), { mediaType: "text/plain" });
      c.trash.deleteVersion(file, v);
      assert.equal(
        codeOf(() => c.signatures.signVersion(file, v, key)),
        "IN_TRASH",
      );
      assert.equal(
        codeOf(() => c.signatures.signVersion(file, v, key, "x".repeat(1024))),
        "IN_TRASH",
      );
    } finally {
      c.close();
    }
  });

  it("take only Ed25519 keys", () => {
    const c = createForTesting(memory, cheap);
    try {
      for (const key of [null, undefined, {}, { publicKey: new Uint8Array(32) }, { sign: () => new Uint8Array(64) }]) {
        assert.throws(() => c.signatures.signContainer(key as unknown as Signer), InvalidArgumentError);
      }
      assert.throws(() => ed25519Signer(new Uint8Array(31)), InvalidArgumentError);
      assert.deepEqual(c.signatures.all(), []);
    } finally {
      c.close();
    }
  });

  it("are refused if they do not verify with the signer's public key, and change nothing", () => {
    const [c, file, v] = withFile();
    try {
      const before = dumpForTesting(c);
      const other = newKey();
      const mismatched: Signer = { publicKey: newKey().publicKey, sign: other.sign };
      const garbage: Signer = { publicKey: other.publicKey, sign: () => bytes("not a signature") };
      for (const key of [mismatched, garbage]) {
        assert.throws(() => c.signatures.signVersion(file, v, key), InvalidArgumentError);
        assert.throws(() => c.signatures.signContainer(key), InvalidArgumentError);
      }
      assert.deepEqual(dumpForTesting(c), before);
    } finally {
      c.close();
    }
  });

  it("fail with the signer's error and change nothing", () => {
    const [c, file, v] = withFile();
    try {
      const refused = new Error("the card was removed");
      const key: Signer = {
        publicKey: newKey().publicKey,
        sign: () => {
          throw refused;
        },
      };
      const before = dumpForTesting(c);
      assert.throws(
        () => c.signatures.signVersion(file, v, key),
        (e) => e === refused,
      );
      assert.throws(
        () => c.signatures.signContainer(key),
        (e) => e === refused,
      );
      assert.deepEqual(dumpForTesting(c), before);
    } finally {
      c.close();
    }
  });

  it("run the signer without the write lock; a change meanwhile that fails a check fails the signing", () => {
    const path = newPath();
    const [c, file, version] = withFile(path);
    const other = openForTesting(path, cheap);
    try {
      c.setKeepCopies(file, null);
      const key = newKey();
      let during = (): void => other.properties.set("k", "v");
      const slow: Signer = {
        publicKey: key.publicKey,
        sign: (m) => {
          during();
          return key.sign(m);
        },
      };
      const sid = c.signatures.signVersion(file, version, slow);
      assert.equal(c.signatures.verify(sid), "valid");
      assert.equal(c.properties.get("k"), "v");
      // the version goes to the trash while the key signs: the second pass fails
      during = () => {
        other.write(file, bytes("newer"), { mediaType: "text/plain" });
        other.trash.deleteVersion(file, version);
      };
      const before = c.signatures.all().length;
      assert.equal(
        codeOf(() => c.signatures.signVersion(file, version, slow)),
        "IN_TRASH",
      );
      assert.equal(c.signatures.all().length, before);
    } finally {
      other.close();
      c.close();
    }
  });

  it("are invalid when the signature or the payload is changed", () => {
    const key = newKey();
    const path = newPath();
    const [c, file, v] = withFile(path);
    const sig = c.signatures.signVersion(file, v, key);
    const whole = c.signatures.signContainer(key);
    c.close();
    const verify = (id: Id): string => {
      const d = openForTesting(path);
      try {
        return d.signatures.verify(id);
      } finally {
        d.close();
      }
    };
    rawSql(path, "UPDATE signatures SET signature = zeroblob(64) WHERE scope = 'container'");
    assert.equal(verify(whole), "invalid");
    rawSql(
      path,
      "UPDATE signatures SET payload = CAST(replace(CAST(payload AS TEXT), 'text/plain', 'text/html') AS BLOB) " +
        "WHERE scope = 'version'",
    );
    assert.equal(verify(sig), "invalid");
  });

  it("of the reserved scheme cms dump without a public key and need a newer library to verify", () => {
    const path = newPath();
    createForTesting(path).close();
    rawSql(
      path,
      "INSERT INTO signatures (id, scope, scheme, payload, signature, created_at) " +
        "VALUES (x'0190000000007000800000000000000a', 'container', 'cms', x'7b7d', x'00', 0)",
    );
    const c = openForTesting(path);
    try {
      const d = dumpForTesting(c);
      assert.equal(d.signatures.length, 1);
      assert.equal(d.signatures[0]!.public_key, null);
      assert.ok(JSON.stringify(d.signatures).includes('"public_key":null'));
      assert.equal(
        codeOf(() => c.signatures.verify(Id.parse("0190000000007000800000000000000a"))),
        "UNSUPPORTED_VERSION",
      );
      assert.equal(c.signatures.all()[0]!.publicKey, null);
    } finally {
      c.close();
    }
  });

  it("of sealed versions sign the MACs of comment and author, which need the key", () => {
    const key = newKey();
    const c = createForTesting(memory, cheap);
    try {
      c.encryption.addPassword("pw");
      const f = c.createFile(Id.root, "f");
      const v = c.write(f, bytes("x"), { mediaType: "text/plain", sealing: "sealed", comment: "secret note" });
      const sig = c.signatures.signVersion(f, v, key);
      const payload = text(c.signatures.all()[0]!.payload)!;
      assert.ok(payload.includes('"comment_mac":"') && !payload.includes("secret note"), payload);
      c.encryption.lock();
      assert.equal(
        codeOf(() => c.signatures.verify(sig)),
        "LOCKED",
      );
      assert.equal(
        codeOf(() => c.signatures.signVersion(f, v, key)),
        "LOCKED",
      );
      // without a comment or author, no key is needed
      c.encryption.unlock("pw");
      const w = c.write(f, bytes("y"), { mediaType: "text/plain", sealing: "sealed" });
      c.encryption.lock();
      assert.equal(c.signatures.verify(c.signatures.signVersion(f, w, key)), "valid");
    } finally {
      c.close();
    }
  });

  it("sign RFC 8785 JSON: keys sorted, strings escaped as JSON.stringify does", () => {
    const [c, file] = withFile();
    try {
      const comment = 'q"\\\b\t\n\f\r\u0001\u007fé﻿';
      const v = c.write(file, bytes("x"), { mediaType: "text/plain", comment, author: "A" });
      c.signatures.signVersion(file, v, newKey());
      const payload = text(c.signatures.of(v)[0]!.payload)!;
      assert.ok(payload.startsWith('{"blob_hash":"'), payload);
      assert.ok(payload.includes(`"comment":"q\\"\\\\\\b\\t\\n\\f\\r\\u0001\u007fé﻿","created_at":`), payload);
      assert.ok(payload.includes('"created_by":"A","media_type":"text/plain","node_id":"'), payload);
      assert.deepEqual(Object.keys(JSON.parse(payload) as object), [
        "blob_hash",
        "comment",
        "created_at",
        "created_by",
        "media_type",
        "node_id",
        "scope",
        "size",
        "version_id",
      ]);
    } finally {
      c.close();
    }
  });
});

describe("verifyEd25519", () => {
  it("accepts a signature of the message and nothing else", () => {
    const signer = ed25519Signer(new Uint8Array(32).fill(1));
    const message = bytes("message");
    const signature = signer.sign(message) as Uint8Array;
    assert.equal(verifyEd25519(signer.publicKey, message, signature), true);
    assert.equal(verifyEd25519(signer.publicKey, bytes("other"), signature), false);
    const flipped = Uint8Array.from(signature);
    flipped[0]! ^= 1;
    assert.equal(verifyEd25519(signer.publicKey, message, flipped), false);
    assert.equal(verifyEd25519(signer.publicKey.subarray(1), message, signature), false);
    assert.equal(verifyEd25519(signer.publicKey, message, signature.subarray(1)), false);
    // not a point of the curve
    assert.equal(verifyEd25519(new Uint8Array(32).fill(0xff), message, signature), false);
  });
});
