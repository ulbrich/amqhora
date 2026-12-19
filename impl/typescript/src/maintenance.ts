// Checking, repairing and compacting a container's file.

import { createHash, createHmac } from "node:crypto";
import { be64, openWith, sealContext, sealedOverhead } from "./crypto.ts";
import { type Core, hex } from "./core.ts";
import { decodeUtf8, decodeUtf8Lossy } from "./db.ts";
import { invalidArgument } from "./errors.ts";
import { Id } from "./id.ts";
import { integrityChecks, optimisationIndexes } from "./open.ts";
import { schemaSql } from "./schema.ts";

/** What check finds wrong with a container file; the same values in every implementation. */
export type ProblemKind =
  /** PRAGMA integrity_check reports damage of the SQLite file itself. */
  | "integrity"
  /** A row refers to a row that does not exist (PRAGMA foreign_key_check). */
  | "foreign_key"
  /** A node that cannot be reached from the root: its parents form a cycle or lead nowhere. */
  | "unreachable_node"
  /** Content that no version uses; collectGarbage or repair removes it. */
  | "orphaned_blob"
  /** Chunks missing, of the wrong size, or not matching the content's hash. */
  | "damaged_content"
  /** An index that only speeds things up is missing; repair creates it. */
  | "missing_index"
  /** The register of extension tables names a table the file does not have. */
  | "missing_extension_table"
  /** A table x_… that the register of extension tables does not name. */
  | "unregistered_extension_table"
  /** A foreign key from an extension table to a core table that breaks R12. */
  | "extension_foreign_key"
  /** Text in a core table that is not UTF-8, where operations fail with CORRUPT (R10). */
  | "invalid_text";

/** One problem check found. */
export interface Problem {
  readonly kind: ProblemKind;
  /** What is wrong, for people: a table and row, a hash or SQLite's message. */
  readonly detail: string;
}

/**
 * Every text value of the core tables that operations read as text, but
 * those of meta (which open checks) and those that CHECK constraints confine
 * to ASCII (which quick_check checks): the column, the row and the bytes.
 */
const textSql = `SELECT 'container_properties.key' AS c, lower(hex(key)) AS r, CAST(key AS BLOB) AS t FROM container_properties
UNION ALL SELECT 'container_properties.value', lower(hex(key)), CAST(value AS BLOB) FROM container_properties
UNION ALL SELECT 'nodes.name', lower(hex(id)), CAST(name AS BLOB) FROM nodes WHERE typeof(name) = 'text'
UNION ALL SELECT 'nodes.role', lower(hex(id)), CAST(role AS BLOB) FROM nodes WHERE typeof(role) = 'text'
UNION ALL SELECT 'versions.media_type', lower(hex(id)), CAST(media_type AS BLOB) FROM versions
UNION ALL SELECT 'versions.comment', lower(hex(id)), CAST(comment AS BLOB) FROM versions
  WHERE typeof(comment) = 'text'
UNION ALL SELECT 'versions.created_by', lower(hex(id)), CAST(created_by AS BLOB) FROM versions
  WHERE typeof(created_by) = 'text'
UNION ALL SELECT 'node_properties.key', lower(hex(node_id)) || ' ' || lower(hex(key)), CAST(key AS BLOB)
  FROM node_properties
UNION ALL SELECT 'node_properties.value', lower(hex(node_id)) || ' ' || lower(hex(key)), CAST(value AS BLOB)
  FROM node_properties WHERE typeof(value) = 'text'
UNION ALL SELECT 'extension_tables.purpose', lower(hex(name)), CAST(purpose AS BLOB) FROM extension_tables
UNION ALL SELECT 'extension_tables.owner', lower(hex(name)), CAST(owner AS BLOB) FROM extension_tables
  WHERE typeof(owner) = 'text'
UNION ALL SELECT 'encryption_keys.kdf_params', lower(hex(id)), CAST(kdf_params AS BLOB) FROM encryption_keys
  WHERE typeof(kdf_params) = 'text'
UNION ALL SELECT 'encryption_keys.label', lower(hex(id)), CAST(label AS BLOB) FROM encryption_keys
  WHERE typeof(label) = 'text'
UNION ALL SELECT 'signatures.signer', lower(hex(id)), CAST(signer AS BLOB) FROM signatures
  WHERE typeof(signer) = 'text'
UNION ALL SELECT 'tombstones.version', lower(hex(id)), CAST(version AS BLOB) FROM tombstones
  WHERE typeof(version) = 'text'`;

/** The tables x_… the register does not name, but the shadow tables of an FTS5 table. */
const unregisteredSql = `SELECT CAST('table ' || name AS BLOB) AS d FROM sqlite_schema AS t
WHERE type = 'table' AND substr(name, 1, 2) = 'x_'
  AND name NOT IN (SELECT name FROM extension_tables)
  AND NOT EXISTS (SELECT 1 FROM sqlite_schema AS v WHERE v.type = 'table' AND v.rootpage = 0
    AND t.name IN (v.name || '_data', v.name || '_idx', v.name || '_content', v.name || '_docsize',
      v.name || '_config'))
ORDER BY name`;

/**
 * The foreign keys from extension tables to other tables that do not refer to
 * the other table's primary key, column by column, or lack ON DELETE CASCADE
 * (R12), in the order of the table's definition (SQLite numbers them backwards).
 */
const extensionFkSql = `WITH f AS (
  SELECT t.name AS tbl, k.id, k.seq, k."table" AS parent, k."from" AS col, k."to" AS target, k.on_delete
  FROM sqlite_schema AS t, pragma_foreign_key_list(t.name) AS k
  WHERE t.type = 'table' AND t.rootpage <> 0
    AND (substr(t.name, 1, 2) = 'x_' OR substr(t.name, 1, 6) = 'cache_')
    AND NOT (substr(k."table", 1, 2) = 'x_' OR substr(k."table", 1, 6) = 'cache_'))
SELECT CAST('table ' || tbl || ': foreign key (' || group_concat(col, ', ') || ') to ' || parent AS BLOB) AS d
FROM f GROUP BY tbl, id
HAVING max(on_delete <> 'CASCADE' OR (target IS NOT NULL AND lower(target) IS NOT
    (SELECT lower(name) FROM pragma_table_info(parent) WHERE pk = seq + 1)))
  OR count(*) <> (SELECT count(*) FROM pragma_table_info(parent) WHERE pk > 0)
ORDER BY tbl, id DESC`;

/** The CREATE INDEX statement of each optimisation index, as the schema has it. */
function indexStatements(): Map<string, string> {
  const out = new Map<string, string>();
  for (const stmt of schemaSql.replace(/--[^\n]*/g, "").split(";")) {
    const fields = stmt.trim().split(/\s+/);
    if (
      fields.length >= 3 &&
      fields[0] === "CREATE" &&
      fields[1] === "INDEX" &&
      optimisationIndexes.includes(fields[2]!)
    ) {
      out.set(fields[2]!, fields.join(" "));
    }
  }
  return out;
}

/** The optimisation indexes the file lacks, with the SQL that creates each. */
function missingIndexes(c: Core): [string, string][] {
  const sql = indexStatements();
  return optimisationIndexes
    .filter((name) => !c.db.flag("SELECT EXISTS (SELECT 1 FROM sqlite_schema WHERE type = 'index' AND name = ?)", name))
    .map((name) => [name, sql.get(name)!]);
}

/** The problems of the file, in the caller's transaction. */
export function problems(c: Core, content: boolean): Problem[] {
  const found: Problem[] = [];
  const add = (kind: ProblemKind, detail: string): void => {
    found.push({ kind, detail });
  };
  // table by table if a virtual table could run its module's check on the file's data
  for (const q of integrityChecks(c, "integrity_check")) {
    for (const r of c.db.all(q)) {
      const line = String(Object.values(r)[0]);
      if (line !== "ok") add("integrity", line);
    }
  }
  // table by table: a foreign key to columns that are not unique makes SQLite refuse to check its table, and only it
  const tables = c.db
    .all("SELECT CAST(name AS BLOB) AS name FROM sqlite_schema WHERE type = 'table' AND rootpage <> 0 ORDER BY name")
    .map((r) => r.name as Uint8Array);
  for (const table of tables) {
    const name = decodeUtf8Lossy(table);
    let rows;
    try {
      rows = c.db.all(
        'SELECT CAST("table" AS BLOB) AS child, rowid, CAST(parent AS BLOB) AS parent FROM pragma_foreign_key_check(?)',
        name,
      );
    } catch {
      add("foreign_key", `${name} has a foreign key to columns that are not unique`);
      continue;
    }
    for (const r of rows) {
      const row = r.rowid === null ? "null" : String(r.rowid);
      add(
        "foreign_key",
        `${decodeUtf8Lossy(r.child as Uint8Array)} row ${row} refers to a missing ${decodeUtf8Lossy(r.parent as Uint8Array)}`,
      );
    }
  }
  for (const r of c.db.all(
    `WITH RECURSIVE down(id) AS (SELECT id FROM nodes WHERE parent_id IS NULL
       UNION SELECT n.id FROM nodes n JOIN down ON n.parent_id = down.id)
     SELECT id FROM nodes WHERE id NOT IN (SELECT id FROM down) ORDER BY id`,
  )) {
    const raw = r.id as Uint8Array;
    // the usual form of an ID, as the other libraries write it; the bytes in hex if it is none
    add("unreachable_node", `node ${raw instanceof Uint8Array && raw.length === 16 ? Id.fromBytes(raw) : hex(raw)}`);
  }
  for (const r of c.db.all(
    "SELECT hash FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash) ORDER BY hash",
  )) {
    add("orphaned_blob", `blob ${hex(r.hash as Uint8Array)}`);
  }
  for (const [name] of missingIndexes(c)) add("missing_index", `index ${name}`);
  for (const r of c.db.all(
    "SELECT CAST(name AS BLOB) AS name FROM extension_tables WHERE name NOT IN " +
      "(SELECT name FROM sqlite_schema WHERE type = 'table') ORDER BY name",
  )) {
    add("missing_extension_table", `table ${decodeUtf8Lossy(r.name as Uint8Array)}`);
  }
  for (const [kind, sql] of [
    ["unregistered_extension_table", unregisteredSql],
    ["extension_foreign_key", extensionFkSql],
  ] as const) {
    for (const r of c.db.all(sql)) add(kind, decodeUtf8Lossy(r.d as Uint8Array));
  }
  // sorted here, not by SQLite: the order of a compound query is not defined
  const invalid: string[] = [];
  for (const r of c.db.all(textSql)) {
    if (decodeUtf8(r.t as Uint8Array) === undefined) invalid.push(`${String(r.c)} of ${String(r.r)} is not UTF-8`);
  }
  invalid.sort();
  for (const d of invalid) add("invalid_text", d);
  if (!content) return found;
  for (const b of c.db.all(
    // the size as text: a damaged file may hold one beyond 2^53
    "SELECT hash, CAST(size AS TEXT) AS size, encryption IS NOT NULL AS sealed, compression IS NOT NULL AS compressed " +
      "FROM blobs ORDER BY hash",
  )) {
    const hash = b.hash as Uint8Array;
    const damage = blobDamage(c, hash, BigInt(String(b.size)), b.sealed === 1, b.compressed === 1);
    if (damage !== null) add("damaged_content", `blob ${hex(hash)}: ${damage}`);
  }
  return found;
}

/** Why a blob's chunks do not make up its content, or null if they do. */
function blobDamage(c: Core, hash: Uint8Array, size: bigint, sealed: boolean, compressed: boolean): string | null {
  if (compressed) return null; // a newer format version; reading reports it
  // sealed content is checked only while unlocked; locked, only the chunk sizes count
  const key = sealed ? c.key : null;
  const h = key !== null ? createHmac("sha256", key.content) : createHash("sha256");
  // a sealed value: a version byte, the key_id, the nonce and the tag (57 bytes)
  const overhead = sealed ? sealedOverhead : 0;
  let total = 0n;
  let i = 0;
  for (const r of c.db.iterate("SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq", hash)) {
    let data = r.data as Uint8Array;
    if (Number(r.seq) !== i) return `chunk ${i} is missing`;
    if (data.length !== Number(r.size) + overhead) return `chunk ${i} has the wrong size`;
    if (key !== null) {
      const opened = openWith(key.seal, key.id, sealContext("blob_chunks.data", hash, be64(i)), data);
      if (opened === null) return `chunk ${i} does not open`;
      data = opened;
    }
    h.update(data);
    total += BigInt(Number(r.size));
    i++;
  }
  if (total !== size) return `the chunks hold ${total} bytes, not ${size}`;
  if (sealed && key === null) return null;
  if (Buffer.compare(h.digest(), hash) !== 0) return "the content does not match its hash";
  return null;
}

/** Check: what is wrong with the file; with content, every blob is read and checked. */
export function check(c: Core, content: boolean): Problem[] {
  return c.view(() => problems(c, content));
}

/**
 * Repair: creates missing optimisation indexes, rebuilds the indexes and
 * removes content no version uses and rows that belong to nothing; returns
 * what check still finds.
 */
export function repair(c: Core, content: boolean): Problem[] {
  c.change(() => {
    for (const [, sql] of missingIndexes(c)) c.db.exec(sql);
    for (const sql of [
      "REINDEX",
      "DELETE FROM blob_chunks WHERE blob_hash NOT IN (SELECT hash FROM blobs)",
      "DELETE FROM node_properties WHERE node_id NOT IN (SELECT id FROM nodes)",
      "DELETE FROM previews WHERE node_id NOT IN (SELECT id FROM nodes)",
      "DELETE FROM signatures WHERE version_id IS NOT NULL AND version_id NOT IN (SELECT id FROM versions)",
      "DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)",
    ]) {
      c.db.exec(sql);
    }
  });
  return check(c, content);
}

/** Compact: gives the space of deleted data back to the file system; returns how many bytes the file shrank by. */
export function compact(c: Core): number {
  c.enter();
  if (c.reading > 0) invalidArgument("a read transaction cannot compact");
  const pageSize = Number(c.db.value("PRAGMA page_size"));
  const before = Number(c.db.value("PRAGMA page_count"));
  c.db.exec("PRAGMA incremental_vacuum");
  const after = Number(c.db.value("PRAGMA page_count"));
  return (before - after) * pageSize;
}
