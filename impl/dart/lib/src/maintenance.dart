part of 'container.dart';

/// The nodes that cannot be reached from the root.
const _unreachableSql =
    'WITH RECURSIVE down(id) AS (SELECT id FROM nodes WHERE parent_id IS NULL '
    '  UNION $_childrenStep) '
    'SELECT id FROM nodes WHERE id NOT IN (SELECT id FROM down) ORDER BY id';

/// The tables `x_…` the register does not name, but the shadow tables of an
/// FTS5 table (which R9 allows next to it), as `table <name>`.
const _unregisteredSql =
    "SELECT CAST('table ' || name AS BLOB) AS detail FROM sqlite_schema AS t "
    "WHERE type = 'table' AND substr(name, 1, 2) = 'x_' "
    'AND name NOT IN (SELECT name FROM extension_tables) '
    "AND NOT EXISTS (SELECT 1 FROM sqlite_schema AS v WHERE v.type = 'table' AND v.rootpage = 0 "
    "AND t.name IN (v.name || '_data', v.name || '_idx', v.name || '_content', v.name || '_docsize', "
    "v.name || '_config')) "
    'ORDER BY name';

/// The foreign keys from extension tables to other tables that do not refer
/// to the other table's primary key, column by column, or lack
/// `ON DELETE CASCADE` (R12), as
/// `table <name>: foreign key (<columns>) to <table>`, in the order of the
/// table's definition (SQLite numbers them backwards).
const _extensionForeignKeySql =
    'WITH f AS ('
    'SELECT t.name AS tbl, k.id, k.seq, k."table" AS parent, k."from" AS col, k."to" AS target, k.on_delete '
    'FROM sqlite_schema AS t, pragma_foreign_key_list(t.name) AS k '
    "WHERE t.type = 'table' AND t.rootpage <> 0 "
    "AND (substr(t.name, 1, 2) = 'x_' OR substr(t.name, 1, 6) = 'cache_') "
    "AND NOT (substr(k.\"table\", 1, 2) = 'x_' OR substr(k.\"table\", 1, 6) = 'cache_')) "
    "SELECT CAST('table ' || tbl || ': foreign key (' || group_concat(col, ', ') || ') to ' || parent AS BLOB) AS detail "
    'FROM f GROUP BY tbl, id '
    "HAVING max(on_delete <> 'CASCADE' OR (target IS NOT NULL AND lower(target) IS NOT "
    '(SELECT lower(name) FROM pragma_table_info(parent) WHERE pk = seq + 1))) '
    'OR count(*) <> (SELECT count(*) FROM pragma_table_info(parent) WHERE pk > 0) '
    'ORDER BY tbl, id DESC';

/// Every text value of the core tables that operations read as text, but
/// those of `meta` (which opening checks) and those that CHECK constraints
/// confine to ASCII (which `quick_check` checks): the column, the row (its ID
/// or key in hex, or the name of an extension table) and the bytes. SQLite
/// has no test for UTF-8, so the library does it.
const _textSql =
    "SELECT 'container_properties.key' AS col, lower(hex(key)) AS row, CAST(key AS BLOB) AS text "
    'FROM container_properties '
    "UNION ALL SELECT 'container_properties.value', lower(hex(key)), CAST(value AS BLOB) FROM container_properties "
    "UNION ALL SELECT 'nodes.name', lower(hex(id)), CAST(name AS BLOB) FROM nodes WHERE typeof(name) = 'text' "
    "UNION ALL SELECT 'nodes.role', lower(hex(id)), CAST(role AS BLOB) FROM nodes WHERE typeof(role) = 'text' "
    "UNION ALL SELECT 'versions.media_type', lower(hex(id)), CAST(media_type AS BLOB) FROM versions "
    "UNION ALL SELECT 'versions.comment', lower(hex(id)), CAST(comment AS BLOB) FROM versions "
    "WHERE typeof(comment) = 'text' "
    "UNION ALL SELECT 'versions.created_by', lower(hex(id)), CAST(created_by AS BLOB) FROM versions "
    "WHERE typeof(created_by) = 'text' "
    "UNION ALL SELECT 'node_properties.key', lower(hex(node_id)) || ' ' || lower(hex(key)), CAST(key AS BLOB) "
    'FROM node_properties '
    "UNION ALL SELECT 'node_properties.value', lower(hex(node_id)) || ' ' || lower(hex(key)), CAST(value AS BLOB) "
    "FROM node_properties WHERE typeof(value) = 'text' "
    "UNION ALL SELECT 'extension_tables.purpose', lower(hex(name)), CAST(purpose AS BLOB) FROM extension_tables "
    "UNION ALL SELECT 'extension_tables.owner', lower(hex(name)), CAST(owner AS BLOB) FROM extension_tables "
    "WHERE typeof(owner) = 'text' "
    "UNION ALL SELECT 'encryption_keys.kdf_params', lower(hex(id)), CAST(kdf_params AS BLOB) FROM encryption_keys "
    "WHERE typeof(kdf_params) = 'text' "
    "UNION ALL SELECT 'encryption_keys.label', lower(hex(id)), CAST(label AS BLOB) FROM encryption_keys "
    "WHERE typeof(label) = 'text' "
    "UNION ALL SELECT 'signatures.signer', lower(hex(id)), CAST(signer AS BLOB) FROM signatures "
    "WHERE typeof(signer) = 'text' "
    "UNION ALL SELECT 'tombstones.version', lower(hex(id)), CAST(version AS BLOB) FROM tombstones "
    "WHERE typeof(version) = 'text'";

/// What [AmqhoraMaintenance.check] finds wrong with a container file.
enum AmqhoraProblemKind {
  /// `PRAGMA integrity_check` reports damage of the SQLite file itself.
  integrity('integrity'),

  /// A row refers to a row that does not exist (`PRAGMA foreign_key_check`).
  foreignKey('foreign_key'),

  /// A node that cannot be reached from the root: its parents form a cycle or
  /// lead nowhere.
  unreachableNode('unreachable_node'),

  /// Content that no version uses; [AmqhoraMaintenance.collectGarbage] or
  /// [AmqhoraMaintenance.repair] removes it.
  orphanedBlob('orphaned_blob'),

  /// Chunks missing, of the wrong size, or not matching the content's hash.
  damagedContent('damaged_content'),

  /// An index that only makes queries faster is missing; the file is still
  /// a container (R9). [AmqhoraMaintenance.repair] creates it.
  missingIndex('missing_index'),

  /// The register of extension tables names a table the file does not
  /// have. Registering may come before the table (a migration), so
  /// [AmqhoraMaintenance.repair] leaves it alone.
  missingExtensionTable('missing_extension_table'),

  /// A table `x_…` that the register of extension tables does not name (R12
  /// recommends registering every one); FTS5's own tables of a registered
  /// one are not reported.
  unregisteredExtensionTable('unregistered_extension_table'),

  /// A foreign key from an extension table to a core table that does not
  /// refer to that table's primary key or lacks `ON DELETE CASCADE` (R12):
  /// it could block a delete or a merge.
  extensionForeignKey('extension_foreign_key'),

  /// Text in a core table that is not UTF-8, where the operations that read
  /// it fail with `CORRUPT` (R10): a node's name, a property, a version's
  /// media type, and so on; one problem per value.
  /// [AmqhoraMaintenance.repair] leaves it alone.
  invalidText('invalid_text');

  const AmqhoraProblemKind(this.value);

  /// The kind as every implementation names it, e.g. `orphaned_blob`.
  final String value;
}

/// One problem [AmqhoraMaintenance.check] found.
final class AmqhoraProblem {
  const AmqhoraProblem(this.kind, this.detail);

  final AmqhoraProblemKind kind;

  /// What is wrong, for people: a table and row, a hash or SQLite's message.
  final String detail;

  @override
  bool operator ==(Object other) => other is AmqhoraProblem && other.kind == kind && other.detail == detail;

  @override
  int get hashCode => Object.hash(kind, detail);

  @override
  String toString() => '${kind.value}: $detail';
}

/// Checking, repairing and compacting the file: its physical state, which the
/// specification's operations always keep valid, but which a crash of the
/// storage, a bug elsewhere or a hand edit can break.
extension _Maintenance on AmqhoraContainer {
  List<AmqhoraProblem> _check({required bool content}) => _transaction(write: false, () {
    final problems = <AmqhoraProblem>[
      // table by table if a virtual table could run its module's check on the file's data
      for (final check in AmqhoraContainer._integrityChecks(_db, 'integrity_check'))
        for (final row in _select(check))
          if (row.values.first != 'ok') AmqhoraProblem(AmqhoraProblemKind.integrity, '${row.values.first}'),
      // table by table: a foreign key to columns that are not unique makes
      // SQLite refuse to check its table, and only that table
      for (final row in _select(
        "SELECT CAST(name AS BLOB) AS name FROM sqlite_schema WHERE type = 'table' AND rootpage <> 0 ORDER BY name",
      ))
        for (final detail in _brokenReferences(row['name'] as Uint8List))
          AmqhoraProblem(AmqhoraProblemKind.foreignKey, detail),
      for (final row in _select(_unreachableSql))
        AmqhoraProblem(AmqhoraProblemKind.unreachableNode, 'node ${_storedId(row['id'])}'),
      for (final row in _select(
        'SELECT hash FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash) ORDER BY hash',
      ))
        AmqhoraProblem(AmqhoraProblemKind.orphanedBlob, 'blob ${_hex(row['hash'])}'),
      for (final name in _missingIndexes()) AmqhoraProblem(AmqhoraProblemKind.missingIndex, 'index $name'),
      for (final row in _select(
        'SELECT CAST(name AS BLOB) AS name FROM extension_tables WHERE name NOT IN '
        "(SELECT name FROM sqlite_schema WHERE type = 'table') ORDER BY name",
      ))
        AmqhoraProblem(
          AmqhoraProblemKind.missingExtensionTable,
          'table ${decodeUtf8(row['name'] as Uint8List, allowMalformed: true)}',
        ),
      for (final (kind, sql) in [
        (AmqhoraProblemKind.unregisteredExtensionTable, _unregisteredSql),
        (AmqhoraProblemKind.extensionForeignKey, _extensionForeignKeySql),
      ])
        for (final row in _select(sql))
          AmqhoraProblem(kind, decodeUtf8(row['detail'] as Uint8List, allowMalformed: true)),
      // sorted here, not by SQLite: the order of a compound query is not defined
      for (final detail in [
        for (final row in _select(_textSql))
          if (!_isUtf8(row['text'] as Uint8List? ?? Uint8List(0))) '${row['col']} of ${row['row']} is not UTF-8',
      ]..sort())
        AmqhoraProblem(AmqhoraProblemKind.invalidText, detail),
    ];
    if (content) {
      for (final row in _select('SELECT hash, size, compression, encryption FROM blobs ORDER BY hash')) {
        final damage = _blobDamage(
          row['hash'] as Uint8List,
          row['size'] as int,
          sealed: row['encryption'] != null,
          compressed: row['compression'] != null,
        );
        if (damage != null) {
          problems.add(AmqhoraProblem(AmqhoraProblemKind.damagedContent, 'blob ${_hex(row['hash'])}: $damage'));
        }
      }
    }
    return problems;
  });

  /// A stored ID for people: as an ID if it is 16 bytes, else its bytes in
  /// hex (those of text, none of a number).
  static String _storedId(Object? value) => switch (value) {
    Uint8List(length: 16) => '${NodeId.fromBytes(value)}',
    Uint8List() => _hex(value),
    String() => _hex(utf8.encode(value)),
    _ => '',
  };

  static bool _isUtf8(Uint8List bytes) {
    try {
      utf8.decode(bytes);
      return true;
    } on FormatException {
      return false;
    }
  }

  List<AmqhoraProblem> _repair({required bool content}) {
    _transaction(() {
      // the time of the change, as every write reads it once, though repair
      // records none: a clock sees the same reads in all four libraries
      _now();
      final missing = _missingIndexes();
      if (missing.isNotEmpty) {
        _clearStatements(); // compiled without the indexes
        for (final name in missing) {
          _db.execute('${AmqhoraContainer._canonical[name]!.$2};');
        }
      }
      _db.execute('REINDEX');
      _run('DELETE FROM blob_chunks WHERE blob_hash NOT IN (SELECT hash FROM blobs)');
      _run('DELETE FROM node_properties WHERE node_id NOT IN (SELECT id FROM nodes)');
      _run('DELETE FROM previews WHERE node_id NOT IN (SELECT id FROM nodes)');
      _run('DELETE FROM signatures WHERE version_id IS NOT NULL AND version_id NOT IN (SELECT id FROM versions)');
      _run('DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)');
    });
    return _check(content: content);
  }

  /// The optimisation indexes the file lacks, in the schema's order.
  List<String> _missingIndexes() {
    final present = {
      for (final row in _select("SELECT name FROM sqlite_schema WHERE type = 'index'")) row['name'] as String,
    };
    return [
      for (final name in AmqhoraContainer._canonical.keys)
        if (optimisationIndexes.contains(name) && !present.contains(name)) name,
    ];
  }

  int _compact() {
    if (!_db.autocommit) throw StateError('Compact outside a transaction');
    int pages() => _select('PRAGMA page_count').first.values.first as int;
    final pageSize = _select('PRAGMA page_size').first.values.first as int;
    final before = pages();
    _db.execute('PRAGMA incremental_vacuum');
    return (before - pages()) * pageSize;
  }

  /// The rows of the table [table] that refer to rows that do not exist, for
  /// people; SQLite refuses to check a table with a foreign key to columns
  /// that are not unique.
  List<String> _brokenReferences(Uint8List table) {
    try {
      return [
        for (final row in _select('SELECT * FROM pragma_foreign_key_check(?)', [table])) _brokenReference(row),
      ];
    } on SqliteException {
      return ['${decodeUtf8(table, allowMalformed: true)} has a foreign key to columns that are not unique'];
    }
  }

  /// A row of `PRAGMA foreign_key_check` for people, worded as in every
  /// library. Tables without row IDs (`node_properties`) have none: `null`.
  String _brokenReference(Row row) {
    final rowid = row['rowid'];
    return '${row['table']} row ${rowid is int ? rowid : 'null'} refers to a missing ${row['parent']}';
  }

  /// Why a blob's chunks do not make up its content, or `null` if they do.
  /// One chunk at a time is in memory.
  String? _blobDamage(Uint8List hash, int size, {required bool sealed, required bool compressed}) {
    if (compressed) return null; // a newer format version; reading reports it
    if (hash.length != 32) return 'the hash is not 32 bytes long';
    final key = sealed ? _key : null;
    final hashing = key == null ? Sha256Hasher() : Sha256Hasher.hmac(key.content);
    var total = 0;
    for (final (i, chunk) in _storedChunks(hash).indexed) {
      var data = chunk.data;
      if (chunk.seq != i || data == null) return 'chunk $i is missing';
      if (data.length != chunk.size + (sealed ? sealedOverhead : 0)) return 'chunk $i has the wrong size';
      if (sealed && key != null) {
        final plain = openWith(_sodium, key.seal, key.id, sealContext('blob_chunks.data', [hash, be64(i)]), data);
        if (plain == null) return 'chunk $i does not open';
        data = plain;
      }
      hashing.add(data);
      total += chunk.size;
    }
    final digest = hashing.close();
    if (total != size) return 'the chunks hold $total bytes, not $size';
    if (sealed && key == null) return null;
    return _sameBytes(digest, hash) ? null : 'the content does not match its hash';
  }
}
