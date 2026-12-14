import 'dart:ffi';

import 'package:sqlite3/common.dart';
import 'package:sqlite3/sqlite3.dart' show Database;

/// The longest value SQLite may hold or return on a container's connection
/// (rule R10): a sealed chunk of the largest size and much more.
const maxValueBytes = 256 << 20;

/// The longest SQL statement, also of the stored schema (rule R10).
const maxSqlBytes = 1 << 20;

const _dbconfigEnableQpsg = 1007;
const _dbconfigDefensive = 1010;
const _dbconfigTrustedSchema = 1017;
const _limitLength = 0;
const _limitSqlLength = 1;

/// `sqlite3_limit` from the SQLite library `package:sqlite3` loads: the
/// package binds no function for it, so it is looked up in the same native
/// asset. Its default, precompiled library hides the symbol (it exports only
/// what the package binds); SQLite from the system (`source: system` in the
/// app's hook options) has it.
@Native<Int Function(Pointer<Void>, Int, Int)>(
  symbol: 'sqlite3_limit',
  assetId: 'package:sqlite3/src/ffi/libsqlite3.g.dart',
)
external int _sqlite3Limit(Pointer<Void> db, int id, int newValue);

/// Whether the loaded SQLite library exports `sqlite3_limit`; known after
/// the first call.
bool? _hasLimit;

/// `sqlite3_limit(db, id, value)`, or `null` without the function.
int? _limit(Database db, int id, int value) {
  if (_hasLimit == false) return null;
  try {
    final old = _sqlite3Limit(db.handle.cast(), id, value);
    _hasLimit = true;
    return old;
  } on ArgumentError {
    _hasLimit = false; // the symbol could not be resolved
    return null;
  }
}

/// Rule R10 on [db]: defensive (the schema cannot be written directly, nor
/// the file damaged through SQL), no trusted schema, and, where the SQLite
/// library allows it, bounded lengths of values and SQL. SQLite keeps none
/// of this in the file. Returns whether the lengths are bounded: not if the
/// SQLite library lacks `sqlite3_limit`.
///
/// Also plans that do not depend on the values bound (QPSG): without it,
/// SQLite compiles some cached statements again for every new value once
/// they were compiled again for any reason, such as a schema change.
bool makeDefensive(CommonDatabase db) {
  db.config.setIntConfig(_dbconfigEnableQpsg, 1);
  db.config.setIntConfig(_dbconfigDefensive, 1);
  db.config.setIntConfig(_dbconfigTrustedSchema, 0);
  if (db is! Database) return false;
  return _limit(db, _limitLength, maxValueBytes) != null && _limit(db, _limitSqlLength, maxSqlBytes) != null;
}

/// The current value of a length limit of [db], for tests: `length` or
/// `sql_length`; `null` if SQLite cannot tell.
int? connectionLimit(CommonDatabase db, String name) => db is Database
    ? _limit(db, switch (name) {
        'length' => _limitLength,
        'sql_length' => _limitSqlLength,
        _ => throw ArgumentError.value(name, 'name'),
      }, -1)
    : null;
