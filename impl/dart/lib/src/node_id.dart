import 'dart:typed_data';

/// The ID of a node: a 16-byte UUID, stored as a `BLOB` in the container.
///
/// New IDs are UUIDv7 values (see [IdSource]); the root is the nil UUID.
final class NodeId implements Comparable<NodeId> {
  NodeId._(this._bytes);

  /// An ID from its 16 bytes.
  factory NodeId.fromBytes(List<int> bytes) {
    if (bytes.length != 16) {
      throw ArgumentError.value(bytes.length, 'bytes', 'A node ID has 16 bytes');
    }
    return NodeId._(Uint8List.fromList(bytes));
  }

  /// An ID from 32 hex digits, with or without the dashes of the UUID form.
  factory NodeId.parse(String text) {
    final match = RegExp(
      r'^([0-9a-fA-F]{8})-?([0-9a-fA-F]{4})-?([0-9a-fA-F]{4})-?([0-9a-fA-F]{4})-?([0-9a-fA-F]{12})$',
    ).firstMatch(text);
    final hex = match == null ? '' : [for (var i = 1; i <= 5; i++) match[i]].join();
    if (hex.length != 32 || (text.length != 32 && text.length != 36)) {
      throw FormatException('Not a UUID', text);
    }
    final bytes = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      bytes[i] = int.parse(hex.substring(2 * i, 2 * i + 2), radix: 16);
    }
    return NodeId._(bytes);
  }

  /// Like [NodeId.parse], but `null` for text that is not an ID.
  static NodeId? tryParse(String text) {
    try {
      return NodeId.parse(text);
    } on FormatException {
      return null;
    }
  }

  /// The root of every container: the nil UUID.
  static final NodeId root = NodeId._(Uint8List(16));

  final Uint8List _bytes;

  /// A copy of the 16 bytes.
  Uint8List get bytes => Uint8List.fromList(_bytes);

  /// 32 lowercase hex digits, as used in the conformance tests.
  String get hex => _bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  bool get isRoot => this == root;

  @override
  bool operator ==(Object other) {
    if (other is! NodeId) return false;
    for (var i = 0; i < 16; i++) {
      if (_bytes[i] != other._bytes[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(_bytes);

  /// Byte order, the same order SQLite uses for `BLOB` values.
  @override
  int compareTo(NodeId other) {
    for (var i = 0; i < 16; i++) {
      final d = _bytes[i] - other._bytes[i];
      if (d != 0) return d;
    }
    return 0;
  }

  /// The usual UUID form: `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`.
  @override
  String toString() {
    final h = hex;
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-'
        '${h.substring(16, 20)}-${h.substring(20)}';
  }
}
