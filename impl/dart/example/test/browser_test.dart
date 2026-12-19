import 'dart:async';
import 'dart:convert';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:amqhora_example/main.dart';
import 'package:amqhora_example/src/container_source.dart';
import 'package:amqhora_example/src/example_content.dart';
import 'package:amqhora_example/src/providers.dart';
import 'package:amqhora_example/src/ui/browser_page.dart';
import 'package:amqhora_example/src/ui/format.dart';
import 'package:amqhora_example/src/ui/tree_pane.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqlite3/sqlite3.dart';

import 'example_container.dart';

/// The app with the example container in memory instead of the asset.
Widget app({Future<OpenedContainer> Function(ContainerSource)? opener}) => ProviderScope(
  overrides: [
    openerProvider.overrideWithValue(
      opener ?? (source) async => OpenedContainer(AmqhoraIsolate.inline(buildExampleInMemory()), source),
    ),
  ],
  child: const AmqhoraBrowserApp(),
);

void main() {
  setUp(() {
    // wide enough for the tree beside the details
    TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher.views.first
      ..physicalSize = const Size(1400, 1000)
      ..devicePixelRatio = 1;
  });

  testWidgets('starts with the container overview and the top level of the tree', (tester) async {
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();

    expect(find.text('example.amqhora (bundled)'), findsOneWidget);
    expect(find.text(exampleDocumentType), findsOneWidget);
    expect(find.text('Amqhora Browser'), findsWidgets); // title and the app.name property
    for (final name in ['Docs', 'Data', 'Images', 'README.md', 'LICENCE.txt', 'empty.txt']) {
      expect(find.text(name), findsOneWidget, reason: name);
    }
    for (final name in ['Archive', 'scratch.txt']) {
      expect(find.text(name), findsNothing, reason: '$name is in the trash, which starts hidden');
    }
    expect(find.text('Design notes.md'), findsNothing, reason: 'folders start closed');
    expect(find.text('Value limits'), findsOneWidget, reason: 'whether a hostile file can make SQLite allocate 1 GB');
  });

  testWidgets('the tree shows progress, not an empty container, until it first loads', (tester) async {
    final rows = Completer<List<TreeRow>>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          openerProvider.overrideWithValue(
            (source) async => OpenedContainer(AmqhoraIsolate.inline(buildExampleInMemory()), source),
          ),
          treeRowsProvider.overrideWith((ref) => rows.future),
        ],
        child: const AmqhoraBrowserApp(),
      ),
    );
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byKey(const Key('tree-root')), findsOneWidget, reason: 'the container is open');
    expect(find.text('The container is empty.'), findsNothing);
    expect(
      find.descendant(of: find.byType(TreePane), matching: find.byType(CircularProgressIndicator)),
      findsOneWidget,
    );
    rows.complete(const []);
    await tester.pumpAndSettle();
    expect(find.text('The container is empty.'), findsOneWidget);
  });

  testWidgets('a file shows its version tree, and a version its content', (tester) async {
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();

    await tester.tap(find.text('Docs'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Design notes.md'));
    await tester.pumpAndSettle();

    // 1 → 2 → 3, and the branch 1.1.1 → 1.1.2 → 1.1.3 (the revert to 3)
    for (final label in ['1', '2', '3', '1.1.1', '1.1.2', '1.1.3']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(find.text('head'), findsOneWidget);
    expect(find.text('Content of version 1.1.3'), findsOneWidget);
    expect(find.textContaining('Versions form a tree.'), findsOneWidget);

    await tester.tap(find.text('1.1.1'));
    await tester.pumpAndSettle();
    expect(find.text('Content of version 1.1.1'), findsOneWidget);
    expect(find.textContaining('A ZIP archive instead?'), findsOneWidget);
  });

  testWidgets("a folder shows its node properties, the title under its name", (tester) async {
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();

    await tester.tap(find.text('Docs'));
    await tester.pumpAndSettle();
    expect(find.text('Properties'), findsOneWidget);
    expect(find.text('Design documents'), findsNWidgets(2)); // under the name and as the title property
    expect(find.textContaining('one file per topic'), findsOneWidget);
  });

  testWidgets('pictures, binary content and empty files have their own previews', (tester) async {
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();

    await tester.tap(find.text('Images'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('banner.png'));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);

    await tester.tap(find.text('Data'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('sample.bin'));
    await tester.pumpAndSettle();
    expect(find.textContaining('00000000  0b 30 55'), findsOneWidget);

    await tester.tap(find.text('empty.txt'));
    await tester.pumpAndSettle();
    expect(find.textContaining('No content yet'), findsOneWidget);
  });

  testWidgets('the trash can be shown and hidden again', (tester) async {
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(find.text('Archive'), findsNothing);

    Future<void> toggleTrash() async {
      await tester.tap(find.byTooltip('Tree options'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Show the trash'));
      await tester.pumpAndSettle();
    }

    await toggleTrash();
    expect(find.text('Archive'), findsOneWidget);
    expect(find.text('scratch.txt'), findsOneWidget);

    await toggleTrash();
    expect(find.text('Archive'), findsNothing);
    expect(find.text('scratch.txt'), findsNothing);
  });

  testWidgets('a locked container shows sealed names as such, and its details all the same', (tester) async {
    final c = createContainerOnDatabaseForTesting(
      sqlite3.openInMemory(),
      ownsDatabase: true,
      argon2MemoryKiB: 8,
      argon2Passes: 1,
    );
    c.encryption.addPassword('secret');
    final folder = c.createFolder('Private', sealedName: true);
    c.createFile(
      'notes.txt',
      into: folder,
      content: utf8.encode('hidden'),
      mediaType: 'text/plain',
      sealing: Sealing.sealed,
    );
    c.encryption.lock(); // the browser never unlocks
    await tester.pumpWidget(app(opener: (source) async => OpenedContainer(AmqhoraIsolate.inline(c), source)));
    await tester.pumpAndSettle();
    expect(find.text('Private'), findsNothing);
    expect(find.text(sealedNameLabel), findsOneWidget);

    await tester.tap(find.text(sealedNameLabel));
    await tester.pumpAndSettle();
    expect(find.text('Name sealed'), findsOneWidget);
    expect(find.textContaining('The path has a sealed name'), findsOneWidget);
    expect(find.text('LOCKED'), findsNothing, reason: 'the details are shown, not an error');

    await tester.tap(find.text('notes.txt'));
    await tester.pumpAndSettle();
    expect(find.text('notes.txt'), findsNWidgets(2)); // in the tree and as the title
    expect(find.textContaining('The path has a sealed name'), findsOneWidget);
    expect(find.text('Content of version 1'), findsOneWidget);
    expect(find.text('LOCKED'), findsOneWidget, reason: 'the content is sealed too');
  });

  testWidgets('a read that fails is shown, not hidden, and not retried', (tester) async {
    final container = AmqhoraIsolate.inline(buildExampleInMemory());
    await tester.pumpWidget(app(opener: (source) async => OpenedContainer(container, source)));
    await tester.pumpAndSettle();
    expect(find.text('Docs'), findsOneWidget);

    await container.close(); // every read fails from now on
    await tester.tap(find.byTooltip('Tree options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show the trash'));
    await tester.pumpAndSettle();
    expect(find.text('Docs'), findsNothing);
    expect(find.textContaining('The container is closed'), findsOneWidget);
  });

  testWidgets('a file that is not a container is explained, with a way back', (tester) async {
    var opens = 0;
    await tester.pumpWidget(
      app(
        opener: (source) async {
          if (++opens == 1) throw AmqhoraException(AmqhoraErrorCode.notAContainer, 'Wrong application ID 0');
          return OpenedContainer(AmqhoraIsolate.inline(buildExampleInMemory()), source);
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('This is not an Amqhora container'), findsOneWidget);

    await tester.tap(find.text('Open the bundled example'));
    await tester.pumpAndSettle();
    expect(find.text('Docs'), findsOneWidget);
    expect(opens, 2);
  });

  testWidgets('narrow screens push the details on top of the tree', (tester) async {
    tester.view
      ..physicalSize = const Size(420, 860)
      ..devicePixelRatio = 1;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(find.text('Document type'), findsNothing, reason: 'no room for the details beside the tree');

    await tester.tap(find.text('README.md'));
    await tester.pumpAndSettle();
    expect(find.text('Content of version 2'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Container'));
    await tester.pumpAndSettle();
    expect(find.text('Document type'), findsOneWidget);
  });

  group('open from a URL', () {
    /// The app, recording every source it is asked to open.
    Widget recordingApp(List<ContainerSource> opened) => app(
      opener: (source) async {
        opened.add(source);
        return OpenedContainer(AmqhoraIsolate.inline(buildExampleInMemory()), source);
      },
    );

    testWidgets('cancelling closes the dialog and opens nothing', (tester) async {
      final opened = <ContainerSource>[];
      await tester.pumpWidget(recordingApp(opened));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Open from a URL'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'https://example.com/a.amqhora');
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle(); // the closing animation still builds the text field

      expect(find.byType(AlertDialog), findsNothing);
      expect(opened, [isA<BundledExample>()]);
    });

    testWidgets('an address that is not http or https is refused in the dialog', (tester) async {
      final opened = <ContainerSource>[];
      await tester.pumpWidget(recordingApp(opened));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Open from a URL'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'example.com/a.amqhora');
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(find.text('Enter an http or https address.'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'https://example.com/files/report.amqhora');
      await tester.pump();
      expect(find.text('Enter an http or https address.'), findsNothing, reason: 'typing clears the error');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsNothing);
      expect(opened.last, isA<Download>().having((d) => '${d.url}', 'url', 'https://example.com/files/report.amqhora'));
      expect(find.text('report.amqhora'), findsOneWidget, reason: 'the app bar names the source');
    });
  });

  group('opening again', () {
    testWidgets('the same source again shows progress, never the closed container, then the new one', (tester) async {
      final next = Completer<OpenedContainer>();
      var opens = 0;
      await tester.pumpWidget(
        app(
          opener: (source) => opens++ == 0
              ? Future.value(OpenedContainer(AmqhoraIsolate.inline(buildExampleInMemory()), source))
              : next.future,
        ),
      );
      await tester.pumpAndSettle();
      final page = tester.element(find.byType(BrowserPage));
      final scope = ProviderScope.containerOf(page);
      final first = scope.read(containerProvider)!;

      openContainerSource(page as WidgetRef, const BundledExample());
      await tester.pump();
      expect(scope.read(containerProvider), isNull, reason: 'the closed container is not offered');
      expect(find.byType(TreePane), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      await expectLater(first.root, throwsA(isA<ContainerClosedException>()));

      next.complete(OpenedContainer(AmqhoraIsolate.inline(buildExampleInMemory()), const BundledExample()));
      await tester.pumpAndSettle();
      expect(scope.read(containerProvider), isNot(same(first)));
      expect(find.text('README.md'), findsOneWidget);
    });

    testWidgets('a retry after a failed open shows progress, not the old error', (tester) async {
      final next = Completer<OpenedContainer>();
      var opens = 0;
      await tester.pumpWidget(
        app(
          opener: (source) =>
              opens++ == 0 ? Future.error(AmqhoraException(AmqhoraErrorCode.notAContainer, 'not one')) : next.future,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('This is not an Amqhora container'), findsOneWidget);

      await tester.tap(find.text('Open the bundled example'));
      await tester.pump();
      expect(find.text('This is not an Amqhora container'), findsNothing, reason: 'the old error is gone');
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      next.complete(OpenedContainer(AmqhoraIsolate.inline(buildExampleInMemory()), const BundledExample()));
      await tester.pumpAndSettle();
      expect(find.text('README.md'), findsOneWidget);
    });

    testWidgets('a pane that failed to read shows progress, not the old error, while it reads again', (tester) async {
      final failing = AmqhoraException(AmqhoraErrorCode.corrupt, 'damaged tree');
      final second = Completer<List<TreeRow>>();
      var loads = 0;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            openerProvider.overrideWithValue(
              (source) async => OpenedContainer(AmqhoraIsolate.inline(buildExampleInMemory()), source),
            ),
            treeRowsProvider.overrideWith((ref) {
              ref.watch(showTrashProvider);
              return loads++ == 0 ? Future.error(failing) : second.future;
            }),
          ],
          child: const AmqhoraBrowserApp(),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('damaged tree'), findsOneWidget);

      ProviderScope.containerOf(tester.element(find.byType(BrowserPage))).read(showTrashProvider.notifier).toggle();
      await tester.pump();
      expect(find.text('damaged tree'), findsNothing, reason: 'the old error is gone');
      expect(
        find.descendant(of: find.byType(TreePane), matching: find.byType(CircularProgressIndicator)),
        findsOneWidget,
      );
      second.complete(const []);
      await tester.pumpAndSettle();
      expect(find.text('The container is empty.'), findsOneWidget);
    });
  });

  testWidgets('expand all shows a failed read in a snackbar', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          openerProvider.overrideWithValue(
            (source) async => OpenedContainer(AmqhoraIsolate.inline(buildExampleInMemory()), source),
          ),
          allFolderIdsProvider.overrideWith((ref) => Future.error(AmqhoraException(AmqhoraErrorCode.locked, 'locked'))),
        ],
        child: const AmqhoraBrowserApp(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Tree options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Expand all'));
    await tester.pumpAndSettle();
    expect(find.text('LOCKED: locked'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
