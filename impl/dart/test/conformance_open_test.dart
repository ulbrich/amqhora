// The runner of conformance/open.json: opening damaged and foreign files
// (rules R8 to R10 and R12).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'conformance_test.dart' show ScriptedClock, ScriptedIds, ScriptedRandom, conformanceFile, containerId, sodium;
import 'conformance_test.dart' as runner;

void main() {
  final doc = jsonDecode(File(conformanceFile('open.json')).readAsStringSync()) as Map<String, dynamic>;
  if (doc['format'] != 'amqhora-conformance/1') throw StateError('unknown format ${doc['format']}');
  final cases = (doc['cases'] as List).cast<Map<String, dynamic>>();
  if (cases.isEmpty) throw StateError('no cases');
  group('open (${cases.length} cases from ${doc['generated_by']})', () {
    for (final c in cases) {
      test(c['name'] as String, () => _runOpenCase(c));
    }
  });
}

void _runOpenCase(Map<String, dynamic> c) {
  final clock = ScriptedClock(c['created_at'] as int);
  final ids = ScriptedIds()..queue.add(containerId);
  final random = ScriptedRandom();
  final dir = Directory.systemTemp.createTempSync('amqhora_open');
  addTearDown(() => dir.deleteSync(recursive: true));
  final path = p.join(dir.path, 'case.amqhora');
  // the steps' `sql` op would need the container's own connection; neither
  // setup nor after has one, so this one only satisfies the signature
  final unused = sqlite3.openInMemory();
  addTearDown(unused.close);

  var container = createContainerForTesting(
    path,
    clock: clock,
    ids: ids,
    chunkSize: c['chunk_size'] as int,
    sodium: sodium,
    random: random,
    argon2MemoryKiB: 8,
    argon2Passes: 1,
  );
  final setup = (c['setup'] as List).cast<Map<String, dynamic>>();
  for (final (i, step) in setup.indexed) {
    if (step['now'] != null) clock.ms = step['now'] as int;
    random.startStep(i + 1);
    expect(runner.runStep(container, ids, random, step, unused), step['expect'], reason: 'setup step ${i + 1}');
  }
  container.close();
  _damage(path, (c['damage'] as List).cast<Map<String, dynamic>>());

  String outcome;
  AmqhoraContainer? opened;
  try {
    opened = openContainerForTesting(
      path,
      clock: clock,
      ids: ids,
      sodium: sodium,
      random: random,
      argon2MemoryKiB: 8,
      argon2Passes: 1,
    );
    outcome = 'ok';
  } on AmqhoraException catch (e) {
    outcome = e.code.value;
  }
  expect(outcome, c['expect'], reason: 'open');
  if (opened == null) return;
  container = opened;
  addTearDown(container.close);

  final kinds = [for (final problem in container.maintenance.check(content: true)) problem.kind.value]..sort();
  expect(kinds, c['check'], reason: 'check');

  final after = (c['after'] as List? ?? const []).cast<Map<String, dynamic>>();
  for (final (i, step) in after.indexed) {
    if (step['now'] != null) clock.ms = step['now'] as int;
    random.startStep(setup.length + i + 1);
    final before = step['expect'] == 'ok' ? null : dumpForTesting(container);
    expect(runner.runStep(container, ids, random, step, unused), step['expect'], reason: 'step ${i + 1} after opening');
    if (before != null) {
      expect(dumpForTesting(container), before, reason: 'step ${i + 1} after opening failed but changed the state');
    }
  }
  // text that is not UTF-8 where the dump reads it strictly makes it fail
  if (c['dump'] case final String want) {
    String got;
    try {
      dumpForTesting(container);
      got = 'ok';
    } on AmqhoraException catch (e) {
      got = e.code.value;
    }
    expect(got, want, reason: 'dump');
    return;
  }
  expect(dumpForTesting(container), c['final']);
}

/// Does to the closed file what the case's damage says: its SQL statements
/// in order on one plain connection with the driver's defaults, as another
/// program would, then the file's new content or its new length.
void _damage(String path, List<Map<String, dynamic>> items) {
  Database? db;
  void done() {
    db?.close();
    db = null;
  }

  try {
    for (final d in items) {
      if (d['sql'] == null) done();
      if (d['sql'] case final String sql) {
        db ??= sqlite3.open(path); // one connection: a PRAGMA holds for what follows
        db!.execute(sql);
      } else if (d['file'] case final String hex) {
        File(path).writeAsBytesSync(_unhex(hex), flush: true);
      } else if (d['truncate'] case final int length) {
        final file = File(path).openSync(mode: FileMode.append);
        try {
          file.truncateSync(length);
        } finally {
          file.closeSync();
        }
      } else {
        fail('a damage item with nothing to do: $d');
      }
    }
  } finally {
    done();
  }
}

Uint8List _unhex(String hex) =>
    Uint8List.fromList([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);
