import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import 'container.dart';
import 'database_files.dart';
import 'encryption.dart';
import 'sodium.dart';
import 'sources.dart';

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
  Sodium? sodium,
  RandomSource? random,
  int argon2MemoryKiB = defaultArgon2MemoryKiB,
  int argon2Passes = defaultArgon2Passes,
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
      sodium: sodium,
      random: random,
      argon2MemoryKiB: argon2MemoryKiB,
      argon2Passes: argon2Passes,
    );
  } catch (_) {
    db?.close();
    deleteDatabaseFiles(path);
    rethrow;
  }
}

/// Opens an existing container file.
AmqhoraContainer openContainer(
  String path, {
  Clock clock = const SystemClock(),
  IdSource? ids,
  Sodium? sodium,
  RandomSource? random,
  int argon2MemoryKiB = defaultArgon2MemoryKiB,
  int argon2Passes = defaultArgon2Passes,
}) {
  if (!File(path).existsSync()) {
    throw FileSystemException('No such file', path);
  }
  final db = sqlite3.open(path, mode: OpenMode.readWrite);
  try {
    return AmqhoraContainer.open(
      db,
      clock: clock,
      ids: ids,
      ownsDatabase: true,
      sodium: sodium,
      random: random,
      argon2MemoryKiB: argon2MemoryKiB,
      argon2Passes: argon2Passes,
    );
  } catch (_) {
    db.close();
    rethrow;
  }
}
