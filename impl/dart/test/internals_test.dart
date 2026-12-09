// What the speed-ups must not change: libsodium's hashing gives what
// package:crypto gives, and cached statements leave nothing active.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/src/hashing.dart';
import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Uint8List pattern(int length) => Uint8List.fromList([for (var i = 0; i < length; i++) (i * 131 + 7) & 0xff]);

void main() {
  group('hashing', () {
    tearDown(() => debugUseNativeHashing(true));

    test('libsodium is used here (the tests need it anyway)', () {
      Sodium.instance;
      expect(Sha256Hasher().runtimeType.toString(), contains('Native'));
    });

    for (final native in [true, false]) {
      group(native ? 'libsodium' : 'package:crypto', () {
        setUp(() => debugUseNativeHashing(native));

        test('SHA-256 of lengths around the block sizes, in one piece or many', () {
          for (final n in [0, 1, 55, 56, 63, 64, 65, 1000, 256 * 1024 - 1, 256 * 1024, 256 * 1024 + 1, 600000]) {
            final data = pattern(n);
            final expected = dart_crypto.sha256.convert(data).bytes;
            expect(sha256Of(data), expected, reason: 'length $n');
            final h = Sha256Hasher();
            for (var o = 0; o < n; o += 9999) {
              h.add(Uint8List.sublistView(data, o, o + 9999 < n ? o + 9999 : n));
            }
            expect(h.close(), expected, reason: 'length $n in pieces');
          }
        });

        test('HMAC-SHA-256 with keys of any length', () {
          for (final k in [0, 1, 32, 64, 65, 300]) {
            final key = pattern(k).reversed.toList(); // also a plain List<int>
            for (final n in [0, 3, 64, 100000]) {
              final data = pattern(n);
              final expected = dart_crypto.Hmac(dart_crypto.sha256, key).convert(data).bytes;
              expect(hmacSha256(key, data), expected, reason: 'key $k, length $n');
              final h = Sha256Hasher.hmac(key)
                ..add(Uint8List.sublistView(data, 0, n ~/ 2))
                ..add(Uint8List.sublistView(data, n ~/ 2));
              expect(h.close(), expected, reason: 'key $k, length $n in pieces');
            }
          }
        });

        test('interleaved hashes keep their own state', () {
          final a = Sha256Hasher(), b = Sha256Hasher.hmac([1, 2, 3]);
          final x = pattern(5000), y = pattern(7000);
          a.add(x);
          b.add(y);
          a.add(y);
          b.add(x);
          expect(a.close(), dart_crypto.sha256.convert([...x, ...y]).bytes);
          expect(b.close(), dart_crypto.Hmac(dart_crypto.sha256, [1, 2, 3]).convert([...y, ...x]).bytes);
          expect(() => a.add([1]), throwsStateError);
        });
      });
    }

    test('a container written with one reads with the other', () {
      final dir = Directory.systemTemp.createTempSync('amqhora_internals_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final c = createContainer(p.join(dir.path, 'x.amqhora'), chunkSize: 1000, argon2MemoryKiB: 8, argon2Passes: 1);
      addTearDown(c.close);
      c.addPassword('pw');
      final plain = c.createFile('plain'), sealed = c.createFile('sealed', sealedName: true);
      c.write(plain, pattern(4321), mediaType: 'application/octet-stream');
      c.write(sealed, pattern(2500), mediaType: 'application/octet-stream', sealed: true);
      final dump = c.dump();
      debugUseNativeHashing(false);
      expect(c.read(plain), pattern(4321));
      expect(c.read(sealed), pattern(2500));
      expect(c.check(), isEmpty);
      expect(jsonEncode(c.dump()), jsonEncode(dump));
    });
  });

  group('prepared statements', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('amqhora_internals_'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('none stays active: another connection can write, VACUUM runs', () {
      final path = p.join(dir.path, 'x.amqhora');
      final db = sqlite3.open(path);
      final c = AmqhoraContainer.create(db, chunkSize: 10);
      final f = c.createFile('a');
      c.write(f, pattern(100), mediaType: 'text/plain');
      c.read(f);
      c.children(NodeId.root);
      c.check();
      final other = sqlite3.open(path);
      addTearDown(other.close);
      other.execute('BEGIN EXCLUSIVE');
      other.execute('ROLLBACK');
      db.execute('VACUUM');
      expect(() => c.read(c.createFile('a')), throwsA(isA<AmqhoraException>()));
      // failing in the middle of reading rows: text that is not UTF-8
      db.execute("INSERT INTO container_properties (key, value) VALUES ('k', CAST(x'ff' AS TEXT))");
      expect(() => c.properties, throwsA(isA<AmqhoraException>()));
      db.execute('VACUUM');
      c.close();
      db.close();
    });

    test('a merge drops and restores the guards; afterwards they hold again', () {
      final a = createContainer(p.join(dir.path, 'a.amqhora'), chunkSize: 10);
      addTearDown(a.close);
      final folder = a.createFolder('f');
      a.close();
      File(p.join(dir.path, 'a.amqhora')).copySync(p.join(dir.path, 'b.amqhora'));
      final x = openContainer(p.join(dir.path, 'a.amqhora')), y = openContainer(p.join(dir.path, 'b.amqhora'));
      addTearDown(x.close);
      addTearDown(y.close);
      y.createFile('new', parent: folder);
      x.softDelete(folder);
      x.merge(y);
      expect(x.check(), isEmpty);
      // the trigger nodes_parent_insert is back: a raw insert into the trash fails
      final raw = sqlite3.open(p.join(dir.path, 'a.amqhora'));
      addTearDown(raw.close);
      expect(
        () => raw.execute(
          "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) "
          "VALUES (randomblob(16), ?, 'file', 'raw', 0, 0, 0)",
          [folder.bytes],
        ),
        throwsA(isA<SqliteException>().having((e) => e.message, 'message', contains('trash'))),
      );
    });
  });
}
