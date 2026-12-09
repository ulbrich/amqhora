part of 'container.dart';

/// The nodes that cannot be reached from the root.
const _unreachableSql =
    'WITH RECURSIVE down(id) AS (SELECT id FROM nodes WHERE parent_id IS NULL '
    '  UNION $_childrenStep) '
    'SELECT id FROM nodes WHERE id NOT IN (SELECT id FROM down) ORDER BY id';

/// What [AmqhoraMaintenance.check] finds wrong with a container file.
enum AmqhoraProblemKind {
  /// `PRAGMA integrity_check` reports damage of the SQLite file itself.
  integrity('integrity'),

  /// A row refers to a row that does not exist (`PRAGMA foreign_key_check`).
  foreignKey('foreign_key'),

  /// A node that cannot be reached from the root: its parents form a cycle or
  /// lead nowhere.
  unreachableNode('unreachable_node'),

  /// Content that no version uses; `gcBlobs` or [AmqhoraMaintenance.repair]
  /// removes it.
  orphanedBlob('orphaned_blob'),

  /// Chunks missing, of the wrong size, or not matching the content's hash.
  damagedContent('damaged_content'),

  /// An index that only makes queries faster is missing (a file written
  /// before it was added); [AmqhoraMaintenance.repair] creates it.
  missingIndex('missing_index');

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
extension AmqhoraMaintenance on AmqhoraContainer {
  /// Looks for damage and returns what it finds; empty means healthy. With
  /// [content], every blob's chunks are read and its hash checked, which
  /// reads the whole file. Sealed content is checked only while the container
  /// is unlocked; locked, only its chunk sizes are.
  List<AmqhoraProblem> check({bool content = true}) => _transaction(write: false, () {
    final problems = <AmqhoraProblem>[
      for (final row in _select('PRAGMA integrity_check'))
        if (row.values.first != 'ok') AmqhoraProblem(AmqhoraProblemKind.integrity, '${row.values.first}'),
      for (final row in _select('PRAGMA foreign_key_check'))
        AmqhoraProblem(AmqhoraProblemKind.foreignKey, _brokenReference(row)),
      for (final row in _select(_unreachableSql))
        AmqhoraProblem(AmqhoraProblemKind.unreachableNode, 'node ${_id(row['id'])}'),
      for (final row in _select(
        'SELECT hash FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash) ORDER BY hash',
      ))
        AmqhoraProblem(AmqhoraProblemKind.orphanedBlob, 'blob ${_hex(row['hash'])}'),
      for (final name in _missingIndexes()) AmqhoraProblem(AmqhoraProblemKind.missingIndex, 'index $name'),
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

  /// Fixes what can be fixed without losing anything a user made: creates
  /// missing optimisation indexes, rebuilds the indexes, removes content no
  /// version uses and rows that belong to nothing (chunks, properties,
  /// previews and signatures whose owner is gone). Returns what [check]
  /// still finds afterwards: damaged content and broken nodes or versions
  /// need a backup.
  List<AmqhoraProblem> repair({bool content = true}) {
    _transaction(() {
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
    return check(content: content);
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

  /// Gives the space of deleted data back to the file system (incremental
  /// vacuum) and returns how many bytes the file shrank by. Deleted data is
  /// overwritten as it is deleted (`secure_delete`), so this is about size,
  /// not privacy. Changes nothing a reader sees.
  int compact() {
    if (!_db.autocommit) throw StateError('Compact outside a transaction');
    int pages() => _select('PRAGMA page_count').first.values.first as int;
    final pageSize = _select('PRAGMA page_size').first.values.first as int;
    final before = pages();
    _db.execute('PRAGMA incremental_vacuum');
    return (before - pages()) * pageSize;
  }

  /// A row of `PRAGMA foreign_key_check` for people. Tables without row IDs
  /// (`node_properties`) have none, so the row is named by its key.
  String _brokenReference(Row row) {
    final table = row['table'] as String, parent = row['parent'] as String;
    if (row['rowid'] != null) return '$table row ${row['rowid']} refers to a missing $parent';
    final fk = [
      for (final r in _select('SELECT "from", "to" FROM pragma_foreign_key_list(?) WHERE id = ?', [table, row['fkid']]))
        (r['from'] as String, r['to'] as String),
    ];
    final columns = fk.map((c) => c.$1).join(', ');
    return 'a row of $table refers to a missing $parent ($columns → ${fk.map((c) => c.$2).join(', ')})';
  }

  /// Why a blob's chunks do not make up its content, or `null` if they do.
  /// One chunk at a time is in memory.
  String? _blobDamage(Uint8List hash, int size, {required bool sealed, required bool compressed}) {
    if (compressed) return null; // a newer format version; reading reports it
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
