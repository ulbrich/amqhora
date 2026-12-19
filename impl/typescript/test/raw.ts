// SQL on a container's file as another program would run it, for the tests
// of damaged files and of failed operations that must change nothing.

import { DatabaseSync } from "node:sqlite";

/** Runs SQL on the file through a connection of its own, without the format's guards. */
export function rawSql(path: string, sql: string): void {
  const db = new DatabaseSync(path, { enableForeignKeyConstraints: false, defensive: false });
  try {
    db.exec(sql);
  } finally {
    db.close();
  }
}

/** Runs SQL with the trigger dropped, then creates the trigger again as it was. */
export function withoutTrigger(path: string, trigger: string, sql: string): void {
  const db = new DatabaseSync(path, { enableForeignKeyConstraints: false, defensive: false });
  try {
    const row = db.prepare("SELECT sql FROM sqlite_schema WHERE name = ?").get(trigger);
    if (row === undefined) throw new Error(`no trigger ${trigger}`);
    db.exec(`DROP TRIGGER ${trigger}`);
    db.exec(sql);
    db.exec(String(row.sql));
  } finally {
    db.close();
  }
}

/** Every row of every ordinary table of the file, sorted: to see that a failed operation changed nothing. */
export function dbSnapshot(path: string): string {
  const db = new DatabaseSync(path, { readOnly: true });
  try {
    const tables = db
      .prepare("SELECT name FROM sqlite_schema WHERE type = 'table' AND sql NOT LIKE 'CREATE VIRTUAL%' ORDER BY name")
      .all()
      .map((r) => String(r.name));
    let out = "";
    for (const table of tables) {
      const lines = db
        .prepare(`SELECT * FROM "${table}"`)
        .all()
        .map((r) =>
          JSON.stringify(Object.values(r), (_, v: unknown) =>
            v instanceof Uint8Array ? `x'${Buffer.from(v).toString("hex")}'` : typeof v === "bigint" ? String(v) : v,
          ),
        )
        .sort();
      out += `${table}\n${lines.join("\n")}\n`;
    }
    return out;
  } finally {
    db.close();
  }
}

/** The SQL of every object of the file's schema, by name. */
export function schemaSql(path: string): Map<string, string> {
  const db = new DatabaseSync(path, { readOnly: true });
  try {
    return new Map(
      db
        .prepare("SELECT name, coalesce(sql, '') AS sql FROM sqlite_schema")
        .all()
        .map((r) => [String(r.name), String(r.sql)]),
    );
  } finally {
    db.close();
  }
}
