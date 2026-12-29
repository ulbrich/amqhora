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
      final sealed = _checkBlobRow(
        _select('SELECT size, compression, encryption FROM blobs WHERE hash = ?', [hash]).first,
      );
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
  /// transaction of its own. Content that went meanwhile is a
  /// [ContentChangedException], also when a rekey by another connection
  /// took the data key with it (the content is then sealed again under
  /// another hash); for content still there, a data key that went (a lock,
  /// or a rekey this connection notices as a stale key) is `LOCKED`.
  Uint8List _readChunk(Uint8List hash, int seq, bool sealed) => _transaction(write: false, () {
    final stored = _chunkData(hash, seq);
    if (stored == null) {
      if (!_flag('SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)', [hash])) {
        throw const ContentChangedException();
      }
      _fail(AmqhoraErrorCode.corrupt, 'Chunk $seq of ${_hex(hash)} is missing');
    }
    if (sealed && _key == null) _fail(AmqhoraErrorCode.locked, 'The container was locked while reading');
    return sealed ? _open(sealContext('blob_chunks.data', [hash, be64(seq)]), stored) : stored;
  });

  /// Runs the [transaction] callback of a write in the transaction that made
  /// the version [version] of [file] at [now]. Its handle works only while
  /// the callback runs. A callback that returns a `Future` would run on
  /// after the commit, outside the transaction, so it is refused, which rolls
  /// everything back. While it runs, a call of the container is an
  /// [ArgumentError] ([_enter]). The first statement that failed, refused
  /// by the guard or failed in SQLite ([_executeAppSql]), or call of the
  /// container fails the write with its error, whatever the callback
  /// returned or threw after it ([AmqhoraWriteTransaction._failed]).
  void _runThen(int now, NodeId file, VersionId version, void Function(AmqhoraWriteTransaction tx) transaction) {
    final tx = AmqhoraWriteTransaction._(this, now, file, version);
    _callbackTx = tx;
    _inCallback = true;
    try {
      try {
        // a void function may still return a Future
        final result = (transaction as Object? Function(AmqhoraWriteTransaction))(tx);
        if (result is Future) {
          result.ignore();
          throw ArgumentError.value(
            transaction,
            'transaction',
            'Must not be asynchronous: it runs inside the transaction',
          );
        }
      } on Object {
        // an earlier failed statement wins over what the callback threw
        if (tx._failed == null) rethrow;
      }
      if (tx._failed case (final e, final s)) Error.throwWithStackTrace(e, s);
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
  /// (not `temp`, where the library stages content), and be one statement
  /// with positional parameters only (`?`, `?NNN`), as many as [parameters]
  /// holds, each a value SQLite can bind; anything else is an
  /// [ArgumentError] before it runs, which fails the whole write even if
  /// the callback catches it ([_refuseInCallback]). One statement: no NUL
  /// character (where SQLite ends the text), no empty statement in front
  /// ([_skipSpace]), and only white space and comments after it
  /// ([_skipTail]). Only the first statement is compiled, since compiling a
  /// `PRAGMA` already applies it.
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
  /// `package:sqlite3`, or `source: system`). So before its first statement
  /// the guard classifies a fixed set of probe statements on a private
  /// database in memory ([_guardSelfTest]); if it misreads one, this SQLite's
  /// programs are not the ones it knows, and every statement is refused with
  /// the name of that probe.
  ///
  /// A statement that fails, refused here or failed in SQLite (a broken
  /// constraint, `RAISE(ABORT)` in a trigger, a full disk), fails the whole
  /// write even if the callback catches its error
  /// ([AmqhoraWriteTransaction._failed]): SQLite undoes only the statement,
  /// so a callback that carried on would commit the version with part of
  /// its rows. Every later statement is refused without running, an
  /// [ArgumentError], as in Go and Rust; the write fails with the first
  /// error.
  int _executeAppSql(String sql, List<Object?> parameters) {
    final db = _db;
    Never refuse(String why) => _refuseInCallback(ArgumentError.value(sql, 'sql', why));
    if (_callbackTx?._failed != null) refuse('An earlier statement of the write\'s callback failed');
    if (db.autocommit) refuse('SQLite rolled back the transaction of the write after an error');
    return _failingWrite(() {
      final selfTest = (_guardSelfTestResult ??= (failure: _guardSelfTest()));
      if (selfTest.failure case final failure?) refuse(failure);
      // the binding would store a lone surrogate as U+FFFD, changing the text
      for (final (i, p) in parameters.indexed) {
        if (p is String && utf8Length(p) == null) refuse('Parameter ${i + 1} is not valid Unicode');
      }
      final statement = _prepareAppSql(db, sql, parameters, refuse);
      try {
        statement.execute(parameters);
        // sqlite3_changes keeps the count of the last change, also for a query
        return statement.isReadOnly ? 0 : db.updatedRows;
      } finally {
        statement.close();
      }
    });
  }

  /// Runs [body], a statement or [AmqhoraWriteTransaction.setKeepCopies]
  /// of a write's callback, in the write's transaction; its error is
  /// recorded on the callback's [AmqhoraWriteTransaction] unless an earlier
  /// one was, and fails the write.
  T _failingWrite<T>(T Function() body) {
    try {
      return body();
    } on Object catch (e, s) {
      final tx = _callbackTx;
      if (tx != null && tx._failed == null) tx._failed = (e, s);
      rethrow;
    }
  }

  /// The steps of [_executeAppSql] that look at [sql] on [db]: [refuse]
  /// unless it stays on the guard's line, else its prepared statement, not
  /// run yet.
  static CommonPreparedStatement _prepareAppSql(
    CommonDatabase db,
    String sql,
    List<Object?> parameters,
    Never Function(String why) refuse,
  ) {
    // SQLite ends the text at a NUL character, so what follows would go unseen
    if (sql.contains('\u0000')) refuse('Contains a NUL character');
    if (sql.startsWith(';', _skipSpace(sql, 0))) refuse('Starts with an empty statement');
    if (!_appStatementKeywords.contains(_firstKeyword(sql))) refuse('Only a query or a change of rows may run here');
    // only the first statement is compiled: compiling a second one would
    // already apply it (`PRAGMA query_only = 1`), refused or not
    final CommonPreparedStatement statement;
    try {
      statement = db.prepare(sql, persistent: false);
    } on SqliteException catch (e) {
      refuse(e.message);
    }
    try {
      // the text of the first statement ends after its semicolon, if any
      final bytes = utf8.encode(sql);
      final tail = utf8.decode(bytes.sublist(utf8.encode(statement.sql).length));
      if (_skipTail(tail, 0) != tail.length) refuse('Has more than one statement');
      if (_hasNamedParameter(statement.sql)) refuse('Takes a named parameter; only ? and ?NNN may be used');
      if (statement.parameterCount != parameters.length) {
        refuse('Takes ${statement.parameterCount} parameters, not ${parameters.length}');
      }
      _checkAppProgram(db, sql, parameters, refuse);
      return statement;
    } catch (_) {
      statement.close();
      rethrow;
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
  static void _checkAppProgram(
    CommonDatabase db,
    String sql,
    List<Object?> parameters,
    Never Function(String why) refuse,
  ) {
    final ResultSet explained;
    try {
      explained = db.select('EXPLAIN $sql', parameters);
    } on Object catch (e) {
      // a value that cannot be bound (a kind SQLite does not know, too big):
      // the statement compiled already, and EXPLAIN runs nothing else
      refuse('Cannot bind the parameters: $e');
    }
    final program = [
      for (final op in explained)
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
    final word = RegExp('[A-Za-z]+').matchAsPrefix(sql, _skipSpace(sql, 0))?[0] ?? '';
    return word.toLowerCase();
  }

  /// Where the first token of [sql] at or after [start] begins: after white
  /// space and comments as SQLite's tokenizer reads them. A run of white
  /// space starts with a space, tab, line feed, form feed or carriage return
  /// and may go on with any of those or a vertical tab; a vertical tab
  /// anywhere else is no white space to SQLite. A comment that is not closed
  /// runs to the end, as in SQLite.
  static int _skipSpace(String sql, int start) => _skip(sql, start, (sql, i) {
    if (!_spaceStart.contains(sql[i])) return i;
    var j = i + 1;
    while (j < sql.length && (_spaceStart.contains(sql[j]) || sql[j] == '\v')) {
      j++;
    }
    return j;
  });

  /// Where the first character of [sql] at or after [start] is that is
  /// neither white space nor part of a comment, after a statement's `;`:
  /// white space here is only a space, tab, line feed, form feed or carriage
  /// return, never a vertical tab, the same in all four libraries.
  static int _skipTail(String sql, int start) =>
      _skip(sql, start, (sql, i) => _spaceStart.contains(sql[i]) ? i + 1 : i);

  /// The characters that start a run of SQLite's white space.
  static const _spaceStart = ' \t\n\f\r';

  /// Where the first character of [sql] at or after [start] is that is
  /// neither part of a comment nor skipped by [space], which gives the end
  /// of the white space at an index, or the index itself if there is none.
  static int _skip(String sql, int start, int Function(String sql, int i) space) {
    var i = start;
    while (i < sql.length) {
      if (sql.startsWith('--', i)) {
        // as in SQLite, the comment ends before its line feed, which starts
        // a run of white space that may go on with vertical tabs
        final eol = sql.indexOf('\n', i);
        i = eol < 0 ? sql.length : eol;
      } else if (sql.startsWith('/*', i)) {
        final close = sql.indexOf('*/', i + 2);
        i = close < 0 ? sql.length : close + 2;
      } else {
        final end = space(sql, i);
        if (end == i) break;
        i = end;
      }
    }
    return i;
  }

  /// Whether the statement [sql], which compiled, takes a named parameter
  /// (`:a`, `@a`, `$a`, `#a`, with SQLite's Tcl forms `$a(x)` and `$a::b`):
  /// a `:`, `@`, `#` or `$` that starts a token. Outside string literals,
  /// quoted names and comments none of them stands for anything else; a `$`
  /// inside a word is part of the name. Parameters are positional only (`?`
  /// and `?NNN`), the same in all four libraries.
  static bool _hasNamedParameter(String sql) {
    bool wordChar(int c) =>
        c == 0x5F || c == 0x24 || c >= 0x80 || (c >= 0x30 && c <= 0x39) || ((c | 0x20) >= 0x61 && (c | 0x20) <= 0x7A);
    var i = 0;
    while (i < sql.length) {
      final c = sql.codeUnitAt(i);
      if (sql.startsWith('--', i)) {
        final eol = sql.indexOf('\n', i);
        i = eol < 0 ? sql.length : eol + 1;
      } else if (sql.startsWith('/*', i)) {
        final close = sql.indexOf('*/', i + 2);
        i = close < 0 ? sql.length : close + 2;
      } else if (c == 0x27 || c == 0x22 || c == 0x60) {
        // '…', "…" and `…` double their quote inside, which this reads as
        // two quoted parts in a row
        final close = sql.indexOf(sql[i], i + 1);
        i = close < 0 ? sql.length : close + 1;
      } else if (c == 0x5B) {
        final close = sql.indexOf(']', i + 1);
        i = close < 0 ? sql.length : close + 1;
      } else if (c == 0x3A || c == 0x40 || c == 0x23 || c == 0x24) {
        return true;
      } else if (wordChar(c)) {
        while (i < sql.length && wordChar(sql.codeUnitAt(i))) {
          i++;
        }
      } else {
        i++;
      }
    }
    return false;
  }

  /// [AmqhoraContainer.writeFrom].
  Future<VersionId> _writeFrom(
    NodeId file,
    Stream<List<int>> content, {
    required String? mediaType,
    required String? comment,
    required String? author,
    required Sealing sealing,
    required void Function(AmqhoraWriteTransaction tx)? transaction,
  }) async {
    // closed (or called from a callback) before anything is drawn
    _enter();
    final vid = _ids.next();
    final now = _now();
    final key = _transaction(write: _queryOnly, () {
      final plan = _checkWrite(file, vid, mediaType, comment, author, sealing);
      // the content is staged and stored in the form the first checks chose;
      // a default media type is that of the head when the version is made
      sealing = _sealingOf(plan.sealed);
      return _stagingKey(plan.sealed);
    });
    final staged = await _stage(content, key);
    try {
      _transaction(() {
        final plan = _checkWrite(file, vid, mediaType, comment, author, sealing, stagedWith: key?.id);
        _applyWrite(plan, vid, now, staged.size, (_) => staged.hash, staged.chunks, comment: comment, author: author);
        if (transaction != null) _runThen(now, file, vid, transaction);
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
    required NodeId? into,
    required bool sealedName,
    required String? mediaType,
    required String? comment,
    required String? author,
    required Sealing sealing,
    required void Function(AmqhoraWriteTransaction tx)? transaction,
  }) async {
    // closed (or called from a callback) before anything is drawn
    _enter();
    final id = _ids.next();
    final vid = _ids.next();
    final now = _now();
    final folder = into ?? NodeId.root;
    _WritePlan check({Uint8List? stagedWith}) => _checkCreateFileWithContent(
      id,
      folder,
      name,
      sealedName,
      vid,
      mediaType,
      comment,
      author,
      sealing,
      stagedWith: stagedWith,
    );

    final key = _transaction(write: _queryOnly, () => _stagingKey(check().sealed));
    final staged = await _stage(content, key);
    try {
      _transaction(() {
        final plan = check(stagedWith: key?.id);
        _applyCreate(NodeKind.file, id, folder, name, sealedName, now);
        _applyWrite(plan, vid, now, staged.size, (_) => staged.hash, staged.chunks, comment: comment, author: author);
        if (transaction != null) _runThen(now, id, vid, transaction);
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

/// The outcome of [_guardSelfTest] in this isolate, once the guard of app
/// SQL has run it: `failure` is `null` if every probe passed. Every
/// connection of the package uses the one SQLite library of `package:sqlite3`.
({String? failure})? _guardSelfTestResult;

/// The schema of the database the guard's probes run on: what each probe of
/// [_guardProbes] needs, in tables named as in a container.
const _guardProbeSchema = [
  'CREATE TABLE nodes(id INTEGER PRIMARY KEY, name TEXT)',
  'CREATE TABLE owned(k INTEGER PRIMARY KEY, owner INTEGER REFERENCES x_owner(k) ON DELETE SET NULL)',
  'CREATE TABLE x_a(k INTEGER PRIMARY KEY, v TEXT UNIQUE)',
  'CREATE TABLE x_auto(k INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)',
  'CREATE TABLE x_copy(v TEXT)',
  'CREATE TRIGGER x_copy_auto AFTER INSERT ON x_copy BEGIN INSERT INTO x_auto(v) VALUES (new.v); END',
  'CREATE TABLE x_log(v TEXT)',
  "CREATE TRIGGER x_log_seq AFTER INSERT ON x_log BEGIN UPDATE sqlite_sequence SET seq = 0 WHERE name = 'x_auto'; END",
  'CREATE TABLE x_bad(v TEXT)',
  'CREATE TRIGGER x_bad_nodes AFTER INSERT ON x_bad BEGIN DELETE FROM nodes WHERE id = new.v; END',
  'CREATE VIRTUAL TABLE x_fts USING fts5(a)',
  'CREATE TABLE x_fed(v TEXT)',
  'CREATE TRIGGER x_fed_fts AFTER INSERT ON x_fed BEGIN INSERT INTO x_fts VALUES (new.v); END',
  'CREATE VIRTUAL TABLE cache_search USING fts5(content)',
  'CREATE TABLE cache_thumbs(k INTEGER PRIMARY KEY, v BLOB)',
  'CREATE TABLE x_parent(k INTEGER PRIMARY KEY)',
  'CREATE TABLE x_child(k INTEGER PRIMARY KEY, parent INTEGER REFERENCES x_parent(k) ON DELETE CASCADE)',
  'CREATE TABLE x_owner(k INTEGER PRIMARY KEY)',
  'CREATE VIEW x_view AS SELECT v FROM x_a',
  'CREATE TABLE x_viewer(v TEXT)',
  'CREATE TRIGGER x_viewer_view AFTER INSERT ON x_viewer BEGIN INSERT INTO x_a(v) SELECT v FROM x_view; END',
  'CREATE TEMP TABLE x_tmp(v TEXT)',
];

/// The probes of [_guardSelfTest]: a name, a statement on
/// [_guardProbeSchema], and `null` if the guard lets it through, else a part
/// of the reason it gives, which names the rule that refuses it. They cover
/// every rule of the guard that reads SQLite's program, and both sides of
/// each: the opcodes of virtual tables, the queue of a recursive CTE, the
/// root pages of tables read and written, the database of a table, the
/// subprograms of triggers and foreign key actions and the `Init` naming a
/// trigger.
const _guardProbes = <({String name, String sql, String? refusal})>[
  (name: 'read of an app table', sql: 'SELECT v FROM x_a WHERE k > 0', refusal: null),
  (name: 'insert into an app table', sql: "INSERT INTO x_a(v) VALUES ('a') RETURNING k", refusal: null),
  (name: 'update of an app table', sql: "UPDATE x_a SET v = 'b' WHERE v = 'a'", refusal: null),
  (name: 'delete from an app table', sql: "DELETE FROM x_a WHERE v = 'b'", refusal: null),
  (name: 'delete of all rows of an app table', sql: 'DELETE FROM x_a', refusal: null),
  (name: 'write of a cache table', sql: "INSERT OR REPLACE INTO cache_thumbs(k, v) VALUES (1, x'00')", refusal: null),
  (name: 'insert with AUTOINCREMENT', sql: "INSERT INTO x_auto(v) VALUES ('a')", refusal: null),
  (name: 'trigger insert with AUTOINCREMENT', sql: "INSERT INTO x_copy(v) VALUES ('a')", refusal: null),
  (name: 'foreign key action on an app table', sql: 'DELETE FROM x_parent WHERE k = 1', refusal: null),
  (name: 'read of a core table', sql: 'SELECT name FROM nodes WHERE id = 1', refusal: null),
  (name: 'read of sqlite_schema', sql: "SELECT name FROM sqlite_schema WHERE type = 'table'", refusal: null),
  (
    name: 'common table expression',
    sql: 'WITH c(n) AS (SELECT v FROM x_a) INSERT INTO x_a(v) SELECT n FROM c',
    refusal: null,
  ),
  (
    name: 'materialised common table expression',
    sql: 'WITH c AS MATERIALIZED (SELECT v FROM x_a) SELECT * FROM c, c AS d ORDER BY 1',
    refusal: null,
  ),
  (name: 'sorted read', sql: 'SELECT v FROM nodes, x_a ORDER BY v DESC, name LIMIT 2', refusal: null),
  (name: 'window function', sql: 'SELECT v, row_number() OVER (ORDER BY v) FROM x_a ORDER BY 2 DESC', refusal: null),
  (
    name: 'window frame',
    sql: 'SELECT sum(k) OVER (ORDER BY k ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) FROM x_a',
    refusal: null,
  ),
  (
    name: 'recursive common table expression',
    sql: 'WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) SELECT n FROM c',
    refusal: 'recursive',
  ),
  (
    name: 'recursive common table expression without the keyword',
    sql: 'WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) INSERT INTO x_a(v) SELECT n FROM c',
    refusal: 'recursive',
  ),
  (
    name: 'recursive common table expression with ORDER BY',
    sql: 'INSERT INTO x_a(v) WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c ORDER BY 1 LIMIT 3) SELECT n FROM c',
    refusal: 'recursive',
  ),
  (
    name: 'recursive common table expression with UNION',
    sql: 'SELECT (WITH c(n) AS (SELECT 1 UNION SELECT n+1 FROM c WHERE n<3) SELECT max(n) FROM c)',
    refusal: 'recursive',
  ),
  (name: 'read of a virtual table', sql: 'SELECT * FROM x_fts', refusal: 'virtual table'),
  (name: 'match of a virtual table', sql: "SELECT rowid FROM x_fts WHERE x_fts MATCH 'a'", refusal: 'virtual table'),
  (name: 'write of a virtual table', sql: "INSERT INTO x_fts VALUES ('a')", refusal: 'virtual table'),
  (name: 'command of a virtual table', sql: "INSERT INTO x_fts(x_fts) VALUES ('rebuild')", refusal: 'virtual table'),
  (name: 'trigger write of a virtual table', sql: "INSERT INTO x_fed(v) VALUES ('a')", refusal: 'virtual table'),
  (name: 'pragma table function', sql: "SELECT * FROM pragma_table_info('nodes')", refusal: 'virtual table'),
  (
    name: 'read of cache_search',
    sql: "SELECT rowid FROM cache_search WHERE cache_search MATCH 'a'",
    refusal: 'virtual table',
  ),
  (name: 'write of cache_search', sql: "INSERT INTO cache_search VALUES ('a')", refusal: 'virtual table'),
  (name: 'read of a shadow table of cache_search', sql: 'SELECT * FROM cache_search_data', refusal: 'search index'),
  (
    name: 'write of a shadow table of cache_search',
    sql: 'DELETE FROM cache_search_docsize',
    refusal: 'not an app table',
  ),
  (name: 'read of a view', sql: 'SELECT * FROM x_view', refusal: 'the view'),
  (name: 'trigger read of a view', sql: "INSERT INTO x_viewer(v) VALUES ('a')", refusal: 'the view'),
  (name: 'read of temp', sql: 'SELECT * FROM temp.x_tmp', refusal: 'another database'),
  (name: 'write of temp', sql: "INSERT INTO temp.x_tmp(v) VALUES ('a')", refusal: 'another database'),
  (name: 'read of the schema of temp', sql: 'SELECT * FROM temp.sqlite_schema', refusal: 'another database'),
  (name: 'write of a core table', sql: "UPDATE nodes SET name = 'b' WHERE id = 1", refusal: 'not an app table'),
  (name: 'delete of all rows of a core table', sql: 'DELETE FROM nodes', refusal: 'not an app table'),
  (name: 'write of sqlite_sequence', sql: 'UPDATE sqlite_sequence SET seq = 1000', refusal: 'not an app table'),
  (name: 'trigger write of sqlite_sequence', sql: "INSERT INTO x_log(v) VALUES ('a')", refusal: 'subprogram writes'),
  (name: 'trigger write of a core table', sql: 'INSERT INTO x_bad(v) VALUES (1)', refusal: 'subprogram writes'),
  (name: 'foreign key action on a core table', sql: 'DELETE FROM x_owner WHERE k = 1', refusal: 'subprogram writes'),
  (name: 'two statements', sql: 'SELECT 1; SELECT 2', refusal: ''),
  (name: 'pragma', sql: 'PRAGMA user_version', refusal: 'Only a query'),
  (name: 'change of the schema', sql: 'CREATE TABLE x_new(a)', refusal: 'Only a query'),
  (name: 'transaction', sql: 'BEGIN', refusal: 'Only a query'),
];

/// Thrown by the guard's `refuse` while [_guardSelfTest] classifies a probe.
final class _ProbeRefused implements Exception {
  const _ProbeRefused(this.why);
  final String why;
}

/// The self-test of the guard of app SQL ([AmqhoraContainer._executeAppSql]):
/// classifies each of [_guardProbes] on a new database in memory with
/// [_guardProbeSchema], and returns why the guard must refuse every
/// statement, naming the first probe it classified otherwise than expected,
/// or `null` if it read them all right. With [invert], the probe of that name
/// is expected the other way, for this package's tests.
String? _guardSelfTest({String? invert}) {
  final CommonDatabase db;
  try {
    db = sqlite3.openInMemory();
  } on Object catch (e) {
    return 'The guard of app SQL failed its self-test: no database for its probes ($e)';
  }
  try {
    final version = db.select('SELECT sqlite_version() AS v').first['v'] as String;
    db.execute('PRAGMA foreign_keys = ON');
    for (final statement in _guardProbeSchema) {
      db.execute(statement);
    }
    for (final probe in _guardProbes) {
      String? refusal;
      try {
        _Streaming._prepareAppSql(db, probe.sql, const [], (why) => throw _ProbeRefused(why)).close();
      } on _ProbeRefused catch (e) {
        refusal = e.why;
      } on Object catch (e) {
        return 'The guard of app SQL failed its self-test on SQLite $version: '
            'the probe "${probe.name}" (${probe.sql}) failed ($e)';
      }
      final expected = probe.refusal;
      final passed = probe.name == invert
          ? (expected == null) != (refusal == null)
          : expected == null
          ? refusal == null
          : refusal != null && refusal.toLowerCase().contains(expected.toLowerCase());
      if (!passed) {
        return 'The guard of app SQL failed its self-test on SQLite $version: '
            'the probe "${probe.name}" (${probe.sql}) was ${refusal == null ? 'allowed' : 'refused ($refusal)'}';
      }
    }
    return null;
  } on Object catch (e) {
    return 'The guard of app SQL failed its self-test: its probes could not be set up ($e)';
  } finally {
    db.close();
  }
}

/// The names of the guard's probes, for this package's tests.
@visibleForTesting
List<String> get guardProbeNamesForTesting => [for (final probe in _guardProbes) probe.name];

/// Runs the guard's self-test again, with the probe named [invert] expected
/// the other way if given, and makes the guard use its outcome; returns it
/// (`null`: passed). Call it without [invert] to restore the guard.
@visibleForTesting
String? guardSelfTestForTesting({String? invert}) {
  final failure = _guardSelfTest(invert: invert);
  _guardSelfTestResult = (failure: failure);
  return failure;
}

/// The transaction of a write's `transaction` callback
/// ([AmqhoraContainer.write], [AmqhoraContainer.writeFrom],
/// [AmqhoraContainer.createFile] with content,
/// [AmqhoraContainer.createFileFrom]), for what an app writes with a
/// version: its own rows, and settings of the file. Everything commits with
/// the version, or nothing does. It works only while the callback runs
/// ([StateError] afterwards).
final class AmqhoraWriteTransaction {
  AmqhoraWriteTransaction._(this._c, this._now, this.file, this.version);

  final AmqhoraContainer _c;

  /// The file the version belongs to; for a file created with its content,
  /// the new file.
  final NodeId file;

  /// The new version, made in this transaction.
  final VersionId version;

  /// The error of the first statement that failed, refused or failed in
  /// SQLite, or of the first call of the container, with where it was
  /// thrown. Once set, every later statement is refused, and the write
  /// fails with it ([AmqhoraContainer._runThen]).
  (Object, StackTrace)? _failed;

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
  /// statement, and must be one statement: no NUL character, no empty
  /// statement in front, only white space and comments after it, positional
  /// parameters only (`?`, `?NNN`; not `:a`, `@a`, `$a` or `#a`), and as
  /// many [parameters] as it takes, each one SQLite can bind. Anything else
  /// is an
  /// [ArgumentError] before it runs, since it would skip the library's
  /// checks or let the search index trust what it did not write; the whole
  /// write then fails with it, even if the callback catches it and returns.
  /// An error of SQLite (a broken constraint, `RAISE(ABORT)` in a trigger,
  /// a full disk) comes through as a `SqliteException`; a statement that
  /// does not compile (a missing table, a syntax error) as an
  /// [ArgumentError]. Either
  /// way the whole write fails with the error of the first statement that
  /// failed, even if the callback catches it and carries on, and nothing is
  /// written; every later call (this and [setKeepCopies]) is refused without
  /// running, an [ArgumentError]. A statement whose failure the app expects
  /// is written so that it does not fail (`INSERT … ON CONFLICT DO
  /// NOTHING`).
  int execute(String sql, [List<Object?> parameters = const []]) {
    _checkOpen();
    return _c._fromCallback(() => _c._executeAppSql(sql, parameters));
  }

  /// [AmqhoraContainer.setKeepCopies], with its checks, in this transaction
  /// and at the version's time.
  /// After a statement of the callback failed it is refused, as [execute]
  /// is: an [ArgumentError]. Any error it throws, a failed check
  /// (`NOT_FOUND`, `NOT_A_FILE`, …) included, fails the whole write as a
  /// statement's does, even if the callback catches it.
  void setKeepCopies(NodeId file, int? copies) {
    _checkOpen();
    _c._fromCallback(() {
      if (_failed != null || _c._db.autocommit) {
        _c._refuseInCallback(ArgumentError.value(file, 'file', 'An earlier statement of the write\'s callback failed'));
      }
      _c._failingWrite(() => _c._setKeepCopies(file, copies, _now));
    });
  }
}
