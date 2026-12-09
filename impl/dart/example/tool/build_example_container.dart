/// Writes `assets/example.amqhora`, the container the app shows at start.
///
///     dart run tool/build_example_container.dart
///
/// The result is deterministic (fixed clock and IDs); `test/asset_test.dart`
/// fails if the asset no longer matches what this script would write.
library;

import 'dart:io';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora_example/src/example_content.dart';

void main() {
  const path = 'assets/example.amqhora';
  if (File(path).existsSync()) File(path).deleteSync();
  final clock = ExampleClock();
  final container = createContainer(
    path,
    clock: clock,
    ids: exampleIds(clock),
    createdBy: exampleCreatedBy,
    documentType: exampleDocumentType,
  );
  try {
    fillExampleContainer(container);
  } finally {
    container.close();
  }
  stdout.writeln('Wrote $path (${File(path).lengthSync()} bytes)');
}
