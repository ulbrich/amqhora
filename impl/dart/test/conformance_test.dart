// Runs the conformance tests generated from the Lean specification
// (conformance/*.json) against this implementation.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:amqhora/src/encryption.dart';
import 'package:amqhora/src/inflate.dart' show InflateBackend, availableInflateBackends;
import 'package:amqhora/src/testing.dart' show useInflateBackendForTesting;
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

/// Hands out exactly the IDs the test queues. With [rootWhenEmpty], as for
/// copies, a missing ID is the root's, as in the model.
final class ScriptedIds implements IdSource {
  final List<NodeId> queue = [];
  var rootWhenEmpty = false;
  @override
  NodeId next() {
    if (queue.isEmpty) {
      if (rootWhenEmpty) return NodeId.root;
      throw StateError('The test did not provide an ID');
    }
    return queue.removeAt(0);
  }
}

/// Hands out the bytes the test queues first, then those of the
/// deterministic stream of the step (conformance/README.md): SHA-256 of the
/// step's number and a block counter, 8 bytes big-endian each.
final class ScriptedRandom implements RandomSource {
  final List<int> queue = [];
  var _step = 0;
  var _block = 0;
  var _stream = <int>[];

  /// Restarts the stream for step [n] (0 before the first step).
  void startStep(int n) {
    _step = n;
    _block = 0;
    _stream = [];
  }

  int _next() {
    if (_stream.isEmpty) {
      final seed = ByteData(16)
        ..setUint64(0, _step)
        ..setUint64(8, _block++);
      _stream = sha256.convert(seed.buffer.asUint8List()).bytes.toList();
    }
    return _stream.removeAt(0);
  }

  @override
  Uint8List bytes(int length) =>
      Uint8List.fromList([for (var i = 0; i < length; i++) queue.isNotEmpty ? queue.removeAt(0) : _next()]);
}

/// The canonical raw dump of conformance/README.md: every row of every table,
/// every column in schema order as SQLite's quote() gives it; meta.created_by,
/// which names the library, left out.
String rawDump(Database db) {
  final out = StringBuffer();
  final tables = db.select(
    r"SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite\_%' ESCAPE '\' "
    r"AND name NOT LIKE 'cache\_%' ESCAPE '\' ORDER BY name",
  );
  for (final t in tables) {
    final table = t['name'] as String;
    final columns = db.select('SELECT name FROM pragma_table_info(?) ORDER BY cid', [table]);
    final quoted = [for (final c in columns) 'quote("${(c['name'] as String).replaceAll('"', '""')}")'];
    final where = table == 'meta' ? " WHERE key <> 'created_by'" : '';
    out.writeln(table);
    for (final r in db.select(
      'SELECT ${quoted.join(" || ',' || ")} FROM "$table"$where ORDER BY ${quoted.join(', ')}',
    )) {
      out.writeln(' ${r.values.first}');
    }
  }
  return out.toString();
}

/// Where case [index] of [slice] writes its canonical raw dump: below the
/// directory AMQHORA_RAW_DUMP_DIR names, if it is set, and only for the slices
/// make conformance-cross compares; else null.
String? rawDumpPath(String slice, int index) {
  final dir = Platform.environment['AMQHORA_RAW_DUMP_DIR'];
  const compared = {
    'tree',
    'content',
    'history',
    'previews',
    'signatures',
    'encryption',
    'copy',
    'exchange',
    'metadata',
    'values',
  };
  if (dir == null || dir.isEmpty || !compared.contains(slice)) return null;
  return p.join(dir, '$slice-${(index + 1).toString().padLeft(3, '0')}.txt');
}

/// Where case [index] of merge.json writes the canonical raw dump of the copy
/// merged into, A ([aFirst]) or B; null without AMQHORA_RAW_DUMP_DIR.
String? mergeRawDumpPath(int index, {required bool aFirst}) {
  final dir = Platform.environment['AMQHORA_RAW_DUMP_DIR'];
  if (dir == null || dir.isEmpty) return null;
  return p.join(dir, 'merge-${(index + 1).toString().padLeft(3, '0')}-${aFirst ? 'a' : 'b'}.txt');
}

final sodium = Sodium.open();

Uint8List _unhex(String hex) =>
    Uint8List.fromList([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);

/// The ID the tests use for the container itself; it is not part of the dump.
final containerId = NodeId.parse('ffffffffffffffffffffffffffffffff');

/// The conformance tests, found relative to this package, so the tests run
/// from any directory.
String conformanceFile(String name) {
  final library = Isolate.resolvePackageUriSync(Uri.parse('package:amqhora/amqhora.dart'))!;
  return p.normalize(p.join(p.dirname(library.toFilePath()), '..', '..', '..', 'conformance', name));
}

/// Runs every read of a case on its final state (conformance/README.md, "Reads").
void _checkReads(AmqhoraContainer c, Database db, List<Map<String, Object?>> reads) {
  List<String> ids(Iterable<NodeId> list) => [for (final i in list) i.hex];
  for (final r in reads) {
    NodeId id() => NodeId.parse(r['id'] as String);
    Object? got;
    var key = 'ids';
    String code;
    try {
      switch (r['read']) {
        case 'children':
          got = ids(c.children(id()).map((n) => n.id));
        case 'is_in_trash':
          (got, key) = (c.trash.contains(id()), 'value');
        case 'path_of':
          (got, key) = (c.pathOf(id()), 'path');
        case 'node_at':
          (got, key) = (c.nodeAt(r['path'] as String).id.hex, 'id');
        case 'versions':
          got = ids(c.versions(id()).map((v) => v.id));
        case 'get_preview':
          (got, key) = (c.previews.get(id(), minPx: r['min_px'] as int)?.maxPx, 'max_px');
        case 'signatures':
          got = ids(c.signatures.all.map((g) => g.id));
        case 'open_value':
          (got, key) = (_openStoredValue(c, db, r), 'plain');
        default:
          fail('unknown read ${r['read']}');
      }
      code = 'ok';
    } on AmqhoraException catch (e) {
      code = e.code.value;
    }
    final what = '${r['read']} ${r['id'] ?? ''}${r['path'] ?? ''}';
    expect(code, r['expect'], reason: what);
    if (code == 'ok') expect(got, r[key], reason: what);
  }
}

void main() {
  test('Ed25519 test vectors', () {
    final doc = jsonDecode(File(conformanceFile('crypto.json')).readAsStringSync()) as Map<String, dynamic>;
    expect(doc['format'], 'amqhora-crypto/1');
    final vectors = (doc['ed25519'] as List).cast<Map<String, dynamic>>();
    expect(vectors, isNotEmpty);
    for (final v in vectors) {
      final seed = _unhex(v['private_key'] as String);
      final message = _unhex(v['message'] as String);
      expect(_hex(sodium.publicKey(seed)), v['public_key'], reason: v['source'] as String);
      expect(_hex(sodium.sign(seed, message)), v['signature'], reason: v['source'] as String);
      expect(sodium.verify(_unhex(v['public_key'] as String), message, _unhex(v['signature'] as String)), isTrue);
      expect(
        sodium.verify(
          _unhex(v['public_key'] as String),
          Uint8List.fromList([...message, 0]),
          _unhex(v['signature'] as String),
        ),
        isFalse,
      );
    }
  });

  test('Ed25519 verification edge cases', () {
    final doc = jsonDecode(File(conformanceFile('crypto.json')).readAsStringSync()) as Map<String, dynamic>;
    final vectors = (doc['ed25519_verify'] as List).cast<Map<String, dynamic>>();
    expect(vectors, isNotEmpty);
    for (final v in vectors) {
      expect(
        sodium.verify(
          _unhex(v['public_key'] as String),
          _unhex(v['message'] as String),
          _unhex(v['signature'] as String),
        ),
        v['valid'],
        reason: '${v['source']}: ${v['case']}',
      );
    }
  });

  test('HMAC, HKDF, XChaCha20-Poly1305, Argon2id and sealing test vectors', () {
    final doc = jsonDecode(File(conformanceFile('crypto.json')).readAsStringSync()) as Map<String, dynamic>;
    List<Map<String, dynamic>> section(String name) => (doc[name] as List).cast<Map<String, dynamic>>();
    for (final v in section('hmac_sha256')) {
      expect(_hex(hmacSha256(_unhex(v['key'] as String), _unhex(v['message'] as String))), v['mac']);
    }
    for (final v in section('hkdf_sha256')) {
      // RFC 5869 in full; the library's own version is the special case the
      // derived keys below check
      final prk = hmacSha256(_unhex(v['salt'] as String), _unhex(v['ikm'] as String));
      final okm = <int>[];
      var t = <int>[];
      for (var i = 1; okm.length < (v['length'] as int); i++) {
        t = hmacSha256(prk, [...t, ..._unhex(v['info'] as String), i]);
        okm.addAll(t);
      }
      expect(_hex(Uint8List.fromList(okm.sublist(0, v['length'] as int))), v['okm']);
    }
    for (final v in section('xchacha20poly1305')) {
      final key = _unhex(v['key'] as String), nonce = _unhex(v['nonce'] as String), aad = _unhex(v['aad'] as String);
      final sealed = sodium.sealXChaCha20Poly1305(key, nonce, _unhex(v['plaintext'] as String), aad);
      expect(_hex(sealed), v['ciphertext']);
      expect(_hex(sodium.openXChaCha20Poly1305(key, nonce, sealed, aad)!), v['plaintext']);
      expect(sodium.openXChaCha20Poly1305(key, nonce, sealed, Uint8List.fromList([...aad, 0])), isNull);
    }
    for (final v in section('argon2id')) {
      final out = sodium.argon2id(
        Uint8List.fromList(utf8.encode(v['password'] as String)),
        _unhex(v['salt'] as String),
        memoryKiB: v['memory_kib'] as int,
        passes: v['passes'] as int,
      );
      expect(_hex(out), v['output']);
    }
    final a = doc['amqhora'] as Map<String, dynamic>;
    final key = DataKey(_unhex(a['key_id'] as String), _unhex(a['data_key'] as String));
    expect(_hex(key.seal), a['seal_key']);
    expect(_hex(key.name), a['name_key']);
    expect(_hex(key.content), a['content_key']);
    expect(_hex(hmacSha256(key.name, utf8.encode(a['name'] as String))), a['name_mac']);
    expect(_hex(hmacSha256(key.content, utf8.encode(a['content'] as String))), a['content_mac']);
    final n = a['sealed_name'] as Map<String, dynamic>;
    final context = sealContext('nodes.name', [_unhex(n['node'] as String)]);
    expect(_hex(context), n['context']);
    final sealed = sealWith(
      sodium,
      _unhex(n['nonce'] as String),
      key.seal,
      key.id,
      context,
      utf8.encode(a['name'] as String),
    );
    expect(_hex(sealed), n['sealed']);
    expect(utf8.decode(openWith(sodium, key.seal, key.id, context, sealed)!), a['name']);
    expect(openWith(sodium, key.seal, key.id, sealContext('nodes.name', [Uint8List(16)]), sealed), isNull);
    final w = a['wrapped_key'] as Map<String, dynamic>;
    final kek = sodium.argon2id(
      Uint8List.fromList(utf8.encode(w['password'] as String)),
      _unhex(w['salt'] as String),
      memoryKiB: w['memory_kib'] as int,
      passes: w['passes'] as int,
    );
    expect(_hex(kek), w['kek']);
    final wrapped = sealWith(
      sodium,
      _unhex(w['nonce'] as String),
      kek,
      key.id,
      sealContext('encryption_keys.wrapped_key', [_unhex(w['id'] as String)]),
      key.key,
    );
    expect(_hex(wrapped), w['wrapped']);
  });

  {
    final doc = jsonDecode(File(conformanceFile('merge.json')).readAsStringSync()) as Map<String, dynamic>;
    final cases = (doc['cases'] as List).cast<Map<String, dynamic>>();
    group('merge (${cases.length} cases from ${doc['generated_by']})', () {
      for (final (caseIndex, c) in cases.indexed) {
        test(c['name'] as String, () {
          // both directions, each from scratch; the first also merges twice
          for (final aFirst in [true, false]) {
            final dir = Directory.systemTemp.createTempSync('amqhora_merge');
            addTearDown(() => dir.deleteSync(recursive: true));
            final steps = _StepCount();
            final a = _MergeSide.create(c, sodium, null);
            _runAll(a, c['base'] as List, 'base', steps);
            final b = c['other_container'] == true
                ? _MergeSide.create(c, sodium, NodeId.parse('fffffffffffffffffffffffffffffffe'))
                : a.copyTo('${dir.path}/b.amqhora', sodium);
            final sides = {'a': a, 'b': b};
            final between = (c['between'] as List? ?? const []).cast<Map<String, dynamic>>();
            if (between.any((st) => st['copy'] == 'c' || st['from'] == 'c')) {
              sides['c'] = a.copyTo('${dir.path}/c.amqhora', sodium);
            }
            for (final (i, st) in between.indexed) {
              final label = 'between, step ${i + 1} (${st['copy']}: ${st['op']})';
              final side = sides[st['copy']]!;
              if (st['op'] != 'merge') {
                _runAll(side, [st], label, steps);
                continue;
              }
              side.random.startStep(steps.next());
              final other = sides[st['from']]!;
              final before = dumpForTesting(side.container);
              final otherBefore = dumpForTesting(other.container);
              try {
                final conflicts = side.container.merge(other.container);
                expect('ok', st['expect'], reason: label);
                expect(dumpForTesting(side.container), st['merged'], reason: label);
                expect(_conflictList(conflicts), st['conflicts'], reason: '$label: conflicts');
              } on AmqhoraException catch (e) {
                expect(e.code.value, st['expect'], reason: label);
                expect(dumpForTesting(side.container), before, reason: '$label: a failed merge changes nothing');
              }
              expect(dumpForTesting(other.container), otherBefore, reason: '$label: the other copy does not change');
            }
            _runAll(a, c['a'] as List, 'A', steps);
            _runAll(b, c['b'] as List, 'B', steps);
            final (into, from) = aFirst ? (a, b) : (b, a);
            into.random.startStep(steps.next());
            final before = dumpForTesting(into.container);
            final fromBefore = dumpForTesting(from.container);
            try {
              final conflicts = into.container.merge(from.container);
              expect('ok', c['expect']);
              expect(dumpForTesting(into.container), c['merged'], reason: aFirst ? 'A merges B' : 'B merges A');
              expect(_conflictList(conflicts), c[aFirst ? 'conflicts' : 'conflicts_b']);
              if (aFirst) {
                // a merge that changes nothing reports nothing
                expect(into.container.merge(from.container), isEmpty, reason: 'merging again reports nothing');
                expect(dumpForTesting(into.container), c['merged'], reason: 'merging again changes nothing');
                final itself = into.copyTo('${dir.path}/itself.amqhora', sodium);
                expect(into.container.merge(itself.container), isEmpty, reason: 'merging with itself reports nothing');
                itself.close();
                expect(dumpForTesting(into.container), c['merged'], reason: 'merging with itself changes nothing');
              }
            } on AmqhoraException catch (e) {
              expect(e.code.value, c['expect']);
              expect(dumpForTesting(into.container), before, reason: 'a failed merge changes nothing');
            }
            expect(dumpForTesting(from.container), fromBefore, reason: 'the other copy does not change');
            final rawPath = mergeRawDumpPath(caseIndex, aFirst: aFirst);
            if (rawPath != null) {
              File(rawPath)
                ..parent.createSync(recursive: true)
                ..writeAsStringSync('${c['name']}\n${rawDump(into.db)}');
            }
            a.close();
            b.close();
            sides['c']?.close();
          }
        });
      }
    });
  }

  // the exchange cases also with the pure-Dart inflater, where the system's
  // zlib is what usually inflates
  for (final (slice, inflater) in [
    for (final s in [
      'tree',
      'content',
      'history',
      'previews',
      'signatures',
      'encryption',
      'copy',
      'exchange',
      'metadata',
      'values',
    ])
      (s, null),
    if (availableInflateBackends.first != InflateBackend.dart) ('exchange', InflateBackend.dart),
  ]) {
    final file = File(conformanceFile('$slice.json'));
    final doc = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    final cases = (doc['cases'] as List).cast<Map<String, dynamic>>();

    group('$slice${inflater == null ? '' : ', inflated by ${inflater.name}'} '
        '(${cases.length} cases from ${doc['generated_by']})', () {
      setUp(() => useInflateBackendForTesting(inflater));
      tearDown(() => useInflateBackendForTesting(null));
      for (final (caseIndex, c) in cases.indexed) {
        test(c['name'] as String, () async {
          final clock = ScriptedClock(c['created_at'] as int);
          final ids = ScriptedIds()..queue.add(containerId);
          final db = sqlite3.openInMemory();
          addTearDown(db.close);
          final random = ScriptedRandom();
          final container = createContainerOnDatabaseForTesting(
            db,
            clock: clock,
            ids: ids,
            chunkSize: c['chunk_size'] as int,
            sodium: sodium,
            random: random,
            argon2MemoryKiB: 8,
            argon2Passes: 1,
          );

          final exchange = _Exchange(Directory.systemTemp.createTempSync('amqhora_exchange'));
          addTearDown(() => exchange.dir.deleteSync(recursive: true));
          final steps = (c['steps'] as List).cast<Map<String, dynamic>>();
          for (final (index, step) in steps.indexed) {
            if (step['now'] != null) clock.ms = step['now'] as int;
            random.startStep(index + 1);
            // a failing step must change nothing, also nothing a later step would hide
            final before = step['expect'] == 'ok' ? null : dumpForTesting(container);
            final actual =
                await _runStreaming(container, ids, step) ?? _run(container, ids, random, step, db, exchange);
            expect(actual, step['expect'], reason: 'step ${index + 1}: ${_short(step)}');
            if (before != null) {
              expect(dumpForTesting(container), before, reason: 'step ${index + 1} failed but changed the state');
            }
            if (step['op'] == 'verify' && step['expect'] == 'ok') {
              expect(
                container.signatures.verify(id(step['id'] as String)).name,
                step['result'],
                reason: 'step ${index + 1}',
              );
            }
          }
          final dump = dumpForTesting(container);
          expect(dump, c['final']);
          _checkReads(container, db, (c['reads'] as List? ?? const []).cast<Map<String, Object?>>());
          for (final g in (dump['signatures'] as List).cast<Map<String, Object?>>()) {
            // a row of the reserved scheme `cms` is UNSUPPORTED_VERSION, after LOCKED
            final cms = g['scheme'] == 'cms';
            try {
              expect(container.signatures.verify(NodeId.parse(g['id'] as String)), isNot(SignatureStatus.invalid));
              expect(cms, isFalse, reason: 'a cms signature verified');
            } on AmqhoraException catch (e) {
              expect(
                e.code,
                cms ? isIn([AmqhoraErrorCode.locked, AmqhoraErrorCode.unsupportedVersion]) : AmqhoraErrorCode.locked,
              );
            }
          }
          for (final v in (dump['versions'] as List).cast<Map<String, Object?>>()) {
            if (v['sealed'] == true && dump['unlocked'] != true) continue;
            final content = container.read(
              NodeId.parse(v['node'] as String),
              version: NodeId.parse(v['id'] as String),
            )!;
            // read checks a sealed blob's HMAC itself
            if (v['sealed'] != true) expect(sha256.convert(content).toString(), v['blob']);
            final streamed = await container
                .openRead(NodeId.parse(v['node'] as String), version: NodeId.parse(v['id'] as String))
                .fold(<int>[], (a, b) => a..addAll(b));
            expect(streamed, content);
          }
          // the exchange cases a second time only to inflate otherwise
          final rawPath = inflater == null ? rawDumpPath(slice, caseIndex) : null;
          if (rawPath != null) {
            File(rawPath)
              ..parent.createSync(recursive: true)
              ..writeAsStringSync('${c['name']}\n${rawDump(db)}');
          }
        });
      }
    });
  }
}

NodeId id(String hex) => NodeId.parse(hex);

String _hex(Uint8List bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// The step's Ed25519 key; its public key must be the one the step names.
AmqhoraSigningKey _testKey(Map<String, dynamic> step) {
  final key = AmqhoraSigningKey(_unhex(step['private_key'] as String));
  if (_hex(key.publicKey) != step['public_key']) throw StateError('The test key does not match its public key');
  return key;
}

/// Runs a step through the streaming API: `read_range`, and `write` and
/// `create_file_with_content` with `pieces`; `null` for any other step. A range outside the content is a
/// [RangeError], `INVALID_RANGE` in the tests.
Future<String?> _runStreaming(AmqhoraContainer container, ScriptedIds ids, Map<String, dynamic> step) async {
  final isRead = step['op'] == 'read_range';
  if (!isRead && !({'write', 'create_file_with_content'}.contains(step['op']) && step['pieces'] != null)) return null;
  try {
    if (isRead) {
      final version = step['version_id'] as String?;
      final bytes = await container
          .openRead(
            NodeId.parse(step['id'] as String),
            version: version == null ? null : NodeId.parse(version),
            start: step['start'] as int,
            end: step['end'] as int?,
          )
          .fold(<int>[], (a, b) => a..addAll(b));
      final got = _hex(Uint8List.fromList(bytes));
      return got == step['bytes'] ? 'ok' : 'read $got, not ${step['bytes']}';
    }
    final pieces = Stream.fromIterable([for (final p in (step['pieces'] as List).cast<String>()) utf8.encode(p)]);
    if (step['op'] == 'create_file_with_content') {
      ids.queue.addAll([NodeId.parse(step['id'] as String), NodeId.parse(step['new_version_id'] as String)]);
      await container.createFileFrom(
        step['name'] as String,
        pieces,
        into: NodeId.parse(step['parent'] as String),
        sealedName: step['sealed_name'] == true,
        mediaType: step['media_type'] as String,
        comment: step['comment'] as String?,
        author: step['created_by'] as String?,
        sealing: _sealing(step),
      );
      return 'ok';
    }
    ids.queue.add(NodeId.parse(step['new_version_id'] as String));
    await container.writeFrom(
      NodeId.parse(step['id'] as String),
      pieces,
      mediaType: step['media_type'] as String,
      comment: step['comment'] as String?,
      author: step['created_by'] as String?,
      sealing: _sealing(step),
    );
    return 'ok';
  } on AmqhoraException catch (e) {
    return e.code.value;
  } on RangeError {
    return 'INVALID_RANGE';
  } finally {
    ids.queue.clear();
  }
}

String _short(Map<String, dynamic> step) {
  final text = jsonEncode(step);
  return text.length > 300 ? '${text.substring(0, 300)}…' : text;
}

/// The archives of an exchange case: where they go, and what the last export
/// wrote.
final class _Exchange {
  _Exchange(this.dir);
  final Directory dir;
  var _count = 0;
  String? lastExport;

  String next(String format) => p.join(dir.path, 'archive-${++_count}.$format');
}

const _formats = {'zip': AmqhoraArchive.zip, 'sqlar': AmqhoraArchive.sqlar, 'folder': AmqhoraArchive.folder};

/// An `import` step: the archive written to a file, or the last export.
String _import(AmqhoraContainer container, Map<String, dynamic> step, _Exchange? exchange) {
  final archive = step['archive'];
  final String path;
  if (archive == null) {
    path = exchange!.lastExport!;
  } else if (step['format'] == 'folder') {
    path = exchange!.next('folder');
    Directory(path).createSync();
    for (final e in (archive as List).cast<Map<String, dynamic>>()) {
      final at = p.join(path, e['path'] as String);
      if (e['folder'] == true) {
        Directory(at).createSync();
      } else if (e['link'] != null) {
        Link(at).createSync(e['link'] as String);
      } else {
        File(at).writeAsStringSync(e['content'] as String);
      }
    }
  } else if (step['format'] == 'zip') {
    path = exchange!.next('zip');
    File(path).writeAsBytesSync(_unhex(archive as String));
  } else {
    path = exchange!.next('sqlar');
    final db = sqlite3.open(path);
    try {
      for (final sql in (archive as List).cast<String>()) {
        db.execute(sql);
      }
    } finally {
      db.close();
    }
  }
  try {
    final files = container.exchange.importFrom(
      path,
      format: _formats[step['format']]!,
      into: NodeId.parse(step['into'] as String),
      sealed: step['sealed'] == true,
      updateExisting: step['update_existing'] == true,
      sealing: _sealing(step),
      comment: step['comment'] as String?,
      author: step['created_by'] as String?,
      mediaTypeOf: switch (step['media_type']) {
        final String type => (_) => type,
        _ => null,
      },
    );
    expect(files, step['files'], reason: 'files imported');
    return 'ok';
  } on DamagedArchiveException {
    return 'DAMAGED_ARCHIVE';
  }
}

/// An `export` step: the export, the entries of the archive it wrote, and
/// nothing left behind on failure.
String _export(AmqhoraContainer container, Map<String, dynamic> step, _Exchange? exchange) {
  final format = step['format'] as String;
  final path = exchange!.next(format);
  try {
    final files = container.exchange.exportTo(
      path,
      format: _formats[format]!,
      from: NodeId.parse(step['from'] as String),
    );
    expect(files, step['files'], reason: 'files exported');
    final entries = switch (format) {
      'zip' => _zipEntries(File(path).readAsBytesSync()),
      'sqlar' => _sqlarEntries(path),
      _ => null,
    };
    final expected = step['entries'] as List?;
    if (expected != null) {
      expect(entries!.length, expected.length, reason: 'entries: $entries');
      for (final (i, e) in expected.cast<Map<String, dynamic>>().indexed) {
        for (final MapEntry(:key, :value) in e.entries) {
          if (value != null) expect(entries[i][key], value, reason: 'entry ${i + 1} ($key)');
        }
      }
    }
    exchange.lastExport = path;
    return 'ok';
  } on AmqhoraFailure catch (e) {
    expect(FileSystemEntity.typeSync(path), FileSystemEntityType.notFound, reason: 'a failed export leaves nothing');
    // a folder export that refuses a name, or a ZIP file that would need
    // ZIP64, before it writes anything
    return switch (e) {
      UnportableNameException() => 'UNPORTABLE_NAME',
      TooLargeForZipException() => 'TOO_LARGE_FOR_ZIP',
      _ => throw e,
    };
  }
}

/// The entries of a ZIP file's central directory (no comment, no ZIP64), in
/// order; a name that is not plain ASCII must have the UTF-8 flag.
List<Map<String, Object?>> _zipEntries(Uint8List zip) {
  final b = ByteData.sublistView(zip);
  final end = zip.length - 22;
  expect(b.getUint32(end, Endian.little), 0x06054b50, reason: 'the end record ends the file');
  var at = b.getUint32(end + 16, Endian.little);
  return [
    for (var i = 0; i < b.getUint16(end + 10, Endian.little); i++)
      () {
        expect(b.getUint32(at, Endian.little), 0x02014b50);
        final flags = b.getUint16(at + 8, Endian.little);
        final nameLength = b.getUint16(at + 28, Endian.little), extraLength = b.getUint16(at + 30, Endian.little);
        final nameBytes = zip.sublist(at + 46, at + 46 + nameLength);
        if (nameBytes.any((c) => c >= 0x80)) expect(flags & 0x800, 0x800, reason: 'the UTF-8 flag');
        int? unix;
        for (var x = at + 46 + nameLength; x + 4 <= at + 46 + nameLength + extraLength;) {
          final tag = b.getUint16(x, Endian.little), size = b.getUint16(x + 2, Endian.little);
          if (tag == 0x5455 && size >= 5) unix = b.getUint32(x + 5, Endian.little);
          x += 4 + size;
        }
        final name = utf8.decode(nameBytes);
        final entry = <String, Object?>{
          'name': name,
          'folder': name.endsWith('/'),
          'size': b.getUint32(at + 24, Endian.little),
          'crc32': b.getUint32(at + 16, Endian.little),
          'dos_date': b.getUint16(at + 14, Endian.little),
          'dos_time': b.getUint16(at + 12, Endian.little),
          'unix_time': unix,
        };
        at += 46 + nameLength + extraLength + b.getUint16(at + 32, Endian.little);
        return entry;
      }(),
  ];
}

/// The rows of an SQLite Archive by name.
List<Map<String, Object?>> _sqlarEntries(String path) {
  final db = sqlite3.open(path, mode: OpenMode.readOnly);
  try {
    return [
      for (final row in db.select('SELECT name, mode, mtime, sz FROM sqlar ORDER BY name'))
        {
          'name': row['name'],
          'folder': (row['mode'] as int) & 0xf000 == 0x4000,
          'size': row['sz'],
          'mtime': row['mtime'],
        },
    ];
  } finally {
    db.close();
  }
}

/// [_run] for the other runners (conformance_open_test.dart).
String runStep(
  AmqhoraContainer container,
  ScriptedIds ids,
  ScriptedRandom random,
  Map<String, dynamic> step,
  Database db,
) => _run(container, ids, random, step, db);

/// Runs one step and returns `ok` or the error code.
String _run(
  AmqhoraContainer container,
  ScriptedIds ids,
  ScriptedRandom random,
  Map<String, dynamic> step,
  Database db, [
  _Exchange? exchange,
]) {
  NodeId id(String key) => NodeId.parse(step[key] as String);
  final sealed = step['sealed'] == true;
  try {
    switch (step['op']) {
      case 'create_folder':
        ids.queue.add(id('id'));
        container.createFolder(step['name'] as String, into: id('parent'), sealedName: sealed);
      case 'create_file':
        ids.queue.add(id('id'));
        container.createFile(step['name'] as String, into: id('parent'), sealedName: sealed);
      case 'rename':
        container.rename(id('id'), step['name'] as String);
      case 'move':
        container.move(id('id'), into: id('parent'));
      case 'move_as':
        container.move(id('id'), into: id('parent'), newName: step['name'] as String);
      case 'soft_delete':
        container.trash.delete(id('id'));
      case 'restore':
        container.trash.restore(id('id'), newName: step['name'] as String?);
      case 'purge':
        container.trash.purge(id('id'));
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
          author: step['created_by'] as String?,
          sealing: _sealing(step),
        );
      case 'create_file_with_content':
        ids.queue.addAll([id('id'), id('new_version_id')]);
        container.createFile(
          step['name'] as String,
          content: utf8.encode(step['content'] as String),
          into: id('parent'),
          sealedName: step['sealed_name'] == true,
          mediaType: step['media_type'] as String,
          comment: step['comment'] as String?,
          author: step['created_by'] as String?,
          sealing: _sealing(step),
        );
      case 'set_head':
        container.setHead(id('id'), id('version_id'));
      case 'revert':
        ids.queue.add(id('new_version_id'));
        container.revert(
          id('id'),
          id('version_id'),
          comment: step['comment'] as String?,
          author: step['created_by'] as String?,
          sealing: _sealing(step),
        );
      case 'set_property':
        container.properties.set(step['key'] as String, step['value'] as String);
      case 'remove_property':
        container.properties.remove(step['key'] as String);
      case 'set_node_property':
        container.nodeProperties.set(id('id'), step['key'] as String, step['value'] as String);
      case 'remove_node_property':
        container.nodeProperties.remove(id('id'), step['key'] as String);
      case 'register_extension':
        container.extensions.register(
          step['name'] as String,
          purpose: step['purpose'] as String,
          owner: step['owner'] as String?,
        );
      case 'remove_extension':
        container.extensions.remove(step['name'] as String);
      case 'search':
        return _search(container, step);
      case 'soft_delete_version':
        container.trash.deleteVersion(id('id'), id('version_id'));
      case 'restore_version':
        container.trash.restoreVersion(id('id'), id('version_id'));
      case 'set_keep_copies':
        container.setKeepCopies(id('id'), step['value'] as int?);
      case 'empty_trash':
        container.trash.empty();
      case 'gc_blobs':
        container.maintenance.collectGarbage();
      case 'set_preview':
        container.previews.set(id('id'), _unhex(step['image'] as String), maxPx: step['max_px'] as int);
      case 'use_as_container_preview':
        container.previews.useAsContainer(id('id'));
      case 'remove_previews':
        container.previews.remove(id('id'));
      case 'sign_version':
        ids.queue.add(id('new_signature_id'));
        container.signatures.signVersion(id('id'), id('version_id'), _testKey(step), signer: step['signer'] as String?);
      case 'sign_container':
        ids.queue.add(id('new_signature_id'));
        container.signatures.signContainer(_testKey(step), signer: step['signer'] as String?);
      case 'verify':
        container.signatures.verify(id('id'));
      case 'add_password' || 'add_key':
        ids.queue.add(id('id'));
        random.queue
          ..clear()
          ..addAll([
            if (step['data_key'] != null) ..._unhex(step['data_key'] as String),
            if (step['key_id'] != null) ..._unhex(step['key_id'] as String),
          ]);
        if (step['op'] == 'add_password') {
          container.encryption.addPassword(step['password'] as String, label: step['label'] as String?);
        } else {
          container.encryption.addKey(_unhex(step['raw_key'] as String), label: step['label'] as String?);
        }
      case 'unlock':
        if (step['password'] != null) {
          container.encryption.unlock(step['password'] as String);
        } else {
          container.encryption.unlockWithKey(_unhex(step['raw_key'] as String));
        }
      case 'lock':
        container.encryption.lock();
      case 'remove_key':
        container.encryption.removeKey(id('id'));
      case 'copy':
        ids
          ..queue.addAll([for (final i in step['new_ids'] as List) NodeId.parse(i as String)])
          ..rootWhenEmpty = true;
        container.copy(id('id'), into: id('parent'), newName: step['name'] as String?);
      case 'seal':
        container.encryption.seal(id('id'));
      case 'import':
        ids
          ..queue.addAll([for (final i in step['new_ids'] as List) NodeId.parse(i as String)])
          ..rootWhenEmpty = true;
        return _import(container, step, exchange);
      case 'export':
        return _export(container, step, exchange);
      case 'seal_value':
        final (table, column, row) = _place(step);
        final sealed = container.encryption.sealValue(table, column, row, utf8.encode(step['plain'] as String));
        db.execute(step['sql'] as String, [sealed]);
      case 'open_value':
        expect(_openStoredValue(container, db, step), step['plain']);
      case 'sql':
        // another program changes the file; here, on the container's own
        // connection
        db.execute(step['sql'] as String);
      case 'rekey':
        ids.queue.add(id('id'));
        random.queue
          ..clear()
          ..addAll([..._unhex(step['data_key'] as String), ..._unhex(step['key_id'] as String)]);
        if (step['password'] != null) {
          container.encryption.rekeyWithPassword(step['password'] as String, label: step['label'] as String?);
        } else {
          container.encryption.rekeyWithKey(_unhex(step['raw_key'] as String), label: step['label'] as String?);
        }
      default:
        fail('Unknown operation ${step['op']}');
    }
    return 'ok';
  } on AmqhoraException catch (e) {
    return e.code.value;
  } finally {
    ids
      ..queue.clear()
      ..rootWhenEmpty = false;
    random.queue.clear();
  }
}

/// The place of a sealed value: the table, the column and the row's key.
(String, String, List<Object>) _place(Map<String, dynamic> step) => (
  step['table'] as String,
  step['column'] as String,
  [
    for (final part in (step['row'] as List).cast<Map<String, dynamic>>())
      switch (part) {
        {'integer': final String i} => int.parse(i),
        {'text': final String t} => t,
        {'blob': final String b} => _unhex(b),
        _ => fail('unknown key $part'),
      },
  ],
);

/// Opens, for the step's place, the value the step's query gives.
String _openStoredValue(AmqhoraContainer container, Database db, Map<String, dynamic> step) {
  final (table, column, row) = _place(step);
  final sealed = db.select(step['sql'] as String).single.values.single as Uint8List;
  return utf8.decode(container.encryption.openValue(table, column, row, sealed));
}

/// Runs a search step: `ok` if it finds exactly the expected nodes, compared
/// as a set (rank and snippets are SQLite's, not compared).
String _search(AmqhoraContainer container, Map<String, dynamic> step) {
  final List<AmqhoraSearchHit> hits;
  try {
    hits = container.search.query(step['query'] as String, limit: step['limit'] as int);
  } on AmqhoraException catch (e) {
    return e.code.value;
  }
  final got = [
    for (final h in hits) {'id': h.node.hex, 'version_id': h.version?.hex, 'path': h.path},
  ]..sort((x, y) => (x['id'] as String).compareTo(y['id'] as String));
  final want = [
    for (final h in (step['hits'] as List? ?? const []).cast<Map<String, dynamic>>())
      {'id': h['id'], 'version_id': h['version_id'], 'path': h['path'], if (h.length != 3) 'other keys': h},
  ];
  return jsonEncode(got) == jsonEncode(want) ? 'ok' : 'hits ${jsonEncode(got)}, not ${jsonEncode(want)}';
}

/// One copy in a merge case, with its scripted clock, IDs and random bytes.
final class _MergeSide {
  _MergeSide(this.db, this.container, this.clock, this.ids, this.random);

  static _MergeSide create(Map<String, dynamic> c, Sodium sodium, NodeId? otherId) {
    final clock = ScriptedClock(c['created_at'] as int);
    final ids = ScriptedIds()..queue.add(otherId ?? containerId);
    final random = ScriptedRandom();
    final db = sqlite3.openInMemory();
    final container = createContainerOnDatabaseForTesting(
      db,
      clock: clock,
      ids: ids,
      chunkSize: c['chunk_size'] as int,
      sodium: sodium,
      random: random,
      argon2MemoryKiB: 8,
      argon2Passes: 1,
    );
    return _MergeSide(db, container, clock, ids, random);
  }

  final Database db;
  final AmqhoraContainer container;
  final ScriptedClock clock;
  final ScriptedIds ids;
  final ScriptedRandom random;

  /// A copy of the file, opened anew: locked.
  _MergeSide copyTo(String path, Sodium sodium) {
    db.execute('VACUUM INTO ?', [path]);
    final clock = ScriptedClock(this.clock.ms);
    final ids = ScriptedIds();
    final random = ScriptedRandom();
    final copy = sqlite3.open(path);
    return _MergeSide(
      copy,
      openContainerOnDatabaseForTesting(
        copy,
        clock: clock,
        ids: ids,
        sodium: sodium,
        random: random,
        argon2MemoryKiB: 8,
        argon2Passes: 1,
      ),
      clock,
      ids,
      random,
    );
  }

  void close() {
    container.close();
    db.close();
  }
}

List<Map<String, String>> _conflictList(List<AmqhoraConflict> conflicts) => [
  for (final x in conflicts) {'kind': x.kind.value, 'id': x.id.hex},
];

/// The steps of a merge case so far, the merges included; a step's number
/// gives its random stream.
final class _StepCount {
  int _n = 0;

  int next() => ++_n;
}

void _runAll(_MergeSide side, List<dynamic> steps, String label, _StepCount count) {
  for (final (index, step) in steps.cast<Map<String, dynamic>>().indexed) {
    if (step['now'] != null) side.clock.ms = step['now'] as int;
    side.random.startStep(count.next());
    expect(
      _run(side.container, side.ids, side.random, step, side.db),
      step['expect'],
      reason: '$label step ${index + 1}',
    );
  }
}

/// The step's `sealing`: `like_current` (also when absent), `sealed` or `plain`.
Sealing _sealing(Map<String, dynamic> step) => switch (step['sealing']) {
  null || 'like_current' => Sealing.likeCurrent,
  'sealed' => Sealing.sealed,
  'plain' => Sealing.plain,
  final other => throw ArgumentError('unknown sealing $other'),
};
