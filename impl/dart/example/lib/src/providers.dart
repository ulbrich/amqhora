/// The browser's state, with Riverpod.
///
/// ```text
/// sourceProvider ──► openedContainerProvider ──► containerProvider
///                                                    │
///   showTrashProvider, expandedProvider ─────────────┼──► treeRowsProvider
///   selectedNodeProvider ────────────────────────────┼──► selectedNodeDetailsProvider
///   selectedVersionProvider ─────────────────────────┴──► previewProvider
/// ```
///
/// The container's API is synchronous, so everything below the opened
/// container is a plain `Provider` computed from it.
library;

import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'container_source.dart';

// -----------------------------------------------------------------------------
// Which container is open

/// Where the container comes from; the bundled example at start.
final sourceProvider = NotifierProvider<SourceNotifier, ContainerSource>(SourceNotifier.new);

class SourceNotifier extends Notifier<ContainerSource> {
  @override
  ContainerSource build() => const BundledExample();

  void open(ContainerSource source) => state = source;
}

/// Opens [source] from the UI. Opening the current source again reopens it,
/// e.g. the bundled example after a failed attempt. (The source's notifier
/// cannot do this itself: the opened container depends on it.)
void openContainerSource(WidgetRef ref, ContainerSource source) {
  if (ref.read(sourceProvider) == source) {
    ref.invalidate(openedContainerProvider);
  } else {
    ref.read(sourceProvider.notifier).open(source);
  }
}

/// How a source is opened; tests replace it with an in-memory container.
final openerProvider = Provider<Future<OpenedContainer> Function(ContainerSource)>((ref) => openSource);

/// The open container. Changing the source closes the previous one. A file
/// that cannot be opened is reported, never retried.
final openedContainerProvider = FutureProvider<OpenedContainer>((ref) async {
  final source = ref.watch(sourceProvider);
  final opened = await ref.watch(openerProvider)(source);
  ref.onDispose(opened.close);
  return opened;
}, retry: (_, _) => null);

/// The open container, or `null` while it is opening or failed to open.
final containerProvider = Provider<AmqhoraContainer?>((ref) => ref.watch(openedContainerProvider).value?.container);

// -----------------------------------------------------------------------------
// What the user looks at

/// Whether the tree shows soft-deleted nodes too; hidden at start, like a
/// file manager's trash.
final showTrashProvider = NotifierProvider<ShowTrashNotifier, bool>(ShowTrashNotifier.new);

class ShowTrashNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  void toggle() => state = !state;
}

/// The folders that are open in the tree; the root always is.
final expandedProvider = NotifierProvider<ExpandedNotifier, Set<NodeId>>(ExpandedNotifier.new);

class ExpandedNotifier extends Notifier<Set<NodeId>> {
  @override
  Set<NodeId> build() {
    ref.watch(containerProvider); // a new container starts collapsed
    return const {};
  }

  void toggle(NodeId id) => state = state.contains(id) ? ({...state}..remove(id)) : {...state, id};

  void expandAll(Iterable<NodeId> ids) => state = {...state, ...ids};

  void collapseAll() => state = const {};
}

/// The node shown in the details pane; `null` shows the container itself.
final selectedNodeProvider = NotifierProvider<SelectedNodeNotifier, NodeId?>(SelectedNodeNotifier.new);

class SelectedNodeNotifier extends Notifier<NodeId?> {
  @override
  NodeId? build() {
    ref.watch(containerProvider);
    return null;
  }

  void select(NodeId? id) => state = id;
}

/// The version whose content is previewed; `null` means the file's head.
final selectedVersionProvider = NotifierProvider<SelectedVersionNotifier, VersionId?>(SelectedVersionNotifier.new);

class SelectedVersionNotifier extends Notifier<VersionId?> {
  @override
  VersionId? build() {
    ref.watch(selectedNodeProvider); // another node starts at its head
    return null;
  }

  void select(VersionId? id) => state = id;
}

// -----------------------------------------------------------------------------
// Derived from the container

/// One visible line of the tree.
final class TreeRow {
  const TreeRow({
    required this.node,
    required this.depth,
    required this.hasChildren,
    required this.inTrash,
    required this.mediaType,
  });

  final AmqhoraNode node;

  /// 0 for the nodes in the root.
  final int depth;
  final bool hasChildren;

  /// Soft-deleted itself or inside a soft-deleted folder.
  final bool inTrash;

  /// Files only: the media type of the head, `null` without content.
  final String? mediaType;
}

/// The tree as a flat list of visible rows, folders first, then by name.
final treeRowsProvider = Provider<List<TreeRow>>((ref) {
  final c = ref.watch(containerProvider);
  if (c == null) return const [];
  final showTrash = ref.watch(showTrashProvider);
  final expanded = ref.watch(expandedProvider);
  final rows = <TreeRow>[];

  void visit(NodeId parent, int depth, bool parentInTrash) {
    final children = c.children(parent, includeDeleted: showTrash)
      ..sort((a, b) => a.isFolder == b.isFolder ? a.name.compareTo(b.name) : (a.isFolder ? -1 : 1));
    for (final n in children) {
      final inTrash = parentInTrash || n.isDeleted;
      final grandchildren = n.isFolder && c.children(n.id, includeDeleted: showTrash).isNotEmpty;
      rows.add(
        TreeRow(
          node: n,
          depth: depth,
          hasChildren: grandchildren,
          inTrash: inTrash,
          mediaType: n.head == null ? null : c.version(n.head!)?.mediaType,
        ),
      );
      if (grandchildren && expanded.contains(n.id)) visit(n.id, depth + 1, inTrash);
    }
  }

  visit(NodeId.root, 0, false);
  return rows;
});

/// The folders of the container, for "expand all".
final allFolderIdsProvider = Provider<List<NodeId>>((ref) {
  final c = ref.watch(containerProvider);
  if (c == null) return const [];
  final ids = <NodeId>[];
  void visit(NodeId parent) {
    for (final n in c.children(parent, includeDeleted: true)) {
      if (n.isFolder) {
        ids.add(n.id);
        visit(n.id);
      }
    }
  }

  visit(NodeId.root);
  return ids;
});

/// Everything the details pane shows about one node.
final class NodeDetails {
  const NodeDetails({
    required this.node,
    required this.path,
    required this.inTrash,
    required this.childCount,
    required this.versions,
    required this.properties,
  });

  final AmqhoraNode node;

  /// `/`-separated from the root, e.g. `Docs/Design notes.md`.
  final String path;
  final bool inTrash;

  /// Folders: direct children, soft-deleted ones included.
  final int childCount;

  /// Files: every version, oldest first.
  final List<AmqhoraVersion> versions;

  /// The node's properties by key, e.g. `title` and `purpose`.
  final Map<String, String> properties;
}

/// The details of the selected node, or `null` when none is selected.
final selectedNodeDetailsProvider = Provider<NodeDetails?>((ref) {
  final c = ref.watch(containerProvider);
  final id = ref.watch(selectedNodeProvider);
  if (c == null || id == null) return null;
  final node = c.node(id);
  if (node == null) return null;
  return NodeDetails(
    node: node,
    path: c.pathOf(id),
    inTrash: c.trash.contains(id),
    childCount: node.isFile ? 0 : c.children(id, includeDeleted: true).length,
    versions: node.isFile ? c.versions(id) : const [],
    properties: c.nodeProperties.all(id),
  );
});

/// The previewed version and its content, or why it cannot be read.
final class Preview {
  const Preview(this.version, {this.content, this.error});

  final AmqhoraVersion version;
  final Uint8List? content;

  /// `CORRUPT` (content does not match its hash) or `UNSUPPORTED_VERSION`
  /// (compressed or sealed content this library cannot read yet).
  final AmqhoraException? error;
}

/// The content of the selected version (or the head) of the selected file;
/// `null` for folders and files without content.
final previewProvider = Provider<Preview?>((ref) {
  final c = ref.watch(containerProvider);
  final details = ref.watch(selectedNodeDetailsProvider);
  if (c == null || details == null || !details.node.isFile) return null;
  final id = ref.watch(selectedVersionProvider) ?? details.node.head;
  if (id == null) return null;
  final version = c.version(id)!;
  try {
    return Preview(version, content: c.read(details.node.id, version: id));
  } on AmqhoraException catch (e) {
    return Preview(version, error: e);
  }
});

/// The container's own metadata and a few counts, for the overview.
final class ContainerSummary {
  const ContainerSummary({
    required this.info,
    required this.properties,
    required this.folders,
    required this.files,
    required this.versions,
    required this.bytes,
    required this.inTrash,
  });

  final ContainerInfo info;
  final Map<String, String> properties;
  final int folders;
  final int files;
  final int versions;

  /// The size of every version's content added up (stored once per hash, so
  /// the file on disk can be smaller).
  final int bytes;

  /// Nodes soft-deleted themselves.
  final int inTrash;
}

final containerSummaryProvider = Provider<ContainerSummary?>((ref) {
  final c = ref.watch(containerProvider);
  if (c == null) return null;
  var folders = 0, files = 0, versions = 0, bytes = 0, inTrash = 0;
  void visit(NodeId parent) {
    for (final n in c.children(parent, includeDeleted: true)) {
      if (n.isDeleted) inTrash++;
      if (n.isFolder) {
        folders++;
        visit(n.id);
      } else {
        files++;
        for (final v in c.versions(n.id)) {
          versions++;
          bytes += v.size;
        }
      }
    }
  }

  visit(NodeId.root);
  return ContainerSummary(
    info: c.info,
    properties: c.properties.all,
    folders: folders,
    files: files,
    versions: versions,
    bytes: bytes,
    inTrash: inTrash,
  );
});
