// What AsyncContainer and its worker send each other: values copied by the
// structured clone algorithm, with IDs and errors made into plain objects and
// back, and functions of the caller replaced by markers that call back.

import {
  AmqhoraError,
  ClosedError,
  ContentChangedError,
  DamagedArchiveError,
  type ErrorCode,
  InvalidArgumentError,
  TooLargeForZipError,
  UnportableNameError,
} from "./errors.ts";
import { Id } from "./id.ts";
import { SignedChangedError } from "./signatures.ts";

const idTag = "__amqhoraId";
const callbackTag = "__amqhoraCallback";
const streamTag = "__amqhoraStream";

/** An error as it crosses between the threads. */
export interface WireError {
  name: string;
  message: string;
  code?: unknown;
  /** node:sqlite's extended result code and its text, for an error of SQLite. */
  errcode?: number;
  errstr?: string;
  path?: string;
  stack?: string;
}

/** A value made ready to send: IDs as tagged hex, functions through `onFunction`, async sources through `onStream`. */
export function encode(
  v: unknown,
  onFunction: (f: (...args: unknown[]) => unknown) => number = () => {
    throw new InvalidArgumentError("a function cannot be sent to the container's worker");
  },
  onStream?: (s: AsyncIterable<Uint8Array> | Iterable<Uint8Array>) => number,
): unknown {
  const walk = (x: unknown): unknown => {
    if (x instanceof Id) return { [idTag]: x.hex };
    if (typeof x === "function") return { [callbackTag]: onFunction(x as (...args: unknown[]) => unknown) };
    if (x === null || typeof x !== "object" || ArrayBuffer.isView(x) || x instanceof ArrayBuffer) return x;
    if (Array.isArray(x)) return x.map(walk);
    if (x instanceof Map) return new Map([...x].map(([k, val]) => [walk(k), walk(val)]));
    if (x instanceof Error) return encodeError(x);
    if (onStream !== undefined && isSource(x)) return { [streamTag]: onStream(x) };
    const out: Record<string, unknown> = {};
    for (const [k, val] of Object.entries(x)) out[k] = walk(val);
    return out;
  };
  return walk(v);
}

function isSource(x: object): x is AsyncIterable<Uint8Array> | Iterable<Uint8Array> {
  const o = x as { [Symbol.asyncIterator]?: unknown; [Symbol.iterator]?: unknown };
  return typeof o[Symbol.asyncIterator] === "function" || typeof o[Symbol.iterator] === "function";
}

/** The value encode made, with callback and stream markers turned into what the receiver supplies. */
export function decode(
  v: unknown,
  onCallback: (n: number) => unknown = () => {
    throw new Error("internal error: unexpected callback");
  },
  onStream: (n: number) => unknown = () => {
    throw new Error("internal error: unexpected stream");
  },
): unknown {
  const walk = (x: unknown): unknown => {
    if (x === null || typeof x !== "object" || ArrayBuffer.isView(x) || x instanceof ArrayBuffer) return x;
    if (Array.isArray(x)) return x.map(walk);
    if (x instanceof Map) return new Map([...x].map(([k, val]) => [walk(k), walk(val)]));
    const o = x as Record<string, unknown>;
    if (typeof o[idTag] === "string") return Id.parse(o[idTag]);
    if (typeof o[callbackTag] === "number") return onCallback(o[callbackTag]);
    if (typeof o[streamTag] === "number") return onStream(o[streamTag]);
    const out: Record<string, unknown> = {};
    for (const [k, val] of Object.entries(o)) out[k] = walk(val);
    return out;
  };
  return walk(v);
}

export function encodeError(e: unknown): WireError {
  if (!(e instanceof Error)) return { name: "Error", message: String(e) };
  const w: WireError = { name: e.name, message: e.message };
  if (e.stack !== undefined) w.stack = e.stack;
  const code = (e as { code?: unknown }).code;
  if (code !== undefined) w.code = code;
  const { errcode, errstr } = e as { errcode?: unknown; errstr?: unknown };
  if (typeof errcode === "number") w.errcode = errcode;
  if (typeof errstr === "string") w.errstr = errstr;
  if (e instanceof UnportableNameError) w.path = e.path;
  return w;
}

/** The error of the other thread as the same class, with the same code and message. */
export function decodeError(w: WireError): Error {
  let e: Error;
  switch (w.name) {
    case "AmqhoraError":
      e = new AmqhoraError(w.code as ErrorCode, "");
      break;
    case "InvalidArgumentError":
      e = new InvalidArgumentError(w.message);
      break;
    case "ClosedError":
      e = new ClosedError();
      break;
    case "ContentChangedError":
      e = new ContentChangedError();
      break;
    case "DamagedArchiveError":
      e = new DamagedArchiveError(w.message);
      break;
    case "UnportableNameError":
      e = new UnportableNameError(w.message, w.path ?? "");
      break;
    case "TooLargeForZipError":
      e = new TooLargeForZipError(w.message);
      break;
    case "SignedChangedError":
      e = new SignedChangedError();
      break;
    default:
      e = new Error(w.message);
      e.name = w.name;
      if (w.code !== undefined) (e as { code?: unknown }).code = w.code;
      if (w.errcode !== undefined) (e as { errcode?: number }).errcode = w.errcode;
      if (w.errstr !== undefined) (e as { errstr?: string }).errstr = w.errstr;
  }
  e.message = w.message;
  if (w.stack !== undefined) e.stack = w.stack;
  return e;
}
