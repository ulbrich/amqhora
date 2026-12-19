// Node properties, the register of extension tables and full-text search:
// what the conformance tests cannot reach (damaged and foreign search
// indexes, other connections, large content, clean copies).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Matcher throwsAmqhora(AmqhoraErrorCode code) => throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', code));

final class StepClock implements Clock {
  StepClock(this.ms);
  int ms;
  @override
  DateTime now() => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
}

Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));

AmqhoraContainer memory({Clock? clock}) {
  final c = createContainerOnDatabaseForTesting(
    sqlite3.openInMemory(),
    ownsDatabase: true,
    clock: clock ?? const SystemClock(),
  );
  addTearDown(c.close);
  return c;
}

/// Runs [sql] on the file at [path] as another program would.
void rawSql(String path, String sql) {
  final db = sqlite3.open(path);
  try {
    db.execute(sql);
  } finally {
    db.close();
  }
}

List<String> paths(AmqhoraContainer c, String query) => [for (final h in c.search.query(query)) h.path];

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('amqhora_metadata_'));
  tearDown(() => dir.deleteSync(recursive: true));

  group('node properties', () {
    test('change no node; the root, read-only files and the trash take them', () {
      final c = memory();
      final props = c.nodeProperties;
      final f = c.createFile('a.txt');
      final before = c.node(f);
      props
        ..set(f, propertyTitle, 'A title')
        ..set(f, propertyTags, '["invoice","2026"]');
      expect((c.node(f).changeCount, c.node(f).changedAt), (before.changeCount, before.changedAt));
      expect(props.get(f, propertyTitle), 'A title');
      expect(props.get(f, 'missing'), isNull);
      expect(props.all(f), {'tags': '["invoice","2026"]', 'title': 'A title'});
      props
        ..remove(f, propertyTitle)
        ..remove(f, 'never set');
      expect(props.all(f), hasLength(1));
      props.set(NodeId.root, 'k', 'root');
      c.setWritable(f, writable: false);
      props.set(f, 'k', 'read-only');
      c.trash.delete(f);
      props.set(f, 'k', 'in the trash');
      c.trash.restore(f);
      final copy = c.copy(f, into: NodeId.root, newName: 'b.txt');
      expect(props.all(copy)['k'], 'in the trash');
      c.trash.purge(f);
      expect((dumpForTesting(c)['node_properties'] as List).where((e) => (e as Map)['node'] == f.hex), isEmpty);
    });

    test('checks, in order', () {
      final c = memory();
      final props = c.nodeProperties;
      final f = c.createFile('a.txt');
      final missing = NodeId.parse('0000000000000000000000000000ffff');
      expect(() => props.set(missing, '', 'v' * 65537), throwsAmqhora(AmqhoraErrorCode.notFound));
      expect(() => props.set(f, '', 'v' * 65537), throwsAmqhora(AmqhoraErrorCode.invalidProperty));
      expect(() => props.set(f, 'k' * 256, 'x'), throwsAmqhora(AmqhoraErrorCode.invalidProperty));
      props.set(f, 'k' * 255, 'v' * 65536);
      expect(() => props.set(f, 'k', 'v' * 65537), throwsAmqhora(AmqhoraErrorCode.invalidProperty));
      expect(() => props.set(f, 'k', '\uD800'), throwsAmqhora(AmqhoraErrorCode.invalidProperty));
      expect(() => props.remove(missing, 'k'), throwsAmqhora(AmqhoraErrorCode.notFound));
      expect(() => props.get(missing, 'k'), throwsAmqhora(AmqhoraErrorCode.notFound));
      expect(() => props.all(missing), throwsAmqhora(AmqhoraErrorCode.notFound));
    });

    test('values that are not text read as not set and dump as null', () {
      final path = p.join(dir.path, 'p.amqhora');
      var c = createContainer(path);
      final f = c.createFile('a.txt');
      c.close();
      final x = "x'${f.hex}'";
      rawSql(
        path,
        "INSERT INTO node_properties VALUES ($x, 'n', 42), ($x, 'b', x'00ff'), ($x, 'z', NULL), ($x, 't', 'text')",
      );
      c = openContainer(path);
      addTearDown(c.close);
      expect(c.nodeProperties.get(f, 'n'), isNull);
      expect(c.nodeProperties.all(f), {'t': 'text'});
      expect(dumpForTesting(c)['node_properties'], [
        {'node': f.hex, 'key': 'b', 'value': null},
        {'node': f.hex, 'key': 'n', 'value': null},
        {'node': f.hex, 'key': 't', 'value': 'text'},
        {'node': f.hex, 'key': 'z', 'value': null},
      ]);
      c.nodeProperties.set(f, 'b', 'now text');
      expect(c.nodeProperties.get(f, 'b'), 'now text');
    });
  });

  group('extensions', () {
    test('register, get, all and remove', () {
      final clock = StepClock(1000);
      final c = memory(clock: clock);
      final ext = c.extensions;
      for (final (name, purpose, owner, code) in [
        ('', '', 'o' * 1025, AmqhoraErrorCode.invalidTable),
        ('x_', 'p', null, AmqhoraErrorCode.invalidTable),
        ('cache_', 'p', null, AmqhoraErrorCode.invalidTable),
        ('X_app', 'p', null, AmqhoraErrorCode.invalidTable),
        ('x_app-data', 'p', null, AmqhoraErrorCode.invalidTable),
        ('app', 'p', null, AmqhoraErrorCode.invalidTable),
        ('x_${'a' * 254}', 'p', null, AmqhoraErrorCode.invalidTable),
        ('x_app', '', 'o' * 1025, AmqhoraErrorCode.invalidProperty),
        ('x_app', 'p' * 65537, null, AmqhoraErrorCode.invalidProperty),
        ('x_app', 'p', 'o' * 1025, AmqhoraErrorCode.invalidProperty),
      ]) {
        expect(
          () => ext.register(name, purpose: purpose, owner: owner),
          throwsAmqhora(code),
          reason: name,
        );
      }
      ext
        ..register('x_${'a' * 253}', purpose: 'p' * 65536, owner: 'o' * 1024)
        ..register('cache_thumbs', purpose: 'Thumbnails')
        ..register('x_acme_log', purpose: 'One row per change', owner: 'ACME Notes 2.1');
      expect(
        ext.get('x_acme_log'),
        const AmqhoraExtension(
          name: 'x_acme_log',
          purpose: 'One row per change',
          owner: 'ACME Notes 2.1',
          changedAt: 1000,
        ),
      );
      // the same again changes nothing; another owner replaces it
      clock.ms = 2000;
      ext.register('x_acme_log', purpose: 'One row per change', owner: 'ACME Notes 2.1');
      expect(ext.get('x_acme_log')!.changedAt, 1000);
      ext.register('x_acme_log', purpose: 'One row per change', owner: '');
      expect(ext.get('x_acme_log')!.changedAt, 2000);
      expect(ext.get('x_acme_log')!.owner, isNull);
      expect([for (final e in ext.all) e.name], ['cache_thumbs', 'x_${'a' * 253}', 'x_acme_log']);
      ext
        ..remove('x_acme_log')
        ..remove('x_never')
        ..remove('not valid');
      expect(ext.get('x_acme_log'), isNull);
    });

    test('check reports a registered table that is missing; repair leaves it', () {
      final c = memory();
      c.extensions
        ..register('x_later', purpose: 'Comes with the next migration')
        ..register('x_now', purpose: 'Made below');
      final problems = c.maintenance.check(content: false);
      expect(problems, [
        const AmqhoraProblem(AmqhoraProblemKind.missingExtensionTable, 'table x_later'),
        const AmqhoraProblem(AmqhoraProblemKind.missingExtensionTable, 'table x_now'),
      ]);
      expect(c.maintenance.repair(content: false), problems);
    });

    test('check reports unregistered tables and foreign keys that break R12; repair leaves them', () {
      final c = createContainer(p.join(dir.path, 'app.amqhora'));
      addTearDown(c.close);
      c.extensions
        ..register('x_tasks', purpose: 'One row per task')
        ..register('x_find', purpose: 'Full-text search over the tasks');
      final db = c.openAppDatabase();
      _appTables.forEach(db.execute);
      db.close();
      expect([for (final problem in c.maintenance.check(content: false)) '$problem'], _checkFinds);
      expect([for (final problem in c.maintenance.repair(content: false)) '$problem'], _checkFinds);
    });

    test('merge: per name the later entry wins; a removal is not merged', () {
      final clock = StepClock(1000);
      final aPath = p.join(dir.path, 'a.amqhora'), bPath = p.join(dir.path, 'b.amqhora');
      final a = createContainerForTesting(aPath, clock: clock);
      addTearDown(a.close);
      a.extensions
        ..register('x_both', purpose: 'base')
        ..register('x_gone', purpose: 'removed in a');
      rawSql(aPath, "VACUUM INTO '$bPath'");
      final b = openContainerForTesting(bPath, clock: clock);
      addTearDown(b.close);
      clock.ms = 2000;
      a.extensions
        ..register('x_both', purpose: 'from a', owner: 'A')
        ..remove('x_gone');
      clock.ms = 3000;
      b.extensions
        ..register('x_both', purpose: 'from b')
        ..register('cache_b', purpose: 'only b', owner: 'B');
      a.merge(b);
      final got = a.extensions.all;
      expect(
        [for (final e in got) (e.name, e.purpose, e.owner)],
        [('cache_b', 'only b', 'B'), ('x_both', 'from b', null), ('x_gone', 'removed in a', null)],
      );
      b.merge(a);
      expect(b.extensions.all, got);
    });
  });

  group('search', () {
    test('finds names, properties and content; follows changes', () {
      final c = memory();
      final docs = c.createFolder('Docs');
      final f = c.createFile('notes.md', into: docs);
      final v = c.write(f, bytes('Meeting about the invoice'), mediaType: 'text/markdown; charset=utf-8');
      c.nodeProperties.set(docs, propertyPurpose, 'Where Café Über keeps its papers');
      final hits = c.search.query('invoice', limit: 10);
      expect(hits, hasLength(1));
      expect((hits.single.node, hits.single.version, hits.single.path), (f, v, 'Docs/notes.md'));
      expect(hits.single.snippet, contains('[invoice]'));
      expect(paths(c, 'cafe uber'), ['Docs']);
      // a rename, a new version and the trash show at once
      c.rename(f, 'minutes.md');
      c.write(f, bytes('nothing to pay'), mediaType: 'text/plain');
      expect(paths(c, 'invoice'), isEmpty);
      expect(paths(c, 'minutes pay'), ['Docs/minutes.md']);
      c.trash.delete(docs);
      expect(paths(c, 'pay'), isEmpty);
      for (final (query, limit) in [
        ('', 1),
        ('   ', 1),
        ('a' * 4097, 1),
        ('"unclosed', 1),
        ('a.b', 1),
        ('(a', 1),
        ('a:b', 1),
        ('\uD800', 1),
        ('a', 0),
        ('a', 1001),
      ]) {
        expect(() => c.search.query(query, limit: limit), throwsAmqhora(AmqhoraErrorCode.invalidQuery), reason: query);
      }
      for (final query in ['a' * 4096, '"a phrase"', 'a OR b', 'pre*']) {
        c.search.query(query, limit: maxSearchLimit);
      }
      c.search
        ..drop()
        ..drop();
      expect(paths(c, 'nothing'), isEmpty);
    });

    test('indexes only plain text content of at most 16 MiB in UTF-8', () {
      final c = memory();
      void write(String name, String mediaType, List<int> content) =>
          c.write(c.createFile(name), Uint8List.fromList(content), mediaType: mediaType);
      write('json', 'application/ld+json', utf8.encode('{"word": "needle"}'));
      write('toml', 'Application/TOML', utf8.encode('word = "needle"'));
      write('binary', 'application/octet-stream', utf8.encode('needle'));
      write('bad utf-8', 'text/plain', [...utf8.encode('needle '), 0xff]);
      write('surrogate', 'text/plain', [...utf8.encode('needle '), 0xed, 0xa0, 0x80]);
      final limit = Uint8List(16 << 20);
      for (var i = 0; i < limit.length; i += 2) {
        limit[i] = 0x78; // "x "
        limit[i + 1] = 0x20;
      }
      final needle = utf8.encode(' needle');
      write('16 MiB', 'text/plain', [...limit.sublist(0, limit.length - 7), ...needle]);
      write('16 MiB + 1', 'text/plain', [...limit.sublist(0, limit.length - 6), ...needle]);
      expect(paths(c, 'needle')..sort(), ['16 MiB', 'json', 'toml']);
    });

    test('works under the settings of R10: shadow tables cannot be written', () {
      final db = sqlite3.openInMemory();
      final c = AmqhoraContainer.create(db, ownsDatabase: true);
      addTearDown(c.close);
      c.write(c.createFile('a.txt'), bytes('hello world'), mediaType: 'text/plain');
      expect(db.select('PRAGMA trusted_schema').first.values.first, 0);
      expect(paths(c, 'world'), ['a.txt']);
      expect(
        () => db.execute("UPDATE cache_search_data SET block = x'00'"),
        throwsA(isA<SqliteException>().having((e) => e.message, 'message', contains('may not be modified'))),
      );
    });

    test('a damaged index in a reopened file is dropped and built again', () {
      final path = p.join(dir.path, 's.amqhora');
      var c = createContainer(path);
      c.write(c.createFile('report.txt'), bytes('quarterly figures'), mediaType: 'text/plain');
      expect(paths(c, 'figures'), ['report.txt']);
      c.close();
      for (final damage in [
        "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1",
        "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead')",
        "UPDATE cache_search_content SET c0 = 'ghost'",
        'DROP TABLE cache_search; CREATE TABLE cache_search (name TEXT, ghost TEXT)',
        'DROP TABLE cache_search; CREATE VIRTUAL TABLE cache_search USING fts5(name, ghost)',
        'DROP TABLE cache_search; CREATE TABLE cache_search_data (ghost)',
      ]) {
        rawSql(path, damage);
        c = openContainer(path);
        expect(paths(c, 'figures'), ['report.txt'], reason: damage);
        expect(paths(c, 'ghost'), isEmpty, reason: damage);
        c.close();
      }
    });

    test("another connection's commit makes the next search build the index again", () {
      final path = p.join(dir.path, 's.amqhora');
      final c = createContainer(path);
      addTearDown(c.close);
      c.createFile('report.txt');
      c.search.refresh();
      rawSql(path, "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead')");
      expect(paths(c, 'ghost'), isEmpty);
      expect(paths(c, 'report'), ['report.txt']);
    });

    test('data blocks another connection damaged while the container is open are rebuilt, not read', () {
      final path = p.join(dir.path, 's.amqhora');
      final c = createContainer(path);
      addTearDown(c.close);
      for (var i = 0; i < 20; i++) {
        c.write(c.createFile('report $i.txt'), bytes('quarterly figures $i'), mediaType: 'text/plain');
      }
      expect(paths(c, 'figures'), hasLength(20));
      rawSql(path, "UPDATE cache_search_data SET block = x'ffffffffffffffffffff' WHERE id > 1");
      expect(paths(c, 'figures'), hasLength(20));
      expect(paths(c, '"figures 7"'), ['report 7.txt']);
    });

    test('a refused query rolls the refresh back and leaves the index untrusted', () {
      final path = p.join(dir.path, 's.amqhora');
      final c = createContainer(path);
      addTearDown(c.close);
      c.createFile('report.txt');
      c.search.refresh();
      rawSql(path, "UPDATE cache_search_data SET block = x'ffffffffffffffffffff' WHERE id > 1");
      expect(() => c.search.query('"unclosed'), throwsAmqhora(AmqhoraErrorCode.invalidQuery));
      expect(paths(c, 'report'), ['report.txt']);
    });

    test('an index refreshed inside a transaction of the caller is not trusted after it', () {
      final path = p.join(dir.path, 's.amqhora');
      final c = createContainer(path);
      c.createFile('report.txt');
      c.close();
      rawSql(
        path,
        "CREATE VIRTUAL TABLE cache_search USING fts5(name, title, description, purpose, tags, content, "
        "node_id UNINDEXED, version_id UNINDEXED, tokenize = 'unicode61 remove_diacritics 2'); "
        "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead')",
      );
      final db = sqlite3.open(path);
      final reopened = AmqhoraContainer.open(db, ownsDatabase: true);
      addTearDown(reopened.close);
      db.execute('BEGIN');
      expect(paths(reopened, 'report'), ['report.txt']);
      db.execute('ROLLBACK'); // the foreign index is back
      expect(paths(reopened, 'ghost'), isEmpty);
    });

    // A container opened read-only searches an index of its own in a
    // temporary database: the same hits in the same order as a read-write
    // open, the file unchanged, the file's own cache_search (forged and
    // damaged here) never read, and a change by another connection found by
    // the next search.
    test('a read-only container searches an index of its own', () {
      final path = p.join(dir.path, 's.amqhora');
      final c = createContainer(path);
      final docs = c.createFolder('Docs');
      c.nodeProperties.set(docs, propertyTitle, 'Quarterly papers');
      final f = c.createFile('report.txt', into: docs, content: bytes('quarterly figures'), mediaType: 'text/plain');
      final g = c.createFile(
        'notes.md',
        into: docs,
        content: bytes('figures, more figures and a report'),
        mediaType: 'text/markdown',
      );
      const queries = ['figures', 'quarterly', 'report OR papers', 'fig*', 'title: papers'];
      List<String> hits(AmqhoraContainer c, String query) => [
        for (final h in c.search.query(query)) '${h.node} ${h.version} ${h.path} ${h.snippet}',
      ];
      final expected = [for (final q in queries) hits(c, q)];
      c.close();
      rawSql(
        path,
        "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead'); "
        "UPDATE cache_search SET name = 'ghost' WHERE name = 'report.txt'; "
        "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1",
      );
      final before = File(path).readAsBytesSync();

      var r = openContainer(path, readOnly: true);
      for (final (i, q) in queries.indexed) {
        expect(hits(r, q), expected[i], reason: q);
      }
      expect(paths(r, 'ghost'), isEmpty);
      r.search.refresh();
      expect(() => r.search.drop(), throwsA(isA<SqliteException>().having((e) => e.resultCode, 'resultCode', 8)));
      expect(paths(r, 'quarterly')..sort(), ['Docs', 'Docs/report.txt']);
      r.close();
      expect(File(path).readAsBytesSync(), before, reason: 'a read-only search wrote the file');

      r = openContainer(path, readOnly: true);
      addTearDown(r.close);
      expect(paths(r, 'figures')..sort(), ['Docs/notes.md', 'Docs/report.txt']);
      final w = openContainer(path);
      w.rename(f, 'summary.txt');
      w.write(g, bytes('nothing left'), mediaType: 'text/plain');
      w.trash.delete(docs);
      w.createFile('new.txt', content: bytes('fresh figures'), mediaType: 'text/plain');
      w.close();
      expect(paths(r, 'figures'), ['new.txt']);
      expect(paths(r, 'summary'), isEmpty);
    });

    test('a clean copy leaves the index out', () {
      final c = memory();
      c.write(c.createFile('secret.txt'), bytes('password hunter2'), mediaType: 'text/plain');
      c.search.refresh();
      final path = p.join(dir.path, 'clean.amqhora');
      c.maintenance.cleanCopy(path);
      final db = sqlite3.open(path, mode: OpenMode.readOnly);
      expect(db.select("SELECT count(*) AS n FROM sqlite_schema WHERE name LIKE 'cache%'").first['n'], 0);
      db.close();
      final copy = openContainer(path);
      addTearDown(copy.close);
      expect(paths(copy, 'hunter2'), ['secret.txt']);
    });

    test('with a virtual table in the file, opening still finds a broken CHECK constraint', () {
      final path = p.join(dir.path, 's.amqhora');
      final c = createContainer(path);
      c.createFile('a.txt');
      c.search.refresh();
      c.close();
      rawSql(path, "PRAGMA ignore_check_constraints = ON; UPDATE nodes SET is_writable = 5 WHERE type = 'file'");
      expect(() => openContainer(path), throwsAmqhora(AmqhoraErrorCode.corrupt));
    });

    test('check does not read a damaged index, and finds no problem in it', () {
      final path = p.join(dir.path, 's.amqhora');
      final c = createContainer(path);
      c.write(c.createFile('a.txt'), bytes('some words'), mediaType: 'text/plain');
      c.search.refresh();
      c.close();
      rawSql(path, "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1");
      final reopened = openContainer(path);
      addTearDown(reopened.close);
      expect(reopened.maintenance.check(), isEmpty);
      expect(paths(reopened, 'words'), ['a.txt']);
    });
  });
}

/// App tables with one table missing from the register and two foreign keys
/// that break R12; the same in every implementation's tests.
const _appTables = [
  'CREATE TABLE x_tasks (id INTEGER PRIMARY KEY, node BLOB REFERENCES nodes(id) ON DELETE CASCADE, title TEXT)',
  '''
CREATE TABLE x_notes (
  node BLOB REFERENCES nodes ON DELETE CASCADE,
  parent BLOB REFERENCES nodes(parent_id) ON DELETE CASCADE,
  version BLOB REFERENCES versions(id),
  task INTEGER REFERENCES x_tasks)''',
  'CREATE VIRTUAL TABLE x_find USING fts5(text)',
];

const _checkFinds = [
  'foreign_key: x_notes has a foreign key to columns that are not unique',
  'unregistered_extension_table: table x_notes',
  'extension_foreign_key: table x_notes: foreign key (parent) to nodes',
  'extension_foreign_key: table x_notes: foreign key (version) to versions',
];
