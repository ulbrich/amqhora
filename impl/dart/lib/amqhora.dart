/// Read and write Amqhora containers.
///
/// This library works on any SQLite database object of `package:sqlite3`, so
/// it does not depend on native-only APIs. To open or create container files
/// by path, import `package:amqhora/native.dart`.
library;

export 'src/container.dart'
    show AmqhoraContainer, applicationId, defaultChunkSize, formatVersion, maxChunkSize, packageVersion;
export 'src/container_info.dart';
export 'src/errors.dart';
export 'src/node.dart';
export 'src/node_id.dart';
export 'src/schema.dart' show schemaVersion;
export 'src/sources.dart';
export 'src/validation.dart' show isValidMediaType, isValidName;
export 'src/version.dart';
