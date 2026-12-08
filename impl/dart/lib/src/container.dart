import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/common.dart';

import 'container_info.dart';
import 'errors.dart';
import 'node.dart';
import 'node_id.dart';
import 'schema.dart';
import 'schema_objects.dart';
import 'sources.dart';
import 'validation.dart';
import 'version.dart';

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
  AmqhoraContainer._(this._db, this._clock, this._ids, this._ownsDatabase, this.info);

  final CommonDatabase _db;
  final Clock _clock;
  final IdSource _ids;
  final bool _ownsDatabase;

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
  /// With [ownsDatabase], [close] closes [db].
  static AmqhoraContainer create(
    CommonDatabase db, {
    Clock clock = const SystemClock(),
    IdSource? ids,
    String? createdBy,
    String? documentType,
    int chunkSize = defaultChunkSize,
    bool ownsDatabase = false,
  }) {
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
    return AmqhoraContainer._(db, clock, idSource, ownsDatabase, _readInfo(meta));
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
  }) {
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
      meta = {for (final row in db.select('SELECT key, value FROM meta')) '${row['key']}': '${row['value']}'};
    } on SqliteException catch (e) {
      // SQLITE_NOTADB: not a database at all. Anything else (busy, I/O) is not
      // about the file and passes through.
      // SQLITE_CORRUPT: damaged.
      if (e.resultCode == 11) _fail(AmqhoraErrorCode.corrupt, e.message);
      if (e.resultCode != 26) rethrow;
      _fail(AmqhoraErrorCode.notAContainer, e.message);
    }
    final info = _readInfo(meta);
    if (db.select('SELECT 1 FROM encryption_keys LIMIT 1').isNotEmpty) {
      _fail(AmqhoraErrorCode.unsupportedVersion, 'Encrypted containers need a newer version of this library');
    }
    if (_compareVersions(info.minReaderVersion, formatVersion) > 0) {
      _fail(AmqhoraErrorCode.unsupportedVersion, 'The container needs a reader for version ${info.minReaderVersion}');
    }
    return AmqhoraContainer._(db, clock, ids ?? UuidV7Source(clock: clock), ownsDatabase, info);
  }

  /// The objects of the canonical schema: name → (type, SQL as SQLite stores
  /// it, from `CREATE` to before the `;`).
  static final Map<String, (String, String)> _canonical = canonicalSchema(schemaSql);

  /// Rules R9 and R12 of the format (README section 5): every object of the canonical
  /// schema is there and unchanged (comments and white space aside), and
  /// every other object is an extension table `x_…` or an index on one.
  static void _checkSchema(CommonDatabase db) {
    final found = <String, (String, String)>{};
    for (final row in db.select('SELECT type, name, tbl_name, sql FROM sqlite_schema')) {
      final (type, name, table) = (row['type'] as String, row['name'] as String, row['tbl_name'] as String);
      final sql = row['sql'] as String?;
      if (_canonical.containsKey(name)) {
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
    final chunkSize = int.tryParse(required('chunk_size')) ?? broken('chunk_size');
    // DateTime covers ±8.64e15 ms
    final createdAt = int.tryParse(required('created_at')) ?? broken('created_at');
    if (createdAt.abs() > 8640000000000000) broken('created_at');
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

  /// Closes the database if this container owns it.
  void close() {
    if (_ownsDatabase) _db.close();
  }

  // ---------------------------------------------------------------------------
  // App properties

  /// The app's own container metadata, sorted by key. Changes to the map do
  /// not change the container; use [setProperty].
  Map<String, String> get properties => {
    for (final row in _db.select('SELECT key, value FROM container_properties ORDER BY key'))
      row['key'] as String: row['value'] as String,
  };

  /// The value of one app property, or `null`.
  String? property(String key) =>
      _db.select('SELECT value FROM container_properties WHERE key = ?', [key]).firstOrNull?['value'] as String?;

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
    _transaction(
      () => _db.execute('INSERT OR REPLACE INTO container_properties (key, value) VALUES (?, ?)', [key, value]),
    );
  }

  /// Removes an app property; nothing happens if it does not exist.
  void removeProperty(String key) =>
      _transaction(() => _db.execute('DELETE FROM container_properties WHERE key = ?', [key]));

  // ---------------------------------------------------------------------------
  // Reading the tree

  /// The root folder.
  AmqhoraNode get root => node(NodeId.root)!;

  /// The node with this ID, also if it is in the trash, or `null`.
  AmqhoraNode? node(NodeId id) {
    final row = _db.select('SELECT * FROM nodes WHERE id = ?', [id.bytes]).firstOrNull;
    return row == null ? null : _nodeFromRow(row);
  }

  /// The nodes directly inside [parent], sorted by name (byte order).
  /// Soft-deleted nodes only with [includeDeleted]. Throws `NOT_FOUND` for an
  /// unknown [parent].
  List<AmqhoraNode> children(NodeId parent, {bool includeDeleted = false}) => _transaction(write: false, () {
    _existing(parent);
    return [
      for (final row in _db.select(
        'SELECT * FROM nodes WHERE parent_id = ? ${includeDeleted ? '' : 'AND deleted_at IS NULL'} ORDER BY name, id',
        [parent.bytes],
      ))
        _nodeFromRow(row),
    ];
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
  /// root; empty parts are skipped.
  AmqhoraNode? nodeAt(String path) => _transaction(write: false, () {
    var current = root;
    for (final name in path.split('/').where((part) => part.isNotEmpty)) {
      final row = _db.select('SELECT * FROM nodes WHERE parent_id = ? AND name = ? AND deleted_at IS NULL', [
        current.id.bytes,
        name,
      ]).firstOrNull;
      if (row == null) return null;
      current = _nodeFromRow(row);
    }
    return current;
  });

  /// The `/`-separated path of a node from the root, e.g. `Docs/readme.md`;
  /// empty for the root. Throws `NOT_FOUND` for an unknown ID.
  String pathOf(NodeId id) => _transaction(write: false, () {
    _existing(id);
    final names = _db.select(
      'WITH RECURSIVE up(id, parent_id, name, depth) AS ('
      '  SELECT id, parent_id, name, 0 FROM nodes WHERE id = ?'
      '  UNION ALL SELECT n.id, n.parent_id, n.name, up.depth + 1 FROM nodes n JOIN up ON n.id = up.parent_id'
      ') SELECT name FROM up WHERE parent_id IS NOT NULL ORDER BY depth DESC',
      [id.bytes],
    );
    return names.map((row) => row['name'] as String).join('/');
  });

  // ---------------------------------------------------------------------------
  // Changing the tree

  /// Creates a folder in [parent] (the root by default) and returns its ID.
  NodeId createFolder(String name, {NodeId? parent}) => _create(NodeKind.folder, parent ?? NodeId.root, name);

  /// Creates a file without content in [parent] (the root by default) and
  /// returns its ID. [write] adds content.
  NodeId createFile(String name, {NodeId? parent}) => _create(NodeKind.file, parent ?? NodeId.root, name);

  NodeId _create(NodeKind kind, NodeId parent, String name) {
    final id = _ids.next();
    final now = _now();
    _transaction(() {
      _checkNewId(id);
      _checkName(name);
      final p = node(parent) ?? _fail(AmqhoraErrorCode.notFound, 'No parent $parent');
      if (p.isFile) _fail(AmqhoraErrorCode.notAFolder, '"${p.name}" is a file');
      if (isInTrash(parent)) _fail(AmqhoraErrorCode.inTrash, 'The parent is in the trash');
      if (_nameTaken(parent, name, id)) _fail(AmqhoraErrorCode.nameTaken, '"$name" exists');
      if (_depth(parent) + 1 > maxDepth) _fail(AmqhoraErrorCode.nestedTooDeep, 'More than $maxDepth levels deep');
      _db.execute(
        'INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) '
        'VALUES (?, ?, ?, ?, ?, ?, ?)',
        [id.bytes, parent.bytes, kind.value, name, now, now, now],
      );
    });
    return id;
  }

  /// Renames a node. A soft-deleted node may take a name that is in use.
  void rename(NodeId id, String name) {
    final now = _now();
    _transaction(() {
      final n = _existing(id);
      if (n.isRoot) _fail(AmqhoraErrorCode.isRoot, 'The root has no name');
      _checkName(name);
      if (!n.isDeleted && _nameTaken(n.parent!, name, id)) _fail(AmqhoraErrorCode.nameTaken, '"$name" exists');
      if (n.name == name) return;
      _modify(id, {'name': name, 'changed_at': now});
    });
  }

  /// Moves a node into the folder [into], which must not be in the trash.
  void move(NodeId id, {required NodeId into}) {
    final now = _now();
    _transaction(() {
      final n = _existing(id);
      if (n.isRoot) _fail(AmqhoraErrorCode.isRoot, 'The root cannot be moved');
      final p = node(into) ?? _fail(AmqhoraErrorCode.notFound, 'No folder $into');
      if (p.isFile) _fail(AmqhoraErrorCode.notAFolder, '"${p.name}" is a file');
      if (_isAncestorOrSelf(id, of: into)) _fail(AmqhoraErrorCode.cycle, 'A folder cannot move into itself');
      if (isInTrash(into)) _fail(AmqhoraErrorCode.inTrash, 'The target folder is in the trash');
      if (!n.isDeleted && _nameTaken(into, n.name, id)) {
        _fail(AmqhoraErrorCode.nameTaken, '"${n.name}" exists in the target folder');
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
      final name = newName ?? n.name;
      _checkName(name);
      if (_nameTaken(n.parent!, name, id)) _fail(AmqhoraErrorCode.nameTaken, '"$name" exists');
      _modify(id, {'name': name, 'deleted_at': null, 'changed_at': now});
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
      _db.execute('DELETE FROM nodes WHERE id = ?', [id.bytes]);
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
      if (!n.isFile) _fail(AmqhoraErrorCode.notAFile, '"${n.name}" is not a file');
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
  VersionId write(NodeId file, Uint8List content, {required String mediaType, String? comment, String? createdBy}) {
    final hash = Uint8List.fromList(sha256.convert(content).bytes);
    final vid = _ids.next();
    final now = _now();
    _transaction(() {
      _checkNewId(vid);
      if (!isValidMediaType(mediaType)) _fail(AmqhoraErrorCode.invalidMediaType, 'Invalid media type "$mediaType"');
      _checkText(comment, createdBy);
      final n = _file(file);
      _checkWritable(n);
      final label = _nextLabel(n);
      _storeBlob(hash, content);
      _addVersion(n, vid, label, hash, mediaType, comment, createdBy, now);
    });
    return vid;
  }

  /// Makes an older version the current one; the next [write] starts a branch
  /// from it.
  void setHead(NodeId file, {required VersionId to}) {
    final now = _now();
    _transaction(() {
      final n = _file(file);
      _versionOf(n, to);
      _checkWritable(n);
      if (n.head == to) return;
      _modify(file, {'head_version_id': to.bytes, 'updated_at': now});
    });
  }

  /// Writes the content and media type of the old version [to] again, as a new
  /// version on top of the current one. Returns the new version's ID.
  VersionId revert(NodeId file, {required VersionId to, String? comment, String? createdBy}) {
    final vid = _ids.next();
    final now = _now();
    _transaction(() {
      _checkNewId(vid);
      _checkText(comment, createdBy);
      final n = _file(file);
      final old = _versionOf(n, to);
      _checkWritable(n);
      _addVersion(n, vid, _nextLabel(n), _hexToBytes(old.hash), old.mediaType, comment, createdBy, now);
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
    final row = _db.select('$_versionSelect WHERE v.id = ?', [id.bytes]).firstOrNull;
    return row == null ? null : _versionFromRow(row);
  }

  /// All versions of a file, oldest first. Versions made in the same
  /// millisecond are in the order of their IDs, which is the order they were
  /// made in with the default [UuidV7Source].
  List<AmqhoraVersion> versions(NodeId file) => _transaction(write: false, () {
    _file(file);
    return [
      for (final row in _db.select('$_versionSelect WHERE v.node_id = ? ORDER BY v.created_at, v.id', [file.bytes]))
        _versionFromRow(row),
    ];
  });

  static const _versionSelect = 'SELECT v.*, b.size FROM versions v LEFT JOIN blobs b ON b.hash = v.blob_hash';

  /// First checks of every content operation: the node exists and is a file.
  AmqhoraNode _file(NodeId id) {
    final n = _existing(id);
    if (!n.isFile) _fail(AmqhoraErrorCode.notAFile, '"${n.name}" is not a file');
    return n;
  }

  /// The version [id] of the file [n].
  AmqhoraVersion _versionOf(AmqhoraNode n, VersionId id) {
    final v = version(id);
    if (v == null || v.file != n.id) _fail(AmqhoraErrorCode.notFound, 'No version $id of "${n.name}"');
    return v;
  }

  /// Last checks of every content change: outside the trash and writable.
  void _checkWritable(AmqhoraNode n) {
    if (isInTrash(n.id)) _fail(AmqhoraErrorCode.inTrash, 'The file is in the trash');
    if (!n.isWritable) _fail(AmqhoraErrorCode.notWritable, '"${n.name}" is read-only');
  }

  void _checkText(String? comment, String? createdBy) {
    final c = comment == null ? 0 : utf8Length(comment);
    final b = createdBy == null ? 0 : utf8Length(createdBy);
    if (c == null || c > maxCommentBytes || b == null || b > maxCreatedByBytes) {
      _fail(AmqhoraErrorCode.invalidText, 'Comment or author too long or not valid Unicode');
    }
  }

  /// Stores content once per hash, split into chunks of `info.chunkSize`.
  void _storeBlob(Uint8List hash, Uint8List content) {
    if (_flag('SELECT EXISTS (SELECT 1 FROM blobs WHERE hash = ?)', [hash])) return;
    _db.execute('INSERT INTO blobs (hash, size) VALUES (?, ?)', [hash, content.length]);
    final insert = _db.prepare('INSERT INTO blob_chunks (blob_hash, seq, size, data) VALUES (?, ?, ?, ?)');
    try {
      final size = info.chunkSize;
      for (var seq = 0, offset = 0; offset < content.length; seq++, offset += size) {
        final end = offset + size < content.length ? offset + size : content.length;
        insert.execute([hash, seq, end - offset, Uint8List.sublistView(content, offset, end)]);
      }
    } finally {
      insert.close();
    }
  }

  Uint8List _readBlob(AmqhoraVersion v) {
    final blob = _db.select('SELECT compression, encryption FROM blobs WHERE hash = ?', [_hexToBytes(v.hash)]).first;
    if (blob['compression'] != null || blob['encryption'] != null) {
      _fail(AmqhoraErrorCode.unsupportedVersion, 'Compressed or sealed content needs a newer version of this library');
    }
    final out = BytesBuilder(copy: false);
    final rows = _db.select('SELECT seq, size, data FROM blob_chunks WHERE blob_hash = ? ORDER BY seq', [
      _hexToBytes(v.hash),
    ]);
    for (final (i, row) in rows.indexed) {
      final data = row['data'] as Uint8List;
      if (row['seq'] != i || data.length != row['size']) {
        _fail(AmqhoraErrorCode.corrupt, 'Chunk $i of ${v.hash} is damaged');
      }
      out.add(data);
    }
    final bytes = out.takeBytes();
    if (bytes.length != v.size || sha256.convert(bytes).toString() != v.hash) {
      _fail(AmqhoraErrorCode.corrupt, 'Content ${v.hash} does not match its hash');
    }
    return bytes;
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
  ) {
    _db.execute(
      'INSERT INTO versions (id, node_id, parent_id, version, blob_hash, media_type, comment, created_by, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        vid.bytes,
        file.id.bytes,
        file.head?.bytes,
        label,
        hash,
        mediaType,
        comment == '' ? null : comment,
        createdBy == '' ? null : createdBy,
        now,
      ],
    );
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

  String _nextLabelOf(AmqhoraNode file) {
    final head = file.head;
    if (head == null) return '1';
    final rows = _db.select('SELECT id, parent_id, version FROM versions WHERE node_id = ?', [file.id.bytes]);
    final used = {for (final row in rows) row['version'] as String};
    final parent = rows.firstWhere((row) => _id(row['id']) == head)['version'] as String;
    final hasChild = rows.any((row) => row['parent_id'] != null && _id(row['parent_id']) == head);
    final parts = parent.split('.');
    final increment = [...parts.take(parts.length - 1), '${int.parse(parts.last) + 1}'].join('.');
    if (!hasChild && !used.contains(increment)) return increment;
    var b = 1;
    while (used.any((u) => u.startsWith('$parent.$b.'))) {
      b++;
    }
    return '$parent.$b.1';
  }

  static Uint8List _hexToBytes(String hex) =>
      Uint8List.fromList([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);

  static String _hex(Object? bytes) => (bytes as Uint8List).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static AmqhoraVersion _versionFromRow(Row row) => AmqhoraVersion(
    id: _id(row['id']),
    file: _id(row['node_id']),
    parent: row['parent_id'] == null ? null : _id(row['parent_id']),
    label: row['version'] as String,
    hash: _hex(row['blob_hash']),
    size: row['size'] as int? ?? _fail(AmqhoraErrorCode.corrupt, 'The content of version ${_id(row['id'])} is missing'),
    mediaType: row['media_type'] as String,
    comment: row['comment'] as String?,
    createdBy: row['created_by'] as String?,
    createdAt: _time(row['created_at']),
    deletedAt: row['deleted_at'] == null ? null : _time(row['deleted_at']),
  );

  // ---------------------------------------------------------------------------
  // Canonical dump

  /// The container's state in the canonical form of the conformance tests
  /// (`conformance/README.md`), for tests and debugging.
  Map<String, Object?> dump() => _transaction(write: false, () {
    String? hexId(Object? bytes) => bytes == null ? null : _id(bytes).hex;
    final chunks = <String, List<int>>{};
    for (final row in _db.select('SELECT blob_hash, size FROM blob_chunks ORDER BY blob_hash, seq')) {
      (chunks[_hex(row['blob_hash'])] ??= []).add(row['size'] as int);
    }
    return {
      'nodes': [
        for (final row in _db.select('SELECT * FROM nodes ORDER BY id'))
          {
            'id': hexId(row['id']),
            'parent': hexId(row['parent_id']),
            'type': row['type'],
            'name': row['name'],
            'head': hexId(row['head_version_id']),
            'is_writable': row['is_writable'] == 1,
            'is_deletable': row['is_deletable'] == 1,
            'change_count': row['change_count'],
            'created_at': row['created_at'],
            'updated_at': row['updated_at'],
            'changed_at': row['changed_at'],
            'deleted_at': row['deleted_at'],
          },
      ],
      'versions': [
        for (final row in _db.select('SELECT * FROM versions ORDER BY id'))
          {
            'id': hexId(row['id']),
            'node': hexId(row['node_id']),
            'parent': hexId(row['parent_id']),
            'version': row['version'],
            'blob': _hex(row['blob_hash']),
            'media_type': row['media_type'],
            'comment': row['comment'],
            'created_by': row['created_by'],
            'created_at': row['created_at'],
            'deleted_at': row['deleted_at'],
          },
      ],
      'blobs': [
        for (final row in _db.select('SELECT hash, size FROM blobs ORDER BY hash'))
          {'hash': _hex(row['hash']), 'size': row['size'], 'chunks': chunks[_hex(row['hash'])] ?? <int>[]},
      ],
      'tombstones': [
        for (final row in _db.select('SELECT id, kind FROM tombstones ORDER BY id'))
          {'id': hexId(row['id']), 'kind': row['kind']},
      ],
      'properties': [
        for (final row in _db.select('SELECT key, value FROM container_properties ORDER BY key'))
          {'key': row['key'], 'value': row['value']},
      ],
    };
  });

  // ---------------------------------------------------------------------------
  // Helpers

  int _now() => _clock.now().millisecondsSinceEpoch;

  static Never _fail(AmqhoraErrorCode code, String message) => throw AmqhoraException(code, message);

  void _checkName(String name) {
    if (!isValidName(name)) _fail(AmqhoraErrorCode.invalidName, 'Invalid name "$name"');
  }

  void _checkNewId(NodeId id) {
    if (_flag('SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?1) OR EXISTS (SELECT 1 FROM versions WHERE id = ?1)', [
      id.bytes,
    ])) {
      _fail(AmqhoraErrorCode.idTaken, 'ID $id is in use');
    }
    if (_flag('SELECT EXISTS (SELECT 1 FROM tombstones WHERE id = ?)', [id.bytes])) {
      _fail(AmqhoraErrorCode.hardDeleted, 'ID $id was hard-deleted');
    }
  }

  AmqhoraNode _existing(NodeId id) => node(id) ?? _fail(AmqhoraErrorCode.notFound, 'No node $id');

  /// Runs [body] in a transaction: `BEGIN IMMEDIATE` for changes, a deferred
  /// one for reads, or a savepoint inside a transaction the caller opened.
  T _transaction<T>(T Function() body, {bool write = true}) =>
      _inTransaction(_db, write ? 'BEGIN IMMEDIATE' : 'BEGIN DEFERRED', body);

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
    _db.execute('UPDATE nodes SET $assignments, change_count = change_count + 1 WHERE id = ?', [
      ...columns.values,
      id.bytes,
    ]);
  }

  bool _flag(String sql, List<Object?> parameters) => _db.select(sql, parameters).first.values.first == 1;

  bool _nameTaken(NodeId parent, String name, NodeId except) => _flag(
    'SELECT EXISTS (SELECT 1 FROM nodes '
    'WHERE parent_id = ? AND name = ? AND deleted_at IS NULL AND id <> ?)',
    [parent.bytes, name, except.bytes],
  );

  /// Whether [id] is [of] or one of its ancestors.
  bool _isAncestorOrSelf(NodeId id, {required NodeId of}) => _flag(
    'WITH RECURSIVE up(id) AS ('
    '  SELECT ?1'
    '  UNION SELECT n.parent_id FROM nodes n JOIN up ON n.id = up.id WHERE n.parent_id IS NOT NULL'
    ') SELECT EXISTS (SELECT 1 FROM up WHERE id = ?2)',
    [of.bytes, id.bytes],
  );

  int _int(String sql, List<Object?> parameters) => _db.select(sql, parameters).first.values.first as int;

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
  int _height(NodeId id) => _int(
    'WITH RECURSIVE down(id, depth) AS ('
    '  SELECT ?, 0'
    '  UNION ALL SELECT n.id, down.depth + 1 FROM nodes n JOIN down ON n.parent_id = down.id'
    '  WHERE down.depth <= $maxDepth'
    ') SELECT max(depth) FROM down',
    [id.bytes],
  );

  bool _subtreeHasNonDeletable(NodeId id) => _flag(
    'WITH RECURSIVE down(id) AS ('
    '  SELECT ?'
    '  UNION SELECT n.id FROM nodes n JOIN down ON n.parent_id = down.id'
    ') SELECT EXISTS (SELECT 1 FROM down JOIN nodes n ON n.id = down.id WHERE n.is_deletable = 0)',
    [id.bytes],
  );

  static NodeId _id(Object? value) => NodeId.fromBytes(value as Uint8List);

  static DateTime _time(Object? ms) => DateTime.fromMillisecondsSinceEpoch(ms as int, isUtc: true);

  static AmqhoraNode _nodeFromRow(Row row) => AmqhoraNode(
    id: _id(row['id']),
    parent: row['parent_id'] == null ? null : _id(row['parent_id']),
    kind: NodeKind.fromValue(row['type'] as String),
    name: row['name'] as String,
    head: row['head_version_id'] == null ? null : _id(row['head_version_id']),
    isWritable: row['is_writable'] == 1,
    isDeletable: row['is_deletable'] == 1,
    changeCount: row['change_count'] as int,
    createdAt: _time(row['created_at']),
    updatedAt: _time(row['updated_at']),
    changedAt: _time(row['changed_at']),
    deletedAt: row['deleted_at'] == null ? null : _time(row['deleted_at']),
  );
}
