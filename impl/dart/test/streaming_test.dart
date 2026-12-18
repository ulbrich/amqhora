import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:amqhora/src/testing.dart' show connectionForTesting;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Matcher throwsAmqhora(AmqhoraErrorCode code) => throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', code));

/// The content reader ([AmqhoraContainer.openReader]) and streamed writes
/// that commit the app's rows with the version.
void main() {
  late Directory dir;
  late String path;
  late AmqhoraContainer c;
  final text = Uint8List.fromList(utf8.encode('0123456789abcdefghij!')); // 21 bytes, 6 chunks of 4

  setUp(() {
    dir = Directory.systemTemp.createTempSync('amqhora_test_');
    path = p.join(dir.path, 's.amqhora');
    c = createContainerForTesting(path, chunkSize: 4, argon2MemoryKiB: 8, argon2Passes: 1);
  });
  tearDown(() {
    c.close();
    dir.deleteSync(recursive: true);
  });

  void raw(String sql) {
    final db = sqlite3.open(path);
    db.execute(sql);
    db.close();
  }

  List<String> chunks(AmqhoraContentReader r) {
    final out = <String>[];
    for (Uint8List? part; (part = r.nextChunk()) != null;) {
      expect(part, isNotEmpty, reason: 'an empty part');
      out.add(latin1.decode(part!));
    }
    return out;
  }

  group('content reader', () {
    test('nextChunk gives the chunks within the range', () {
      final f = c.createFile('a');
      c.write(f, text, mediaType: 'text/plain');
      var r = c.openReader(f);
      expect(r.contentSize, 21);
      final parts = chunks(r);
      expect(parts.map((s) => s.length), [4, 4, 4, 4, 4, 1]);
      expect(parts.join(), latin1.decode(text));
      expect(r.nextChunk(), isNull, reason: 'the end again');
      expect(chunks(c.openReader(f, start: 3, end: 9)), ['3', '4567', '8']);
      expect(() => c.openReader(f, start: 22), throwsRangeError);
      expect(() => c.openReader(f, start: 4, end: 3), throwsRangeError);
      expect(chunks(c.openReader(c.createFile('empty'))), isEmpty);
      // mixed with readInto: what is left of the chunk, then the next
      r = c.openReader(f);
      final two = Uint8List(2);
      expect(r.readInto(two), 2);
      expect(latin1.decode(two), '01');
      expect(latin1.decode(r.nextChunk()!), '23');
      expect(latin1.decode(r.nextChunk()!), '4567');
      final rest = Uint8List(64);
      var n = 0;
      for (int got; (got = r.readInto(rest, n)) > 0;) {
        n += got;
      }
      expect(latin1.decode(rest.sublist(0, n)), '89abcdefghij!');
      // the hash check at the end, and the same error after it
      raw("UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0");
      r = c.openReader(f);
      expect(() => chunks(r), throwsAmqhora(AmqhoraErrorCode.corrupt));
      expect(r.nextChunk, throwsAmqhora(AmqhoraErrorCode.corrupt));
      expect(() => r.readInto(Uint8List(1)), throwsAmqhora(AmqhoraErrorCode.corrupt));
    });

    test('the reader notices content that went', () {
      final f = c.createFile('a', content: text, mediaType: 'text/plain');
      final r = c.openReader(f);
      r.nextChunk();
      c.encryption.addPassword('pw');
      c.encryption.seal(f);
      expect(r.nextChunk, throwsA(isA<ContentChangedException>()));
      expect(r.nextChunk, throwsA(isA<ContentChangedException>()));
    });

    test('takeCheck moves the hash check to the caller', () {
      final f = c.createFile('a');
      c.write(f, text, mediaType: 'text/plain');
      var r = c.openReader(f);
      var check = r.takeCheck()!;
      expect(r.takeCheck(), isNull, reason: 'taken once');
      for (final part in chunks(r)) {
        check.update(latin1.encode(part));
      }
      check.finish();
      // only before the first read, and only for the whole content
      r = c.openReader(f);
      r.nextChunk();
      expect(r.takeCheck(), isNull, reason: 'after a read');
      expect(c.openReader(f, start: 0, end: 4).takeCheck(), isNull, reason: 'a range');
      final empty = c.createFile('empty');
      expect(c.openReader(empty).takeCheck(), isNull, reason: 'no content');
      // too little, or other bytes, is CORRUPT
      r = c.openReader(f);
      check = r.takeCheck()!;
      check.update(text.sublist(0, 20));
      expect(check.finish, throwsAmqhora(AmqhoraErrorCode.corrupt));
      // damaged content: the reader no longer notices, the check does
      raw("UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0");
      r = c.openReader(f);
      check = r.takeCheck()!;
      for (final part in chunks(r)) {
        check.update(latin1.encode(part));
      }
      expect(check.finish, throwsAmqhora(AmqhoraErrorCode.corrupt));
    });

    test('takeCheck of sealed content', () {
      c.encryption.addPassword('pw');
      final f = c.createFile('a');
      c.write(f, text, mediaType: 'text/plain', sealing: Sealing.sealed);
      final r = c.openReader(f);
      final check = r.takeCheck()!;
      final parts = chunks(r);
      expect(parts.join(), latin1.decode(text));
      for (final part in parts) {
        check.update(latin1.encode(part));
      }
      check.finish();
      c.encryption.lock();
      expect(() => c.openReader(f), throwsAmqhora(AmqhoraErrorCode.locked));
    });
  });

  group('writes with the app rows', () {
    test('the transaction callback commits app rows with the version', () async {
      final app = c.openAppDatabase();
      addTearDown(app.close);
      app.execute(
        'CREATE TABLE x_test_tags (version_id BLOB PRIMARY KEY REFERENCES versions(id) ON DELETE CASCADE, tag TEXT)',
      );
      List<String> tags() => [
        for (final r in app.select('SELECT tag FROM x_test_tags ORDER BY tag')) r['tag'] as String,
      ];

      late VersionId v;
      final f = await c.createFileFrom(
        'a',
        Stream.value(text),
        mediaType: 'text/plain',
        transaction: (tx) {
          tx.setKeepCopies(tx.file, null);
          tx.execute("INSERT INTO x_test_tags VALUES (?, 'first')", [tx.version.bytes]);
          v = tx.version;
        },
      );
      expect(c.node(f).head, v);
      expect(c.node(f).keepCopies, isNull);
      var n = 0;
      final v2 = await c.writeFrom(
        f,
        Stream.value(utf8.encode('more')),
        mediaType: 'text/plain',
        transaction: (tx) => n = tx.execute("INSERT INTO x_test_tags VALUES (?, 'second')", [tx.version.bytes]),
      );
      expect((c.node(f).head, n), (v2, 1));
      expect(tags(), ['first', 'second']);
      // also with bytes, and in a new file's first version
      final g = c.createFile(
        'g',
        content: utf8.encode('new'),
        transaction: (tx) => tx.execute("INSERT INTO x_test_tags VALUES (?, 'new file')", [tx.version.bytes]),
      );
      final v3 = c.write(
        g,
        utf8.encode('bytes'),
        transaction: (tx) => tx.execute("INSERT INTO x_test_tags VALUES (?, 'bytes')", [tx.version.bytes]),
      );
      expect(c.version(v3).mediaType, 'application/octet-stream');
      expect(tags(), ['bytes', 'first', 'new file', 'second']);
      expect(() => c.write(g, [1], transaction: (tx) => throw ArgumentError('no')), throwsArgumentError);
      expect(c.node(g).head, v3);
      c.trash.delete(g);
      c.trash.empty();
      expect(tags(), ['first', 'second']);

      // an exception in the callback rolls the version back too
      AmqhoraWriteTransaction? kept;
      await expectLater(
        c.writeFrom(
          f,
          Stream.value(utf8.encode('gone')),
          mediaType: 'text/plain',
          transaction: (tx) {
            kept = tx;
            tx.execute("INSERT INTO x_test_tags VALUES (?, 'third')", [tx.version.bytes]);
            throw ArgumentError('no');
          },
        ),
        throwsArgumentError,
      );
      expect(c.node(f).head, v2);
      expect(tags(), ['first', 'second']);
      // the transaction is over once the callback returns
      expect(() => kept!.execute('SELECT 1'), throwsStateError);

      // a callback that returns a Future would run outside the transaction
      await expectLater(
        c.writeFrom(f, Stream.value(utf8.encode('x')), mediaType: 'text/plain', transaction: (tx) async {}),
        throwsArgumentError,
      );
      expect(c.node(f).head, v2);

      // the checks of setKeepCopies, and only the app's tables
      final other = c.createFolder('folder');
      await expectLater(
        c.writeFrom(f, Stream.value([1]), mediaType: 'text/plain', transaction: (tx) => tx.setKeepCopies(other, null)),
        throwsAmqhora(AmqhoraErrorCode.notAFile),
      );
      for (final sql in [
        "UPDATE nodes SET name = 'b'",
        'DELETE FROM versions',
        "INSERT INTO container_properties VALUES ('k', 'v')",
        'CREATE TABLE x_test_more (a)',
        'DROP TABLE x_test_tags',
        'PRAGMA foreign_keys = OFF',
        'PRAGMA ignore_check_constraints = ON',
        'SAVEPOINT s',
        'COMMIT',
        "ATTACH ':memory:' AS other",
        "WITH t AS (SELECT 1) UPDATE nodes SET name = 'b'",
        "/* a comment */ DELETE FROM meta",
        "INSERT INTO x_test_tags VALUES (x'00', 'a'); DELETE FROM versions",
        'DELETE FROM temp.sqlite_master',
      ]) {
        await expectLater(
          c.writeFrom(f, Stream.value([1]), mediaType: 'text/plain', transaction: (tx) => tx.execute(sql)),
          throwsArgumentError,
          reason: sql,
        );
      }
      expect(c.node(f).head, v2);
      expect(c.node(f).name, 'a');
      expect(c.versions(f), hasLength(2));
      expect(connectionFlags(c), (foreignKeys: 1, ignoreChecks: 0));

      // reading any table, and the library's own statements afterwards
      var changed = 0;
      await c.writeFrom(
        f,
        Stream.value(utf8.encode('y')),
        mediaType: 'text/plain',
        transaction: (tx) => changed = tx.execute(
          "UPDATE x_test_tags SET tag = tag || '!' WHERE version_id IN (SELECT id FROM versions)",
        ),
      );
      expect(changed, 2);
      c.rename(f, 'b');
    });

    test('AmqhoraIsolate runs the callback on the container\'s isolate', () async {
      c.openAppDatabase()
        ..execute('CREATE TABLE x_test_tags (version_id BLOB PRIMARY KEY, tag TEXT)')
        ..close();
      c.close();
      final i = await AmqhoraIsolate.open(path);
      final f = await i.createFileFrom(
        'a',
        Stream.value(text),
        mediaType: 'text/plain',
        transaction: (tx) => tx.execute("INSERT INTO x_test_tags VALUES (?, 'first')", [tx.version.bytes]),
      );
      final v = (await i.node(f)).head;
      final v2 = await i.writeFrom(
        f,
        Stream.value([1]),
        mediaType: 'text/plain',
        transaction: (tx) => tx.execute("INSERT INTO x_test_tags VALUES (?, 'second')", [tx.version.bytes]),
      );
      expect(v2, isNot(v));
      expect((await i.node(f)).head, v2);
      await expectLater(
        i.writeFrom(
          f,
          Stream.value([2]),
          mediaType: 'text/plain',
          transaction: (tx) => tx.execute('DELETE FROM nodes'),
        ),
        throwsArgumentError,
      );
      await i.close();
      c = openContainer(path);
      final app = c.openAppDatabase();
      expect(app.select('SELECT count(*) AS n FROM x_test_tags').first['n'], 2);
      app.close();
    });
  });
}

/// Settings of the container's connection that app SQL must not change.
({Object? foreignKeys, Object? ignoreChecks}) connectionFlags(AmqhoraContainer c) {
  final db = connectionForTesting(c);
  return (
    foreignKeys: db.select('PRAGMA foreign_keys').first.columnAt(0),
    ignoreChecks: db.select('PRAGMA ignore_check_constraints').first.columnAt(0),
  );
}
