// AmqhoraIsolate: the container on an isolate of its own, and the same API
// inline on the calling isolate.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:amqhora/src/testing.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));

/// IDs 1, 2, 3, … : deterministic, as tests inject them.
final class CountingIds implements IdSource {
  CountingIds([this._n = 0]);

  int _n;

  @override
  NodeId next() => NodeId.fromBytes(Uint8List(16)..[15] = ++_n);
}

final class FixedClock implements Clock {
  const FixedClock();

  @override
  DateTime now() => DateTime.fromMillisecondsSinceEpoch(1700000000000, isUtc: true);
}

/// Bytes 1, 2, 3, … : deterministic random bytes.
final class CountingRandom implements RandomSource {
  var _n = 0;

  @override
  Uint8List bytes(int length) => Uint8List.fromList([for (var i = 0; i < length; i++) ++_n & 0xff]);
}

AmqhoraContainer inMemory() => createContainerOnDatabaseForTesting(
  sqlite3.openInMemory(),
  ownsDatabase: true,
  clock: const FixedClock(),
  ids: CountingIds(),
  random: CountingRandom(),
  chunkSize: 4,
  argon2MemoryKiB: 8,
  argon2Passes: 1,
);

/// Another copy of [inMemory]'s container: the same container ID, and
/// nothing in it yet.
AmqhoraContainer _emptyCopy() => inMemory();

/// Another container: its ID is not that of [inMemory]'s.
AmqhoraContainer _otherContainer() => createContainerOnDatabaseForTesting(
  sqlite3.openInMemory(),
  ownsDatabase: true,
  clock: const FixedClock(),
  ids: CountingIds(1000),
  random: CountingRandom(),
);

/// An error that holds a port, so that it cannot cross to another isolate.
final class _Unsendable implements Exception {
  final port = ReceivePort()..close();

  @override
  String toString() => 'cannot be sent';
}

/// A PNG file's signature and one byte: enough for a preview.
final _png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1]);

/// A container whose close fails, on the isolate that opens it.
AmqhoraContainer _failingClose() {
  closeForTesting = () => throw StateError('close failed');
  return inMemory();
}

final throwsClosed = throwsA(isA<ContainerClosedException>());

Matcher throwsAmqhora(AmqhoraErrorCode code) => throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', code));

Future<List<int>> collect(Stream<List<int>> s) => s.fold(<int>[], (a, b) => a..addAll(b));

/// The same script on any [AmqhoraIsolate]: what it returns must not
/// depend on where the container runs.
Future<Map<String, Object?>> script(AmqhoraIsolate c) async {
  final docs = await c.createFolder('Docs');
  final f = await c.createFile('a.txt', content: bytes('hello world'), into: docs, mediaType: 'text/plain');
  await c.setKeepCopies(f, null);
  final v2 = await c.write(f, bytes('second'), mediaType: 'text/plain', comment: 'two');
  await c.nodeProperties.set(f, 'title', 'A');
  await c.properties.set('app', 'test');
  final copy = await c.copy(f, into: NodeId.root, newName: 'b.txt');
  await c.trash.delete(copy);
  final streamed = await c.writeFrom(
    f,
    Stream.fromIterable([bytes('par'), bytes('ts '), bytes('in pieces')]),
    mediaType: 'text/plain',
  );
  final fromStream = await c.createFileFrom('c.txt', Stream.value(bytes('xyz')), mediaType: 'text/plain');
  final versions = await c.versions(f);
  await c.setHead(f, v2);
  await c.encryption.addPassword('pw');
  await c.encryption.seal(docs);
  return {
    'root': (await c.root).id,
    'children': [for (final n in await c.children(NodeId.root, includeDeleted: true)) n.name],
    'path': await c.pathOf(f),
    'at': (await c.nodeAt('Docs/a.txt')).id,
    'read': await c.read(f),
    'range': await collect(c.openRead(f, version: streamed, start: 2, end: 9)),
    'whole': await collect(c.openRead(fromStream)),
    'versions': [for (final v in versions) v.label],
    'property': await c.nodeProperties.get(f, 'title'),
    'properties': await c.properties.all,
    'inTrash': await c.trash.contains(copy),
    'unlocked': await c.encryption.isUnlocked,
    'dump': await c.run(dumpForTesting),
  };
}

/// The calls [script] leaves out, on any [AmqhoraIsolate], with files in
/// [dir]: each one's effect or result, which must not depend on where the
/// container runs.
Future<Map<String, Object?>> everyOtherCall(AmqhoraIsolate c, String dir) async {
  final out = <String, Object?>{};
  // merging a copy with nothing new changes nothing; another container is refused
  out['merge'] = (await c.merge(_emptyCopy)).length;
  await expectLater(c.merge(_otherContainer), throwsAmqhora(AmqhoraErrorCode.otherContainer));

  final a = await c.createFolder('A');
  final f = await c.createFile('f.txt', content: bytes('one'), mediaType: 'text/plain');
  final v1 = (await c.node(f)).head!;
  await c.write(f, bytes('two'));
  final v3 = await c.revert(f, v1, comment: 'back', author: 'me');
  out['revert'] = [(await c.version(v3)).label, (await c.version(v3)).comment, await c.read(f)];
  out['role'] = await c.role(f);
  await c.move(f, into: a, newName: 'g.txt');
  out['moved'] = await c.pathOf(f);
  await c.setDeletable(f, deletable: false);
  await expectLater(c.trash.delete(f), throwsAmqhora(AmqhoraErrorCode.notDeletable));
  await c.setDeletable(f, deletable: true);
  await c.setWritable(f, writable: false);
  await expectLater(c.write(f, bytes('x')), throwsAmqhora(AmqhoraErrorCode.notWritable));
  await c.setWritable(f, writable: true);

  // the trash: versions, then nodes
  await c.trash.deleteVersion(f, v1);
  out['versionDeleted'] = (await c.version(v1)).isDeleted;
  await c.trash.restoreVersion(f, v1);
  out['versionRestored'] = (await c.version(v1)).isDeleted;
  final gone = await c.createFile('gone');
  final kept = await c.createFile('kept');
  await c.trash.delete(gone);
  await c.trash.purge(gone);
  await c.trash.delete(kept);
  await c.trash.restore(kept, newName: 'back');
  await c.trash.delete(kept);
  await c.trash.empty();
  out['afterTrash'] = [for (final n in await c.children(NodeId.root, includeDeleted: true)) n.name];

  // properties of the container and of a node, and the register of tables
  await c.properties.set('app', 'test');
  out['property'] = await c.properties.get('app');
  await c.properties.remove('app');
  out['propertyRemoved'] = await c.properties.get('app');
  await c.nodeProperties.set(f, 'title', 'G');
  out['nodeProperties'] = await c.nodeProperties.all(f);
  await c.nodeProperties.remove(f, 'title');
  out['nodePropertiesRemoved'] = await c.nodeProperties.all(f);
  await c.extensions.register('x_notes', purpose: 'Notes of the app', owner: 'test');
  final ext = (await c.extensions.get('x_notes'))!;
  out['extension'] = [
    ext.name,
    ext.purpose,
    ext.owner,
    [for (final e in await c.extensions.all) e.name],
  ];
  await c.extensions.remove('x_notes');
  out['extensionRemoved'] = await c.extensions.get('x_notes');

  // search
  await c.search.refresh();
  out['search'] = [for (final hit in await c.search.query('one')) hit.path];
  await c.search.drop();

  // previews
  await c.previews.set(f, _png, maxPx: 64);
  out['preview'] = [
    (await c.previews.get(f))!.maxPx,
    [for (final p in await c.previews.all(f)) p.maxPx],
  ];
  await c.previews.setContainer(_png, maxPx: 32);
  out['containerPreview'] = (await c.previews.container())!.maxPx;
  await c.previews.useAsContainer(f);
  out['containerPreviewOfF'] = (await c.previews.container())!.maxPx;
  await c.previews.remove(f);
  out['previewRemoved'] = await c.previews.all(f);

  // keys: a key of the app, locking, unlocking with it, two rekeys
  await c.encryption.addPassword('pw');
  final raw = Uint8List(32)..fillRange(0, 32, 7);
  final added = await c.encryption.addKey(raw, label: 'app');
  await c.encryption.seal(f);
  await c.encryption.lock();
  out['locked'] = await c.encryption.isUnlocked;
  await expectLater(c.read(f), throwsAmqhora(AmqhoraErrorCode.locked));
  await c.encryption.unlockWithKey(raw);
  await c.encryption.removeKey(added);
  out['keys'] = [for (final k in await c.encryption.keys) k.label];
  // a rekey replaces every key with its own
  await c.encryption.rekeyWithPassword('pw2', label: 'new');
  out['rekeyed'] = [for (final k in await c.encryption.keys) k.label];
  await c.encryption.rekeyWithKey(raw, label: 'raw');
  out['rekeyed'] = [...out['rekeyed']! as List, for (final k in await c.encryption.keys) k.label];
  out['readSealed'] = await c.read(f);

  // signatures
  final key = AmqhoraSigningKey(Uint8List(32)..fillRange(0, 32, 5));
  final head = (await c.node(f)).head!;
  final signed = await c.signatures.signVersion(f, head, key, signer: 'me');
  final whole = await c.signatures.signContainer(key, signer: 'me');
  out['signatures'] = [
    (await c.signatures.verify(signed)).name,
    (await c.signatures.verify(whole)).name,
    [for (final s in await c.signatures.all) s.signer],
    [for (final s in await c.signatures.ofVersion(head)) s.id == signed],
  ];

  // maintenance
  out['check'] = [for (final p in await c.maintenance.check(content: true)) p.kind.name];
  out['repair'] = [for (final p in await c.maintenance.repair()) p.kind.name];
  await c.maintenance.collectGarbage();
  out['compact'] = await c.maintenance.compact() >= 0;
  final copy = p.join(dir, 'clean.amqhora');
  await c.maintenance.cleanCopy(copy);
  final clean = openContainer(copy);
  out['cleanCopy'] = [for (final n in clean.children(NodeId.root)) n.name];
  clean.close();

  // exchange: an export, imported over what it came from
  final zip = p.join(dir, 'a.zip');
  out['exported'] = await c.exchange.exportTo(zip, format: AmqhoraArchive.zip, from: a);
  out['imported'] = await c.exchange.importFrom(zip, format: AmqhoraArchive.zip, into: a, updateExisting: true);
  out['afterImport'] = [for (final v in await c.versions(f)) v.label];
  out['dump'] = await c.run(dumpForTesting);
  return out;
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('amqhora_isolate_'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('the container on its own isolate does what it does inline, with the same sources', () async {
    final inline = AmqhoraIsolate.inline(inMemory());
    final spawned = await AmqhoraIsolate.spawn(inMemory);
    addTearDown(inline.close);
    addTearDown(spawned.close);
    expect(spawned.info.containerId, inline.info.containerId); // the same ID source
    final a = await script(inline), b = await script(spawned);
    expect(b, a);
    expect(b['read'], bytes('second'));
    expect(b['range'], utf8.encode('rts in '));
    expect(b['whole'], utf8.encode('xyz'));
  });

  test('every other call does on its own isolate what it does inline', () async {
    final inline = AmqhoraIsolate.inline(inMemory());
    final spawned = await AmqhoraIsolate.spawn(inMemory);
    addTearDown(inline.close);
    addTearDown(spawned.close);
    final a = await everyOtherCall(inline, (Directory(p.join(dir.path, 'inline'))..createSync()).path);
    final b = await everyOtherCall(spawned, (Directory(p.join(dir.path, 'spawned'))..createSync()).path);
    expect(b, a);
    expect(a['revert'], ['3', 'back', bytes('one')]);
    expect(a['moved'], 'A/g.txt');
    expect([a['versionDeleted'], a['versionRestored']], [true, false]);
    expect(a['afterTrash'], ['A']);
    expect([a['property'], a['propertyRemoved']], ['test', null]);
    expect(
      [a['nodeProperties'], a['nodePropertiesRemoved']],
      [
        {'title': 'G'},
        <String, String>{},
      ],
    );
    expect(a['extension'], [
      'x_notes',
      'Notes of the app',
      'test',
      ['x_notes'],
    ]);
    expect(a['search'], ['A/g.txt']);
    expect(a['preview'], [
      64,
      [64],
    ]);
    expect([a['containerPreview'], a['containerPreviewOfF'], a['previewRemoved']], [32, 64, isEmpty]);
    expect(a['signatures'], [
      'valid',
      'valid',
      ['me', 'me'],
      [true],
    ]);
    expect(
      [a['locked'], a['keys'], a['rekeyed']],
      [
        false,
        [null],
        ['new', 'raw'],
      ],
    );
    expect(a['readSealed'], bytes('one'));
    expect([a['check'], a['repair']], [isEmpty, isEmpty]);
    expect(a['cleanCopy'], ['A']);
    expect(
      [a['exported'], a['imported'], a['afterImport']],
      [
        1,
        1,
        ['1', '2', '3', '4'],
      ],
    );
  });

  test('errors cross as the same exceptions with the same code; nothing changes', () async {
    final c = await AmqhoraIsolate.spawn(inMemory);
    addTearDown(c.close);
    final f = await c.createFile('f');
    await expectLater(c.createFile('f'), throwsAmqhora(AmqhoraErrorCode.nameTaken));
    await expectLater(c.write(f, bytes('x'), mediaType: 'nope'), throwsAmqhora(AmqhoraErrorCode.invalidMediaType));
    await expectLater(c.encryption.unlock('pw'), throwsAmqhora(AmqhoraErrorCode.notEncrypted));
    await expectLater(c.run((_) => throw ArgumentError('mine')), throwsArgumentError);
    await expectLater(c.run((_) => ReceivePort()), throwsA(anything), reason: 'a result that cannot be sent');
    // an error that cannot be sent comes as a RemoteError with its text
    await expectLater(
      c.run((_) => throw _Unsendable()),
      throwsA(isA<RemoteError>().having((e) => e.toString(), 'text', 'cannot be sent')),
    );
    expect([for (final n in await c.children(NodeId.root)) n.name], ['f']);
    // a failing stream comes through as it is, and makes nothing
    await expectLater(
      c.createFileFrom('g', Stream<List<int>>.error(const FormatException('broken')), mediaType: 'text/plain'),
      throwsFormatException,
    );
    await expectLater(collect(c.openRead(NodeId.root)), throwsAmqhora(AmqhoraErrorCode.notAFile));
    expect([for (final n in await c.children(NodeId.root)) n.name], ['f']);
  });

  test('a large file streams in and out, one piece at a time', () async {
    final path = p.join(dir.path, 'big.amqhora');
    final c = await AmqhoraIsolate.create(path, chunkSize: 64 * 1024);
    addTearDown(c.close);
    const pieces = 64, size = 50000;
    final f = await c.createFileFrom(
      'big',
      Stream.fromIterable([for (var i = 0; i < pieces; i++) Uint8List(size)..fillRange(0, size, i)]),
      mediaType: 'application/octet-stream',
    );
    var total = 0, chunks = 0;
    await for (final chunk in c.openRead(f)) {
      total += chunk.length;
      chunks++;
    }
    expect(total, pieces * size);
    expect(chunks, (pieces * size / (64 * 1024)).ceil());
    // a stream given up partway is closed on the other side too
    await c.openRead(f).first;
    expect((await c.version((await c.node(f)).head!)).size, pieces * size);
  });

  test('a file opens read-only; close ends the isolate and later calls fail', () async {
    final path = p.join(dir.path, 'r.amqhora');
    final w = await AmqhoraIsolate.create(path);
    final f = await w.createFile('a', content: bytes('text'), mediaType: 'text/plain');
    await w.close();
    await expectLater(w.root, throwsClosed);

    final r = await AmqhoraIsolate.open(path, readOnly: true);
    expect(await r.read(f), bytes('text'));
    await expectLater(r.rename(f, 'b'), throwsA(isA<SqliteException>()));
    await r.close();
    await r.close(); // twice is fine
    await expectLater(r.read(f), throwsClosed);
  });

  test('a file that is not a container fails to open, and no isolate stays', () async {
    final path = p.join(dir.path, 'x.amqhora');
    File(path).writeAsStringSync('not a database at all, not even close');
    await expectLater(AmqhoraIsolate.open(path), throwsAmqhora(AmqhoraErrorCode.notAContainer));
  });

  test('an open that cannot be sent fails spawn once, with no uncaught error', () async {
    final port = ReceivePort();
    addTearDown(port.close);
    final uncaught = <Object>[];
    final caught = <Object>[];
    await runZonedGuarded(() async {
      try {
        await AmqhoraIsolate.spawn(() {
          port.hashCode; // captures what cannot be sent
          return inMemory();
        });
      } catch (e) {
        caught.add(e);
      }
    }, (e, _) => uncaught.add(e));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(uncaught, isEmpty);
    expect(caught, [isArgumentError]);
  });

  test('two closes at once both finish', () async {
    final c = await AmqhoraIsolate.spawn(inMemory);
    await Future.wait([c.close(), c.close(), c.close()]).timeout(const Duration(seconds: 10));
    await expectLater(c.root, throwsClosed);
  });

  for (final (name, make) in [
    ('spawned', () => AmqhoraIsolate.spawn(inMemory)),
    ('inline', () async => AmqhoraIsolate.inline(inMemory())),
  ]) {
    test('$name: close fails the calls still running; one close for all', () async {
      final c = await make();
      final f = await c.createFile('f', content: bytes('abcdefgh'), mediaType: 'text/plain');
      final waiting = c.run((_) => Completer<int>().future);
      final reading = StreamIterator(c.openRead(f));
      expect(await reading.moveNext(), isTrue);
      final source = StreamController<List<int>>();
      final writing = c.writeFrom(f, source.stream, mediaType: 'text/plain');
      source.add(bytes('abc'));
      final failures = [
        expectLater(waiting, throwsClosed),
        expectLater(reading.moveNext(), throwsClosed),
        expectLater(writing, throwsClosed),
      ];
      final closing = c.close();
      expect(c.close(), same(closing));
      await closing;
      await Future.wait(failures);
      await source.close();
      await expectLater(c.root, throwsClosed);
    });
  }

  for (final (name, make) in [
    ('spawned', () => AmqhoraIsolate.spawn(inMemory)),
    ('inline', () async => AmqhoraIsolate.inline(inMemory())),
  ]) {
    test('$name: a synchronous call made before close keeps its result or error', () async {
      final c = await make();
      final f = await c.createFile('f');
      final written = c.write(f, bytes('abc'), mediaType: 'text/plain');
      final missing = c.write(
        NodeId.parse('00000000-0000-0000-0000-0000000000ff'),
        bytes('x'),
        mediaType: 'text/plain',
      );
      final failures = [
        expectLater(written, completion(isA<VersionId>())),
        expectLater(missing, throwsAmqhora(AmqhoraErrorCode.notFound)),
      ];
      await c.close();
      await Future.wait(failures);
    });
  }

  for (final (name, make) in [
    ('spawned', () => AmqhoraIsolate.spawn(inMemory)),
    ('inline', () async => AmqhoraIsolate.inline(inMemory())),
  ]) {
    test('$name: an action or result that cannot be sent fails the call, not run', () async {
      final c = await make();
      addTearDown(c.close);
      final port = ReceivePort();
      addTearDown(port.close);
      late Future<int> call;
      expect(() => call = c.run((_) => port.hashCode), returnsNormally);
      await expectLater(call, throwsArgumentError);
      await expectLater(c.run((_) => ReceivePort()), throwsA(anything));
      expect((await c.root).id, NodeId.root, reason: 'the container still serves');
    });
  }

  for (final (name, make) in [
    ('spawned', () => AmqhoraIsolate.spawn(inMemory)),
    ('inline', () async => AmqhoraIsolate.inline(inMemory())),
  ]) {
    test('$name: a streamed write that fails before reading cancels its input', () async {
      final c = await make();
      addTearDown(c.close);
      var cancelled = false;
      final source = StreamController<List<int>>(onCancel: () => cancelled = true);
      await expectLater(
        c.writeFrom(NodeId.parse('00000000-0000-0000-0000-0000000000ff'), source.stream, mediaType: 'text/plain'),
        throwsAmqhora(AmqhoraErrorCode.notFound),
      );
      await pumpEventQueue();
      expect(cancelled, isTrue, reason: 'the stream is listened to and cancelled');
      expect(source.hasListener, isFalse);
    });
  }

  for (final (name, make) in [
    ('spawned', () => AmqhoraIsolate.spawn(_failingClose)),
    ('inline', () async => AmqhoraIsolate.inline(_failingClose())),
  ]) {
    test('$name: an error of closing the container reaches the caller', () async {
      addTearDown(() => closeForTesting = null);
      final c = await make();
      await expectLater(c.close(), throwsA(isA<StateError>().having((e) => e.message, 'message', 'close failed')));
      await expectLater(c.root, throwsClosed);
    });
  }

  test('the libsodium given as sodium also hashes on the container\'s isolate', () async {
    final Sodium sodium;
    try {
      sodium = Sodium.open();
    } on ArgumentError {
      markTestSkipped('no libsodium');
      return;
    }
    final c = await AmqhoraIsolate.create(p.join(dir.path, 's.amqhora'), sodium: sodium);
    addTearDown(c.close);
    expect(nativeHashingLibraryForTesting, isNot(0));
    expect(await c.run((_) => nativeHashingLibraryForTesting), nativeHashingLibraryForTesting);
  });

  test('run batches several reads in one transaction', () async {
    final c = await AmqhoraIsolate.spawn(inMemory);
    addTearDown(c.close);
    for (final name in ['a', 'b', 'c']) {
      await c.createFile(name);
    }
    final names = await c.run(
      (c) => c.readTransaction(() => [for (final n in c.children(NodeId.root)) c.pathOf(n.id)]),
    );
    expect(names, ['a', 'b', 'c']);
  });
}
