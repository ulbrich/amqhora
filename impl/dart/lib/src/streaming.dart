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
  /// transaction, so it is refused, which rolls everything back. While it
  /// runs, a call of the container is an [ArgumentError] ([_enter]). That
  /// call, or a statement the guard refused ([_executeAppSql]), fails the
  /// write with its error even if [then] caught it and returned.
  T _runThen<T>(int now, T Function(AmqhoraWriteTransaction tx) then) {
    final tx = AmqhoraWriteTransaction._(this, now);
    _callbackTx = tx;
    _inCallback = true;
    try {
      final result = then(tx);
      if (result is Future) {
        result.ignore();
        throw ArgumentError.value(then, 'then', 'Must not be asynchronous: it runs inside the transaction');
      }
      if (tx._refused case (final e, final s)) Error.throwWithStackTrace(e, s);
      return result;
    } finally {
      _inCallback = false;
      _callbackTx = null;
      tx._open = false;
    }
  }

  /// [AmqhoraWriteTransaction.execute] on the guard's line, the same in all
  /// four libraries: [sql] may read any ordinary table except `cache_search`
  /// and its shadow tables `cache_search_…`, write only `x_…` tables and
  /// `cache_…` tables other than those (rule R12), use no virtual table at
  /// all (an app's FTS5 table, a pragma table function such as
  /// `pragma_table_info`, `cache_search`) and no recursive common table
  /// expression, read no view and nothing of another database than `main`
  /// (not `temp`, where the library stages content), and be one statement;
  /// anything else is an [ArgumentError] before it runs, which fails the
  /// whole write even if the callback catches it ([_refuseInCallback]).
  /// Writes on the library's own connection do not change `PRAGMA
  /// data_version`, so the search refresh would trust a `cache_search`
  /// changed here.
  ///
  /// SQLite's authorizer would say this while compiling, but
  /// `package:sqlite3` binds no `sqlite3_set_authorizer`, and its default
  /// SQLite library does not export the function. So the statement is
  /// checked in two steps instead. First its leading keyword: only a query
  /// or a change of rows (`SELECT`, `VALUES`, `WITH`, `INSERT`, `REPLACE`,
  /// `UPDATE`, `DELETE`) is compiled at all, since some statements act when
  /// compiled (`PRAGMA ignore_check_constraints`, for one); `PRAGMA`,
  /// `ATTACH`, `DETACH`, schema and transaction statements start with other
  /// words (`EXPLAIN` and `VACUUM` too). Then its program, as `EXPLAIN`
  /// lists it: the main program and after it the subprograms of the
  /// triggers and foreign key actions it would run. Every table it opens
  /// (`OpenRead`, `ReopenIdx`, `OpenWrite`) or empties (`Clear`) must be one
  /// of `main`, found by its root page in `main.sqlite_schema` (root page 1,
  /// `sqlite_schema` itself, only to read), and must not be one of
  /// `cache_search`'s; one it writes must be an app table. `sqlite_sequence`
  /// is written only by the main program, for the `AUTOINCREMENT` key of an
  /// app table it inserts into (SQLite updates it there also for inserts of
  /// triggers); a trigger's own `UPDATE sqlite_sequence` is a write of a
  /// subprogram, and refused. No opcode may use a virtual table or change
  /// the schema or the transaction. A recursive CTE shows as its queue: an
  /// ephemeral table whose rows are moved one at a time into a pseudo-table
  /// and deleted ([_recursive]); the keyword `RECURSIVE` is optional in
  /// SQLite, so the text cannot tell.
  ///
  /// A view leaves no trace in the program: SQLite opens the tables it
  /// reads. So a view is found by its name instead: no name in the
  /// statement, or in the text of a trigger its program runs (named in the
  /// `Init` of the trigger's subprogram), may be a view's of `main` or
  /// `temp`. A column or alias that has a view's name is refused too. A
  /// string literal of a view's name is refused where SQLite takes it for a
  /// name (`FROM 'v'`), and in the text of a trigger.
  ///
  /// Opcode names, the `OPFLAG_P2ISREG` bit and the shape of a recursive
  /// CTE's queue are SQLite internals, which a release may change, and an
  /// app may run this on another SQLite than the tests did (another
  /// `package:sqlite3`, or `source: system`). So the guard runs only on the
  /// release series of [guardSqliteSeries] and refuses every statement on
  /// another.
  ///
  /// If SQLite rolled back the whole transaction after an error (`OR
  /// ROLLBACK`, a full disk), the statement is refused, as it would commit on
  /// its own: an [ArgumentError], as in Go and Rust.
  int _executeAppSql(String sql, List<Object?> parameters) {
    final db = _db;
    Never refuse(String why) => _refuseInCallback(ArgumentError.value(sql, 'sql', why));
    if (db.autocommit) refuse('SQLite rolled back the transaction of the write after an error');
    final version = _sqliteVersion ??= db.select('SELECT sqlite_version() AS v').first['v'] as String;
    final wrongSqlite = guardSqliteRefusal(version);
    if (wrongSqlite != null) refuse(wrongSqlite);
    if (!_appStatementKeywords.contains(_firstKeyword(sql))) refuse('Only a query or a change of rows may run here');
    final CommonPreparedStatement statement;
    try {
      statement = db.prepare(sql, persistent: false, checkNoTail: true);
    } on SqliteException catch (e) {
      refuse(e.message);
    } on ArgumentError catch (e) {
      // a second statement (checkNoTail)
      refuse('${e.message}');
    }
    try {
      _checkAppProgram(db, sql, parameters, refuse);
      statement.execute(parameters);
      // sqlite3_changes keeps the count of the last change, also for a query
      return statement.isReadOnly ? 0 : db.updatedRows;
    } finally {
      statement.close();
    }
  }

  static const _appStatementKeywords = {'select', 'values', 'with', 'insert', 'replace', 'update', 'delete'};

  /// Opcodes that change the schema, the transaction or the file as a whole,
  /// or use a virtual table.
  static const _refusedOpcodes = {
    'AutoCommit',
    'Savepoint',
    'CreateBtree',
    'Destroy',
    'DropTable',
    'DropIndex',
    'DropTrigger',
    'ParseSchema',
    'SetCookie',
    'SqlExec',
    'Vacuum',
    'IncrVacuum',
    'JournalMode',
    'Expire',
    'LoadAnalysis',
    'VBegin',
    'VCheck',
    'VColumn',
    'VCreate',
    'VDestroy',
    'VFilter',
    'VInitIn',
    'VNext',
    'VOpen',
    'VRename',
    'VUpdate',
  };

  /// `OpenRead`'s and `OpenWrite`'s flag for a root page held in a register
  /// rather than given (OPFLAG_P2ISREG).
  static const _p2IsReg = 0x10;

  /// The second step of [_executeAppSql]: [refuse] unless the program of
  /// [sql] stays on the guard's line.
  void _checkAppProgram(CommonDatabase db, String sql, List<Object?> parameters, Never Function(String why) refuse) {
    final program = [
      for (final op in db.select('EXPLAIN $sql', parameters))
        (
          addr: op['addr'] as int,
          opcode: op['opcode'] as String,
          p1: op['p1'] as int,
          p2: op['p2'] as int,
          p3: op['p3'] as int,
          p4: op['p4'],
          p5: op['p5'] as int,
        ),
    ];
    // the tables and indexes of main by root page, each named by its table
    final tables = <int, String>{
      for (final row in db.select("SELECT rootpage, tbl_name FROM main.sqlite_schema WHERE type IN ('table', 'index')"))
        if (row['rootpage'] case final int root when root > 0) root: '${row['tbl_name']}',
    };
    final read = <String>{};
    // what the main program writes, and what the subprograms write
    final writtenByMain = <String>{}, writtenBySub = <String>{};
    final triggers = <String>{};
    var part = -1;
    for (final (:addr, :opcode, :p1, :p2, :p3, :p4, :p5) in program) {
      if (addr == 0) part++;
      if (_refusedOpcodes.contains(opcode)) {
        refuse('Uses a virtual table or changes the schema or the transaction ($opcode)');
      }
      final written = part == 0 ? writtenByMain : writtenBySub;
      switch (opcode) {
        case 'Init' when p4 is String && p4.startsWith('-- TRIGGER '):
          triggers.add(p4.substring('-- TRIGGER '.length));
        case 'OpenRead' || 'ReopenIdx':
          if (p5 & _p2IsReg != 0) refuse('Reads a table it does not name');
          if (p3 != 0) refuse('Reads a table of another database than main');
          // root page 1 is sqlite_schema, which has no row of its own
          if (p2 != 1) read.add(tables[p2] ?? refuse('Reads a table that is not in the schema'));
        case 'OpenWrite':
          if (p5 & _p2IsReg != 0) refuse('Writes a table it does not name');
          if (p3 != 0) refuse('Writes a table of another database than main');
          written.add(tables[p2] ?? refuse('Writes a table that is not in the schema'));
        case 'Clear':
          if (p2 != 0) refuse('Empties a table of another database than main');
          written.add(tables[p1] ?? refuse('Empties a table that is not in the schema'));
      }
    }
    if (_recursive(program)) refuse('Has a recursive common table expression');
    for (final table in read) {
      if (_isSearchTable(table)) refuse('Reads $table, the library\'s search index');
    }
    for (final table in writtenByMain) {
      // the AUTOINCREMENT key of an app table the statement or its triggers insert into
      if (table == 'sqlite_sequence' && writtenByMain.any(isExtensionTable)) continue;
      if (_isSearchTable(table) || !isExtensionTable(table)) refuse('Writes $table, which is not an app table');
    }
    for (final table in writtenBySub) {
      if (_isSearchTable(table) || !isExtensionTable(table)) refuse('A subprogram writes $table, not an app table');
    }
    final views = {
      for (final schema in ['main', 'temp'])
        for (final row in db.select("SELECT name FROM $schema.sqlite_schema WHERE type = 'view'"))
          _foldAscii('${row['name']}'),
    };
    if (views.isEmpty) return;
    final texts = [
      sql,
      for (final trigger in triggers)
        for (final schema in ['main', 'temp'])
          for (final row in db.select("SELECT sql FROM $schema.sqlite_schema WHERE type = 'trigger' AND name = ?", [
            trigger,
          ]))
            '${row['sql']}',
    ];
    for (final (index, text) in texts.indexed) {
      for (final word in _identifiers(text)) {
        if (!views.contains(_foldAscii(word.name))) continue;
        // SQLite takes a string literal for a name where a name must be
        // (`FROM 'v'`): a literal of a view's name is refused if the
        // statement no longer compiles with another text in its place
        if (word.literal && index == 0 && _compilesWith(db, sql, word.start, word.end)) continue;
        refuse('Reads the view ${word.name}');
      }
    }
  }

  /// Whether [sql] still compiles with the string literal between [start]
  /// and [end] replaced by one that names nothing.
  static bool _compilesWith(CommonDatabase db, String sql, int start, int end) {
    try {
      db.prepare("${sql.substring(0, start)}'amqhora not a view'${sql.substring(end)}", persistent: false).close();
      return true;
    } on SqliteException {
      return false;
    }
  }

  /// The names in the SQL text [sql]: its words outside string literals and
  /// comments, its quoted names (`"…"`, `[…]`, `` `…` ``) and its string
  /// literals (`'…'`, [literal]), unquoted, with where they stand in [sql].
  /// Keywords count as words; no view of a container is named as one.
  static Iterable<({String name, bool literal, int start, int end})> _identifiers(String sql) sync* {
    var i = 0;
    bool wordChar(int c) =>
        c == 0x5F || c == 0x24 || c >= 0x80 || (c >= 0x30 && c <= 0x39) || ((c | 0x20) >= 0x61 && (c | 0x20) <= 0x7A);
    while (i < sql.length) {
      final c = sql.codeUnitAt(i);
      if (sql.startsWith('--', i)) {
        final eol = sql.indexOf('\n', i);
        i = eol < 0 ? sql.length : eol + 1;
      } else if (sql.startsWith('/*', i)) {
        final close = sql.indexOf('*/', i + 2);
        i = close < 0 ? sql.length : close + 2;
      } else if (c == 0x27 || c == 0x22 || c == 0x60 || c == 0x5B) {
        // '…', "…" and `…` double their quote inside; […] cannot hold ]
        final closing = c == 0x5B ? ']' : sql[i];
        final name = StringBuffer();
        var j = i + 1;
        while (j < sql.length) {
          if (sql[j] == closing) {
            if (c != 0x5B && j + 1 < sql.length && sql[j + 1] == closing) {
              name.write(closing);
              j += 2;
              continue;
            }
            break;
          }
          name.write(sql[j]);
          j++;
        }
        yield (name: name.toString(), literal: c == 0x27, start: i, end: j + 1);
        i = j + 1;
      } else if (wordChar(c)) {
        var j = i + 1;
        while (j < sql.length && wordChar(sql.codeUnitAt(j))) {
          j++;
        }
        yield (name: sql.substring(i, j), literal: false, start: i, end: j);
        i = j;
      } else {
        i++;
      }
    }
  }

  /// Whether [program] (the main program and the subprograms after it, each
  /// from address 0) runs a recursive CTE: its queue, an ephemeral table from
  /// which a row is copied into a pseudo-table's register (`RowData`, or
  /// `Column` with an `ORDER BY`) and then deleted. A sorter fills its
  /// pseudo-table with `SorterData`; window functions delete from duplicates
  /// of their ephemeral table (`OpenDup`), not from the table itself.
  static bool _recursive(List<({int addr, String opcode, int p1, int p2, int p3, Object? p4, int p5})> program) {
    var start = 0;
    while (start < program.length) {
      var end = start + 1;
      while (end < program.length && program[end].addr != 0) {
        end++;
      }
      final part = program.sublist(start, end);
      final ephemeral = {
        for (final op in part)
          if (op.opcode == 'OpenEphemeral') op.p1,
      };
      final pseudo = {
        for (final op in part)
          if (op.opcode == 'OpenPseudo') op.p2,
      };
      final deleted = {
        for (final op in part)
          if (op.opcode == 'Delete' && ephemeral.contains(op.p1)) op.p1,
      };
      for (final op in part) {
        final intoPseudo = switch (op.opcode) {
          'RowData' => pseudo.contains(op.p2),
          'Column' => pseudo.contains(op.p3),
          _ => false,
        };
        if (intoPseudo && deleted.contains(op.p1)) return true;
      }
      start = end;
    }
    return false;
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
    // closed (or called from a callback) before anything is drawn
    _enter();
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
    // closed (or called from a callback) before anything is drawn
    _enter();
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

/// [name] with ASCII letters in lower case, as SQLite compares names.
String _foldAscii(String name) =>
    name.replaceAllMapped(RegExp('[A-Z]'), (m) => String.fromCharCode(m[0]!.codeUnitAt(0) + 32));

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

/// The SQLite release series (major.minor) the guard of app SQL
/// ([AmqhoraWriteTransaction.execute]) was verified on: its tests passed on
/// it. Patch releases of the series pass; on any other version every
/// statement of a callback is refused. After moving to another series (a new
/// `package:sqlite3`, or the system's library), run the guard's tests on it,
/// check the opcodes it reads against SQLite's release notes, then change
/// this.
@visibleForTesting
const guardSqliteSeries = '3.54';

/// Why the guard of app SQL refuses to run on SQLite [version], or `null` if
/// [version] is of [guardSqliteSeries].
@visibleForTesting
String? guardSqliteRefusal(String version) => version == guardSqliteSeries || version.startsWith('$guardSqliteSeries.')
    ? null
    : 'The guard of app SQL was verified on SQLite $guardSqliteSeries.x only; this connection runs SQLite $version';

/// The transaction of [AmqhoraContainer.writeStreamWith] and
/// [AmqhoraContainer.createFileFromWith], for what an app writes with a
/// version: its own rows, and settings of the file. Everything commits with
/// the version, or nothing does. It works only while the callback runs
/// ([StateError] afterwards).
final class AmqhoraWriteTransaction {
  AmqhoraWriteTransaction._(this._c, this._now);

  final AmqhoraContainer _c;

  /// The first refused statement or call of the container, with where it
  /// was refused; the write fails with it ([AmqhoraContainer._runThen]).
  (ArgumentError, StackTrace)? _refused;

  /// The time of the version, which [setKeepCopies] records too.
  final int _now;
  var _open = true;

  void _checkOpen() {
    if (!_open) throw StateError('The transaction is over');
  }

  /// Runs one SQL statement in the transaction and returns the number of
  /// rows it changed (0 for a query). It may read any ordinary table of the
  /// `main` database except `cache_search` and its shadow tables
  /// `cache_search_…`, and write only the app's own tables, `x_…` and
  /// `cache_…` other than those (rule R12). It must not read a view or a
  /// table of `temp`, use a virtual table (an FTS5 table of the app, a
  /// pragma table function such as `pragma_table_info`, `cache_search`), a
  /// recursive common table expression, a `PRAGMA`, `ATTACH` or `DETACH`,
  /// `EXPLAIN`, `VACUUM`, a change of the schema, a transaction or savepoint
  /// statement, and must be one statement. Anything else is an
  /// [ArgumentError] before it runs, since it would skip the library's
  /// checks or let the search index trust what it did not write; the whole
  /// write then fails with it, even if the callback catches it and returns.
  /// An error of SQLite (a broken constraint) comes
  /// through as a `SqliteException`; let it end the callback, and nothing is
  /// written. If SQLite rolled back the whole transaction for it, every
  /// later call (this and [setKeepCopies]) is refused, an [ArgumentError],
  /// and the write fails.
  int execute(String sql, [List<Object?> parameters = const []]) {
    _checkOpen();
    return _c._fromCallback(() => _c._executeAppSql(sql, parameters));
  }

  /// [AmqhoraContainer.setKeepCopies], with its checks, in this transaction
  /// and at the version's time.
  /// After SQLite rolled back the whole transaction it is refused, as
  /// [execute] is: an [ArgumentError].
  void setKeepCopies(NodeId file, int? copies) {
    _checkOpen();
    _c._fromCallback(() {
      if (_c._db.autocommit) {
        _c._refuseInCallback(
          ArgumentError.value(file, 'file', 'SQLite rolled back the transaction of the write after an error'),
        );
      }
      _c._setKeepCopies(file, copies, _now);
    });
  }
}
