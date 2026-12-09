import 'dart:ffi';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:ffi/ffi.dart';

import 'sodium.dart';

/// SHA-256 or HMAC-SHA-256 over data that comes in pieces.
///
/// libsodium computes it when it can be loaded (about seven times as fast
/// as pure Dart); without libsodium, `package:crypto` does, so plain content
/// needs no native library.
abstract interface class Sha256Hasher {
  /// SHA-256.
  factory Sha256Hasher() => switch (_native) {
    final n? => _NativeHasher(n, null),
    null => _DartHasher(null),
  };

  /// HMAC-SHA-256 with [key].
  factory Sha256Hasher.hmac(List<int> key) => switch (_native) {
    final n? => _NativeHasher(n, key is Uint8List ? key : Uint8List.fromList(key)),
    null => _DartHasher(key),
  };

  void add(List<int> data);

  /// The 32-byte result. Nothing may be added after.
  Uint8List close();
}

/// The SHA-256 of [data].
Uint8List sha256Of(List<int> data) => (Sha256Hasher()..add(data)).close();

/// The HMAC-SHA-256 of [data] with [key].
Uint8List hmacSha256(List<int> key, List<int> data) => (Sha256Hasher.hmac(key)..add(data)).close();

typedef _SizeC = Size Function();
typedef _SizeF = int Function();
typedef _HashInitC = Int32 Function(Pointer<Uint64> state);
typedef _HashInit = int Function(Pointer<Uint64> state);
typedef _HmacInitC = Int32 Function(Pointer<Uint64> state, Pointer<Uint8> key, Size keyLen);
typedef _HmacInit = int Function(Pointer<Uint64> state, Pointer<Uint8> key, int keyLen);
typedef _UpdateC = Int32 Function(Pointer<Uint64> state, Pointer<Uint8> m, Uint64 mLen);
typedef _Update = int Function(Pointer<Uint64> state, Pointer<Uint8> m, int mLen);
typedef _FinalC = Int32 Function(Pointer<Uint64> state, Pointer<Uint8> out);
typedef _Final = int Function(Pointer<Uint64> state, Pointer<Uint8> out);

_NativeSha256? _loaded;
bool _missing = false;

/// Hashes with the libsodium in [lib] from now on, unless one was found
/// before. [Sodium] calls it when it loads.
void useNativeHashing(DynamicLibrary lib) {
  if (_loaded != null) return;
  try {
    _loaded = _NativeSha256(lib);
  } on ArgumentError {
    // a libsodium without these functions: hash in Dart
  }
}

/// libsodium's hashing, or `null` without libsodium: that of the first
/// [Sodium] loaded, else that of [Sodium.instance], tried once.
_NativeSha256? get _native {
  if (_forcedDart) return null;
  if (_loaded == null && !_missing) {
    try {
      Sodium.instance;
    } on Object {
      _missing = true; // not found or does not start
    }
  }
  return _loaded;
}

/// The functions of libsodium, and native memory for their arguments: the
/// state of the hash at work, its result, and the data, copied in blocks.
/// The memory lives as long as the isolate; the API is synchronous, so one
/// hash at a time uses it. Each hasher keeps its state in Dart between calls.
final class _NativeSha256 {
  _NativeSha256(DynamicLibrary lib)
    : hashStateSize = lib.lookupFunction<_SizeC, _SizeF>('crypto_hash_sha256_statebytes')(),
      hmacStateSize = lib.lookupFunction<_SizeC, _SizeF>('crypto_auth_hmacsha256_statebytes')(),
      hashInit = lib.lookupFunction<_HashInitC, _HashInit>('crypto_hash_sha256_init', isLeaf: true),
      hashUpdate = lib.lookupFunction<_UpdateC, _Update>('crypto_hash_sha256_update', isLeaf: true),
      hashFinal = lib.lookupFunction<_FinalC, _Final>('crypto_hash_sha256_final', isLeaf: true),
      hmacInit = lib.lookupFunction<_HmacInitC, _HmacInit>('crypto_auth_hmacsha256_init', isLeaf: true),
      hmacUpdate = lib.lookupFunction<_UpdateC, _Update>('crypto_auth_hmacsha256_update', isLeaf: true),
      hmacFinal = lib.lookupFunction<_FinalC, _Final>('crypto_auth_hmacsha256_final', isLeaf: true) {
    if (hashStateSize > _stateArea || hmacStateSize > _stateArea) throw ArgumentError('Unexpected libsodium');
    final memory = malloc<Uint64>((_stateArea + _outArea + _block) ~/ 8);
    state = memory;
    out = (memory.cast<Uint8>() + _stateArea);
    data = (memory.cast<Uint8>() + _stateArea + _outArea);
    stateView = memory.cast<Uint8>().asTypedList(_stateArea);
    outView = out.asTypedList(32);
    dataView = data.asTypedList(_block);
  }

  static const _stateArea = 512, _outArea = 64;

  /// Data goes to libsodium in blocks of this size: large enough that the
  /// calls cost nothing next to hashing, small enough to stay in the cache.
  static const _block = 256 * 1024;

  final int hashStateSize;
  final int hmacStateSize;
  final _HashInit hashInit;
  final _Update hashUpdate;
  final _Final hashFinal;
  final _HmacInit hmacInit;
  final _Update hmacUpdate;
  final _Final hmacFinal;
  late final Pointer<Uint64> state;
  late final Pointer<Uint8> out, data;
  late final Uint8List stateView, outView, dataView;

  void _wipe(int stateSize) => stateView.fillRange(0, stateSize, 0);
}

final class _NativeHasher implements Sha256Hasher {
  _NativeHasher(this._lib, Uint8List? key)
    : _hmac = key != null,
      _state = Uint8List(key != null ? _lib.hmacStateSize : _lib.hashStateSize) {
    final lib = _lib;
    int rc;
    if (key == null) {
      rc = lib.hashInit(lib.state);
    } else if (key.length <= _NativeSha256._block) {
      lib.dataView.setRange(0, key.length, key);
      rc = lib.hmacInit(lib.state, lib.data, key.length);
      lib.dataView.fillRange(0, key.length, 0);
    } else {
      // HMAC hashes so long a key first (RFC 2104)
      final short = sha256Of(key);
      lib.dataView.setRange(0, 32, short);
      rc = lib.hmacInit(lib.state, lib.data, 32);
      lib.dataView.fillRange(0, 32, 0);
    }
    _state.setRange(0, _state.length, lib.stateView);
    lib._wipe(_state.length);
    if (rc != 0) throw StateError('libsodium failed to start a hash');
  }

  final _NativeSha256 _lib;
  final bool _hmac;
  final Uint8List _state;
  bool _closed = false;

  @override
  void add(List<int> data) {
    if (_closed) throw StateError('The hash is closed');
    if (data.isEmpty) return;
    final lib = _lib, update = _hmac ? lib.hmacUpdate : lib.hashUpdate, view = lib.dataView;
    lib.stateView.setRange(0, _state.length, _state);
    for (var offset = 0; offset < data.length; offset += _NativeSha256._block) {
      final n = data.length - offset < _NativeSha256._block ? data.length - offset : _NativeSha256._block;
      view.setRange(0, n, data, offset);
      update(lib.state, lib.data, n);
    }
    _state.setRange(0, _state.length, lib.stateView);
    lib._wipe(_state.length);
  }

  @override
  Uint8List close() {
    if (_closed) throw StateError('The hash is closed');
    _closed = true;
    final lib = _lib;
    lib.stateView.setRange(0, _state.length, _state);
    _hmac ? lib.hmacFinal(lib.state, lib.out) : lib.hashFinal(lib.state, lib.out);
    lib._wipe(_state.length);
    _state.fillRange(0, _state.length, 0); // an HMAC state holds what the key derives
    return Uint8List.fromList(lib.outView);
  }
}

final class _DartHasher implements Sha256Hasher {
  _DartHasher(List<int>? key) {
    _input = key == null
        ? dart_crypto.sha256.startChunkedConversion(_sink)
        : dart_crypto.Hmac(dart_crypto.sha256, key).startChunkedConversion(_sink);
  }

  final _sink = _DigestSink();
  late final Sink<List<int>> _input;

  @override
  void add(List<int> data) => _input.add(data);

  @override
  Uint8List close() {
    _input.close();
    return Uint8List.fromList(_sink.value!.bytes);
  }
}

final class _DigestSink implements Sink<dart_crypto.Digest> {
  dart_crypto.Digest? value;

  @override
  void add(dart_crypto.Digest data) => value = data;

  @override
  void close() {}
}

/// For tests: hash in Dart even if libsodium is there ([native] false), or
/// as usual again.
void debugUseNativeHashing(bool native) {
  _forcedDart = !native;
}

bool _forcedDart = false;
