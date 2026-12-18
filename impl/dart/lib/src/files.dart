import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import 'container.dart';
import 'container_info.dart';
import 'database_files.dart';
import 'encryption.dart';
import 'errors.dart';
import 'sodium.dart';
import 'sources.dart';

/// Creates a new container file. Fails if [path] exists. If creating fails,
/// nothing is left behind.
///
/// See [AmqhoraContainer.create] for the parameters.
AmqhoraContainer createContainer(
  String path, {
  String? createdBy,
  String? documentType,
  int chunkSize = defaultChunkSize,
  Sodium? sodium,
  bool fullSync = false,
}) => createContainerForTesting(
  path,
  createdBy: createdBy,
  documentType: documentType,
  chunkSize: chunkSize,
  sodium: sodium,
  fullSync: fullSync,
);

/// [createContainer] with the clock, the ID source, the random source and
/// the Argon2id cost of new passwords fixed, for tests and benchmarks (see
/// `createContainerOnDatabaseForTesting`). Exported by
/// `package:amqhora/testing.dart` only.
AmqhoraContainer createContainerForTesting(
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
  bool fullSync = false,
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
    return createContainerOnDatabaseForTesting(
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
      fullSync: fullSync,
    );
  } catch (_) {
    db?.close();
    deleteDatabaseFiles(path);
    rethrow;
  }
}

/// Opens an existing container file. A directory is `NOT_A_CONTAINER`.
///
/// With [readOnly], the file is opened for reading only (SQLite's
/// `SQLITE_OPEN_READONLY`, and `PRAGMA query_only` on). Every operation
/// that writes throws a `SqliteException` (`SQLITE_READONLY`) as it begins
/// its write transaction, so before any of its checks: a mistake in the
/// call is no [AmqhoraException] here. Besides the changes of nodes,
/// versions and metadata, that covers `search.query` (it builds and
/// refreshes its index, `cache_search`), `maintenance.repair`,
/// `collectGarbage` and `compact`; a streamed write fails before it reads
/// its stream. Reading, `maintenance.check`, and
/// `encryption.unlock` and `lock` work: the data key is held in memory
/// only. [AmqhoraContainer.openAppDatabase] gives a read-only database too,
/// and a [StateError] with `wal: true`. The database file itself is never
/// written. If it is in WAL mode, SQLite still creates its `-wal` and
/// `-shm` files next to it if they are missing, and leaves them; closing
/// does not switch the file back to `journal_mode = DELETE` (rule R6),
/// which would be a write. [requireLimits] refuses to open the
/// file where SQLite cannot bound the length of values
/// ([ContainerInfo.limitsEnforced]); use it for files from elsewhere. See
/// [AmqhoraContainer.open] for the other parameters.
AmqhoraContainer openContainer(
  String path, {
  Sodium? sodium,
  bool readOnly = false,
  bool requireLimits = false,
  bool fullSync = false,
}) =>
    openContainerForTesting(path, sodium: sodium, readOnly: readOnly, requireLimits: requireLimits, fullSync: fullSync);

/// [openContainer] with the clock, the ID source, the random source and the
/// Argon2id cost of new passwords fixed, for tests and benchmarks (see
/// `createContainerOnDatabaseForTesting`). Exported by
/// `package:amqhora/testing.dart` only.
AmqhoraContainer openContainerForTesting(
  String path, {
  Clock clock = const SystemClock(),
  IdSource? ids,
  Sodium? sodium,
  RandomSource? random,
  int argon2MemoryKiB = defaultArgon2MemoryKiB,
  int argon2Passes = defaultArgon2Passes,
  bool readOnly = false,
  bool requireLimits = false,
  bool fullSync = false,
}) {
  final type = FileSystemEntity.typeSync(path);
  if (type == FileSystemEntityType.notFound) throw FileSystemException('No such file', path);
  // SQLite cannot open it; like any other file that is not a container
  if (type == FileSystemEntityType.directory) {
    throw AmqhoraException(AmqhoraErrorCode.notAContainer, '$path is a directory');
  }
  final db = sqlite3.open(path, mode: readOnly ? OpenMode.readOnly : OpenMode.readWrite);
  try {
    // also query_only: streamed writes then fail before they read the stream
    if (readOnly) db.execute('PRAGMA query_only = ON');
    return openContainerOnDatabaseForTesting(
      db,
      clock: clock,
      ids: ids,
      ownsDatabase: true,
      sodium: sodium,
      random: random,
      argon2MemoryKiB: argon2MemoryKiB,
      argon2Passes: argon2Passes,
      requireLimits: requireLimits,
      fullSync: fullSync,
    );
  } catch (_) {
    db.close();
    rethrow;
  }
}
