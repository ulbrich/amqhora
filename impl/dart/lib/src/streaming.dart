part of 'container.dart';

/// Reading and writing content chunk by chunk, so a large file never has to
/// fit in memory and the app's event loop runs between chunks.
extension _Streaming on AmqhoraContainer {
  /// [AmqhoraContainer.openRead].
  Stream<Uint8List> _openRead(NodeId file, {VersionId? version, int start = 0, int? end}) async* {
    final found = _transaction(write: false, () {
      final n = _file(file);
      final id = version ?? n.head;
      if (id == null) return null;
      final v = _versionOf(n, id);
      final hash = _hexToBytes(v.hash);
      final blob = _select('SELECT compression, encryption FROM blobs WHERE hash = ?', [hash]).first;
      if (blob['compression'] != null) {
        _fail(AmqhoraErrorCode.unsupportedVersion, 'Compressed content needs a newer version of this library');
      }
      final sealed = blob['encryption'] != null;
      if (sealed && _key == null) _fail(AmqhoraErrorCode.locked, 'The content is sealed and the container locked');
      return (hash: hash, size: v.size, sealed: sealed, chunks: _chunkIndex(hash));
    });
    if (found == null) {
      // no content reads like empty content
      RangeError.checkValueInInterval(start, 0, 0, 'start');
      if (end != null) RangeError.checkValueInInterval(end, 0, 0, 'end');
      return;
    }
    final (:hash, :size, :sealed, :chunks) = found;
    final stop = end ?? size;
    RangeError.checkValueInInterval(start, 0, size, 'start');
    RangeError.checkValueInInterval(stop, start, size, 'end');
    final whole = start == 0 && stop == size;
    final hashing = !whole
        ? null
        : sealed
        ? Sha256Hasher.hmac(_key!.content)
        : Sha256Hasher();
    var offset = 0;
    for (final (i, (seq, chunkSize)) in chunks.indexed) {
      final chunkEnd = offset + chunkSize;
      if (chunkEnd > start && offset < stop) {
        if (seq != i) _fail(AmqhoraErrorCode.corrupt, 'Chunk $i of ${_hex(hash)} is missing');
        // each chunk in its own read transaction, which checks that the data
        // key is still current: after a rekey, LOCKED or a changed content
        final data = _transaction(write: false, () {
          if (sealed && _key == null) _fail(AmqhoraErrorCode.locked, 'The container was locked while reading');
          final stored = _chunkData(hash, seq);
          if (stored == null) {
            if (!_flag('SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)', [hash])) {
              throw const ContentChangedException();
            }
            _fail(AmqhoraErrorCode.corrupt, 'Chunk $seq of ${_hex(hash)} is missing');
          }
          return sealed ? _open(sealContext('blob_chunks.data', [hash, be64(seq)]), stored) : stored;
        });
        if (data.length != chunkSize) _fail(AmqhoraErrorCode.corrupt, 'Chunk $seq of ${_hex(hash)} is damaged');
        hashing?.add(data);
        final from = start > offset ? start - offset : 0;
        final to = stop < chunkEnd ? stop - offset : chunkSize;
        yield from == 0 && to == chunkSize ? data : Uint8List.sublistView(data, from, to);
      }
      offset = chunkEnd;
      if (offset >= stop && !whole) break;
    }
    if (hashing != null) {
      if (!_sameBytes(hashing.close(), hash) || offset != size) {
        _fail(AmqhoraErrorCode.corrupt, 'Content ${_hex(hash)} does not match its hash');
      }
    }
  }

  /// [AmqhoraContainer.writeStream].
  Future<VersionId> _writeStream(
    NodeId file,
    Stream<List<int>> content, {
    required String mediaType,
    String? comment,
    String? createdBy,
    bool sealed = false,
  }) async {
    final vid = _ids.next();
    final now = _now();
    final key = _transaction(write: _queryOnly, () {
      _checkWrite(file, vid, mediaType, comment, createdBy, sealed);
      return _stagingKey(sealed);
    });
    final staged = await _stage(content, key);
    try {
      _transaction(() {
        final plan = _checkWrite(file, vid, mediaType, comment, createdBy, sealed, stagedWith: key?.id);
        _applyWrite(
          plan,
          vid,
          now,
          staged.size,
          () => staged.hash,
          staged.chunks,
          mediaType: mediaType,
          comment: comment,
          createdBy: createdBy,
          sealed: sealed,
        );
      });
      return vid;
    } finally {
      staged.drop();
    }
  }

  /// [AmqhoraContainer.createFileFrom].
  Future<NodeId> _createFileFrom(
    String name,
    Stream<List<int>> content, {
    NodeId? into,
    bool sealedName = false,
    required String mediaType,
    String? comment,
    String? createdBy,
    bool sealed = false,
  }) async {
    final id = _ids.next();
    final vid = _ids.next();
    final now = _now();
    final folder = into ?? NodeId.root;
    void check({Uint8List? stagedWith}) => _checkCreateFileWithContent(
      id,
      folder,
      name,
      sealedName,
      vid,
      mediaType,
      comment,
      createdBy,
      sealed,
      stagedWith: stagedWith,
    );

    final key = _transaction(write: _queryOnly, () {
      check();
      return _stagingKey(sealed);
    });
    final staged = await _stage(content, key);
    try {
      _transaction(() {
        check(stagedWith: key?.id);
        _applyCreate(NodeKind.file, id, folder, name, sealedName, now);
        _applyWrite(
          (file: id, head: null, label: '1'),
          vid,
          now,
          staged.size,
          () => staged.hash,
          staged.chunks,
          mediaType: mediaType,
          comment: comment,
          createdBy: createdBy,
          sealed: sealed,
        );
      });
      return id;
    } finally {
      staged.drop();
    }
  }

  /// Whether the connection refuses writes (`PRAGMA query_only`, which
  /// [openContainer] sets with `readOnly`). The first pass of a streamed
  /// write then begins as a write transaction, which fails as any other
  /// write does, before the stream is read.
  bool get _queryOnly => _select('PRAGMA query_only').first.values.first == 1;

  /// A copy of the data key for content to stage sealed, or `null`; the
  /// caller has checked that the key is there if [sealed]. A copy, as lock()
  /// wipes the container's key in place.
  ({Uint8List id, Uint8List content})? _stagingKey(bool sealed) =>
      sealed ? (id: Uint8List.fromList(_key!.id), content: Uint8List.fromList(_key!.content)) : null;

  /// Reads [content] to its end into a new temporary table, hashed (keyed
  /// with [key] if given) and in chunks of `info.chunkSize`. Sealed content
  /// is staged sealed too, as temporary tables can reach the disk. The
  /// staging key never reaches the file and is used for this stream only, so
  /// a counter is a safe nonce; nothing comes from the container's random
  /// source, which keeps its results reproducible. If reading fails, the
  /// table is gone and the error comes through.
  Future<_Staged> _stage(Stream<List<int>> content, ({Uint8List id, Uint8List content})? key) async {
    // a name no other stream on this connection has
    final table = 'temp.amqhora_staging_${_hex(SecureRandomSource().bytes(8))}';
    final staging = key != null ? SecureRandomSource().bytes(dataKeySize) : null;
    final staged = _Staged(this, table, key, staging);
    _db.execute('CREATE TABLE $table (seq INTEGER PRIMARY KEY, data BLOB NOT NULL)');
    try {
      final hashing = key != null ? Sha256Hasher.hmac(key.content) : Sha256Hasher();
      final chunkSize = info.chunkSize;
      final buffer = BytesBuilder(copy: false);
      void stage(Uint8List chunk) {
        hashing.add(chunk);
        final seq = staged.count++;
        _db.execute('INSERT INTO $table (seq, data) VALUES (?, ?)', [
          seq,
          staging == null
              ? chunk
              : _sodium.sealXChaCha20Poly1305(staging, _Staged.nonce(seq), chunk, _Staged.noContext),
        ]);
        staged.size += chunk.length;
      }

      await for (final part in content) {
        buffer.add(part);
        if (buffer.length >= chunkSize) {
          final bytes = buffer.takeBytes();
          var offset = 0;
          for (; bytes.length - offset >= chunkSize; offset += chunkSize) {
            stage(Uint8List.sublistView(bytes, offset, offset + chunkSize));
          }
          buffer.add(Uint8List.sublistView(bytes, offset));
        }
      }
      if (buffer.length > 0) stage(buffer.takeBytes());
      staged.hash = hashing.close();
      return staged;
    } catch (_) {
      staged.drop();
      rethrow;
    }
  }
}

/// Content read into a temporary table of the container's connection,
/// waiting to become a version.
final class _Staged {
  _Staged(this._c, this._table, this._key, this._staging);

  final AmqhoraContainer _c;
  final String _table;
  final ({Uint8List id, Uint8List content})? _key;
  final Uint8List? _staging;
  int count = 0;
  int size = 0;

  /// The hash of the content, keyed with the data key if it is sealed.
  late final Uint8List hash;

  static final noContext = Uint8List(0);

  static Uint8List nonce(int seq) => Uint8List(nonceSize)..setAll(nonceSize - 8, be64(seq));

  /// The plain chunks, in order. Runs in the apply step, which must not
  /// fail with a format error code: the staging table is this connection's
  /// own, not part of the file, so a chunk missing or changed there is a
  /// [StateError], as a failing disk would be an I/O error.
  Iterable<Uint8List> chunks() sync* {
    final staging = _staging;
    for (var seq = 0; seq < count; seq++) {
      final rows = _c._db.select('SELECT data FROM $_table WHERE seq = ?', [seq]);
      final data = rows.isEmpty ? null : rows.first['data'];
      if (data is! Uint8List) throw StateError('The staged chunk $seq is gone');
      yield staging == null
          ? data
          : _c._sodium.openXChaCha20Poly1305(staging, nonce(seq), data, noContext) ??
                (throw StateError('The staged chunk $seq does not open'));
    }
  }

  /// Wipes the keys and drops the table: also after the container was
  /// closed, on a database it does not own (one it owned took the table
  /// with it). It never throws, so that it hides neither the error of the
  /// operation nor its success: a table it cannot drop (the database was
  /// closed by its owner) is a temporary one and goes with the connection.
  void drop() {
    final (staging, key) = (_staging, _key);
    staging?.fillRange(0, staging.length, 0);
    key?.content.fillRange(0, key.content.length, 0);
    if (_c._closed && _c._ownsDatabase) return;
    try {
      _c._database.execute('DROP TABLE $_table');
    } on Object {
      // see above
    }
  }
}
