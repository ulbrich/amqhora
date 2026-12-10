/// The error codes of the Amqhora specification.
///
/// Codes are identical in every implementation; messages are not. The order in
/// which an operation checks for errors is part of the specification
/// (`spec/Amqhora/Tree.lean` and `Content.lean`).
enum AmqhoraErrorCode {
  /// No node or version has this ID, or the version belongs to another file.
  notFound('NOT_FOUND'),

  /// A node or version with this ID already exists.
  idTaken('ID_TAKEN'),

  /// A node or version with this ID was hard-deleted; its ID can never be
  /// used again.
  hardDeleted('HARD_DELETED'),

  /// The name is empty, longer than 255 UTF-8 bytes, `.` or `..`, or contains
  /// `/`, a C0 control character or DEL.
  invalidName('INVALID_NAME'),

  /// The parent, or the target of a move, is a file.
  notAFolder('NOT_A_FOLDER'),

  /// The operation is not allowed on the root.
  isRoot('IS_ROOT'),

  /// Another node in the folder already has this name.
  nameTaken('NAME_TAKEN'),

  /// The move would put a folder inside itself.
  cycle('CYCLE'),

  /// The parent or target folder is in the trash, the file to change is, or
  /// the node to soft-delete already is.
  inTrash('IN_TRASH'),

  /// The node is not in the trash.
  notInTrash('NOT_IN_TRASH'),

  /// The node, or something inside it, is not deletable.
  notDeletable('NOT_DELETABLE'),

  /// Content operations need a file; this is a folder or the root.
  notAFile('NOT_A_FILE'),

  /// The new node, or the deepest node of the moved subtree, would be more
  /// than 255 levels below the root.
  nestedTooDeep('NESTED_TOO_DEEP'),

  /// The file's content is read-only (`isWritable` is `false`).
  notWritable('NOT_WRITABLE'),

  /// Not a media type such as `text/plain; charset=utf-8`.
  invalidMediaType('INVALID_MEDIA_TYPE'),

  /// A comment longer than 64 KiB, an author longer than 1 KiB, or text that
  /// is not valid Unicode.
  invalidText('INVALID_TEXT'),

  /// The new version's string, e.g. `1.2.1`, would be longer than 255 bytes:
  /// the branches of this file are nested too deep.
  versionTooLong('VERSION_TOO_LONG'),

  /// Stored content does not match its hash or size, or `PRAGMA quick_check`
  /// found damage when opening (including a broken CHECK constraint), or a
  /// CMS signature does not decode or is over a limit.
  corrupt('CORRUPT'),

  /// An app property's key is empty or longer than 255 UTF-8 bytes, its value
  /// longer than 64 KiB, or one of them is not valid Unicode.
  invalidProperty('INVALID_PROPERTY'),

  /// The file is not an Amqhora container.
  notAContainer('NOT_A_CONTAINER'),

  /// The container needs a newer version of this library, or a CMS
  /// signature is outside the profile of README 2.10.
  unsupportedVersion('UNSUPPORTED_VERSION'),

  /// The current version of a file cannot go to the trash.
  isHead('IS_HEAD'),

  /// A preview's size is outside 16 to 4,096 pixels, or the image is not PNG,
  /// JPEG or WebP.
  invalidPreview('INVALID_PREVIEW'),

  /// Sealing needs a password or key first.
  notEncrypted('NOT_ENCRYPTED'),

  /// The data key is needed: unlock first.
  locked('LOCKED'),

  /// The password or key unlocks nothing.
  wrongKey('WRONG_KEY'),

  /// The last password or key cannot be removed.
  lastKey('LAST_KEY'),

  /// A password has 1 to 1,024 bytes, a key 32.
  invalidKey('INVALID_KEY'),

  /// A signed version cannot be sealed (again): its signature covers what is
  /// stored.
  signed('SIGNED'),

  /// The copy to merge belongs to another container.
  otherContainer('OTHER_CONTAINER'),

  /// The token the caller's timestamper returned is not one `verify` would
  /// accept, or its TSA has no valid path to the sign options' TSA anchors.
  invalidTimestamp('INVALID_TIMESTAMP');

  const AmqhoraErrorCode(this.value);

  /// The code as the specification and the conformance tests write it,
  /// e.g. `NAME_TAKEN`.
  final String value;
}

/// An operation failed. Nothing was changed.
final class AmqhoraException implements Exception {
  AmqhoraException(this.code, this.message);

  final AmqhoraErrorCode code;
  final String message;

  @override
  String toString() => 'AmqhoraException(${code.value}): $message';
}
