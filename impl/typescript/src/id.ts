import { randomFillSync } from "node:crypto";
import { InvalidArgumentError } from "./errors.ts";

const hexPattern = /^[0-9a-fA-F]{32}$/;

/**
 * The ID of a node, version, signature or key wrapping: 16 bytes, a UUIDv7
 * (RFC 9562) unless it is the root's, the nil UUID. Compare with `equals`.
 */
export class Id {
  /** The root's ID, the nil UUID. */
  static readonly root = new Id(new Uint8Array(16));

  readonly #bytes: Uint8Array;

  private constructor(bytes: Uint8Array) {
    this.#bytes = bytes;
  }

  /** The ID of 16 bytes; they are copied. */
  static fromBytes(bytes: Uint8Array): Id {
    if (bytes.length !== 16) throw new InvalidArgumentError(`an ID has 16 bytes, not ${bytes.length}`);
    return new Id(Uint8Array.from(bytes));
  }

  /** Parses 32 hex digits, or a UUID with its dashes (8-4-4-4-12), in either case. */
  static parse(text: string): Id {
    let hex = text;
    if (text.length === 36 && text[8] === "-" && text[13] === "-" && text[18] === "-" && text[23] === "-") {
      hex = text.slice(0, 8) + text.slice(9, 13) + text.slice(14, 18) + text.slice(19, 23) + text.slice(24);
    }
    if (!hexPattern.test(hex)) throw new InvalidArgumentError(`not an ID: ${JSON.stringify(text)}`);
    return new Id(Uint8Array.from(Buffer.from(hex, "hex")));
  }

  /** A copy of the 16 bytes. */
  get bytes(): Uint8Array {
    return Uint8Array.from(this.#bytes);
  }

  /** The bytes without copying, for the library's own use. */
  get raw(): Uint8Array {
    return this.#bytes;
  }

  /** 32 lowercase hex digits. */
  get hex(): string {
    return Buffer.from(this.#bytes).toString("hex");
  }

  get isRoot(): boolean {
    return this.#bytes.every((b) => b === 0);
  }

  equals(other: Id | null | undefined): boolean {
    return other != null && Buffer.compare(this.#bytes, other.#bytes) === 0;
  }

  /** Byte order, the order of the dump and of the format's rules. */
  compare(other: Id): number {
    return Buffer.compare(this.#bytes, other.#bytes);
  }

  /** The UUID form: 8-4-4-4-12 lowercase hex digits. */
  toString(): string {
    const h = this.hex;
    return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
  }

  toJSON(): string {
    return this.toString();
  }

  /** The UUIDv7 after this one: one more in the random bits, carrying into the time; version and variant stay. */
  next(): Id {
    const id = Uint8Array.from(this.#bytes);
    for (let i = 15; i >= 0; i--) {
      const free = i === 6 ? 0x0f : i === 8 ? 0x3f : 0xff;
      if ((id[i]! & free) !== free) {
        id[i] = (id[i]! & ~free) | ((id[i]! & free) + 1);
        return new Id(id);
      }
      id[i] = id[i]! & ~free;
    }
    return new Id(id);
  }
}

/** A new UUIDv7 for the time `ms`: 48 bits of milliseconds, the version, the variant and random bits. */
export function uuidv7(ms: number): Id {
  const id = new Uint8Array(16);
  randomFillSync(id, 6);
  let t = BigInt(Math.trunc(ms)) & 0xffffffffffffn;
  for (let i = 5; i >= 0; i--) {
    id[i] = Number(t & 0xffn);
    t >>= 8n;
  }
  id[6] = 0x70 | (id[6]! & 0x0f);
  id[8] = 0x80 | (id[8]! & 0x3f);
  return Id.fromBytes(id);
}
