import 'node_id.dart';

/// The ID of a version: a UUID like node IDs, unique across nodes and versions.
typedef VersionId = NodeId;

/// One version of a file. Versions never change once written.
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

  final DateTime createdAt;

  /// When this version was moved to the trash. Versions cannot be moved to the
  /// trash yet, so this is always `null` for now.
  final DateTime? deletedAt;

  bool get isDeleted => deletedAt != null;

  @override
  String toString() => 'AmqhoraVersion($label of $file, $size bytes, $mediaType)';
}
