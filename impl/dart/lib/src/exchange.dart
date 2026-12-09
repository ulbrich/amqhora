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
    try {
      _db.execute('VACUUM INTO ?', [temporary]);
      db = sqlite3.open(temporary);
      AmqhoraContainer._configure(db);
      final copy = AmqhoraContainer._(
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
      copy._transaction(() {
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
          copy._removeVersions(file, {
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
      cleaned.execute('VACUUM');
      db = null;
      cleaned.close();
      File(temporary).renameSync(path);
    } catch (_) {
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
    final items = _exportItems(folder.id, '');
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
        final folders = <String, NodeId>{'': top.id};
        NodeId folderAt(List<String> parts) {
          final key = parts.join('/');
          final known = folders[key];
          if (known != null) return known;
          final parent = folderAt(parts.sublist(0, parts.length - 1));
          final name = parts.last;
          final existing = _db.select(
            "SELECT id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL AND type = 'folder' "
            "AND ((typeof(name) = 'text' AND name = ?) OR name_mac = ?)",
            [parent.bytes, name, _nameMac(name)],
          );
          return folders[key] = existing.isEmpty
              ? createFolder(name, parent: parent, sealedName: sealed)
              : _id(existing.first['id']);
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
      final digest = _DigestSink();
      final hashing = sealed
          ? Hmac(sha256, _key!.content).startChunkedConversion(digest)
          : sha256.startChunkedConversion(digest);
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
          hashing.close();
          if (total != size) changed();
          return Uint8List.fromList(digest.value!.bytes);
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

  /// What [exportTo] writes, a folder before what is inside it.
  List<_ExportItem> _exportItems(NodeId folder, String prefix) => [
    for (final n in children(folder)) ...[
      if (n.isNameSealed && _key == null) _fail(AmqhoraErrorCode.locked, 'A name is sealed'),
      (
        id: n.id,
        path: '$prefix${n.name}',
        modified: n.head == null ? n.updatedAt : version(n.head!)!.createdAt,
        content: n.isFile ? () => read(n.id) ?? Uint8List(0) : null,
      ),
      if (!n.isFile) ..._exportItems(n.id, '$prefix${n.name}/'),
    ],
  ];
}

typedef _ExportItem = ({NodeId id, String path, DateTime modified, Uint8List Function()? content});

/// A file or folder to import: a folder has no [pieces]; a file has [size]
/// bytes that [pieces] gives, each time it is called.
typedef _ImportItem = ({String path, DateTime modified, int size, Iterable<Uint8List> Function()? pieces});

typedef _ImportSource = ({List<_ImportItem> items, void Function() close});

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
    if (!seen.add(item.path.toLowerCase())) {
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
      final target = [out.path, ...item.path.split('/')].join(Platform.pathSeparator);
      // a file system that folds case or normalises names otherwise
      if (FileSystemEntity.typeSync(target, followLinks: false) != FileSystemEntityType.notFound) {
        throw FileSystemException('The name of node ${item.id} clashes with another in the file system', path);
      }
      if (item.content == null) {
        Directory(target).createSync();
      } else {
        File(target)
          ..createSync(exclusive: true)
          ..writeAsBytesSync(item.content!(), flush: true)
          ..setLastModifiedSync(item.modified);
      }
    }
    if (FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.notFound) {
      throw FileSystemException('The path exists', path);
    }
    out.renameSync(path);
  } finally {
    temporary.deleteSync(recursive: true);
  }
}

void _exportZip(String path, List<_ExportItem> items) {
  final zip = ZipWriter(path); // fails if the file exists
  try {
    for (final item in items) {
      zip.add(ZipEntry(item.path, item.modified, item.content?.call()));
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
          (item.modified.millisecondsSinceEpoch / 1000).floor(), // also before 1970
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

/// The entries of a folder of the file system, without following links;
/// files are read a chunk at a time.
_ImportSource _folderSource(String root) {
  if (!Directory(root).existsSync()) throw FileSystemException('No such folder', root);
  final items = <_ImportItem>[];
  final sep = Platform.pathSeparator;
  final base = root.endsWith(sep) ? root : '$root$sep';
  for (final e in Directory(base).listSync(recursive: true, followLinks: false)) {
    final relative = e.path.substring(base.length).split(sep).join('/');
    switch (e) {
      case File():
        final size = e.lengthSync();
        items.add((path: relative, modified: e.lastModifiedSync(), size: size, pieces: () => _fileContent(e.path)));
      case Directory():
        items.add((path: relative, modified: e.statSync().modified, size: 0, pieces: null));
      default: // links
    }
  }
  return (items: items, close: () {});
}

/// A file's content, 4 MiB at a time; the file is open only while a piece is
/// read, so stopping early leaves nothing open.
Iterable<Uint8List> _fileContent(String path) sync* {
  for (var at = 0; ;) {
    final file = File(path).openSync();
    final Uint8List piece;
    try {
      file.setPositionSync(at);
      piece = file.readSync(defaultChunkSize);
    } finally {
      file.closeSync();
    }
    if (piece.isEmpty) return;
    at += piece.length;
    yield piece;
  }
}

_ImportSource _zipSource(String path) {
  final zip = ZipReader(path);
  return (
    items: [
      for (final e in zip.entries)
        (path: e.name, modified: e.modified, size: e.size, pieces: e.isDirectory ? null : () => zip.read(e)),
    ],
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
      return [
        for (final row in selectExact(
          archive,
          'SELECT ${exactColumn('name')}, mode, mtime, sz, typeof(data) AS data_type FROM sqlar ORDER BY name',
        ))
          ?_sqlarItem(archive, row, guarded),
      ];
    });
    return (items: items, close: archive.close);
  } catch (_) {
    archive.close();
    rethrow;
  }
}

/// One row of `sqlar` as an item, `null` for a link; a [FormatException] for
/// a value of the wrong type.
_ImportItem? _sqlarItem(CommonDatabase archive, Map<String, Object?> row, T Function<T>(T Function()) guarded) {
  final (name, mode, mtime, size, dataType) = (row['name'], row['mode'], row['mtime'], row['sz'], row['data_type']);
  if (name is! String || mode is! int || mtime is! int || size is! int || size < 0) {
    throw const FormatException('An SQLite Archive row has a value of the wrong type');
  }
  if (dataType != 'blob' && dataType != 'null') throw FormatException('The archive entry "$name" is not a BLOB');
  // DateTime covers ±8.64e15 ms
  if (mtime.abs() > 8640000000000) throw FormatException('The archive entry "$name" has an invalid time');
  final kind = mode & 0xf000;
  if (kind != 0x4000 && kind != 0x8000) return null;
  return (
    path: name,
    modified: DateTime.fromMillisecondsSinceEpoch(mtime * 1000, isUtc: true),
    size: kind == 0x4000 ? 0 : size,
    pieces: kind == 0x4000
        ? null
        : () sync* {
            final data = guarded(
              () => archive.select('SELECT data FROM sqlar WHERE name = ?', [name]).firstOrNull?['data'],
            );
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
