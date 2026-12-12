import 'container.dart' show AmqhoraContainer;
import 'node_id.dart';

/// What the format records about a container (the `meta` table), read-only.
final class ContainerInfo {
  const ContainerInfo({
    required this.containerId,
    required this.formatVersion,
    required this.minReaderVersion,
    required this.createdAt,
    required this.createdBy,
    required this.chunkSize,
    this.documentType,
    required this.limitsEnforced,
  });

  /// Identity of this container; copies of it share it.
  final NodeId containerId;

  /// Specification version the container was written for, e.g. `1.0`.
  final String formatVersion;

  /// Oldest specification version a reader needs to open the container.
  final String minReaderVersion;

  /// When the container was created, in Unix milliseconds (UTC), as stored.
  final int createdAt;

  /// The app or library that created the container, e.g. `ExampleApp 2.3.0`.
  final String createdBy;

  /// The size in bytes of the chunks new content is split into.
  final int chunkSize;

  /// Which kind of app document this is, e.g.
  /// `application/vnd.example.project`, if the app set it.
  final String? documentType;

  /// Whether this connection bounds the length of values and SQL statements
  /// (rule R10). Not part of the file: it is `false` where the SQLite library
  /// lacks `sqlite3_limit`, such as the precompiled one `package:sqlite3`
  /// bundles by default, and a damaged or hostile file can then make SQLite
  /// allocate up to its built-in limit of 1 GB per value. Open files you do
  /// not trust with `requireLimits` ([AmqhoraContainer.open]).
  final bool limitsEnforced;

  @override
  String toString() => 'ContainerInfo($containerId, ${documentType ?? 'no document type'})';
}
