// Damaged files and edge cases whose handling every implementation agrees
// on (SPECIFICATION R10, R13, 2.2, 2.9, 2.13): what the reviews of the Go, Rust and
// Dart libraries found, and what keeps this library in line with the others.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:amqhora/src/encryption.dart' show DataKey, openWith, sealContext, sealWith;
import 'package:amqhora/src/modified.dart';
import 'package:amqhora/src/zip.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Matcher throwsAmqhora(AmqhoraErrorCode code) => throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', code));

Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));

/// Runs [sql] on [db] with the triggers [names] dropped, then puts them back.
void withoutTriggers(Database db, List<String> names, List<String> sql) {
  final saved = [
    for (final n in names)
      db.select("SELECT sql FROM sqlite_schema WHERE type = 'trigger' AND name = ?", [n]).single['sql'] as String,
  ];
  db.execute('BEGIN');
  for (final n in names) {
    db.execute('DROP TRIGGER $n');
  }
  for (final s in sql) {
    db.execute(s);
  }
  for (final s in saved) {
    db.execute(s);
  }
  db.execute('COMMIT');
}

/// The ID whose last four bytes hold [k], as the crafted files of the other
/// implementations' tests write it.
NodeId chainId(int k) {
  final b = Uint8List(16)..[0] = 0x7f;
  ByteData.sublistView(b).setUint32(12, k);
  return NodeId.fromBytes(b);
}

/// Inserts folders named [name] into the container at [path], without the
/// checks of the library: each of [links] is a node and its parent.
void insertFolders(String path, String Function(int k) name, Iterable<(int, int?)> links) {
  final db = sqlite3.open(path)..execute('PRAGMA foreign_keys = OFF');
  db.execute('BEGIN');
  final insert = db.prepare(
    "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) VALUES (?, ?, 'folder', ?, 0, 0, 0)",
  );
  for (final (k, parent) in links) {
    insert.execute([chainId(k).bytes, (parent == null ? NodeId.root : chainId(parent)).bytes, name(k)]);
  }
  insert.close();
  db
    ..execute('COMMIT')
    ..close();
}

String hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  late Directory dir;
  String at(String name) => p.join(dir.path, name);

  setUp(() => dir = Directory.systemTemp.createTempSync('amqhora_damage_'));
  tearDown(() => dir.deleteSync(recursive: true));

  AmqhoraContainer create(String name) =>
      createContainerForTesting(at(name), chunkSize: 4, argon2MemoryKiB: 8, argon2Passes: 1);

  /// The container [name] opened again, on a database the test can change.
  (Database, AmqhoraContainer) reopen(String name) {
    final db = sqlite3.open(at(name));
    return (db, openContainerOnDatabaseForTesting(db, ownsDatabase: true, argon2MemoryKiB: 8, argon2Passes: 1));
  }

  /// The data key of a container with one raw key [raw].
  DataKey dataKey(Database db, Uint8List raw) {
    final row = db.select('SELECT id, key_id, wrapped_key FROM encryption_keys').single;
    final keyId = row['key_id'] as Uint8List;
    final key = openWith(
      Sodium.instance,
      raw,
      keyId,
      sealContext('encryption_keys.wrapped_key', [row['id'] as Uint8List]),
      row['wrapped_key'] as Uint8List,
    )!;
    return DataKey(keyId, key);
  }

  Uint8List seal(DataKey key, Uint8List context, List<int> plain) =>
      sealWith(Sodium.instance, Uint8List(24), key.seal, key.id, context, Uint8List.fromList(plain));

  final raw = Uint8List.fromList(List.generate(32, (i) => i + 1));

  group('text that is not UTF-8', () {
    test('a plain name is CORRUPT where it is read, not a FormatException', () {
      final c = create('c.amqhora');
      final f = c.createFile('f');
      c.close();
      final (db, d) = reopen('c.amqhora');
      addTearDown(d.close);
      db.execute("UPDATE nodes SET name = CAST(x'ff' AS TEXT) WHERE id = ?", [f.bytes]);
      expect(() => d.node(f), throwsAmqhora(AmqhoraErrorCode.corrupt));
      expect(() => dumpForTesting(d), throwsAmqhora(AmqhoraErrorCode.corrupt));
      expect(() => d.children(NodeId.root), throwsAmqhora(AmqhoraErrorCode.corrupt));
    });

    test('a meta value is NOT_A_CONTAINER at open', () {
      create('c.amqhora').close();
      sqlite3.open(at('c.amqhora'))
        ..execute("UPDATE meta SET value = CAST(x'ff' AS TEXT) WHERE key = 'created_by'")
        ..close();
      expect(() => openContainer(at('c.amqhora')), throwsAmqhora(AmqhoraErrorCode.notAContainer));
    });

    test('a role is the app\'s: it is not read, and a merge copies its bytes', () {
      final c = create('a.amqhora');
      final f = c.createFile('f');
      c.close();
      File(at('a.amqhora')).copySync(at('b.amqhora'));
      final (db, b) = reopen('b.amqhora');
      addTearDown(b.close);
      db.execute("UPDATE nodes SET role = CAST(x'ff' AS TEXT), change_count = 5 WHERE id = ?", [f.bytes]);
      expect(b.node(f).changeCount, 5);
      final (adb, a) = reopen('a.amqhora');
      addTearDown(a.close);
      a.merge(b);
      final row = adb.select("SELECT typeof(role) AS t, hex(CAST(role AS BLOB)) AS h FROM nodes WHERE id = ?", [
        f.bytes,
      ]).single;
      expect((row['t'], row['h']), ('text', 'FF'));
    });

    test('a signature payload that is not UTF-8 dumps with replacement characters', () {
      final c = create('c.amqhora');
      final f = c.createFile('f');
      final v = c.write(f, bytes('x'), mediaType: 'text/plain');
      final sid = c.signatures.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)));
      c.close();
      final (db, d) = reopen('c.amqhora');
      addTearDown(d.close);
      db.execute("UPDATE signatures SET payload = x'7bff7d' WHERE id = ?", [sid.bytes]);
      final payload = ((dumpForTesting(d)['signatures'] as List).single as Map)['payload'];
      expect(payload, '{\u{fffd}}');
      expect(d.signatures.verify(sid), SignatureStatus.invalid);
    });

    // decision G3: all of kdf_params must be UTF-8 (D1)
    test('kdf_params with bytes that are not UTF-8, also in a member it ignores, are CORRUPT', () {
      final c = create('c.amqhora');
      c.encryption.addPassword('pw');
      c.close();
      final (db, d) = reopen('c.amqhora');
      addTearDown(d.close);
      db.execute(
        "UPDATE encryption_keys SET kdf_params = CAST(substr(CAST(kdf_params AS BLOB), 1, "
        "length(CAST(kdf_params AS BLOB)) - 1) || x'2c2278223a22ff227d' AS TEXT)",
      );
      expect(() => d.encryption.unlock('pw'), throwsAmqhora(AmqhoraErrorCode.corrupt));
      expect(d.encryption.isUnlocked, isFalse);
    });

    test('replacing the data key fails with CORRUPT for a sealed author that is not UTF-8', () {
      create('c.amqhora').close();
      final (db, c) = reopen('c.amqhora');
      addTearDown(c.close);
      c.encryption.addKey(raw);
      final f = c.createFile('f');
      final v = c.write(f, bytes('x'), mediaType: 'text/plain', author: 'me', sealing: Sealing.sealed);
      db.execute('UPDATE versions SET created_by = ? WHERE id = ?', [
        seal(dataKey(db, raw), sealContext('versions.created_by', [v.bytes]), [0xff]),
        v.bytes,
      ]);
      String state() => [
        for (final t in ['encryption_keys', 'versions', 'nodes'])
          for (final row in db.select('SELECT * FROM $t ORDER BY 1')) '${row.values}',
      ].join('\n');
      final before = state();
      expect(() => c.encryption.rekeyWithKey(Uint8List(32)), throwsAmqhora(AmqhoraErrorCode.corrupt));
      expect(state(), before);
    });
  });

  group('sealed names', () {
    test('a sealed name that is not a valid name is CORRUPT, and an export writes nothing', () {
      create('c.amqhora').close();
      final (db, c) = reopen('c.amqhora');
      addTearDown(c.close);
      c.encryption.addKey(raw);
      final f = c.createFile('f', sealedName: true);
      c.write(f, bytes('x'), mediaType: 'text/plain');
      final key = dataKey(db, raw);
      for (final bad in ['../../x', '..', '', 'a/b']) {
        db.execute('UPDATE nodes SET name = ? WHERE id = ?', [
          seal(key, sealContext('nodes.name', [f.bytes]), utf8.encode(bad)),
          f.bytes,
        ]);
        expect(() => c.node(f), throwsAmqhora(AmqhoraErrorCode.corrupt), reason: bad);
        for (final format in AmqhoraArchive.values) {
          expect(
            () => c.exchange.exportTo(at('out/e'), format: format),
            throwsAmqhora(AmqhoraErrorCode.corrupt),
            reason: '$bad $format',
          );
        }
        expect(dir.listSync().map((e) => p.basename(e.path)), isNot(contains('x')));
        expect(Directory(at('out')).existsSync(), isFalse);
      }
    });
  });

  group('times', () {
    test('times beyond DateTime are numbers, read and dumped as stored', () {
      final c = create('c.amqhora');
      final f = c.createFile('f');
      final v = c.write(f, bytes('x'), mediaType: 'text/plain');
      c.close();
      final (db, d) = reopen('c.amqhora');
      addTearDown(d.close);
      const max = 9223372036854775807, min = -9223372036854775808;
      db.execute('UPDATE nodes SET created_at = ?, changed_at = ?, updated_at = ? WHERE id = ?', [
        max,
        min,
        max,
        f.bytes,
      ]);
      withoutTriggers(db, ['versions_immutable'], ['UPDATE versions SET created_at = $min']);
      expect(d.node(f).createdAt, max);
      expect(d.version(v).createdAt, min);
      expect(((dumpForTesting(d)['nodes'] as List)[1] as Map)['changed_at'], min);
      expect(d.read(f), bytes('x'));
    });

    test('meta.created_at outside ±8.64e15 is NOT_A_CONTAINER, also the smallest integer', () {
      for (final value in ['-9223372036854775808', '8640000000000001']) {
        create('c.amqhora').close();
        sqlite3.open(at('c.amqhora'))
          ..execute("UPDATE meta SET value = ? WHERE key = 'created_at'", [value])
          ..close();
        expect(() => openContainer(at('c.amqhora')), throwsAmqhora(AmqhoraErrorCode.notAContainer), reason: value);
        File(at('c.amqhora')).deleteSync();
      }
    });

    test('a time before 1970 that is not a whole second: ZIP and folder export round down', () {
      final c = createContainerForTesting(at('c.amqhora'), clock: _FixedClock(-1001));
      addTearDown(c.close);
      c.write(c.createFile('f'), bytes('x'), mediaType: 'text/plain');
      c.exchange.exportTo(at('out.zip'), format: AmqhoraArchive.zip);
      final zip = File(at('out.zip')).readAsBytesSync();
      // the extended timestamp holds -2 seconds
      expect(hex(zip), contains('5554050001feffffff'));
      c.exchange.exportTo(at('out'), format: AmqhoraArchive.folder);
      expect(FileStat.statSync(at('out/f')).modified.millisecondsSinceEpoch, -1001);
    });

    test('setModified sets any time the file system holds, to the millisecond', () {
      final f = File(at('t'))..writeAsStringSync('x');
      for (final ms in [-1, -1001, 0, 1704067200123, 4102444800123]) {
        setModified(f.path, ms);
        expect(FileStat.statSync(f.path).modified.millisecondsSinceEpoch, ms);
      }
      expect(() => setModified(at('missing'), 0), throwsA(isA<FileSystemException>()));
    });

    test('without utimensat, dart:io sets the times a DateTime holds and refuses the others', () {
      final f = File(at('t'))..writeAsStringSync('x');
      for (final ms in [0, 1704067200123, 4102444800123]) {
        setModifiedWithDartIo(f.path, ms);
        expect(FileStat.statSync(f.path).modified.millisecondsSinceEpoch, ms);
      }
      for (final ms in [8640000000000001, -8640000000000001]) {
        expect(() => setModifiedWithDartIo(f.path, ms), throwsA(isA<FileSystemException>()), reason: '$ms');
      }
      expect(FileStat.statSync(f.path).modified.millisecondsSinceEpoch, 4102444800123);
    });

    test('MS-DOS times hold 1980 to 2107: earlier times are its first moment, later ones its last', () {
      for (final (ms, dos) in [
        (-9223372036854775808, '00002100'),
        (315532800000, '00002100'), // 1980-01-01
        (4354819199000, '7dbf9fff'), // 2107-12-31 23:59:59
        (4354819200000, '7dbf9fff'),
        (9223372036854775807, '7dbf9fff'),
      ]) {
        final path = at('$ms.zip');
        (ZipWriter(path)..add(ZipEntry('a', ms, bytes('x')))).close();
        expect(hex(File(path).readAsBytesSync().sublist(10, 14)), dos, reason: '$ms');
      }
    });
  });

  group('versions and change counts', () {
    test('a version that is its own parent and a huge keepCopies: pruning ends', () {
      final c = create('c.amqhora');
      final f = c.createFile('f');
      c.setKeepCopies(f, null);
      for (final s in ['a', 'b', 'c']) {
        c.write(f, bytes(s), mediaType: 'text/plain');
      }
      c.close();
      final (db, d) = reopen('c.amqhora');
      addTearDown(d.close);
      final head = d.node(f).head!;
      db.execute('UPDATE versions SET parent_id = id WHERE id = ?', [head.bytes]);
      final before = d.versions(f).map((v) => v.id).toList();
      d.setKeepCopies(f, 9223372036854775807);
      expect(d.versions(f).map((v) => v.id).toList(), before);
    });

    test('change_count wraps from the largest 64-bit integer to the smallest', () {
      final c = create('c.amqhora');
      final f = c.createFile('f');
      c.close();
      final (db, d) = reopen('c.amqhora');
      addTearDown(d.close);
      db.execute('UPDATE nodes SET change_count = 9223372036854775807 WHERE id = ?', [f.bytes]);
      d.rename(f, 'g');
      expect(d.node(f).changeCount, -9223372036854775808);
    });

    test('an empty plain comment counts as none: the signature stays valid', () {
      final c = create('c.amqhora');
      final f = c.createFile('f');
      final v = c.write(f, bytes('x'), mediaType: 'text/plain');
      final sid = c.signatures.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)));
      c.close();
      final (db, d) = reopen('c.amqhora');
      addTearDown(d.close);
      withoutTriggers(db, ['versions_immutable'], ["UPDATE versions SET comment = ''"]);
      expect(d.version(v).comment, isNull);
      expect(d.signatures.verify(sid), SignatureStatus.valid);
    });

    test('a signature of a version that is gone: verify gives NOT_FOUND', () {
      final c = create('c.amqhora');
      final f = c.createFile('f');
      final v = c.write(f, bytes('x'), mediaType: 'text/plain');
      final sid = c.signatures.signVersion(f, v, AmqhoraSigningKey(Uint8List(32)));
      c.close();
      final (db, d) = reopen('c.amqhora');
      addTearDown(d.close);
      db
        ..execute('PRAGMA foreign_keys = OFF')
        ..execute("UPDATE signatures SET version_id = x'01ffffffffffffffffffffffffffffff' WHERE id = ?", [sid.bytes])
        ..execute('PRAGMA foreign_keys = ON');
      expect(() => d.signatures.verify(sid), throwsAmqhora(AmqhoraErrorCode.notFound));
    });

    test('a tombstone whose node ID is not 16 bytes dumps as stored', () {
      final c = create('c.amqhora');
      final f = c.createFile('f');
      c.setKeepCopies(f, 0);
      c.write(f, bytes('a'), mediaType: 'text/plain');
      c.write(f, bytes('b'), mediaType: 'text/plain');
      c.close();
      final (db, d) = reopen('c.amqhora');
      addTearDown(d.close);
      db.execute("UPDATE tombstones SET node_id = x'01' WHERE node_id IS NOT NULL");
      expect(((dumpForTesting(d)['tombstones'] as List).single as Map)['node'], '01');
    });

    test('a hard-deleted version string that is not UTF-8 is compared as bytes, never decoded', () {
      final c = create('c.amqhora');
      final f = c.createFile('f');
      c.write(f, bytes('a'), mediaType: 'text/plain');
      c.write(f, bytes('b'), mediaType: 'text/plain');
      c.close();
      final (db, d) = reopen('c.amqhora');
      addTearDown(d.close);
      // "3" is taken, so the next string branches; "2.1\xff.1" starts with "2." but not with "2.1."
      db
        ..execute("INSERT INTO tombstones VALUES (x'7e000000000000000000000000000001', 'version', ?, '3')", [f.bytes])
        ..execute(
          "INSERT INTO tombstones VALUES (x'7e000000000000000000000000000002', 'version', ?, CAST(x'322e31ff2e31' AS TEXT))",
          [f.bytes],
        );
      final v = d.write(f, bytes('c'), mediaType: 'text/plain');
      expect(d.version(v).label, '2.1.1');
    });
  });

  group('options', () {
    test('Argon2id costs outside what every reader accepts are refused', () {
      for (final (memory, passes) in [(7, 1), ((1 << 20) + 1, 1), (8, 0), (8, 17)]) {
        expect(
          () => createContainerForTesting(at('c.amqhora'), argon2MemoryKiB: memory, argon2Passes: passes),
          throwsRangeError,
          reason: '$memory $passes',
        );
        create('o.amqhora').close();
        expect(
          () => openContainerOnDatabaseForTesting(
            sqlite3.open(at('o.amqhora')),
            argon2MemoryKiB: memory,
            argon2Passes: passes,
          ),
          throwsRangeError,
        );
        File(at('o.amqhora')).deleteSync();
      }
    });
  });

  group('rekey', () {
    // every sealed blob is checked before names and texts, as in the other
    // libraries: a sealed name that does not open and compressed sealed
    // content give UNSUPPORTED_VERSION (the blob check), and nothing changes
    test('checks sealed content before sealed names', () {
      final c = create('c.amqhora')..encryption.addPassword('pw');
      final a = c.createFile('a', sealedName: true);
      final b = c.createFile('b', sealedName: true);
      c.write(b, bytes('sealed content'), mediaType: 'text/plain', sealing: Sealing.sealed);
      c.close();
      final (db, d) = reopen('c.amqhora');
      addTearDown(d.close);
      db.execute('UPDATE nodes SET name = (SELECT name FROM nodes WHERE id = ?) WHERE id = ?', [b.bytes, a.bytes]);
      db.execute("UPDATE blobs SET compression = 'deflate' WHERE encryption IS NOT NULL");
      d.encryption.unlock('pw');
      final before = File(at('c.amqhora')).readAsBytesSync();
      expect(() => d.encryption.rekeyWithPassword('pw2'), throwsAmqhora(AmqhoraErrorCode.unsupportedVersion));
      expect(File(at('c.amqhora')).readAsBytesSync(), before);
    });
  });

  group('copy', () {
    // no walk trusts the file to be acyclic: a loop is CORRUPT, not a walk
    // without end
    test('a folder inside itself is CORRUPT, and nothing changes', () {
      final c = create('c.amqhora');
      final a = c.createFolder('a');
      final b = c.createFolder('b', into: a);
      c.createFile('f', into: b);
      c.close();
      final (db, d) = reopen('c.amqhora');
      addTearDown(d.close);
      withoutTriggers(
        db,
        ['nodes_parent_update'],
        ['UPDATE nodes SET parent_id = x\'${hex(b.bytes)}\' WHERE id = x\'${hex(a.bytes)}\''],
      );
      final before = dumpForTesting(d);
      for (final from in [a, b]) {
        expect(() => d.copy(from, into: NodeId.root), throwsAmqhora(AmqhoraErrorCode.corrupt));
      }
      expect(dumpForTesting(d), before);
    });
  });

  group('export', () {
    test('a tree deeper than 255 levels is CORRUPT and nothing is written', () {
      final c = create('c.amqhora');
      var parent = NodeId.root;
      for (var i = 0; i < 255; i++) {
        parent = c.createFolder('d', into: parent);
      }
      c.close();
      final (db, d) = reopen('c.amqhora');
      addTearDown(d.close);
      db.execute(
        "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) "
        "VALUES (x'01eeeeeeeeeeeeeeeeeeeeeeeeeeeeee', ?, 'file', 'deep', 1, 1, 1)",
        [parent.bytes],
      );
      for (final format in AmqhoraArchive.values) {
        expect(() => d.exchange.exportTo(at('out'), format: format), throwsAmqhora(AmqhoraErrorCode.corrupt));
        expect(FileSystemEntity.typeSync(at('out')), FileSystemEntityType.notFound);
      }
    });

    test('depth counts from the root, also for a subfolder: a 300-deep chain from depth 100 or 260 is CORRUPT', () {
      create('c.amqhora').close();
      // node k is at depth k
      insertFolders(at('c.amqhora'), (k) => 'd$k', [for (var k = 1; k <= 300; k++) (k, k == 1 ? null : k - 1)]);
      final (_, c) = reopen('c.amqhora');
      addTearDown(c.close);
      for (final from in [NodeId.root, chainId(100), chainId(260)]) {
        for (final format in AmqhoraArchive.values) {
          expect(
            () => c.exchange.exportTo(at('out'), format: format, from: from),
            throwsAmqhora(AmqhoraErrorCode.corrupt),
            reason: '$format from $from',
          );
          expect(FileSystemEntity.typeSync(at('out')), FileSystemEntityType.notFound);
        }
      }
    });

    test('names that differ in their simple lowercase mapping clash; others the file system decides', () {
      for (final (a, b, clash) in [
        ('İ', 'i', true), // U+0130 maps to U+0069
        ('K', 'k', true), // Kelvin sign
        ('Σ', 'σ', true),
        ('ς', 'σ', false), // no final sigma rule
        ('ß', 'ss', false), // no mapping to several code points
      ]) {
        final c = createContainer(at('c.amqhora'));
        c.createFile(a);
        c.createFile(b);
        if (clash) {
          expect(
            () => c.exchange.exportTo(at('out'), format: AmqhoraArchive.folder),
            throwsA(isA<UnportableNameException>()),
          );
        } else {
          // the simple mapping lets the pair through; a file system that folds more (APFS on macOS treats `ς` and
          // `σ` as one name) refuses it, and the export fails without leaving anything behind
          try {
            expect(c.exchange.exportTo(at('out'), format: AmqhoraArchive.folder), 2);
            Directory(at('out')).deleteSync(recursive: true);
          } on UnportableNameException catch (e) {
            expect(e.message, contains('clashes with another in the file system'), reason: '$a and $b');
          }
        }
        expect(FileSystemEntity.typeSync(at('out')), FileSystemEntityType.notFound);
        c.close();
        File(at('c.amqhora')).deleteSync();
      }
    });

    test('content of 4 GiB or more fails for ZIP before anything is read or written', () {
      final c = create('c.amqhora');
      final f = c.createFile('f');
      c.write(f, bytes('x'), mediaType: 'text/plain');
      c.close();
      final (db, d) = reopen('c.amqhora');
      addTearDown(d.close);
      db.execute('UPDATE blobs SET size = 4294967295');
      expect(
        () => d.exchange.exportTo(at('out.zip'), format: AmqhoraArchive.zip),
        throwsA(isA<TooLargeForZipException>()),
      );
      expect(File(at('out.zip')).existsSync(), isFalse);
    });

    test('a ZIP entry name longer than 65,535 bytes is refused', () {
      expect(
        () => ZipWriter(at('long.zip')).add(ZipEntry('a' * 65536, 0, bytes('x'))),
        throwsA(isA<TooLargeForZipException>()),
      );
    });
  });

  group('import', () {
    /// A ZIP file with [names], each holding its name, patched by [patch].
    String zipWith(String file, List<String> names, [void Function(Uint8List data, ByteData view)? patch]) {
      final path = at(file);
      final w = ZipWriter(path);
      for (final n in names) {
        w.add(ZipEntry(n, 0, bytes(n)));
      }
      w.close();
      final data = File(path).readAsBytesSync();
      patch?.call(data, ByteData.sublistView(data));
      File(path).writeAsBytesSync(data);
      return path;
    }

    /// The offsets of the central directory records of [data].
    List<int> central(Uint8List data, ByteData view) => [
      for (var i = 0; i + 4 <= data.length; i++)
        if (view.getUint32(i, Endian.little) == 0x02014b50) i,
    ];

    test('two entries that share one local header, or overlap, are a damaged archive', () {
      final shared = zipWith('shared.zip', ['a', 'b'], (data, view) {
        final [first, second] = central(data, view);
        // b points at a's local header, with a's sizes and CRC
        for (final at in [16, 20, 24, 42]) {
          view.setUint32(second + at, view.getUint32(first + at, Endian.little), Endian.little);
        }
      });
      final overlap = zipWith('overlap.zip', ['a', 'b'], (data, view) {
        final [first, _] = central(data, view);
        // a's data reaches into b's local header
        view.setUint32(first + 20, view.getUint32(first + 20, Endian.little) + 4, Endian.little);
        view.setUint32(first + 24, view.getUint32(first + 24, Endian.little) + 4, Endian.little);
      });
      for (final path in [shared, overlap]) {
        final c = createContainer(at('c.amqhora'));
        expect(
          () => c.exchange.importFrom(path, format: AmqhoraArchive.zip),
          throwsA(isA<DamagedArchiveException>()),
          reason: path,
        );
        expect(c.children(NodeId.root), isEmpty);
        c.close();
        File(at('c.amqhora')).deleteSync();
      }
    });

    test('a CRC-32 of 0 on content is a damaged archive; on empty content it is right', () {
      final path = zipWith('crc.zip', ['a'], (data, view) {
        for (final at in central(data, view)) {
          view.setUint32(at + 16, 0, Endian.little);
        }
      });
      final c = createContainer(at('c.amqhora'));
      addTearDown(c.close);
      expect(() => c.exchange.importFrom(path, format: AmqhoraArchive.zip), throwsA(isA<DamagedArchiveException>()));
      final empty = at('empty.zip');
      (ZipWriter(empty)..add(ZipEntry('e', 0, Uint8List(0)))).close();
      expect(c.exchange.importFrom(empty, format: AmqhoraArchive.zip), 1);
    });

    test('a deflated entry without data is a damaged archive', () {
      final path = at('deflate.zip');
      // built by hand: one deflated entry "f" of 0 bytes and no data
      final out = BytesBuilder();
      void u16(int v) => out.add([v & 0xff, v >> 8]);
      void u32(int v) => out.add([v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, v >> 24]);
      u32(0x04034b50);
      u16(20);
      u16(0);
      u16(8);
      u32(0);
      u32(0);
      u32(0);
      u32(0);
      u16(1);
      u16(0);
      out.addByte(0x66);
      final directory = out.length;
      u32(0x02014b50);
      u16(20);
      u16(20);
      u16(0);
      u16(8);
      u32(0);
      u32(0);
      u32(0);
      u32(0);
      u16(1);
      u16(0);
      u16(0);
      u16(0);
      u16(0);
      u32(0);
      u32(0);
      out.addByte(0x66);
      final size = out.length - directory;
      u32(0x06054b50);
      u16(0);
      u16(0);
      u16(1);
      u16(1);
      u32(size);
      u32(directory);
      u16(0);
      File(path).writeAsBytesSync(out.takeBytes());
      final c = createContainer(at('c.amqhora'));
      addTearDown(c.close);
      expect(() => c.exchange.importFrom(path, format: AmqhoraArchive.zip), throwsA(isA<DamagedArchiveException>()));
    });

    test('the target is checked before the damage the archive declares', () {
      final path = zipWith('crc.zip', ['a'], (data, view) {
        for (final at in central(data, view)) {
          view.setUint32(at + 16, 0, Endian.little);
        }
      });
      final c = createContainer(at('c.amqhora'));
      addTearDown(c.close);
      final f = c.createFile('f');
      expect(
        () => c.exchange.importFrom(path, format: AmqhoraArchive.zip, into: NodeId.parse('01' * 16)),
        throwsAmqhora(AmqhoraErrorCode.notFound),
      );
      expect(
        () => c.exchange.importFrom(path, format: AmqhoraArchive.zip, into: f),
        throwsAmqhora(AmqhoraErrorCode.notAFolder),
      );
    });

    test('a name that is not UTF-8 is INVALID_NAME at its entry: after the target and earlier entries', () {
      final sqlar = at('names.sqlar');
      sqlite3.open(sqlar)
        ..execute('CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)')
        ..execute("INSERT INTO sqlar VALUES ('a', 33188, 0, 1, x'41'), (CAST(x'ff' AS TEXT), 33188, 0, 1, x'41')")
        ..close();
      final sources = [(sqlar, AmqhoraArchive.sqlar)];
      // other systems keep only UTF-8 names
      if (Platform.isLinux) {
        final folder = Directory(at('names'))..createSync();
        File(p.join(folder.path, 'a')).writeAsStringSync('A');
        File.fromRawPath(Uint8List.fromList([...utf8.encode(folder.path), 0x2f, 0xff])).writeAsStringSync('A');
        sources.add((folder.path, AmqhoraArchive.folder));
      }
      for (final (path, format) in sources) {
        final c = createContainer(at('$format.amqhora'));
        addTearDown(c.close);
        final f = c.createFile('f');
        expect(
          () => c.exchange.importFrom(path, format: format, into: NodeId.parse('01' * 16)),
          throwsAmqhora(AmqhoraErrorCode.notFound),
        );
        expect(() => c.exchange.importFrom(path, format: format, into: f), throwsAmqhora(AmqhoraErrorCode.notAFolder));
        // 'a' comes first
        final taken = c.createFolder('taken');
        c.createFile('a', into: taken);
        expect(
          () => c.exchange.importFrom(path, format: format, into: taken),
          throwsAmqhora(AmqhoraErrorCode.nameTaken),
        );
        expect(() => c.exchange.importFrom(path, format: format), throwsAmqhora(AmqhoraErrorCode.invalidName));
        expect(c.children(NodeId.root).map((n) => n.name), unorderedEquals(['f', 'taken']));
      }
    });

    test('an SQLite Archive: the smallest time is invalid, a name that is not UTF-8 is INVALID_NAME', () {
      final c = createContainer(at('c.amqhora'));
      addTearDown(c.close);
      for (final (name, mtime, matcher) in [
        ("'a'", -9223372036854775808, throwsA(isA<DamagedArchiveException>())),
        ("CAST(x'61ff' AS TEXT)", 0, throwsAmqhora(AmqhoraErrorCode.invalidName)),
      ]) {
        final path = at('$mtime.sqlar');
        sqlite3.open(path)
          ..execute('CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)')
          ..execute("INSERT INTO sqlar VALUES ($name, 33188, $mtime, 5, CAST('hello' AS BLOB))")
          ..close();
        expect(() => c.exchange.importFrom(path, format: AmqhoraArchive.sqlar), matcher, reason: name);
        expect(c.children(NodeId.root), isEmpty);
      }
    });

    test('a leading slash names the target, an empty name inside a path is INVALID_NAME', () {
      final c = createContainer(at('c.amqhora'));
      addTearDown(c.close);
      for (final (rows, matcher) in [
        ("('/a', 33188, 0, 1, x'41')", 1),
        ("('/b//c', 33188, 0, 1, x'41')", throwsAmqhora(AmqhoraErrorCode.invalidName)),
      ]) {
        final path = at('${rows.length}.sqlar');
        sqlite3.open(path)
          ..execute('CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)')
          ..execute('INSERT INTO sqlar VALUES $rows')
          ..close();
        if (matcher is int) {
          expect(c.exchange.importFrom(path, format: AmqhoraArchive.sqlar), matcher);
        } else {
          expect(() => c.exchange.importFrom(path, format: AmqhoraArchive.sqlar), matcher);
        }
      }
      expect(c.children(NodeId.root).map((n) => n.name), ['a']);
    });
  });

  group('merge', () {
    test('a chain of 10,000 folders merges in seconds: each move cuts one level', () {
      const n = 10000;
      create('a.amqhora').close();
      File(at('a.amqhora')).copySync(at('b.amqhora'));
      // IDs fall with depth: with equal times the top of the path moves
      insertFolders(at('b.amqhora'), (_) => 'd', [for (var k = 1; k <= n; k++) (k, k == n ? null : k + 1)]);
      final (_, a) = reopen('a.amqhora');
      final (_, b) = reopen('b.amqhora');
      addTearDown(a.close);
      addTearDown(b.close);
      final watch = Stopwatch()..start();
      final conflicts = a.merge(b);
      expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
      final kinds = <AmqhoraConflictKind, int>{};
      for (final c in conflicts) {
        kinds[c.kind] = (kinds[c.kind] ?? 0) + 1;
      }
      // every move but the first leaves a folder named "d" in the root
      expect(kinds, {AmqhoraConflictKind.tooDeep: n - 255, AmqhoraConflictKind.renamed: n - 255});
      expect(a.children(NodeId.root), hasLength(n - 255 + 1));
      expect(a.maintenance.check(), isEmpty);
    });

    group('a copy whose root is damaged is CORRUPT, in either direction, and nothing changes', () {
      void run(String name, List<String> sql) {
        final db = sqlite3.open(at(name))..execute('PRAGMA foreign_keys = OFF');
        db.execute('BEGIN');
        for (final s in sql) {
          db.execute(s);
        }
        db
          ..execute('COMMIT')
          ..close();
      }

      const root = 'zeroblob(16)';
      final damages = <String, List<String>>{
        // deleting leaves a tombstone, which goes too
        'missing': ['DELETE FROM nodes WHERE id = $root', 'DELETE FROM tombstones'],
        'with a tombstone': ["INSERT INTO tombstones (id, kind) VALUES ($root, 'node')"],
        // CHECK: a node has a parent exactly when it is not of type root
        'a folder with a parent': [
          'DELETE FROM nodes WHERE id = $root',
          'DELETE FROM tombstones',
          "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) "
              "VALUES ($root, X'${hex(chainId(1).bytes)}', 'folder', 'top', 0, 0, 0)",
          "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) "
              "VALUES (X'${hex(chainId(1).bytes)}', $root, 'folder', 'x', 0, 0, 0)",
        ],
      };
      for (final MapEntry(key: what, value: sql) in damages.entries) {
        test('the node with the root\'s ID $what', () {
          create('a.amqhora')
            ..createFolder('kept')
            ..close();
          File(at('a.amqhora')).copySync(at('b.amqhora'));
          final (bdb, b) = reopen('b.amqhora');
          b.createFolder('new');
          b.close();
          bdb.close();
          run('a.amqhora', sql);
          final before = File(at('a.amqhora')).readAsBytesSync();
          final (_, a) = reopen('a.amqhora');
          final (_, c) = reopen('b.amqhora');
          addTearDown(a.close);
          addTearDown(c.close);
          expect(() => a.merge(c), throwsAmqhora(AmqhoraErrorCode.corrupt));
          expect(() => c.merge(a), throwsAmqhora(AmqhoraErrorCode.corrupt));
          expect(c.children(NodeId.root).map((n) => n.name), unorderedEquals(['kept', 'new']));
          a.close();
          expect(File(at('a.amqhora')).readAsBytesSync(), before);
        });
      }

      test('after OTHER_CONTAINER, before WRONG_KEY and LOCKED', () {
        create('a.amqhora').close();
        File(at('a.amqhora')).copySync(at('b.amqhora'));
        create('other.amqhora').close();
        run('a.amqhora', damages['a folder with a parent']!);
        final (_, a) = reopen('a.amqhora');
        final (_, other) = reopen('other.amqhora');
        addTearDown(a.close);
        addTearDown(other.close);
        expect(() => a.merge(other), throwsAmqhora(AmqhoraErrorCode.otherContainer));
        expect(() => other.merge(a), throwsAmqhora(AmqhoraErrorCode.otherContainer));
        // different data keys, and both locked
        a.encryption.addPassword('a');
        a.close();
        final (_, b) = reopen('b.amqhora');
        b.encryption.addPassword('b');
        b.close();
        final (_, x) = reopen('a.amqhora');
        final (_, y) = reopen('b.amqhora');
        addTearDown(x.close);
        addTearDown(y.close);
        expect(() => x.merge(y), throwsAmqhora(AmqhoraErrorCode.corrupt));
        expect(() => y.merge(x), throwsAmqhora(AmqhoraErrorCode.corrupt));
        y.encryption.unlock('b');
        expect(() => y.merge(x), throwsAmqhora(AmqhoraErrorCode.corrupt));
      });
    });
  });
}

final class _FixedClock implements Clock {
  _FixedClock(this.ms);
  final int ms;

  @override
  DateTime now() => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
}
