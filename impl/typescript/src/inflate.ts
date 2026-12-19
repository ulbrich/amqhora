// Inflating that reports where the compressed data ends: deflate (RFC 1951),
// raw or in the zlib format (RFC 1950) with its Adler-32, piece by piece.
// node:zlib has no synchronous streaming inflater, and its whole-buffer one
// accepts data after the end of the stream. This one fails where zlib fails:
// bad block types, codes that are over-subscribed or incomplete, distances
// before the start of the output, a wrong header or checksum; and on data that
// ends before the end of the stream or goes on after it.

import { DamagedArchiveError } from "./errors.ts";

/** The longest a back-reference reaches, and the history kept. */
const window = 32768;
/** The longest match. */
const maxMatch = 258;
/** The most output given at a time. */
const outStep = 64 * 1024;

const lengthBase = [
  3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
];
const lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
const distanceBase = [
  1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
  8193, 12289, 16385, 24577,
];
const distanceExtra = [
  0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
];
/** The order of the code-length code's lengths in a dynamic block header. */
const codeLengthOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

function damaged(what: string): never {
  throw new DamagedArchiveError(`damaged compressed data: ${what}`);
}

function cutOff(): never {
  throw new DamagedArchiveError("the compressed data is cut off");
}

/**
 * A canonical Huffman code as a table indexed by the next `bits` bits of
 * input (least significant first): each entry is `symbol << 4 | length`, 0
 * where no code starts with those bits.
 */
class Code {
  readonly table: Int32Array;
  readonly bits: number;

  constructor(table: Int32Array, bits: number) {
    this.table = table;
    this.bits = bits;
  }

  /**
   * The code with these lengths (0: the symbol has none). As zlib, accepts no
   * over-subscribed code, and an incomplete one only if it is a single code
   * of one bit, or has no codes at all; `complete` (the code-length code)
   * accepts no incomplete code with codes.
   */
  static of(lengths: number[], complete = false): Code {
    const count = new Array<number>(16).fill(0);
    for (const l of lengths) count[l]!++;
    let max = 15;
    while (max > 0 && count[max] === 0) max--;
    if (max === 0) return new Code(new Int32Array(2), 1); // no codes: any use fails
    let left = 1;
    for (let l = 1; l <= 15; l++) {
      left = (left << 1) - count[l]!;
      if (left < 0) damaged("over-subscribed code");
    }
    if (left > 0 && (complete || max !== 1)) damaged("incomplete code");
    const next = new Array<number>(16).fill(0);
    for (let l = 1, code = 0; l <= 15; l++) {
      code = (code + (l > 1 ? count[l - 1]! : 0)) << 1;
      next[l] = code;
    }
    const table = new Int32Array(1 << max);
    for (let symbol = 0; symbol < lengths.length; symbol++) {
      const l = lengths[symbol]!;
      if (l === 0) continue;
      const code = next[l]!++;
      let reversed = 0;
      for (let i = 0; i < l; i++) reversed |= ((code >> i) & 1) << (l - 1 - i);
      for (let i = reversed; i < table.length; i += 1 << l) table[i] = (symbol << 4) | l;
    }
    return new Code(table, max);
  }
}

let fixed: [Code, Code] | null = null;

function fixedCodes(): [Code, Code] {
  if (fixed === null) {
    const literals: number[] = [];
    for (let s = 0; s < 288; s++) literals.push(s < 144 ? 8 : s < 256 ? 9 : s < 280 ? 7 : 8);
    fixed = [Code.of(literals), Code.of(new Array<number>(32).fill(5))];
  }
  return fixed;
}

class Inflater {
  readonly #raw: boolean;
  readonly #pieces: Iterator<Uint8Array>;
  #in: Uint8Array = new Uint8Array();
  #at = 0;
  /** Bits read but not used, the next one lowest, and how many (at most 32 + 7, so a number). */
  #bits = 0;
  #count = 0;
  /** History and new output: `window` bytes of history at most, then up to `outStep` not given out, and one match. */
  readonly #out = new Uint8Array(window + outStep + maxMatch);
  #pos = 0;
  #given = 0;
  #total = 0;
  #a = 1;
  #b = 0;

  constructor(input: Iterable<Uint8Array>, raw: boolean) {
    this.#pieces = input[Symbol.iterator]();
    this.#raw = raw;
  }

  /** Moves to the next piece of input that is not empty; false at the end. */
  #more(): boolean {
    for (;;) {
      const r = this.#pieces.next();
      if (r.done === true) return false;
      if (r.value.length > 0) {
        this.#in = r.value;
        this.#at = 0;
        return true;
      }
    }
  }

  /** Reads input until n bits are buffered, or the input ends. */
  #fill(n: number): void {
    while (this.#count < n) {
      if (this.#at === this.#in.length && !this.#more()) return;
      this.#bits += this.#in[this.#at++]! * 2 ** this.#count;
      this.#count += 8;
    }
  }

  /** The next n bits (at most 24). */
  #take(n: number): number {
    if (this.#count < n) {
      this.#fill(n);
      if (this.#count < n) cutOff();
    }
    const unit = 2 ** n;
    const value = this.#bits % unit;
    this.#bits = Math.floor(this.#bits / unit);
    this.#count -= n;
    return value;
  }

  /** The next symbol of a code. */
  #symbol(code: Code): number {
    if (this.#count < code.bits) this.#fill(code.bits);
    const entry = code.table[this.#bits % 2 ** code.bits]!;
    const length = entry & 15;
    if (entry === 0 || length > this.#count) {
      // with all of its bits there, no code matches
      if (this.#count >= code.bits) damaged("invalid code");
      cutOff();
    }
    const unit = 2 ** length;
    this.#bits = Math.floor(this.#bits / unit);
    this.#count -= length;
    return entry >> 4;
  }

  /** The output not given out yet, or null; keeps the last `window` bytes as history. */
  #flush(): Uint8Array | null {
    if (this.#pos === this.#given) return null;
    const piece = this.#out.slice(this.#given, this.#pos);
    if (!this.#raw) this.#adler(piece);
    if (this.#pos > window) {
      this.#out.copyWithin(0, this.#pos - window, this.#pos);
      this.#pos = window;
    }
    this.#given = this.#pos;
    return piece;
  }

  #adler(data: Uint8Array): void {
    let a = this.#a;
    let b = this.#b;
    for (let i = 0; i < data.length;) {
      // 5552 bytes cannot overflow before the modulo (zlib's NMAX)
      const end = Math.min(i + 5552, data.length);
      for (; i < end; i++) {
        a += data[i]!;
        b += a;
      }
      a %= 65521;
      b %= 65521;
    }
    this.#a = a;
    this.#b = b;
  }

  /** Drops the bits up to the end of the current byte. */
  #align(): void {
    this.#take(this.#count & 7);
  }

  *run(): Generator<Uint8Array> {
    if (!this.#raw) {
      const cmf = this.#take(8);
      const flg = this.#take(8);
      if (((cmf << 8) | flg) % 31 !== 0) damaged("incorrect header check");
      if ((cmf & 15) !== 8) damaged("unknown compression method");
      if (cmf >> 4 > 7) damaged("invalid window size");
      if ((flg & 0x20) !== 0) damaged("needs a preset dictionary");
    }
    let last = false;
    while (!last) {
      last = this.#take(1) === 1;
      switch (this.#take(2)) {
        case 0:
          yield* this.#stored();
          break;
        case 1: {
          const [literals, distances] = fixedCodes();
          yield* this.#codes(literals, distances);
          break;
        }
        case 2: {
          const [literals, distances] = this.#dynamicCodes();
          yield* this.#codes(literals, distances);
          break;
        }
        default:
          damaged("invalid block type");
      }
    }
    const rest = this.#flush();
    if (rest !== null) yield rest;
    this.#align();
    if (!this.#raw) {
      const check = (this.#take(8) * 2 ** 24 + (this.#take(8) << 16)) | (this.#take(8) << 8) | this.#take(8);
      if (check >>> 0 !== (this.#b * 65536 + this.#a) >>> 0) damaged("incorrect data check");
    }
    if (this.#count > 0 || this.#at < this.#in.length || this.#more()) {
      throw new DamagedArchiveError("data follows the end of the compressed data");
    }
  }

  *#stored(): Generator<Uint8Array> {
    this.#align();
    const length = this.#take(16);
    if (this.#take(16) !== (length ^ 0xffff)) damaged("invalid stored block lengths");
    let left = length;
    // whole bytes still in the bit buffer first
    while (left > 0 && this.#count > 0) {
      if (this.#pos - this.#given >= outStep) yield this.#flush()!;
      this.#out[this.#pos++] = this.#take(8);
      left--;
    }
    while (left > 0) {
      if (this.#pos - this.#given >= outStep) yield this.#flush()!;
      if (this.#at === this.#in.length && !this.#more()) cutOff();
      const n = Math.min(this.#in.length - this.#at, left, this.#given + outStep - this.#pos);
      this.#out.set(this.#in.subarray(this.#at, this.#at + n), this.#pos);
      this.#at += n;
      this.#pos += n;
      left -= n;
    }
    this.#total += length;
  }

  #dynamicCodes(): [Code, Code] {
    const literals = this.#take(5) + 257;
    const distances = this.#take(5) + 1;
    const codeLengths = this.#take(4) + 4;
    if (literals > 286 || distances > 30) damaged("too many length or distance symbols");
    const lengthsOfLengths = new Array<number>(19).fill(0);
    for (let i = 0; i < codeLengths; i++) lengthsOfLengths[codeLengthOrder[i]!] = this.#take(3);
    const lengthCode = Code.of(lengthsOfLengths, true);
    const lengths = new Array<number>(literals + distances).fill(0);
    for (let i = 0; i < lengths.length;) {
      const symbol = this.#symbol(lengthCode);
      if (symbol < 16) {
        lengths[i++] = symbol;
        continue;
      }
      let value: number;
      let repeat: number;
      if (symbol === 16) {
        if (i === 0) damaged("invalid bit length repeat");
        value = lengths[i - 1]!;
        repeat = 3 + this.#take(2);
      } else {
        value = 0;
        repeat = symbol === 17 ? 3 + this.#take(3) : 11 + this.#take(7);
      }
      if (i + repeat > lengths.length) damaged("invalid bit length repeat");
      for (let k = 0; k < repeat; k++) lengths[i++] = value;
    }
    if (lengths[256] === 0) damaged("missing end-of-block code");
    return [Code.of(lengths.slice(0, literals)), Code.of(lengths.slice(literals))];
  }

  *#codes(literals: Code, distances: Code): Generator<Uint8Array> {
    const out = this.#out;
    for (;;) {
      // room for a match in the piece
      if (this.#pos - this.#given > outStep - maxMatch) yield this.#flush()!;
      const symbol = this.#symbol(literals);
      if (symbol < 256) {
        out[this.#pos++] = symbol;
        this.#total++;
        continue;
      }
      if (symbol === 256) return;
      const l = symbol - 257;
      if (l >= 29) damaged("invalid literal/length code");
      const length = lengthBase[l]! + (lengthExtra[l]! > 0 ? this.#take(lengthExtra[l]!) : 0);
      const d = this.#symbol(distances);
      if (d >= 30) damaged("invalid distance code");
      const distance = distanceBase[d]! + (distanceExtra[d]! > 0 ? this.#take(distanceExtra[d]!) : 0);
      if (distance > this.#total) damaged("invalid distance too far back");
      let from = this.#pos - distance;
      const end = this.#pos + length;
      if (distance >= length) {
        out.copyWithin(this.#pos, from, from + length);
        this.#pos = end;
      } else {
        while (this.#pos < end) out[this.#pos++] = out[from++]!;
      }
      this.#total += length;
    }
  }
}

/**
 * Inflates input (raw deflate if raw, else the zlib format) in pieces of at
 * most 64 KiB, as it is read. Throws a DamagedArchiveError for damaged data,
 * data that ends before the end of the compressed stream, and data after it.
 */
export function inflateExactly(input: Iterable<Uint8Array>, raw: boolean): Iterable<Uint8Array> {
  return new Inflater(input, raw).run();
}

/**
 * Inflates data that should give exactly size bytes, piece by piece: a
 * DamagedArchiveError as soon as the output exceeds size (a "zip bomb" stops
 * there), and at the end if it is shorter or the data is damaged.
 */
export function* inflate(input: Iterable<Uint8Array>, raw: boolean, size: number): Generator<Uint8Array> {
  let total = 0;
  for (const piece of inflateExactly(input, raw)) {
    total += piece.length;
    if (total > size) throw new DamagedArchiveError("compressed data is longer than declared");
    yield piece;
  }
  if (total !== size) throw new DamagedArchiveError("compressed data is shorter than declared");
}
