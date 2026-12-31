// The canonical dump of a container's state that the conformance tests
// compare (conformance/README.md, "Canonical dump"), and the raw dump that
// `make conformance-cross` compares across the libraries.

import { dumpPreviews } from "./previews.ts";
import { dumpSignatures } from "./signatures.ts";
import { type Core, hex, nodeSelect, safe, storedText, versionSelect } from "./core.ts";
import { decodeUtf8Lossy } from "./db.ts";

export interface DumpNode {
  id: string;
  parent: string | null;
  type: string;
  name: string | null;
  name_sealed: boolean;
  name_mac: string | null;
  head: string | null;
  is_writable: boolean;
  is_deletable: boolean;
  keep_copies: number | bigint | null;
  change_count: number | bigint;
  created_at: number;
  updated_at: number;
  changed_at: number;
  deleted_at: number | null;
}

export interface DumpVersion {
  id: string;
  node: string;
  parent: string | null;
  version: string;
  blob: string;
  media_type: string;
  comment: string | null;
  created_by: string | null;
  created_at: number;
  deleted_at: number | null;
  sealed: boolean;
}

/** A container's state in the canonical form of the conformance tests. */
export interface Dump {
  nodes: DumpNode[];
  versions: DumpVersion[];
  blobs: { hash: string; size: number; chunks: number[]; sealed: boolean }[];
  tombstones: { id: string; kind: string; node: string | null; version: string | null }[];
  properties: { key: string; value: string }[];
  previews: {
    node: string;
    max_px: number;
    media_type: string;
    hash: string | null;
    size: number;
    created_at: number;
    sealed: boolean;
  }[];
  signatures: {
    id: string;
    scope: string;
    version: string | null;
    scheme: string;
    signer: string | null;
    public_key: string | null;
    payload: string;
    created_at: number;
  }[];
  node_properties: { node: string; key: string; value: string | null }[];
  extension_tables: { name: string; purpose: string; owner: string | null; changed_at: number }[];
  keys: { id: string; key_id: string; kdf: string; label: string | null; created_at: number }[];
  unlocked: boolean;
}

/** The dump, read in the caller's transaction. */
export function dump(c: Core): Dump {
  const d: Dump = {
    nodes: [],
    versions: [],
    blobs: [],
    tombstones: [],
    properties: [],
    previews: [],
    signatures: [],
    node_properties: [],
    extension_tables: [],
    keys: [],
    unlocked: c.key !== null,
  };
  for (const n of c.nodes(nodeSelect + " ORDER BY id")) {
    d.nodes.push({
      id: n.id.hex,
      parent: n.parent?.hex ?? null,
      type: n.kind,
      name: !n.nameSealed || c.key !== null ? n.name : null,
      name_sealed: n.nameSealed,
      name_mac: n.nameMac === null ? null : hex(n.nameMac),
      head: n.head?.hex ?? null,
      is_writable: n.isWritable,
      is_deletable: n.isDeletable,
      keep_copies: n.keepCopies,
      change_count: safe(n.changeCount),
      created_at: n.createdAt,
      updated_at: n.updatedAt,
      changed_at: n.changedAt,
      deleted_at: n.deletedAt,
    });
  }
  for (const v of c.versions(versionSelect + " ORDER BY v.id")) {
    d.versions.push({
      id: v.id.hex,
      node: v.file.hex,
      parent: v.parent?.hex ?? null,
      version: v.label,
      blob: v.hash,
      media_type: v.mediaType,
      comment: v.comment,
      created_by: v.createdBy,
      created_at: v.createdAt,
      deleted_at: v.deletedAt,
      sealed: v.sealed,
    });
  }
  for (const r of c.db.all(
    "SELECT b.hash, b.size, b.encryption IS NOT NULL AS sealed, k.size AS chunk " +
      "FROM blobs b LEFT JOIN blob_chunks k ON k.blob_hash = b.hash ORDER BY b.hash, k.seq",
  )) {
    const h = hex(r.hash as Uint8Array);
    let last = d.blobs.at(-1);
    if (last === undefined || last.hash !== h) {
      last = { hash: h, size: Number(r.size), chunks: [], sealed: r.sealed === 1 };
      d.blobs.push(last);
    }
    if (r.chunk !== null) last.chunks.push(Number(r.chunk));
  }
  for (const r of c.db.all("SELECT id, kind, node_id, CAST(version AS BLOB) AS version FROM tombstones ORDER BY id")) {
    d.tombstones.push({
      id: hex(r.id as Uint8Array),
      kind: String(r.kind),
      node: r.node_id === null ? null : hex(r.node_id as Uint8Array),
      version: r.version === null ? null : storedText(r.version),
    });
  }
  for (const r of c.db.all(
    "SELECT CAST(key AS BLOB) AS key, CAST(value AS BLOB) AS value FROM container_properties ORDER BY key",
  )) {
    d.properties.push({ key: storedText(r.key ?? null), value: storedText(r.value ?? null) });
  }
  for (const r of c.db.all(
    "SELECT node_id, CAST(key AS BLOB) AS key, CAST(value AS BLOB) AS value, typeof(value) = 'text' AS text " +
      "FROM node_properties ORDER BY node_id, key",
  )) {
    d.node_properties.push({
      node: hex(r.node_id as Uint8Array),
      key: decodeUtf8Lossy(r.key as Uint8Array),
      value: r.text === 1 ? decodeUtf8Lossy(r.value as Uint8Array) : null,
    });
  }
  for (const r of c.db.allBig(
    "SELECT CAST(name AS BLOB) AS name, CAST(purpose AS BLOB) AS purpose, CAST(owner AS BLOB) AS owner, changed_at " +
      "FROM extension_tables ORDER BY name",
  )) {
    d.extension_tables.push({
      name: decodeUtf8Lossy(r.name as Uint8Array),
      purpose: decodeUtf8Lossy(r.purpose as Uint8Array),
      owner: r.owner === null ? null : decodeUtf8Lossy(r.owner as Uint8Array),
      changed_at: Number(r.changed_at),
    });
  }
  for (const r of c.db.allBig(
    "SELECT id, key_id, kdf, CAST(label AS BLOB) AS label, created_at FROM encryption_keys ORDER BY id",
  )) {
    d.keys.push({
      id: hex(r.id as Uint8Array),
      key_id: hex(r.key_id as Uint8Array),
      kdf: String(r.kdf),
      label: r.label === null ? null : storedText(r.label),
      created_at: Number(r.created_at),
    });
  }
  d.previews = dumpPreviews(c);
  d.signatures = dumpSignatures(c);
  return d;
}

/**
 * The raw dump (conformance/README.md, "Raw dump"): every table but SQLite's
 * own and the derived ones, by name, each row's columns as SQLite's quote()
 * gives them, sorted; meta's created_by left out. Bytes, since text in the
 * file need not be UTF-8.
 */
export function rawDump(c: Core): Uint8Array {
  const out: Uint8Array[] = [];
  const line = (s: string | Uint8Array): void => {
    out.push(typeof s === "string" ? Buffer.from(s, "utf8") : s);
  };
  const tables = c.db
    .all(
      "SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' " +
        "AND name NOT LIKE 'cache\\_%' ESCAPE '\\' ORDER BY name",
    )
    .map((r) => String(r.name));
  for (const table of tables) {
    const columns = c.db.all("SELECT name FROM pragma_table_info(?) ORDER BY cid", table).map((r) => String(r.name));
    const quoted = columns.map((col) => `quote("${col.replaceAll('"', '""')}")`);
    const where = table === "meta" ? " WHERE key <> 'created_by'" : "";
    line(`${table}\n`);
    for (const r of c.db.all(
      `SELECT CAST(${quoted.join(" || ',' || ")} AS BLOB) AS r FROM "${table}"${where} ORDER BY ${quoted.join(", ")}`,
    )) {
      line(" ");
      line(r.r as Uint8Array);
      line("\n");
    }
  }
  return new Uint8Array(Buffer.concat(out));
}
