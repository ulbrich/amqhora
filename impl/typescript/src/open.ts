// Creating and opening containers: the connection's settings and the checks
// of rules R8 to R10 and R12 (SPECIFICATION 5).

import { statSync, openSync, closeSync, rmSync } from "node:fs";
import { resolve } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { type ContainerInfo, Core, type Sources, storedText } from "./core.ts";
import { Db, decodeUtf8, maxSqlBytes, maxValueBytes, sqliteCode, SQLITE_CORRUPT, SQLITE_NOTADB } from "./db.ts";
import { AmqhoraError, fail, invalidArgument } from "./errors.ts";
import { installGuard } from "./guard.ts";
import { Id } from "./id.ts";
import { schemaSql, schemaVersion } from "./schema.ts";
import { isValidMediaType, maxCreatedByBytes, utf8Length } from "./validation.ts";

/** PRAGMA application_id of every container: "AMQ1". */
export const applicationId = 0x414d5131;
/** The specification version this library implements (meta.format_version). */
export const formatVersion = "1.0";
/** The version of this package, written to meta.created_by by default. */
export const packageVersion = "0.1.0-dev.1";
/** The default size of the chunks content is stored in. */
export const defaultChunkSize = 4 << 20;
/** The largest allowed chunk size. */
export const maxChunkSize = 64 << 20;
/** The path of a container that lives in memory only. */
export const memory = ":memory:";
/** The default cost of a new password: Argon2id with 64 MiB and 3 passes. */
export const defaultArgon2MemoryKiB = 64 << 10;
export const defaultArgon2Passes = 3;

/** How a container is opened. */
export interface OpenOptions {
  /**
   * Open the file in SQLite's read-only mode with query_only on: every write
   * fails with SQLite's read-only error before its own checks, and the file
   * is never written.
   */
  readOnly?: boolean;
  /** See {@link CreateOptions.fullSync}. */
  fullSync?: boolean;
}

/** How a container is created. */
export interface CreateOptions {
  /**
   * Make every commit reach the disk itself on macOS and iOS, not only the
   * drive's cache (PRAGMA fullfsync and checkpoint_fullfsync): there a plain
   * fsync leaves the data in the drive's cache, where a power failure loses
   * it. A full sync takes milliseconds instead of microseconds. Other systems
   * flush with every fsync already and ignore it. Off by default, as in
   * SQLite; the connections of openAppConnection get the same setting.
   */
  fullSync?: boolean;
  /** The size of the chunks content is stored in: 1 byte to 64 MiB, 4 MiB by default. */
  chunkSize?: number;
  /** The app that creates it (meta.created_by), at most 1 KiB; this library by default. */
  createdBy?: string;
  /** Which kind of app document it is (meta.document_type), a media type. */
  documentType?: string;
}

function checkArgon2(s: Sources): void {
  const memoryOk = Number.isInteger(s.argon2MemoryKiB) && s.argon2MemoryKiB >= 8 && s.argon2MemoryKiB <= 1 << 20;
  const passesOk = Number.isInteger(s.argon2Passes) && s.argon2Passes >= 1 && s.argon2Passes <= 16;
  if (!memoryOk || !passesOk) invalidArgument("the Argon2id cost is outside 8 KiB to 1 GiB and 1 to 16 passes");
}

/** Opens the connection with what every connection needs (R3, R4, R10). */
function connect(path: string | null, readOnly: boolean, fullSync: boolean, sources: Sources): Core {
  const raw = new DatabaseSync(path ?? memory, {
    readOnly,
    defensive: true,
    enableForeignKeyConstraints: true,
    // "text" as a string where no column has that name, as SQLite's default build (Go's and Rust's) reads it:
    // the statements of an app's write callback compile the same in every library
    enableDoubleQuotedStringLiterals: true,
    timeout: 5000,
    limits: { length: maxValueBytes, sqlLength: maxSqlBytes },
  });
  const db = new Db(raw);
  const c = new Core(db, sources, path, readOnly, fullSync);
  try {
    // busy_timeout: wait up to 5 s for another connection's write instead of failing at once
    const pragmas = ["foreign_keys = ON", "trusted_schema = OFF", "secure_delete = ON", "busy_timeout = 5000"];
    if (fullSync) pragmas.push("fullfsync = ON", "checkpoint_fullfsync = ON");
    // also temporary tables: a streamed write fails before it reads its source
    if (readOnly) pragmas.push("query_only = ON");
    for (const p of pragmas) db.exec(`PRAGMA ${p}`);
    installGuard(raw, c.guard);
  } catch (e) {
    db.close();
    throw e;
  }
  return c;
}

/** Creates a container at path, which must not exist; on failure nothing is left behind. */
export function createCore(path: string, o: CreateOptions, sources: Sources): Core {
  checkArgon2(sources);
  const chunkSize = o.chunkSize ?? defaultChunkSize;
  if (!Number.isInteger(chunkSize) || chunkSize < 1 || chunkSize > maxChunkSize) {
    invalidArgument(`chunk size ${chunkSize} is not between 1 and ${maxChunkSize}`);
  }
  const createdBy = o.createdBy ?? `amqhora-typescript ${packageVersion}`;
  if (typeof createdBy !== "string" || !createdBy.isWellFormed() || utf8Length(createdBy) > maxCreatedByBytes) {
    invalidArgument(`created-by is longer than ${maxCreatedByBytes} bytes or not valid Unicode`);
  }
  if (o.documentType !== undefined && !isValidMediaType(o.documentType)) {
    invalidArgument(`document type ${JSON.stringify(o.documentType)} is not a media type`);
  }
  const abs = path === memory ? null : resolve(path);
  if (abs !== null) closeSync(openSync(abs, "wx")); // fails if the file exists, also when another process makes it now
  let c: Core | null = null;
  try {
    c = connect(abs, false, o.fullSync === true, sources);
    initialize(c, chunkSize, createdBy, o.documentType ?? null);
    return c;
  } catch (e) {
    c?.db.close();
    if (abs !== null) for (const f of [abs, `${abs}-journal`, `${abs}-wal`, `${abs}-shm`]) rmSync(f, { force: true });
    throw e;
  }
}

function initialize(c: Core, chunkSize: number, createdBy: string, documentType: string | null): void {
  if (c.db.value("SELECT count(*) FROM sqlite_schema") !== 0)
    throw new Error("a new container needs an empty database");
  const now = c.now();
  const meta: [string, string][] = [
    ["format", "amqhora"],
    ["format_version", formatVersion],
    ["min_reader_version", formatVersion],
    ["container_id", c.ids.nextId().toString()],
    ["created_at", String(now)],
    ["created_by", createdBy],
    ["chunk_size", String(chunkSize)],
  ];
  if (documentType !== null) meta.push(["document_type", documentType]);
  // no effect inside a transaction, so before it; the schema repeats it
  c.db.exec("PRAGMA auto_vacuum = INCREMENTAL");
  if (c.db.value("PRAGMA auto_vacuum") !== 2) throw new Error("auto_vacuum is not incremental");
  c.transaction(true, () => {
    c.db.exec(schemaSql);
    for (const [k, v] of meta) c.db.run("INSERT INTO meta (key, value) VALUES (?, ?)", k, v);
    c.db.run(
      "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) VALUES (?, NULL, 'root', '', ?, ?, ?)",
      Id.root.raw,
      now,
      now,
      now,
    );
  });
  c.info = readInfo(new Map(meta));
}

/** Opens the container at path; NOT_A_CONTAINER, CORRUPT or UNSUPPORTED_VERSION for one it cannot open. */
export function openCore(path: string, o: OpenOptions, sources: Sources): Core {
  checkArgon2(sources);
  const abs = resolve(path);
  if (statSync(abs).isDirectory()) fail("NOT_A_CONTAINER", `${path} is a directory`);
  const c = connect(abs, o.readOnly === true, o.fullSync === true, sources);
  try {
    c.info = check(c);
    return c;
  } catch (e) {
    c.db.close();
    if (!(e instanceof AmqhoraError) && sqliteCode(e) !== undefined && (sqliteCode(e)! & 0xff) === SQLITE_CORRUPT) {
      fail("CORRUPT", "SQLite finds damage", e);
    }
    throw e;
  }
}

/** The checks of open, in the order of SPECIFICATION 5. */
function check(c: Core): ContainerInfo {
  let appId: number;
  try {
    appId = Number(c.db.value("PRAGMA application_id"));
  } catch (e) {
    const code = sqliteCode(e);
    if (code !== undefined && (code & 0xff) === SQLITE_NOTADB) fail("NOT_A_CONTAINER", "not a database", e);
    throw e;
  }
  if (appId !== applicationId) fail("NOT_A_CONTAINER", `wrong application ID ${appId.toString(16)}`);
  const version = Number(c.db.value("PRAGMA user_version"));
  if (version > schemaVersion) fail("UNSUPPORTED_VERSION", `schema version ${version} is newer than ${schemaVersion}`);
  if (version !== schemaVersion) fail("NOT_A_CONTAINER", `unknown schema version ${version}`);
  checkSchema(c);
  quickCheck(c);
  const info = readInfo(readMeta(c));
  if (compareVersions(info.minReaderVersion, formatVersion) > 0) {
    fail("UNSUPPORTED_VERSION", `the container needs a reader for version ${info.minReaderVersion}`);
  }
  return info;
}

// ---------------------------------------------------------------------------
// The schema (R9, R12)

/** SQLite's white space; U+00A0 is part of a name to SQLite. */
const whiteSpace = /[ \t\n\f\r]+/g;
const sqlComment = /--[^\n]*/g;

/** Drops "--" comments and turns every run of white space into one space. */
export function normalizeSql(s: string): string {
  return s
    .replace(sqlComment, " ")
    .replace(whiteSpace, " ")
    .replace(/^ +| +$/g, "");
}

/** The tables SQLite adds on its own: for AUTOINCREMENT and for ANALYZE, with their fixed SQL. */
const sqliteInternalTables = new Map([
  ["sqlite_sequence", "CREATE TABLE sqlite_sequence(name,seq)"],
  ["sqlite_stat1", "CREATE TABLE sqlite_stat1(tbl,idx,stat)"],
  ["sqlite_stat4", "CREATE TABLE sqlite_stat4(tbl,idx,neq,nlt,ndlt,sample)"],
]);

/** The indexes of the canonical schema a file may lack: they only make queries faster. */
export const optimisationIndexes = ["nodes_parent", "nodes_head", "tombstones_version"];

interface SchemaObject {
  type: string;
  sql: string;
}

let canonical: Map<string, SchemaObject> | null = null;

/** The objects the schema creates, as SQLite stores them and normalised, built once. */
export function canonicalSchema(): Map<string, SchemaObject> {
  if (canonical === null) {
    const db = new DatabaseSync(":memory:");
    try {
      db.exec(schemaSql);
      const out = new Map<string, SchemaObject>();
      for (const r of db.prepare("SELECT type, name, sql FROM sqlite_schema WHERE sql IS NOT NULL").all()) {
        out.set(r.name as string, { type: r.type as string, sql: normalizeSql(r.sql as string) });
      }
      canonical = out;
    } finally {
      db.close();
    }
  }
  return canonical;
}

/** Whether a table may be added to a container (R12): x_… (app data) or cache_… (derived data). */
export function isExtensionTable(name: string): boolean {
  return name.startsWith("x_") || name.startsWith("cache_");
}

/**
 * Rules R9 and R12: every object of the canonical schema is there and
 * unchanged (comments and white space aside), but for the optimisation
 * indexes, which may be missing, and every other object is an extension
 * table, a derived table (with the shadow tables of an FTS5 table, which
 * share its prefix) or an index on one.
 */
function checkSchema(c: Core): void {
  const want = canonicalSchema();
  const found = new Map<string, SchemaObject>();
  const rows = c.db.all(
    "SELECT CAST(type AS BLOB) AS type, CAST(name AS BLOB) AS name, CAST(tbl_name AS BLOB) AS tbl_name, " +
      "CAST(sql AS BLOB) AS sql, typeof(type) = 'text' AND typeof(name) = 'text' AND typeof(tbl_name) = 'text' " +
      "AND typeof(sql) IN ('text', 'null') AS is_text FROM sqlite_schema",
  );
  for (const r of rows) {
    // anything but text the other libraries cannot read as text
    if (r.is_text !== 1) fail("NOT_A_CONTAINER", "the schema has an entry that is not text");
    const text = (v: unknown): string | null => {
      if (v === null) return null;
      const s = decodeUtf8(v as Uint8Array);
      // R10: text in the schema that is not UTF-8 is damage, also in an extension table's statement
      if (s === undefined) fail("NOT_A_CONTAINER", "the schema has text that is not valid UTF-8");
      return s;
    };
    const type = text(r.type)!;
    const name = text(r.name)!;
    const table = text(r.tbl_name)!;
    const sql = text(r.sql);
    if (want.has(name)) {
      found.set(name, { type, sql: normalizeSql(sql ?? "") });
    } else if (sql === null && type === "index" && want.has(table)) {
      // SQLite's own index for a UNIQUE or PRIMARY KEY constraint
    } else if (type === "table" && sql !== null && sqliteInternalTables.get(name) === normalizeSql(sql)) {
      // SQLite's own table for AUTOINCREMENT or ANALYZE
    } else if ((type === "table" || type === "index") && isExtensionTable(table)) {
      // an extension or derived table, or an index on one
    } else {
      fail("NOT_A_CONTAINER", `unknown ${type} ${name}`);
    }
  }
  for (const [name, object] of want) {
    const there = found.get(name);
    if (there === undefined && optimisationIndexes.includes(name)) continue;
    if (there === undefined || there.type !== object.type || there.sql !== object.sql) {
      fail("NOT_A_CONTAINER", `schema object ${name} is missing or changed`);
    }
  }
}

/**
 * The statements that run `pragma` (quick_check or integrity_check) over the
 * file. With a virtual table in the file, every other table is checked on
 * its own instead, so that no virtual table's module runs on data the file
 * controls (R10).
 */
export function integrityChecks(c: Core, pragma: string): string[] {
  const virtual = c.db.flag(
    "SELECT EXISTS (SELECT 1 FROM sqlite_schema WHERE type = 'table' AND sql LIKE 'create virtual%')",
  );
  if (!virtual) return [`PRAGMA ${pragma}`];
  const checks = [`PRAGMA ${pragma}(sqlite_schema)`];
  for (const r of c.db.all(
    "SELECT name FROM sqlite_schema WHERE type = 'table' AND sql NOT LIKE 'create virtual%' ORDER BY name",
  )) {
    checks.push(`PRAGMA ${pragma}("${String(r.name).replaceAll('"', '""')}")`);
  }
  return checks;
}

/** PRAGMA quick_check, which also checks CHECK constraints: CORRUPT if it finds damage. */
function quickCheck(c: Core): void {
  for (const q of integrityChecks(c, "quick_check")) {
    const result = c.db.value(q);
    if (result !== "ok") fail("CORRUPT", `PRAGMA quick_check: ${String(result)}`);
  }
}

/** The table meta; text that is not valid UTF-8 means the file is not a container. */
function readMeta(c: Core): Map<string, string> {
  const out = new Map<string, string>();
  for (const r of c.db.all("SELECT CAST(key AS BLOB) AS key, CAST(value AS BLOB) AS value FROM meta")) {
    try {
      out.set(storedText(r.key ?? null), storedText(r.value ?? null));
    } catch (e) {
      if (e instanceof AmqhoraError) fail("NOT_A_CONTAINER", "meta has text that is not valid UTF-8");
      throw e;
    }
  }
  return out;
}

const versionPattern = /^[0-9]+(\.[0-9]+)*$/;
const decimalPattern = /^-?[0-9]+$/;
/** The largest time, in milliseconds, a container may record. */
const maxTime = 8_640_000_000_000_000n;

/** Checks and parses meta; anything missing or malformed means the file is not a container. */
function readInfo(meta: Map<string, string>): ContainerInfo {
  const broken = (key: string): never => fail("NOT_A_CONTAINER", `meta.${key} is missing or malformed`);
  if (meta.get("format") !== "amqhora") broken("format");
  const formatVersion = meta.get("format_version") ?? "";
  if (!versionPattern.test(formatVersion)) broken("format_version");
  const minReaderVersion = meta.get("min_reader_version") ?? formatVersion;
  if (!versionPattern.test(minReaderVersion)) broken("min_reader_version");
  let containerId: Id;
  try {
    containerId = Id.parse(meta.get("container_id") ?? "");
  } catch {
    return broken("container_id");
  }
  // plain decimal digits only, as in every implementation; the range is ±8.64e15 ms
  const created = meta.get("created_at") ?? "";
  if (!decimalPattern.test(created)) broken("created_at");
  const createdAt = BigInt(created);
  if (createdAt > maxTime || createdAt < -maxTime) broken("created_at");
  const chunk = meta.get("chunk_size") ?? "";
  if (!decimalPattern.test(chunk) || chunk.startsWith("-")) broken("chunk_size");
  const chunkSize = BigInt(chunk);
  if (chunkSize < 1n || chunkSize > BigInt(maxChunkSize)) broken("chunk_size");
  return {
    containerId,
    formatVersion,
    minReaderVersion,
    createdAt: Number(createdAt),
    createdBy: meta.get("created_by") ?? "",
    documentType: meta.get("document_type") ?? null,
    chunkSize: Number(chunkSize),
  };
}

/** Compares versions like "1.0" and "1.2"; numbers of any length compare correctly. */
export function compareVersions(a: string, b: string): number {
  const pa = a.split(".");
  const pb = b.split(".");
  for (let i = 0; i < pa.length || i < pb.length; i++) {
    const x = (pa[i] ?? "").replace(/^0+/, "");
    const y = (pb[i] ?? "").replace(/^0+/, "");
    if (x.length !== y.length) return x.length - y.length;
    if (x !== y) return x < y ? -1 : 1;
  }
  return 0;
}

/** Closes the connection; a file in WAL mode goes back to journal_mode DELETE if no other connection has it (R6). */
export function closeCore(c: Core): void {
  if (c.closed) return;
  c.closed = true;
  c.key?.wipe();
  c.key = null;
  c.searchIndex?.close();
  c.searchIndex = null;
  c.db.close();
  if (c.path !== null && !c.readOnly) switchFromWal(c.path);
}

/** Switches the file back from WAL to DELETE if no other connection has it open; never waits. */
function switchFromWal(path: string): void {
  let db: DatabaseSync | null = null;
  try {
    db = new DatabaseSync(path, { timeout: 0 });
    const mode = db.prepare("PRAGMA journal_mode").get() as { journal_mode?: string } | undefined;
    if (mode?.journal_mode?.toLowerCase() === "wal") db.exec("PRAGMA journal_mode = DELETE");
  } catch {
    // left as it is, for the last connection to close
  } finally {
    db?.close();
  }
}

/** A connection to a copy of c's file (a clean copy being made), with c's sources and info. */
export function connectCopy(c: Core, path: string): Core {
  const copy = connect(path, false, c.fullSync, {
    clock: c.clock,
    ids: c.ids,
    random: c.random,
    argon2MemoryKiB: c.argon2MemoryKiB,
    argon2Passes: c.argon2Passes,
  });
  copy.info = c.info;
  return copy;
}

/** How openAppConnection connects. */
export interface AppConnectionOptions {
  /**
   * Put the file in WAL mode, so that the app's reads do not wait for the
   * library's writes; the file goes back to journal mode DELETE when the
   * last connection closes (R6). Refused for a read-only container.
   */
  wal?: boolean;
}

/**
 * A new SQLite connection on c's file for the app's own tables (rule R12),
 * with what every connection needs: foreign keys on (R3), trusted_schema
 * off (R4) and a busy timeout of 5 s; read-only with query_only if the
 * container is. A container in memory has no file to connect to.
 */
export function openAppConnection(
  c: Pick<Core, "path" | "readOnly" | "fullSync">,
  o: AppConnectionOptions,
): DatabaseSync {
  if (c.path === null) invalidArgument("a container in memory has no file to connect to");
  if (c.readOnly && o.wal === true) invalidArgument("a read-only container cannot put its file in WAL mode");
  const db = new DatabaseSync(c.path, {
    readOnly: c.readOnly,
    enableForeignKeyConstraints: true,
    enableDoubleQuotedStringLiterals: true,
    timeout: 5000,
  });
  try {
    db.exec("PRAGMA foreign_keys = ON; PRAGMA trusted_schema = OFF; PRAGMA busy_timeout = 5000");
    if (c.readOnly) db.exec("PRAGMA query_only = ON");
    if (c.fullSync) db.exec("PRAGMA fullfsync = ON; PRAGMA checkpoint_fullfsync = ON");
    if (o.wal === true) {
      // the switch, then a read: only a read opens the WAL and takes the lock that tells a closing connection
      // this one is here
      const row = db.prepare("PRAGMA journal_mode = WAL").get() as { journal_mode?: string } | undefined;
      const mode = String(row?.journal_mode ?? "");
      if (mode.toLowerCase() !== "wal") throw new Error(`the file stays in journal mode ${mode}`);
      db.prepare("SELECT count(*) FROM meta").get();
    }
  } catch (e) {
    db.close();
    throw e;
  }
  return db;
}
