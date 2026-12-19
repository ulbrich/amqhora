import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:amqhora/src/testing.dart' show connectionForTesting, guardProbeNamesForTesting, guardSelfTestForTesting;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// The guard of the app's SQL in a write's transaction
/// ([AmqhoraWriteTransaction.execute]): the same line in all four libraries.
/// A statement may read any ordinary table but `cache_search` and its shadow
/// tables, write only `x_…` and `cache_…` tables other than those, use no
/// virtual table, no recursive CTE, no `PRAGMA`, `ATTACH`, schema or
/// transaction statement, and be one statement.
void main() {
  late Directory dir;
  late AmqhoraContainer c;
  late Database app;
  late NodeId f;

  /// The statements the guard lets through, with their parameters, in the
  /// order they run.
  const allowed = <(String, List<Object?>)>[
    ('INSERT INTO x_t(v) VALUES (?)', ['a']),
    ('UPDATE x_t SET v=? WHERE v=?', ['b', 'a']),
    ('DELETE FROM x_t WHERE v=?', ['b']),
    ('INSERT INTO x_t(v) SELECT name FROM nodes WHERE name IS NOT NULL LIMIT 1', []),
    ('SELECT count(*) FROM versions', []),
    ("WITH a(n) AS (SELECT 'w') INSERT INTO x_t(v) SELECT n FROM a", []),
    ("INSERT INTO x_t(v) VALUES ('r') RETURNING k", []),
  ];

  /// The statements the guard refuses before they run.
  const refused = [
    'DELETE FROM nodes',
    'WITH a(n) AS (SELECT 1) DELETE FROM nodes',
    'WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) INSERT INTO x_t(v) SELECT n FROM c',
    'SELECT * FROM cache_search_data',
    'DELETE FROM cache_search_docsize',
    "SELECT rowid FROM cache_search WHERE cache_search MATCH 'a'",
    "INSERT INTO x_f(x_f) VALUES ('rebuild')",
    "INSERT INTO x_f VALUES ('a')",
    'SELECT * FROM x_f',
    "SELECT * FROM pragma_table_info('nodes')",
    'PRAGMA user_version',
    "INSERT INTO x_t(v) VALUES ('a'); INSERT INTO x_t(v) VALUES ('b')",
    "ATTACH ':memory:' AS m",
    'BEGIN',
    'SAVEPOINT s',
    'CREATE TABLE x_new(a)',
    'EXPLAIN SELECT 1',
    'EXPLAIN QUERY PLAN SELECT * FROM x_t',
    'VACUUM',
    'SELECT * FROM temp.sqlite_schema',
    'SELECT * FROM sqlite_temp_schema',
    'UPDATE sqlite_sequence SET seq = 1000',
  ];

  setUp(() {
    dir = Directory.systemTemp.createTempSync('amqhora_test_');
    c = createContainerForTesting(p.join(dir.path, 'guard.amqhora'), chunkSize: 4, argon2MemoryKiB: 8, argon2Passes: 1);
    f = c.createFile('a');
    c.write(f, Uint8List.fromList(utf8.encode('alpha')), mediaType: 'text/plain');
    app = c.openAppDatabase()
      ..execute('CREATE TABLE x_t(k INTEGER PRIMARY KEY, v TEXT UNIQUE)')
      ..execute('CREATE VIRTUAL TABLE x_f USING fts5(a)');
    c.search.query('alpha');
    expect(app.select("SELECT 1 FROM sqlite_schema WHERE name = 'cache_search'"), hasLength(1));
  });
  tearDown(() {
    app.close();
    c.close();
    dir.deleteSync(recursive: true);
  });

  List<String?> values() => [for (final r in app.select('SELECT v FROM x_t ORDER BY k')) r['v'] as String?];

  Future<VersionId> writeWith(void Function(AmqhoraWriteTransaction tx) then) =>
      c.writeFrom(f, Stream.value([1]), mediaType: 'text/plain', transaction: then);

  test('the guard line', () async {
    final name = app.select('SELECT name FROM nodes WHERE name IS NOT NULL LIMIT 1').first['name'] as String;
    for (final (sql, parameters) in allowed) {
      final v = await writeWith((tx) => tx.execute(sql, parameters));
      expect(c.node(f).head, v, reason: sql);
    }
    expect(values(), [name, 'w', 'r']);
    for (final sql in refused) {
      final head = c.node(f).head;
      await expectLater(writeWith((tx) => tx.execute(sql)), throwsArgumentError, reason: sql);
      expect(c.node(f).head, head, reason: '$sql: the whole write changes nothing');
    }
    expect(values(), [name, 'w', 'r'], reason: 'nothing inserted');
  });

  test('recursion without the keyword', () async {
    for (final sql in [
      'WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) INSERT INTO x_t(v) SELECT n FROM c',
      'INSERT INTO x_t(v) WITH c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c ORDER BY 1 LIMIT 3) SELECT n FROM c',
      'SELECT (WITH /* recursive */ c(n) AS (SELECT 1 UNION SELECT n+1 FROM c WHERE n<3) SELECT max(n) FROM c)',
    ]) {
      await expectLater(
        writeWith((tx) => tx.execute(sql)),
        throwsA(isA<ArgumentError>().having((e) => e.message, 'message', contains('recursive'))),
        reason: sql,
      );
    }
    // sorting, window functions and subqueries are no recursion
    await writeWith((tx) {
      tx
        ..execute('INSERT INTO x_t(v) SELECT name FROM nodes WHERE name IS NOT NULL ORDER BY name DESC LIMIT 1')
        ..execute('SELECT v, row_number() OVER (ORDER BY v) FROM x_t ORDER BY 2 DESC')
        ..execute('SELECT sum(k) OVER (ORDER BY k ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) FROM x_t');
    });
    expect(values(), ['a']);
  });

  test('trigger subprograms are checked', () async {
    app
      ..execute('CREATE TABLE x_u(v TEXT)')
      ..execute('CREATE TRIGGER x_t_fts AFTER INSERT ON x_t BEGIN INSERT INTO x_f VALUES (new.v); END')
      ..execute('CREATE TRIGGER x_u_nodes AFTER INSERT ON x_u BEGIN DELETE FROM nodes WHERE 0; END');
    final head = c.node(f).head;
    for (final sql in ["INSERT INTO x_t(v) VALUES ('t')", "INSERT INTO x_u VALUES ('u')"]) {
      await expectLater(writeWith((tx) => tx.execute(sql)), throwsArgumentError, reason: sql);
    }
    expect(c.node(f).head, head);
    app
      ..execute('DROP TRIGGER x_t_fts')
      ..execute('DROP TRIGGER x_u_nodes')
      // a trigger that writes only app tables is fine
      ..execute('CREATE TRIGGER x_t_copy AFTER INSERT ON x_t BEGIN INSERT INTO x_u VALUES (new.v); END');
    await writeWith((tx) => tx.execute("INSERT INTO x_t(v) VALUES ('t')"));
    expect(values(), ['t']);
  });

  test('a callback may not call the container', () async {
    final head = c.node(f).head;
    await expectLater(
      writeWith((tx) {
        tx.execute("INSERT INTO x_t(v) VALUES ('in')");
        c.createFolder('inside');
      }),
      throwsArgumentError,
    );
    expect(c.node(f).head, head);
    expect(values(), isEmpty);
    expect([for (final n in c.children(NodeId.root)) n.name], ['a']);
    // a callback that catches the error still fails the write, with that error
    ArgumentError? caught;
    final write = writeWith((tx) {
      try {
        c.node(f);
      } on ArgumentError catch (e) {
        caught = e;
      }
      tx.execute("INSERT INTO x_t(v) VALUES ('after')");
    });
    await expectLater(write, throwsA(predicate((e) => identical(e, caught))));
    expect(caught, isNotNull);
    expect(c.node(f).head, head);
    expect(values(), isEmpty);
    expect([for (final n in c.children(NodeId.root)) n.name], ['a']);
    // the same for a nested streamed write, which draws nothing
    await expectLater(
      writeWith((tx) {
        try {
          c.createFileFrom('b', Stream.value([1]), mediaType: 'text/plain').ignore();
        } on ArgumentError {
          // caught, and the write fails all the same
        }
      }),
      throwsArgumentError,
    );
    expect(c.node(f).head, head);
  });

  test('a refused statement fails the write even if the callback catches it', () async {
    final head = c.node(f).head;
    for (final sql in refused) {
      ArgumentError? caught;
      await expectLater(
        writeWith((tx) {
          try {
            tx.execute(sql);
          } on ArgumentError catch (e) {
            caught = e;
          }
          tx.execute("INSERT INTO x_t(v) VALUES ('after')");
        }),
        throwsA(predicate((e) => identical(e, caught))),
        reason: sql,
      );
      expect(c.node(f).head, head, reason: sql);
      expect(values(), isEmpty, reason: sql);
    }
    // the first refusal is the one the write fails with
    ArgumentError? first;
    await expectLater(
      writeWith((tx) {
        for (final sql in ['DELETE FROM nodes', 'PRAGMA user_version']) {
          try {
            tx.execute(sql);
          } on ArgumentError catch (e) {
            first ??= e;
          }
        }
      }),
      throwsA(predicate((e) => identical(e, first))),
    );
    // also for createFileFrom and the writes of bytes
    void caught(AmqhoraWriteTransaction tx) {
      try {
        tx.execute('DELETE FROM nodes');
      } on ArgumentError {
        // caught, and the write fails all the same
      }
    }

    await expectLater(c.createFileFrom('b', Stream.value([1]), transaction: caught), throwsArgumentError);
    expect(() => c.createFile('b', content: [1], transaction: caught), throwsArgumentError);
    expect(() => c.write(f, [1], transaction: caught), throwsArgumentError);
    expect([for (final n in c.children(NodeId.root)) n.name], ['a']);
  });

  group('a failed statement fails the write even if the callback catches it', () {
    /// The writes with a callback: streamed and of bytes, of a new version
    /// and of a new file.
    final writes = <(String, Future<Object> Function(void Function(AmqhoraWriteTransaction tx)))>[
      ('writeFrom', (then) => c.writeFrom(f, Stream.value([1]), mediaType: 'text/plain', transaction: then)),
      ('write', (then) async => c.write(f, [1], mediaType: 'text/plain', transaction: then)),
      (
        'createFileFrom',
        (then) => c.createFileFrom('b', Stream.value([1]), mediaType: 'text/plain', transaction: then),
      ),
      ('createFile', (then) async => c.createFile('b', content: [1], mediaType: 'text/plain', transaction: then)),
    ];

    for (final (name, write) in writes) {
      test('$name: a broken constraint', () async {
        await writeWith((tx) => tx.execute("INSERT INTO x_t(v) VALUES ('dup')"));
        final before = dumpForTesting(c);
        SqliteException? caught;
        await expectLater(
          write((tx) {
            tx.execute("INSERT INTO x_t(v) VALUES ('new')");
            try {
              tx.execute("INSERT INTO x_t(v) VALUES ('dup')");
            } on SqliteException catch (e) {
              caught = e;
            }
          }),
          throwsA(predicate((e) => identical(e, caught) && caught!.extendedResultCode == 2067)),
        );
        expect(dumpForTesting(c), before);
        expect(values(), ['dup']);
      });

      test('$name: a later statement is refused, and the first error wins', () async {
        await writeWith((tx) => tx.execute("INSERT INTO x_t(v) VALUES ('dup')"));
        final before = dumpForTesting(c);
        SqliteException? first;
        Object? later;
        await expectLater(
          write((tx) {
            try {
              tx.execute("INSERT INTO x_t(v) VALUES ('dup')");
            } on SqliteException catch (e) {
              first = e;
            }
            try {
              tx.execute("INSERT INTO x_t(v) VALUES ('valid')");
            } catch (e) {
              later = e;
            }
            expect(() => tx.setKeepCopies(f, 5), throwsArgumentError);
            throw StateError('the callback fails too');
          }),
          throwsA(predicate((e) => identical(e, first))),
        );
        expect(later, isArgumentError);
        expect(dumpForTesting(c), before);
        expect(values(), ['dup']);
      });

      test('$name: a missing table', () async {
        final before = dumpForTesting(c);
        await expectLater(
          write((tx) {
            try {
              tx.execute('SELECT * FROM x_missing');
            } on Object {
              // caught, and the write fails all the same
            }
            tx.execute("INSERT INTO x_t(v) VALUES ('after')");
          }),
          throwsArgumentError,
        );
        expect(dumpForTesting(c), before);
        expect(values(), isEmpty);
      });

      test('$name: an expected conflict is written so that it does not fail', () async {
        await writeWith((tx) => tx.execute("INSERT INTO x_t(v) VALUES ('dup')"));
        final head = c.node(f).head;
        await write((tx) {
          expect(tx.execute("INSERT INTO x_t(v) VALUES ('dup') ON CONFLICT DO NOTHING"), 0);
          tx.execute("INSERT INTO x_t(v) VALUES ('more')");
        });
        expect(values(), ['dup', 'more']);
        if (name.startsWith('create')) {
          expect([for (final n in c.children(NodeId.root)) n.name], ['a', 'b']);
        } else {
          expect(c.node(f).head, isNot(head));
        }
      });
    }

    test('a failed check of setKeepCopies', () async {
      final before = dumpForTesting(c);
      AmqhoraException? caught;
      Object? later;
      await expectLater(
        writeWith((tx) {
          tx.execute("INSERT INTO x_t(v) VALUES ('new')");
          try {
            tx.setKeepCopies(NodeId.parse('00000000-0000-0000-0000-0000000000ff'), 2);
          } on AmqhoraException catch (e) {
            caught = e;
          }
          try {
            tx.setKeepCopies(f, 2);
          } catch (e) {
            later = e;
          }
        }),
        throwsA(predicate((e) => identical(e, caught) && caught!.code == AmqhoraErrorCode.notFound)),
      );
      expect(later, isArgumentError);
      expect(dumpForTesting(c), before);
      expect(values(), isEmpty);
    });

    test('an error in a trigger', () async {
      app.execute("CREATE TRIGGER x_t_no AFTER INSERT ON x_t WHEN new.v = 'no' BEGIN SELECT RAISE(ABORT, 'no'); END");
      final before = dumpForTesting(c);
      SqliteException? caught;
      await expectLater(
        writeWith((tx) {
          tx.execute("INSERT INTO x_t(v) VALUES ('yes')");
          try {
            tx.execute("INSERT INTO x_t(v) VALUES ('no')");
          } on SqliteException catch (e) {
            caught = e;
          }
        }),
        throwsA(predicate((e) => identical(e, caught))),
      );
      expect(dumpForTesting(c), before);
      expect(values(), isEmpty);
    });
  });

  test('views are refused', () async {
    app
      ..execute('CREATE TABLE x_u(v TEXT)')
      ..execute('CREATE VIEW x_v AS SELECT v FROM x_t')
      ..execute('CREATE VIEW "x odd" AS SELECT v FROM x_t');
    for (final sql in [
      'SELECT * FROM x_v',
      'SELECT * FROM main.X_V',
      'SELECT * FROM "x odd"',
      'SELECT * FROM [x odd]',
      'INSERT INTO x_u SELECT v FROM x_v',
      'SELECT (SELECT count(*) FROM `x_v`)',
      // SQLite takes a string literal for a name here
      "SELECT * FROM 'x_v'",
      "INSERT INTO x_u SELECT v FROM 'X_V'",
    ]) {
      await expectLater(writeWith((tx) => tx.execute(sql)), throwsArgumentError, reason: sql);
    }
    // a string or a comment with a view's name is no view
    await writeWith((tx) => tx.execute("INSERT INTO x_u VALUES ('x_v') -- x_v"));
    // a trigger that reads a view
    app.execute('CREATE TRIGGER x_t_view AFTER INSERT ON x_t BEGIN INSERT INTO x_u SELECT v FROM x_v; END');
    await expectLater(writeWith((tx) => tx.execute("INSERT INTO x_t(v) VALUES ('t')")), throwsArgumentError);
    app.execute('DROP TRIGGER x_t_view');
    await writeWith((tx) => tx.execute("INSERT INTO x_t(v) VALUES ('t')"));
    expect(values(), ['t']);
  });

  test('only the main database', () async {
    final db = connectionForTesting(c)
      ..execute('CREATE TEMP TABLE x_tmp(a)')
      ..execute('CREATE TEMP VIEW x_tv AS SELECT 1');
    addTearDown(() {
      db
        ..execute('DROP TABLE temp.x_tmp')
        ..execute('DROP VIEW temp.x_tv');
    });
    for (final sql in [
      'SELECT * FROM x_tmp',
      'INSERT INTO temp.x_tmp VALUES (1)',
      'DELETE FROM x_tmp',
      'SELECT * FROM x_tv',
      // the table the library stages the content in
      "SELECT name FROM temp.sqlite_schema WHERE name LIKE 'amqhora_staging_%'",
    ]) {
      await expectLater(writeWith((tx) => tx.execute(sql)), throwsArgumentError, reason: sql);
    }
  });

  test('sqlite_sequence only for an AUTOINCREMENT key', () async {
    app
      ..execute('CREATE TABLE x_auto(k INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)')
      ..execute('CREATE TRIGGER x_t_auto AFTER INSERT ON x_t BEGIN INSERT INTO x_auto(v) VALUES (new.v); END');
    await writeWith((tx) {
      tx
        ..execute("INSERT INTO x_auto(v) VALUES ('a')")
        // the trigger's insert counts in sqlite_sequence too
        ..execute("INSERT INTO x_t(v) VALUES ('b')")
        ..execute('SELECT seq FROM sqlite_sequence');
    });
    expect(app.select("SELECT seq FROM sqlite_sequence WHERE name = 'x_auto'").first['seq'], 2);
    app.execute('CREATE TRIGGER x_t_seq AFTER INSERT ON x_t BEGIN UPDATE sqlite_sequence SET seq = 1000; END');
    for (final sql in [
      "INSERT INTO x_t(v) VALUES ('c')",
      "INSERT INTO x_auto(v) VALUES ('c')",
      'UPDATE sqlite_sequence SET seq = 1000',
      "UPDATE sqlite_sequence SET seq = 1000 WHERE name = 'x_auto'",
    ]) {
      final head = c.node(f).head;
      final refuses = sql != "INSERT INTO x_auto(v) VALUES ('c')";
      if (refuses) {
        await expectLater(writeWith((tx) => tx.execute(sql)), throwsArgumentError, reason: sql);
        expect(c.node(f).head, head, reason: sql);
      } else {
        await writeWith((tx) => tx.execute(sql));
      }
    }
    expect(app.select("SELECT seq FROM sqlite_sequence WHERE name = 'x_auto'").first['seq'], 3);
  });

  test('one statement: nothing after it is compiled', () async {
    final db = connectionForTesting(c);
    int pragma(String name) => db.select('PRAGMA $name').first.values.first as int;
    final head = c.node(f).head;
    for (final sql in [
      'SELECT 1; PRAGMA ignore_check_constraints = 1',
      'SELECT 1; PRAGMA query_only = 1',
      'SELECT 1;PRAGMA query_only = 1',
      'SELECT 1 /* a */; -- b\nPRAGMA query_only = 1',
      'SELECT 1\u0000PRAGMA query_only = 1',
      'SELECT 1;\u0000PRAGMA query_only = 1',
      '\u0000SELECT 1',
      'SELECT 1;;',
      'SELECT 1;\v',
      ';SELECT 1',
      '  ; SELECT 1',
      '/* a */ ;INSERT INTO x_t(v) VALUES (1)',
    ]) {
      // also if the callback catches the refusal
      await expectLater(
        writeWith((tx) {
          try {
            tx.execute(sql);
          } on ArgumentError {
            // caught, and the write fails all the same
          }
        }),
        throwsArgumentError,
        reason: sql,
      );
      expect(c.node(f).head, head, reason: sql);
      expect(pragma('query_only'), 0, reason: sql);
      expect(pragma('ignore_check_constraints'), 0, reason: sql);
    }
    // white space and comments after the statement are fine
    for (final sql in [
      "INSERT INTO x_t(v) VALUES ('a');",
      "INSERT INTO x_t(v) VALUES ('b') ; \t\n\f\r",
      "INSERT INTO x_t(v) VALUES ('c'); -- done\n/* really */ -- done",
      "  /* lead */ INSERT INTO x_t(v) VALUES ('d') -- no semicolon",
    ]) {
      await writeWith((tx) => tx.execute(sql));
    }
    expect(values(), ['a', 'b', 'c', 'd']);
  });

  test('the parameters fit the statement', () async {
    final head = c.node(f).head;
    for (final parameters in [
      <Object?>[],
      ['a', 'b'],
    ]) {
      await expectLater(
        writeWith((tx) {
          try {
            tx.execute('INSERT INTO x_t(v) VALUES (?)', parameters);
          } on ArgumentError {
            // caught, and the write fails all the same
          }
        }),
        throwsArgumentError,
        reason: '$parameters',
      );
      expect(c.node(f).head, head);
    }
    await expectLater(writeWith((tx) => tx.execute('SELECT 1', [1])), throwsArgumentError);
    expect(values(), isEmpty);
    await writeWith((tx) => tx.execute('INSERT INTO x_t(v) VALUES (?2 || ?1)', ['b', 'a']));
    // ?NNN with leading zeros is parameter NNN, as SQLite reads it
    await writeWith((tx) => tx.execute('INSERT INTO x_t(v) VALUES (?01)', ['c']));
    await writeWith((tx) => tx.execute('INSERT INTO x_t(v) VALUES (?002 || ?1 || ?02)', ['d', 'e']));
    // a double-quoted string, as SQLite's default build reads it
    await writeWith((tx) => tx.execute('INSERT INTO x_t(v) VALUES ("f")'));
    expect(values(), ['ab', 'c', 'ede', 'f']);
  });

  /// Whether [sql] with [parameters] is refused: an [ArgumentError] that
  /// fails the write even if the callback catches it, and nothing written.
  Future<void> expectRefused(String sql, [List<Object?> parameters = const []]) async {
    final head = c.node(f).head;
    final before = values();
    await expectLater(
      writeWith((tx) {
        try {
          tx.execute(sql, parameters);
        } on ArgumentError {
          // caught, and the write fails all the same
        }
      }),
      throwsArgumentError,
      reason: sql,
    );
    expect(c.node(f).head, head, reason: sql);
    expect(values(), before, reason: sql);
  }

  test('white space in front as SQLite reads it: a vertical tab only inside a run', () async {
    for (final sql in [
      '\vSELECT 1',
      '\v INSERT INTO x_t(v) VALUES (1)',
      ' \vEXPLAIN SELECT 1',
      ' \vVACUUM',
      '\t\v\vPRAGMA query_only = 1',
      '/* a */\vSELECT 1',
      ' \v; SELECT 1',
    ]) {
      await expectRefused(sql);
    }
    for (final sql in [
      " \vINSERT INTO x_t(v) VALUES ('a')",
      "\n\v\v\f INSERT INTO x_t(v) VALUES ('b')",
      "/* a */ \v-- b\n\r\vINSERT INTO x_t(v) VALUES ('c')",
      ' \vSELECT 1',
    ]) {
      await writeWith((tx) => tx.execute(sql));
    }
    expect(values(), ['a', 'b', 'c']);
  });

  test('parameters are positional only', () async {
    for (final sql in [
      'INSERT INTO x_t(v) VALUES (:a)',
      'INSERT INTO x_t(v) VALUES (@a)',
      r'INSERT INTO x_t(v) VALUES ($a)',
      r'INSERT INTO x_t(v) VALUES ($a(x))',
      r'INSERT INTO x_t(v) VALUES ($a::b)',
      'INSERT INTO x_t(v) VALUES (#a)',
      'INSERT INTO x_t(v) VALUES (/* ? */ :a)',
      "INSERT INTO x_t(v) VALUES (':' || :a)",
    ]) {
      await expectRefused(sql, ['x']);
    }
    await expectRefused('INSERT INTO x_t(v) VALUES (?1 || :a)', ['x', 'y']);
    // a value that cannot be bound
    await expectRefused('INSERT INTO x_t(v) VALUES (?)', [DateTime(2000)]);
    await expectRefused('INSERT INTO x_t(v) VALUES (?)', [BigInt.two.pow(64)]);
    await expectRefused('INSERT INTO x_t(v) VALUES (?)', ['a\uD800b']);
    // `:`, `@`, `#` and `$` in literals, quoted names and comments, and `$`
    // inside a name, are no parameters
    await writeWith((tx) {
      tx
        ..execute(r"INSERT INTO x_t(v) VALUES (':a @b $c #d' || ?) -- :e", ['!'])
        ..execute(r'SELECT 1 AS a$b, 2 AS "$c", 3 AS [:d], 4 AS `@e` /* $f */')
        ..execute('INSERT INTO x_t(v) VALUES (?1 || ?2)', ['?', '2']);
    });
    expect(values(), [r':a @b $c #d!', '?2']);
  });

  test('a rolled back transaction fails the write with its error', () async {
    await writeWith((tx) => tx.execute("INSERT INTO x_t(v) VALUES ('dup')"));
    final head = c.node(f).head;
    SqliteException? caught;
    await expectLater(
      writeWith((tx) {
        try {
          tx.execute("INSERT OR ROLLBACK INTO x_t(v) VALUES ('dup')");
        } on SqliteException catch (e) {
          caught = e;
        }
      }),
      throwsA(predicate((e) => identical(e, caught) && caught!.extendedResultCode == 2067)),
    );
    expect(c.node(f).head, head);
    expect(values(), ['dup']);
    // and the same through write and createFile
    void rollBack(AmqhoraWriteTransaction tx) {
      try {
        tx.execute("INSERT OR ROLLBACK INTO x_t(v) VALUES ('dup')");
      } on SqliteException {
        // caught, and the write fails all the same
      }
    }

    expect(() => c.write(f, [1], transaction: rollBack), throwsA(isA<SqliteException>()));
    expect(() => c.createFile('b', content: [1], transaction: rollBack), throwsA(isA<SqliteException>()));
    expect(c.node(f).head, head);
    expect([for (final n in c.children(NodeId.root)) n.name], ['a']);
    await writeWith((tx) => tx.execute("INSERT INTO x_t(v) VALUES ('next')"));
    expect(values(), ['dup', 'next']);
  });

  test('a rolled back transaction ends the write', () async {
    await writeWith((tx) => tx.execute("INSERT INTO x_t(v) VALUES ('dup')"));
    final head = c.node(f).head;
    Object? swallowed;
    await expectLater(
      writeWith((tx) {
        // SQLite rolls back the whole transaction, with the version in it
        expect(() => tx.execute("INSERT OR ROLLBACK INTO x_t(v) VALUES ('dup')"), throwsA(isA<SqliteException>()));
        // what runs next must not commit on its own
        try {
          tx.execute("INSERT INTO x_t(v) VALUES ('alone')");
        } catch (e) {
          swallowed = e;
        }
        expect(() => tx.setKeepCopies(f, 5), throwsArgumentError);
      }),
      // the write fails with the first error, not a later refusal
      throwsA(isA<SqliteException>()),
    );
    expect(swallowed, isA<ArgumentError>());
    expect(c.node(f).keepCopies, isNot(5));
    expect(c.node(f).head, head);
    expect(values(), ['dup']);
  });

  // The guard reads SQLite's compiled programs, whose opcodes are SQLite
  // internals; before its first statement it checks with probe statements
  // that it reads this SQLite's programs right.
  test('the guard\'s probes pass on the SQLite of this run', () {
    expect(guardProbeNamesForTesting, isNotEmpty);
    expect(guardSelfTestForTesting(), isNull);
  });

  test('a probe the guard misreads refuses every statement', () async {
    addTearDown(guardSelfTestForTesting);
    for (final name in guardProbeNamesForTesting) {
      expect(guardSelfTestForTesting(invert: name), allOf(contains(name), contains('self-test')), reason: name);
    }
    final probe = guardProbeNamesForTesting.last;
    expect(guardSelfTestForTesting(invert: probe), isNotNull);
    final head = c.node(f).head;
    await expectLater(
      writeWith((tx) => tx.execute("INSERT INTO x_t(v) VALUES ('new')")),
      throwsA(isA<ArgumentError>().having((e) => e.message, 'message', contains(probe))),
    );
    expect(c.node(f).head, head, reason: 'the write changes nothing');
    expect(values(), isEmpty);
    expect(guardSelfTestForTesting(), isNull);
    await writeWith((tx) => tx.execute("INSERT INTO x_t(v) VALUES ('new')"));
    expect(values(), ['new']);
  });
}
