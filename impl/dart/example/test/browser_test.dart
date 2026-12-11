import 'package:amqhora/amqhora.dart';
import 'package:amqhora_example/main.dart';
import 'package:amqhora_example/src/container_source.dart';
import 'package:amqhora_example/src/example_content.dart';
import 'package:amqhora_example/src/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'example_container.dart';

/// The app with the example container in memory instead of the asset.
Widget app({Future<OpenedContainer> Function(ContainerSource)? opener}) => ProviderScope(
  overrides: [
    openerProvider.overrideWithValue(opener ?? (source) async => OpenedContainer(buildExampleInMemory(), source)),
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

  testWidgets('a file that is not a container is explained, with a way back', (tester) async {
    var opens = 0;
    await tester.pumpWidget(
      app(
        opener: (source) async {
          if (++opens == 1) throw AmqhoraException(AmqhoraErrorCode.notAContainer, 'Wrong application ID 0');
          return OpenedContainer(buildExampleInMemory(), source);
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
        return OpenedContainer(buildExampleInMemory(), source);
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
}
