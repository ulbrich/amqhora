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

  @override
  String toString() => 'ContainerInfo($containerId, ${documentType ?? 'no document type'})';
}
