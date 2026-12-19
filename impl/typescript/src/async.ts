// AsyncContainer: a container owned by a worker thread of its own, with the
// operations of Container as promises.

import type { DatabaseSync } from "node:sqlite";
import { MessageChannel, type MessagePort, Worker } from "node:worker_threads";
import type {
  Container,
  Encryption,
  Extensions,
  FileOptions,
  FolderOptions,
  Maintenance,
  NodeProperties,
  Previews,
  Properties,
  Search,
  Signatures,
  Trash,
} from "./container.ts";
import type { ReadOptions, VersionOptions, WriteOptions } from "./content.ts";
import type { ContainerInfo, Node, Version } from "./core.ts";
import { ClosedError, InvalidArgumentError } from "./errors.ts";
import type { ArchiveFormat, ImportOptions } from "./exchange.ts";
import { Id } from "./id.ts";
import { type AppConnectionOptions, type CreateOptions, type OpenOptions, openAppConnection } from "./open.ts";
import { decode, decodeError, encode, encodeError } from "./wire.ts";
import type { FromWorker, ToWorker, WorkerStart } from "./worker.ts";

/**
 * A group of a container (`trash`, `properties`, …) on its worker: every
 * method returns a promise, and a getter such as `isUnlocked` becomes a
 * method.
 */
export type AsyncGroup<T> = {
  [K in keyof T]: T[K] extends (...args: infer A) => infer R
    ? (...args: A) => Promise<Awaited<R>>
    : () => Promise<T[K]>;
};

/** A Signer for an AsyncContainer: its `sign` runs on the calling thread and may be async (a card, a remote service). */
export interface AsyncSigner {
  readonly publicKey: Uint8Array;
  sign(message: Uint8Array): Uint8Array | Promise<Uint8Array>;
}

/** The signatures group of an AsyncContainer: as AsyncGroup<Signatures>, with signers that may be async. */
export type AsyncSignatures = Omit<AsyncGroup<Signatures>, "signVersion" | "signContainer"> & {
  signVersion(file: Id, version: Id, key: AsyncSigner, signer?: string): Promise<Id>;
  signContainer(key: AsyncSigner, signer?: string): Promise<Id>;
};

const workerUrl = new URL(`./worker.${import.meta.url.endsWith(".ts") ? "ts" : "js"}`, import.meta.url);

interface Pending {
  resolve(v: unknown): void;
  reject(e: unknown): void;
  /** The functions and sources of the call's arguments, by number. */
  callbacks: Map<number, (...args: unknown[]) => unknown>;
  streams: Map<number, AsyncIterator<Uint8Array> | Iterator<Uint8Array>>;
}

/**
 * A container owned by a worker thread of its own: the operations of
 * Container and its groups, as promises. Container is synchronous: every
 * call does its file I/O, hashing and encryption on the calling thread, and
 * a large read, a write, an import or unlocking with a password (Argon2id)
 * blocks the event loop meanwhile. AsyncContainer runs the container on a
 * worker thread; the calling thread only waits. Each call is one message
 * there and one back, so batch many small reads into one `run`.
 *
 * Calls start in the order they are made, each in its own transaction as on
 * Container. A synchronous call runs to its end before the next starts; a
 * streamed write (`writeFrom`, `createFileFrom`, `write` or `createFile` with
 * an async source) gives way while it waits for its source, and later calls
 * run in between. Arguments and results are copied between the threads.
 * A failure comes back as the same class: an AmqhoraError with the same
 * code, an InvalidArgumentError, a ClosedError, SQLite's error (an Error
 * with node:sqlite's `code`, `errcode` and `errstr`). A function
 * in the arguments (a Signer's `sign`, `mediaTypeOf` of an import) runs on
 * the calling thread, and may return a promise; the worker waits for it.
 * The `transaction` option of a write needs the container on the same
 * thread: use `run` with a module of your own.
 *
 * The worker keeps the process alive only while a call runs; close the
 * container when done.
 */
export class AsyncContainer {
  /** What the format records about the container; read when it was opened. */
  readonly info: ContainerInfo;
  /** Whether the container was opened with `readOnly`. */
  readonly isReadOnly: boolean;
  readonly #worker: Worker;
  readonly #replies: MessagePort;
  readonly #flag: Int32Array;
  readonly #path: string | null;
  readonly #fullSync: boolean;
  readonly #pending = new Map<number, Pending>();
  #last = 0;
  /** Numbers of the functions and sources of calls, unique in the container. */
  #handles = 0;
  /** Set while a function of a call runs for the worker, which waits: a call then would never be answered. */
  #inCallback = 0;
  #closing: Promise<void> | null = null;
  #gone: Error | null = null;

  private constructor(worker: Worker, replies: MessagePort, flag: Int32Array, ready: FromWorker & { t: "ready" }) {
    this.#worker = worker;
    this.#replies = replies;
    this.#flag = flag;
    this.info = decode(ready.info) as ContainerInfo;
    this.isReadOnly = ready.readOnly;
    this.#path = ready.path;
    this.#fullSync = ready.fullSync;
    worker.on("message", (m: FromWorker) => this.#receive(m));
    worker.on("error", (e: Error) => this.#end(e));
    worker.on("exit", () => this.#end(new ClosedError()));
    worker.unref();
  }

  /** Container.open on a worker thread of its own. */
  static open(path: string, options: OpenOptions = {}): Promise<AsyncContainer> {
    return AsyncContainer.#start({ how: "open", path, options: encode(options) });
  }

  /** Container.create on a worker thread of its own. */
  static create(path: string, options: CreateOptions = {}): Promise<AsyncContainer> {
    return AsyncContainer.#start({ how: "create", path, options: encode(options) });
  }

  /**
   * Starts a worker that imports `module` (a URL or an absolute path, as
   * `import()` takes it) and calls its export `exportName` with `args`; the
   * Container it returns is owned by the worker until close. The function
   * may create the container with sources of its own (amqhora/testing). An
   * error of it is the error of this call, and the worker ends.
   */
  static spawn(module: string | URL, exportName = "default", ...args: unknown[]): Promise<AsyncContainer> {
    return AsyncContainer.#start({ how: "spawn", module: String(module), exportName, args: encode(args) as unknown[] });
  }

  static async #start(start: Omit<WorkerStart, "flag" | "replies">): Promise<AsyncContainer> {
    const flag = new SharedArrayBuffer(4);
    const { port1, port2 } = new MessageChannel();
    const data: WorkerStart = { ...start, flag, replies: port2 };
    const worker = new Worker(workerUrl, { workerData: data, transferList: [port2] });
    const listeners: [string, (...a: any[]) => void][] = [];
    const first = await new Promise<FromWorker>((resolve, reject) => {
      listeners.push(
        ["message", resolve],
        ["error", reject],
        ["exit", () => reject(new Error("the container's worker ended"))],
      );
      for (const [event, f] of listeners) worker.on(event, f);
    });
    for (const [event, f] of listeners) worker.off(event, f);
    if (first.t !== "ready") {
      port1.close();
      await worker.terminate();
      throw first.t === "failed" ? decodeError(first.error) : new Error("internal error: unexpected message");
    }
    return new AsyncContainer(worker, port1, new Int32Array(flag), first);
  }

  get isClosed(): boolean {
    return this.#closing !== null || this.#gone !== null;
  }

  /**
   * Closes the container and ends its worker. Calls made before it finish
   * first, except a streamed write still reading its source, which fails
   * with a ClosedError and changes nothing. Calls made after it fail with a
   * ClosedError. Calling it again returns the same promise.
   */
  close(): Promise<void> {
    if (this.#closing === null) {
      if (this.#gone !== null) return Promise.resolve();
      this.#closing = this.#send(["close"], [], true).then(
        () => undefined,
        (e: unknown) => {
          if (!(e instanceof ClosedError)) throw e;
        },
      );
    }
    return this.#closing;
  }

  async [Symbol.asyncDispose](): Promise<void> {
    await this.close();
  }

  /**
   * Imports `module` on the worker and calls its export `exportName` with
   * the container and `args`, returning its result: several reads in one
   * readTransaction, a write with the `transaction` option, merging, or
   * anything this class does not offer. The function runs on the worker's
   * thread, so it can use only what it imports; its arguments and result
   * are copied.
   */
  run<T = unknown>(module: string | URL, exportName: string, ...args: unknown[]): Promise<T> {
    return this.#request({ t: "run", id: 0, module: String(module), exportName, args: [] }, args) as Promise<T>;
  }

  /**
   * Container.openAppConnection, opened on the calling thread: a connection
   * cannot move between threads. The worker only says which file to open.
   */
  openAppConnection(options: AppConnectionOptions = {}): DatabaseSync {
    if (this.isClosed) throw new ClosedError();
    return openAppConnection({ path: this.#path, readOnly: this.isReadOnly, fullSync: this.#fullSync }, options);
  }

  // ---------------------------------------------------------------------------
  // Groups

  get trash(): AsyncGroup<Trash> {
    return this.#group("trash");
  }
  get properties(): AsyncGroup<Properties> {
    return this.#group("properties");
  }
  get nodeProperties(): AsyncGroup<NodeProperties> {
    return this.#group("nodeProperties");
  }
  get extensions(): AsyncGroup<Extensions> {
    return this.#group("extensions");
  }
  get search(): AsyncGroup<Search> {
    return this.#group("search");
  }
  get previews(): AsyncGroup<Previews> {
    return this.#group("previews");
  }
  get encryption(): AsyncGroup<Encryption> {
    return this.#group("encryption");
  }
  get signatures(): AsyncSignatures {
    return this.#group("signatures");
  }
  get maintenance(): AsyncGroup<Maintenance> {
    return this.#group("maintenance");
  }

  // ---------------------------------------------------------------------------
  // The tree

  root(): Promise<Node> {
    return this.#call(["root"]);
  }
  node(id: Id): Promise<Node> {
    return this.#call(["node"], id);
  }
  children(parent: Id, options: { includeDeleted?: boolean } = {}): Promise<Node[]> {
    return this.#call(["children"], parent, options);
  }
  nodeAt(path: string): Promise<Node> {
    return this.#call(["nodeAt"], path);
  }
  pathOf(id: Id): Promise<string> {
    return this.#call(["pathOf"], id);
  }
  role(id: Id): Promise<string | null> {
    return this.#call(["role"], id);
  }
  createFolder(parent: Id, name: string, options: FolderOptions = {}): Promise<Id> {
    return this.#call(["createFolder"], parent, name, options);
  }
  /** Container.createFile; content from a source of pieces, also an async one, is streamed as by createFileFrom. */
  async createFile(
    parent: Id,
    name: string,
    options: Omit<FileOptions, "content"> & {
      content?: Uint8Array | Iterable<Uint8Array> | AsyncIterable<Uint8Array>;
    } = {},
  ): Promise<Id> {
    noCallback(options);
    const { content, ...rest } = options;
    if (content === undefined || content instanceof Uint8Array)
      return this.#call(["createFile"], parent, name, options);
    return this.createFileFrom(parent, name, content, rest);
  }
  rename(id: Id, name: string): Promise<void> {
    return this.#call(["rename"], id, name);
  }
  move(id: Id, into: Id): Promise<void> {
    return this.#call(["move"], id, into);
  }
  moveAs(id: Id, into: Id, name: string): Promise<void> {
    return this.#call(["moveAs"], id, into, name);
  }
  setDeletable(id: Id, deletable: boolean): Promise<void> {
    return this.#call(["setDeletable"], id, deletable);
  }
  setWritable(id: Id, writable: boolean): Promise<void> {
    return this.#call(["setWritable"], id, writable);
  }
  copy(id: Id, into: Id, name?: string): Promise<Id> {
    return this.#call(["copy"], id, into, name);
  }

  // ---------------------------------------------------------------------------
  // Content and versions

  /** Container.write; content from a source of pieces, also an async one, is streamed as by writeFrom. */
  async write(
    file: Id,
    content: Uint8Array | Iterable<Uint8Array> | AsyncIterable<Uint8Array>,
    options: WriteOptions = {},
  ): Promise<Id> {
    noCallback(options);
    if (content instanceof Uint8Array) return this.#call(["write"], file, content, options);
    return this.writeFrom(file, content, options);
  }
  /** Container.writeFrom: the source is read on the calling thread, piece by piece as the worker asks for it. */
  async writeFrom(
    file: Id,
    source: AsyncIterable<Uint8Array> | Iterable<Uint8Array>,
    options: WriteOptions = {},
  ): Promise<Id> {
    noCallback(options);
    return this.#call(["writeFrom"], file, source, options);
  }
  /** Container.createFileFrom, with the source read as by writeFrom. */
  async createFileFrom(
    parent: Id,
    name: string,
    source: AsyncIterable<Uint8Array> | Iterable<Uint8Array>,
    options: Omit<FileOptions, "content"> = {},
  ): Promise<Id> {
    noCallback(options);
    return this.#call(["createFileFrom"], parent, name, source, options);
  }
  read(file: Id): Promise<Uint8Array | null> {
    return this.#call(["read"], file);
  }
  readVersion(file: Id, version: Id): Promise<Uint8Array> {
    return this.#call(["readVersion"], file, version);
  }
  /**
   * The content of a version chunk by chunk, as Container.openReader reads
   * it, one message per chunk; `Readable.from` makes it a Node stream. The
   * checks run when the first chunk is asked for. Stopping early (`break`)
   * closes the reader on the worker.
   */
  async *openRead(file: Id, options: ReadOptions = {}): AsyncGenerator<Uint8Array, void, undefined> {
    const r = await this.#call<{ reader: number }>(["openReader"], file, options);
    let done = false;
    try {
      for (;;) {
        const chunk = await this.#call<Uint8Array | null>(["$reader", "next"], r.reader);
        if (chunk === null) {
          done = true;
          return;
        }
        yield chunk;
      }
    } finally {
      if (!done && !this.isClosed) await this.#call(["$reader", "close"], r.reader).catch(() => undefined);
    }
  }
  version(id: Id): Promise<Version> {
    return this.#call(["version"], id);
  }
  versions(file: Id): Promise<Version[]> {
    return this.#call(["versions"], file);
  }
  setHead(file: Id, version: Id): Promise<void> {
    return this.#call(["setHead"], file, version);
  }
  revert(file: Id, version: Id, options: Omit<VersionOptions, "mediaType"> = {}): Promise<Id> {
    return this.#call(["revert"], file, version, options);
  }
  setKeepCopies(file: Id, copies: number | bigint | null): Promise<void> {
    return this.#call(["setKeepCopies"], file, copies);
  }

  // ---------------------------------------------------------------------------
  // Exchange

  exportTo(path: string, format: ArchiveFormat, from: Id = Id.root): Promise<number> {
    return this.#call(["exportTo"], path, format, from);
  }
  /** Container.importFrom; `mediaTypeOf` runs on the calling thread. */
  importFrom(path: string, format: ArchiveFormat, options: ImportOptions = {}): Promise<number> {
    return this.#call(["importFrom"], path, format, options);
  }

  // ---------------------------------------------------------------------------
  // Messages

  #group<T>(name: string): AsyncGroup<T> {
    return new Proxy({} as AsyncGroup<T>, {
      get: (_, member) =>
        typeof member === "string" && member !== "then"
          ? (...args: unknown[]) => this.#call([name, member], ...args)
          : undefined,
    });
  }

  #call<T>(path: string[], ...args: unknown[]): Promise<T> {
    return this.#send(path, args, false) as Promise<T>;
  }

  #send(path: string[], args: unknown[], closing: boolean): Promise<unknown> {
    if ((this.#closing !== null && !closing) || this.#gone !== null) return Promise.reject(new ClosedError());
    return this.#request({ t: "call", id: 0, path, args: [] }, args);
  }

  #request(m: ToWorker & { t: "call" | "run" }, args: unknown[]): Promise<unknown> {
    if (this.#gone !== null || (this.#closing !== null && m.t === "run")) return Promise.reject(new ClosedError());
    if (this.#inCallback > 0) {
      return Promise.reject(new InvalidArgumentError("a function of a call must not call its container"));
    }
    const id = ++this.#last;
    const callbacks = new Map<number, (...a: unknown[]) => unknown>();
    const streams = new Map<number, AsyncIterator<Uint8Array> | Iterator<Uint8Array>>();
    let encoded: unknown[];
    try {
      encoded = encode(
        args,
        (f) => {
          const n = ++this.#handles;
          callbacks.set(n, f);
          return n;
        },
        (s) => {
          const n = ++this.#handles;
          const a = s as AsyncIterable<Uint8Array>;
          streams.set(
            n,
            typeof a[Symbol.asyncIterator] === "function"
              ? a[Symbol.asyncIterator]()
              : (s as Iterable<Uint8Array>)[Symbol.iterator](),
          );
          return n;
        },
      ) as unknown[];
    } catch (e) {
      return Promise.reject(e);
    }
    return new Promise((resolve, reject) => {
      this.#pending.set(id, { resolve, reject, callbacks, streams });
      if (this.#pending.size === 1) this.#worker.ref();
      this.#worker.postMessage({ ...m, id, args: encoded } satisfies ToWorker);
    });
  }

  #settle(id: number): Pending | undefined {
    const p = this.#pending.get(id);
    this.#pending.delete(id);
    if (p !== undefined) {
      for (const it of p.streams.values()) void Promise.resolve(it.return?.()).catch(() => undefined);
    }
    if (this.#pending.size === 0 && this.#gone === null) this.#worker.unref();
    return p;
  }

  #receive(m: FromWorker): void {
    switch (m.t) {
      case "result":
        this.#settle(m.id)?.resolve(decode(m.value));
        return;
      case "error":
        this.#settle(m.id)?.reject(decodeError(m.error));
        return;
      case "pull":
        void this.#pull(m.stream);
        return;
      case "callback":
        void this.#callback(m.n, m.args);
        return;
      default:
        return;
    }
  }

  #findStream(n: number): AsyncIterator<Uint8Array> | Iterator<Uint8Array> | undefined {
    for (const p of this.#pending.values()) {
      const s = p.streams.get(n);
      if (s !== undefined) return s;
    }
    return undefined;
  }

  async #pull(n: number): Promise<void> {
    const it = this.#findStream(n);
    let m: ToWorker;
    try {
      if (it === undefined) throw new Error("internal error: unknown source");
      const r = await it.next();
      if (r.done === true) m = { t: "chunk", stream: n, done: true };
      else if (!(r.value instanceof Uint8Array))
        throw new InvalidArgumentError("a piece of content is not a Uint8Array");
      else m = { t: "chunk", stream: n, value: r.value };
    } catch (e) {
      m = { t: "chunk", stream: n, error: encodeError(e) };
    }
    if (this.#gone === null) this.#worker.postMessage(m);
  }

  /** Runs a function of a call's arguments for the worker, which waits for the answer. */
  async #callback(n: number, args: unknown[]): Promise<void> {
    let answer: { value?: unknown; error?: ReturnType<typeof encodeError> };
    try {
      // the call whose function it is: the only call that runs a callback is the one the worker runs now
      const f = [...this.#pending.values()].map((p) => p.callbacks.get(n)).find((g) => g !== undefined);
      if (f === undefined) throw new Error("internal error: unknown callback");
      this.#inCallback++;
      try {
        answer = { value: encode(await f(...(decode(args) as unknown[]))) };
      } finally {
        this.#inCallback--;
      }
    } catch (e) {
      answer = { error: encodeError(e) };
    }
    this.#replies.postMessage(answer);
    Atomics.store(this.#flag, 0, 1);
    Atomics.notify(this.#flag, 0);
  }

  #end(e: Error): void {
    if (this.#gone !== null) return;
    this.#gone = e;
    this.#replies.close();
    for (const id of [...this.#pending.keys()]) this.#settle(id)?.reject(e);
  }
}

/** The write callback needs the container on its own thread. */
function noCallback(options: { transaction?: unknown }): void {
  if (options.transaction !== undefined) {
    throw new InvalidArgumentError("an AsyncContainer runs no write callback; use run() with a module of your own");
  }
}

export type { Container };
