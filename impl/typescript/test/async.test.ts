// AsyncContainer: the container on a worker thread, its calls as promises,
// errors of the same class and code, functions of the arguments run on the
// calling thread, streamed writes and reads, run, spawn and close.

import assert from "node:assert/strict";
import { join } from "node:path";
import { Readable } from "node:stream";
import { describe, it } from "node:test";
import {
  AmqhoraError,
  AsyncContainer,
  ClosedError,
  Container,
  ed25519Signer,
  Id,
  InvalidArgumentError,
  memory,
} from "../src/index.ts";
import { decodeError, encode, encodeError } from "../src/wire.ts";
import {
  ContentChangedError,
  DamagedArchiveError,
  SignedChangedError,
  TooLargeForZipError,
  UnportableNameError,
} from "../src/index.ts";
import { writeFileSync } from "node:fs";
import { bytes, tempDir, text } from "./helpers.ts";

const helpers = new URL("./async-helpers.ts", import.meta.url);

function codeOfRejection(e: unknown): string {
  assert.ok(e instanceof AmqhoraError, String(e));
  return e.code;
}

async function* pieces(...parts: string[]): AsyncGenerator<Uint8Array> {
  for (const p of parts) {
    await new Promise((r) => setImmediate(r));
    yield bytes(p);
  }
}

describe("AsyncContainer", () => {
  it("runs the operations of Container and its groups on a worker", async () => {
    const path = join(tempDir(), "a.amqhora");
    const c = await AsyncContainer.create(path, { documentType: "application/vnd.example" });
    try {
      assert.equal(c.info.documentType, "application/vnd.example");
      assert.equal(c.isReadOnly, false);
      const folder = await c.createFolder(Id.root, "Docs");
      assert.ok(folder instanceof Id);
      const file = await c.createFile(folder, "a.txt", { content: bytes("hello"), mediaType: "text/plain" });
      assert.equal(await c.pathOf(file), "Docs/a.txt");
      assert.equal((await c.nodeAt("/Docs/a.txt")).id.equals(file), true);
      assert.equal(text(await c.read(file)), "hello");
      const v = await c.write(file, bytes("world"));
      assert.equal((await c.version(v)).label, "2");
      assert.equal((await c.versions(file)).length, 2);
      await c.properties.set("k", "v");
      assert.deepEqual(await c.properties.all(), new Map([["k", "v"]]));
      await c.nodeProperties.set(file, "title", "A");
      assert.equal(await c.nodeProperties.get(file, "title"), "A");
      assert.equal(await c.encryption.isUnlocked(), false);
      await c.trash.delete(file);
      assert.equal(await c.trash.contains(file), true);
      await c.trash.restore(file);
      assert.deepEqual(await c.maintenance.check(), []);
      const children = await c.children(folder);
      assert.equal(children.length, 1);
      assert.equal(children[0]!.name, "a.txt");
    } finally {
      await c.close();
    }
    // the file is a container like any other
    const plain = Container.open(path);
    assert.equal(plain.nodeAt("/Docs/a.txt").name, "a.txt");
    plain.close();
  });

  it("rejects with the error of the same class and code", async () => {
    const c = await AsyncContainer.create(memory);
    try {
      const file = await c.createFile(Id.root, "a");
      await assert.rejects(c.createFile(Id.root, "a"), (e) => codeOfRejection(e) === "NAME_TAKEN");
      await assert.rejects(c.node(Id.parse("0".repeat(31) + "9")), (e) => codeOfRejection(e) === "NOT_FOUND");
      await assert.rejects(c.openRead(file, { start: 1 }).next(), InvalidArgumentError);
      await assert.rejects(c.write(file, bytes("x"), { transaction: () => undefined }), InvalidArgumentError);
      // the error's message is the one of the worker
      await assert.rejects(c.rename(file, ""), /INVALID_NAME/);
    } finally {
      await c.close();
    }
  });

  it("streams writes from an async source and reads chunk by chunk", async () => {
    const c = await AsyncContainer.create(memory, { chunkSize: 4 });
    try {
      const file = await c.createFileFrom(Id.root, "a", pieces("01", "2345", "6789"));
      assert.equal(text(await c.read(file)), "0123456789");
      await c.write(file, Readable.from([Buffer.from("abc"), Buffer.from("defgh")]));
      const parts: string[] = [];
      for await (const p of c.openRead(file)) parts.push(text(p)!);
      assert.deepEqual(parts, ["abcd", "efgh"]);
      // stopping early closes the reader on the worker
      for await (const p of c.openRead(file, { start: 1 })) {
        assert.equal(text(p), "bcd");
        break;
      }
      // a failing source fails the write and changes nothing
      async function* failing(): AsyncGenerator<Uint8Array> {
        yield bytes("x");
        throw new Error("source failed");
      }
      await assert.rejects(c.writeFrom(file, failing()), /source failed/);
      assert.equal((await c.versions(file)).length, 2);
      // other calls run while a source is read
      let release!: () => void;
      const gate = new Promise<void>((r) => (release = r));
      async function* slow(): AsyncGenerator<Uint8Array> {
        yield bytes("slow");
        await gate;
      }
      const pending = c.writeFrom(file, slow());
      assert.equal(text(await c.read(file)), "abcdefgh");
      release();
      await pending;
      assert.equal(text(await c.read(file)), "slow");
    } finally {
      await c.close();
    }
  });

  it("runs functions of the arguments on the calling thread, also async ones", async () => {
    const c = await AsyncContainer.create(memory);
    try {
      const file = await c.createFile(Id.root, "a", { content: bytes("x") });
      const head = (await c.node(file)).head!;
      const key = ed25519Signer(new Uint8Array(32).fill(7));
      let asked = 0;
      const signer = {
        publicKey: key.publicKey,
        sign: async (m: Uint8Array) => {
          asked++;
          await new Promise((r) => setTimeout(r, 5));
          return key.sign(m);
        },
      };
      const sig = await c.signatures.signVersion(file, head, signer, "me");
      assert.equal(asked, 1);
      assert.equal(await c.signatures.verify(sig), "valid");
      // an error of the function is the error of the call
      const broken = {
        publicKey: key.publicKey,
        sign: () => {
          throw new Error("no card");
        },
      };
      await assert.rejects(c.signatures.signContainer(broken, ""), /no card/);
      // a function must not call its container: it would wait for itself
      const calling = {
        publicKey: key.publicKey,
        sign: async (m: Uint8Array) => {
          await assert.rejects(c.read(file), InvalidArgumentError);
          return key.sign(m);
        },
      };
      await c.signatures.signContainer(calling, "");
    } finally {
      await c.close();
    }
  });

  it("runs a module's function on the worker with run, and spawns with one", async () => {
    const c = await AsyncContainer.spawn(helpers, "createFixed", join(tempDir(), "s.amqhora"));
    try {
      const file = await c.createFile(Id.root, "a", { content: bytes("x") });
      // the fixed clock of the helper
      assert.equal((await c.node(file)).createdAt, 1_700_000_000_000);
      const n = await c.run<number>(helpers, "writeWithCallback", file, "y");
      assert.equal(n, 1);
      assert.equal(text(await c.read(file)), "y");
      await assert.rejects(c.run(helpers, "missing"), InvalidArgumentError);
      // a failed statement fails the write, with its error, also when the callback catches it
      const versions = (await c.versions(file)).length;
      await assert.rejects(c.run(helpers, "writeIgnoringError", file, false), (e: unknown) => {
        assert.ok(e instanceof Error && !(e instanceof InvalidArgumentError), String(e));
        assert.equal((e as { code?: unknown }).code, "ERR_SQLITE_ERROR");
        assert.equal((e as { errcode?: unknown }).errcode, 2067);
        assert.match(e.message, /UNIQUE constraint failed/);
        return true;
      });
      await assert.rejects(c.run(helpers, "writeIgnoringError", file, true), InvalidArgumentError);
      assert.equal((await c.versions(file)).length, versions);
      assert.equal(await c.run<number>(helpers, "testRows"), 1);
      assert.equal(text(await c.read(file)), "y");
    } finally {
      await c.close();
    }
    await assert.rejects(AsyncContainer.spawn(helpers, "fails"), /cannot open/);
    await assert.rejects(AsyncContainer.open(join(tempDir(), "missing.amqhora")), /ENOENT/);
  });

  it("closes once; later calls fail with ClosedError; app connections open on the calling thread", async () => {
    const path = join(tempDir(), "a.amqhora");
    const c = await AsyncContainer.create(path);
    const app = c.openAppConnection();
    app.exec("CREATE TABLE x_test_t (v)");
    app.close();
    let release!: () => void;
    const gate = new Promise<void>((r) => (release = r));
    async function* slow(): AsyncGenerator<Uint8Array> {
      yield bytes("slow");
      await gate;
    }
    const file = await c.createFile(Id.root, "a");
    const pending = c.writeFrom(file, slow());
    const closing = c.close();
    assert.equal(c.close(), closing);
    assert.equal(c.isClosed, true);
    await closing;
    release();
    await assert.rejects(pending, ClosedError);
    await assert.rejects(c.root(), ClosedError);
    assert.throws(() => c.openAppConnection(), ClosedError);
    const plain = Container.open(path);
    assert.equal(plain.children(Id.root).length, 1);
    assert.equal(plain.versions(file).length, 0);
    plain.close();
  });
});

describe("AsyncContainer, the rest of its operations", () => {
  it("forwards the tree, history, exchange and group operations", async () => {
    const dir = tempDir();
    await using c = await AsyncContainer.create(join(dir, "r.amqhora"));
    const docs = await c.createFolder(Id.root, "Docs");
    const other = await c.createFolder(Id.root, "Other");
    const file = await c.createFile(docs, "a.txt", { content: bytes("one"), mediaType: "text/plain" });
    const v2 = await c.write(file, bytes("two"));
    assert.equal(await c.role(docs), null);
    await c.move(file, other);
    await c.moveAs(file, docs, "b.txt");
    assert.equal(await c.pathOf(file), "Docs/b.txt");
    await c.setDeletable(file, false);
    await c.setWritable(file, false);
    assert.equal((await c.node(file)).isWritable, false);
    await c.setWritable(file, true);
    const copy = await c.copy(file, other, "c.txt");
    assert.equal(await c.pathOf(copy), "Other/c.txt");
    const [first] = await c.versions(file);
    assert.equal(text(await c.readVersion(file, first!.id)), "one");
    await c.setHead(file, first!.id);
    assert.equal(text(await c.read(file)), "one");
    const v3 = await c.revert(file, v2);
    assert.equal(text(await c.readVersion(file, v3)), "two");
    await c.setKeepCopies(file, null);
    assert.equal((await c.node(file)).keepCopies, null);
    const zip = join(dir, "docs.zip");
    assert.equal(await c.exportTo(zip, "zip", docs), 1);
    const into = await c.createFolder(Id.root, "In");
    assert.equal(await c.importFrom(zip, "zip", { into }), 1);
    assert.equal(await c.pathOf((await c.nodeAt("In/b.txt")).id), "In/b.txt");
    // the class of an error survives the thread
    const garbage = join(dir, "garbage.zip");
    writeFileSync(garbage, "not a zip");
    await assert.rejects(c.importFrom(garbage, "zip"), DamagedArchiveError);
    await c.extensions.register("x_rows", "rows of the test");
    assert.equal((await c.extensions.all()).length, 1);
    await c.search.refresh();
    assert.ok((await c.search.query("two")).length > 0);
    assert.equal((await c.previews.all(file)).length, 0);
  });

  it("creates a file from an async source through createFile", async () => {
    await using c = await AsyncContainer.create(memory);
    const f = await c.createFile(Id.root, "s", { content: pieces("a", "b") });
    assert.equal(text(await c.read(f)), "ab");
  });

  it("rejects a call whose arguments cannot be read, and sends no function without a receiver", async () => {
    await using c = await AsyncContainer.create(memory);
    const f = await c.createFile(Id.root, "f");
    const options = {
      get comment(): string {
        throw new Error("unreadable");
      },
    };
    await assert.rejects(c.write(f, bytes("x"), options), /unreadable/);
    assert.equal(await c.read(f), null);
    assert.throws(() => encode(() => 1), InvalidArgumentError);
  });

  it("refuses to spawn from what is not a function, or from a closed container", async () => {
    await assert.rejects(AsyncContainer.spawn(helpers, "notAFunction"), InvalidArgumentError);
    await assert.rejects(AsyncContainer.spawn(helpers, "closedAlready", join(tempDir(), "x.amqhora")), ClosedError);
  });
});

describe("errors between threads", () => {
  it("keep their class, code, message and path", () => {
    const errors: Error[] = [
      new ClosedError(),
      new ContentChangedError(),
      new DamagedArchiveError("bad entry"),
      new UnportableNameError("clash", "/tmp/x"),
      new TooLargeForZipError("too large"),
      new SignedChangedError(),
      new InvalidArgumentError("why"),
    ];
    for (const e of errors) {
      const back = decodeError(structuredClone(encodeError(e)));
      assert.equal(back.constructor, e.constructor, e.name);
      assert.equal(back.message, e.message);
      assert.equal((back as { code?: unknown }).code, (e as { code?: unknown }).code);
    }
    // another error keeps its name, message and code
    const other = decodeError(encodeError(Object.assign(new RangeError("other"), { code: "ERR_X" })));
    assert.deepEqual([other.name, other.message, (other as { code?: unknown }).code], ["RangeError", "other", "ERR_X"]);
    const path = decodeError(encodeError(new UnportableNameError("clash", "/tmp/x"))) as UnportableNameError;
    assert.equal(path.path, "/tmp/x");
    assert.equal(decodeError(encodeError("a string")).message, "a string");
  });
});
