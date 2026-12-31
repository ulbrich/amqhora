import 'dart:convert';
import 'dart:io';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:meta/meta.dart' show visibleForTesting;
import 'package:sqlite3/common.dart';
import 'package:sqlite3/sqlite3.dart' show Database, OpenMode, sqlite3;

import 'chains.dart';
import 'connection.dart';
import 'container_info.dart';
import 'database_files.dart';
import 'encryption.dart';
import 'modified.dart';
import 'sodium.dart';
import 'errors.dart';
import 'hashing.dart';
import 'node.dart';
import 'node_id.dart';
import 'preview.dart';
import 'safe_files.dart';
import 'schema.dart';
import 'schema_objects.dart';
import 'signature.dart';
import 'sources.dart';
import 'text.dart';
import 'validation.dart';
import 'version.dart';
import 'zip.dart';

part 'maintenance.dart';
part 'streaming.dart';
part 'copy.dart';
part 'sealing.dart';
part 'exchange.dart';
part 'merge.dart';
part 'groups.dart';
part 'metadata.dart';
part 'rows.dart';
part 'values.dart';

/// `PRAGMA application_id` of every container: `AMQ1`.
const applicationId = 0x414D5131;

/// The specification version this library implements (`meta.format_version`).
const formatVersion = '1.0';

/// The version of this package, written to `meta.created_by` by default.
const packageVersion = '0.1.0-dev.1';

/// The default size of the chunks content is stored in: 4 MiB.
const defaultChunkSize = 4 * 1024 * 1024;

/// The largest allowed chunk size: 64 MiB.
const maxChunkSize = 64 * 1024 * 1024;

/// [AmqhoraContainer.create] with the clock, the ID source, the random
/// source and the Argon2id cost of new passwords fixed, for tests and
/// benchmarks: with them fixed, the same steps give the same bytes. New
/// passwords cost [argon2MemoryKiB] KiB (8 to 1,048,576) and [argon2Passes]
/// passes (1 to 16); lower them only in tests, the cost is stored with each
/// password. Exported by `package:amqhora/testing.dart` only.
AmqhoraContainer createContainerOnDatabaseForTesting(
  CommonDatabase db, {
  Clock clock = const SystemClock(),
  IdSource? ids,
  String? createdBy,
  String? documentType,
  int chunkSize = defaultChunkSize,
  bool ownsDatabase = false,
  Sodium? sodium,
  RandomSource? random,
  int argon2MemoryKiB = defaultArgon2MemoryKiB,
  int argon2Passes = defaultArgon2Passes,
  bool fullSync = false,
}) => AmqhoraContainer._createContainer(
  db,
  clock: clock,
  ids: ids,
  createdBy: createdBy,
  documentType: documentType,
  chunkSize: chunkSize,
  ownsDatabase: ownsDatabase,
  sodium: sodium,
  random: random,
  argon2MemoryKiB: argon2MemoryKiB,
  argon2Passes: argon2Passes,
  fullSync: fullSync,
);

/// [AmqhoraContainer.open] with the clock, the ID source, the random source
/// and the Argon2id cost of new passwords fixed, as
/// [createContainerOnDatabaseForTesting]. Exported by
/// `package:amqhora/testing.dart` only.
AmqhoraContainer openContainerOnDatabaseForTesting(
  CommonDatabase db, {
  Clock clock = const SystemClock(),
  IdSource? ids,
  bool ownsDatabase = false,
  Sodium? sodium,
  RandomSource? random,
  int argon2MemoryKiB = defaultArgon2MemoryKiB,
  int argon2Passes = defaultArgon2Passes,
  bool requireLimits = false,
  bool fullSync = false,
}) => AmqhoraContainer._openContainer(
  db,
  clock: clock,
  ids: ids,
  ownsDatabase: ownsDatabase,
  sodium: sodium,
  random: random,
  argon2MemoryKiB: argon2MemoryKiB,
  argon2Passes: argon2Passes,
  requireLimits: requireLimits,
  fullSync: fullSync,
);

/// The state of [container] in the canonical form of the conformance tests
/// (`conformance/README.md`), for tests and debugging. Exported by
/// `package:amqhora/testing.dart` only.
Map<String, Object?> dumpForTesting(AmqhoraContainer container) => container._dump();

/// An open Amqhora container.
///
/// Every operation runs in its own transaction (a savepoint if the caller has
/// one open) and either succeeds completely or fails and changes nothing. A
/// broken rule of the format throws an [AmqhoraException]; errors of SQLite
/// itself, such as a busy or full database, pass through as
/// `SqliteException`. An operation that would change nothing, such as
/// renaming a node to its own name, changes nothing: no timestamp and no
/// `changeCount` moves. The checks, and their order, follow the specification
/// (`spec/Amqhora/Tree.lean` and `Content.lean`).
///
/// The API is synchronous. Use it from one isolate at a time.
final class AmqhoraContainer {
  AmqhoraContainer._(
    this._database,
    this._clock,
    this._ids,
    this._ownsDatabase,
    this.info,
    this._sodiumOrNull,
    this._random,
    this._argon2MemoryKiB,
    this._argon2Passes,
  ) {
    // useNativeHashing is per isolate: this one may not be the one that
    // loaded [_sodiumOrNull]
    if (_sodiumOrNull case final sodium?) useSodiumForHashing(sodium);
  }

  final CommonDatabase _database;

  /// Set by [close]; every call afterwards fails.
  var _closed = false;

  /// The transaction of the write whose callback runs ([_runThen]); `null`
  /// otherwise. A refusal is recorded on it, and fails the write.
  AmqhoraWriteTransaction? _callbackTx;

  /// Set while the callback of a write runs inside its transaction
  /// ([_runThen]), unless it calls its [AmqhoraWriteTransaction].
  var _inCallback = false;

  /// The connection; [ContainerClosedException] after [close]. Every
  /// operation reaches the database through it.
  CommonDatabase get _db {
    _enter();
    return _database;
  }

  /// Fails after [close], and while a write's callback runs: an operation
  /// would nest in the write's transaction, and commit with it or not as the
  /// callback decides, so the callback uses the [AmqhoraWriteTransaction] it
  /// gets instead. The call is an [ArgumentError], which fails the write
  /// even if the callback catches it ([_refuseInCallback]).
  void _enter() {
    if (_closed) throw const ContainerClosedException();
    if (_inCallback) {
      _refuseInCallback(
        ArgumentError('A write\'s callback called its container; it uses the AmqhoraWriteTransaction it gets'),
      );
    }
  }

  /// Throws [error], a refusal of a write's callback: a statement the guard
  /// refuses, or a call of the container. The write's transaction records
  /// it unless a statement failed earlier, and the write fails with the
  /// first even if the callback catches it.
  Never _refuseInCallback(ArgumentError error) {
    final tx = _callbackTx;
    if (tx != null && tx._failed == null) tx._failed = (error, StackTrace.current);
    throw error;
  }

  /// Runs [body] of an [AmqhoraWriteTransaction] call inside a write's
  /// callback, which may reach the database.
  T _fromCallback<T>(T Function() body) {
    final was = _inCallback;
    _inCallback = false;
    try {
      return body();
    } finally {
      _inCallback = was;
    }
  }

  final Clock _clock;
  final IdSource _ids;
  final bool _ownsDatabase;
  final Sodium? _sodiumOrNull;
  final RandomSource _random;
  final int _argon2MemoryKiB;
  final int _argon2Passes;

  /// The data key; `null` while locked. Read it through [_key].
  DataKey? _keyHeld;

  /// The data key, `null` while locked. In a transaction it is checked once
  /// that its `key_id` is still in `encryption_keys` (SPECIFICATION 2.11):
  /// if another connection replaced it, the key is wiped and forgotten, and
  /// the operation fails with `LOCKED` where it needs the key.
  DataKey? get _key {
    final key = _keyHeld;
    if (key == null || _closed || _database.autocommit) return key;
    if (_transactionDepth > 0 && _keyCheckedIn == _transactionSerial) return key;
    if (!_flag('SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE key_id = ?)', [key.id])) {
      key.wipe();
      _keyHeld = null;
      return null;
    }
    _keyCheckedIn = _transactionSerial;
    return key;
  }

  /// Sets the data key, checked for the current transaction.
  set _key(DataKey? key) {
    _keyHeld = key;
    _keyCheckedIn = _transactionSerial;
  }

  /// How deep [_transaction] calls are nested, and how many outermost ones
  /// there were: a key checked in transaction [_keyCheckedIn] is not checked
  /// again in it.
  var _transactionDepth = 0, _transactionSerial = 0, _keyCheckedIn = -1;

  /// `PRAGMA data_version` when `cache_search` was last made or refreshed on
  /// this connection; `null` if the index is not trusted.
  int? _searchTrustedVersion;

  /// On a connection that refuses writes (`PRAGMA query_only`, as
  /// [openContainer] sets with `readOnly`), the temporary database that
  /// holds the search index in place of the file's `cache_search`; opened by
  /// the first search, closed with the container.
  Database? _searchIndex;

  /// `PRAGMA data_version` when [_searchIndex] was last brought up to date;
  /// `null` if it was not.
  int? _searchIndexVersion;

  /// What the format records about this container. It never changes.
  final ContainerInfo info;

  /// Turns an empty database into a new container.
  ///
  /// The container's own ID and every new node and version ID are UUIDv7,
  /// all times come from the system clock. [createdBy] names the app
  /// (default: `amqhora-dart <packageVersion>`). Content is stored in chunks of
  /// [chunkSize] bytes (1 byte to 64 MiB); an app may fix it for its file
  /// format. [documentType] says which kind of app document this is, e.g.
  /// `application/vnd.example.project`.
  ///
  /// Signatures and field encryption use [sodium] (by default
  /// [Sodium.instance], loaded on first use); random bytes come from a
  /// [SecureRandomSource], and new passwords cost [defaultArgon2MemoryKiB]
  /// and [defaultArgon2Passes]. Tests fix the clock, the sources and the
  /// cost with `createContainerOnDatabaseForTesting` of
  /// `package:amqhora/testing.dart`.
  ///
  /// With [fullSync], every commit reaches the disk itself on macOS and iOS
  /// (see [open]).
  ///
  /// With [ownsDatabase], [close] closes [db].
  static AmqhoraContainer create(
    CommonDatabase db, {
    String? createdBy,
    String? documentType,
    int chunkSize = defaultChunkSize,
    bool ownsDatabase = false,
    Sodium? sodium,
    bool fullSync = false,
  }) => createContainerOnDatabaseForTesting(
    db,
    createdBy: createdBy,
    documentType: documentType,
    chunkSize: chunkSize,
    ownsDatabase: ownsDatabase,
    sodium: sodium,
    fullSync: fullSync,
  );

  static AmqhoraContainer _createContainer(
    CommonDatabase db, {
    required Clock clock,
    required IdSource? ids,
    required String? createdBy,
    required String? documentType,
    required int chunkSize,
    required bool ownsDatabase,
    required Sodium? sodium,
    required RandomSource? random,
    required int argon2MemoryKiB,
    required int argon2Passes,
    required bool fullSync,
  }) {
    RangeError.checkValueInInterval(argon2MemoryKiB, 8, maxArgon2MemoryKiB, 'argon2MemoryKiB');
    RangeError.checkValueInInterval(argon2Passes, 1, maxArgon2Passes, 'argon2Passes');
    RangeError.checkValueInInterval(chunkSize, 1, maxChunkSize, 'chunkSize');
    if (createdBy != null && (utf8Length(createdBy) ?? maxCreatedByBytes + 1) > maxCreatedByBytes) {
      throw ArgumentError.value(createdBy, 'createdBy', 'Longer than $maxCreatedByBytes bytes or not valid Unicode');
    }
    if (documentType != null && !isValidMediaType(documentType)) {
      throw ArgumentError.value(documentType, 'documentType', 'Not a media type');
    }
    if (db.select('SELECT count(*) AS n FROM sqlite_schema').first['n'] != 0) {
      throw ArgumentError.value(db, 'db', 'A new container needs an empty database');
    }
    final idSource = ids ?? UuidV7Source(clock: clock);
    final createdAt = clock.now().millisecondsSinceEpoch;
    final containerId = idSource.next();
    final meta = {
      'format': 'amqhora',
      'format_version': formatVersion,
      'min_reader_version': formatVersion,
      'container_id': containerId.toString(),
      'created_at': '$createdAt',
      'created_by': createdBy ?? 'amqhora-dart $packageVersion',
      'chunk_size': '$chunkSize',
      'document_type': ?documentType,
    };
    final limits = _configure(db);
    if (fullSync) _setFullSync(db);
    // No effect inside a transaction, so before it; the schema repeats it. On
    // a database that was written to before (even if it is empty now) the
    // setting needs a VACUUM, which WAL mode does not allow.
    db.execute('PRAGMA auto_vacuum = INCREMENTAL');
    if (db.select('PRAGMA auto_vacuum').first.values.first != 2) db.execute('VACUUM');
    if (db.select('PRAGMA auto_vacuum').first.values.first != 2) {
      throw ArgumentError.value(db, 'db', 'Cannot turn on incremental auto-vacuum (WAL mode?)');
    }
    _inTransaction(db, db.execute, write: true, () {
      db.execute(schemaSql);
      for (final MapEntry(:key, :value) in meta.entries) {
        db.execute('INSERT INTO meta (key, value) VALUES (?, ?)', [key, value]);
      }
      db.execute(
        'INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) '
        'VALUES (?, NULL, ?, ?, ?, ?, ?)',
        [NodeId.root.bytes, NodeKind.root.value, '', createdAt, createdAt, createdAt],
      );
    });
    return AmqhoraContainer._(
      db,
      clock,
      idSource,
      ownsDatabase,
      _readInfo(meta, limitsEnforced: limits),
      sodium,
      random ?? SecureRandomSource(),
      argon2MemoryKiB,
      argon2Passes,
    );
  }

  /// Opens an existing container. Throws `NOT_A_CONTAINER` if [db] is not
  /// one (also if its schema has unknown triggers or views or lacks a part),
  /// `CORRUPT` if it is damaged, and `UNSUPPORTED_VERSION` if it needs a
  /// newer version of this library. With [ownsDatabase], [close] closes [db].
  ///
  /// With [requireLimits], it throws an [UnsupportedError] before reading
  /// anything if the SQLite library cannot bound the length of values and
  /// SQL statements (rule R10, [ContainerInfo.limitsEnforced]): use it for
  /// files from elsewhere.
  ///
  /// With [fullSync], every commit reaches the disk itself on macOS and iOS,
  /// not only the drive's cache (`PRAGMA fullfsync` and
  /// `checkpoint_fullfsync`): there a plain `fsync` leaves the data in the
  /// drive's cache, where a power failure loses it. A full sync takes
  /// milliseconds instead of microseconds. Other systems flush with every
  /// `fsync` already and ignore it. Default: off, as in SQLite.
  /// [openAppDatabase] gives its connections the same setting.
  ///
  /// New IDs are UUIDv7, times come from the system clock, random bytes from
  /// a [SecureRandomSource], and new passwords cost [defaultArgon2MemoryKiB]
  /// and [defaultArgon2Passes]. Tests fix them with
  /// `openContainerOnDatabaseForTesting` of `package:amqhora/testing.dart`.
  static AmqhoraContainer open(
    CommonDatabase db, {
    bool ownsDatabase = false,
    Sodium? sodium,
    bool requireLimits = false,
    bool fullSync = false,
  }) => openContainerOnDatabaseForTesting(
    db,
    ownsDatabase: ownsDatabase,
    sodium: sodium,
    requireLimits: requireLimits,
    fullSync: fullSync,
  );

  static AmqhoraContainer _openContainer(
    CommonDatabase db, {
    required Clock clock,
    required IdSource? ids,
    required bool ownsDatabase,
    required Sodium? sodium,
    required RandomSource? random,
    required int argon2MemoryKiB,
    required int argon2Passes,
    required bool requireLimits,
    required bool fullSync,
  }) {
    // the reader limits of R10: a password must open in every reader
    RangeError.checkValueInInterval(argon2MemoryKiB, 8, maxArgon2MemoryKiB, 'argon2MemoryKiB');
    RangeError.checkValueInInterval(argon2Passes, 1, maxArgon2Passes, 'argon2Passes');
    final limits = _configure(db);
    if (fullSync) _setFullSync(db);
    if (requireLimits && !limits) {
      throw UnsupportedError('This SQLite library cannot bound the length of values (sqlite3_limit, rule R10)');
    }
    final Map<String, String> meta;
    try {
      final appId = db.select('PRAGMA application_id').first.values.first as int;
      if (appId != applicationId) {
        _fail(AmqhoraErrorCode.notAContainer, 'Wrong application ID ${appId.toRadixString(16)}');
      }
      final version = db.userVersion;
      if (version > schemaVersion) {
        _fail(AmqhoraErrorCode.unsupportedVersion, 'Schema version $version is newer than $schemaVersion');
      }
      if (version != schemaVersion) _fail(AmqhoraErrorCode.notAContainer, 'Unknown schema version $version');
      _checkSchema(db);
      for (final check in _integrityChecks(db, 'quick_check')) {
        if (db.select(check).first.values.first != 'ok') {
          _fail(AmqhoraErrorCode.corrupt, '$check found damage');
        }
      }
      meta = {
        for (final row in selectExact(db, 'SELECT ${exactColumn('key')}, ${exactColumn('value')} FROM meta'))
          '${row['key']}': '${row['value']}',
      };
    } on FormatException catch (e) {
      // text in the schema or in meta that is not UTF-8 (R10): like any
      // other malformed meta value
      _fail(AmqhoraErrorCode.notAContainer, 'Stored text is not valid UTF-8: ${e.message}');
    } on SqliteException catch (e) {
      // SQLITE_NOTADB: not a database at all. Anything else (busy, I/O) is not
      // about the file and passes through.
      // SQLITE_CORRUPT: damaged.
      if (e.resultCode == 11) _fail(AmqhoraErrorCode.corrupt, e.message);
      if (e.resultCode != 26) rethrow;
      _fail(AmqhoraErrorCode.notAContainer, e.message);
    }
    final info = _readInfo(meta, limitsEnforced: limits);
    if (_compareVersions(info.minReaderVersion, formatVersion) > 0) {
      _fail(AmqhoraErrorCode.unsupportedVersion, 'The container needs a reader for version ${info.minReaderVersion}');
    }
    return AmqhoraContainer._(
      db,
      clock,
      ids ?? UuidV7Source(clock: clock),
      ownsDatabase,
      info,
      sodium,
      random ?? SecureRandomSource(),
      argon2MemoryKiB,
      argon2Passes,
    );
  }

  /// The objects of the canonical schema: name → (type, SQL as SQLite stores
  /// it, from `CREATE` to before the `;`).
  static final Map<String, (String, String)> _canonical = canonicalSchema(schemaSql);

  /// Rules R9 and R12 of the format (SPECIFICATION section 5): every object of the canonical
  /// schema is there and unchanged (comments and white space aside), but
  /// the [optimisationIndexes] may be missing, and every other object is an
  /// extension table `x_…` or a derived table `cache_…` (with the shadow
  /// tables of an FTS5 table such as `cache_search`, which share its
  /// prefix), or an index on one.
  static void _checkSchema(CommonDatabase db) {
    final found = <String, (String, String)>{};
    // exact names: a leading U+FEFF must not make a name look canonical
    final rows = selectExact(
      db,
      'SELECT ${exactColumn('type')}, ${exactColumn('name')}, ${exactColumn('tbl_name')}, ${exactColumn('sql')} '
      'FROM sqlite_schema',
    );
    for (final row in rows) {
      // a BLOB or a number where SQLite keeps text is damage (rule R10)
      final (type, name, table, sql) = switch ((row['type'], row['name'], row['tbl_name'], row['sql'])) {
        (final String type, final String name, final String table, final String? sql) => (type, name, table, sql),
        _ => _fail(AmqhoraErrorCode.notAContainer, 'The schema holds a value that is not text'),
      };
      if (_canonical.containsKey(name)) {
        if (found.containsKey(name)) _fail(AmqhoraErrorCode.notAContainer, 'Schema object $name appears twice');
        found[name] = (type, normalizeSql(sql ?? ''));
      } else if (sql == null && type == 'index' && _canonical.containsKey(table)) {
        // SQLite's own index for a UNIQUE or PRIMARY KEY constraint
      } else if (type == 'table' && sql != null && sqliteInternalTables[name] == normalizeSql(sql)) {
        // SQLite's own table for AUTOINCREMENT or ANALYZE
      } else if (!((type == 'table' || type == 'index') && isExtensionTable(table))) {
        _fail(AmqhoraErrorCode.notAContainer, 'Unknown $type $name');
      }
    }
    for (final MapEntry(key: name, value: expected) in _canonical.entries) {
      if (found[name] == null && optimisationIndexes.contains(name)) continue;
      if (found[name] != expected) _fail(AmqhoraErrorCode.notAContainer, 'Schema object $name is missing or changed');
    }
  }

  /// The statements that run [pragma] (`quick_check` or `integrity_check`)
  /// on [db]. The plain pragma would also run the integrity check of every
  /// virtual table, which is code of the table's module on data a file
  /// controls: FTS5 parses its shadow tables for it. So with a virtual table
  /// in the file (`cache_search`, or an app's `x_` table), every other table
  /// is checked on its own instead, the shadow tables included as plain
  /// tables; the virtual tables themselves are never read before
  /// `cache_search` is dropped and built again ([AmqhoraSearch]).
  static List<String> _integrityChecks(CommonDatabase db, String pragma) {
    const virtual = "sql LIKE 'create virtual%'";
    if (db.select("SELECT EXISTS (SELECT 1 FROM sqlite_schema WHERE type = 'table' AND $virtual)").first.values.first !=
        1) {
      return ['PRAGMA $pragma'];
    }
    return [
      'PRAGMA $pragma(sqlite_schema)',
      for (final row in db.select(
        "SELECT CAST(name AS BLOB) AS name FROM sqlite_schema WHERE type = 'table' AND NOT $virtual ORDER BY name",
      ))
        'PRAGMA $pragma("${decodeUtf8(row['name'] as Uint8List).replaceAll('"', '""')}")',
    ];
  }

  /// Checks and parses the `meta` table; anything missing or malformed means
  /// the database is not a container.
  static ContainerInfo _readInfo(Map<String, String> meta, {required bool limitsEnforced}) {
    Never broken(String key) => _fail(AmqhoraErrorCode.notAContainer, 'meta.$key is missing or malformed');
    String required(String key) => meta[key] ?? broken(key);
    if (meta['format'] != 'amqhora') broken('format');
    final versionPattern = RegExp(r'^[0-9]+(\.[0-9]+)*$');
    final version = required('format_version');
    final minReader = meta['min_reader_version'] ?? version;
    if (!versionPattern.hasMatch(version)) broken('format_version');
    if (!versionPattern.hasMatch(minReader)) broken('min_reader_version');
    // plain decimal digits only (int.tryParse would also take white space
    // and hex), as in every implementation
    final decimal = RegExp(r'^-?[0-9]+$');
    int number(String key) => decimal.hasMatch(required(key)) ? int.tryParse(meta[key]!) ?? broken(key) : broken(key);
    final chunkSize = number('chunk_size');
    final createdAt = number('created_at');
    // not abs(): that of the smallest integer is negative
    if (createdAt > 8640000000000000 || createdAt < -8640000000000000) broken('created_at');
    if (chunkSize < 1 || chunkSize > maxChunkSize) broken('chunk_size');
    return ContainerInfo(
      containerId: NodeId.tryParse(required('container_id')) ?? broken('container_id'),
      formatVersion: version,
      minReaderVersion: minReader,
      createdAt: _time(createdAt),
      createdBy: meta['created_by'] ?? '',
      chunkSize: chunkSize,
      documentType: meta['document_type'],
      limitsEnforced: limitsEnforced,
    );
  }

  /// Settings every connection needs; SQLite does not store them in the file.
  /// `foreign_keys` has no effect inside a transaction, so the caller must
  /// not have one open. Returns whether the lengths of values and SQL are
  /// bounded ([makeDefensive]).
  static bool _configure(CommonDatabase db) {
    if (!db.autocommit) {
      throw StateError('Create or open a container outside a transaction');
    }
    final limits = makeDefensive(db); // rule R10
    // SQLite's default, which this binding's build turns off: the statements
    // of a write's callback read a double-quoted string as Go, Rust and
    // Kotlin do
    db.config.doubleQuotedStringLiterals = true;
    db.execute('PRAGMA foreign_keys = ON');
    db.execute('PRAGMA trusted_schema = OFF');
    db.execute('PRAGMA secure_delete = ON');
    // Wait up to 5 s for another connection's write instead of failing at once.
    db.execute('PRAGMA busy_timeout = 5000');
    return limits;
  }

  /// Compares versions like `1.0` and `1.2`; both match `[0-9]+(\.[0-9]+)*`.
  /// Numbers of any length compare correctly.
  static int _compareVersions(String a, String b) {
    String number(List<String> parts, int i) => i < parts.length ? parts[i].replaceFirst(RegExp('^0+'), '') : '';
    final pa = a.split('.');
    final pb = b.split('.');
    for (var i = 0; i < pa.length || i < pb.length; i++) {
      final x = number(pa, i);
      final y = number(pb, i);
      final d = x.length != y.length ? x.length - y.length : x.compareTo(y);
      if (d != 0) return d;
    }
    return 0;
  }

  /// Wipes the data key, frees the statements the container keeps prepared,
  /// and closes the database if this container owns it. Every later call,
  /// also the second pass of a streamed write and a stream still reading,
  /// throws [ContainerClosedException], whether or not the container owns
  /// the database. Closing again does nothing.
  ///
  /// If the file is in WAL mode and this container owns the database, closing
  /// switches it back to `journal_mode = DELETE` (rule R6), unless another
  /// connection still has the file open: then it stays as it is, for the last
  /// one to close.
  void close() {
    if (_closed) return;
    _enter();
    _closed = true;
    _keyHeld?.wipe();
    _keyHeld = null;
    _clearStatements();
    _searchIndex?.close();
    _searchIndex = null;
    final file = _ownsDatabase && !_queryOnly(_database) ? _fileOf(_database) : null;
    if (_ownsDatabase) _database.close();
    if (file != null) _switchFromWal(file);
    closeForTesting?.call();
  }

  /// Opens a new database on this container's file, for the app's own tables
  /// (rule R12): `x_<vendor>_<name>`, with foreign keys to the core tables.
  /// The library runs no SQL on them; this database is the app's, with what
  /// every connection needs: foreign keys on (R3), `trusted_schema` off (R4)
  /// and a busy timeout of 5 s, as the library's, and its full sync
  /// (`fullSync` of [open]). It is read-only if the container is
  /// ([openContainer] with `readOnly`). Close it when done.
  ///
  /// It uses this library's SQLite (`package:sqlite3`), so both may work on
  /// the file at the same time in one process, from any isolate; a write
  /// waits for the other's. A file operation and the app's SQL on this
  /// database are two transactions: they cannot commit together; rows that
  /// must commit with a new version go through the `transaction` callback
  /// of [write] and its kin instead. A container in memory has no
  /// file to open ([StateError]). See the README, "Your own tables and SQL".
  ///
  /// With [wal], the file goes into WAL mode, so that readers and the one
  /// writer do not wait for each other, and the database opens the WAL at
  /// once. A connection that only switched holds no lock until its first
  /// read, so a container closing in between would see no other connection
  /// and switch the file back to `DELETE` (rule R6). Opened this way, the file
  /// stays in WAL mode until the last connection closes. A read-only
  /// container gives a [StateError].
  Database openAppDatabase({bool wal = false}) => openAppDatabaseAt(appDatabaseTarget(this), wal: wal);

  /// Runs [body] in one read transaction (a savepoint inside one of the
  /// caller's), so that every read in it sees the container as it was when
  /// it started, and returns its result: a consistent view across several
  /// calls, and one transaction instead of one per call.
  T readTransaction<T>(T Function() body) => _transaction(write: false, body);

  // ---------------------------------------------------------------------------
  // Groups of operations beyond the tree, content and versions

  /// The trash: soft-deleting, restoring and purging nodes and versions.
  AmqhoraTrash get trash => AmqhoraTrash._(this);

  /// The app's own container metadata.
  AmqhoraProperties get properties => AmqhoraProperties._(this);

  /// Key-value metadata of single folders and files.
  AmqhoraNodeProperties get nodeProperties => AmqhoraNodeProperties._(this);

  /// The register of the tables apps add to the container.
  AmqhoraExtensions get extensions => AmqhoraExtensions._(this);

  /// Full-text search over names, node properties and text content.
  AmqhoraSearch get search => AmqhoraSearch._(this);

  /// Preview images of nodes and of the container.
  AmqhoraPreviews get previews => AmqhoraPreviews._(this);

  /// Passwords and keys, locking and unlocking, sealing and replacing the
  /// data key.
  AmqhoraEncryption get encryption => AmqhoraEncryption._(this);

  /// Signing versions and the container, and checking signatures.
  AmqhoraSignatures get signatures => AmqhoraSignatures._(this);

  /// Checking, repairing and compacting the file, and clean copies.
  AmqhoraMaintenance get maintenance => AmqhoraMaintenance._(this);

  /// Exporting to and importing from folders, ZIP files and SQLite Archives.
  AmqhoraExchange get exchange => AmqhoraExchange._(this);

  /// Merges [other], another copy of this container, into this one, in one
  /// transaction, and returns the conflicts it fixed that changed this copy.
  /// [other] does not change. The result does not depend on which copy
  /// merges which: `a.merge(b)` leaves `a` as `b.merge(a)` leaves `b`, and
  /// merging again changes nothing and reports nothing. Only what differs is
  /// written.
  ///
  /// Fails, in this order, with `OTHER_CONTAINER` for another container,
  /// `CORRUPT` if the root of either copy is damaged (the node with the
  /// root's ID is missing, has a tombstone, is not of type root or has a
  /// parent), `WRONG_KEY` if the copies have different data keys, and
  /// `LOCKED` if they have keys and neither is unlocked. Afterwards this container is unlocked if either
  /// was. Taking the key of [other] that way needs to run outside a
  /// transaction of the caller ([StateError]): a rollback could not take it
  /// back.
  List<AmqhoraConflict> merge(AmqhoraContainer other) => _merge(other);

  // ---------------------------------------------------------------------------
  // App properties

  Map<String, String> get _properties => _transaction(write: false, () {
    return {
      for (final row in _exact('$_propertySelect ORDER BY key').map(_containerPropertyRow))
        row['key'] as String: row['value'] as String,
    };
  });

  String? _property(String key) => _transaction(
    write: false,
    () => _exact('$_propertySelect WHERE key = ?', [key]).map(_containerPropertyRow).firstOrNull?['value'] as String?,
  );

  static final _propertySelect = 'SELECT ${exactColumn('key')}, ${exactColumn('value')} FROM container_properties';

  void _setProperty(String key, String value) => _transaction(() {
    _checkSetProperty(key, value);
    _run('INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)', [key, value]);
  });

  /// Order: SPECIFICATION 3.3, `set_property`.
  static void _checkSetProperty(String key, String value) {
    _ensure(_validPropertyKey(key), AmqhoraErrorCode.invalidProperty, 'Invalid property key "$key"');
    _ensure(_validPropertyValue(value), AmqhoraErrorCode.invalidProperty, 'Invalid value for property "$key"');
  }

  /// Whether [key] is a valid property key: 1 to 255 bytes of UTF-8.
  static bool _validPropertyKey(String key) {
    final length = utf8Length(key);
    return length != null && length >= 1 && length <= maxPropertyKeyBytes;
  }

  /// Whether [value] is a valid property value: at most 64 KiB of UTF-8.
  static bool _validPropertyValue(String value) {
    final length = utf8Length(value);
    return length != null && length <= maxPropertyValueBytes;
  }

  // order: SPECIFICATION 3.3, `remove_property`: no checks, never fails
  void _removeProperty(String key) => _transaction(() => _run('DELETE FROM container_properties WHERE key = ?', [key]));

  // ---------------------------------------------------------------------------
  // Reading the tree

  /// The root folder.
  AmqhoraNode get root => node(NodeId.root);

  /// The node with this ID, also if it is in the trash. Throws `NOT_FOUND`
  /// for an unknown ID.
  AmqhoraNode node(NodeId id) => _transaction(write: false, () => _existing(id));

  /// The node with this ID, also if it is in the trash, or `null`.
  AmqhoraNode? _nodeOrNull(NodeId id) => _transaction(write: false, () {
    final row = _exact('$_nodeSelect WHERE id = ?', [id.bytes]).firstOrNull;
    return row == null ? null : _nodeFromRow(row);
  });

  /// A node's role: what it means to the app, such as `main-document` (the
  /// column `nodes.role`, which the format copies but does not interpret);
  /// `null` if it has none. Throws `NOT_FOUND` for an unknown ID and
  /// `CORRUPT` for a role that is not UTF-8. [AmqhoraNode] does not carry the
  /// role, so that a damaged role never stops the node from being read.
  String? role(NodeId id) => _transaction(write: false, () {
    _existing(id);
    return _select('SELECT role FROM nodes WHERE id = ?', [id.bytes]).first['role'] as String?;
  });

  /// The nodes directly inside [parent], sorted by name (byte order; sealed
  /// names read as empty while locked). Soft-deleted nodes only with
  /// [includeDeleted]. Throws `NOT_FOUND` for an unknown [parent].
  List<AmqhoraNode> children(NodeId parent, {bool includeDeleted = false}) => _transaction(write: false, () {
    _existing(parent);
    // each name encoded once, not in every comparison
    final found = [
      for (final row in _exact('$_nodeSelect WHERE parent_id = ? ${includeDeleted ? '' : 'AND deleted_at IS NULL'}', [
        parent.bytes,
      ]))
        _nodeFromRow(row),
    ].map((n) => (key: utf8.encode(n.name), node: n)).toList();
    found.sort((a, b) {
      final byName = _compareBytes(a.key, b.key);
      return byName != 0 ? byName : a.node.id.compareTo(b.node.id);
    });
    return [for (final f in found) f.node];
  });

  /// [AmqhoraTrash.contains]: `NOT_FOUND` for an unknown ID.
  bool _trashContains(NodeId id) => _transaction(write: false, () {
    _existing(id);
    return _isInTrash(id);
  });

  bool _isInTrash(NodeId id) => _transaction(
    write: false,
    () => _flag(
      'WITH RECURSIVE up(id) AS ('
      '  SELECT ?'
      '  UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL'
      ') SELECT EXISTS (SELECT 1 FROM up JOIN nodes n ON n.id = up.id WHERE n.deleted_at IS NOT NULL)',
      [id.bytes],
    ),
  );

  /// The node at a `/`-separated path from the root, e.g. `Docs/readme.md`.
  /// Only nodes outside the trash are found. The empty path is the root;
  /// empty parts are skipped. Throws `NOT_FOUND` if there is no such node,
  /// and `LOCKED` if it could be one with a sealed name.
  AmqhoraNode nodeAt(String path) => _transaction(write: false, () {
    var current = root;
    for (final name in path.split('/').where((part) => part.isNotEmpty)) {
      final row = _exact(
        '$_nodeSelect WHERE parent_id = ? AND deleted_at IS NULL '
        "AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?)",
        [current.id.bytes, name, _nameMac(name)],
      ).firstOrNull;
      if (row == null) {
        if (_key == null &&
            _flag(
              "SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND typeof(name) = 'blob')",
              [current.id.bytes],
            )) {
          _fail(AmqhoraErrorCode.locked, 'The container is locked');
        }
        _fail(AmqhoraErrorCode.notFound, 'No node of that name in ${current.id}');
      }
      current = _nodeFromRow(row);
    }
    return current;
  });

  /// The `/`-separated path of a node from the root, e.g. `Docs/readme.md`;
  /// empty for the root. Throws `NOT_FOUND` for an unknown ID, and `LOCKED`
  /// for a path with a sealed name while locked.
  String pathOf(NodeId id) => _transaction(write: false, () {
    final names = <String>[];
    for (var n = _existing(id); !n.isRoot && names.length <= maxDepth; n = _existing(n.parent!)) {
      if (n.isNameSealed && _key == null) _fail(AmqhoraErrorCode.locked, 'The path has a sealed name');
      names.add(n.name);
    }
    return names.reversed.join('/');
  });

  // ---------------------------------------------------------------------------
  // Changing the tree
  //
  // Every operation that changes the container has the same shape: a check
  // function `_check…` that only reads and runs the checks in the order of
  // SPECIFICATION 3.3, one per line, each naming its error code, and returns
  // what the writes need (`null`: nothing changes); then an apply function
  // `_apply…` that only writes, draws random bytes and seals. The operation
  // runs both in one write transaction.

  /// Creates a folder in the folder [into] (the root by default) and
  /// returns its ID. With [sealedName], its name is sealed, now and after
  /// every rename; that needs the container unlocked (`NOT_ENCRYPTED` without
  /// any key, `LOCKED`).
  NodeId createFolder(String name, {NodeId? into, bool sealedName = false}) =>
      _create(NodeKind.folder, into ?? NodeId.root, name, sealedName);

  /// Creates a file in the folder [into] (the root by default) and returns
  /// its ID. [sealedName] as for [createFolder].
  ///
  /// Without [content] the file is empty: it has no version until [write]
  /// adds one, and the options of a version ([mediaType], [comment],
  /// [author], [sealing], [transaction]) are an [ArgumentError]. With
  /// [content], the file and its first version are made in one transaction,
  /// as by this call without content and [write], with their checks in that
  /// order: if either fails, nothing changes, so no empty file is left
  /// behind. The version's options are those of [write]; a new file has no
  /// current version, so [mediaType] defaults to `application/octet-stream`
  /// and [Sealing.likeCurrent] writes plain content. The first version is the
  /// file's head. [createFileFrom] takes the content from a stream.
  NodeId createFile(
    String name, {
    NodeId? into,
    bool sealedName = false,
    List<int>? content,
    String? mediaType,
    String? comment,
    String? author,
    Sealing sealing = Sealing.likeCurrent,
    void Function(AmqhoraWriteTransaction tx)? transaction,
  }) {
    final folder = into ?? NodeId.root;
    if (content == null) {
      if (mediaType != null || comment != null || author != null || sealing != Sealing.likeCurrent) {
        throw ArgumentError('A file created without content has no version to take the options of one');
      }
      if (transaction != null) {
        throw ArgumentError.value(transaction, 'transaction', 'A file created without content has no version');
      }
      return _create(NodeKind.file, folder, name, sealedName);
    }
    final bytes = _bytesOf(content);
    final id = _ids.next();
    final vid = _ids.next();
    final now = _now();
    _transaction(() {
      final plan = _checkCreateFileWithContent(id, folder, name, sealedName, vid, mediaType, comment, author, sealing);
      _applyCreate(NodeKind.file, id, folder, name, sealedName, now);
      _applyWrite(
        plan,
        vid,
        now,
        bytes.length,
        (sealed) => sealed ? hmacSha256(_key!.content, bytes) : sha256Of(bytes),
        () => _chunksOf(bytes),
        comment: comment,
        author: author,
      );
      if (transaction != null) _runThen(now, id, vid, transaction);
    });
    return id;
  }

  NodeId _create(NodeKind kind, NodeId parent, String name, bool sealed) {
    final id = _ids.next();
    final now = _now();
    _transaction(() {
      _checkCreate(id, parent, name, sealed);
      _applyCreate(kind, id, parent, name, sealed, now);
    });
    return id;
  }

  /// Order: SPECIFICATION 3.3, `create_folder` and `create_file`.
  void _checkCreate(NodeId id, NodeId parent, String name, bool sealed) {
    _ensure(!_idUsed(id), AmqhoraErrorCode.idTaken, 'ID $id is in use');
    _ensure(!_idBuried(id), AmqhoraErrorCode.hardDeleted, 'ID $id was hard-deleted');
    _checkNameLookup(parent, name, sealed, except: id);
    _ensure(!_nameTaken(parent, name, _nameMac(name), id), AmqhoraErrorCode.nameTaken, 'The name exists in $parent');
    _ensure(_depth(parent) + 1 <= maxDepth, AmqhoraErrorCode.nestedTooDeep, 'More than $maxDepth levels deep');
  }

  /// The checks of `create_file` between its new ID and its name check
  /// (`name.free`), in that order: those that decide whether [name] can be
  /// looked up in [parent] for a node whose name is sealed if [sealed], as
  /// comparing a plain name with a sealed one needs the key. [except]: the
  /// node itself, if it exists.
  void _checkNameLookup(NodeId parent, String name, bool sealed, {NodeId? except}) {
    _ensure(isValidName(name), AmqhoraErrorCode.invalidName, _invalidName(name));
    final p = _need(_nodeOrNull(parent), AmqhoraErrorCode.notFound, 'No parent $parent');
    _ensure(!p.isFile, AmqhoraErrorCode.notAFolder, 'Node $parent is a file');
    _ensure(!_isInTrash(parent), AmqhoraErrorCode.inTrash, 'The parent is in the trash');
    final needsKey = sealed || _otherKindOfName(parent, sealed, except: except ?? NodeId.root);
    _ensure(!needsKey || _hasKey, AmqhoraErrorCode.notEncrypted, _noKeys);
    _ensure(!needsKey || _key != null, AmqhoraErrorCode.locked, _locked);
  }

  void _applyCreate(NodeKind kind, NodeId id, NodeId parent, String name, bool sealed, int now) {
    final (value, mac) = _storedName(id, name, sealed);
    // the schema requires 0 for folders
    final keep = kind == NodeKind.file ? defaultKeepCopies : 0;
    _run(
      'INSERT INTO nodes (id, parent_id, type, name, name_mac, keep_copies, created_at, updated_at, changed_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [id.bytes, parent.bytes, kind.value, value, mac, keep, now, now, now],
    );
  }

  /// Renames a node. A soft-deleted node may take a name that is in use.
  void rename(NodeId id, String name) {
    final now = _now();
    _transaction(() {
      final n = _checkRename(id, name);
      if (n != null) _applyRename(n, name, now);
    });
  }

  /// Order: SPECIFICATION 3.3, `rename`. The node, or `null` if the name
  /// stays.
  AmqhoraNode? _checkRename(NodeId id, String name) {
    final n = _need(_nodeOrNull(id), AmqhoraErrorCode.notFound, 'No node $id');
    _ensure(!n.isRoot, AmqhoraErrorCode.isRoot, 'The root has no name');
    _ensure(isValidName(name), AmqhoraErrorCode.invalidName, _invalidName(name));
    // a sealed name is sealed again
    final needsKey = n.isNameSealed || (!n.isDeleted && _otherKindOfName(n.parent!, n.isNameSealed, except: id));
    _ensure(!needsKey || _hasKey, AmqhoraErrorCode.notEncrypted, _noKeys);
    _ensure(!needsKey || _key != null, AmqhoraErrorCode.locked, _locked);
    _ensure(
      n.isDeleted || !_nameTaken(n.parent!, name, _nameMac(name), id),
      AmqhoraErrorCode.nameTaken,
      'The name exists in ${n.parent}',
    );
    return n.name == name ? null : n;
  }

  void _applyRename(AmqhoraNode n, String name, int now) {
    final (value, mac) = _storedName(n.id, name, n.isNameSealed);
    _modify(n.id, {'name': value, 'name_mac': mac, 'changed_at': now});
  }

  /// Moves a node into the folder [into], which must not be in the trash.
  ///
  /// With [newName], the node also takes that name, in one change (one
  /// `changedAt`, one `changeCount`). Its checks are those of [move] with the
  /// name checks of [rename] after the folder's lookup; `NAME_TAKEN` is about
  /// [newName] in [into]. Staying in the same folder is a [rename], which a
  /// folder in the trash allows; a sealed name needs the container unlocked,
  /// also to keep it (a new name is sealed again).
  void move(NodeId id, {required NodeId into, String? newName}) {
    final now = _now();
    _transaction(() {
      if (newName == null) {
        final n = _checkMove(id, into);
        if (n != null) _modify(id, {'parent_id': into.bytes, 'changed_at': now});
      } else {
        final plan = _checkMoveAs(id, into, newName);
        if (plan != null) _applyMoveAs(plan, into, newName, now);
      }
    });
  }

  /// Order: SPECIFICATION 3.3, `move`. The node, or `null` if it stays.
  AmqhoraNode? _checkMove(NodeId id, NodeId into) {
    final n = _need(_nodeOrNull(id), AmqhoraErrorCode.notFound, 'No node $id');
    _ensure(!n.isRoot, AmqhoraErrorCode.isRoot, 'The root cannot be moved');
    final p = _need(_nodeOrNull(into), AmqhoraErrorCode.notFound, 'No folder $into');
    _ensure(!p.isFile, AmqhoraErrorCode.notAFolder, 'Node $into is a file');
    _ensure(!_isAncestorOrSelf(id, of: into), AmqhoraErrorCode.cycle, 'A folder cannot move into itself');
    _ensure(!_isInTrash(into), AmqhoraErrorCode.inTrash, 'The target folder is in the trash');
    // the node's own name, compared with those in the target
    final needsKey = !n.isDeleted && _otherKindOfName(into, n.isNameSealed, except: id);
    _ensure(!needsKey || _hasKey, AmqhoraErrorCode.notEncrypted, _noKeys);
    _ensure(!needsKey || _key != null, AmqhoraErrorCode.locked, _locked);
    final (plain, mac) = _ownName(n);
    _ensure(
      n.isDeleted || !_nameTaken(into, plain, mac, id),
      AmqhoraErrorCode.nameTaken,
      'The name of $id exists in $into',
    );
    _ensure(
      _depth(into) + 1 + _height(id) <= maxDepth,
      AmqhoraErrorCode.nestedTooDeep,
      'The moved nodes would be more than $maxDepth levels deep',
    );
    return n.parent == into ? null : n;
  }

  /// Order: SPECIFICATION 3.3, `move_as`. The node and whether it stays in
  /// its folder, or `null` if nothing changes.
  ({AmqhoraNode node, bool stays})? _checkMoveAs(NodeId id, NodeId into, String name) {
    final n = _need(_nodeOrNull(id), AmqhoraErrorCode.notFound, 'No node $id');
    _ensure(!n.isRoot, AmqhoraErrorCode.isRoot, 'The root cannot be moved');
    final p = _need(_nodeOrNull(into), AmqhoraErrorCode.notFound, 'No folder $into');
    _ensure(!p.isFile, AmqhoraErrorCode.notAFolder, 'Node $into is a file');
    _ensure(isValidName(name), AmqhoraErrorCode.invalidName, _invalidName(name));
    _ensure(!_isAncestorOrSelf(id, of: into), AmqhoraErrorCode.cycle, 'A folder cannot move into itself');
    final stays = n.parent == into;
    _ensure(stays || !_isInTrash(into), AmqhoraErrorCode.inTrash, 'The target folder is in the trash');
    // a sealed name is sealed again
    final needsKey = n.isNameSealed || (!n.isDeleted && _otherKindOfName(into, n.isNameSealed, except: id));
    _ensure(!needsKey || _hasKey, AmqhoraErrorCode.notEncrypted, _noKeys);
    _ensure(!needsKey || _key != null, AmqhoraErrorCode.locked, _locked);
    _ensure(
      n.isDeleted || !_nameTaken(into, name, _nameMac(name), id),
      AmqhoraErrorCode.nameTaken,
      'The name exists in $into',
    );
    _ensure(
      _depth(into) + 1 + _height(id) <= maxDepth,
      AmqhoraErrorCode.nestedTooDeep,
      'The moved nodes would be more than $maxDepth levels deep',
    );
    return stays && n.name == name ? null : (node: n, stays: stays);
  }

  void _applyMoveAs(({AmqhoraNode node, bool stays}) plan, NodeId into, String name, int now) {
    final (:node, :stays) = plan;
    // the same name keeps its stored form: a sealed one is not sealed anew
    if (node.name == name) return _modify(node.id, {'parent_id': into.bytes, 'changed_at': now});
    final (value, mac) = _storedName(node.id, name, node.isNameSealed);
    // the trigger nodes_parent_update runs whenever parent_id is set, also
    // to the same folder, and refuses one in the trash
    _modify(node.id, {if (!stays) 'parent_id': into.bytes, 'name': value, 'name_mac': mac, 'changed_at': now});
  }

  /// Copies a file or a folder with everything in it into the folder [into],
  /// as [newName] or under its own name, and returns the copy's ID.
  ///
  /// A copy is new: new IDs and no history. A file's copy has one version,
  /// "1", with the content and media type of the current version and no
  /// comment or author; a file without content stays without. Flags,
  /// `keepCopies`, app node properties, sealed names and previews are copied;
  /// older versions, soft-deleted nodes and signatures are not. Sealed names
  /// and previews are sealed again for their copies, which needs the key.
  NodeId copy(NodeId id, {required NodeId into, String? newName}) => _copy(id, into: into, newName: newName);

  void _softDelete(NodeId id) {
    final now = _now();
    _transaction(() {
      _checkSoftDelete(id);
      _modify(id, {'deleted_at': now, 'changed_at': now});
    });
  }

  /// Order: SPECIFICATION 3.3, `soft_delete`.
  void _checkSoftDelete(NodeId id) {
    final n = _need(_nodeOrNull(id), AmqhoraErrorCode.notFound, 'No node $id');
    _ensure(!n.isRoot, AmqhoraErrorCode.isRoot, 'The root cannot be deleted');
    _ensure(!n.isDeleted, AmqhoraErrorCode.inTrash, 'Already in the trash');
    _ensure(
      !_subtreeHasNonDeletable(id),
      AmqhoraErrorCode.notDeletable,
      'The node or something inside it is not deletable',
    );
  }

  void _restore(NodeId id, {String? newName}) {
    final now = _now();
    _transaction(() {
      final n = _checkRestore(id, newName);
      if (newName == null) {
        _modify(id, {'deleted_at': null, 'changed_at': now});
      } else {
        final (value, mac) = _storedName(id, newName, n.isNameSealed);
        _modify(id, {'name': value, 'name_mac': mac, 'deleted_at': null, 'changed_at': now});
      }
    });
  }

  /// Order: SPECIFICATION 3.3, `restore`.
  AmqhoraNode _checkRestore(NodeId id, String? newName) {
    final n = _need(_nodeOrNull(id), AmqhoraErrorCode.notFound, 'No node $id');
    _ensure(!n.isRoot, AmqhoraErrorCode.isRoot, 'The root is never in the trash');
    _ensure(n.isDeleted, AmqhoraErrorCode.notInTrash, 'Not soft-deleted');
    // the stored name is valid; a sealed one reads as empty while locked
    _ensure(newName == null || isValidName(newName), AmqhoraErrorCode.invalidName, _invalidName(newName ?? ''));
    // a new name of a sealed node is sealed
    final needsKey = (newName != null && n.isNameSealed) || _otherKindOfName(n.parent!, n.isNameSealed, except: id);
    _ensure(!needsKey || _hasKey, AmqhoraErrorCode.notEncrypted, _noKeys);
    _ensure(!needsKey || _key != null, AmqhoraErrorCode.locked, _locked);
    final (plain, mac) = newName == null ? _ownName(n) : (newName, _nameMac(newName));
    _ensure(!_nameTaken(n.parent!, plain, mac, id), AmqhoraErrorCode.nameTaken, 'The name exists in ${n.parent}');
    return n;
  }

  void _purge(NodeId id) {
    _transaction(() {
      _checkPurge(id);
      _run('DELETE FROM nodes WHERE id = ?', [id.bytes]);
    });
  }

  /// Order: SPECIFICATION 3.3, `purge`.
  void _checkPurge(NodeId id) {
    final n = _need(_nodeOrNull(id), AmqhoraErrorCode.notFound, 'No node $id');
    _ensure(!n.isRoot, AmqhoraErrorCode.isRoot, 'The root cannot be deleted');
    _ensure(
      !_subtreeHasNonDeletable(id),
      AmqhoraErrorCode.notDeletable,
      'The node or something inside it is not deletable',
    );
  }

  /// Protects a node against deletion, also through a folder above it, or
  /// lifts the protection.
  void setDeletable(NodeId id, {required bool deletable}) {
    final now = _now();
    _transaction(() {
      if (_checkSetDeletable(id, deletable)) _modify(id, {'is_deletable': deletable ? 1 : 0, 'changed_at': now});
    });
  }

  /// Order: SPECIFICATION 3.3, `set_deletable`. Whether the flag changes.
  bool _checkSetDeletable(NodeId id, bool deletable) {
    final n = _need(_nodeOrNull(id), AmqhoraErrorCode.notFound, 'No node $id');
    _ensure(!n.isRoot, AmqhoraErrorCode.isRoot, 'The root has no flags');
    return n.isDeletable != deletable;
  }

  /// Makes a file's content read-only or writable again. Renaming and moving
  /// stay possible. Folders have no content: `NOT_A_FILE`.
  void setWritable(NodeId id, {required bool writable}) {
    final now = _now();
    _transaction(() {
      if (_checkSetWritable(id, writable)) _modify(id, {'is_writable': writable ? 1 : 0, 'changed_at': now});
    });
  }

  /// Order: SPECIFICATION 3.3, `set_writable`. Whether the flag changes.
  bool _checkSetWritable(NodeId id, bool writable) {
    final n = _need(_nodeOrNull(id), AmqhoraErrorCode.notFound, 'No node $id');
    _ensure(!n.isRoot, AmqhoraErrorCode.isRoot, 'The root has no flags');
    _ensure(n.isFile, AmqhoraErrorCode.notAFile, 'Node $id is not a file');
    return n.isWritable != writable;
  }

  // ---------------------------------------------------------------------------
  // Content and versions

  /// Writes new content: a new version on top of the file's current one, which
  /// becomes the current one. Returns the new version's ID. [writeFrom]
  /// takes the content from a stream.
  ///
  /// [mediaType] is e.g. `text/plain; charset=utf-8`; by default the media
  /// type of the file's current version, or `application/octet-stream` for a
  /// file without content. An empty [comment] or [author] counts as none.
  ///
  /// [sealing] says whether content, comment and author are sealed, and
  /// with them the file's previews: by default like the file's current
  /// version ([Sealing.likeCurrent]), so writing over sealed content needs
  /// the key; [Sealing.plain] unseals. A sealed version needs the container
  /// unlocked (`NOT_ENCRYPTED` without any key, `LOCKED`).
  ///
  /// [transaction] runs in the transaction that makes the version, after it:
  /// what it writes through its [AmqhoraWriteTransaction] (rows of the app's
  /// own tables, the file's [setKeepCopies]) commits with the version, or
  /// neither does. [AmqhoraWriteTransaction.file] and
  /// [AmqhoraWriteTransaction.version] name the file and the new version. An
  /// exception of [transaction] rolls everything back and comes through as
  /// it is. It must be synchronous (an [ArgumentError] otherwise, which rolls
  /// back too), and must not call this container. Such a call, and a
  /// statement [AmqhoraWriteTransaction.execute] refuses, is an
  /// [ArgumentError] that fails the whole write even if [transaction]
  /// catches it. It returns nothing; a value it computes reaches the caller
  /// through a variable it captures.
  ///
  /// Use [transaction] for what belongs to a version, such as an app's index
  /// row: an app database ([openAppDatabase]) commits on its own, so a
  /// failure between the two would leave one without the other.
  VersionId write(
    NodeId file,
    List<int> content, {
    String? mediaType,
    String? comment,
    String? author,
    Sealing sealing = Sealing.likeCurrent,
    void Function(AmqhoraWriteTransaction tx)? transaction,
  }) {
    final bytes = _bytesOf(content);
    return _writeVersion(
      file,
      bytes.length,
      (sealed) => sealed ? hmacSha256(_key!.content, bytes) : sha256Of(bytes),
      () => _chunksOf(bytes),
      mediaType: mediaType,
      comment: comment,
      author: author,
      sealing: sealing,
      transaction: transaction,
    );
  }

  /// [content] as a [Uint8List], copied only if it is another list.
  static Uint8List _bytesOf(List<int> content) => content is Uint8List ? content : Uint8List.fromList(content);

  /// Order: SPECIFICATION 3.3, `create_file_with_content`: every check of
  /// `create_file`, then those of `write` on the new file, which exists, is
  /// a writable file outside the trash and gets the version string `1`.
  /// What [_checkWrite] returns for it.
  _WritePlan _checkCreateFileWithContent(
    NodeId id,
    NodeId parent,
    String name,
    bool sealedName,
    VersionId vid,
    String? mediaType,
    String? comment,
    String? author,
    Sealing sealing, {
    Uint8List? stagedWith,
  }) {
    _checkCreate(id, parent, name, sealedName);
    // a new file has no current version
    final sealed = _resolve(sealing, false);
    _ensure(vid != id && !_idUsed(vid), AmqhoraErrorCode.idTaken, 'ID $vid is in use');
    _ensure(!_idBuried(vid), AmqhoraErrorCode.hardDeleted, 'ID $vid was hard-deleted');
    _ensure(_validMediaType(mediaType), AmqhoraErrorCode.invalidMediaType, 'Invalid media type "$mediaType"');
    _ensure(_validNotes(comment, author), AmqhoraErrorCode.invalidText, _invalidNotes);
    _ensure(!sealed || _hasKey, AmqhoraErrorCode.notEncrypted, _noKeys);
    _ensure(!sealed || _key != null, AmqhoraErrorCode.locked, _locked);
    _ensure(
      stagedWith == null || _sameBytes(_key!.id, stagedWith),
      AmqhoraErrorCode.locked,
      'The data key changed while the content was staged',
    );
    return (file: id, head: null, label: '1', sealed: sealed, mediaType: mediaType ?? _defaultMediaType);
  }

  /// The media type of a version written without one to a file without
  /// content.
  static const _defaultMediaType = 'application/octet-stream';

  /// Whether a media type given for a new version is valid; none is (the
  /// default is).
  static bool _validMediaType(String? mediaType) => mediaType == null || isValidMediaType(mediaType);

  /// [content] in chunks of `info.chunkSize` bytes.
  Iterable<Uint8List> _chunksOf(Uint8List content) sync* {
    for (var offset = 0; offset < content.length; offset += info.chunkSize) {
      final end = offset + info.chunkSize < content.length ? offset + info.chunkSize : content.length;
      yield Uint8List.sublistView(content, offset, end);
    }
  }

  /// [write] for content of [size] bytes in [chunks] of `info.chunkSize`,
  /// with the [hash] of the plain content (keyed if sealed).
  VersionId _writeVersion(
    NodeId file,
    int size,
    Uint8List Function(bool sealed) hash,
    Iterable<Uint8List> Function() chunks, {
    required String? mediaType,
    required String? comment,
    required String? author,
    required Sealing sealing,
    void Function(AmqhoraWriteTransaction tx)? transaction,
  }) {
    final vid = _ids.next();
    final now = _now();
    _transaction(() {
      final plan = _checkWrite(file, vid, mediaType, comment, author, sealing);
      _applyWrite(plan, vid, now, size, hash, chunks, comment: comment, author: author);
      if (transaction != null) _runThen(now, file, vid, transaction);
    });
    return vid;
  }

  /// Order: SPECIFICATION 3.3, `write`. The file, its head, the new
  /// version's string, whether it is sealed and its media type: [mediaType],
  /// or by default that of the file's current version. With [stagedWith],
  /// the ID of the data key sealed content was staged with ([writeFrom]):
  /// `LOCKED` if the container now holds another one.
  _WritePlan _checkWrite(
    NodeId file,
    VersionId vid,
    String? mediaType,
    String? comment,
    String? author,
    Sealing sealing, {
    Uint8List? stagedWith,
  }) {
    _ensure(!_idUsed(vid), AmqhoraErrorCode.idTaken, 'ID $vid is in use');
    _ensure(!_idBuried(vid), AmqhoraErrorCode.hardDeleted, 'ID $vid was hard-deleted');
    _ensure(_validMediaType(mediaType), AmqhoraErrorCode.invalidMediaType, 'Invalid media type "$mediaType"');
    _ensure(_validNotes(comment, author), AmqhoraErrorCode.invalidText, _invalidNotes);
    final n = _need(_nodeOrNull(file), AmqhoraErrorCode.notFound, 'No node $file');
    _ensure(n.isFile, AmqhoraErrorCode.notAFile, 'Node $file is not a file');
    _ensure(!_isInTrash(file), AmqhoraErrorCode.inTrash, 'The file is in the trash');
    _ensure(n.isWritable, AmqhoraErrorCode.notWritable, 'File $file is read-only');
    final sealed = _resolve(sealing, _headSealed(n));
    _ensure(!sealed || _hasKey, AmqhoraErrorCode.notEncrypted, _noKeys);
    _ensure(!sealed || _key != null, AmqhoraErrorCode.locked, _locked);
    _ensure(
      stagedWith == null || _sameBytes(_key!.id, stagedWith),
      AmqhoraErrorCode.locked,
      'The data key changed while the content was staged',
    );
    final label = _nextLabelOf(n);
    _ensure(label.length <= maxVersionBytes, AmqhoraErrorCode.versionTooLong, _versionTooLong);
    return (file: file, head: n.head, label: label, sealed: sealed, mediaType: mediaType ?? _headMediaType(n));
  }

  /// The media type of the current version of the file [n], the default of
  /// a new version; `application/octet-stream` for a file without content.
  String _headMediaType(AmqhoraNode n) {
    final head = n.head;
    final v = head == null ? null : _versionOrNull(head);
    return v?.mediaType ?? _defaultMediaType;
  }

  /// Whether the current version of the file [n] is sealed; `false` for a
  /// file without content.
  bool _headSealed(AmqhoraNode n) {
    final head = n.head;
    return head != null &&
        _flag(
          'SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash '
          'WHERE v.id = ? AND b.encryption IS NOT NULL)',
          [head.bytes],
        );
  }

  /// Stores the content and the new version [vid] of [_checkWrite]'s [plan],
  /// and prunes.
  void _applyWrite(
    _WritePlan plan,
    VersionId vid,
    int now,
    int size,
    Uint8List Function(bool sealed) hash,
    Iterable<Uint8List> Function() chunks, {
    required String? comment,
    required String? author,
  }) {
    final h = hash(plan.sealed);
    _storeBlob(h, size, chunks(), plan.sealed);
    _addVersion(plan, vid, h, plan.mediaType, comment, author, now);
    _prune(plan.file);
  }

  /// Makes the older [version] of [file] the current one; the next [write]
  /// starts a branch from it. A version in the trash cannot become the
  /// current one (`IN_TRASH`).
  void setHead(NodeId file, VersionId version) {
    final now = _now();
    _transaction(() {
      if (_checkSetHead(file, version)) _modify(file, {'head_version_id': version.bytes, 'updated_at': now});
    });
  }

  /// Order: SPECIFICATION 3.3, `set_head`. Whether the head changes.
  bool _checkSetHead(NodeId file, VersionId version) {
    final n = _need(_nodeOrNull(file), AmqhoraErrorCode.notFound, 'No node $file');
    _ensure(n.isFile, AmqhoraErrorCode.notAFile, 'Node $file is not a file');
    final v = _need(_versionOfFile(n, version), AmqhoraErrorCode.notFound, 'No version $version of $file');
    _ensure(!_isInTrash(file), AmqhoraErrorCode.inTrash, 'The file is in the trash');
    _ensure(n.isWritable, AmqhoraErrorCode.notWritable, 'File $file is read-only');
    _ensure(!v.isDeleted, AmqhoraErrorCode.inTrash, 'Version $version is in the trash');
    return n.head != version;
  }

  /// Writes the content and media type of the old [version] of [file] again,
  /// as a new version on top of the current one. Returns the new version's
  /// ID. [version] may be in the trash.
  ///
  /// With [Sealing.likeCurrent], the default, the copy is sealed if the
  /// current or the old version is; [sealing] chooses otherwise. Reading a
  /// sealed version and sealing the copy need the container unlocked. A copy
  /// in the other form than the old version's stores its content again,
  /// plain or sealed.
  VersionId revert(
    NodeId file,
    VersionId version, {
    String? comment,
    String? author,
    Sealing sealing = Sealing.likeCurrent,
  }) {
    final vid = _ids.next();
    final now = _now();
    _transaction(() {
      final (plan, old) = _checkRevert(file, version, vid, comment, author, sealing);
      if (plan.sealed == old.isSealed) {
        _addVersion(plan, vid, _hexToBytes(old.hash), old.mediaType, comment, author, now);
        _prune(file);
      } else {
        // the content in the other form: stored again, as write stores it
        final content = _readBlob(old);
        _applyWrite(
          plan,
          vid,
          now,
          content.length,
          (sealed) => sealed ? hmacSha256(_key!.content, content) : sha256Of(content),
          () => _chunksOf(content),
          comment: comment,
          author: author,
        );
      }
    });
    return vid;
  }

  /// Order: SPECIFICATION 3.3, `revert`. What [_checkWrite] returns, and the
  /// old version.
  (_WritePlan, AmqhoraVersion) _checkRevert(
    NodeId file,
    VersionId version,
    VersionId vid,
    String? comment,
    String? author,
    Sealing sealing,
  ) {
    _ensure(!_idUsed(vid), AmqhoraErrorCode.idTaken, 'ID $vid is in use');
    _ensure(!_idBuried(vid), AmqhoraErrorCode.hardDeleted, 'ID $vid was hard-deleted');
    _ensure(_validNotes(comment, author), AmqhoraErrorCode.invalidText, _invalidNotes);
    final n = _need(_nodeOrNull(file), AmqhoraErrorCode.notFound, 'No node $file');
    _ensure(n.isFile, AmqhoraErrorCode.notAFile, 'Node $file is not a file');
    final old = _need(_versionOfFile(n, version), AmqhoraErrorCode.notFound, 'No version $version of $file');
    _ensure(!_isInTrash(file), AmqhoraErrorCode.inTrash, 'The file is in the trash');
    _ensure(n.isWritable, AmqhoraErrorCode.notWritable, 'File $file is read-only');
    final sealed = _resolve(sealing, _headSealed(n) || old.isSealed);
    final needsKey = old.isSealed || sealed;
    _ensure(!needsKey || _hasKey, AmqhoraErrorCode.notEncrypted, _noKeys);
    _ensure(!needsKey || _key != null, AmqhoraErrorCode.locked, _locked);
    final label = _nextLabelOf(n);
    _ensure(label.length <= maxVersionBytes, AmqhoraErrorCode.versionTooLong, _versionTooLong);
    return ((file: file, head: n.head, label: label, sealed: sealed, mediaType: old.mediaType), old);
  }

  /// The content of a file's current version, or of [version]; `null` if the
  /// file has no content yet.
  Uint8List? read(NodeId file, {VersionId? version}) => _transaction(write: false, () {
    final n = _file(file);
    final id = version ?? n.head;
    return id == null ? null : _readBlob(_versionOf(n, id));
  });

  /// The content of a file's current version, or of [version], from byte
  /// [start] up to [end] (default: the end), one chunk at a time. A file
  /// without content gives an empty stream. Reading everything checks the
  /// content's hash at the end (`CORRUPT`); sealed chunks are checked one by
  /// one. Like [read], it throws `LOCKED` for sealed content while locked.
  ///
  /// The chunks are read one by one between events, not in one transaction.
  /// If the content goes while the stream runs ([AmqhoraEncryption.seal],
  /// [AmqhoraEncryption.rekeyWithPassword], [AmqhoraMaintenance.collectGarbage]
  /// after a change), the stream ends with a [ContentChangedException]; read
  /// again to get what is there now. This holds also for a rekey by another
  /// connection, which seals the content again under another hash and takes
  /// the data key this one holds with it. If only the data key goes while a
  /// stream of sealed content runs ([AmqhoraEncryption.lock]), the stream
  /// ends with `LOCKED`; unlock and read again.
  Stream<Uint8List> openRead(NodeId file, {VersionId? version, int start = 0, int? end}) =>
      _openRead(file, version: version, start: start, end: end);

  /// The content of [openRead] through a synchronous reader, for a caller
  /// that pulls: [AmqhoraContentReader.nextChunk] hands over each chunk as
  /// it was read, [AmqhoraContentReader.readInto] copies into a buffer.
  /// The checks, errors and the hash check at the end are those of
  /// [openRead]; a start or end outside the content is a [RangeError] here,
  /// and `LOCKED` and the like come at once. Each chunk is read in a read
  /// transaction of its own, so other operations can run between reads.
  ///
  /// [AmqhoraContentReader.takeCheck] moves the hash check to the caller,
  /// which can then hash elsewhere while it sends the content.
  AmqhoraContentReader openReader(NodeId file, {VersionId? version, int start = 0, int? end}) =>
      _openReader(file, version: version, start: start, end: end);

  /// [write] with content from a stream: chunk by chunk, so it never has to
  /// fit in memory. The options are those of [write]. Until the version is
  /// made the content waits in a temporary table of this connection; sealed
  /// content is staged sealed with a throw-away key of this stream, since
  /// temporary tables can reach the disk.
  ///
  /// The new version's ID and time are taken when the call starts. Every
  /// check of [write] runs before the first byte is read, in its order, and
  /// all of them again when the version is made at the end, which may find
  /// what changed meanwhile. Whether the content is sealed is decided by the
  /// first run of the checks: with [Sealing.likeCurrent], like the version
  /// that is current then. Without [mediaType], the version gets the media
  /// type of the version that is current when it is made. If the stream fails, its error comes through as it is, and
  /// nothing changes. Sealed content fails with `LOCKED` if the container was
  /// locked at the end or holds another data key than at the start. On a
  /// connection that refuses writes (`PRAGMA query_only`, as [openContainer]
  /// sets with `readOnly`) the `SqliteException` comes before the stream is
  /// read. [transaction] runs as for [write], in the transaction that makes
  /// the version at the end.
  Future<VersionId> writeFrom(
    NodeId file,
    Stream<List<int>> content, {
    String? mediaType,
    String? comment,
    String? author,
    Sealing sealing = Sealing.likeCurrent,
    void Function(AmqhoraWriteTransaction tx)? transaction,
  }) => _writeFrom(
    file,
    content,
    mediaType: mediaType,
    comment: comment,
    author: author,
    sealing: sealing,
    transaction: transaction,
  );

  /// [createFile] with content from a stream: chunk by chunk, so it never has
  /// to fit in memory, staged as by [writeFrom]. Returns the new file's ID;
  /// the options are those of [createFile] with content.
  ///
  /// Every check of [createFile] with content runs before the first byte is
  /// read, in its order (none depends on the content), and all of them again
  /// when the file is made at the end. If the stream fails, its error comes
  /// through as it is; whatever fails, no file is made. Sealed content fails
  /// with `LOCKED` if the container was locked at the end or holds another
  /// data key than at the start. [transaction] runs as for [write], in the
  /// transaction that makes the file and its version at the end.
  Future<NodeId> createFileFrom(
    String name,
    Stream<List<int>> content, {
    NodeId? into,
    bool sealedName = false,
    String? mediaType,
    String? comment,
    String? author,
    Sealing sealing = Sealing.likeCurrent,
    void Function(AmqhoraWriteTransaction tx)? transaction,
  }) => _createFileFrom(
    name,
    content,
    into: into,
    sealedName: sealedName,
    mediaType: mediaType,
    comment: comment,
    author: author,
    sealing: sealing,
    transaction: transaction,
  );

  /// One version, of any file, also if it is in the trash. Throws
  /// `NOT_FOUND` for an unknown ID.
  AmqhoraVersion version(VersionId id) =>
      _transaction(write: false, () => _versionOrNull(id) ?? _fail(AmqhoraErrorCode.notFound, 'No version $id'));

  /// One version, or `null`.
  AmqhoraVersion? _versionOrNull(VersionId id) => _transaction(write: false, () {
    final row = _exact('$_versionSelect WHERE v.id = ?', [id.bytes]).firstOrNull;
    return row == null ? null : _versionFromRow(row);
  });

  /// All versions of a file, oldest first. Versions made in the same
  /// millisecond are in the order of their IDs, which is the order they were
  /// made in with the default [UuidV7Source].
  List<AmqhoraVersion> versions(NodeId file) => _transaction(write: false, () {
    _file(file);
    return [
      for (final row in _exact('$_versionSelect WHERE v.node_id = ? ORDER BY v.created_at, v.id', [file.bytes]))
        _versionFromRow(row),
    ];
  });

  /// Every column of `versions` with the size of the content and whether it
  /// is sealed, text exact (read with [selectExact]).
  static final _versionSelect =
      'SELECT v.id, v.node_id, v.parent_id, v.version, v.blob_hash, ${exactColumn('v.media_type')}, '
      '${exactColumn('v.comment')}, ${exactColumn('v.created_by')}, v.created_at, v.deleted_at, '
      'b.size, b.encryption, b.encryption IS NOT NULL AS sealed FROM versions v LEFT JOIN blobs b ON b.hash = v.blob_hash';

  /// First checks of every content operation: the node exists and is a file.
  AmqhoraNode _file(NodeId id) {
    final n = _existing(id);
    if (!n.isFile) _fail(AmqhoraErrorCode.notAFile, 'Node $id is not a file');
    return n;
  }

  /// The version [id] of the file [n], for reading: `NOT_FOUND` if there is
  /// none.
  AmqhoraVersion _versionOf(AmqhoraNode n, VersionId id) =>
      _need(_versionOfFile(n, id), AmqhoraErrorCode.notFound, 'No version $id of ${n.id}');

  /// The version [id] of the file [n], or `null`.
  AmqhoraVersion? _versionOfFile(AmqhoraNode n, VersionId id) {
    final v = _versionOrNull(id);
    return v != null && v.file == n.id ? v : null;
  }

  /// Whether a comment and an author are valid: at most 64 KiB and 1 KiB of
  /// UTF-8.
  static bool _validNotes(String? comment, String? createdBy) {
    final c = comment == null ? 0 : utf8Length(comment);
    final b = createdBy == null ? 0 : utf8Length(createdBy);
    return c != null && c <= maxCommentBytes && b != null && b <= maxCreatedByBytes;
  }

  static const _invalidNotes = 'Comment or author too long or not valid Unicode';
  static const _versionTooLong = 'Version string longer than $maxVersionBytes bytes';

  /// Stores content once per hash, split into chunks of `info.chunkSize`,
  /// each sealed on its own if [sealed], with [key] (default: the data key).
  void _storeBlob(Uint8List hash, int size, Iterable<Uint8List> chunks, bool sealed, {DataKey? key}) {
    if (_flag('SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)', [hash])) return;
    _run('INSERT INTO blobs (hash, size, encryption) VALUES (?, ?, ?)', [
      hash,
      size,
      sealed ? 'xchacha20poly1305' : null,
    ]);
    for (final (seq, chunk) in chunks.indexed) {
      _run('INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)', [
        hash,
        seq,
        chunk.length,
        sealed ? _sealWith(key ?? _key!, sealContext('blob_chunks.data', [hash, be64(seq)]), chunk) : chunk,
      ]);
    }
  }

  Uint8List _readBlob(AmqhoraVersion v) {
    final out = BytesBuilder(copy: false);
    for (final piece in _blobPieces(v)) {
      out.add(piece);
    }
    return out.takeBytes();
  }

  /// The content of [v], one chunk at a time; checks each chunk and, after
  /// the last, the size and the hash (`CORRUPT`).
  Iterable<Uint8List> _blobPieces(AmqhoraVersion v) sync* {
    final hash = _hexToBytes(v.hash);
    final sealed = _checkBlobRow(
      _select('SELECT size, compression, encryption FROM blobs WHERE hash = ?', [hash]).first,
    );
    if (sealed && _key == null) _fail(AmqhoraErrorCode.locked, 'The content is sealed and the container locked');
    final hashing = sealed ? Sha256Hasher.hmac(_key!.content) : Sha256Hasher();
    var size = 0;
    for (final (i, chunk) in _storedChunks(hash).indexed) {
      var data = chunk.data ?? _fail(AmqhoraErrorCode.corrupt, 'Chunk $i of ${v.hash} is missing');
      if (sealed) data = _open(sealContext('blob_chunks.data', [hash, be64(chunk.seq)]), data);
      if (chunk.seq != i || data.length != chunk.size) {
        _fail(AmqhoraErrorCode.corrupt, 'Chunk $i of ${v.hash} is damaged');
      }
      hashing.add(data);
      size += data.length;
      yield data;
    }
    if (size != v.size || _hex(hashing.close()) != v.hash) {
      _fail(AmqhoraErrorCode.corrupt, 'Content ${v.hash} does not match its hash');
    }
  }

  /// The chunk list of the blob [hash]: sequence numbers and plain sizes, in
  /// order.
  List<(int, int)> _chunkIndex(Uint8List hash) => [
    for (final row in _select('SELECT seq, size FROM blob_chunks WHERE blob_hash = ? ORDER BY seq', [hash]))
      _checkChunkRow(row['seq'], row['size']),
  ];

  /// One chunk as stored (sealed if the blob is); `null` if it is not there.
  Uint8List? _chunkData(Uint8List hash, int seq) =>
      _select('SELECT data FROM blob_chunks WHERE blob_hash = ? AND seq = ?', [hash, seq]).firstOrNull?['data']
          as Uint8List?;

  /// The chunks of the blob [hash] as stored, in order, one query per chunk:
  /// only one is ever in memory (R13). `data` is `null` for a chunk that went
  /// after the list was read.
  Iterable<({int seq, int size, Uint8List? data})> _storedChunks(Uint8List hash) sync* {
    for (final (seq, size) in _chunkIndex(hash)) {
      yield (seq: seq, size: size, data: _chunkData(hash, seq));
    }
  }

  /// Adds the version [vid] of [_checkWrite]'s [plan] and makes it the head;
  /// if the plan is sealed, so are its comment and author and the file's
  /// previews.
  void _addVersion(
    _WritePlan plan,
    VersionId vid,
    Uint8List hash,
    String mediaType,
    String? comment,
    String? createdBy,
    int now,
  ) {
    final sealed = plan.sealed;
    Object? text(String column, String? value) {
      if (value == null || value.isEmpty) return null;
      return sealed ? _seal(sealContext('versions.$column', [vid.bytes]), utf8.encode(value)) : value;
    }

    _run(
      'INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        vid.bytes,
        plan.file.bytes,
        plan.head?.bytes,
        plan.label,
        hash,
        mediaType,
        text('comment', comment),
        text('created_by', createdBy),
        now,
      ],
    );
    if (sealed) _sealPreviews(plan.file);
    _modify(plan.file, {'head_version_id': vid.bytes, 'updated_at': now});
  }

  /// The head's string with its last number incremented if that was never
  /// used and the head has no child yet, else a new branch `head.b.1` with
  /// the smallest `b` no string starts with, counting the strings of
  /// hard-deleted versions too. Looks up only the strings that can collide,
  /// so a write does not slow down as versions and tombstones collect.
  String _nextLabelOf(AmqhoraNode file) {
    final head = file.head;
    if (head == null) return '1';
    final parent = _select('SELECT version FROM versions WHERE id = ?', [head.bytes]).first['version'] as String;
    final hasChild = _flag('SELECT EXISTS (SELECT 1 FROM versions WHERE parent_id = ?)', [head.bytes]);
    final increment = _incrementLabel(parent);
    if (!hasChild && !_labelUsed(file, increment, '$increment\u0000')) return increment;
    // the smallest b no string starts with "parent.b.": in byte order, those strings sort from "parent.b." up to
    // "parent.b/" ("/" follows "."). SQLite compares them byte by byte, so a damaged string of a hard-deleted version
    // (which no CHECK constrains) is never decoded, as in every implementation. Each b in use has a row of its own,
    // so the loop ends.
    var b = 1;
    while (_labelUsed(file, '$parent.$b.', '$parent.$b/')) {
      b++;
    }
    return '$parent.$b.1';
  }

  /// Whether a version of [file], or a hard-deleted one (whose strings are never used again), has a string from
  /// [from] up to, not including, [to], compared byte by byte.
  bool _labelUsed(AmqhoraNode file, String from, String to) => _flag(
    'SELECT EXISTS (SELECT 1 FROM versions WHERE node_id = ?1 AND version >= ?2 AND version < ?3) '
    'OR EXISTS (SELECT 1 FROM tombstones WHERE node_id = ?1 AND version >= ?2 AND version < ?3)',
    [file.id.bytes, from, to],
  );

  AmqhoraVersion _versionFromRow(Map<String, Object?> row) {
    _checkVersionRow(row);
    return AmqhoraVersion(
      id: _id(row['id']),
      file: _id(row['node_id']),
      parent: row['parent_id'] == null ? null : _id(row['parent_id']),
      label: row['version'] as String,
      hash: _hex(row['blob_hash']),
      size: row['size'] as int,
      mediaType: row['media_type'] as String,
      comment: _openNote(sealContext('versions.comment', [row['id'] as Uint8List]), row['comment']),
      createdBy: _openNote(sealContext('versions.created_by', [row['id'] as Uint8List]), row['created_by']),
      createdAt: _time(row['created_at']),
      deletedAt: row['deleted_at'] == null ? null : _time(row['deleted_at']),
      isSealed: row['sealed'] == 1,
      hasText: row['comment'] != null || row['created_by'] != null,
    );
  }

  // ---------------------------------------------------------------------------
  // The trash of versions, pruning, emptying the trash

  void _softDeleteVersion(NodeId file, VersionId version) {
    final now = _now();
    _transaction(() {
      _checkSoftDeleteVersion(file, version);
      _run('UPDATE versions SET deleted_at = ? WHERE id = ?', [now, version.bytes]);
    });
  }

  /// Order: SPECIFICATION 3.3, `soft_delete_version`.
  void _checkSoftDeleteVersion(NodeId file, VersionId version) {
    final n = _need(_nodeOrNull(file), AmqhoraErrorCode.notFound, 'No node $file');
    _ensure(n.isFile, AmqhoraErrorCode.notAFile, 'Node $file is not a file');
    final v = _need(_versionOfFile(n, version), AmqhoraErrorCode.notFound, 'No version $version of $file');
    _ensure(!v.isDeleted, AmqhoraErrorCode.inTrash, 'Version $version is in the trash already');
    _ensure(!_isInTrash(file), AmqhoraErrorCode.inTrash, 'The file is in the trash');
    _ensure(n.isWritable, AmqhoraErrorCode.notWritable, 'File $file is read-only');
    _ensure(n.head != version, AmqhoraErrorCode.isHead, 'Version $version is the current one');
  }

  void _restoreVersion(NodeId file, VersionId version) {
    _transaction(() {
      _checkRestoreVersion(file, version);
      _run('UPDATE versions SET deleted_at = NULL WHERE id = ?', [version.bytes]);
    });
  }

  /// Order: SPECIFICATION 3.3, `restore_version`.
  void _checkRestoreVersion(NodeId file, VersionId version) {
    final n = _need(_nodeOrNull(file), AmqhoraErrorCode.notFound, 'No node $file');
    _ensure(n.isFile, AmqhoraErrorCode.notAFile, 'Node $file is not a file');
    final v = _need(_versionOfFile(n, version), AmqhoraErrorCode.notFound, 'No version $version of $file');
    _ensure(v.isDeleted, AmqhoraErrorCode.notInTrash, 'Version $version is not in the trash');
    _ensure(!_isInTrash(file), AmqhoraErrorCode.inTrash, 'The file is in the trash');
    _ensure(n.isWritable, AmqhoraErrorCode.notWritable, 'File $file is read-only');
  }

  /// Sets how many previous versions per branch [file] keeps (`null`: every
  /// version) and prunes the others at once. A new file keeps
  /// [defaultKeepCopies]; 0 keeps only the current version and the tip of
  /// every branch. Every [write] and [revert]
  /// prunes too. The current version, the branch tips and versions in the
  /// trash are never pruned. Like a content change, this needs a writable
  /// file outside the trash.
  void setKeepCopies(NodeId file, int? copies) {
    if (copies != null) RangeError.checkNotNegative(copies, 'copies');
    _setKeepCopies(file, copies, _now());
  }

  /// [setKeepCopies] at [now].
  void _setKeepCopies(NodeId file, int? copies, int now) {
    if (copies != null) RangeError.checkNotNegative(copies, 'copies');
    _transaction(() {
      if (!_checkSetKeepCopies(file, copies)) return;
      _modify(file, {'keep_copies': copies, 'changed_at': now});
      _prune(file);
    });
  }

  /// Order: SPECIFICATION 3.3, `set_keep_copies`. Whether the setting
  /// changes.
  bool _checkSetKeepCopies(NodeId file, int? copies) {
    final n = _need(_nodeOrNull(file), AmqhoraErrorCode.notFound, 'No node $file');
    _ensure(!n.isRoot, AmqhoraErrorCode.isRoot, 'The root has no versions');
    _ensure(n.isFile, AmqhoraErrorCode.notAFile, 'Node $file is not a file');
    _ensure(!_isInTrash(file), AmqhoraErrorCode.inTrash, 'The file is in the trash');
    _ensure(n.isWritable, AmqhoraErrorCode.notWritable, 'File $file is read-only');
    return n.keepCopies != copies;
  }

  /// Emptying the trash has no checks: it removes what it can.
  void _emptyTrash() {
    _transaction(() {
      for (final row in _select('SELECT id FROM nodes WHERE deleted_at IS NOT NULL')) {
        final id = _id(row['id']);
        // ON DELETE CASCADE removes the subtree; a node inside that was
        // deleted already is gone, which is fine
        if (!_subtreeHasNonDeletable(id)) _run('DELETE FROM nodes WHERE id = ?', [id.bytes]);
      }
      for (final row in _select(
        'SELECT DISTINCT v.node_id FROM versions v JOIN nodes n ON n.id = v.node_id '
        'WHERE v.deleted_at IS NOT NULL AND n.is_writable = 1',
      )) {
        final file = _id(row['node_id']);
        if (_isInTrash(file)) continue;
        _removeVersions(file, {
          for (final v in _select('SELECT id FROM versions WHERE node_id = ? AND deleted_at IS NOT NULL', [file.bytes]))
            _id(v['id']),
        });
      }
    });
  }

  void _gcBlobs() => _transaction(
    () => _run('DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)'),
  );

  /// The parent and trash state of every version of [file].
  Map<VersionId, ({VersionId? parent, bool deleted})> _links(NodeId file) => {
    for (final row in _select('SELECT id, parent_id, deleted_at FROM versions WHERE node_id = ?', [file.bytes]))
      _id(row['id']): (
        parent: row['parent_id'] == null ? null : _id(row['parent_id']),
        deleted: row['deleted_at'] != null,
      ),
  };

  /// Removes the versions of [file] its `keepCopies` no longer keeps: all but
  /// the current version and the branch tips, each with up to `keepCopies`
  /// versions above it. Versions in the trash neither count nor go.
  void _prune(NodeId file) {
    final n = _existing(file);
    final keep = n.keepCopies;
    if (keep == null) return;
    final links = _links(file);
    final kept = keptVersions(links, keep, n.head);
    for (final row in _select(
      'SELECT DISTINCT s.version_id FROM signatures s JOIN versions v ON v.id = s.version_id WHERE v.node_id = ?',
      [file.bytes],
    )) {
      kept.add(NodeId.fromBytes(row['version_id'] as Uint8List));
    }
    _removeVersions(file, {
      for (final MapEntry(key: id, value: link) in links.entries)
        if (!link.deleted && !kept.contains(id)) id,
    });
  }

  /// Deletes versions of [file] for good. Their children move up to the
  /// nearest version above that stays; the tombstones record the IDs and
  /// version strings.
  void _removeVersions(NodeId file, Set<VersionId> gone) {
    if (gone.isEmpty) return;
    final links = _links(file);
    for (final MapEntry(key: id, value: p) in newParents(links, gone).entries) {
      _run('UPDATE versions SET parent_id = ? WHERE id = ?', [p?.bytes, id.bytes]);
    }
    // detach first: a removed version may be the parent of another
    for (final id in gone) {
      _run('UPDATE versions SET parent_id = NULL WHERE id = ?', [id.bytes]);
    }
    for (final id in gone) {
      _run('DELETE FROM versions WHERE id = ?', [id.bytes]);
    }
  }

  // ---------------------------------------------------------------------------
  // Previews

  void _setPreview(NodeId node, Uint8List image, {required int maxPx}) {
    final now = _now();
    _transaction(() {
      final plan = _checkSetPreview(node, image, maxPx);
      if (plan != null) _insertPreview(node, maxPx, plan.mediaType, image, plan.sealed, now);
    });
  }

  /// Order: SPECIFICATION 3.3, `set_preview`. The image's media type and
  /// whether it is sealed, or `null` if the same preview is stored.
  ({String mediaType, bool sealed})? _checkSetPreview(NodeId node, Uint8List image, int maxPx) {
    _need(_nodeOrNull(node), AmqhoraErrorCode.notFound, 'No node $node');
    _ensure(
      maxPx >= minPreviewPx && maxPx <= maxPreviewPx,
      AmqhoraErrorCode.invalidPreview,
      'A preview has $minPreviewPx to $maxPreviewPx pixels, not $maxPx',
    );
    final mediaType = _need(
      previewMediaType(image),
      AmqhoraErrorCode.invalidPreview,
      'A preview is a PNG, JPEG or WebP image',
    );
    // a file with sealed content gets sealed previews
    final sealed = _flag(
      'SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash '
      'WHERE v.node_id = ? AND b.encryption IS NOT NULL)',
      [node.bytes],
    );
    _ensure(!sealed || _hasKey, AmqhoraErrorCode.notEncrypted, _noKeys);
    _ensure(!sealed || _key != null, AmqhoraErrorCode.locked, _locked);
    for (final p in _previewRows(node)) {
      if (p.maxPx == maxPx && p.isSealed == sealed && _sameBytes(_previewImage(p), image)) return null;
    }
    return (mediaType: mediaType, sealed: sealed);
  }

  void _setContainerPreview(Uint8List image, {required int maxPx}) => _setPreview(NodeId.root, image, maxPx: maxPx);

  void _useAsContainerPreview(NodeId node) {
    final now = _now();
    _transaction(() {
      final theirs = _checkUseAsContainerPreview(node);
      if (theirs == null) return;
      _run('DELETE FROM previews WHERE node_id = ?', [NodeId.root.bytes]);
      for (final p in theirs) {
        _insertPreview(NodeId.root, p.maxPx, p.mediaType, p.image, p.isSealed, now);
      }
    });
  }

  /// Order: SPECIFICATION 3.3, `use_as_container_preview`. The node's
  /// previews with their images opened, or `null` if the root has the same.
  List<AmqhoraPreview>? _checkUseAsContainerPreview(NodeId node) {
    final n = _need(_nodeOrNull(node), AmqhoraErrorCode.notFound, 'No node $node');
    _ensure(!n.isRoot, AmqhoraErrorCode.isRoot, "The root's previews are the container's already");
    final stored = _previewRows(node);
    // sealed previews stay sealed, sealed again for the root
    final sealed = stored.any((p) => p.isSealed);
    _ensure(!sealed || _hasKey, AmqhoraErrorCode.notEncrypted, _noKeys);
    _ensure(!sealed || _key != null, AmqhoraErrorCode.locked, _locked);
    final theirs = [
      for (final p in stored)
        AmqhoraPreview(
          node: p.node,
          maxPx: p.maxPx,
          mediaType: p.mediaType,
          image: _previewImage(p),
          createdAt: p.createdAt,
          isSealed: p.isSealed,
        ),
    ];
    final ours = _previewRows(NodeId.root);
    var same = theirs.length == ours.length;
    for (var i = 0; same && i < theirs.length; i++) {
      same =
          theirs[i].maxPx == ours[i].maxPx &&
          theirs[i].isSealed == ours[i].isSealed &&
          _sameBytes(theirs[i].image, _previewImage(ours[i]));
    }
    return same ? null : theirs;
  }

  AmqhoraPreview? _preview(NodeId node, {int minPx = 0}) {
    final all = _previews(node);
    if (all.isEmpty) return null;
    return all.firstWhere((p) => p.maxPx >= minPx, orElse: () => all.last);
  }

  AmqhoraPreview? _containerPreview({int minPx = 0}) => _preview(NodeId.root, minPx: minPx);

  List<AmqhoraPreview> _previews(NodeId node) => _transaction(write: false, () {
    _existing(node);
    return [
      for (final p in _previewRows(node))
        AmqhoraPreview(
          node: p.node,
          maxPx: p.maxPx,
          mediaType: p.mediaType,
          image: _previewImage(p),
          createdAt: p.createdAt,
          isSealed: p.isSealed,
        ),
    ];
  });

  void _removePreviews(NodeId node) => _transaction(() {
    _checkRemovePreviews(node);
    _run('DELETE FROM previews WHERE node_id = ?', [node.bytes]);
  });

  void _checkRemovePreviews(NodeId node) {
    // order: SPECIFICATION 3.3, `remove_previews`
    _need(_nodeOrNull(node), AmqhoraErrorCode.notFound, 'No node $node');
  }

  /// A node's previews as stored: sealed images sealed.
  List<AmqhoraPreview> _previewRows(NodeId node) => [
    for (final row in _select('SELECT * FROM previews WHERE node_id = ? ORDER BY max_px', [
      node.bytes,
    ]).map(_previewRow))
      AmqhoraPreview(
        node: node,
        maxPx: row['max_px'] as int,
        mediaType: row['media_type'] as String,
        image: row['data'] as Uint8List,
        createdAt: _time(row['created_at']),
        isSealed: row['encryption'] != null,
      ),
  ];

  /// The image of a stored preview: opened if sealed.
  Uint8List _previewImage(AmqhoraPreview p) =>
      p.isSealed ? _open(sealContext('previews.data', [p.node.bytes, be32(p.maxPx)]), p.image) : p.image;

  void _insertPreview(NodeId node, int maxPx, String mediaType, Uint8List image, bool sealed, int now) {
    _run(
      'INSERT OR REPLACE INTO previews (node_id, max_px, media_type, encryption, data, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?)',
      [
        node.bytes,
        maxPx,
        mediaType,
        sealed ? 'xchacha20poly1305' : null,
        sealed ? _seal(sealContext('previews.data', [node.bytes, be32(maxPx)]), image) : image,
        now,
      ],
    );
  }

  /// Seals the previews of a file that are not sealed yet.
  void _sealPreviews(NodeId node) {
    for (final p in _previewRows(node)) {
      if (p.isSealed) continue;
      _run("UPDATE previews SET data = ?, encryption = 'xchacha20poly1305' WHERE node_id = ? AND max_px = ?", [
        _seal(sealContext('previews.data', [node.bytes, be32(p.maxPx)]), p.image),
        node.bytes,
        p.maxPx,
      ]);
    }
  }

  // ---------------------------------------------------------------------------
  // Canonical dump

  Map<String, Object?> _dump() => _transaction(write: false, () {
    String? hexId(Object? bytes) => bytes == null ? null : _id(bytes).hex;
    final chunks = <String, List<int>>{};
    for (final row in _select('SELECT blob_hash, size FROM blob_chunks ORDER BY blob_hash, seq')) {
      (chunks[_hex(row['blob_hash'])] ??= []).add(row['size'] as int);
    }
    return {
      'nodes': [
        for (final row in _exact('$_nodeSelect ORDER BY id'))
          {
            'id': hexId(row['id']),
            'parent': hexId(row['parent_id']),
            'type': row['type'],
            'name': row['name'] is String ? row['name'] : _openName(row['id'] as Uint8List, row['name']),
            'name_sealed': row['name'] is Uint8List,
            'name_mac': row['name_mac'] == null ? null : _hex(row['name_mac']),
            'head': hexId(row['head_version_id']),
            'is_writable': row['is_writable'] == 1,
            'is_deletable': row['is_deletable'] == 1,
            'keep_copies': row['keep_copies'],
            'change_count': row['change_count'],
            'created_at': row['created_at'],
            'updated_at': row['updated_at'],
            'changed_at': row['changed_at'],
            'deleted_at': row['deleted_at'],
          },
      ],
      'versions': [
        for (final v in [for (final row in _exact('$_versionSelect ORDER BY v.id')) _versionFromRow(row)])
          {
            'id': v.id.hex,
            'node': v.file.hex,
            'parent': v.parent?.hex,
            'version': v.label,
            'blob': v.hash,
            'media_type': v.mediaType,
            'comment': v.comment,
            'created_by': v.createdBy,
            'created_at': v.createdAt,
            'deleted_at': v.deletedAt,
            'sealed': v.isSealed,
          },
      ],
      'blobs': [
        for (final row in _select('SELECT hash, size, encryption FROM blobs ORDER BY hash'))
          {
            'hash': _hex(row['hash']),
            'size': row['size'],
            'chunks': chunks[_hex(row['hash'])] ?? <int>[],
            'sealed': row['encryption'] != null,
          },
      ],
      'tombstones': [
        for (final row in _exact(
          'SELECT id, ${exactColumn('kind')}, node_id, ${exactColumn('version')} FROM tombstones ORDER BY id',
        ))
          {
            'id': hexId(row['id']),
            'kind': row['kind'],
            // as stored: a damaged file may hold a node ID of another length
            'node': row['node_id'] is Uint8List ? _hex(row['node_id']) : row['node_id'],
            'version': row['version'],
          },
      ],
      'properties': [
        for (final row in _exact('$_propertySelect ORDER BY key')) {'key': row['key'], 'value': row['value']},
      ],
      // text that is not UTF-8 shows U+FFFD (R10); a node property value that is not text is null
      'node_properties': [
        for (final row in _select(
          "SELECT node_id, CAST(key AS BLOB) AS k, CASE typeof(value) WHEN 'text' THEN CAST(value AS BLOB) END AS v "
          'FROM node_properties ORDER BY node_id, CAST(key AS BLOB)',
        ))
          {
            'node': _hex(row['node_id']),
            'key': decodeUtf8(row['k'] as Uint8List, allowMalformed: true),
            'value': row['v'] == null ? null : decodeUtf8(row['v'] as Uint8List, allowMalformed: true),
          },
      ],
      'extension_tables': [
        for (final row in _select(
          'SELECT CAST(name AS BLOB) AS n, CAST(purpose AS BLOB) AS p, CAST(owner AS BLOB) AS o, changed_at '
          'FROM extension_tables ORDER BY CAST(name AS BLOB)',
        ))
          {
            'name': decodeUtf8(row['n'] as Uint8List, allowMalformed: true),
            'purpose': decodeUtf8(row['p'] as Uint8List, allowMalformed: true),
            'owner': row['o'] == null ? null : decodeUtf8(row['o'] as Uint8List, allowMalformed: true),
            'changed_at': row['changed_at'],
          },
      ],
      'signatures': [
        for (final g in _signatures('ORDER BY id'))
          {
            'id': g.id.hex,
            'scope': g.version == null ? 'container' : 'version',
            'version': g.version?.hex,
            'scheme': g.scheme,
            'signer': (g.signer?.isEmpty ?? true) ? null : g.signer, // an empty signer is none, as in the model
            'public_key': g.publicKey == null ? null : _hex(g.publicKey),
            'payload': decodeUtf8(g.payload, allowMalformed: true),
            'created_at': g.createdAt,
          },
      ],
      'previews': [
        for (final p in [
          for (final row in _select('SELECT DISTINCT node_id FROM previews ORDER BY node_id'))
            ..._previewRows(_id(row['node_id'])),
        ])
          {
            'node': p.node.hex,
            'max_px': p.maxPx,
            'media_type': p.mediaType,
            'hash': p.isSealed && _key == null ? null : _hex(sha256Of(_previewImage(p))),
            'size': p.image.length - (p.isSealed ? sealedOverhead : 0),
            'created_at': p.createdAt,
            'sealed': p.isSealed,
          },
      ],
      'keys': [
        for (final k in _keys())
          {'id': k.id.hex, 'key_id': k.keyId.hex, 'kdf': k.kdf, 'label': k.label, 'created_at': k.createdAt},
      ],
      'unlocked': _key != null,
    };
  });

  // ---------------------------------------------------------------------------
  // Signatures

  SignatureId _signVersion(NodeId file, VersionId version, AmqhoraSigningKey key, {String? signer}) =>
      _sign(key, signer, version, (sid, now) => _checkSignVersion(sid, file, version, signer));

  SignatureId _signContainer(AmqhoraSigningKey key, {String? signer}) =>
      _sign(key, signer, null, (sid, now) => _checkSignContainer(sid, signer, now));

  /// Signing runs in two passes. [check] runs in a read transaction and
  /// gives the payload; [key] signs it with no lock held; then [check] runs
  /// again in the write transaction, and the signature is stored unless the
  /// payload changed in between ([ChangedWhileSigningException]: sign
  /// again).
  SignatureId _sign(
    AmqhoraSigningKey key,
    String? signer,
    VersionId? version,
    Uint8List Function(SignatureId sid, int now) check,
  ) {
    final sid = _ids.next();
    final now = _now();
    final signed = _transaction(write: false, () => check(sid, now));
    final signature = key.sign(signed);
    _transaction(() {
      final payload = check(sid, now);
      if (!_sameBytes(payload, signed)) throw const ChangedWhileSigningException();
      _run(
        'INSERT INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, created_at) '
        "VALUES (?, ?, ?, 'ed25519', ?, ?, ?, ?, ?)",
        [
          sid.bytes,
          version == null ? 'container' : 'version',
          version?.bytes,
          signer == null || signer.isEmpty ? null : signer,
          key.publicKey,
          payload,
          signature,
          now,
        ],
      );
    });
    return sid;
  }

  /// Order: SPECIFICATION 3.3, `sign_version`. The payload to sign.
  Uint8List _checkSignVersion(SignatureId sid, NodeId file, VersionId version, String? signer) {
    _ensure(!_idUsed(sid), AmqhoraErrorCode.idTaken, 'ID $sid is in use');
    _ensure(!_idBuried(sid), AmqhoraErrorCode.hardDeleted, 'ID $sid was hard-deleted');
    _ensure(_validSigner(signer), AmqhoraErrorCode.invalidText, _invalidSigner);
    final n = _need(_nodeOrNull(file), AmqhoraErrorCode.notFound, 'No node $file');
    _ensure(n.isFile, AmqhoraErrorCode.notAFile, 'Node $file is not a file');
    final v = _need(_versionOfFile(n, version), AmqhoraErrorCode.notFound, 'No version $version of $file');
    _ensure(!v.isDeleted, AmqhoraErrorCode.inTrash, 'Version ${v.label} is in the trash');
    // the payload holds the comment and author
    final needsKey = v.isSealed && v.hasText;
    _ensure(!needsKey || _hasKey, AmqhoraErrorCode.notEncrypted, _noKeys);
    _ensure(!needsKey || _key != null, AmqhoraErrorCode.locked, _locked);
    return Uint8List.fromList(utf8.encode(versionPayload(v, contentKey: _key?.content)));
  }

  /// Order: SPECIFICATION 3.3, `sign_container`. The payload to sign at
  /// [now].
  Uint8List _checkSignContainer(SignatureId sid, String? signer, int now) {
    _ensure(!_idUsed(sid), AmqhoraErrorCode.idTaken, 'ID $sid is in use');
    _ensure(!_idBuried(sid), AmqhoraErrorCode.hardDeleted, 'ID $sid was hard-deleted');
    _ensure(_validSigner(signer), AmqhoraErrorCode.invalidText, _invalidSigner);
    return Uint8List.fromList(utf8.encode(_containerPayload(now)));
  }

  static bool _validSigner(String? signer) {
    final b = signer == null ? 0 : utf8Length(signer);
    return b != null && b <= maxCreatedByBytes;
  }

  static const _invalidSigner = "The signer's name is longer than $maxCreatedByBytes bytes or not valid Unicode";

  /// Order: SPECIFICATION 3.3, `verify`.
  SignatureStatus _verifySignature(SignatureId id) => _transaction(write: false, () {
    final g = _need(_signatures('WHERE id = ?', [id.bytes]).firstOrNull, AmqhoraErrorCode.notFound, 'No signature $id');
    // a signature of a version that is gone, which only a damaged file holds
    final signed = g.version == null
        ? null
        : _need(_versionOrNull(g.version!), AmqhoraErrorCode.notFound, 'No version ${g.version}');
    final needsKey = signed != null && signed.isSealed && signed.hasText;
    _ensure(!needsKey || _hasKey, AmqhoraErrorCode.notEncrypted, _noKeys);
    _ensure(!needsKey || _key != null, AmqhoraErrorCode.locked, _locked);
    _ensure(
      g.scheme == 'ed25519',
      AmqhoraErrorCode.unsupportedVersion,
      '${g.scheme} signatures need a newer version of this library',
    );
    if (g.publicKey == null || !_sodium.verify(g.publicKey!, g.payload, g.signature)) return SignatureStatus.invalid;
    // the exact bytes: decoding could hide a difference
    bool matches(String payload) => _sameBytes(utf8.encode(payload), g.payload);
    if (g.version == null) {
      return matches(_containerPayload(g.createdAt)) ? SignatureStatus.valid : SignatureStatus.changed;
    }
    return matches(versionPayload(signed!, contentKey: _key?.content))
        ? SignatureStatus.valid
        : SignatureStatus.invalid;
  });

  List<AmqhoraSignature> _signatureList() => _transaction(write: false, () => _signatures('ORDER BY created_at, id'));

  List<AmqhoraSignature> _versionSignatures(VersionId version) => _transaction(write: false, () {
    if (_versionOrNull(version) == null) _fail(AmqhoraErrorCode.notFound, 'No version $version');
    return _signatures('WHERE version_id = ? ORDER BY created_at, id', [version.bytes]);
  });

  List<AmqhoraSignature> _signatures(String where, [List<Object?> args = const []]) => [
    for (final row in _exact(
      'SELECT id, scope, version_id, scheme, ${exactColumn('signer')}, public_key, payload, signature, created_at '
      'FROM signatures $where',
      args,
    ).map(_signatureRow))
      AmqhoraSignature(
        id: NodeId.fromBytes(row['id'] as Uint8List),
        version: row['version_id'] == null ? null : NodeId.fromBytes(row['version_id'] as Uint8List),
        scheme: row['scheme'] as String,
        signer: row['signer'] as String?,
        publicKey: row['public_key'] as Uint8List?,
        payload: row['payload'] as Uint8List,
        signature: row['signature'] as Uint8List,
        createdAt: row['created_at'] as int,
      ),
  ];

  /// What a signature of the container at the time [now] covers: every file
  /// outside the trash that has content, by node ID.
  String _containerPayload(int now) {
    final files = <Object>[];
    for (final row in _select(
      'SELECT n.id, n.head_version_id, v.blob_hash FROM nodes n JOIN versions v ON v.id = n.head_version_id '
      "WHERE n.type = 'file' ORDER BY n.id",
    )) {
      final node = NodeId.fromBytes(row['id'] as Uint8List);
      if (_isInTrash(node)) continue;
      files.add({
        'node_id': node.toString(),
        'version_id': NodeId.fromBytes(row['head_version_id'] as Uint8List).toString(),
        'blob_hash': _hex(row['blob_hash']),
      });
    }
    return canonicalJson({
      'scope': 'container',
      'container_id': info.containerId.toString(),
      'signed_at': now,
      'files': files,
    });
  }

  // ---------------------------------------------------------------------------
  // Encryption

  /// Whether this connection holds the data key. It first forgets a key that
  /// another connection has replaced; if that check cannot read the file, it
  /// answers from the key it holds.
  bool get _isUnlocked {
    _enter();
    if (_keyHeld == null) return false;
    try {
      return _transaction(write: false, () => _key != null);
    } on Exception {
      return _keyHeld != null; // the key stays as it is
    }
  }

  NodeId _addPassword(String password, {String? label}) {
    final bytes = utf8.encode(password);
    return _addKey(bytes.isEmpty || bytes.length > maxPasswordBytes ? null : bytes, null, label);
  }

  NodeId _addKeyBytes(Uint8List key, {String? label}) => _addKey(null, key.length == dataKeySize ? key : null, label);

  /// Adding a password or key runs in two passes: the checks in a read
  /// transaction; then, with no lock held, the new data key (for the first
  /// one) and Argon2id; then, in one write transaction, the checks again and
  /// the wrapping. The random draws are those of one pass: data key, key ID,
  /// salt, then the wrapping's nonce (conformance/README.md).
  NodeId _addKey(Uint8List? password, Uint8List? raw, String? label) {
    if (_key == null && !_db.autocommit) {
      // the new data key could not follow a rollback of the caller's transaction
      throw StateError('Add the first password or key, or unlock first, outside a transaction');
    }
    final wid = _ids.next();
    final now = _now();
    DataKey? created;
    _Derived? derived;
    try {
      _transaction(write: false, () => _checkAddKey(wid, password, raw, label));
      if (_key == null) created = _newDataKey();
      if (password != null) derived = _derive(password);
      _transaction(() {
        _checkAddKey(wid, password, raw, label); // again: another connection may have written meanwhile
        final key = _key ?? created!;
        _storeWrapping(wid, key, _wrap(wid, key, password, raw, derived: derived), label, now);
      });
    } catch (_) {
      created?.wipe();
      rethrow;
    } finally {
      derived?.kek.fillRange(0, derived.kek.length, 0);
    }
    if (created != null) _keyHeld = created;
    return wid;
  }

  /// Order: SPECIFICATION 3.3, `add_password` and `add_key`. [password] and
  /// [raw] are `null` if not valid.
  void _checkAddKey(NodeId wid, Uint8List? password, Uint8List? raw, String? label) {
    _ensure(!_idUsed(wid), AmqhoraErrorCode.idTaken, 'ID $wid is in use');
    _ensure(!_idBuried(wid), AmqhoraErrorCode.hardDeleted, 'ID $wid was hard-deleted');
    _ensure(password != null || raw != null, AmqhoraErrorCode.invalidKey, _invalidSecret);
    _ensure(_validLabel(label), AmqhoraErrorCode.invalidText, _invalidLabel);
    _ensure(_key != null || !_fileHasKeys, AmqhoraErrorCode.locked, _locked);
  }

  static bool _validLabel(String? label) {
    final b = label == null ? 0 : utf8Length(label);
    return b != null && b <= maxCreatedByBytes;
  }

  static const _invalidSecret = 'A password has 1 to $maxPasswordBytes bytes, a key $dataKeySize';
  static const _invalidLabel = 'The label is longer than $maxCreatedByBytes bytes or not valid Unicode';

  /// A new data key from the random source: the key, then its key ID.
  DataKey _newDataKey() {
    final secret = _random.bytes(dataKeySize);
    return DataKey(_random.bytes(keyIdSize), secret);
  }

  /// A new salt from the random source and the key [password] derives with
  /// it at this container's cost.
  _Derived _derive(Uint8List password) {
    final salt = _random.bytes(saltSize);
    return (salt: salt, kek: _sodium.argon2id(password, salt, memoryKiB: _argon2MemoryKiB, passes: _argon2Passes));
  }

  /// [key] wrapped with a password (Argon2id, a new salt unless [derived]
  /// gives salt and key) or a raw key, with a new nonce: what
  /// `encryption_keys` stores.
  _Wrapping _wrap(NodeId wid, DataKey key, Uint8List? password, Uint8List? raw, {_Derived? derived}) {
    if (password == null) {
      return (kdf: 'raw', params: null, wrapped: _wrapWith(wid, key, raw!));
    }
    final mine = derived == null;
    final (:salt, :kek) = derived ?? _derive(password);
    try {
      return (
        kdf: 'argon2id',
        params: jsonEncode({'salt': _hex(salt), 'memory_kib': _argon2MemoryKiB, 'passes': _argon2Passes, 'lanes': 1}),
        wrapped: _wrapWith(wid, key, kek),
      );
    } finally {
      if (mine) kek.fillRange(0, kek.length, 0);
    }
  }

  Uint8List _wrapWith(NodeId wid, DataKey key, Uint8List kek) => sealWith(
    _sodium,
    _random.bytes(nonceSize),
    kek,
    key.id,
    sealContext('encryption_keys.wrapped_key', [wid.bytes]),
    key.key,
  );

  void _storeWrapping(NodeId wid, DataKey key, _Wrapping w, String? label, int now) => _run(
    'INSERT INTO encryption_keys (id, key_id, kdf, kdf_params, wrapped_key, label, created_at) '
    'VALUES (?, ?, ?, ?, ?, ?, ?)',
    [wid.bytes, key.id, w.kdf, w.params, w.wrapped, label == '' ? null : label, now],
  );

  void _unlockWithPassword(String password) => _unlock(utf8.encode(password), 'argon2id');

  void _unlockWithKey(Uint8List key) => _unlock(key, 'raw');

  /// Reads the wrappings in a short read transaction, derives and unwraps
  /// with no lock held, and installs the data key if its wrapping (id,
  /// key_id, wrapped_key) is still stored as it was read. If it changed both
  /// times, the third attempt runs in one read transaction: it holds the lock
  /// for one derivation, and ends with the key or a format error code.
  void _unlock(Uint8List secret, String kdf) {
    for (var attempt = 1; attempt <= 2; attempt++) {
      final (found, row) = _unwrap(_transaction(write: false, _wrappings), secret, kdf);
      unlockDerivedForTesting?.call();
      final unchanged = _transaction(
        write: false,
        () => _flag('SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ? AND key_id = ? AND wrapped_key = ?)', [
          row['id'],
          row['key_id'],
          row['wrapped_key'],
        ]),
      );
      if (unchanged) return _install(found);
      found.wipe();
    }
    _install(_transaction(write: false, () => _unwrap(_wrappings(), secret, kdf).$1));
  }

  /// The rows of `encryption_keys`, with kdf_params as bytes: all of it must
  /// be UTF-8 (D1), also an ignored member. `NOT_ENCRYPTED` if there is none.
  ResultSet _wrappings() {
    final rows = _select(
      'SELECT id, key_id, kdf, CAST(kdf_params AS BLOB) AS kdf_params, wrapped_key, CAST(label AS BLOB) AS label '
      'FROM encryption_keys ORDER BY id',
    );
    _ensure(rows.isNotEmpty, AmqhoraErrorCode.notEncrypted, 'The container has no key');
    rows.forEach(_keyRow);
    return rows;
  }

  void _install(DataKey key) {
    _keyHeld?.wipe();
    _keyHeld = key;
  }

  /// The data key [secret] unwraps from the first of [rows] it opens, and
  /// that row: `CORRUPT` for damage found on the way, `WRONG_KEY` if it
  /// opens none.
  (DataKey, Row) _unwrap(ResultSet rows, Uint8List secret, String kdf) {
    final cipher = _sodium;
    for (final row in rows) {
      final keyId = row['key_id'];
      if (row['kdf'] != kdf || keyId is! Uint8List || keyId.length != keyIdSize) continue;
      var kek = secret;
      if (kdf == 'argon2id') {
        final (salt, memoryKiB, passes) = _argon2Params(row['kdf_params']);
        if (secret.isEmpty || secret.length > maxPasswordBytes) continue;
        kek = cipher.argon2id(secret, salt, memoryKiB: memoryKiB, passes: passes);
      } else if (secret.length != dataKeySize) {
        continue;
      }
      final wrapped = row['wrapped_key'];
      if (wrapped is! Uint8List) _fail(AmqhoraErrorCode.corrupt, 'A wrapped key is not a BLOB');
      final key = openWith(
        cipher,
        kek,
        keyId,
        sealContext('encryption_keys.wrapped_key', [row['id'] as Uint8List]),
        wrapped,
      );
      if (key == null) continue;
      if (key.length != dataKeySize) _fail(AmqhoraErrorCode.corrupt, 'The data key has ${key.length} bytes');
      return (DataKey(Uint8List.fromList(keyId), key), row);
    }
    _fail(AmqhoraErrorCode.wrongKey, 'The password or key unlocks nothing');
  }

  /// Checks the Argon2id parameters from a file, which is untrusted: rule R10.
  static (Uint8List, int, int) _argon2Params(Object? bytes) {
    try {
      final p = jsonDecode(utf8.decode(bytes as Uint8List)) as Map<String, Object?>;
      final salt = _hexToBytes(p['salt'] as String);
      final memory = p['memory_kib'] as int, passes = p['passes'] as int;
      if (salt.length == saltSize &&
          p['lanes'] is int &&
          p['lanes'] == 1 &&
          memory >= 8 &&
          memory <= maxArgon2MemoryKiB &&
          passes >= 1 &&
          passes <= maxArgon2Passes) {
        return (salt, memory, passes);
      }
    } on Object {
      // reported below
    }
    _fail(AmqhoraErrorCode.corrupt, 'Invalid kdf_params');
  }

  void _lock() {
    _enter();
    _keyHeld?.wipe();
    _keyHeld = null;
  }

  void _removeKey(NodeId id) => _transaction(() {
    _checkRemoveKey(id);
    _run('DELETE FROM encryption_keys WHERE id = ?', [id.bytes]);
  });

  /// Order: SPECIFICATION 3.3, `remove_key`.
  void _checkRemoveKey(NodeId id) {
    _ensure(
      _flag('SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?)', [id.bytes]),
      AmqhoraErrorCode.notFound,
      'No key $id',
    );
    _ensure(_key != null, AmqhoraErrorCode.locked, _locked);
    _ensure(
      _int('SELECT count(*) FROM encryption_keys', []) > 1,
      AmqhoraErrorCode.lastKey,
      'The last password or key cannot be removed',
    );
  }

  List<AmqhoraKeyInfo> _keys() => _transaction(write: false, () {
    return [
      for (final row in _exact(
        'SELECT id, key_id, kdf, CAST(kdf_params AS BLOB) AS kdf_params, ${exactColumn('label')}, created_at '
        'FROM encryption_keys ORDER BY id',
      ).map(_keyRow))
        AmqhoraKeyInfo(
          id: _id(row['id']),
          keyId: _id(row['key_id']),
          kdf: row['kdf'] as String,
          label: row['label'] as String?,
          createdAt: _time(row['created_at']),
        ),
    ];
  });

  Sodium get _sodium => _sodiumOrNull ?? Sodium.instance;

  /// Whether the file holds a password or key.
  bool get _fileHasKeys => _flag('SELECT EXISTS (SELECT 1 FROM encryption_keys)', []);

  /// Whether the container has a key: unlocked, or a password or key in the
  /// file. A check that needs the key fails with `NOT_ENCRYPTED` without
  /// one, then with `LOCKED` while locked.
  bool get _hasKey => _key != null || _fileHasKeys;

  static const _noKeys = 'The container has no key; add a password or key first';
  static const _locked = 'The container is locked';

  /// Seals with the data key and a nonce from the random source.
  Uint8List _seal(Uint8List context, List<int> plain) => _sealWith(_key!, context, plain);

  /// Seals with [key] and a nonce from the random source.
  Uint8List _sealWith(DataKey key, Uint8List context, List<int> plain) =>
      sealWith(_sodium, _random.bytes(nonceSize), key.seal, key.id, context, Uint8List.fromList(plain));

  /// A value sealed with the data key: `LOCKED` without it, `CORRUPT` if it
  /// does not open.
  Uint8List _open(Uint8List context, Uint8List sealed) => _openWith(_key, context, sealed);

  /// A value sealed with [key]: `LOCKED` without one, `CORRUPT` if it does
  /// not open.
  Uint8List _openWith(DataKey? key, Uint8List context, Uint8List sealed) {
    if (key == null) _fail(AmqhoraErrorCode.locked, _locked);
    return openWith(_sodium, key.seal, key.id, context, sealed) ??
        _fail(AmqhoraErrorCode.corrupt, 'A sealed value does not open');
  }

  /// Text that may be sealed; `null` if it is sealed and the container locked.
  String? _openText(Uint8List context, Object? value) => _openTextWith(_key, context, value);

  /// Text that may be sealed with [key]; `null` if it is sealed and [key] is
  /// `null`.
  String? _openTextWith(DataKey? key, Uint8List context, Object? value) {
    if (value == null || value is String) return value as String?;
    if (value is! Uint8List) _fail(AmqhoraErrorCode.corrupt, 'Unexpected ${value.runtimeType}');
    if (key == null) return null;
    try {
      return decodeUtf8(_openWith(key, context, value));
    } on FormatException {
      _fail(AmqhoraErrorCode.corrupt, 'Sealed text is not valid UTF-8');
    }
  }

  /// A comment or author: like [_openText], but empty text, sealed or not,
  /// counts as none (SPECIFICATION 2.3).
  String? _openNote(Uint8List context, Object? value) => _openNoteWith(_key, context, value);

  String? _openNoteWith(DataKey? key, Uint8List context, Object? value) {
    final text = _openTextWith(key, context, value);
    return text == null || text.isEmpty ? null : text;
  }

  /// A node's name as stored (text, or sealed in node [id]); `null` if it is
  /// sealed and the container locked. A sealed name that does not decrypt to
  /// a valid name (SPECIFICATION 2.2) is damage: the schema cannot check it.
  String? _openName(Uint8List id, Object? value) => _openNameWith(_key, id, value);

  String? _openNameWith(DataKey? key, Uint8List id, Object? value) {
    final name = _openTextWith(key, sealContext('nodes.name', [id]), value);
    if (value is Uint8List && name != null && !isValidName(name)) {
      _fail(AmqhoraErrorCode.corrupt, 'A sealed name is not a valid name');
    }
    return name;
  }

  /// The MAC of a name; `null` while locked.
  Uint8List? _nameMac(String name) => _nameMacWith(_key, name);

  static Uint8List? _nameMacWith(DataKey? key, String name) =>
      key == null ? null : hmacSha256(key.name, utf8.encode(name));

  // ---------------------------------------------------------------------------
  // Helpers

  int _now() => _clock.now().millisecondsSinceEpoch;

  /// The message of `INVALID_NAME`. The name may be one to seal: messages
  /// never hold names.
  static String _invalidName(String name) => 'Invalid name (${utf8Length(name)} UTF-8 bytes)';

  /// Whether a node, version, signature or key wrapping has the ID.
  bool _idUsed(NodeId id) => _flag(
    'SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?1) OR EXISTS (SELECT 1 FROM versions WHERE id = ?1) '
    'OR EXISTS (SELECT 1 FROM signatures WHERE id = ?1) OR EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?1)',
    [id.bytes],
  );

  /// Whether the ID belonged to a purged node or version.
  bool _idBuried(NodeId id) => _flag('SELECT EXISTS (SELECT 1 FROM tombstones WHERE id = ?)', [id.bytes]);

  AmqhoraNode _existing(NodeId id) => _nodeOrNull(id) ?? _fail(AmqhoraErrorCode.notFound, 'No node $id');

  /// Runs [body] in a transaction: `BEGIN IMMEDIATE` for changes, a deferred
  /// one for reads, or a savepoint inside a transaction the caller opened.
  T _transaction<T>(T Function() body, {bool write = true}) {
    final db = _db;
    if (_transactionDepth++ == 0) _transactionSerial++;
    try {
      return _inTransaction(db, _run, body, write: write);
    } finally {
      _transactionDepth--;
    }
  }

  /// [_transaction] on [db], whose statements [run] runs; rolled back if
  /// [body] throws.
  static T _inTransaction<T>(
    CommonDatabase db,
    void Function(String sql) run,
    T Function() body, {
    required bool write,
  }) {
    final nested = !db.autocommit;
    run(nested ? 'SAVEPOINT amqhora' : (write ? 'BEGIN IMMEDIATE' : 'BEGIN DEFERRED'));
    try {
      final result = body();
      run(nested ? 'RELEASE amqhora' : 'COMMIT');
      return result;
    } catch (_) {
      if (nested && !db.autocommit) {
        run('ROLLBACK TO amqhora');
        run('RELEASE amqhora');
      } else if (!nested && !db.autocommit) {
        run('ROLLBACK');
      }
      rethrow;
    }
  }

  /// Changes columns of one node and counts the change.
  void _modify(NodeId id, Map<String, Object?> columns) {
    final assignments = columns.keys.map((c) => '$c = ?').join(', ');
    _run('UPDATE nodes SET $assignments, change_count = $_nextChangeCount WHERE id = ?', [...columns.values, id.bytes]);
  }

  /// The rows of [sql]. Stored text that is not valid UTF-8 is damage:
  /// `CORRUPT` where it is read.
  ResultSet _select(String sql, [List<Object?> parameters = const []]) => _utf8OrCorrupt(() => _query(sql, parameters));

  /// [selectExact] on this container, with the rule of [_select].
  List<Map<String, Object?>> _exact(String sql, [List<Object?> parameters = const []]) =>
      _utf8OrCorrupt(() => exactRows(_query(sql, parameters)));

  /// Prepared statements by their SQL, so that each is compiled once (one
  /// statement each). Every use runs a statement to its end or resets it, so
  /// none stays active: none holds a read lock, keeps a transaction open or
  /// stops a `VACUUM`. SQLite compiles a statement again by itself when the
  /// schema changes; [_clearStatements] frees them all.
  final _statements = <String, CommonPreparedStatement>{};

  /// At most this many statements are kept; SQL built at run time (staging
  /// tables, column lists) would otherwise collect without end.
  static const _maxStatements = 256;

  CommonPreparedStatement _statement(String sql) {
    final cached = _statements[sql];
    if (cached != null) return cached;
    if (_statements.length >= _maxStatements) _clearStatements();
    return _statements[sql] = _db.prepare(sql, persistent: true, checkNoTail: true);
  }

  /// Resets [statement] and drops the copies SQLite keeps of the text and
  /// blobs bound to it: a cached statement must hold neither memory nor
  /// what it was given (a chunk of content, a name) until its next use.
  void _release(CommonPreparedStatement statement, List<Object?> parameters) {
    statement.reset();
    for (var i = 0; i < parameters.length; i++) {
      final p = parameters[i];
      if (p is List<int> || p is String) statement.raw.bindNull(i + 1);
    }
  }

  /// The rows of [sql], with a cached statement.
  ResultSet _query(String sql, List<Object?> parameters) {
    final statement = _statement(sql);
    try {
      return statement.select(parameters);
    } finally {
      _release(statement, parameters);
    }
  }

  /// Runs one statement of [sql], with a cached statement.
  void _run(String sql, [List<Object?> parameters = const []]) {
    final statement = _statement(sql);
    try {
      statement.execute(parameters);
    } finally {
      _release(statement, parameters);
    }
  }

  /// Frees every cached statement: before the connection closes, and after
  /// the schema changed.
  void _clearStatements() {
    for (final statement in _statements.values) {
      statement.close();
    }
    _statements.clear();
  }

  bool _flag(String sql, List<Object?> parameters) => _select(sql, parameters).first.values.first == 1;

  /// Whether a node in [parent] that is not soft-deleted, other than
  /// [except], has the [plain] name or, sealed, the [mac]. Either may be
  /// `null`: while locked only sealed names compare, by their MACs.
  bool _nameTaken(NodeId parent, String? plain, Uint8List? mac, NodeId except) => _flag(
    'SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? '
    "AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?))",
    [parent.bytes, except.bytes, plain, mac],
  );

  /// What [_nameTaken] compares for a node's current name.
  (String?, Uint8List?) _ownName(AmqhoraNode n) {
    if (!n.isNameSealed) return (n.name, _nameMac(n.name));
    return (_key == null ? null : n.name, n.nameMac);
  }

  /// Whether a node in [parent] other than [except] and not soft-deleted
  /// has a name of the other kind than [sealed] (plain or sealed): comparing
  /// a name with it needs the key.
  bool _otherKindOfName(NodeId parent, bool sealed, {required NodeId except}) => _flag(
    'SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? '
    "AND (typeof(name) = 'blob') <> ?)",
    [parent.bytes, except.bytes, sealed ? 1 : 0],
  );

  /// The name and name_mac columns of a node's name.
  (Object, Uint8List?) _storedName(NodeId id, String name, bool sealed) {
    if (!sealed) return (name, null);
    return (_seal(sealContext('nodes.name', [id.bytes]), utf8.encode(name)), _nameMac(name));
  }

  /// Whether [id] is [of] or one of its ancestors.
  bool _isAncestorOrSelf(NodeId id, {required NodeId of}) => _flag(
    'WITH RECURSIVE up(id) AS ('
    '  SELECT ?1'
    '  UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL'
    ') SELECT EXISTS (SELECT 1 FROM up WHERE id = ?2)',
    [of.bytes, id.bytes],
  );

  int _int(String sql, List<Object?> parameters) => _select(sql, parameters).first.values.first as int;

  /// How many ancestors [id] has; stops counting past [maxDepth].
  int _depth(NodeId id) => _int(
    'WITH RECURSIVE up(id, depth) AS ('
    '  SELECT ?, 0'
    '  UNION ALL SELECT n.parent_id, up.depth + 1 FROM nodes n JOIN up ON n.id = up.id'
    '  WHERE n.parent_id IS NOT NULL AND up.depth <= $maxDepth'
    ') SELECT max(depth) FROM up',
    [id.bytes],
  );

  /// How many levels the subtree of [id] reaches below it; stops counting
  /// past [maxDepth].
  int _height(NodeId id) => _int(_heightSql, [id.bytes]);

  bool _subtreeHasNonDeletable(NodeId id) => _flag(_nonDeletableSql, [id.bytes]);

  /// Every column of `nodes`, text exact (read with [selectExact]). `role`
  /// is the app's: its bytes as they are, `role_is_text` says whether it is
  /// text; only merging copies it.
  static final _nodeSelect =
      'SELECT id, parent_id, type, ${exactColumn('name')}, name_mac, '
      "CASE typeof(role) WHEN 'text' THEN CAST(role AS BLOB) ELSE role END AS role, typeof(role) = 'text' AS role_is_text, "
      'head_version_id, '
      'keep_copies, is_writable, is_deletable, change_count, created_at, updated_at, changed_at, deleted_at FROM nodes';

  AmqhoraNode _nodeFromRow(Map<String, Object?> row) {
    _checkNodeRow(row);
    return AmqhoraNode(
      id: _id(row['id']),
      parent: row['parent_id'] == null ? null : _id(row['parent_id']),
      kind: NodeKind.fromValue(row['type'] as String),
      name: _openName(row['id'] as Uint8List, row['name']) ?? '',
      isNameSealed: row['name'] is Uint8List,
      nameMac: row['name_mac'] as Uint8List?,
      head: row['head_version_id'] == null ? null : _id(row['head_version_id']),
      isWritable: row['is_writable'] == 1,
      isDeletable: row['is_deletable'] == 1,
      keepCopies: row['keep_copies'] as int?,
      changeCount: row['change_count'] as int,
      createdAt: _time(row['created_at']),
      updatedAt: _time(row['updated_at']),
      changedAt: _time(row['changed_at']),
      deletedAt: row['deleted_at'] == null ? null : _time(row['deleted_at']),
    );
  }
}

/// The recursive step of a walk down a subtree `down(id)`: the children
/// of a node, found with the index `nodes_parent`.
const _childrenStep = 'SELECT n.id FROM down JOIN nodes n ON n.parent_id = down.id';

const _heightSql =
    'WITH RECURSIVE down(id, depth) AS ('
    '  SELECT ?, 0'
    '  UNION ALL SELECT n.id, down.depth + 1 FROM down JOIN nodes n ON n.parent_id = down.id'
    '  WHERE down.depth <= $maxDepth'
    ') SELECT max(depth) FROM down';

const _nonDeletableSql =
    'WITH RECURSIVE down(id) AS ('
    '  SELECT ?'
    '  UNION $_childrenStep'
    ') SELECT EXISTS (SELECT 1 FROM down CROSS JOIN nodes n ON n.id = down.id WHERE n.is_deletable = 0)';

/// For tests only: runs in [AmqhoraContainer.merge] after both copies are
/// loaded, before anything is written.
@visibleForTesting
void Function()? mergeLoadedForTesting;

/// For tests only: runs at the end of [AmqhoraContainer.close], which
/// throws what it throws.
@visibleForTesting
void Function()? closeForTesting;

/// For tests only: runs after each derivation [AmqhoraEncryption.unlock]
/// makes with no lock held, before it checks the wrapping again.
@visibleForTesting
void Function()? unlockDerivedForTesting;

/// For tests only, not exported: the queries that walk down a subtree, to
/// check their query plans.
@visibleForTesting
const subtreeWalksForTesting = [
  _heightSql,
  _nonDeletableSql,
  _unreachableSql,
  'WITH RECURSIVE down(id) AS (SELECT ? UNION $_childrenStep) SELECT id FROM down',
];

String _hex(Object? bytes) {
  final b = bytes as Uint8List;
  final out = Uint8List(b.length * 2);
  for (var i = 0; i < b.length; i++) {
    out[2 * i] = _hexDigits[b[i] >> 4];
    out[2 * i + 1] = _hexDigits[b[i] & 0xf];
  }
  return String.fromCharCodes(out);
}

final _hexDigits = '0123456789abcdef'.codeUnits;

bool _sameBytes(Uint8List a, Uint8List b) => _compareBytes(a, b) == 0;

/// Byte strings in lexicographic order.
int _compareBytes(List<int> a, List<int> b) {
  for (var i = 0; i < a.length && i < b.length; i++) {
    if (a[i] != b[i]) return a[i].compareTo(b[i]);
  }
  return a.length.compareTo(b.length);
}

/// A version string with its last number one larger: `1.2` gives `1.3`. The
/// numbers are digit strings of any length (the schema forbids leading
/// zeros), so nothing overflows.
String _incrementLabel(String label) {
  final dot = label.lastIndexOf('.');
  final digits = label.substring(dot + 1).codeUnits.toList();
  var i = digits.length - 1;
  for (; i >= 0 && digits[i] == 0x39; i--) {
    digits[i] = 0x30;
  }
  if (i < 0) {
    digits.insert(0, 0x31);
  } else {
    digits[i]++;
  }
  return '${label.substring(0, dot + 1)}${String.fromCharCodes(digits)}';
}

/// Compares two numbers written as digit strings without leading zeros.
int _compareNumbers(String a, String b) => a.length != b.length ? a.length.compareTo(b.length) : a.compareTo(b);

/// SQL for `change_count` one larger, wrapping from the largest 64-bit
/// integer to the smallest (two's complement) instead of failing with
/// SQLite's integer overflow.
const _nextChangeCount =
    'CASE WHEN change_count = 9223372036854775807 THEN -9223372036854775808 ELSE change_count + 1 END';

/// A salt and the key a password derives with it.
typedef _Derived = ({Uint8List salt, Uint8List kek});

/// A wrapping of the data key as `encryption_keys` stores it.
typedef _Wrapping = ({String kdf, String? params, Uint8List wrapped});

Never _fail(AmqhoraErrorCode code, String message) => throw AmqhoraException(code, message);

/// One check of an operation: fails with [code] unless [ok].
void _ensure(bool ok, AmqhoraErrorCode code, String message) {
  if (!ok) _fail(code, message);
}

/// One check of an operation: [value], or fails with [code] if it is `null`.
T _need<T extends Object>(T? value, AmqhoraErrorCode code, String message) => value ?? _fail(code, message);

/// What [AmqhoraContainer._checkWrite] finds for a new version: the file, its
/// head (the new version's parent), the new version's string, whether it is
/// sealed and its media type.
typedef _WritePlan = ({NodeId file, VersionId? head, String label, bool sealed, String mediaType});

/// Whether a version is sealed under [sealing], given whether the version it
/// is like is ([current]).
bool _resolve(Sealing sealing, bool current) => switch (sealing) {
  Sealing.likeCurrent => current,
  Sealing.sealed => true,
  Sealing.plain => false,
};

/// The explicit choice that [sealed] resolved to.
Sealing _sealingOf(bool sealed) => sealed ? Sealing.sealed : Sealing.plain;

/// [read], with stored text that is not valid UTF-8 (a [FormatException] of
/// the decoder) as `CORRUPT`.
T _utf8OrCorrupt<T>(T Function() read) {
  try {
    return read();
  } on FormatException catch (e) {
    _fail(AmqhoraErrorCode.corrupt, 'Stored text is not valid UTF-8: ${e.message}');
  }
}

/// A stored ID; one that is not 16 bytes is damage (`CORRUPT`).
NodeId _id(Object? value) => value is Uint8List && value.length == 16
    ? NodeId.fromBytes(value)
    : _fail(AmqhoraErrorCode.corrupt, 'A stored ID is not 16 bytes');

int _time(Object? ms) => ms as int;

/// Hex digits only (no sign, no space, an even count); a [FormatException]
/// otherwise.
Uint8List _hexToBytes(String hex) {
  if (!_hexPairs.hasMatch(hex)) throw FormatException('Not hex', hex);
  return Uint8List.fromList([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);
}

final _hexPairs = RegExp(r'^(?:[0-9a-fA-F]{2})*$');

/// Whether a table may be added to a container (rule R12): its name starts
/// with `x_` (app data) or `cache_` (derived data).
bool isExtensionTable(String name) => name.startsWith('x_') || name.startsWith('cache_');

/// Whether a table is `cache_search` or one of its shadow tables, which no
/// statement of an app's callback may touch ([AmqhoraWriteTransaction]).
bool _isSearchTable(String name) => name == 'cache_search' || name.startsWith('cache_search_');

/// The full sync of [AmqhoraContainer.open] on [db].
void _setFullSync(CommonDatabase db) => db
  ..execute('PRAGMA fullfsync = ON')
  ..execute('PRAGMA checkpoint_fullfsync = ON');

/// The library's own connection of [c], for this package's tests.
@visibleForTesting
CommonDatabase connectionForTesting(AmqhoraContainer c) => c._db;

/// What [AmqhoraContainer.openAppDatabase] opens: the container's file
/// (`null` in memory), whether it is read-only, and whether the container's
/// connection syncs fully (read from the connection, which also covers a
/// database the app opened with the pragma set). A record, so that
/// `AmqhoraIsolate` can send it to the isolate that opens the database.
({String? file, bool readOnly, bool fullSync}) appDatabaseTarget(AmqhoraContainer c) => (
  file: _fileOf(c._db),
  readOnly: _queryOnly(c._db),
  fullSync: c._db.select('PRAGMA fullfsync').first.columnAt(0) == 1,
);

/// Opens the app's database on [target] ([AmqhoraContainer.openAppDatabase]).
Database openAppDatabaseAt(({String? file, bool readOnly, bool fullSync}) target, {bool wal = false}) {
  final file = target.file;
  if (file == null) throw StateError('A container in memory has no file to connect to');
  if (wal && target.readOnly) throw StateError('A read-only container cannot put its file in WAL mode');
  final db = sqlite3.open(file, mode: target.readOnly ? OpenMode.readOnly : OpenMode.readWrite);
  try {
    db.config.doubleQuotedStringLiterals = true; // SQLite's default, as on the container's connection
    db.execute('PRAGMA foreign_keys = ON');
    db.execute('PRAGMA trusted_schema = OFF');
    db.execute('PRAGMA busy_timeout = 5000');
    if (target.fullSync) _setFullSync(db);
    if (target.readOnly) db.execute('PRAGMA query_only = ON');
    if (wal) {
      // the switch, then a read: only a read opens the WAL and takes the lock
      // that tells a closing connection this one is here
      final mode = db.select('PRAGMA journal_mode = WAL').first.columnAt(0) as String;
      if (mode.toLowerCase() != 'wal') throw StateError('The file stays in journal mode $mode');
      db.select('SELECT count(*) FROM meta');
    }
  } catch (_) {
    db.close();
    rethrow;
  }
  return db;
}

/// The file of [db]'s main database, or `null` in memory.
String? _fileOf(CommonDatabase db) {
  for (final row in db.select('PRAGMA database_list')) {
    if (row['name'] == 'main') {
      final file = row['file'] as String?;
      return file == null || file.isEmpty ? null : file;
    }
  }
  return null;
}

/// Whether [db] has `query_only` on, as a container opened read-only has.
bool _queryOnly(CommonDatabase db) => db.select('PRAGMA query_only').first.columnAt(0) == 1;

/// Switches the file at [path] back from WAL to `journal_mode = DELETE`
/// (rule R6), if no other connection has it open: it never waits, and leaves
/// the file as it is when the switch fails, for the last one to close.
void _switchFromWal(String path) {
  Database? db;
  try {
    db = sqlite3.open(path, mode: OpenMode.readWrite);
    db.execute('PRAGMA busy_timeout = 0');
    final mode = db.select('PRAGMA journal_mode').first.columnAt(0);
    if (mode is String && mode.toLowerCase() == 'wal') db.select('PRAGMA journal_mode = DELETE');
  } catch (_) {
    // busy: another connection has the file; it stays in WAL mode
  } finally {
    db?.close();
  }
}
