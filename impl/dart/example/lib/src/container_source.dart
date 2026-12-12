import 'dart:io';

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
/// (which also reaches iCloud, Google Drive and other providers). It is
/// opened read-only.
final class LocalFile extends ContainerSource {
  const LocalFile(this.path);

  final String path;

  @override
  String get label => path.split(Platform.pathSeparator).last;

  @override
  bool operator ==(Object other) => other is LocalFile && other.path == path;

  @override
  int get hashCode => path.hashCode;
}

/// A picked file the platform hands over as content only (no path), as with
/// some document providers; of at most [maxDownloadBytes], like a download.
final class PickedContent extends ContainerSource {
  const PickedContent(this.name, this.length, this.openRead);

  final String name;

  /// The size the platform reports, checked before reading.
  final Future<int> Function() length;

  /// Reads the content; its errors are those of opening the source.
  final Stream<List<int>> Function() openRead;

  @override
  String get label => name;
}

/// A container downloaded from a URL, of at most [maxDownloadBytes].
final class Download extends ContainerSource {
  const Download(this.url);

  final Uri url;

  @override
  String get label => url.pathSegments.where((s) => s.isNotEmpty).lastOrNull ?? url.host;

  @override
  bool operator ==(Object other) => other is Download && other.url == url;

  @override
  int get hashCode => url.hashCode;
}

/// Larger downloads and picked files without a path are refused.
const maxDownloadBytes = 512 * 1024 * 1024;

/// An open container and what to clean up when it is closed.
final class OpenedContainer {
  OpenedContainer(this.container, this.source, {this.temporaryDirectory});

  /// The container, on an isolate of its own.
  final AmqhoraIsolate container;
  final ContainerSource source;

  /// A copy of the container that is deleted on [close]; `null` when the
  /// container is the user's own file.
  final Directory? temporaryDirectory;

  /// Closes the container, then deletes the copy, also if closing failed.
  /// A failure to delete the copy is thrown only if closing succeeded.
  Future<void> close() async {
    try {
      await container.close();
    } catch (_) {
      await _deleteQuietly(temporaryDirectory);
      rethrow;
    }
    await temporaryDirectory?.delete(recursive: true);
  }
}

/// Opens the container of [source] read-only, on an isolate of its own: the
/// browser never writes to a container. SQLite needs a file, so the bundled
/// asset, picked content and downloads are copied to a temporary directory
/// first.
///
/// Files from elsewhere are opened without `requireLimits`: the SQLite that
/// `package:sqlite3` bundles by default cannot bound the length of values
/// (it hides `sqlite3_limit`), so requiring the limits would refuse every
/// file. The details pane shows "Value limits" instead, and the size cap of
/// [maxDownloadBytes] bounds what a hostile file can hold.
Future<OpenedContainer> openSource(ContainerSource source) async {
  switch (source) {
    case BundledExample():
      final bytes = await rootBundle.load(BundledExample.asset);
      final content = bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes);
      return _openCopy(source, (file) => file.writeAsBytes(content, flush: true));
    case LocalFile(:final path):
      return OpenedContainer(await AmqhoraIsolate.open(path, readOnly: true), source);
    case PickedContent(:final name, :final length, :final openRead):
      FileSystemException tooLarge() => FileSystemException(_tooLargeMessage, name);
      if (await length() > maxDownloadBytes) throw tooLarge();
      return _openCopy(source, (file) => _saveCapped(openRead(), file, tooLarge));
    case Download(:final url):
      return _openCopy(source, (file) => _download(url, file));
  }
}

final _tooLargeMessage = 'The file is larger than ${maxDownloadBytes ~/ (1024 * 1024)} MiB';

/// Saves [url] to [file], refusing more than [maxDownloadBytes].
Future<void> _download(Uri url, File file) async {
  final client = HttpClient();
  try {
    final response = await (await client.getUrl(url)).close();
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('The server answered ${response.statusCode}', uri: url);
    }
    HttpException tooLarge() => HttpException(_tooLargeMessage, uri: url);
    if (response.contentLength > maxDownloadBytes) throw tooLarge();
    await _saveCapped(response, file, tooLarge);
  } finally {
    client.close(force: true);
  }
}

/// Saves [content] to [file], throwing [tooLarge] once it is more than
/// [maxDownloadBytes].
Future<void> _saveCapped(Stream<List<int>> content, File file, Exception Function() tooLarge) async {
  final sink = file.openWrite();
  try {
    var received = 0;
    await for (final chunk in content) {
      received += chunk.length;
      if (received > maxDownloadBytes) throw tooLarge();
      sink.add(chunk);
    }
    await sink.flush();
  } finally {
    await sink.close();
  }
}

Future<OpenedContainer> _openCopy(ContainerSource source, Future<void> Function(File file) save) async {
  final dir = await Directory.systemTemp.createTemp('amqhora_browser');
  try {
    final file = File('${dir.path}${Platform.pathSeparator}container.amqhora');
    await save(file);
    return OpenedContainer(await AmqhoraIsolate.open(file.path, readOnly: true), source, temporaryDirectory: dir);
  } catch (_) {
    await _deleteQuietly(dir);
    rethrow;
  }
}

/// Deletes [dir], ignoring a failure: it must not hide the error being thrown.
Future<void> _deleteQuietly(Directory? dir) async {
  try {
    await dir?.delete(recursive: true);
  } on FileSystemException {
    // the copy stays in the temporary directory
  }
}
