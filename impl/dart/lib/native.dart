/// Create and open Amqhora container files by path (mobile, desktop and
/// command line).
library;

import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import 'amqhora.dart';

export 'amqhora.dart';

/// Creates a new container file. Fails if [path] exists. If creating fails,
/// nothing is left behind.
///
/// See [AmqhoraContainer.create] for the parameters.
AmqhoraContainer createContainer(
  String path, {
  Clock clock = const SystemClock(),
  IdSource? ids,
  String? createdBy,
  String? documentType,
  int chunkSize = defaultChunkSize,
}) {
  RangeError.checkValueInInterval(chunkSize, 1, maxChunkSize, 'chunkSize');
  final file = File(path);
  try {
    file.createSync(exclusive: true); // fails if the file exists, also in a race
  } on PathExistsException {
    throw FileSystemException('The file exists', path);
  }
  Database? db;
  try {
    db = sqlite3.open(path);
    return AmqhoraContainer.create(
      db,
      clock: clock,
      ids: ids,
      createdBy: createdBy,
      documentType: documentType,
      chunkSize: chunkSize,
      ownsDatabase: true,
    );
  } catch (_) {
    db?.close();
    for (final leftover in [file, File('$path-journal'), File('$path-wal'), File('$path-shm')]) {
      if (leftover.existsSync()) leftover.deleteSync();
    }
    rethrow;
  }
}

/// Opens an existing container file.
AmqhoraContainer openContainer(String path, {Clock clock = const SystemClock(), IdSource? ids}) {
  if (!File(path).existsSync()) {
    throw FileSystemException('No such file', path);
  }
  final db = sqlite3.open(path, mode: OpenMode.readWrite);
  try {
    return AmqhoraContainer.open(db, clock: clock, ids: ids, ownsDatabase: true);
  } catch (_) {
    db.close();
    rethrow;
  }
}
