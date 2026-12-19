// The worker thread of an AsyncContainer: it owns one Container and runs the
// calls the AsyncContainer sends, one at a time in the order they arrive. A
// synchronous call runs to its end before the next starts; a streamed write
// gives way while it waits for the next piece of its source.

import { MessagePort, parentPort, receiveMessageOnPort, workerData } from "node:worker_threads";
import { Container, coreOf } from "./container.ts";
import { ContentReader } from "./content.ts";
import { ClosedError, InvalidArgumentError } from "./errors.ts";
import { decode, decodeError, encode, encodeError, type WireError } from "./wire.ts";

/** What the AsyncContainer gives its worker. */
export interface WorkerStart {
  how: "open" | "create" | "spawn";
  path?: string;
  options?: unknown;
  module?: string;
  exportName?: string;
  args?: unknown[];
  /** One Int32: set to 1 when the reply to a callback waits on `replies`. */
  flag: SharedArrayBuffer;
  replies: MessagePort;
}

/** A message from the AsyncContainer. */
export type ToWorker =
  | { t: "call"; id: number; path: string[]; args: unknown[] }
  | { t: "run"; id: number; module: string; exportName: string; args: unknown[] }
  | { t: "chunk"; stream: number; value?: Uint8Array; done?: boolean; error?: WireError };

/** A message to the AsyncContainer. */
export type FromWorker =
  | { t: "ready"; info: unknown; path: string | null; readOnly: boolean; fullSync: boolean }
  | { t: "failed"; error: WireError }
  | { t: "result"; id: number; value: unknown; transfer?: boolean }
  | { t: "error"; id: number; error: WireError }
  | { t: "pull"; stream: number }
  | { t: "callback"; n: number; args: unknown[] };

const start = workerData as WorkerStart;
const port = parentPort!;
const flag = new Int32Array(start.flag);
const readers = new Map<number, ContentReader>();
const pulls = new Map<number, (m: ToWorker & { t: "chunk" }) => void>();
let lastReader = 0;
let container: Container;

function post(m: FromWorker): void {
  port.postMessage(m);
}

/** A function of the caller: calling it blocks this thread until the caller's answer arrives. */
function callback(n: number): (...args: unknown[]) => unknown {
  return (...args: unknown[]) => {
    Atomics.store(flag, 0, 0);
    post({ t: "callback", n, args: encode(args) as unknown[] });
    Atomics.wait(flag, 0, 0);
    const reply = receiveMessageOnPort(start.replies)?.message as { value?: unknown; error?: WireError } | undefined;
    if (reply === undefined) throw new Error("internal error: no answer of a callback");
    if (reply.error !== undefined) throw decodeError(reply.error);
    return decode(reply.value);
  };
}

/** An async source of the caller, pulled piece by piece. */
async function* source(n: number): AsyncGenerator<Uint8Array> {
  for (;;) {
    const m = await new Promise<ToWorker & { t: "chunk" }>((resolve) => {
      pulls.set(n, resolve);
      post({ t: "pull", stream: n });
    });
    if (m.error !== undefined) throw decodeError(m.error);
    if (m.done === true) return;
    yield m.value!;
  }
}

function argsOf(args: unknown[]): unknown[] {
  return decode(args, callback, (n) => source(n)) as unknown[];
}

/** The member at path of the container or one of its groups. */
function invoke(path: string[], args: unknown[]): unknown {
  if (path[0] === "$reader") {
    const id = args[0] as number;
    const r = readers.get(id);
    if (path[1] === "close") {
      r?.close();
      readers.delete(id);
      return undefined;
    }
    if (r === undefined) throw new Error("the reader is closed");
    const chunk = r.nextChunk();
    if (chunk === null) readers.delete(id);
    return chunk;
  }
  let target: unknown = container;
  for (const name of path.slice(0, -1)) target = (target as Record<string, unknown>)[name];
  const name = path.at(-1)!;
  if (name === "constructor" || name === "__proto__" || typeof target !== "object" || target === null) {
    throw new InvalidArgumentError(`no operation ${path.join(".")}`);
  }
  const member = (target as Record<string, unknown>)[name];
  if (typeof member !== "function") return member;
  return (member as (...a: unknown[]) => unknown).apply(target, argsOf(args));
}

function reply(id: number, value: unknown): void {
  if (value instanceof ContentReader) {
    const rid = ++lastReader;
    readers.set(rid, value);
    post({ t: "result", id, value: { reader: rid, contentSize: value.contentSize, length: value.length } });
    return;
  }
  post({ t: "result", id, value: encode(value) });
}

async function handle(m: ToWorker): Promise<void> {
  if (m.t === "chunk") {
    const resolve = pulls.get(m.stream);
    pulls.delete(m.stream);
    resolve?.(m);
    return;
  }
  try {
    let value: unknown;
    if (m.t === "run") {
      const mod = (await import(m.module)) as Record<string, unknown>;
      const f = mod[m.exportName];
      if (typeof f !== "function") throw new InvalidArgumentError(`${m.module} exports no function ${m.exportName}`);
      value = await (f as (...a: unknown[]) => unknown)(container, ...argsOf(m.args));
    } else {
      value = await invoke(m.path, m.args);
    }
    reply(m.id, value);
    if (m.t === "call" && m.path.length === 1 && m.path[0] === "close") {
      port.close();
      start.replies.close();
    }
  } catch (e) {
    post({ t: "error", id: m.id, error: encodeError(e) });
  }
}

async function main(): Promise<void> {
  try {
    if (start.how === "spawn") {
      const mod = (await import(start.module!)) as Record<string, unknown>;
      const f = mod[start.exportName!];
      if (typeof f !== "function") {
        throw new InvalidArgumentError(`${start.module} exports no function ${start.exportName}`);
      }
      const c = await (f as (...a: unknown[]) => unknown)(...(decode(start.args ?? []) as unknown[]));
      if (!(c instanceof Container)) throw new InvalidArgumentError(`${start.exportName} returned no Container`);
      container = c;
    } else {
      const options = decode(start.options ?? {}) as object;
      container = start.how === "open" ? Container.open(start.path!, options) : Container.create(start.path!, options);
    }
  } catch (e) {
    post({ t: "failed", error: encodeError(e) });
    port.close();
    start.replies.close();
    return;
  }
  if (container.isClosed) {
    post({ t: "failed", error: encodeError(new ClosedError()) });
    return;
  }
  const core = coreOf(container);
  post({
    t: "ready",
    info: encode(container.info),
    path: core.path,
    readOnly: core.readOnly,
    fullSync: core.fullSync,
  });
  port.on("message", (m: ToWorker) => void handle(m));
}

void main();
