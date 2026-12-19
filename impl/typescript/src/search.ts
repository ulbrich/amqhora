// Full-text search (SPECIFICATION 2.14): the derived FTS5 table cache_search
// over names, the node properties title, description, purpose and tags, and
// the content of text files. Sealed names and content and nodes in the trash
// are never indexed. A search first brings the index up to date, in the same
// transaction as the query.

import { DatabaseSync } from "node:sqlite";
import { type Core, idOf, idOrNull } from "./core.ts";
import { readBlob } from "./content.ts";
import { Db, decodeUtf8, decodeUtf8Lossy, sqliteCode } from "./db.ts";
import { fail } from "./errors.ts";
import { Id } from "./id.ts";
import { validOrEmpty } from "./metadata.ts";
import { utf8Length } from "./validation.ts";

/** One node a search found. */
export interface SearchHit {
  readonly node: Id;
  /** The file's current version; null for folders and files without content. */
  readonly version: Id | null;
  /** As in the view live_nodes: names from the root, a sealed name as {32 hex digits}. */
  readonly path: string;
  /** The best-matching part of a column, the match in [ and ]. */
  readonly snippet: string;
}

/** The number of hits apps ask for when they have no reason to ask for another. */
export const defaultSearchLimit = 50;
/** The most hits one query returns. */
export const maxSearchLimit = 1000;
const maxQueryBytes = 4096;
const maxIndexedContent = 16 << 20;

/** The definition of cache_search, exactly; a table of that name with other SQL is dropped and built again. */
const searchDdl =
  "CREATE VIRTUAL TABLE cache_search USING fts5(name, title, description, purpose, tags, content, " +
  "node_id UNINDEXED, version_id UNINDEXED, tokenize = 'unicode61 remove_diacritics 2')";

const shadowTables = [
  "cache_search_data",
  "cache_search_idx",
  "cache_search_content",
  "cache_search_docsize",
  "cache_search_config",
];

/**
 * What this connection knows of the index: the PRAGMA data_version at which it last made or refreshed it, if nobody
 * wrote since.
 */
const trust = new WeakMap<Core, bigint>();

interface Doc {
  version: Uint8Array | null;
  name: string;
  title: string;
  description: string;
  purpose: string;
  tags: string;
  content: string;
  rowid: number;
}

const sameRow = (a: Doc, b: Doc): boolean =>
  sameVersion(a.version, b.version) &&
  a.name === b.name &&
  a.title === b.title &&
  a.description === b.description &&
  a.purpose === b.purpose &&
  a.tags === b.tags;

function sameVersion(a: Uint8Array | null, b: Uint8Array | null): boolean {
  if (a === null || b === null) return a === b;
  return Buffer.compare(a, b) === 0;
}

function dropSearch(c: Core): void {
  c.db.exec("DROP TABLE IF EXISTS cache_search");
  for (const t of shadowTables) c.db.exec(`DROP TABLE IF EXISTS ${t}`);
}

/** Whether content of this media type is indexed: text/*, JSON, XML, YAML, JavaScript, TOML, or +json and +xml. */
export function isTextualMediaType(mediaType: string): boolean {
  const t = mediaType
    .split(";")[0]!
    .replace(/^[ \t]+|[ \t]+$/g, "")
    .toLowerCase();
  if (
    ["application/json", "application/xml", "application/yaml", "application/javascript", "application/toml"].includes(
      t,
    )
  )
    return true;
  return t.startsWith("text/") || t.endsWith("+json") || t.endsWith("+xml");
}

/** What should be indexed, without content: every node not in the trash, not the root, with a plain name; by ID. */
function searchDocs(c: Core): Map<string, Doc> {
  const prop = (key: string): string =>
    `(SELECT CAST(value AS BLOB) FROM node_properties WHERE node_id = l.id AND key = '${key}' AND typeof(value) = 'text') AS ${key}`;
  const docs = new Map<string, Doc>();
  for (const r of c.db.all(
    `SELECT l.id, CAST(l.name AS BLOB) AS name, l.head_version_id, ${prop("title")}, ${prop("description")}, ` +
      `${prop("purpose")}, ${prop("tags")} FROM live_nodes l WHERE l.type <> 'root' AND typeof(l.name) = 'text' ORDER BY l.id`,
  )) {
    const id = idOf(r.id ?? null);
    const name = decodeUtf8(r.name as Uint8Array);
    if (name === undefined) fail("CORRUPT", "stored text is not valid UTF-8");
    docs.set(id.hex, {
      version: (r.head_version_id as Uint8Array | null) ?? null,
      name,
      title: validOrEmpty(r.title),
      description: validOrEmpty(r.description),
      purpose: validOrEmpty(r.purpose),
      tags: validOrEmpty(r.tags),
      content: "",
      rowid: 0,
    });
  }
  return docs;
}

/** The version's content if it is plain text of at most 16 MiB in valid UTF-8 with a textual media type, else empty. */
function searchContent(c: Core, d: Doc): string {
  if (d.version === null) return "";
  const v = c.version(Id.fromBytes(d.version));
  if (v.sealed || v.size > maxIndexedContent || !isTextualMediaType(v.mediaType)) return "";
  return decodeUtf8(readBlob(c, v)) ?? "";
}

/**
 * Writes the rows of the cache_search of index that differ from what should be indexed; not incremental: the table is
 * empty.
 */
function updateSearch(c: Core, index: Db, incremental: boolean): void {
  const want = searchDocs(c);
  const have = new Map<string, Doc>();
  const extra: number[] = [];
  if (incremental) {
    for (const r of index.all(
      "SELECT rowid, node_id, version_id, name, title, description, purpose, tags FROM cache_search",
    )) {
      const node = r.node_id;
      const key = node instanceof Uint8Array && node.length === 16 ? Id.fromBytes(node).hex : null;
      if (key === null || have.has(key) || !want.has(key)) {
        extra.push(Number(r.rowid));
        continue;
      }
      const text = (v: unknown): string => (typeof v === "string" ? v : "");
      have.set(key, {
        version: r.version_id instanceof Uint8Array ? r.version_id : null,
        name: text(r.name),
        title: text(r.title),
        description: text(r.description),
        purpose: text(r.purpose),
        tags: text(r.tags),
        content: "",
        rowid: Number(r.rowid),
      });
    }
  }
  for (const rowid of extra) index.run("DELETE FROM cache_search WHERE rowid = ?", rowid);
  for (const [key, d] of want) {
    const old = have.get(key);
    if (old !== undefined && sameRow(old, d)) continue;
    if (old !== undefined && sameVersion(old.version, d.version)) {
      index.run(
        "UPDATE cache_search SET name = ?, title = ?, description = ?, purpose = ?, tags = ? WHERE rowid = ?",
        d.name,
        d.title,
        d.description,
        d.purpose,
        d.tags,
        old.rowid,
      );
      continue;
    }
    const content = searchContent(c, d);
    if (old !== undefined) {
      index.run(
        "UPDATE cache_search SET name = ?, title = ?, description = ?, purpose = ?, tags = ?, content = ?, version_id = ? " +
          "WHERE rowid = ?",
        d.name,
        d.title,
        d.description,
        d.purpose,
        d.tags,
        content,
        d.version,
        old.rowid,
      );
      continue;
    }
    index.run(
      "INSERT INTO cache_search (name, title, description, purpose, tags, content, node_id, version_id) " +
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
      d.name,
      d.title,
      d.description,
      d.purpose,
      d.tags,
      content,
      Id.parse(key).raw,
      d.version,
    );
  }
}

/**
 * Brings the search index up to date, then runs `then` with the connection that holds it, in the same transaction. If
 * `then` fails, the refresh is rolled back too.
 *
 * On a container that may be written, the index is cache_search in the file, brought up to date in one write
 * transaction. An index this connection did not make or refresh, with other SQL, or that another connection may have
 * written since (PRAGMA data_version) is dropped and built anew, so a damaged table in someone else's file is never
 * read.
 *
 * On a container opened read-only, the index is cache_search in a temporary database of its own (Core.searchIndex),
 * so the file is never written and its own cache_search never read; see refreshPrivateSearch.
 */
function refreshSearch<T>(c: Core, then: (index: Db) => T): T {
  c.enter();
  if (c.readOnly) return refreshPrivateSearch(c, then);
  const trustedAt = trust.get(c);
  trust.delete(c);
  let version = 0n;
  const result = c.transaction(true, () => {
    version = BigInt(c.db.value("PRAGMA data_version") as number);
    const ddl = c.db.value("SELECT sql FROM sqlite_schema WHERE name = 'cache_search'");
    const trusted = trustedAt === version && ddl === searchDdl;
    if (!trusted) {
      dropSearch(c);
      c.db.exec(searchDdl);
    }
    updateSearch(c, c.db, trusted);
    return then(c.db);
  });
  // commits of this connection do not change data_version
  trust.set(c, version);
  return result;
}

/**
 * refreshSearch on a container opened read-only. The temporary database is opened by the first search; the index in
 * it is brought up to date in a read transaction of the container whenever PRAGMA data_version shows that another
 * connection committed. Nothing else writes it, so it is updated row by row, never rebuilt.
 */
function refreshPrivateSearch<T>(c: Core, then: (index: Db) => T): T {
  const index = (c.searchIndex ??= openSearchIndex());
  const currentAt = trust.get(c);
  trust.delete(c);
  let version = 0n;
  const result = c.transaction(false, () => {
    version = BigInt(c.db.value("PRAGMA data_version") as number);
    index.exec("BEGIN");
    let committed = false;
    try {
      if (currentAt !== version) updateSearch(c, index, true);
      const result = then(index);
      index.exec("COMMIT");
      committed = true;
      return result;
    } finally {
      if (!committed && index.inTransaction) index.exec("ROLLBACK");
    }
  });
  trust.set(c, version);
  return result;
}

/**
 * A temporary database with an empty cache_search. Its empty name makes SQLite keep it in memory and spill it to a
 * temporary file of its own.
 */
function openSearchIndex(): Db {
  const db = new Db(new DatabaseSync(""));
  try {
    db.exec(searchDdl);
    return db;
  } catch (e) {
    db.close();
    throw e;
  }
}

/** search: INVALID_QUERY for a blank query, one over 4,096 bytes, a limit outside 1 to 1,000, or one FTS5 refuses. */
export function search(c: Core, query: string, limit: number): SearchHit[] {
  if (
    typeof query !== "string" ||
    !query.isWellFormed() ||
    query.replace(/^ +| +$/g, "") === "" ||
    utf8Length(query) > maxQueryBytes
  )
    fail("INVALID_QUERY", `a query has 1 to ${maxQueryBytes} bytes and is not blank`);
  if (!Number.isInteger(limit) || limit < 1 || limit > maxSearchLimit)
    fail("INVALID_QUERY", `the limit ${limit} is not between 1 and ${maxSearchLimit}`);
  return refreshSearch(c, (index) => {
    let rows;
    try {
      rows = index.all(
        "SELECT node_id, version_id, CAST(snippet(cache_search, -1, '[', ']', '…', 10) AS BLOB) AS snip " +
          "FROM cache_search WHERE cache_search MATCH ? ORDER BY rank, node_id LIMIT ?",
        query,
        limit,
      );
    } catch (e) {
      if (sqliteCode(e) === 1) fail("INVALID_QUERY", "SQLite refuses the query", e);
      throw e;
    }
    const hits: SearchHit[] = [];
    for (const r of rows) {
      const node = idOf(r.node_id ?? null);
      const live = c.db.get("SELECT CAST(path AS BLOB) AS path FROM live_nodes WHERE id = ?", node.raw);
      if (live === undefined) continue;
      hits.push({
        node,
        version: idOrNull(r.version_id ?? null),
        path: live.path === null ? "" : decodeUtf8Lossy(live.path as Uint8Array),
        snippet: r.snip === null ? "" : decodeUtf8Lossy(r.snip as Uint8Array),
      });
    }
    return hits;
  });
}

/** Brings the index up to date, creating it if needed; search does this by itself. */
export function refresh(c: Core): void {
  refreshSearch(c, () => undefined);
}

/** Removes the index from the file; the next search builds it again. On a container opened read-only it fails. */
export function drop(c: Core): void {
  c.enter();
  trust.delete(c);
  c.transaction(true, () => dropSearch(c));
}
