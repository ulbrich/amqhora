/**
 * The codes of the format's errors (SPECIFICATION 3.2), identical in every
 * implementation. A failed operation changes nothing.
 */
export type ErrorCode =
  | "NOT_FOUND"
  | "ID_TAKEN"
  | "HARD_DELETED"
  | "INVALID_NAME"
  | "NOT_A_FOLDER"
  | "IS_ROOT"
  | "NAME_TAKEN"
  | "CYCLE"
  | "IN_TRASH"
  | "NOT_IN_TRASH"
  | "NOT_DELETABLE"
  | "NOT_A_FILE"
  | "NESTED_TOO_DEEP"
  | "NOT_WRITABLE"
  | "INVALID_MEDIA_TYPE"
  | "INVALID_TEXT"
  | "VERSION_TOO_LONG"
  | "CORRUPT"
  | "INVALID_PROPERTY"
  | "NOT_A_CONTAINER"
  | "UNSUPPORTED_VERSION"
  | "IS_HEAD"
  | "INVALID_PREVIEW"
  | "NOT_ENCRYPTED"
  | "LOCKED"
  | "WRONG_KEY"
  | "LAST_KEY"
  | "INVALID_KEY"
  | "SIGNED"
  | "OTHER_CONTAINER"
  | "INVALID_TABLE"
  | "INVALID_QUERY";

/**
 * An operation broke a rule of the format; `code` says which. The container is
 * unchanged. `cause`, if set, is the error behind the code, such as SQLite's
 * error about a damaged file.
 */
export class AmqhoraError extends Error {
  readonly code: ErrorCode;

  constructor(code: ErrorCode, message: string, options?: { cause?: unknown }) {
    super(`${code}: ${message}`, options);
    this.name = "AmqhoraError";
    this.code = code;
  }
}

/**
 * An argument no container could accept, such as an option out of range or a
 * byte range outside the content. The format has no code for it.
 */
export class InvalidArgumentError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "InvalidArgumentError";
  }
}

/** Every operation of a closed container throws it, except `close`. */
export class ClosedError extends Error {
  constructor() {
    super("the container is closed");
    this.name = "ClosedError";
  }
}

/**
 * Ends a ContentReader whose content went while it read: seal, a rekey or
 * collectGarbage after a change replaced or removed it. Not an AmqhoraError:
 * the container is fine; open a new reader to read what is there now.
 */
export class ContentChangedError extends Error {
  constructor() {
    super("the content changed while it was read");
    this.name = "ContentChangedError";
  }
}

/** Throws an {@link AmqhoraError} with the code. */
export function fail(code: ErrorCode, message: string, cause?: unknown): never {
  throw new AmqhoraError(code, message, cause === undefined ? undefined : { cause });
}

/** A check of an operation: nothing if `ok` holds, else an error with `code`. */
export function ensure(ok: boolean, code: ErrorCode, message: string): void {
  if (!ok) fail(code, message);
}

export function invalidArgument(message: string): never {
  throw new InvalidArgumentError(message);
}

/**
 * An archive to import is damaged or not supported: an entry that inflates to
 * more or less than it declares, a ZIP file this library cannot read
 * (encrypted or ZIP64 entries, a name with the UTF-8 flag that is not UTF-8),
 * a readable file that is not an SQLite database, an SQLite Archive whose
 * sqlar is not a table or holds values of the wrong type. Not an error code
 * of the format: the conformance tests call it DAMAGED_ARCHIVE.
 */
export class DamagedArchiveError extends Error {
  readonly code = "DAMAGED_ARCHIVE";
  constructor(message: string) {
    super(message);
    this.name = "DamagedArchiveError";
  }
}

/**
 * An export to a folder found a name that is not a portable file name, or two
 * names in one folder that differ only in case (UNPORTABLE_NAME in the
 * conformance tests). Nothing was written.
 */
export class UnportableNameError extends Error {
  readonly code = "UNPORTABLE_NAME";
  readonly path: string;
  constructor(message: string, path: string) {
    super(message);
    this.name = "UnportableNameError";
    this.path = path;
  }
}

/**
 * An export to a ZIP file would need ZIP64, which this library does not
 * write: 65,535 entries or more, an entry or the directory of 4 GiB or more,
 * a path longer than 65,535 bytes (TOO_LARGE_FOR_ZIP in the conformance
 * tests). Nothing is left at the path.
 */
export class TooLargeForZipError extends Error {
  readonly code = "TOO_LARGE_FOR_ZIP";
  constructor(message: string) {
    super(message);
    this.name = "TooLargeForZipError";
  }
}
