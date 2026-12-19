import 'package:amqhora/amqhora.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers.dart';
import 'format.dart';

/// The folder tree as an indented list. Tapping a folder opens or closes it
/// and selects it; tapping a file selects it. A long press selects any node
/// and opens its details.
class TreePane extends ConsumerWidget {
  const TreePane({super.key, this.onOpenDetails});

  /// Called when the selection should be shown: narrow layouts, which have no
  /// room for the details beside the tree, push them here. Called for the
  /// container, for files, for empty folders, and on a long press.
  final VoidCallback? onOpenDetails;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final loaded = ref.watch(treeRowsProvider);
    final rows = loaded.value ?? const <TreeRow>[];
    final expanded = ref.watch(expandedProvider);
    final selected = ref.watch(selectedNodeProvider);
    final theme = Theme.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          key: const Key('tree-root'),
          leading: const Icon(Icons.inventory_2_outlined),
          title: const Text('Container'),
          subtitle: const Text('Overview, metadata, properties'),
          selected: selected == null,
          onTap: () {
            ref.read(selectedNodeProvider.notifier).select(null);
            onOpenDetails?.call();
          },
          trailing: _TreeMenu(),
        ),
        const Divider(height: 1),
        Expanded(
          child: currentError(loaded) != null
              ? ReadFailed(error: currentError(loaded)!)
              // the first load; later ones keep the last rows on screen
              : !loaded.hasValue
              ? const Center(child: CircularProgressIndicator())
              : rows.isEmpty
              ? const Center(child: Text('The container is empty.'))
              : ListView.builder(
                  itemCount: rows.length,
                  itemBuilder: (context, i) {
                    final row = rows[i];
                    final n = row.node;
                    final isOpen = expanded.contains(n.id);
                    final muted = row.inTrash ? theme.colorScheme.onSurface.withValues(alpha: 0.45) : null;
                    return ListTile(
                      key: ValueKey(n.id),
                      dense: true,
                      selected: selected == n.id,
                      contentPadding: EdgeInsetsDirectional.only(start: 8 + 20.0 * row.depth, end: 8),
                      leading: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: 24,
                            child: row.hasChildren
                                ? Icon(isOpen ? Icons.expand_more : Icons.chevron_right, size: 20, color: muted)
                                : null,
                          ),
                          Icon(
                            nodeIcon(n, mediaType: row.mediaType, expanded: isOpen),
                            color: muted,
                          ),
                        ],
                      ),
                      title: Text(
                        displayName(n),
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: muted,
                          decoration: n.isDeleted ? TextDecoration.lineThrough : null,
                          fontStyle: n.isNameSealed ? FontStyle.italic : null,
                        ),
                      ),
                      trailing: _Badges(row: row, color: muted),
                      onTap: () {
                        ref.read(selectedNodeProvider.notifier).select(n.id);
                        if (row.hasChildren) {
                          ref.read(expandedProvider.notifier).toggle(n.id);
                        } else {
                          onOpenDetails?.call();
                        }
                      },
                      onLongPress: () {
                        ref.read(selectedNodeProvider.notifier).select(n.id);
                        onOpenDetails?.call();
                      },
                    );
                  },
                ),
        ),
      ],
    );
  }
}

/// Small icons for the flags and the trash.
class _Badges extends StatelessWidget {
  const _Badges({required this.row, this.color});

  final TreeRow row;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final n = row.node;
    final badges = [
      if (n.isDeleted) (Icons.delete_outline, 'In the trash'),
      if (n.isFile && !n.isWritable) (Icons.lock_outline, 'Read-only'),
      if (!n.isDeletable) (Icons.shield_outlined, 'Protected against deletion'),
      if (n.isFile && n.head == null) (Icons.hourglass_empty, 'No content yet'),
    ];
    if (badges.isEmpty) return const SizedBox.shrink();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final (icon, tip) in badges)
          Tooltip(
            message: tip,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(start: 4),
              child: Icon(icon, size: 16, color: color),
            ),
          ),
      ],
    );
  }
}

class _TreeMenu extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final showTrash = ref.watch(showTrashProvider);
    return MenuAnchor(
      menuChildren: [
        MenuItemButton(
          leadingIcon: const Icon(Icons.unfold_more),
          onPressed: () async {
            final List<NodeId> ids;
            try {
              ids = await ref.read(allFolderIdsProvider.future);
            } catch (e) {
              if (!context.mounted) return;
              final (title, detail) = describeReadError(e);
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('$title: $detail')));
              return;
            }
            if (!context.mounted) return;
            ref.read(expandedProvider.notifier).expandAll(ids);
          },
          child: const Text('Expand all'),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.unfold_less),
          onPressed: () => ref.read(expandedProvider.notifier).collapseAll(),
          child: const Text('Collapse all'),
        ),
        CheckboxMenuButton(
          value: showTrash,
          onChanged: (_) => ref.read(showTrashProvider.notifier).toggle(),
          child: const Text('Show the trash'),
        ),
      ],
      builder: (context, controller, _) => IconButton(
        tooltip: 'Tree options',
        icon: const Icon(Icons.more_vert),
        onPressed: () => controller.isOpen ? controller.close() : controller.open(),
      ),
    );
  }
}
