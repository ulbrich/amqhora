import { DatabaseSync, type SQLInputValue, type StatementSync } from "node:sqlite";

/** A value SQLite stores: NULL, an integer, a real, text or a BLOB. */
export type SqlValue = null | number | bigint | string | Uint8Array;

/** A parameter of a statement; booleans bind as 1 and 0. */
export type SqlParam = SqlValue | boolean;

export type Row = Record<string, SqlValue>;

/** Rule R10: the longest string or BLOB (above every value the format stores) and the longest statement. */
export const maxValueBytes = 256 << 20;
export const maxSqlBytes = 1 << 20;

/**
 * Testing only: asked before each statement of a container's connection
 * runs; when it returns true, the statement fails as SQLite would. The fault
 * tests use it to make every statement of an operation fail in turn.
 */
let statementFault: ((sql: string) => boolean) | null = null;

/** Sets or clears the statement fault of the tests. */
export function setStatementFault(fault: ((sql: string) => boolean) | null): void {
  statementFault = fault;
}

function checkFault(sql: string): void {
  if (statementFault !== null && statementFault(sql)) {
    throw Object.assign(new Error(`injected fault: ${sql}`), {
      code: "ERR_SQLITE_ERROR",
      errcode: 10,
      errstr: "disk I/O error",
    });
  }
}

/** node:sqlite's error for an integer beyond 2^53 read as a number. */
function outOfRange(e: unknown): boolean {
  return e instanceof Error && (e as { code?: unknown }).code === "ERR_OUT_OF_RANGE";
}

/** A row read with bigints, with every integer as the nearest number. */
function numbers(r: Row): Row {
  for (const k in r) if (typeof r[k] === "bigint") r[k] = Number(r[k]);
  return r;
}

function bindable(params: readonly SqlParam[]): SQLInputValue[] {
  return params.map((p) => (typeof p === "boolean" ? (p ? 1 : 0) : p));
}

/**
 * The one connection of a container, with its prepared statements cached by
 * their SQL. Integers read as numbers, or as bigints through the `…Big`
 * methods. An integer beyond 2^53, which only a damaged or hand-edited file
 * holds where a number is read, reads as the nearest number rather than
 * failing: the reads are SELECTs, so the statement runs again with bigints. Text that must be valid UTF-8 is read as a BLOB and decoded by the
 * caller, since node:sqlite would replace bad bytes silently.
 */
export class Db {
  readonly raw: DatabaseSync;
  readonly #statements = new Map<string, StatementSync>();
  readonly #bigStatements = new Map<string, StatementSync>();
  /** Statements an iterate is reading: the same SQL meanwhile runs on a statement of its own. */
  readonly #iterating = new Set<StatementSync>();

  constructor(raw: DatabaseSync) {
    this.raw = raw;
  }

  #prepare(sql: string, big: boolean): StatementSync {
    const cache = big ? this.#bigStatements : this.#statements;
    let st = cache.get(sql);
    if (st === undefined) {
      st = this.raw.prepare(sql);
      if (big) st.setReadBigInts(true);
      cache.set(sql, st);
    }
    if (this.#iterating.has(st)) {
      // running the cached statement would end the iteration that reads it
      st = this.raw.prepare(sql);
      if (big) st.setReadBigInts(true);
    }
    return st;
  }

  get(sql: string, ...params: SqlParam[]): Row | undefined {
    checkFault(sql);
    try {
      return this.#prepare(sql, false).get(...bindable(params)) as Row | undefined;
    } catch (e) {
      if (!outOfRange(e)) throw e;
      const row = this.#prepare(sql, true).get(...bindable(params)) as Row | undefined;
      return row === undefined ? undefined : numbers(row);
    }
  }

  all(sql: string, ...params: SqlParam[]): Row[] {
    checkFault(sql);
    try {
      return this.#prepare(sql, false).all(...bindable(params)) as Row[];
    } catch (e) {
      if (!outOfRange(e)) throw e;
      return (this.#prepare(sql, true).all(...bindable(params)) as Row[]).map(numbers);
    }
  }

  getBig(sql: string, ...params: SqlParam[]): Row | undefined {
    checkFault(sql);
    return this.#prepare(sql, true).get(...bindable(params)) as Row | undefined;
  }

  allBig(sql: string, ...params: SqlParam[]): Row[] {
    checkFault(sql);
    return this.#prepare(sql, true).all(...bindable(params)) as Row[];
  }

  /** Reads with bigints, made numbers row by row: a statement cannot run again halfway through. */
  *iterate(sql: string, ...params: SqlParam[]): Generator<Row> {
    checkFault(sql);
    const st = this.#prepare(sql, true);
    this.#iterating.add(st);
    try {
      for (const row of st.iterate(...bindable(params)) as Iterable<Row>) yield numbers(row);
    } finally {
      this.#iterating.delete(st);
    }
  }

  run(sql: string, ...params: SqlParam[]): void {
    checkFault(sql);
    this.#prepare(sql, false).run(...bindable(params));
  }

  /** The first column of the first row, or undefined without a row. */
  value(sql: string, ...params: SqlParam[]): SqlValue | undefined {
    const row = this.get(sql, ...params);
    if (row === undefined) return undefined;
    for (const k in row) return row[k];
    return undefined;
  }

  /** Whether the first column of the first row is true (non-zero). */
  flag(sql: string, ...params: SqlParam[]): boolean {
    const v = this.value(sql, ...params);
    return v !== undefined && v !== null && v !== 0 && v !== 0n;
  }

  /** Runs statements without parameters, as SQLite's exec does. */
  exec(sql: string): void {
    checkFault(sql);
    this.raw.exec(sql);
  }

  get inTransaction(): boolean {
    return this.raw.isTransaction;
  }

  close(): void {
    this.#statements.clear();
    this.#bigStatements.clear();
    this.raw.close();
  }
}

/** The code of an SQLite error (`errcode`), or undefined for another error. */
export function sqliteCode(e: unknown): number | undefined {
  if (e instanceof Error && typeof (e as { errcode?: unknown }).errcode === "number") {
    return (e as unknown as { errcode: number }).errcode;
  }
  return undefined;
}

export const SQLITE_CORRUPT = 11;
export const SQLITE_NOTADB = 26;

const strict = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
const lossy = new TextDecoder("utf-8", { fatal: false, ignoreBOM: true });

/** Decodes UTF-8 strictly; undefined if the bytes are not valid UTF-8. A leading U+FEFF is kept. */
export function decodeUtf8(bytes: Uint8Array): string | undefined {
  try {
    return strict.decode(bytes);
  } catch {
    return undefined;
  }
}

/**
 * Decodes UTF-8 for people (R10): each maximal subpart of an invalid sequence
 * becomes one U+FFFD (WHATWG), as in the other libraries.
 */
export function decodeUtf8Lossy(bytes: Uint8Array): string {
  return lossy.decode(bytes);
}
