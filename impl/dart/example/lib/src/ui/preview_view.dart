import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers.dart';
import 'format.dart';

/// The content of the previewed version: an image, text, or a hex dump.
class PreviewView extends ConsumerWidget {
  const PreviewView({super.key});

  /// Text and hex dumps show at most this much.
  static const limit = 64 * 1024;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final preview = ref.watch(previewProvider);
    if (preview == null) return const SizedBox.shrink();
    final v = preview.version;
    final theme = Theme.of(context);
    final content = preview.content;

    Widget body;
    if (preview.error case final error?) {
      body = ListTile(
        leading: Icon(Icons.error_outline, color: theme.colorScheme.error),
        title: Text(error.code.value),
        subtitle: Text(error.message),
      );
    } else if (content!.isEmpty) {
      body = const Text('Empty content.');
    } else {
      body = switch (contentKind(v.mediaType)) {
        ContentKind.image => Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 320),
            child: Image.memory(
              content,
              filterQuality: FilterQuality.none, // keep small pictures sharp
              errorBuilder: (_, _, _) => const Text('This picture cannot be shown.'),
            ),
          ),
        ),
        ContentKind.text => _Scrollable(text: _text(content)),
        ContentKind.binary => _Scrollable(text: _hexDump(content)),
      };
    }

    return Card.outlined(
      key: const Key('preview'),
      margin: const EdgeInsets.only(bottom: 16),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Content of version ${v.label}', style: theme.textTheme.titleMedium),
            const SizedBox(height: 4),
            Text('${v.mediaType} · ${formatBytes(v.size)}', style: theme.textTheme.bodySmall),
            SelectableText('SHA-256 ${v.hash}', style: theme.textTheme.bodySmall?.copyWith(fontFamily: 'monospace')),
            const SizedBox(height: 12),
            body,
          ],
        ),
      ),
    );
  }

  static String _text(Uint8List content) {
    final text = utf8.decode(content.length > limit ? content.sublist(0, limit) : content, allowMalformed: true);
    return content.length > limit ? '$text\n… (${formatBytes(content.length - limit)} more)' : text;
  }

  /// `00000000  89 50 4e 47 …  .PNG…`, 16 bytes a line.
  static String _hexDump(Uint8List content) {
    final out = StringBuffer();
    final end = min(content.length, limit);
    for (var offset = 0; offset < end; offset += 16) {
      final line = content.sublist(offset, min(offset + 16, end));
      out
        ..write(offset.toRadixString(16).padLeft(8, '0'))
        ..write('  ')
        ..write(line.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ').padRight(16 * 3))
        ..write(' ')
        ..writeln(String.fromCharCodes(line.map((b) => b >= 0x20 && b < 0x7f ? b : 0x2e)));
    }
    if (content.length > limit) out.write('… (${formatBytes(content.length - limit)} more)');
    return out.toString();
  }
}

class _Scrollable extends StatelessWidget {
  const _Scrollable({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Container(
    constraints: const BoxConstraints(maxHeight: 360),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(8),
    ),
    child: SingleChildScrollView(
      child: SelectableText(text, style: const TextStyle(fontFamily: 'monospace', fontSize: 13)),
    ),
  );
}
