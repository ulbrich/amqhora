import 'package:amqhora/amqhora.dart';
import 'package:material_ui/material_ui.dart';

/// `1.5 KB`, `3.2 MB`: decimal units, like file managers.
String formatBytes(int bytes) {
  const units = ['bytes', 'KB', 'MB', 'GB', 'TB'];
  if (bytes < 1000) return bytes == 1 ? '1 byte' : '$bytes bytes';
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1000 && unit < units.length - 1) {
    value /= 1000;
    unit++;
  }
  return '${value.toStringAsFixed(value < 10 ? 1 : 0)} ${units[unit]}';
}

/// `4 MiB`, `64 KiB`: binary units, for sizes chosen as powers of two.
String formatBinaryBytes(int bytes) {
  const units = ['bytes', 'KiB', 'MiB', 'GiB'];
  var value = bytes, unit = 0;
  while (value >= 1024 && value % 1024 == 0 && unit < units.length - 1) {
    value ~/= 1024;
    unit++;
  }
  return unit == 0 ? formatBytes(bytes) : '$value ${units[unit]}';
}

/// `2026-12-01 09:05` in local time, from Unix milliseconds.
String formatTime(int ms) {
  // a damaged file may hold any 64-bit number; DateTime covers ±8.64e15 ms
  if (ms > 8640000000000000 || ms < -8640000000000000) return '$ms ms';
  final t = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
}

/// What kind of preview a media type gets.
enum ContentKind { image, text, binary }

ContentKind contentKind(String mediaType) {
  final type = mediaType.split(';').first.trim().toLowerCase();
  if (const {'image/png', 'image/jpeg', 'image/gif', 'image/webp', 'image/bmp'}.contains(type)) {
    return ContentKind.image;
  }
  if (type.startsWith('text/') ||
      type.endsWith('+xml') ||
      type.endsWith('+json') ||
      const {'application/json', 'application/xml', 'application/javascript', 'application/yaml'}.contains(type)) {
    return ContentKind.text;
  }
  return ContentKind.binary;
}

/// What the tree and the details show for a sealed name: the browser never
/// unlocks a container, and a sealed name reads as empty while it is locked.
const sealedNameLabel = 'Sealed name';

/// The name to show for [node]: its name, or [sealedNameLabel].
String displayName(AmqhoraNode node) => node.isNameSealed && node.name.isEmpty ? sealedNameLabel : node.name;

/// The icon of a node in the tree.
IconData nodeIcon(AmqhoraNode node, {String? mediaType, bool expanded = false}) {
  if (node.isRoot) return Icons.inventory_2_outlined;
  if (node.isFolder) return expanded ? Icons.folder_open_outlined : Icons.folder_outlined;
  if (mediaType == null) return Icons.insert_drive_file_outlined;
  final type = mediaType.split(';').first.trim().toLowerCase();
  if (type.startsWith('image/')) return Icons.image_outlined;
  if (type == 'text/csv') return Icons.table_chart_outlined;
  if (type == 'text/markdown') return Icons.article_outlined;
  if (type == 'application/json') return Icons.data_object;
  if (contentKind(mediaType) == ContentKind.text) return Icons.description_outlined;
  return Icons.memory_outlined;
}

/// A title and a detail for an error of a read.
(String, String) describeReadError(Object error) => switch (error) {
  AmqhoraException(:final code, :final message) => (code.value, message),
  ContainerClosedException() => ('Cannot be read', 'The container is closed'),
  ContentChangedException() => ('Cannot be read', 'The content changed while it was read'),
  AmqhoraFailure(:final message) => ('Cannot be read', message),
  StateError(:final message) => ('Cannot be read', message),
  _ => ('Cannot be read', '$error'),
};

/// Why something the pane shows could not be read: a container that is
/// damaged, closed, or locked.
class ReadFailed extends StatelessWidget {
  const ReadFailed({super.key, required this.error});

  final Object error;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (title, detail) = describeReadError(error);
    return ListTile(
      leading: Icon(Icons.error_outline, color: theme.colorScheme.error),
      title: Text(title),
      subtitle: Text(detail),
    );
  }
}
