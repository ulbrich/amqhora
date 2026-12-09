part of 'container.dart';

/// Copying files and folders.
extension AmqhoraCopy on AmqhoraContainer {
  /// Copies a file or a folder with everything in it into the folder [into],
  /// as [name] or under its own name, and returns the copy's ID.
  ///
  /// A copy is new: new IDs and no history. A file's copy has one version,
  /// "1", with the content and media type of the current version and no
  /// comment or author; a file without content stays without. Flags,
  /// `keepCopies`, app node properties, sealed names and previews are copied;
  /// older versions, soft-deleted nodes and signatures are not. Sealed names
  /// and previews are sealed again for their copies, which needs the key.
  NodeId copy(NodeId node, {required NodeId into, String? name}) {
    final now = _now();
    return _transaction(() {
      final n = _existing(node);
      if (n.isRoot) _fail(AmqhoraErrorCode.isRoot, 'The root cannot be copied');
      final p = this.node(into) ?? _fail(AmqhoraErrorCode.notFound, 'No folder $into');
      if (p.isFile) _fail(AmqhoraErrorCode.notAFolder, 'Node $into is a file');
      // the order of the specification: a node, then its new version's ID
      final plan = [for (final m in _copyPlan(node)) (m, _ids.next(), m.head == null ? null : _ids.next())];
      final fresh = [
        for (final (_, id, vid) in plan) ...[id, ?vid],
      ];
      if (fresh.toSet().length != fresh.length || fresh.any(_idUsed)) {
        _fail(AmqhoraErrorCode.idTaken, 'A new ID is in use');
      }
      if (fresh.any(_idBuried)) _fail(AmqhoraErrorCode.hardDeleted, 'A new ID belonged to a purged node or version');
      if (name != null) _checkName(name); // a node's own name is valid
      if (isInTrash(node) || isInTrash(into)) _fail(AmqhoraErrorCode.inTrash, 'The node or the folder is in the trash');
      final top = plan.first.$2;
      if (plan.any((e) => e.$1.isNameSealed || _previewRows(e.$1.id).any((q) => q.isSealed))) _requireKey();
      _keyForName(false, into, n.isNameSealed, top);
      final (plain, mac) = name == null ? _ownName(n) : (name, _nameMac(name));
      if (_nameTaken(into, plain, mac, top)) _fail(AmqhoraErrorCode.nameTaken, 'The name exists in $into');
      // only what is copied counts: soft-deleted nodes below stay behind
      final level = <NodeId, int>{node: 0};
      for (final (m, _, _) in plan.skip(1)) {
        level[m.id] = level[m.parent]! + 1;
      }
      if (_depth(into) + 1 + level.values.reduce(max) > maxDepth) {
        _fail(AmqhoraErrorCode.nestedTooDeep, 'The copy would be more than $maxDepth levels deep');
      }
      final newIds = {for (final (m, id, _) in plan) m.id: id};
      for (final (m, id, vid) in plan) {
        final (value, nameMac) = _storedName(id, m.id == node ? name ?? m.name : m.name, m.isNameSealed);
        _db.execute(
          'INSERT INTO nodes (id, parent_id, type, name, name_mac, role, keep_copies, is_deletable, '
          'created_at, updated_at, changed_at) '
          'SELECT ?, ?, type, ?, ?, role, keep_copies, is_deletable, ?, ?, ? FROM nodes WHERE id = ?',
          [id.bytes, (m.id == node ? into : newIds[m.parent]!).bytes, value, nameMac, now, now, now, m.id.bytes],
        );
        if (vid != null) {
          _db.execute(
            'INSERT INTO versions (id, node_id, version, blob_hash, media_type, created_at) '
            "SELECT ?, ?, '1', blob_hash, media_type, ? FROM versions WHERE id = ?",
            [vid.bytes, id.bytes, now, m.head!.bytes],
          );
          _db.execute('UPDATE nodes SET head_version_id = ? WHERE id = ?', [vid.bytes, id.bytes]);
        }
        // after the version: a read-only file takes none
        if (!m.isWritable) _db.execute('UPDATE nodes SET is_writable = 0 WHERE id = ?', [id.bytes]);
        _db.execute(
          'INSERT INTO node_properties (node_id, key, value) SELECT ?, key, value FROM node_properties WHERE node_id = ?',
          [id.bytes, m.id.bytes],
        );
        for (final q in _previewRows(m.id)) {
          _insertPreview(id, q.maxPx, q.mediaType, _previewImage(q), q.isSealed, now);
        }
      }
      return top;
    });
  }

  /// What a copy of [id] copies: the node and everything below it that is not
  /// soft-deleted, a folder before what is inside it, children by ID.
  List<AmqhoraNode> _copyPlan(NodeId id) => [
    _existing(id),
    for (final row in _db.select('SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL ORDER BY id', [
      id.bytes,
    ]))
      ..._copyPlan(_id(row['id'])),
  ];
}
