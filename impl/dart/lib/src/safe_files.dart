/// File system calls that `dart:io` lacks, for export and import: a rename
/// that never replaces its target, and reading a file without following a
/// symbolic link, checking that it is still the file that was listed. Where
/// the C library or the platform lacks them, they fall back to `dart:io`.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

typedef _RenameAt2C = Int32 Function(Int32, Pointer<Utf8>, Int32, Pointer<Utf8>, Uint32);
typedef _RenameAt2 = int Function(int, Pointer<Utf8>, int, Pointer<Utf8>, int);
typedef _RenamexC = Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Uint32);
typedef _Renamex = int Function(Pointer<Utf8>, Pointer<Utf8>, int);
// open(2) is variadic; without O_CREAT the mode is not read, and the two
// fixed arguments are passed alike
typedef _OpenC = Int32 Function(Pointer<Utf8>, Int32);
typedef _Open = int Function(Pointer<Utf8>, int);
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

/// The calls and the layout of `struct stat` for this platform; `null`
/// where they are not known (Windows, 32-bit systems).
final class _Posix {
  _Posix._(this.open, this.fstat, this.pread, this.close, this.flags, this.modeAt, this.sizeAt);

  static final _Posix? instance = () {
    final abi = Abi.current();
    // O_RDONLY | O_NOFOLLOW | O_NONBLOCK (a FIFO put there must not block) |
    // O_CLOEXEC; offsets of st_mode and st_size; st_dev at 0, st_ino at 8
    final (int flags, int modeAt, int sizeAt, String fstat) = switch (abi) {
      Abi.linuxX64 || Abi.androidX64 => (0x20000 | 0x800 | 0x80000, 24, 48, 'fstat'),
      Abi.linuxArm64 || Abi.androidArm64 => (0x8000 | 0x800 | 0x80000, 16, 48, 'fstat'),
      Abi.linuxRiscv64 => (0x20000 | 0x800 | 0x80000, 16, 48, 'fstat'),
      Abi.macosArm64 || Abi.iosArm64 => (0x100 | 0x4 | 0x1000000, 4, 96, 'fstat'),
      Abi.macosX64 || Abi.iosX64 => (0x100 | 0x4 | 0x1000000, 4, 96, r'fstat$INODE64'),
      _ => (0, 0, 0, ''),
    };
    if (fstat.isEmpty) return null;
    final open = _lookup((c) => c.lookupFunction<_OpenC, _Open>('open'));
    final pread = _lookup((c) => c.lookupFunction<_PreadC, _Pread>('pread'));
    final close = _lookup((c) => c.lookupFunction<_CloseC, _Close>('close'));
    var stat = _lookup((c) => c.lookupFunction<_FstatC, _Fstat>(fstat));
    if (stat == null && Platform.isLinux) {
      // glibc before 2.33 has only __fxstat, with the version of the layout
      final fxstat = _lookup((c) => c.lookupFunction<_FxstatC, _Fxstat>('__fxstat'));
      final version = abi == Abi.linuxX64 ? 1 : 0;
      if (fxstat != null) stat = (fd, buffer) => fxstat(version, fd, buffer);
    }
    if (open == null || pread == null || close == null || stat == null) return null;
    return _Posix._(open, stat, pread, close, flags, modeAt, sizeAt);
  }();

  final _Open open;
  final _Fstat fstat;
  final _Pread pread;
  final _Close close;
  final int flags, modeAt, sizeAt;

  /// Opens [path] without following a link and checks that it is a regular
  /// file; runs [body] with the descriptor, key and size, then closes it.
  T withFile<T>(String path, T Function(int fd, FileKey key, int size) body) {
    return using((arena) {
      final fd = open(path.toNativeUtf8(allocator: arena), flags);
      if (fd < 0) {
        // a link put where a file was listed (ELOOP) is a changed archive,
        // like content that changes while it is imported
        if (FileSystemEntity.typeSync(path, followLinks: false) == FileSystemEntityType.link) {
          throw FormatException('A symbolic link replaced the file $path');
        }
        throw FileSystemException('Cannot open the file', path);
      }
      try {
        final stat = arena<Uint8>(256);
        if (fstat(fd, stat) != 0) throw FileSystemException('Cannot read what the file is', path);
        final bytes = ByteData.sublistView(stat.asTypedList(256));
        final apple = _apple;
        final mode = apple ? bytes.getUint16(modeAt, Endian.host) : bytes.getUint32(modeAt, Endian.host);
        if (mode & 0xf000 != 0x8000) throw FormatException('Something else than a regular file replaced $path');
        final key = (
          device: apple ? bytes.getInt32(0, Endian.host) : bytes.getUint64(0, Endian.host),
          inode: bytes.getUint64(8, Endian.host),
        );
        return body(fd, key, bytes.getInt64(sizeAt, Endian.host));
      } finally {
        close(fd);
      }
    });
  }
}

/// Opens [path] without following a symbolic link and gives its key and
/// size; `null` where this is not supported (then use `dart:io`). Throws a
/// [FormatException], as for content that changes while it is imported, for
/// a link or anything but a regular file there.
ListedFile? listFile(String path) => _Posix.instance?.withFile(path, (_, key, size) => (key: key, size: size));

/// The content of the file at [path], [pieceSize] bytes at a time. The file
/// is open only while a piece is read, so stopping early leaves nothing
/// open; each time it is opened without following a symbolic link, and it
/// must be the file [key] identifies (a [FormatException] otherwise, as for
/// content that changes while it is imported).
/// Without [key] (where [listFile] gives `null`) it reads with `dart:io`.
Iterable<Uint8List> readListedFile(String path, FileKey? key, int pieceSize) sync* {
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
      piece = posix.withFile(path, (fd, found, _) {
        if (found != key) throw FormatException('Another file replaced $path while it was imported');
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
