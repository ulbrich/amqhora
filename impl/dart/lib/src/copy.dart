part of 'container.dart';

/// One node a copy makes: the original, the copy's ID and its version's, and
/// the original's previews with their images opened.
typedef _CopyItem = ({AmqhoraNode node, NodeId id, VersionId? version, List<AmqhoraPreview> previews});

/// Copying files and folders.
extension _Copy on AmqhoraContainer {
  /// [AmqhoraContainer.copy].
  NodeId _copy(NodeId node, {required NodeId into, String? newName}) {
    final now = _now();
    return _transaction(() {
      final nodes = _checkCopySource(node, into);
      // how many IDs a copy needs depends on what it copies: a node, then its
      // new version's (SPECIFICATION 3.3)
      final items = [for (final m in nodes) (node: m, id: _ids.next(), version: m.head == null ? null : _ids.next())];
      final plan = _checkCopy(items, into, newName);
      _applyCopy(plan, into, newName, now);
      return plan.first.id;
    });
  }

  /// Order: SPECIFICATION 3.3, `copy`, up to the new IDs. What is copied:
  /// the node and everything below it that is not soft-deleted, a folder
  /// before what is inside it, children by ID.
  List<AmqhoraNode> _checkCopySource(NodeId node, NodeId into) {
    final n = _need(_nodeOrNull(node), AmqhoraErrorCode.notFound, 'No node $node');
    _ensure(!n.isRoot, AmqhoraErrorCode.isRoot, 'The root cannot be copied');
    final p = _need(_nodeOrNull(into), AmqhoraErrorCode.notFound, 'No folder $into');
    _ensure(!p.isFile, AmqhoraErrorCode.notAFolder, 'Node $into is a file');
    return _copyPlan(node);
  }

  /// Order: SPECIFICATION 3.3, `copy`, from the new IDs on. [items] with
  /// their previews.
  List<_CopyItem> _checkCopy(
    List<({AmqhoraNode node, NodeId id, VersionId? version})> items,
    NodeId into,
    String? name,
  ) {
    final top = items.first;
    final fresh = [
      for (final i in items) ...[i.id, ?i.version],
    ];
    _ensure(
      fresh.toSet().length == fresh.length && !fresh.any(_idUsed),
      AmqhoraErrorCode.idTaken,
      'A new ID is in use',
    );
    _ensure(!fresh.any(_idBuried), AmqhoraErrorCode.hardDeleted, 'A new ID belonged to a purged node or version');
    // a node's own name is valid
    _ensure(name == null || isValidName(name), AmqhoraErrorCode.invalidName, AmqhoraContainer._invalidName(name ?? ''));
    _ensure(
      !_isInTrash(top.node.id) && !_isInTrash(into),
      AmqhoraErrorCode.inTrash,
      'The node or the folder is in the trash',
    );
    final stored = [for (final i in items) _previewRows(i.node.id)];
    // sealed names and previews are sealed again
    final needsKey =
        items.any((i) => i.node.isNameSealed) ||
        stored.any((previews) => previews.any((q) => q.isSealed)) ||
        _otherKindOfName(into, top.node.isNameSealed, except: top.id);
    _ensure(!needsKey || _hasKey, AmqhoraErrorCode.notEncrypted, AmqhoraContainer._noKeys);
    _ensure(!needsKey || _key != null, AmqhoraErrorCode.locked, AmqhoraContainer._locked);
    final (plain, mac) = name == null ? _ownName(top.node) : (name, _nameMac(name));
    _ensure(!_nameTaken(into, plain, mac, top.id), AmqhoraErrorCode.nameTaken, 'The name exists in $into');
    // only what is copied counts: soft-deleted nodes below stay behind
    final level = <NodeId, int>{top.node.id: 0};
    for (final i in items.skip(1)) {
      level[i.node.id] = level[i.node.parent]! + 1;
    }
    _ensure(
      _depth(into) + 1 + level.values.reduce(max) <= maxDepth,
      AmqhoraErrorCode.nestedTooDeep,
      'The copy would be more than $maxDepth levels deep',
    );
    return [
      for (final (k, i) in items.indexed)
        (
          node: i.node,
          id: i.id,
          version: i.version,
          previews: [
            for (final q in stored[k])
              AmqhoraPreview(
                node: q.node,
                maxPx: q.maxPx,
                mediaType: q.mediaType,
                image: _previewImage(q),
                createdAt: q.createdAt,
                isSealed: q.isSealed,
              ),
          ],
        ),
    ];
  }

  void _applyCopy(List<_CopyItem> plan, NodeId into, String? name, int now) {
    final top = plan.first.node.id;
    final newIds = {for (final i in plan) i.node.id: i.id};
    for (final (:node, :id, :version, :previews) in plan) {
      final (value, nameMac) = _storedName(id, node.id == top ? name ?? node.name : node.name, node.isNameSealed);
      _run(
        'INSERT INTO nodes (id, parent_id, type, name, name_mac, role, keep_copies, is_deletable, '
        'created_at, updated_at, changed_at) '
        'SELECT ?, ?, type, ?, ?, role, keep_copies, is_deletable, ?, ?, ? FROM nodes WHERE id = ?',
        [id.bytes, (node.id == top ? into : newIds[node.parent]!).bytes, value, nameMac, now, now, now, node.id.bytes],
      );
      if (version != null) {
        _run(
          'INSERT INTO versions (id, node_id, version, blob_hash, media_type, created_at) '
          "SELECT ?, ?, '1', blob_hash, media_type, ? FROM versions WHERE id = ?",
          [version.bytes, id.bytes, now, node.head!.bytes],
        );
        _run('UPDATE nodes SET head_version_id = ? WHERE id = ?', [version.bytes, id.bytes]);
      }
      // after the version: a read-only file takes none
      if (!node.isWritable) _run('UPDATE nodes SET is_writable = 0 WHERE id = ?', [id.bytes]);
      _run(
        'INSERT INTO node_properties (node_id, key, value) SELECT ?, key, value FROM node_properties WHERE node_id = ?',
        [id.bytes, node.id.bytes],
      );
      for (final q in previews) {
        _insertPreview(id, q.maxPx, q.mediaType, q.image, q.isSealed, now);
      }
    }
  }

  /// What a copy of [id] copies: the node and everything below it that is not
  /// soft-deleted, a folder before what is inside it, children by ID. It
  /// walks without recursion, so a tree of any depth fits, and a node it
  /// reaches twice is a cycle in a damaged file: `CORRUPT`.
  List<AmqhoraNode> _copyPlan(NodeId id) {
    final plan = <AmqhoraNode>[];
    final seen = <NodeId>{};
    final todo = [id];
    while (todo.isNotEmpty) {
      final next = todo.removeLast();
      _ensure(seen.add(next), AmqhoraErrorCode.corrupt, 'Node $next is inside itself');
      plan.add(_existing(next));
      final children = [
        for (final row in _select('SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL ORDER BY id', [
          next.bytes,
        ]))
          _id(row['id']),
      ];
      // the first child on top: the plan lists children by ID
      todo.addAll(children.reversed);
    }
    return plan;
  }
}
