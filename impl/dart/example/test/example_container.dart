import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:amqhora_example/src/example_content.dart';
import 'package:sqlite3/sqlite3.dart';

/// The example container, built in memory exactly like the bundled asset.
AmqhoraContainer buildExampleInMemory() {
  final clock = ExampleClock();
  final container = createContainerOnDatabaseForTesting(
    sqlite3.openInMemory(),
    clock: clock,
    ids: exampleIds(clock),
    createdBy: exampleCreatedBy,
    documentType: exampleDocumentType,
    ownsDatabase: true,
  );
  fillExampleContainer(container);
  return container;
}
