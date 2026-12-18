import 'node_id.dart';

/// The ID of a version: a UUID like node IDs, unique across nodes and versions.
typedef VersionId = NodeId;

/// Whether a new version's content, comment and author are sealed
/// (SPECIFICATION 2.11). Sealing is sticky: by default a new version is
/// sealed like the file's current version, so writing over sealed content
/// needs the key instead of storing the new content plain.
enum Sealing {
  /// The default: sealed if the file's current version is; a file without
  /// content gets a plain version. A revert is also sealed if the old
  /// version is.
  likeCurrent,

  /// Always sealed, and so are the file's previews.
  sealed,

  /// Always plain, also over sealed content: the way to unseal a file.
  plain,
}

/// One version of a file. Its content and description never change; only its
/// [parent] (when pruning removes a version above it) and [deletedAt] can.
final class AmqhoraVersion {
  const AmqhoraVersion({
    required this.id,
    required this.file,
    required this.parent,
    required this.label,
    required this.hash,
    required this.size,
    required this.mediaType,
    required this.comment,
    required this.createdBy,
    required this.createdAt,
    required this.deletedAt,
    this.isSealed = false,
    this.hasText = false,
  });

  final VersionId id;

  /// The file this version belongs to.
  final NodeId file;

  /// The version this one was written on top of; `null` for the first.
  final VersionId? parent;

  /// The generated version string: `1`, `2`, `2.1.1`, … (RCS style).
  final String label;

  /// SHA-256 of the content, as 64 lowercase hex digits.
  final String hash;

  /// Size of the content in bytes.
  final int size;

  /// E.g. `text/plain; charset=utf-8`.
  final String mediaType;

  final String? comment;

  /// Who wrote this version, e.g. `Jane Doe <jane@example.com>`.
  final String? createdBy;

  /// Unix milliseconds (UTC), as stored.

  final int createdAt;

  /// When this version was moved to the trash. Versions cannot be moved to the
  /// trash yet, so this is always `null` for now.
  final int? deletedAt;

  /// Whether content, comment and author are sealed (stored encrypted). Then
  /// [hash] is an HMAC, and [comment] and [createdBy] read as `null` while
  /// the container is locked.
  final bool isSealed;

  /// Whether the version has a comment or author, also while they are sealed.
  final bool hasText;

  bool get isDeleted => deletedAt != null;

  @override
  String toString() => 'AmqhoraVersion($label of $file, $size bytes, $mediaType)';
}
