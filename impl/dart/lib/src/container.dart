import 'dart:convert';
import 'dart:io';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:sqlite3/common.dart';
import 'package:sqlite3/sqlite3.dart' show OpenMode, sqlite3;

import 'chains.dart';
import 'cms.dart';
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
    this._db,
    this._clock,
    this._ids,
    this._ownsDatabase,
    this.info,
    this._sodiumOrNull,
    this._random,
    this._argon2MemoryKiB,
    this._argon2Passes,
  );

  final CommonDatabase _db;
  final Clock _clock;
  final IdSource _ids;
  final bool _ownsDatabase;
  final Sodium? _sodiumOrNull;
  final RandomSource _random;
  final int _argon2MemoryKiB;
  final int _argon2Passes;

  /// The data key; `null` while locked.
  DataKey? _key;

  /// What the format records about this container. It never changes.
  final ContainerInfo info;

  /// Turns an empty database into a new container.
  ///
  /// The container's own ID and every new node and version ID come from [ids]
  /// (UUIDv7 by default), all times from [clock]. [createdBy] names the app
  /// (default: `amqhora-dart <packageVersion>`). Content is stored in chunks of
  /// [chunkSize] bytes (1 byte to 64 MiB); an app may fix it for its file
  /// format. [documentType] says which kind of app document this is, e.g.
  /// `application/vnd.example.project`.
  ///
  /// Signatures and field encryption use [sodium] (by default
  /// [Sodium.instance], loaded on first use); random bytes come from [random], and new
  /// passwords cost [argon2MemoryKiB] and [argon2Passes] (lower them only for
  /// tests; the cost is stored with each password).
  ///
  /// With [ownsDatabase], [close] closes [db].
  static AmqhoraContainer create(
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
    _configure(db);
    // No effect inside a transaction, so before it; the schema repeats it. On
    // a database that was written to before (even if it is empty now) the
    // setting needs a VACUUM, which WAL mode does not allow.
    db.execute('PRAGMA auto_vacuum = INCREMENTAL');
    if (db.select('PRAGMA auto_vacuum').first.values.first != 2) db.execute('VACUUM');
    if (db.select('PRAGMA auto_vacuum').first.values.first != 2) {
      throw ArgumentError.value(db, 'db', 'Cannot turn on incremental auto-vacuum (WAL mode?)');
    }
    _inTransaction(db, 'BEGIN IMMEDIATE', () {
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
      _readInfo(meta),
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
  static AmqhoraContainer open(
    CommonDatabase db, {
    Clock clock = const SystemClock(),
    IdSource? ids,
    bool ownsDatabase = false,
    Sodium? sodium,
    RandomSource? random,
    int argon2MemoryKiB = defaultArgon2MemoryKiB,
    int argon2Passes = defaultArgon2Passes,
  }) {
    // the reader limits of R10: a password must open in every reader
    RangeError.checkValueInInterval(argon2MemoryKiB, 8, maxArgon2MemoryKiB, 'argon2MemoryKiB');
    RangeError.checkValueInInterval(argon2Passes, 1, maxArgon2Passes, 'argon2Passes');
    _configure(db);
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
      if (db.select('PRAGMA quick_check').first.values.first != 'ok') {
        _fail(AmqhoraErrorCode.corrupt, 'PRAGMA quick_check found damage');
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
    final info = _readInfo(meta);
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

  /// Rules R9 and R12 of the format (README section 5): every object of the canonical
  /// schema is there and unchanged (comments and white space aside), but
  /// the [optimisationIndexes] may be missing, and every other object is an
  /// extension table `x_…` or an index on one.
  static void _checkSchema(CommonDatabase db) {
    final found = <String, (String, String)>{};
    // exact names: a leading U+FEFF must not make a name look canonical
    final rows = selectExact(
      db,
      'SELECT ${exactColumn('type')}, ${exactColumn('name')}, ${exactColumn('tbl_name')}, ${exactColumn('sql')} '
      'FROM sqlite_schema',
    );
    for (final row in rows) {
      final (type, name, table) = ('${row['type']}', '${row['name']}', '${row['tbl_name']}');
      final sql = row['sql'] as String?;
      if (_canonical.containsKey(name)) {
        if (found.containsKey(name)) _fail(AmqhoraErrorCode.notAContainer, 'Schema object $name appears twice');
        found[name] = (type, normalizeSql(sql ?? ''));
      } else if (sql == null && type == 'index' && _canonical.containsKey(table)) {
        // SQLite's own index for a UNIQUE or PRIMARY KEY constraint
      } else if (type == 'table' && sql != null && sqliteInternalTables[name] == normalizeSql(sql)) {
        // SQLite's own table for AUTOINCREMENT or ANALYZE
      } else if (!((type == 'table' || type == 'index') && table.startsWith('x_'))) {
        _fail(AmqhoraErrorCode.notAContainer, 'Unknown $type $name');
      }
    }
    for (final MapEntry(key: name, value: expected) in _canonical.entries) {
      if (found[name] == null && optimisationIndexes.contains(name)) continue;
      if (found[name] != expected) _fail(AmqhoraErrorCode.notAContainer, 'Schema object $name is missing or changed');
    }
  }

  /// Checks and parses the `meta` table; anything missing or malformed means
  /// the database is not a container.
  static ContainerInfo _readInfo(Map<String, String> meta) {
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
    );
  }

  /// Settings every connection needs; SQLite does not store them in the file.
  /// `foreign_keys` has no effect inside a transaction, so the caller must
  /// not have one open.
  static void _configure(CommonDatabase db) {
    if (!db.autocommit) {
      throw StateError('Create or open a container outside a transaction');
    }
    makeDefensive(db); // rule R10
    db.execute('PRAGMA foreign_keys = ON');
    db.execute('PRAGMA trusted_schema = OFF');
    db.execute('PRAGMA secure_delete = ON');
    // Wait up to 5 s for another connection's write instead of failing at once.
    db.execute('PRAGMA busy_timeout = 5000');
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

  /// Frees the statements the container keeps prepared, and closes the
  /// database if this container owns it.
  void close() {
    _clearStatements();
    if (_ownsDatabase) _db.close();
  }

  // ---------------------------------------------------------------------------
  // App properties

  /// The app's own container metadata, sorted by key. Changes to the map do
  /// not change the container; use [setProperty].
  Map<String, String> get properties => {
    for (final row in _exact('$_propertySelect ORDER BY key')) row['key'] as String: row['value'] as String,
  };

  /// The value of one app property, or `null`.
  String? property(String key) => _exact('$_propertySelect WHERE key = ?', [key]).firstOrNull?['value'] as String?;

  static final _propertySelect = 'SELECT ${exactColumn('key')}, ${exactColumn('value')} FROM container_properties';

  /// Sets an app property. Keys have 1 to 255 UTF-8 bytes, values at most
  /// 64 KiB; otherwise this throws `INVALID_PROPERTY`.
  void setProperty(String key, String value) {
    final keyLength = utf8Length(key);
    final valueLength = utf8Length(value);
    if (keyLength == null || keyLength < 1 || keyLength > maxPropertyKeyBytes) {
      _fail(AmqhoraErrorCode.invalidProperty, 'Invalid property key "$key"');
    }
    if (valueLength == null || valueLength > maxPropertyValueBytes) {
      _fail(AmqhoraErrorCode.invalidProperty, 'Invalid value for property "$key"');
    }
    _transaction(() => _run('INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)', [key, value]));
  }

  /// Removes an app property; nothing happens if it does not exist.
  void removeProperty(String key) => _transaction(() => _run('DELETE FROM container_properties WHERE key = ?', [key]));

  // ---------------------------------------------------------------------------
  // Reading the tree

  /// The root folder.
  AmqhoraNode get root => node(NodeId.root)!;

  /// The node with this ID, also if it is in the trash, or `null`.
  AmqhoraNode? node(NodeId id) {
    final row = _exact('$_nodeSelect WHERE id = ?', [id.bytes]).firstOrNull;
    return row == null ? null : _nodeFromRow(row);
  }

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

  /// Whether a node is in the trash: soft-deleted itself, or inside a
  /// soft-deleted folder.
  bool isInTrash(NodeId id) => _flag(
    'WITH RECURSIVE up(id) AS ('
    '  SELECT ?'
    '  UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL'
    ') SELECT EXISTS (SELECT 1 FROM up JOIN nodes n ON n.id = up.id WHERE n.deleted_at IS NOT NULL)',
    [id.bytes],
  );

  /// The node at a `/`-separated path from the root, e.g. `Docs/readme.md`,
  /// or `null`. Only nodes outside the trash are found. The empty path is the
  /// root; empty parts are skipped. Throws `LOCKED` if the node could be one
  /// with a sealed name.
  AmqhoraNode? nodeAt(String path) => _transaction(write: false, () {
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
        return null;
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

  /// Creates a folder in [parent] (the root by default) and returns its ID.
  /// With [sealedName], its name is sealed, now and after every rename; that
  /// needs the container unlocked (`NOT_ENCRYPTED` without any key, `LOCKED`).
  NodeId createFolder(String name, {NodeId? parent, bool sealedName = false}) =>
      _create(NodeKind.folder, parent ?? NodeId.root, name, sealedName);

  /// Creates a file without content in [parent] (the root by default) and
  /// returns its ID. [write] adds content. [sealedName] as for [createFolder].
  NodeId createFile(String name, {NodeId? parent, bool sealedName = false}) =>
      _create(NodeKind.file, parent ?? NodeId.root, name, sealedName);

  NodeId _create(NodeKind kind, NodeId parent, String name, bool sealed) {
    final id = _ids.next();
    final now = _now();
    _transaction(() => _createBody(kind, id, parent, name, sealed, now));
    return id;
  }

  /// What [_create] does inside its transaction.
  void _createBody(NodeKind kind, NodeId id, NodeId parent, String name, bool sealed, int now) {
    _checkNewId(id);
    _checkName(name);
    final p = node(parent) ?? _fail(AmqhoraErrorCode.notFound, 'No parent $parent');
    if (p.isFile) _fail(AmqhoraErrorCode.notAFolder, 'Node $parent is a file');
    if (isInTrash(parent)) _fail(AmqhoraErrorCode.inTrash, 'The parent is in the trash');
    _keyForName(sealed, parent, sealed, id);
    if (_nameTaken(parent, name, _nameMac(name), id)) _fail(AmqhoraErrorCode.nameTaken, 'The name exists in $parent');
    if (_depth(parent) + 1 > maxDepth) _fail(AmqhoraErrorCode.nestedTooDeep, 'More than $maxDepth levels deep');
    final (value, mac) = _storedName(id, name, sealed);
    _run(
      'INSERT INTO nodes (id, parent_id, type, name, name_mac, created_at, updated_at, changed_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      [id.bytes, parent.bytes, kind.value, value, mac, now, now, now],
    );
  }

  /// Renames a node. A soft-deleted node may take a name that is in use.
  void rename(NodeId id, String name) {
    final now = _now();
    _transaction(() {
      final n = _existing(id);
      if (n.isRoot) _fail(AmqhoraErrorCode.isRoot, 'The root has no name');
      _checkName(name);
      // a sealed name is sealed again
      if (n.isNameSealed || !n.isDeleted) _keyForName(n.isNameSealed, n.parent!, n.isNameSealed, id);
      if (!n.isDeleted && _nameTaken(n.parent!, name, _nameMac(name), id)) {
        _fail(AmqhoraErrorCode.nameTaken, 'The name exists in ${n.parent}');
      }
      if (n.name == name) return;
      final (value, mac) = _storedName(id, name, n.isNameSealed);
      _modify(id, {'name': value, 'name_mac': mac, 'changed_at': now});
    });
  }

  /// Moves a node into the folder [into], which must not be in the trash.
  void move(NodeId id, {required NodeId into}) {
    final now = _now();
    _transaction(() {
      final n = _existing(id);
      if (n.isRoot) _fail(AmqhoraErrorCode.isRoot, 'The root cannot be moved');
      final p = node(into) ?? _fail(AmqhoraErrorCode.notFound, 'No folder $into');
      if (p.isFile) _fail(AmqhoraErrorCode.notAFolder, 'Node $into is a file');
      if (_isAncestorOrSelf(id, of: into)) _fail(AmqhoraErrorCode.cycle, 'A folder cannot move into itself');
      if (isInTrash(into)) _fail(AmqhoraErrorCode.inTrash, 'The target folder is in the trash');
      if (!n.isDeleted) {
        _keyForName(false, into, n.isNameSealed, id);
        final (plain, mac) = _ownName(n);
        if (_nameTaken(into, plain, mac, id)) {
          _fail(AmqhoraErrorCode.nameTaken, 'The name of $id exists in $into');
        }
      }
      if (_depth(into) + 1 + _height(id) > maxDepth) {
        _fail(AmqhoraErrorCode.nestedTooDeep, 'The moved nodes would be more than $maxDepth levels deep');
      }
      if (n.parent == into) return;
      _modify(id, {'parent_id': into.bytes, 'changed_at': now});
    });
  }

  /// Moves a node to the trash. Everything inside it goes with it. Throws
  /// `IN_TRASH` only if the node itself is soft-deleted already.
  void softDelete(NodeId id) {
    final now = _now();
    _transaction(() {
      final n = _existing(id);
      if (n.isRoot) _fail(AmqhoraErrorCode.isRoot, 'The root cannot be deleted');
      if (n.isDeleted) _fail(AmqhoraErrorCode.inTrash, 'Already in the trash');
      if (_subtreeHasNonDeletable(id)) {
        _fail(AmqhoraErrorCode.notDeletable, 'The node or something inside it is not deletable');
      }
      _modify(id, {'deleted_at': now, 'changed_at': now});
    });
  }

  /// Undoes a soft delete, under [newName] if given. Throws `NOT_IN_TRASH`
  /// unless the node itself is soft-deleted.
  void restore(NodeId id, {String? newName}) {
    final now = _now();
    _transaction(() {
      final n = _existing(id);
      if (n.isRoot) _fail(AmqhoraErrorCode.isRoot, 'The root is never in the trash');
      if (!n.isDeleted) _fail(AmqhoraErrorCode.notInTrash, 'Not soft-deleted');
      // the stored name is valid; a sealed one reads as empty while locked
      if (newName != null) _checkName(newName);
      // a new name of a sealed node is sealed
      _keyForName(newName != null && n.isNameSealed, n.parent!, n.isNameSealed, id);
      final (plain, mac) = newName == null ? _ownName(n) : (newName, _nameMac(newName));
      if (_nameTaken(n.parent!, plain, mac, id)) _fail(AmqhoraErrorCode.nameTaken, 'The name exists in ${n.parent}');
      if (newName == null) {
        _modify(id, {'deleted_at': null, 'changed_at': now});
      } else {
        final (value, mac) = _storedName(id, newName, n.isNameSealed);
        _modify(id, {'name': value, 'name_mac': mac, 'deleted_at': null, 'changed_at': now});
      }
    });
  }

  /// Deletes a node, everything inside it and all their versions for good.
  /// Their IDs are kept as tombstones and can never be used again.
  void purge(NodeId id) {
    _transaction(() {
      final n = _existing(id);
      if (n.isRoot) _fail(AmqhoraErrorCode.isRoot, 'The root cannot be deleted');
      if (_subtreeHasNonDeletable(id)) {
        _fail(AmqhoraErrorCode.notDeletable, 'The node or something inside it is not deletable');
      }
      _run('DELETE FROM nodes WHERE id = ?', [id.bytes]);
    });
  }

  /// Protects a node against deletion, also through a folder above it, or
  /// lifts the protection.
  void setDeletable(NodeId id, {required bool deletable}) {
    final now = _now();
    _transaction(() {
      final n = _existing(id);
      if (n.isRoot) _fail(AmqhoraErrorCode.isRoot, 'The root has no flags');
      if (n.isDeletable == deletable) return;
      _modify(id, {'is_deletable': deletable ? 1 : 0, 'changed_at': now});
    });
  }

  /// Makes a file's content read-only or writable again. Renaming and moving
  /// stay possible. Folders have no content: `NOT_A_FILE`.
  void setWritable(NodeId id, {required bool writable}) {
    final now = _now();
    _transaction(() {
      final n = _existing(id);
      if (n.isRoot) _fail(AmqhoraErrorCode.isRoot, 'The root has no flags');
      if (!n.isFile) _fail(AmqhoraErrorCode.notAFile, 'Node $id is not a file');
      if (n.isWritable == writable) return;
      _modify(id, {'is_writable': writable ? 1 : 0, 'changed_at': now});
    });
  }

  // ---------------------------------------------------------------------------
  // Content and versions

  /// Writes new content: a new version on top of the file's current one, which
  /// becomes the current one. Returns the new version's ID.
  ///
  /// [mediaType] is e.g. `text/plain; charset=utf-8`. An empty [comment] or
  /// [createdBy] counts as none.
  ///
  /// With [sealed], content, comment and author are sealed, and so are the
  /// file's previews; that needs the container unlocked (`NOT_ENCRYPTED`
  /// without any key, `LOCKED`).
  VersionId write(
    NodeId file,
    Uint8List content, {
    required String mediaType,
    String? comment,
    String? createdBy,
    bool sealed = false,
  }) => _writeVersion(
    file,
    content.length,
    () => sealed ? hmacSha256(_key!.content, content) : sha256Of(content),
    () => _chunksOf(content),
    mediaType: mediaType,
    comment: comment,
    createdBy: createdBy,
    sealed: sealed,
  );

  /// Creates a file in [parent] (the root by default) with [content] as its
  /// first version, in one transaction, and returns the file's ID. The file
  /// is created and written as by [createFile] and [write], at the same time,
  /// with their checks in that order: if either fails, nothing changes.
  /// [sealedName] seals the name, [sealed] the content, comment and author.
  NodeId createFileWithContent(
    String name,
    Uint8List content, {
    NodeId? parent,
    bool sealedName = false,
    required String mediaType,
    String? comment,
    String? createdBy,
    bool sealed = false,
  }) {
    final id = _ids.next();
    final vid = _ids.next();
    final now = _now();
    _transaction(() {
      _createBody(NodeKind.file, id, parent ?? NodeId.root, name, sealedName, now);
      _writeBody(
        id,
        vid,
        now,
        content.length,
        () => sealed ? hmacSha256(_key!.content, content) : sha256Of(content),
        () => _chunksOf(content),
        mediaType: mediaType,
        comment: comment,
        createdBy: createdBy,
        sealed: sealed,
      );
    });
    return id;
  }

  /// [content] in chunks of `info.chunkSize` bytes.
  Iterable<Uint8List> _chunksOf(Uint8List content) sync* {
    for (var offset = 0; offset < content.length; offset += info.chunkSize) {
      final end = offset + info.chunkSize < content.length ? offset + info.chunkSize : content.length;
      yield Uint8List.sublistView(content, offset, end);
    }
  }

  /// [write] for content of [size] bytes in [chunks] of `info.chunkSize`,
  /// with the [hash] of the plain content (keyed if [sealed]).
  VersionId _writeVersion(
    NodeId file,
    int size,
    Uint8List Function() hash,
    Iterable<Uint8List> Function() chunks, {
    required String mediaType,
    required String? comment,
    required String? createdBy,
    required bool sealed,
  }) {
    final vid = _ids.next();
    final now = _now();
    _transaction(
      () => _writeBody(
        file,
        vid,
        now,
        size,
        hash,
        chunks,
        mediaType: mediaType,
        comment: comment,
        createdBy: createdBy,
        sealed: sealed,
      ),
    );
    return vid;
  }

  /// What [_writeVersion] does inside its transaction.
  void _writeBody(
    NodeId file,
    VersionId vid,
    int now,
    int size,
    Uint8List Function() hash,
    Iterable<Uint8List> Function() chunks, {
    required String mediaType,
    required String? comment,
    required String? createdBy,
    required bool sealed,
  }) {
    _checkNewId(vid);
    _checkWriteArguments(mediaType, comment, createdBy);
    final n = _file(file);
    _checkWritable(n);
    if (sealed) _requireKey();
    final label = _nextLabel(n);
    final h = hash();
    _storeBlob(h, size, chunks(), sealed);
    _addVersion(n, vid, label, h, mediaType, comment, createdBy, now, sealed);
    _prune(file);
  }

  void _checkWriteArguments(String mediaType, String? comment, String? createdBy) {
    if (!isValidMediaType(mediaType)) _fail(AmqhoraErrorCode.invalidMediaType, 'Invalid media type "$mediaType"');
    _checkText(comment, createdBy);
  }

  /// Makes an older version the current one; the next [write] starts a branch
  /// from it. A version in the trash cannot become the current one
  /// (`IN_TRASH`).
  void setHead(NodeId file, {required VersionId to}) {
    final now = _now();
    _transaction(() {
      final n = _file(file);
      final v = _versionOf(n, to);
      _checkWritable(n);
      if (v.isDeleted) _fail(AmqhoraErrorCode.inTrash, 'Version $to is in the trash');
      if (n.head == to) return;
      _modify(file, {'head_version_id': to.bytes, 'updated_at': now});
    });
  }

  /// Writes the content and media type of the old version [to] again, as a new
  /// version on top of the current one. Returns the new version's ID. [to] may
  /// be in the trash.
  VersionId revert(NodeId file, {required VersionId to, String? comment, String? createdBy}) {
    final vid = _ids.next();
    final now = _now();
    _transaction(() {
      _checkNewId(vid);
      _checkText(comment, createdBy);
      final n = _file(file);
      final old = _versionOf(n, to);
      _checkWritable(n);
      // the copy of a sealed version is sealed
      if (old.isSealed) _requireKey();
      _addVersion(n, vid, _nextLabel(n), _hexToBytes(old.hash), old.mediaType, comment, createdBy, now, old.isSealed);
      _prune(file);
    });
    return vid;
  }

  /// The content of a file's current version, or of [version]; `null` if the
  /// file has no content yet.
  Uint8List? read(NodeId file, {VersionId? version}) => _transaction(write: false, () {
    final n = _file(file);
    final id = version ?? n.head;
    return id == null ? null : _readBlob(_versionOf(n, id));
  });

  /// One version, or `null`.
  AmqhoraVersion? version(VersionId id) {
    final row = _exact('$_versionSelect WHERE v.id = ?', [id.bytes]).firstOrNull;
    return row == null ? null : _versionFromRow(row);
  }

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
      'b.size, b.encryption IS NOT NULL AS sealed FROM versions v LEFT JOIN blobs b ON b.hash = v.blob_hash';

  /// First checks of every content operation: the node exists and is a file.
  AmqhoraNode _file(NodeId id) {
    final n = _existing(id);
    if (!n.isFile) _fail(AmqhoraErrorCode.notAFile, 'Node $id is not a file');
    return n;
  }

  /// The version [id] of the file [n].
  AmqhoraVersion _versionOf(AmqhoraNode n, VersionId id) {
    final v = version(id);
    if (v == null || v.file != n.id) _fail(AmqhoraErrorCode.notFound, 'No version $id of ${n.id}');
    return v;
  }

  /// Last checks of every content change: outside the trash and writable.
  void _checkWritable(AmqhoraNode n) {
    if (isInTrash(n.id)) _fail(AmqhoraErrorCode.inTrash, 'The file is in the trash');
    if (!n.isWritable) _fail(AmqhoraErrorCode.notWritable, 'File ${n.id} is read-only');
  }

  void _checkText(String? comment, String? createdBy) {
    final c = comment == null ? 0 : utf8Length(comment);
    final b = createdBy == null ? 0 : utf8Length(createdBy);
    if (c == null || c > maxCommentBytes || b == null || b > maxCreatedByBytes) {
      _fail(AmqhoraErrorCode.invalidText, 'Comment or author too long or not valid Unicode');
    }
  }

  /// Stores content once per hash, split into chunks of `info.chunkSize`,
  /// each sealed on its own if [sealed].
  void _storeBlob(Uint8List hash, int size, Iterable<Uint8List> chunks, bool sealed) {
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
        sealed ? _seal(sealContext('blob_chunks.data', [hash, be64(seq)]), chunk) : chunk,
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
    final blob = _select('SELECT compression, encryption FROM blobs WHERE hash = ?', [hash]).first;
    if (blob['compression'] != null) {
      _fail(AmqhoraErrorCode.unsupportedVersion, 'Compressed content needs a newer version of this library');
    }
    final sealed = blob['encryption'] != null;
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
      (row['seq'] as int, row['size'] as int),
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

  void _addVersion(
    AmqhoraNode file,
    VersionId vid,
    String label,
    Uint8List hash,
    String mediaType,
    String? comment,
    String? createdBy,
    int now,
    bool sealed,
  ) {
    Object? text(String column, String? value) {
      if (value == null || value.isEmpty) return null;
      return sealed ? _seal(sealContext('versions.$column', [vid.bytes]), utf8.encode(value)) : value;
    }

    _run(
      'INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        vid.bytes,
        file.id.bytes,
        file.head?.bytes,
        label,
        hash,
        mediaType,
        text('comment', comment),
        text('created_by', createdBy),
        now,
      ],
    );
    if (sealed) _sealPreviews(file.id);
    _modify(file.id, {'head_version_id': vid.bytes, 'updated_at': now});
  }

  /// The version string of a new version on top of [file]'s head; throws
  /// `VERSION_TOO_LONG` if it would not fit in 255 bytes.
  String _nextLabel(AmqhoraNode file) {
    final label = _nextLabelOf(file);
    if (label.length > maxVersionBytes) {
      _fail(AmqhoraErrorCode.versionTooLong, 'Version string longer than $maxVersionBytes bytes');
    }
    return label;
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

  AmqhoraVersion _versionFromRow(Map<String, Object?> row) => AmqhoraVersion(
    id: _id(row['id']),
    file: _id(row['node_id']),
    parent: row['parent_id'] == null ? null : _id(row['parent_id']),
    label: row['version'] as String,
    hash: _hex(row['blob_hash']),
    size: row['size'] as int? ?? _fail(AmqhoraErrorCode.corrupt, 'The content of version ${_id(row['id'])} is missing'),
    mediaType: row['media_type'] as String,
    comment: _openNote(sealContext('versions.comment', [row['id'] as Uint8List]), row['comment']),
    createdBy: _openNote(sealContext('versions.created_by', [row['id'] as Uint8List]), row['created_by']),
    createdAt: _time(row['created_at']),
    deletedAt: row['deleted_at'] == null ? null : _time(row['deleted_at']),
    isSealed: row['sealed'] == 1,
    hasText: row['comment'] != null || row['created_by'] != null,
  );

  // ---------------------------------------------------------------------------
  // The trash of versions, pruning, emptying the trash

  /// Moves one version of [file] to the trash. Throws `IN_TRASH` if it is
  /// there already or the file is in the trash, `NOT_WRITABLE` for a
  /// read-only file and `IS_HEAD` for the current version.
  void softDeleteVersion(NodeId file, VersionId version) {
    final now = _now();
    _transaction(() {
      final n = _file(file);
      final v = _versionOf(n, version);
      if (v.isDeleted) _fail(AmqhoraErrorCode.inTrash, 'Version $version is in the trash already');
      _checkWritable(n);
      if (n.head == version) _fail(AmqhoraErrorCode.isHead, 'Version $version is the current one');
      _run('UPDATE versions SET deleted_at = ? WHERE id = ?', [now, version.bytes]);
    });
  }

  /// Takes one version of [file] out of the trash. Throws `NOT_IN_TRASH`
  /// unless it is soft-deleted.
  void restoreVersion(NodeId file, VersionId version) {
    _transaction(() {
      final n = _file(file);
      final v = _versionOf(n, version);
      if (!v.isDeleted) _fail(AmqhoraErrorCode.notInTrash, 'Version $version is not in the trash');
      _checkWritable(n);
      _run('UPDATE versions SET deleted_at = NULL WHERE id = ?', [version.bytes]);
    });
  }

  /// Sets how many previous versions per branch [file] keeps (`null`: every
  /// version) and prunes the others at once. A new file keeps 0: only the
  /// current version and the tip of every branch. Every [write] and [revert]
  /// prunes too. The current version, the branch tips and versions in the
  /// trash are never pruned. Like a content change, this needs a writable
  /// file outside the trash.
  void setKeepCopies(NodeId file, {required int? copies}) {
    if (copies != null) RangeError.checkNotNegative(copies, 'copies');
    final now = _now();
    _transaction(() {
      final n = _existing(file);
      if (n.isRoot) _fail(AmqhoraErrorCode.isRoot, 'The root has no versions');
      if (!n.isFile) _fail(AmqhoraErrorCode.notAFile, 'Node $file is not a file');
      _checkWritable(n);
      if (n.keepCopies == copies) return;
      _modify(file, {'keep_copies': copies, 'changed_at': now});
      _prune(file);
    });
  }

  /// Deletes for good everything in the trash that can be: every soft-deleted
  /// node with everything inside it (unless something inside was made
  /// non-deletable), then every soft-deleted version of a writable file
  /// outside the trash. Their IDs are kept as tombstones. Content stays until
  /// [gcBlobs].
  void emptyTrash() {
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
        if (isInTrash(file)) continue;
        _removeVersions(file, {
          for (final v in _select('SELECT id FROM versions WHERE node_id = ? AND deleted_at IS NOT NULL', [file.bytes]))
            _id(v['id']),
        });
      }
    });
  }

  /// Deletes the content no version uses any more, also no version in the
  /// trash.
  void gcBlobs() => _transaction(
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

  /// Stores an image of [node] whose longest side is [maxPx] pixels (16 to
  /// 4,096), replacing the one of that size. The image must be PNG, JPEG or
  /// WebP; otherwise, or for another size, this throws `INVALID_PREVIEW`. The
  /// app decides what gets a preview and renders it; this library never
  /// decodes images. Previews are not part of the trash or of a file's
  /// versions: a node in the trash or a read-only file can get them too.
  void setPreview(NodeId node, Uint8List image, {required int maxPx}) {
    final now = _now();
    _transaction(() {
      _existing(node);
      if (maxPx < minPreviewPx || maxPx > maxPreviewPx) {
        _fail(AmqhoraErrorCode.invalidPreview, 'A preview has $minPreviewPx to $maxPreviewPx pixels, not $maxPx');
      }
      final mediaType =
          previewMediaType(image) ?? _fail(AmqhoraErrorCode.invalidPreview, 'A preview is a PNG, JPEG or WebP image');
      // a file with sealed content gets sealed previews
      final sealed = _flag(
        'SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash '
        'WHERE v.node_id = ? AND b.encryption IS NOT NULL)',
        [node.bytes],
      );
      if (sealed) _requireKey();
      for (final p in _previewRows(node)) {
        if (p.maxPx == maxPx && p.isSealed == sealed && _sameBytes(_previewImage(p), image)) return;
      }
      _insertPreview(node, maxPx, mediaType, image, sealed, now);
    });
  }

  /// [setPreview] for the container: the root's preview.
  void setContainerPreview(Uint8List image, {required int maxPx}) => setPreview(NodeId.root, image, maxPx: maxPx);

  /// Makes [node]'s previews the container's: the root's previews become
  /// copies of them (none, if the node has none). Throws `IS_ROOT` for the
  /// root.
  void useAsContainerPreview(NodeId node) {
    final now = _now();
    _transaction(() {
      if (_existing(node).isRoot) _fail(AmqhoraErrorCode.isRoot, "The root's previews are the container's already");
      final theirs = _previewRows(node);
      // sealed previews stay sealed, sealed again for the root
      if (theirs.any((p) => p.isSealed)) _requireKey();
      final ours = _previewRows(NodeId.root);
      var same = theirs.length == ours.length;
      for (var i = 0; same && i < theirs.length; i++) {
        same =
            theirs[i].maxPx == ours[i].maxPx &&
            theirs[i].isSealed == ours[i].isSealed &&
            _sameBytes(_previewImage(theirs[i]), _previewImage(ours[i]));
      }
      if (same) return;
      _run('DELETE FROM previews WHERE node_id = ?', [NodeId.root.bytes]);
      for (final p in theirs) {
        _insertPreview(NodeId.root, p.maxPx, p.mediaType, _previewImage(p), p.isSealed, now);
      }
    });
  }

  /// The preview of [node] to show at [minPx] pixels: the smallest one at
  /// least that large, else the largest there is; `null` if it has none.
  AmqhoraPreview? preview(NodeId node, {int minPx = 0}) {
    final all = previews(node);
    if (all.isEmpty) return null;
    return all.firstWhere((p) => p.maxPx >= minPx, orElse: () => all.last);
  }

  /// [preview] for the container: the root's preview.
  AmqhoraPreview? containerPreview({int minPx = 0}) => preview(NodeId.root, minPx: minPx);

  /// The previews of [node], smallest first. Sealed previews need the
  /// container unlocked (`LOCKED`).
  List<AmqhoraPreview> previews(NodeId node) => _transaction(write: false, () {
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

  /// Removes every preview of [node].
  void removePreviews(NodeId node) => _transaction(() {
    _existing(node);
    _run('DELETE FROM previews WHERE node_id = ?', [node.bytes]);
  });

  /// A node's previews as stored: sealed images sealed.
  List<AmqhoraPreview> _previewRows(NodeId node) => [
    for (final row in _select('SELECT * FROM previews WHERE node_id = ? ORDER BY max_px', [node.bytes]))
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

  /// The container's state in the canonical form of the conformance tests
  /// (`conformance/README.md`), for tests and debugging.
  Map<String, Object?> dump() => _transaction(write: false, () {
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
        for (final k in keys())
          {'id': k.id.hex, 'key_id': k.keyId.hex, 'kdf': k.kdf, 'label': k.label, 'created_at': k.createdAt},
      ],
      'unlocked': _key != null,
    };
  });

  // ---------------------------------------------------------------------------
  // Signatures

  /// Signs one version of a file and returns the signature's ID. [signer] is
  /// a display name, at most 1 KiB; empty means none. A version in the trash
  /// cannot be signed. A signed version is never pruned.
  SignatureId signVersion(NodeId file, VersionId version, AmqhoraSigningKey key, {String? signer}) {
    Uint8List checks(int now) => _versionSignChecks(file, version, signer);
    final (sid, now, payload) = _signFirstPass(checks);
    return _signSecondPass(sid, now, version, 'ed25519', key.publicKey, signer, payload, key.sign(payload), checks);
  }

  /// Signs the whole container as it is now: every file outside the trash
  /// that has content, with its current version. Later changes do not make
  /// the signature wrong; [verify] reports them as [SignatureStatus.changed].
  SignatureId signContainer(AmqhoraSigningKey key, {String? signer}) {
    Uint8List checks(int now) => _containerSignChecks(signer, now);
    final (sid, now, payload) = _signFirstPass(checks);
    return _signSecondPass(sid, now, null, 'ed25519', key.publicKey, signer, payload, key.sign(payload), checks);
  }

  /// Signs one version of a file with CMS: builds a detached SignedData
  /// (README 2.10) whose signature the external [cmsSigner] makes, and
  /// returns the signature's ID. The checks and error codes are those of
  /// [signVersion]; with a timestamper then `INVALID_TIMESTAMP`. A signer
  /// that does not fit the profile is an [ArgumentError] before anything
  /// else; one that fails throws its own error, and one whose signature does
  /// not verify with its certificate a [StateError]; nothing changes then.
  ///
  /// The checks run in a read transaction, the signer and the timestamper
  /// without any transaction of this library, so that a slow card or TSA
  /// holds no lock of the file, and the same checks run again in the write
  /// transaction: an error there wins, and the signature is discarded; so is
  /// one of a payload that changed in between ([StateError]: sign again).
  Future<SignatureId> signVersionCms(
    NodeId file,
    VersionId version,
    CmsSigner cmsSigner, {
    String? signer,
    CmsSignOptions options = const CmsSignOptions(),
  }) async {
    final build = cmsBuilder(cmsSigner, options);
    Uint8List checks(int now) => _versionSignChecks(file, version, signer);
    final (sid, now, payload) = _signFirstPass(checks);
    final sig = await build(payload);
    return _signSecondPass(sid, now, version, 'cms', null, signer, payload, sig, checks);
  }

  /// Signs the whole container as it is now with CMS, as [signContainer]
  /// does with Ed25519 and [signVersionCms] with a version.
  Future<SignatureId> signContainerCms(
    CmsSigner cmsSigner, {
    String? signer,
    CmsSignOptions options = const CmsSignOptions(),
  }) async {
    final build = cmsBuilder(cmsSigner, options);
    Uint8List checks(int now) => _containerSignChecks(signer, now);
    final (sid, now, payload) = _signFirstPass(checks);
    final sig = await build(payload);
    return _signSecondPass(sid, now, null, 'cms', null, signer, payload, sig, checks);
  }

  /// Checks a signature and compares what it covers with the container as it
  /// is now. Whether an Ed25519 key is trusted is the app's decision. A CMS
  /// signature needs trust anchors and a time ([verifyWith]); without them it
  /// is at best [SignatureStatus.untrusted].
  SignatureStatus verify(SignatureId id) => verifyWith(id).status;

  /// Checks a signature as [verify] does; a CMS signature also against the
  /// trust anchors and at the time of [options] (README 2.10). A SignedData
  /// that does not decode or is over a limit is `CORRUPT`, one outside the
  /// profile `UNSUPPORTED_VERSION`. Anchors without a time are an
  /// [ArgumentError].
  AmqhoraVerification verifyWith(SignatureId id, [AmqhoraVerifyOptions options = const AmqhoraVerifyOptions()]) {
    if (options.anchors.isNotEmpty && options.time == null) {
      throw ArgumentError('AmqhoraVerifyOptions with anchors needs a time');
    }
    return _transaction(write: false, () {
      final found = _signatures('WHERE id = ?', [id.bytes]);
      if (found.isEmpty) _fail(AmqhoraErrorCode.notFound, 'No signature $id');
      final g = found.single;
      // a signature of a version that is gone, which only a damaged file holds
      final signed = g.version == null
          ? null
          : version(g.version!) ?? _fail(AmqhoraErrorCode.notFound, 'No version ${g.version}');
      if (signed != null && signed.isSealed && signed.hasText) _requireKey();
      // the exact bytes: decoding could hide a difference
      bool matches(String payload) => _sameBytes(utf8.encode(payload), g.payload);
      SignatureStatus now() {
        if (g.version == null) {
          return matches(_containerPayload(g.createdAt)) ? SignatureStatus.valid : SignatureStatus.changed;
        }
        return matches(versionPayload(signed!, contentKey: _key?.content))
            ? SignatureStatus.valid
            : SignatureStatus.invalid;
      }

      switch (g.scheme) {
        case 'ed25519':
          final ok = g.publicKey != null && _sodium.verify(g.publicKey!, g.payload, g.signature);
          return AmqhoraVerification(ok ? now() : SignatureStatus.invalid);
        case 'cms':
          return verifyCms(g.signature, g.payload, options, now);
      }
      _fail(AmqhoraErrorCode.unsupportedVersion, '${g.scheme} signatures need a newer version of this library');
    });
  }

  /// Every signature, oldest first.
  List<AmqhoraSignature> signatures() => _transaction(write: false, () => _signatures('ORDER BY created_at, id'));

  /// The signatures of one version, oldest first.
  List<AmqhoraSignature> versionSignatures(VersionId version) => _transaction(write: false, () {
    if (this.version(version) == null) _fail(AmqhoraErrorCode.notFound, 'No version $version');
    return _signatures('WHERE version_id = ? ORDER BY created_at, id', [version.bytes]);
  });

  /// The checks of signing a version, after the new ID's; its payload.
  Uint8List _versionSignChecks(NodeId file, VersionId version, String? signer) {
    _checkSigner(signer);
    final n = _file(file);
    final v = _versionOf(n, version);
    if (v.isDeleted) _fail(AmqhoraErrorCode.inTrash, 'Version ${v.label} is in the trash');
    if (v.isSealed && v.hasText) _requireKey();
    return Uint8List.fromList(utf8.encode(versionPayload(v, contentKey: _key?.content)));
  }

  /// The checks of signing the container at [now], after the new ID's; its
  /// payload.
  Uint8List _containerSignChecks(String? signer, int now) {
    _checkSigner(signer);
    return Uint8List.fromList(utf8.encode(_containerPayload(now)));
  }

  /// The first pass of signing: draws the new ID and the time and runs the
  /// checks in a read transaction; the payload to sign.
  (SignatureId, int, Uint8List) _signFirstPass(Uint8List Function(int now) checks) {
    final sid = _ids.next();
    final now = _now();
    final payload = _transaction(write: false, () {
      _checkNewId(sid);
      return checks(now);
    });
    return (sid, now, payload);
  }

  /// The second pass: the same checks again in the write transaction, then
  /// the signature [sig] of [signed] is stored, unless the payload changed.
  SignatureId _signSecondPass(
    SignatureId sid,
    int now,
    VersionId? version,
    String scheme,
    Uint8List? publicKey,
    String? signer,
    Uint8List signed,
    Uint8List sig,
    Uint8List Function(int now) checks,
  ) {
    _transaction(() {
      _checkNewId(sid);
      final payload = checks(now);
      if (!_sameBytes(payload, signed)) throw StateError('The container changed while signing; sign again');
      _run(
        'INSERT INTO signatures (id, scope, version_id, scheme, signer, public_key, payload, signature, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [
          sid.bytes,
          version == null ? 'container' : 'version',
          version?.bytes,
          scheme,
          signer == null || signer.isEmpty ? null : signer,
          publicKey,
          payload,
          sig,
          now,
        ],
      );
    });
    return sid;
  }

  void _checkSigner(String? signer) {
    final b = signer == null ? 0 : utf8Length(signer);
    if (b == null || b > maxCreatedByBytes) {
      _fail(
        AmqhoraErrorCode.invalidText,
        "The signer's name is longer than $maxCreatedByBytes bytes or not valid Unicode",
      );
    }
  }

  List<AmqhoraSignature> _signatures(String where, [List<Object?> args = const []]) => [
    for (final row in _exact(
      'SELECT id, version_id, scheme, ${exactColumn('signer')}, public_key, payload, signature, created_at '
      'FROM signatures $where',
      args,
    ))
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
      if (isInTrash(node)) continue;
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

  /// Whether this connection holds the data key. Opening leaves a container
  /// locked.
  bool get isUnlocked => _key != null;

  /// Adds a password that unlocks the container and returns the ID of its
  /// wrapping. The first password or key creates the data key and unlocks the
  /// container; every later one needs it unlocked (`LOCKED`). A password has 1
  /// to 1,024 bytes (`INVALID_KEY`); [label], at most 1 KiB, says what it is.
  ///
  /// The first password or key must be added outside a transaction of the
  /// caller ([StateError]): the container would keep a data key that a
  /// rollback removes from the file.
  NodeId addPassword(String password, {String? label}) {
    final bytes = utf8.encode(password);
    return _addKey(bytes.isEmpty || bytes.length > maxPasswordBytes ? null : bytes, null, label);
  }

  /// [addPassword] for a 256-bit key from the app, e.g. one kept in the
  /// system's keychain.
  NodeId addKey(Uint8List key, {String? label}) => _addKey(null, key.length == dataKeySize ? key : null, label);

  NodeId _addKey(Uint8List? password, Uint8List? raw, String? label) {
    if (_key == null && !_db.autocommit) {
      // the new data key could not follow a rollback of the caller's transaction
      throw StateError('Add the first password or key, or unlock first, outside a transaction');
    }
    final wid = _ids.next();
    final now = _now();
    void check() {
      _checkNewId(wid);
      _checkSecret(password, raw, label);
      if (_key == null && _flag('SELECT EXISTS (SELECT 1 FROM encryption_keys)', [])) {
        _fail(AmqhoraErrorCode.locked, 'The container is locked');
      }
    }

    DataKey? created;
    _Derived? derived;
    try {
      // Argon2id is slow: when the checks pass, derive before taking the
      // write lock, drawing the data key and the salt in the same order as
      // inside the transaction. When a check fails, nothing is drawn and the
      // transaction reports the first error.
      if (password != null && _passes(check)) {
        if (_key == null) created = _newDataKey();
        derived = _derive(password);
      }
      _transaction(() {
        check(); // again: another connection may have written meanwhile
        final key = _key ?? (created ??= _newDataKey());
        _insertWrapping(wid, key, password, raw, label, now, derived: derived);
      });
    } catch (_) {
      created?.wipe();
      rethrow;
    } finally {
      derived?.kek.fillRange(0, derived.kek.length, 0);
    }
    if (created != null) _key = created;
    return wid;
  }

  /// `INVALID_KEY` without a valid password or key, `INVALID_TEXT` for a
  /// label over 1 KiB.
  void _checkSecret(Uint8List? password, Uint8List? raw, String? label) {
    if (password == null && raw == null) {
      _fail(AmqhoraErrorCode.invalidKey, 'A password has 1 to $maxPasswordBytes bytes, a key $dataKeySize');
    }
    final b = label == null ? 0 : utf8Length(label);
    if (b == null || b > maxCreatedByBytes) {
      _fail(AmqhoraErrorCode.invalidText, 'The label is longer than $maxCreatedByBytes bytes or not valid Unicode');
    }
  }

  /// A new data key from the random source: the key, then its key ID.
  DataKey _newDataKey() {
    final secret = _random.bytes(dataKeySize);
    return DataKey(_random.bytes(keyIdSize), secret);
  }

  /// Whether [checks] pass, run in a read transaction; their error, if any,
  /// is left for the write transaction to report.
  bool _passes(void Function() checks) {
    try {
      _transaction(write: false, checks);
      return true;
    } on AmqhoraException {
      return false;
    }
  }

  /// A new salt from the random source and the key [password] derives with
  /// it at this container's cost.
  _Derived _derive(Uint8List password) {
    final salt = _random.bytes(saltSize);
    return (salt: salt, kek: _sodium.argon2id(password, salt, memoryKiB: _argon2MemoryKiB, passes: _argon2Passes));
  }

  /// Stores [key] wrapped with a password (Argon2id) or a raw key. [derived]
  /// is the salt and key already derived from [password], if any.
  void _insertWrapping(
    NodeId wid,
    DataKey key,
    Uint8List? password,
    Uint8List? raw,
    String? label,
    int now, {
    _Derived? derived,
  }) => _storeWrapping(wid, key, _wrap(wid, key, password, raw, derived: derived), label, now);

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

  /// Unlocks the container with a password: `NOT_ENCRYPTED` if it has none,
  /// `WRONG_KEY` if the password unlocks nothing.
  void unlock(String password) => _unlock(utf8.encode(password), 'argon2id');

  /// Unlocks the container with a key added by [addKey].
  void unlockWithKey(Uint8List key) => _unlock(key, 'raw');

  void _unlock(Uint8List secret, String kdf) {
    final found = _transaction(write: false, () {
      // kdf_params as bytes: all of it must be UTF-8 (D1), also an ignored
      // member
      final rows = _select(
        'SELECT id, key_id, kdf, CAST(kdf_params AS BLOB) AS kdf_params, wrapped_key FROM encryption_keys ORDER BY id',
      );
      if (rows.isEmpty) _fail(AmqhoraErrorCode.notEncrypted, 'The container has no key');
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
        return DataKey(Uint8List.fromList(keyId), key);
      }
      _fail(AmqhoraErrorCode.wrongKey, 'The password or key unlocks nothing');
    });
    _key?.wipe();
    _key = found;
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

  /// Forgets the data key. Sealed names, comments and authors read as empty
  /// (`null`) until the next [unlock]; reading sealed content throws `LOCKED`.
  void lock() {
    _key?.wipe();
    _key = null;
  }

  /// Removes a password or key: `NOT_FOUND`, `LOCKED` without the data key,
  /// `LAST_KEY` for the last one.
  void removeKey(NodeId id) => _transaction(() {
    if (!_flag('SELECT EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?)', [id.bytes])) {
      _fail(AmqhoraErrorCode.notFound, 'No key $id');
    }
    if (_key == null) _fail(AmqhoraErrorCode.locked, 'The container is locked');
    if (_int('SELECT count(*) FROM encryption_keys', []) == 1) {
      _fail(AmqhoraErrorCode.lastKey, 'The last password or key cannot be removed');
    }
    _run('DELETE FROM encryption_keys WHERE id = ?', [id.bytes]);
  });

  /// The passwords and keys that unlock the container, by ID.
  List<AmqhoraKeyInfo> keys() => [
    for (final row in _exact(
      'SELECT id, key_id, kdf, ${exactColumn('label')}, created_at FROM encryption_keys ORDER BY id',
    ))
      AmqhoraKeyInfo(
        id: _id(row['id']),
        keyId: _id(row['key_id']),
        kdf: row['kdf'] as String,
        label: row['label'] as String?,
        createdAt: _time(row['created_at']),
      ),
  ];

  Sodium get _sodium => _sodiumOrNull ?? Sodium.instance;

  /// `NOT_ENCRYPTED` without any key, `LOCKED` without the data key.
  void _requireKey() {
    if (_key != null) return;
    if (!_flag('SELECT EXISTS (SELECT 1 FROM encryption_keys)', [])) {
      _fail(AmqhoraErrorCode.notEncrypted, 'The container has no key; add a password or key first');
    }
    _fail(AmqhoraErrorCode.locked, 'The container is locked');
  }

  Uint8List _seal(Uint8List context, List<int> plain) =>
      sealWith(_sodium, _random.bytes(nonceSize), _key!.seal, _key!.id, context, Uint8List.fromList(plain));

  /// A value sealed with the data key: `LOCKED` without it, `CORRUPT` if it
  /// does not open.
  Uint8List _open(Uint8List context, Uint8List sealed) {
    final key = _key ?? _fail(AmqhoraErrorCode.locked, 'The container is locked');
    return openWith(_sodium, key.seal, key.id, context, sealed) ??
        _fail(AmqhoraErrorCode.corrupt, 'A sealed value does not open');
  }

  /// Text that may be sealed; `null` if it is sealed and the container locked.
  String? _openText(Uint8List context, Object? value) {
    if (value == null || value is String) return value as String?;
    if (value is! Uint8List) _fail(AmqhoraErrorCode.corrupt, 'Unexpected ${value.runtimeType}');
    if (_key == null) return null;
    try {
      return decodeUtf8(_open(context, value));
    } on FormatException {
      _fail(AmqhoraErrorCode.corrupt, 'Sealed text is not valid UTF-8');
    }
  }

  /// A comment or author: like [_openText], but empty text, sealed or not,
  /// counts as none (README 2.3).
  String? _openNote(Uint8List context, Object? value) {
    final text = _openText(context, value);
    return text == null || text.isEmpty ? null : text;
  }

  /// A node's name as stored (text, or sealed in node [id]); `null` if it is
  /// sealed and the container locked. A sealed name that does not decrypt to
  /// a valid name (README 2.2) is damage: the schema cannot check it.
  String? _openName(Uint8List id, Object? value) {
    final name = _openText(sealContext('nodes.name', [id]), value);
    if (value is Uint8List && name != null && !isValidName(name)) {
      _fail(AmqhoraErrorCode.corrupt, 'A sealed name is not a valid name');
    }
    return name;
  }

  /// The MAC of a name; `null` while locked.
  Uint8List? _nameMac(String name) => _key == null ? null : hmacSha256(_key!.name, utf8.encode(name));

  // ---------------------------------------------------------------------------
  // Helpers

  int _now() => _clock.now().millisecondsSinceEpoch;

  void _checkName(String name) {
    // the name may be one to seal: messages never hold names
    if (!isValidName(name)) _fail(AmqhoraErrorCode.invalidName, 'Invalid name (${utf8Length(name)} UTF-8 bytes)');
  }

  void _checkNewId(NodeId id) {
    if (_idUsed(id)) _fail(AmqhoraErrorCode.idTaken, 'ID $id is in use');
    if (_idBuried(id)) _fail(AmqhoraErrorCode.hardDeleted, 'ID $id was hard-deleted');
  }

  /// Whether a node, version, signature or key wrapping has the ID.
  bool _idUsed(NodeId id) => _flag(
    'SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?1) OR EXISTS (SELECT 1 FROM versions WHERE id = ?1) '
    'OR EXISTS (SELECT 1 FROM signatures WHERE id = ?1) OR EXISTS (SELECT 1 FROM encryption_keys WHERE id = ?1)',
    [id.bytes],
  );

  /// Whether the ID belonged to a purged node or version.
  bool _idBuried(NodeId id) => _flag('SELECT EXISTS (SELECT 1 FROM tombstones WHERE id = ?)', [id.bytes]);

  AmqhoraNode _existing(NodeId id) => node(id) ?? _fail(AmqhoraErrorCode.notFound, 'No node $id');

  /// Runs [body] in a transaction: `BEGIN IMMEDIATE` for changes, a deferred
  /// one for reads, or a savepoint inside a transaction the caller opened.
  T _transaction<T>(T Function() body, {bool write = true}) {
    final nested = !_db.autocommit;
    _run(nested ? 'SAVEPOINT amqhora' : (write ? 'BEGIN IMMEDIATE' : 'BEGIN DEFERRED'));
    try {
      final result = body();
      _run(nested ? 'RELEASE amqhora' : 'COMMIT');
      return result;
    } catch (_) {
      if (nested && !_db.autocommit) {
        _run('ROLLBACK TO amqhora');
        _run('RELEASE amqhora');
      } else if (!nested && !_db.autocommit) {
        _run('ROLLBACK');
      }
      rethrow;
    }
  }

  static T _inTransaction<T>(CommonDatabase db, String begin, T Function() body) {
    final nested = !db.autocommit;
    db.execute(nested ? 'SAVEPOINT amqhora' : begin);
    try {
      final result = body();
      db.execute(nested ? 'RELEASE amqhora' : 'COMMIT');
      return result;
    } catch (_) {
      if (nested && !db.autocommit) {
        db.execute('ROLLBACK TO amqhora');
        db.execute('RELEASE amqhora');
      } else if (!nested && !db.autocommit) {
        db.execute('ROLLBACK');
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

  /// Requires the key to seal a name ([seal]), or to compare a name that is
  /// sealed (or not, [sealed]) with the names in [parent]: when one there,
  /// other than [except] and not soft-deleted, is of the other kind.
  void _keyForName(bool seal, NodeId parent, bool sealed, NodeId except) {
    if (!seal &&
        !_flag(
          'SELECT EXISTS (SELECT 1 FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND id <> ? '
          "AND (typeof(name) = 'blob') <> ?)",
          [parent.bytes, except.bytes, sealed ? 1 : 0],
        )) {
      return;
    }
    _requireKey();
  }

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

  AmqhoraNode _nodeFromRow(Map<String, Object?> row) => AmqhoraNode(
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

/// For tests only, not exported: the queries that walk down a subtree, to
/// check their query plans.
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

/// For tests: stores [der] as a CMS SignedData another program wrote, of
/// [version] in [file] if [version] is not null, else of the container. It
/// runs the checks of [AmqhoraContainer.signVersionCms] and
/// [AmqhoraContainer.signContainerCms] but takes the bytes as they are.
SignatureId storeCmsForTesting(AmqhoraContainer c, NodeId? file, VersionId? version, Uint8List der, {String? signer}) {
  Uint8List checks(int now) =>
      version == null ? c._containerSignChecks(signer, now) : c._versionSignChecks(file!, version, signer);
  final (sid, now, payload) = c._signFirstPass(checks);
  return c._signSecondPass(sid, now, version, 'cms', null, signer, payload, Uint8List.fromList(der), checks);
}
