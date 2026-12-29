// The callback of a write (the `transaction` option of write and
// createFile): SQL on the app's tables in the transaction that makes the
// version, held to the line every library draws (SPECIFICATION 5, "Rows that
// belong to a new version"). SQLite's authorizer enforces most of it while a
// statement of the callback is compiled; the rest is checked here before
// anything is compiled.

import { constants, type DatabaseSync, type SQLInputValue } from "node:sqlite";
import type { Core } from "./core.ts";
import { InvalidArgumentError, invalidArgument } from "./errors.ts";
import type { Id } from "./id.ts";
import { checkKeepCopies, keepCopiesIn } from "./trash.ts";

/** A value a statement of the callback takes: NULL, an integer, a real, text or a BLOB. */
export type AppValue = null | number | bigint | string | Uint8Array;

/** What the guard of a connection knows while a statement of a callback is compiled and runs. */
export interface GuardState {
  on: boolean;
  /** The ordinary tables of main: not virtual. */
  tables: Set<string>;
  /** The views of main, which a callback may not read. */
  views: Set<string>;
  /** Whether the statement writes a table. */
  writes: boolean;
}

/** Whether a table belongs to the search index, which a callback may neither read nor write. */
function searchTable(table: string): boolean {
  return table === "cache_search" || table.startsWith("cache_search_");
}

function readable(g: GuardState, db: string | null, table: string): boolean {
  return (
    (db === null || db === "main") &&
    !searchTable(table) &&
    (g.tables.has(table) || table === "sqlite_master" || table === "sqlite_schema")
  );
}

function writable(g: GuardState, db: string | null, table: string): boolean {
  return readable(g, db, table) && g.tables.has(table) && (table.startsWith("x_") || table.startsWith("cache_"));
}

/**
 * Installs SQLite's authorizer on the library's connection: while the guard
 * is on, a statement may read the ordinary tables other than the search
 * index and the schema, and write only the app's (`x_…`, `cache_…`); no
 * virtual table, not even an eponymous one such as `pragma_table_info`, no
 * recursive query, no PRAGMA, ATTACH, transaction, savepoint or change to
 * the schema. SQLite asks it when it compiles a statement, so it costs
 * nothing per call; off, it allows everything.
 */
export function installGuard(raw: DatabaseSync, g: GuardState): void {
  raw.setAuthorizer((action, arg1, _arg2, db, inner) => {
    if (!g.on) return constants.SQLITE_OK;
    let allowed: boolean;
    switch (action) {
      case constants.SQLITE_SELECT:
      case constants.SQLITE_FUNCTION:
        allowed = true;
        break;
      case constants.SQLITE_READ:
        // inner names the inner-most trigger or view the read comes from: a statement that reads a view but none
        // of its columns, as SELECT count(*) FROM v, shows SQLite's authorizer only the tables below the view
        allowed = readable(g, db, arg1 ?? "") && !(inner !== null && g.views.has(inner));
        break;
      case constants.SQLITE_INSERT:
      case constants.SQLITE_UPDATE:
      case constants.SQLITE_DELETE:
        allowed = writable(g, db, arg1 ?? "");
        if (allowed) g.writes = true;
        break;
      default:
        allowed = false;
    }
    return allowed ? constants.SQLITE_OK : constants.SQLITE_DENY;
  });
}

// ---------------------------------------------------------------------------
// One statement, read as SQLite's tokenizer reads it

/** White space between SQLite's tokens: space, tab, line feed, form feed and carriage return; not a vertical tab. */
function isSpace(c: number | undefined): boolean {
  return c === 0x20 || c === 0x09 || c === 0x0a || c === 0x0c || c === 0x0d;
}

/** Whether c may be part of an identifier or keyword: an ASCII letter or digit, _, $ or a byte beyond ASCII. */
function isIdChar(c: number | undefined): boolean {
  if (c === undefined) return false;
  return (
    (c >= 0x30 && c <= 0x39) ||
    (c >= 0x41 && c <= 0x5a) ||
    (c >= 0x61 && c <= 0x7a) ||
    c === 0x5f ||
    c === 0x24 ||
    c >= 0x80
  );
}

/** The position after the white space and comments from `at` on; a block comment without its end runs to the end. */
function skipGaps(sql: Uint8Array, at: number): number {
  for (;;) {
    const c = sql[at];
    if (isSpace(c)) {
      at++;
    } else if (c === 0x2d && sql[at + 1] === 0x2d) {
      const nl = sql.indexOf(0x0a, at + 2);
      at = nl < 0 ? sql.length : nl + 1;
    } else if (c === 0x2f && sql[at + 1] === 0x2a) {
      let end = -1;
      for (let i = at + 2; i + 1 < sql.length; i++) {
        if (sql[i] === 0x2a && sql[i + 1] === 0x2f) {
          end = i + 2;
          break;
        }
      }
      at = end < 0 ? sql.length : end;
    } else {
      return at;
    }
  }
}

/**
 * The position after the white space and comments the text starts with: a
 * run of white space starts with a character of isSpace and may go on with
 * a vertical tab too.
 */
function skipLeadingGaps(sql: Uint8Array): number {
  let at = 0;
  for (;;) {
    at = skipGaps(sql, at);
    if (at === 0 || !isSpace(sql[at - 1]) || sql[at] !== 0x0b) return at;
    while (at < sql.length && (isSpace(sql[at]) || sql[at] === 0x0b)) at++;
  }
}

/**
 * The length of the variable at `at` ($, @, : or # and a name), as SQLite's
 * tokenizer reads it: the name may hold `::`, and end in a part in
 * parentheses that runs to the next `)` or white space.
 */
function variableLength(sql: Uint8Array, at: number): number {
  let i = at + 1;
  let name = 0;
  while (i < sql.length) {
    const c = sql[i]!;
    if (isIdChar(c)) {
      name++;
    } else if (c === 0x28 && name > 0) {
      i++;
      while (i < sql.length && !isSpace(sql[i]) && sql[i] !== 0x0b && sql[i] !== 0x29) i++;
      return (i < sql.length && sql[i] === 0x29 ? i + 1 : i) - at;
    } else if (c === 0x3a && sql[i + 1] === 0x3a) {
      i++;
    } else {
      break;
    }
    i++;
  }
  return i - at;
}

/** What the first statement of a callback's text holds: where it ends, its parameters. */
interface Scan {
  /** Just after the `;` that ends it, or the end of the text. */
  end: number;
  /** The first named variable, if any. */
  named: string | null;
  /** The number of parameters SQLite gives the statement: the largest index of `?` and `?NNN`. */
  count: number;
}

/**
 * Reads the statement that starts at `at` token by token where a `;` or a
 * variable may hide: strings, quoted names, comments and variables. A `;`
 * inside a CREATE TRIGGER ends the statement here, which only refuses what
 * the authorizer refuses anyway.
 */
function scanStatement(sql: Uint8Array, at: number): Scan {
  let named: string | null = null;
  let count = 0;
  while (at < sql.length) {
    const c = sql[at]!;
    if (c === 0x3b) return { end: at + 1, named, count };
    if ((c === 0x2d && sql[at + 1] === 0x2d) || (c === 0x2f && sql[at + 1] === 0x2a)) {
      at = skipGaps(sql, at);
    } else if (c === 0x27 || c === 0x22 || c === 0x60 || c === 0x5b) {
      // a doubled quote inside reads as two quoted parts in a row; an open quote runs to the end
      const close = c === 0x5b ? 0x5d : c;
      const n = sql.indexOf(close, at + 1);
      at = n < 0 ? sql.length : n + 1;
    } else if (c === 0x24 || c === 0x40 || c === 0x3a || c === 0x23) {
      const n = variableLength(sql, at);
      named ??= Buffer.from(sql.subarray(at, at + n)).toString("utf8");
      at += n;
    } else if (c === 0x3f) {
      let i = at + 1;
      while (i < sql.length && sql[i]! >= 0x30 && sql[i]! <= 0x39) i++;
      // "?" takes the next index; "?NNN" its own, which SQLite checks when it compiles
      count = i === at + 1 ? count + 1 : Math.max(count, Number(Buffer.from(sql.subarray(at + 1, i)).toString()));
      at = i;
    } else if (isIdChar(c)) {
      while (at < sql.length && isIdChar(sql[at])) at++;
    } else {
      at++;
    }
  }
  return { end: sql.length, named, count };
}

/** The first word of a statement, lower case. */
function firstWord(sql: Uint8Array, at: number): string {
  let end = at;
  while (end < sql.length && isIdChar(sql[end])) end++;
  return Buffer.from(sql.subarray(at, end)).toString("latin1").toLowerCase();
}

/** A value SQLite can bind, or a reason it cannot. */
function unbindable(v: unknown): string | null {
  if (v === null || typeof v === "number" || v instanceof Uint8Array) return null;
  if (typeof v === "string") return v.isWellFormed() ? null : "text that is not valid Unicode";
  if (typeof v === "bigint")
    return v >= -0x8000000000000000n && v <= 0x7fffffffffffffffn ? null : "an integer beyond 64 bits";
  return `a ${typeof v}, not a value SQLite can bind`;
}

// ---------------------------------------------------------------------------
// The transaction of a new version

/**
 * The transaction of a new version, which the `transaction` callback of
 * write and createFile gets: what it writes commits with the version, or
 * nothing does. The first call that fails, refused or failed in SQLite,
 * fails the whole write, even if the callback catches its error: every
 * later call is refused, and the write fails with that first error. The
 * callback must not call its container (an InvalidArgumentError, which fails
 * the write) and must not be asynchronous.
 */
export class WriteTransaction {
  readonly #c: Core;
  readonly #now: number;
  /** The file the version belongs to; for createFile, the new file. */
  readonly file: Id;
  /** The new version, made in this transaction. */
  readonly version: Id;
  #tables: Set<string> | null = null;
  #views: Set<string> | null = null;
  /** The error of the first call that failed, refused or failed in SQLite, with which the write fails. */
  failed: unknown = null;
  open = true;

  /** @internal */
  constructor(c: Core, now: number, file: Id, version: Id) {
    this.#c = c;
    this.#now = now;
    this.file = file;
    this.version = version;
  }

  #fail(e: unknown): never {
    this.failed ??= e;
    throw e;
  }

  #refuse(why: string): never {
    this.#fail(new InvalidArgumentError(why));
  }

  #checkOpen(what: string): void {
    if (!this.open) invalidArgument("the transaction of the write is over");
    if (this.failed !== null) this.#refuse(`${what}: an earlier call of the callback failed, so the write fails`);
    if (!this.#c.db.inTransaction) this.#refuse(`${what}: SQLite rolled back the transaction of the write`);
  }

  /**
   * Runs one SQL statement in the transaction and returns the number of rows
   * it changed (0 for a query). It may read any ordinary table of the main
   * database except the search index (`cache_search` and its tables
   * `cache_search_…`), and write only the app's own tables, `x_…` and
   * `cache_…` other than those (rule R12). It must not read a view or a
   * table of temp, use a virtual table (an FTS5 table, a table-valued
   * function such as `pragma_table_info`), a recursive common table
   * expression, PRAGMA, ATTACH, DETACH, EXPLAIN, VACUUM, a change of the
   * schema, a transaction or savepoint statement, and must be exactly one
   * statement: no NUL character, no empty statement before it, only white
   * space and comments after it; positional parameters only (`?`, `?NNN`),
   * and exactly as many values as it takes, each one SQLite can bind.
   * Anything else is an InvalidArgumentError before any of it runs. An
   * error of SQLite (a broken constraint, RAISE(ABORT) in a trigger) comes
   * through as it is. Either way the whole write fails with it, even if the
   * callback catches it, and every later call is refused. A statement whose
   * failure the app expects is written so that it does not fail: `INSERT …
   * ON CONFLICT DO NOTHING`.
   */
  execute(sql: string, values: readonly AppValue[] = []): number {
    const c = this.#c;
    this.#checkOpen("execute");
    if (typeof sql !== "string" || !sql.isWellFormed()) this.#refuse("the statement is not valid Unicode text");
    const text = new Uint8Array(Buffer.from(sql, "utf8"));
    // SQLite would end the text at a NUL and run what comes before it
    if (text.includes(0)) this.#refuse(`${JSON.stringify(sql)}: a NUL character`);
    // SQLite would skip an empty statement and run the next one
    const start = skipLeadingGaps(text);
    if (text[start] === 0x3b) this.#refuse(`${sql}: an empty statement first`);
    if (start === text.length) this.#refuse(`${JSON.stringify(sql)}: no statement`);
    // found by SQLite's rules for tokens, so that the rest is never compiled
    const scan = scanStatement(text, start);
    if (skipGaps(text, scan.end) !== text.length) this.#refuse(`${sql}: more than one statement`);
    // EXPLAIN lists a program instead of running it, and VACUUM, which the authorizer is not asked about,
    // cannot run in a transaction
    const word = firstWord(text, start);
    if (word === "explain" || word === "vacuum") this.#refuse(`${sql}: EXPLAIN and VACUUM are not allowed`);
    if (scan.named !== null) this.#refuse(`${sql}: the named parameter ${scan.named}; only ? and ?NNN are allowed`);
    if (!Array.isArray(values)) this.#refuse(`${sql}: values by name; give them in order`);
    if (values.length !== scan.count) this.#refuse(`${sql}: ${values.length} values for ${scan.count} parameters`);
    values.forEach((v, k) => {
      const why = unbindable(v);
      if (why !== null) this.#refuse(`${sql}: value ${k + 1} is ${why}`);
    });
    if (this.#tables === null || this.#views === null) {
      const rows = c.db.all(
        "SELECT name, type FROM main.sqlite_schema WHERE type = 'view' " +
          "OR (type = 'table' AND sql NOT LIKE 'CREATE VIRTUAL TABLE%')",
      );
      this.#tables = new Set(rows.filter((r) => r.type === "table").map((r) => String(r.name)));
      this.#views = new Set(rows.filter((r) => r.type === "view").map((r) => String(r.name)));
    }
    const g = c.guard;
    g.tables = this.#tables;
    g.views = this.#views;
    g.writes = false;
    // checked when it is compiled, so not a cached statement; the guard stays on while it runs, in case SQLite
    // compiles it again
    g.on = true;
    try {
      let stmt;
      try {
        stmt = c.db.raw.prepare(Buffer.from(text.subarray(0, scan.end)).toString("utf8"));
      } catch (e) {
        this.#refuse(`${sql}: ${(e as Error).message}`);
      }
      // an integer binds as an INTEGER, as in the other libraries; node:sqlite binds every number as a REAL
      const bound = values.map((v) => (typeof v === "number" && Number.isSafeInteger(v) ? BigInt(v) : v));
      try {
        if (g.writes) return Number(stmt.run(...(bound as SQLInputValue[])).changes);
        stmt.all(...(bound as SQLInputValue[]));
        return 0;
      } catch (e) {
        this.#fail(e);
      }
    } finally {
      g.on = false;
    }
  }

  /**
   * set_keep_copies with its checks, in this transaction and at the
   * version's time. Like a statement of execute, it is refused after a call
   * that failed, and its own error fails the whole write.
   */
  setKeepCopies(file: Id, copies: number | bigint | null): void {
    this.#checkOpen("setKeepCopies");
    try {
      checkKeepCopies(copies);
      keepCopiesIn(this.#c, file, copies, this.#now);
    } catch (e) {
      this.#fail(e);
    }
  }
}

/** The callback of a write. */
export type WriteCallback = (tx: WriteTransaction) => void;

/**
 * Runs a write's callback in its transaction, after the version is made. A
 * call of the transaction that failed fails the write with the first such
 * error, whatever the callback returned or threw; a call of the container
 * from the callback fails it too, even if the callback returns normally.
 */
export function runThen(c: Core, now: number, file: Id, version: Id, callback: WriteCallback): void {
  const tx = new WriteTransaction(c, now, file, version);
  c.inCallback = true;
  c.calledFromCallback = false;
  try {
    let result: unknown;
    try {
      result = callback(tx);
    } catch (e) {
      throw tx.failed ?? e;
    }
    if (result instanceof Promise) result.catch(() => {});
    if (tx.failed !== null) throw tx.failed;
    if (result instanceof Promise) {
      invalidArgument("the callback of a write must not be asynchronous: it runs inside the transaction");
    }
    if (c.calledFromCallback) invalidArgument("the callback of a write called its container");
  } finally {
    c.inCallback = false;
    c.calledFromCallback = false;
    c.guard.on = false;
    tx.open = false;
  }
}
