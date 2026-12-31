// Sealed values in the app's own tables: what the conformance tests cannot
// reach (places a rekey could not search, damage, other connections).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Matcher throwsAmqhora(AmqhoraErrorCode code) => throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', code));

Uint8List bytes(String s) => utf8.encode(s);

const tables = '''
  CREATE TABLE x_acme_notes (id BLOB PRIMARY KEY, title TEXT, body BLOB) STRICT;
  CREATE TABLE x_acme_log (day TEXT, seq INT, a ANY, "odd ""name?" BLOB, PRIMARY KEY (seq, day)) STRICT;
  CREATE TABLE x_acme_loose (id INTEGER PRIMARY KEY, body BLOB);
  CREATE TABLE x_acme_real (id REAL PRIMARY KEY, body BLOB) STRICT;
  CREATE TABLE x_acme_keyless (id INTEGER, body BLOB) STRICT;
  CREATE VIRTUAL TABLE x_acme_find USING fts5(t);
''';

void main() {
  late Directory dir;
  late String path;
  late AmqhoraContainer c;
  late Database app;
  final note = <Object>[bytes('n1')];

  setUp(() {
    dir = Directory.systemTemp.createTempSync('amqhora_values_');
    path = p.join(dir.path, 'a.amqhora');
    c = createContainerForTesting(path, argon2MemoryKiB: 8, argon2Passes: 1);
    app = c.openAppDatabase()..execute(tables);
  });
  tearDown(() {
    app.close();
    c.close();
    dir.deleteSync(recursive: true);
  });

  Uint8List body(String id) =>
      app.select('SELECT body FROM x_acme_notes WHERE id = ?', [bytes(id)]).single['body'] as Uint8List;

  test('a place that a rekey could not search is refused', () {
    c.encryption.addPassword('pw');
    for (final (table, column, row) in <(String, String, List<Object>)>[
      ('x_acme_none', 'body', note),
      ('x_acme_loose', 'body', [1]),
      ('x_acme_real', 'body', [1]),
      ('x_acme_real', 'body', [1.5]),
      ('x_acme_keyless', 'body', [1]),
      ('x_acme_find', 't', [1]),
      ('x_acme_notes', 'title', note),
      ('x_acme_notes', 'id', note),
      ('x_acme_notes', 'gone', note),
      ('x_acme_notes', 'body', [1]),
      ('x_acme_notes', 'body', []),
      ('x_acme_log', 'a', ['mon', 1]),
      ('x_acme_log', 'a', [1, '\uD800']),
    ]) {
      expect(() => c.encryption.sealValue(table, column, row, bytes('x')), throwsArgumentError, reason: '$table $row');
    }
    // a table the app has just created is usable at once
    app.execute('CREATE TABLE x_acme_late (id INTEGER PRIMARY KEY, body BLOB) STRICT');
    c.encryption.sealValue('x_acme_late', 'body', [1], bytes('x'));
  });

  test('a rekey by another program seals the values again', () {
    c.encryption.addPassword('old');
    final before = c.encryption.sealValue('x_acme_notes', 'body', note, bytes('one'));
    // text with a byte order mark and a zero character, which decoding or C strings would lose
    final odd = <Object>[1, '\uFEFFa\u0000b'];
    app
      ..execute("INSERT INTO x_acme_notes VALUES (?, 't', ?)", [bytes('n1'), before])
      ..execute('INSERT INTO x_acme_log VALUES (CAST(? AS TEXT), 1, ?, ?)', [
        bytes(odd[1] as String),
        c.encryption.sealValue('x_acme_log', 'a', odd, bytes('two')),
        c.encryption.sealValue('x_acme_log', 'odd "name?', odd, bytes('odd')),
      ]);
    final other = openContainerForTesting(path, argon2MemoryKiB: 8, argon2Passes: 1);
    other.encryption
      ..unlock('old')
      ..rekeyWithPassword('new');
    other.close();
    expect(() => c.encryption.openValue('x_acme_notes', 'body', note, before), throwsAmqhora(AmqhoraErrorCode.locked));
    c.encryption.unlock('new');
    expect(() => c.encryption.openValue('x_acme_notes', 'body', note, before), throwsAmqhora(AmqhoraErrorCode.corrupt));
    expect(c.encryption.openValue('x_acme_notes', 'body', note, body('n1')), bytes('one'));
    final entry = app.select('SELECT * FROM x_acme_log').single;
    expect(c.encryption.openValue('x_acme_log', 'a', odd, entry['a'] as Uint8List), bytes('two'));
    expect(c.encryption.openValue('x_acme_log', 'odd "name?', odd, entry['odd "name?'] as Uint8List), bytes('odd'));
  });

  test('a rekey changes nothing if a value does not open', () {
    c.encryption.addPassword('old');
    final sealed = c.encryption.sealValue('x_acme_notes', 'body', note, bytes('one'));
    app.execute("INSERT INTO x_acme_notes VALUES (?1, 't', ?3), (?2, 't', ?3)", [bytes('n1'), bytes('n2'), sealed]);
    expect(() => c.encryption.rekeyWithPassword('new'), throwsAmqhora(AmqhoraErrorCode.corrupt));
    expect(body('n1'), sealed);
    c.encryption
      ..lock()
      ..unlock('old');
    expect(c.encryption.openValue('x_acme_notes', 'body', note, sealed), bytes('one'));
  });

  test('from an isolate', () async {
    c.encryption.addPassword('pw');
    final i = await AmqhoraIsolate.open(path);
    try {
      await i.encryption.unlock('pw');
      final sealed = await i.encryption.sealValue('x_acme_notes', 'body', note, bytes('one'));
      expect(await i.encryption.openValue('x_acme_notes', 'body', note, sealed), bytes('one'));
      expect(c.encryption.openValue('x_acme_notes', 'body', note, sealed), bytes('one'));
    } finally {
      await i.close();
    }
  });
}
