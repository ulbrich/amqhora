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
/// The container runs on an isolate of its own ([AmqhoraIsolate]), so the
/// UI never waits for the file or for hashing. Everything derived from it
/// is a `FutureProvider` that asks for all it needs in one call, which runs
/// in one read transaction there. The functions that run on the container's
/// isolate are top-level ([loadTreeRows] and the others), so that what they
/// capture can be sent there.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'container_source.dart';
import 'ui/format.dart';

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
///
/// A reload, not a refresh: Riverpod 3 would otherwise keep the last state
/// (the container it closes, or the last error) while the source opens again.
void openContainerSource(WidgetRef ref, ContainerSource source) {
  if (ref.read(sourceProvider) == source) {
    ref.invalidate(openedContainerProvider, asReload: true);
  } else {
    ref.read(sourceProvider.notifier).open(source);
  }
}

/// How a source is opened; tests replace it with an in-memory container.
final openerProvider = Provider<Future<OpenedContainer> Function(ContainerSource)>((ref) => openSource);

/// The open container. Changing the source closes the previous one, and also
/// one still opening, once it is open. A file that cannot be opened is
/// reported, never retried.
final openedContainerProvider = FutureProvider<OpenedContainer>((ref) async {
  final source = ref.watch(sourceProvider);
  final opener = ref.watch(openerProvider);
  // registered before the wait: an open given up meanwhile is closed too
  var disposed = false;
  OpenedContainer? opened;
  ref.onDispose(() {
    disposed = true;
    if (opened case final o?) _closeInBackground(o);
  });
  final o = opened = await opener(source);
  if (disposed) _closeInBackground(o);
  return o;
}, retry: noRetry);

/// Closes [o] without waiting: nobody is left to tell if that fails, so the
/// failure is logged, not left to the zone as an uncaught error.
void _closeInBackground(OpenedContainer o) =>
    unawaited(o.close().catchError((Object e, StackTrace s) => debugPrint('Closing ${o.source} failed: $e\n$s')));

/// The open container, or `null` while one is opening or failed to open:
/// never the one before, which is closed by then (Riverpod keeps it as the
/// value while the next one opens).
final containerProvider = Provider<AmqhoraIsolate?>(
  (ref) => switch (ref.watch(openedContainerProvider)) {
    AsyncData(isLoading: false, :final value) => value.container,
    _ => null,
  },
);

/// The error to show for [loaded]: none while it loads again, although
/// Riverpod keeps the last error until the new result is there.
Object? currentError(AsyncValue<Object?> loaded) => loaded.isLoading ? null : loaded.error;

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

/// Reads of the container fail the same way again (a damaged, closed or
/// locked container): they are shown, never retried.
Duration? noRetry(int retryCount, Object error) => null;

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
final treeRowsProvider = FutureProvider<List<TreeRow>>((ref) async {
  final c = ref.watch(containerProvider);
  final showTrash = ref.watch(showTrashProvider);
  final expanded = ref.watch(expandedProvider);
  if (c == null) return const [];
  return loadTreeRows(c, showTrash: showTrash, expanded: expanded);
}, retry: noRetry);

/// The visible rows of the tree, read in one transaction.
Future<List<TreeRow>> loadTreeRows(AmqhoraIsolate c, {required bool showTrash, required Set<NodeId> expanded}) =>
    c.run((container) => container.readTransaction(() => _treeRows(container, showTrash, expanded)));

List<TreeRow> _treeRows(AmqhoraContainer c, bool showTrash, Set<NodeId> expanded) {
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
          mediaType: n.head == null ? null : _orNull(() => c.version(n.head!).mediaType),
        ),
      );
      if (grandchildren && expanded.contains(n.id)) visit(n.id, depth + 1, inTrash);
    }
  }

  visit(NodeId.root, 0, false);
  return rows;
}

/// What [lookup] finds, or `null` if it throws `NOT_FOUND`.
T? _orNull<T>(T Function() lookup) {
  try {
    return lookup();
  } on AmqhoraException catch (e) {
    if (e.code == AmqhoraErrorCode.notFound) return null;
    rethrow;
  }
}

/// What [read] gives, or `null` if it throws `LOCKED`: the browser never
/// unlocks a container.
T? _unlessLocked<T>(T Function() read) {
  try {
    return read();
  } on AmqhoraException catch (e) {
    if (e.code == AmqhoraErrorCode.locked) return null;
    rethrow;
  }
}

/// The folders of the container, for "expand all".
final allFolderIdsProvider = FutureProvider<List<NodeId>>((ref) async {
  final c = ref.watch(containerProvider);
  if (c == null) return const [];
  return loadFolderIds(c);
}, retry: noRetry);

/// Every folder, in the trash too, read in one transaction.
Future<List<NodeId>> loadFolderIds(AmqhoraIsolate c) => c.run(_folderIds);

List<NodeId> _folderIds(AmqhoraContainer c) => c.readTransaction(() {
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

  /// `/`-separated from the root, e.g. `Docs/Design notes.md`; `null` when a
  /// name on it is sealed, which the locked container cannot read.
  final String? path;
  final bool inTrash;

  /// Folders: direct children, soft-deleted ones included.
  final int childCount;

  /// Files: every version, oldest first.
  final List<AmqhoraVersion> versions;

  /// The node's properties by key, e.g. `title` and `purpose`.
  final Map<String, String> properties;
}

/// The details of the selected node, or `null` when none is selected.
final selectedNodeDetailsProvider = FutureProvider<NodeDetails?>((ref) async {
  final c = ref.watch(containerProvider);
  final id = ref.watch(selectedNodeProvider);
  if (c == null || id == null) return null;
  return loadNodeDetails(c, id);
}, retry: noRetry);

/// The details of [id], read in one transaction; `null` if there is no such
/// node.
Future<NodeDetails?> loadNodeDetails(AmqhoraIsolate c, NodeId id) => c.run((container) => _nodeDetails(container, id));

NodeDetails? _nodeDetails(AmqhoraContainer c, NodeId id) => c.readTransaction(() {
  final node = _orNull(() => c.node(id));
  if (node == null) return null;
  return NodeDetails(
    node: node,
    path: _unlessLocked(() => c.pathOf(id)),
    inTrash: c.trash.contains(id),
    childCount: node.isFile ? 0 : c.children(id, includeDeleted: true).length,
    versions: node.isFile ? c.versions(id) : const [],
    properties: c.nodeProperties.all(id),
  );
});

/// The previewed version and its content, or why it cannot be read.
final class Preview {
  const Preview(this.version, {this.content, this.error, this.tooLarge = false});

  final AmqhoraVersion version;

  /// The content, or its first [previewTextBytes] bytes for text and binary
  /// content; `null` with an [error] or if [tooLarge].
  final Uint8List? content;

  /// `CORRUPT` (content that does not match its hash), `LOCKED` (sealed
  /// content: the browser never unlocks a container) or
  /// `UNSUPPORTED_VERSION` (compressed content, which this library cannot
  /// read yet); or a failure without a code, such as content that changed
  /// while it was read.
  final AmqhoraFailure? error;

  /// A picture larger than [previewImageBytes], which is not read.
  final bool tooLarge;
}

/// Text and hex dumps show at most this much of the content.
const previewTextBytes = 64 * 1024;

/// Pictures larger than this are not shown.
const previewImageBytes = 32 * 1024 * 1024;

/// The content of the selected version (or the head) of the selected file;
/// `null` for folders and files without content. Reads only what is shown.
final previewProvider = FutureProvider<Preview?>((ref) async {
  final c = ref.watch(containerProvider);
  final selected = ref.watch(selectedVersionProvider);
  final details = await ref.watch(selectedNodeDetailsProvider.future);
  if (c == null || details == null || !details.node.isFile) return null;
  final id = selected ?? details.node.head;
  if (id == null) return null;
  return loadPreview(c, details.node.id, id);
}, retry: noRetry);

/// The version [version] of [file] and what a preview shows of it.
Future<Preview> loadPreview(AmqhoraIsolate c, NodeId file, VersionId version) =>
    c.run((container) => _preview(container, file, version));

/// The version and the stream are read in two transactions: [AmqhoraContainer.openRead]
/// reads chunk by chunk, outside the synchronous [AmqhoraContainer.readTransaction].
/// A version gone in between makes the stream fail, which [Preview.error] shows.
Future<Preview> _preview(AmqhoraContainer c, NodeId file, VersionId id) async {
  final version = c.version(id);
  final image = contentKind(version.mediaType) == ContentKind.image;
  if (image && version.size > previewImageBytes) return Preview(version, tooLarge: true);
  final end = image ? version.size : min(version.size, previewTextBytes);
  try {
    final content = BytesBuilder(copy: false);
    await for (final chunk in c.openRead(file, version: id, end: end)) {
      content.add(chunk);
    }
    return Preview(version, content: content.takeBytes());
  } on AmqhoraFailure catch (e) {
    return Preview(version, error: e);
  }
}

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

final containerSummaryProvider = FutureProvider<ContainerSummary?>((ref) async {
  final c = ref.watch(containerProvider);
  if (c == null) return null;
  return loadSummary(c);
}, retry: noRetry);

/// The overview of the container, read in one transaction.
Future<ContainerSummary> loadSummary(AmqhoraIsolate c) => c.run(_summary);

ContainerSummary _summary(AmqhoraContainer c) => c.readTransaction(() {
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
