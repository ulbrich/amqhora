// The callback of a write and the app's own connection: the line every
// library draws around the statements of the callback (the same cases as
// Rust's tests/streaming.rs), and openAppConnection.

import assert from "node:assert/strict";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, it } from "node:test";
import {
  type AppValue,
  ClosedError,
  Container,
  Id,
  InvalidArgumentError,
  memory,
  type WriteTransaction,
} from "../src/index.ts";
import { dumpForTesting } from "../src/testing.ts";
import { bytes, tempDir, text } from "./helpers.ts";

const dir = tempDir();
let n = 0;

function withFile(setup: string, f: (c: Container, app: DatabaseSync, file: Id) => void): void {
  const c = Container.create(join(dir, `${++n}.amqhora`));
  const app = c.openAppConnection();
  try {
    app.exec(setup);
    const file = c.createFile(Id.root, "a");
    f(c, app, file);
  } finally {
    app.close();
    c.close();
  }
}

function one(app: DatabaseSync, sql: string): unknown {
  return Object.values(app.prepare(sql).get() ?? {})[0];
}

/** Runs call in the callback of a streamed write; returns the write's error (or null) and the call's. */
function run(
  c: Container,
  file: Id,
  call: (tx: WriteTransaction) => unknown,
  ignore: boolean,
): { error: unknown; failed: unknown } {
  let failed: unknown = null;
  let error: unknown = null;
  try {
    c.write(file, [bytes("x")], {
      mediaType: "text/plain",
      transaction: (tx) => {
        try {
          call(tx);
        } catch (e) {
          failed = e;
          if (!ignore) throw e;
        }
      },
    });
  } catch (e) {
    error = e;
  }
  return { error, failed };
}

describe("the callback of a write", () => {
  it("guards the statements of the callback", () =>
    withFile(
      "CREATE TABLE x_t (k INTEGER PRIMARY KEY, v TEXT UNIQUE); CREATE VIRTUAL TABLE x_f USING fts5(a);",
      (c, app, f) => {
        c.setKeepCopies(f, 0);
        c.search.query("a", 10);
        const state = (): string =>
          `${String(one(app, "SELECT count(*) FROM x_t"))} rows ${String(one(app, "SELECT group_concat(v, ',') FROM (SELECT v FROM x_t ORDER BY k)") ?? "")}, ` +
          `${String(one(app, "SELECT count(*) FROM versions"))} versions, ${String(one(app, "SELECT count(*) FROM nodes"))} nodes`;
        const accepted: [string, AppValue[]][] = [
          ["INSERT INTO x_t(v) VALUES (?)", ["p"]],
          ["UPDATE x_t SET v=? WHERE v=?", ["q", "p"]],
          ["DELETE FROM x_t WHERE v=?", ["q"]],
          ["INSERT INTO x_t(v) SELECT name FROM nodes WHERE name IS NOT NULL LIMIT 1", []],
          ["SELECT count(*) FROM versions", []],
          [" \x0bSELECT count(*) FROM versions", []],
          ["WITH a(n) AS (SELECT 'w') INSERT INTO x_t(v) SELECT n FROM a", []],
          ["INSERT INTO x_t(v) VALUES ('r') RETURNING k", []],
        ];
        for (const [sql, values] of accepted) {
          const r = run(c, f, (tx) => tx.execute(sql, values), false);
          assert.equal(r.error, null, `${sql}: ${String(r.error)}`);
        }
        assert.equal(state(), "3 rows ,w,r, 1 versions, 2 nodes");
        const before = state();
        for (const sql of [
          "DELETE FROM nodes",
          "WITH a(n) AS (SELECT 1) DELETE FROM nodes",
          "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) INSERT INTO x_t(v) SELECT n FROM c",
          "WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) INSERT INTO x_t(v) SELECT n FROM c",
          "SELECT * FROM cache_search_data",
          "DELETE FROM cache_search_docsize",
          "SELECT rowid FROM cache_search WHERE cache_search MATCH 'a'",
          "INSERT INTO x_f(x_f) VALUES ('rebuild')",
          "INSERT INTO x_f VALUES ('a')",
          "SELECT * FROM x_f",
          "SELECT * FROM pragma_table_info('nodes')",
          "PRAGMA user_version",
          "INSERT INTO x_t(v) VALUES ('a'); INSERT INTO x_t(v) VALUES ('b')",
          "ATTACH ':memory:' AS m",
          "BEGIN",
          "SAVEPOINT s",
          "CREATE TABLE x_new(a)",
          "EXPLAIN INSERT INTO x_t(v) VALUES ('e')",
          "EXPLAIN SELECT * FROM x_t",
          "explain query plan SELECT * FROM x_t",
          "VACUUM",
          " -- a comment\n/* another */ ;vacuum main",
          " \x0bVACUUM",
          "\t\x0b vacuum main",
          " \x0bEXPLAIN SELECT * FROM x_t",
          "\n\x0bEXPLAIN QUERY PLAN SELECT * FROM x_t",
          "SELECT * FROM temp.sqlite_schema",
        ]) {
          for (const ignore of [false, true]) {
            const r = run(c, f, (tx) => tx.execute(sql), ignore);
            assert.ok(r.error instanceof InvalidArgumentError, `${sql} (ignored: ${ignore}): ${String(r.error)}`);
            assert.equal(state(), before, `${sql} (ignored: ${ignore})`);
          }
        }
        c.write(f, bytes("after"), { mediaType: "text/plain" });
      },
    ));

  it("runs exactly one statement", () =>
    withFile("CREATE TABLE x_t (k INTEGER PRIMARY KEY, v TEXT)", (c, app, f) => {
      c.setKeepCopies(f, null);
      const state = (): string =>
        `${String(one(app, "SELECT group_concat(v, ',') FROM (SELECT v FROM x_t ORDER BY k)") ?? "")}, ` +
        `${String(one(app, "SELECT count(*) FROM versions"))} versions`;
      const accepted: [string, AppValue[]][] = [
        ["INSERT INTO x_t(v) VALUES ('a');", []],
        ["INSERT INTO x_t(v) VALUES ('b') ; -- done\n /* really; */ \t\x0c\r\n", []],
        ["INSERT INTO x_t(v) VALUES (';')", []],
        ["INSERT INTO \"x_t\"(v) VALUES ('c') -- a comment; with a semicolon", []],
        ["INSERT INTO [x_t](v) VALUES ('d'); /* a comment to the end", []],
        ["INSERT INTO x_t(v) VALUES (?)", ["e"]],
        ["INSERT INTO x_t(v) VALUES (?2 || ?1)", ["g", "f"]],
        ["INSERT INTO x_t(v) VALUES (?1 || ?1)", ["h"]],
        ["INSERT INTO x_t(v) VALUES (?3 || CAST(x'3b3b' AS TEXT) || ?) ;", ["x", "y", "i", "z"]],
        [" \x0b\t\x0bINSERT INTO x_t(v) VALUES ('j')", []],
        [" -- comment\n\x0b INSERT INTO x_t(v) VALUES ('k')", []],
      ];
      for (const [sql, values] of accepted) {
        const r = run(c, f, (tx) => tx.execute(sql, values), false);
        assert.equal(r.error, null, `${JSON.stringify(sql)}: ${String(r.error)}`);
      }
      assert.equal(state(), "a,b,;,c,d,e,fg,hh,i;;z,j,k, 11 versions");
      const before = state();
      const refused: [string, AppValue[]][] = [
        [";INSERT INTO x_t(v) VALUES ('semi')", []],
        ["  ; SELECT 1", []],
        ["/* first */ -- then\n;INSERT INTO x_t(v) VALUES ('semi')", []],
        [";", []],
        ["", []],
        [" -- nothing\n", []],
        ["INSERT INTO x_t(v) VALUES ('nul')\0", []],
        ["INSERT INTO x_t(v) VALUES ('nul');\0", []],
        ["INSERT INTO x_t(v) VALUES ('nul')\0; DELETE FROM x_t", []],
        ["INSERT INTO x_t(v) VALUES ('nul\0')", []],
        ["INSERT INTO x_t(v) VALUES ('one'); INSERT INTO x_t(v) VALUES ('two')", []],
        ["INSERT INTO x_t(v) VALUES ('one');;", []],
        ["INSERT INTO x_t(v) VALUES ('one'); x", []],
        ["INSERT INTO x_t(v) VALUES ('one');\x0b", []],
        ["INSERT INTO x_t(v) VALUES ('one'); \x0b", []],
        ["INSERT INTO x_t(v) VALUES ($a(;)); x", ["one"]],
        ["\x0bINSERT INTO x_t(v) VALUES ('one')", []],
        ["/* a */\x0bINSERT INTO x_t(v) VALUES ('one')", []],
        [" \x0b; INSERT INTO x_t(v) VALUES ('one')", []],
        ["INSERT INTO x_t(v) VALUES (?)", []],
        ["INSERT INTO x_t(v) VALUES (?)", ["one", "two"]],
        ["INSERT INTO x_t(v) VALUES ('one')", ["one"]],
        ["INSERT INTO x_t(v) VALUES (?2)", ["one"]],
      ];
      for (const [sql, values] of refused) {
        for (const ignore of [false, true]) {
          const r = run(c, f, (tx) => tx.execute(sql, values), ignore);
          assert.ok(
            r.error instanceof InvalidArgumentError,
            `${JSON.stringify(sql)} (ignored: ${ignore}): ${String(r.error)}`,
          );
          assert.ok(r.failed !== null, `${JSON.stringify(sql)}: execute succeeded`);
          assert.equal(state(), before, `${JSON.stringify(sql)} (ignored: ${ignore})`);
        }
      }
      // what follows the first statement is refused without being compiled
      for (const sql of [
        "INSERT INTO x_t(v) VALUES ('one'); SELECT * FROM x_missing",
        "INSERT INTO x_t(v) VALUES ('one'); PRAGMA foreign_keys = OFF",
        "INSERT INTO x_t(v) VALUES ('one'); (",
      ]) {
        const r = run(c, f, (tx) => tx.execute(sql), false);
        assert.ok(r.error instanceof InvalidArgumentError, sql);
        assert.match((r.failed as Error).message, /more than one statement/, sql);
      }
      assert.equal(state(), before);
    }));

  it("takes positional values only", () =>
    withFile("CREATE TABLE x_t (k INTEGER PRIMARY KEY, v TEXT)", (c, app, f) => {
      c.setKeepCopies(f, null);
      const state = (): string =>
        `${String(one(app, "SELECT group_concat(v, ',') FROM (SELECT v FROM x_t ORDER BY k)") ?? "")}, ` +
        `${String(one(app, "SELECT count(*) FROM versions"))} versions`;
      const ONE = "INSERT INTO x_t(v) VALUES (?)";
      const TWO = "INSERT INTO x_t(v) VALUES (?1 || ?2)";
      const accepted: [string, (tx: WriteTransaction) => unknown][] = [
        ["text", (tx) => tx.execute(ONE, ["a"])],
        ["text and number", (tx) => tx.execute(TWO, ["b", 1])],
        ["bigint", (tx) => tx.execute(TWO, ["c", 2n])],
        ["bytes", (tx) => tx.execute(TWO, ["d", bytes("e")])],
        ["null", (tx) => tx.execute(TWO, ["f", null])],
        ["no values", (tx) => tx.execute("INSERT INTO x_t(v) VALUES ('g')")],
        ["empty array", (tx) => tx.execute("INSERT INTO x_t(v) VALUES ('h')", [])],
      ];
      for (const [what, call] of accepted) {
        const r = run(c, f, call, false);
        assert.equal(r.error, null, `${what}: ${String(r.error)}`);
      }
      assert.equal(state(), "a,b1,c2,de,g,h, 7 versions");
      const before = state();
      const named = (tx: WriteTransaction, sql: string): unknown => tx.execute(sql, ["one"]);
      const refused: [string, (tx: WriteTransaction) => unknown][] = [
        [":a", (tx) => named(tx, "INSERT INTO x_t(v) VALUES (:a)")],
        ["@a", (tx) => named(tx, "INSERT INTO x_t(v) VALUES (@a)")],
        ["$a", (tx) => named(tx, "INSERT INTO x_t(v) VALUES ($a)")],
        ["#a", (tx) => named(tx, "INSERT INTO x_t(v) VALUES (#a)")],
        ["$a::b", (tx) => named(tx, "INSERT INTO x_t(v) VALUES ($a::b)")],
        ["$a(x)", (tx) => named(tx, "INSERT INTO x_t(v) VALUES ($a(x))")],
        ["$a(;)", (tx) => named(tx, "INSERT INTO x_t(v) VALUES ($a(;) || ';')")],
        ["?1 and :a", (tx) => tx.execute("INSERT INTO x_t(v) VALUES (?1 || :a)", ["one", "two"])],
        ["by name", (tx) => tx.execute(ONE, { "?1": "one" } as unknown as AppValue[])],
        ["too few", (tx) => tx.execute(TWO, ["one"])],
        ["too many", (tx) => tx.execute(ONE, ["one", "two"])],
        ["none for one", (tx) => tx.execute(ONE)],
        ["a boolean", (tx) => tx.execute(ONE, [true as unknown as AppValue])],
        ["undefined", (tx) => tx.execute(ONE, [undefined as unknown as AppValue])],
        ["an integer beyond 64 bits", (tx) => tx.execute(ONE, [1n << 64n])],
        ["text that is not Unicode", (tx) => tx.execute(ONE, ["a\uD800b"])],
        ["a statement that is not Unicode", (tx) => tx.execute("INSERT INTO x_t(v) VALUES ('\uDC00')")],
      ];
      for (const [what, call] of refused) {
        for (const ignore of [false, true]) {
          const r = run(c, f, call, ignore);
          assert.ok(r.error instanceof InvalidArgumentError, `${what} (ignored: ${ignore}): ${String(r.error)}`);
          assert.ok(r.failed !== null, `${what}: execute succeeded`);
          assert.equal(state(), before, `${what} (ignored: ${ignore})`);
        }
      }
    }));

  it("must not call the container", () =>
    withFile("", (c, _app, f) => {
      const calls: [string, () => unknown][] = [
        ["node", () => c.node(f)],
        ["createFolder", () => c.createFolder(Id.root, "b")],
        ["write", () => c.write(f, bytes("y"), { mediaType: "text/plain" })],
        ["close", () => c.close()],
      ];
      for (const [name, call] of calls) {
        assert.throws(
          () =>
            c.write(f, [bytes("x")], {
              mediaType: "text/plain",
              transaction: () => {
                assert.throws(call, InvalidArgumentError, `${name} inside the callback`);
              },
            }),
          InvalidArgumentError,
          name,
        );
      }
      assert.deepEqual(c.versions(f), []);
      c.createFolder(Id.root, "b");
    }));

  it("refuses everything after SQLite rolled back", () =>
    withFile("CREATE TABLE x_t (v TEXT UNIQUE); INSERT INTO x_t VALUES ('a')", (c, app, f) => {
      const keep = c.node(f).keepCopies;
      let first: unknown = null;
      let after: unknown = null;
      assert.throws(
        () =>
          c.write(f, [bytes("x")], {
            mediaType: "text/plain",
            transaction: (tx) => {
              try {
                tx.execute("INSERT OR ROLLBACK INTO x_t VALUES ('a')");
              } catch (e) {
                first = e;
              }
              assert.throws(() => tx.setKeepCopies(f, 3), InvalidArgumentError);
              try {
                tx.execute("INSERT INTO x_t VALUES ('after')");
              } catch (e) {
                after = e;
              }
            },
          }),
        (e) => e === first,
      );
      assert.equal((first as { errcode?: unknown }).errcode, 2067);
      assert.ok(after instanceof InvalidArgumentError);
      assert.equal(one(app, "SELECT count(*) FROM versions"), 0);
      assert.equal(one(app, "SELECT count(*) FROM x_t"), 1);
      assert.equal(c.node(f).keepCopies, keep);
    }));

  it("commits its rows and keep copies with the version, and nothing when it throws", () =>
    withFile("CREATE TABLE x_t (v TEXT)", (c, app, f) => {
      const v = c.write(f, bytes("one"), {
        mediaType: "text/plain",
        transaction: (tx) => {
          assert.equal(tx.file.equals(f), true);
          assert.equal(tx.execute("INSERT INTO x_t VALUES (?)", [tx.version.toString()]), 1);
          tx.setKeepCopies(f, 5);
        },
      });
      assert.equal(one(app, "SELECT v FROM x_t"), v.toString());
      assert.equal(c.node(f).keepCopies, 5);
      assert.throws(
        () =>
          c.write(f, bytes("two"), {
            mediaType: "text/plain",
            transaction: (tx) => {
              tx.execute("INSERT INTO x_t VALUES ('two')");
              throw new Error("app");
            },
          }),
        /app/,
      );
      assert.equal(one(app, "SELECT count(*) FROM x_t"), 1);
      assert.equal(text(c.read(f)), "one");
      const id = c.createFile(Id.root, "b", {
        content: bytes("b"),
        transaction: (tx) => {
          tx.execute("INSERT INTO x_t VALUES (?)", [tx.file.toString()]);
        },
      });
      assert.equal(app.prepare("SELECT count(*) AS n FROM x_t WHERE v = ?").get(id.toString())?.n, 1);
      // a callback after the write is over, and an asynchronous one
      let kept: WriteTransaction | null = null;
      c.write(f, bytes("three"), { transaction: (tx) => void (kept = tx) });
      assert.throws(() => kept!.execute("SELECT 1"), InvalidArgumentError);
      assert.throws(
        () => c.write(f, bytes("four"), { transaction: (async () => {}) as unknown as () => void }),
        InvalidArgumentError,
      );
      assert.equal(text(c.read(f)), "three");
      assert.throws(() => c.createFile(Id.root, "c", { transaction: () => {} }), InvalidArgumentError);
    }));
});

describe("the statements of the callback", () => {
  it("count only the rows a statement changed", () =>
    withFile("CREATE TABLE x_t (k INTEGER PRIMARY KEY, v TEXT)", (c, _app, f) => {
      let inserted = -1;
      let read = -1;
      c.write(f, [bytes("x")], {
        transaction: (tx) => {
          inserted = tx.execute("INSERT INTO x_t(v) VALUES ('a'), ('b')");
          read = tx.execute("SELECT count(*) FROM x_t");
        },
      });
      assert.deepEqual([inserted, read], [2, 0]);
    }));

  it("read SQLite's sequences but neither write them nor read views or temporary tables", () =>
    withFile("CREATE TABLE x_a (k INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)", (c, app, f) => {
      for (const sql of ["INSERT INTO x_a(v) VALUES ('a')", "SELECT seq FROM sqlite_sequence"]) {
        assert.equal(run(c, f, (tx) => tx.execute(sql), false).error, null, sql);
      }
      for (const sql of [
        "SELECT * FROM trash",
        "SELECT * FROM live_nodes",
        "UPDATE sqlite_sequence SET seq = 100",
        "DELETE FROM sqlite_sequence",
        "SELECT * FROM temp.sqlite_schema",
      ]) {
        for (const ignore of [false, true]) {
          const r = run(c, f, (tx) => tx.execute(sql), ignore);
          assert.ok(r.error instanceof InvalidArgumentError, `${sql} (ignored: ${ignore}): ${String(r.error)}`);
        }
      }
      assert.equal(one(app, "SELECT seq FROM sqlite_sequence WHERE name = 'x_a'"), 1);
      assert.equal(one(app, "SELECT count(*) FROM x_a"), 1);
    }));

  it("run setKeepCopies with its checks, and nothing commits when one fails", () =>
    withFile("CREATE TABLE x_t (v TEXT)", (c, app, f) => {
      const folder = c.createFolder(Id.root, "folder");
      for (const [copies, code] of [
        [0, "NOT_A_FILE"],
        [-1, null],
      ] as const) {
        let error: unknown = null;
        try {
          c.write(f, bytes("x"), {
            transaction: (tx) => {
              tx.execute("INSERT INTO x_t VALUES ('x')");
              tx.setKeepCopies(code === null ? f : folder, copies);
            },
          });
        } catch (e) {
          error = e;
        }
        if (code === null) assert.ok(error instanceof InvalidArgumentError, String(error));
        else assert.equal((error as { code?: string }).code, code);
      }
      assert.equal(one(app, "SELECT count(*) FROM x_t"), 0);
      assert.deepEqual(c.versions(f), []);
    }));

  it("see the new file and its version in a streamed createFile, and roll it back on an error", () =>
    withFile("CREATE TABLE x_log (file BLOB, version BLOB)", (c, app, _f) => {
      const seen: Id[] = [];
      const g = c.createFile(Id.root, "g", {
        content: [bytes("ab"), bytes("cd")],
        mediaType: "text/plain",
        transaction: (tx) => {
          seen.push(tx.file, tx.version);
          tx.setKeepCopies(tx.file, null);
          tx.execute("INSERT INTO x_log VALUES (?, ?)", [tx.file.bytes, tx.version.bytes]);
        },
      });
      const node = c.node(g);
      assert.ok(seen[0]!.equals(g) && node.head!.equals(seen[1]!));
      assert.equal(node.keepCopies, null);
      assert.equal(one(app, "SELECT count(*) FROM x_log"), 1);
      assert.throws(
        () =>
          c.createFile(Id.root, "h", {
            content: bytes("x"),
            transaction: () => {
              throw new Error("no");
            },
          }),
        /no/,
      );
      assert.throws(() => c.nodeAt("h"), { code: "NOT_FOUND" });
      // without a callback it is a plain write
      c.write(g, bytes("plain"), { transaction: undefined });
      assert.equal(text(c.read(g)), "plain");
    }));
});

describe("a statement of the callback that fails", () => {
  type Writer = (c: Container, f: Id, callback: (tx: WriteTransaction) => void) => unknown;
  const writers: [string, Writer][] = [
    ["write", (c, f, cb) => c.write(f, bytes("x"), { mediaType: "text/plain", transaction: cb })],
    ["streamed write", (c, f, cb) => c.write(f, [bytes("x")], { mediaType: "text/plain", transaction: cb })],
    ["createFile", (c, _f, cb) => c.createFile(Id.root, "new", { content: bytes("x"), transaction: cb })],
    ["streamed createFile", (c, _f, cb) => c.createFile(Id.root, "new", { content: [bytes("x")], transaction: cb })],
  ];
  const setup =
    "CREATE TABLE x_t (k INTEGER PRIMARY KEY, v TEXT UNIQUE); INSERT INTO x_t VALUES (1, 'a');" +
    "CREATE TRIGGER x_t_boom BEFORE INSERT ON x_t WHEN NEW.v = 'boom' BEGIN SELECT RAISE(ABORT, 'boom'); END";
  // the failing statement, and the extended result code SQLite reports for it
  const failing: [string, number][] = [
    ["INSERT INTO x_t(v) VALUES ('a')", 2067],
    ["INSERT INTO x_t VALUES (1, 'z')", 1555],
    ["INSERT INTO x_t(v) VALUES ('boom')", 1811],
  ];
  const rows = (app: DatabaseSync): string =>
    String(one(app, "SELECT group_concat(v, ',') FROM (SELECT v FROM x_t ORDER BY k)"));

  /** Runs the writer; its error, which it must throw. */
  function failure(write: () => unknown): unknown {
    try {
      write();
    } catch (e) {
      return e;
    }
    assert.fail("the write succeeded");
  }

  it("fails the whole write with its error, also when the callback catches it", () =>
    withFile(setup, (c, app, f) => {
      for (const [name, write] of writers) {
        for (const [sql, errcode] of failing) {
          for (const end of ["return", "throw another", "throw it"]) {
            const what = `${name}: ${sql}, then ${end}`;
            const before = dumpForTesting(c);
            let caught: unknown = null;
            const e = failure(() =>
              write(c, f, (tx) => {
                tx.execute("INSERT INTO x_t(v) VALUES ('b')");
                try {
                  tx.execute(sql);
                } catch (err) {
                  caught = err;
                }
                if (end === "throw another") throw new Error("the app's own error");
                if (end === "throw it") throw caught;
              }),
            );
            assert.ok(caught !== null, `${what}: the statement succeeded`);
            assert.equal(e, caught, `${what}: ${String(e)}`);
            assert.ok(!(e instanceof InvalidArgumentError), what);
            assert.equal((e as { code?: unknown }).code, "ERR_SQLITE_ERROR", what);
            assert.equal((e as { errcode?: unknown }).errcode, errcode, what);
            assert.deepEqual(dumpForTesting(c), before, what);
            assert.equal(rows(app), "a", what);
          }
        }
      }
      assert.deepEqual(c.versions(f), []);
    }));

  it("refuses every later statement, and the write fails with the first error", () =>
    withFile(setup, (c, app, f) => {
      const keep = c.node(f).keepCopies;
      for (const [name, write] of writers) {
        const before = dumpForTesting(c);
        let first: unknown = null;
        const later: unknown[] = [];
        const e = failure(() =>
          write(c, f, (tx) => {
            try {
              tx.execute("INSERT INTO x_t(v) VALUES ('a')");
            } catch (err) {
              first = err;
            }
            for (const call of [
              () => tx.execute("INSERT INTO x_t(v) VALUES ('c')"),
              () => tx.execute("SELECT count(*) FROM x_t"),
              () => tx.setKeepCopies(tx.file, 7),
            ]) {
              try {
                call();
                later.push(null);
              } catch (err) {
                later.push(err);
              }
            }
          }),
        );
        assert.equal((first as { errcode?: unknown }).errcode, 2067, name);
        assert.equal(later.length, 3, name);
        for (const l of later) assert.ok(l instanceof InvalidArgumentError, `${name}: ${String(l)}`);
        assert.equal(e, first, `${name}: ${String(e)}`);
        assert.deepEqual(dumpForTesting(c), before, name);
        assert.equal(rows(app), "a", name);
      }
      assert.equal(c.node(f).keepCopies, keep);
    }));

  it("fails the write when it reads a missing table, also when the callback catches it", () =>
    withFile(setup, (c, app, f) => {
      for (const [name, write] of writers) {
        const before = dumpForTesting(c);
        let caught: unknown = null;
        const e = failure(() =>
          write(c, f, (tx) => {
            tx.execute("INSERT INTO x_t(v) VALUES ('b')");
            try {
              tx.execute("SELECT * FROM x_missing");
            } catch (err) {
              caught = err;
            }
          }),
        );
        assert.ok(caught instanceof InvalidArgumentError, `${name}: ${String(caught)}`);
        assert.equal(e, caught, name);
        assert.deepEqual(dumpForTesting(c), before, name);
        assert.equal(rows(app), "a", name);
      }
    }));

  it("is not one that ON CONFLICT DO NOTHING keeps from failing", () =>
    withFile(setup, (c, app, f) => {
      let n = 0;
      for (const [name, write] of writers) {
        const v = `ok${++n}`;
        let changed = -1;
        write(c, f, (tx) => {
          changed = tx.execute("INSERT INTO x_t(v) VALUES ('a') ON CONFLICT DO NOTHING");
          tx.execute("INSERT INTO x_t(v) VALUES (?)", [v]);
        });
        assert.equal(changed, 0, name);
        if (name.includes("createFile")) {
          assert.ok(c.nodeAt("new").head !== null, name);
          const id = c.nodeAt("new").id;
          c.trash.delete(id);
          c.trash.purge(id);
        }
      }
      assert.equal(rows(app), "a,ok1,ok2,ok3,ok4");
      assert.equal(c.versions(f).length, 2);
    }));
});

describe("openAppConnection", () => {
  it("shares the file, and is read-only for a read-only container", () => {
    const path = join(dir, "app.amqhora");
    const c = Container.create(path);
    const app = c.openAppConnection();
    app.exec("CREATE TABLE x_app (node BLOB REFERENCES nodes(id))");
    const f = c.createFile(Id.root, "a");
    app.prepare("INSERT INTO x_app VALUES (?)").run(f.bytes);
    assert.throws(() => app.prepare("INSERT INTO x_app VALUES (?)").run(new Uint8Array(16).fill(0xff)), /FOREIGN KEY/);
    assert.equal(one(app, "PRAGMA trusted_schema"), 0);
    app.close();
    c.close();
    const r = Container.open(path, { readOnly: true });
    const ro = r.openAppConnection();
    assert.equal(one(ro, "SELECT count(*) FROM x_app"), 1);
    assert.throws(() => ro.exec("DELETE FROM x_app"));
    ro.close();
    assert.throws(() => r.openAppConnection({ wal: true }), InvalidArgumentError);
    r.close();
  });

  it("needs a file and an open container", () => {
    const c = Container.create(memory);
    assert.throws(() => c.openAppConnection(), InvalidArgumentError);
    c.close();
    assert.throws(() => c.openAppConnection(), ClosedError);
  });

  it("keeps WAL mode until the last connection closes", () => {
    const path = join(dir, "wal.amqhora");
    const c = Container.create(path);
    const app = c.openAppConnection({ wal: true });
    assert.equal(one(app, "PRAGMA journal_mode"), "wal");
    c.createFile(Id.root, "a", { content: bytes("x") });
    c.close();
    assert.equal(one(app, "PRAGMA journal_mode"), "wal");
    app.close();
    Container.open(path).close();
    const check = new DatabaseSync(path);
    assert.equal(one(check, "PRAGMA journal_mode"), "delete");
    check.close();
  });
});
