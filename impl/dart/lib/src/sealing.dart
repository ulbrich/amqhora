part of 'container.dart';

/// Sealing what is already stored, and replacing the data key.
extension AmqhoraSealing on AmqhoraContainer {
  /// Seals what is plain in [node] and everything below it, also in the
  /// trash: names (never the root's), the content, comment and author of
  /// every version, and previews. Sealing the root seals the whole container.
  /// Needs the container unlocked (`NOT_ENCRYPTED`, `LOCKED`); a signed
  /// version cannot be sealed (`SIGNED`). Plain content no version needs any
  /// more is deleted at once; `secure_delete` overwrites it, and [compact]
  /// gives the space back.
  void seal(NodeId node) => _transaction(() {
    _existing(node);
    _requireKey();
    final sub = _subtreeIds(node);
    final plain = [
      for (final id in sub)
        for (final row in _db.select(
          'SELECT v.id, v.blob_hash FROM versions v JOIN blobs b ON b.hash = v.blob_hash '
          'WHERE v.node_id = ? AND b.encryption IS NULL',
          [id.bytes],
        ))
          (id: _id(row['id']), node: id, hash: row['blob_hash'] as Uint8List),
    ];
    for (final v in plain) {
      if (_isSigned(v.id)) _fail(AmqhoraErrorCode.signed, 'Version ${v.id} is signed');
    }
    // the content is checked before anything is written
    final sealedHashes = <String, Uint8List>{
      for (final v in plain) _hex(v.hash): _resealedHash(v.hash, from: null, to: _key!),
    };
    final changed = <NodeId>{};
    for (final id in sub) {
      final n = this.node(id)!;
      if (n.isRoot || n.isNameSealed) continue;
      final (value, mac) = _storedName(id, n.name, true);
      _db.execute('UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?', [value, mac, id.bytes]);
      changed.add(id);
    }
    final stored = <String>{};
    for (final v in plain) {
      final hash = sealedHashes[_hex(v.hash)]!;
      if (stored.add(_hex(v.hash))) _storeResealed(v.hash, hash, from: null);
      final version = this.version(v.id)!;
      _db.execute('UPDATE versions SET blob_hash = ?, comment = ?, created_by = ? WHERE id = ?', [
        hash,
        _sealedText('comment', v.id, version.comment),
        _sealedText('created_by', v.id, version.createdBy),
        v.id.bytes,
      ]);
      changed.add(v.node);
    }
    for (final old in sealedHashes.keys) {
      _db.execute('DELETE FROM blobs WHERE hash = ? AND NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = ?1)', [
        _hexToBytes(old),
      ]);
    }
    for (final id in sub) {
      if (_previewRows(id).any((p) => !p.isSealed)) {
        _sealPreviews(id);
        changed.add(id);
      }
    }
    for (final id in changed) {
      _db.execute('UPDATE nodes SET change_count = change_count + 1 WHERE id = ?', [id.bytes]);
    }
  });

  /// Replaces the data key with a new one, wrapped only with [password]:
  /// every other password and key is removed, since it wraps the old data
  /// key. Everything sealed is sealed again, so whoever had the old data key
  /// cannot read what is sealed from now on. Returns the ID of the new
  /// wrapping. Needs the container unlocked; a signed sealed version cannot
  /// be sealed again (`SIGNED`).
  ///
  /// Runs only outside a transaction of the caller ([StateError]): the
  /// container switches to the new key when the change is committed, and
  /// could not switch back if the caller rolled it back.
  NodeId rekeyWithPassword(String password, {String? label}) {
    final bytes = utf8.encode(password);
    return _rekey(bytes.isEmpty || bytes.length > maxPasswordBytes ? null : bytes, null, label);
  }

  /// [rekeyWithPassword] with a 256-bit key from the app.
  NodeId rekeyWithKey(Uint8List key, {String? label}) => _rekey(null, key.length == dataKeySize ? key : null, label);

  NodeId _rekey(Uint8List? password, Uint8List? raw, String? label) {
    if (!_db.autocommit) throw StateError('Replace the data key outside a transaction');
    final wid = _ids.next();
    final now = _now();
    final old = _key;
    DataKey? created;
    try {
      _transaction(() {
        _checkNewId(wid);
        _checkSecret(password, raw, label);
        _requireKey();
        if (_flag(
          'SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash '
          'JOIN signatures g ON g.version_id = v.id WHERE b.encryption IS NOT NULL)',
          [],
        )) {
          _fail(AmqhoraErrorCode.signed, 'A sealed version is signed');
        }
        final secret = _random.bytes(dataKeySize);
        final fresh = created = DataKey(_random.bytes(keyIdSize), secret);
        // everything sealed: open with the old key, seal with the new one;
        // the content is checked before anything is written
        final names = _db.select("SELECT id, name FROM nodes WHERE typeof(name) = 'blob'");
        final texts = _db.select('SELECT id, comment, created_by FROM versions');
        final blobs = [
          for (final row in _db.select('SELECT hash FROM blobs WHERE encryption IS NOT NULL'))
            (hash: row['hash'] as Uint8List, resealed: _resealedHash(row['hash'] as Uint8List, from: old, to: fresh)),
        ];
        final previews = _db.select('SELECT node_id, max_px, data FROM previews WHERE encryption IS NOT NULL');
        Uint8List reseal(Uint8List context, Uint8List value) {
          _key = old;
          final plain = _open(context, value);
          _key = fresh;
          return _seal(context, plain);
        }

        for (final row in names) {
          final context = sealContext('nodes.name', [row['id'] as Uint8List]);
          _key = old;
          final String name;
          try {
            name = decodeUtf8(_open(context, row['name'] as Uint8List));
          } on FormatException {
            _fail(AmqhoraErrorCode.corrupt, 'A sealed name is not valid UTF-8');
          }
          _key = fresh;
          _db.execute('UPDATE nodes SET name = ?, name_mac = ? WHERE id = ?', [
            _seal(context, utf8.encode(name)),
            _nameMac(name),
            row['id'],
          ]);
        }
        for (final row in texts) {
          for (final column in ['comment', 'created_by']) {
            final value = row[column];
            if (value is! Uint8List) continue;
            _db.execute('UPDATE versions SET $column = ? WHERE id = ?', [
              reseal(sealContext('versions.$column', [row['id'] as Uint8List]), value),
              row['id'],
            ]);
          }
        }
        _key = fresh; // _storeResealed seals with the current key
        for (final (:hash, :resealed) in blobs) {
          if (_sameBytes(resealed, hash)) continue; // the same key again
          _storeResealed(hash, resealed, from: old);
          _db.execute('UPDATE versions SET blob_hash = ? WHERE blob_hash = ?', [resealed, hash]);
          _db.execute('DELETE FROM blobs WHERE hash = ?', [hash]);
        }
        for (final row in previews) {
          final context = sealContext('previews.data', [row['node_id'] as Uint8List, be32(row['max_px'] as int)]);
          _db.execute('UPDATE previews SET data = ? WHERE node_id = ? AND max_px = ?', [
            reseal(context, row['data'] as Uint8List),
            row['node_id'],
            row['max_px'],
          ]);
        }
        _db.execute('DELETE FROM encryption_keys');
        _insertWrapping(wid, fresh, password, raw, label, now);
      });
    } catch (_) {
      _key = old;
      created?.wipe();
      rethrow;
    }
    old?.wipe();
    _key = created;
    return wid;
  }

  /// The hash the content of the blob [hash] gets sealed with [to]: the
  /// MAC of the plain content. [from] is the key the blob is sealed with now,
  /// `null` if it is plain. Checks the content first (README R13): chunks
  /// 0 to n-1, their sizes adding up to the blob's, each as long as its
  /// size, and the content matching [hash]; else `CORRUPT`. Compressed
  /// content needs a newer version of this library (`UNSUPPORTED_VERSION`).
  /// One chunk at a time is in memory.
  Uint8List _resealedHash(Uint8List hash, {required DataKey? from, required DataKey to}) {
    final blob = _db.select('SELECT size, compression FROM blobs WHERE hash = ?', [hash]).first;
    if (blob['compression'] != null) {
      _fail(AmqhoraErrorCode.unsupportedVersion, 'Compressed content needs a newer version of this library');
    }
    var total = 0;
    for (final (i, (seq, size)) in _chunkIndex(hash).indexed) {
      if (seq != i) _fail(AmqhoraErrorCode.corrupt, 'Chunk $i of ${_hex(hash)} is missing');
      total += size;
    }
    if (total != blob['size']) _fail(AmqhoraErrorCode.corrupt, 'The chunks of ${_hex(hash)} do not add up to its size');
    final stored = _DigestSink(), resealed = _DigestSink();
    final checking = from == null
        ? sha256.startChunkedConversion(stored)
        : Hmac(sha256, from.content).startChunkedConversion(stored);
    final hashing = Hmac(sha256, to.content).startChunkedConversion(resealed);
    for (final piece in _plainChunks(hash, from)) {
      checking.add(piece);
      hashing.add(piece);
    }
    checking.close();
    hashing.close();
    if (!_sameBytes(Uint8List.fromList(stored.value!.bytes), hash)) {
      _fail(AmqhoraErrorCode.corrupt, 'Content ${_hex(hash)} does not match its hash');
    }
    return Uint8List.fromList(resealed.value!.bytes);
  }

  /// Stores the content of the blob [hash], checked by [_resealedHash], as
  /// [newHash] sealed with the current key, in the same chunks.
  void _storeResealed(Uint8List hash, Uint8List newHash, {required DataKey? from}) {
    final size = _db.select('SELECT size FROM blobs WHERE hash = ?', [hash]).first['size'] as int;
    _storeBlob(newHash, size, _plainChunks(hash, from), true);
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

  /// A version's text sealed for its column, or `null`.
  Uint8List? _sealedText(String column, NodeId version, String? text) =>
      text == null ? null : _seal(sealContext('versions.$column', [version.bytes]), utf8.encode(text));

  bool _isSigned(VersionId version) =>
      _flag('SELECT EXISTS (SELECT 1 FROM signatures WHERE version_id = ?)', [version.bytes]);

  /// The node and everything below it, also what is in the trash.
  List<NodeId> _subtreeIds(NodeId id) => [
    for (final row in _db.select(
      'WITH RECURSIVE down(id) AS (SELECT ? UNION SELECT n.id FROM nodes n JOIN down ON n.parent_id = down.id) '
      'SELECT id FROM down',
      [id.bytes],
    ))
      _id(row['id']),
  ];
}
