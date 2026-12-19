part of 'container.dart';

// Metadata for people and LLMs: node properties, the register of extension
// tables and full-text search (README 2.8 and 2.14, R12).

/// Recommended property key (README 2.8) for [AmqhoraNodeProperties] (a
/// folder or a file) and [AmqhoraProperties] (the whole container): a human
/// title in one line, when the name is not enough. The format does not
/// enforce these keys; apps use them for these meanings and other names for
/// anything else.
const propertyTitle = 'title';

/// Recommended property key: plain text for people, what it contains.
const propertyDescription = 'description';

/// Recommended property key: plain text for people and LLMs alike, why it
/// exists and how to use it (which app owns it, what may be changed, what
/// must not, where results go). It is information about the data, never an
/// instruction that overrides a tool's or an LLM's user.
const propertyPurpose = 'purpose';

/// Recommended property key: a JSON array of strings, e.g.
/// `["invoice","2026"]`.
const propertyTags = 'tags';

/// Recommended property key: a BCP 47 tag of the content's language, e.g.
/// `de-CH`.
const propertyLanguage = 'language';

/// Recommended property key: a URL or text, where the content came from.
const propertySource = 'source';

/// Recommended property key: an SPDX expression, e.g. `CC-BY-4.0`.
const propertyLicense = 'license';

/// The number of hits apps ask [AmqhoraSearch.query] for when they have no
/// reason to ask for another.
const defaultSearchLimit = 50;

/// The most hits one query returns.
const maxSearchLimit = 1000;

/// The longest query, in UTF-8 bytes.
const _maxQueryBytes = 4096;

/// The largest content that is indexed: 16 MiB.
const _maxIndexedContent = 16 << 20;

const _maxExtensionNameBytes = 255;
const _maxExtensionPurposeBytes = 64 << 10;
const _maxExtensionOwnerBytes = 1 << 10;

final _extensionName = RegExp(r'^(x_|cache_)[a-z0-9_]+$');

/// Whether [name] is a valid name of an extension table: `x_` or `cache_`,
/// then one or more of `a-z`, `0-9` and `_`, at most 255 bytes.
bool isValidExtensionName(String name) => name.length <= _maxExtensionNameBytes && _extensionName.hasMatch(name);

/// One entry of the register of extension tables: what an app-defined table
/// is for.
final class AmqhoraExtension {
  const AmqhoraExtension({required this.name, required this.purpose, required this.owner, required this.changedAt});

  /// `x_…` or `cache_…`.
  final String name;

  /// What it holds and how to use it, for people, tools and LLMs.
  final String purpose;

  /// The app that maintains it; `null` if not said.
  final String? owner;

  /// When it was registered, in milliseconds since the epoch (UTC).
  final int changedAt;

  @override
  bool operator ==(Object other) =>
      other is AmqhoraExtension &&
      other.name == name &&
      other.purpose == purpose &&
      other.owner == owner &&
      other.changedAt == changedAt;

  @override
  int get hashCode => Object.hash(name, purpose, owner, changedAt);

  @override
  String toString() => 'AmqhoraExtension($name, owner: $owner)';
}

/// One node [AmqhoraSearch.query] found.
final class AmqhoraSearchHit {
  const AmqhoraSearchHit({required this.node, required this.version, required this.path, required this.snippet});

  final NodeId node;

  /// The file's current version; `null` for folders and files without
  /// content.
  final VersionId? version;

  /// As in the view `live_nodes`: names from the root, a sealed name as
  /// `{32 hex digits}`.
  final String path;

  /// The best-matching part of a column, the match in `[` and `]`.
  final String snippet;

  @override
  String toString() => 'AmqhoraSearchHit($path)';
}

/// `cache_search` exactly; a table of that name with other SQL is dropped
/// and built again.
const _searchDdl =
    'CREATE VIRTUAL TABLE cache_search USING fts5(name, title, description, purpose, tags, content, '
    "node_id UNINDEXED, version_id UNINDEXED, tokenize = 'unicode61 remove_diacritics 2')";

/// The tables FTS5 keeps for `cache_search`.
const _searchShadowTables = [
  'cache_search_data',
  'cache_search_idx',
  'cache_search_content',
  'cache_search_docsize',
  'cache_search_config',
];

/// Runs a query on the database that holds the search index.
typedef _IndexSelect = ResultSet Function(String sql, [List<Object?> parameters]);

/// Runs a statement on the database that holds the search index.
typedef _IndexRun = void Function(String sql, [List<Object?> parameters]);

/// Opens a temporary database with an empty `cache_search`. Its empty name
/// makes SQLite keep it in memory and spill it to a temporary file of its
/// own.
Database _openSearchIndex() {
  final db = sqlite3.open('');
  try {
    db.execute(_searchDdl);
    return db;
  } catch (_) {
    db.close();
    rethrow;
  }
}

/// One row of `cache_search`.
final class _SearchDoc {
  _SearchDoc(this.version, this.name, this.title, this.description, this.purpose, this.tags, [this.rowid = 0]);

  final Uint8List? version;
  final String name, title, description, purpose, tags;
  final int rowid;
  String content = '';

  bool sameVersion(_SearchDoc o) => (version == null) == (o.version == null) && _sameOrBothNull(version, o.version);

  bool sameRow(_SearchDoc o) =>
      sameVersion(o) &&
      name == o.name &&
      title == o.title &&
      description == o.description &&
      purpose == o.purpose &&
      tags == o.tags;

  static bool _sameOrBothNull(Uint8List? a, Uint8List? b) => a == null || _sameBytes(a, b!);
}

/// Text of a stored value read as a BLOB; empty if it is none or not UTF-8.
String _validOrEmpty(Object? bytes) {
  if (bytes is! Uint8List) return '';
  try {
    return decodeUtf8(bytes);
  } on FormatException {
    return '';
  }
}

/// Whether content of [mediaType] is indexed: `text/*`, JSON, XML, YAML,
/// JavaScript, TOML, or a `+json` or `+xml` type.
bool _textualMediaType(String mediaType) {
  final semicolon = mediaType.indexOf(';');
  final t = (semicolon < 0 ? mediaType : mediaType.substring(0, semicolon))
      .replaceAll(RegExp(r'^[ \t]+|[ \t]+$'), '')
      .toLowerCase();
  const exact = {
    'application/json',
    'application/xml',
    'application/yaml',
    'application/javascript',
    'application/toml',
  };
  return exact.contains(t) || t.startsWith('text/') || t.endsWith('+json') || t.endsWith('+xml');
}

extension _Metadata on AmqhoraContainer {
  // ---------------------------------------------------------------------------
  // Node properties

  bool _nodeExists(NodeId node) => _flag('SELECT EXISTS (SELECT 1 FROM nodes WHERE id = ?)', [node.bytes]);

  void _requireNode(NodeId node) => _ensure(_nodeExists(node), AmqhoraErrorCode.notFound, 'No node $node');

  static final _nodePropertySelect =
      'SELECT ${exactColumn('key')}, ${exactColumn('value')} FROM node_properties '
      "WHERE node_id = ? AND typeof(value) = 'text'";

  String? _nodeProperty(NodeId node, String key) => _transaction(write: false, () {
    _requireNode(node);
    return _exact('$_nodePropertySelect AND key = ?', [node.bytes, key]).map(_nodePropertyRow).firstOrNull?['value']
        as String?;
  });

  Map<String, String> _nodeProperties(NodeId node) => _transaction(write: false, () {
    _requireNode(node);
    return {
      for (final row in _exact('$_nodePropertySelect ORDER BY key', [node.bytes]).map(_nodePropertyRow))
        row['key'] as String: row['value'] as String,
    };
  });

  void _setNodeProperty(NodeId node, String key, String value) => _transaction(() {
    if (!_checkSetNodeProperty(node, key, value)) return;
    _run('INSERT OR REPLACE INTO node_properties (node_id, key, value) VALUES (?, ?, ?)', [node.bytes, key, value]);
  });

  /// Order: SPECIFICATION 3.3, `set_node_property`. Whether the value
  /// changes.
  bool _checkSetNodeProperty(NodeId node, String key, String value) {
    _ensure(_nodeExists(node), AmqhoraErrorCode.notFound, 'No node $node');
    _ensure(AmqhoraContainer._validPropertyKey(key), AmqhoraErrorCode.invalidProperty, 'Invalid property key "$key"');
    _ensure(
      AmqhoraContainer._validPropertyValue(value),
      AmqhoraErrorCode.invalidProperty,
      'Invalid value for property "$key"',
    );
    return !_flag(
      'SELECT EXISTS (SELECT 1 FROM node_properties WHERE node_id = ? AND key = ? '
      "AND typeof(value) = 'text' AND value = ?)",
      [node.bytes, key, value],
    );
  }

  void _removeNodeProperty(NodeId node, String key) => _transaction(() {
    _checkRemoveNodeProperty(node);
    _run('DELETE FROM node_properties WHERE node_id = ? AND key = ?', [node.bytes, key]);
  });

  void _checkRemoveNodeProperty(NodeId node) {
    // order: SPECIFICATION 3.3, `remove_node_property`
    _ensure(_nodeExists(node), AmqhoraErrorCode.notFound, 'No node $node');
  }

  // ---------------------------------------------------------------------------
  // The register of extension tables

  void _registerExtension(String name, String purpose, String? owner) {
    final now = _now();
    _transaction(() {
      final plan = _checkRegisterExtension(name, purpose, owner);
      if (plan == null) return;
      _run('INSERT OR REPLACE INTO extension_tables (name, purpose, owner, changed_at) VALUES (?, ?, ?, ?)', [
        name,
        purpose,
        plan.owner,
        now,
      ]);
    });
  }

  /// Order: SPECIFICATION 3.3, `register_extension`. The owner to store (an
  /// empty one is none), or `null` if the entry is stored as it is.
  ({String? owner})? _checkRegisterExtension(String name, String purpose, String? owner) {
    _ensure(
      isValidExtensionName(name),
      AmqhoraErrorCode.invalidTable,
      '"$name" is not x_… or cache_… with a-z, 0-9 and _',
    );
    final purposeLength = utf8Length(purpose);
    _ensure(
      purposeLength != null && purposeLength >= 1 && purposeLength <= _maxExtensionPurposeBytes,
      AmqhoraErrorCode.invalidProperty,
      'The purpose of $name must have 1 to $_maxExtensionPurposeBytes bytes',
    );
    if (owner != null && owner.isEmpty) owner = null;
    final ownerLength = owner == null ? 0 : utf8Length(owner);
    _ensure(
      ownerLength != null && ownerLength <= _maxExtensionOwnerBytes,
      AmqhoraErrorCode.invalidProperty,
      'The owner of $name must have at most $_maxExtensionOwnerBytes bytes',
    );
    final same = _flag('SELECT EXISTS (SELECT 1 FROM extension_tables WHERE name = ? AND purpose = ? AND owner IS ?)', [
      name,
      purpose,
      owner,
    ]);
    return same ? null : (owner: owner);
  }

  List<AmqhoraExtension> _extensions(String where, [List<Object?> args = const []]) => _transaction(write: false, () {
    return [
      for (final row in _exact(
        'SELECT ${exactColumn('name')}, ${exactColumn('purpose')}, ${exactColumn('owner')}, changed_at '
        'FROM extension_tables $where',
        args,
      ).map(_extensionRow))
        AmqhoraExtension(
          name: row['name'] as String,
          purpose: row['purpose'] as String,
          owner: row['owner'] as String?,
          changedAt: _time(row['changed_at']),
        ),
    ];
  });

  // order: SPECIFICATION 3.3, `remove_extension`: no checks, never fails
  void _removeExtension(String name) => _transaction(() => _run('DELETE FROM extension_tables WHERE name = ?', [name]));

  // ---------------------------------------------------------------------------
  // Search

  List<AmqhoraSearchHit> _search(String query, int limit) {
    final queryLength = utf8Length(query);
    if (query.replaceAll(' ', '').isEmpty || queryLength == null || queryLength > _maxQueryBytes) {
      _fail(AmqhoraErrorCode.invalidQuery, 'A query has 1 to $_maxQueryBytes bytes of UTF-8 and is not blank');
    }
    if (limit < 1 || limit > maxSearchLimit) {
      _fail(AmqhoraErrorCode.invalidQuery, 'The limit $limit is not between 1 and $maxSearchLimit');
    }
    // the refresh and the query in one transaction: no other connection can
    // change the container or the index between them; a refused query rolls
    // the refresh back too
    return _searchTransaction((select) {
      final ResultSet rows;
      try {
        rows = select(
          "SELECT node_id, version_id, CAST(snippet(cache_search, -1, '[', ']', '…', 10) AS BLOB) AS snip "
          'FROM cache_search WHERE cache_search MATCH ? ORDER BY rank, node_id LIMIT ?',
          [query, limit],
        );
      } on SqliteException catch (e) {
        // FTS5's syntax errors, an unknown column
        if (e.extendedResultCode & 0xff == 1) _fail(AmqhoraErrorCode.invalidQuery, e.message);
        rethrow;
      }
      String lossy(Object? bytes) => bytes is Uint8List ? decodeUtf8(bytes, allowMalformed: true) : '';
      return [
        for (final row in rows)
          if (_query('SELECT CAST(path AS BLOB) AS path FROM live_nodes WHERE id = ?', [row['node_id']]).firstOrNull
              case final live?)
            AmqhoraSearchHit(
              node: _id(row['node_id']),
              version: row['version_id'] == null ? null : _id(row['version_id']),
              path: lossy(live['path']),
              snippet: lossy(row['snip']),
            ),
      ];
    });
  }

  /// Drops `cache_search` and any of its shadow tables left behind.
  void _dropSearchTables() {
    _clearStatements();
    _db.execute('DROP TABLE IF EXISTS cache_search');
    for (final t in _searchShadowTables) {
      _db.execute('DROP TABLE IF EXISTS $t');
    }
  }

  void _dropSearch() {
    _searchTrustedVersion = null;
    _transaction(_dropSearchTables);
  }

  int _dataVersion() => _db.select('PRAGMA data_version').first.values.first as int;

  void _refreshSearch() => _searchTransaction((_) {});

  /// Brings the search index up to date and runs [body] in the same
  /// transaction, with [select] running a query on the database that holds
  /// the index.
  ///
  /// On a connection that may write, the index is `cache_search` in the
  /// file, brought up to date in one write transaction. An index the library
  /// did not make or refresh on this connection, or that another connection
  /// may have written since (`PRAGMA data_version`, read inside the
  /// transaction, which holds the write lock), is not trusted: it is dropped
  /// and built from scratch, so a damaged table in someone else's file is
  /// never read. Inside a transaction of the caller, which may roll the
  /// index back to what it was, the result is not trusted afterwards either.
  ///
  /// On a connection that refuses writes (`PRAGMA query_only`, as
  /// [openContainer] sets with `readOnly`), the index is `cache_search` in a
  /// temporary database of its own ([_privateSearchTransaction]).
  T _searchTransaction<T>(T Function(_IndexSelect select) body) {
    if (_queryOnly(_db)) return _privateSearchTransaction(body);
    final outer = !_db.autocommit;
    late int version;
    final trustedBefore = _searchTrustedVersion;
    _searchTrustedVersion = null;
    final result = _transaction(() {
      version = _dataVersion();
      final ddl = _db.select("SELECT sql FROM sqlite_schema WHERE name = 'cache_search'").firstOrNull?['sql'];
      final trusted = trustedBefore != null && version == trustedBefore && ddl == _searchDdl;
      if (!trusted) {
        _dropSearchTables();
        _db.execute(_searchDdl);
      }
      _updateSearch(_db.select, _run, incremental: trusted);
      return body((sql, [parameters = const []]) => _query(sql, parameters));
    });
    if (!outer) _searchTrustedVersion = version;
    return result;
  }

  /// [_searchTransaction] on a connection that refuses writes. The index is
  /// in a temporary database ([AmqhoraContainer._searchIndex]), so the file
  /// is never written and its own `cache_search` never read. It is brought up
  /// to date in a read transaction of the container whenever `PRAGMA
  /// data_version` shows that another connection committed. Nothing else
  /// writes it, so it is updated row by row, never rebuilt.
  T _privateSearchTransaction<T>(T Function(_IndexSelect select) body) {
    final index = _searchIndex ??= _openSearchIndex();
    final before = _searchIndexVersion;
    _searchIndexVersion = null;
    late int version;
    final result = _transaction(write: false, () {
      version = _dataVersion();
      index.execute('BEGIN');
      try {
        if (version != before) _updateSearch(index.select, index.execute, incremental: true);
        final result = body(index.select);
        index.execute('COMMIT');
        return result;
      } catch (_) {
        if (!index.autocommit) index.execute('ROLLBACK');
        rethrow;
      }
    });
    _searchIndexVersion = version;
    return result;
  }

  /// Writes the rows of `cache_search` that differ from what should be
  /// indexed, reading them with [select] and writing them with [run], on the
  /// database that holds the index; without [incremental] the table is
  /// empty.
  void _updateSearch(_IndexSelect select, _IndexRun run, {required bool incremental}) {
    final want = _searchDocs();
    final have = <NodeId, _SearchDoc>{};
    final extra = <int>[];
    if (incremental) {
      for (final row in select(
        'SELECT rowid, node_id, version_id, name, title, description, purpose, tags FROM cache_search',
      )) {
        final node = row['node_id'];
        final id = node is Uint8List && node.length == 16 ? NodeId.fromBytes(node) : null;
        if (id == null || have.containsKey(id) || !want.containsKey(id)) {
          extra.add(row['rowid'] as int);
          continue;
        }
        String text(String column) => row[column] is String ? row[column] as String : '';
        final version = row['version_id'];
        have[id] = _SearchDoc(
          version is Uint8List ? version : null,
          text('name'),
          text('title'),
          text('description'),
          text('purpose'),
          text('tags'),
          row['rowid'] as int,
        );
      }
    }
    for (final rowid in extra) {
      run('DELETE FROM cache_search WHERE rowid = ?', [rowid]);
    }
    for (final id in want.keys.toList()..sort()) {
      final d = want[id]!;
      final old = have[id];
      if (old != null && old.sameRow(d)) continue;
      if (old != null && old.sameVersion(d)) {
        run('UPDATE cache_search SET name = ?, title = ?, description = ?, purpose = ?, tags = ? WHERE rowid = ?', [
          d.name,
          d.title,
          d.description,
          d.purpose,
          d.tags,
          old.rowid,
        ]);
        continue;
      }
      _searchContent(d);
      if (old != null) {
        run(
          'UPDATE cache_search SET name = ?, title = ?, description = ?, purpose = ?, tags = ?, content = ?, '
          'version_id = ? WHERE rowid = ?',
          [d.name, d.title, d.description, d.purpose, d.tags, d.content, d.version, old.rowid],
        );
        continue;
      }
      run(
        'INSERT INTO cache_search (name, title, description, purpose, tags, content, node_id, version_id) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        [d.name, d.title, d.description, d.purpose, d.tags, d.content, id.bytes, d.version],
      );
      d.content = ''; // not kept for the whole refresh
    }
  }

  /// What should be indexed, without content: every node that is not in the
  /// trash, not the root and has a plain name.
  Map<NodeId, _SearchDoc> _searchDocs() {
    String prop(String key) =>
        "(SELECT CAST(value AS BLOB) FROM node_properties WHERE node_id = l.id AND key = '$key' "
        "AND typeof(value) = 'text') AS $key";
    return {
      for (final row in _exact(
        'SELECT l.id, ${exactColumn('l.name')}, l.head_version_id, ${prop(propertyTitle)}, '
        '${prop(propertyDescription)}, ${prop(propertyPurpose)}, ${prop(propertyTags)} '
        "FROM live_nodes l WHERE l.type <> 'root' AND typeof(l.name) = 'text'",
      ))
        _id(row['id']): _SearchDoc(
          row['head_version_id'] as Uint8List?,
          row['name'] as String,
          _validOrEmpty(row[propertyTitle]),
          _validOrEmpty(row[propertyDescription]),
          _validOrEmpty(row[propertyPurpose]),
          _validOrEmpty(row[propertyTags]),
        ),
    };
  }

  /// Sets [d]'s content: the version's content if it is plain text of at
  /// most 16 MiB in valid UTF-8 with a textual media type, else empty.
  void _searchContent(_SearchDoc d) {
    d.content = '';
    final id = d.version;
    if (id == null) return;
    final v = _versionOrNull(_id(id));
    if (v == null || v.isSealed || v.size > _maxIndexedContent || !_textualMediaType(v.mediaType)) return;
    try {
      d.content = decodeUtf8(_readBlob(v));
    } on FormatException {
      // not UTF-8: not indexed
    }
  }
}
