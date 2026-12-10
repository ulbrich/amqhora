/// The objects a schema script creates: name → (type, [normalizeSql] of the
/// statement).
///
/// Every statement starts with `CREATE` at the start of a line and ends with a
/// line ending in `;`; a trigger ends with the line `END;`. The schema is
/// written that way, and a test compares the result with what SQLite stores.
Map<String, (String, String)> canonicalSchema(String script) {
  final head = RegExp(r'^CREATE\s+(UNIQUE\s+)?(TABLE|INDEX|TRIGGER|VIEW)\s+(\w+)');
  final objects = <String, (String, String)>{};
  final lines = script.split(RegExp(r'\r?\n'));
  for (var i = 0; i < lines.length; i++) {
    final match = head.firstMatch(lines[i]);
    if (match == null) continue;
    final type = match[2]!.toLowerCase();
    final name = match[3]!;
    final statement = <String>[];
    for (; i < lines.length; i++) {
      final line = lines[i];
      final last = type == 'trigger' ? line == 'END;' : line.trimRight().endsWith(';');
      if (last) {
        statement.add(line.substring(0, line.lastIndexOf(';')));
        break;
      }
      statement.add(line);
    }
    objects[name] = (type, normalizeSql(statement.join('\n')));
  }
  return objects;
}

/// SQL without `--` comments and with every run of white space as one space
/// (only SQLite's white space: space, tab, LF, FF, CR; U+00A0 and friends are
/// part of a name to SQLite),
/// so that comments, line endings and alignment do not count when comparing a
/// file's schema with the canonical one. (The schema has no `--` inside
/// strings.)
String normalizeSql(String sql) =>
    sql.replaceAll(RegExp(r'--[^\n]*'), ' ').replaceAll(RegExp(r'[ \t\n\f\r]+'), ' ').trim();

/// Tables SQLite adds on its own: for AUTOINCREMENT (allowed in extension
/// tables) and for ANALYZE. Name → their fixed SQL, normalized.
const sqliteInternalTables = {
  'sqlite_sequence': 'CREATE TABLE sqlite_sequence(name,seq)',
  'sqlite_stat1': 'CREATE TABLE sqlite_stat1(tbl,idx,stat)',
  'sqlite_stat4': 'CREATE TABLE sqlite_stat4(tbl,idx,neq,nlt,ndlt,sample)',
};

/// Indexes of the canonical schema that only make queries faster: a file
/// written before they were added lacks them and is still a container (R9);
/// `repair` creates them.
const optimisationIndexes = {'nodes_parent', 'nodes_head', 'tombstones_version'};
