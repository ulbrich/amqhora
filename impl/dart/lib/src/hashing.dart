import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart' show visibleForTesting;

import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:ffi/ffi.dart';

import 'sodium.dart';

// The bindings to each system's library, in files of their own: each loads
// on one operating system only, so coverage measures it only there.
part 'hashing_bcrypt.dart';
part 'hashing_common_crypto.dart';
part 'hashing_libcrypto.dart';

/// Who computes SHA-256 and HMAC-SHA-256, chosen once, on first use, in this
/// order: the system's library with the CPU's SHA instructions where there is
/// one ([commonCrypto] on macOS and iOS, OpenSSL's [libcrypto] on Linux and
/// Android, CNG's [bcrypt] on Windows), else [libsodium] (in software, about
/// seven times as fast as pure Dart), else `package:crypto` ([dart]), so
/// plain content needs no native library.
enum HashBackend { commonCrypto, libcrypto, bcrypt, libsodium, dart }

/// SHA-256 or HMAC-SHA-256 over data that comes in pieces, computed by
/// [hashBackend].
abstract interface class Sha256Hasher {
  /// SHA-256.
  factory Sha256Hasher() => _start(null);

  /// HMAC-SHA-256 with [key].
  factory Sha256Hasher.hmac(List<int> key) => _start(key is Uint8List ? key : Uint8List.fromList(key));

  void add(List<int> data);

  /// The 32-byte result. Nothing may be added after.
  Uint8List close();
}

/// The SHA-256 of [data].
Uint8List sha256Of(List<int> data) => (Sha256Hasher()..add(data)).close();

/// The HMAC-SHA-256 of [data] with [key].
Uint8List hmacSha256(List<int> key, List<int> data) => (Sha256Hasher.hmac(key)..add(data)).close();

/// The backend that hashes here.
HashBackend get hashBackend => _forced ?? _system?.kind ?? (_native != null ? HashBackend.libsodium : HashBackend.dart);

/// The backends this machine has, the one chosen first.
List<HashBackend> get availableHashBackends => [
  if (_system case final s?) s.kind,
  if (_native != null) HashBackend.libsodium,
  HashBackend.dart,
];

/// For tests: hash with [backend] from now on, or with the usual one again
/// (`null`). Throws a [StateError] for a backend that is not available.
@visibleForTesting
void useHashBackendForTesting(HashBackend? backend) {
  if (backend != null && !availableHashBackends.contains(backend)) {
    throw StateError('${backend.name} is not available here');
  }
  _forced = backend;
  _forcedSystem = null;
}

/// For tests: hash from now on with the system library that the operating
/// system [os] (named as [Platform.operatingSystem] names it) would load
/// here; on Linux and Android from the first of [libcrypto] that opens, and
/// through the functions of OpenSSL 1.1 if [openssl11], even where those of
/// 3.x are there. Returns the backend, or `null` if no library loads and
/// nothing changes. [useHashBackendForTesting] ends it.
@visibleForTesting
HashBackend? useSystemHashingForTesting(String os, {List<String>? libcrypto, bool openssl11 = false}) {
  final system = _systemFor(os, libcrypto: libcrypto ?? _Libcrypto.names, openssl11: openssl11);
  if (system == null) return null;
  _forcedSystem = system;
  return _forced = system.kind;
}

HashBackend? _forced;
_System? _forcedSystem;

/// For tests: the address of the libsodium this isolate hashes with, if one
/// was given to it; `0` if none was.
@visibleForTesting
int get nativeHashingLibraryForTesting => _loaded?.lib.handle.address ?? 0;

/// For tests: how many native hash contexts are open. Closing a hash frees
/// its context; one whose hasher is dropped unclosed is freed by a finalizer
/// later, without counting down.
@visibleForTesting
int get openHashContextsForTesting => _openContexts;
int _openContexts = 0;

Sha256Hasher _start(Uint8List? key) => switch (hashBackend) {
  HashBackend.dart => _DartHasher(key),
  HashBackend.libsodium => _SodiumHasher(_native!, key),
  HashBackend.commonCrypto || HashBackend.libcrypto || HashBackend.bcrypt => (_forcedSystem ?? _system)!.start(key),
};

// ---------------------------------------------------------------------------
// The system's library: CommonCrypto, libcrypto or bcrypt.

/// The system's hashing with hardware support, loaded on first use; `null`
/// where there is none (Linux without OpenSSL, say).
final _System? _system = _systemFor(Platform.operatingSystem);

/// The system library of the operating system [os], or `null` if it does
/// not load here. On Linux and Android, libcrypto comes from the first of
/// [libcrypto] that opens, through OpenSSL 1.1's functions if [openssl11].
_System? _systemFor(String os, {List<String> libcrypto = _Libcrypto.names, bool openssl11 = false}) {
  try {
    return switch (os) {
      'macos' || 'ios' => _CommonCrypto.load(),
      'linux' || 'android' => _Libcrypto.load(libcrypto, openssl11: openssl11),
      'windows' => _BCrypt.load(),
      _ => null,
    };
  } on Object {
    // missing functions or a library that does not start: hash otherwise
    return null;
  }
}

/// Native memory shared by all hashes of the isolate: data and keys are
/// copied into it in blocks, results come out of it. The API is synchronous,
/// so one call at a time uses it. It lives as long as the isolate.
final class _Buffer {
  _Buffer() : data = malloc<Uint8>(_block + 64) {
    view = data.asTypedList(_block);
    out = data + _block;
    outView = out.asTypedList(32);
    length = (out + 32).cast();
  }

  /// Data goes to the library in blocks of this size: large enough that the
  /// calls cost nothing next to hashing, small enough to stay in the cache.
  static const _block = 256 * 1024;

  final Pointer<Uint8> data;
  late final Uint8List view;
  late final Pointer<Uint8> out;
  late final Uint8List outView;

  /// Room for a length the library writes back.
  late final Pointer<Size> length;
}

final _buffer = _Buffer();

/// What a hash of one kind (plain or HMAC) does with its native context.
final class _Ops {
  _Ops({required this.update, required this.finish, required this.free, required this.finalizer});

  /// Adds data; `false` on failure.
  final bool Function(Pointer<Void> ctx, Pointer<Uint8> data, int length) update;

  /// Writes the 32-byte result to `out`; `false` on failure.
  final bool Function(Pointer<Void> ctx, Pointer<Uint8> out) finish;

  /// Frees the context (and wipes it, where the library does not).
  final void Function(Pointer<Void> ctx) free;

  /// Frees a context whose hasher is dropped without being closed.
  final NativeFinalizer finalizer;
}

abstract base class _System {
  HashBackend get kind;
  _Ops get sha;
  _Ops get hmac;

  /// A new context for SHA-256; [nullptr] on failure.
  Pointer<Void> newSha();

  /// A new context for HMAC-SHA-256 with the key at [key]; [nullptr] on
  /// failure.
  Pointer<Void> newHmac(Pointer<Uint8> key, int length);

  Sha256Hasher start(Uint8List? key) {
    if (key == null) return _ContextHasher(sha, _check(newSha()));
    // HMAC hashes so long a key first (RFC 2104)
    final k = key.length <= _Buffer._block ? key : sha256Of(key);
    final b = _buffer;
    b.view.setRange(0, k.length, k);
    try {
      return _ContextHasher(hmac, _check(newHmac(b.data, k.length)));
    } finally {
      b.view.fillRange(0, k.length, 0);
    }
  }

  Pointer<Void> _check(Pointer<Void> ctx) =>
      ctx != nullptr ? ctx : throw StateError('${kind.name} failed to start a hash (out of memory?)');
}

/// A hash in a native context, which closing frees; a finalizer frees it if
/// the hasher is dropped before.
final class _ContextHasher implements Sha256Hasher, Finalizable {
  _ContextHasher(this._ops, this._ctx) {
    _ops.finalizer.attach(this, _ctx, detach: this, externalSize: 512);
    _openContexts++;
  }

  final _Ops _ops;
  Pointer<Void> _ctx;

  @override
  void add(List<int> data) {
    final ctx = _ctx;
    if (ctx == nullptr) throw StateError('The hash is closed');
    final b = _buffer, update = _ops.update;
    for (var offset = 0; offset < data.length; offset += _Buffer._block) {
      final n = data.length - offset < _Buffer._block ? data.length - offset : _Buffer._block;
      b.view.setRange(0, n, data, offset);
      if (!update(ctx, b.data, n)) {
        _release();
        throw StateError('The hash failed');
      }
    }
  }

  @override
  Uint8List close() {
    final ctx = _ctx;
    if (ctx == nullptr) throw StateError('The hash is closed');
    final b = _buffer;
    try {
      if (!_ops.finish(ctx, b.out)) throw StateError('The hash failed');
      return Uint8List.fromList(b.outView);
    } finally {
      _release();
    }
  }

  void _release() {
    _ops.finalizer.detach(this);
    _ops.free(_ctx);
    _ctx = nullptr;
    _openContexts--;
  }
}

typedef _CtxDataC = Int32 Function(Pointer<Void>, Pointer<Uint8>, Size);
typedef _CtxData = int Function(Pointer<Void>, Pointer<Uint8>, int);

// ---------------------------------------------------------------------------
// libsodium: SHA-256 in software.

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

/// Whether this isolate hashes with a libsodium given to it.
bool get hasNativeHashing => _loaded != null;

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
  _NativeSha256(this.lib)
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

  final DynamicLibrary lib;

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

final class _SodiumHasher implements Sha256Hasher {
  _SodiumHasher(this._lib, Uint8List? key)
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

  bool _closed = false;

  @override
  void add(List<int> data) {
    if (_closed) throw StateError('The hash is closed');
    _input.add(data);
  }

  @override
  Uint8List close() {
    if (_closed) throw StateError('The hash is closed');
    _closed = true;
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
