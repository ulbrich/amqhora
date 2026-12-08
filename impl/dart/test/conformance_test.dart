// Runs the conformance tests generated from the Lean specification
// (conformance/*.json) against this implementation.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// A clock the test sets before every step.
final class ScriptedClock implements Clock {
  ScriptedClock(this.ms);
  int ms;
  @override
  DateTime now() => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
}

/// Hands out exactly the IDs the test queues.
final class ScriptedIds implements IdSource {
  final List<NodeId> queue = [];
  @override
  NodeId next() {
    if (queue.isEmpty) throw StateError('The test did not provide an ID');
    return queue.removeAt(0);
  }
}

/// The ID the tests use for the container itself; it is not part of the dump.
final containerId = NodeId.parse('ffffffffffffffffffffffffffffffff');

/// The conformance tests, found relative to this package, so the tests run
/// from any directory.
String conformanceFile(String name) {
  final library = Isolate.resolvePackageUriSync(Uri.parse('package:amqhora/amqhora.dart'))!;
  return p.normalize(p.join(p.dirname(library.toFilePath()), '..', '..', '..', 'conformance', name));
}

void main() {
  for (final slice in ['tree', 'content']) {
    final file = File(conformanceFile('$slice.json'));
    final doc = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    final cases = (doc['cases'] as List).cast<Map<String, dynamic>>();

    group('$slice (${cases.length} cases from ${doc['generated_by']})', () {
      for (final c in cases) {
        test(c['name'] as String, () {
          final clock = ScriptedClock(c['created_at'] as int);
          final ids = ScriptedIds()..queue.add(containerId);
          final db = sqlite3.openInMemory();
          addTearDown(db.close);
          final container = AmqhoraContainer.create(db, clock: clock, ids: ids, chunkSize: c['chunk_size'] as int);

          final steps = (c['steps'] as List).cast<Map<String, dynamic>>();
          for (final (index, step) in steps.indexed) {
            if (step['now'] != null) clock.ms = step['now'] as int;
            // a failing step must change nothing, also nothing a later step would hide
            final before = step['expect'] == 'ok' ? null : container.dump();
            final actual = _run(container, ids, step);
            expect(actual, step['expect'], reason: 'step ${index + 1}: ${_short(step)}');
            if (before != null) {
              expect(container.dump(), before, reason: 'step ${index + 1} failed but changed the state');
            }
          }
          final dump = container.dump();
          expect(dump, c['final']);
          for (final v in (dump['versions'] as List).cast<Map<String, Object?>>()) {
            final content = container.read(
              NodeId.parse(v['node'] as String),
              version: NodeId.parse(v['id'] as String),
            )!;
            expect(sha256.convert(content).toString(), v['blob']);
          }
        });
      }
    });
  }
}

String _short(Map<String, dynamic> step) {
  final text = jsonEncode(step);
  return text.length > 300 ? '${text.substring(0, 300)}…' : text;
}

/// Runs one step and returns `ok` or the error code.
String _run(AmqhoraContainer container, ScriptedIds ids, Map<String, dynamic> step) {
  NodeId id(String key) => NodeId.parse(step[key] as String);
  try {
    switch (step['op']) {
      case 'create_folder':
        ids.queue.add(id('id'));
        container.createFolder(step['name'] as String, parent: id('parent'));
      case 'create_file':
        ids.queue.add(id('id'));
        container.createFile(step['name'] as String, parent: id('parent'));
      case 'rename':
        container.rename(id('id'), step['name'] as String);
      case 'move':
        container.move(id('id'), into: id('parent'));
      case 'soft_delete':
        container.softDelete(id('id'));
      case 'restore':
        container.restore(id('id'), newName: step['name'] as String?);
      case 'purge':
        container.purge(id('id'));
      case 'set_deletable':
        container.setDeletable(id('id'), deletable: step['value'] as bool);
      case 'set_writable':
        container.setWritable(id('id'), writable: step['value'] as bool);
      case 'write':
        ids.queue.add(id('new_version_id'));
        container.write(
          id('id'),
          Uint8List.fromList(utf8.encode(step['content'] as String)),
          mediaType: step['media_type'] as String,
          comment: step['comment'] as String?,
          createdBy: step['created_by'] as String?,
        );
      case 'set_head':
        container.setHead(id('id'), to: id('version_id'));
      case 'revert':
        ids.queue.add(id('new_version_id'));
        container.revert(
          id('id'),
          to: id('version_id'),
          comment: step['comment'] as String?,
          createdBy: step['created_by'] as String?,
        );
      case 'set_property':
        container.setProperty(step['key'] as String, step['value'] as String);
      case 'remove_property':
        container.removeProperty(step['key'] as String);
      default:
        fail('Unknown operation ${step['op']}');
    }
    return 'ok';
  } on AmqhoraException catch (e) {
    return e.code.value;
  } finally {
    ids.queue.clear();
  }
}
