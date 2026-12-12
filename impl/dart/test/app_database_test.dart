import 'dart:io';

import 'package:amqhora/amqhora.dart';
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
