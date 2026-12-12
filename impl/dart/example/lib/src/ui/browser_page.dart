import 'dart:io';

import 'package:amqhora/amqhora.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../container_source.dart';
import '../providers.dart';
import 'details_pane.dart';
import 'tree_pane.dart';

/// The app's only screen: the tree beside the details on wide screens; on
/// narrow ones the tree, with the details pushed on top.
class BrowserPage extends ConsumerWidget {
  const BrowserPage({super.key});

  static const wideLayout = 720.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final source = ref.watch(sourceProvider);
    final opened = ref.watch(openedContainerProvider);

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Amqhora Browser'),
            Text(source.label, style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Open a file',
            icon: const Icon(Icons.folder_open),
            onPressed: () => _pickFile(context, ref),
          ),
          IconButton(tooltip: 'Open from a URL', icon: const Icon(Icons.link), onPressed: () => _askUrl(context, ref)),
          IconButton(
            tooltip: 'Back to the bundled example',
            icon: const Icon(Icons.restart_alt),
            onPressed: source is BundledExample ? null : () => openContainerSource(ref, const BundledExample()),
          ),
        ],
      ),
      body: switch (opened) {
        // opening again: Riverpod keeps the last container or error meanwhile
        AsyncValue(isLoading: true) => const Center(child: CircularProgressIndicator()),
        AsyncData() => LayoutBuilder(
          builder: (context, constraints) => constraints.maxWidth >= wideLayout
              ? const Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(width: 360, child: TreePane()),
                    VerticalDivider(width: 1),
                    Expanded(child: DetailsPane()),
                  ],
                )
              : TreePane(onOpenDetails: () => _showDetails(context)),
        ),
        AsyncError(:final error) => _OpenFailed(error: error),
        _ => const Center(child: CircularProgressIndicator()),
      },
    );
  }

  void _showDetails(BuildContext context) => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => Scaffold(
        appBar: AppBar(title: const Text('Details')),
        body: const DetailsPane(),
      ),
    ),
  );

  Future<void> _pickFile(BuildContext context, WidgetRef ref) async {
    final file = await FilePicker.pickFile(dialogTitle: 'Open an Amqhora container');
    if (file == null) return;
    final path = file.path;
    // without a path the content is read when the container opens, so that a
    // read error or a file that is too large shows as a failure to open it
    final source = path != null ? LocalFile(path) : PickedContent(file.name, file.xFile.length, file.xFile.openRead);
    if (context.mounted) openContainerSource(ref, source);
  }

  Future<void> _askUrl(BuildContext context, WidgetRef ref) async {
    final url = await showDialog<Uri>(context: context, builder: (_) => const _UrlDialog());
    if (url != null && context.mounted) openContainerSource(ref, Download(url));
  }
}

/// Asks for the URL of a container. Owns its text controller: the dialog is
/// still on screen during its closing animation, so the controller may only
/// be disposed with the dialog itself, never when `showDialog` returns.
class _UrlDialog extends StatefulWidget {
  const _UrlDialog();

  @override
  State<_UrlDialog> createState() => _UrlDialogState();
}

class _UrlDialogState extends State<_UrlDialog> {
  final _controller = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final url = Uri.tryParse(_controller.text.trim());
    if (url == null || !(url.isScheme('http') || url.isScheme('https')) || url.host.isEmpty) {
      setState(() => _error = 'Enter an http or https address.');
      return;
    }
    Navigator.of(context).pop(url);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Open from a URL'),
    content: TextField(
      controller: _controller,
      autofocus: true,
      keyboardType: TextInputType.url,
      decoration: InputDecoration(hintText: 'https://example.com/report.amqhora', errorText: _error),
      onChanged: (_) {
        if (_error != null) setState(() => _error = null);
      },
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
      FilledButton(onPressed: _submit, child: const Text('Open')),
    ],
  );
}

/// Why a container could not be opened, in words a user understands.
class _OpenFailed extends ConsumerWidget {
  const _OpenFailed({required this.error});

  final Object error;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (title, detail) = switch (error) {
      AmqhoraException(code: AmqhoraErrorCode.notAContainer, :final message) => (
        'This is not an Amqhora container',
        message,
      ),
      AmqhoraException(code: AmqhoraErrorCode.corrupt, :final message) => ('The container is damaged', message),
      AmqhoraException(code: AmqhoraErrorCode.unsupportedVersion, :final message) => (
        'This container needs a newer version of the library',
        message,
      ),
      AmqhoraException(:final code, :final message) => (code.value, message),
      AmqhoraFailure(:final message) => ('The container cannot be opened', message),
      FileSystemException(:final message, :final path) => ('The file cannot be read', '$message: $path'),
      HttpException(:final message) || SocketException(:final message) => ('The download failed', message),
      _ => ('The container cannot be opened', '$error'),
    };
    final theme = Theme.of(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline, size: 48, color: theme.colorScheme.error),
              const SizedBox(height: 16),
              Text(title, style: theme.textTheme.titleLarge, textAlign: TextAlign.center),
              const SizedBox(height: 8),
              Text(detail, textAlign: TextAlign.center),
              const SizedBox(height: 24),
              FilledButton.icon(
                icon: const Icon(Icons.restart_alt),
                label: const Text('Open the bundled example'),
                onPressed: () => openContainerSource(ref, const BundledExample()),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
