/// Inflating that reports where the compressed data ends: `dart:io`'s
/// [ZLibDecoder] accepts data that is cut off, or that goes on after its
/// end, without a word. zlib's own `inflate` from the system's zlib where
/// there is one, else an inflater in Dart (RFC 1950, 1951).
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart' show visibleForTesting;

import 'package:ffi/ffi.dart';

import 'errors.dart';

part 'inflate_dart.dart';

/// `z_stream` of zlib.h; `uLong` is [UnsignedLong], so the layout holds on
/// every ABI.
final class _ZStream extends Struct {
  external Pointer<Uint8> nextIn;
  @UnsignedInt()
  external int availIn;
  @UnsignedLong()
  external int totalIn;
  external Pointer<Uint8> nextOut;
  @UnsignedInt()
  external int availOut;
  @UnsignedLong()
  external int totalOut;
  external Pointer<Utf8> msg;
  external Pointer<Void> state;
  external Pointer<Void> zalloc;
  external Pointer<Void> zfree;
  external Pointer<Void> opaque;
  @Int()
  external int dataType;
  @UnsignedLong()
  external int adler;
  @UnsignedLong()
  external int reserved;
}

typedef _InitC = Int Function(Pointer<_ZStream>, Int, Pointer<Utf8>, Int);
typedef _Init = int Function(Pointer<_ZStream>, int, Pointer<Utf8>, int);
typedef _InflateC = Int Function(Pointer<_ZStream>, Int);
typedef _Inflate = int Function(Pointer<_ZStream>, int);
typedef _EndC = Int Function(Pointer<_ZStream>);
typedef _End = int Function(Pointer<_ZStream>);
typedef _VersionC = Pointer<Utf8> Function();

const _zOk = 0, _zStreamEnd = 1, _zBufError = -5;

/// How much output one call of `inflate` gives at most.
const _outStep = 64 * 1024;

final class _Zlib {
  _Zlib._(DynamicLibrary lib)
    : init = lib.lookupFunction<_InitC, _Init>('inflateInit2_'),
      inflate = lib.lookupFunction<_InflateC, _Inflate>('inflate'),
      end = lib.lookupFunction<_EndC, _End>('inflateEnd'),
      version = lib.lookupFunction<_VersionC, _VersionC>('zlibVersion')();

  final _Init init;
  final _Inflate inflate;
  final _End end;
  final Pointer<Utf8> version;

  /// The system's zlib; `null` if there is none (Windows has none by
  /// default).
  static final _Zlib? instance = () {
    for (final name in [
      if (Platform.isMacOS || Platform.isIOS) ...['libz.1.dylib', 'libz.dylib', '/usr/lib/libz.1.dylib'],
      if (Platform.isLinux) ...['libz.so.1', 'libz.so'],
      if (Platform.isAndroid) 'libz.so',
      if (Platform.isWindows) ...['zlib1.dll', 'zlib.dll'],
    ]) {
      try {
        return _Zlib._(DynamicLibrary.open(name));
      } on ArgumentError {
        // the next name
      }
    }
    return null;
  }();
}

/// Who inflates: the system's [zlib] where there is one, else [dart].
enum InflateBackend { zlib, dart }

/// The backends this machine has, the one chosen first.
List<InflateBackend> get availableInflateBackends => [
  if (_Zlib.instance != null) InflateBackend.zlib,
  InflateBackend.dart,
];

/// The backend that inflates here.
InflateBackend get inflateBackend => _forced ?? availableInflateBackends.first;

InflateBackend? _forced;

/// For tests: inflate with [backend] from now on, or with the usual one
/// again (`null`). Throws a [StateError] for a backend that is not
/// available.
@visibleForTesting
void useInflateBackendForTesting(InflateBackend? backend) {
  if (backend != null && !availableInflateBackends.contains(backend)) {
    throw StateError('${backend.name} is not available here');
  }
  _forced = backend;
}

/// For tests: how many zlib streams are open. Reading to the end, or
/// failing, frees a stream at once; one whose reader stops partway is freed
/// once the reader is collected.
@visibleForTesting
int get openInflateContextsForTesting => _openStreams;
int _openStreams = 0;

/// A zlib stream and its buffers in one native block. If its reader gives
/// up on it (an error further up, or a caller that stops reading), the
/// finalizer ends the stream, which frees zlib's state and window, and then
/// frees the block. A [NativeFinalizer] could do only one of the two, in no
/// order with a second one.
final class _Stream implements Finalizable {
  _Stream(this.zlib, int step) : block = calloc<Uint8>(sizeOf<_ZStream>() + step + _outStep) {
    z = block.cast();
    input = block + sizeOf<_ZStream>();
    output = input + step;
    _openStreams++;
    _finalizer.attach(this, (zlib, block, started), detach: this);
  }

  static final _finalizer = Finalizer<(_Zlib, Pointer<Uint8>, _Started)>((token) {
    final (zlib, block, started) = token;
    _release(zlib, block, started);
  });

  static void _release(_Zlib zlib, Pointer<Uint8> block, _Started started) {
    if (started.value) zlib.end(block.cast());
    calloc.free(block);
    _openStreams--;
  }

  final _Zlib zlib;
  final Pointer<Uint8> block;
  late final Pointer<_ZStream> z;
  late final Pointer<Uint8> input, output;
  final started = _Started();

  void start(bool raw) {
    if (zlib.init(z, raw ? -15 : 15, zlib.version, sizeOf<_ZStream>()) != _zOk) {
      throw StateError('zlib could not start inflating (out of memory?)');
    }
    started.value = true;
  }

  void close() {
    _finalizer.detach(this);
    _release(zlib, block, started);
  }
}

/// Whether `inflateInit2_` succeeded, shared by a stream and its finalizer.
final class _Started {
  var value = false;
}

/// Inflates [input] (raw deflate if [raw], else the zlib format), [step] bytes
/// of it at a time, in pieces of at most 64 KiB, with [inflateBackend]. Throws
/// a [DamagedArchiveException] for damaged data, data that ends before the end
/// of the compressed stream, and data after its end.
Iterable<Uint8List> inflateExactly(Iterable<List<int>> input, {required bool raw, required int step}) =>
    switch (inflateBackend) {
      InflateBackend.zlib => _inflate(_Zlib.instance!, input, raw: raw, step: step),
      InflateBackend.dart => _DartInflater(input, raw).run(),
    };
Iterable<Uint8List> _inflate(_Zlib zlib, Iterable<List<int>> input, {required bool raw, required int step}) sync* {
  final stream = _Stream(zlib, step);
  final z = stream.z, inBuffer = stream.input, outBuffer = stream.output;
  var ended = false;
  try {
    stream.start(raw);
    for (final piece in input) {
      for (var i = 0; i < piece.length; i += step) {
        final n = i + step < piece.length ? step : piece.length - i;
        if (ended) throw const DamagedArchiveException('Data follows the end of the compressed data');
        inBuffer.asTypedList(n).setRange(0, n, piece, i);
        z.ref
          ..nextIn = inBuffer
          ..availIn = n;
        // all of this input, as long as it gives output
        while (true) {
          z.ref
            ..nextOut = outBuffer
            ..availOut = _outStep;
          final result = zlib.inflate(z, 0);
          final produced = _outStep - z.ref.availOut;
          if (result != _zOk && result != _zStreamEnd && result != _zBufError) {
            final message = z.ref.msg == nullptr ? 'error $result' : z.ref.msg.toDartString();
            throw DamagedArchiveException('Damaged compressed data: $message');
          }
          if (produced > 0) yield Uint8List.fromList(outBuffer.asTypedList(produced));
          if (result == _zStreamEnd) {
            ended = true;
            if (z.ref.availIn > 0) throw const DamagedArchiveException('Data follows the end of the compressed data');
            break;
          }
          // more output may wait while the output buffer was filled
          if (z.ref.availIn == 0 && produced < _outStep) break;
          if (produced == 0) {
            // zlib takes no more of the input and gives nothing
            if (z.ref.availIn > 0) throw const DamagedArchiveException('Damaged compressed data');
            break;
          }
        }
      }
    }
    if (!ended) throw const DamagedArchiveException('The compressed data is cut off');
  } finally {
    stream.close();
  }
}
