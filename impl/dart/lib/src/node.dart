import 'dart:typed_data';

import 'node_id.dart';
import 'version.dart';

enum NodeKind {
  root('root'),
  folder('folder'),
  file('file');

  const NodeKind(this.value);

  /// The value of the `type` column.
  final String value;

  static NodeKind fromValue(String value) =>
      values.firstWhere((k) => k.value == value, orElse: () => throw FormatException('Unknown node type', value));
}

/// The [AmqhoraNode.keepCopies] of a new file: three previous versions per
/// branch. Folders and the root keep 0. The schema's column default is 0, so a
/// file inserted with plain SQL that leaves `keep_copies` out keeps none.
const defaultKeepCopies = 3;

/// A file, a folder or the root of a container.
///
/// A snapshot: it does not change when the container changes.
final class AmqhoraNode {
  const AmqhoraNode({
    required this.id,
    required this.parent,
    required this.kind,
    required this.name,
    required this.head,
    required this.isWritable,
    required this.isDeletable,
    required this.keepCopies,
    required this.changeCount,
    required this.createdAt,
    required this.updatedAt,
    required this.changedAt,
    required this.deletedAt,
    this.isNameSealed = false,
    this.nameMac,
  });

  final NodeId id;

  /// `null` only for the root.
  final NodeId? parent;
  final NodeKind kind;

  /// Empty for the root.
  final String name;

  /// Files only: the current version, `null` while the file has no content.
  final VersionId? head;

  /// `false` if the user marked the content as read-only.
  final bool isWritable;

  /// `false` if the user protected the node against deletion.
  final bool isDeletable;

  /// Files only: how many previous versions per branch pruning keeps; `null`
  /// keeps every version. A new file keeps [defaultKeepCopies]; 0 keeps only
  /// the current version and the tip of every branch. Always 0 for folders.
  final int? keepCopies;

  /// Increases with every change to this node; compare it to detect changes
  /// made by someone else. It wraps from the largest 64-bit integer to the
  /// smallest.
  final int changeCount;

  /// Times are Unix milliseconds (UTC), as stored: a file may hold any
  /// 64-bit value, also one `DateTime` cannot represent.
  final int createdAt;

  /// The last change of the content. Renames, moves and flags do not count.
  final int updatedAt;

  /// The last change of name, parent, flags or trash state.
  final int changedAt;

  /// When this node itself was moved to the trash. A node inside a deleted
  /// folder is in the trash too, but has no `deletedAt` of its own; use
  /// `AmqhoraTrash.contains` for that.
  final int? deletedAt;

  /// Whether the name is sealed (stored encrypted). A sealed name reads as
  /// empty while the container is locked.
  final bool isNameSealed;

  /// A sealed name's keyed hash, which keeps names unique without the key.
  final Uint8List? nameMac;

  bool get isRoot => kind == NodeKind.root;
  bool get isFolder => kind == NodeKind.folder;
  bool get isFile => kind == NodeKind.file;

  /// Moved to the trash itself (not only through a folder above it).
  bool get isDeleted => deletedAt != null;

  @override
  String toString() => 'AmqhoraNode(${kind.value} "$name" $id)';
}
