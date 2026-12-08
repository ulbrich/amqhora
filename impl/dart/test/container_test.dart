import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:amqhora/native.dart';
import 'package:amqhora/src/schema.dart' show schemaSql;
import 'package:amqhora/src/schema_objects.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('amqhora_test_'));
  tearDown(() => dir.deleteSync(recursive: true));

  group('files', () {
    test('a new container keeps its tree after reopening', () {
      final path = p.join(dir.path, 'notes.amqhora');
      final c = createContainer(path);
      final docs = c.createFolder('Docs');
      c.createFile('readme.md', parent: docs);
      c.close();

      final reopened = openContainer(path);
      addTearDown(reopened.close);
      expect(reopened.children(NodeId.root).map((n) => n.name), ['Docs']);
      expect(reopened.children(docs).single.name, 'readme.md');
      expect(reopened.info.formatVersion, formatVersion);
    });

    test('the file is recognisable by its header', () {
      final path = p.join(dir.path, 'x.amqhora');
      createContainer(path).close();
      final header = File(path).readAsBytesSync().sublist(68, 72);
      expect(String.fromCharCodes(header), 'AMQ1');
      expect(File('$path-journal').existsSync(), isFalse);
      expect(File('$path-wal').existsSync(), isFalse);
    });

    test('creating over an existing file fails', () {
      final path = p.join(dir.path, 'x.amqhora');
      File(path).writeAsStringSync('hello');
      expect(() => createContainer(path), throwsA(isA<FileSystemException>()));
      expect(File(path).readAsStringSync(), 'hello', reason: 'the existing file survives');
    });

    test('comments, line endings and alignment do not count in the schema', () {
      expect(normalizeSql('CREATE INDEX   a\r\n  ON t(x) -- why; note\r\n'), 'CREATE INDEX a ON t(x)');
      final crlf = canonicalSchema(schemaSql.replaceAll('\n', '\r\n'));
      expect(crlf, canonicalSchema(schemaSql));
    });

    test('string literals with white space in the schema are RAISE messages only', () {
      // normalizeSql relies on this: elsewhere, `'a--' || … || 'b'` could
      // normalise to a canonical text while running other SQL
      final code = schemaSql.replaceAll(RegExp(r'--[^\n]*'), '');
      for (final literal in RegExp(r"'[^']*'").allMatches(code)) {
        if (literal[0]!.contains(RegExp(r'[ \t\n\f\r]|--'))) {
          expect(code.substring(0, literal.start), endsWith('RAISE(ABORT, '), reason: literal[0]);
        }
      }
    });

    test('the canonical schema is what SQLite stores', () {
      final db = sqlite3.openInMemory()..execute(schemaSql);
      addTearDown(db.close);
      final stored = {
        for (final row in db.select('SELECT type, name, sql FROM sqlite_schema WHERE sql IS NOT NULL'))
          row['name'] as String: (row['type'] as String, normalizeSql(row['sql'] as String)),
      };
      expect(canonicalSchema(schemaSql), stored);
    });

    test('foreign triggers and views, missing or changed objects are refused', () {
      for (final change in [
        'CREATE TRIGGER evil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END',
        'CREATE VIEW extra AS SELECT 1',
        'DROP TABLE encryption_keys',
        'DROP TRIGGER nodes_tombstone',
        'CREATE TRIGGER sqliteXevil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END',
        "PRAGMA writable_schema = ON; INSERT INTO sqlite_schema VALUES ('trigger', 'sqlite_evil', 'nodes', 0, "
            "'CREATE TRIGGER sqlite_evil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END')",
        'ALTER TABLE nodes ADD COLUMN extra TEXT',
        'CREATE INDEX x_nodes_created ON nodes(created_at)',
        'CREATE TABLE app_data (k TEXT)',
        'DROP TRIGGER nodes_tombstone; '
            "CREATE TRIGGER nodes_tombstone AFTER DELETE ON nodes BEGIN SELECT 1; END",
        // U+00A0 instead of a space: one unknown column name to SQLite, so blob_hash is no longer guarded
        "PRAGMA writable_schema = ON; UPDATE sqlite_schema SET sql = replace(sql, 'version, blob_hash', "
            "'version,' || char(160) || 'blob_hash') WHERE name = 'versions_immutable'",
      ]) {
        final path = p.join(dir.path, 'schema-${change.hashCode}.amqhora');
        createContainer(path).close();
        sqlite3.open(path)
          ..execute(change)
          ..close();
        expect(() => openContainer(path), throwsAmqhora(AmqhoraErrorCode.notAContainer), reason: change);
      }
      final extension = p.join(dir.path, 'extension.amqhora');
      createContainer(extension).close();
      sqlite3.open(extension)
        ..execute('CREATE TABLE x_app_data (k TEXT)')
        ..execute('CREATE INDEX x_app_data_k ON x_app_data(k)')
        ..execute('CREATE TABLE x_app_log (id INTEGER PRIMARY KEY AUTOINCREMENT, t TEXT)')
        ..execute("INSERT INTO x_app_log (t) VALUES ('x')")
        ..execute('ANALYZE')
        ..close();
      openContainer(extension).close();
    });

    test('a damaged file is corrupt', () {
      final path = p.join(dir.path, 'damaged.amqhora');
      final c = createContainer(path);
      for (var i = 0; i < 200; i++) {
        c.createFolder('folder $i');
      }
      c.close();
      final bytes = File(path).readAsBytesSync();
      final pageSize = (bytes[16] << 8) | bytes[17];
      // damage every page after the schema's, keeping the header and page 1
      for (var page = 2; page * pageSize <= bytes.length - pageSize; page += 2) {
        bytes.fillRange((page - 1) * pageSize + 100, page * pageSize, 0xAB);
      }
      File(path).writeAsBytesSync(bytes);
      expect(() => openContainer(path), throwsAmqhora(AmqhoraErrorCode.corrupt));
    });

    test('a value that breaks a CHECK constraint is corrupt', () {
      final path = p.join(dir.path, 'invalid.amqhora');
      final c = createContainer(path);
      c.write(c.createFile('a.txt'), Uint8List.fromList([1]), mediaType: 'text/plain');
      c.close();
      final db = sqlite3.open(path);
      final trigger =
          db.select("SELECT sql FROM sqlite_schema WHERE name = 'versions_immutable'").single['sql'] as String;
      db
        ..execute('PRAGMA ignore_check_constraints = ON')
        ..execute('DROP TRIGGER versions_immutable')
        ..execute("UPDATE versions SET version = '1.0'")
        ..execute(trigger)
        ..close();
      expect(() => openContainer(path), throwsAmqhora(AmqhoraErrorCode.corrupt));
    });

    test('a database written to before still gets incremental auto-vacuum', () {
      final db = sqlite3.openInMemory()
        ..execute('CREATE TABLE t (x)')
        ..execute('DROP TABLE t');
      addTearDown(db.close);
      AmqhoraContainer.create(db);
      expect(db.select('PRAGMA auto_vacuum').first.values.first, 2);
    });

    test('headers of other files and newer schemas are refused', () {
      final wrongId = p.join(dir.path, 'wrong-id.amqhora');
      createContainer(wrongId).close();
      sqlite3.open(wrongId)
        ..execute('PRAGMA application_id = 1')
        ..close();
      expect(() => openContainer(wrongId), throwsAmqhora(AmqhoraErrorCode.notAContainer));
      final newer = p.join(dir.path, 'newer.amqhora');
      createContainer(newer).close();
      sqlite3.open(newer)
        ..execute('PRAGMA user_version = 2')
        ..close();
      expect(() => openContainer(newer), throwsAmqhora(AmqhoraErrorCode.unsupportedVersion));
    });

    test('encrypted containers and compressed content need a newer library', () {
      final encrypted = p.join(dir.path, 'encrypted.amqhora');
      createContainer(encrypted).close();
      sqlite3.open(encrypted)
        ..execute(
          "INSERT INTO encryption_keys (id, key_id, kdf, wrapped_key, created_at) VALUES (zeroblob(16), zeroblob(16), 'raw', x'00', 0)",
        )
        ..close();
      expect(() => openContainer(encrypted), throwsAmqhora(AmqhoraErrorCode.unsupportedVersion));
      final compressed = p.join(dir.path, 'compressed.amqhora');
      final c = createContainer(compressed);
      addTearDown(c.close);
      final file = c.createFile('a.txt');
      c.write(file, _bytes('x'), mediaType: 'text/plain');
      sqlite3.open(compressed)
        ..execute("UPDATE blobs SET compression = 'deflate'")
        ..close();
      expect(() => c.read(file), throwsAmqhora(AmqhoraErrorCode.unsupportedVersion));
    });

    test('an ordinary SQLite database is not a container', () {
      final path = p.join(dir.path, 'other.db');
      sqlite3.open(path)
        ..execute('CREATE TABLE t (x)')
        ..close();
      expect(() => openContainer(path), throwsAmqhora(AmqhoraErrorCode.notAContainer));
    });

    test('a container that needs a newer reader is refused', () {
      final path = p.join(dir.path, 'future.amqhora');
      createContainer(path).close();
      sqlite3.open(path)
        ..execute("UPDATE meta SET value = '2.0' WHERE key = 'min_reader_version'")
        ..close();
      expect(() => openContainer(path), throwsAmqhora(AmqhoraErrorCode.unsupportedVersion));
    });
  });

  group('IDs', () {
    test('new IDs are UUIDv7 and contain the time', () {
      final id = UuidV7Source(
        clock: _FixedClock(DateTime.fromMillisecondsSinceEpoch(0x0123456789AB, isUtc: true)),
      ).next();
      expect(id.hex.substring(0, 12), '0123456789ab');
      expect(id.hex[12], '7');
      expect(int.parse(id.hex[16], radix: 16) & 0xC, 0x8);
    });

    test('IDs only grow, also within one millisecond', () {
      final source = UuidV7Source(clock: _FixedClock(DateTime.fromMillisecondsSinceEpoch(1, isUtc: true)));
      var last = source.next();
      for (var i = 0; i < 10000; i++) {
        final id = source.next();
        expect(id.hex.compareTo(last.hex), greaterThan(0));
        expect(id.hex[12], '7');
        last = id;
      }
    });

    test('the increment carries into the timestamp', () {
      final source = UuidV7Source(
        clock: _FixedClock(DateTime.fromMillisecondsSinceEpoch(1, isUtc: true)),
        random: _MaxRandom(),
      );
      expect(source.next().hex, '0000000000017fffbfffffffffffffff');
      expect(source.next().hex, '00000000000270008000000000000000');
    });

    test('IDs parse only in the two forms', () {
      for (final bad in [
        '-0123456789abcdef0123456789abcdef',
        '01-23456789abcdef0123456789abcdef',
        '0123456789abcdef',
        'x' * 32,
      ]) {
        expect(NodeId.tryParse(bad), isNull, reason: bad);
      }
    });

    test('IDs print as UUIDs and parse in both forms', () {
      final id = NodeId.parse('0123456789abcdef0123456789abcdef');
      expect(id.toString(), '01234567-89ab-cdef-0123-456789abcdef');
      expect(NodeId.parse(id.toString()), id);
      expect(NodeId.root.isRoot, isTrue);
    });
  });

  group('paths', () {
    late AmqhoraContainer c;
    setUp(() => c = createContainer(p.join(dir.path, 'paths.amqhora')));
    tearDown(() => c.close());

    test('children and pathOf of unknown IDs, and soft-deleted children', () {
      final c = AmqhoraContainer.create(sqlite3.openInMemory(), ownsDatabase: true);
      addTearDown(c.close);
      final unknown = NodeId.parse('0123456789abcdef0123456789abcdef');
      expect(() => c.children(unknown), throwsAmqhora(AmqhoraErrorCode.notFound));
      expect(() => c.pathOf(unknown), throwsAmqhora(AmqhoraErrorCode.notFound));
      final a = c.createFile('a');
      c.softDelete(a);
      expect(c.children(NodeId.root), isEmpty);
      expect(c.children(NodeId.root, includeDeleted: true).map((n) => n.id), [a]);
    });

    test('nodeAt and pathOf find each other', () {
      final docs = c.createFolder('Docs');
      final readme = c.createFile('readme.md', parent: docs);
      expect(c.nodeAt('Docs/readme.md')?.id, readme);
      expect(c.nodeAt('/Docs/readme.md/')?.id, readme, reason: 'leading and trailing slashes are ignored');
      expect(c.nodeAt('')?.isRoot, isTrue);
      expect(c.nodeAt('Docs/missing.md'), isNull);
      expect(c.pathOf(readme), 'Docs/readme.md');
      expect(c.pathOf(NodeId.root), '');
    });

    test('nodes in the trash are not found by path', () {
      final docs = c.createFolder('Docs');
      c.createFile('readme.md', parent: docs);
      c.softDelete(docs);
      expect(c.nodeAt('Docs/readme.md'), isNull);
      expect(c.isInTrash(c.children(docs).single.id), isTrue);
    });

    test('timestamps are UTC DateTime values', () {
      final id = c.createFolder('Docs');
      final node = c.node(id)!;
      expect(node.createdAt.isUtc, isTrue);
      expect(node.isFolder, isTrue);
      expect(node.isDeleted, isFalse);
    });
  });

  group('container info and properties', () {
    late AmqhoraContainer c;
    final created = DateTime.utc(2026, 12, 8, 10, 30);
    setUp(
      () => c = createContainer(
        p.join(dir.path, 'info.amqhora'),
        clock: _FixedClock(created),
        createdBy: 'ExampleApp 2.3.0',
        documentType: 'application/vnd.example.project',
      ),
    );
    tearDown(() => c.close());

    test('info is typed', () {
      final info = c.info;
      expect(info.createdAt, created);
      expect(info.createdAt.isUtc, isTrue);
      expect(info.createdBy, 'ExampleApp 2.3.0');
      expect(info.documentType, 'application/vnd.example.project');
      expect(info.formatVersion, formatVersion);
      expect(info.minReaderVersion, formatVersion);
      expect(info.containerId.hex.substring(0, 12), created.millisecondsSinceEpoch.toRadixString(16).padLeft(12, '0'));
    });

    test('without a document type', () {
      final other = createContainer(p.join(dir.path, 'plain.amqhora'));
      addTearDown(other.close);
      expect(other.info.documentType, isNull);
      expect(other.info.createdBy, 'amqhora-dart $packageVersion');
    });

    test('properties can be set, replaced and removed', () {
      expect(c.properties, isEmpty);
      c.setProperty('title', 'Quarterly report');
      c.setProperty('author', 'Jane');
      c.setProperty('title', 'Annual report');
      expect(c.properties, {'author': 'Jane', 'title': 'Annual report'});
      expect(c.properties.keys, ['author', 'title'], reason: 'sorted by key');
      expect(c.property('title'), 'Annual report');
      expect(c.property('missing'), isNull);
      c.removeProperty('author');
      c.removeProperty('missing');
      expect(c.properties, {'title': 'Annual report'});
    });

    test('invalid properties are refused', () {
      Matcher invalid() => throwsAmqhora(AmqhoraErrorCode.invalidProperty);
      expect(() => c.setProperty('', 'x'), invalid());
      expect(() => c.setProperty('ä' * 128, 'x'), invalid());
      expect(() => c.setProperty('k', 'x' * 65537), invalid());
      expect(() => c.setProperty('k', '\uD800'), invalid());
      c.setProperty('ä' * 127, 'x' * 65536);
      expect(c.properties, hasLength(1));
    });
  });

  group('content', () {
    late String path;
    late AmqhoraContainer c;
    setUp(() {
      path = p.join(dir.path, 'content.amqhora');
      c = createContainer(path, chunkSize: 1000);
    });
    tearDown(() => c.close());

    test('binary content larger than a chunk reads back', () {
      final bytes = Uint8List.fromList([for (var i = 0; i < 2500; i++) i % 256]);
      final file = c.createFile('data.bin');
      expect(c.read(file), isNull, reason: 'a new file has no content');
      final v = c.write(file, bytes, mediaType: 'application/octet-stream');
      expect(c.read(file), bytes);
      expect(c.info.chunkSize, 1000);
      expect(c.dump()['blobs'], [
        {
          'hash': c.version(v)!.hash,
          'size': 2500,
          'chunks': [1000, 1000, 500],
        },
      ]);
    });

    test('versions, heads and reading old versions', () {
      final file = c.createFile('a.txt');
      final v1 = c.write(file, _bytes('one'), mediaType: 'text/plain', createdBy: 'Jane');
      final v2 = c.write(file, _bytes('two'), mediaType: 'text/plain', comment: '');
      c.setHead(file, to: v1);
      final v3 = c.write(file, _bytes('branch'), mediaType: 'text/plain');
      expect(c.versions(file).map((v) => v.label), ['1', '2', '1.1.1']);
      expect(c.node(file)!.head, v3);
      expect(c.read(file, version: v2), _bytes('two'));
      expect(c.version(v1)!.createdBy, 'Jane');
      expect(c.version(v2)!.comment, isNull, reason: 'an empty comment is no comment');
      final v4 = c.revert(file, to: v2, comment: 'Back to two');
      expect(c.read(file), _bytes('two'));
      expect(c.version(v4)!.parent, v3);
    });

    test('damaged content is detected', () {
      final file = c.createFile('a.txt');
      c.write(file, _bytes('hello'), mediaType: 'text/plain');
      c.close();
      sqlite3.open(path)
        ..execute("UPDATE blob_chunks SET data = CAST('jello' AS BLOB)")
        ..close();
      c = openContainer(path);
      expect(() => c.read(file), throwsAmqhora(AmqhoraErrorCode.corrupt));
    });

    test('content needs a file', () {
      final folder = c.createFolder('F');
      expect(() => c.read(folder), throwsAmqhora(AmqhoraErrorCode.notAFile));
    });

    test('the chunk size must be 1 byte to 64 MiB', () {
      expect(() => createContainer(p.join(dir.path, 'x.amqhora'), chunkSize: 0), throwsRangeError);
      expect(() => createContainer(p.join(dir.path, 'y.amqhora'), chunkSize: maxChunkSize + 1), throwsRangeError);
    });

    test('media types', () {
      for (final valid in ['text/plain', 'text/plain; charset=utf-8', 'application/vnd.example+json']) {
        expect(isValidMediaType(valid), isTrue, reason: valid);
      }
      for (final invalid in ['', 'text', 'text/', 'text/pl ain', 'text/plain; ä=1', 'a/b/c']) {
        expect(isValidMediaType(invalid), isFalse, reason: invalid);
      }
    });
  });

  group('robustness', () {
    test('the schema is complete, including auto_vacuum', () {
      final db = sqlite3.openInMemory();
      addTearDown(db.close);
      AmqhoraContainer.create(db);
      expect(db.select('PRAGMA auto_vacuum').first.values.first, 2, reason: 'INCREMENTAL');
      expect(db.userVersion, schemaVersion);
    });

    test('a failed write changes nothing', () {
      final c = createContainer(p.join(dir.path, 'x.amqhora'));
      addTearDown(c.close);
      final file = c.createFile('a.txt');
      final before = c.dump();
      expect(() => c.write(file, _bytes('x'), mediaType: 'bad'), throwsAmqhora(AmqhoraErrorCode.invalidMediaType));
      expect(c.dump(), before);
      c.setWritable(file, writable: false);
      final readOnly = c.dump();
      expect(() => c.write(file, _bytes('x'), mediaType: 'text/plain'), throwsAmqhora(AmqhoraErrorCode.notWritable));
      expect(c.dump(), readOnly);
      expect((before['blobs'] as List), isEmpty);
    });

    test('a failure after the first change rolls everything back', () {
      final path = p.join(dir.path, 'x.amqhora');
      final c = createContainer(path);
      addTearDown(c.close);
      final file = c.createFile('a.txt');
      // write stores the blob first, then the version fails
      sqlite3.open(path)
        ..execute("CREATE TRIGGER fail BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT, 'boom'); END")
        ..close();
      final before = c.dump();
      expect(() => c.write(file, _bytes('x'), mediaType: 'text/plain'), throwsA(isA<SqliteException>()));
      expect(c.dump(), before);
      c.createFolder('still works');
    });

    test('a failure inside a caller transaction rolls back only the operation', () {
      final db = sqlite3.openInMemory();
      addTearDown(db.close);
      final c = AmqhoraContainer.create(db);
      final file = c.createFile('a.txt');
      db.execute("CREATE TRIGGER fail BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT, 'boom'); END");
      final before = c.dump();
      db.execute('BEGIN');
      c.createFolder('kept');
      expect(() => c.write(file, _bytes('x'), mediaType: 'text/plain'), throwsA(isA<SqliteException>()));
      db.execute('COMMIT');
      final after = c.dump();
      expect(after['blobs'], before['blobs']);
      expect(c.nodeAt('kept'), isNotNull);
    });

    test('creating or opening inside a transaction is refused', () {
      final db = sqlite3.openInMemory();
      addTearDown(db.close);
      db.execute('BEGIN');
      expect(() => AmqhoraContainer.create(db), throwsStateError);
      db.execute('ROLLBACK');
      AmqhoraContainer.create(db);
      db.execute('BEGIN');
      expect(() => AmqhoraContainer.open(db), throwsStateError);
      db.execute('ROLLBACK');
    });

    test('files that are not containers are refused as such', () {
      final text = File(p.join(dir.path, 'text.amqhora'))..writeAsStringSync('not a database ' * 100);
      expect(() => openContainer(text.path), throwsAmqhora(AmqhoraErrorCode.notAContainer));
      final noMeta = p.join(dir.path, 'no-meta.amqhora');
      createContainer(noMeta).close();
      sqlite3.open(noMeta)
        ..execute('DROP TABLE meta')
        ..close();
      expect(() => openContainer(noMeta), throwsAmqhora(AmqhoraErrorCode.notAContainer));
      final future = p.join(dir.path, 'future.amqhora');
      createContainer(future).close();
      sqlite3.open(future)
        ..execute("UPDATE meta SET value = '99999999999999999999999' WHERE key = 'min_reader_version'")
        ..close();
      expect(() => openContainer(future), throwsAmqhora(AmqhoraErrorCode.unsupportedVersion));
    });

    test('a failed createContainer leaves no file behind', () {
      final path = p.join(dir.path, 'x.amqhora');
      final failingIds = _FailingIds();
      expect(() => createContainer(path, ids: failingIds), throwsStateError);
      expect(File(path).existsSync(), isFalse);
      expect(() => createContainer(path, chunkSize: 0), throwsRangeError);
      expect(File(path).existsSync(), isFalse);
    });

    test('a database that is not empty cannot become a container', () {
      final db = sqlite3.openInMemory()..execute('CREATE TABLE t (x)');
      addTearDown(db.close);
      expect(() => AmqhoraContainer.create(db), throwsArgumentError);
    });

    test('operations join a transaction the caller opened', () {
      final db = sqlite3.openInMemory();
      addTearDown(db.close);
      final c = AmqhoraContainer.create(db);
      db.execute('BEGIN');
      c.createFolder('A');
      expect(() => c.createFolder('A'), throwsAmqhora(AmqhoraErrorCode.nameTaken));
      c.createFolder('B');
      db.execute('ROLLBACK');
      expect(c.children(NodeId.root), isEmpty);
    });

    test('damaged meta values mean "not a container"', () {
      final path = p.join(dir.path, 'x.amqhora');
      createContainer(path).close();
      for (final (key, value) in [
        ('chunk_size', '0'),
        ('chunk_size', 'abc'),
        ('container_id', 'x'),
        ('min_reader_version', '1.x'),
        ('format', 'other'),
        ('format_version', 'one'),
        ('created_at', 'soon'),
        ('created_at', '8640000000000001'),
      ]) {
        final db = sqlite3.open(path);
        final old = db.select('SELECT value FROM meta WHERE key = ?', [key]).first['value'];
        db.execute('UPDATE meta SET value = ? WHERE key = ?', [value, key]);
        db.close();
        expect(() => openContainer(path), throwsAmqhora(AmqhoraErrorCode.notAContainer), reason: '$key = $value');
        sqlite3.open(path)
          ..execute('UPDATE meta SET value = ? WHERE key = ?', [old, key])
          ..close();
      }
      openContainer(path).close();
    });

    test('a version of another file is not found', () {
      final c = createContainer(p.join(dir.path, 'x.amqhora'));
      addTearDown(c.close);
      final a = c.createFile('a');
      final b = c.createFile('b');
      final v = c.write(b, _bytes('b'), mediaType: 'text/plain');
      expect(() => c.read(a, version: v), throwsAmqhora(AmqhoraErrorCode.notFound));
      expect(() => c.versions(NodeId.root), throwsAmqhora(AmqhoraErrorCode.notAFile));
    });
  });

  group('names', () {
    test('valid and invalid names', () {
      expect(isValidName('Ünïcödé ✓'), isTrue);
      expect(isValidName('ä' * 127), isTrue);
      expect(isValidName('ä' * 128), isFalse);
      expect(isValidName('a/b'), isFalse);
      expect(isValidName('tab\there'), isFalse);
      expect(isValidName('\uD800'), isFalse, reason: 'a lone surrogate is not valid Unicode');
      expect(isValidName('..'), isFalse);
      expect(isValidName('...'), isTrue);
    });
  });
}

final class _FixedClock implements Clock {
  _FixedClock(this.time);
  final DateTime time;
  @override
  DateTime now() => time;
}

Uint8List _bytes(String s) => utf8.encode(s);

Matcher throwsAmqhora(AmqhoraErrorCode code) => throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', code));

final class _MaxRandom implements Random {
  @override
  int nextInt(int max) => max - 1;

  @override
  bool nextBool() => true;

  @override
  double nextDouble() => 0;
}

final class _FailingIds implements IdSource {
  @override
  NodeId next() => throw StateError('no IDs');
}
