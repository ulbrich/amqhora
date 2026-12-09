// Untrusted input, transactions and concurrency: what a review found and
// what keeps it fixed.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/src/encryption.dart' show DataKey, openWith, sealContext, sealWith;
import 'package:amqhora/src/zip.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Matcher throwsAmqhora(AmqhoraErrorCode code) => throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', code));

Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  late Directory dir;
  String at(String name) => p.join(dir.path, name);

  setUp(() => dir = Directory.systemTemp.createTempSync('amqhora_hardening_'));
  tearDown(() => dir.deleteSync(recursive: true));

  AmqhoraContainer create(String name, {int chunkSize = 4, RandomSource? random, IdSource? ids}) =>
      createContainer(at(name), chunkSize: chunkSize, argon2MemoryKiB: 8, argon2Passes: 1, random: random, ids: ids);

  /// A container on a database the test can also use directly.
  (Database, AmqhoraContainer) openWithDb(String name) {
    final db = sqlite3.open(at(name));
    return (db, AmqhoraContainer.open(db, ownsDatabase: true, argon2MemoryKiB: 8, argon2Passes: 1));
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
      }, throwsFormatException);
      expect(seen, lessThanOrEqualTo(1000));
      expect(() => inflate([compressed], raw: true, size: (16 << 20) + 1).toList(), throwsFormatException);
      expect(inflate([compressed], raw: true, size: 16 << 20).fold(0, (n, p) => n + p.length), 16 << 20);
    });

    test('a ZIP entry larger than it claims is refused without filling memory', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      final path = bomb('bomb.zip', 32 << 20, declared: 1000);
      expect(() => c.importFrom(path, format: AmqhoraArchive.zip), throwsFormatException);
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
      expect(zip.check, throwsFormatException);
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
      expect(c.importFrom(at('names.zip'), format: AmqhoraArchive.zip), 2);
      expect(c.nodeAt('café.txt'), isNotNull);
      expect(c.nodeAt('é'), isNotNull);
    });

    test('a ZIP with data in front or a second end record is damaged', () {
      final c = create('layout.amqhora');
      addTearDown(c.close);
      (ZipWriter(at('ok.zip'))..add(ZipEntry('a.txt', 1704067200000, bytes('x')))).close();
      final good = File(at('ok.zip')).readAsBytesSync();
      File(at('front.zip')).writeAsBytesSync([...List.filled(100, 0), ...good]);
      expect(() => c.importFrom(at('front.zip'), format: AmqhoraArchive.zip), throwsFormatException);
      // a comment that does not reach the end of the file
      final short = Uint8List.fromList(good)..[good.length - 2] = 5;
      File(at('comment.zip')).writeAsBytesSync(short);
      expect(() => c.importFrom(at('comment.zip'), format: AmqhoraArchive.zip), throwsFormatException);
      expect(c.children(NodeId.root), isEmpty);
    });

    test('large entries import chunk by chunk and read back', () {
      final c = create('c.amqhora', chunkSize: 1 << 16);
      addTearDown(c.close);
      final content = Uint8List.fromList(List.generate(300000, (i) => (i * 31) % 251));
      (ZipWriter(at('big.zip'))..add(ZipEntry('d/big.bin', 1704067200000, content))).close();
      expect(c.importFrom(at('big.zip'), format: AmqhoraArchive.zip), 1);
      expect(c.read(c.nodeAt('d/big.bin')!.id), content);
      _writeFolder(at('src'), {'x/y.txt': 'from a folder'});
      expect(c.importFrom(at('src'), format: AmqhoraArchive.folder), 1);
      expect(utf8.decode(c.read(c.nodeAt('x/y.txt')!.id)!), 'from a folder');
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
      expect(() => c.importFrom(at('bomb.sqlar'), format: AmqhoraArchive.sqlar), throwsFormatException);
      expect(c.children(NodeId.root), isEmpty);
    });

    test('an sqlar that is a view or holds values of the wrong type is refused', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      final view = sqlite3.open(at('view.sqlar'))
        ..execute("CREATE VIEW sqlar AS SELECT 'a' AS name, 33188 AS mode, 0 AS mtime, 1 AS sz, x'41' AS data");
      view.close();
      expect(() => c.importFrom(at('view.sqlar'), format: AmqhoraArchive.sqlar), throwsFormatException);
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
        expect(() => c.importFrom(at(name), format: AmqhoraArchive.sqlar), throwsFormatException, reason: '$row');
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
        expect(c.importFrom(at('nocase$k.sqlar'), format: AmqhoraArchive.sqlar), 3, reason: table);
        for (final (name, data) in [('a.txt', 'lower'), ('A.TXT', 'UPPER'), ('A.txt', 'mixed')]) {
          expect(utf8.decode(c.read(c.nodeAt(name)!.id)!), data, reason: '$table: $name');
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
      expect(() => c.importFrom(at('twice.sqlar'), format: AmqhoraArchive.sqlar), throwsFormatException);
      expect(c.children(NodeId.root), isEmpty);
    });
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
      expect(() => c.importFrom(at(name), format: format), throwsAmqhora(AmqhoraErrorCode.nestedTooDeep), reason: name);
      expect(c.children(NodeId.root), isEmpty, reason: name);
    }
  });

  group('the data key and transactions', () {
    /// A closed container with a password whose kdf_params get the member
    /// "x" with the value of the SQL expression [member].
    String kdfContainer(String member) {
      create('k.amqhora')
        ..addPassword('pw')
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
        final c = AmqhoraContainer.open(sqlite3.open(path), ownsDatabase: true, argon2MemoryKiB: 8, argon2Passes: 1);
        c.unlock('pw');
        c.close();
        File(path).deleteSync();
      }
    });

    test('kdf_params that are not UTF-8 anywhere, also in an ignored member, are CORRUPT', () {
      final c = AmqhoraContainer.open(
        sqlite3.open(kdfContainer("CAST(x'22ff22' AS TEXT)")),
        ownsDatabase: true,
        argon2MemoryKiB: 8,
        argon2Passes: 1,
      );
      addTearDown(c.close);
      expect(() => c.unlock('pw'), throwsAmqhora(AmqhoraErrorCode.corrupt));
    });

    test('replacing or creating the data key inside a caller transaction is refused', () {
      create('k.amqhora').close();
      final (kdb, k) = openWithDb('k.amqhora');
      addTearDown(k.close);
      kdb.execute('BEGIN');
      expect(() => k.addPassword('first'), throwsStateError);
      kdb.execute('ROLLBACK');
      k.addPassword('pw');
      final f = k.createFile('f');
      k.write(f, bytes('secret'), mediaType: 'text/plain', sealed: true);
      kdb.execute('BEGIN');
      k.addPassword('second'); // the data key stays: fine inside a transaction
      expect(() => k.rekeyWithPassword('new'), throwsStateError);
      kdb.execute('ROLLBACK');
      expect(utf8.decode(k.read(f)!), 'secret');
      k.lock();
      k.unlock('pw');
      expect(utf8.decode(k.read(f)!), 'secret');
    });

    test('a merge that would take the other copy\'s key inside a caller transaction is refused', () {
      final a = create('a.amqhora')..addPassword('pw');
      a.close();
      File(at('a.amqhora')).copySync(at('b.amqhora'));
      final (db, x) = openWithDb('a.amqhora');
      addTearDown(x.close);
      final y = openContainer(at('b.amqhora'), argon2MemoryKiB: 8, argon2Passes: 1)..unlock('pw');
      addTearDown(y.close);
      db.execute('BEGIN');
      expect(() => x.merge(y), throwsStateError);
      db.execute('ROLLBACK');
      expect(x.isUnlocked, isFalse);
      x.merge(y);
      expect(x.isUnlocked, isTrue);
    });
  });

  group('streams', () {
    Future<List<int>> all(Stream<Uint8List> s) => s.fold(<int>[], (a, b) => a..addAll(b));

    Future<Object?> streamWith(AmqhoraContainer c, NodeId f, void Function() between) async {
      final source = StreamController<List<int>>();
      final writing = c
          .writeStream(f, source.stream, mediaType: 'text/plain', sealed: true)
          .then<Object?>((v) => v, onError: (Object e) => e);
      source.add(bytes('abcdefgh'));
      await Future<void>.delayed(Duration.zero);
      between();
      source.add(bytes('ijklmnop'));
      await source.close();
      return writing;
    }

    test('locking and unlocking during a sealed stream changes nothing', () async {
      final c = create('c.amqhora')..addPassword('pw');
      addTearDown(c.close);
      final f = c.createFile('f');
      final result = await streamWith(c, f, () {
        c.lock();
        c.unlock('pw');
      });
      expect(result, isA<VersionId>());
      expect(utf8.decode(c.read(f)!), 'abcdefghijklmnop');
      expect(c.check(), isEmpty);
    });

    test('a sealed stream ends with LOCKED if the key went or changed', () async {
      final c = create('c.amqhora')..addPassword('pw');
      addTearDown(c.close);
      final f = c.createFile('f');
      expect(
        await streamWith(c, f, c.lock),
        isA<AmqhoraException>().having((e) => e.code, 'code', AmqhoraErrorCode.locked),
      );
      c.unlock('pw');
      expect(
        await streamWith(c, f, () => c.rekeyWithPassword('new')),
        isA<AmqhoraException>().having((e) => e.code, 'code', AmqhoraErrorCode.locked),
      );
      expect(c.versions(f), isEmpty);
    });

    test('staging a sealed stream takes nothing from the container\'s random source', () async {
      final r1 = _CountingRandom(), r2 = _CountingRandom();
      final a = create('a.amqhora', random: r1)..addPassword('pw');
      final b = create('b.amqhora', random: r2)..addPassword('pw');
      addTearDown(a.close);
      addTearDown(b.close);
      final content = bytes('0123456789abcdef!');
      a.write(a.createFile('f'), content, mediaType: 'text/plain', sealed: true);
      await b.writeStream(b.createFile('f'), Stream.value(content), mediaType: 'text/plain', sealed: true);
      expect(r2.count, r1.count);
    });

    test('content that goes while it is read is reported as changed, not damaged', () async {
      final c = create('c.amqhora')..addPassword('pw');
      addTearDown(c.close);
      final f = c.createFile('f');
      c.write(f, bytes('0123456789abcdef'), mediaType: 'text/plain');
      final reading = StreamIterator(c.openRead(f));
      expect(await reading.moveNext(), isTrue);
      c.seal(f); // the plain content is deleted at once
      Object? error;
      try {
        while (await reading.moveNext()) {}
      } catch (e) {
        error = e;
      }
      expect(error, isA<StateError>());
      expect(utf8.decode(await all(c.openRead(f))), '0123456789abcdef');
    });
  });

  group('export', () {
    test('an exported folder has the usual permissions, not those of a temporary folder', () {
      final c = create('perm.amqhora');
      addTearDown(c.close);
      c.createFolder('x');
      c.exportTo(at('perm'), format: AmqhoraArchive.folder);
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
            () => c.exportTo(at('out'), format: AmqhoraArchive.folder),
            throwsA(isA<FileSystemException>()),
            reason: name,
          );
          expect(FileSystemEntity.typeSync(at('out')), FileSystemEntityType.notFound, reason: name);
          // an archive keeps any name
          c.exportTo(at('out.zip'), format: AmqhoraArchive.zip);
          File(at('out.zip')).deleteSync();
        } finally {
          c.close();
        }
      }
    });

    test('names that differ only in case are refused for a folder', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      final d = c.createFolder('Docs');
      c.write(c.createFile('Read.me', parent: d), bytes('1'), mediaType: 'text/plain');
      c.write(c.createFile('read.ME', parent: d), bytes('2'), mediaType: 'text/plain');
      expect(() => c.exportTo(at('out'), format: AmqhoraArchive.folder), throwsA(isA<FileSystemException>()));
      expect(FileSystemEntity.typeSync(at('out')), FileSystemEntityType.notFound);
    });

    test('an existing folder or file at the target survives a failed export', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      c.write(c.createFile('a'), bytes('a'), mediaType: 'text/plain');
      _writeFolder(at('out'), {'keep.txt': 'mine'});
      for (final format in AmqhoraArchive.values) {
        expect(() => c.exportTo(at('out'), format: format), throwsA(isA<FileSystemException>()));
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
      c.write(c.createFile('a', parent: d), bytes('a'), mediaType: 'text/plain');
      c.softDelete(d);
      expect(
        () => c.exportTo(at('out'), format: AmqhoraArchive.folder, from: d),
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
      expect(() => c.exportCleanCopy(at('taken')), throwsA(isA<FileSystemException>()));
      expect(ids.count, before);
      ids.fail = true;
      expect(() => c.exportCleanCopy(at('copy.amqhora')), throwsStateError);
      expect(dir.listSync().map((e) => p.basename(e.path)).toSet(), {'c.amqhora', 'taken'});
      ids.fail = false;
      c.exportCleanCopy(at('copy.amqhora'));
      final copy = openContainer(at('copy.amqhora'));
      expect(copy.check(), isEmpty);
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
        c.setPreview(f, _png, maxPx: 16);
      }
      c.purge(c.createFile('gone'));
      c.setProperty('k', 'v');
      c.gcBlobs(); // a merge keeps only content a version uses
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
      b.purge(g);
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
      final sid = b.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)));
      bdb.execute("UPDATE signatures SET payload = x'ff'");
      expect(a.merge(b), [AmqhoraConflict(AmqhoraConflictKind.unsigned, sid)]);
      expect(a.signatures(), isEmpty);
    });

    test('version strings with numbers of any size', () {
      final c = create('base.amqhora');
      final f = c.createFile('f');
      c.setKeepCopies(f, copies: null);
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
      c.addPassword('pw');
      c.close();
      final db = sqlite3.open(at('k.amqhora'));
      db.execute(
        "UPDATE encryption_keys SET kdf_params = json_set(kdf_params, '\$.salt', "
        "'+' || substr(json_extract(kdf_params, '\$.salt'), 2))",
      );
      db.close();
      final (_, k) = openWithDb('k.amqhora');
      addTearDown(k.close);
      expect(() => k.unlock('pw'), throwsAmqhora(AmqhoraErrorCode.corrupt));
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
      final dumped = [for (final t in a.dump()['tombstones'] as List) (t as Map)['version']];
      expect(dumped, contains('\uFEFF1'));
      expect(a.merge(b), isEmpty);
      expect(a.versions(f).single.label, '1');
    });
  });

  group('messages and checks', () {
    test('sealed names never show in messages', () {
      final c = create('c.amqhora')..addPassword('pw');
      addTearDown(c.close);
      final secret = c.createFolder('SECRET-FOLDER', sealedName: true);
      final file = c.createFile('SECRET-FILE', sealedName: true);
      c.setWritable(file, writable: false);
      final c2 = c.createFile('other');
      for (final op in <void Function()>[
        () => c.createFile('x', parent: file),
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

    test('a broken reference of a table without row IDs names the table and what is missing', () {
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
      final detail = d.check().single.detail;
      expect(detail, allOf(contains('node_properties'), contains('nodes'), isNot(contains('null'))));
    });
  });

  // utf8.decode drops a leading U+FEFF, and package:sqlite3 decodes text
  // with it; names and other text are bytes (README 2.2).
  group('text that starts with U+FEFF', () {
    const bom = '﻿';
    String hexOf(Database db, String sql, List<Object?> args) => db.select(sql, args).first.values.first as String;

    test('a name with it is another name than the one without', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      final a = c.createFile('${bom}plain'), b = c.createFile('plain');
      expect(c.node(a)!.name, '${bom}plain');
      expect([for (final n in c.children(NodeId.root)) n.name], ['plain', '${bom}plain']);
      expect(c.nodeAt('${bom}plain')!.id, a);
      expect(c.nodeAt('plain')!.id, b);
      expect(c.pathOf(a), '${bom}plain');
      expect(() => c.rename(b, '${bom}plain'), throwsAmqhora(AmqhoraErrorCode.nameTaken));
      expect([for (final n in c.dump()['nodes'] as List) (n as Map)['name']], containsAll(['plain', '${bom}plain']));
      final copy = c.copy(a, into: c.createFolder('d'));
      expect(c.node(copy)!.name, '${bom}plain');
    });

    test('comments, authors, properties, labels and signers keep it', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      c.addPassword('pw', label: '${bom}label');
      final f = c.createFile('f');
      final v = c.write(f, bytes('x'), mediaType: 'text/plain', comment: '${bom}note', createdBy: '${bom}me');
      expect(c.version(v)!.comment, '${bom}note');
      expect(c.version(v)!.createdBy, '${bom}me');
      final sid = c.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)), signer: '${bom}signer');
      expect(c.verify(sid), SignatureStatus.valid);
      expect(c.signatures().single.signer, '${bom}signer');
      final s = c.createFile('s');
      final w = c.write(s, bytes('y'), mediaType: 'text/plain', comment: '${bom}sealed', sealed: true);
      expect(c.version(w)!.comment, '${bom}sealed');
      expect(c.verify(c.signVersion(s, w, AmqhoraSigningKey(Uint8List(32)))), SignatureStatus.valid);
      c.setProperty('${bom}k', '${bom}v');
      c.setProperty('k', 'w');
      expect(c.properties, {'k': 'w', '${bom}k': '${bom}v'});
      expect(c.property('${bom}k'), '${bom}v');
      expect(c.keys().single.label, '${bom}label');
    });

    test('replacing the data key keeps a sealed name with it', () {
      create('c.amqhora').close();
      final (db, c) = openWithDb('c.amqhora');
      addTearDown(c.close);
      c.addPassword('pw');
      final sealed = c.createFile('${bom}secret', sealedName: true);
      c.rekeyWithPassword('pw2');
      expect(c.node(sealed)!.name, '${bom}secret');
      // the MAC is that of the name with U+FEFF
      expect(() => c.createFile('${bom}secret', sealedName: true), throwsAmqhora(AmqhoraErrorCode.nameTaken));
      c.createFile('secret', sealedName: true);
      c.lock();
      c.unlock('pw2');
      expect(c.node(sealed)!.name, '${bom}secret');
      expect(hexOf(db, 'SELECT count(*) || \'\' FROM nodes', []), '3');
    });

    test('a merge keeps it and finds no conflict', () {
      final c = create('base.amqhora');
      c.addPassword('pw');
      final f = c.createFile('${bom}plain');
      final s = c.createFile('${bom}secret', sealedName: true);
      final v = c.write(f, bytes('x'), mediaType: 'text/plain', comment: '${bom}note', createdBy: '${bom}me');
      c.write(s, bytes('y'), mediaType: 'text/plain', comment: '${bom}sealed', sealed: true);
      c.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)), signer: '${bom}signer');
      c.setProperty('${bom}k', '${bom}v');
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
        a.unlock('pw');
        b.unlock('pw');
        int changes() => adb.select('SELECT total_changes()').first.values.first as int;
        final before = changes();
        expect(a.merge(b), isEmpty, reason: '$into <- $from');
        expect(changes(), before, reason: 'identical copies');
        final plain = b.createFile('plain');
        expect(a.merge(b), isEmpty);
        expect(a.node(f)!.name, '${bom}plain');
        expect(a.node(plain)!.name, 'plain');
        expect(a.node(s)!.name, '${bom}secret');
        expect(a.version(v)!.comment, '${bom}note');
        expect(a.properties, {'${bom}k': '${bom}v'});
        expect(a.keys().single.label, '${bom}label');
        expect(a.signatures().single.signer, '${bom}signer');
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
      expect(c.importFrom(at('in.sqlar'), format: AmqhoraArchive.sqlar, into: into), 2);
      expect({for (final n in c.children(into)) n.name}, {'${bom}a.txt', 'a.txt'});
      c.exportTo(at('out.zip'), format: AmqhoraArchive.zip, from: into);
      final zipped = c.createFolder('zip');
      expect(c.importFrom(at('out.zip'), format: AmqhoraArchive.zip, into: zipped), 2);
      expect({for (final n in c.children(zipped)) n.name}, {'${bom}a.txt', 'a.txt'});
      c.exportTo(at('out.sqlar'), format: AmqhoraArchive.sqlar, from: into);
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
        c.addPassword('pw');
        final f = c.createFile('f');
        c.write(f, bytes('hello world'), mediaType: 'text/plain', comment: 'c', createdBy: 'a');
        c.close();
        final (db, d) = openWithDb('t.amqhora');
        final trigger = db.select("SELECT sql FROM sqlite_schema WHERE name = 'versions_immutable'").single['sql'];
        db
          ..execute('DROP TRIGGER versions_immutable')
          ..execute("UPDATE versions SET $column = CAST(x'61ff' AS TEXT)")
          ..execute(trigger as String);
        d.unlock('pw');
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
        expect(() => d.seal(NodeId.root), throwsAmqhora(AmqhoraErrorCode.corrupt), reason: column);
        expect(snapshot(), before, reason: column);
        d.close();
        File(at('t.amqhora')).deleteSync();
      }
    });

    /// A container with a password and a file [name] of 11 bytes in 3 chunks.
    (Database, AmqhoraContainer, NodeId) withContent({required bool sealed}) {
      final c = create('c.amqhora');
      c.addPassword('pw');
      final f = c.createFile('f');
      c.write(f, bytes('hello world'), mediaType: 'text/plain', sealed: sealed);
      c.close();
      final (db, d) = openWithDb('c.amqhora');
      d.unlock('pw');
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
        final before = c.dump();
        expect(() => c.seal(NodeId.root), throwsAmqhora(AmqhoraErrorCode.corrupt), reason: damage);
        expect(c.dump(), before, reason: damage);
        expect(c.node(f)!.isNameSealed, isFalse);
        c.close();
        File(at('c.amqhora')).deleteSync();
      }
    });

    test('compressed content: sealing fails with UNSUPPORTED_VERSION and changes nothing', () {
      final (db, c, _) = withContent(sealed: false);
      addTearDown(c.close);
      db.execute("UPDATE blobs SET compression = 'deflate'");
      final before = c.dump();
      expect(() => c.seal(NodeId.root), throwsAmqhora(AmqhoraErrorCode.unsupportedVersion));
      expect(c.dump(), before);
    });

    test('a chunk longer than its size column: sealing fails with CORRUPT', () {
      final (db, c, _) = withContent(sealed: false);
      addTearDown(c.close);
      // the bytes still hash right, but the chunk list does not describe them
      db.execute("UPDATE blob_chunks SET data = x'68656c6c6f20' WHERE seq = 0");
      db.execute("UPDATE blob_chunks SET data = x'776f' WHERE seq = 1");
      final before = c.dump();
      expect(() => c.seal(NodeId.root), throwsAmqhora(AmqhoraErrorCode.corrupt));
      expect(c.dump(), before);
    });

    test('damaged sealed content: replacing the data key fails with CORRUPT and changes nothing', () {
      for (final damage in [
        'DELETE FROM blob_chunks WHERE seq = 2; UPDATE blobs SET size = 8',
        'DELETE FROM blob_chunks WHERE seq = 0; UPDATE blobs SET size = 7',
      ]) {
        final (db, c, _) = withContent(sealed: true);
        db.execute(damage);
        final before = c.dump();
        expect(() => c.rekeyWithPassword('new'), throwsAmqhora(AmqhoraErrorCode.corrupt), reason: damage);
        expect(c.dump(), before, reason: damage);
        c.lock();
        c.unlock('pw');
        c.close();
        File(at('c.amqhora')).deleteSync();
      }
    });

    test('a sealed name that is not UTF-8: replacing the data key fails with CORRUPT', () {
      create('c.amqhora').close();
      final (db, c) = openWithDb('c.amqhora');
      addTearDown(c.close);
      final raw = Uint8List.fromList(List.generate(32, (i) => i + 1));
      c.addKey(raw);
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
      expect(() => c.rekeyWithKey(Uint8List(32)), throwsAmqhora(AmqhoraErrorCode.corrupt));
    });
  });

  group('merge: same signature in both copies', () {
    test('the row that matches its version wins, in both directions', () {
      final c = create('base.amqhora');
      final f = c.createFile('f');
      final v = c.write(f, bytes('abc'), mediaType: 'text/plain');
      final sid = c.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)));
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
        expect(x.verify(sid), SignatureStatus.valid, reason: '$into <- $from');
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
      c.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)), signer: 'a');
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
        results.add(x.signatures().single.signer!);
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
      c.addPassword('pw');
      c.close();
      return (f, v);
    }

    /// [name] as a copy of the base, unlocked.
    (Database, AmqhoraContainer) copy(String name) {
      File(at('base.amqhora')).copySync(at(name));
      final (db, c) = openWithDb(name);
      c.unlock('pw');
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
            c.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)), signer: 's');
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
            c.addPassword('pw2', label: 'second');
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
      expect((b.dump()['tombstones'] as List).single['node'], '0102');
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
        throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('ZIP64'))),
      );
    });

    test('an entry with a ZIP64 extra field in its local header', () {
      final path = zipWith('z.zip', ['a'], (d, v) => zip64Tag(d, v, 0x04034b50));
      final c = create('c.amqhora');
      addTearDown(c.close);
      expect(
        () => c.importFrom(path, format: AmqhoraArchive.zip),
        throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('ZIP64'))),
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
        expect(() => ZipReader(path), throwsFormatException, reason: '$count');
      }
    });
  });

  group('import and export details', () {
    test('mediaTypeOf runs for every file before the import, on the container as it was', () {
      final c = create('c.amqhora');
      addTearDown(c.close);
      final folder = _writeFolder(at('in'), {'a.txt': 'a', 'd/b.txt': 'b'});
      final seen = <String, int>{};
      c.importFrom(
        folder,
        format: AmqhoraArchive.folder,
        mediaTypeOf: (path) {
          seen[path] = c.children(NodeId.root).length;
          return 'text/plain';
        },
      );
      expect(seen, {'a.txt': 0, 'd/b.txt': 0});
      expect(c.read(c.nodeAt('d/b.txt')!.id), bytes('b'));
    });

    test('an SQLite Archive gets times before 1970 rounded down to seconds', () {
      final c = createContainer(
        at('c.amqhora'),
        clock: _FixedClock(DateTime.fromMillisecondsSinceEpoch(-1500, isUtc: true)),
        ids: UuidV7Source(),
      );
      addTearDown(c.close);
      c.write(c.createFile('f'), bytes('x'), mediaType: 'text/plain');
      c.exportTo(at('out.sqlar'), format: AmqhoraArchive.sqlar);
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
