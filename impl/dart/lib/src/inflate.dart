/// Inflating with zlib's own `inflate` from the system's zlib, which reports
/// where the compressed data ends: `dart:io`'s [ZLibDecoder] accepts data
/// that is cut off, or that goes on after its end, without a word.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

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
      finalizer = NativeFinalizer(lib.lookup<NativeFunction<Void Function(Pointer<Void>)>>('inflateEnd')),
      version = lib.lookupFunction<_VersionC, _VersionC>('zlibVersion')();

  final _Init init;
  final _Inflate inflate;
  final _End end;
  final NativeFinalizer finalizer;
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

/// A zlib stream and its buffers in one block. If its reader gives up on
/// it (an error further up, or a caller that stops reading), the finalizer
/// ends the stream, which frees zlib's state and window; the block itself,
/// the `z_stream` and two pieces, stays allocated then.
final class _Stream implements Finalizable {
  _Stream(this.zlib, int step) : block = calloc<Uint8>(sizeOf<_ZStream>() + step + _outStep) {
    z = block.cast();
    input = block + sizeOf<_ZStream>();
    output = input + step;
  }

  final _Zlib zlib;
  final Pointer<Uint8> block;
  late final Pointer<_ZStream> z;
  late final Pointer<Uint8> input, output;
  var _started = false;

  void start(bool raw) {
    if (zlib.init(z, raw ? -15 : 15, zlib.version, sizeOf<_ZStream>()) != _zOk) {
      throw StateError('zlib could not start inflating (out of memory?)');
    }
    _started = true;
    zlib.finalizer.attach(this, z.cast(), detach: this);
  }

  void close() {
    if (_started) {
      zlib.finalizer.detach(this);
      zlib.end(z);
    }
    calloc.free(block);
  }
}

/// Whether [inflateExactly] uses zlib's `inflate` here (else [ZLibDecoder]).
bool get hasZlib => _Zlib.instance != null;

/// Inflates [input] (raw deflate if [raw], else the zlib format), [step]
/// bytes of it at a time, in pieces of at most 64 KiB. Throws a
/// [FormatException] for damaged data, data that ends before the end of the
/// compressed stream, and data after its end. `null` without the system's
/// zlib.
Iterable<Uint8List>? inflateExactly(Iterable<List<int>> input, {required bool raw, required int step}) {
  final zlib = _Zlib.instance;
  if (zlib == null) return null;
  return _inflate(zlib, input, raw: raw, step: step);
}

Iterable<Uint8List> _inflate(_Zlib zlib, Iterable<List<int>> input, {required bool raw, required int step}) sync* {
  final stream = _Stream(zlib, step);
  final z = stream.z, inBuffer = stream.input, outBuffer = stream.output;
  var ended = false;
  try {
    stream.start(raw);
    for (final piece in input) {
      for (var i = 0; i < piece.length; i += step) {
        final n = i + step < piece.length ? step : piece.length - i;
        if (ended) throw const FormatException('Data follows the end of the compressed data');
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
            throw FormatException('Damaged compressed data: $message');
          }
          if (produced > 0) yield Uint8List.fromList(outBuffer.asTypedList(produced));
          if (result == _zStreamEnd) {
            ended = true;
            if (z.ref.availIn > 0) throw const FormatException('Data follows the end of the compressed data');
            break;
          }
          // more output may wait while the output buffer was filled
          if (z.ref.availIn == 0 && produced < _outStep) break;
          if (produced == 0) {
            // zlib takes no more of the input and gives nothing
            if (z.ref.availIn > 0) throw const FormatException('Damaged compressed data');
            break;
          }
        }
      }
    }
    if (!ended) throw const FormatException('The compressed data is cut off');
  } finally {
    stream.close();
  }
}
