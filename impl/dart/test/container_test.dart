import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:amqhora/src/testing.dart' show mergeLoadedForTesting, subtreeWalksForTesting;
import 'package:amqhora/src/schema.dart' show schemaSql;
import 'package:amqhora/src/schema_objects.dart';
import 'package:amqhora/src/zip.dart';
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
      c.createFile('readme.md', into: docs);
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
        'DROP TABLE extension_tables',
        'CREATE INDEX cache_nodes_created ON nodes(created_at)',
        'DROP TRIGGER nodes_tombstone; '
            "CREATE TRIGGER nodes_tombstone AFTER DELETE ON nodes BEGIN SELECT 1; END",
        // a BLOB where SQLite keeps text, of a canonical object or of an app's
        "CREATE TABLE x_t (a); PRAGMA writable_schema = ON; UPDATE sqlite_schema SET sql = CAST(sql AS BLOB) "
            "WHERE name = 'x_t'",
        "PRAGMA writable_schema = ON; UPDATE sqlite_schema SET sql = CAST(sql AS BLOB) WHERE name = 'nodes'",
        "CREATE TABLE x_t (a); PRAGMA writable_schema = ON; UPDATE sqlite_schema SET name = CAST(name AS BLOB) "
            "WHERE name = 'x_t'",
        "CREATE TABLE x_t (a); PRAGMA writable_schema = ON; UPDATE sqlite_schema SET tbl_name = CAST(tbl_name AS BLOB) "
            "WHERE name = 'x_t'",
        "CREATE TABLE x_t (a); PRAGMA writable_schema = ON; UPDATE sqlite_schema SET type = CAST(type AS BLOB) "
            "WHERE name = 'x_t'",
        // U+00A0 instead of a space: one unknown column name to SQLite, so blob_hash is no longer guarded
        "PRAGMA writable_schema = ON; UPDATE sqlite_schema SET sql = replace(sql, 'node_id, blob_hash', "
            "'node_id,' || char(160) || 'blob_hash') WHERE name = 'versions_immutable'",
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
        ..execute('CREATE TABLE cache_thumbs (k TEXT)')
        ..execute('CREATE INDEX cache_thumbs_k ON cache_thumbs(k)')
        ..execute(
          "CREATE VIRTUAL TABLE cache_search USING fts5(name, title, description, purpose, tags, content, node_id UNINDEXED, version_id UNINDEXED, tokenize = 'unicode61 remove_diacritics 2')",
        )
        ..execute("INSERT INTO cache_search (name) VALUES ('x')")
        ..close();
      openContainer(extension).close();
    });

    test('a file without the optimisation indexes opens; check reports them, repair creates them', () {
      for (final dropped in [
        ['nodes_parent'],
        ['nodes_head'],
        ['nodes_parent', 'nodes_head'],
      ]) {
        final path = p.join(dir.path, 'old-${dropped.join('-')}.amqhora');
        createContainer(path).close();
        final db = sqlite3.open(path);
        for (final name in dropped) {
          db.execute('DROP INDEX $name');
        }
        db.close();
        final c = openContainer(path);
        final folder = c.createFolder('a');
        c.createFolder('b', into: folder);
        expect(c.maintenance.check(), [
          for (final name in dropped) AmqhoraProblem(AmqhoraProblemKind.missingIndex, 'index $name'),
        ]);
        expect(c.maintenance.repair(), isEmpty);
        expect(c.maintenance.check(), isEmpty);
        // the subtree walks work before and after
        c.trash.delete(folder);
        c.trash.empty();
        expect(c.children(NodeId.root), isEmpty);
        c.close();
        final again = sqlite3.open(path);
        addTearDown(again.close);
        final stored = {
          for (final row in again.select("SELECT name, sql FROM sqlite_schema WHERE type = 'index'"))
            row['name'] as String: normalizeSql('${row['sql']}'),
        };
        final canonical = canonicalSchema(schemaSql);
        for (final name in optimisationIndexes) {
          expect(stored[name], canonical[name]!.$2, reason: name);
        }
        openContainer(path).close();
      }
    });

    test('any other change of an optimisation index is still refused', () {
      for (final change in [
        'DROP INDEX nodes_parent; CREATE INDEX nodes_parent ON nodes(parent_id, name)',
        'DROP INDEX nodes_head; CREATE INDEX nodes_head ON nodes(head_version_id) WHERE head_version_id IS NOT NULL',
        'DROP INDEX nodes_head; CREATE INDEX nodes_head ON versions(id)',
        'DROP INDEX nodes_parent; DROP INDEX tombstones_node',
        'DROP INDEX nodes_parent; CREATE INDEX nodes_parent2 ON nodes(parent_id)',
      ]) {
        final path = p.join(dir.path, 'index-${change.hashCode}.amqhora');
        createContainer(path).close();
        sqlite3.open(path)
          ..execute(change)
          ..close();
        expect(() => openContainer(path), throwsAmqhora(AmqhoraErrorCode.notAContainer), reason: change);
      }
    });

    test('the subtree walks and the merge\'s deletes of versions use the optimisation indexes', () {
      final db = sqlite3.openInMemory()..execute(schemaSql);
      addTearDown(db.close);
      String plan(String sql) => [
        for (final row in db.select(
          'EXPLAIN QUERY PLAN $sql',
          ['?'.allMatches(sql).isEmpty ? null : Uint8List(16)].take('?'.allMatches(sql).length).toList(),
        ))
          row['detail'],
      ].join('\n');
      for (final sql in subtreeWalksForTesting) {
        expect(plan(sql), contains('USING INDEX nodes_parent'), reason: sql);
        // no step reads all of nodes
        expect(plan(sql), isNot(matches(RegExp(r'^SCAN n( |$)', multiLine: true))), reason: sql);
      }
      // the foreign key of head_version_id, checked for every deleted version
      expect(plan('SELECT 1 FROM nodes WHERE head_version_id = ?'), contains('USING COVERING INDEX nodes_head'));
    });

    test('a directory is not a container', () {
      final path = p.join(dir.path, 'folder.amqhora');
      Directory(path).createSync();
      expect(() => openContainer(path), throwsAmqhora(AmqhoraErrorCode.notAContainer));
      expect(() => openContainer(p.join(dir.path, 'missing.amqhora')), throwsA(isA<FileSystemException>()));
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

    test('compressed content needs a newer library', () {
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

    test('moving under a new name is one change', () {
      final c = createContainer(p.join(dir.path, 'm.amqhora'));
      addTearDown(c.close);
      final a = c.createFolder('A');
      final f = c.createFile('f.txt');
      c.move(f, into: a, newName: 'g.txt');
      var n = c.node(f);
      expect((n.parent, n.name, n.changeCount), (a, 'g.txt', 1));
      // the same folder and name: nothing changes
      c.move(f, into: a, newName: 'g.txt');
      expect(c.node(f).changeCount, 1);
      expect(() => c.move(a, into: a, newName: 'B'), throwsAmqhora(AmqhoraErrorCode.cycle));
      expect(() => c.move(f, into: NodeId.root, newName: 'a/b'), throwsAmqhora(AmqhoraErrorCode.invalidName));
      // a rename inside a folder in the trash: parent_id stays out of the update
      c.trash.delete(a);
      c.move(f, into: a, newName: 'h.txt');
      n = c.node(f);
      expect((n.parent, n.name, n.changeCount), (a, 'h.txt', 2));
      expect(() => c.move(f, into: NodeId.root, newName: 'h.txt'), returnsNormally);
      expect(() => c.move(f, into: a, newName: 'i.txt'), throwsAmqhora(AmqhoraErrorCode.inTrash));
    });

    test('a role reads as stored', () {
      final db = sqlite3.openInMemory();
      addTearDown(db.close);
      final c = AmqhoraContainer.create(db);
      final f = c.createFile('f');
      expect(c.role(f), isNull);
      db.execute("UPDATE nodes SET role = 'main-document' WHERE id = ?", [f.bytes]);
      expect(c.role(f), 'main-document');
      expect(() => c.role(NodeId.parse('ffffffffffffffffffffffffffffffff')), throwsAmqhora(AmqhoraErrorCode.notFound));
      db.execute("UPDATE nodes SET role = CAST(x'61ff' AS TEXT) WHERE id = ?", [f.bytes]);
      expect(() => c.role(f), throwsAmqhora(AmqhoraErrorCode.corrupt));
      // the node itself still reads
      expect(c.node(f).name, 'f');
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
      c.trash.delete(a);
      expect(c.children(NodeId.root), isEmpty);
      expect(c.children(NodeId.root, includeDeleted: true).map((n) => n.id), [a]);
    });

    test('nodeAt and pathOf find each other', () {
      final docs = c.createFolder('Docs');
      final readme = c.createFile('readme.md', into: docs);
      expect(c.nodeAt('Docs/readme.md').id, readme);
      expect(c.nodeAt('/Docs/readme.md/').id, readme, reason: 'leading and trailing slashes are ignored');
      expect(c.nodeAt('').isRoot, isTrue);
      expect(() => c.nodeAt('Docs/missing.md'), throwsAmqhora(AmqhoraErrorCode.notFound));
      expect(c.pathOf(readme), 'Docs/readme.md');
      expect(c.pathOf(NodeId.root), '');
    });

    test('nodes in the trash are not found by path', () {
      final docs = c.createFolder('Docs');
      c.createFile('readme.md', into: docs);
      c.trash.delete(docs);
      expect(() => c.nodeAt('Docs/readme.md'), throwsAmqhora(AmqhoraErrorCode.notFound));
      expect(c.trash.contains(c.children(docs).single.id), isTrue);
    });

    test('timestamps are Unix milliseconds from the clock', () {
      final id = c.createFolder('Docs');
      final node = c.node(id);
      expect(node.createdAt, node.changedAt);
      expect(node.isFolder, isTrue);
      expect(node.isDeleted, isFalse);
    });
  });

  group('container info and properties', () {
    late AmqhoraContainer c;
    final created = DateTime.utc(2026, 12, 8, 10, 30);
    setUp(
      () => c = createContainerForTesting(
        p.join(dir.path, 'info.amqhora'),
        clock: _FixedClock(created),
        createdBy: 'ExampleApp 2.3.0',
        documentType: 'application/vnd.example.project',
      ),
    );
    tearDown(() => c.close());

    test('info is typed', () {
      final info = c.info;
      expect(info.createdAt, created.millisecondsSinceEpoch);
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
      // the empty string is no media type, as in every library
      final empty = p.join(dir.path, 'empty-type.amqhora');
      expect(() => createContainer(empty, documentType: ''), throwsArgumentError);
      expect(File(empty).existsSync(), isFalse);
    });

    test('properties can be set, replaced and removed', () {
      expect(c.properties.all, isEmpty);
      c.properties.set('title', 'Quarterly report');
      c.properties.set('author', 'Jane');
      c.properties.set('title', 'Annual report');
      expect(c.properties.all, {'author': 'Jane', 'title': 'Annual report'});
      expect(c.properties.all.keys, ['author', 'title'], reason: 'sorted by key');
      expect(c.properties.get('title'), 'Annual report');
      expect(c.properties.get('missing'), isNull);
      c.properties.remove('author');
      c.properties.remove('missing');
      expect(c.properties.all, {'title': 'Annual report'});
    });

    test('invalid properties are refused', () {
      Matcher invalid() => throwsAmqhora(AmqhoraErrorCode.invalidProperty);
      expect(() => c.properties.set('', 'x'), invalid());
      expect(() => c.properties.set('ä' * 128, 'x'), invalid());
      expect(() => c.properties.set('k', 'x' * 65537), invalid());
      expect(() => c.properties.set('k', '\uD800'), invalid());
      c.properties.set('ä' * 127, 'x' * 65536);
      expect(c.properties.all, hasLength(1));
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
      expect(dumpForTesting(c)['blobs'], [
        {
          'hash': c.version(v).hash,
          'size': 2500,
          'chunks': [1000, 1000, 500],
          'sealed': false,
        },
      ]);
    });

    test('a new file keeps three copies, a folder none', () {
      final file = c.createFile('a.txt');
      expect(c.node(file).keepCopies, defaultKeepCopies);
      expect(c.node(c.createFolder('F')).keepCopies, 0);
      // the head and three previous versions stay; the fifth write prunes the first
      final ids = [
        for (final s in ['one', 'two', 'three', 'four']) c.write(file, _bytes(s), mediaType: 'text/plain'),
      ];
      expect(() => c.version(ids[0]), returnsNormally, reason: 'four versions: kept');
      c.write(file, _bytes('five'), mediaType: 'text/plain');
      expect(() => c.version(ids[0]), throwsAmqhora(AmqhoraErrorCode.notFound), reason: 'five versions: pruned');
      c.setKeepCopies(file, 0);
      expect(() => c.version(ids[3]), throwsAmqhora(AmqhoraErrorCode.notFound), reason: 'keeping 0: pruned');
      c.setKeepCopies(file, null);
      expect(c.node(file).keepCopies, isNull);
      expect(() => c.setKeepCopies(file, -1), throwsRangeError);
    });

    test('the trash of versions', () {
      final file = c.createFile('a.txt');
      c.setKeepCopies(file, null);
      final v1 = c.write(file, _bytes('one'), mediaType: 'text/plain');
      final v2 = c.write(file, _bytes('two'), mediaType: 'text/plain');
      expect(
        () => c.trash.deleteVersion(file, v2),
        throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', AmqhoraErrorCode.isHead)),
      );
      c.trash.deleteVersion(file, v1);
      expect(c.version(v1).isDeleted, isTrue);
      expect(c.read(file, version: v1), _bytes('one'), reason: 'a version in the trash can be read');
      c.trash.empty();
      expect(() => c.version(v1), throwsAmqhora(AmqhoraErrorCode.notFound));
      expect(c.version(v2).parent, isNull, reason: 'the child moves up');
      c.maintenance.collectGarbage();
      expect(dumpForTesting(c)['blobs'], hasLength(1));
    });

    test('versions, heads and reading old versions', () {
      final file = c.createFile('a.txt');
      c.setKeepCopies(file, null);
      final v1 = c.write(file, _bytes('one'), mediaType: 'text/plain', author: 'Jane');
      final v2 = c.write(file, _bytes('two'), mediaType: 'text/plain', comment: '');
      c.setHead(file, v1);
      final v3 = c.write(file, _bytes('branch'), mediaType: 'text/plain');
      expect(c.versions(file).map((v) => v.label), ['1', '2', '1.1.1']);
      expect(c.node(file).head, v3);
      expect(c.read(file, version: v2), _bytes('two'));
      expect(c.version(v1).createdBy, 'Jane');
      expect(c.version(v2).comment, isNull, reason: 'an empty comment is no comment');
      final v4 = c.revert(file, v2, comment: 'Back to two');
      expect(c.read(file), _bytes('two'));
      expect(c.version(v4).parent, v3);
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

  _encryptionTests(() => dir);
  _maintenanceTests(() => dir);
  _streamingTests(() => dir);
  _copyAndSealingTests(() => dir);
  _exchangeTests(() => dir);
  _mergeTests(() => dir);

  group('signatures', () {
    late String path;
    late AmqhoraContainer c;
    final key = AmqhoraSigningKey(Uint8List.fromList(List.generate(32, (i) => i * 7)));
    setUp(() {
      path = p.join(dir.path, 'signatures.amqhora');
      c = createContainer(path);
    });
    tearDown(() => c.close());

    test('sign a version and the container, then change it', () {
      final file = c.createFile('a.txt');
      final v = c.write(file, Uint8List.fromList(utf8.encode('hello')), mediaType: 'text/plain');
      final sig = c.signatures.signVersion(file, v, key, signer: 'Jane');
      final whole = c.signatures.signContainer(key);
      expect(c.signatures.verify(sig), SignatureStatus.valid);
      expect(c.signatures.verify(whole), SignatureStatus.valid);
      final all = c.signatures.all;
      expect([for (final g in all) (g.signer, g.version)], [('Jane', v), (null, null)]);
      expect(all.first.publicKey, key.publicKey);
      expect(c.signatures.ofVersion(v).single.id, sig);
      c.write(file, Uint8List.fromList(utf8.encode('changed')), mediaType: 'text/plain');
      expect(c.signatures.verify(whole), SignatureStatus.changed);
      expect(c.signatures.verify(sig), SignatureStatus.valid);
    });

    test('a forged signature or payload is invalid', () {
      final file = c.createFile('a.txt');
      final v = c.write(file, Uint8List.fromList(utf8.encode('hello')), mediaType: 'text/plain');
      final sig = c.signatures.signVersion(file, v, key);
      final whole = c.signatures.signContainer(key);
      c.close();
      final db = sqlite3.open(path);
      db.execute("UPDATE signatures SET signature = zeroblob(64) WHERE scope = 'container'");
      db.execute(
        "UPDATE signatures SET payload = CAST(replace(CAST(payload AS TEXT), 'text/plain', 'text/html') AS BLOB) "
        "WHERE scope = 'version'",
      );
      db.close();
      c = openContainer(path);
      expect(c.signatures.verify(whole), SignatureStatus.invalid);
      expect(c.signatures.verify(sig), SignatureStatus.invalid);
    });

    test('a seed has 32 bytes', () {
      expect(() => AmqhoraSigningKey(Uint8List(31)), throwsArgumentError);
    });
  });

  group('previews', () {
    late String path;
    late AmqhoraContainer c;
    Uint8List png(String tag) => Uint8List.fromList([0x89, ...'PNG\r\n\x1a\n'.codeUnits, ...utf8.encode(tag)]);
    setUp(() {
      path = p.join(dir.path, 'previews.amqhora');
      c = createContainer(path);
    });
    tearDown(() => c.close());

    test('the preview for a size is the smallest one large enough', () {
      final file = c.createFile('a.txt');
      expect(c.previews.get(file), isNull);
      for (final px in [256, 32, 1024]) {
        c.previews.set(file, png('$px'), maxPx: px);
      }
      for (final (minPx, want) in [(1, 32), (32, 32), (33, 256), (256, 256), (1000, 1024), (4096, 1024)]) {
        expect(c.previews.get(file, minPx: minPx)!.maxPx, want, reason: 'at $minPx px');
      }
      expect(c.previews.all(file).map((p) => p.maxPx), [32, 256, 1024]);
      expect(c.previews.get(file)!.mediaType, 'image/png');
      expect(
        () => c.previews.all(NodeId.parse('0000000000000000000000000000abcd')),
        throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', AmqhoraErrorCode.notFound)),
      );
    });

    test('the container preview is the root\'s', () {
      c.previews.setContainer(png('cover'), maxPx: 128);
      expect(c.previews.container(minPx: 512)!.image, png('cover'));
      expect(c.previews.container()!.node, NodeId.root);
      expect(
        () => c.previews.setContainer(Uint8List.fromList(utf8.encode('GIF89a')), maxPx: 128),
        throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', AmqhoraErrorCode.invalidPreview)),
      );
    });

    test('sealed previews need the key', () {
      c.previews.setContainer(png('cover'), maxPx: 128);
      c.close();
      final db = sqlite3.open(path);
      db.execute("UPDATE previews SET encryption = 'xchacha20poly1305'");
      db.close();
      c = openContainer(path);
      expect(
        () => c.previews.container(),
        throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', AmqhoraErrorCode.locked)),
      );
    });
  });

  group('robustness', () {
    test('after close every call fails with ContainerClosedException, also without owning the database', () async {
      final db = sqlite3.openInMemory();
      addTearDown(db.close);
      final c = createContainerOnDatabaseForTesting(db, argon2MemoryKiB: 8, argon2Passes: 1, chunkSize: 4);
      c.encryption.addPassword('pw');
      final f = c.createFile('f', content: Uint8List.fromList('0123456789'.codeUnits), mediaType: 'text/plain');
      final reading = StreamIterator(c.openRead(f));
      expect(await reading.moveNext(), isTrue);
      final source = StreamController<List<int>>();
      final writing = c.writeFrom(f, source.stream, mediaType: 'text/plain', sealing: Sealing.sealed);
      source.add([1, 2, 3, 4, 5]);
      await Future<void>.delayed(Duration.zero);
      final closed = throwsA(isA<ContainerClosedException>());
      final written = expectLater(writing, closed, reason: 'a streamed write still reading its stream');
      c.close();
      c.close(); // twice is fine
      await source.close();
      await written;
      await expectLater(reading.moveNext(), closed, reason: 'a stream still reading');
      expect(() => c.root, closed);
      expect(() => c.createFolder('x'), closed);
      expect(() => c.read(f), closed);
      expect(() => c.encryption.isUnlocked, closed);
      expect(() => c.encryption.lock(), closed);
      expect(() => c.encryption.unlock('pw'), closed);
      expect(() => c.readTransaction(() => 1), closed);
      expect(() => dumpForTesting(c), closed);
      expect(db.select('SELECT count(*) AS n FROM nodes').first['n'], 2, reason: 'the database stays open');
    });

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
      final before = dumpForTesting(c);
      expect(() => c.write(file, _bytes('x'), mediaType: 'bad'), throwsAmqhora(AmqhoraErrorCode.invalidMediaType));
      expect(dumpForTesting(c), before);
      c.setWritable(file, writable: false);
      final readOnly = dumpForTesting(c);
      expect(() => c.write(file, _bytes('x'), mediaType: 'text/plain'), throwsAmqhora(AmqhoraErrorCode.notWritable));
      expect(dumpForTesting(c), readOnly);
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
      final before = dumpForTesting(c);
      expect(() => c.write(file, _bytes('x'), mediaType: 'text/plain'), throwsA(isA<SqliteException>()));
      expect(dumpForTesting(c), before);
      c.createFolder('still works');
    });

    test('createFile with content creates and writes in one step', () {
      final c = createContainer(p.join(dir.path, 'x.amqhora'));
      addTearDown(c.close);
      final file = c.createFile('a.txt', content: _bytes('hello'), mediaType: 'text/plain', comment: 'first');
      final n = c.node(file);
      final v = c.versions(file).single;
      expect((n.isFile, n.name, n.head), (true, 'a.txt', v.id));
      expect((v.label, v.comment, v.mediaType), ('1', 'first', 'text/plain'));
      expect(c.read(file), _bytes('hello'));
    });

    test('the media type defaults to that of the current version', () async {
      final c = createContainer(p.join(dir.path, 'x.amqhora'));
      addTearDown(c.close);
      final empty = c.createFile('empty');
      String mediaType(VersionId v) => c.version(v).mediaType;
      expect(mediaType(c.write(empty, _bytes('a'))), 'application/octet-stream');
      expect(mediaType(c.write(empty, _bytes('b'), mediaType: 'text/plain')), 'text/plain');
      expect(mediaType(c.write(empty, _bytes('c'))), 'text/plain');
      expect(mediaType(await c.writeFrom(empty, Stream.value([1]))), 'text/plain');
      // a streamed write takes the default when it makes the version
      final source = StreamController<List<int>>();
      final writing = c.writeFrom(empty, source.stream);
      c.write(empty, _bytes('e'), mediaType: 'text/csv');
      source
        ..add([2])
        ..close();
      expect(mediaType(await writing), 'text/csv');
      final streamed = await c.createFileFrom('streamed', Stream.value([1]));
      expect(mediaType(c.node(streamed).head!), 'application/octet-stream');
      expect(() => c.write(empty, _bytes('d'), mediaType: ''), throwsAmqhora(AmqhoraErrorCode.invalidMediaType));
    });

    test('a file without content takes no options of a version', () {
      final c = createContainer(p.join(dir.path, 'x.amqhora'));
      addTearDown(c.close);
      for (final call in <void Function()>[
        () => c.createFile('a', mediaType: 'text/plain'),
        () => c.createFile('a', comment: 'c'),
        () => c.createFile('a', author: 'me'),
        () => c.createFile('a', sealing: Sealing.plain),
        () => c.createFile('a', transaction: (_) {}),
      ]) {
        expect(call, throwsArgumentError);
      }
      expect(c.children(NodeId.root), isEmpty);
    });

    test('unknown IDs and paths are NOT_FOUND', () {
      final c = createContainer(p.join(dir.path, 'x.amqhora'));
      addTearDown(c.close);
      final f = c.createFile('a', content: _bytes('x'));
      final v = c.node(f).head!;
      c.trash.delete(f);
      expect(c.node(f).id, f, reason: 'node finds a node in the trash');
      expect(() => c.nodeAt('a'), throwsAmqhora(AmqhoraErrorCode.notFound), reason: 'nodeAt does not');
      expect(c.version(v).file, f);
      c.trash.empty();
      expect(() => c.node(f), throwsAmqhora(AmqhoraErrorCode.notFound));
      expect(() => c.version(v), throwsAmqhora(AmqhoraErrorCode.notFound));
    });

    test('a failed createFile with content leaves no file behind', () {
      final db = sqlite3.openInMemory();
      addTearDown(db.close);
      final c = AmqhoraContainer.create(db);
      final before = dumpForTesting(c);
      // the write checks fail after the node is inserted
      expect(
        () => c.createFile('a.txt', content: _bytes('x'), mediaType: 'bad'),
        throwsAmqhora(AmqhoraErrorCode.invalidMediaType),
      );
      expect(dumpForTesting(c), before);
      // a failure injected after the node and the blob are stored
      db.execute("CREATE TEMP TRIGGER fail BEFORE INSERT ON main.versions BEGIN SELECT RAISE(ABORT, 'boom'); END");
      expect(
        () => c.createFile('a.txt', content: _bytes('x'), mediaType: 'text/plain'),
        throwsA(isA<SqliteException>()),
      );
      expect(dumpForTesting(c), before);
      db.execute('DROP TRIGGER temp.fail');
      final file = c.createFile('a.txt', content: _bytes('x'), mediaType: 'text/plain');
      expect(c.read(file), _bytes('x'));
    });

    test('a failure inside a caller transaction rolls back only the operation', () {
      final db = sqlite3.openInMemory();
      addTearDown(db.close);
      final c = AmqhoraContainer.create(db);
      final file = c.createFile('a.txt');
      db.execute("CREATE TRIGGER fail BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT, 'boom'); END");
      final before = dumpForTesting(c);
      db.execute('BEGIN');
      c.createFolder('kept');
      expect(() => c.write(file, _bytes('x'), mediaType: 'text/plain'), throwsA(isA<SqliteException>()));
      db.execute('COMMIT');
      final after = dumpForTesting(c);
      expect(after['blobs'], before['blobs']);
      expect(() => c.nodeAt('kept'), returnsNormally);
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
      expect(() => createContainerForTesting(path, ids: failingIds), throwsStateError);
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

final class _CountingIds implements IdSource {
  final _ids = UuidV7Source();
  var count = 0;
  @override
  NodeId next() {
    count++;
    return _ids.next();
  }
}

final class _CountingClock implements Clock {
  var count = 0;
  @override
  DateTime now() {
    count++;
    return DateTime.now();
  }
}

Matcher throwsAmqhora(AmqhoraErrorCode code) => throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', code));

final class _MaxRandom implements Random {
  @override
  int nextInt(int max) => max - 1;

  @override
  bool nextBool() => true;

  @override
  double nextDouble() => 0;
}

void _encryptionTests(Directory Function() dir) {
  group('encryption', () {
    final sodium = Sodium.open();
    Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));
    Uint8List png(String tag) => Uint8List.fromList([0x89, ...'PNG\r\n\x1a\n'.codeUnits, ...utf8.encode(tag)]);

    test('sealed names, content and previews round-trip and never show in the file', () {
      final path = p.join(dir().path, 'sealed.amqhora');
      final c = createContainer(path, sodium: sodium); // the real Argon2id cost, once
      expect(() => c.createFolder('Secret', sealedName: true), throwsAmqhora(AmqhoraErrorCode.notEncrypted));
      c.encryption.addPassword('correct horse', label: 'main');
      final appKey = Uint8List.fromList(List.filled(32, 7));
      c.encryption.addKey(appKey, label: 'keychain');
      final folder = c.createFolder('secret-folder', sealedName: true);
      final file = c.createFile('plan.txt', into: folder, sealedName: true);
      c.previews.set(file, png('thumb'), maxPx: 64);
      final v = c.write(
        file,
        bytes('TOP SECRET CONTENT'),
        mediaType: 'text/plain',
        comment: 'hush comment',
        author: 'Agent Smith',
        sealing: Sealing.sealed,
      );
      expect(c.pathOf(file), 'secret-folder/plan.txt');
      expect(c.nodeAt('secret-folder/plan.txt').id, file);
      c.close();

      final raw = File(path).readAsBytesSync();
      final text = latin1.decode(raw);
      for (final secret in [
        'TOP SECRET CONTENT',
        'secret-folder',
        'plan.txt',
        'hush comment',
        'Agent Smith',
        'thumb',
      ]) {
        expect(text.contains(secret), isFalse, reason: '"$secret" is in the file in clear');
      }

      final r = openContainer(path, sodium: sodium);
      addTearDown(r.close);
      expect(r.encryption.isUnlocked, isFalse);
      final n = r.node(file);
      expect((n.name, n.isNameSealed), ('', true));
      expect(() => r.read(file), throwsAmqhora(AmqhoraErrorCode.locked));
      expect(() => r.pathOf(file), throwsAmqhora(AmqhoraErrorCode.locked));
      expect(() => r.nodeAt('secret-folder'), throwsAmqhora(AmqhoraErrorCode.locked));
      expect(() => r.previews.all(file), throwsAmqhora(AmqhoraErrorCode.locked));
      expect(r.version(v).comment, isNull);
      expect(() => r.encryption.unlock('wrong'), throwsAmqhora(AmqhoraErrorCode.wrongKey));
      r.encryption.unlockWithKey(appKey);
      r.encryption.lock();
      r.encryption.unlock('correct horse');
      expect(utf8.decode(r.read(file)!), 'TOP SECRET CONTENT');
      final version = r.version(v);
      expect((version.isSealed, version.comment, version.createdBy), (true, 'hush comment', 'Agent Smith'));
      final preview = r.previews.all(file).single;
      expect(preview.isSealed, isTrue);
      expect(preview.image, png('thumb'));
      final keys = r.encryption.keys;
      expect(keys.map((k) => k.kdf), ['argon2id', 'raw']);
      expect(keys.first.keyId, keys.last.keyId);
    });

    test('sealed values are bound to their place', () {
      final path = p.join(dir().path, 'bound.amqhora');
      final c = createContainerForTesting(path, sodium: sodium, argon2MemoryKiB: 8, argon2Passes: 1);
      c.encryption.addPassword('pw');
      final a = c.createFile('a', sealedName: true);
      final b = c.createFile('b', sealedName: true);
      c.write(a, bytes('content'), mediaType: 'text/plain', sealing: Sealing.sealed);
      c.close();
      AmqhoraContainer open() {
        final c = openContainer(path, sodium: sodium);
        addTearDown(c.close);
        c.encryption.unlock('pw');
        return c;
      }

      sqlite3.open(path)
        ..execute(
          "UPDATE blob_chunks SET data = CAST(substr(data, 1, length(data) - 1) || CASE WHEN substr(data, -1) = x'00' THEN x'01' ELSE x'00' END AS BLOB)",
        )
        ..close();
      expect(() => open().read(a), throwsAmqhora(AmqhoraErrorCode.corrupt));
      sqlite3.open(path)
        ..execute('UPDATE nodes SET name = (SELECT name FROM nodes WHERE id = ?) WHERE id = ?', [b.bytes, a.bytes])
        ..close();
      expect(() => open().node(a), throwsAmqhora(AmqhoraErrorCode.corrupt));
    });

    test('untrusted Argon2id parameters are refused', () {
      final path = p.join(dir().path, 'params.amqhora');
      final c = createContainerForTesting(path, sodium: sodium, argon2MemoryKiB: 8, argon2Passes: 1);
      c.encryption.addPassword('pw');
      c.close();
      sqlite3.open(path)
        ..execute("UPDATE encryption_keys SET kdf_params = json_set(kdf_params, '\$.memory_kib', 4194304)")
        ..close();
      final r = openContainer(path, sodium: sodium);
      addTearDown(r.close);
      expect(() => r.encryption.unlock('pw'), throwsAmqhora(AmqhoraErrorCode.corrupt));
    });

    test('a failed add leaves the container locked and keyless', () {
      final c = createContainerForTesting(
        p.join(dir().path, 'x.amqhora'),
        sodium: sodium,
        argon2MemoryKiB: 8,
        argon2Passes: 1,
      );
      addTearDown(c.close);
      expect(() => c.encryption.addPassword('pw', label: 'x' * 1025), throwsAmqhora(AmqhoraErrorCode.invalidText));
      expect(c.encryption.isUnlocked, isFalse);
      expect(c.encryption.keys, isEmpty);
    });
  });
}

void _maintenanceTests(Directory Function() dir) {
  group('check, repair, compact', () {
    late String path;
    late AmqhoraContainer c;
    setUp(() {
      path = p.join(dir().path, 'm.amqhora');
      c = createContainer(path, chunkSize: 4);
    });
    tearDown(() => c.close());

    void raw(String sql, [List<Object?> args = const []]) {
      final db = sqlite3.open(path);
      db.execute('PRAGMA foreign_keys = OFF');
      db.execute(sql, args);
      db.close();
    }

    List<String> kinds(List<AmqhoraProblem> problems) => [for (final p in problems) p.kind.value];

    test('a healthy container has no problems', () {
      final f = c.createFile('a.txt');
      c.write(f, Uint8List.fromList(utf8.encode('hello world')), mediaType: 'text/plain');
      expect(c.maintenance.check(), isEmpty);
    });

    test('orphaned content and rows of missing owners are found and repaired', () {
      raw(
        "INSERT INTO blobs (hash, size) VALUES (x'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855', 0)",
      );
      raw("INSERT INTO node_properties (node_id, key, value) VALUES (x'0102030405060708090a0b0c0d0e0f10', 'k', 1)");
      expect(kinds(c.maintenance.check()), ['foreign_key', 'orphaned_blob']);
      expect(c.maintenance.repair(), isEmpty);
      expect(c.maintenance.check(), isEmpty);
    });

    test('text that is not UTF-8 is found and stays', () {
      // valid UTF-8, a leading U+FEFF included, is fine; an encoded surrogate is not
      final f = c.createFile('\uFEFFé ✓ 😀.txt');
      c.nodeProperties.set(f, 'title', 'naïve');
      expect(c.maintenance.check(content: false), isEmpty);
      raw("UPDATE node_properties SET value = CAST(x'eda080' AS TEXT)");
      final problems = c.maintenance.check(content: false);
      expect(kinds(problems), ['invalid_text']);
      expect(problems.single.detail, 'node_properties.value of ${f.hex} 7469746c65 is not UTF-8');
      expect(kinds(c.maintenance.repair(content: false)), ['invalid_text']);
    });

    test('damaged content is found and stays', () {
      final f = c.createFile('a.txt');
      c.write(f, Uint8List.fromList(utf8.encode('hello world')), mediaType: 'text/plain');
      raw("UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0");
      expect(kinds(c.maintenance.check(content: true)), ['damaged_content']);
      // by default nothing reads the content, as in Rust and Kotlin
      expect(c.maintenance.check(), isEmpty);
      expect(c.maintenance.check(content: false), isEmpty);
      expect(c.maintenance.repair(), isEmpty);
      raw('DELETE FROM blob_chunks WHERE seq = 1');
      expect(c.maintenance.repair(content: true).single.detail, contains('chunk 1 is missing'));
    });

    test('a node outside the tree is found', () {
      final a = c.createFolder('a');
      final db = sqlite3.open(path);
      final trigger = db.select("SELECT sql FROM sqlite_schema WHERE name = 'nodes_parent_update'").first.values.first;
      db
        ..execute('DROP TRIGGER nodes_parent_update')
        ..execute('UPDATE nodes SET parent_id = id WHERE id = ?', [a.bytes])
        ..execute(trigger as String)
        ..close();
      expect(kinds(c.maintenance.check()), ['unreachable_node']);
    });

    test('a node outside the tree whose ID is not 16 bytes is found', () {
      final a = c.createFolder('a');
      final db = sqlite3.open(path)
        ..execute('PRAGMA foreign_keys = OFF')
        ..execute('PRAGMA ignore_check_constraints = ON');
      final triggers = [
        for (final row in db.select(
          "SELECT name, sql FROM sqlite_schema WHERE type = 'trigger' AND tbl_name = 'nodes'",
        ))
          (row['name'] as String, row['sql'] as String),
      ];
      for (final (name, _) in triggers) {
        db.execute('DROP TRIGGER $name');
      }
      db.execute(
        "UPDATE nodes SET id = x'0102030405060708090a0b0c0d0e0f', parent_id = x'0102030405060708090a0b0c0d0e0f' "
        'WHERE id = ?',
        [a.bytes],
      );
      for (final (_, sql) in triggers) {
        db.execute(sql);
      }
      db.close();
      // the CHECK of the ID is broken too: the file was damaged after it opened
      expect(
        [for (final p in c.maintenance.check()) '$p'],
        ['integrity: CHECK constraint failed in nodes', 'unreachable_node: node 0102030405060708090a0b0c0d0e0f'],
      );
    });

    test('foreign_key and damaged_content are worded as in every library', () {
      raw("INSERT INTO node_properties (node_id, key, value) VALUES (x'0102030405060708090a0b0c0d0e0f10', 'k', 1)");
      raw("PRAGMA ignore_check_constraints = ON; INSERT INTO blobs (hash, size) VALUES (x'0102', 0)");
      final problems = c.maintenance.check(content: true);
      expect(
        [for (final p in problems) p.toString()],
        [
          'integrity: CHECK constraint failed in blobs',
          'foreign_key: node_properties row null refers to a missing nodes',
          'orphaned_blob: blob 0102',
          'damaged_content: blob 0102: the hash is not 32 bytes long',
        ],
      );
    });

    test('repair reads the clock once', () {
      final clock = _CountingClock();
      final d = createContainerForTesting(p.join(dir().path, 'clock.amqhora'), clock: clock);
      addTearDown(d.close);
      final before = clock.count;
      d.maintenance.repair();
      expect(clock.count, before + 1);
    });

    test('compact gives space back', () {
      final f = c.createFile('big.bin');
      c.write(f, Uint8List(200000), mediaType: 'application/octet-stream');
      c.trash.purge(f);
      c.maintenance.collectGarbage();
      expect(c.maintenance.compact(), greaterThan(100000));
      expect(c.maintenance.compact(), 0);
      expect(c.maintenance.check(), isEmpty);
    });

    test('sealed content is checked while unlocked', () {
      c.close();
      c = createContainerForTesting(p.join(dir().path, 's.amqhora'), argon2MemoryKiB: 8, argon2Passes: 1);
      path = p.join(dir().path, 's.amqhora');
      c.encryption.addPassword('pw');
      final f = c.createFile('a');
      c.write(f, Uint8List.fromList(utf8.encode('secret!!')), mediaType: 'text/plain', sealing: Sealing.sealed);
      expect(c.maintenance.check(content: true), isEmpty);
      raw(
        "UPDATE blob_chunks SET data = CAST(substr(data, 1, length(data) - 1) || CASE WHEN substr(data, -1) = x'00' THEN x'01' ELSE x'00' END AS BLOB) WHERE seq = 0",
      );
      expect(c.maintenance.check(content: true).single.detail, contains('chunk 0 does not open'));
      c.encryption.lock();
      expect(c.maintenance.check(content: true), isEmpty);
    });
  });
}

void _streamingTests(Directory Function() dir) {
  group('streaming', () {
    late AmqhoraContainer c;
    setUp(
      () => c = createContainerForTesting(
        p.join(dir().path, 's.amqhora'),
        chunkSize: 4,
        argon2MemoryKiB: 8,
        argon2Passes: 1,
      ),
    );
    tearDown(() => c.close());
    final text = Uint8List.fromList(utf8.encode('0123456789abcdefghij!')); // 21 bytes, 6 chunks

    Future<List<int>> all(Stream<Uint8List> s) => s.fold(<int>[], (a, b) => a..addAll(b));

    test("a staging table that cannot be dropped does not hide the stream's own error", () async {
      final db = sqlite3.openInMemory();
      final d = AmqhoraContainer.create(db, chunkSize: 1024);
      addTearDown(d.close);
      final f = d.createFile('a');
      final source = StreamController<List<int>>();
      final writing = d.writeFrom(f, source.stream, mediaType: 'text/plain');
      source.add(utf8.encode('abc')); // buffered, no chunk staged yet
      await pumpEventQueue();
      db.close(); // not the container's: dropping the staging table fails
      source.addError(StateError('the source failed'));
      await expectLater(writing, throwsA(isA<StateError>().having((e) => e.message, 'message', 'the source failed')));
      await source.close();
    });

    test('reads all or part of the content, across chunks', () async {
      final f = c.createFile('a');
      c.write(f, text, mediaType: 'text/plain');
      expect(await all(c.openRead(f)), text);
      expect(await c.openRead(f).length, 6);
      expect(utf8.decode(await all(c.openRead(f, start: 3, end: 9))), '345678');
      expect(utf8.decode(await all(c.openRead(f, start: 20))), '!');
      expect(await all(c.openRead(f, start: 21)), isEmpty);
      expect(() => all(c.openRead(f, start: 22)), throwsRangeError);
      expect(await all(c.openRead(c.createFile('empty'))), isEmpty);
    });

    test('writing a stream stores what write stores', () async {
      final a = c.createFile('a'), b = c.createFile('b');
      final va = c.write(a, text, mediaType: 'text/plain', comment: 'c');
      final vb = await c.writeFrom(
        b,
        Stream.fromIterable([text.sublist(0, 1), text.sublist(1, 10), <int>[], text.sublist(10)]),
        mediaType: 'text/plain',
        comment: 'c',
      );
      expect(c.version(vb).hash, c.version(va).hash);
      expect(c.read(b), text);
      expect((dumpForTesting(c)['blobs'] as List).length, 1);
      final empty = await c.writeFrom(c.createFile('e'), const Stream.empty(), mediaType: 'text/plain');
      expect(c.version(empty).size, 0);
    });

    test('a write that cannot succeed fails before reading the stream', () async {
      final f = c.createFile('a');
      c.setWritable(f, writable: false);
      var listened = false;
      final source = StreamController<List<int>>(onListen: () => listened = true);
      await expectLater(
        c.writeFrom(f, source.stream, mediaType: 'text/plain'),
        throwsAmqhora(AmqhoraErrorCode.notWritable),
      );
      expect(listened, isFalse);
      await expectLater(
        c.writeFrom(f, source.stream, mediaType: 'nope'),
        throwsAmqhora(AmqhoraErrorCode.invalidMediaType),
      );
    });

    test('a file changed while streaming is checked again', () async {
      final f = c.createFile('a');
      final source = StreamController<List<int>>();
      final writing = c.writeFrom(f, source.stream, mediaType: 'text/plain');
      source.add(text);
      await Future<void>.delayed(Duration.zero);
      c.setWritable(f, writable: false);
      final failed = expectLater(writing, throwsAmqhora(AmqhoraErrorCode.notWritable));
      await source.close();
      await failed;
      expect(c.versions(f), isEmpty);
    });

    test('sealed content streams both ways', () async {
      c.encryption.addPassword('pw');
      final f = c.createFile('a');
      await c.writeFrom(f, Stream.value(text), mediaType: 'text/plain', sealing: Sealing.sealed);
      expect(await all(c.openRead(f, start: 2, end: 6)), text.sublist(2, 6));
      expect(await all(c.openRead(f)), text);
      c.encryption.lock();
      await expectLater(all(c.openRead(f)), throwsAmqhora(AmqhoraErrorCode.locked));
      await expectLater(
        c.writeFrom(f, Stream.value(text), mediaType: 'text/plain', sealing: Sealing.sealed),
        throwsAmqhora(AmqhoraErrorCode.locked),
      );
    });

    test('creating a file from a stream stores what createFile with content stores', () async {
      final a = c.createFile('a', content: text, mediaType: 'text/plain');
      final b = await c.createFileFrom(
        'b',
        Stream.fromIterable([text.sublist(0, 1), text.sublist(1, 10), <int>[], text.sublist(10)]),
        mediaType: 'text/plain',
        comment: 'c',
      );
      final vb = c.version(c.node(b).head!);
      expect(vb.label, '1');
      expect(vb.comment, 'c');
      expect(vb.hash, c.version(c.node(a).head!).hash);
      expect(c.read(b), text);
      expect((dumpForTesting(c)['blobs'] as List).length, 1);
      // the checks of createFile with content run before the first byte is read
      var listened = false;
      final unread = StreamController<List<int>>(onListen: () => listened = true);
      for (final (call, code) in [
        (() => c.createFileFrom('a', unread.stream, mediaType: 'text/plain'), AmqhoraErrorCode.nameTaken),
        (() => c.createFileFrom('', unread.stream, mediaType: 'nope'), AmqhoraErrorCode.invalidName),
        (() => c.createFileFrom('c', unread.stream, mediaType: 'nope'), AmqhoraErrorCode.invalidMediaType),
        (
          () => c.createFileFrom('c', unread.stream, mediaType: 'text/plain', sealing: Sealing.sealed),
          AmqhoraErrorCode.notEncrypted,
        ),
      ]) {
        await expectLater(call(), throwsAmqhora(code));
      }
      expect(listened, isFalse);
      expect(c.children(NodeId.root), hasLength(2));
    });

    test('a failing stream leaves no file', () async {
      final source = StreamController<List<int>>();
      final creating = c.createFileFrom('a', source.stream, mediaType: 'text/plain');
      source
        ..add(text)
        ..addError(const FileSystemException('broken'));
      await expectLater(creating, throwsA(isA<FileSystemException>()));
      await source.close();
      final dump = dumpForTesting(c);
      expect(dump['nodes'], hasLength(1));
      expect(dump['blobs'], isEmpty);
      // the name is still free
      await c.createFileFrom('a', Stream.value(text), mediaType: 'text/plain');
    });

    test("an error of this library from the stream comes through as it is", () async {
      final f = c.createFile('f');
      for (final error in <Object>[
        AmqhoraException(AmqhoraErrorCode.corrupt, 'the source is damaged'),
        AmqhoraException(AmqhoraErrorCode.locked, 'the source is locked'),
        const ContentChangedException(),
      ]) {
        final same = throwsA(predicate((e) => identical(e, error)));
        await expectLater(c.writeFrom(f, Stream.error(error), mediaType: 'text/plain'), same);
        await expectLater(c.createFileFrom('a', Stream.error(error), mediaType: 'text/plain'), same);
      }
      // also from another container's reader: its content changed under it
      final d = createContainer(p.join(dir().path, 'other.amqhora'), chunkSize: 2);
      addTearDown(d.close);
      final g = d.createFile('g', content: _bytes('0123456789'), mediaType: 'text/plain');
      final source = StreamController<List<int>>();
      final writing = c.writeFrom(f, source.stream, mediaType: 'text/plain');
      final reader = d.openReader(g);
      source.add(reader.nextChunk()!);
      d.trash.purge(g);
      d.maintenance.collectGarbage();
      Object? changed;
      try {
        reader.nextChunk();
      } catch (e) {
        changed = e;
      }
      expect(changed, isA<ContentChangedException>());
      source.addError(changed!);
      await expectLater(writing, throwsA(predicate((e) => identical(e, changed))));
      await source.close();
      expect(c.node(f).head, isNull);
    });

    test('a streamed write on a closed container draws neither IDs nor the time', () async {
      final ids = _CountingIds();
      final clock = _CountingClock();
      final d = createContainerForTesting(p.join(dir().path, 'closed.amqhora'), ids: ids, clock: clock);
      final f = d.createFile('f');
      d.close();
      final (drawnIds, readTimes) = (ids.count, clock.count);
      final closed = throwsA(isA<ContainerClosedException>());
      await expectLater(d.writeFrom(f, Stream.value([1]), mediaType: 'text/plain'), closed);
      await expectLater(d.writeFrom(f, Stream.value([1]), transaction: (_) {}), closed);
      await expectLater(d.createFileFrom('a', Stream.value([1]), mediaType: 'text/plain'), closed);
      await expectLater(d.createFileFrom('a', Stream.value([1]), transaction: (_) {}), closed);
      expect((ids.count, clock.count), (drawnIds, readTimes));
    });

    test('creating a file from a stream checks again at the end', () async {
      final source = StreamController<List<int>>();
      final creating = c.createFileFrom('a', source.stream, mediaType: 'text/plain');
      source.add(text);
      await Future<void>.delayed(Duration.zero);
      c.createFile('a');
      final failed = expectLater(creating, throwsAmqhora(AmqhoraErrorCode.nameTaken));
      await source.close();
      await failed;
      expect(dumpForTesting(c)['blobs'], isEmpty);
    });

    test('creating a file from a stream draws what createFile with content draws', () async {
      Future<int> drawn({required bool stream}) async {
        final random = _CountingRandom();
        final s = createContainerForTesting(
          p.join(dir().path, 'r${stream ? 1 : 0}.amqhora'),
          chunkSize: 4,
          argon2MemoryKiB: 8,
          argon2Passes: 1,
          random: random,
        );
        addTearDown(s.close);
        s.encryption.addPassword('pw');
        final before = random.drawn;
        if (stream) {
          await s.createFileFrom(
            's',
            Stream.value(text),
            mediaType: 'text/plain',
            sealedName: true,
            sealing: Sealing.sealed,
          );
        } else {
          s.createFile('s', content: text, mediaType: 'text/plain', sealedName: true, sealing: Sealing.sealed);
        }
        return random.drawn - before;
      }

      final direct = await drawn(stream: false);
      expect(direct, isPositive);
      expect(await drawn(stream: true), direct);
    });
  });
}

final class _CountingRandom implements RandomSource {
  final _source = SecureRandomSource();
  var drawn = 0;

  @override
  Uint8List bytes(int length) {
    drawn += length;
    return _source.bytes(length);
  }
}

final class _FailingIds implements IdSource {
  @override
  NodeId next() => throw StateError('no IDs');
}

void _copyAndSealingTests(Directory Function() dir) {
  group('copies, sealing and a new data key', () {
    late String path;
    late AmqhoraContainer c;
    setUp(() {
      path = p.join(dir().path, 'c.amqhora');
      c = createContainerForTesting(path, chunkSize: 4, argon2MemoryKiB: 8, argon2Passes: 1);
    });
    tearDown(() => c.close());
    Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));
    String fileText() => latin1.decode(File(path).readAsBytesSync());

    test('a copy of a read-only file has its content as version 1', () {
      final f = c.createFile('a.txt');
      c.write(f, bytes('one'), mediaType: 'text/plain');
      c.write(f, bytes('two'), mediaType: 'text/plain', comment: 'second');
      c.setWritable(f, writable: false);
      final copy = c.copy(f, into: NodeId.root, newName: 'b.txt');
      final n = c.node(copy);
      expect((n.name, n.isWritable), ('b.txt', false));
      final versions = c.versions(copy);
      expect(versions.single.label, '1');
      expect(versions.single.comment, isNull);
      expect(utf8.decode(c.read(copy)!), 'two');
      expect(() => c.copy(f, into: NodeId.root), throwsAmqhora(AmqhoraErrorCode.nameTaken));
    });

    test('sealing removes what was plain from the file', () {
      final folder = c.createFolder('Plain folder');
      final f = c.createFile('plain-name.txt', into: folder);
      c.write(f, bytes('PLAIN CONTENT'), mediaType: 'text/plain', comment: 'plain comment');
      expect(() => c.encryption.seal(folder), throwsAmqhora(AmqhoraErrorCode.notEncrypted));
      c.encryption.addPassword('pw');
      c.encryption.seal(folder);
      expect(c.node(f).isNameSealed, isTrue);
      expect(utf8.decode(c.read(f)!), 'PLAIN CONTENT');
      expect(c.versions(f).single.comment, 'plain comment');
      c.close();
      c = openContainerForTesting(path, argon2MemoryKiB: 8, argon2Passes: 1);
      for (final secret in ['PLAIN CONTENT', 'Plain folder', 'plain-name', 'plain comment']) {
        expect(fileText().contains(secret), isFalse, reason: '"$secret" is still in the file');
      }
      c.encryption.unlock('pw');
      expect(c.pathOf(f), 'Plain folder/plain-name.txt');
    });

    test('a new data key locks out the old passwords and keys', () {
      c.encryption.addPassword('old');
      c.encryption.addKey(Uint8List(32));
      final f = c.createFile('s', sealedName: true);
      c.write(f, bytes('secret'), mediaType: 'text/plain', sealing: Sealing.sealed);
      c.encryption.rekeyWithPassword('new', label: 'fresh');
      expect(c.encryption.keys.single.label, 'fresh');
      expect(utf8.decode(c.read(f)!), 'secret');
      c.encryption.lock();
      expect(() => c.encryption.unlock('old'), throwsAmqhora(AmqhoraErrorCode.wrongKey));
      expect(() => c.encryption.unlockWithKey(Uint8List(32)), throwsAmqhora(AmqhoraErrorCode.wrongKey));
      c.encryption.unlock('new');
      expect(c.pathOf(f), 's');
      expect(utf8.decode(c.read(f)!), 'secret');
      expect(c.maintenance.check(), isEmpty);
    });

    test('a data key that another connection replaced is forgotten: LOCKED, nothing stored', () {
      c.encryption.addPassword('old');
      final f = c.createFile('s');
      c.write(f, bytes('first'), mediaType: 'text/plain', sealing: Sealing.sealed);
      final b = openContainerForTesting(path, argon2MemoryKiB: 8, argon2Passes: 1)..encryption.unlock('old');
      addTearDown(b.close);
      b.encryption.rekeyWithPassword('new');
      final heads = c.node(f).head;
      expect(
        () => c.write(f, bytes('second'), mediaType: 'text/plain', sealing: Sealing.sealed),
        throwsAmqhora(AmqhoraErrorCode.locked),
      );
      expect(c.encryption.isUnlocked, isFalse);
      expect(c.node(f).head, heads, reason: 'nothing stored');
      expect(() => c.encryption.addPassword('third'), throwsAmqhora(AmqhoraErrorCode.locked));
      expect(b.encryption.keys, hasLength(1));
      expect(utf8.decode(b.read(f)!), 'first');
      c.encryption.unlock('new');
      expect(utf8.decode(c.read(f)!), 'first');
    });

    test('add_password after another connection replaced the data key gives LOCKED', () {
      c.encryption.addPassword('old');
      final b = openContainerForTesting(path, argon2MemoryKiB: 8, argon2Passes: 1)..encryption.unlock('old');
      addTearDown(b.close);
      b.encryption.rekeyWithPassword('new');
      expect(() => c.encryption.addPassword('third'), throwsAmqhora(AmqhoraErrorCode.locked));
      expect(c.encryption.isUnlocked, isFalse);
      expect(b.encryption.keys, hasLength(1));
    });

    group('after another connection replaced the data key', () {
      late NodeId f;
      late VersionId v;
      late AmqhoraContainer b;
      setUp(() {
        c.encryption.addPassword('old');
        f = c.createFile('hidden', sealedName: true);
        v = c.write(f, bytes('sealed content'), mediaType: 'text/plain', comment: 'secret', sealing: Sealing.sealed);
        b = openContainerForTesting(path, argon2MemoryKiB: 8, argon2Passes: 1)..encryption.unlock('old');
      });
      tearDown(() => b.close());

      test('node reads the sealed name as locked and forgets the key', () {
        b.encryption.rekeyWithPassword('new');
        final n = c.node(f);
        expect((n.name, n.isNameSealed), ('', true));
        expect(c.root.id, NodeId.root);
        expect(c.encryption.isUnlocked, isFalse);
      });

      test('version reads the sealed comment as locked and forgets the key', () {
        b.encryption.rekeyWithPassword('new');
        expect(c.version(v).comment, isNull);
        expect(c.encryption.isUnlocked, isFalse);
      });

      test('isUnlocked forgets the key', () {
        b.encryption.rekeyWithPassword('new');
        expect(c.encryption.isUnlocked, isFalse);
        expect(() => c.read(f), throwsAmqhora(AmqhoraErrorCode.locked));
      });

      test('openRead gives ContentChangedException when a rekey replaced the content mid-stream', () async {
        final chunks = StreamIterator(c.openRead(f));
        expect(await chunks.moveNext(), isTrue);
        expect(utf8.decode(chunks.current), 'seal');
        b.encryption.rekeyWithPassword('new');
        await expectLater(() async {
          while (await chunks.moveNext()) {}
        }(), throwsA(isA<ContentChangedException>()));
        // the same for a reader that pulls
        c.encryption.unlock('new');
        final reader = c.openReader(f);
        expect(utf8.decode(reader.nextChunk()!), 'seal');
        b.encryption.rekeyWithPassword('newer');
        expect(reader.nextChunk, throwsA(isA<ContentChangedException>()));
        expect(c.encryption.isUnlocked, isFalse);
      });

      test('openRead gives LOCKED when the key goes but the content stays', () async {
        final chunks = StreamIterator(c.openRead(f));
        expect(await chunks.moveNext(), isTrue);
        c.encryption.lock();
        await expectLater(() async {
          while (await chunks.moveNext()) {}
        }(), throwsAmqhora(AmqhoraErrorCode.locked));
      });
    });

    test('isUnlocked answers from the key it holds when the check cannot read the file', () {
      c.encryption.addPassword('pw');
      sqlite3.open(path)
        ..execute('ALTER TABLE encryption_keys RENAME TO x_keys')
        ..close();
      expect(c.encryption.isUnlocked, isTrue);
      c.encryption.lock();
      expect(c.encryption.isUnlocked, isFalse);
    });

    test('a sealed stream is staged sealed and reads back', () async {
      c.encryption.addPassword('pw');
      final f = c.createFile('s');
      final source = StreamController<List<int>>();
      final done = c.writeFrom(f, source.stream, mediaType: 'text/plain', sealing: Sealing.sealed);
      source.add(bytes('STAGED SECRET'));
      await Future<void>.delayed(Duration.zero);
      await source.close();
      await done;
      expect(utf8.decode(c.read(f)!), 'STAGED SECRET');
      expect(() => c.openRead(c.createFile('empty'), end: 1).toList(), throwsRangeError);
    });
  });
}

void _exchangeTests(Directory Function() dir) {
  group('exchange', () {
    late AmqhoraContainer c;
    String at(String name) => p.join(dir().path, name);
    setUp(() => c = createContainerForTesting(at('c.amqhora'), chunkSize: 4, argon2MemoryKiB: 8, argon2Passes: 1));
    tearDown(() => c.close());
    Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));

    void fill() {
      final docs = c.createFolder('Docs');
      c.createFolder('Empty', into: docs);
      c.write(c.createFile('notes ✓.md', into: docs), bytes('# Notes\n' * 50), mediaType: 'text/markdown');
      c.write(c.createFile('a.bin'), Uint8List.fromList(List.generate(300, (i) => i % 256)), mediaType: 'x/y');
      c.createFile('no content');
      final gone = c.createFile('gone');
      c.write(gone, bytes('GONEGONE'), mediaType: 'text/plain');
      c.trash.delete(gone);
    }

    Map<String, String?> tree(AmqhoraContainer from) {
      final out = <String, String?>{};
      void walk(NodeId folder, String prefix) {
        for (final n in from.children(folder)) {
          final path = '$prefix${n.name}';
          if (n.isFile) {
            out[path] = utf8.decode(from.read(n.id) ?? Uint8List(0), allowMalformed: true);
          } else {
            out['$path/'] = null;
            walk(n.id, '$path/');
          }
        }
      }

      walk(NodeId.root, '');
      return out;
    }

    for (final format in AmqhoraArchive.values) {
      test('export and import round-trip through ${format.name}', () {
        fill();
        final path = at('out.${format.name}');
        expect(c.exchange.exportTo(path, format: format), 3);
        expect(() => c.exchange.exportTo(path, format: format), throwsA(isA<FileSystemException>()));
        final d = createContainer(at('d.amqhora'));
        try {
          final into = d.createFolder('Imported');
          expect(
            d.exchange.importFrom(
              path,
              format: format,
              into: into,
              mediaTypeOf: (p) => p.endsWith('.md') ? 'text/markdown' : 'application/octet-stream',
            ),
            3,
          );
          final expected = {
            for (final MapEntry(:key, :value) in tree(c).entries) 'Imported/$key': key == 'no content' ? '' : value,
          };
          expect(tree(d), {'Imported/': null, ...expected});
          final md = d.nodeAt('Imported/Docs/notes ✓.md');
          expect(d.versions(md.id).single.mediaType, 'text/markdown');
          // a second import into the same folder: the folders are reused, the files clash
          expect(
            () => d.exchange.importFrom(path, format: format, into: into),
            throwsAmqhora(AmqhoraErrorCode.nameTaken),
          );
          expect(d.children(into).length, 3);
        } finally {
          d.close();
        }
      });
    }

    test('a ZIP file with a bad name is refused as a whole', () {
      final zip = ZipWriter(at('bad.zip'))
        ..add(ZipEntry('ok.txt', 1704067200000, bytes('ok')))
        ..add(ZipEntry('../evil.txt', 1704067200000, bytes('evil')));
      zip.close();
      expect(
        () => c.exchange.importFrom(at('bad.zip'), format: AmqhoraArchive.zip),
        throwsAmqhora(AmqhoraErrorCode.invalidName),
      );
      expect(c.children(NodeId.root), isEmpty);
      File(at('broken.zip')).writeAsBytesSync([1, 2, 3]);
      expect(
        () => c.exchange.importFrom(at('broken.zip'), format: AmqhoraArchive.zip),
        throwsA(isA<DamagedArchiveException>()),
      );
    });

    test('sealed names and content need the key to export', () {
      c.encryption.addPassword('pw');
      c.exchange.importFrom(
        _writeFolder(at('src'), {'s/x.txt': 'secret'}),
        format: AmqhoraArchive.folder,
        sealed: true,
      );
      expect(c.nodeAt('s/x.txt').isNameSealed, isTrue);
      c.encryption.lock();
      expect(
        () => c.exchange.exportTo(at('out'), format: AmqhoraArchive.folder),
        throwsAmqhora(AmqhoraErrorCode.locked),
      );
      expect(FileSystemEntity.typeSync(at('out')), FileSystemEntityType.notFound);
      c.encryption.unlock('pw');
      c.exchange.exportTo(at('out'), format: AmqhoraArchive.folder);
      expect(File(p.join(at('out'), 's', 'x.txt')).readAsStringSync(), 'secret');
    });

    test('an import updates files with content longer than a chunk, sealed like their current version', () {
      c.encryption.addPassword('pw');
      final plain = c.createFile('plain.txt', content: bytes('old plain'));
      final sealed = c.createFile('sealed.txt', content: bytes('old sealed'), sealing: Sealing.sealed);
      final src = _writeFolder(at('src'), {
        'plain.txt': 'new plain content',
        'sealed.txt': 'new sealed content',
        'new.txt': 'a new file',
      });
      expect(
        c.exchange.importFrom(
          src,
          format: AmqhoraArchive.folder,
          updateExisting: true,
          comment: 'synced',
          author: 'me',
          mediaTypeOf: (_) => 'text/plain',
        ),
        3,
      );
      for (final (file, content, isSealed) in [
        (plain, 'new plain content', false),
        (sealed, 'new sealed content', true),
        (c.nodeAt('new.txt').id, 'a new file', false),
      ]) {
        final head = c.version(c.node(file).head!);
        expect((head.isSealed, head.comment, head.createdBy, head.mediaType), (isSealed, 'synced', 'me', 'text/plain'));
        expect(utf8.decode(c.read(file)!), content);
      }
      // the sealed content is stored under its keyed hash, and reads back whole
      expect(c.maintenance.check(), isEmpty);
      // without the key, like the current version fails at the sealed file,
      // and the update of the plain one before it is undone
      c.encryption.lock();
      expect(
        () => c.exchange.importFrom(src, format: AmqhoraArchive.folder, updateExisting: true),
        throwsAmqhora(AmqhoraErrorCode.locked),
      );
      expect(c.versions(plain).length, 2);
      // plain content over the sealed one needs no key
      expect(
        c.exchange.importFrom(src, format: AmqhoraArchive.folder, updateExisting: true, sealing: Sealing.plain),
        3,
      );
      final head = c.version(c.node(sealed).head!);
      expect((head.isSealed, head.label), (false, '3'));
    });

    test('a clean copy has no trash, no history and a new container ID', () {
      fill();
      final f = c.nodeAt('a.bin').id;
      c.setKeepCopies(f, null);
      c.write(f, bytes('second'), mediaType: 'x/y');
      c.setDeletable(f, deletable: false);
      c.trash.purge(c.createFile('purged'));
      c.maintenance.cleanCopy(at('clean.amqhora'));
      expect(() => c.maintenance.cleanCopy(at('clean.amqhora')), throwsA(isA<FileSystemException>()));
      final d = openContainer(at('clean.amqhora'));
      try {
        expect(d.info.containerId, isNot(c.info.containerId));
        expect(tree(d), {...tree(c)}..remove('gone'));
        expect(d.versions(f).single.parent, isNull);
        expect(d.node(f).isDeletable, isFalse);
        expect(d.maintenance.check(), isEmpty);
        expect(latin1.decode(File(at('clean.amqhora')).readAsBytesSync()).contains('GONE'), isFalse);
      } finally {
        d.close();
      }
      c.maintenance.cleanCopy(at('history.amqhora'), history: true);
      final h = openContainer(at('history.amqhora'));
      expect(h.versions(f).length, 2);
      h.close();
    });
  });
}

String _writeFolder(String root, Map<String, String> files) {
  for (final MapEntry(:key, :value) in files.entries) {
    File(p.joinAll([root, ...key.split('/')]))
      ..createSync(recursive: true)
      ..writeAsStringSync(value);
  }
  return root;
}

void _mergeTests(Directory Function() dir) {
  group('merge', () {
    String at(String name) => p.join(dir().path, name);
    Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));

    test('the other copy is read in one snapshot: a change to it meanwhile is not seen', () {
      final a = createContainer(at('a.amqhora'));
      final f = a.createFile('f');
      a.close();
      File(at('a.amqhora')).copySync(at('b.amqhora'));
      final x = openContainer(at('a.amqhora'));
      addTearDown(x.close);
      final y = openContainer(at('b.amqhora'));
      addTearDown(y.close);
      x.write(f, bytes('only in x'), mediaType: 'text/plain');
      final side = sqlite3.open(at('a.amqhora'))..execute('PRAGMA busy_timeout = 0');
      addTearDown(side.close);
      Object? sideError;
      mergeLoadedForTesting = () {
        try {
          side.execute('DELETE FROM blob_chunks'); // the content of x goes between the reads
        } on SqliteException catch (e) {
          sideError = e;
        }
      };
      addTearDown(() => mergeLoadedForTesting = null);
      y.merge(x);
      expect(utf8.decode(y.read(f)!), 'only in x', reason: 'no blob without its chunks');
      expect(sideError, isA<SqliteException>(), reason: 'x is held in a read transaction');
    });

    test('copies edited apart come together, and the file still opens', () {
      final a = createContainerForTesting(at('a.amqhora'), argon2MemoryKiB: 8, argon2Passes: 1);
      a.encryption.addPassword('pw');
      final f = a.createFile('notes.md', sealedName: true);
      a.write(f, bytes('base'), mediaType: 'text/markdown', sealing: Sealing.sealed);
      final folder = a.createFolder('Plain');
      a.close();
      File(at('a.amqhora')).copySync(at('b.amqhora'));
      final x = openContainerForTesting(at('a.amqhora'), argon2MemoryKiB: 8, argon2Passes: 1)..encryption.unlock('pw');
      final y = openContainerForTesting(at('b.amqhora'), argon2MemoryKiB: 8, argon2Passes: 1); // stays locked
      x.write(f, bytes('from A'), mediaType: 'text/markdown', sealing: Sealing.sealed);
      x.createFile('a.txt', into: folder);
      y.createFile('a.txt', into: folder);
      final conflicts = y.merge(x);
      expect(conflicts.map((c) => c.kind), contains(AmqhoraConflictKind.renamed));
      expect(utf8.decode(y.read(f)!), 'from A'); // y took the key from x
      expect(y.children(folder).map((n) => n.name).toSet(), {'a.txt', 'a (2).txt'});
      y.merge(x); // again: nothing changes
      expect(y.children(folder).length, 2);
      final c = createContainer(at('c.amqhora'));
      expect(() => y.merge(c), throwsAmqhora(AmqhoraErrorCode.otherContainer));
      c.close();
      x.close();
      y.close();
      // the guards the merge set aside are back: the schema check on open passes
      final z = openContainer(at('b.amqhora'));
      // a merge keeps all content; collectGarbage removes what no version uses
      expect(z.maintenance.check().where((p) => p.kind != AmqhoraProblemKind.orphanedBlob), isEmpty);
      z.close();
    });

    test('a sealed name in a copy without keys is LOCKED for a merge, in either direction', () {
      final a = createContainer(at('a.amqhora'));
      a.createFile('f');
      a.close();
      File(at('a.amqhora')).copySync(at('b.amqhora'));
      final side = sqlite3.open(at('b.amqhora'));
      side.execute("UPDATE nodes SET name = x'61', name_mac = zeroblob(32) WHERE parent_id IS NOT NULL");
      side.close();
      final x = openContainer(at('a.amqhora'));
      addTearDown(x.close);
      final y = openContainer(at('b.amqhora'));
      addTearDown(y.close);
      final dumpX = dumpForTesting(x);
      final dumpY = dumpForTesting(y);
      expect(() => x.merge(y), throwsAmqhora(AmqhoraErrorCode.locked));
      expect(() => y.merge(x), throwsAmqhora(AmqhoraErrorCode.locked));
      expect(dumpForTesting(x), dumpX);
      expect(dumpForTesting(y), dumpY);
    });

    test('a closed copy cannot merge or be merged, also with itself', () {
      final x = createContainer(at('a.amqhora'));
      final y = openContainer(at('a.amqhora'));
      addTearDown(y.close);
      x.close();
      expect(() => x.merge(x), throwsA(isA<ContainerClosedException>()));
      expect(() => y.merge(x), throwsA(isA<ContainerClosedException>()));
      expect(() => x.merge(y), throwsA(isA<ContainerClosedException>()));
      expect(() => x.root, throwsA(isA<AmqhoraFailure>()), reason: 'every failure of the library has one supertype');
    });

    for (final (what, damage) in [
      ('a missing chunk', 'DELETE FROM blob_chunks WHERE seq = 1'),
      ('a chunk shorter than its size', "UPDATE blob_chunks SET data = X'00' WHERE seq = 1"),
      ('chunks that add up to less', 'UPDATE blobs SET size = size + 1'),
    ]) {
      test('$what in the other copy is CORRUPT before anything is written', () {
        final a = createContainer(at('a.amqhora'), chunkSize: 4);
        final f = a.createFile('f');
        a.close();
        File(at('a.amqhora')).copySync(at('b.amqhora'));
        final x = openContainer(at('a.amqhora'));
        addTearDown(x.close);
        final y = openContainer(at('b.amqhora'));
        addTearDown(y.close);
        x.write(f, bytes('only in x, in chunks'), mediaType: 'text/plain');
        x.createFile('g');
        final side = sqlite3.open(at('a.amqhora'));
        side.execute(damage);
        side.close();
        final before = dumpForTesting(y);
        expect(() => y.merge(x), throwsAmqhora(AmqhoraErrorCode.corrupt));
        expect(dumpForTesting(y), before);
      });
    }

    test('an exception during a merge leaves both copies with the keys they had', () {
      final a = createContainerForTesting(at('a.amqhora'), argon2MemoryKiB: 8, argon2Passes: 1);
      a.encryption.addPassword('pw');
      final f = a.createFile('f');
      a.write(f, bytes('sealed'), mediaType: 'text/plain', sealing: Sealing.sealed);
      a.close();
      File(at('a.amqhora')).copySync(at('b.amqhora'));
      final x = openContainerForTesting(at('a.amqhora'), argon2MemoryKiB: 8, argon2Passes: 1)..encryption.unlock('pw');
      addTearDown(x.close);
      final y = openContainerForTesting(at('b.amqhora'), argon2MemoryKiB: 8, argon2Passes: 1);
      addTearDown(y.close);
      mergeLoadedForTesting = () => throw StateError('boom');
      addTearDown(() => mergeLoadedForTesting = null);
      expect(() => y.merge(x), throwsStateError);
      expect((y.encryption.isUnlocked, x.encryption.isUnlocked), (false, true));
      expect(utf8.decode(x.read(f)!), 'sealed');
      mergeLoadedForTesting = null;
      y.merge(x);
      expect(utf8.decode(y.read(f)!), 'sealed');
    });
  });
}
