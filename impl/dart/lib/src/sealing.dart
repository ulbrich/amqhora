part of 'container.dart';

/// How many times the content of a blob has been checked before it is
/// sealed or sealed again; tests read it ([blobChecksForTesting]).
int _blobChecks = 0;

/// For tests only, not exported: how many times the content of a blob has
/// been checked before it is sealed or sealed again.
@visibleForTesting
int get blobChecksForTesting => _blobChecks;

/// What [_Sealing._checkSeal] finds: everything plain in a subtree, checked.
typedef _SealPlan = ({
  List<NodeId> subtree,
  List<({VersionId id, NodeId node, Uint8List hash, Object? comment, Object? createdBy})> versions,
  Map<String, Uint8List> sealedHashes,
  List<AmqhoraNode> names,
});

/// What [_Sealing._checkRekey] finds: everything sealed, opened with the
/// data key.
typedef _RekeyPlan = ({
  List<({Uint8List id, String name})> names,
  List<({Uint8List id, String column, Uint8List plain})> texts,
  List<Uint8List> blobs,
  List<({Uint8List node, int maxPx, Uint8List plain})> previews,
  List<_StoredValue> values,
});

/// Sealing what is already stored, and replacing the data key.
extension _Sealing on AmqhoraContainer {
  void _sealNode(NodeId node) => _transaction(() => _applySeal(_checkSeal(node)));

  /// Order: SPECIFICATION 3.3, `seal`, then the damage that sealing would
  /// meet (`CORRUPT`), before anything is written: the content, sealed
  /// comments and authors, sealed names.
  _SealPlan _checkSeal(NodeId node) {
    _need(_nodeOrNull(node), AmqhoraErrorCode.notFound, 'No node $node');
    _ensure(_hasKey, AmqhoraErrorCode.notEncrypted, AmqhoraContainer._noKeys);
    _ensure(_key != null, AmqhoraErrorCode.locked, AmqhoraContainer._locked);
    // the order of the random draws (conformance/README.md): comments and
    // authors by version ID, names by node ID, content by hash, previews by
    // node ID and size
    final sub = _subtreeIds(node)..sort();
    final plain = [
      for (final id in sub)
        for (final row in _select(
          'SELECT v.id, v.blob_hash FROM versions v JOIN blobs b ON b.hash = v.blob_hash '
          'WHERE v.node_id = ? AND b.encryption IS NULL',
          [id.bytes],
        ))
          (id: _id(row['id']), node: id, hash: row['blob_hash'] as Uint8List),
    ]..sort((x, y) => x.id.compareTo(y.id));
    _ensure(!plain.any((v) => _isSigned(v.id)), AmqhoraErrorCode.signed, 'A version to seal is signed');
    final sealedHashes = <String, Uint8List>{};
    for (final v in plain) {
      sealedHashes.putIfAbsent(_hex(v.hash), () => _resealedHash(v.hash, from: null, to: _key!)!);
    }
    // as stored; a value sealed already is kept if it opens as text
    final versions = <({VersionId id, NodeId node, Uint8List hash, Object? comment, Object? createdBy})>[];
    for (final v in plain) {
      final row = _select('SELECT comment, created_by FROM versions WHERE id = ?', [v.id.bytes]).single;
      _openText(sealContext('versions.comment', [v.id.bytes]), row['comment']);
      _openText(sealContext('versions.created_by', [v.id.bytes]), row['created_by']);
      versions.add((id: v.id, node: v.node, hash: v.hash, comment: row['comment'], createdBy: row['created_by']));
    }
    final names = [for (final id in sub) _nodeOrNull(id)!];
    return (
      subtree: sub,
      versions: versions,
      sealedHashes: sealedHashes,
      names: [
        for (final n in names)
          if (!n.isRoot && !n.isNameSealed) n,
      ],
    );
  }

  void _applySeal(_SealPlan plan) {
    final (:subtree, :versions, :sealedHashes, :names) = plan;
    // plain text is sealed, a value sealed already kept
    Object? sealColumn(String column, VersionId id, Object? value) =>
        value is String ? _seal(sealContext('versions.$column', [id.bytes]), utf8.encode(value)) : value;
    final texts = [
      for (final v in versions)
        (comment: sealColumn('comment', v.id, v.comment), createdBy: sealColumn('created_by', v.id, v.createdBy)),
    ];
    final changed = <NodeId>{};
    for (final n in names) {
      final (value, mac) = _storedName(n.id, n.name, true);
      _run('UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?', [value, mac, n.id.bytes]);
      changed.add(n.id);
    }
    for (final old in sealedHashes.keys.toList()..sort()) {
      _storeResealed(_hexToBytes(old), sealedHashes[old]!, from: null, to: _key!);
    }
    for (final (i, v) in versions.indexed) {
      _run('UPDATE versions SET blob_hash = ?, comment = ?, created_by = ? WHERE id = ?', [
        sealedHashes[_hex(v.hash)]!,
        texts[i].comment,
        texts[i].createdBy,
        v.id.bytes,
      ]);
      changed.add(v.node);
    }
    for (final old in sealedHashes.keys) {
      _run('DELETE FROM blobs WHERE hash = ? AND NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = ?1)', [
        _hexToBytes(old),
      ]);
    }
    for (final id in subtree) {
      if (_previewRows(id).any((p) => !p.isSealed)) {
        _sealPreviews(id);
        changed.add(id);
      }
    }
    for (final id in changed) {
      _run('UPDATE nodes SET change_count = $_nextChangeCount WHERE id = ?', [id.bytes]);
    }
  }

  NodeId _rekeyWithPassword(String password, {String? label}) {
    final bytes = utf8.encode(password);
    return _rekey(bytes.isEmpty || bytes.length > maxPasswordBytes ? null : bytes, null, label);
  }

  NodeId _rekeyWithKey(Uint8List key, {String? label}) => _rekey(null, key.length == dataKeySize ? key : null, label);

  /// Replacing the data key runs in two passes. The checks in a read
  /// transaction; then, with no lock held, for a password the new data key
  /// (data key, key ID) and Argon2id (salt); then, in one write transaction,
  /// the checks again, for a raw key the new data key, the wrapping's nonce
  /// and the writes, which draw the nonces of sealing again. So the draws
  /// are Go's and Rust's, also when the second checks fail. The content is
  /// checked again only if another connection wrote meanwhile (`PRAGMA
  /// data_version`).
  NodeId _rekey(Uint8List? password, Uint8List? raw, String? label) {
    if (!_db.autocommit) throw StateError('Replace the data key outside a transaction');
    final wid = _ids.next();
    final now = _now();
    final checkedAt = _transaction(write: false, () {
      _checkRekey(wid, password, raw, label, content: true);
      return _dataVersion();
    });
    final old = _key!;
    DataKey? fresh;
    _Derived? derived;
    try {
      if (password != null) {
        fresh = _newDataKey();
        derived = _derive(password);
      }
      _transaction(() {
        final plan = _checkRekey(wid, password, raw, label, content: _dataVersion() != checkedAt);
        final key = fresh ??= _newDataKey();
        final wrapping = _wrap(wid, key, password, raw, derived: derived);
        _applyRekey(plan, old, key);
        _run('DELETE FROM encryption_keys');
        _storeWrapping(wid, key, wrapping, label, now);
      });
    } catch (_) {
      fresh?.wipe();
      rethrow;
    } finally {
      derived?.kek.fillRange(0, derived.kek.length, 0);
    }
    old.wipe();
    _key = fresh;
    return wid;
  }

  /// Order: SPECIFICATION 3.3, `rekey`, then the damage that sealing again
  /// would meet (`CORRUPT`), before anything is written: with [content], the
  /// sealed content first, as in the other libraries, so that a file with
  /// several faults fails with the same error everywhere; then sealed names,
  /// comments and authors, previews, and the values in the apps' tables.
  _RekeyPlan _checkRekey(NodeId wid, Uint8List? password, Uint8List? raw, String? label, {required bool content}) {
    _ensure(!_idUsed(wid), AmqhoraErrorCode.idTaken, 'ID $wid is in use');
    _ensure(!_idBuried(wid), AmqhoraErrorCode.hardDeleted, 'ID $wid was hard-deleted');
    _ensure(password != null || raw != null, AmqhoraErrorCode.invalidKey, AmqhoraContainer._invalidSecret);
    _ensure(AmqhoraContainer._validLabel(label), AmqhoraErrorCode.invalidText, AmqhoraContainer._invalidLabel);
    _ensure(_hasKey, AmqhoraErrorCode.notEncrypted, AmqhoraContainer._noKeys);
    _ensure(_key != null, AmqhoraErrorCode.locked, AmqhoraContainer._locked);
    _ensure(
      !_flag(
        'SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash '
        'JOIN signatures g ON g.version_id = v.id WHERE b.encryption IS NOT NULL)',
        [],
      ),
      AmqhoraErrorCode.signed,
      'A sealed version is signed',
    );
    final blobs = [
      for (final row in _select('SELECT hash FROM blobs WHERE encryption IS NOT NULL ORDER BY hash'))
        row['hash'] as Uint8List,
    ];
    if (content) {
      for (final hash in blobs) {
        _resealedHash(hash, from: _key, to: null);
      }
    }
    final names = [
      for (final row in _select("SELECT id, name FROM nodes WHERE typeof(name) = 'blob' ORDER BY id"))
        (id: row['id'] as Uint8List, name: _openName(row['id'] as Uint8List, row['name'])!),
    ];
    // only what is sealed: plain text is not read here
    final texts = <({Uint8List id, String column, Uint8List plain})>[];
    for (final row in _select(
      "SELECT id, CASE typeof(comment) WHEN 'blob' THEN comment END AS comment, "
      "CASE typeof(created_by) WHEN 'blob' THEN created_by END AS created_by FROM versions ORDER BY id",
    )) {
      for (final column in ['comment', 'created_by']) {
        final value = row[column];
        if (value is! Uint8List) continue;
        final context = sealContext('versions.$column', [row['id'] as Uint8List]);
        _openText(context, value); // CORRUPT unless it is text
        texts.add((id: row['id'] as Uint8List, column: column, plain: _open(context, value)));
      }
    }
    final previews = [
      for (final row in _select(
        'SELECT node_id, max_px, data FROM previews WHERE encryption IS NOT NULL ORDER BY node_id, max_px',
      ))
        (
          node: row['node_id'] as Uint8List,
          maxPx: row['max_px'] as int,
          plain: _open(
            sealContext('previews.data', [row['node_id'] as Uint8List, be32(row['max_px'] as int)]),
            row['data'] as Uint8List,
          ),
        ),
    ];
    return (names: names, texts: texts, blobs: blobs, previews: previews, values: _checkValues());
  }

  /// Seals everything in [plan] again, sealed with [old] now, with [fresh].
  void _applyRekey(_RekeyPlan plan, DataKey old, DataKey fresh) {
    for (final (:id, :name) in plan.names) {
      _run('UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?', [
        _sealWith(fresh, sealContext('nodes.name', [id]), utf8.encode(name)),
        AmqhoraContainer._nameMacWith(fresh, name),
        id,
      ]);
    }
    for (final (:id, :column, :plain) in plan.texts) {
      _run('UPDATE versions SET $column = ? WHERE id = ?', [
        _sealWith(fresh, sealContext('versions.$column', [id]), plain),
        id,
      ]);
    }
    for (final hash in plan.blobs) {
      final resealed = _resealedHash(hash, from: old, to: fresh)!;
      if (_sameBytes(resealed, hash)) continue; // the same key again
      _storeResealed(hash, resealed, from: old, to: fresh);
      _run('UPDATE versions SET blob_hash = ? WHERE blob_hash = ?', [resealed, hash]);
      _run('DELETE FROM blobs WHERE hash = ?', [hash]);
    }
    for (final (:node, :maxPx, :plain) in plan.previews) {
      _run('UPDATE previews SET data = ? WHERE node_id = ? AND max_px = ?', [
        _sealWith(fresh, sealContext('previews.data', [node, be32(maxPx)]), plain),
        node,
        maxPx,
      ]);
    }
    _resealValues(plan.values, old, fresh);
  }

  /// The hash the content of the blob [hash] gets sealed with [to]: the
  /// MAC of the plain content. [from] is the key the blob is sealed with now,
  /// `null` if it is plain. Checks the content first (SPECIFICATION R13): chunks
  /// 0 to n-1, their sizes adding up to the blob's, each as long as its
  /// size, and the content matching [hash]; else `CORRUPT`. Compressed
  /// content needs a newer version of this library (`UNSUPPORTED_VERSION`).
  /// One chunk at a time is in memory.
  Uint8List? _resealedHash(Uint8List hash, {required DataKey? from, required DataKey? to}) {
    _blobChecks++;
    final blob = _select('SELECT size, compression FROM blobs WHERE hash = ?', [hash]).first;
    if (blob['compression'] != null) {
      _fail(AmqhoraErrorCode.unsupportedVersion, 'Compressed content needs a newer version of this library');
    }
    var total = 0;
    for (final (i, (seq, size)) in _chunkIndex(hash).indexed) {
      if (seq != i) _fail(AmqhoraErrorCode.corrupt, 'Chunk $i of ${_hex(hash)} is missing');
      total += size;
    }
    if (total != blob['size']) _fail(AmqhoraErrorCode.corrupt, 'The chunks of ${_hex(hash)} do not add up to its size');
    final checking = from == null ? Sha256Hasher() : Sha256Hasher.hmac(from.content);
    final hashing = to == null ? null : Sha256Hasher.hmac(to.content);
    for (final piece in _plainChunks(hash, from)) {
      checking.add(piece);
      hashing?.add(piece);
    }
    final resealed = hashing?.close();
    if (!_sameBytes(checking.close(), hash)) {
      _fail(AmqhoraErrorCode.corrupt, 'Content ${_hex(hash)} does not match its hash');
    }
    return resealed;
  }

  /// Stores the content of the blob [hash], checked by [_resealedHash], as
  /// [newHash] sealed with [to], in the same chunks.
  void _storeResealed(Uint8List hash, Uint8List newHash, {required DataKey? from, required DataKey to}) {
    final size = _select('SELECT size FROM blobs WHERE hash = ?', [hash]).first['size'] as int;
    _storeBlob(newHash, size, _plainChunks(hash, from), true, key: to);
  }

  /// The plain chunks of the blob [hash], sealed with [from] or plain; each
  /// as long as its size, else `CORRUPT`.
  Iterable<Uint8List> _plainChunks(Uint8List hash, DataKey? from) sync* {
    for (final chunk in _storedChunks(hash)) {
      final data = chunk.data ?? _fail(AmqhoraErrorCode.corrupt, 'Chunk ${chunk.seq} of ${_hex(hash)} is missing');
      final plain = from == null
          ? data
          : openWith(_sodium, from.seal, from.id, sealContext('blob_chunks.data', [hash, be64(chunk.seq)]), data) ??
                _fail(AmqhoraErrorCode.corrupt, 'A sealed value does not open');
      if (plain.length != chunk.size) _fail(AmqhoraErrorCode.corrupt, 'Chunk ${chunk.seq} of ${_hex(hash)} is damaged');
      yield plain;
    }
  }

  bool _isSigned(VersionId version) =>
      _flag('SELECT EXISTS (SELECT 1 FROM signatures WHERE version_id = ?)', [version.bytes]);

  /// The node and everything below it, also what is in the trash.
  List<NodeId> _subtreeIds(NodeId id) => [
    for (final row in _select(
      'WITH RECURSIVE down(id) AS (SELECT ? UNION $_childrenStep) '
      'SELECT id FROM down',
      [id.bytes],
    ))
      _id(row['id']),
  ];
}
