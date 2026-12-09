import 'dart:typed_data';

import 'node_id.dart';

/// The smallest and largest allowed longest side of a preview, in pixels.
const minPreviewPx = 16;
const maxPreviewPx = 4096;

/// An image of a node that file managers and apps can show without opening
/// the app. The root's previews stand for the container.
final class AmqhoraPreview {
  const AmqhoraPreview({
    required this.node,
    required this.maxPx,
    required this.mediaType,
    required this.image,
    required this.createdAt,
    this.isSealed = false,
  });

  final NodeId node;

  /// The longest side in pixels, as the app said when it stored the image.
  final int maxPx;

  /// `image/png`, `image/jpeg` or `image/webp`.
  final String mediaType;

  final Uint8List image;

  /// Unix milliseconds (UTC), as stored.
  final int createdAt;

  /// Stored encrypted, as every preview of a file with sealed content.
  final bool isSealed;

  @override
  String toString() => 'AmqhoraPreview($node $maxPx px $mediaType)';
}

/// The media type of an image from its magic number: `image/png`,
/// `image/jpeg` or `image/webp`, or `null` for anything else. Images are never
/// decoded.
String? previewMediaType(List<int> image) {
  bool startsWith(List<int> prefix, [int offset = 0]) {
    if (image.length < offset + prefix.length) return false;
    for (var i = 0; i < prefix.length; i++) {
      if (image[offset + i] != prefix[i]) return false;
    }
    return true;
  }

  if (startsWith(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) return 'image/png';
  if (startsWith(const [0xFF, 0xD8, 0xFF])) return 'image/jpeg';
  if (startsWith('RIFF'.codeUnits) && startsWith('WEBP'.codeUnits, 8)) return 'image/webp';
  return null;
}
