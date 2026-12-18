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
  /// found damage when opening (including a broken CHECK constraint).
  corrupt('CORRUPT'),

  /// An app property's key is empty or longer than 255 UTF-8 bytes, its value
  /// longer than 64 KiB, or one of them is not valid Unicode.
  invalidProperty('INVALID_PROPERTY'),

  /// The file is not an Amqhora container.
  notAContainer('NOT_A_CONTAINER'),

  /// The container needs a newer version of this library.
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

  /// Not a name for an extension table: `x_` or `cache_`, then lowercase ASCII
  /// letters, digits and `_`, at most 255 bytes.
  invalidTable('INVALID_TABLE'),

  /// A search query that is empty, too long or refused by FTS5, or a limit
  /// outside 1 to 1,000.
  invalidQuery('INVALID_QUERY');

  const AmqhoraErrorCode(this.value);

  /// The code as the specification and the conformance tests write it,
  /// e.g. `NAME_TAKEN`.
  final String value;
}

/// Every failure this library reports by a class of its own: a broken rule
/// of the format ([AmqhoraException], with a code), and the failures the
/// format does not cover ([ContainerClosedException],
/// [ChangedWhileSigningException], [ContentChangedException],
/// [DamagedArchiveException], [UnportableNameException],
/// [TooLargeForZipException]). Catch it to catch them all; SQLite and file
/// system errors pass through as `SqliteException` and `FileSystemException`.
///
/// A wrong argument the library detects (an option, a range) is an
/// [ArgumentError] or [RangeError] instead, as Dart's own libraries throw:
/// a programming error to fix, not a failure to catch, so it is not one of
/// these. Kotlin's `InvalidArgumentException` covers the same case.
///
/// Sealed: a `switch` over it covers every case.
sealed class AmqhoraFailure implements Exception {
  const AmqhoraFailure();

  /// What went wrong, for people; not part of the API.
  String get message;
}

/// An operation failed. Nothing was changed.
final class AmqhoraException extends AmqhoraFailure {
  AmqhoraException(this.code, this.message);

  final AmqhoraErrorCode code;
  @override
  final String message;

  @override
  String toString() => 'AmqhoraException(${code.value}): $message';
}

/// The container is closed: any call after [close], also one that was
/// running and needs the container again after a pass without the lock (a
/// streamed write, signing). It says nothing about the file.
///
/// [close]: AmqhoraContainer.close
final class ContainerClosedException extends AmqhoraFailure {
  const ContainerClosedException();

  @override
  String get message => 'the container is closed';

  @override
  String toString() => 'ContainerClosedException: $message';
}

/// The container changed while a signer signed, so that what it signed is
/// out of date: sign again. Nothing was stored.
final class ChangedWhileSigningException extends AmqhoraFailure {
  const ChangedWhileSigningException();

  @override
  String get message => 'the container changed while signing; sign again';

  @override
  String toString() => 'ChangedWhileSigningException: $message';
}

/// The content a stream reads went while it read: sealing, a new data key or
/// collecting garbage after a change replaced or removed it. The container
/// is fine; read again to get what is there now.
final class ContentChangedException extends AmqhoraFailure {
  const ContentChangedException();

  @override
  String get message => 'the content changed while it was read';

  @override
  String toString() => 'ContentChangedException: $message';
}

/// An archive to import is damaged or not supported: an entry that inflates
/// to more or less than it declares, a ZIP file this library cannot read, an
/// SQLite Archive whose `sqlar` is not a table or holds values of the wrong
/// type. Nothing was imported.
final class DamagedArchiveException extends AmqhoraFailure {
  const DamagedArchiveException(this.message);

  @override
  final String message;

  @override
  String toString() => 'DamagedArchiveException: $message';
}

/// An export to a folder refused a name that not every file system can
/// hold: one with `\ : * ? " < > |`, ending in a dot or space, a name
/// Windows reserves (`CON`, `nul.txt`), two that differ only in case, or one
/// that clashes with another in this file system. Nothing was written.
/// `portableName` and `portableNameKey` tell beforehand.
final class UnportableNameException extends AmqhoraFailure {
  const UnportableNameException(this.message, this.path);

  @override
  final String message;

  /// The folder that was to be written.
  final String path;

  @override
  String toString() => 'UnportableNameException: $message ($path)';
}

/// An export to a ZIP file would need ZIP64, which this library does not
/// write: an entry or the file of 4 GiB or more, 65,535 entries or more, or
/// a path longer than 65,535 bytes. Nothing was written.
final class TooLargeForZipException extends AmqhoraFailure {
  const TooLargeForZipException(this.message);

  @override
  final String message;

  @override
  String toString() => 'TooLargeForZipException: $message';
}
