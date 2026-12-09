import 'dart:io';

/// Deletes an SQLite database file this library created, with the journal
/// and WAL files SQLite may have left next to it.
void deleteDatabaseFiles(String path) {
  for (final leftover in [File(path), File('$path-journal'), File('$path-wal'), File('$path-shm')]) {
    if (leftover.existsSync()) leftover.deleteSync();
  }
}
