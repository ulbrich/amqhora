/// Setting a file's modification time from Unix milliseconds, for any time
/// the file system holds. `File.setLastModifiedSync` fails for times before
/// 1970 that are not whole seconds and garbles times far in the future.
library;

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef _UtimensatC = Int32 Function(Int32 dirfd, Pointer<Utf8> path, Pointer<Int64> times, Int32 flags);
typedef _Utimensat = int Function(int dirfd, Pointer<Utf8> path, Pointer<Int64> times, int flags);

/// `utimensat` of the C library on Linux and macOS; `null` elsewhere.
final _Utimensat? _utimensat = () {
  if (!Platform.isLinux && !Platform.isMacOS && !Platform.isAndroid && !Platform.isIOS) return null;
  try {
    return DynamicLibrary.process().lookupFunction<_UtimensatC, _Utimensat>('utimensat');
  } on ArgumentError {
    return null;
  }
}();

/// Sets the modification time of the file at [path] to [ms] Unix
/// milliseconds and leaves its access time as it is. Throws a
/// [FileSystemException] if the file system cannot hold the time.
void setModified(String path, int ms) {
  final utimensat = _utimensat;
  final seconds = ms ~/ 1000 - (ms % 1000 != 0 && ms < 0 ? 1 : 0);
  final nanoseconds = (ms - seconds * 1000) * 1000000;
  if (utimensat == null) return setModifiedWithDartIo(path, ms);
  final apple = Platform.isMacOS || Platform.isIOS;
  final atFdcwd = apple ? -2 : -100, utimeOmit = apple ? -2 : (1 << 30) - 2, noFollow = apple ? 0x20 : 0x100;
  using((arena) {
    // two struct timespec of 64-bit fields: access time (left alone), then
    // modification time
    final times = arena<Int64>(4)
      ..[0] = 0
      ..[1] = utimeOmit
      ..[2] = seconds
      ..[3] = nanoseconds;
    if (utimensat(atFdcwd, path.toNativeUtf8(allocator: arena), times, noFollow) != 0) {
      throw FileSystemException('Failed to set the modification time $ms', path);
    }
  });
}

/// [setModified] where there is no `utimensat` (Windows): through
/// `dart:io`, for the times a [DateTime] holds (±8.64 × 10^15 ms).
void setModifiedWithDartIo(String path, int ms) {
  if (ms > 8640000000000000 || ms < -8640000000000000) {
    throw FileSystemException('The file system cannot hold the time $ms', path);
  }
  File(path).setLastModifiedSync(DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true));
}
