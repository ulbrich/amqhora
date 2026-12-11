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

  /// A version got a new version string, but the branch rule would have
  /// given one longer than 255 bytes: it took the next free number at its
  /// parent's level or an ancestor's, which may have become its parent.
  tooLong('too_long'),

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

/// Merging two copies of a container (SPECIFICATION section 6, `spec/Amqhora/Merge.lean`).
extension AmqhoraMerge on AmqhoraContainer {
  /// Merges [other], another copy of this container, into this one, in one
  /// transaction, and returns the conflicts it fixed that changed this copy.
  /// [other] does not change. The result does not depend on which copy
  /// merges which: `a.merge(b)` leaves `a` as `b.merge(a)` leaves `b`, and
  /// merging again changes nothing and reports nothing. Only what differs is
  /// written.
  ///
  /// Fails, in this order, with `OTHER_CONTAINER` for another container,
  /// `CORRUPT` if the root of either copy is damaged (the node with the
  /// root's ID is missing, has a tombstone, is not of type root or has a
  /// parent), `WRONG_KEY` if the copies have different data keys, and
  /// `LOCKED` if they have keys and neither is unlocked. Afterwards this container is unlocked if either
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
        // the node with the root's ID: there, no tombstone, of type root, no parent
        bool rootSound(AmqhoraContainer c) => c._select(
          "SELECT 1 FROM nodes WHERE id = ? AND type = 'root' AND parent_id IS NULL "
          "AND NOT EXISTS (SELECT 1 FROM tombstones WHERE id = ? AND kind = 'node')",
          [NodeId.root.bytes, NodeId.root.bytes],
        ).isNotEmpty;
        if (!rootSound(this) || !rootSound(other)) {
          _fail(AmqhoraErrorCode.corrupt, 'The root of a copy is damaged');
        }
        Uint8List? keyIdOf(AmqhoraContainer c) =>
            c._select('SELECT key_id FROM encryption_keys LIMIT 1').firstOrNull?['key_id'] as Uint8List?;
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
      _clearStatements(); // the rollback may have brought the guards back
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
      for (final row in _select(
        "SELECT name, sql FROM sqlite_schema WHERE type = 'trigger' AND name IN (${guards.map((_) => '?').join(', ')})",
        guards,
      ))
        row['sql'] as String,
    ];
    _clearStatements(); // compiled with the guards
    for (final g in guards) {
      _db.execute('DROP TRIGGER IF EXISTS $g');
    }
    _writeContent(m, a, b, other); // first: versions refer to it
    _writeNodes(m, a);
    _writeNodeProperties(m, a);
    _writeVersions(m, a);
    for (final hash in m.droppedBlobs) {
      _run('DELETE FROM blobs WHERE hash = ?', [_hexToBytes(hash)]);
    }
    _writePreviews(m, a);
    _writeSignatures(m, a);
    for (final MapEntry(:key, :value) in m.properties.entries) {
      if (a.properties[key] == value) continue;
      _run('INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)', [key, value]);
    }
    for (final MapEntry(key: name, value: e) in m.extensions.entries) {
      if (a.extensions[name] case final x? when _cmpExtension(x, e) == 0) continue;
      _run('INSERT OR REPLACE INTO extension_tables (name, purpose, owner, changed_at) VALUES (?, ?, ?, ?)', [
        name,
        e.purpose,
        e.owner,
        e.changedAt,
      ]);
    }
    for (final MapEntry(key: id, value: r) in b.keys.entries) {
      if (a.keys[id] case final mine?) {
        // the same wrapping: the larger label by bytes wins (no label is
        // smallest), so the result is the same in both directions
        final (x, y) = (r['label'] as Uint8List?, mine['label'] as Uint8List?);
        if (x != null && (y == null || _compareBytes(x, y) > 0)) {
          _run('UPDATE encryption_keys SET label = CAST(? AS TEXT) WHERE id = ?', [x, r['id']]);
        }
        continue;
      }
      _run(
        'INSERT INTO encryption_keys (id, key_id, kdf, kdf_params, wrapped_key, label, created_at) '
        'VALUES (?, ?, ?, CAST(? AS TEXT), ?, CAST(? AS TEXT), ?)',
        [r['id'], r['key_id'], r['kdf'], r['kdf_params'], r['wrapped_key'], r['label'], r['created_at']],
      );
    }
    _writeTombstones(m, a);
    _clearStatements(); // compiled without the guards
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
      _run('INSERT INTO blobs (hash, size, compression, encryption) VALUES (?, ?, ?, ?)', [
        h,
        blob.size,
        blob.compression,
        blob.sealed ? 'xchacha20poly1305' : null,
      ]);
      for (final chunk in other._storedChunks(h)) {
        _run('INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)', [
          h,
          chunk.seq,
          chunk.size,
          chunk.data ?? _fail(AmqhoraErrorCode.corrupt, 'Chunk ${chunk.seq} of $hash is missing in the other copy'),
        ]);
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
        _run('UPDATE nodes SET deleted_at = -1 WHERE id = ?', [n.id.bytes]);
      }
    }
    final depth = <NodeId, int>{};
    int depthOf(NodeId id) => depth[id] ??= m.nodes[id]!.parent == null ? 0 : depthOf(m.nodes[id]!.parent!) + 1;
    final added = [
      for (final n in m.nodes.values)
        if (!a.nodes.containsKey(n.id)) n,
    ]..sort((x, y) => depthOf(x.id).compareTo(depthOf(y.id)));
    for (final n in added) {
      _run(
        'INSERT INTO nodes (id, parent_id, type, name, role, created_at, updated_at, changed_at, deleted_at) '
        "VALUES (?, ?, ?, 'merge', CASE WHEN ? THEN CAST(? AS TEXT) ELSE ? END, ?, ?, ?, -1)",
        [n.id.bytes, n.parent?.bytes, n.kind, ...n.roleArgs, n.createdAt, n.updatedAt, n.changedAt],
      );
    }
    for (final n in m.nodes.values) {
      final x = a.nodes[n.id];
      if (x != null && n.sameRow(x)) continue;
      final (name, mac) = n.storedName(this);
      _run(
        'UPDATE nodes SET parent_id = ?, name = ?, name_mac = ?, role = CASE WHEN ? THEN CAST(? AS TEXT) ELSE ? END, '
        'keep_copies = ?, is_writable = ?, '
        'is_deletable = ?, change_count = ?, created_at = ?, updated_at = ?, changed_at = ?, deleted_at = ? WHERE id = ?',
        [
          n.parent?.bytes,
          name,
          mac,
          ...n.roleArgs,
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
      if (!m.nodes.containsKey(id)) _run('DELETE FROM nodes WHERE id = ?', [id.bytes]);
    }
  }

  /// Step 9, node properties: what differs from this copy's. Those of
  /// removed nodes went with them.
  void _writeNodeProperties(_MergeResult m, _MergeCopy a) {
    for (final MapEntry(key: (node, key), :value) in m.nodeProperties.entries) {
      if (a.nodeProperties.containsKey((node, key)) && _cmpValue(a.nodeProperties[(node, key)], value) == 0) continue;
      // text as its bytes, as it was stored
      _run(
        'INSERT OR REPLACE INTO node_properties (node_id, key, value) '
        'VALUES (?, ?, CASE WHEN ? THEN CAST(? AS TEXT) ELSE ? END)',
        [
          node.bytes,
          key,
          value is _RawText ? 1 : 0,
          value is _RawText ? value.bytes : value,
          value is _RawText ? null : value,
        ],
      );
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
        _run('UPDATE versions SET version = ? WHERE id = ?', ['1.$temporary', v.id.bytes]);
      }
    }
    // inserted without parents, which are set below, so in any order
    for (final v in m.versions.values.where((v) => !a.versions.containsKey(v.id))) {
      _run(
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
      _run(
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
        _run('UPDATE nodes SET head_version_id = ? WHERE id = ?', [n.head?.bytes, n.id.bytes]);
      }
    }
    final gone = [
      for (final id in a.versions.keys)
        if (!m.versions.containsKey(id)) id.bytes,
    ];
    for (final id in gone) {
      _run('UPDATE versions SET parent_id = NULL WHERE id = ?', [id]);
    }
    for (final id in gone) {
      _run('DELETE FROM versions WHERE id = ?', [id]);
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
      _run(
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
        _run('DELETE FROM previews WHERE node_id = ? AND max_px = ?', [node.bytes, maxPx]);
      }
    }
  }

  void _writeSignatures(_MergeResult m, _MergeCopy a) {
    for (final id in a.signatures.keys) {
      if (!m.signatures.containsKey(id)) _run('DELETE FROM signatures WHERE id = ?', [id.bytes]);
    }
    for (final g in m.signatures.values) {
      if (identical(a.signatures[g.id]?.row, g.row)) continue;
      final r = g.row;
      _run(
        'INSERT OR REPLACE INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, created_at) '
        'VALUES (?, ?, ?, ?, CAST(? AS TEXT), ?, ?, ?, ?)',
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
      _run('INSERT OR REPLACE INTO tombstones (id, kind, node_id, version) VALUES (?, ?, ?, ?)', [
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

  /// The app's role: text as [_RawText] (its bytes, not decoded: the
  /// library does not read it), anything else as SQLite gives it.
  Object? get role => row['role_is_text'] == 1 ? _RawText(row['role'] as Uint8List) : row['role'];

  /// The arguments of `CASE WHEN ? THEN CAST(? AS TEXT) ELSE ? END` that
  /// store [role] as it was.
  List<Object?> get roleArgs => [row['role_is_text'], row['role'], row['role']];

  /// Whether the stored row of [x], this node in the copy being merged
  /// into, already holds what this node holds.
  bool sameRow(_MNode x) =>
      x.parent == parent &&
      x.name == name &&
      x.sealed == sealed &&
      _cmpValue(x.role, role) == 0 &&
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
    final same = sealed == stored is Uint8List && name == c._openName(id.bytes, stored);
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

/// One entry of the register of extension tables.
typedef _MExtension = ({String purpose, String? owner, int changedAt});

/// The order of two entries of one name: the later change, then the larger
/// purpose, then the larger owner (none first).
int _cmpExtension(_MExtension x, _MExtension y) {
  if (x.changedAt != y.changedAt) return x.changedAt.compareTo(y.changedAt);
  final p = _cmpStr(x.purpose, y.purpose);
  if (p != 0) return p;
  final (ox, oy) = (x.owner, y.owner);
  if (ox == null || oy == null) return (ox == null ? 0 : 1) - (oy == null ? 0 : 1);
  return _cmpStr(ox, oy);
}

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
  final extensions = <String, _MExtension>{};
  final keys = <NodeId, Map<String, Object?>>{};

  /// Reads [c] with [key], which opens what is sealed in either copy.
  static _MergeCopy load(AmqhoraContainer c, DataKey? key) {
    final own = c._key;
    c._key = key;
    try {
      return c._transaction(write: false, () {
        final m = _MergeCopy._();
        for (final row in c._exact(AmqhoraContainer._nodeSelect)) {
          final n = _MNode(row, c._openName(row['id'] as Uint8List, row['name']) ?? '', row['name'] is Uint8List);
          m.nodes[n.id] = n;
        }
        for (final row in c._exact('${AmqhoraContainer._versionSelect} WHERE b.hash IS NOT NULL')) {
          final id = row['id'] as Uint8List;
          final v = _MVersion(
            row,
            c._openNote(sealContext('versions.comment', [id]), row['comment']),
            c._openNote(sealContext('versions.created_by', [id]), row['created_by']),
            row['size'] as int,
            row['sealed'] == 1,
          );
          m.versions[v.id] = v;
        }
        for (final row in c._exact(
          'SELECT id, ${exactColumn('kind')}, node_id, ${exactColumn('version')} FROM tombstones',
        )) {
          final id = _id(row['id']);
          if (row['kind'] == 'node') {
            m.nodeTombstones.add(id);
          } else {
            m.versionTombstones[id] = (id: id, node: _id(row['node_id']), version: row['version'] as String);
          }
        }
        for (final row in c._select('SELECT hash, size, compression, encryption FROM blobs')) {
          m.blobs[_hex(row['hash'])] = (
            size: row['size'] as int,
            compression: row['compression'] as String?,
            sealed: row['encryption'] != null,
          );
        }
        for (final row in c._select('SELECT * FROM previews')) {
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
        for (final row in c._exact(
          // the signer as bytes: compared and copied as stored (G1)
          'SELECT id, scope, version_id, scheme, CAST(signer AS BLOB) AS signer, public_key, payload, signature, '
          'created_at FROM signatures',
        )) {
          final id = _id(row['id']);
          m.signatures[id] = (
            id: id,
            version: row['version_id'] == null ? null : _id(row['version_id']),
            payload: row['payload'] as Uint8List,
            row: row,
          );
        }
        for (final row in c._exact(AmqhoraContainer._propertySelect)) {
          m.properties[row['key'] as String] = row['value'] as String;
        }
        // a text value as its bytes: compared and copied as stored (G1)
        for (final row in c._exact(
          "SELECT node_id, ${exactColumn('key')}, CASE typeof(value) WHEN 'text' THEN CAST(value AS BLOB) "
          "ELSE value END AS value, typeof(value) = 'text' AS value_is_text FROM node_properties",
        )) {
          final value = row['value'];
          m.nodeProperties[(_id(row['node_id']), row['key'] as String)] = row['value_is_text'] == 1
              ? _RawText(value as Uint8List)
              : value;
        }
        for (final row in c._exact(
          'SELECT ${exactColumn('name')}, ${exactColumn('purpose')}, ${exactColumn('owner')}, changed_at '
          'FROM extension_tables',
        )) {
          m.extensions[row['name'] as String] = (
            purpose: row['purpose'] as String,
            owner: row['owner'] as String?,
            changedAt: row['changed_at'] as int,
          );
        }
        for (final row in c._exact(
          // label and kdf_params as bytes: copied as stored (G1)
          'SELECT id, key_id, kdf, CAST(kdf_params AS BLOB) AS kdf_params, wrapped_key, CAST(label AS BLOB) AS label, '
          'created_at FROM encryption_keys',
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
/// `spec/Amqhora/Merge.lean` does, in the steps of SPECIFICATION section 6.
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
  final extensions = <String, _MExtension>{};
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
    conflicts.retainWhere(_isNew);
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

  /// Whether [x], which steps 4 to 7 found, is new to [a], the copy merged
  /// into (`Merge.isNew`): a merge reports only what it changed in [a], so
  /// merging again reports nothing. Called after step 7, before pruning.
  bool _isNew(AmqhoraConflict x) {
    switch (x.kind) {
      case AmqhoraConflictKind.renamed ||
          AmqhoraConflictKind.cycle ||
          AmqhoraConflictKind.tooDeep ||
          AmqhoraConflictKind.orphaned:
        final old = a.nodes[x.id];
        if (old == null) return true;
        final n = nodes[x.id];
        if (x.kind == AmqhoraConflictKind.renamed) return n != null && n.name != old.name;
        return n != null && n.parent != old.parent;
      case AmqhoraConflictKind.renumbered || AmqhoraConflictKind.tooLong:
        final old = a.versions[x.id];
        if (old == null) return true;
        final v = versions[x.id];
        return v != null && (v.version != old.version || v.parent != old.parent);
      case AmqhoraConflictKind.restored:
        final old = a.versions[x.id];
        return old == null || old.deletedAt != null;
      case AmqhoraConflictKind.branch:
        final mine = a.nodes[x.id]?.head, theirs = b.nodes[x.id]?.head, head = nodes[x.id]?.head;
        // the merge added the second tip, or made a's head one
        return mine != head || theirs != null && !a.versions.containsKey(theirs);
      case AmqhoraConflictKind.unsigned:
        return true;
    }
  }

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

  /// [id]'s ancestors, nearest first, up to and including the first that is
  /// missing; at most as many as there are nodes.
  List<NodeId> _ancestors(NodeId id) {
    final out = <NodeId>[];
    var p = nodes[id]?.parent;
    for (var fuel = nodes.length; fuel > 0 && p != null; fuel--) {
      out.add(p);
      final n = nodes[p];
      if (n == null) break;
      p = n.parent;
    }
    return out;
  }

  /// For tests only, the oracle of [_fixCycles] and [_fixDepth]: moves the
  /// nodes on cycles, then those too deep, to the root, one per pass,
  /// walking every node's ancestors on each pass, as the model does. It
  /// takes quadratic time or worse. A merge never needs it: it refuses a
  /// copy whose root has a parent (`CORRUPT`), the one case where a node
  /// moved to the root is not at depth 1 and can close a new cycle.
  void _fixTreeByWalking() {
    for (var fuel = nodes.length + 1; fuel > 0; fuel--) {
      List<NodeId>? cycle;
      for (final id in nodes.keys) {
        final up = _ancestors(id);
        if (up.contains(id)) {
          cycle = [id, ...up.takeWhile((i) => i != id)];
          break;
        }
      }
      if (cycle == null) break;
      final mover = _changedLast(cycle);
      _modify(nodes[mover]!).parent = NodeId.root;
      _conflict(AmqhoraConflictKind.cycle, mover);
    }
    for (var fuel = nodes.length + 1; fuel > 0; fuel--) {
      List<NodeId>? path;
      for (final id in nodes.keys) {
        final up = _ancestors(id);
        if (up.length > maxDepth) {
          path = [
            for (final i in [id, ...up])
              if (_ancestors(i).length >= 2) i,
          ];
          break;
        }
      }
      if (path == null || path.isEmpty) break;
      final mover = _changedLast(path);
      _modify(nodes[mover]!).parent = NodeId.root;
      _conflict(AmqhoraConflictKind.tooDeep, mover);
    }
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

  /// Of each cycle, the node changed last goes to the root: the cycles in
  /// the order of their first node. Cycles share no node, and moving one
  /// node breaks only its own, so they are found in one walk.
  void _fixCycles() {
    final order = {for (final (k, id) in nodes.keys.indexed) id: k};
    // the walk that reached a node first
    final walkOf = <NodeId, int>{};
    final cycles = <List<NodeId>>[];
    for (final (walk, start) in nodes.keys.indexed) {
      NodeId? x = start;
      while (x != null && nodes.containsKey(x) && !walkOf.containsKey(x)) {
        walkOf[x] = walk;
        x = nodes[x]!.parent;
      }
      // back at a node of this walk: a cycle through it
      if (x != null && walkOf[x] == walk && nodes.containsKey(x)) {
        final cycle = [x];
        for (var y = nodes[x]!.parent!; y != x; y = nodes[y]!.parent!) {
          cycle.add(y);
        }
        cycles.add(cycle);
      }
    }
    int first(List<NodeId> cycle) => cycle.map((i) => order[i]!).reduce(min);
    cycles.sort((x, y) => first(x).compareTo(first(y)));
    for (final cycle in cycles) {
      final mover = _changedLast(cycle);
      _modify(nodes[mover]!).parent = NodeId.root;
      _conflict(AmqhoraConflictKind.cycle, mover);
    }
  }

  /// Of a path deeper than the limit, the node changed last that is not in
  /// the root goes to the root, until no path is deeper: the nodes in order,
  /// the first one too deep first.
  ///
  /// Moves only make paths shorter, so a node that is not too deep stays so
  /// and the nodes are checked once each, in order. A move keeps the moved
  /// node's subtree, so a node's path is its path in the tree before the
  /// first move, up to the nearest node above it (or itself) that moved: see
  /// [_DepthIndex].
  void _fixDepth() {
    final ids = nodes.keys.toList();
    final index = {for (final (k, id) in ids.indexed) id: k};
    final n = ids.length;
    final parent = Int32List(n), base = Int32List(n);
    for (var k = 0; k < n; k++) {
      final p = nodes[ids[k]]!.parent;
      final i = p == null ? null : index[p];
      parent[k] = i ?? -1;
      // a missing parent counts as an ancestor
      base[k] = p != null && i == null ? 1 : 0;
    }
    // the order of change: by time, then by ID, which is the index
    final order = List<int>.generate(n, (k) => k)
      ..sort((x, y) {
        final c = nodes[ids[x]]!.changedAt.compareTo(nodes[ids[y]]!.changedAt);
        return c != 0 ? c : x.compareTo(y);
      });
    final rank = Int32List(n);
    for (final (r, k) in order.indexed) {
      rank[k] = r;
    }
    for (final k in _DepthIndex.moves(parent, base, rank)) {
      final mover = ids[k];
      _modify(nodes[mover]!).parent = NodeId.root;
      _conflict(AmqhoraConflictKind.tooDeep, mover);
    }
  }

  /// For tests only, the depth fix [_fixDepth] replaced: for each node too
  /// deep, a walk up its whole path, which takes quadratic time on a long
  /// chain with a node under each of its lowest folders.
  void _fixDepthByPathWalk() {
    for (final n in nodes.keys) {
      // n and its ancestors, up to the first that is missing; depth of
      // path[i] is path.length - 1 - i
      final path = <NodeId>[n];
      for (var p = nodes[n]!.parent; p != null && path.length <= nodes.length; p = nodes[p]?.parent) {
        path.add(p);
        if (!nodes.containsKey(p)) break;
      }
      var depth = path.length - 1;
      if (depth <= maxDepth) continue;
      // of the nodes not in the root (depth 2 and more), those changed later
      // than every node below them
      final later = <int>[];
      for (var i = 0; i < path.length - 2; i++) {
        final id = path[i];
        if (later.isEmpty || _later(nodes[id]!.changedAt, id, nodes[path[later.last]]!.changedAt, path[later.last])) {
          later.add(i);
        }
      }
      // the one changed last moves to the root (depth 1), then the one
      // changed last below it, until n is no longer too deep
      while (depth > maxDepth) {
        final i = later.removeLast();
        final mover = path[i];
        _modify(nodes[mover]!).parent = NodeId.root;
        _conflict(AmqhoraConflictKind.tooDeep, mover);
        depth = i + 1;
      }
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
    // per folder and name, the first suffix that may be free: a name that is
    // taken stays taken, so the search goes on where it stopped
    final nextSuffix = <(NodeId?, String), int>{};
    for (final id in byChange) {
      final n = nodes[id]!;
      final clash = named[(n.parent, n.name)]!.any(
        (i) => i != n.id && _later(n.changedAt, n.id, nodes[i]!.changedAt, i),
      );
      if (!clash) continue;
      var k = nextSuffix[(n.parent, n.name)] ?? 2;
      while (k < nodes.length + 4 && taken(n.parent, _suffixed(n.name, k), n.id)) {
        k++;
      }
      nextSuffix[(n.parent, n.name)] = k;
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
    final depth = _versionDepths();
    final order = versions.values.toList()
      ..sort(
        (x, y) => depth[x.id] != depth[y.id]
            ? depth[x.id]!.compareTo(depth[y.id]!)
            : _compareKeys(x.createdAt, x.id, y.createdAt, y.id),
      );
    // the strings of each file, and the children of each version within its file
    final files = <NodeId, FileStrings>{};
    final children = <(NodeId, VersionId), int>{};
    for (final MapEntry(key: node, value: own) in _byFile.entries) {
      final f = files[node] = FileStrings(
        (id) => versions[id]!.version,
        (x, y) => _compareKeys(versions[x]!.createdAt, x, versions[y]!.createdAt, y),
      );
      for (final v in own) {
        f.hold(v.version, v.id);
        if (v.parent case final p?) children[(node, p)] = (children[(node, p)] ?? 0) + 1;
      }
      _buried[node]?.forEach(f.bury);
      f.sortHolders();
    }
    for (final v in order) {
      final f = files[v.node]!;
      // an earlier version holds the string, or a tombstone does
      final taken = f.buried.contains(v.version) || f.earliest(v.version) != v.id;
      final parentString = v.parent == null ? null : versions[v.parent]?.version;
      if (!taken && _descendsFrom(parentString, v.version)) continue;
      final (parent, renumbered, long) = _renumber(v, f, children);
      f.release(v.version);
      v.version = renumbered;
      f.hold(renumbered, v.id);
      if (parent != v.parent) {
        if (v.parent case final p?) children[(v.node, p)] = children[(v.node, p)]! - 1;
        if (parent != null) children[(v.node, parent)] = (children[(v.node, parent)] ?? 0) + 1;
        v.parent = parent;
      }
      _conflict(long ? AmqhoraConflictKind.tooLong : AmqhoraConflictKind.renumbered, v.id);
    }
  }

  /// The depth of every version: the number of versions above it as
  /// [_versionAncestors] lists them (a parent that is gone counts as one
  /// level), at most the number of versions; each version is walked once.
  Map<VersionId, int> _versionDepths() {
    final limit = versions.length;
    final depth = <VersionId, int>{};
    for (final start in versions.keys) {
      if (depth.containsKey(start)) continue;
      // the chain up to a known depth, the top, a parent that is gone or a cycle
      final chain = <VersionId>[];
      final onChain = <VersionId>{};
      VersionId? x = start;
      int base;
      while (true) {
        final known = depth[x];
        if (known != null) {
          base = known;
          break;
        }
        if (!onChain.add(x!)) {
          // a cycle: every walk from here runs out of fuel
          base = limit;
          for (final id in chain) {
            depth[id] = limit;
          }
          chain.clear();
          break;
        }
        chain.add(x);
        final p = versions[x]!.parent;
        if (p == null) {
          base = -1;
          break;
        }
        if (!versions.containsKey(p)) {
          base = 0;
          break;
        }
        x = p;
      }
      var d = base;
      for (final id in chain.reversed) {
        d = min(limit, d + 1);
        depth[id] = d;
      }
    }
    return depth;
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
        // only what this merge changed in a (isNew)
        if (a.signatures.containsKey(g.id)) _conflict(AmqhoraConflictKind.unsigned, g.id);
      }
    }
  }

  /// Step 9, app properties of the container and of every node that stays:
  /// the union; of two values, the larger. The register of extension
  /// tables: the union; of two entries of a name, the later
  /// ([_cmpExtension]).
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
    // the register: per name, the later entry; a removal is not merged
    extensions.addAll(a.extensions);
    for (final MapEntry(key: name, value: y) in b.extensions.entries) {
      final x = extensions[name];
      if (x == null || _cmpExtension(y, x) > 0) extensions[name] = y;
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

  /// How a merge renumbers [v] (`renumber` in the model): its new parent,
  /// its new string, and whether the branch rule gave one longer than 255
  /// bytes (`too_long`).
  ///
  /// The branch rule: the parent's incremented if free and the parent has no
  /// other child, else the first free branch. If that is too long: the first
  /// free string after the parent's at its level, then after its parent's,
  /// and so on; the version where one fits becomes the parent. If none does,
  /// the version loses its parent and takes the first free number.
  /// [f] holds the strings of [v]'s file, [children] how many children each
  /// version has in its file.
  (VersionId?, String, bool) _renumber(_MVersion v, FileStrings f, Map<(NodeId, VersionId), int> children) {
    // The first free string; one of the first used.length + 1 is free, so
    // looking on until one is gives what a search bounded by the count of
    // the strings in use gives.
    String top() {
      for (var n = 1; ; n++) {
        if (!f.isUsed('$n', v.version)) return '$n';
      }
    }

    final p = v.parent == null || v.parent == v.id ? null : versions[v.parent];
    if (p == null) return (null, top(), false);
    final w = _branchString(p, f, (children[(v.node, p.id)] ?? 0) >= 2, v.version);
    if (w.length <= maxVersionBytes) return (p.id, w, false);
    final seen = <VersionId>{};
    for (
      _MVersion? q = p;
      q != null && q.id != v.id && seen.add(q.id);
      q = q.parent == null ? null : versions[q.parent]
    ) {
      // the first free string after q's at its level; later ones are never shorter
      var x = _incrementLabel(q.version);
      while (f.isUsed(x, v.version)) {
        x = _incrementLabel(x);
      }
      if (x.length <= maxVersionBytes) return (q.id, x, true);
    }
    return (null, top(), true);
  }

  /// The branch rule (`nextVersion`) for a child of [p]: [p]'s string
  /// incremented if free and [p] has no other child, else the first free
  /// branch. [own] is the child's current string, which does not count as used.
  String _branchString(_MVersion p, FileStrings f, bool hasChild, String own) {
    final inc = _incrementLabel(p.version);
    if (!hasChild && !f.isUsed(inc, own)) return inc;
    var b = 1;
    while (f.hasBranch(p.version, '$b', own)) {
      b++;
    }
    return '${p.version}.$b.1';
  }

  /// The versions of [n] that pruning removes (`State.pruned`); [signed]
  /// versions stay.
  ///
  /// The model walks the live versions above every live version; here the
  /// next live version above each one is found once, and the walks that keep
  /// versions stop where an earlier one kept more.
  List<VersionId> _pruned(_MNode n, Set<VersionId> signed) {
    final keep = n.keep;
    if (keep == null) return const [];
    final k = max(keep, 0);
    final live = (_byFile[n.id] ?? const <_MVersion>[]).where((v) => v.deletedAt == null).toList();
    // the next live version from p up (a parent may be in another file)
    final skipDeleted = SkipWalk(
      (id) => versions[id]?.parent,
      (id) => versions[id] != null && versions[id]!.deletedAt != null,
      versions.length,
    );
    final memo = <VersionId, VersionId?>{};
    VersionId? up(VersionId x) {
      if (memo.containsKey(x)) return memo[x];
      // a missing version, or a cycle in the trash, ends the walk
      final above = skipDeleted.end(versions[x]?.parent);
      return memo[x] = above != null && versions[above] != null && versions[above]!.deletedAt == null ? above : null;
    }

    // every live version above a live one of the file
    final below = <VersionId>{};
    for (final w in live) {
      for (var x = up(w.id); x != null && below.add(x); x = up(x)) {}
    }
    final kept = <VersionId>{};
    final budgets = Budgets();
    for (final anchor in live) {
      if (below.contains(anchor.id) && n.head != anchor.id) continue;
      kept.add(anchor.id);
      budgets.walk(up(anchor.id), k, up, kept.add);
    }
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
    final surviving = SkipWalk((id) => before[id], out.contains, before.length);
    own.removeWhere((v) => out.contains(v.id));
    final parents = [for (final v in own) surviving.end(v.parent)];
    for (final id in gone) {
      final v = versions.remove(id)!;
      _bury((id: id, node: v.node, version: v.version));
    }
    for (var i = 0; i < own.length; i++) {
      own[i].parent = parents[i];
    }
    if (out.any(signed.contains)) signatures.removeWhere((_, g) => g.version != null && out.contains(g.version));
  }

  // The steps as they read before the speed-up: the references the tests
  // compare with.

  /// Step 6: a version whose string is taken, or that no longer descends
  /// from its parent's, gets a new one.
  void _fixVersionStringsReference() {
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
      final (parent, w, long) = _renumberReference(v);
      v
        ..version = w
        ..parent = parent;
      _conflict(long ? AmqhoraConflictKind.tooLong : AmqhoraConflictKind.renumbered, v.id);
    }
  }

  /// `renumber` in the model, as it reads there.
  (VersionId?, String, bool) _renumberReference(_MVersion v) {
    final siblings = _byFile[v.node]!.where((w) => w.id != v.id).toList();
    final used = [for (final w in siblings) w.version, ...?_buried[v.node]];
    String top() {
      for (var n = 1; n <= used.length + 1; n++) {
        if (!used.contains('$n')) return '$n';
      }
      return '1';
    }

    final p = v.parent == null || v.parent == v.id ? null : versions[v.parent];
    if (p == null) return (null, top(), false);
    final inc = _incrementLabel(p.version);
    final hasChild = siblings.any((w) => w.parent == p.id);
    String w;
    if (!hasChild && !used.contains(inc)) {
      w = inc;
    } else {
      var b = 1;
      while (b <= used.length && used.any((u) => u.startsWith('${p.version}.$b.'))) {
        b++;
      }
      w = '${p.version}.$b.1';
    }
    if (w.length <= maxVersionBytes) return (p.id, w, false);
    final chain = [for (final id in _versionAncestors(p.id).takeWhile((id) => id != v.id)) ?versions[id]];
    for (final q in chain) {
      var x = _incrementLabel(q.version);
      for (var i = 0; i < used.length && used.contains(x); i++) {
        x = _incrementLabel(x);
      }
      if (!used.contains(x) && x.length <= maxVersionBytes) return (q.id, x, true);
    }
    return (null, top(), true);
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
  List<VersionId> _prunedReference(_MNode n, Set<VersionId> signed) {
    final keep = n.keep;
    if (keep == null) return const [];
    final k = max(keep, 0);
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
  void _removeVersionsReference(NodeId file, List<VersionId> gone, Set<VersionId> signed) {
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
    String() || _RawText() => 2,
    _ => 3,
  };
  final (rx, ry) = (rank(x), rank(y));
  if (rx != ry) return rx.compareTo(ry);
  if (x is _RawText || y is _RawText) {
    List<int> bytes(Object? v) => v is _RawText ? v.bytes : utf8.encode(v as String);
    return _compareBytes(bytes(x), bytes(y));
  }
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
    () => _cmpValue(x.role, y.role), // outside the model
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

/// Stored text as its bytes, which need not be valid UTF-8; compares as
/// text, in byte order.
final class _RawText {
  const _RawText(this.bytes);
  final Uint8List bytes;
}

/// For tests only, not exported: step 4 of a merge (orphans, cycles, depth,
/// names) on [nodes], each a folder unless its kind is given; with [walking],
/// cycles and depth are fixed by the oracle that walks every node's
/// ancestors on each pass, as the model does, instead of the fast path; with [pathWalk], depth is fixed by the depth
/// fix the fast path replaced. Returns the conflicts and each node's parent, name and change count.
({List<AmqhoraConflict> conflicts, Map<NodeId, (NodeId?, String, int)> nodes}) fixTreeForTesting(
  Iterable<({NodeId id, NodeId? parent, String kind, String name, int changedAt})> nodes, {
  bool walking = false,
  bool pathWalk = false,
}) {
  final c = AmqhoraContainer.create(sqlite3.openInMemory(), ownsDatabase: true);
  try {
    final m = _MergeResult._(_MergeCopy._(), _MergeCopy._(), c);
    for (final n in nodes.toList()..sort((x, y) => x.id.compareTo(y.id))) {
      final row = <String, Object?>{
        'id': n.id.bytes,
        'parent_id': n.parent?.bytes,
        'type': n.kind,
        'head_version_id': null,
        'is_writable': 1,
        'is_deletable': 1,
        'keep_copies': 0,
        'change_count': 0,
        'created_at': 0,
        'updated_at': 0,
        'changed_at': n.changedAt,
        'deleted_at': null,
      };
      m.nodes[n.id] = _MNode(row, n.name, false);
    }
    if (walking) {
      m._fixOrphans();
      m._fixTreeByWalking();
      m._fixNames();
    } else if (pathWalk) {
      m._fixOrphans();
      m._fixCycles();
      m._fixDepthByPathWalk();
      m._fixNames();
    } else {
      m._fixTree();
    }
    return (conflicts: m.conflicts, nodes: {for (final n in m.nodes.values) n.id: (n.parent, n.name, n.changeCount)});
  } finally {
    c.close();
  }
}

/// A version as [versionStepsForTesting] takes it.
typedef TestVersion = ({VersionId id, NodeId node, VersionId? parent, String version, int createdAt, bool deleted});

/// For tests only, not exported: merge step 6 on [versions], with the
/// version strings of tombstones in [buried], then pruning (step 8) of each
/// of [files] in turn, with [signed] versions kept; with [reference], the
/// steps as they read before their speed-up. Returns each version's string
/// and parent afterwards, the conflicts, the versions each file's pruning
/// removed and the version tombstones.
({
  Map<VersionId, (String, VersionId?)> versions,
  List<AmqhoraConflict> conflicts,
  List<List<VersionId>> pruned,
  List<(NodeId, NodeId?, String?)> tombstones,
})
versionStepsForTesting(
  Iterable<TestVersion> versions, {
  Map<NodeId, Set<String>> buried = const {},
  List<({NodeId id, int? keep, VersionId? head})> files = const [],
  Set<VersionId> signed = const {},
  bool reference = false,
}) {
  final c = AmqhoraContainer.create(sqlite3.openInMemory(), ownsDatabase: true);
  try {
    final m = _MergeResult._(_MergeCopy._(), _MergeCopy._(), c);
    for (final v in versions.toList()..sort((x, y) => x.id.compareTo(y.id))) {
      final row = <String, Object?>{
        'id': v.id.bytes,
        'node_id': v.node.bytes,
        'parent_id': v.parent?.bytes,
        'version': v.version,
        'blob_hash': Uint8List(32),
        'media_type': 'text/plain',
        'created_at': v.createdAt,
        'deleted_at': v.deleted ? 1 : null,
      };
      m.versions[v.id] = _MVersion(row, null, null, 0, false);
    }
    for (final MapEntry(key: node, value: strings) in buried.entries) {
      m._buried[node] = {...strings};
    }
    reference ? m._fixVersionStringsReference() : m._fixVersionStrings();
    final pruned = <List<VersionId>>[];
    for (final f in files) {
      final row = <String, Object?>{
        'id': f.id.bytes,
        'parent_id': NodeId.root.bytes,
        'type': 'file',
        'head_version_id': f.head?.bytes,
        'is_writable': 1,
        'is_deletable': 1,
        'keep_copies': f.keep,
        'change_count': 0,
        'created_at': 0,
        'updated_at': 0,
        'changed_at': 0,
        'deleted_at': null,
      };
      final n = _MNode(row, 'f', false);
      final gone = reference ? m._prunedReference(n, signed) : m._pruned(n, signed);
      pruned.add(gone);
      reference ? m._removeVersionsReference(n.id, gone, signed) : m._removeVersions(n.id, gone, signed);
    }
    return (
      versions: {for (final v in m.versions.values) v.id: (v.version, v.parent)},
      conflicts: m.conflicts,
      pruned: pruned,
      tombstones: [for (final t in m._versionTombstones) (t.id, t.node, t.version)],
    );
  } finally {
    c.close();
  }
}

/// The tree before the depth fix moves anything, for the depth fix in
/// logarithmic time per move. The node to move for a node too deep is the
/// one changed last on its path below the nearest moved node, a path
/// maximum, which binary lifting finds; the nearest moved node is the
/// deepest one whose subtree, a range of the nodes in depth-first order,
/// holds the node, which a segment tree over that order finds.
final class _DepthIndex {
  _DepthIndex(this.depth, this.enter, this.leave, this.rank);

  final Int32List depth, enter, leave;

  /// Position in the order of change, then of ID.
  final Int32List rank;

  /// `up[k][i]`: the node 2^k above `i`, or -1; `best[k][i]`: the one
  /// changed last of `i` and the 2^k - 1 above it.
  final up = <Int32List>[];
  final best = <Int32List>[];

  /// Per segment of positions, the deepest moved node whose subtree holds
  /// them all, or -1.
  Int32List moved = Int32List(0);
  int size = 1;

  /// The moves of the depth fix in order, for an acyclic tree: each node's
  /// parent (or -1), its depth if it has none (1 below a missing parent),
  /// and its [rank] in the order of change.
  static List<int> moves(Int32List parent, Int32List base, Int32List rank) {
    final n = parent.length;
    // depth-first order, from every node without a parent
    final depth = Int32List.fromList(base), enter = Int32List(n), leave = Int32List(n);
    final first = Int32List(n)..fillRange(0, n, -1), next = Int32List(n)..fillRange(0, n, -1);
    for (var i = n - 1; i >= 0; i--) {
      final p = parent[i];
      if (p >= 0) {
        next[i] = first[p];
        first[p] = i;
      }
    }
    var deepest = 0, pos = 0;
    final stack = Int32List(n);
    for (var r = 0; r < n; r++) {
      if (parent[r] >= 0) continue;
      deepest = max(deepest, depth[r]);
      enter[r] = pos++;
      var top = 0;
      stack[top++] = r;
      while (top > 0) {
        final x = stack[top - 1];
        final c = first[x];
        if (c < 0) {
          leave[x] = pos;
          top--;
          continue;
        }
        first[x] = next[c];
        depth[c] = depth[x] + 1;
        deepest = max(deepest, depth[c]);
        enter[c] = pos++;
        stack[top++] = c;
      }
    }
    if (deepest <= maxDepth) return const [];
    final t = _DepthIndex(depth, enter, leave, rank);
    t.up.add(parent);
    t.best.add(Int32List.fromList(List<int>.generate(n, (i) => i)));
    for (var k = 1; 1 << k <= deepest; k++) {
      final pu = t.up[k - 1], pb = t.best[k - 1];
      final u = Int32List(n)..fillRange(0, n, -1), b = Int32List.fromList(pb);
      for (var i = 0; i < n; i++) {
        final mid = pu[i];
        if (mid >= 0) {
          u[i] = pu[mid];
          b[i] = t._later(pb[i], pb[mid]);
        }
      }
      t.up.add(u);
      t.best.add(b);
    }
    while (t.size < n) {
      t.size *= 2;
    }
    t.moved = Int32List(2 * t.size)..fillRange(0, 2 * t.size, -1);
    final moves = <int>[];
    for (var x = 0; x < n; x++) {
      final d = depth[x];
      // the path of x: x and the nodes above it at depth `top` or deeper
      final c = t._nearestMoved(x);
      var now = c >= 0 ? d - depth[c] + 1 : d;
      var top = c >= 0 ? depth[c] + 1 : 2;
      while (now > maxDepth) {
        final y = t._pathBest(x, d + 1 - top);
        moves.add(y);
        t._markMoved(y);
        now = d - depth[y] + 1;
        top = depth[y] + 1;
      }
    }
    return moves;
  }

  /// Of two nodes, the one changed last.
  int _later(int x, int y) => rank[y] > rank[x] ? y : x;

  /// The node changed last of [x] and the [count] - 1 nodes above it.
  int _pathBest(int x, int count) {
    var result = x;
    for (var k = 0; count > 0; k++, count >>= 1) {
      if (count & 1 == 1) {
        result = _later(result, best[k][x]);
        x = up[k][x];
      }
    }
    return result;
  }

  void _markMoved(int y) {
    for (var l = enter[y] + size, r = leave[y] + size; l < r; l >>= 1, r >>= 1) {
      if (l & 1 == 1) _deeper(l++, y);
      if (r & 1 == 1) _deeper(--r, y);
    }
  }

  void _deeper(int slot, int y) {
    final c = moved[slot];
    if (c < 0 || depth[y] > depth[c]) moved[slot] = y;
  }

  /// The deepest moved node of [x] and those above it, or -1.
  int _nearestMoved(int x) {
    var result = -1;
    for (var slot = enter[x] + size; slot > 0; slot >>= 1) {
      final c = moved[slot];
      if (c >= 0 && (result < 0 || depth[c] > depth[result])) result = c;
    }
    return result;
  }
}
