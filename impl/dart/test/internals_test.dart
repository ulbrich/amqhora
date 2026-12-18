// What the speed-ups must not change: every hashing backend (CommonCrypto,
// libcrypto, libsodium, package:crypto) gives the known answers, and cached
// statements leave nothing active.
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:amqhora/src/testing.dart';
import 'package:amqhora/src/hashing.dart';
import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

const _millionA = 'cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0';

String hex(List<int> b) => [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();

bool _hasLibcrypto() {
  for (final name in ['libcrypto.so.3', 'libcrypto.so.1.1']) {
    try {
      DynamicLibrary.open(name);
      return true;
    } on ArgumentError {
      // the next one
    }
  }
  return false;
}

Uint8List pattern(int length) => Uint8List.fromList([for (var i = 0; i < length; i++) (i * 131 + 7) & 0xff]);

void main() {
  group('hashing', () {
    tearDown(() => useHashBackendForTesting(null));

    test('the backend with hardware SHA is chosen where there is one', () {
      Sodium.instance;
      final expected = Platform.isMacOS || Platform.isIOS
          ? HashBackend.commonCrypto
          : (Platform.isLinux || Platform.isAndroid) && _hasLibcrypto()
          ? HashBackend.libcrypto
          : Platform.isWindows
          ? HashBackend.bcrypt
          : HashBackend.libsodium;
      expect(hashBackend, expected);
      expect(availableHashBackends, containsAll([expected, HashBackend.libsodium, HashBackend.dart]));
      expect(availableHashBackends.first, expected);
    });

    test('a backend that is not here cannot be chosen', () {
      for (final b in HashBackend.values) {
        if (!availableHashBackends.contains(b)) expect(() => useHashBackendForTesting(b), throwsStateError);
      }
    });

    for (final backend in HashBackend.values) {
      group(backend.name, () {
        setUp(() {
          Sodium.instance;
          if (!availableHashBackends.contains(backend)) {
            markTestSkipped('${backend.name} is not available here');
            return;
          }
          useHashBackendForTesting(backend);
        });

        bool skip() => !availableHashBackends.contains(backend);

        test('is the one in use', () {
          if (skip()) return;
          expect(hashBackend, backend);
        });

        test('SHA-256 known answers (FIPS 180-2)', () {
          if (skip()) return;
          expect(hex(sha256Of([])), 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
          expect(
            hex(sha256Of(ascii.encode('abc'))),
            'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
          );
          expect(hex(sha256Of(Uint8List(1 << 20))), '30e14955ebf1352266dc2ff8067e68104607e750abb9d3b36582b8af909fcb58');
          expect(hex(sha256Of(List.filled(1000000, 0x61))), _millionA);
          // an unmodifiable view and a view into the middle of a buffer
          final big = Uint8List(3 << 20);
          expect(
            hex(sha256Of(Uint8List.sublistView(big, 5, 5 + (1 << 20)).asUnmodifiableView())),
            '30e14955ebf1352266dc2ff8067e68104607e750abb9d3b36582b8af909fcb58',
          );
        });

        test('SHA-256 streamed in pieces of odd sizes', () {
          if (skip()) return;
          final msg = ascii.encode('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq');
          final h = Sha256Hasher();
          for (var o = 0, step = 1; o < msg.length; o += step, step += 2) {
            h.add(msg.sublist(o, o + step < msg.length ? o + step : msg.length));
          }
          expect(hex(h.close()), '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1');
          final a = Uint8List(1000000)..fillRange(0, 1000000, 0x61);
          final g = Sha256Hasher();
          var o = 0;
          for (final step in [1, 3, 63, 65, 127, 4095, 65537, 262143, 262145]) {
            g.add(Uint8List.sublistView(a, o, o + step));
            g.add([]);
            o += step;
          }
          g.add(Uint8List.sublistView(a, o));
          expect(hex(g.close()), _millionA);
        });

        test('HMAC-SHA-256 known answers (RFC 4231), keys longer than the block', () {
          if (skip()) return;
          expect(hex(hmacSha256([], [])), 'b613679a0814d9ec772f95d778c35fc5ff1697c493715653c6c712144292c5ad');
          expect(
            hex(hmacSha256(List.filled(20, 0x0b), ascii.encode('Hi There'))),
            'b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7',
          );
          expect(
            hex(hmacSha256(ascii.encode('Jefe'), ascii.encode('what do ya want for nothing?'))),
            '5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843',
          );
          final longKey = List.filled(131, 0xaa);
          expect(
            hex(hmacSha256(longKey, ascii.encode('Test Using Larger Than Block-Size Key - Hash Key First'))),
            '60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54',
          );
          final text = ascii.encode(
            'This is a test using a larger than block-size key and a larger than block-size data. '
            'The key needs to be hashed before being used by the HMAC algorithm.',
          );
          final h = Sha256Hasher.hmac(longKey);
          for (var o = 0, step = 7; o < text.length; o += step, step += 6) {
            h.add(text.sublist(o, o + step < text.length ? o + step : text.length));
          }
          expect(hex(h.close()), '9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2');
          expect(
            hex(hmacSha256(Uint8List.fromList([for (var i = 0; i < 200; i++) i]), Uint8List(1 << 20))),
            '1fbb573372060cb9c8ed5ebdb61443e244b8467702ea4a1a582ab4d9492c2c95',
          );
        });

        test('SHA-256 of lengths around the block sizes, in one piece or many', () {
          if (skip()) return;
          for (final n in [0, 1, 55, 56, 63, 64, 65, 1000, 256 * 1024 - 1, 256 * 1024, 256 * 1024 + 1, 600000]) {
            final data = pattern(n);
            final expected = dart_crypto.sha256.convert(data).bytes;
            expect(sha256Of(data), expected, reason: 'length $n');
            expect(sha256Of(data.toList()), expected, reason: 'length $n as List<int>');
            final h = Sha256Hasher();
            for (var o = 0; o < n; o += 9999) {
              h.add(Uint8List.sublistView(data, o, o + 9999 < n ? o + 9999 : n));
            }
            expect(h.close(), expected, reason: 'length $n in pieces');
          }
        });

        test('HMAC-SHA-256 with keys of any length', () {
          if (skip()) return;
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

        test('interleaved hashes keep their own state; a closed one takes nothing', () {
          if (skip()) return;
          final a = Sha256Hasher(), b = Sha256Hasher.hmac([1, 2, 3]);
          final x = pattern(5000), y = pattern(7000);
          a.add(x);
          b.add(y);
          a.add(y);
          b.add(x);
          expect(a.close(), dart_crypto.sha256.convert([...x, ...y]).bytes);
          expect(b.close(), dart_crypto.Hmac(dart_crypto.sha256, [1, 2, 3]).convert([...y, ...x]).bytes);
          expect(() => a.add([1]), throwsStateError);
          expect(a.close, throwsStateError);
        });

        test('closing frees the native context', () {
          if (skip()) return;
          final before = openHashContextsForTesting;
          final open = [for (var i = 0; i < 50; i++) i.isEven ? Sha256Hasher() : Sha256Hasher.hmac(pattern(i))];
          for (final h in open) {
            h.add(pattern(100));
          }
          if (backend == HashBackend.commonCrypto || backend == HashBackend.libcrypto) {
            expect(openHashContextsForTesting, before + 50);
          }
          for (final h in open) {
            h.close();
          }
          expect(openHashContextsForTesting, before);
        });
      });
    }

    test('a container written with one reads with the other', () {
      final dir = Directory.systemTemp.createTempSync('amqhora_internals_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final c = createContainerForTesting(
        p.join(dir.path, 'x.amqhora'),
        chunkSize: 1000,
        argon2MemoryKiB: 8,
        argon2Passes: 1,
      );
      addTearDown(c.close);
      c.encryption.addPassword('pw');
      final plain = c.createFile('plain'), sealed = c.createFile('sealed', sealedName: true);
      c.write(plain, pattern(4321), mediaType: 'application/octet-stream');
      c.write(sealed, pattern(2500), mediaType: 'application/octet-stream', sealing: Sealing.sealed);
      final dump = dumpForTesting(c);
      useHashBackendForTesting(HashBackend.dart);
      expect(c.read(plain), pattern(4321));
      expect(c.read(sealed), pattern(2500));
      expect(c.maintenance.check(), isEmpty);
      expect(jsonEncode(dumpForTesting(c)), jsonEncode(dump));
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
      c.maintenance.check();
      final other = sqlite3.open(path);
      addTearDown(other.close);
      other.execute('BEGIN EXCLUSIVE');
      other.execute('ROLLBACK');
      db.execute('VACUUM');
      expect(() => c.read(c.createFile('a')), throwsA(isA<AmqhoraException>()));
      // failing in the middle of reading rows: text that is not UTF-8
      db.execute("INSERT INTO container_properties (key, value) VALUES ('k', CAST(x'ff' AS TEXT))");
      expect(() => c.properties.all, throwsA(isA<AmqhoraException>()));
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
      y.createFile('new', into: folder);
      x.trash.delete(folder);
      x.merge(y);
      expect(x.maintenance.check(), isEmpty);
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

  group('seal and children', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('amqhora_internals_'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('seal checks each blob once, however many versions use it', () {
      final c = createContainerForTesting(
        p.join(dir.path, 's.amqhora'),
        chunkSize: 100,
        argon2MemoryKiB: 8,
        argon2Passes: 1,
      );
      addTearDown(c.close);
      c.encryption.addPassword('pw');
      for (var i = 0; i < 40; i++) {
        c.write(c.createFile('f$i'), pattern(1000), mediaType: 'text/plain');
      }
      c.write(c.createFile('other'), Uint8List.fromList(utf8.encode('other')), mediaType: 'text/plain');
      final before = blobChecksForTesting;
      c.encryption.seal(NodeId.root);
      expect(blobChecksForTesting - before, 2);
      expect(c.maintenance.check(), isEmpty);
      for (final n in c.children(NodeId.root)) {
        expect(c.read(n.id), n.name == 'other' ? utf8.encode('other') : pattern(1000));
      }
    });

    final names = [
      'b',
      'a',
      'B',
      'A',
      'ab',
      'a b',
      'aa',
      '',
      'Ä',
      'ä',
      'z',
      'é',
      'é',
      '\u{1F600}',
      '�',
      '日本',
      '~',
      'a\u0000',
      '0',
      '10',
      '9',
      'ẞ',
      'ß',
      'ﬀ',
    ].where((n) => n.isNotEmpty && isValidName(n)).toList();

    test('children sort by the bytes of their names', () {
      final c = createContainer(p.join(dir.path, 'o.amqhora'), chunkSize: 100);
      addTearDown(c.close);
      for (final n in names) {
        c.createFile(n);
      }
      int bytes(String a, String b) {
        final x = utf8.encode(a), y = utf8.encode(b);
        for (var i = 0; i < x.length && i < y.length; i++) {
          if (x[i] != y[i]) return x[i] - y[i];
        }
        return x.length - y.length;
      }

      expect([for (final n in c.children(NodeId.root)) n.name], [...names]..sort(bytes));
    });

    test('children of a folder with 50,000 entries come quickly', () {
      final path = p.join(dir.path, 'big.amqhora');
      final db = sqlite3.open(path);
      final c = AmqhoraContainer.create(db, chunkSize: 100);
      addTearDown(() {
        c.close();
        db.close();
      });
      db.execute(
        'WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 50000) '
        "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) "
        "SELECT randomblob(16), ?, 'file', 'name ' || (i * 7919 % 50000) || ' é', 0, 0, 0 FROM n",
        [NodeId.root.bytes],
      );
      c.children(NodeId.root); // warm up
      final watch = Stopwatch()..start();
      final found = c.children(NodeId.root);
      final ms = watch.elapsedMilliseconds;
      expect(found, hasLength(50000));
      // ignore: avoid_print
      print('children() of 50,000: $ms ms');
      // here 190 ms; 290 ms when every comparison encoded both names
      expect(ms, lessThan(1000));
    }, tags: ['slow']);
  });
}
