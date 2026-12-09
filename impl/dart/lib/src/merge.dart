part of 'container.dart';

/// What [AmqhoraMerge.merge] fixed; [value] is the name every implementation
/// uses, e.g. `too_deep`.
enum AmqhoraConflictKind {
  /// A file was changed in both copies: the head is one copy's version, the
  /// other's stays a branch tip.
  branch('branch'),

  /// A node got a suffix such as ` (2)`.
  renamed('renamed'),

  /// A node moved to the root: it closed a cycle.
  cycle('cycle'),

  /// A node moved to the root: it was too deep.
  tooDeep('too_deep'),

  /// A node moved to the root: its folder is gone.
  orphaned('orphaned'),

  /// A version got a new version string.
  renumbered('renumbered'),

  /// A head came back from the trash.
  restored('restored'),

  /// A signature no longer matched and was removed.
  unsigned('unsigned');

  const AmqhoraConflictKind(this.value);

  final String value;
}

/// A conflict that [AmqhoraMerge.merge] fixed: what happened, and to which
/// node, version or signature.
final class AmqhoraConflict {
  const AmqhoraConflict(this.kind, this.id);

  final AmqhoraConflictKind kind;

  /// The node, version or signature.
  final NodeId id;

  @override
  bool operator ==(Object other) => other is AmqhoraConflict && other.kind == kind && other.id == id;

  @override
  int get hashCode => Object.hash(kind, id);

  @override
  String toString() => '${kind.value} $id';
}

/// Merging two copies of a container (README section 6, `spec/Amqhora/Merge.lean`).
extension AmqhoraMerge on AmqhoraContainer {
  /// Merges [other], another copy of this container, into this one, in one
  /// transaction, and returns the conflicts it fixed. [other] does not
  /// change. The result does not depend on which copy merges which:
  /// `a.merge(b)` leaves `a` as `b.merge(a)` leaves `b`, and merging again
  /// changes nothing. Only what differs is written.
  ///
  /// Fails with `OTHER_CONTAINER` for another container, `WRONG_KEY` if the
  /// copies have different data keys, and `LOCKED` if they have keys and
  /// neither is unlocked. Afterwards this container is unlocked if either
  /// was. Taking the key of [other] that way needs to run outside a
  /// transaction of the caller ([StateError]): a rollback could not take it
  /// back.
  List<AmqhoraConflict> merge(AmqhoraContainer other) {
    if (identical(other, this)) return const [];
    if (_key == null && other._key != null && !_db.autocommit) {
      throw StateError('Merge into a locked copy outside a transaction');
    }
    final before = _key;
    try {
      return _transaction(() {
        if (info.containerId != other.info.containerId) {
          _fail(AmqhoraErrorCode.otherContainer, 'The copies belong to different containers');
        }
        Uint8List? keyIdOf(AmqhoraContainer c) =>
            c._db.select('SELECT key_id FROM encryption_keys LIMIT 1').firstOrNull?['key_id'] as Uint8List?;
        final mine = keyIdOf(this), theirs = keyIdOf(other);
        if (mine != null && theirs != null && !_sameBytes(mine, theirs)) {
          _fail(AmqhoraErrorCode.wrongKey, 'The copies have different data keys');
        }
        final key = _key ?? other._key;
        if ((mine != null || theirs != null) && key == null) _fail(AmqhoraErrorCode.locked, 'Both copies are locked');
        if (_key == null && key != null) _key = DataKey(Uint8List.fromList(key.id), Uint8List.fromList(key.key));
        final a = _MergeCopy.load(this, _key), b = _MergeCopy.load(other, _key);
        final merged = _MergeResult.of(a, b, this);
        _applyMerge(merged, a, b, other);
        return merged.conflicts;
      });
    } catch (_) {
      if (!identical(_key, before)) {
        _key?.wipe();
        _key = before;
      }
      rethrow;
    }
  }

  /// Writes [m] over this copy ([a]), only what differs; new content comes
  /// from [other] ([b]).
  void _applyMerge(_MergeResult m, _MergeCopy a, _MergeCopy b, AmqhoraContainer other) {
    // The guards of single operations do not hold halfway through a merge
    // (a new file in a folder in the trash, a version for a read-only
    // file); they come back, unchanged, before the transaction ends.
    const guards = [
      'nodes_parent_insert',
      'nodes_parent_update',
      'versions_insert_check',
      'versions_immutable',
      'versions_soft_delete',
      'nodes_head_check',
      'nodes_soft_delete',
      'nodes_hard_delete',
    ];
    final saved = [
      for (final row in _db.select(
        "SELECT name, sql FROM sqlite_schema WHERE type = 'trigger' AND name IN (${guards.map((_) => '?').join(', ')})",
        guards,
      ))
        row['sql'] as String,
    ];
    for (final g in guards) {
      _db.execute('DROP TRIGGER IF EXISTS $g');
    }
    _writeContent(m, a, b, other); // first: versions refer to it
    _writeNodes(m, a);
    _writeNodeProperties(m, a);
    _writeVersions(m, a);
    for (final hash in m.droppedBlobs) {
      _db.execute('DELETE FROM blobs WHERE hash = ?', [_hexToBytes(hash)]);
    }
    _writePreviews(m, a);
    _writeSignatures(m, a);
    for (final MapEntry(:key, :value) in m.properties.entries) {
      if (a.properties[key] == value) continue;
      _db.execute('INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)', [key, value]);
    }
    for (final MapEntry(key: id, value: r) in b.keys.entries) {
      if (a.keys.containsKey(id)) continue;
      _db.execute(
        'INSERT INTO encryption_keys (id, key_id, kdf, kdf_params, wrapped_key, label, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?, ?)',
        [r['id'], r['key_id'], r['kdf'], r['kdf_params'], r['wrapped_key'], r['label'], r['created_at']],
      );
    }
    _writeTombstones(m, a);
    for (final sql in saved) {
      _db.execute(sql);
    }
  }

  /// Step 9, content: what only [b] has, copied one chunk at a time and as
  /// stored (sealed, and with its compression).
  void _writeContent(_MergeResult m, _MergeCopy a, _MergeCopy b, AmqhoraContainer other) {
    for (final MapEntry(key: hash, value: blob) in b.blobs.entries) {
      if (a.blobs.containsKey(hash) || m.droppedBlobs.contains(hash)) continue;
      final h = _hexToBytes(hash);
      _db.execute('INSERT INTO blobs (hash, size, compression, encryption) VALUES (?, ?, ?, ?)', [
        h,
        blob.size,
        blob.compression,
        blob.sealed ? 'xchacha20poly1305' : null,
      ]);
      final insert = _db.prepare('INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)');
      try {
        for (final chunk in other._storedChunks(h)) {
          insert.execute([
            h,
            chunk.seq,
            chunk.size,
            chunk.data ?? _fail(AmqhoraErrorCode.corrupt, 'Chunk ${chunk.seq} of $hash is missing in the other copy'),
          ]);
        }
      } finally {
        insert.close();
      }
    }
  }

  /// Steps 3 and 4: nodes. What moves, is renamed, changes its trash state
  /// or goes is first taken out of the unique names (`deleted_at` -1, with
  /// the guards off), so no step trips over them.
  void _writeNodes(_MergeResult m, _MergeCopy a) {
    for (final n in a.nodes.values) {
      final f = m.nodes[n.id];
      if (n.kind == 'root') continue;
      if (f == null || f.parent != n.parent || f.name != n.name || f.deletedAt != n.deletedAt || f.sealed != n.sealed) {
        // out of the unique names until its final row is written
        _db.execute('UPDATE nodes SET deleted_at = -1 WHERE id = ?', [n.id.bytes]);
      }
    }
    final depth = <NodeId, int>{};
    int depthOf(NodeId id) => depth[id] ??= m.nodes[id]!.parent == null ? 0 : depthOf(m.nodes[id]!.parent!) + 1;
    final added = [
      for (final n in m.nodes.values)
        if (!a.nodes.containsKey(n.id)) n,
    ]..sort((x, y) => depthOf(x.id).compareTo(depthOf(y.id)));
    for (final n in added) {
      _db.execute(
        'INSERT INTO nodes (id, parent_id, type, name, role, created_at, updated_at, changed_at, deleted_at) '
        "VALUES (?, ?, ?, 'merge', ?, ?, ?, ?, -1)",
        [n.id.bytes, n.parent?.bytes, n.kind, n.row['role'], n.createdAt, n.updatedAt, n.changedAt],
      );
    }
    for (final n in m.nodes.values) {
      final x = a.nodes[n.id];
      if (x != null && n.sameRow(x)) continue;
      final (name, mac) = n.storedName(this);
      _db.execute(
        'UPDATE nodes SET parent_id = ?, name = ?, name_mac = ?, role = ?, keep_copies = ?, is_writable = ?, '
        'is_deletable = ?, change_count = ?, created_at = ?, updated_at = ?, changed_at = ?, deleted_at = ? WHERE id = ?',
        [
          n.parent?.bytes,
          name,
          mac,
          n.row['role'],
          n.keep,
          n.writable ? 1 : 0,
          n.deletable ? 1 : 0,
          n.changeCount,
          n.createdAt,
          n.updatedAt,
          n.changedAt,
          n.deletedAt,
          n.id.bytes,
        ],
      );
    }
    for (final id in a.nodes.keys) {
      if (!m.nodes.containsKey(id)) _db.execute('DELETE FROM nodes WHERE id = ?', [id.bytes]);
    }
  }

  /// Step 9, node properties: what differs from this copy's. Those of
  /// removed nodes went with them.
  void _writeNodeProperties(_MergeResult m, _MergeCopy a) {
    for (final MapEntry(key: (node, key), :value) in m.nodeProperties.entries) {
      if (a.nodeProperties.containsKey((node, key)) && _cmpValue(a.nodeProperties[(node, key)], value) == 0) continue;
      _db.execute('INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)', [
        node.bytes,
        key,
        value,
      ]);
    }
  }

  /// Steps 5 to 8: versions and heads. A version string that changes or
  /// goes first becomes one no final string can be (two numbers), so the
  /// unique strings hold; then new versions, parents first; then the
  /// changes; then what goes.
  void _writeVersions(_MergeResult m, _MergeCopy a) {
    // two-part strings are never generated, but a damaged copy may hold some
    final stored = {for (final v in a.versions.values) v.version, for (final v in m.versions.values) v.version};
    var temporary = 0;
    for (final v in a.versions.values) {
      if (m.versions[v.id]?.version != v.version) {
        while (stored.contains('1.${++temporary}')) {}
        _db.execute('UPDATE versions SET version = ? WHERE id = ?', ['1.$temporary', v.id.bytes]);
      }
    }
    // inserted without parents, which are set below, so in any order
    for (final v in m.versions.values.where((v) => !a.versions.containsKey(v.id))) {
      _db.execute(
        'INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, '
        'created_at, deleted_at) VALUES (?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)',
        [
          v.id.bytes,
          v.node.bytes,
          v.version,
          _hexToBytes(v.hash),
          v.mediaType,
          v.row['comment'],
          v.row['created_by'],
          v.createdAt,
          v.deletedAt,
        ],
      );
    }
    for (final v in m.versions.values) {
      final x = a.versions[v.id];
      if (x != null && v.sameRow(x)) continue;
      _db.execute(
        'UPDATE versions SET parent_id = ?, version = ?, blob_hash = ?, comment = ?, created_by = ?, deleted_at = ? '
        'WHERE id = ?',
        [
          v.parent?.bytes,
          v.version,
          _hexToBytes(v.hash),
          v.row['comment'],
          v.row['created_by'],
          v.deletedAt,
          v.id.bytes,
        ],
      );
    }
    for (final n in m.nodes.values) {
      if (n.kind == 'file' && n.head != a.nodes[n.id]?.head) {
        _db.execute('UPDATE nodes SET head_version_id = ? WHERE id = ?', [n.head?.bytes, n.id.bytes]);
      }
    }
    final gone = [
      for (final id in a.versions.keys)
        if (!m.versions.containsKey(id)) id.bytes,
    ];
    for (final id in gone) {
      _db.execute('UPDATE versions SET parent_id = NULL WHERE id = ?', [id]);
    }
    for (final id in gone) {
      _db.execute('DELETE FROM versions WHERE id = ?', [id]);
    }
  }

  /// Step 9, previews: what differs from this copy's; previews of sealed
  /// content are sealed.
  void _writePreviews(_MergeResult m, _MergeCopy a) {
    final keep = <(NodeId, int)>{};
    for (final p in m.previews) {
      keep.add((p.node, p.maxPx));
      final plain = p.row['encryption'] == null;
      final x = a.previews[(p.node, p.maxPx)];
      if (x != null && identical(x.row, p.row) && p.sealed == !plain) continue;
      _db.execute(
        'INSERT OR REPLACE INTO previews (node_id, max_px, media_type, encryption, data, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?)',
        [
          p.node.bytes,
          p.maxPx,
          p.mediaType,
          p.sealed ? 'xchacha20poly1305' : null,
          p.sealed && plain
              ? _seal(sealContext('previews.data', [p.node.bytes, be32(p.maxPx)]), p.image)
              : p.row['data'],
          p.createdAt,
        ],
      );
    }
    for (final (node, maxPx) in a.previews.keys) {
      if (!keep.contains((node, maxPx))) {
        _db.execute('DELETE FROM previews WHERE node_id = ? AND max_px = ?', [node.bytes, maxPx]);
      }
    }
  }

  void _writeSignatures(_MergeResult m, _MergeCopy a) {
    for (final id in a.signatures.keys) {
      if (!m.signatures.containsKey(id)) _db.execute('DELETE FROM signatures WHERE id = ?', [id.bytes]);
    }
    for (final g in m.signatures.values) {
      if (identical(a.signatures[g.id]?.row, g.row)) continue;
      final r = g.row;
      _db.execute(
        'INSERT OR REPLACE INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [
          r['id'],
          r['scope'],
          r['version_id'],
          r['scheme'],
          r['signer'],
          r['public_key'],
          r['payload'],
          r['signature'],
          r['created_at'],
        ],
      );
    }
  }

  /// Step 2, tombstones: those this copy does not have as they are. Removing
  /// nodes and versions above wrote tombstones too (a trigger), possibly with
  /// a temporary version string; those are written again here.
  void _writeTombstones(_MergeResult m, _MergeCopy a) {
    for (final t in m.tombstones) {
      final mine = t.node == null ? a.nodeTombstones.contains(t.id) : a.versionTombstones[t.id] == t;
      if (mine) continue;
      _db.execute('INSERT OR REPLACE INTO tombstones (id, kind, node_id, version) VALUES (?, ?, ?, ?)', [
        t.id.bytes,
        t.node == null ? 'node' : 'version',
        t.node?.bytes,
        t.version,
      ]);
    }
  }
}

/// One node as a merge sees it, with the stored row it came from.
final class _MNode {
  _MNode(this.row, this.name, this.sealed)
    : id = _id(row['id']),
      parent = row['parent_id'] == null ? null : _id(row['parent_id']),
      kind = row['type'] as String,
      head = row['head_version_id'] == null ? null : _id(row['head_version_id']),
      writable = row['is_writable'] == 1,
      deletable = row['is_deletable'] == 1,
      keep = row['keep_copies'] as int?,
      changeCount = row['change_count'] as int,
      createdAt = row['created_at'] as int,
      updatedAt = row['updated_at'] as int,
      changedAt = row['changed_at'] as int,
      deletedAt = row['deleted_at'] as int?;

  _MNode._copy(_MNode n)
    : row = n.row,
      id = n.id,
      parent = n.parent,
      kind = n.kind,
      name = n.name,
      sealed = n.sealed,
      head = n.head,
      writable = n.writable,
      deletable = n.deletable,
      keep = n.keep,
      changeCount = n.changeCount,
      createdAt = n.createdAt,
      updatedAt = n.updatedAt,
      changedAt = n.changedAt,
      deletedAt = n.deletedAt;

  final Map<String, Object?> row;
  final NodeId id;
  NodeId? parent;
  final String kind;
  String name;
  bool sealed;
  VersionId? head;
  bool writable, deletable;
  int? keep;
  int changeCount, createdAt, updatedAt, changedAt;
  int? deletedAt;

  /// Whether the stored row of [x], this node in the copy being merged
  /// into, already holds what this node holds.
  bool sameRow(_MNode x) =>
      x.parent == parent &&
      x.name == name &&
      x.sealed == sealed &&
      x.row['role'] == row['role'] &&
      x.keep == keep &&
      x.writable == writable &&
      x.deletable == deletable &&
      x.changeCount == changeCount &&
      x.createdAt == createdAt &&
      x.updatedAt == updatedAt &&
      x.changedAt == changedAt &&
      x.deletedAt == deletedAt;

  /// The `name` and `name_mac` to store: the row's own if the name did not
  /// change, else sealed anew or plain.
  (Object, Uint8List?) storedName(AmqhoraContainer c) {
    final stored = row['name'];
    final same = sealed == stored is Uint8List && name == c._openText(sealContext('nodes.name', [id.bytes]), stored);
    if (same) return (stored!, row['name_mac'] as Uint8List?);
    return c._storedName(id, name, sealed);
  }
}

/// One version as a merge sees it, with the stored row its content came from.
final class _MVersion {
  _MVersion(this.row, this.comment, this.createdBy, this.size, this.sealed)
    : id = _id(row['id']),
      node = _id(row['node_id']),
      parent = row['parent_id'] == null ? null : _id(row['parent_id']),
      version = row['version'] as String,
      hash = _hex(row['blob_hash']),
      mediaType = row['media_type'] as String,
      createdAt = row['created_at'] as int,
      deletedAt = row['deleted_at'] as int?;

  _MVersion._copy(_MVersion v)
    : row = v.row,
      id = v.id,
      node = v.node,
      parent = v.parent,
      version = v.version,
      hash = v.hash,
      size = v.size,
      mediaType = v.mediaType,
      comment = v.comment,
      createdBy = v.createdBy,
      createdAt = v.createdAt,
      deletedAt = v.deletedAt,
      sealed = v.sealed;

  final Map<String, Object?> row;
  final VersionId id;
  final NodeId node;
  VersionId? parent;
  String version;
  final String hash;
  final int size;
  final String mediaType;
  final String? comment, createdBy;
  final int createdAt;
  int? deletedAt;
  final bool sealed;

  /// Whether the stored row of [x], this version in the copy being merged
  /// into, already holds what this version holds.
  bool sameRow(_MVersion x) =>
      x.parent == parent &&
      x.version == version &&
      x.hash == hash &&
      x.deletedAt == deletedAt &&
      _cmpValue(x.row['comment'], row['comment']) == 0 &&
      _cmpValue(x.row['created_by'], row['created_by']) == 0;

  AmqhoraVersion get public => AmqhoraVersion(
    id: id,
    file: node,
    parent: parent,
    label: version,
    hash: hash,
    size: size,
    mediaType: mediaType,
    comment: comment,
    createdBy: createdBy,
    createdAt: _time(createdAt),
    deletedAt: deletedAt == null ? null : _time(deletedAt),
    isSealed: sealed,
  );
}

typedef _MTombstone = ({NodeId id, NodeId? node, String? version});
typedef _MPreview = ({NodeId node, int maxPx, String mediaType, Uint8List image, int createdAt, bool sealed, Row row});

/// A signature; [payload] holds the exact signed bytes.
typedef _MSignature = ({NodeId id, VersionId? version, Uint8List payload, Map<String, Object?> row});

/// Everything of one copy a merge needs, plain text where it is sealed.
final class _MergeCopy {
  _MergeCopy._();

  final nodes = <NodeId, _MNode>{};
  final versions = <VersionId, _MVersion>{};
  final nodeTombstones = <NodeId>{};
  final versionTombstones = <NodeId, _MTombstone>{};
  final blobs = <String, ({int size, String? compression, bool sealed})>{};
  final previews = <(NodeId, int), _MPreview>{};
  final signatures = <NodeId, _MSignature>{};
  final properties = <String, String>{};
  final nodeProperties = <(NodeId, String), Object?>{};
  final keys = <NodeId, Map<String, Object?>>{};

  /// Reads [c] with [key], which opens what is sealed in either copy.
  static _MergeCopy load(AmqhoraContainer c, DataKey? key) {
    final own = c._key;
    c._key = key;
    try {
      return c._transaction(write: false, () {
        final m = _MergeCopy._();
        for (final row in selectExact(c._db, AmqhoraContainer._nodeSelect)) {
          final n = _MNode(
            row,
            c._openText(sealContext('nodes.name', [row['id'] as Uint8List]), row['name']) ?? '',
            row['name'] is Uint8List,
          );
          m.nodes[n.id] = n;
        }
        for (final row in selectExact(c._db, '${AmqhoraContainer._versionSelect} WHERE b.hash IS NOT NULL')) {
          final id = row['id'] as Uint8List;
          final v = _MVersion(
            row,
            c._openText(sealContext('versions.comment', [id]), row['comment']),
            c._openText(sealContext('versions.created_by', [id]), row['created_by']),
            row['size'] as int,
            row['sealed'] == 1,
          );
          m.versions[v.id] = v;
        }
        for (final row in selectExact(
          c._db,
          'SELECT id, ${exactColumn('kind')}, node_id, ${exactColumn('version')} FROM tombstones',
        )) {
          final id = _id(row['id']);
          if (row['kind'] == 'node') {
            m.nodeTombstones.add(id);
          } else {
            m.versionTombstones[id] = (id: id, node: _id(row['node_id']), version: row['version'] as String);
          }
        }
        for (final row in c._db.select('SELECT hash, size, compression, encryption FROM blobs')) {
          m.blobs[_hex(row['hash'])] = (
            size: row['size'] as int,
            compression: row['compression'] as String?,
            sealed: row['encryption'] != null,
          );
        }
        for (final row in c._db.select('SELECT * FROM previews')) {
          final node = _id(row['node_id']);
          final sealed = row['encryption'] != null;
          final data = row['data'] as Uint8List;
          m.previews[(node, row['max_px'] as int)] = (
            node: node,
            maxPx: row['max_px'] as int,
            mediaType: row['media_type'] as String,
            image: sealed
                ? c._open(sealContext('previews.data', [node.bytes, be32(row['max_px'] as int)]), data)
                : data,
            createdAt: row['created_at'] as int,
            sealed: sealed,
            row: row,
          );
        }
        for (final row in selectExact(
          c._db,
          'SELECT id, scope, version_id, scheme, ${exactColumn('signer')}, public_key, payload, signature, created_at '
          'FROM signatures',
        )) {
          final id = _id(row['id']);
          m.signatures[id] = (
            id: id,
            version: row['version_id'] == null ? null : _id(row['version_id']),
            payload: row['payload'] as Uint8List,
            row: row,
          );
        }
        for (final row in selectExact(c._db, AmqhoraContainer._propertySelect)) {
          m.properties[row['key'] as String] = row['value'] as String;
        }
        for (final row in selectExact(
          c._db,
          'SELECT node_id, ${exactColumn('key')}, ${exactColumn('value')} FROM node_properties',
        )) {
          m.nodeProperties[(_id(row['node_id']), row['key'] as String)] = row['value'];
        }
        for (final row in selectExact(
          c._db,
          'SELECT id, key_id, kdf, ${exactColumn('kdf_params')}, wrapped_key, ${exactColumn('label')}, created_at '
          'FROM encryption_keys',
        )) {
          m.keys[_id(row['id'])] = row;
        }
        return m;
      });
    } finally {
      c._key = own;
    }
  }
}

/// The merged state and its conflicts, computed as `merge` in
/// `spec/Amqhora/Merge.lean` does, in the steps of README section 6.
final class _MergeResult {
  _MergeResult._(this.a, this.b, this.c);

  final _MergeCopy a, b;
  final AmqhoraContainer c;

  /// Sorted by ID, like every list the model builds.
  final nodes = <NodeId, _MNode>{};
  final versions = <VersionId, _MVersion>{};
  final tombstones = <_MTombstone>[];
  var previews = <_MPreview>[];
  final signatures = <NodeId, _MSignature>{};
  final properties = <String, String>{};
  final nodeProperties = <(NodeId, String), Object?>{};
  final conflicts = <AmqhoraConflict>[];

  /// Plain content the merged copy no longer keeps.
  final droppedBlobs = <String>{};

  /// The versions of each file, from step 6 on.
  final _byFile = <NodeId, List<_MVersion>>{};

  /// Step 2: hard-deleted nodes, and versions with their strings.
  final _deadNodes = <NodeId>{};
  final _deadVersions = <NodeId, _MTombstone>{};

  /// The version tombstones of the merged copy, from step 5 on, and their
  /// version strings by file.
  final _versionTombstones = <_MTombstone>[];
  final _buried = <NodeId, Set<String>>{};

  /// Every signature of either copy (step 5) and by version.
  final _allSignatures = <NodeId, _MSignature>{};
  final _signaturesOf = <VersionId, List<_MSignature>>{};

  static _MergeResult of(_MergeCopy a, _MergeCopy b, AmqhoraContainer c) => _MergeResult._(a, b, c).._run();

  void _run() {
    _mergeTombstones();
    _mergeNodes();
    _fixTree();
    _mergeVersions();
    _fixVersionStrings();
    _chooseHeads();
    _prune();
    _mergePreviews();
    _mergeSignatures();
    _mergeProperties();
    _dropUnusedContent();
    tombstones
      ..addAll([for (final id in _deadNodes) (id: id, node: null, version: null)])
      ..addAll(_versionTombstones);
    conflicts.sort((x, y) => x.kind != y.kind ? x.kind.value.compareTo(y.kind.value) : x.id.compareTo(y.id));
  }

  void _conflict(AmqhoraConflictKind kind, NodeId id) => conflicts.add(AmqhoraConflict(kind, id));

  void _bury(_MTombstone t) {
    _versionTombstones.add(t);
    (_buried[t.node!] ??= {}).add(t.version!);
  }

  /// Step 2: the union of the tombstones; of two strings for one version,
  /// the later.
  void _mergeTombstones() {
    _deadNodes.addAll({...a.nodeTombstones, ...b.nodeTombstones});
    for (final id in _sortedKeys(a.versionTombstones.keys, b.versionTombstones.keys)) {
      final x = a.versionTombstones[id], y = b.versionTombstones[id];
      _deadVersions[id] = x == null
          ? y!
          : y == null
          ? x
          : (_laterString(x.version!, y.version!) == x.version ? x : y);
    }
  }

  /// Step 3: the union of the nodes; of two rows, the one changed later.
  void _mergeNodes() {
    for (final id in _sortedKeys(a.nodes.keys, b.nodes.keys)) {
      if (_deadNodes.contains(id)) continue;
      final x = a.nodes[id], y = b.nodes[id];
      final n = x == null
          ? _MNode._copy(y!)
          : y == null
          ? _MNode._copy(x)
          : _pickNode(x, y);
      nodes[id] = n..head = null;
    }
  }

  /// Step 4: orphans, cycles and nodes too deep go to the root; clashing
  /// names get suffixes.
  void _fixTree() {
    _fixOrphans();
    _fixCycles();
    _fixDepth();
    _fixNames();
  }

  /// A node whose folder the other copy hard-deleted goes to the root.
  void _fixOrphans() {
    for (final n in nodes.values.toList()) {
      if (n.kind != 'root' && n.parent != null && !nodes.containsKey(n.parent)) {
        _modify(n).parent = NodeId.root;
        _conflict(AmqhoraConflictKind.orphaned, n.id);
      }
    }
  }

  /// Of each cycle, the node changed last goes to the root.
  void _fixCycles() {
    for (var fuel = nodes.length + 1; fuel > 0; fuel--) {
      final (n, up) =
          nodes.values.map((n) => (n, _ancestors(n.id))).where((x) => x.$2.contains(x.$1.id)).firstOrNull ??
          (null, const <NodeId>[]);
      if (n == null) break;
      final mover = _changedLast([n.id, ...up.takeWhile((i) => i != n.id)]);
      _modify(nodes[mover]!).parent = NodeId.root;
      _conflict(AmqhoraConflictKind.cycle, mover);
    }
  }

  /// Of a path deeper than the limit, the node changed last that is not in
  /// the root goes to the root.
  void _fixDepth() {
    for (var fuel = nodes.length + 1; fuel > 0; fuel--) {
      final n = nodes.values.where((n) => _ancestors(n.id).length > maxDepth).firstOrNull;
      if (n == null) break;
      final path = [n.id, ..._ancestors(n.id)].where((i) => _ancestors(i).length >= 2).toList();
      if (path.isEmpty) break;
      final mover = _changedLast(path);
      _modify(nodes[mover]!).parent = NodeId.root;
      _conflict(AmqhoraConflictKind.tooDeep, mover);
    }
  }

  /// Of live nodes with the same name in a folder, all but the one changed
  /// first get the first free suffix.
  void _fixNames() {
    final byChange = nodes.values.where((n) => n.kind != 'root' && n.deletedAt == null).map((n) => n.id).toList()
      ..sort((x, y) => _compareKeys(nodes[x]!.changedAt, x, nodes[y]!.changedAt, y));
    // the live names of each folder
    final named = <(NodeId?, String), Set<NodeId>>{};
    for (final n in nodes.values) {
      if (n.deletedAt == null) (named[(n.parent, n.name)] ??= {}).add(n.id);
    }
    bool taken(NodeId? parent, String name, NodeId except) => named[(parent, name)]?.any((i) => i != except) ?? false;
    for (final id in byChange) {
      final n = nodes[id]!;
      final clash = named[(n.parent, n.name)]!.any(
        (i) => i != n.id && _later(n.changedAt, n.id, nodes[i]!.changedAt, i),
      );
      if (!clash) continue;
      var k = 2;
      while (k < nodes.length + 4 && taken(n.parent, _suffixed(n.name, k), n.id)) {
        k++;
      }
      named[(n.parent, n.name)]!.remove(n.id);
      _modify(n).name = _suffixed(n.name, k);
      (named[(n.parent, n.name)] ??= {}).add(n.id);
      _conflict(AmqhoraConflictKind.renamed, n.id);
    }
  }

  /// Step 5: the union of the versions, without those of hard-deleted files;
  /// parents follow what either copy pruned.
  void _mergeVersions() {
    // a version is covered by any row of either copy: which of two rows of
    // one signature stays depends on the merged version
    for (final g in [...a.signatures.values, ...b.signatures.values]) {
      if (g.version != null) (_signaturesOf[g.version!] ??= []).add(g);
    }
    bool covered(_MVersion v) => (_signaturesOf[v.id] ?? const []).any((g) => _sameBytes(g.payload, _payload(v)));
    final rows = <_MVersion>[];
    for (final id in _sortedKeys(a.versions.keys, b.versions.keys)) {
      final x = a.versions[id], y = b.versions[id];
      final v = x == null
          ? _MVersion._copy(y!)
          : y == null
          ? _MVersion._copy(x)
          : _pickVersion(x, y, covered);
      if (!_deadVersions.containsKey(id)) rows.add(v);
    }
    final kept = rows.where((v) => nodes.containsKey(v.node)).toList();
    final live = {for (final v in kept) v.id};
    final fuel = a.versions.length + b.versions.length + 1;
    final createdOf = {for (final v in kept) v.id: v.createdAt};
    for (final v in kept) {
      VersionId? best;
      for (final r in [a.versions[v.id], b.versions[v.id]].nonNulls) {
        final p = _resolveParent(live, fuel, r.parent);
        if (p != null && (best == null || _later(createdOf[p] ?? 0, p, createdOf[best] ?? 0, best))) {
          best = p;
        }
      }
      v.parent = best;
      versions[v.id] = v;
    }
    for (final id in _sortedKeys(a.signatures.keys, b.signatures.keys)) {
      final x = a.signatures[id], y = b.signatures[id];
      _allSignatures[id] = x == null
          ? y!
          : y == null
          ? x
          : _pickSignature(x, y);
    }
    _deadVersions.values.forEach(_bury);
    for (final v in rows) {
      if (!nodes.containsKey(v.node)) _bury((id: v.id, node: v.node, version: v.version));
    }
  }

  /// Step 6: a version whose string is taken, or that no longer descends
  /// from its parent's, gets a new one.
  void _fixVersionStrings() {
    for (final v in versions.values) {
      (_byFile[v.node] ??= []).add(v);
    }
    // parents before their children (device clocks may disagree), then the earliest
    final depth = {for (final v in versions.values) v.id: _versionAncestors(v.parent).length};
    final order = versions.values.toList()
      ..sort(
        (x, y) => depth[x.id] != depth[y.id]
            ? depth[x.id]!.compareTo(depth[y.id]!)
            : _compareKeys(x.createdAt, x.id, y.createdAt, y.id),
      );
    for (final v in order) {
      final taken =
          _byFile[v.node]!.any(
            (w) => w.id != v.id && w.version == v.version && _later(v.createdAt, v.id, w.createdAt, w.id),
          ) ||
          (_buried[v.node]?.contains(v.version) ?? false);
      final parentString = v.parent == null ? null : versions[v.parent]?.version;
      if (!taken && _descendsFrom(parentString, v.version)) continue;
      v.version = _renumber(v);
      _conflict(AmqhoraConflictKind.renumbered, v.id);
    }
  }

  /// Step 7: the head of the copy that changed the file later, if it is
  /// still there and not in the trash.
  void _chooseHeads() {
    for (final n in nodes.values.where((n) => n.kind == 'file')) {
      final own = _byFile[n.id] ?? const <_MVersion>[];
      bool alive(VersionId i) => own.any((v) => v.id == i && v.deletedAt == null);
      final heads = [
        for (final r in [a.nodes[n.id], b.nodes[n.id]].nonNulls)
          if (r.head != null && own.any((v) => v.id == r.head)) (r.updatedAt, versions[r.head]!.createdAt, r.head!),
      ];
      heads.sort((x, y) {
        if (x.$1 != y.$1) return y.$1.compareTo(x.$1);
        return _compareKeys(y.$2, y.$3, x.$2, x.$3);
      });
      final ranked = [for (final h in heads) h.$3];
      VersionId? latestOf(Iterable<_MVersion> vs) =>
          vs.isEmpty ? null : vs.reduce((x, y) => _later(x.createdAt, x.id, y.createdAt, y.id) ? x : y).id;
      final choice =
          ranked.where(alive).firstOrNull ??
          latestOf(own.where((v) => v.deletedAt == null)) ??
          ranked.firstOrNull ??
          latestOf(own);
      final distinct = ranked.toSet().toList();
      if (distinct.length == 2) {
        final [x, y] = distinct;
        if (!_versionAncestors(versions[x]!.parent).contains(y) &&
            !_versionAncestors(versions[y]!.parent).contains(x)) {
          _conflict(AmqhoraConflictKind.branch, n.id);
        }
      }
      n.head = choice;
      if (choice != null && !alive(choice)) {
        versions[choice]!.deletedAt = null;
        _conflict(AmqhoraConflictKind.restored, choice);
      }
    }
  }

  /// Step 8: pruning again, for every writable file.
  void _prune() {
    signatures.addAll(_allSignatures);
    final signed = {
      for (final g in _allSignatures.values)
        if (g.version != null) g.version!,
    };
    for (final n in nodes.values.where((n) => n.kind == 'file' && n.writable).toList()) {
      _removeVersions(n.id, _pruned(n, signed), signed);
    }
  }

  /// Step 9, previews: of two, the newer, then the sealed one, then the
  /// larger image; previews of sealed content are sealed.
  void _mergePreviews() {
    for (final key in {
      ...a.previews.keys,
      ...b.previews.keys,
    }.toList()..sort((x, y) => x.$1 == y.$1 ? x.$2.compareTo(y.$2) : x.$1.compareTo(y.$1))) {
      final x = a.previews[key], y = b.previews[key];
      final p = x == null
          ? y!
          : y == null
          ? x
          : _pickPreview(x, y);
      if (nodes.containsKey(p.node)) previews.add(p);
    }
    final sealedNodes = {
      for (final v in versions.values)
        if (v.sealed) v.node,
    };
    previews = [
      for (final p in previews)
        sealedNodes.contains(p.node) && !p.sealed
            ? (
                node: p.node,
                maxPx: p.maxPx,
                mediaType: p.mediaType,
                image: p.image,
                createdAt: p.createdAt,
                sealed: true,
                row: p.row,
              )
            : p,
    ];
  }

  /// Step 9, signatures: those of versions that are gone go too; those whose
  /// payload no longer matches are removed (`unsigned`).
  void _mergeSignatures() {
    for (final g in signatures.values.toList()) {
      final v = g.version;
      if (v == null) continue;
      if (!versions.containsKey(v)) {
        signatures.remove(g.id);
      } else if (!_sameBytes(_payload(versions[v]!), g.payload)) {
        signatures.remove(g.id);
        _conflict(AmqhoraConflictKind.unsigned, g.id);
      }
    }
  }

  /// Step 9, app properties of the container and of every node that stays:
  /// the union; of two values, the larger.
  void _mergeProperties() {
    for (final k in {...a.properties.keys, ...b.properties.keys}) {
      final x = a.properties[k], y = b.properties[k];
      properties[k] = x == null
          ? y!
          : y == null
          ? x
          : (_cmpStr(x, y) < 0 ? y : x);
    }
    for (final k in {...a.nodeProperties.keys, ...b.nodeProperties.keys}) {
      if (!nodes.containsKey(k.$1)) continue;
      final inA = a.nodeProperties.containsKey(k), inB = b.nodeProperties.containsKey(k);
      final x = a.nodeProperties[k], y = b.nodeProperties[k];
      nodeProperties[k] = !inA
          ? y
          : !inB
          ? x
          : (_cmpValue(x, y) < 0 ? y : x);
    }
  }

  /// Step 9, content: only what a merged version uses stays, so plain
  /// content that one copy sealed goes, and merging again brings back nothing.
  void _dropUnusedContent() {
    final used = {for (final v in versions.values) v.hash};
    droppedBlobs.addAll([...a.blobs.keys, ...b.blobs.keys].where((h) => !used.contains(h)));
  }

  /// The payload of a signature of [v], as signed bytes.
  Uint8List _payload(_MVersion v) => utf8.encode(versionPayload(v.public, contentKey: c._key?.content));

  /// Of two rows of one signature: the one whose payload is that of its
  /// version as merged, if only one is; else the larger by payload,
  /// signature, public key, signer (`NULL` first) and time; if they are
  /// equal in all of these, [x], the row of the copy merged into.
  _MSignature _pickSignature(_MSignature x, _MSignature y) {
    bool matches(_MSignature g) {
      final v = g.version == null ? null : versions[g.version];
      return v != null && _sameBytes(g.payload, _payload(v));
    }

    final mx = matches(x), my = matches(y);
    if (mx != my) return mx ? x : y;
    int bytesOrNull(Object? p, Object? q) => p == null
        ? (q == null ? 0 : -1)
        : q == null
        ? 1
        : _compareBytes(p is String ? utf8.encode(p) : p as Uint8List, q is String ? utf8.encode(q) : q as Uint8List);
    for (final c in [
      () => _compareBytes(x.payload, y.payload),
      () => bytesOrNull(x.row['signature'], y.row['signature']),
      () => bytesOrNull(x.row['public_key'], y.row['public_key']),
      () => bytesOrNull(x.row['signer'], y.row['signer']),
      () => (x.row['created_at'] as int).compareTo(y.row['created_at'] as int),
    ]) {
      final r = c();
      if (r != 0) return r < 0 ? y : x;
    }
    return x;
  }

  /// A change a merge makes to a node counts as one.
  _MNode _modify(_MNode n) => n..changeCount += 1;

  List<NodeId> _ancestors(NodeId id) {
    final out = <NodeId>[];
    var p = nodes[id]?.parent;
    for (var fuel = nodes.length; fuel > 0 && p != null; fuel--) {
      out.add(p);
      p = nodes[p]?.parent;
    }
    return out;
  }

  NodeId _changedLast(List<NodeId> ids) =>
      ids.reduce((x, y) => _later(nodes[y]!.changedAt, y, nodes[x]!.changedAt, x) ? y : x);

  /// The nearest of [p] and its ancestors in either copy that [live] has.
  VersionId? _resolveParent(Set<VersionId> live, int fuel, VersionId? p) {
    if (fuel == 0 || p == null) return null;
    if (live.contains(p)) return p;
    int createdOf(VersionId i) => (a.versions[i] ?? b.versions[i])?.createdAt ?? 0;
    VersionId? best;
    for (final r in [a.versions[p], b.versions[p]].nonNulls) {
      final q = _resolveParent(live, fuel - 1, r.parent);
      if (q != null && (best == null || _later(createdOf(q), q, createdOf(best), best))) best = q;
    }
    return best;
  }

  List<VersionId> _versionAncestors(VersionId? p) {
    final out = <VersionId>[];
    for (var fuel = versions.length; fuel > 0 && p != null; fuel--) {
      out.add(p);
      p = versions[p]?.parent;
    }
    return out;
  }

  /// A new string for [v] by the branch rule: the parent's incremented if
  /// free and the parent has no other child, else the first free branch.
  String _renumber(_MVersion v) {
    final siblings = _byFile[v.node]!.where((w) => w.id != v.id).toList();
    final used = {for (final w in siblings) w.version, ...?_buried[v.node]};
    final p = v.parent == null ? null : versions[v.parent];
    if (p == null) {
      for (var n = 1; n <= used.length + 1; n++) {
        if (!used.contains('$n')) return '$n';
      }
      return '1';
    }
    final inc = _incrementLabel(p.version);
    final hasChild = siblings.any((w) => w.parent == p.id);
    if (!hasChild && !used.contains(inc)) return inc;
    var b = 1;
    while (b <= used.length && used.any((u) => u.startsWith('${p.version}.$b.'))) {
      b++;
    }
    return '${p.version}.$b.1';
  }

  List<VersionId> _liveAncestors(VersionId? p) {
    final out = <VersionId>[];
    for (var fuel = versions.length; fuel > 0 && p != null; fuel--) {
      final v = versions[p];
      if (v == null) break;
      if (v.deletedAt == null) out.add(v.id);
      p = v.parent;
    }
    return out;
  }

  /// The versions of [n] that pruning removes (`State.pruned`); [signed]
  /// versions stay.
  List<VersionId> _pruned(_MNode n, Set<VersionId> signed) {
    final k = n.keep;
    if (k == null) return const [];
    final live = (_byFile[n.id] ?? const <_MVersion>[]).where((v) => v.deletedAt == null).toList();
    // versions of other files are never ancestors
    final below = {for (final w in live) ..._liveAncestors(w.parent)};
    bool isTip(_MVersion v) => !below.contains(v.id);
    final kept = {
      for (final anchor in live.where((v) => isTip(v) || n.head == v.id)) ...[
        anchor.id,
        ..._liveAncestors(anchor.parent).take(k),
      ],
    };
    return [
      for (final v in live)
        if (!kept.contains(v.id) && !signed.contains(v.id)) v.id,
    ];
  }

  /// `State.removeVersions`: tombstones, parents move up, signatures go.
  void _removeVersions(NodeId file, List<VersionId> gone, Set<VersionId> signed) {
    if (gone.isEmpty) return;
    final own = _byFile[file]!;
    final out = gone.toSet();
    final before = {for (final v in own) v.id: v.parent};
    VersionId? surviving(VersionId? p) {
      for (var fuel = before.length; fuel > 0 && p != null && out.contains(p); fuel--) {
        p = before[p];
      }
      return p;
    }

    for (final id in gone) {
      final v = versions.remove(id)!;
      own.remove(v);
      _bury((id: id, node: v.node, version: v.version));
    }
    for (final v in own) {
      v.parent = surviving(v.parent);
    }
    if (out.any(signed.contains)) signatures.removeWhere((_, g) => g.version != null && out.contains(g.version));
  }
}

List<NodeId> _sortedKeys(Iterable<NodeId> x, Iterable<NodeId> y) => {...x, ...y}.toList()..sort();

/// Later time first, then the larger ID (`Merge.later`).
bool _later(int t1, NodeId id1, int t2, NodeId id2) => t1 > t2 || (t1 == t2 && id1.compareTo(id2) > 0);

/// Ascending by time, then ID.
int _compareKeys(int t1, NodeId id1, int t2, NodeId id2) => t1 != t2 ? t1.compareTo(t2) : id1.compareTo(id2);

/// Strings by code point, which is the order of their UTF-8 bytes.
int _cmpStr(String x, String y) {
  final a = x.runes.toList(), b = y.runes.toList();
  for (var i = 0; i < a.length && i < b.length; i++) {
    if (a[i] != b[i]) return a[i].compareTo(b[i]);
  }
  return a.length.compareTo(b.length);
}

int _cmpOptInt(int? x, int? y) => x == null
    ? (y == null ? 0 : -1)
    : y == null
    ? 1
    : x.compareTo(y);

int _cmpOptId(NodeId? x, NodeId? y) => x == null
    ? (y == null ? 0 : -1)
    : y == null
    ? 1
    : x.compareTo(y);

int _cmpBool(bool x, bool y) => (x ? 1 : 0).compareTo(y ? 1 : 0);

/// Values of `node_properties` (any SQLite type) in SQLite's order: `NULL`,
/// then numbers (an integer before an equal real), then text by code point,
/// then BLOBs byte by byte.
int _cmpValue(Object? x, Object? y) {
  int rank(Object? v) => switch (v) {
    null => 0,
    num() => 1,
    String() => 2,
    _ => 3,
  };
  final (rx, ry) = (rank(x), rank(y));
  if (rx != ry) return rx.compareTo(ry);
  return switch ((x, y)) {
    (final int p, final int q) => p.compareTo(q),
    (final double p, final double q) => p < q ? -1 : (p > q ? 1 : 0),
    // exactly, also beyond 2^53; 1 and 1.0 are equal to SQLite: the integer first
    (final int p, final double q) => _cmpIntDouble(p, q) != 0 ? _cmpIntDouble(p, q) : -1,
    (final double p, final int q) => _cmpIntDouble(q, p) != 0 ? -_cmpIntDouble(q, p) : 1,
    (final String p, final String q) => _cmpStr(p, q),
    (final Uint8List p, final Uint8List q) => _compareBytes(p, q),
    _ => 0,
  };
}

/// An integer and a real compared exactly, without rounding the integer.
int _cmpIntDouble(int i, double f) {
  if (f.isNaN) return 1;
  if (f >= 9223372036854775808.0) return -1;
  if (f < -9223372036854775808.0) return 1;
  final t = f.truncateToDouble();
  final whole = i.compareTo(t.toInt());
  if (whole != 0) return whole;
  final fraction = f - t; // i is the integer part of f
  return fraction > 0 ? -1 : (fraction < 0 ? 1 : 0);
}

/// `Merge.nodeOrder`.
int _nodeOrder(_MNode x, _MNode y) {
  for (final c in [
    () => x.changedAt.compareTo(y.changedAt),
    () => x.changeCount.compareTo(y.changeCount),
    () => _cmpStr(x.name, y.name),
    () => _cmpOptInt(x.deletedAt, y.deletedAt),
    () => _cmpOptId(x.parent, y.parent),
    () => _cmpBool(x.deletable, y.deletable),
    () => _cmpBool(x.writable, y.writable),
    () => _cmpOptInt(x.keep, y.keep),
    () => _cmpBool(x.sealed, y.sealed),
    () => _cmpValue(x.row['role'], y.row['role']), // outside the model
  ]) {
    final r = c();
    if (r != 0) return r;
  }
  return 0;
}

_MNode _pickNode(_MNode x, _MNode y) {
  final w = _MNode._copy(_nodeOrder(x, y) < 0 ? y : x);
  return w
    ..changeCount = max(x.changeCount, y.changeCount)
    ..updatedAt = max(x.updatedAt, y.updatedAt)
    ..createdAt = min(x.createdAt, y.createdAt)
    // a sealed name stays sealed, as sealed content does
    ..sealed = x.sealed || y.sealed;
}

/// Of two strings for one version, the longer, then the larger.
String _laterString(String x, String y) {
  final bx = utf8.encode(x).length, by = utf8.encode(y).length;
  if (bx != by) return bx > by ? x : y;
  return _cmpStr(x, y) < 0 ? y : x;
}

_MVersion _pickVersion(_MVersion x, _MVersion y, bool Function(_MVersion) covered) {
  var content = x;
  if (x.hash != y.hash) {
    final (sealedRow, plainRow) = x.sealed ? (x, y) : (y, x);
    content = covered(plainRow) && !covered(sealedRow) ? plainRow : sealedRow;
  }
  return _MVersion._copy(content)
    ..deletedAt = _cmpOptInt(x.deletedAt, y.deletedAt) < 0 ? y.deletedAt : x.deletedAt
    ..version = _laterString(x.version, y.version);
}

_MPreview _pickPreview(_MPreview x, _MPreview y) {
  var o = x.createdAt.compareTo(y.createdAt);
  if (o == 0) o = _cmpBool(x.sealed, y.sealed);
  if (o == 0) o = _compareBytes(x.image, y.image);
  return o < 0 ? y : x;
}

/// `State.descendsFrom`.
bool _descendsFrom(String? parent, String v) {
  if (parent == null) return true;
  final ps = parent.split('.'), vs = v.split('.');
  final k = ps.length - 1;
  for (var i = 0; i < k; i++) {
    if (i >= vs.length || vs[i] != ps[i]) return false;
  }
  if (ps.length > vs.length) return false;
  final order = _compareNumbers(ps[k], vs[k]);
  return ps.length == vs.length ? order < 0 : order <= 0;
}

/// `notes.md` with suffix 2: `notes (2).md` (`Merge.suffixed`).
String _suffixed(String name, int k) {
  final cs = name.runes.toList();
  final dot = cs.lastIndexOf(0x2e);
  final (base, ext) = dot > 0 ? (cs.sublist(0, dot), cs.sublist(dot)) : (cs, <int>[]);
  final tag = ' ($k)'.runes.toList();
  int size(List<int> r) => utf8.encode(String.fromCharCodes(r)).length;
  List<int> fit(List<int> b, List<int> tail) {
    for (var j = b.length; j >= 0; j--) {
      if (size([...b.take(j), ...tail]) <= maxNameBytes) return b.sublist(0, j);
    }
    return const [];
  }

  return size([...tag, ...ext]) <= maxNameBytes
      ? String.fromCharCodes([
          ...fit(base, [...tag, ...ext]),
          ...tag,
          ...ext,
        ])
      : String.fromCharCodes([...fit(cs, tag), ...tag]);
}
