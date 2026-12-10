part of 'container.dart';

/// The formats of [AmqhoraExchange.exportTo] and [AmqhoraExchange.importFrom].
enum AmqhoraArchive {
  /// A folder of the file system.
  folder,

  /// A ZIP file: stored or deflated entries, UTF-8 names, no ZIP64.
  zip,

  /// An SQLite Archive (`sqlar`), as `sqlite3 -A` reads and writes it.
  sqlar,
}

/// Exchanging content with the file system and other archive formats, and
/// clean copies to share.
extension AmqhoraExchange on AmqhoraContainer {
  /// Writes a copy of the container to [path] without what should not travel
  /// with a shared file (README R11): the trash, soft-deleted versions,
  /// tombstones, unused content, container signatures and, unless [history],
  /// every version but the current one of each file. The copy gets a new
  /// container ID: it was never shared, so it has nothing to merge with.
  /// Deleted content is overwritten and the copy is vacuumed, so its free
  /// pages hold nothing. Sealed values stay sealed with the same keys.
  ///
  /// Throws a [FileSystemException] if [path] exists and a [StateError] if a
  /// transaction is open; neither takes an ID from the ID source. The copy is
  /// built under a temporary name next to [path], which holds an empty file
  /// meanwhile, and renamed into place at the end. On failure nothing is left
  /// behind.
  void exportCleanCopy(String path, {bool history = false}) {
    if (!_db.autocommit) throw StateError('Export a clean copy outside a transaction');
    try {
      File(path).createSync(exclusive: true); // the name is ours from now on
    } on PathExistsException {
      throw FileSystemException('The file exists', path);
    }
    final temporary = '$path.${_hex(SecureRandomSource().bytes(8))}.tmp';
    CommonDatabase? db;
    AmqhoraContainer? copy;
    try {
      _db.execute('VACUUM INTO ?', [temporary]);
      db = sqlite3.open(temporary);
      AmqhoraContainer._configure(db);
      final cleaner = copy = AmqhoraContainer._(
        db,
        _clock,
        _ids,
        false,
        info,
        _sodiumOrNull,
        _random,
        _argon2MemoryKiB,
        _argon2Passes,
      );
      final cleaned = db;
      cleaner._transaction(() {
        // the trash goes as a whole, also what was protected inside it
        final protected = [
          for (final row in cleaned.select('SELECT id FROM nodes WHERE is_deletable = 0')) row['id'] as Uint8List,
        ];
        cleaned.execute('UPDATE nodes SET is_deletable = 1 WHERE is_deletable = 0');
        cleaned.execute('DELETE FROM nodes WHERE deleted_at IS NOT NULL');
        for (final id in protected) {
          cleaned.execute('UPDATE nodes SET is_deletable = 0 WHERE id = ?', [id]);
        }
        for (final row in cleaned.select("SELECT id, head_version_id FROM nodes WHERE type = 'file'")) {
          final file = _id(row['id']);
          final head = row['head_version_id'] as Uint8List?;
          cleaner._removeVersions(file, {
            for (final v in cleaned.select(
              'SELECT id FROM versions WHERE node_id = ? AND (deleted_at IS NOT NULL OR (?2 AND id IS NOT ?3))',
              [file.bytes, history ? 0 : 1, head],
            ))
              _id(v['id']),
          });
        }
        cleaned.execute("DELETE FROM signatures WHERE scope = 'container'");
        cleaned.execute('DELETE FROM tombstones');
        cleaned.execute('DELETE FROM blobs WHERE NOT EXISTS (SELECT 1 FROM versions WHERE blob_hash = blobs.hash)');
        cleaned.execute("UPDATE meta SET value = ? WHERE key = 'container_id'", [_ids.next().toString()]);
      });
      cleaner._clearStatements(); // before the connection closes
      cleaned.execute('VACUUM');
      db = null;
      cleaned.close();
      File(temporary).renameSync(path);
    } catch (_) {
      copy?._clearStatements();
      db?.close();
      deleteDatabaseFiles(temporary);
      if (File(path).existsSync()) File(path).deleteSync();
      rethrow;
    }
  }

  /// Writes the current content of everything in [from] (the root by
  /// default) to [path]: a folder with files and subfolders, a ZIP file or an
  /// SQLite Archive. A file without content becomes an empty file; times are
  /// those of the current versions. Sealed names and content need the key
  /// (`LOCKED`). Returns the number of files written.
  ///
  /// [from] and what is exported must not be in the trash: `IN_TRASH` if
  /// [from] is, and what is inside a folder in the trash is left out.
  ///
  /// Throws a [FileSystemException] if [path] exists. For a folder it also
  /// throws one, before anything is written, if a name is not a portable file
  /// name (one of `\ : * ? " < > |`, a dot or space at the end, a name
  /// Windows reserves such as `CON` or `nul.txt`) or two names in one folder
  /// differ only in case. The folder is filled under a temporary name next to
  /// [path] and renamed at the end; ZIP and SQLite Archive files are created
  /// only if [path] does not exist. On failure nothing is left at [path], and
  /// nothing that was there before is touched.
  int exportTo(String path, {required AmqhoraArchive format, NodeId? from}) => _transaction(write: false, () {
    final folder = _existing(from ?? NodeId.root);
    if (folder.isFile) _fail(AmqhoraErrorCode.notAFolder, 'Node ${folder.id} is a file');
    if (isInTrash(folder.id)) _fail(AmqhoraErrorCode.inTrash, 'Node ${folder.id} is in the trash');
    final items = _exportItems(folder.id);
    if (FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.notFound) {
      throw FileSystemException('The path exists', path);
    }
    switch (format) {
      case AmqhoraArchive.folder:
        _exportFolder(path, items);
      case AmqhoraArchive.zip:
        _exportZip(path, items);
      case AmqhoraArchive.sqlar:
        _exportSqlar(path, items);
    }
    return items.where((i) => i.content != null).length;
  });

  /// Imports a folder of the file system, a ZIP file or an SQLite Archive
  /// into the folder [into] (the root by default), in one transaction: all
  /// of it or nothing. Folders that exist already are reused; a file whose
  /// name is taken fails with `NAME_TAKEN`, a name that breaks the rules
  /// (2.2) with `INVALID_NAME`. Every file gets one version with its content
  /// and the media type [mediaTypeOf] gives for its path, by default
  /// `application/octet-stream`. [mediaTypeOf] runs for every file before
  /// the import starts, so it sees the container as it was before and may
  /// use it. With [sealed], names and content are sealed. Symbolic links are
  /// skipped. Returns the number of files.
  ///
  /// First the archive is opened and its directory read, then [into] is
  /// checked, then the structure of the whole archive, then each entry in
  /// archive order (a folder's entries by the bytes of their names): its
  /// names, depth and content. A name that is not UTF-8 is `INVALID_NAME` at
  /// its entry; [mediaTypeOf] sees such a name with a lone surrogate.
  ///
  /// Archives are untrusted: content is read, inflated and stored one piece
  /// at a time, so a large entry never has to fit in memory. A damaged
  /// archive, an entry that inflates to more or less than it declares, and an
  /// SQLite Archive whose `sqlar` is not a table or holds values of the wrong
  /// type throw a [FormatException].
  int importFrom(
    String path, {
    required AmqhoraArchive format,
    NodeId? into,
    bool sealed = false,
    String Function(String path)? mediaTypeOf,
  }) {
    final source = switch (format) {
      AmqhoraArchive.folder => _folderSource(path),
      AmqhoraArchive.zip => _zipSource(path),
      AmqhoraArchive.sqlar => _sqlarSource(path),
    };
    try {
      final mediaTypes = [
        for (final item in source.items)
          item.pieces == null ? null : mediaTypeOf?.call(item.path) ?? 'application/octet-stream',
      ];
      return _transaction(() {
        final top = _existing(into ?? NodeId.root);
        if (top.isFile) _fail(AmqhoraErrorCode.notAFolder, 'Node ${top.id} is a file');
        // damage the archive declares, before anything is written
        source.check();
        // each folder by its parent and name; walked down from the top, not
        // recursively: a path may have thousands of levels (D9)
        final folders = <(NodeId, String), NodeId>{};
        NodeId folderAt(List<String> parts) {
          var parent = top.id;
          // a leading `/` names the target itself, as in the other
          // implementations: `/a` is `a`, `/` is the target
          for (final (k, name) in parts.indexed) {
            if (k == 0 && name.isEmpty) continue;
            parent = folders[(parent, name)] ??= () {
              // a name that is not valid, such as one that is not UTF-8,
              // names no folder: creating it fails with INVALID_NAME
              final existing = !isValidName(name)
                  ? const <Row>[]
                  : _select(
                      "SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND type = 'folder' "
                      "AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?)",
                      [parent.bytes, name, _nameMac(name)],
                    );
              return existing.isEmpty
                  ? createFolder(name, parent: parent, sealedName: sealed)
                  : _id(existing.first['id']);
            }();
          }
          return parent;
        }

        var files = 0;
        for (final (i, item) in source.items.indexed) {
          final parts = item.path.split('/');
          final pieces = item.pieces;
          if (pieces == null) {
            folderAt(parts);
            continue;
          }
          final file = createFile(parts.last, parent: folderAt(parts.sublist(0, parts.length - 1)), sealedName: sealed);
          _writePieces(file, item.size, pieces, mediaType: mediaTypes[i]!, sealed: sealed);
          files++;
        }
        return files;
      });
    } finally {
      source.close();
    }
  }

  /// [write] for content of [size] bytes that comes in [pieces] of any size,
  /// read twice if it is larger than a chunk: once for the hash, once to
  /// store it chunk by chunk. A FormatException if the content is not [size]
  /// bytes long.
  VersionId _writePieces(
    NodeId file,
    int size,
    Iterable<Uint8List> Function() pieces, {
    required String mediaType,
    required bool sealed,
  }) {
    Never changed() => throw const FormatException('Content changed or is not as long as declared');
    if (size <= info.chunkSize) {
      final all = BytesBuilder(copy: false);
      for (final piece in pieces()) {
        all.add(piece);
        if (all.length > size) changed();
      }
      if (all.length != size) changed();
      return write(file, all.takeBytes(), mediaType: mediaType, sealed: sealed);
    }
    // the hash of what passes through, checked against the declared size
    (Iterable<Uint8List>, Uint8List Function()) hashed() {
      final hashing = sealed ? Sha256Hasher.hmac(_key!.content) : Sha256Hasher();
      var total = 0;
      Iterable<Uint8List> pass() sync* {
        for (final piece in pieces()) {
          total += piece.length;
          if (total > size) changed();
          hashing.add(piece);
          yield piece;
        }
      }

      return (
        pass(),
        () {
          final hash = hashing.close();
          if (total != size) changed();
          return hash;
        },
      );
    }

    late final Uint8List hash;
    return _writeVersion(
      file,
      size,
      () {
        final (pass, result) = hashed();
        for (final _ in pass) {}
        return hash = result();
      },
      () sync* {
        final chunkSize = info.chunkSize;
        final buffer = BytesBuilder(copy: false);
        // the second pass must read what the first one hashed
        final (pass, result) = hashed();
        for (final piece in pass) {
          buffer.add(piece);
          if (buffer.length >= chunkSize) {
            final bytes = buffer.takeBytes();
            var offset = 0;
            for (; bytes.length - offset >= chunkSize; offset += chunkSize) {
              yield Uint8List.sublistView(bytes, offset, offset + chunkSize);
            }
            buffer.add(Uint8List.sublistView(bytes, offset));
          }
        }
        if (!_sameBytes(result(), hash)) changed();
        if (buffer.length > 0) yield buffer.takeBytes();
      },
      mediaType: mediaType,
      comment: null,
      createdBy: null,
      sealed: sealed,
    );
  }

  /// What [exportTo] writes of [folder], a folder before what is inside it.
  /// It walks with a stack of its own, not by recursion. A node more than
  /// [maxDepth] levels below the root, which only a damaged file can hold,
  /// is `CORRUPT`: that bounds every path.
  List<_ExportItem> _exportItems(NodeId folder) {
    final top = _depth(folder);
    Never tooDeep(NodeId id) => _fail(AmqhoraErrorCode.corrupt, 'Node $id is more than $maxDepth levels deep');
    if (top > maxDepth) tooDeep(folder);
    final items = <_ExportItem>[];
    // per folder on the way down: its path and the children still to go;
    // the children of the last folder are stack.length levels below [folder]
    final first = children(folder);
    if (first.isNotEmpty && top + 1 > maxDepth) tooDeep(first.first.id);
    final stack = [('', first.iterator)];
    while (stack.isNotEmpty) {
      final (prefix, rest) = stack.last;
      if (!rest.moveNext()) {
        stack.removeLast();
        continue;
      }
      final n = rest.current;
      if (n.isNameSealed && _key == null) _fail(AmqhoraErrorCode.locked, 'A name is sealed');
      // names are checked when they are read; this keeps an export inside its
      // target even if one slipped through
      if (!isValidName(n.name)) _fail(AmqhoraErrorCode.corrupt, 'Node ${n.id} has an invalid name');
      final path = '$prefix${n.name}';
      final head = n.head == null
          ? null
          : version(n.head!) ?? _fail(AmqhoraErrorCode.notFound, 'No version ${n.head} of ${n.id}');
      items.add((
        id: n.id,
        path: path,
        modified: head == null ? n.updatedAt : head.createdAt,
        size: head?.size ?? 0,
        // the version as found, not looked up again by the node's ID
        content: n.isFile ? () => head == null ? Uint8List(0) : _readBlob(head) : null,
        pieces: n.isFile ? () => head == null ? const <Uint8List>[] : _blobPieces(head) : null,
      ));
      if (!n.isFile) {
        final below = children(n.id);
        // n is top + stack.length levels below the root
        if (below.isNotEmpty && top + stack.length + 1 > maxDepth) tooDeep(below.first.id);
        stack.add(('$path/', below.iterator));
      }
    }
    return items;
  }
}

/// [modified]: Unix milliseconds; [size]: the declared size of the content,
/// which [content] gives whole and [pieces] chunk by chunk (both `null` for
/// a folder).
typedef _ExportItem = ({
  NodeId id,
  String path,
  int modified,
  int size,
  Uint8List Function()? content,
  Iterable<Uint8List> Function()? pieces,
});

/// A file or folder to import: a folder has no [pieces]; a file has [size]
/// bytes that [pieces] gives, each time it is called.
typedef _ImportItem = ({String path, int size, Iterable<Uint8List> Function()? pieces});

/// [check] finds the damage the archive declares, before anything is
/// written and after the target is checked.
typedef _ImportSource = ({List<_ImportItem> items, void Function() check, void Function() close});

/// The Unix modes `sqlite3 -A` writes for directories and files.
const _sqlarDirectory = 0x41ed, _sqlarFile = 0x81a4;

/// Names Windows reserves, also with an extension: `CON`, `nul.txt`.
final _reservedName = RegExp(r'^(con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³])(\..*)?$', caseSensitive: false);
final _unportable = RegExp(r'[\\:*?"<>|]');

/// Writes [items] to a new folder at [path]: under a temporary name next to
/// it first, then renamed. Only the temporary folder is ever deleted.
void _exportFolder(String path, List<_ExportItem> items) {
  final seen = <String>{};
  for (final item in items) {
    final name = item.path.substring(item.path.lastIndexOf('/') + 1);
    if (_unportable.hasMatch(name) || name.endsWith('.') || name.endsWith(' ') || _reservedName.hasMatch(name)) {
      throw FileSystemException('The name of node ${item.id} is not a portable file name', path);
    }
    // the parent's path is checked already, so a clash is between siblings
    if (!seen.add(_simpleLower(item.path))) {
      throw FileSystemException('The name of node ${item.id} differs from another only in case', path);
    }
  }
  // a temporary folder is private (0700); the export inside it gets the usual
  // permissions and is renamed into place
  final temporary = Directory(path).parent.createTempSync('.amqhora-export-');
  final out = Directory('${temporary.path}${Platform.pathSeparator}out');
  try {
    out.createSync();
    for (final item in items) {
      final parts = item.path.split('/');
      if (parts.any((p) => !isValidName(p))) {
        _fail(AmqhoraErrorCode.corrupt, 'Node ${item.id} has an invalid name');
      }
      final target = [out.path, ...parts].join(Platform.pathSeparator);
      // a file system that folds case or normalises names otherwise
      if (FileSystemEntity.typeSync(target, followLinks: false) != FileSystemEntityType.notFound) {
        throw FileSystemException('The name of node ${item.id} clashes with another in the file system', path);
      }
      if (item.content == null) {
        Directory(target).createSync();
      } else {
        File(target).createSync(exclusive: true);
        final file = File(target).openSync(mode: FileMode.writeOnly);
        try {
          for (final piece in item.pieces!()) {
            file.writeFromSync(piece);
          }
          file.flushSync();
        } finally {
          file.closeSync();
        }
        setModified(target, item.modified);
      }
    }
    if (FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.notFound) {
      throw FileSystemException('The path exists', path);
    }
    // never onto something put there meanwhile, such as an empty folder
    renameNoReplace(out.path, path);
  } finally {
    temporary.deleteSync(recursive: true);
  }
}

void _exportZip(String path, List<_ExportItem> items) {
  // what needs ZIP64 fails before anything is written or read
  Never tooLarge(String what) =>
      throw FileSystemException('The export is too large for a ZIP file without ZIP64: $what');
  if (items.length >= 0xffff) tooLarge('${items.length} entries');
  var directory = 0;
  for (final item in items) {
    if (item.size >= 0xffffffff) tooLarge('node ${item.id} has ${item.size} bytes');
    // a folder's name ends with `/`
    final name = utf8.encode(item.path).length + (item.content == null ? 1 : 0);
    if (name > 0xffff) tooLarge('the path of node ${item.id} has $name bytes');
    directory += 46 + name + 9; // the central record with its timestamp field
  }
  if (directory >= 0xffffffff) tooLarge('the directory is too large');
  final zip = ZipWriter(path); // fails if the file exists
  try {
    for (final item in items) {
      final pieces = item.pieces;
      zip.add(
        pieces == null
            ? ZipEntry(item.path, item.modified)
            : ZipEntry.pieces(item.path, item.modified, item.size, pieces),
      );
    }
    zip.close();
  } catch (_) {
    zip.abort();
    File(path).deleteSync();
    rethrow;
  }
}

void _exportSqlar(String path, List<_ExportItem> items) {
  try {
    File(path).createSync(exclusive: true);
  } on PathExistsException {
    throw FileSystemException('The path exists', path);
  }
  var done = false;
  try {
    final archive = sqlite3.open(path);
    try {
      archive.execute('CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)');
      archive.execute('BEGIN');
      final insert = archive.prepare('INSERT INTO sqlar (name, mode, mtime, sz, data) VALUES (?, ?, ?, ?, ?)');
      for (final item in items) {
        final content = item.content?.call();
        final deflated = content == null || content.isEmpty ? null : ZLibCodec().encode(content);
        insert.execute([
          item.path,
          content == null ? _sqlarDirectory : _sqlarFile,
          floorDiv(item.modified, 1000), // also before 1970
          content?.length ?? 0,
          // stored as is when compressing does not make it smaller
          deflated != null && deflated.length < content!.length ? deflated : content,
        ]);
      }
      insert.close();
      archive.execute('COMMIT');
      done = true;
    } finally {
      archive.close();
    }
  } finally {
    if (!done) deleteDatabaseFiles(path);
  }
}

/// The entries of a folder of the file system, without following links,
/// each folder before what is inside it and a folder's entries by the bytes
/// of their names; files are read a chunk at a time.
///
/// `dart:io` decodes names that are not UTF-8 with U+FFFD and gives no way to
/// their bytes. Such a name is recognised by the path it decodes to: nothing
/// is there, or two entries of one folder share it. It becomes a name that
/// is not valid, so the import fails with `INVALID_NAME` at its entry.
_ImportSource _folderSource(String root) {
  if (!Directory(root).existsSync()) throw FileSystemException('No such folder', root);
  final items = <_ImportItem>[];
  final sep = Platform.pathSeparator;
  // per folder on the way down: its path in the archive, the entries still
  // to go, and the folders from the root to it as listed (`null` where
  // folders cannot be opened without following links)
  final rootKey = listFolder(root, root: true);
  final stack = [
    ('', _sortedEntries(root), rootKey == null ? null : <ListedFolder>[(path: root, key: rootKey)]),
  ];
  while (stack.isNotEmpty) {
    final (prefix, rest, folders) = stack.last;
    if (!rest.moveNext()) {
      stack.removeLast();
      continue;
    }
    final (e, notUtf8) = rest.current;
    final name = e.path.substring(e.path.lastIndexOf(sep) + 1);
    final path = '$prefix${notUtf8 ? '$_notUtf8$name' : name}';
    switch (e) {
      case File():
        if (notUtf8) {
          items.add((path: path, size: 0, pieces: () => readListedFile(e.path, null, defaultChunkSize)));
        } else {
          // opened without following a link, and later read only if it is
          // still the same file
          final listed = listFile(e.path);
          final key = listed?.key;
          items.add((
            path: path,
            size: listed?.size ?? e.lengthSync(),
            pieces: () => readListedFile(e.path, key, defaultChunkSize, folders: folders ?? const []),
          ));
        }
      case Directory():
        items.add((path: path, size: 0, pieces: null));
        // what is inside cannot be listed, and the import fails at the folder
        if (!notUtf8) {
          final key = folders == null ? null : listFolder(e.path);
          stack.add(('$path/', _sortedEntries(e.path), key == null ? null : [...folders!, (path: e.path, key: key)]));
        }
      default: // links
    }
  }
  return (items: items, check: () {}, close: () {});
}

/// The entries of the folder at [path] by the UTF-8 bytes of their names,
/// each with whether its name is not UTF-8.
Iterator<(FileSystemEntity, bool)> _sortedEntries(String path) {
  final entries = Directory(path).listSync(followLinks: false);
  final count = <String, int>{};
  for (final e in entries) {
    count[e.path] = (count[e.path] ?? 0) + 1;
  }
  final keys = {for (final e in entries) e: utf8.encode(e.path)};
  return [
    for (final e in entries..sort((a, b) => _compareBytes(keys[a]!, keys[b]!)))
      (
        e,
        e.path.contains('\uFFFD') &&
            (count[e.path]! > 1 ||
                FileSystemEntity.typeSync(e.path, followLinks: false) == FileSystemEntityType.notFound),
      ),
  ].iterator;
}

/// Marks a name that is not UTF-8: a lone surrogate makes it not valid.
const _notUtf8 = '\uD800';

/// [raw] decoded as UTF-8; bytes that are not UTF-8 become a name that is
/// not valid (it starts with a lone surrogate), so that creating it fails
/// with `INVALID_NAME`.
String _decodeName(List<int> raw) {
  try {
    return decodeUtf8(raw);
  } on FormatException {
    return '$_notUtf8${decodeUtf8(raw, allowMalformed: true)}';
  }
}

/// A `/`-separated path of [raw] bytes, each name decoded by [_decodeName].
String _decodePath(List<int> raw) {
  final names = <String>[];
  var start = 0;
  for (var i = 0; i <= raw.length; i++) {
    if (i == raw.length || raw[i] == 0x2F) {
      names.add(_decodeName(raw.sublist(start, i)));
      start = i + 1;
    }
  }
  return names.join('/');
}

_ImportSource _zipSource(String path) {
  final zip = ZipReader(path);
  return (
    items: [
      for (final e in zip.entries) (path: e.name, size: e.size, pieces: e.isDirectory ? null : () => zip.read(e)),
    ],
    check: zip.check,
    close: zip.close,
  );
}

/// The entries of an SQLite Archive, opened read-only and without trusting
/// its schema; the content of one row at a time, inflated piece by piece.
_ImportSource _sqlarSource(String path) {
  if (!File(path).existsSync()) throw FileSystemException('No such file', path);
  final archive = sqlite3.open(path, mode: OpenMode.readOnly);
  T guarded<T>(T Function() body) {
    try {
      return body();
    } on SqliteException catch (e) {
      throw FormatException('Not an SQLite Archive: ${e.message}');
    }
  }

  try {
    final items = guarded(() {
      archive.execute('PRAGMA trusted_schema = OFF');
      final type = archive.select("SELECT type FROM sqlite_schema WHERE name = 'sqlar' COLLATE NOCASE").firstOrNull;
      if (type?['type'] != 'table') throw const FormatException('Not an SQLite Archive: no table sqlar');
      final rowid = _sqlarRowid(archive);
      return [
        for (final row in archive.select(
          "SELECT CASE typeof(name) WHEN 'text' THEN CAST(name AS BLOB) ELSE name END AS name, "
          "typeof(name) = 'text' AS name_is_text, mode, mtime, sz, typeof(data) AS data_type, "
          "${rowid ?? 'NULL'} AS row_key FROM sqlar ORDER BY name",
        ))
          ?_sqlarItem(archive, row, rowid, guarded),
      ];
    });
    return (items: items, check: () {}, close: archive.close);
  } catch (_) {
    archive.close();
    rethrow;
  }
}

/// A name of the rowid of `sqlar` that no column of it takes, or `null` for a
/// table without rowid or with columns of all three names.
String? _sqlarRowid(CommonDatabase archive) {
  final withoutRowid = archive
      .select("SELECT wr FROM pragma_table_list WHERE schema = 'main' AND name = 'sqlar' COLLATE NOCASE")
      .firstOrNull?['wr'];
  if (withoutRowid == 1) return null;
  final taken = {
    for (final row in archive.select("SELECT name FROM pragma_table_xinfo('sqlar')"))
      if (row['name'] case final String name) name.toLowerCase(),
  };
  return const ['rowid', '_rowid_', 'oid'].where((alias) => !taken.contains(alias)).firstOrNull;
}

/// The stored data of one row of `sqlar`: by the rowid the listing read, so
/// that a crafted `name` column that compares without case (`COLLATE NOCASE`)
/// cannot give one entry another's data; or, in a table without rowid, by the
/// exact bytes of its name, where two rows with that name are a damaged
/// archive.
Object? _sqlarData(CommonDatabase archive, String name, String? rowid, Object? key) {
  if (rowid != null && key is int) {
    final found = archive.select('SELECT data FROM sqlar WHERE $rowid = ?', [key]);
    if (found.isEmpty) throw FormatException('The archive entry "$name" is not a BLOB');
    return found.first['data'];
  }
  // the exact bytes, whatever collation the column has
  final found = archive.select('SELECT data FROM sqlar WHERE name = ? COLLATE BINARY', [name]);
  if (found.isEmpty) throw FormatException('The archive entry "$name" is not a BLOB');
  if (found.length > 1) throw FormatException('Two archive entries are named "$name"');
  return found.first['data'];
}

/// One row of `sqlar` as an item, `null` for a link; a [FormatException] for
/// a value of the wrong type.
_ImportItem? _sqlarItem(
  CommonDatabase archive,
  Map<String, Object?> row,
  String? rowid,
  T Function<T>(T Function()) guarded,
) {
  final (raw, mode, mtime, size, dataType) = (row['name'], row['mode'], row['mtime'], row['sz'], row['data_type']);
  final key = row['row_key'];
  if (row['name_is_text'] != 1 || raw is! Uint8List || mode is! int || mtime is! int || size is! int || size < 0) {
    throw const FormatException('An SQLite Archive row has a value of the wrong type');
  }
  // a name that is not UTF-8 fails at its entry
  final name = _decodePath(raw);
  if (dataType != 'blob' && dataType != 'null') throw FormatException('The archive entry "$name" is not a BLOB');
  // ±8.64e15 ms, as every implementation reads it (abs() of the smallest
  // integer is negative)
  if (mtime > 8640000000000 || mtime < -8640000000000) {
    throw FormatException('The archive entry "$name" has an invalid time');
  }
  final kind = mode & 0xf000;
  if (kind != 0x4000 && kind != 0x8000) return null;
  return (
    path: name,
    size: kind == 0x4000 ? 0 : size,
    pieces: kind == 0x4000
        ? null
        : () sync* {
            final data = guarded(() => _sqlarData(archive, name, rowid, key));
            if (data is! Uint8List?) throw FormatException('The archive entry "$name" is not a BLOB');
            final stored = data ?? Uint8List(0);
            // zlib-compressed unless it is as long as the file
            if (stored.length == size) {
              yield stored;
            } else {
              try {
                yield* inflate([stored], raw: false, size: size);
              } on FormatException {
                throw FormatException('The archive entry "$name" is damaged');
              }
            }
          },
  );
}

/// Every code point of [s] by its simple lowercase mapping (UnicodeData.txt
/// field 13): no final sigma, no mapping to several code points, U+0130 to
/// U+0069. Folder export compares names with it; Dart's Unicode tables may be
/// older than the newest standard.
String _simpleLower(String s) => String.fromCharCodes([
  for (final r in s.runes)
    if (r == 0x130)
      0x69
    else
      ...() {
        final lower = String.fromCharCode(r).toLowerCase().runes;
        // a mapping to several code points is not a simple one
        return lower.length == 1 ? lower : [r];
      }(),
]);
