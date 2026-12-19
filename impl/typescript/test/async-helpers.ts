// Functions that test/async.test.ts runs on the worker of an AsyncContainer.

import type { Container, Id } from "../src/index.ts";
import { createForTesting } from "../src/testing.ts";

/** A container with a fixed clock and an extension table x_test_rows. */
export function createFixed(path: string): Container {
  const c = createForTesting(path, { clock: { now: () => 1_700_000_000_000 } });
  const app = c.openAppConnection();
  app.exec("CREATE TABLE x_test_rows (v)");
  app.close();
  return c;
}

export function fails(): Container {
  throw new Error("cannot open");
}

/** A write whose callback adds a row of an extension table; the number of rows. */
export function writeWithCallback(c: Container, file: Id, content: string): number {
  let rows = 0;
  c.write(file, new TextEncoder().encode(content), {
    transaction: (tx) => {
      rows = Number(tx.execute("INSERT INTO x_test_rows VALUES (?)", [content]));
    },
  });
  return rows;
}

/**
 * A write whose callback adds a row, then one that breaks the UNIQUE
 * constraint of x_test_unique (made here) or one the guard refuses, catches
 * its error and returns normally: the write fails with that error.
 */
export function writeIgnoringError(c: Container, file: Id, refused: boolean): void {
  const app = c.openAppConnection();
  app.exec("CREATE TABLE IF NOT EXISTS x_test_unique (v UNIQUE); INSERT OR IGNORE INTO x_test_unique VALUES ('a')");
  app.close();
  c.write(file, new TextEncoder().encode("ignored"), {
    transaction: (tx) => {
      tx.execute("INSERT INTO x_test_rows VALUES ('ignored')");
      try {
        tx.execute(refused ? "DELETE FROM nodes" : "INSERT INTO x_test_unique VALUES ('a')");
      } catch {
        // carries on: the write fails all the same
      }
    },
  });
}

/** The number of rows of x_test_rows. */
export function testRows(c: Container): number {
  const app = c.openAppConnection();
  try {
    return Number(app.prepare("SELECT count(*) AS n FROM x_test_rows").get()!.n);
  } finally {
    app.close();
  }
}

/** Not a function: spawn refuses it. */
export const notAFunction = 5;

/** A container that is closed already: spawn refuses it. */
export function closedAlready(path: string): Container {
  const c = createForTesting(path);
  c.close();
  return c;
}
