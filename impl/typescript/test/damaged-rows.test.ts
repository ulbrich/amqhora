// A read-only open does not check CHECK constraints (SPECIFICATION R10), so
// a row whose values lie outside the schema's domain reaches the reads. Each
// read that touches such a value gives CORRUPT; no read throws anything but
// the format's errors or hands the value on as if it were valid. Every
// library runs the same table (Go: damaged_rows_test.go).

import assert from "node:assert/strict";
import { copyFileSync } from "node:fs";
import { join } from "node:path";
import { describe, it } from "node:test";
import { DatabaseSync } from "node:sqlite";
import { AmqhoraError, Container, ed25519Signer } from "../src/index.ts";
import { Id } from "../src/id.ts";
import { dumpForTesting } from "../src/testing.ts";
import { bytes, tempDir } from "./helpers.ts";

interface DamagedRow {
  name: string;
  damage: string[];
  /** The node the damage is in: "f" (default), "d" or "root". */
  target?: "d" | "root";
  /** The reads that give CORRUPT. */
  corrupt?: string[];
  /** The reads that succeed. */
  ok?: string[];
}

const nodeReads = ["node", "children", "export", "merge"];
const rootReads = ["node", "export", "merge"];
const versionReads = ["versions", "merge"];
const contentReads = ["read", "stream", "export", "merge"];
const sigReads = ["sigs", "verify", "merge"];
const keyReads = ["keys", "unlock", "merge"];

const damagedRows: DamagedRow[] = [
  // nodes
  {
    name: "a type outside the domain",
    damage: ["UPDATE nodes SET type = 'weird' WHERE name = 'f'"],
    corrupt: nodeReads,
  },
  { name: "is_writable 2", damage: ["UPDATE nodes SET is_writable = 2 WHERE name = 'f'"], corrupt: nodeReads },
  { name: "is_writable -1", damage: ["UPDATE nodes SET is_writable = -1 WHERE name = 'f'"], corrupt: nodeReads },
  { name: "is_deletable 2", damage: ["UPDATE nodes SET is_deletable = 2 WHERE name = 'f'"], corrupt: nodeReads },
  { name: "keep_copies -1", damage: ["UPDATE nodes SET keep_copies = -1 WHERE name = 'f'"], corrupt: nodeReads },
  { name: "a name that is a number", damage: ["UPDATE nodes SET name = 5 WHERE name = 'f'"], corrupt: nodeReads },
  { name: "a name that is a real", damage: ["UPDATE nodes SET name = 1.5 WHERE name = 'f'"], corrupt: nodeReads },
  { name: "an empty name", damage: ["UPDATE nodes SET name = '' WHERE name = 'f'"], corrupt: nodeReads },
  { name: "a name with a slash", damage: ["UPDATE nodes SET name = 'a/b' WHERE name = 'f'"], corrupt: nodeReads },
  { name: "the name ..", damage: ["UPDATE nodes SET name = '..' WHERE name = 'f'"], corrupt: nodeReads },
  {
    name: "a name with a line feed",
    damage: ["UPDATE nodes SET name = 'a' || char(10) || 'b' WHERE name = 'f'"],
    corrupt: nodeReads,
  },
  {
    name: "a name of 256 bytes",
    damage: ["UPDATE nodes SET name = printf('%.256c', 'n') WHERE name = 'f'"],
    corrupt: nodeReads,
  },
  {
    name: "a sealed name without name_mac",
    damage: ["UPDATE nodes SET name = x'0102' WHERE name = 'f'"],
    corrupt: nodeReads,
  },
  {
    name: "a sealed name with a name_mac of 1 byte",
    damage: ["UPDATE nodes SET name = x'0102', name_mac = x'01' WHERE name = 'f'"],
    corrupt: nodeReads,
  },
  {
    name: "a plain name with a name_mac",
    damage: ["UPDATE nodes SET name_mac = zeroblob(32) WHERE name = 'f'"],
    corrupt: nodeReads,
  },
  {
    name: "a node ID of 1 byte",
    damage: ["UPDATE nodes SET id = x'01' WHERE name = 'f'"],
    corrupt: ["children", "export", "merge"],
  },
  {
    name: "a folder without a parent",
    damage: ["UPDATE nodes SET parent_id = NULL WHERE name = 'd'"],
    target: "d",
    corrupt: ["node", "merge"],
  },
  {
    name: "a folder with a head",
    damage: [
      "UPDATE nodes SET head_version_id = (SELECT head_version_id FROM nodes WHERE name = 'f') WHERE name = 'd'",
    ],
    target: "d",
    corrupt: nodeReads,
  },
  {
    name: "a folder with keep_copies 5",
    damage: ["UPDATE nodes SET keep_copies = 5 WHERE name = 'd'"],
    target: "d",
    corrupt: nodeReads,
  },
  {
    name: "a root in the trash",
    damage: ["UPDATE nodes SET deleted_at = 1 WHERE type = 'root'"],
    target: "root",
    corrupt: rootReads,
  },
  {
    name: "a root with a name",
    damage: ["UPDATE nodes SET name = 'r' WHERE type = 'root'"],
    target: "root",
    corrupt: rootReads,
  },
  {
    name: "times at the limits of 64 bits",
    damage: [
      "UPDATE nodes SET created_at = 9223372036854775807, updated_at = -9223372036854775808, " +
        "changed_at = 9223372036854775807, deleted_at = -9223372036854775808 WHERE name = 'g2'",
      "UPDATE nodes SET created_at = -9223372036854775808, updated_at = 9223372036854775807, " +
        "changed_at = -9223372036854775808 WHERE name = 'f'",
      "UPDATE versions SET created_at = 9223372036854775807, deleted_at = -9223372036854775808 " +
        "WHERE parent_id IS NULL",
    ],
    ok: ["node", "children", "versions", "read", "merge"],
  },
  // versions
  {
    name: "a version 1.0",
    damage: ["UPDATE versions SET version = '1.0' WHERE parent_id IS NULL"],
    corrupt: versionReads,
  },
  { name: "a version x", damage: ["UPDATE versions SET version = 'x' WHERE parent_id IS NULL"], corrupt: versionReads },
  { name: "a media type without a slash", damage: ["UPDATE versions SET media_type = 'text'"], corrupt: versionReads },
  { name: "a comment that is a number", damage: ["UPDATE versions SET comment = 5"], corrupt: versionReads },
  {
    name: "a comment of 64 KiB + 1",
    damage: ["UPDATE versions SET comment = printf('%.65537c', 'c')"],
    corrupt: versionReads,
  },
  { name: "an author that is a number", damage: ["UPDATE versions SET created_by = 5"], corrupt: versionReads },
  {
    name: "an author of 1 KiB + 1",
    damage: ["UPDATE versions SET created_by = printf('%.1025c', 'a')"],
    corrupt: versionReads,
  },
  // blobs and chunks
  {
    name: "a blob of size -1",
    damage: ["UPDATE blobs SET size = -1"],
    corrupt: ["versions", "read", "stream", "export", "merge"],
  },
  {
    name: "a hash of 1 byte",
    damage: [
      "UPDATE blob_chunks SET blob_hash = x'01' WHERE blob_hash = (SELECT blob_hash FROM versions WHERE parent_id IS NULL)",
      "UPDATE blobs SET hash = x'01' WHERE hash = (SELECT blob_hash FROM versions WHERE parent_id IS NULL)",
      "UPDATE versions SET blob_hash = x'01' WHERE parent_id IS NULL",
    ],
    corrupt: versionReads,
  },
  {
    name: "a compression outside the domain",
    damage: ["UPDATE blobs SET compression = 'gzip'"],
    corrupt: contentReads,
  },
  {
    name: "an encryption outside the domain",
    damage: ["UPDATE blobs SET encryption = 'rot13'"],
    corrupt: ["versions", "read", "stream", "export", "merge"],
  },
  { name: "a chunk with seq -1", damage: ["UPDATE blob_chunks SET seq = -1"], corrupt: contentReads },
  { name: "a chunk of size 0", damage: ["UPDATE blob_chunks SET size = 0"], corrupt: contentReads },
  { name: "a chunk of size -1", damage: ["UPDATE blob_chunks SET size = -1"], corrupt: contentReads },
  { name: "a chunk of 64 MiB + 1", damage: ["UPDATE blob_chunks SET size = 67108865"], corrupt: contentReads },
  // properties
  { name: "an empty node property key", damage: ["UPDATE node_properties SET key = ''"], corrupt: ["props", "merge"] },
  {
    name: "a node property key of 256 bytes",
    damage: ["UPDATE node_properties SET key = printf('%.256c', 'k')"],
    corrupt: ["props", "merge"],
  },
  {
    name: "a node property of 64 KiB + 1",
    damage: ["UPDATE node_properties SET value = printf('%.65537c', 'v')"],
    corrupt: ["props", "merge"],
  },
  {
    name: "an empty container property key",
    damage: ["UPDATE container_properties SET key = ''"],
    corrupt: ["cprops", "merge"],
  },
  {
    name: "a container property of 64 KiB + 1",
    damage: ["UPDATE container_properties SET value = printf('%.65537c', 'v')"],
    corrupt: ["cprops", "merge"],
  },
  // previews
  { name: "a preview of 8 px", damage: ["UPDATE previews SET max_px = 8"], corrupt: ["previews", "merge"] },
  {
    name: "a preview as GIF",
    damage: ["UPDATE previews SET media_type = 'image/gif'"],
    corrupt: ["previews", "merge"],
  },
  {
    name: "a preview's encryption outside the domain",
    damage: ["UPDATE previews SET encryption = 'rot13'"],
    corrupt: ["previews", "merge"],
  },
  // signatures
  {
    name: "a signature's scope outside the domain",
    damage: ["UPDATE signatures SET scope = 'file'"],
    corrupt: sigReads,
  },
  {
    name: "a signature's scheme outside the domain",
    damage: ["UPDATE signatures SET scheme = 'rsa'"],
    corrupt: sigReads,
  },
  {
    name: "a container signature with a version",
    damage: ["UPDATE signatures SET scope = 'container'"],
    corrupt: sigReads,
  },
  {
    name: "an ed25519 public key of 31 bytes",
    damage: ["UPDATE signatures SET public_key = substr(public_key, 2)"],
    corrupt: sigReads,
  },
  {
    name: "an ed25519 signature of 63 bytes",
    damage: ["UPDATE signatures SET signature = substr(signature, 2)"],
    corrupt: sigReads,
  },
  {
    name: "a signer of 1 KiB + 1",
    damage: ["UPDATE signatures SET signer = printf('%.1025c', 's')"],
    corrupt: sigReads,
  },
  // tombstones
  {
    name: "a tombstone's kind outside the domain",
    damage: ["UPDATE tombstones SET kind = 'file'"],
    corrupt: ["merge"],
  },
  {
    name: "a version tombstone without a file",
    damage: ["UPDATE tombstones SET kind = 'version'"],
    corrupt: ["merge"],
  },
  { name: "a node tombstone with a file", damage: ["UPDATE tombstones SET node_id = id"], corrupt: ["merge"] },
  { name: "a tombstone ID of 1 byte", damage: ["UPDATE tombstones SET id = x'01'"], corrupt: ["merge"] },
  // extension tables
  {
    name: "an extension table name outside the domain",
    damage: ["UPDATE extension_tables SET name = 'Notes'"],
    corrupt: ["ext", "merge"],
  },
  {
    name: "an empty extension purpose",
    damage: ["UPDATE extension_tables SET purpose = ''"],
    corrupt: ["ext", "merge"],
  },
  { name: "an empty extension owner", damage: ["UPDATE extension_tables SET owner = ''"], corrupt: ["ext", "merge"] },
  // encryption keys
  { name: "a kdf outside the domain", damage: ["UPDATE encryption_keys SET kdf = 'scrypt'"], corrupt: keyReads },
  { name: "argon2id without kdf_params", damage: ["UPDATE encryption_keys SET kdf = 'argon2id'"], corrupt: keyReads },
  { name: "raw with kdf_params", damage: ["UPDATE encryption_keys SET kdf_params = '{}'"], corrupt: keyReads },
  { name: "a wrapping ID of 1 byte", damage: ["UPDATE encryption_keys SET id = x'01'"], corrupt: keyReads },
  { name: "a key ID of 1 byte", damage: ["UPDATE encryption_keys SET key_id = x'01'"], corrupt: keyReads },
  {
    name: "a key label of 1 KiB + 1",
    damage: ["UPDATE encryption_keys SET label = printf('%.1025c', 'l')"],
    corrupt: keyReads,
  },
];

/** The reads of each case; a read the case does not name may succeed or fail with any of the format's codes. */
const allReads = [
  "node",
  "children",
  "versions",
  "read",
  "stream",
  "export",
  "merge",
  "check",
  "dump",
  "props",
  "cprops",
  "previews",
  "sigs",
  "verify",
  "keys",
  "unlock",
  "ext",
];

/** "ok", the format's code, or a description of anything else that was thrown. */
function outcome(read: () => unknown): string {
  try {
    read();
    return "ok";
  } catch (e) {
    if (e instanceof AmqhoraError) return e.code;
    return `THROWN(${e instanceof Error ? `${e.constructor.name}: ${e.message}` : String(e)})`;
  }
}

/** Runs damage with CHECK constraints, foreign keys and the triggers set aside, then puts the triggers back. */
function damageRows(path: string, damage: string[]): void {
  const db = new DatabaseSync(path, { enableForeignKeyConstraints: false, defensive: false });
  try {
    const triggers = db.prepare("SELECT name, sql FROM sqlite_schema WHERE type = 'trigger'").all();
    db.exec("PRAGMA ignore_check_constraints = 1");
    for (const t of triggers) db.exec(`DROP TRIGGER ${String(t.name)}`);
    for (const s of damage) db.exec(s);
    for (const t of triggers) db.exec(String(t.sql));
  } finally {
    db.close();
  }
}

describe("damaged rows opened read-only", () => {
  const dir = tempDir();
  const base = join(dir, "base.amqhora");
  const empty = join(dir, "empty.amqhora");
  Container.create(base).close();
  copyFileSync(base, empty); // the same container, for merges that read every row
  let c = Container.open(base);
  const d = c.createFolder(Id.root, "d");
  const f = c.createFile(d, "f");
  c.write(f, bytes("one"), { mediaType: "text/plain", comment: "c", author: "a" });
  const head = c.write(f, bytes("two"));
  c.nodeProperties.set(f, "k", "v");
  c.properties.set("ck", "cv");
  c.previews.set(f, new Uint8Array([...Buffer.from("\x89PNG\r\n\x1a\n", "latin1"), ...bytes("t")]), 64);
  const sig = c.signatures.signVersion(f, head, ed25519Signer(new Uint8Array(32)), "s");
  c.extensions.register("x_notes", "notes", "app");
  const g = c.createFile(Id.root, "g");
  c.trash.delete(g);
  c.trash.purge(g);
  const g2 = c.createFile(Id.root, "g2");
  c.trash.delete(g2);
  const key = new Uint8Array(32);
  c.encryption.addKey(key, "app");
  c.close();
  c = undefined as unknown as Container;

  const targets = { f: [f, d], d: [d, Id.root], root: [Id.root, Id.root] } as const;
  damagedRows.forEach((tc, i) => {
    it(tc.name, () => {
      const path = join(dir, `damaged-${i}.amqhora`);
      copyFileSync(base, path);
      damageRows(path, tc.damage);
      const [node, parent] = targets[tc.target ?? "f"];
      const r = Container.open(path, { readOnly: true });
      try {
        const reads: Record<string, () => unknown> = {
          node: () => r.node(node),
          children: () => r.children(parent),
          versions: () => r.versions(f),
          read: () => r.read(f),
          stream: () => r.openReader(f).readAll(),
          export: () => r.exportTo(join(dir, `export-${i}.zip`), "zip"),
          // into a copy that holds only the root, so that the merge reads every row
          merge: () => {
            const from = Container.open(path, { readOnly: true });
            try {
              from.encryption.unlockWithKey(key);
              const into = join(dir, `into-${i}.amqhora`);
              copyFileSync(empty, into);
              const w = Container.open(into);
              try {
                w.merge(from);
              } finally {
                w.close();
              }
            } finally {
              from.close();
            }
          },
          check: () => r.maintenance.check({ content: true }),
          dump: () => dumpForTesting(r),
          props: () => r.nodeProperties.all(f),
          cprops: () => r.properties.all(),
          previews: () => r.previews.all(f),
          sigs: () => r.signatures.all(),
          verify: () => r.signatures.verify(sig),
          keys: () => r.encryption.keys(),
          unlock: () => r.encryption.unlockWithKey(key),
          ext: () => r.extensions.all(),
        };
        const wrong: string[] = [];
        for (const name of allReads) {
          const got = outcome(reads[name]!);
          if (tc.corrupt?.includes(name)) {
            if (got !== "CORRUPT") wrong.push(`${name}: ${got}, want CORRUPT`);
          } else if (tc.ok?.includes(name)) {
            if (got !== "ok") wrong.push(`${name}: ${got}, want success`);
          } else if (got.startsWith("THROWN")) {
            wrong.push(`${name}: ${got}, want success or one of the format's codes`);
          }
        }
        assert.deepEqual(wrong, []);
      } finally {
        r.close();
      }
    });
  });
});
