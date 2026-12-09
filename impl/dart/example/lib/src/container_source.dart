import 'dart:io';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:flutter/services.dart' show rootBundle;

/// Where the browser's container comes from.
sealed class ContainerSource {
  const ContainerSource();

  /// What the app bar shows.
  String get label;
}

/// The container bundled with the app (`assets/example.amqhora`).
final class BundledExample extends ContainerSource {
  const BundledExample();

  static const asset = 'assets/example.amqhora';

  @override
  String get label => 'example.amqhora (bundled)';

  @override
  bool operator ==(Object other) => other is BundledExample;

  @override
  int get hashCode => 0;
}

/// A container file on this device, picked with the system file picker
/// (which also reaches iCloud, Google Drive and other providers).
final class LocalFile extends ContainerSource {
  const LocalFile(this.path);

  final String path;

  @override
  String get label => path.split(Platform.pathSeparator).last;
}

/// A picked file the platform hands over as bytes only (no path), as with
/// some document providers.
final class PickedBytes extends ContainerSource {
  const PickedBytes(this.name, this.bytes);

  final String name;
  final List<int> bytes;

  @override
  String get label => name;
}

/// A container downloaded from a URL.
final class Download extends ContainerSource {
  const Download(this.url);

  final Uri url;

  @override
  String get label => url.pathSegments.where((s) => s.isNotEmpty).lastOrNull ?? url.host;
}

/// An open container and what to clean up when it is closed.
final class OpenedContainer {
  OpenedContainer(this.container, this.source, {this.temporaryDirectory});

  final AmqhoraContainer container;
  final ContainerSource source;

  /// A copy of the container that is deleted on [close]; `null` when the
  /// container is the user's own file.
  final Directory? temporaryDirectory;

  void close() {
    container.close();
    temporaryDirectory?.deleteSync(recursive: true);
  }
}

/// Opens the container of [source]. SQLite needs a file, so the bundled asset
/// and downloads are copied to a temporary directory first. The browser never
/// writes to a container.
Future<OpenedContainer> openSource(ContainerSource source) async {
  switch (source) {
    case BundledExample():
      final bytes = await rootBundle.load(BundledExample.asset);
      return _openCopy(source, bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes));
    case LocalFile(:final path):
      return OpenedContainer(openContainer(path), source);
    case PickedBytes(:final bytes):
      return _openCopy(source, bytes);
    case Download(:final url):
      final client = HttpClient();
      try {
        final response = await (await client.getUrl(url)).close();
        if (response.statusCode != HttpStatus.ok) {
          throw HttpException('The server answered ${response.statusCode}', uri: url);
        }
        final bytes = await response.fold(BytesBuilder(copy: false), (b, chunk) => b..add(chunk));
        return await _openCopy(source, bytes.takeBytes());
      } finally {
        client.close();
      }
  }
}

Future<OpenedContainer> _openCopy(ContainerSource source, List<int> bytes) async {
  final dir = await Directory.systemTemp.createTemp('amqhora_browser');
  try {
    final file = File('${dir.path}${Platform.pathSeparator}container.amqhora');
    await file.writeAsBytes(bytes, flush: true);
    return OpenedContainer(openContainer(file.path), source, temporaryDirectory: dir);
  } catch (_) {
    await dir.delete(recursive: true);
    rethrow;
  }
}
