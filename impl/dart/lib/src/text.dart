/// Text with its exact bytes. Names and other text are bytes (SPECIFICATION 2.2),
/// but `utf8.decode`, and with it `package:sqlite3` for TEXT columns, drops
/// a leading U+FEFF (a byte order mark).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:sqlite3/common.dart';

/// [bytes] decoded as UTF-8, every leading U+FEFF kept. Throws a
/// [FormatException] for bytes that are not UTF-8, unless [allowMalformed].
String decodeUtf8(List<int> bytes, {bool allowMalformed = false}) {
  var marks = 0;
  while (bytes.length >= 3 * marks + 3 &&
      bytes[3 * marks] == 0xEF &&
      bytes[3 * marks + 1] == 0xBB &&
      bytes[3 * marks + 2] == 0xBF) {
    marks++;
  }
  if (marks == 0) return utf8.decode(bytes, allowMalformed: allowMalformed);
  final rest = bytes is Uint8List ? Uint8List.sublistView(bytes, 3 * marks) : bytes.sublist(3 * marks);
  return '${'﻿' * marks}${utf8.decode(rest, allowMalformed: allowMalformed)}';
}

/// SQL that selects [column] as [alias] (by default the column's name) so
/// that [selectExact] reads text with its exact bytes: text as a BLOB, with a
/// marker column `"<alias>:text"`; other types as they are.
String exactColumn(String column, [String? alias]) {
  final name = alias ?? column.substring(column.lastIndexOf('.') + 1);
  return "CASE typeof($column) WHEN 'text' THEN CAST($column AS BLOB) ELSE $column END AS $name, "
      "typeof($column) = 'text' AS \"$name:text\"";
}

/// The rows of [sql], with the columns of [exactColumn] decoded exactly: a
/// value that is text in the database is a [String] here, and every other
/// value is as `package:sqlite3` gives it. Throws a [FormatException] for
/// text that is not UTF-8, as `package:sqlite3` does.
List<Map<String, Object?>> selectExact(CommonDatabase db, String sql, [List<Object?> args = const []]) =>
    exactRows(db.select(sql, args));

/// [selectExact] for rows already read.
List<Map<String, Object?>> exactRows(ResultSet result) {
  final names = result.columnNames;
  final exact = <String>{
    for (final n in names)
      if (n.endsWith(':text')) n.substring(0, n.length - 5),
  };
  return [
    for (final row in result)
      {
        for (final n in names)
          if (!n.endsWith(':text'))
            n: exact.contains(n) && row['$n:text'] == 1 ? decodeUtf8(row[n] as Uint8List) : row[n],
      },
  ];
}
