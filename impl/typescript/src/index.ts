/**
 * Amqhora: read and write containers, a tree of folders and versioned files
 * in one SQLite database (SPECIFICATION.md). Synchronous, on Node's built-in
 * `node:sqlite`.
 *
 * @module
 */

export {
  Container,
  Encryption,
  Extensions,
  Maintenance,
  NodeProperties,
  Previews,
  Properties,
  Search,
  Signatures,
  Trash,
} from "./container.ts";
export { AsyncContainer } from "./async.ts";
export type { AsyncGroup, AsyncSignatures, AsyncSigner } from "./async.ts";
export {
  isValidExtensionName,
  propertyDescription,
  propertyLanguage,
  propertyLicense,
  propertyPurpose,
  propertySource,
  propertyTags,
  propertyTitle,
} from "./metadata.ts";
export type { Extension } from "./metadata.ts";
export { defaultSearchLimit, isTextualMediaType, maxSearchLimit } from "./search.ts";
export type { SearchHit } from "./search.ts";
export { dataKeySize, maxPasswordBytes } from "./encryption.ts";
export type { KeyInfo } from "./encryption.ts";
export type { KeyPart } from "./values.ts";
export { maxPreviewPx, minPreviewPx, previewMediaType } from "./previews.ts";
export type { Preview } from "./previews.ts";
export { ed25519Signer, SignedChangedError, verifyEd25519 } from "./signatures.ts";
export type { Signature, SignatureStatus, Signer } from "./signatures.ts";
export type { Conflict, ConflictKind } from "./merge.ts";
export type { FileOptions, FolderOptions } from "./container.ts";
export { ContentCheck, ContentReader, octetStream } from "./content.ts";
export type { Content, ReadOptions, Sealing, VersionOptions, WriteOptions } from "./content.ts";
export { WriteTransaction } from "./guard.ts";
export type { AppValue, WriteCallback } from "./guard.ts";
export type { ContainerInfo, Node, NodeKind, Version } from "./core.ts";
export {
  AmqhoraError,
  ClosedError,
  ContentChangedError,
  DamagedArchiveError,
  InvalidArgumentError,
  TooLargeForZipError,
  UnportableNameError,
} from "./errors.ts";
export { portableName, portableNameKey } from "./exchange.ts";
export type { ArchiveFormat, ImportOptions } from "./exchange.ts";
export type { ErrorCode } from "./errors.ts";
export { Id } from "./id.ts";
export type { Problem, ProblemKind } from "./maintenance.ts";
export {
  applicationId,
  defaultArgon2MemoryKiB,
  defaultArgon2Passes,
  defaultChunkSize,
  formatVersion,
  maxChunkSize,
  memory,
  packageVersion,
} from "./open.ts";
export type { AppConnectionOptions, CreateOptions, OpenOptions } from "./open.ts";
export { schemaVersion } from "./schema.ts";
export { secureRandom, systemClock, Uuidv7Source } from "./sources.ts";
export type { Clock, IdSource, RandomSource } from "./sources.ts";
export { defaultKeepCopies } from "./tree.ts";
export { isValidMediaType, isValidName } from "./validation.ts";
