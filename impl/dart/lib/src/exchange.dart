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
extension _Exchange on AmqhoraContainer {
  void _exportCleanCopy(String path, {bool history = false}) {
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
        // derived data may hold text of what a clean copy leaves out (R11);
        // virtual tables first, with their shadow tables
        while (true) {
          final row = cleaned
              .select(
                r"SELECT name FROM sqlite_schema WHERE type = 'table' AND name LIKE 'cache\_%' ESCAPE '\' "
                "ORDER BY sql NOT LIKE 'CREATE VIRTUAL%', name LIMIT 1",
              )
              .firstOrNull;
          if (row == null) break;
          cleaner._clearStatements();
          cleaned.execute('DROP TABLE "${(row['name'] as String).replaceAll('"', '""')}"');
        }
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

  /// [AmqhoraExchange.exportTo].
  int _exportTo(String path, {required AmqhoraArchive format, NodeId? from}) => _transaction(write: false, () {
    final folder = _existing(from ?? NodeId.root);
    if (folder.isFile) _fail(AmqhoraErrorCode.notAFolder, 'Node ${folder.id} is a file');
    if (_isInTrash(folder.id)) _fail(AmqhoraErrorCode.inTrash, 'Node ${folder.id} is in the trash');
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

  /// [AmqhoraExchange.importFrom].
  int _importFrom(
    String path, {
    required AmqhoraArchive format,
    NodeId? into,
    bool sealed = false,
    bool updateExisting = false,
    Sealing sealing = Sealing.likeCurrent,
    String? comment,
    String? author,
    String Function(String path)? mediaTypeOf,
  }) {
    // `sealed` seals the content too
    final contentSealing = sealed ? Sealing.sealed : sealing;
    // a connection that refuses writes fails first, before the archive or
    // folder is read and before [into] is checked: BEGIN IMMEDIATE fails
    if (_queryOnly(_db)) _transaction(() {});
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
                  ? createFolder(name, into: parent, sealedName: sealed)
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
          final parent = folderAt(parts.sublist(0, parts.length - 1));
          final name = parts.last;
          // with [updateExisting], a file of that name gets a new version
          // instead; the checks that let its name be looked up come first
          NodeId? existing;
          if (updateExisting) {
            _checkNameLookup(parent, name, sealed);
            existing = _select(
              "SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND type = 'file' "
              "AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?)",
              [parent.bytes, name, _nameMac(name)],
            ).map((r) => _id(r['id'])).firstOrNull;
          }
          final file = existing ?? createFile(name, into: parent, sealedName: sealed);
          _writePieces(
            file,
            item.size,
            pieces,
            mediaType: mediaTypes[i]!,
            sealing: contentSealing,
            comment: comment,
            author: author,
          );
          files++;
        }
        return files;
      });
    } finally {
      source.close();
    }
  }

  /// [write] for content of [size] bytes that comes in [pieces] of any size,
  /// read twice if it is larger than a chunk: once for the hash, once to store
  /// it chunk by chunk. A [DamagedArchiveException] if the content is not
  /// [size] bytes long: for content of at most a chunk before the checks of
  /// [write], for longer content after them.
  VersionId _writePieces(
    NodeId file,
    int size,
    Iterable<Uint8List> Function() pieces, {
    required String mediaType,
    required Sealing sealing,
    required String? comment,
    required String? author,
  }) {
    Never changed() => throw const DamagedArchiveException('Content changed or is not as long as declared');
    if (size <= info.chunkSize) {
      final all = BytesBuilder(copy: false);
      for (final piece in pieces()) {
        all.add(piece);
        if (all.length > size) changed();
      }
      if (all.length != size) changed();
      return write(file, all.takeBytes(), mediaType: mediaType, sealing: sealing, comment: comment, author: author);
    }
    // the hash of what passes through, keyed if the version is [sealed],
    // checked against the declared size
    (Iterable<Uint8List>, Uint8List Function()) hashed(bool sealed) {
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
    // whether the version is sealed, as the checks of [write] resolved it
    late final bool sealed;
    return _writeVersion(
      file,
      size,
      (resolved) {
        sealed = resolved;
        final (pass, result) = hashed(sealed);
        for (final _ in pass) {}
        return hash = result();
      },
      () sync* {
        final chunkSize = info.chunkSize;
        final buffer = BytesBuilder(copy: false);
        // the second pass must read what the first one hashed
        final (pass, result) = hashed(sealed);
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
      comment: comment,
      author: author,
      sealing: sealing,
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
          : _versionOrNull(n.head!) ?? _fail(AmqhoraErrorCode.notFound, 'No version ${n.head} of ${n.id}');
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

/// Whether [name] is one Windows reserves, also with an extension: `CON`,
/// `nul.txt`, `Com1`, `lpt¹.x`. The part before the first dot counts, its
/// ASCII letters in either case.
bool _reservedName(String name) {
  final dot = name.indexOf('.');
  final stem = (dot < 0 ? name : name.substring(0, dot)).runes.toList();
  if (stem.length < 3) return false;
  final prefix = _foldAscii(String.fromCharCodes(stem.take(3)));
  final rest = stem.sublist(3);
  return switch (prefix) {
    'con' || 'prn' || 'aux' || 'nul' => rest.isEmpty,
    'com' || 'lpt' => rest.length == 1 && ((rest[0] >= 0x30 && rest[0] <= 0x39) || '¹²³'.runes.contains(rest[0])),
    _ => false,
  };
}

final _unportable = RegExp(r'[\\:*?"<>|]');

/// Whether [name] can be a file name everywhere, as an export to a folder
/// ([AmqhoraArchive.folder]) requires: none of `\ : * ? " < > |`, no dot or
/// space at the end, not a name Windows reserves such as `CON` or
/// `nul.txt`. The rule is the same on every platform and in every library.
/// Two names in one folder must also differ in [portableNameKey].
bool portableName(String name) =>
    !(_unportable.hasMatch(name) || name.endsWith('.') || name.endsWith(' ') || _reservedName(name));

/// [name] with every character replaced by its simple lowercase mapping
/// (`UnicodeData.txt`, field 13): one character for one, without the rule
/// for a final sigma, so `İ` (U+0130) becomes `i`. Two names in one folder
/// with the same key clash in an export to a folder. Dart's Unicode tables
/// may be of another Unicode version than another library's.
String portableNameKey(String name) => String.fromCharCodes([
  for (final r in name.runes)
    if (r == 0x130)
      0x69
    else
      ...() {
        final lower = String.fromCharCode(r).toLowerCase().runes;
        // a mapping to several code points is not a simple one; U+0130 is
        // the only character that has one
        return lower.length == 1 ? lower : [r];
      }(),
]);

/// Writes [items] to a new folder at [path]: under a temporary name next to
/// it first, then renamed. Only the temporary folder is ever deleted.
void _exportFolder(String path, List<_ExportItem> items) {
  final seen = <String>{};
  for (final item in items) {
    final name = item.path.substring(item.path.lastIndexOf('/') + 1);
    if (!portableName(name)) {
      throw UnportableNameException('The name of node ${item.id} is not a portable file name', path);
    }
    // the parent's path is checked already, so a clash is between siblings
    if (!seen.add(portableNameKey(item.path))) {
      throw UnportableNameException('The name of node ${item.id} differs from another only in case', path);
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
        throw UnportableNameException('The name of node ${item.id} clashes with another in the file system', path);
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
          // a plain fsync, also on macOS and with fullSync, where Go, Rust,
          // Kotlin's FileChannel, Node and Erlang would also empty the drive's
          // cache (F_FULLFSYNC): an export is a copy, and a power failure costs
          // at most the copy, never the container's data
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
      throw TooLargeForZipException('The export is too large for a ZIP file without ZIP64: $what');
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

/// The entries of a folder of the file system that are regular files or
/// folders, without following links (links, FIFOs, sockets and devices are
/// left out), each folder before what is inside it and a folder's entries
/// by the bytes of their names; files are read a chunk at a time.
///
/// `dart:io` decodes names that are not UTF-8 with U+FFFD and gives no way to
/// their bytes. Such a name is recognised by the path it decodes to: nothing
/// is there, or two entries of one folder share it. It becomes a name that
/// is not valid, so the import fails with `INVALID_NAME` at its entry.
_ImportSource _folderSource(String root) {
  // a path that is missing or not a folder fails as listing it does, with
  // the error of the file system (a [PathNotFoundException], or a
  // [FileSystemException] with the OS error ENOTDIR), for the path as given
  if (FileSystemEntity.typeSync(root) != FileSystemEntityType.directory) {
    try {
      Directory(root).listSync();
    } on PathNotFoundException catch (e) {
      throw PathNotFoundException(root, e.osError ?? const OSError(), e.message);
    } on FileSystemException catch (e) {
      throw FileSystemException(e.message, root, e.osError);
    }
  }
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
      // `dart:io` lists FIFOs, sockets and devices as files; they are left
      // out as links are. It does not know devices, which it reports as
      // nothing there, as it does a file removed since the listing.
      case File() when !notUtf8 && FileSystemEntity.typeSync(e.path, followLinks: false) != FileSystemEntityType.file:
        break;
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
/// its schema; the content of one row at a time, inflated piece by piece. A
/// file that cannot be read (missing, without permission, a folder) is the
/// [FileSystemException] a ZIP file gives; one that can be read but is not
/// an SQLite Archive is a [DamagedArchiveException].
_ImportSource _sqlarSource(String path) {
  // as [ZipReader] opens it, so that both fail alike
  File(path).openSync().closeSync();
  final CommonDatabase archive;
  try {
    archive = sqlite3.open(path, mode: OpenMode.readOnly);
  } on SqliteException catch (e) {
    // the file changed since it was opened above
    throw FileSystemException('Cannot open file', path, OSError(e.message));
  }
  T guarded<T>(T Function() body) {
    try {
      return body();
    } on SqliteException catch (e) {
      throw DamagedArchiveException('Not an SQLite Archive: ${e.message}');
    }
  }

  try {
    final items = guarded(() {
      archive.execute('PRAGMA trusted_schema = OFF');
      final type = archive.select("SELECT type FROM sqlite_schema WHERE name = 'sqlar' COLLATE NOCASE").firstOrNull;
      if (type?['type'] != 'table') throw const DamagedArchiveException('Not an SQLite Archive: no table sqlar');
      final rowid = _sqlarRowid(archive);
      // in the order of the names' bytes, whatever collation the archive declares: the IDs are drawn in this order
      return [
        for (final row in archive.select(
          "SELECT CASE typeof(name) WHEN 'text' THEN CAST(name AS BLOB) ELSE name END AS name, "
          "typeof(name) = 'text' AS name_is_text, mode, mtime, sz, typeof(data) AS data_type, "
          "${rowid ?? 'NULL'} AS row_key FROM sqlar ORDER BY name COLLATE BINARY",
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
    if (found.isEmpty) throw DamagedArchiveException('The archive entry "$name" is not a BLOB');
    return found.first['data'];
  }
  // the exact bytes, whatever collation the column has
  final found = archive.select('SELECT data FROM sqlar WHERE name = ? COLLATE BINARY', [name]);
  if (found.isEmpty) throw DamagedArchiveException('The archive entry "$name" is not a BLOB');
  if (found.length > 1) throw DamagedArchiveException('Two archive entries are named "$name"');
  return found.first['data'];
}

/// One row of `sqlar` as an item, `null` for a link; a
/// [DamagedArchiveException] for a value of the wrong type.
_ImportItem? _sqlarItem(
  CommonDatabase archive,
  Map<String, Object?> row,
  String? rowid,
  T Function<T>(T Function()) guarded,
) {
  final (raw, mode, mtime, size, dataType) = (row['name'], row['mode'], row['mtime'], row['sz'], row['data_type']);
  final key = row['row_key'];
  if (row['name_is_text'] != 1 || raw is! Uint8List || mode is! int || mtime is! int || size is! int || size < 0) {
    throw const DamagedArchiveException('An SQLite Archive row has a value of the wrong type');
  }
  // a name that is not UTF-8 fails at its entry
  final name = _decodePath(raw);
  if (dataType != 'blob' && dataType != 'null') {
    throw DamagedArchiveException('The archive entry "$name" is not a BLOB');
  }
  // ±8.64e15 ms, as every implementation reads it (abs() of the smallest
  // integer is negative)
  if (mtime > 8640000000000 || mtime < -8640000000000) {
    throw DamagedArchiveException('The archive entry "$name" has an invalid time');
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
            if (data is! Uint8List?) throw DamagedArchiveException('The archive entry "$name" is not a BLOB');
            final stored = data ?? Uint8List(0);
            // zlib-compressed unless it is as long as the file
            if (stored.length == size) {
              yield stored;
            } else {
              try {
                yield* inflate([stored], raw: false, size: size);
              } on DamagedArchiveException {
                throw DamagedArchiveException('The archive entry "$name" is damaged');
              }
            }
          },
  );
}
