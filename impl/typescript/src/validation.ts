// Limits and valid values of the format (SPECIFICATION 2.2, 2.3, R13). Lengths
// are in bytes of UTF-8.

export const maxNameBytes = 255;
export const maxMediaTypeBytes = 255;
export const maxCommentBytes = 64 << 10;
export const maxCreatedByBytes = 1 << 10;
export const maxPropertyKeyBytes = 255;
export const maxPropertyValueBytes = 64 << 10;
export const maxVersionBytes = 255;
/** The deepest a node may be: the root has depth 0, a node in the root 1. */
export const maxDepth = 255;

/** The number of UTF-8 bytes of a well-formed string. */
export function utf8Length(s: string): number {
  return Buffer.byteLength(s, "utf8");
}

/** UTF-8 bytes of a string. */
export function utf8(s: string): Uint8Array {
  return Buffer.from(s, "utf8");
}

/**
 * Whether a name is allowed: 1 to 255 bytes of UTF-8, not "." or "..", no
 * "/", no C0 control characters or DEL (SPECIFICATION 2.2). Names are stored
 * and compared exactly as given; pass them in Unicode NFC.
 */
export function isValidName(name: string): boolean {
  if (typeof name !== "string" || name === "" || name === "." || name === ".." || !name.isWellFormed()) return false;
  if (utf8Length(name) > maxNameBytes) return false;
  for (let i = 0; i < name.length; i++) {
    const c = name.charCodeAt(i);
    if (c === 0x2f || c < 0x20 || c === 0x7f) return false;
  }
  return true;
}

const mediaTypeChars = "!#$&^_.+-";

function isAlnum(c: number): boolean {
  return (c >= 0x61 && c <= 0x7a) || (c >= 0x41 && c <= 0x5a) || (c >= 0x30 && c <= 0x39);
}

function mediaTypeName(s: string): boolean {
  if (s === "" || !isAlnum(s.charCodeAt(0))) return false;
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    if (!isAlnum(c) && !mediaTypeChars.includes(s[i]!)) return false;
  }
  return true;
}

/**
 * Whether `s` is "type/subtype", optionally followed by ";" and parameters in
 * printable ASCII, at most 255 bytes (RFC 6838).
 */
export function isValidMediaType(s: string): boolean {
  if (typeof s !== "string" || !s.isWellFormed() || utf8Length(s) > maxMediaTypeBytes) return false;
  const semi = s.indexOf(";");
  const main = semi < 0 ? s : s.slice(0, semi);
  const params = semi < 0 ? "" : s.slice(semi + 1);
  const slash = main.indexOf("/");
  if (slash < 0 || !mediaTypeName(main.slice(0, slash)) || !mediaTypeName(main.slice(slash + 1))) return false;
  for (let i = 0; i < params.length; i++) {
    const c = params.charCodeAt(i);
    if (c < 0x20 || c > 0x7e) return false;
  }
  return true;
}

/** Compares two strings by the bytes of their UTF-8 form, as SQLite's BINARY collation does. */
export function compareUtf8(a: string, b: string): number {
  return Buffer.compare(Buffer.from(a, "utf8"), Buffer.from(b, "utf8"));
}
