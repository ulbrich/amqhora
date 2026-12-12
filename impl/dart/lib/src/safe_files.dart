/// File system calls that `dart:io` lacks, for export and import: a rename
/// that never replaces its target, and reading a file without following a
/// symbolic link, checking that it is still the file that was listed. Where
/// the C library or the platform lacks them, they fall back to `dart:io`.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'errors.dart';

typedef _RenameAt2C = Int32 Function(Int32, Pointer<Utf8>, Int32, Pointer<Utf8>, Uint32);
typedef _RenameAt2 = int Function(int, Pointer<Utf8>, int, Pointer<Utf8>, int);
typedef _RenamexC = Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Uint32);
typedef _Renamex = int Function(Pointer<Utf8>, Pointer<Utf8>, int);
// open(2) is variadic; without O_CREAT the mode is not read, and the two
// fixed arguments are passed alike
typedef _OpenC = Int32 Function(Pointer<Utf8>, Int32);
typedef _Open = int Function(Pointer<Utf8>, int);
typedef _OpenAtC = Int32 Function(Int32, Pointer<Utf8>, Int32);
typedef _OpenAt = int Function(int, Pointer<Utf8>, int);
typedef _FstatC = Int32 Function(Int32, Pointer<Uint8>);
typedef _Fstat = int Function(int, Pointer<Uint8>);
typedef _FxstatC = Int32 Function(Int32, Int32, Pointer<Uint8>);
typedef _Fxstat = int Function(int, int, Pointer<Uint8>);
typedef _PreadC = IntPtr Function(Int32, Pointer<Uint8>, IntPtr, Int64);
typedef _Pread = int Function(int, Pointer<Uint8>, int, int);
typedef _CloseC = Int32 Function(Int32);
typedef _Close = int Function(int);

bool get _apple => Platform.isMacOS || Platform.isIOS;

/// [find] in the C library of the process; `null` if a symbol is missing.
T? _lookup<T>(T Function(DynamicLibrary c) find) {
  try {
    return find(DynamicLibrary.process());
  } on ArgumentError {
    return null;
  }
}

/// Renames the folder or file [from] to [to] if nothing is at [to], in one
/// step: `renameat2` with `RENAME_NOREPLACE` on Linux, `renamex_np` with
/// `RENAME_EXCL` on macOS and iOS. Where neither is available, or the file
/// system does not support it, it checks [to] and then renames, as
/// `dart:io` can. Throws a [FileSystemException] ("The path exists") if
/// something is at [to].
void renameNoReplace(String from, String to) {
  if (!_renameExclusive(from, to)) {
    if (FileSystemEntity.typeSync(to, followLinks: false) != FileSystemEntityType.notFound) {
      throw FileSystemException('The path exists', to);
    }
    if (FileSystemEntity.isDirectorySync(from)) {
      Directory(from).renameSync(to);
    } else {
      File(from).renameSync(to);
    }
  }
}

final _RenameAt2? _renameat2 = Platform.isLinux || Platform.isAndroid
    ? _lookup((c) => c.lookupFunction<_RenameAt2C, _RenameAt2>('renameat2'))
    : null;
final _Renamex? _renamex = _apple ? _lookup((c) => c.lookupFunction<_RenamexC, _Renamex>('renamex_np')) : null;

/// Whether [renameNoReplace] can rename in one step here.
bool get hasExclusiveRename => _renameat2 != null || _renamex != null;

/// Whether the exclusive rename was done; `false` to fall back. Throws if
/// it failed because something is at [to].
bool _renameExclusive(String from, String to) {
  final renameat2 = _renameat2, renamex = _renamex;
  if (renameat2 == null && renamex == null) return false;
  final result = using((arena) {
    final f = from.toNativeUtf8(allocator: arena), t = to.toNativeUtf8(allocator: arena);
    return renameat2 != null ? renameat2(-100, f, -100, t, 1) : renamex!(f, t, 4);
  });
  if (result == 0) return true;
  // EEXIST and the like: something is there. Otherwise (ENOSYS, EINVAL from
  // a file system without the flag, or an error the fallback reports too)
  if (FileSystemEntity.typeSync(to, followLinks: false) != FileSystemEntityType.notFound) {
    throw FileSystemException('The path exists', to);
  }
  return false;
}

/// What identifies a file: its device and inode.
typedef FileKey = ({int device, int inode});

/// A regular file opened without following a symbolic link: its key and
/// size.
typedef ListedFile = ({FileKey key, int size});

/// A folder as listed: its path and key.
typedef ListedFolder = ({String path, FileKey key});

/// The calls and the layout of `struct stat` for this platform; `null`
/// where they are not known (Windows, 32-bit systems).
final class _Posix {
  _Posix._(
    this.open,
    this.openat,
    this.fstat,
    this.pread,
    this.close,
    this.flags,
    this.rootFlags,
    this.dirFlags,
    this.modeAt,
    this.sizeAt,
  );

  static final _Posix? instance = () {
    final abi = Abi.current();
    // files: O_RDONLY | O_NOFOLLOW | O_NONBLOCK (a FIFO put there must not
    // block) | O_CLOEXEC; folders: O_RDONLY | O_DIRECTORY | O_NOFOLLOW |
    // O_CLOEXEC; offsets of st_mode and st_size; st_dev at 0, st_ino at 8
    final (int flags, int dirFlags, int modeAt, int sizeAt, String fstat) = switch (abi) {
      Abi.linuxX64 || Abi.androidX64 => (0x20000 | 0x800 | 0x80000, 0x10000 | 0x20000 | 0x80000, 24, 48, 'fstat'),
      Abi.linuxArm64 || Abi.androidArm64 => (0x8000 | 0x800 | 0x80000, 0x4000 | 0x8000 | 0x80000, 16, 48, 'fstat'),
      Abi.linuxRiscv64 => (0x20000 | 0x800 | 0x80000, 0x10000 | 0x20000 | 0x80000, 16, 48, 'fstat'),
      Abi.macosArm64 || Abi.iosArm64 => (0x100 | 0x4 | 0x1000000, 0x100000 | 0x100 | 0x1000000, 4, 96, 'fstat'),
      Abi.macosX64 || Abi.iosX64 => (0x100 | 0x4 | 0x1000000, 0x100000 | 0x100 | 0x1000000, 4, 96, r'fstat$INODE64'),
      _ => (0, 0, 0, 0, ''),
    };
    if (fstat.isEmpty) return null;
    // the root of an import is opened following a link: without O_NOFOLLOW
    final noFollow = switch (abi) {
      Abi.linuxArm64 || Abi.androidArm64 => 0x8000,
      Abi.macosArm64 || Abi.iosArm64 || Abi.macosX64 || Abi.iosX64 => 0x100,
      _ => 0x20000,
    };
    final rootFlags = dirFlags & ~noFollow;
    final open = _lookup((c) => c.lookupFunction<_OpenC, _Open>('open'));
    final openat = _lookup((c) => c.lookupFunction<_OpenAtC, _OpenAt>('openat'));
    final pread = _lookup((c) => c.lookupFunction<_PreadC, _Pread>('pread'));
    final close = _lookup((c) => c.lookupFunction<_CloseC, _Close>('close'));
    var stat = _lookup((c) => c.lookupFunction<_FstatC, _Fstat>(fstat));
    if (stat == null && Platform.isLinux) {
      // glibc before 2.33 has only __fxstat, with the version of the layout
      final fxstat = _lookup((c) => c.lookupFunction<_FxstatC, _Fxstat>('__fxstat'));
      final version = abi == Abi.linuxX64 ? 1 : 0;
      if (fxstat != null) stat = (fd, buffer) => fxstat(version, fd, buffer);
    }
    if (open == null || openat == null || pread == null || close == null || stat == null) return null;
    return _Posix._(open, openat, stat, pread, close, flags, rootFlags, dirFlags, modeAt, sizeAt);
  }();

  final _Open open;
  final _OpenAt openat;
  final _Fstat fstat;
  final _Pread pread;
  final _Close close;

  /// Opening files, the root of an import (a link to it is followed, as
  /// the caller named it), and the folders inside it.
  final int flags, rootFlags, dirFlags;
  final int modeAt, sizeAt;

  /// The type bits of `st_mode`, the key and the size of the open [fd].
  (int, FileKey, int) _stat(int fd, String path, Arena arena) {
    final stat = arena<Uint8>(256);
    if (fstat(fd, stat) != 0) throw FileSystemException('Cannot read what the file is', path);
    final bytes = ByteData.sublistView(stat.asTypedList(256));
    final apple = _apple;
    final mode = apple ? bytes.getUint16(modeAt, Endian.host) : bytes.getUint32(modeAt, Endian.host);
    final key = (
      device: apple ? bytes.getInt32(0, Endian.host) : bytes.getUint64(0, Endian.host),
      inode: bytes.getUint64(8, Endian.host),
    );
    return (mode & 0xf000, key, bytes.getInt64(sizeAt, Endian.host));
  }

  /// Why [path] did not open: a link (ELOOP) or, for a folder, something
  /// else (ENOTDIR) where it was listed is a changed archive, like content
  /// that changes while it is imported; anything else is the platform's
  /// error.
  Never _openFailed(String path, {required bool folder}) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.link) throw DamagedArchiveException('A symbolic link replaced $path');
    if (folder && type != FileSystemEntityType.notFound && type != FileSystemEntityType.directory) {
      throw DamagedArchiveException('Something else than a folder replaced $path');
    }
    throw FileSystemException(folder ? 'Cannot open the folder' : 'Cannot open the file', path);
  }

  /// Opens the folders [folders] one inside the other, from the first, which
  /// is opened by its path (following a link), the others without following
  /// a link; each is checked to be the folder listed; then [path] in the last. Gives the descriptor of the
  /// folder [path] is in, or -100 (`AT_FDCWD`) without [folders].
  int _openFolders(List<ListedFolder> folders, Arena arena) {
    var fd = -100;
    for (final (i, folder) in folders.indexed) {
      final next = i == 0
          ? open(folder.path.toNativeUtf8(allocator: arena), rootFlags)
          : openat(fd, _baseName(folder.path).toNativeUtf8(allocator: arena), dirFlags);
      if (fd >= 0) close(fd);
      if (next < 0) _openFailed(folder.path, folder: true);
      fd = next;
      try {
        final (type, key, _) = _stat(fd, folder.path, arena);
        if (type != 0x4000 || key != folder.key) {
          throw DamagedArchiveException('Another folder replaced ${folder.path} while it was imported');
        }
      } catch (_) {
        close(fd);
        rethrow;
      }
    }
    return fd;
  }

  /// Opens [path] without following a link, by way of [folders] (see
  /// [_openFolders]), and checks that it is a regular file; runs [body] with
  /// the descriptor, key and size, then closes it.
  T withFile<T>(String path, T Function(int fd, FileKey key, int size) body, {List<ListedFolder> folders = const []}) {
    return using((arena) {
      final dir = _openFolders(folders, arena);
      final int fd;
      try {
        fd = dir == -100
            ? open(path.toNativeUtf8(allocator: arena), flags)
            : openat(dir, _baseName(path).toNativeUtf8(allocator: arena), flags);
      } finally {
        if (dir >= 0) close(dir);
      }
      if (fd < 0) _openFailed(path, folder: false);
      try {
        final (type, key, size) = _stat(fd, path, arena);
        if (type != 0x8000) throw DamagedArchiveException('Something else than a regular file replaced $path');
        return body(fd, key, size);
      } finally {
        close(fd);
      }
    });
  }
}

/// The last part of [path].
String _baseName(String path) => path.substring(path.lastIndexOf(Platform.pathSeparator) + 1);

/// Opens the folder at [path] and gives its key; `null` where this is not
/// supported. A [root] (of an import) may be a symbolic link to a folder;
/// for any other folder, a link or anything but a folder there is a
/// [DamagedArchiveException].
FileKey? listFolder(String path, {bool root = false}) {
  final posix = _Posix.instance;
  if (posix == null) return null;
  return using((arena) {
    final dir = posix.open(path.toNativeUtf8(allocator: arena), root ? posix.rootFlags : posix.dirFlags);
    if (dir < 0) posix._openFailed(path, folder: true);
    try {
      final (type, key, _) = posix._stat(dir, path, arena);
      if (type != 0x4000) throw DamagedArchiveException('Something else than a folder replaced $path');
      return key;
    } finally {
      posix.close(dir);
    }
  });
}

/// Opens [path] without following a symbolic link and gives its key and size;
/// `null` where this is not supported (then use `dart:io`). Throws a
/// [DamagedArchiveException], as for content that changes while it is imported,
/// for a link or anything but a regular file there.
ListedFile? listFile(String path) => _Posix.instance?.withFile(path, (_, key, size) => (key: key, size: size));

/// The content of the file at [path], [pieceSize] bytes at a time. The file is
/// open only while a piece is read, so stopping early leaves nothing open; each
/// time it is opened without following a symbolic link, and it must be the file
/// [key] identifies (a [DamagedArchiveException] otherwise, as for content that
/// changes while it is imported). With [folders], the folders from the root of
/// the import to the one [path] is in, as listed, it is opened from the first
/// of them down, each folder on the way without following a link and checked to
/// be the folder listed, so that no folder swapped for a link or another folder
/// since is followed. Without [key] (where [listFile] gives `null`) it reads
/// with `dart:io`.
Iterable<Uint8List> readListedFile(
  String path,
  FileKey? key,
  int pieceSize, {
  List<ListedFolder> folders = const [],
}) sync* {
  final posix = _Posix.instance;
  for (var at = 0; ;) {
    final Uint8List piece;
    if (key == null || posix == null) {
      final file = File(path).openSync();
      try {
        file.setPositionSync(at);
        piece = file.readSync(pieceSize);
      } finally {
        file.closeSync();
      }
    } else {
      piece = posix.withFile(path, folders: folders, (fd, found, _) {
        if (found != key) throw DamagedArchiveException('Another file replaced $path while it was imported');
        return using((arena) {
          final buffer = arena<Uint8>(pieceSize);
          var n = 0;
          while (n < pieceSize) {
            final got = posix.pread(fd, buffer + n, pieceSize - n, at + n);
            if (got < 0) throw FileSystemException('Cannot read the file', path);
            if (got == 0) break;
            n += got;
          }
          return Uint8List.fromList(buffer.asTypedList(n));
        });
      });
    }
    if (piece.isEmpty) return;
    at += piece.length;
    yield piece;
  }
}
