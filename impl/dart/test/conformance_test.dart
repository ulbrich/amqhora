// Runs the conformance tests generated from the Lean specification
// (conformance/*.json) against this implementation.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/src/encryption.dart';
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

/// Hands out the bytes the test queues first, then a fixed pattern: nonces
/// and salts do not show in the dump.
final class ScriptedRandom implements RandomSource {
  final List<int> queue = [];
  var _counter = 0;
  @override
  Uint8List bytes(int length) =>
      Uint8List.fromList([for (var i = 0; i < length; i++) queue.isNotEmpty ? queue.removeAt(0) : (_counter++ & 0xff)]);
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
      for (final c in cases) {
        test(c['name'] as String, () {
          // both directions, each from scratch; the first also merges twice
          for (final aFirst in [true, false]) {
            final dir = Directory.systemTemp.createTempSync('amqhora_merge');
            addTearDown(() => dir.deleteSync(recursive: true));
            final a = _MergeSide.create(c, sodium, null);
            _runAll(a, c['base'] as List, 'base');
            final b = c['other_container'] == true
                ? _MergeSide.create(c, sodium, NodeId.parse('fffffffffffffffffffffffffffffffe'))
                : a.copyTo('${dir.path}/b.amqhora', sodium);
            _runAll(a, c['a'] as List, 'A');
            _runAll(b, c['b'] as List, 'B');
            final (into, from) = aFirst ? (a, b) : (b, a);
            final before = into.container.dump();
            final fromBefore = from.container.dump();
            try {
              final conflicts = into.container.merge(from.container);
              expect('ok', c['expect']);
              expect(into.container.dump(), c['merged'], reason: aFirst ? 'A merges B' : 'B merges A');
              expect([
                for (final x in conflicts) {'kind': x.kind.value, 'id': x.id.hex},
              ], c['conflicts']);
              if (aFirst) {
                into.container.merge(from.container);
                expect(into.container.dump(), c['merged'], reason: 'merging again changes nothing');
                final itself = into.copyTo('${dir.path}/itself.amqhora', sodium);
                into.container.merge(itself.container);
                itself.close();
                expect(into.container.dump(), c['merged'], reason: 'merging with itself changes nothing');
              }
            } on AmqhoraException catch (e) {
              expect(e.code.value, c['expect']);
              expect(into.container.dump(), before, reason: 'a failed merge changes nothing');
            }
            expect(from.container.dump(), fromBefore, reason: 'the other copy does not change');
            a.close();
            b.close();
          }
        });
      }
    });
  }

  for (final slice in ['tree', 'content', 'history', 'previews', 'signatures', 'encryption', 'copy']) {
    final file = File(conformanceFile('$slice.json'));
    final doc = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    final cases = (doc['cases'] as List).cast<Map<String, dynamic>>();

    group('$slice (${cases.length} cases from ${doc['generated_by']})', () {
      for (final c in cases) {
        test(c['name'] as String, () async {
          final clock = ScriptedClock(c['created_at'] as int);
          final ids = ScriptedIds()..queue.add(containerId);
          final db = sqlite3.openInMemory();
          addTearDown(db.close);
          final random = ScriptedRandom();
          final container = AmqhoraContainer.create(
            db,
            clock: clock,
            ids: ids,
            chunkSize: c['chunk_size'] as int,
            sodium: sodium,
            random: random,
            argon2MemoryKiB: 8,
            argon2Passes: 1,
          );

          final steps = (c['steps'] as List).cast<Map<String, dynamic>>();
          for (final (index, step) in steps.indexed) {
            if (step['now'] != null) clock.ms = step['now'] as int;
            // a failing step must change nothing, also nothing a later step would hide
            final before = step['expect'] == 'ok' ? null : container.dump();
            final actual = _run(container, ids, random, step);
            expect(actual, step['expect'], reason: 'step ${index + 1}: ${_short(step)}');
            if (before != null) {
              expect(container.dump(), before, reason: 'step ${index + 1} failed but changed the state');
            }
            if (step['op'] == 'verify' && step['expect'] == 'ok') {
              expect(container.verify(id(step['id'] as String)).name, step['result'], reason: 'step ${index + 1}');
            }
          }
          final dump = container.dump();
          expect(dump, c['final']);
          for (final g in (dump['signatures'] as List).cast<Map<String, Object?>>()) {
            try {
              expect(container.verify(NodeId.parse(g['id'] as String)), isNot(SignatureStatus.invalid));
            } on AmqhoraException catch (e) {
              expect(e.code, AmqhoraErrorCode.locked);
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

String _short(Map<String, dynamic> step) {
  final text = jsonEncode(step);
  return text.length > 300 ? '${text.substring(0, 300)}…' : text;
}

/// Runs one step and returns `ok` or the error code.
String _run(AmqhoraContainer container, ScriptedIds ids, ScriptedRandom random, Map<String, dynamic> step) {
  NodeId id(String key) => NodeId.parse(step[key] as String);
  final sealed = step['sealed'] == true;
  try {
    switch (step['op']) {
      case 'create_folder':
        ids.queue.add(id('id'));
        container.createFolder(step['name'] as String, parent: id('parent'), sealedName: sealed);
      case 'create_file':
        ids.queue.add(id('id'));
        container.createFile(step['name'] as String, parent: id('parent'), sealedName: sealed);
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
          sealed: sealed,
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
      case 'soft_delete_version':
        container.softDeleteVersion(id('id'), id('version_id'));
      case 'restore_version':
        container.restoreVersion(id('id'), id('version_id'));
      case 'set_keep_copies':
        container.setKeepCopies(id('id'), copies: step['value'] as int?);
      case 'empty_trash':
        container.emptyTrash();
      case 'gc_blobs':
        container.gcBlobs();
      case 'set_preview':
        container.setPreview(id('id'), _unhex(step['image'] as String), maxPx: step['max_px'] as int);
      case 'use_as_container_preview':
        container.useAsContainerPreview(id('id'));
      case 'remove_previews':
        container.removePreviews(id('id'));
      case 'sign_version':
        ids.queue.add(id('new_signature_id'));
        container.signVersion(id('id'), id('version_id'), _testKey(step), signer: step['signer'] as String?);
      case 'sign_container':
        ids.queue.add(id('new_signature_id'));
        container.signContainer(_testKey(step), signer: step['signer'] as String?);
      case 'verify':
        container.verify(id('id'));
      case 'add_password' || 'add_key':
        ids.queue.add(id('id'));
        random.queue
          ..clear()
          ..addAll([
            if (step['data_key'] != null) ..._unhex(step['data_key'] as String),
            if (step['key_id'] != null) ..._unhex(step['key_id'] as String),
          ]);
        if (step['op'] == 'add_password') {
          container.addPassword(step['password'] as String, label: step['label'] as String?);
        } else {
          container.addKey(_unhex(step['raw_key'] as String), label: step['label'] as String?);
        }
      case 'unlock':
        if (step['password'] != null) {
          container.unlock(step['password'] as String);
        } else {
          container.unlockWithKey(_unhex(step['raw_key'] as String));
        }
      case 'lock':
        container.lock();
      case 'remove_key':
        container.removeKey(id('id'));
      case 'copy':
        ids
          ..queue.addAll([for (final i in step['new_ids'] as List) NodeId.parse(i as String)])
          ..rootWhenEmpty = true;
        container.copy(id('id'), into: id('parent'), name: step['name'] as String?);
      case 'seal':
        container.seal(id('id'));
      case 'rekey':
        ids.queue.add(id('id'));
        random.queue
          ..clear()
          ..addAll([..._unhex(step['data_key'] as String), ..._unhex(step['key_id'] as String)]);
        if (step['password'] != null) {
          container.rekeyWithPassword(step['password'] as String, label: step['label'] as String?);
        } else {
          container.rekeyWithKey(_unhex(step['raw_key'] as String), label: step['label'] as String?);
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

/// One copy in a merge case, with its scripted clock, IDs and random bytes.
final class _MergeSide {
  _MergeSide(this.db, this.container, this.clock, this.ids, this.random);

  static _MergeSide create(Map<String, dynamic> c, Sodium sodium, NodeId? otherId) {
    final clock = ScriptedClock(c['created_at'] as int);
    final ids = ScriptedIds()..queue.add(otherId ?? containerId);
    final random = ScriptedRandom();
    final db = sqlite3.openInMemory();
    final container = AmqhoraContainer.create(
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
      AmqhoraContainer.open(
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

void _runAll(_MergeSide side, List<dynamic> steps, String label) {
  for (final (index, step) in steps.cast<Map<String, dynamic>>().indexed) {
    if (step['now'] != null) side.clock.ms = step['now'] as int;
    expect(_run(side.container, side.ids, side.random, step), step['expect'], reason: '$label step ${index + 1}');
  }
}
