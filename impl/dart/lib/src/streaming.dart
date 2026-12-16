part of 'container.dart';

/// Reading and writing content chunk by chunk, so a large file never has to
/// fit in memory and the app's event loop runs between chunks.
extension _Streaming on AmqhoraContainer {
  /// [AmqhoraContainer.openRead]: the parts of [_openReader], one per event.
  Stream<Uint8List> _openRead(NodeId file, {VersionId? version, int start = 0, int? end}) async* {
    final reader = _openReader(file, version: version, start: start, end: end);
    for (Uint8List? part; (part = reader.nextChunk()) != null;) {
      yield part!;
    }
  }

  /// [AmqhoraContainer.openReader].
  AmqhoraContentReader _openReader(NodeId file, {VersionId? version, int start = 0, int? end}) {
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
      // the hash is keyed with the content key of the data key held now
      final hasher = sealed ? Sha256Hasher.hmac(_key!.content) : Sha256Hasher();
      return (hash: hash, size: v.size, sealed: sealed, chunks: _chunkIndex(hash), hasher: hasher);
    });
    if (found == null) {
      // no content reads like empty content
      RangeError.checkValueInInterval(start, 0, 0, 'start');
      if (end != null) RangeError.checkValueInInterval(end, 0, 0, 'end');
      return AmqhoraContentReader._empty();
    }
    final (:hash, :size, :sealed, :chunks, :hasher) = found;
    final stop = end ?? size;
    RangeError.checkValueInInterval(start, 0, size, 'start');
    RangeError.checkValueInInterval(stop, start, size, 'end');
    final whole = start == 0 && stop == size;
    return AmqhoraContentReader._(this, hash, size, sealed, chunks, start, stop, whole ? hasher : null);
  }

  /// Chunk [seq] of the blob [hash], opened if [sealed], in a read
  /// transaction of its own, which checks that the data key is still
  /// current: after a rekey, `LOCKED` or a changed content.
  Uint8List _readChunk(Uint8List hash, int seq, bool sealed) => _transaction(write: false, () {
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

  /// Runs [then] of [AmqhoraContainer.writeStreamWith] in the transaction
  /// that made a version at [now]. Its handle works only while [then] runs.
  /// A `Future` as result would run on after the commit, outside the
  /// transaction, so it is refused, which rolls everything back.
  T _runThen<T>(int now, T Function(AmqhoraWriteTransaction tx) then) {
    final tx = AmqhoraWriteTransaction._(this, now);
    try {
      final result = then(tx);
      if (result is Future) {
        result.ignore();
        throw ArgumentError.value(then, 'then', 'Must not be asynchronous: it runs inside the transaction');
      }
      return result;
    } finally {
      tx._open = false;
    }
  }

  /// [AmqhoraWriteTransaction.execute]: [sql] may read any table but write
  /// only the app's tables, named `x_…` or `cache_…` (rule R12), and never
  /// change the schema or the connection; anything else is an
  /// [ArgumentError] before it runs.
  ///
  /// SQLite's authorizer would say this while compiling, but
  /// `package:sqlite3` binds no `sqlite3_set_authorizer`, and its default
  /// SQLite library does not export the function. So the statement is
  /// checked in two steps instead. First its leading keyword: only a query
  /// or a change of rows (`SELECT`, `VALUES`, `WITH`, `INSERT`, `REPLACE`,
  /// `UPDATE`, `DELETE`) is compiled at all, since some statements act when
  /// compiled (`PRAGMA ignore_check_constraints`, for one). Then its
  /// program, as `EXPLAIN` lists it: every table it opens to write
  /// (`OpenWrite`) or empties (`Clear`), found by its root page in
  /// `sqlite_schema`, must belong to an app table; SQLite's
  /// `sqlite_sequence` only next to one (an `AUTOINCREMENT` key); no
  /// opcode may change the schema or the transaction. Triggers and foreign
  /// key actions run as subprograms that `EXPLAIN` does not list: the
  /// canonical tables' triggers fire only on writes to them, which the
  /// check refuses, and an app table references only app tables or
  /// canonical ones, so its actions reach app tables only; a statement with
  /// subprograms is refused if any trigger is on an app table (which rule
  /// R12 does not allow anyway). Virtual tables are app tables, as the
  /// canonical schema has none.
  int _executeAppSql(String sql, List<Object?> parameters) {
    final db = _db;
    if (!_appStatementKeywords.contains(_firstKeyword(sql))) {
      throw ArgumentError.value(sql, 'sql', 'Only a query or a change of rows may run here');
    }
    final CommonPreparedStatement statement;
    try {
      statement = db.prepare(sql, persistent: false, checkNoTail: true);
    } on SqliteException catch (e) {
      throw ArgumentError.value(sql, 'sql', e.message);
    }
    try {
      _checkAppProgram(db, sql, parameters);
      statement.execute(parameters);
      // sqlite3_changes keeps the count of the last change, also for a query
      return statement.isReadOnly ? 0 : db.updatedRows;
    } finally {
      statement.close();
    }
  }

  static const _appStatementKeywords = {'select', 'values', 'with', 'insert', 'replace', 'update', 'delete'};

  /// Opcodes that change the schema, the transaction or the file as a whole.
  static const _refusedOpcodes = {
    'AutoCommit',
    'Savepoint',
    'CreateBtree',
    'Destroy',
    'DropTable',
    'DropIndex',
    'DropTrigger',
    'ParseSchema',
    'SqlExec',
    'Vacuum',
    'IncrVacuum',
    'JournalMode',
    'VCreate',
    'VDestroy',
    'VRename',
  };

  /// The second step of [_executeAppSql].
  void _checkAppProgram(CommonDatabase db, String sql, List<Object?> parameters) {
    Never refuse(String why) => throw ArgumentError.value(sql, 'sql', why);
    String? tableAt(int database, int root) {
      final schema = switch (database) {
        0 => 'main',
        1 => 'temp',
        _ => refuse('Writes to an attached database'),
      };
      return db.select('SELECT tbl_name FROM $schema.sqlite_schema WHERE rootpage = ?', [root]).firstOrNull?['tbl_name']
          as String?;
    }

    final written = <String>{};
    var subprograms = false;
    for (final op in db.select('EXPLAIN $sql', parameters)) {
      final opcode = op['opcode'] as String;
      final (p1, p2, p3, p5) = (op['p1'] as int, op['p2'] as int, op['p3'] as int, op['p5'] as int);
      if (_refusedOpcodes.contains(opcode)) refuse('Changes the schema or the transaction ($opcode)');
      switch (opcode) {
        case 'OpenWrite':
          // OPFLAG_P2ISREG: the root page comes from a register
          if (p5 & 0x02 != 0) refuse('Writes a table it does not name');
          written.add(tableAt(p3, p2) ?? refuse('Writes a table that is not in the schema'));
        case 'Clear':
          written.add(tableAt(p2, p1) ?? refuse('Empties a table that is not in the schema'));
        case 'Program':
          subprograms = true;
      }
    }
    for (final table in written) {
      if (table == 'sqlite_sequence' && written.any(isExtensionTable)) continue;
      if (!isExtensionTable(table)) refuse('Writes $table, which is not an app table');
    }
    if (subprograms) {
      for (final schema in ['main', 'temp']) {
        for (final row in db.select("SELECT tbl_name FROM $schema.sqlite_schema WHERE type = 'trigger'")) {
          if (isExtensionTable(row['tbl_name'] as String)) refuse('An app table has a trigger');
        }
      }
    }
  }

  /// The first keyword of [sql] in lower case, after white space and
  /// comments; empty if there is none.
  static String _firstKeyword(String sql) {
    var i = 0;
    while (i < sql.length) {
      if (sql.startsWith('--', i)) {
        final eol = sql.indexOf('\n', i);
        i = eol < 0 ? sql.length : eol + 1;
      } else if (sql.startsWith('/*', i)) {
        final close = sql.indexOf('*/', i + 2);
        i = close < 0 ? sql.length : close + 2;
      } else if (' \t\n\r\f'.contains(sql[i])) {
        i++;
      } else {
        break;
      }
    }
    final word = RegExp('[A-Za-z]+').matchAsPrefix(sql, i)?[0] ?? '';
    return word.toLowerCase();
  }

  /// [AmqhoraContainer.writeStream].
  Future<VersionId> _writeStream(
    NodeId file,
    Stream<List<int>> content, {
    required String mediaType,
    String? comment,
    String? createdBy,
    bool sealed = false,
  }) async => (await _writeStreamWith<void>(
    file,
    content,
    null,
    mediaType: mediaType,
    comment: comment,
    createdBy: createdBy,
    sealed: sealed,
  )).$1;

  /// [AmqhoraContainer.writeStreamWith]; without [then], the result is
  /// `null`.
  Future<(VersionId, T)> _writeStreamWith<T>(
    NodeId file,
    Stream<List<int>> content,
    T Function(AmqhoraWriteTransaction tx, VersionId version)? then, {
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
      final result = _transaction(() {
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
        return then == null ? null as T : _runThen(now, (tx) => then(tx, vid));
      });
      return (vid, result);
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
  }) async => (await _createFileFromWith<void>(
    name,
    content,
    null,
    into: into,
    sealedName: sealedName,
    mediaType: mediaType,
    comment: comment,
    createdBy: createdBy,
    sealed: sealed,
  )).$1;

  /// [AmqhoraContainer.createFileFromWith]; without [then], the result is
  /// `null`.
  Future<(NodeId, T)> _createFileFromWith<T>(
    String name,
    Stream<List<int>> content,
    T Function(AmqhoraWriteTransaction tx, NodeId file, VersionId version)? then, {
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
      final result = _transaction(() {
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
        return then == null ? null as T : _runThen(now, (tx) => then(tx, id, vid));
      });
      return (id, result);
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

/// Reads content chunk by chunk; see [AmqhoraContainer.openReader]. Once a
/// read fails, every later read fails with the same error.
final class AmqhoraContentReader {
  AmqhoraContentReader._(
    this._c,
    this._hash,
    this.contentSize,
    this._sealed,
    this._chunks,
    this._start,
    this._stop,
    this._hashing,
  );

  /// The reader of a file without content: it ends at once.
  AmqhoraContentReader._empty()
    : _c = null,
      _hash = Uint8List(0),
      contentSize = 0,
      _sealed = false,
      _chunks = const [],
      _start = 0,
      _stop = 0,
      _done = true;

  final AmqhoraContainer? _c;
  final Uint8List _hash;

  /// The size of the whole content in bytes, as the version records it.
  final int contentSize;
  final bool _sealed;

  /// Sequence numbers and sizes of the chunks, in order.
  final List<(int, int)> _chunks;
  final int _start, _stop;

  /// `null` unless the whole content is read and the check was not taken.
  Sha256Hasher? _hashing;

  /// The next chunk, and where it starts.
  var _index = 0, _offset = 0;

  /// What is left of the chunk read last.
  var _buffer = Uint8List(0);
  var _pos = 0;
  var _done = false;
  (Object, StackTrace)? _failed;

  /// The next part of the content as one buffer: what is left of the chunk
  /// read last, or the next chunk's part within the range; `null` at the
  /// end. Unlike [readInto], it hands over the buffer the chunk was read
  /// into instead of copying it, so a server can send it as it is. The two
  /// can be mixed; the checks, errors and the hash check at the end are the
  /// same.
  Uint8List? nextChunk() {
    while (true) {
      if (_pos < _buffer.length) {
        final part = _pos == 0 ? _buffer : Uint8List.sublistView(_buffer, _pos);
        _buffer = Uint8List(0);
        _pos = 0;
        return part;
      }
      if (!_advance()) return null;
    }
  }

  /// Copies the next bytes into [buffer] from [start] up to [end] (default:
  /// its end) and returns how many; 0 at the end, or if there is no room.
  int readInto(List<int> buffer, [int start = 0, int? end]) {
    final stop = RangeError.checkValidRange(start, end, buffer.length);
    while (true) {
      if (_pos < _buffer.length) {
        final n = min(stop - start, _buffer.length - _pos);
        buffer.setRange(start, start + n, _buffer, _pos);
        _pos += n;
        return n;
      }
      if (start == stop) {
        // the same answers as with room: the end, or the error again
        if (_failed case (final e, final s)) Error.throwWithStackTrace(e, s);
        return 0;
      }
      if (!_advance()) return 0;
    }
  }

  /// Takes the hash check out of a reader that reads the whole content and
  /// has not read yet: the reader then ends without checking, and the
  /// caller feeds every byte it read to the [AmqhoraContentCheck] instead,
  /// in order. Hashing costs about as much as reading, so a caller can run
  /// it elsewhere (on another isolate) while it sends the content. `null`
  /// for a range, for a file without content, and once the reader has read.
  AmqhoraContentCheck? takeCheck() {
    final hashing = _hashing;
    if (_index != 0 || _done || _failed != null || hashing == null) return null;
    _hashing = null;
    return AmqhoraContentCheck._(hashing, _hash, contentSize);
  }

  /// Reads the next chunk into [_buffer] unless the reader is done
  /// (`false`) or failed before (the same error again).
  bool _advance() {
    if (_failed case (final e, final s)) Error.throwWithStackTrace(e, s);
    if (_done) return false;
    try {
      _next();
    } catch (e, s) {
      _failed = (e, s);
      rethrow;
    }
    return true;
  }

  void _next() {
    if (_index >= _chunks.length || (_hashing == null && _offset >= _stop)) return _finish();
    final (seq, size) = _chunks[_index];
    final chunkEnd = _offset + size;
    if (chunkEnd > _start && _offset < _stop) {
      if (seq != _index) _fail(AmqhoraErrorCode.corrupt, 'Chunk $_index of ${_hex(_hash)} is missing');
      final data = _c!._readChunk(_hash, seq, _sealed);
      if (data.length != size) _fail(AmqhoraErrorCode.corrupt, 'Chunk $seq of ${_hex(_hash)} is damaged');
      _hashing?.add(data);
      final from = _start > _offset ? _start - _offset : 0;
      final to = _stop < chunkEnd ? _stop - _offset : size;
      _buffer = from == 0 && to == size ? data : Uint8List.sublistView(data, from, to);
      _pos = 0;
    }
    _offset = chunkEnd;
    _index++;
  }

  /// Checks the hash after a whole read.
  void _finish() {
    final hashing = _hashing;
    _hashing = null;
    if (hashing != null && (!_sameBytes(hashing.close(), _hash) || _offset != contentSize)) {
      _fail(AmqhoraErrorCode.corrupt, 'Content ${_hex(_hash)} does not match its hash');
    }
    _done = true;
  }
}

/// The hash check of a whole read, taken out of an [AmqhoraContentReader]
/// with [AmqhoraContentReader.takeCheck].
final class AmqhoraContentCheck {
  AmqhoraContentCheck._(this._hasher, this._hash, this._size);

  final Sha256Hasher _hasher;
  final Uint8List _hash;
  final int _size;
  var _seen = 0;
  var _finished = false;

  /// Adds the next bytes the reader returned.
  void update(List<int> data) {
    if (_finished) throw StateError('The check is finished');
    _hasher.add(data);
    _seen += data.length;
  }

  /// Throws `CORRUPT` unless the bytes added are the whole content and match
  /// its hash, as the reader's last read would have. Call it once.
  void finish() {
    if (_finished) throw StateError('The check is finished');
    _finished = true;
    if (!_sameBytes(_hasher.close(), _hash) || _seen != _size) {
      _fail(AmqhoraErrorCode.corrupt, 'Content ${_hex(_hash)} does not match its hash');
    }
  }
}

/// The transaction of [AmqhoraContainer.writeStreamWith] and
/// [AmqhoraContainer.createFileFromWith], for what an app writes with a
/// version: its own rows, and settings of the file. Everything commits with
/// the version, or nothing does. It works only while the callback runs
/// ([StateError] afterwards).
final class AmqhoraWriteTransaction {
  AmqhoraWriteTransaction._(this._c, this._now);

  final AmqhoraContainer _c;

  /// The time of the version, which [setKeepCopies] records too.
  final int _now;
  var _open = true;

  void _checkOpen() {
    if (!_open) throw StateError('The transaction is over');
  }

  /// Runs one SQL statement in the transaction and returns the number of
  /// rows it changed. It may read any table, but write only the app's own
  /// tables, named `x_…` or `cache_…` (rule R12): anything else, any change
  /// to the schema, the transaction or the connection's settings, and more
  /// than one statement, is an [ArgumentError] before it runs, since it
  /// would skip the library's checks. An error of SQLite (a broken
  /// constraint) comes through as a `SqliteException`; let it end the
  /// callback, and nothing is written.
  int execute(String sql, [List<Object?> parameters = const []]) {
    _checkOpen();
    return _c._executeAppSql(sql, parameters);
  }

  /// [AmqhoraContainer.setKeepCopies], with its checks, in this transaction
  /// and at the version's time.
  void setKeepCopies(NodeId file, int? copies) {
    _checkOpen();
    _c._setKeepCopies(file, copies, _now);
  }
}
