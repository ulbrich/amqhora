part of 'container.dart';

/// The type of a column of a primary key: SQLite's code in the row bytes of a
/// sealed value's context.
enum _KeyKind {
  integer(1),
  text(3),
  blob(4);

  const _KeyKind(this.code);
  final int code;

  static _KeyKind? of(String declared) => switch (declared) {
    'INTEGER' || 'INT' => integer,
    'TEXT' => text,
    'BLOB' => blob,
    _ => null,
  };
}

/// One column of a row's key: its type and value, text as its UTF-8 bytes.
typedef _KeyPart = ({_KeyKind kind, Object value});

/// A table of an app that can hold sealed values: `STRICT`, so that a key has
/// one type, and with a primary key of integers, text and BLOBs.
final class _ValueTable {
  _ValueTable(this.name, this.key, this.columns);

  final String name;

  /// The primary key, in its order.
  final List<({String name, _KeyKind kind})> key;

  /// The columns that can hold a sealed value, in the table's order.
  final List<String> columns;

  /// The keys of the rows whose [column] holds a value sealed under the
  /// header `?`, in the key's order. Text comes as its bytes.
  String findSql(String column) {
    final c = _quoted(column);
    final keys = [for (final k in key) k.kind == _KeyKind.text ? 'CAST(${_quoted(k.name)} AS BLOB)' : _quoted(k.name)];
    return 'SELECT ${keys.join(', ')} FROM ${_quoted(name)} '
        "WHERE typeof($c) = 'blob' AND length($c) >= $sealedOverhead AND substr($c, 1, ${1 + keyIdSize}) = ? "
        'ORDER BY ${[for (final k in key) '${_quoted(k.name)} COLLATE BINARY'].join(', ')}';
  }

  String get _rowSql => [
    for (final k in key) '${_quoted(k.name)} = ${k.kind == _KeyKind.text ? 'CAST(? AS TEXT)' : '?'} COLLATE BINARY',
  ].join(' AND ');

  String readSql(String column) => 'SELECT ${_quoted(column)} FROM ${_quoted(name)} WHERE $_rowSql';

  String updateSql(String column) => 'UPDATE ${_quoted(name)} SET ${_quoted(column)} = ? WHERE $_rowSql';

  /// [name] as an identifier in SQL.
  static String _quoted(String name) => '"${name.replaceAll('"', '""')}"';
}

/// Where a rekey found a sealed value that opens; not what it holds, since an
/// app's table can be large.
typedef _StoredValue = ({_ValueTable table, String column, List<_KeyPart> row});

/// Sealed values in the app's own tables (SPECIFICATION 2.11, "Values in
/// extension tables").
extension _Values on AmqhoraContainer {
  Uint8List _sealValue(String table, String column, List<Object> row, Uint8List plain) {
    _checkValueTable(table);
    return _transaction(write: false, () {
      _requireValueKey();
      final key = _keyParts(row);
      _checkValuePlace(table, column, key);
      return _seal(_valueContext(table, column, key), plain);
    });
  }

  Uint8List _openValue(String table, String column, List<Object> row, Uint8List sealed) {
    _checkValueTable(table);
    return _transaction(write: false, () {
      _requireValueKey();
      return _open(_valueContext(table, column, _keyParts(row)), sealed);
    });
  }

  void _checkValueTable(String table) => _ensure(
    isValidExtensionName(table),
    AmqhoraErrorCode.invalidTable,
    '"$table" is not x_… or cache_… with a-z, 0-9 and _',
  );

  void _requireValueKey() {
    _ensure(_hasKey, AmqhoraErrorCode.notEncrypted, AmqhoraContainer._noKeys);
    _ensure(_key != null, AmqhoraErrorCode.locked, AmqhoraContainer._locked);
  }

  static List<_KeyPart> _keyParts(List<Object> row) => [
    for (final part in row)
      switch (part) {
        int() => (kind: _KeyKind.integer, value: part),
        String() when utf8Length(part) != null => (kind: _KeyKind.text, value: utf8.encode(part)),
        Uint8List() => (kind: _KeyKind.blob, value: part),
        _ => throw ArgumentError.value(row, 'row', 'A key is made of int, String (valid Unicode) and Uint8List'),
      },
  ];

  /// Binds a sealed value to its table, column and row. Each part of the key
  /// comes with its type and length, so that no two keys look the same.
  static Uint8List _valueContext(String table, String column, List<_KeyPart> row) => sealContext('$table.$column', [
    for (final (:kind, :value) in row)
      if (value is int) ...[
        [kind.code],
        be64(8),
        be64(value),
      ] else ...[
        [kind.code],
        be64((value as Uint8List).length),
        value,
      ],
  ]);

  /// Whether a rekey would find a value sealed for this place: else an
  /// [ArgumentError].
  void _checkValuePlace(String table, String column, List<_KeyPart> row) {
    final found = _valueTable(table);
    if (found == null) {
      throw ArgumentError.value(table, 'table', 'Not a STRICT table with a primary key of INTEGER, TEXT or BLOB');
    }
    if (!found.columns.contains(column)) {
      throw ArgumentError.value(column, 'column', 'Not a column of $table of type BLOB or ANY outside its key');
    }
    if (row.length != found.key.length || found.key.indexed.any((k) => k.$2.kind != row[k.$1].kind)) {
      throw ArgumentError.value(row.length, 'row', 'Does not match the primary key of $table');
    }
    // a collation or function only the app's connection has would make the
    // rekey fail: better now
    for (final sql in [found.findSql(column), found.updateSql(column)]) {
      _db.prepare(sql).close();
    }
  }

  /// The table [name] if it can hold sealed values.
  _ValueTable? _valueTable(String name) {
    const strict =
        "SELECT EXISTS (SELECT 1 FROM pragma_table_list(?) WHERE schema = 'main' AND type = 'table' AND strict)";
    if (!_flag(strict, [name])) return null;
    final key = <({int position, String name, _KeyKind kind})>[];
    final columns = <String>[];
    for (final row in _select('SELECT name, upper(type) AS type, pk, hidden FROM pragma_table_xinfo(?) ORDER BY cid', [
      name,
    ])) {
      final column = row['name'] as String;
      final declared = row['type'] as String;
      final position = row['pk'] as int;
      if (position > 0) {
        final kind = _KeyKind.of(declared);
        if (kind == null) return null;
        key.add((position: position, name: column, kind: kind));
      } else if (row['hidden'] == 0 && (declared == 'BLOB' || declared == 'ANY')) {
        columns.add(column);
      }
    }
    if (key.isEmpty) return null;
    key.sort((a, b) => a.position.compareTo(b.position));
    return _ValueTable(name, [for (final k in key) (name: k.name, kind: k.kind)], columns);
  }

  /// Every value sealed with the data key in the apps' tables: by table name,
  /// then the column's place, then the key. One that does not open is
  /// `CORRUPT`.
  List<_StoredValue> _checkValues() {
    final key = _key!;
    final header = Uint8List.fromList([sealedVersion, ...key.id]);
    final found = <_StoredValue>[];
    // a virtual table has no root page
    for (final row in _select(
      "SELECT name FROM sqlite_schema WHERE type = 'table' AND rootpage > 0 "
      "AND (substr(name, 1, 2) = 'x_' OR substr(name, 1, 6) = 'cache_') ORDER BY name",
    )) {
      final name = row['name'] as String;
      final table = isValidExtensionName(name) ? _valueTable(name) : null;
      if (table == null) continue;
      for (final column in table.columns) {
        for (final keys in _select(table.findSql(column), [header]).rows) {
          final stored = (
            table: table,
            column: column,
            row: [
              for (final (i, value) in keys.indexed)
                (
                  kind: table.key[i].kind,
                  value: _need(value, AmqhoraErrorCode.corrupt, 'A row of $name with a sealed value has a damaged key'),
                ),
            ],
          );
          _need(
            _openStored(stored, key),
            AmqhoraErrorCode.corrupt,
            'A sealed value in $name.$column does not open: it is damaged, or its row or name changed',
          );
          found.add(stored);
        }
      }
    }
    return found;
  }

  Uint8List? _openStored(_StoredValue v, DataKey key) {
    final sealed = _select(v.table.readSql(v.column), [for (final k in v.row) k.value]).single.values.single;
    return openWith(_sodium, key.seal, key.id, _valueContext(v.table.name, v.column, v.row), sealed as Uint8List);
  }

  /// Seals with [to] what [_checkValues] found, sealed with [from] now, in
  /// that order.
  void _resealValues(List<_StoredValue> values, DataKey from, DataKey to) {
    for (final v in values) {
      final plain = _openStored(v, from) ?? (throw StateError('A checked value changed'));
      final sealed = _sealWith(to, _valueContext(v.table.name, v.column, v.row), plain);
      _run(v.table.updateSql(v.column), [sealed, for (final k in v.row) k.value]);
    }
  }
}
