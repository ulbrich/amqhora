import 'dart:io';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/src/testing.dart' show connectionForTesting;
import 'package:sqlite3/common.dart' show CommonDatabase;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// The app's own database on a container's file, and leaving WAL on close
/// (rule R6).
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('amqhora_test_'));
  tearDown(() => dir.deleteSync(recursive: true));

  Object? single(Database db, String sql) => db.select(sql).first.columnAt(0);

  test('the app database shares the file', () {
    final path = '${dir.path}/site.amqhora';
    final c = createContainer(path);
    final db = c.openAppDatabase();
    addTearDown(db.close);
    expect(single(db, 'PRAGMA foreign_keys'), 1);
    expect(single(db, 'PRAGMA busy_timeout'), 5000);
    expect(single(db, 'SELECT "a double-quoted string"'), 'a double-quoted string', reason: "SQLite's default");
    db.execute('''CREATE TABLE x_acme_uploads (
                    node_id BLOB PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE,
                    owner   TEXT NOT NULL
                  ) STRICT''');
    final file = c.createFile('report.pdf');
    db.execute('INSERT INTO x_acme_uploads VALUES (?, ?)', [file.bytes, 'jane']);
    c.close();

    // the app's table passes the schema check; purging the file takes its row
    final c2 = openContainer(path);
    c2.trash.delete(file);
    c2.trash.purge(file);
    c2.close();
    expect(single(db, 'SELECT count(*) FROM x_acme_uploads'), 0);
  });

  test('a read-only container gives a read-only database', () {
    final path = '${dir.path}/ro.amqhora';
    createContainer(path).close();
    final c = openContainer(path, readOnly: true);
    final db = c.openAppDatabase();
    addTearDown(() {
      db.close();
      c.close();
    });
    expect(() => db.execute('CREATE TABLE x_acme_t (a INTEGER)'), throwsA(isA<SqliteException>()));
  });

  test('the app database needs a file', () {
    final c = AmqhoraContainer.create(sqlite3.openInMemory(), ownsDatabase: true);
    expect(c.openAppDatabase, throwsStateError);
    c.close();
    expect(c.openAppDatabase, throwsA(isA<ContainerClosedException>()));
  });

  test('AmqhoraIsolate opens the app database on the calling isolate', () async {
    final path = '${dir.path}/iso.amqhora';
    final c = await AmqhoraIsolate.create(path);
    final db = await c.openAppDatabase();
    expect(single(db, 'PRAGMA foreign_keys'), 1);
    db.close();
    await c.close();
  });

  // An app database opened in WAL mode holds the WAL from the start: a
  // container that closes before the app's SQL ran leaves the file in WAL mode
  // (R6 switches back only for the last connection), and the last close
  // switches it back.
  test('app database in WAL mode keeps it until it closes', () async {
    String fileMode(String path) {
      final probe = sqlite3.open(path);
      try {
        return single(probe, 'PRAGMA journal_mode') as String;
      } finally {
        probe.close();
      }
    }

    final path = '${dir.path}/fresh-wal.amqhora';
    final c = createContainer(path);
    final db = c.openAppDatabase(wal: true);
    expect(fileMode(path), 'wal');
    c.close();
    expect(fileMode(path), 'wal');
    db.close();
    openContainer(path).close();
    expect(fileMode(path), 'delete');

    final i = await AmqhoraIsolate.open(path);
    final db2 = await i.openAppDatabase(wal: true);
    await i.close();
    expect(fileMode(path), 'wal');
    db2.close();
    openContainer(path).close();
    expect(fileMode(path), 'delete');
  });

  // fullfsync is a flag of the connection, so it reads back on every
  // platform, also where SQLite ignores it (not macOS or iOS)
  test('full sync reaches the library connection and the app database', () async {
    List<Object?> flags(CommonDatabase db) => [
      db.select('PRAGMA fullfsync').first.columnAt(0),
      db.select('PRAGMA checkpoint_fullfsync').first.columnAt(0),
    ];
    for (final on in [true, false]) {
      final path = '${dir.path}/sync-$on.amqhora';
      final c = createContainer(path, fullSync: on);
      expect(flags(connectionForTesting(c)), [on ? 1 : 0, on ? 1 : 0], reason: 'create, $on');
      final app = c.openAppDatabase();
      expect(flags(app), [on ? 1 : 0, on ? 1 : 0], reason: 'app database, $on');
      app.close();
      c.close();

      final o = openContainer(path, fullSync: on);
      expect(flags(connectionForTesting(o)), [on ? 1 : 0, on ? 1 : 0], reason: 'open, $on');
      o.close();

      final db = sqlite3.open(path);
      final d = AmqhoraContainer.open(db, fullSync: on, ownsDatabase: true);
      expect(flags(db), [on ? 1 : 0, on ? 1 : 0], reason: 'open a database, $on');
      d.close();

      final i = await AmqhoraIsolate.open(path, fullSync: on);
      final fromIsolate = await i.openAppDatabase();
      expect(flags(fromIsolate), [on ? 1 : 0, on ? 1 : 0], reason: 'isolate, $on');
      fromIsolate.close();
      await i.close();
    }
    final memory = sqlite3.openInMemory();
    AmqhoraContainer.create(memory, fullSync: true, ownsDatabase: true);
    expect(flags(memory), [1, 1]);
    memory.close();
  });

  test('close leaves WAL when it is the last', () {
    final path = '${dir.path}/wal.amqhora';
    final c = createContainer(path);
    final db = c.openAppDatabase();
    expect(single(db, 'PRAGMA journal_mode = WAL'), 'wal');
    c.createFile('a.txt');

    // another connection still has the file: closing leaves it as it is
    c.close();
    expect(single(db, 'PRAGMA journal_mode'), 'wal');
    db.close();

    // the last one to close switches back
    openContainer(path).close();
    final probe = sqlite3.open(path);
    expect(single(probe, 'PRAGMA journal_mode'), 'delete');
    probe.close();
    expect(File('$path-wal').existsSync(), isFalse);
  });
}
