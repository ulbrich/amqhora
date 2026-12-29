import 'dart:convert';
import 'dart:io';

import 'package:amqhora/testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The runner of conformance/write_guard.json: each statement in the callback
/// of a write, which either runs and commits with the new version or is
/// refused, and then changes nothing, also when the callback ignores the
/// error (conformance/README.md, "write_guard.json").
void main() {
  test('write_guard.json runs or refuses each statement of the callback', () {
    final doc =
        jsonDecode(File(p.join('..', '..', 'conformance', 'write_guard.json')).readAsStringSync())
            as Map<String, Object?>;
    expect(doc['format'], 'amqhora-conformance/1');
    final dir = Directory.systemTemp.createTempSync('amqhora_guard_');
    final c = createContainerForTesting(p.join(dir.path, 'guard.amqhora'), argon2MemoryKiB: 8, argon2Passes: 1);
    final app = c.openAppDatabase();
    final problems = <String>[];
    try {
      for (final s in (doc['setup'] as List).cast<String>()) {
        app.execute(s);
      }
      final f = c.createFile('a');
      c.setKeepCopies(f, null);
      c.search.query('a');
      Object? attempt(String sql, List<String> values, bool ignore) {
        try {
          c.write(
            f,
            [0x78],
            mediaType: 'text/plain',
            transaction: (tx) {
              try {
                tx.execute(sql, values);
              } catch (_) {
                if (!ignore) rethrow;
              }
            },
          );
          return null;
        } catch (e) {
          return e;
        }
      }

      for (final tc in (doc['cases'] as List).cast<Map<String, Object?>>()) {
        final sql = tc['sql'] as String;
        final values = (tc['values'] as List).cast<String>();
        final what = '${tc['name']}: ${jsonEncode(sql)}';
        if (tc['expect'] == 'ok') {
          final e = attempt(sql, values, false);
          if (e != null) problems.add('$what: $e');
          continue;
        }
        final before = jsonEncode(dumpForTesting(c));
        for (final ignore in [false, true]) {
          final e = attempt(sql, values, ignore);
          if (e is! ArgumentError) problems.add('$what (ignored: $ignore): $e');
          if (jsonEncode(dumpForTesting(c)) != before) problems.add('$what (ignored: $ignore) changed the container');
        }
      }
      for (final q in (doc['final'] as List).cast<Map<String, Object?>>()) {
        final got = app.select(q['sql'] as String).first.values.first;
        if (got != q['value']) problems.add('${q['sql']}: $got, want ${q['value']}');
      }
    } finally {
      app.close();
      c.close();
      dir.deleteSync(recursive: true);
    }
    expect(problems, isEmpty, reason: problems.join('\n'));
  });
}
