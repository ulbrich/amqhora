// Untrusted input, transactions and concurrency: what a review found and
// what keeps it fixed.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:amqhora/src/connection.dart' show connectionLimit;
import 'package:amqhora/src/encryption.dart' show DataKey, openWith, sealContext, sealWith;
import 'package:amqhora/src/inflate.dart' show InflateBackend, availableInflateBackends;
import 'package:amqhora/src/testing.dart' show unlockDerivedForTesting, useInflateBackendForTesting;
import 'package:amqhora/src/safe_files.dart';
import 'package:amqhora/src/zip.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Matcher throwsAmqhora(AmqhoraErrorCode code) => throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', code));

extension on Stream<List<int>> {
  /// This stream, calling [f] when it is listened to.
  Stream<List<int>> doOnListen(void Function() f) {
    late StreamController<List<int>> out;
    out = StreamController(
      onListen: () {
        f();
        out.addStream(this).whenComplete(out.close);
      },
    );
    return out.stream;
  }
}

Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  late Directory dir;
  String at(String name) => p.join(dir.path, name);

  setUp(() => dir = Directory.systemTemp.createTempSync('amqhora_hardening_'));
  tearDown(() => dir.deleteSync(recursive: true));

  AmqhoraContainer create(String name, {int chunkSize = 4, RandomSource? random, IdSource? ids}) =>
      createContainerForTesting(
        at(name),
        chunkSize: chunkSize,
        argon2MemoryKiB: 8,
        argon2Passes: 1,
        random: random,
        ids: ids,
      );

  /// A container on a database the test can also use directly.
  (Database, AmqhoraContainer) openWithDb(String name) {
    final db = sqlite3.open(at(name));
    return (db, openContainerOnDatabaseForTesting(db, ownsDatabase: true, argon2MemoryKiB: 8, argon2Passes: 1));
  }

  group('archives (zip bombs, sqlar)', () {
    /// A ZIP with one entry of [size] zero bytes whose declared size is [declared].
    String bomb(String name, int size, {required int declared}) {
      final path = at(name);
      (ZipWriter(path)..add(ZipEntry('zeros', 1704067200000, Uint8List(size)))).close();
      final data = File(path).readAsBytesSync();
      final view = ByteData.sublistView(data);
      for (var i = 0; i + 4 <= data.length; i++) {
        switch (view.getUint32(i, Endian.little)) {
          case 0x04034b50:
            view.setUint32(i + 22, declared, Endian.little);
          case 0x02014b50:
            view.setUint32(i + 24, declared, Endian.little);
        }
      }
      File(path).writeAsBytesSync(data);
      return path;
    }

    test('inflating stops as soon as the output exceeds the declared size', () {
      final compressed = ZLibCodec(raw: true).encode(Uint8List(16 << 20));
      var seen = 0;
      expect(() {
        for (final piece in inflate([compressed], raw: true, size: 1000)) {
          seen += piece.length;
        }
      }, throwsA(isA<DamagedArchiveException>()));
      expect(seen, lessThanOrEqualTo(1000));
      expect(
        () => inflate([compressed], raw: true, size: (16 << 20) + 1).toList(),
        throwsA(isA<DamagedArchiveException>()),
      );
      expect(inflate([compressed], raw: true, size: 16 << 20).fold(0, (n, p) => n + p.length), 16 << 20);
    });

    test('a ZIP entry larger than it claims is refused without filling memory', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      final path = bomb('bomb.zip', 32 << 20, declared: 1000);
      expect(() => c.exchange.importFrom(path, format: AmqhoraArchive.zip), throwsA(isA<DamagedArchiveException>()));
      expect(c.children(NodeId.root), isEmpty);
    });

    test('a ZIP entry whose data lies outside the file is refused before reading', () {
      final path = at('lie.zip');
      (ZipWriter(path)..add(ZipEntry('a', 1704067200000, bytes('hello hello hello')))).close();
      final data = File(path).readAsBytesSync();
      final view = ByteData.sublistView(data);
      for (var i = 0; i + 4 <= data.length; i++) {
        if (view.getUint32(i, Endian.little) == 0x02014b50) view.setUint32(i + 20, 0xf0000000, Endian.little);
      }
      File(path).writeAsBytesSync(data);
      final zip = ZipReader(path);
      addTearDown(zip.close);
      expect(zip.check, throwsA(isA<DamagedArchiveException>()));
    });

    test('names without the UTF-8 flag are UTF-8 if valid, else Latin-1', () {
      // a ZIP with the names 'café.txt' (UTF-8) and a lone 0xe9 (Latin-1 é),
      // the flag cleared
      (ZipWriter(at('names.zip'))
            ..add(ZipEntry('café.txt', 1704067200000, bytes('x')))
            ..add(ZipEntry('Q', 1704067200000, bytes('y'))))
          .close();
      final raw = File(at('names.zip')).readAsBytesSync();
      final data = ByteData.sublistView(raw);
      for (var i = 0; i + 4 <= raw.length; i++) {
        final (flags, name) = switch (data.getUint32(i, Endian.little)) {
          0x04034b50 => (i + 6, i + 30),
          0x02014b50 => (i + 8, i + 46),
          _ => (-1, -1),
        };
        if (flags < 0) continue;
        data.setUint16(flags, data.getUint16(flags, Endian.little) & ~0x800, Endian.little);
        if (raw[name] == 0x51) raw[name] = 0xe9;
      }
      File(at('names.zip')).writeAsBytesSync(raw);
      final c = create('names.amqhora');
      addTearDown(c.close);
      expect(c.exchange.importFrom(at('names.zip'), format: AmqhoraArchive.zip), 2);
      expect(() => c.nodeAt('café.txt'), returnsNormally);
      expect(() => c.nodeAt('é'), returnsNormally);
    });

    test('a ZIP with data in front or a second end record is damaged', () {
      final c = create('layout.amqhora');
      addTearDown(c.close);
      (ZipWriter(at('ok.zip'))..add(ZipEntry('a.txt', 1704067200000, bytes('x')))).close();
      final good = File(at('ok.zip')).readAsBytesSync();
      File(at('front.zip')).writeAsBytesSync([...List.filled(100, 0), ...good]);
      expect(
        () => c.exchange.importFrom(at('front.zip'), format: AmqhoraArchive.zip),
        throwsA(isA<DamagedArchiveException>()),
      );
      // a comment that does not reach the end of the file
      final short = Uint8List.fromList(good)..[good.length - 2] = 5;
      File(at('comment.zip')).writeAsBytesSync(short);
      expect(
        () => c.exchange.importFrom(at('comment.zip'), format: AmqhoraArchive.zip),
        throwsA(isA<DamagedArchiveException>()),
      );
      expect(c.children(NodeId.root), isEmpty);
    });

    test('large entries import chunk by chunk and read back', () {
      final c = create('c.amqhora', chunkSize: 1 << 16);
      addTearDown(c.close);
      final content = Uint8List.fromList(List.generate(300000, (i) => (i * 31) % 251));
      (ZipWriter(at('big.zip'))..add(ZipEntry('d/big.bin', 1704067200000, content))).close();
      expect(c.exchange.importFrom(at('big.zip'), format: AmqhoraArchive.zip), 1);
      expect(c.read(c.nodeAt('d/big.bin').id), content);
      _writeFolder(at('src'), {'x/y.txt': 'from a folder'});
      expect(c.exchange.importFrom(at('src'), format: AmqhoraArchive.folder), 1);
      expect(utf8.decode(c.read(c.nodeAt('x/y.txt').id)!), 'from a folder');
    });

    Database sqlar(String name) {
      final db = sqlite3.open(at(name));
      db.execute('CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)');
      return db;
    }

    test('an sqlar row larger than it claims is refused', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      sqlar('bomb.sqlar')
        ..execute('INSERT INTO sqlar VALUES (?, ?, ?, ?, ?)', [
          'zeros',
          0x81a4,
          0,
          1000,
          ZLibCodec().encode(Uint8List(32 << 20)),
        ])
        ..close();
      expect(
        () => c.exchange.importFrom(at('bomb.sqlar'), format: AmqhoraArchive.sqlar),
        throwsA(isA<DamagedArchiveException>()),
      );
      expect(c.children(NodeId.root), isEmpty);
    });

    test('an sqlar that is a view or holds values of the wrong type is refused', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      final view = sqlite3.open(at('view.sqlar'))
        ..execute("CREATE VIEW sqlar AS SELECT 'a' AS name, 33188 AS mode, 0 AS mtime, 1 AS sz, x'41' AS data");
      view.close();
      expect(
        () => c.exchange.importFrom(at('view.sqlar'), format: AmqhoraArchive.sqlar),
        throwsA(isA<DamagedArchiveException>()),
      );
      for (final (i, row) in [
        ['a', 'not a mode', 0, 1, Uint8List(1)],
        [Uint8List(1), 0x81a4, 0, 1, Uint8List(1)],
        ['a', 0x81a4, 'noon', 1, Uint8List(1)],
        ['a', 0x81a4, 0, 'one', Uint8List(1)],
        ['a', 0x81a4, 0, 1, 'text, not a blob'],
        ['a', 0x81a4, 0, -1, Uint8List(0)],
        ['a', 0x81a4, 1 << 60, 1, Uint8List(1)],
      ].indexed) {
        final name = 'bad$i.sqlar';
        sqlar(name)
          ..execute('INSERT INTO sqlar VALUES (?, ?, ?, ?, ?)', row)
          ..close();
        expect(
          () => c.exchange.importFrom(at(name), format: AmqhoraArchive.sqlar),
          throwsA(isA<DamagedArchiveException>()),
          reason: '$row',
        );
      }
      expect(c.children(NodeId.root), isEmpty);
    });

    // Each entry gets its own row's data, found by rowid, or by the exact name
    // in a table without rowid. A column named rowid does not get in the way.
    test('an sqlar whose names compare without case gives each entry its own data', () {
      for (final (k, table) in [
        'CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB)',
        'CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, rowid INT, oid INT)',
        'CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, '
            'rowid INT, oid INT, _rowid_ INT)',
        'CREATE TABLE sqlar(name TEXT COLLATE NOCASE, mode INT, mtime INT, sz INT, data BLOB, '
            'k INTEGER PRIMARY KEY) WITHOUT ROWID',
      ].indexed) {
        final c = create('c$k.amqhora');
        addTearDown(c.close);
        final db = sqlite3.open(at('nocase$k.sqlar'))..execute(table);
        final without = table.contains('WITHOUT ROWID');
        for (final (n, (name, data)) in [('a.txt', 'lower'), ('A.TXT', 'UPPER'), ('A.txt', 'mixed')].indexed) {
          db.execute(
            'INSERT INTO sqlar (name, mode, mtime, sz, data${without ? ', k' : ''}) '
            'VALUES (?, 33188, 0, 5, ?${without ? ', ?' : ''})',
            [name, bytes(data), if (without) n],
          );
        }
        // columns named like the rowid hold what would mislead
        try {
          db.execute('UPDATE sqlar SET rowid = 1, oid = 1');
        } on SqliteException {
          // no such columns
        }
        db.close();
        expect(c.exchange.importFrom(at('nocase$k.sqlar'), format: AmqhoraArchive.sqlar), 3, reason: table);
        for (final (name, data) in [('a.txt', 'lower'), ('A.TXT', 'UPPER'), ('A.txt', 'mixed')]) {
          expect(utf8.decode(c.read(c.nodeAt(name).id)!), data, reason: '$table: $name');
        }
      }
      // two rows with one name in a table without rowid: a damaged archive
      final c = create('twice.amqhora');
      addTearDown(c.close);
      sqlite3.open(at('twice.sqlar'))
        ..execute(
          'CREATE TABLE sqlar(name TEXT, mode INT, mtime INT, sz INT, data BLOB, k INTEGER PRIMARY KEY) WITHOUT ROWID',
        )
        ..execute("INSERT INTO sqlar VALUES ('a', 33188, 0, 1, x'41', 1), ('a', 33188, 0, 1, x'42', 2)")
        ..close();
      expect(
        () => c.exchange.importFrom(at('twice.sqlar'), format: AmqhoraArchive.sqlar),
        throwsA(isA<DamagedArchiveException>()),
      );
      expect(c.children(NodeId.root), isEmpty);
    });

    test('an SQLite Archive that cannot be read fails as a ZIP file does', () {
      final c = create('unreadable.amqhora');
      addTearDown(c.close);
      final locked = File(at('locked'))..writeAsStringSync('x');
      Process.runSync('chmod', ['000', locked.path]);
      addTearDown(() => Process.runSync('chmod', ['600', locked.path]));
      Directory(at('folder')).createSync();
      File(at('text')).writeAsStringSync('not a database' * 100);
      for (final name in [
        // root reads a file without permission
        if (Process.runSync('id', ['-u']).stdout.toString().trim() != '0') 'locked',
        'folder',
        'missing',
      ]) {
        Object? zip, sqlar;
        try {
          c.exchange.importFrom(at(name), format: AmqhoraArchive.zip);
        } catch (e) {
          zip = e;
        }
        try {
          c.exchange.importFrom(at(name), format: AmqhoraArchive.sqlar);
        } catch (e) {
          sqlar = e;
        }
        expect(zip, isA<FileSystemException>(), reason: name);
        expect(sqlar.runtimeType, zip.runtimeType, reason: name);
        expect((sqlar as FileSystemException).osError?.errorCode, (zip as FileSystemException).osError?.errorCode);
        expect(sqlar.path, at(name), reason: name);
      }
      // a file that can be read but is no database is damaged
      expect(
        () => c.exchange.importFrom(at('text'), format: AmqhoraArchive.sqlar),
        throwsA(isA<DamagedArchiveException>()),
      );
      expect(c.children(NodeId.root), isEmpty);
    }, testOn: 'linux || mac-os');
  });

  // Decision D9 (G5): thousands of levels give NESTED_TOO_DEEP, not a stack
  // overflow
  test('a path of 10,000 levels in a ZIP file or an SQLite Archive is NESTED_TOO_DEEP', () {
    final c = create('deep.amqhora');
    addTearDown(c.close);
    final path = List.filled(10000, 'd').join('/');
    (ZipWriter(at('deep.zip'))..add(ZipEntry('$path/f', 1704067200000, bytes('x')))).close();
    (ZipWriter(at('dirs.zip'))..add(ZipEntry('$path/', 1704067200000))).close();
    sqlite3.open(at('deep.sqlar'))
      ..execute('CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)')
      ..execute('INSERT INTO sqlar VALUES (?, 33188, 0, 1, ?)', ['$path/f', bytes('x')])
      ..close();
    for (final (name, format) in [
      ('deep.zip', AmqhoraArchive.zip),
      ('dirs.zip', AmqhoraArchive.zip),
      ('deep.sqlar', AmqhoraArchive.sqlar),
    ]) {
      expect(
        () => c.exchange.importFrom(at(name), format: format),
        throwsAmqhora(AmqhoraErrorCode.nestedTooDeep),
        reason: name,
      );
      expect(c.children(NodeId.root), isEmpty, reason: name);
    }
  });

  group('the data key and transactions', () {
    /// A closed container with a password whose kdf_params get the member
    /// "x" with the value of the SQL expression [member].
    String kdfContainer(String member) {
      create('k.amqhora')
        ..encryption.addPassword('pw')
        ..close();
      sqlite3.open(at('k.amqhora'))
        ..execute(
          "UPDATE encryption_keys SET kdf_params = substr(kdf_params, 1, length(kdf_params) - 1) || ', \"x\": ' || "
          "$member || '}' WHERE kdf = 'argon2id'",
        )
        ..close();
      return at('k.amqhora');
    }

    // Decision F6: as deep as SQLite's json_valid accepts
    test('an ignored member of kdf_params nested 1,000 levels deep does not keep the password from unlocking', () {
      for (final (open, close) in [('[', ']'), ('{"a":', '}')]) {
        final path = kdfContainer("'${open * 999}1${close * 999}'");
        final c = openContainerOnDatabaseForTesting(
          sqlite3.open(path),
          ownsDatabase: true,
          argon2MemoryKiB: 8,
          argon2Passes: 1,
        );
        c.encryption.unlock('pw');
        c.close();
        File(path).deleteSync();
      }
    });

    test('kdf_params that are not UTF-8 anywhere, also in an ignored member, are CORRUPT', () {
      final c = openContainerOnDatabaseForTesting(
        sqlite3.open(kdfContainer("CAST(x'22ff22' AS TEXT)")),
        ownsDatabase: true,
        argon2MemoryKiB: 8,
        argon2Passes: 1,
      );
      addTearDown(c.close);
      expect(() => c.encryption.unlock('pw'), throwsAmqhora(AmqhoraErrorCode.corrupt));
    });

    test('keys that change at every derivation: the third unlock runs under the lock and succeeds', () {
      final b = create('u.amqhora')..encryption.addPassword('pw');
      addTearDown(b.close);
      final c = AmqhoraContainer.open(sqlite3.open(at('u.amqhora')), ownsDatabase: true);
      addTearDown(c.close);
      var derived = 0;
      unlockDerivedForTesting = () {
        derived++;
        b.encryption.rekeyWithPassword('pw'); // another connection replaces the key every time
      };
      addTearDown(() => unlockDerivedForTesting = null);
      c.encryption.unlock('pw');
      expect(derived, 2, reason: 'two tries without the lock, then one with it');
      final f = b.createFile('f');
      b.write(f, bytes('secret'), mediaType: 'text/plain', sealing: Sealing.sealed);
      expect(c.read(f), bytes('secret'), reason: 'the key installed is the current one');
    });

    test('replacing or creating the data key inside a caller transaction is refused', () {
      create('k.amqhora').close();
      final (kdb, k) = openWithDb('k.amqhora');
      addTearDown(k.close);
      kdb.execute('BEGIN');
      expect(() => k.encryption.addPassword('first'), throwsStateError);
      kdb.execute('ROLLBACK');
      k.encryption.addPassword('pw');
      final f = k.createFile('f');
      k.write(f, bytes('secret'), mediaType: 'text/plain', sealing: Sealing.sealed);
      kdb.execute('BEGIN');
      k.encryption.addPassword('second'); // the data key stays: fine inside a transaction
      expect(() => k.encryption.rekeyWithPassword('new'), throwsStateError);
      kdb.execute('ROLLBACK');
      expect(utf8.decode(k.read(f)!), 'secret');
      k.encryption.lock();
      k.encryption.unlock('pw');
      expect(utf8.decode(k.read(f)!), 'secret');
    });

    test('a merge that would take the other copy\'s key inside a caller transaction is refused', () {
      final a = create('a.amqhora')..encryption.addPassword('pw');
      a.close();
      File(at('a.amqhora')).copySync(at('b.amqhora'));
      final (db, x) = openWithDb('a.amqhora');
      addTearDown(x.close);
      final y = openContainerForTesting(at('b.amqhora'), argon2MemoryKiB: 8, argon2Passes: 1)..encryption.unlock('pw');
      addTearDown(y.close);
      db.execute('BEGIN');
      expect(
        () => x.merge(y),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('inside a transaction'))),
      );
      db.execute('ROLLBACK');
      expect(x.encryption.isUnlocked, isFalse);
      x.merge(y);
      expect(x.encryption.isUnlocked, isTrue);
    });
  });

  group('Argon2id outside the write lock', () {
    test('add_password derives before taking the write lock, with the same random draws', () {
      final random = _WatchingRandom(at('k.amqhora'));
      final c = create('k.amqhora', random: random);
      addTearDown(c.close);
      c.encryption.addPassword('pw');
      // data key, key ID, salt (no write lock: Argon2id follows), nonce
      expect(random.draws, [(32, false), (16, false), (16, false), (24, true)]);
      random.draws.clear();
      c.encryption.addPassword('second', label: 'b');
      expect(random.draws, [(16, false), (24, true)]);
      random.draws.clear();
      c.encryption.addKey(Uint8List(32));
      expect(random.draws, [(24, true)]);
      expect(c.encryption.keys, hasLength(3));
      c.encryption.lock();
      c.encryption.unlock('second');
      c.encryption.unlock('pw');
    });

    test('a failing add_password draws nothing and reports its first error as before', () {
      final random = _WatchingRandom(at('k.amqhora'));
      final c = create('k.amqhora', random: random);
      addTearDown(c.close);
      expect(() => c.encryption.addPassword('pw', label: 'x' * 1025), throwsAmqhora(AmqhoraErrorCode.invalidText));
      expect(() => c.encryption.addPassword(''), throwsAmqhora(AmqhoraErrorCode.invalidKey));
      expect(random.draws, isEmpty);
      c.encryption.addPassword('pw');
      c.encryption.lock();
      random.draws.clear();
      expect(() => c.encryption.addPassword('more'), throwsAmqhora(AmqhoraErrorCode.locked));
      expect(random.draws, isEmpty);
      expect(c.encryption.keys, hasLength(1));
    });

    test('rekey derives before taking the write lock: data key, key ID, salt, nonce, then sealing again', () {
      final random = _WatchingRandom(at('k.amqhora'));
      final c = create('k.amqhora', random: random)..encryption.addPassword('pw');
      addTearDown(c.close);
      final f = c.createFile('f', sealedName: true);
      c.write(f, bytes('secret'), mediaType: 'text/plain', sealing: Sealing.sealed); // two chunks of 4 bytes
      random.draws.clear();
      c.encryption.rekeyWithPassword('new');
      expect(random.draws, [
        (32, false), (16, false), (16, false), // the new key and the salt
        (24, true), // the wrapping's nonce, after the checks, as in Go and Rust
        (24, true), (24, true), (24, true), // the name and the two chunks
      ]);
      c.encryption.lock();
      c.encryption.unlock('new');
      expect(utf8.decode(c.read(f)!), 'secret');
      random.draws.clear();
      c.encryption.rekeyWithKey(Uint8List(32));
      expect(random.draws.map((d) => d.$1), [32, 16, 24, 24, 24, 24]);
    });

    test('a rekey whose second checks fail draws no nonce, as in Go and Rust', () {
      final random = _WatchingRandom(at('k.amqhora'));
      final ids = _LastIds();
      final c = create('k.amqhora', random: random, ids: ids)..encryption.addPassword('pw');
      addTearDown(c.close);
      // while Argon2id runs, another connection takes the ID of the new password
      random.onDraw = () {
        if (random.draws.length != 3) return;
        final other = sqlite3.open(at('k.amqhora'));
        other.execute(
          "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) "
          "VALUES (?, zeroblob(16), 'folder', 'taken', 1, 1, 1)",
          [ids.last!.bytes],
        );
        other.close();
      };
      random.draws.clear();
      expect(() => c.encryption.rekeyWithPassword('new'), throwsAmqhora(AmqhoraErrorCode.idTaken));
      expect(random.draws.map((d) => d.$1), [32, 16, 16], reason: 'the new key and the salt');
      random.onDraw = null;
      c.encryption.lock();
      c.encryption.unlock('pw');
    });

    test('a failing rekey draws nothing and reports its first error as before', () {
      final random = _WatchingRandom(at('k.amqhora'));
      final c = create('k.amqhora', random: random);
      addTearDown(c.close);
      expect(() => c.encryption.rekeyWithPassword('new'), throwsAmqhora(AmqhoraErrorCode.notEncrypted));
      c.encryption.addPassword('pw');
      expect(() => c.encryption.rekeyWithPassword(''), throwsAmqhora(AmqhoraErrorCode.invalidKey));
      c.encryption.lock();
      random.draws.clear();
      expect(() => c.encryption.rekeyWithPassword('new'), throwsAmqhora(AmqhoraErrorCode.locked));
      expect(random.draws, isEmpty);
      c.encryption.unlock('pw');
      expect(c.encryption.keys, hasLength(1));
    });

    test('no value is sealed with a zero nonce after a source or a stream fails midway', () async {
      final random = _FailingRandom(), ids = _FailingIds();
      final c = create('z.amqhora', random: random, ids: ids)..encryption.addPassword('pw');
      addTearDown(c.close);
      final f = c.createFile('f', sealedName: true);
      c.write(f, bytes('v1'), mediaType: 'text/plain');
      Stream<List<int>> failing() async* {
        yield bytes('part');
        throw StateError('the stream failed');
      }

      // in the random source, while sealing in a write transaction
      random.fail = true;
      expect(
        () => c.write(f, bytes('v2'), mediaType: 'text/plain', sealing: Sealing.sealed, comment: 'c'),
        throwsStateError,
      );
      expect(() => c.encryption.seal(NodeId.root), throwsStateError);
      random.fail = false;
      // in the ID source
      ids.fail = true;
      expect(() => c.createFolder('d', sealedName: true), throwsStateError);
      ids.fail = false;
      // in a stream, after the first checks
      await expectLater(
        c.createFileFrom('g', failing(), sealedName: true, mediaType: 'text/plain', sealing: Sealing.sealed),
        throwsStateError,
      );
      await expectLater(c.writeFrom(f, failing(), mediaType: 'text/plain', sealing: Sealing.sealed), throwsStateError);

      final g = c.createFile('g', sealedName: true);
      c.write(g, bytes('content'), mediaType: 'text/plain', sealing: Sealing.sealed, comment: 'c', author: 'a');
      await c.writeFrom(f, Stream.value(bytes('streamed')), mediaType: 'text/plain', sealing: Sealing.sealed);
      await c.createFileFrom('h', Stream.value(bytes('streamed')), sealedName: true, mediaType: 'text/plain');
      c.previews.set(g, Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1]), maxPx: 64);
      c.copy(g, into: NodeId.root, newName: 'g2');
      c.encryption.seal(NodeId.root);

      List<Uint8List> nonces() {
        final db = sqlite3.open(at('z.amqhora'));
        try {
          return [
            for (final sql in [
              "SELECT name FROM nodes WHERE typeof(name) = 'blob'",
              "SELECT comment FROM versions WHERE typeof(comment) = 'blob'",
              "SELECT created_by FROM versions WHERE typeof(created_by) = 'blob'",
              'SELECT c.data FROM blob_chunks c JOIN blobs b ON b.hash = c.blob_hash WHERE b.encryption IS NOT NULL',
              'SELECT data FROM previews WHERE encryption IS NOT NULL',
            ])
              for (final row in db.select(sql)) Uint8List.sublistView(row.values.first as Uint8List, 17, 41),
          ];
        } finally {
          db.close();
        }
      }

      final zero = Uint8List(24);
      expect(nonces().length, greaterThanOrEqualTo(12));
      expect(nonces(), everyElement(isNot(zero)), reason: 'a value was sealed with a zero nonce');
      c.encryption.rekeyWithPassword('new');
      expect(nonces(), everyElement(isNot(zero)), reason: 'a value was sealed again with a zero nonce');
    });
  });

  group('version strings with many tombstones', () {
    /// The next string as the library made it before it looked strings up
    /// one by one: from every version and tombstone of the file.
    String expectedLabel(Database db, NodeId file) {
      final head = db.select('SELECT head_version_id AS h FROM nodes WHERE id = ?', [file.bytes]).single['h'];
      if (head == null) return '1';
      final rows = db.select('SELECT id, parent_id, version FROM versions WHERE node_id = ?', [file.bytes]);
      final used = {
        for (final row in rows) row['version'] as String,
        for (final row in db.select('SELECT version FROM tombstones WHERE node_id = ?', [file.bytes]))
          row['version'] as String,
      };
      bool same(Object? a, Object? b) => a is Uint8List && b is Uint8List && a.toString() == b.toString();
      final parent = rows.firstWhere((row) => same(row['id'], head))['version'] as String;
      final hasChild = rows.any((row) => same(row['parent_id'], head));
      final last = parent.lastIndexOf('.');
      final increment = '${parent.substring(0, last + 1)}${BigInt.parse(parent.substring(last + 1)) + BigInt.one}';
      if (!hasChild && !used.contains(increment)) return increment;
      var b = 1;
      while (used.any((u) => u.startsWith('$parent.$b.'))) {
        b++;
      }
      return '$parent.$b.1';
    }

    test('the sequence is the same as from all strings at once, on random histories', () {
      create('v.amqhora').close();
      final (db, c) = openWithDb('v.amqhora');
      addTearDown(c.close);
      final f = c.createFile('f');
      final random = Random(7);
      final versions = <VersionId>[];
      var tombstone = 0;
      void bury(String label) =>
          db.execute("INSERT INTO tombstones (id, kind, node_id, version) VALUES (?, 'version', ?, ?)", [
            NodeId.fromBytes(
              Uint8List(16)
                ..[0] = 0x0b
                ..[14] = tombstone >> 8
                ..[15] = tombstone++ & 0xff,
            ).bytes,
            f.bytes,
            label,
          ]);
      for (var step = 0; step < 600; step++) {
        final present = {for (final v in c.versions(f)) v.id};
        versions.removeWhere((v) => !present.contains(v)); // pruned
        final labels = [for (final v in versions) c.version(v).label];
        switch (random.nextInt(10)) {
          case 0 || 1 when versions.isNotEmpty:
            c.setHead(f, versions[random.nextInt(versions.length)]);
          case 2 || 3 when labels.isNotEmpty:
            final l = labels[random.nextInt(labels.length)];
            bury(switch (random.nextInt(4)) {
              0 => '$l.${random.nextInt(3) + 1}.${random.nextInt(3) + 1}',
              1 => '${l.substring(0, l.lastIndexOf('.') + 1)}${int.parse(l.substring(l.lastIndexOf('.') + 1)) + 1}',
              2 => '$l.${random.nextInt(3) + 1}.1.2.1',
              _ => '$l.${random.nextInt(3) + 1}', // no dot after the branch: blocks nothing
            });
          default:
            final expected = expectedLabel(db, f);
            final v = c.write(f, bytes('$step'), mediaType: 'text/plain');
            expect(c.version(v).label, expected, reason: 'step $step');
            versions.add(v);
        }
      }
      expect(tombstone, greaterThan(50));
    });

    test('20,000 tombstones of the file do not slow down a write', () {
      create('v.amqhora').close();
      final (db, c) = openWithDb('v.amqhora');
      addTearDown(c.close);
      final f = c.createFile('f');
      c.write(f, bytes('a'), mediaType: 'text/plain');
      db.execute('BEGIN');
      final insert = db.prepare("INSERT INTO tombstones (id, kind, node_id, version) VALUES (?, 'version', ?, ?)");
      for (var i = 0; i < 20000; i++) {
        final id = Uint8List(16)
          ..[0] = 0x0c
          ..[13] = i >> 16
          ..[14] = (i >> 8) & 0xff
          ..[15] = i & 0xff;
        // "2", branches 1.1 and 1.2 are taken; the rest is elsewhere
        insert.execute([
          id,
          f.bytes,
          switch (i) {
            0 => '2',
            1 => '1.1.1',
            2 => '1.2.5.1.1',
            _ => '7.$i.1',
          },
        ]);
      }
      insert.close();
      db.execute('COMMIT');
      final watch = Stopwatch()..start();
      final labels = [for (var i = 0; i < 100; i++) c.version(c.write(f, bytes('$i'), mediaType: 'text/plain')).label];
      expect(labels.take(3), ['1.3.1', '1.3.2', '1.3.3']);
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });
  });

  group('rule R10: the connection', () {
    test('is defensive: the schema cannot be written directly', () {
      create('d.amqhora').close();
      final (db, c) = openWithDb('d.amqhora');
      addTearDown(c.close);
      db.execute('PRAGMA writable_schema = ON');
      expect(
        () => db.execute("UPDATE sqlite_schema SET sql = sql WHERE name = 'nodes'"),
        throwsA(isA<SqliteException>()),
      );
      db.execute('PRAGMA writable_schema = OFF');
      final defensive = sqlite3.openInMemory();
      addTearDown(defensive.close);
      defensive.execute('CREATE TABLE t(x)');
      defensive.execute('PRAGMA writable_schema = ON');
      defensive.execute("UPDATE sqlite_schema SET sql = sql WHERE name = 't'"); // a plain connection allows it
    });

    test('bounds the length of values and of SQL', () {
      create('d.amqhora').close();
      final (db, c) = openWithDb('d.amqhora');
      addTearDown(c.close);
      // both limits, or neither
      expect(connectionLimit(db, 'sql_length') == null, connectionLimit(db, 'length') == null);
      expect(() => connectionLimit(db, 'columns'), throwsArgumentError);
      if (connectionLimit(db, 'length') == null) {
        markTestSkipped('This SQLite library does not export sqlite3_limit');
        return;
      }
      expect(connectionLimit(db, 'length'), 256 << 20);
      expect(connectionLimit(db, 'sql_length'), 1 << 20);
      expect(db.select('SELECT length(zeroblob(?)) AS n', [256 << 20]).single['n'], 256 << 20);
      expect(() => db.select('SELECT length(zeroblob(?))', [(256 << 20) + 1]), throwsA(isA<SqliteException>()));
      expect(() => db.select("SELECT '${'x' * (1 << 20)}'"), throwsA(isA<SqliteException>()));
    });

    test('the info says whether the lengths are bounded; requireLimits refuses a file without', () {
      create('l.amqhora').close();
      final (db, c) = openWithDb('l.amqhora');
      final bounded = connectionLimit(db, 'length') != null;
      expect(c.info.limitsEnforced, bounded);
      c.close();
      if (bounded) {
        openContainer(at('l.amqhora'), requireLimits: true).close();
      } else {
        expect(() => openContainer(at('l.amqhora'), requireLimits: true), throwsUnsupportedError);
      }
      // a database of another kind has no limits to set
      final memory = sqlite3.openInMemory();
      addTearDown(memory.close);
      expect(AmqhoraContainer.create(memory).info.limitsEnforced, bounded);
    });
  });

  group('read-only', () {
    // PRAGMA quick_check, which open runs, checks CHECK constraints only on a
    // connection that may write: a read-only open does not find a broken one
    // (SPECIFICATION R10)
    test('a read-only open skips CHECK constraints', () {
      final c = create('r.amqhora');
      c.createFile('a', content: bytes('hello'), mediaType: 'text/plain');
      c.close();
      sqlite3.open(at('r.amqhora'))
        ..execute('PRAGMA ignore_check_constraints = 1')
        ..execute('UPDATE blobs SET size = -1')
        ..close();
      expect(() => openContainer(at('r.amqhora')), throwsAmqhora(AmqhoraErrorCode.corrupt));
      openContainer(at('r.amqhora'), readOnly: true).close();
    });

    test('a container opened read-only reads and refuses every change', () {
      final c = create('r.amqhora');
      final f = c.createFile('a', content: bytes('text'), mediaType: 'text/plain');
      c.close();
      final before = File(at('r.amqhora')).readAsBytesSync();
      final r = openContainer(at('r.amqhora'), readOnly: true);
      addTearDown(r.close);
      expect(r.read(f), bytes('text'));
      expect(r.children(NodeId.root).single.name, 'a');
      expect(() => r.rename(f, 'b'), throwsA(isA<SqliteException>()));
      expect(() => r.createFolder('x'), throwsA(isA<SqliteException>()));
      expect(r.read(f), bytes('text'));
      // before the checks: an invalid name is no INVALID_NAME here
      expect(() => r.rename(f, ''), throwsA(isA<SqliteException>()));
      // the search builds an index of its own, outside the file; dropping
      // the file's index, repairing and compacting write
      expect(r.search.query('text').single.node, f);
      expect(() => r.search.drop(), throwsA(isA<SqliteException>()));
      expect(() => r.maintenance.repair(), throwsA(isA<SqliteException>()));
      expect(() => r.maintenance.compact(), throwsA(isA<SqliteException>()));
      expect(r.maintenance.check(), isEmpty);
      expect(File(at('r.amqhora')).readAsBytesSync(), before);
    });

    test('a read-only container unlocks and locks: the key is held in memory only', () {
      final c = create('r.amqhora')..encryption.addPassword('pw');
      final f = c.createFile('a', content: bytes('text'), mediaType: 'text/plain', sealing: Sealing.sealed);
      c.close();
      final before = File(at('r.amqhora')).readAsBytesSync();
      final r = openContainerForTesting(at('r.amqhora'), readOnly: true, argon2MemoryKiB: 8, argon2Passes: 1);
      addTearDown(r.close);
      r.encryption.unlock('pw');
      expect(r.read(f), bytes('text'));
      r.encryption.lock();
      expect(() => r.read(f), throwsA(isA<AmqhoraException>()));
      expect(File(at('r.amqhora')).readAsBytesSync(), before);
    });

    test('streamed writes fail before they read the stream', () async {
      final c = create('r.amqhora');
      final f = c.createFile('a');
      c.close();
      final r = openContainer(at('r.amqhora'), readOnly: true);
      addTearDown(r.close);
      var listened = 0;
      Stream<List<int>> content() => Stream.value(bytes('text')).doOnListen(() => listened++);
      await expectLater(r.writeFrom(f, content(), mediaType: 'text/plain'), throwsA(isA<SqliteException>()));
      await expectLater(r.createFileFrom('b', content(), mediaType: 'text/plain'), throwsA(isA<SqliteException>()));
      expect(listened, 0);
    });

    test('an import fails with the read-only error before it reads the archive or checks the target', () {
      final c = create('r.amqhora');
      final f = c.createFile('a', content: bytes('text'), mediaType: 'text/plain');
      for (final format in AmqhoraArchive.values) {
        c.exchange.exportTo(at('valid.${format.name}'), format: format);
      }
      c.close();
      File(at('text')).writeAsStringSync('not an archive');
      final before = File(at('r.amqhora')).readAsBytesSync();
      final r = openContainer(at('r.amqhora'), readOnly: true);
      addTearDown(r.close);
      var asked = 0;
      for (final format in AmqhoraArchive.values) {
        for (final path in [at('missing'), at('text'), at('valid.${format.name}')]) {
          for (final into in [null, NodeId.parse('01' * 16), f]) {
            expect(
              () => r.exchange.importFrom(path, format: format, into: into, mediaTypeOf: (_) => '${asked++}'),
              throwsA(isA<SqliteException>().having((e) => e.resultCode, 'resultCode', 8)),
              reason: '$format $path $into',
            );
          }
        }
      }
      expect(asked, 0);
      expect(File(at('r.amqhora')).readAsBytesSync(), before);
    });
  });

  group('streams', () {
    Future<List<int>> all(Stream<Uint8List> s) => s.fold(<int>[], (a, b) => a..addAll(b));

    Future<Object?> streamWith(AmqhoraContainer c, NodeId f, void Function() between) async {
      final source = StreamController<List<int>>();
      final writing = c
          .writeFrom(f, source.stream, mediaType: 'text/plain', sealing: Sealing.sealed)
          .then<Object?>((v) => v, onError: (Object e) => e);
      source.add(bytes('abcdefgh'));
      await Future<void>.delayed(Duration.zero);
      between();
      source.add(bytes('ijklmnop'));
      await source.close();
      return writing;
    }

    test('locking and unlocking during a sealed stream changes nothing', () async {
      final c = create('c.amqhora')..encryption.addPassword('pw');
      addTearDown(c.close);
      final f = c.createFile('f');
      final result = await streamWith(c, f, () {
        c.encryption.lock();
        c.encryption.unlock('pw');
      });
      expect(result, isA<VersionId>());
      expect(utf8.decode(c.read(f)!), 'abcdefghijklmnop');
      expect(c.maintenance.check(), isEmpty);
    });

    test('a sealed stream ends with LOCKED if the key went or changed', () async {
      final c = create('c.amqhora')..encryption.addPassword('pw');
      addTearDown(c.close);
      final f = c.createFile('f');
      expect(
        await streamWith(c, f, c.encryption.lock),
        isA<AmqhoraException>().having((e) => e.code, 'code', AmqhoraErrorCode.locked),
      );
      c.encryption.unlock('pw');
      expect(
        await streamWith(c, f, () => c.encryption.rekeyWithPassword('new')),
        isA<AmqhoraException>().having((e) => e.code, 'code', AmqhoraErrorCode.locked),
      );
      expect(c.versions(f), isEmpty);
    });

    test('staging a sealed stream takes nothing from the container\'s random source', () async {
      final r1 = _CountingRandom(), r2 = _CountingRandom();
      final a = create('a.amqhora', random: r1)..encryption.addPassword('pw');
      final b = create('b.amqhora', random: r2)..encryption.addPassword('pw');
      addTearDown(a.close);
      addTearDown(b.close);
      final content = bytes('0123456789abcdef!');
      a.write(a.createFile('f'), content, mediaType: 'text/plain', sealing: Sealing.sealed);
      await b.writeFrom(b.createFile('f'), Stream.value(content), mediaType: 'text/plain', sealing: Sealing.sealed);
      expect(r2.count, r1.count);
    });

    test('a staged chunk changed on the way fails as a StateError, not as a broken file', () async {
      create('s.amqhora')
        ..encryption.addPassword('pw')
        ..close();
      final (db, c) = openWithDb('s.amqhora');
      addTearDown(c.close);
      c.encryption.unlock('pw');
      final f = c.createFile('f');
      final result = await streamWith(c, f, () {
        final table = db.select("SELECT name FROM sqlite_temp_master WHERE type = 'table'").single['name'];
        db.execute('UPDATE temp."$table" SET data = zeroblob(length(data))');
      });
      expect(result, isA<StateError>());
      expect(c.versions(f), isEmpty);
      expect(db.select("SELECT name FROM sqlite_temp_master WHERE type = 'table'"), isEmpty);
    });

    test('content that goes while it is read is reported as changed, not damaged', () async {
      final c = create('c.amqhora')..encryption.addPassword('pw');
      addTearDown(c.close);
      final f = c.createFile('f');
      c.write(f, bytes('0123456789abcdef'), mediaType: 'text/plain');
      final reading = StreamIterator(c.openRead(f));
      expect(await reading.moveNext(), isTrue);
      c.encryption.seal(f); // the plain content is deleted at once
      Object? error;
      try {
        while (await reading.moveNext()) {}
      } catch (e) {
        error = e;
      }
      expect(error, isA<ContentChangedException>());
      expect(utf8.decode(await all(c.openRead(f))), '0123456789abcdef');
    });
  });

  group('streamed ZIP export', () {
    final r = Random(5);
    Uint8List rnd(int n) => Uint8List.fromList([for (var i = 0; i < n; i++) r.nextInt(256)]);
    Uint8List text(int n) => Uint8List.fromList(List.generate(n, (i) => 0x61 + (i * i ~/ 7) % 26));
    final contents = {
      'empty': Uint8List(0),
      'one': Uint8List.fromList([65]),
      'random': rnd(100000),
      'text': text(300000),
      'zeros': Uint8List(1 << 20),
      'mixed': Uint8List.fromList([...rnd(70000), ...text(200000), ...rnd(5000)]),
    };

    Iterable<Uint8List> split(Uint8List data, int size) sync* {
      for (var o = 0; o < data.length; o += size) {
        yield Uint8List.sublistView(data, o, o + size < data.length ? o + size : data.length);
      }
    }

    test('piece by piece gives the bytes of deflating it whole, or it stored if that is not smaller', () {
      final whole = at('whole.zip');
      final zip = ZipWriter(whole);
      for (final MapEntry(:key, :value) in contents.entries) {
        zip.add(ZipEntry(key, 1704067200000, value));
      }
      zip.close();
      final data = File(whole).readAsBytesSync();
      final view = ByteData.sublistView(data);
      // what the writer gave before it streamed: deflated whole, kept if smaller
      var at0 = 0;
      for (final value in contents.values) {
        final compressed = view.getUint32(at0 + 18, Endian.little);
        final start = at0 + 30 + view.getUint16(at0 + 26, Endian.little) + view.getUint16(at0 + 28, Endian.little);
        final deflated = value.isEmpty ? value : ZLibCodec(raw: true).encode(value);
        final expected = deflated.length < value.length ? deflated : value;
        expect(view.getUint16(at0 + 8, Endian.little), deflated.length < value.length ? 8 : 0);
        expect(view.getUint32(at0 + 14, Endian.little), crc32(value));
        expect(data.sublist(start, start + compressed), expected);
        at0 = start + compressed;
      }
      for (final size in [1, 7, 4096, 65536]) {
        final path = at('pieces$size.zip');
        final z = ZipWriter(path);
        for (final MapEntry(:key, :value) in contents.entries) {
          z.add(ZipEntry.pieces(key, 1704067200000, value.length, () => split(value, size)));
        }
        z.close();
        expect(File(path).readAsBytesSync(), data, reason: 'pieces of $size bytes');
      }
    });

    test('pieces that do not add up to the size are a StateError', () {
      final z = ZipWriter(at('bad.zip'));
      addTearDown(z.abort);
      final data = text(1000);
      expect(() => z.add(ZipEntry.pieces('short', 0, 1001, () => [data])), throwsStateError);
      expect(() => z.add(ZipEntry.pieces('long', 0, 999, () => [data])), throwsStateError);
      expect(() => z.add(ZipEntry.pieces('random', 0, 99, () => [rnd(100)])), throwsStateError);
    });

    test('a damaged chunk found while streaming leaves no file behind', () {
      create('z.amqhora').close();
      final (db, c) = openWithDb('z.amqhora');
      addTearDown(c.close);
      final f = c.createFile('f');
      c.write(f, text(100), mediaType: 'text/plain'); // 25 chunks of 4 bytes
      db.execute("UPDATE blob_chunks SET data = x'00000000' WHERE seq = 20");
      expect(
        () => c.exchange.exportTo(at('z.zip'), format: AmqhoraArchive.zip),
        throwsAmqhora(AmqhoraErrorCode.corrupt),
      );
      expect(File(at('z.zip')).existsSync(), isFalse);
    });
  });

  group('folder export and import against swaps', () {
    test('the finished folder is never renamed onto something put there meanwhile', () {
      if (Platform.isLinux || Platform.isMacOS) expect(hasExclusiveRename, isTrue);
      final from = Directory(at('from'))..createSync();
      File(p.join(from.path, 'a')).writeAsStringSync('a');
      final to = Directory(at('to'))..createSync(); // empty: rename(2) would replace it
      expect(
        () => renameNoReplace(from.path, to.path),
        throwsA(isA<FileSystemException>().having((e) => e.message, 'message', 'The path exists')),
      );
      expect(to.listSync(), isEmpty);
      expect(File(p.join(from.path, 'a')).existsSync(), isTrue);
      renameNoReplace(from.path, at('new'));
      expect(File(p.join(at('new'), 'a')).readAsStringSync(), 'a');
      // any other failure is that of dart:io's rename, for a file or a folder
      expect(() => renameNoReplace(at('missing'), at('x')), throwsA(isA<PathNotFoundException>()));
      expect(
        () => renameNoReplace(at('new'), p.join(at('no folder'), 'x')),
        throwsA(isA<FileSystemException>().having((e) => e.path, 'path', at('new'))),
      );
      expect(Directory(at('new')).existsSync(), isTrue);
    });

    test('a listed file read later must be the same file, not a link or another file', () {
      final path = at('f');
      File(path).writeAsBytesSync(List.filled(10, 1));
      final listed = listFile(path);
      if (listed == null) {
        markTestSkipped('No O_NOFOLLOW here');
        return;
      }
      expect(listed.size, 10);
      expect(readListedFile(path, listed.key, 4).map((p) => p.length), [4, 4, 2]);
      // without a key (where files cannot be listed so), dart:io reads it
      expect(readListedFile(path, null, 4).map((p) => p.length), [4, 4, 2]);
      // a symbolic link swapped in
      File(at('other')).writeAsBytesSync([2, 2]);
      File(path).deleteSync();
      Link(path).createSync(at('other'));
      expect(() => readListedFile(path, listed.key, 4).toList(), throwsA(isA<DamagedArchiveException>()));
      expect(() => listFile(path), throwsA(isA<DamagedArchiveException>()));
      // another regular file renamed over it
      Link(path).deleteSync();
      File(at('other')).renameSync(path);
      expect(() => readListedFile(path, listed.key, 4).toList(), throwsA(isA<DamagedArchiveException>()));
      File(path).deleteSync(); // gone: the platform's error, as before
      expect(() => readListedFile(path, listed.key, 4).toList(), throwsA(isA<FileSystemException>()));
      // a FIFO is refused without waiting for a writer
      expect(Process.runSync('mkfifo', [at('fifo')]).exitCode, 0);
      expect(() => listFile(at('fifo')), throwsA(isA<DamagedArchiveException>()));
    }, testOn: '!windows');

    test('every folder on the way to a listed file must be the one listed', () {
      final root = Directory(at('root'))..createSync();
      Directory(p.join(root.path, 'a', 'b')).createSync(recursive: true);
      final path = p.join(root.path, 'a', 'b', 'f');
      File(path).writeAsBytesSync(List.filled(10, 1));
      final folders = [
        (path: root.path, key: listFolder(root.path, root: true)!),
        for (final f in [p.join(root.path, 'a'), p.join(root.path, 'a', 'b')]) (path: f, key: listFolder(f)!),
      ];
      final key = listFile(path)!.key;
      expect(readListedFile(path, key, 4, folders: folders).map((p) => p.length), [4, 4, 2]);
      // the root may be named by a link; a folder inside may not
      Link(at('rootlink')).createSync(root.path);
      expect(listFolder(at('rootlink'), root: true), folders.first.key);
      expect(() => listFolder(at('rootlink')), throwsA(isA<DamagedArchiveException>()));
      // the middle folder swapped for a link to itself, moved: the file at the
      // end is the same file
      Directory(p.join(root.path, 'a')).renameSync(at('moved'));
      Link(p.join(root.path, 'a')).createSync(at('moved'));
      expect(listFile(path)!.key, key);
      expect(() => readListedFile(path, key, 4, folders: folders).toList(), throwsA(isA<DamagedArchiveException>()));
      // another folder put there, with the file moved into it
      Link(p.join(root.path, 'a')).deleteSync();
      Directory(p.join(root.path, 'a')).createSync();
      Directory(p.join(at('moved'), 'b')).renameSync(p.join(root.path, 'a', 'b'));
      expect(listFile(path)!.key, key);
      expect(() => readListedFile(path, key, 4, folders: folders).toList(), throwsA(isA<DamagedArchiveException>()));
      // a file where a folder was listed
      Directory(p.join(root.path, 'a')).renameSync(at('moved2'));
      File(p.join(root.path, 'a')).writeAsStringSync('x');
      expect(() => readListedFile(path, key, 4, folders: folders).toList(), throwsA(isA<DamagedArchiveException>()));
      // the listed folders back in place
      File(p.join(root.path, 'a')).deleteSync();
      Directory(at('moved')).renameSync(p.join(root.path, 'a'));
      Directory(p.join(at('moved2'), 'b')).renameSync(p.join(root.path, 'a', 'b'));
      expect(readListedFile(path, key, 4, folders: folders).map((p) => p.length), [4, 4, 2]);
    }, testOn: 'linux || mac-os');

    test('a folder import still reads its files and leaves links out', () {
      final src = Directory(at('src'))..createSync();
      File(p.join(src.path, 'a.txt')).writeAsStringSync('hello' * 1000000);
      Link(p.join(src.path, 'link')).createSync(p.join(src.path, 'a.txt'));
      final c = create('i.amqhora', chunkSize: 1 << 20);
      addTearDown(c.close);
      c.exchange.importFrom(src.path, format: AmqhoraArchive.folder);
      expect(c.children(NodeId.root).map((n) => n.name), ['a.txt']);
      expect(c.read(c.nodeAt('a.txt').id)!.length, 5000000);
      // in a subfolder, and from a root named by a link
      Directory(p.join(src.path, 'sub')).createSync();
      File(p.join(src.path, 'sub', 'b.txt')).writeAsStringSync('b');
      Link(at('srclink')).createSync(src.path);
      final d = create('j.amqhora');
      addTearDown(d.close);
      d.exchange.importFrom(at('srclink'), format: AmqhoraArchive.folder);
      expect(d.read(d.nodeAt('sub/b.txt').id), utf8.encode('b'));
    }, testOn: '!windows');

    test('a folder import of a missing path or a file fails as listing it does', () {
      final c = create('i.amqhora');
      addTearDown(c.close);
      expect(
        () => c.exchange.importFrom(at('missing'), format: AmqhoraArchive.folder),
        throwsA(isA<PathNotFoundException>().having((e) => e.path, 'path', at('missing'))),
      );
      File(at('file')).writeAsStringSync('x');
      expect(
        () => c.exchange.importFrom(at('file'), format: AmqhoraArchive.folder),
        throwsA(
          isA<FileSystemException>()
              .having((e) => e.osError?.errorCode, 'errno', 20) // ENOTDIR
              .having((e) => e.path, 'path', at('file')),
        ),
      );
      expect(c.children(NodeId.root), isEmpty);
    }, testOn: 'linux || mac-os');

    test('a folder import leaves out FIFOs and sockets', () async {
      final src = Directory(at('src'))..createSync();
      Directory(p.join(src.path, 'sub')).createSync();
      File(p.join(src.path, 'a.txt')).writeAsStringSync('a');
      File(p.join(src.path, 'sub', 'b.txt')).writeAsStringSync('b');
      expect(Process.runSync('mkfifo', [p.join(src.path, 'pipe'), p.join(src.path, 'sub', 'pipe')]).exitCode, 0);
      // a socket's path must be short
      final socket = await ServerSocket.bind(InternetAddress(p.join(src.path, 's'), type: InternetAddressType.unix), 0);
      addTearDown(socket.close);
      expect(FileSystemEntity.typeSync(p.join(src.path, 's'), followLinks: false), FileSystemEntityType.unixDomainSock);
      final c = create('i.amqhora');
      addTearDown(c.close);
      expect(c.exchange.importFrom(src.path, format: AmqhoraArchive.folder), 2);
      expect(c.children(NodeId.root).map((n) => n.name), ['a.txt', 'sub']);
      expect(c.children(c.nodeAt('sub').id).map((n) => n.name), ['b.txt']);
    }, testOn: 'linux || mac-os');
  });

  group('export', () {
    test('an exported folder has the usual permissions, not those of a temporary folder', () {
      final c = create('perm.amqhora');
      addTearDown(c.close);
      c.createFolder('x');
      c.exchange.exportTo(at('perm'), format: AmqhoraArchive.folder);
      final probe = Directory(at('probe'))..createSync();
      expect(FileStat.statSync(at('perm')).mode & 0x1ff, FileStat.statSync(probe.path).mode & 0x1ff);
    }, testOn: '!windows');

    test('names that are not portable file names are refused for a folder', () {
      for (final name in [
        'a:b',
        'a\\b',
        'what?',
        'star*',
        'q"',
        '<',
        '>',
        'pipe|',
        'dot.',
        'space ',
        'CON',
        'nul.txt',
      ]) {
        final c = create('c${name.hashCode}.amqhora');
        try {
          c.write(c.createFile(name), bytes('x'), mediaType: 'text/plain');
          expect(
            () => c.exchange.exportTo(at('out'), format: AmqhoraArchive.folder),
            throwsA(isA<UnportableNameException>()),
            reason: name,
          );
          expect(FileSystemEntity.typeSync(at('out')), FileSystemEntityType.notFound, reason: name);
          // an archive keeps any name
          c.exchange.exportTo(at('out.zip'), format: AmqhoraArchive.zip);
          File(at('out.zip')).deleteSync();
        } finally {
          c.close();
        }
      }
    });

    test('portableName: the same rule as every library', () {
      for (final name in [
        'a:b',
        'a\\b',
        'what?',
        'star*',
        'q"',
        '<',
        '>',
        'pipe|',
        'dot.',
        'space ',
        'CON',
        'nul.txt',
        // a line separator is no end of the extension
        'con.\u2028',
        'aux.',
      ]) {
        expect(portableName(name), isFalse, reason: name);
      }
      for (final name in ['a', 'a.b', '.hidden', 'Read me.txt', 'Ünïcödé ✓', '😀']) {
        expect(portableName(name), isTrue, reason: name);
      }
      // names Windows reserves: the part before the first dot, ASCII letters in any case
      for (final (name, reserved) in [
        ('CON', true),
        ('nul.txt', true),
        ('Com1', true),
        ('lpt¹.x', true),
        ('COM', false),
        ('com10', false),
        ('console', false),
        ('x.con', false),
        ('prn.a.b', true),
        ('lpt0', true),
        ('com⁴', false),
        ('\u212Aon', false), // KELVIN SIGN is no K
      ]) {
        expect(portableName(name), !reserved, reason: name);
      }
    });

    // Folder export compares names by the simple lowercase mapping of each
    // character (decision D4).
    test('portableNameKey: the simple lowercase mapping', () {
      expect(portableNameKey('ABC'), 'abc');
      expect(portableNameKey('\u0130'), 'i'); // İ: one character, not two
      expect(portableNameKey('ΟΔΟΣ'), 'οδοσ'); // no final sigma
      expect(portableNameKey('ς'), 'ς');
      expect(portableNameKey('ẞ'), 'ß');
      expect(portableNameKey('ß'), isNot(portableNameKey('ss')));
      expect(portableNameKey('Read.me'), portableNameKey('read.ME'));
    });

    test('names that differ only in case are refused for a folder', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      final d = c.createFolder('Docs');
      c.write(c.createFile('Read.me', into: d), bytes('1'), mediaType: 'text/plain');
      c.write(c.createFile('read.ME', into: d), bytes('2'), mediaType: 'text/plain');
      expect(
        () => c.exchange.exportTo(at('out'), format: AmqhoraArchive.folder),
        throwsA(isA<UnportableNameException>()),
      );
      expect(FileSystemEntity.typeSync(at('out')), FileSystemEntityType.notFound);
    });

    test('an existing folder or file at the target survives a failed export', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      c.write(c.createFile('a'), bytes('a'), mediaType: 'text/plain');
      _writeFolder(at('out'), {'keep.txt': 'mine'});
      for (final format in AmqhoraArchive.values) {
        expect(() => c.exchange.exportTo(at('out'), format: format), throwsA(isA<FileSystemException>()));
        expect(File(p.join(at('out'), 'keep.txt')).readAsStringSync(), 'mine');
      }
      File(at('taken.zip')).writeAsStringSync('mine');
      expect(() => ZipWriter(at('taken.zip')), throwsA(isA<FileSystemException>()));
      expect(File(at('taken.zip')).readAsStringSync(), 'mine');
      expect(dir.listSync().map((e) => p.basename(e.path)).toSet(), {'c.amqhora', 'out', 'taken.zip'});
    });

    test('a folder in the trash is not exported', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      final d = c.createFolder('d');
      c.write(c.createFile('a', into: d), bytes('a'), mediaType: 'text/plain');
      c.trash.delete(d);
      expect(
        () => c.exchange.exportTo(at('out'), format: AmqhoraArchive.folder, from: d),
        throwsAmqhora(AmqhoraErrorCode.inTrash),
      );
      expect(FileSystemEntity.typeSync(at('out')), FileSystemEntityType.notFound);
    });

    test('a failed clean copy leaves nothing behind and takes no ID before its checks', () {
      final ids = _CountingIds();
      final c = create('c.amqhora', ids: ids);
      addTearDown(c.close);
      c.write(c.createFile('a'), bytes('a'), mediaType: 'text/plain');
      File(at('taken')).writeAsStringSync('mine');
      final before = ids.count;
      expect(() => c.maintenance.cleanCopy(at('taken')), throwsA(isA<FileSystemException>()));
      expect(ids.count, before);
      ids.fail = true;
      expect(() => c.maintenance.cleanCopy(at('copy.amqhora')), throwsStateError);
      expect(dir.listSync().map((e) => p.basename(e.path)).toSet(), {'c.amqhora', 'taken'});
      ids.fail = false;
      c.maintenance.cleanCopy(at('copy.amqhora'));
      final copy = openContainer(at('copy.amqhora'));
      expect(copy.maintenance.check(), isEmpty);
      copy.close();
      expect(dir.listSync().map((e) => p.basename(e.path)).toSet(), {'c.amqhora', 'taken', 'copy.amqhora'});
    });
  });

  group('merge', () {
    (Database, AmqhoraContainer) copyOf(String from, String to) {
      File(at(from)).copySync(at(to));
      return openWithDb(to);
    }

    test('merging an identical copy writes nothing', () {
      final c = create('a.amqhora');
      for (var i = 0; i < 5; i++) {
        final f = c.createFile('f$i');
        for (var w = 0; w < 4; w++) {
          c.write(f, bytes('$i $w'), mediaType: 'text/plain');
        }
        c.previews.set(f, _png, maxPx: 16);
      }
      c.trash.purge(c.createFile('gone'));
      c.properties.set('k', 'v');
      c.maintenance.collectGarbage(); // a merge keeps only content a version uses
      c.close();
      final (db, a) = copyOf('a.amqhora', 'a1.amqhora');
      final (_, b) = copyOf('a.amqhora', 'b.amqhora');
      addTearDown(a.close);
      addTearDown(b.close);
      int changes() => db.select('SELECT total_changes()').first.values.first as int;
      final before = changes();
      expect(a.merge(b), isEmpty);
      expect(changes(), before);
    });

    test('a merge removes unused content once', () {
      final c = create('u.amqhora');
      final f = c.createFile('f');
      c.setKeepCopies(f, 0);
      for (var w = 0; w < 3; w++) {
        c.write(f, bytes('$w'), mediaType: 'text/plain');
      }
      c.close();
      final (db, a) = copyOf('u.amqhora', 'u1.amqhora');
      final (_, b) = copyOf('u.amqhora', 'u2.amqhora');
      addTearDown(a.close);
      addTearDown(b.close);
      int blobs() => db.select('SELECT count(*) FROM blobs').first.values.first as int;
      expect(blobs(), 3);
      a.merge(b);
      expect(blobs(), 1);
      final before = db.select('SELECT total_changes()').first.values.first as int;
      a.merge(b);
      expect(db.select('SELECT total_changes()').first.values.first, before);
    });

    test('node properties merge the same way in both directions', () {
      final c = create('base.amqhora');
      final f = c.createFile('f'), g = c.createFile('g');
      c.close();
      final (adb, a) = copyOf('base.amqhora', 'a.amqhora');
      final (bdb, b) = copyOf('base.amqhora', 'b.amqhora');
      void prop(Database db, NodeId n, String k, String v) =>
          db.execute('INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)', [n.bytes, k, v]);
      prop(adb, f, 'k', '1');
      prop(adb, f, 'only-a', 'a');
      prop(adb, g, 'k', 'a');
      prop(bdb, f, 'k', '2');
      prop(bdb, f, 'only-b', 'b');
      prop(bdb, g, 'k', 'b');
      b.trash.purge(g);
      a.close();
      b.close();
      final (xdb, x) = copyOf('a.amqhora', 'x.amqhora');
      final (ydb, y) = copyOf('b.amqhora', 'y.amqhora');
      final (_, aa) = openWithDb('a.amqhora');
      final (_, bb) = openWithDb('b.amqhora');
      x.merge(bb);
      y.merge(aa);
      List<String> props(Database db) => [
        for (final row in db.select('SELECT hex(node_id) AS n, key, value FROM node_properties ORDER BY 1, 2'))
          '${row['n']} ${row['key']}=${row['value']}',
      ];
      expect(props(xdb), props(ydb));
      expect(props(xdb), [
        '${f.hex.toUpperCase()} k=2',
        '${f.hex.toUpperCase()} only-a=a',
        '${f.hex.toUpperCase()} only-b=b',
      ]);
      for (final c in [x, y, aa, bb]) {
        c.close();
      }
    });

    test('compressed content keeps its compression', () {
      final c = create('base.amqhora');
      final f = c.createFile('f');
      c.close();
      final (_, a) = copyOf('base.amqhora', 'a.amqhora');
      final (bdb, b) = copyOf('base.amqhora', 'b.amqhora');
      addTearDown(a.close);
      addTearDown(b.close);
      b.write(f, bytes('abc'), mediaType: 'text/plain');
      bdb.execute("UPDATE blobs SET compression = 'deflate'");
      a.merge(b);
      expect(() => a.read(f), throwsAmqhora(AmqhoraErrorCode.unsupportedVersion));
    });

    test('a signature payload that is not UTF-8 no longer matches', () {
      final c = create('base.amqhora');
      final f = c.createFile('f');
      final v = c.write(f, bytes('abc'), mediaType: 'text/plain');
      c.close();
      final (_, a) = copyOf('base.amqhora', 'a.amqhora');
      final (bdb, b) = copyOf('base.amqhora', 'b.amqhora');
      addTearDown(a.close);
      addTearDown(b.close);
      final sid = b.signatures.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)));
      bdb.execute("UPDATE signatures SET payload = x'ff'");
      // a never had the signature: nothing to report there; b loses it
      expect(a.merge(b), isEmpty);
      expect(a.signatures.all, isEmpty);
      expect(b.merge(a), [AmqhoraConflict(AmqhoraConflictKind.unsigned, sid)]);
      expect(b.signatures.all, isEmpty);
    });

    test('version strings with numbers of any size', () {
      final c = create('base.amqhora');
      final f = c.createFile('f');
      c.setKeepCopies(f, null);
      c.write(f, bytes('1'), mediaType: 'text/plain');
      c.close();
      final db = sqlite3.open(at('base.amqhora'));
      db.execute("UPDATE versions SET version = '99999999999999999999'");
      db.close();
      final (_, a) = copyOf('base.amqhora', 'a.amqhora');
      final (_, b) = copyOf('base.amqhora', 'b.amqhora');
      addTearDown(a.close);
      addTearDown(b.close);
      a.write(f, bytes('a'), mediaType: 'text/plain');
      expect(a.versions(f).last.label, '100000000000000000000');
      b.write(f, bytes('b'), mediaType: 'text/plain');
      a.merge(b);
      expect(a.versions(f).map((v) => v.label).toSet(), {
        '99999999999999999999',
        '100000000000000000000',
        '99999999999999999999.1.1',
      });
    });
  });

  group('a leading U+FEFF in the schema, meta and tombstones', () {
    void tamper(String name, List<String> sql) {
      create(name).close();
      final db = sqlite3.open(at(name));
      for (final q in sql) {
        db.execute(q);
      }
      db.close();
    }

    test('a table whose name only looks like an extension table is refused', () {
      tamper('t.amqhora', ['CREATE TABLE "\uFEFFx_ext" (a)']);
      expect(() => openWithDb('t.amqhora'), throwsAmqhora(AmqhoraErrorCode.notAContainer));
    });

    test('a trigger whose name only looks canonical is refused', () {
      tamper('g.amqhora', [
        'CREATE TABLE x_leak (d)',
        'CREATE TRIGGER "\uFEFFnodes_parent_insert" BEFORE DELETE ON blob_chunks '
            'BEGIN INSERT INTO x_leak VALUES (old.data); END',
      ]);
      expect(() => openWithDb('g.amqhora'), throwsAmqhora(AmqhoraErrorCode.notAContainer));
    });

    test('a salt with a sign or a space is not hex', () {
      final c = create('k.amqhora');
      c.encryption.addPassword('pw');
      c.close();
      final db = sqlite3.open(at('k.amqhora'));
      db.execute(
        "UPDATE encryption_keys SET kdf_params = json_set(kdf_params, '\$.salt', "
        "'+' || substr(json_extract(kdf_params, '\$.salt'), 2))",
      );
      db.close();
      final (_, k) = openWithDb('k.amqhora');
      addTearDown(k.close);
      expect(() => k.encryption.unlock('pw'), throwsAmqhora(AmqhoraErrorCode.corrupt));
    });

    test('a meta key with a U+FEFF is not min_reader_version', () {
      tamper('m.amqhora', ["INSERT INTO meta (key, value) VALUES ('\uFEFFmin_reader_version', '99')"]);
      final (_, c) = openWithDb('m.amqhora');
      c.close();
    });

    test('a version tombstone keeps its exact string in the dump and in a merge', () {
      final c = create('v.amqhora');
      final f = c.createFile('f');
      c.write(f, bytes('1'), mediaType: 'text/plain');
      c.close();
      final db = sqlite3.open(at('v.amqhora'));
      db.execute(
        "INSERT INTO tombstones (id, kind, node_id, version) VALUES (randomblob(16), 'version', ?, '\uFEFF1')",
        [f.bytes],
      );
      db.close();
      File(at('v.amqhora')).copySync(at('w.amqhora'));
      final (_, a) = openWithDb('v.amqhora');
      final (_, b) = openWithDb('w.amqhora');
      addTearDown(a.close);
      addTearDown(b.close);
      final dumped = [for (final t in dumpForTesting(a)['tombstones'] as List) (t as Map)['version']];
      expect(dumped, contains('\uFEFF1'));
      expect(a.merge(b), isEmpty);
      expect(a.versions(f).single.label, '1');
    });
  });

  group('messages and checks', () {
    test('sealed names never show in messages', () {
      final c = create('c.amqhora')..encryption.addPassword('pw');
      addTearDown(c.close);
      final secret = c.createFolder('SECRET-FOLDER', sealedName: true);
      final file = c.createFile('SECRET-FILE', sealedName: true);
      c.setWritable(file, writable: false);
      final c2 = c.createFile('other');
      for (final op in <void Function()>[
        () => c.createFile('x', into: file),
        () => c.read(secret),
        () => c.write(file, bytes('x'), mediaType: 'text/plain'),
        () => c.copy(c2, into: file),
        () => c.copy(file, into: NodeId.root),
        () => c.read(file, version: c2),
        () => c.createFile('SECRET-FILE', sealedName: true),
        () => c.rename(c2, 'SECRET-FILE'),
      ]) {
        expect(op, throwsA(isA<AmqhoraException>().having((e) => e.message, 'message', isNot(contains('SECRET')))));
      }
    });

    test('a broken reference of a table without row IDs is worded as in every library', () {
      final c = create('c.amqhora');
      c.close();
      final db = sqlite3.open(at('c.amqhora'));
      db.execute('PRAGMA foreign_keys = OFF');
      db.execute(
        "INSERT INTO node_properties (node_id, key, value) VALUES (x'0102030405060708090a0b0c0d0e0f10', 'k', 'v')",
      );
      db.close();
      final d = openContainer(at('c.amqhora'));
      addTearDown(d.close);
      final detail = d.maintenance.check().single.detail;
      expect(detail, 'node_properties row null refers to a missing nodes');
    });
  });

  // utf8.decode drops a leading U+FEFF, and package:sqlite3 decodes text
  // with it; names and other text are bytes (SPECIFICATION 2.2).
  group('text that starts with U+FEFF', () {
    const bom = '﻿';
    String hexOf(Database db, String sql, List<Object?> args) => db.select(sql, args).first.values.first as String;

    test('a name with it is another name than the one without', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      final a = c.createFile('${bom}plain'), b = c.createFile('plain');
      expect(c.node(a).name, '${bom}plain');
      expect([for (final n in c.children(NodeId.root)) n.name], ['plain', '${bom}plain']);
      expect(c.nodeAt('${bom}plain').id, a);
      expect(c.nodeAt('plain').id, b);
      expect(c.pathOf(a), '${bom}plain');
      expect(() => c.rename(b, '${bom}plain'), throwsAmqhora(AmqhoraErrorCode.nameTaken));
      expect([
        for (final n in dumpForTesting(c)['nodes'] as List) (n as Map)['name'],
      ], containsAll(['plain', '${bom}plain']));
      final copy = c.copy(a, into: c.createFolder('d'));
      expect(c.node(copy).name, '${bom}plain');
    });

    test('comments, authors, properties, labels and signers keep it', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      c.encryption.addPassword('pw', label: '${bom}label');
      final f = c.createFile('f');
      final v = c.write(f, bytes('x'), mediaType: 'text/plain', comment: '${bom}note', author: '${bom}me');
      expect(c.version(v).comment, '${bom}note');
      expect(c.version(v).createdBy, '${bom}me');
      final sid = c.signatures.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)), signer: '${bom}signer');
      expect(c.signatures.verify(sid), SignatureStatus.valid);
      expect(c.signatures.all.single.signer, '${bom}signer');
      final s = c.createFile('s');
      final w = c.write(s, bytes('y'), mediaType: 'text/plain', comment: '${bom}sealed', sealing: Sealing.sealed);
      expect(c.version(w).comment, '${bom}sealed');
      expect(
        c.signatures.verify(c.signatures.signVersion(s, w, AmqhoraSigningKey(Uint8List(32)))),
        SignatureStatus.valid,
      );
      c.properties.set('${bom}k', '${bom}v');
      c.properties.set('k', 'w');
      expect(c.properties.all, {'k': 'w', '${bom}k': '${bom}v'});
      expect(c.properties.get('${bom}k'), '${bom}v');
      expect(c.encryption.keys.single.label, '${bom}label');
    });

    test('replacing the data key keeps a sealed name with it', () {
      create('c.amqhora').close();
      final (db, c) = openWithDb('c.amqhora');
      addTearDown(c.close);
      c.encryption.addPassword('pw');
      final sealed = c.createFile('${bom}secret', sealedName: true);
      c.encryption.rekeyWithPassword('pw2');
      expect(c.node(sealed).name, '${bom}secret');
      // the MAC is that of the name with U+FEFF
      expect(() => c.createFile('${bom}secret', sealedName: true), throwsAmqhora(AmqhoraErrorCode.nameTaken));
      c.createFile('secret', sealedName: true);
      c.encryption.lock();
      c.encryption.unlock('pw2');
      expect(c.node(sealed).name, '${bom}secret');
      expect(hexOf(db, 'SELECT count(*) || \'\' FROM nodes', []), '3');
    });

    test('a merge keeps it and finds no conflict', () {
      final c = create('base.amqhora');
      c.encryption.addPassword('pw');
      final f = c.createFile('${bom}plain');
      final s = c.createFile('${bom}secret', sealedName: true);
      final v = c.write(f, bytes('x'), mediaType: 'text/plain', comment: '${bom}note', author: '${bom}me');
      c.write(s, bytes('y'), mediaType: 'text/plain', comment: '${bom}sealed', sealing: Sealing.sealed);
      c.signatures.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)), signer: '${bom}signer');
      c.properties.set('${bom}k', '${bom}v');
      c.close();
      final db0 = sqlite3.open(at('base.amqhora'));
      db0.execute('INSERT INTO node_properties (node_id, key, value) VALUES (?, ?, ?)', [
        f.bytes,
        '${bom}k',
        '${bom}v',
      ]);
      db0.execute('UPDATE nodes SET role = ? WHERE id = ?', ['${bom}role', f.bytes]);
      db0.execute('UPDATE encryption_keys SET label = ?', ['${bom}label']);
      db0.close();
      for (final (into, from) in [('a', 'b'), ('b', 'a')]) {
        File(at('base.amqhora')).copySync(at('$into.amqhora'));
        File(at('base.amqhora')).copySync(at('$from.amqhora'));
        final (adb, a) = openWithDb('$into.amqhora');
        final (_, b) = openWithDb('$from.amqhora');
        a.encryption.unlock('pw');
        b.encryption.unlock('pw');
        int changes() => adb.select('SELECT total_changes()').first.values.first as int;
        final before = changes();
        expect(a.merge(b), isEmpty, reason: '$into <- $from');
        expect(changes(), before, reason: 'identical copies');
        final plain = b.createFile('plain');
        expect(a.merge(b), isEmpty);
        expect(a.node(f).name, '${bom}plain');
        expect(a.node(plain).name, 'plain');
        expect(a.node(s).name, '${bom}secret');
        expect(a.version(v).comment, '${bom}note');
        expect(a.properties.all, {'${bom}k': '${bom}v'});
        expect(a.encryption.keys.single.label, '${bom}label');
        expect(a.signatures.all.single.signer, '${bom}signer');
        expect(hexOf(adb, 'SELECT hex(role) FROM nodes WHERE id = ?', [f.bytes]), startsWith('EFBBBF'));
        expect(hexOf(adb, 'SELECT hex(key) || hex(value) FROM node_properties', []), 'EFBBBF6BEFBBBF76');
        final after = changes();
        expect(a.merge(b), isEmpty);
        expect(changes(), after, reason: 'merging again');
        a.close();
        b.close();
      }
    });

    test('archives keep it: an SQLite Archive and a ZIP file', () {
      final archive = sqlite3.open(at('in.sqlar'));
      archive.execute('CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)');
      for (final name in ['${bom}a.txt', 'a.txt']) {
        archive.execute('INSERT INTO sqlar VALUES (?, ?, 0, 1, ?)', [name, 0x81a4, bytes(name.length.toString())]);
      }
      archive.close();
      final c = create('c.amqhora');
      addTearDown(c.close);
      final into = c.createFolder('sqlar');
      expect(c.exchange.importFrom(at('in.sqlar'), format: AmqhoraArchive.sqlar, into: into), 2);
      expect({for (final n in c.children(into)) n.name}, {'${bom}a.txt', 'a.txt'});
      c.exchange.exportTo(at('out.zip'), format: AmqhoraArchive.zip, from: into);
      final zipped = c.createFolder('zip');
      expect(c.exchange.importFrom(at('out.zip'), format: AmqhoraArchive.zip, into: zipped), 2);
      expect({for (final n in c.children(zipped)) n.name}, {'${bom}a.txt', 'a.txt'});
      c.exchange.exportTo(at('out.sqlar'), format: AmqhoraArchive.sqlar, from: into);
      final out = sqlite3.open(at('out.sqlar'));
      addTearDown(out.close);
      expect(
        [for (final r in out.select('SELECT hex(name) AS h FROM sqlar ORDER BY 1')) r['h']],
        ['612E747874', 'EFBBBF612E747874'],
      );
    });
  });

  group('sealing stored content checks it first', () {
    // Decision F7: CORRUPT, and nothing written
    test('a plain comment or author that is not UTF-8: sealing fails with CORRUPT and changes nothing', () {
      for (final column in ['comment', 'created_by']) {
        final c = create('t.amqhora');
        c.encryption.addPassword('pw');
        final f = c.createFile('f');
        c.write(f, bytes('hello world'), mediaType: 'text/plain', comment: 'c', author: 'a');
        c.close();
        final (db, d) = openWithDb('t.amqhora');
        final trigger = db.select("SELECT sql FROM sqlite_schema WHERE name = 'versions_immutable'").single['sql'];
        db
          ..execute('DROP TRIGGER versions_immutable')
          ..execute("UPDATE versions SET $column = CAST(x'61ff' AS TEXT)")
          ..execute(trigger as String);
        d.encryption.unlock('pw');
        // as bytes: the damaged text does not read as a String
        String snapshot() => [
          for (final query in [
            'SELECT hex(id), hex(name), hex(name_mac) FROM nodes ORDER BY id',
            'SELECT hex(id), hex(blob_hash), hex(comment), hex(created_by) FROM versions ORDER BY id',
            'SELECT hex(hash), quote(encryption) FROM blobs ORDER BY hash',
          ])
            db.select(query).map((r) => r.values.join('|')).join('\n'),
        ].join('\n');
        final before = snapshot();
        expect(() => d.encryption.seal(NodeId.root), throwsAmqhora(AmqhoraErrorCode.corrupt), reason: column);
        expect(snapshot(), before, reason: column);
        d.close();
        File(at('t.amqhora')).deleteSync();
      }
    });

    /// A container with a password and a file [name] of 11 bytes in 3 chunks.
    (Database, AmqhoraContainer, NodeId) withContent({required bool sealed}) {
      final c = create('c.amqhora');
      c.encryption.addPassword('pw');
      final f = c.createFile('f');
      c.write(f, bytes('hello world'), mediaType: 'text/plain', sealing: sealed ? Sealing.sealed : Sealing.plain);
      c.close();
      final (db, d) = openWithDb('c.amqhora');
      d.encryption.unlock('pw');
      return (db, d, f);
    }

    test('damaged plain content: sealing fails with CORRUPT and changes nothing', () {
      for (final damage in [
        'UPDATE blob_chunks SET data = x\'00000000\' WHERE seq = 1',
        'DELETE FROM blob_chunks WHERE seq = 1; UPDATE blobs SET size = 7',
        'DELETE FROM blob_chunks WHERE seq = 2; UPDATE blobs SET size = 8',
        'UPDATE blobs SET size = 12',
      ]) {
        final (db, c, f) = withContent(sealed: false);
        db.execute(damage);
        final before = dumpForTesting(c);
        expect(() => c.encryption.seal(NodeId.root), throwsAmqhora(AmqhoraErrorCode.corrupt), reason: damage);
        expect(dumpForTesting(c), before, reason: damage);
        expect(c.node(f).isNameSealed, isFalse);
        c.close();
        File(at('c.amqhora')).deleteSync();
      }
    });

    test('compressed content: sealing fails with UNSUPPORTED_VERSION and changes nothing', () {
      final (db, c, _) = withContent(sealed: false);
      addTearDown(c.close);
      db.execute("UPDATE blobs SET compression = 'deflate'");
      final before = dumpForTesting(c);
      expect(() => c.encryption.seal(NodeId.root), throwsAmqhora(AmqhoraErrorCode.unsupportedVersion));
      expect(dumpForTesting(c), before);
    });

    test('a chunk longer than its size column: sealing fails with CORRUPT', () {
      final (db, c, _) = withContent(sealed: false);
      addTearDown(c.close);
      // the bytes still hash right, but the chunk list does not describe them
      db.execute("UPDATE blob_chunks SET data = x'68656c6c6f20' WHERE seq = 0");
      db.execute("UPDATE blob_chunks SET data = x'776f' WHERE seq = 1");
      final before = dumpForTesting(c);
      expect(() => c.encryption.seal(NodeId.root), throwsAmqhora(AmqhoraErrorCode.corrupt));
      expect(dumpForTesting(c), before);
    });

    test('damaged sealed content: replacing the data key fails with CORRUPT and changes nothing', () {
      for (final damage in [
        'DELETE FROM blob_chunks WHERE seq = 2; UPDATE blobs SET size = 8',
        'DELETE FROM blob_chunks WHERE seq = 0; UPDATE blobs SET size = 7',
      ]) {
        final (db, c, _) = withContent(sealed: true);
        db.execute(damage);
        final before = dumpForTesting(c);
        expect(() => c.encryption.rekeyWithPassword('new'), throwsAmqhora(AmqhoraErrorCode.corrupt), reason: damage);
        expect(dumpForTesting(c), before, reason: damage);
        c.encryption.lock();
        c.encryption.unlock('pw');
        c.close();
        File(at('c.amqhora')).deleteSync();
      }
    });

    test('a sealed name that is not UTF-8: replacing the data key fails with CORRUPT', () {
      create('c.amqhora').close();
      final (db, c) = openWithDb('c.amqhora');
      addTearDown(c.close);
      final raw = Uint8List.fromList(List.generate(32, (i) => i + 1));
      c.encryption.addKey(raw);
      final f = c.createFile('f', sealedName: true);
      final row = db.select('SELECT id, key_id, wrapped_key FROM encryption_keys').single;
      final sodium = Sodium.instance;
      final keyId = row['key_id'] as Uint8List;
      final dataKey = openWith(
        sodium,
        raw,
        keyId,
        sealContext('encryption_keys.wrapped_key', [row['id'] as Uint8List]),
        row['wrapped_key'] as Uint8List,
      )!;
      final key = DataKey(keyId, dataKey);
      db.execute('UPDATE nodes SET name = ? WHERE id = ?', [
        sealWith(
          sodium,
          Uint8List(24),
          key.seal,
          keyId,
          sealContext('nodes.name', [f.bytes]),
          Uint8List.fromList([0xff]),
        ),
        f.bytes,
      ]);
      expect(() => c.encryption.rekeyWithKey(Uint8List(32)), throwsAmqhora(AmqhoraErrorCode.corrupt));
    });
  });

  group('merge: same signature in both copies', () {
    test('the row that matches its version wins, in both directions', () {
      final c = create('base.amqhora');
      final f = c.createFile('f');
      final v = c.write(f, bytes('abc'), mediaType: 'text/plain');
      final sid = c.signatures.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)));
      c.close();
      final damaged = sqlite3.open(at('base.amqhora'));
      File(at('base.amqhora')).copySync(at('intact.amqhora'));
      damaged.execute("UPDATE signatures SET payload = x'ff'");
      damaged.close();
      for (final (into, from) in [('base', 'intact'), ('intact', 'base')]) {
        File(at('$into.amqhora')).copySync(at('x.amqhora'));
        File(at('$from.amqhora')).copySync(at('y.amqhora'));
        final (xdb, x) = openWithDb('x.amqhora');
        final (_, y) = openWithDb('y.amqhora');
        expect(x.merge(y), isEmpty, reason: '$into <- $from');
        expect(x.signatures.verify(sid), SignatureStatus.valid, reason: '$into <- $from');
        final before = xdb.select('SELECT total_changes()').first.values.first;
        expect(x.merge(y), isEmpty);
        expect(xdb.select('SELECT total_changes()').first.values.first, before);
        x.close();
        y.close();
        File(at('x.amqhora')).deleteSync();
        File(at('y.amqhora')).deleteSync();
      }
    });

    test('of two rows that both match or both do not, the larger wins, in both directions', () {
      final c = create('base.amqhora');
      final f = c.createFile('f');
      final v = c.write(f, bytes('abc'), mediaType: 'text/plain');
      c.signatures.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)), signer: 'a');
      c.close();
      File(at('base.amqhora')).copySync(at('other.amqhora'));
      final other = sqlite3.open(at('other.amqhora'));
      other.execute("UPDATE signatures SET signer = 'b'");
      other.close();
      final results = <String>[];
      for (final (into, from) in [('base', 'other'), ('other', 'base')]) {
        File(at('$into.amqhora')).copySync(at('x.amqhora'));
        File(at('$from.amqhora')).copySync(at('y.amqhora'));
        final (_, x) = openWithDb('x.amqhora');
        final (_, y) = openWithDb('y.amqhora');
        expect(x.merge(y), isEmpty);
        results.add(x.signatures.all.single.signer!);
        x.close();
        y.close();
        File(at('x.amqhora')).deleteSync();
        File(at('y.amqhora')).deleteSync();
      }
      expect(results, ['b', 'b']);
    });
  });

  group('merge: opaque values (decision G1) and damaged tombstones (G4)', () {
    /// A closed container "base.amqhora" with a password, a file with a
    /// version, returned as (file, version).
    (NodeId, VersionId) base() {
      final c = create('base.amqhora');
      final f = c.createFile('f');
      final v = c.write(f, bytes('abc'), mediaType: 'text/plain');
      c.encryption.addPassword('pw');
      c.close();
      return (f, v);
    }

    /// [name] as a copy of the base, unlocked.
    (Database, AmqhoraContainer) copy(String name) {
      File(at('base.amqhora')).copySync(at(name));
      final (db, c) = openWithDb(name);
      c.encryption.unlock('pw');
      return (db, c);
    }

    String raw(Database db, String query) =>
        db.select('SELECT typeof(v) AS t, hex(v) AS h FROM ($query)').map((r) => '${r['t']} ${r['h']}').join(',');

    // role, node property values, signer, key label and kdf_params need not
    // be UTF-8: they arrive byte for byte, and stay so the other way round
    test('values a merge only compares and copies arrive byte for byte', () {
      const bad = "CAST(x'61ff' AS TEXT)";
      final (f, v) = base();
      final hexF = f.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      for (final (name, damage, query) in <(String, void Function(Database, AmqhoraContainer), String)>[
        (
          'role',
          (db, _) => db.execute('UPDATE nodes SET role = $bad, changed_at = changed_at + 1000 WHERE id = ?', [f.bytes]),
          "SELECT role AS v FROM nodes WHERE id = x'$hexF'",
        ),
        (
          'node property value',
          (db, _) => db.execute("INSERT INTO node_properties VALUES (?, 'k', $bad)", [f.bytes]),
          'SELECT value AS v FROM node_properties',
        ),
        (
          'signer',
          (db, c) {
            c.signatures.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)), signer: 's');
            db.execute('UPDATE signatures SET signer = $bad');
          },
          'SELECT signer AS v FROM signatures',
        ),
        (
          'label',
          (db, _) => db.execute('UPDATE encryption_keys SET label = $bad'),
          'SELECT label AS v FROM encryption_keys',
        ),
        (
          'kdf_params',
          (db, c) {
            c.encryption.addPassword('pw2', label: 'second');
            db.execute(
              "UPDATE encryption_keys SET kdf_params = substr(kdf_params, 1, length(kdf_params) - 1) || "
              "', \"x\": \"' || $bad || '\"}' WHERE label = 'second'",
            );
          },
          "SELECT kdf_params AS v FROM encryption_keys WHERE label = 'second'",
        ),
      ]) {
        final (bdb, b) = copy('b.amqhora');
        damage(bdb, b);
        final want = raw(bdb, query);
        final (adb, a) = copy('a.amqhora');
        a.merge(b);
        expect(raw(adb, query), want, reason: '$name: merged in');
        final (_, r) = copy('r.amqhora');
        b.merge(r);
        expect(raw(bdb, query), want, reason: '$name: kept');
        for (final c in [a, b, r]) {
          c.close();
        }
        for (final n in ['a', 'b', 'r']) {
          File(at('$n.amqhora')).deleteSync();
        }
      }
    });

    test('of two labels of one key row the larger by bytes wins, in both directions', () {
      base();
      for (final (x, y, want) in [
        ("'a'", "'b'", 'text 62'),
        ("'b'", "'ab'", 'text 62'),
        ('NULL', "''", 'text '),
        ("CAST(x'ff' AS TEXT)", "'z'", 'text FF'),
      ]) {
        for (final flip in [false, true]) {
          final (adb, a) = copy('a.amqhora');
          final (bdb, b) = copy('b.amqhora');
          adb.execute('UPDATE encryption_keys SET label = ${flip ? y : x}');
          bdb.execute('UPDATE encryption_keys SET label = ${flip ? x : y}');
          a.merge(b);
          expect(raw(adb, 'SELECT label AS v FROM encryption_keys'), want, reason: '$x $y flip $flip');
          int changes() => adb.select('SELECT total_changes()').first.values.first as int;
          final before = changes();
          a.merge(b);
          expect(changes(), before, reason: '$x $y flip $flip: merging again wrote');
          a.close();
          b.close();
          File(at('a.amqhora')).deleteSync();
          File(at('b.amqhora')).deleteSync();
        }
      }
    });

    test('a version tombstone whose node_id is not 16 bytes is CORRUPT in a merge, either way', () {
      base();
      final (adb, a) = copy('a.amqhora');
      final (bdb, b) = copy('b.amqhora');
      addTearDown(a.close);
      addTearDown(b.close);
      bdb.execute("INSERT INTO tombstones VALUES (x'0b000000000000000000000000000001', 'version', x'0102', '1')");
      expect(() => a.merge(b), throwsAmqhora(AmqhoraErrorCode.corrupt));
      expect(() => b.merge(a), throwsAmqhora(AmqhoraErrorCode.corrupt));
      // the dump shows it as stored, as every implementation does
      expect((dumpForTesting(b)['tombstones'] as List).single['node'], '0102');
      expect(adb.select('SELECT count(*) AS n FROM tombstones').single['n'], 0);
    });
  });

  test('merge: node property numbers compare exactly, beyond 2^53', () {
    final c = create('base.amqhora');
    final f = c.createFile('f');
    c.close();
    File(at('base.amqhora')).copySync(at('a.amqhora'));
    File(at('base.amqhora')).copySync(at('b.amqhora'));
    void props(String name, List<Object?> values) {
      final db = sqlite3.open(at(name));
      for (final (i, v) in values.indexed) {
        db.execute('INSERT INTO node_properties (node_id, key, value) VALUES (?, ?, ?)', [f.bytes, 'k$i', v]);
      }
      db.close();
    }

    props('a.amqhora', [9007199254740993, 9007199254740992, -9007199254740993, 1, 9223372036854775807]);
    props('b.amqhora', [9007199254740992.0, 9007199254740992.0, -9007199254740992.0, 1.0, 9223372036854775807.0]);
    final results = <List<Object?>>[];
    for (final (into, from) in [('a', 'b'), ('b', 'a')]) {
      File(at('$into.amqhora')).copySync(at('x.amqhora'));
      final (xdb, x) = openWithDb('x.amqhora');
      final (_, y) = openWithDb('$from.amqhora');
      x.merge(y);
      // == of an int and a double is not exact in Dart: compare the text
      results.add([
        for (final r in xdb.select('SELECT typeof(value) || \' \' || value AS v FROM node_properties ORDER BY key'))
          r['v'],
      ]);
      x.close();
      y.close();
      File(at('x.amqhora')).deleteSync();
    }
    expect(results[0], results[1]);
    expect(results[0], [
      'integer 9007199254740993',
      'real 9007199254740992.0',
      'real -9007199254740992.0',
      'real 1.0',
      'real 9.2233720368547758e+18',
    ]);
  });

  group('deflated data that ends early or goes on after its end', () {
    final content = Uint8List.fromList(List.generate(100000, (i) => (i * i) % 251));
    final deflated = ZLibCodec(raw: true).encode(content);

    /// A ZIP file with one deflated entry "a" of [content] whose data is
    /// [data].
    String zipOf(String name, List<int> data) {
      final out = BytesBuilder();
      void u16(int v) => out.add([v & 0xff, v >> 8]);
      void u32(int v) => out.add([v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, v >> 24]);
      void fields() {
        u16(0x800);
        u16(8);
        u32(0); // time, date
        u32(crc32(content));
        u32(data.length);
        u32(content.length);
        u16(1);
        u16(0);
      }

      u32(0x04034b50);
      u16(20);
      fields();
      out
        ..addByte(0x61)
        ..add(data);
      final directory = out.length;
      u32(0x02014b50);
      u16(0x031e);
      u16(20);
      fields();
      for (var i = 0; i < 4; i++) {
        u16(0); // comment, disk, internal attributes, half the external ones
      }
      u16(0x81a4);
      u32(0);
      out.addByte(0x61);
      final end = out.length;
      u32(0x06054b50);
      u32(0);
      u16(1);
      u16(1);
      u32(end - directory);
      u32(directory);
      u16(0);
      File(at(name)).writeAsBytesSync(out.takeBytes());
      return at(name);
    }

    void tests() {
      test('is damaged in a ZIP file, even when it gives all the content', () {
        // the last byte only ends the stream: without it, all the content is there
        final cut = deflated.sublist(0, deflated.length - 1);
        expect(ZLibDecoder(raw: true).convert(cut), content);
        for (final (name, data) in [
          ('cut.zip', cut),
          ('trailing.zip', [...deflated, 0]),
          ('cut-more.zip', deflated.sublist(0, deflated.length - 10)),
        ]) {
          final zip = ZipReader(zipOf(name, data));
          addTearDown(zip.close);
          expect(() => zip.read(zip.entries.single).toList(), throwsA(isA<DamagedArchiveException>()), reason: name);
          final c = create('$name.amqhora');
          addTearDown(c.close);
          expect(
            () => c.exchange.importFrom(at(name), format: AmqhoraArchive.zip),
            throwsA(isA<DamagedArchiveException>()),
            reason: name,
          );
          expect(c.children(NodeId.root), isEmpty);
        }
        final zip = ZipReader(zipOf('ok.zip', deflated));
        addTearDown(zip.close);
        expect(zip.read(zip.entries.single).expand((p) => p).length, content.length);
      });

      test('raw and zlib streams: the end must be where the data ends', () {
        final z = ZLibCodec().encode(content);
        expect(inflate([z], raw: false, size: content.length).expand((p) => p).length, content.length);
        expect(
          () => inflate([z.sublist(0, z.length - 1)], raw: false, size: content.length).toList(),
          throwsA(isA<DamagedArchiveException>()),
        );
        expect(
          () => inflate(
            [
              z,
              [1],
            ],
            raw: false,
            size: content.length,
          ).toList(),
          throwsA(isA<DamagedArchiveException>()),
        );
        // in pieces of any size, also empty ones
        final pieces = [
          for (var i = 0; i < deflated.length; i += 333) deflated.sublist(i, min(i + 333, deflated.length)),
          <int>[],
        ];
        expect(inflate(pieces, raw: true, size: content.length).expand((p) => p), content);
        // empty content: one final, empty block; one that is not final is cut off
        expect(
          inflate(
            [
              [0x03, 0x00],
            ],
            raw: true,
            size: 0,
          ).toList(),
          isEmpty,
        );
        expect(
          () => inflate(
            [
              [0x02, 0x00],
            ],
            raw: true,
            size: 0,
          ).toList(),
          throwsA(isA<DamagedArchiveException>()),
        );
        expect(
          () => inflate(
            [
              [0xff, 0xff, 0xff],
            ],
            raw: true,
            size: 10,
          ).toList(),
          throwsA(isA<DamagedArchiveException>()),
        );
      });
    }

    for (final backend in InflateBackend.values) {
      group('inflating with ${backend.name}', () {
        setUp(() => useInflateBackendForTesting(backend));
        tearDown(() => useInflateBackendForTesting(null));
        tests();
      }, skip: availableInflateBackends.contains(backend) ? false : '${backend.name} is not available here');
    }
  });

  group('ZIP files this reader does not support', () {
    /// A ZIP with the entries [names]; [patch] changes its bytes.
    String zipWith(String file, List<String> names, void Function(Uint8List data, ByteData view) patch) {
      final path = at(file);
      final w = ZipWriter(path);
      for (final n in names) {
        w.add(ZipEntry(n, 1704067200000, bytes(n)));
      }
      w.close();
      final data = File(path).readAsBytesSync();
      patch(data, ByteData.sublistView(data));
      File(path).writeAsBytesSync(data);
      return path;
    }

    /// Replaces the tag of the timestamp extra field (0x5455) after each
    /// header with signature [header] by the ZIP64 tag 0x0001.
    void zip64Tag(Uint8List data, ByteData view, int header) {
      for (var i = 0; i + 4 <= data.length; i++) {
        if (view.getUint32(i, Endian.little) != header) continue;
        final at = header == 0x02014b50
            ? i + 46 + view.getUint16(i + 28, Endian.little)
            : i + 30 + view.getUint16(i + 26, Endian.little);
        expect(view.getUint16(at, Endian.little), 0x5455);
        view.setUint16(at, 0x0001, Endian.little);
      }
    }

    test('an entry with a ZIP64 extra field in the directory', () {
      final path = zipWith('z.zip', ['a'], (d, v) => zip64Tag(d, v, 0x02014b50));
      expect(
        () => ZipReader(path),
        throwsA(isA<DamagedArchiveException>().having((e) => e.message, 'message', contains('ZIP64'))),
      );
    });

    test('an entry with a ZIP64 extra field in its local header', () {
      final path = zipWith('z.zip', ['a'], (d, v) => zip64Tag(d, v, 0x04034b50));
      final c = create('c.amqhora');
      addTearDown(c.close);
      expect(
        () => c.exchange.importFrom(path, format: AmqhoraArchive.zip),
        throwsA(isA<DamagedArchiveException>().having((e) => e.message, 'message', contains('ZIP64'))),
      );
      expect(c.children(NodeId.root), isEmpty);
    });

    test('an end record that counts other entries than the directory holds', () {
      for (final count in [1, 3]) {
        final path = zipWith('z$count.zip', ['a', 'b'], (data, view) {
          final end = data.length - 22;
          expect(view.getUint32(end, Endian.little), 0x06054b50);
          view.setUint16(end + 8, count, Endian.little);
          view.setUint16(end + 10, count, Endian.little);
        });
        expect(() => ZipReader(path), throwsA(isA<DamagedArchiveException>()), reason: '$count');
      }
    });
  });

  group('import and export details', () {
    test('mediaTypeOf runs for every file before the import, on the container as it was', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      final folder = _writeFolder(at('in'), {'a.txt': 'a', 'd/b.txt': 'b'});
      final seen = <String, int>{};
      c.exchange.importFrom(
        folder,
        format: AmqhoraArchive.folder,
        mediaTypeOf: (path) {
          seen[path] = c.children(NodeId.root).length;
          return 'text/plain';
        },
      );
      expect(seen, {'a.txt': 0, 'd/b.txt': 0});
      expect(c.read(c.nodeAt('d/b.txt').id), bytes('b'));
    });

    test('an SQLite Archive gets times before 1970 rounded down to seconds', () {
      final c = createContainerForTesting(
        at('c.amqhora'),
        clock: _FixedClock(DateTime.fromMillisecondsSinceEpoch(-1500, isUtc: true)),
        ids: UuidV7Source(),
      );
      addTearDown(c.close);
      c.write(c.createFile('f'), bytes('x'), mediaType: 'text/plain');
      c.exchange.exportTo(at('out.sqlar'), format: AmqhoraArchive.sqlar);
      final out = sqlite3.open(at('out.sqlar'));
      addTearDown(out.close);
      expect(out.select('SELECT mtime FROM sqlar').single['mtime'], -2);
    });
  });
}

final class _FixedClock implements Clock {
  _FixedClock(this.time);
  final DateTime time;

  @override
  DateTime now() => time;
}

final class _CountingRandom implements RandomSource {
  var count = 0;
  var _next = 0;

  @override
  Uint8List bytes(int length) {
    count += length;
    return Uint8List.fromList([for (var i = 0; i < length; i++) (_next++ * 151 + 7) & 0xff]);
  }
}

final class _CountingIds implements IdSource {
  final _inner = UuidV7Source();
  var count = 0;
  var fail = false;

  @override
  NodeId next() {
    if (fail) throw StateError('no IDs');
    count++;
    return _inner.next();
  }
}

/// A 1×1 PNG (only the signature matters to the library).
final _png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 0]);

String _writeFolder(String root, Map<String, String> files) {
  for (final MapEntry(:key, :value) in files.entries) {
    File(p.joinAll([root, ...key.split('/')]))
      ..createSync(recursive: true)
      ..writeAsStringSync(value);
  }
  return root;
}

/// Random bytes that throw while [fail] is set.
final class _FailingRandom implements RandomSource {
  var fail = false;
  final _random = SecureRandomSource();

  @override
  Uint8List bytes(int length) => fail ? throw StateError('the random source failed') : _random.bytes(length);
}

/// IDs that throw while [fail] is set.
final class _FailingIds implements IdSource {
  var fail = false;
  final _ids = UuidV7Source();

  @override
  NodeId next() => fail ? throw StateError('the ID source failed') : _ids.next();
}

/// New IDs, the last of them noted.
final class _LastIds implements IdSource {
  final _ids = UuidV7Source();
  NodeId? last;

  @override
  NodeId next() => last = _ids.next();
}

/// Random bytes that note each draw's length and whether the write lock of
/// the file at [path] was taken at that moment.
final class _WatchingRandom implements RandomSource {
  _WatchingRandom(this.path);

  final String path;
  final draws = <(int, bool)>[];
  final _random = SecureRandomSource();

  /// Called after each draw is noted.
  void Function()? onDraw;

  @override
  Uint8List bytes(int length) {
    draws.add((length, _writeLocked()));
    onDraw?.call();
    return _random.bytes(length);
  }

  bool _writeLocked() {
    if (!File(path).existsSync()) return false;
    final other = sqlite3.open(path);
    try {
      other.execute('PRAGMA busy_timeout = 0');
      other.execute('BEGIN IMMEDIATE');
      other.execute('ROLLBACK');
      return false;
    } on SqliteException {
      return true;
    } finally {
      other.close();
    }
  }
}
