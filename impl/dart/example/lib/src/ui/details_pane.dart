import 'package:amqhora/amqhora.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers.dart';
import 'format.dart';
import 'preview_view.dart';

/// The right-hand side: the container overview, or the selected node.
class DetailsPane extends ConsumerWidget {
  const DetailsPane({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // the last details stay on screen while the next ones load
    final loaded = ref.watch(selectedNodeDetailsProvider);
    if (currentError(loaded) case final error?) return ReadFailed(error: error);
    if (loaded.isLoading && !loaded.hasValue) return const Center(child: CircularProgressIndicator());
    final details = loaded.value;
    return details == null ? const _ContainerOverview() : _NodeView(details: details);
  }
}

/// A titled card of label-value rows.
class _Section extends StatelessWidget {
  const _Section({required this.title, required this.children, this.trailing});

  final String title;
  final List<Widget> children;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Card.outlined(
    margin: const EdgeInsets.only(bottom: 16),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(title, style: Theme.of(context).textTheme.titleMedium)),
              ?trailing,
            ],
          ),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    ),
  );
}

class _Field extends StatelessWidget {
  const _Field(this.label, this.value, {this.monospace = false});

  final String label;
  final String value;
  final bool monospace;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 150,
            child: Text(label, style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          ),
          Expanded(
            child: SelectableText(value, style: monospace ? const TextStyle(fontFamily: 'monospace') : null),
          ),
        ],
      ),
    );
  }
}

// -----------------------------------------------------------------------------

class _ContainerOverview extends ConsumerWidget {
  const _ContainerOverview();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final loaded = ref.watch(containerSummaryProvider);
    if (currentError(loaded) case final error?) return ReadFailed(error: error);
    final summary = loaded.value;
    if (summary == null) return const SizedBox.shrink();
    final info = summary.info;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _Section(
          title: 'Container',
          children: [
            _Field('Document type', info.documentType ?? 'not set'),
            _Field('Created by', info.createdBy),
            _Field('Created', formatTime(info.createdAt)),
            _Field('Container ID', '${info.containerId}', monospace: true),
            _Field('Format version', '${info.formatVersion} (readers need ${info.minReaderVersion})'),
            _Field('Chunk size', formatBinaryBytes(info.chunkSize)),
            // the app opens files without requireLimits, since the SQLite
            // package:sqlite3 bundles cannot bound values (see openSource);
            // this tells the user what that means for the open file
            _Field(
              'Value limits',
              info.limitsEnforced
                  ? 'Enforced (rule R10)'
                  : 'Not enforced: this SQLite cannot bound values, so a damaged or hostile file can make it '
                        'allocate up to 1 GB per value',
            ),
          ],
        ),
        _Section(
          title: 'Contents',
          children: [
            _Field('Folders', '${summary.folders}'),
            _Field('Files', '${summary.files}'),
            _Field('Versions', '${summary.versions}, ${formatBytes(summary.bytes)} in total'),
            _Field('In the trash', '${summary.inTrash} (soft-deleted themselves)'),
          ],
        ),
        _Section(
          title: 'App properties',
          children: summary.properties.isEmpty
              ? [const Text('None.')]
              : [for (final MapEntry(:key, :value) in summary.properties.entries) _Field(key, value)],
        ),
      ],
    );
  }
}

// -----------------------------------------------------------------------------

class _NodeView extends StatelessWidget {
  const _NodeView({required this.details});

  final NodeDetails details;

  @override
  Widget build(BuildContext context) {
    final n = details.node;
    final theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          children: [
            Icon(nodeIcon(n, mediaType: details.versions.lastOrNull?.mediaType), size: 32),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    displayName(n),
                    style: theme.textTheme.headlineSmall?.copyWith(fontStyle: n.isNameSealed ? FontStyle.italic : null),
                  ),
                  if (details.properties[propertyTitle] case final title?)
                    Text(title, style: theme.textTheme.titleSmall),
                  Text(switch (details.path) {
                    final path? => '/$path',
                    null => 'The path has a sealed name, which needs the container unlocked',
                  }, style: theme.textTheme.bodySmall),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            Chip(label: Text(n.kind.value)),
            if (n.isNameSealed)
              const Chip(avatar: Icon(Icons.enhanced_encryption_outlined, size: 18), label: Text('Name sealed')),
            if (details.inTrash)
              Chip(
                avatar: const Icon(Icons.delete_outline, size: 18),
                label: Text(n.isDeleted ? 'In the trash' : 'In the trash with its folder'),
              ),
            if (n.isFile && !n.isWritable)
              const Chip(avatar: Icon(Icons.lock_outline, size: 18), label: Text('Read-only')),
            if (!n.isDeletable) const Chip(avatar: Icon(Icons.shield_outlined, size: 18), label: Text('Protected')),
          ],
        ),
        const SizedBox(height: 16),
        _Section(
          title: 'Details',
          children: [
            _Field('ID', '${n.id}', monospace: true),
            if (n.isFolder) _Field('Items', '${details.childCount}'),
            _Field('Created', formatTime(n.createdAt)),
            if (n.isFile) _Field('Content changed', formatTime(n.updatedAt)),
            _Field('Name, place or flags changed', formatTime(n.changedAt)),
            if (n.deletedAt != null) _Field('Moved to the trash', formatTime(n.deletedAt!)),
            _Field('Change count', '${n.changeCount}'),
          ],
        ),
        if (details.properties.isNotEmpty)
          _Section(
            title: 'Properties',
            children: [for (final MapEntry(:key, :value) in details.properties.entries) _Field(key, value)],
          ),
        if (n.isFile) ...[_VersionTree(details: details), const PreviewView()],
      ],
    );
  }
}

/// The versions of a file as a tree: children under their parent, branches
/// indented. Tapping a version previews it.
class _VersionTree extends ConsumerWidget {
  const _VersionTree({required this.details});

  final NodeDetails details;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final versions = details.versions;
    if (versions.isEmpty) {
      return const _Section(title: 'Versions', children: [Text('No content yet: nothing was written to this file.')]);
    }
    final head = details.node.head;
    final selected = ref.watch(selectedVersionProvider) ?? head;
    final ordered = _depthFirst(versions);
    final theme = Theme.of(context);

    return _Section(
      title: 'Versions',
      trailing: Text('${versions.length}', style: theme.textTheme.labelLarge),
      children: [
        for (final (v, depth) in ordered)
          ListTile(
            key: ValueKey(v.id),
            dense: true,
            selected: v.id == selected,
            contentPadding: EdgeInsetsDirectional.only(start: 8 + 24.0 * depth, end: 8),
            leading: Icon(depth == 0 ? Icons.commit : Icons.call_split, size: 20),
            title: Row(
              children: [
                Text(
                  v.label,
                  style: const TextStyle(fontFamily: 'monospace', fontWeight: FontWeight.w600),
                ),
                const SizedBox(width: 8),
                if (v.id == head)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.primaryContainer,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text('head', style: theme.textTheme.labelSmall),
                  ),
                const SizedBox(width: 8),
                Expanded(child: Text(v.comment ?? '', overflow: TextOverflow.ellipsis)),
              ],
            ),
            subtitle: Text(
              [formatTime(v.createdAt), ?v.createdBy, v.mediaType, formatBytes(v.size)].join(' · '),
              overflow: TextOverflow.ellipsis,
            ),
            onTap: () => ref.read(selectedVersionProvider.notifier).select(v.id),
          ),
      ],
    );
  }

  /// Versions in tree order with their branch depth: a line of versions
  /// continues downwards (the oldest child of a version), and every other
  /// child starts a branch, indented one step, after the line it leaves.
  static List<(AmqhoraVersion, int)> _depthFirst(List<AmqhoraVersion> versions) {
    final children = <VersionId?, List<AmqhoraVersion>>{};
    for (final v in versions) {
      (children[v.parent] ??= []).add(v);
    }
    for (final list in children.values) {
      list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    }
    final out = <(AmqhoraVersion, int)>[];
    void line(AmqhoraVersion v, int depth) {
      final branches = <AmqhoraVersion>[];
      for (AmqhoraVersion? cur = v; cur != null;) {
        out.add((cur, depth));
        final next = children[cur.id] ?? const [];
        branches.addAll(next.skip(1));
        cur = next.firstOrNull;
      }
      for (final b in branches) {
        line(b, depth + 1);
      }
    }

    for (final first in children[null] ?? const <AmqhoraVersion>[]) {
      line(first, 0);
    }
    return out;
  }
}
