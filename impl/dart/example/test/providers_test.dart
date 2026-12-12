// The providers and sources with a container on an isolate of its own.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
// ignore: implementation_imports, the hook that makes closing fail
import 'package:amqhora/src/testing.dart' show closeForTesting;
import 'package:amqhora_example/src/container_source.dart';
import 'package:amqhora_example/src/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'example_container.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('amqhora_example_'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('a preview of a version that is not there fails with NOT_FOUND', () async {
    final c = AmqhoraIsolate.inline(buildExampleInMemory());
    addTearDown(c.close);
    final file = (await c.nodeAt('README.md'))!.id;
    await expectLater(
      loadPreview(c, file, VersionId.parse('00000000-0000-0000-0000-0000000000ff')),
      throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', AmqhoraErrorCode.notFound)),
    );
  });

  test('closing deletes the temporary copy also when closing the container fails', () async {
    final temporary = Directory('${dir.path}/copy')..createSync();
    final opened = OpenedContainer(
      AmqhoraIsolate.inline(buildExampleInMemory()),
      const BundledExample(),
      temporaryDirectory: temporary,
    );
    closeForTesting = () => throw StateError('close failed');
    addTearDown(() => closeForTesting = null);
    await expectLater(opened.close(), throwsStateError);
    expect(temporary.existsSync(), isFalse);
  });

  test('a container closed when its provider goes reports a failed close, never as an uncaught error', () async {
    final logged = <String?>[];
    final print = debugPrint;
    debugPrint = (message, {wrapWidth}) => logged.add(message);
    addTearDown(() => debugPrint = print);
    addTearDown(() => closeForTesting = null);
    final scope = ProviderContainer(
      overrides: [
        openerProvider.overrideWithValue(
          (source) async => OpenedContainer(AmqhoraIsolate.inline(buildExampleInMemory()), source),
        ),
      ],
    );
    await scope.read(openedContainerProvider.future);
    closeForTesting = () => throw StateError('close failed');
    scope.dispose();
    await pumpEventQueue();
    expect(logged, [contains('close failed')]);
  });

  test('sources with the same place are equal', () {
    expect(const LocalFile('/a/b.amqhora'), const LocalFile('/a/b.amqhora'));
    expect(const LocalFile('/a/b.amqhora').hashCode, const LocalFile('/a/b.amqhora').hashCode);
    expect(const LocalFile('/a/b.amqhora'), isNot(const LocalFile('/a/c.amqhora')));
    expect(Download(Uri.parse('https://x/a')), Download(Uri.parse('https://x/a')));
  });

  test("the user's file opens read-only on its own isolate; previews read only what they show", () async {
    final path = '${dir.path}/big.amqhora';
    final c = createContainer(path);
    final file = c.createFileWithContent(
      'big.txt',
      Uint8List.fromList(utf8.encode('x' * (previewTextBytes * 3))),
      mediaType: 'text/plain',
    );
    final head = c.node(file)!.head!;
    c.close();

    final opened = await openSource(LocalFile(path));
    addTearDown(opened.close);
    expect(opened.temporaryDirectory, isNull);
    final rows = await loadTreeRows(opened.container, showTrash: false, expanded: const {});
    expect([for (final r in rows) r.node.name], ['big.txt']);
    expect(rows.single.mediaType, 'text/plain');

    final preview = await loadPreview(opened.container, file, head);
    expect(preview.version.size, previewTextBytes * 3);
    expect(preview.content!.length, previewTextBytes);

    await expectLater(opened.container.rename(file, 'other'), throwsA(isA<SqliteException>()));
  });

  test('while another container opens, none is offered, never the closed one', () async {
    final second = Completer<OpenedContainer>();
    final scope = ProviderContainer(
      overrides: [
        openerProvider.overrideWithValue(
          (source) => source is BundledExample
              ? Future.value(OpenedContainer(AmqhoraIsolate.inline(buildExampleInMemory()), source))
              : second.future,
        ),
      ],
    );
    addTearDown(scope.dispose);
    final seen = <AmqhoraIsolate?>[];
    scope.listen(containerProvider, (_, c) => seen.add(c), fireImmediately: true);
    await scope.read(openedContainerProvider.future);
    final first = scope.read(containerProvider);
    expect(first, isNotNull);

    scope.read(sourceProvider.notifier).open(const LocalFile('/elsewhere.amqhora'));
    await pumpEventQueue();
    expect(scope.read(containerProvider), isNull);
    await expectLater(first!.root, throwsA(isA<ContainerClosedException>()), reason: 'the first container is closed');

    second.complete(OpenedContainer(AmqhoraIsolate.inline(buildExampleInMemory()), const LocalFile('/x')));
    await scope.read(openedContainerProvider.future);
    expect(scope.read(containerProvider), isNotNull);
    expect(seen.whereType<AmqhoraIsolate>().toSet().length, 2);
  });

  test('an open given up because the source changed is closed when it finishes', () async {
    final first = Completer<OpenedContainer>();
    final scope = ProviderContainer(
      overrides: [
        openerProvider.overrideWithValue(
          (source) => source is BundledExample
              ? first.future
              : Future.value(OpenedContainer(AmqhoraIsolate.inline(buildExampleInMemory()), source)),
        ),
      ],
    );
    addTearDown(scope.dispose);
    scope.listen(containerProvider, (_, _) {}, fireImmediately: true);
    await pumpEventQueue();
    scope.read(sourceProvider.notifier).open(const LocalFile('/elsewhere.amqhora'));
    await scope.read(openedContainerProvider.future);

    final temporary = Directory('${dir.path}/abandoned')..createSync();
    final abandoned = AmqhoraIsolate.inline(buildExampleInMemory());
    first.complete(OpenedContainer(abandoned, const BundledExample(), temporaryDirectory: temporary));
    await pumpEventQueue();
    await expectLater(
      abandoned.root,
      throwsA(isA<ContainerClosedException>()),
      reason: 'the abandoned container is closed',
    );
    expect(temporary.existsSync(), isFalse, reason: 'and its copy deleted');
    expect(await scope.read(containerProvider)!.root, isNotNull, reason: 'the current one stays open');
  });
}
