part of 'container.dart';

var _stagingTables = 0;

/// Reading and writing content chunk by chunk, so a large file never has to
/// fit in memory and the app's event loop runs between chunks.
extension AmqhoraStreaming on AmqhoraContainer {
  /// The content of a file's current version, or of [version], from byte
  /// [start] up to [end] (default: the end), one chunk at a time. A file
  /// without content gives an empty stream. Reading everything checks the
  /// content's hash at the end (`CORRUPT`); sealed chunks are checked one by
  /// one. Like [read], it throws `LOCKED` for sealed content while locked.
  ///
  /// The chunks are read one by one between events, not in one transaction.
  /// If the content goes while the stream runs ([AmqhoraEncryption.seal],
  /// [AmqhoraEncryption.rekeyWithPassword], [AmqhoraMaintenance.collectGarbage]
  /// after a change), the stream ends with a [StateError]; read again to get
  /// what is there now.
  Stream<Uint8List> openRead(NodeId file, {VersionId? version, int start = 0, int? end}) async* {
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
        final stored = _chunkData(hash, seq);
        if (stored == null) {
          if (!_flag('SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)', [hash])) {
            throw StateError('The content changed while it was read');
          }
          _fail(AmqhoraErrorCode.corrupt, 'Chunk $seq of ${_hex(hash)} is missing');
        }
        final data = sealed ? _open(sealContext('blob_chunks.data', [hash, be64(seq)]), stored) : stored;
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

  /// [write] with content from a stream: chunk by chunk, so it never has to
  /// fit in memory. Until the version is made the content waits in a
  /// temporary table of this connection; sealed content is staged sealed with
  /// a throw-away key of this stream, since temporary tables can reach the
  /// disk.
  ///
  /// The arguments (`INVALID_MEDIA_TYPE`, `INVALID_TEXT`), the file
  /// (`NOT_FOUND`, `NOT_A_FILE`, `IN_TRASH`, `NOT_WRITABLE`) and, for
  /// [sealed], the key (`NOT_ENCRYPTED`, `LOCKED`) are checked before the
  /// first byte is read. Every check of [write] runs when the version is made
  /// at the end, in the order of [write]; those that need the new ID or the
  /// file's versions (`ID_TAKEN`, `HARD_DELETED`, `VERSION_TOO_LONG`) run only
  /// then, and so does every check of what changed meanwhile. Sealed content
  /// fails with `LOCKED` if the container was locked at the end or holds
  /// another data key than at the start.
  Future<VersionId> writeStream(
    NodeId file,
    Stream<List<int>> content, {
    required String mediaType,
    String? comment,
    String? createdBy,
    bool sealed = false,
  }) async {
    // copies: lock() wipes the container's key in place
    final key = _transaction(write: false, () {
      _checkWriteArguments(mediaType, comment, createdBy);
      _checkWritable(_file(file));
      if (sealed) _requireKey();
      return _stagingKey(sealed);
    });
    final staged = await _stage(content, key);
    try {
      return _writeVersion(
        file,
        staged.size,
        staged.hash,
        staged.chunks,
        mediaType: mediaType,
        comment: comment,
        createdBy: createdBy,
        sealed: sealed,
      );
    } finally {
      staged.drop();
    }
  }

  /// [createFileWithContent] with content from a stream: chunk by chunk, so
  /// it never has to fit in memory, staged as by [writeStream].
  ///
  /// Every check of [createFileWithContent] runs before the first byte is
  /// read, in its order (none depends on the content), and all of them again
  /// when the file is made at the end. If the stream fails, its error comes
  /// through as it is; whatever fails, no file is made. Sealed content fails
  /// with `LOCKED` if the container was locked at the end or holds another
  /// data key than at the start.
  Future<NodeId> createFileFrom(
    String name,
    Stream<List<int>> content, {
    NodeId? parent,
    bool sealedName = false,
    required String mediaType,
    String? comment,
    String? createdBy,
    bool sealed = false,
  }) async {
    final id = _ids.next();
    final vid = _ids.next();
    final now = _now();
    final into = parent ?? NodeId.root;
    void create() => _createBody(NodeKind.file, id, into, name, sealedName, now);

    // the checks, in a transaction that is always rolled back
    ({Uint8List id, Uint8List content})? key;
    _dryRun = true;
    try {
      _transaction(() {
        create();
        _checkWrite(id, vid, mediaType, comment, createdBy, sealed);
        key = _stagingKey(sealed);
        throw const _DryRun();
      });
    } on _DryRun {
      // all checks passed
    } finally {
      _dryRun = false;
    }

    final staged = await _stage(content, key);
    try {
      _transaction(() {
        create();
        _writeBody(
          id,
          vid,
          now,
          staged.size,
          staged.hash,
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
    final table = 'temp.amqhora_staging_${_stagingTables++}';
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
      staged._hash = hashing.close();
      return staged;
    } catch (_) {
      staged.drop();
      rethrow;
    }
  }
}

/// Thrown to roll back a transaction whose checks passed.
final class _DryRun implements Exception {
  const _DryRun();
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
  late final Uint8List _hash;

  static final noContext = Uint8List(0);

  static Uint8List nonce(int seq) => Uint8List(nonceSize)..setAll(nonceSize - 8, be64(seq));

  /// The hash of the content; `LOCKED` if the data key changed since staging.
  Uint8List hash() {
    final key = _key;
    if (key != null && !_sameBytes(_c._key!.id, key.id)) _fail(AmqhoraErrorCode.locked, 'The data key changed');
    return _hash;
  }

  /// The plain chunks, in order.
  Iterable<Uint8List> chunks() sync* {
    final staging = _staging;
    for (var seq = 0; seq < count; seq++) {
      final data = _c._db.select('SELECT data FROM $_table WHERE seq = ?', [seq]).first['data'] as Uint8List;
      yield staging == null
          ? data
          : _c._sodium.openXChaCha20Poly1305(staging, nonce(seq), data, noContext) ??
                _fail(AmqhoraErrorCode.corrupt, 'A staged chunk does not open');
    }
  }

  /// Drops the table and wipes the keys.
  void drop() {
    _c._db.execute('DROP TABLE $_table');
    final (staging, key) = (_staging, _key);
    staging?.fillRange(0, staging.length, 0);
    key?.content.fillRange(0, key.content.length, 0);
  }
}
