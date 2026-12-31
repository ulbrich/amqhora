// Sealed values in the app's own tables (SPECIFICATION 2.11, "Values in
// extension tables"): the app stores what sealValue returns, and a rekey
// finds it there and seals it again.

import type { Core } from "./core.ts";
import { be64, type DataKey, keyIdSize, openWith, sealContext, sealedOverhead, sealedVersion } from "./crypto.ts";
import type { Row, SqlValue } from "./db.ts";
import { ensure, fail, invalidArgument } from "./errors.ts";
import { isValidExtensionName } from "./metadata.ts";
import { utf8 } from "./validation.ts";

/**
 * One column of the primary key of a row in the app's own table: an integer
 * (a safe integer, or a bigint of 64 bits), text or a BLOB.
 */
export type KeyPart = number | bigint | string | Uint8Array;

/** SQLite's codes of the types, in the row bytes of a sealed value's context. */
const integer = 1;
const text = 3;
const blob = 4;
const kinds = new Map([
  ["INTEGER", integer],
  ["INT", integer],
  ["TEXT", text],
  ["BLOB", blob],
]);

/** A part of a key checked: its type's code and its value, text as its UTF-8 bytes. */
interface Part {
  kind: number;
  value: bigint | Uint8Array;
}

/** A table of an app that can hold sealed values: STRICT, with a primary key of integers, text and BLOBs. */
interface ValueTable {
  name: string;
  /** The primary key, in its order. */
  key: { name: string; kind: number }[];
  /** The columns that can hold a sealed value, in the table's order. */
  columns: string[];
}

/** Where a rekey found a sealed value that opens; not what it holds, since an app's table can be large. */
export interface StoredValue {
  table: ValueTable;
  column: string;
  row: Part[];
}

export function sealValue(
  c: Core,
  table: string,
  column: string,
  row: readonly KeyPart[],
  plain: Uint8Array,
): Uint8Array {
  c.enter();
  checkTableName(table);
  return c.view(() => {
    c.requireKey();
    const key = keyParts(row);
    checkPlace(c, table, column, key);
    if (!(plain instanceof Uint8Array)) invalidArgument("what is sealed must be a Uint8Array");
    return c.seal(valueContext(table, column, key), plain);
  });
}

export function openValue(
  c: Core,
  table: string,
  column: string,
  row: readonly KeyPart[],
  sealed: Uint8Array,
): Uint8Array {
  c.enter();
  checkTableName(table);
  return c.view(() => {
    c.requireKey();
    const key = keyParts(row);
    if (!(sealed instanceof Uint8Array)) invalidArgument("a sealed value is a Uint8Array");
    return c.open(valueContext(table, column, key), sealed);
  });
}

function checkTableName(table: string): void {
  ensure(
    isValidExtensionName(table),
    "INVALID_TABLE",
    `${JSON.stringify(table)} is not x_… or cache_… with a-z, 0-9 and _`,
  );
}

/** Checks the row of an app's call. */
function keyParts(row: readonly KeyPart[]): Part[] {
  if (!Array.isArray(row)) invalidArgument("a row's key is an array");
  return row.map((value: KeyPart) => {
    if (typeof value === "bigint" && BigInt.asIntN(64, value) === value) return { kind: integer, value };
    if (Number.isSafeInteger(value)) return { kind: integer, value: BigInt(value as number) };
    if (typeof value === "string" && value.isWellFormed()) return { kind: text, value: utf8(value) };
    if (value instanceof Uint8Array) return { kind: blob, value };
    return invalidArgument("a row's key is made of integers, well-formed strings and Uint8Arrays");
  });
}

/**
 * Binds a sealed value to its table, column and row. Each part of the key
 * comes with its type and length, so that no two keys look the same.
 */
export function valueContext(table: string, column: string, row: readonly Part[]): Uint8Array {
  const parts = row.flatMap(({ kind, value }) => {
    const bytes = typeof value === "bigint" ? be64(value) : value;
    return [Uint8Array.of(kind), be64(bytes.length), bytes];
  });
  return sealContext(`${table}.${column}`, ...parts);
}

/** A name as an identifier in SQL. */
const quoted = (name: string): string => `"${name.replaceAll('"', '""')}"`;

/**
 * The keys of the rows whose column holds a value sealed under the header ?,
 * in the key's order, as k0, k1, …; text as its bytes.
 */
function findSql(t: ValueTable, column: string): string {
  const c = quoted(column);
  const keys = t.key.map((k, i) => `${k.kind === text ? `CAST(${quoted(k.name)} AS BLOB)` : quoted(k.name)} AS k${i}`);
  return (
    `SELECT ${keys.join(", ")} FROM ${quoted(t.name)} WHERE typeof(${c}) = 'blob' ` +
    `AND length(${c}) >= ${sealedOverhead} AND substr(${c}, 1, ${1 + keyIdSize}) = ? ` +
    `ORDER BY ${t.key.map((k) => `${quoted(t.name)}.${quoted(k.name)} COLLATE BINARY`).join(", ")}`
  );
}

const rowSql = (t: ValueTable): string =>
  t.key.map((k) => `${quoted(k.name)} = ${k.kind === text ? "CAST(? AS TEXT)" : "?"} COLLATE BINARY`).join(" AND ");

const updateSql = (t: ValueTable, column: string): string =>
  `UPDATE ${quoted(t.name)} SET ${quoted(column)} = ? WHERE ${rowSql(t)}`;

/** Whether a rekey would find a value sealed for this place: else an InvalidArgumentError. */
function checkPlace(c: Core, table: string, column: string, row: readonly Part[]): void {
  const t = valueTable(c, table);
  if (t === null) invalidArgument(`${table} is not a STRICT table with a primary key of INTEGER, TEXT or BLOB`);
  if (!t.columns.includes(column)) {
    invalidArgument(`${table} has no column ${JSON.stringify(column)} of type BLOB or ANY outside its key`);
  }
  if (t.key.length !== row.length || t.key.some((k, i) => k.kind !== row[i]!.kind)) {
    invalidArgument(`the row does not match the primary key of ${table}`);
  }
  // a collation or function only the app's connection has would make the
  // rekey fail: better now
  c.db.raw.prepare(findSql(t, column));
  c.db.raw.prepare(updateSql(t, column));
}

/** The table if it can hold sealed values, else null. */
function valueTable(c: Core, name: string): ValueTable | null {
  const strict =
    "SELECT EXISTS (SELECT 1 FROM pragma_table_list(?) WHERE schema = 'main' AND type = 'table' AND strict)";
  if (!c.db.flag(strict, name)) return null;
  const key: { position: number; name: string; kind: number }[] = [];
  const columns: string[] = [];
  for (const r of c.db.all(
    "SELECT name, upper(type) AS type, pk, hidden FROM pragma_table_xinfo(?) ORDER BY cid",
    name,
  )) {
    const column = r.name as string;
    const declared = r.type as string;
    if (r.pk !== 0) {
      const kind = kinds.get(declared);
      if (kind === undefined) return null;
      key.push({ position: r.pk as number, name: column, kind });
    } else if (r.hidden === 0 && (declared === "BLOB" || declared === "ANY")) {
      columns.push(column);
    }
  }
  if (key.length === 0) return null;
  key.sort((a, b) => a.position - b.position);
  return { name, key: key.map(({ name, kind }) => ({ name, kind })), columns };
}

/**
 * Every value sealed with the key in the apps' tables: by table name, then
 * the column's place, then the key. One that does not open is CORRUPT.
 */
export function checkValues(c: Core, from: DataKey): StoredValue[] {
  const header = Uint8Array.of(sealedVersion, ...from.id);
  // a virtual table has no root page
  const names = c.db.all(
    "SELECT name FROM sqlite_schema WHERE type = 'table' AND rootpage > 0 " +
      "AND (substr(name, 1, 2) = 'x_' OR substr(name, 1, 6) = 'cache_') ORDER BY name",
  );
  const found: StoredValue[] = [];
  for (const { name } of names) {
    const table = isValidExtensionName(name as string) ? valueTable(c, name as string) : null;
    if (table === null) continue;
    for (const column of table.columns) {
      for (const r of c.db.allBig(findSql(table, column), header)) {
        const v = { table, column, row: table.key.map((k, i) => ({ kind: k.kind, value: keyValue(r, i) })) };
        openStored(c, v, from);
        found.push(v);
      }
    }
  }
  return found;
}

function keyValue(r: Row, i: number): bigint | Uint8Array {
  const value: SqlValue | undefined = r[`k${i}`];
  if (typeof value === "bigint" || value instanceof Uint8Array) return value;
  return fail("CORRUPT", "a row with a sealed value has a damaged key");
}

function openStored(c: Core, v: StoredValue, from: DataKey): Uint8Array {
  const { table, column, row } = v;
  const sealed = c.db.value(
    `SELECT ${quoted(column)} FROM ${quoted(table.name)} WHERE ${rowSql(table)}`,
    ...row.map((p) => p.value),
  );
  const plain = openWith(from.seal, from.id, valueContext(table.name, column, row), sealed as Uint8Array);
  if (plain === null) {
    fail(
      "CORRUPT",
      `a sealed value in ${table.name}.${column} does not open: it is damaged, or its row or name changed`,
    );
  }
  return plain;
}

/** Seals with the current key what checkValues found, sealed with from now, in that order. */
export function resealValues(c: Core, values: readonly StoredValue[], from: DataKey): void {
  for (const v of values) {
    const sealed = c.seal(valueContext(v.table.name, v.column, v.row), openStored(c, v, from));
    c.db.run(updateSql(v.table, v.column), sealed, ...v.row.map((p) => p.value));
  }
}
