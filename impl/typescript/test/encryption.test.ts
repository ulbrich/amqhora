// What the conformance tests cannot reach about keys, sealing, previews,
// signatures, node properties and search: damaged key parameters, values
// moved to another row, a key that changes while content is staged, another
// connection that rekeys or writes the search index, signers that fail.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, it } from "node:test";
import { Worker } from "node:worker_threads";
import { coreOf } from "../src/container.ts";
import { DataKey, sealContext } from "../src/crypto.ts";
import {
  AmqhoraError,
  Container,
  ed25519Signer,
  Id,
  InvalidArgumentError,
  memory,
  type RandomSource,
  type Signer,
} from "../src/index.ts";
import { createForTesting, openForTesting } from "../src/testing.ts";
import { bytes, codeOf, dbOf, tempDir, text } from "./helpers.ts";
import { dbSnapshot, rawSql, withoutTrigger } from "./raw.ts";

const dir = tempDir();
let n = 0;
const newPath = (): string => join(dir, `e${++n}.amqhora`);
const cheap = { argon2: { memoryKiB: 8, passes: 1 } };

/** A closed container with the password "pw". */
function withPassword(): string {
  const path = newPath();
  const c = createForTesting(path, cheap);
  c.encryption.addPassword("pw");
  c.close();
  return path;
}

function unlockCode(path: string, password = "pw"): string {
  const c = openForTesting(path, cheap);
  try {
    return codeOf(() => c.encryption.unlock(password));
  } finally {
    c.close();
  }
}

const png = Uint8Array.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3]);

describe("key parameters", () => {
  const salt = '"00112233445566778899aabbccddeeff"';
  const cases: [string, string, string][] = [
    ["as written", `{"salt":${salt},"memory_kib":8,"passes":1,"lanes":1}`, "WRONG_KEY"],
    ["upper-case hex", '{"salt":"00112233445566778899AABBCCDDEEFF","memory_kib":8,"passes":1,"lanes":1}', "WRONG_KEY"],
    ["other members ignored", `{"salt":${salt},"memory_kib":8,"passes":1,"lanes":1,"x":"\\ud800"}`, "WRONG_KEY"],
    ["SALT", `{"SALT":${salt},"memory_kib":8,"passes":1,"lanes":1}`, "CORRUPT"],
    ["Memory_KiB", `{"salt":${salt},"Memory_KiB":8,"passes":1,"lanes":1}`, "CORRUPT"],
    [
      "a salt with a sign",
      '{"salt":"+0112233445566778899aabbccddeeff","memory_kib":8,"passes":1,"lanes":1}',
      "CORRUPT",
    ],
    ["a short salt", '{"salt":"00112233445566778899aabbccddee","memory_kib":8,"passes":1,"lanes":1}', "CORRUPT"],
    ["an odd salt", '{"salt":"00112233445566778899aabbccddeeff0","memory_kib":8,"passes":1,"lanes":1}', "CORRUPT"],
    ["a salt as a number", '{"salt":1,"memory_kib":8,"passes":1,"lanes":1}', "CORRUPT"],
    ["memory as text", `{"salt":${salt},"memory_kib":"8","passes":1,"lanes":1}`, "CORRUPT"],
    ["memory as a fraction", `{"salt":${salt},"memory_kib":8.0,"passes":1,"lanes":1}`, "CORRUPT"],
    ["memory with an exponent", `{"salt":${salt},"memory_kib":8e0,"passes":1,"lanes":1}`, "CORRUPT"],
    ["4 GiB of memory", `{"salt":${salt},"memory_kib":4194304,"passes":1,"lanes":1}`, "CORRUPT"],
    ["two lanes", `{"salt":${salt},"memory_kib":8,"passes":1,"lanes":2}`, "CORRUPT"],
    ["no lanes", `{"salt":${salt},"memory_kib":8,"passes":1}`, "CORRUPT"],
    ["null lanes", `{"salt":${salt},"memory_kib":8,"passes":1,"lanes":null}`, "CORRUPT"],
    ["not an object", "[1]", "CORRUPT"],
    ["Passes", `{"salt":${salt},"memory_kib":8,"Passes":1,"lanes":1}`, "CORRUPT"],
    ["LANES", `{"salt":${salt},"memory_kib":8,"passes":1,"LANES":1}`, "CORRUPT"],
    [
      "a salt with a space",
      '{"salt":" 0112233445566778899aabbccddeeff","memory_kib":8,"passes":1,"lanes":1}',
      "CORRUPT",
    ],
    // Rust's strict_params: the last of two members of the same name counts
    ["lanes twice", `{"salt":${salt},"memory_kib":8,"passes":1,"lanes":1,"lanes":1}`, "WRONG_KEY"],
    ["lanes 2, then 1", `{"salt":${salt},"memory_kib":8,"passes":1,"lanes":2,"lanes":1}`, "WRONG_KEY"],
    ["lanes 1, then text", `{"salt":${salt},"memory_kib":8,"passes":1,"lanes":1,"lanes":"\\ud800"}`, "CORRUPT"],
    ["an empty array beside", `{"salt":${salt},"memory_kib":8,"passes":1,"lanes":1,"x":[]}`, "WRONG_KEY"],
    [
      "lone surrogates in ignored keys and values",
      `{"\\udc00":["\\ud800",{"\\ud800":1}],"salt":${salt},"memory_kib":8,"passes":1,"lanes":1}`,
      "WRONG_KEY",
    ],
    ["a lone surrogate as the salt", '{"salt":"\\ud800","memory_kib":8,"passes":1,"lanes":1}', "CORRUPT"],
    ["memory null", `{"salt":${salt},"memory_kib":null,"passes":1,"lanes":1}`, "CORRUPT"],
    ["7 KiB of memory", `{"salt":${salt},"memory_kib":7,"passes":1,"lanes":1}`, "CORRUPT"],
    ["1 GiB + 1 KiB of memory", `{"salt":${salt},"memory_kib":1048577,"passes":1,"lanes":1}`, "CORRUPT"],
    ["17 passes", `{"salt":${salt},"memory_kib":8,"passes":17,"lanes":1}`, "CORRUPT"],
    ["no passes", `{"salt":${salt},"memory_kib":8,"passes":0,"lanes":1}`, "CORRUPT"],
    ["null", "null", "CORRUPT"],
    ["the object in an array", `[{"salt":${salt},"memory_kib":8,"passes":1,"lanes":1}]`, "CORRUPT"],
  ];
  for (const [name, params, code] of cases) {
    it(`${name}: ${code}`, () => {
      const path = withPassword();
      rawSql(path, `UPDATE encryption_keys SET kdf_params = '${params}'`);
      assert.equal(unlockCode(path), code);
    });
  }

  it("reads only the members of the object itself, not those of an ignored member", () => {
    const path = withPassword();
    // a nested memory_kib written as a fraction after the real one
    rawSql(
      path,
      `UPDATE encryption_keys SET kdf_params = substr(kdf_params, 1, length(kdf_params) - 1) || ',"x":{"memory_kib":8.0}}'`,
    );
    assert.equal(unlockCode(path), "ok");
  });

  it("ignores a member nested 999 levels deep", () => {
    for (const [open, close] of [
      ["[", "]"],
      ['{"a":', "}"],
    ] as const) {
      const path = withPassword();
      const member = open.repeat(999) + "1" + close.repeat(999);
      rawSql(
        path,
        `UPDATE encryption_keys SET kdf_params = substr(kdf_params, 1, length(kdf_params) - 1) || ',"x":${member}}'`,
      );
      assert.equal(unlockCode(path), "ok", open);
    }
  });

  it("are damage if any byte is not UTF-8, also in an ignored member (D1)", () => {
    const path = withPassword();
    rawSql(
      path,
      `UPDATE encryption_keys SET kdf_params = substr(kdf_params, 1, length(kdf_params) - 1) || ',"x":' || CAST(x'22ff22' AS TEXT) || '}'`,
    );
    assert.equal(unlockCode(path), "CORRUPT");
  });

  it("refuse a password that is empty, too long or not Unicode, and a key of the wrong size", () => {
    const c = createForTesting(newPath(), cheap);
    try {
      assert.equal(
        codeOf(() => c.encryption.addPassword("")),
        "INVALID_KEY",
      );
      assert.equal(
        codeOf(() => c.encryption.addPassword("x".repeat(1025))),
        "INVALID_KEY",
      );
      assert.equal(
        codeOf(() => c.encryption.addPassword("\ud800")),
        "INVALID_KEY",
      );
      assert.equal(
        codeOf(() => c.encryption.addKey(new Uint8Array(31))),
        "INVALID_KEY",
      );
      assert.equal(
        codeOf(() => c.encryption.addPassword("pw", "x".repeat(1025))),
        "INVALID_TEXT",
      );
      assert.equal(c.encryption.keys().length, 0);
    } finally {
      c.close();
    }
  });
});

describe("sealed values", () => {
  it("survive closing: locked after opening, readable after unlocking", () => {
    const path = newPath();
    const c = createForTesting(path, cheap);
    const key = new Uint8Array(32).fill(7);
    const wid = c.encryption.addKey(key, "app key");
    const file = c.createFile(Id.root, "secret.txt", {
      sealedName: true,
      content: bytes("hidden"),
      sealing: "sealed",
      comment: "first",
    });
    c.close();
    const d = openForTesting(path, cheap);
    try {
      assert.equal(d.encryption.isUnlocked, false);
      assert.equal(d.node(file).name, "");
      assert.equal(
        codeOf(() => d.read(file)),
        "LOCKED",
      );
      assert.equal(
        codeOf(() => d.encryption.unlockWithKey(new Uint8Array(32))),
        "WRONG_KEY",
      );
      assert.equal(
        codeOf(() => d.encryption.unlock("pw")),
        "WRONG_KEY",
      );
      d.encryption.unlockWithKey(key);
      assert.equal(d.node(file).name, "secret.txt");
      assert.equal(text(d.read(file)), "hidden");
      assert.equal(d.versions(file)[0]!.comment, "first");
      assert.deepEqual(
        d.encryption.keys().map((k) => [k.id.hex, k.kdf, k.label]),
        [[wid.hex, "raw", "app key"]],
      );
      d.encryption.lock();
      assert.equal(d.versions(file)[0]!.comment, null);
    } finally {
      d.close();
    }
  });

  it("are bound to their row: a name moved to another node does not open (CORRUPT)", () => {
    const path = newPath();
    const c = createForTesting(path, cheap);
    c.encryption.addPassword("pw");
    const a = c.createFolder(Id.root, "a", { sealedName: true });
    const b = c.createFolder(Id.root, "b", { sealedName: true });
    c.close();
    rawSql(path, `UPDATE nodes SET name = (SELECT name FROM nodes WHERE id = x'${a.hex}') WHERE id = x'${b.hex}'`);
    const d = openForTesting(path, cheap);
    try {
      d.encryption.unlock("pw");
      assert.equal(d.node(a).name, "a");
      assert.equal(
        codeOf(() => d.node(b)),
        "CORRUPT",
      );
    } finally {
      d.close();
    }
  });

  it("stage streamed content sealed, and fail with LOCKED if the key goes while it is read", () => {
    const c = createForTesting(newPath(), { ...cheap, chunkSize: 4 });
    try {
      c.encryption.addPassword("pw");
      const file = c.createFile(Id.root, "f");
      const marker = "PLAINTEXT-MARKER";
      let staged: Uint8Array[] = [];
      function* pieces(lockAfter: boolean): Generator<Uint8Array> {
        yield bytes(marker);
        staged = dbOf(c)
          .all("SELECT data FROM temp.amqhora_stage")
          .map((r) => r.data as Uint8Array);
        yield bytes(marker);
        if (lockAfter) c.encryption.lock();
      }
      c.write(file, pieces(false), { sealing: "sealed" });
      assert.ok(staged.length > 0, "nothing staged");
      for (const s of staged) assert.ok(!Buffer.from(s).includes(marker), "staged plain");
      assert.equal(text(c.read(file)), marker + marker);
      assert.equal(
        codeOf(() => c.write(file, pieces(true), { sealing: "sealed" })),
        "LOCKED",
      );
      assert.equal(c.versions(file).length, 1);
    } finally {
      c.close();
    }
  });

  it("are forgotten when another connection rekeys", () => {
    const path = newPath();
    const a = createForTesting(path, cheap);
    const b = openForTesting(path, cheap);
    try {
      a.encryption.addPassword("pw");
      const file = a.createFile(Id.root, "f", { content: bytes("x"), sealing: "sealed" });
      b.encryption.unlock("pw");
      b.encryption.rekeyWithPassword("new");
      assert.equal(a.encryption.isUnlocked, false);
      assert.equal(
        codeOf(() => a.write(file, bytes("y"))),
        "LOCKED",
      );
      a.encryption.unlock("new");
      assert.equal(text(a.read(file)), "x");
    } finally {
      a.close();
      b.close();
    }
  });

  it("are not sealed again over damaged content: rekey and seal fail with CORRUPT and change nothing", () => {
    const path = newPath();
    const c = createForTesting(path, { ...cheap, chunkSize: 4 });
    c.encryption.addPassword("pw");
    const sealed = c.createFile(Id.root, "s", { content: bytes("sealed content"), sealing: "sealed" });
    const plain = c.createFile(Id.root, "p", { content: bytes("plain content") });
    c.close();
    rawSql(path, "DELETE FROM blob_chunks WHERE seq = 1");
    const d = openForTesting(path, cheap);
    try {
      d.encryption.unlock("pw");
      const keys = d.encryption.keys();
      assert.equal(
        codeOf(() => d.encryption.rekeyWithPassword("new")),
        "CORRUPT",
      );
      assert.deepEqual(d.encryption.keys(), keys);
      assert.equal(
        codeOf(() => d.encryption.seal(plain)),
        "CORRUPT",
      );
      assert.equal(d.node(plain).nameSealed, false);
      assert.equal(d.versions(sealed).length, 1);
    } finally {
      d.close();
    }
  });
});

describe("previews", () => {
  it("give the smallest at least as large, else the largest", () => {
    const c = createForTesting(newPath(), cheap);
    try {
      const f = c.createFile(Id.root, "f");
      assert.equal(c.previews.get(f, 64), undefined);
      c.previews.set(f, png, 32);
      c.previews.set(f, png, 128);
      assert.equal(c.previews.get(f, 64)!.maxPx, 128);
      assert.equal(c.previews.get(f, 512)!.maxPx, 128);
      assert.equal(c.previews.get(f, 16)!.maxPx, 32);
      assert.equal(c.previews.get(f, 16)!.mediaType, "image/png");
      c.previews.useAsContainer(f);
      assert.deepEqual(
        c.previews.all(Id.root).map((p) => p.maxPx),
        [32, 128],
      );
      assert.equal(
        codeOf(() => c.previews.set(f, bytes("GIF89a"), 32)),
        "INVALID_PREVIEW",
      );
    } finally {
      c.close();
    }
  });

  it("of sealed content are sealed and need the key", () => {
    const c = createForTesting(newPath(), cheap);
    try {
      c.encryption.addPassword("pw");
      const f = c.createFile(Id.root, "f", { content: bytes("x"), sealing: "sealed" });
      c.previews.set(f, png, 32);
      assert.equal(c.previews.all(f)[0]!.sealed, true);
      c.encryption.lock();
      assert.equal(
        codeOf(() => c.previews.all(f)),
        "LOCKED",
      );
      assert.equal(
        codeOf(() => c.previews.set(f, png, 64)),
        "LOCKED",
      );
    } finally {
      c.close();
    }
  });
});

describe("signatures", () => {
  const key = ed25519Signer(new Uint8Array(32).fill(1));

  it("detect a payload changed with SQL", () => {
    const path = newPath();
    const c = createForTesting(path, cheap);
    const f = c.createFile(Id.root, "f", { content: bytes("x") });
    const sid = c.signatures.signVersion(f, c.node(f).head!, key, "Jane");
    const whole = c.signatures.signContainer(key);
    assert.equal(c.signatures.verify(sid), "valid");
    assert.equal(c.signatures.verify(whole), "valid");
    c.write(f, bytes("y"));
    assert.equal(c.signatures.verify(whole), "changed");
    c.close();
    rawSql(
      path,
      `UPDATE signatures SET payload = CAST(replace(CAST(payload AS TEXT), '"size":1', '"size":2') AS BLOB) WHERE id = x'${sid.hex}'`,
    );
    const d = openForTesting(path, cheap);
    try {
      assert.equal(d.signatures.verify(sid), "invalid");
      assert.equal(d.signatures.all().length, 2);
      assert.equal(d.signatures.all()[0]!.signer, "Jane");
    } finally {
      d.close();
    }
  });

  it("refuse a signer whose signature does not verify, and change nothing if it fails", () => {
    const c = createForTesting(newPath(), cheap);
    try {
      const f = c.createFile(Id.root, "f", { content: bytes("x") });
      const wrong: Signer = { publicKey: key.publicKey, sign: () => new Uint8Array(64) };
      assert.throws(() => c.signatures.signContainer(wrong), InvalidArgumentError);
      const failing: Signer = {
        publicKey: key.publicKey,
        sign: () => {
          throw new Error("the card is gone");
        },
      };
      assert.throws(() => c.signatures.signVersion(f, c.node(f).head!, failing), /the card is gone/);
      assert.throws(
        () => c.signatures.signContainer({ publicKey: new Uint8Array(31), sign: key.sign }),
        InvalidArgumentError,
      );
      assert.equal(c.signatures.all().length, 0);
    } finally {
      c.close();
    }
  });

  it("run the signer without a lock: another connection may write meanwhile", () => {
    const path = newPath();
    const c = createForTesting(path, cheap);
    const other = openForTesting(path, cheap);
    try {
      c.createFile(Id.root, "f", { content: bytes("x") });
      const slow: Signer = {
        publicKey: key.publicKey,
        sign: (m) => {
          other.properties.set("written", "while signing");
          return key.sign(m);
        },
      };
      const sid = c.signatures.signContainer(slow);
      assert.equal(c.signatures.verify(sid), "valid");
      assert.equal(c.properties.get("written"), "while signing");
    } finally {
      other.close();
      c.close();
    }
  });
});

describe("node properties", () => {
  it("change no node, and read values that are not text as not set", () => {
    const path = newPath();
    const c = createForTesting(path, cheap);
    const f = c.createFile(Id.root, "f");
    const before = c.node(f);
    c.nodeProperties.set(f, "title", "A title");
    assert.deepEqual(c.node(f), before);
    assert.equal(c.nodeProperties.get(f, "title"), "A title");
    assert.equal(
      codeOf(() => c.nodeProperties.set(f, "", "x")),
      "INVALID_PROPERTY",
    );
    assert.equal(
      codeOf(() => c.nodeProperties.set(Id.parse("00000000000000000000000000000099"), "", "x")),
      "NOT_FOUND",
    );
    c.close();
    rawSql(path, `INSERT INTO node_properties (node_id, key, value) VALUES (x'${f.hex}', 'blob', x'00ff')`);
    const d = openForTesting(path, cheap);
    try {
      assert.equal(d.nodeProperties.get(f, "blob"), undefined);
      assert.deepEqual([...d.nodeProperties.all(f).keys()], ["title"]);
    } finally {
      d.close();
    }
  });

  it("register extension tables", () => {
    const c = createForTesting(newPath(), cheap);
    try {
      c.extensions.register("x_acme_items", "One row per item.", "ACME 1.0");
      assert.equal(c.extensions.get("x_acme_items")!.owner, "ACME 1.0");
      assert.equal(
        codeOf(() => c.extensions.register("acme", "x")),
        "INVALID_TABLE",
      );
      assert.equal(
        codeOf(() => c.extensions.register("x_a", "")),
        "INVALID_PROPERTY",
      );
      c.extensions.remove("x_acme_items");
      assert.deepEqual(c.extensions.all(), []);
    } finally {
      c.close();
    }
  });
});

describe("search", () => {
  it("rolls the refresh back with a query FTS5 refuses", () => {
    const c = createForTesting(newPath(), cheap);
    try {
      c.createFile(Id.root, "report.txt", { content: bytes("quarterly numbers"), mediaType: "text/plain" });
      assert.equal(
        codeOf(() => c.search.query('"unclosed')),
        "INVALID_QUERY",
      );
      assert.equal(dbOf(c).value("SELECT count(*) FROM sqlite_schema WHERE name = 'cache_search'"), 0);
      assert.deepEqual(
        c.search.query("quarterly").map((h) => h.path),
        ["report.txt"],
      );
      assert.match(c.search.query("quarterly")[0]!.snippet, /\[quarterly\]/);
    } finally {
      c.close();
    }
  });

  it("rebuilds an index another connection wrote", () => {
    const path = newPath();
    const c = createForTesting(path, cheap);
    try {
      c.createFile(Id.root, "a.txt");
      assert.equal(c.search.query("planted").length, 0);
      const other = new DatabaseSync(path, { defensive: false });
      try {
        other.exec(
          "INSERT INTO cache_search (name, title, description, purpose, tags, content, node_id, version_id) " +
            "SELECT 'planted', '', '', '', '', '', id, NULL FROM nodes WHERE type = 'root'",
        );
      } finally {
        other.close();
      }
      assert.equal(c.search.query("planted").length, 0);
      c.search.drop();
      assert.equal(dbOf(c).value("SELECT count(*) FROM sqlite_schema WHERE name = 'cache_search'"), 0);
    } finally {
      c.close();
    }
  });
});

describe("maintenance", () => {
  it("checks sealed content while unlocked, only its chunk sizes while locked", () => {
    const path = newPath();
    const c = createForTesting(path, { ...cheap, chunkSize: 4 });
    c.encryption.addPassword("pw");
    c.createFile(Id.root, "s", { content: bytes("sealed content"), sealing: "sealed" });
    assert.deepEqual(c.maintenance.check({ content: true }), []);
    c.close();
    // another chunk of the same blob in the place of chunk 1: the sizes fit, it does not open there
    rawSql(
      path,
      "UPDATE blob_chunks SET data = (SELECT data FROM blob_chunks k WHERE k.blob_hash = blob_chunks.blob_hash AND k.seq = 0) WHERE seq = 1",
    );
    const d = openForTesting(path, cheap);
    try {
      assert.deepEqual(d.maintenance.check({ content: true }), []);
      d.encryption.unlock("pw");
      assert.deepEqual(
        d.maintenance.check({ content: true }).map((p) => p.kind),
        ["damaged_content"],
      );
    } finally {
      d.close();
    }
  });
});

/** A container with chunks of 4 bytes and cheap passwords, and its path. */
function sealing(): [Container, string] {
  const path = newPath();
  return [createForTesting(path, { ...cheap, chunkSize: 4 }), path];
}

const reopen = (path: string): Container => openForTesting(path, cheap);

/** Whether the file's bytes contain the text. */
const fileHas = (path: string, s: string): boolean => readFileSync(path).includes(Buffer.from(s, "utf8"));

describe("keys", () => {
  it("are checked: NOT_ENCRYPTED, INVALID_KEY, INVALID_TEXT, LAST_KEY, NOT_FOUND, LOCKED, WRONG_KEY", () => {
    const c = createForTesting(memory, cheap);
    try {
      assert.equal(
        codeOf(() => c.encryption.unlock("pw")),
        "NOT_ENCRYPTED",
      );
      assert.equal(
        codeOf(() => c.encryption.unlockWithKey(new Uint8Array(31))),
        "NOT_ENCRYPTED",
      );
      const longest = "x".repeat(1024);
      const first = c.encryption.addPassword(longest, longest);
      assert.equal(c.encryption.isUnlocked, true);
      assert.equal(
        codeOf(() => c.encryption.removeKey(first)),
        "LAST_KEY",
      );
      assert.equal(
        codeOf(() => c.encryption.removeKey(Id.root)),
        "NOT_FOUND",
      );
      c.encryption.lock();
      assert.equal(
        codeOf(() => c.encryption.addKey(new Uint8Array(32).fill(1))),
        "LOCKED",
      );
      assert.equal(
        codeOf(() => c.encryption.removeKey(first)),
        "LOCKED",
      );
      assert.equal(
        codeOf(() => c.encryption.unlock("")),
        "WRONG_KEY",
      );
      assert.equal(
        codeOf(() => c.encryption.unlockWithKey(new Uint8Array(32).fill(1))),
        "WRONG_KEY",
      );
      assert.equal(
        codeOf(() => c.encryption.unlockWithKey(new Uint8Array(31))),
        "WRONG_KEY",
      );
      c.encryption.unlock(longest);
      const second = c.encryption.addKey(new Uint8Array(32).fill(1));
      assert.equal(c.encryption.keys().find((k) => k.id.equals(second))!.label, "");
      c.encryption.removeKey(first);
      c.encryption.lock();
      assert.equal(
        codeOf(() => c.encryption.unlock(longest)),
        "WRONG_KEY",
      );
      c.encryption.unlockWithKey(new Uint8Array(32).fill(1));
    } finally {
      c.close();
    }
  });

  it("cost only what every reader accepts, when created and when opened (R10)", () => {
    const path = newPath();
    createForTesting(path).close();
    for (const [memoryKiB, passes, ok] of [
      [8, 1, true],
      [1 << 20, 16, true],
      [7, 1, false],
      [(1 << 20) + 1, 1, false],
      [8, 0, false],
      [8, 17, false],
    ] as const) {
      for (const run of [
        () => createForTesting(memory, { argon2: { memoryKiB, passes } }),
        () => openForTesting(path, { argon2: { memoryKiB, passes } }),
      ]) {
        if (ok) run().close();
        else assert.throws(run, InvalidArgumentError, `${memoryKiB} KiB, ${passes} passes`);
      }
    }
  });

  it("are all replaced by a new data key: old passwords and keys unlock nothing", () => {
    const [c] = sealing();
    try {
      c.encryption.addPassword("old");
      c.encryption.addKey(new Uint8Array(32));
      const f = c.createFile(Id.root, "s", { sealedName: true });
      c.write(f, bytes("secret"), { mediaType: "text/plain", sealing: "sealed" });
      c.encryption.rekeyWithPassword("new", "fresh");
      assert.deepEqual(
        c.encryption.keys().map((k) => k.label),
        ["fresh"],
      );
      assert.equal(text(c.read(f)), "secret");
      c.encryption.lock();
      assert.equal(
        codeOf(() => c.encryption.unlock("old")),
        "WRONG_KEY",
      );
      assert.equal(
        codeOf(() => c.encryption.unlockWithKey(new Uint8Array(32))),
        "WRONG_KEY",
      );
      c.encryption.unlock("new");
      assert.equal(c.pathOf(f), "s");
      assert.equal(text(c.read(f)), "secret");
      assert.deepEqual(c.maintenance.check({ content: true }), []);
    } finally {
      c.close();
    }
  });

  it("are not wrapped when the write fails: the new data key is wiped, the old one kept", () => {
    const c = createForTesting(memory, cheap);
    const wiped: DataKey[] = [];
    const wipe = DataKey.prototype.wipe;
    DataKey.prototype.wipe = function (this: DataKey) {
      wiped.push(this);
      wipe.call(this);
    };
    const zero = (b: Uint8Array): boolean => b.every((x) => x === 0);
    const refuse = (on: boolean): void =>
      dbOf(c).exec(
        on
          ? "CREATE TEMP TRIGGER refuse BEFORE INSERT ON main.encryption_keys BEGIN SELECT RAISE(ABORT, 'refused'); END"
          : "DROP TRIGGER IF EXISTS temp.refuse",
      );
    try {
      refuse(true);
      assert.throws(() => c.encryption.addPassword("pw"), /refused/);
      assert.equal(coreOf(c).key, null);
      assert.equal(wiped.length, 1);
      assert.ok(zero(wiped[0]!.key));
      refuse(false);
      c.encryption.addPassword("pw");
      const old = coreOf(c).key!;
      const secret = Uint8Array.from(old.key);
      refuse(true);
      wiped.length = 0;
      assert.throws(() => c.encryption.rekeyWithPassword("new"), /refused/);
      assert.equal(coreOf(c).key, old);
      assert.deepEqual(old.key, secret);
      assert.equal(wiped.length, 1);
      assert.notEqual(wiped[0], old);
      assert.ok(zero(wiped[0]!.key));
      refuse(false);
      c.encryption.rekeyWithPassword("new");
      assert.notEqual(coreOf(c).key, old);
      assert.ok(zero(old.key));
    } finally {
      DataKey.prototype.wipe = wipe;
      c.close();
    }
  });
});

/**
 * A random source that records, for every draw, its size and whether
 * another connection could start a write then, and runs a hook after the
 * draw of the given number.
 */
class LockProbe implements RandomSource {
  readonly draws: { size: number; free: boolean }[] = [];
  hook: { at: number; run: () => void } | null = null;
  #pos = 0;
  readonly path: string;
  constructor(path: string) {
    this.path = path;
  }

  randomBytes(n: number): Uint8Array {
    const db = new DatabaseSync(this.path);
    let free = true;
    try {
      db.exec("BEGIN IMMEDIATE; ROLLBACK");
    } catch {
      free = false;
    } finally {
      db.close();
    }
    this.draws.push({ size: n, free });
    const out = new Uint8Array(n);
    for (let i = 0; i < n; i++) out[i] = ((this.#pos + i) * 131 + ((this.#pos + i) >> 8) + 1) & 0xff;
    this.#pos += n;
    const hook = this.hook;
    if (hook !== null && hook.at === this.draws.length) {
      this.hook = null;
      hook.run();
    }
    return out;
  }

  /** The draws since the last call. */
  take(): { size: number; free: boolean }[] {
    return this.draws.splice(0);
  }
}

describe("passwords", () => {
  it("are derived without a lock of the file: the draws up to the salt before it, the rest in the write", () => {
    const path = newPath();
    createForTesting(path).close();
    const probe = new LockProbe(path);
    const c = openForTesting(path, { ...cheap, random: probe });
    try {
      const salt = (): string => {
        const params = dbOf(c).value(
          "SELECT kdf_params FROM encryption_keys WHERE kdf = 'argon2id' ORDER BY created_at DESC, id DESC LIMIT 1",
        );
        return (JSON.parse(String(params)) as { salt: string }).salt;
      };
      c.encryption.addPassword("first");
      assert.deepEqual(probe.take(), [
        { size: 32, free: true }, // the data key
        { size: 16, free: true }, // its key ID
        { size: 16, free: true }, // the salt
        { size: 24, free: false }, // the nonce of the wrapping, in the write
      ]);
      c.encryption.addPassword("second");
      assert.deepEqual(probe.take(), [
        { size: 16, free: true },
        { size: 24, free: false },
      ]);
      // sealed: a name, content of one chunk, a comment, an author, a preview
      const f = c.createFile(Id.root, "f");
      c.write(f, bytes("content"), { mediaType: "text/plain", comment: "c", author: "b" });
      c.previews.set(f, png, 64);
      c.encryption.seal(f);
      probe.take();
      c.encryption.rekeyWithPassword("third");
      const drawn = probe.take();
      assert.deepEqual(
        drawn.map((d) => d.size),
        [32, 16, 16, 24, 24, 24, 24, 24, 24],
      );
      assert.deepEqual(
        drawn.map((d) => d.free),
        [true, true, true, false, false, false, false, false, false],
      );
      assert.equal(salt().length, 32);
      // a failing check draws nothing, before the lock or in it
      assert.equal(
        codeOf(() => c.encryption.addPassword("")),
        "INVALID_KEY",
      );
      assert.equal(
        codeOf(() => c.encryption.rekeyWithPassword("x", "l".repeat(1025))),
        "INVALID_TEXT",
      );
      c.encryption.lock();
      assert.equal(
        codeOf(() => c.encryption.addPassword("fourth")),
        "LOCKED",
      );
      assert.equal(
        codeOf(() => c.encryption.rekeyWithPassword("fourth")),
        "LOCKED",
      );
      assert.deepEqual(probe.take(), []);
      c.encryption.unlock("third");
      assert.equal(c.pathOf(f), "f");
      assert.equal(text(c.read(f)), "content");
    } finally {
      c.close();
    }
  });

  it("wrap the data key the file has in the write: one another connection replaced meanwhile is LOCKED", () => {
    const path = newPath();
    createForTesting(path).close();
    const probe = new LockProbe(path);
    const c = openForTesting(path, { ...cheap, random: probe });
    const other = openForTesting(path, cheap);
    try {
      c.encryption.addPassword("one");
      other.encryption.unlock("one");
      probe.take();
      // while the password is derived, after its salt
      let rekeyed = "";
      probe.hook = {
        at: 1,
        run: () => {
          other.encryption.rekeyWithKey(new Uint8Array(32).fill(7));
          rekeyed = dbSnapshot(path);
        },
      };
      assert.equal(
        codeOf(() => c.encryption.addPassword("two")),
        "LOCKED",
      );
      assert.equal(dbSnapshot(path), rekeyed);
      assert.deepEqual(
        c.encryption.keys().map((k) => k.kdf),
        ["raw"],
      );
      assert.equal(c.encryption.isUnlocked, false);
      assert.equal(
        codeOf(() => other.encryption.unlock("two")),
        "WRONG_KEY",
      );
    } finally {
      other.close();
      c.close();
    }
  });

  it("are not added after another connection replaced the data key: LOCKED, and nothing changes", () => {
    const path = newPath();
    const a = createForTesting(path, cheap);
    const b = openForTesting(path, cheap);
    try {
      a.encryption.addPassword("old");
      b.encryption.unlock("old");
      b.encryption.rekeyWithPassword("new");
      const before = dbSnapshot(path);
      assert.equal(
        codeOf(() => a.encryption.addPassword("other")),
        "LOCKED",
      );
      assert.equal(dbSnapshot(path), before);
      assert.equal(a.encryption.isUnlocked, false);
      assert.equal(
        codeOf(() => b.encryption.unlock("other")),
        "WRONG_KEY",
      );
    } finally {
      b.close();
      a.close();
    }
  });

  it("are derived for unlocking without a lock of the file: another connection commits meanwhile", async () => {
    const path = newPath();
    const c = createForTesting(path, { argon2: { memoryKiB: 64 * 1024, passes: 3 } });
    try {
      c.encryption.addPassword("pw");
      c.encryption.lock();
      // state (1 started, 2 done), ready, commits refused as busy, commits made
      const shared = new Int32Array(new SharedArrayBuffer(16));
      const worker = new Worker(
        `const { workerData } = require("node:worker_threads");
const { DatabaseSync } = require("node:sqlite");
const s = workerData.shared;
const db = new DatabaseSync(workerData.path, { timeout: 20 });
Atomics.store(s, 1, 1);
Atomics.notify(s, 1);
while (Atomics.load(s, 0) === 0);
while (Atomics.load(s, 0) === 1) {
  try {
    db.exec("BEGIN IMMEDIATE; INSERT OR REPLACE INTO container_properties (key, value) VALUES ('probe', 'x'); COMMIT");
    Atomics.add(s, 3, 1);
  } catch {
    if (db.isTransaction) db.exec("ROLLBACK");
    Atomics.add(s, 2, 1);
  }
  Atomics.wait(s, 0, 1, 2); // a pause, so that the reads of the unlock are not starved
}
db.close();`,
        { eval: true, workerData: { path, shared } },
      );
      const exited = new Promise<number>((resolve, reject) => {
        worker.on("exit", resolve);
        worker.on("error", reject);
      });
      assert.equal(Atomics.wait(shared, 1, 0, 10_000), "ok");
      Atomics.store(shared, 0, 1);
      try {
        c.encryption.unlock("pw");
      } finally {
        Atomics.store(shared, 0, 2);
      }
      assert.equal(await exited, 0);
      assert.equal(c.encryption.isUnlocked, true);
      assert.equal(Atomics.load(shared, 2), 0, "commits refused while the password was derived");
      assert.ok(Atomics.load(shared, 3) > 0, "no commit while the password was derived");
    } finally {
      c.close();
    }
  });

  it("are refused in a read transaction before anything is drawn", () => {
    const path = newPath();
    createForTesting(path).close();
    const probe = new LockProbe(path);
    const c = openForTesting(path, { ...cheap, random: probe });
    try {
      c.readTransaction(() => {
        assert.throws(() => c.encryption.addPassword("pw"), InvalidArgumentError);
      });
      assert.deepEqual(probe.take(), []);
      c.encryption.addPassword("pw");
      probe.take();
      c.readTransaction(() => {
        assert.throws(() => c.encryption.rekeyWithPassword("pw2"), InvalidArgumentError);
      });
      assert.deepEqual(probe.take(), []);
    } finally {
      c.close();
    }
  });
});

describe("sealing", () => {
  it("round-trips with the default Argon2id cost, and leaves nothing in clear in the file", () => {
    const path = newPath();
    const c = Container.create(path);
    assert.equal(
      codeOf(() => c.createFolder(Id.root, "Secret", { sealedName: true })),
      "NOT_ENCRYPTED",
    );
    c.encryption.addPassword("correct horse", "main");
    const appKey = new Uint8Array(32).fill(7);
    c.encryption.addKey(appKey, "keychain");
    const folder = c.createFolder(Id.root, "secret-folder", { sealedName: true });
    const file = c.createFile(folder, "plan.txt", { sealedName: true });
    const thumb = Uint8Array.from([...png.subarray(0, 8), ...bytes("thumb")]);
    c.previews.set(file, thumb, 64);
    const v = c.write(file, bytes("TOP SECRET CONTENT"), {
      mediaType: "text/plain",
      sealing: "sealed",
      comment: "hush comment",
      author: "Agent Smith",
    });
    assert.equal(c.pathOf(file), "secret-folder/plan.txt");
    assert.ok(c.nodeAt("secret-folder/plan.txt").id.equals(file));
    c.close();
    for (const secret of ["TOP SECRET CONTENT", "secret-folder", "plan.txt", "hush comment", "Agent Smith", "thumb"]) {
      assert.ok(!fileHas(path, secret), secret);
    }
    const d = Container.open(path);
    try {
      assert.equal(d.encryption.isUnlocked, false);
      assert.equal(d.node(file).name, "");
      assert.equal(d.node(file).nameSealed, true);
      for (const [what, run] of [
        ["read", () => d.read(file)],
        ["pathOf", () => d.pathOf(file)],
        ["nodeAt", () => d.nodeAt("secret-folder")],
        ["previews", () => d.previews.all(file)],
      ] as const) {
        assert.equal(codeOf(run), "LOCKED", what);
      }
      assert.equal(
        codeOf(() => d.encryption.unlock("wrong")),
        "WRONG_KEY",
      );
      d.encryption.unlockWithKey(appKey);
      d.encryption.lock();
      d.encryption.unlock("correct horse");
      assert.equal(text(d.read(file)), "TOP SECRET CONTENT");
      const version = d.version(v);
      assert.deepEqual([version.sealed, version.comment, version.createdBy], [true, "hush comment", "Agent Smith"]);
      const previews = d.previews.all(file);
      assert.equal(previews.length, 1);
      assert.equal(previews[0]!.sealed, true);
      assert.deepEqual(previews[0]!.image, thumb);
      const keys = d.encryption.keys();
      assert.deepEqual(
        keys.map((k) => k.kdf),
        ["argon2id", "raw"],
      );
      assert.ok(keys[0]!.keyId.equals(keys[1]!.keyId));
    } finally {
      d.close();
    }
  });

  it("round-trips streamed content", () => {
    const [c] = sealing();
    try {
      c.encryption.addPassword("pw");
      const f = c.createFile(Id.root, "s");
      c.write(f, [bytes("STAGED "), bytes("SECRET")], { mediaType: "text/plain", sealing: "sealed" });
      assert.equal(text(c.read(f)), "STAGED SECRET");
      assert.equal(c.versions(f)[0]!.sealed, true);
      const empty = c.createFile(Id.root, "empty");
      assert.throws(() => c.openReader(empty, { start: 0, end: 1 }).readAll(), InvalidArgumentError);
    } finally {
      c.close();
    }
  });

  it("binds content to its place: a changed chunk does not open (CORRUPT)", () => {
    const path = newPath();
    const c = createForTesting(path, cheap);
    c.encryption.addPassword("pw");
    const a = c.createFile(Id.root, "a", { sealedName: true });
    c.write(a, bytes("content"), { mediaType: "text/plain", sealing: "sealed" });
    c.close();
    rawSql(
      path,
      "UPDATE blob_chunks SET data = CAST(substr(data, 1, length(data) - 1) || " +
        "CASE WHEN substr(data, -1) = x'00' THEN x'01' ELSE x'00' END AS BLOB)",
    );
    const d = reopen(path);
    try {
      d.encryption.unlock("pw");
      assert.equal(
        codeOf(() => d.read(a)),
        "CORRUPT",
      );
    } finally {
      d.close();
    }
  });

  it("removes plain text from the file", () => {
    const path = newPath();
    const c = createForTesting(path, cheap);
    const folder = c.createFolder(Id.root, "Plain folder");
    const f = c.createFile(folder, "plain-name.txt", {
      content: bytes("PLAIN CONTENT"),
      mediaType: "text/plain",
      comment: "plain comment",
    });
    assert.equal(
      codeOf(() => c.encryption.seal(folder)),
      "NOT_ENCRYPTED",
    );
    c.encryption.addPassword("pw");
    c.encryption.seal(folder);
    assert.equal(c.node(f).nameSealed, true);
    assert.equal(text(c.read(f)), "PLAIN CONTENT");
    const versions = c.versions(f);
    assert.equal(versions.length, 1);
    assert.equal(versions[0]!.comment, "plain comment");
    assert.equal(versions[0]!.sealed, true);
    c.close();
    for (const secret of ["PLAIN CONTENT", "Plain folder", "plain-name", "plain comment"]) {
      assert.ok(!fileHas(path, secret), secret);
    }
    const d = reopen(path);
    try {
      d.encryption.unlock("pw");
      assert.equal(d.pathOf(f), "Plain folder/plain-name.txt");
    } finally {
      d.close();
    }
  });

  it("is blocked by a signed plain version, and a new data key by a signed sealed one (SIGNED)", () => {
    const c = createForTesting(memory, cheap);
    try {
      const key = ed25519Signer(new Uint8Array(32).fill(1));
      c.encryption.addPassword("pw");
      const f = c.createFile(Id.root, "f");
      const v = c.write(f, bytes("plain"), { mediaType: "text/plain" });
      c.signatures.signVersion(f, v, key);
      assert.equal(
        codeOf(() => c.encryption.seal(Id.root)),
        "SIGNED",
      );
      const g = c.createFile(Id.root, "g");
      const w = c.write(g, bytes("sealed"), { mediaType: "text/plain", sealing: "sealed" });
      c.encryption.rekeyWithPassword("pw2");
      c.signatures.signVersion(g, w, key);
      assert.equal(
        codeOf(() => c.encryption.rekeyWithPassword("pw3")),
        "SIGNED",
      );
    } finally {
      c.close();
    }
  });

  it("never shows a name in an error message: a name may be sealed", () => {
    const [c] = sealing();
    try {
      c.encryption.addPassword("pw");
      const secret = "TOPSECRET";
      const f = c.createFile(Id.root, `${secret}.txt`, { sealedName: true });
      const d = c.createFolder(Id.root, `${secret}-dir`, { sealedName: true });
      const g = c.createFile(d, `${secret}.txt`, { sealedName: true });
      const h = c.createFile(Id.root, `${secret}-other`, { sealedName: true });
      const v = c.write(g, bytes("x"), { mediaType: "text/plain" });
      const runs: [string, () => unknown][] = [
        ["create taken", () => c.createFile(Id.root, `${secret}.txt`, { sealedName: true })],
        ["create in file", () => c.createFolder(f, "y")],
        ["create invalid", () => c.createFile(Id.root, `${secret}/x`)],
        ["rename taken", () => c.rename(h, `${secret}.txt`)],
        ["rename invalid", () => c.rename(h, `${secret}/x`)],
        ["move taken", () => c.move(g, Id.root)],
        ["move into file", () => c.move(g, f)],
        ["copy taken", () => c.copy(g, Id.root)],
        ["copy into file", () => c.copy(g, f)],
        ["node at", () => c.nodeAt(`${secret}-missing`)],
        ["flags of folder", () => c.setWritable(d, false)],
        ["keep copies of folder", () => c.setKeepCopies(d, 1)],
        ["read folder", () => c.read(d)],
        ["version of other", () => c.readVersion(f, v)],
      ];
      const failures: [string, unknown][] = runs.map(([what, run]) => {
        try {
          run();
          return [what, null];
        } catch (e) {
          return [what, e];
        }
      });
      c.setWritable(f, false);
      for (const [what, run] of [
        ["write read-only", () => c.write(f, bytes("x"), { mediaType: "text/plain", sealing: "sealed" })],
        [
          "restore taken",
          () => {
            c.trash.delete(h);
            c.createFile(Id.root, `${secret}-other`);
            c.trash.restore(h);
          },
        ],
      ] as const) {
        try {
          run();
          failures.push([what, null]);
        } catch (e) {
          failures.push([what, e]);
        }
      }
      for (const [what, e] of failures) {
        assert.ok(e instanceof AmqhoraError, `${what}: ${String(e)}`);
        assert.ok(!String(e).includes(secret) && !e.message.includes(secret), `${what}: ${e.message}`);
      }
    } finally {
      c.close();
    }
  });

  it("keeps a leading U+FEFF in names, sealed names, comments, signatures, properties and archives", () => {
    const bom = "﻿";
    const [c, path] = sealing();
    const marked = c.createFile(Id.root, `${bom}plain`);
    const plain = c.createFile(Id.root, "plain");
    for (const [name, id] of [
      [`${bom}plain`, marked],
      ["plain", plain],
    ] as const) {
      const n = c.nodeAt(name);
      assert.ok(n.id.equals(id), name);
      assert.equal(n.name, name);
    }
    assert.equal(c.children(Id.root).length, 2);
    c.properties.set(`${bom}key`, `${bom}value`);
    assert.equal(c.properties.get(`${bom}key`), `${bom}value`);

    const v = c.write(marked, bytes(`${bom}content`), { mediaType: "text/plain", comment: `${bom}comment` });
    const sid = c.signatures.signVersion(marked, v, ed25519Signer(new Uint8Array(32)), `${bom}signer`);
    assert.equal(c.signatures.verify(sid), "valid");
    const signature = c.signatures.all()[0]!;
    assert.ok(text(signature.payload)!.includes(`"comment":"${bom}comment"`));
    assert.equal(signature.signer, `${bom}signer`);
    assert.equal(c.versions(marked)[0]!.comment, `${bom}comment`);

    for (const format of ["zip", "sqlar"] as const) {
      const out = join(dir, `bom-${n}.${format}`);
      c.exportTo(out, format, Id.root);
      const folder = c.createFolder(Id.root, `in-${format}`);
      c.importFrom(out, format, { into: folder });
      const back = c.nodeAt(`in-${format}/${bom}plain`);
      assert.equal(text(c.read(back.id)), `${bom}content`, format);
    }

    c.encryption.addPassword("pw");
    const secret = c.createFile(Id.root, `${bom}secret`, { sealedName: true });
    c.createFile(Id.root, "secret", { sealedName: true });
    c.encryption.rekeyWithPassword("pw2");
    c.close();
    const d = reopen(path);
    try {
      d.encryption.unlock("pw2");
      const n = d.nodeAt(`${bom}secret`);
      assert.ok(n.id.equals(secret));
      assert.equal(n.name, `${bom}secret`);
      assert.equal(d.signatures.verify(sid), "valid");
      assert.deepEqual(d.maintenance.check({ content: true }), []);
    } finally {
      d.close();
    }
  });
});

describe("damage met by sealing again", () => {
  it("changed plain content: seal fails with CORRUPT and changes nothing", () => {
    const [c, path] = sealing();
    const f = c.createFile(Id.root, "f", { content: bytes("good content"), mediaType: "text/plain" });
    c.encryption.addPassword("pw");
    c.close();
    rawSql(path, "UPDATE blob_chunks SET data = CAST('EVL!' AS BLOB) WHERE seq = 1");
    const d = reopen(path);
    try {
      d.encryption.unlock("pw");
      const before = dbSnapshot(path);
      assert.equal(
        codeOf(() => d.encryption.seal(f)),
        "CORRUPT",
      );
      assert.equal(dbSnapshot(path), before);
    } finally {
      d.close();
    }
  });

  for (const [name, damage] of [
    ["a middle chunk", "DELETE FROM blob_chunks WHERE seq = 1; UPDATE blobs SET size = 11"],
    ["the last chunk", "DELETE FROM blob_chunks WHERE seq = 3; UPDATE blobs SET size = 12"],
    ["a true chunk size", "UPDATE blob_chunks SET size = 3 WHERE seq = 0"],
  ] as const) {
    it(`sealed content without ${name}: rekey fails with CORRUPT and changes nothing`, () => {
      const [c, path] = sealing();
      c.encryption.addPassword("pw");
      c.createFile(Id.root, "f", { content: bytes("pay 1000 to bob"), mediaType: "text/plain", sealing: "sealed" });
      c.close();
      rawSql(path, damage);
      const d = reopen(path);
      try {
        d.encryption.unlock("pw");
        const before = dbSnapshot(path);
        assert.equal(
          codeOf(() => d.encryption.rekeyWithPassword("pw2")),
          "CORRUPT",
        );
        assert.equal(dbSnapshot(path), before);
        d.encryption.lock();
        d.encryption.unlock("pw");
      } finally {
        d.close();
      }
    });
  }

  for (const column of ["comment", "created_by"]) {
    it(`a plain version's ${column} sealed already that does not open: seal fails with CORRUPT`, () => {
      const [c, path] = sealing();
      const f = c.createFile(Id.root, "f", { content: bytes("plain content"), mediaType: "text/plain" });
      c.encryption.addPassword("pw");
      c.close();
      rawSql(
        path,
        `UPDATE versions SET ${column} = x'${"00112233445566778899aabbccddeeff".repeat(2)}00112233445566778899'`,
      );
      const d = reopen(path);
      try {
        d.encryption.unlock("pw");
        const before = dbSnapshot(path);
        assert.equal(
          codeOf(() => d.encryption.seal(f)),
          "CORRUPT",
        );
        assert.equal(dbSnapshot(path), before);
      } finally {
        d.close();
      }
    });

    it(`a plain version's ${column} that is not UTF-8: seal fails with CORRUPT (F7)`, () => {
      const [c, path] = sealing();
      const f = c.createFile(Id.root, "f", {
        content: bytes("plain content"),
        mediaType: "text/plain",
        comment: "c",
        author: "a",
      });
      c.encryption.addPassword("pw");
      c.close();
      withoutTrigger(path, "versions_immutable", `UPDATE versions SET ${column} = CAST(x'61ff' AS TEXT)`);
      const d = reopen(path);
      try {
        d.encryption.unlock("pw");
        const before = dbSnapshot(path);
        assert.equal(
          codeOf(() => d.encryption.seal(f)),
          "CORRUPT",
        );
        assert.equal(dbSnapshot(path), before);
      } finally {
        d.close();
      }
    });
  }

  it("rekey checks every sealed blob before the names: UNSUPPORTED_VERSION before CORRUPT", () => {
    const [c, path] = sealing();
    c.encryption.addPassword("pw");
    const a = c.createFile(Id.root, "a", { sealedName: true });
    const b = c.createFile(Id.root, "b", { sealedName: true });
    c.write(b, bytes("sealed content"), { mediaType: "text/plain", sealing: "sealed" });
    c.close();
    // a's name sealed for b does not open as a's
    rawSql(path, `UPDATE nodes SET name = (SELECT name FROM nodes WHERE id = x'${b.hex}') WHERE id = x'${a.hex}'`);
    rawSql(path, "UPDATE blobs SET compression = 'deflate' WHERE encryption IS NOT NULL");
    const d = reopen(path);
    try {
      d.encryption.unlock("pw");
      const before = dbSnapshot(path);
      assert.equal(
        codeOf(() => d.encryption.rekeyWithPassword("pw2")),
        "UNSUPPORTED_VERSION",
      );
      assert.equal(dbSnapshot(path), before);
    } finally {
      d.close();
    }
  });

  it("a sealed name that opens but is not UTF-8: rekey fails with CORRUPT and keeps the old key", () => {
    const c = createForTesting(memory, cheap);
    try {
      c.encryption.addPassword("pw");
      const f = c.createFile(Id.root, "f", { sealedName: true });
      const bad = coreOf(c).seal(sealContext("nodes.name", f.raw), Uint8Array.from([0xff, 0xfe, ...bytes("name")]));
      dbOf(c).run("UPDATE nodes SET name = ? WHERE id = ?", bad, f.raw);
      assert.equal(
        codeOf(() => c.encryption.rekeyWithPassword("pw2")),
        "CORRUPT",
      );
      assert.deepEqual(dbOf(c).value("SELECT name FROM nodes WHERE id = ?", f.raw), bad);
      c.encryption.lock();
      c.encryption.unlock("pw");
    } finally {
      c.close();
    }
  });
});

describe("another connection's new data key", () => {
  it("locks this one: names read as sealed, sealed writes fail with LOCKED and change nothing", () => {
    const path = newPath();
    const a = createForTesting(path, cheap);
    const b = reopen(path);
    let f = Id.root;
    try {
      a.encryption.addPassword("old");
      f = a.createFile(Id.root, "f");
      const hidden = a.createFolder(Id.root, "hidden", { sealedName: true });
      b.encryption.unlock("old");
      b.encryption.rekeyWithPassword("new");
      assert.equal(a.encryption.isUnlocked, false);
      const n = a.node(hidden);
      assert.equal(n.name, "");
      assert.equal(n.nameSealed, true);
      a.encryption.unlock("new");
      b.encryption.rekeyWithPassword("newer");
      const before = dbSnapshot(path);
      assert.equal(
        codeOf(() => a.write(f, bytes("secret"), { mediaType: "text/plain", sealing: "sealed" })),
        "LOCKED",
      );
      assert.equal(dbSnapshot(path), before);
      assert.equal(a.encryption.isUnlocked, false);
      assert.equal(
        codeOf(() => a.createFolder(Id.root, "s", { sealedName: true })),
        "LOCKED",
      );
      a.encryption.unlock("newer");
      a.write(f, bytes("secret"), { mediaType: "text/plain", sealing: "sealed" });
    } finally {
      b.close();
      a.close();
    }
    const c = reopen(path);
    try {
      c.encryption.unlock("newer");
      assert.equal(text(c.read(f)), "secret");
    } finally {
      c.close();
    }
  });
});

describe("copies (Go's sealing_test.go)", () => {
  it("of a read-only file are read-only, with the current content as version 1", () => {
    const [c] = sealing();
    try {
      const f = c.createFile(Id.root, "a.txt");
      c.write(f, bytes("one"), { mediaType: "text/plain" });
      c.write(f, bytes("two"), { mediaType: "text/plain", comment: "second" });
      c.setWritable(f, false);
      const cp = c.copy(f, Id.root, "b.txt");
      const n = c.node(cp);
      assert.equal(n.name, "b.txt");
      assert.equal(n.isWritable, false);
      const versions = c.versions(cp);
      assert.deepEqual(
        versions.map((v) => [v.label, v.comment]),
        [["1", null]],
      );
      assert.equal(text(c.read(cp)), "two");
      assert.equal(
        codeOf(() => c.copy(f, Id.root)),
        "NAME_TAKEN",
      );
    } finally {
      c.close();
    }
  });

  it("count only what they copy for NESTED_TOO_DEEP: what is in the trash stays behind", () => {
    const c = createForTesting(memory, cheap);
    try {
      const x = c.createFolder(Id.root, "x");
      const y = c.createFolder(Id.root, "y");
      let parent = x;
      let first: Id | null = null;
      for (let i = 0; i < 254; i++) {
        parent = c.createFolder(parent, "d"); // depths 2..255
        first ??= parent;
      }
      c.trash.delete(first!);
      c.copy(x, y);
    } finally {
      c.close();
    }
  });
});
