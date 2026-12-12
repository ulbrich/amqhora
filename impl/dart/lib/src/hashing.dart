import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart' show visibleForTesting;

import 'package:crypto/crypto.dart' as dart_crypto;
import 'package:ffi/ffi.dart';

import 'sodium.dart';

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
}

HashBackend? _forced;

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

Sha256Hasher _start(Uint8List? key) {
  switch (_forced) {
    case null:
      if (_system case final s?) return s.start(key);
      if (_native case final n?) return _SodiumHasher(n, key);
      return _DartHasher(key);
    case HashBackend.dart:
      return _DartHasher(key);
    case HashBackend.libsodium:
      return _SodiumHasher(_native!, key);
    case HashBackend.commonCrypto || HashBackend.libcrypto || HashBackend.bcrypt:
      return _system!.start(key);
  }
}

// ---------------------------------------------------------------------------
// The system's library: CommonCrypto or libcrypto.

/// The system's hashing with hardware support, loaded on first use; `null`
/// where there is none (Linux without OpenSSL, say).
final _System? _system = () {
  try {
    if (Platform.isMacOS || Platform.isIOS) return _CommonCrypto.load();
    if (Platform.isLinux || Platform.isAndroid) return _Libcrypto.load();
    if (Platform.isWindows) return _BCrypt.load();
  } on Object {
    // missing functions or a library that does not start: hash otherwise
  }
  return null;
}();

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

typedef _NewC = Pointer<Void> Function();
typedef _FetchC = Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Void>);
typedef _FreeC = Void Function(Pointer<Void>);
typedef _Free = void Function(Pointer<Void>);
typedef _CtxDataC = Int32 Function(Pointer<Void>, Pointer<Uint8>, Size);
typedef _CtxData = int Function(Pointer<Void>, Pointer<Uint8>, int);

/// Apple's CommonCrypto from libSystem: uses the SHA extensions on Apple
/// Silicon. Contexts live in memory from `malloc`.
final class _CommonCrypto extends _System {
  _CommonCrypto(DynamicLibrary lib)
    : _shaInit = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
        'CC_SHA256_Init',
        isLeaf: true,
      ),
      _hmacInit = lib
          .lookupFunction<
            Void Function(Pointer<Void>, Uint32, Pointer<Uint8>, Size),
            void Function(Pointer<Void>, int, Pointer<Uint8>, int)
          >('CCHmacInit', isLeaf: true) {
    final shaUpdate = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint32), _CtxData>(
      'CC_SHA256_Update',
      isLeaf: true,
    );
    final shaFinal = lib
        .lookupFunction<Int32 Function(Pointer<Uint8>, Pointer<Void>), int Function(Pointer<Uint8>, Pointer<Void>)>(
          'CC_SHA256_Final',
          isLeaf: true,
        );
    final hmacUpdate = lib.lookupFunction<Void Function(Pointer<Void>, Pointer<Uint8>, Size), _HmacUpdate>(
      'CCHmacUpdate',
      isLeaf: true,
    );
    final hmacFinal = lib
        .lookupFunction<Void Function(Pointer<Void>, Pointer<Uint8>), void Function(Pointer<Void>, Pointer<Uint8>)>(
          'CCHmacFinal',
          isLeaf: true,
        );
    final finalizer = NativeFinalizer(malloc.nativeFree);
    sha = _Ops(
      update: (ctx, data, n) => shaUpdate(ctx, data, n) == 1,
      finish: (ctx, out) => shaFinal(out, ctx) == 1,
      free: _wipeAndFree,
      finalizer: finalizer,
    );
    hmac = _Ops(
      update: (ctx, data, n) {
        hmacUpdate(ctx, data, n);
        return true;
      },
      finish: (ctx, out) {
        hmacFinal(ctx, out);
        return true;
      },
      free: _wipeAndFree,
      finalizer: finalizer,
    );
  }

  static _CommonCrypto load() {
    try {
      return _CommonCrypto(DynamicLibrary.open('/usr/lib/libSystem.B.dylib'));
    } on ArgumentError {
      return _CommonCrypto(DynamicLibrary.process());
    }
  }

  /// `CC_SHA256_CTX` takes 104 bytes, `CCHmacContext` 384; with room to
  /// spare.
  static const _ctxSize = 512;

  /// `kCCHmacAlgSHA256`.
  static const _sha256 = 2;

  final int Function(Pointer<Void>) _shaInit;
  final void Function(Pointer<Void>, int, Pointer<Uint8>, int) _hmacInit;

  @override
  HashBackend get kind => HashBackend.commonCrypto;
  @override
  late final _Ops sha, hmac;

  static void _wipeAndFree(Pointer<Void> ctx) {
    ctx.cast<Uint8>().asTypedList(_ctxSize).fillRange(0, _ctxSize, 0); // an HMAC context holds what the key derives
    malloc.free(ctx);
  }

  @override
  Pointer<Void> newSha() {
    final ctx = malloc<Uint8>(_ctxSize).cast<Void>();
    if (_shaInit(ctx) == 1) return ctx;
    malloc.free(ctx);
    return nullptr;
  }

  @override
  Pointer<Void> newHmac(Pointer<Uint8> key, int length) {
    final ctx = malloc<Uint8>(_ctxSize).cast<Void>();
    _hmacInit(ctx, _sha256, key, length);
    return ctx;
  }
}

typedef _HmacUpdate = void Function(Pointer<Void>, Pointer<Uint8>, int);

/// `OSSL_PARAM` of OpenSSL 3.
final class _OsslParam extends Struct {
  external Pointer<Utf8> key;
  @Uint32()
  external int dataType;
  external Pointer<Void> data;
  @Size()
  external int dataSize;
  @Size()
  external int returnSize;
}

/// OpenSSL's libcrypto (3.x, else 1.1): uses the CPU's SHA instructions
/// where there are some. Hashes through `EVP_Digest*`; HMAC through
/// `EVP_MAC` on 3.x and `HMAC_*` on 1.1. The library frees and wipes its
/// contexts.
final class _Libcrypto extends _System {
  _Libcrypto(DynamicLibrary lib) {
    final mdNew = lib.lookupFunction<_NewC, _NewC>('EVP_MD_CTX_new');
    final mdFree = lib.lookupFunction<_FreeC, _Free>('EVP_MD_CTX_free');
    final init = lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Void>, Pointer<Void>),
          int Function(Pointer<Void>, Pointer<Void>, Pointer<Void>)
        >('EVP_DigestInit_ex');
    final update = lib.lookupFunction<_CtxDataC, _CtxData>('EVP_DigestUpdate', isLeaf: true);
    final digestFinal = lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Uint8>, Pointer<Void>),
          int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Void>)
        >('EVP_DigestFinal_ex', isLeaf: true);
    // 3.x fetches the algorithms once here instead of in every init
    final v3 = lib.providesSymbol('EVP_MAC_fetch');
    final name = 'SHA256'.toNativeUtf8(); // lives as long as the isolate
    final md = v3
        ? lib.lookupFunction<_FetchC, _FetchC>('EVP_MD_fetch')(nullptr, name, nullptr)
        : lib.lookupFunction<_NewC, _NewC>('EVP_sha256')();
    if (md == nullptr) throw StateError('libcrypto has no SHA-256');
    _newSha = () {
      final ctx = mdNew();
      if (ctx == nullptr) return nullptr;
      if (init(ctx, md, nullptr) == 1) return ctx;
      mdFree(ctx);
      return nullptr;
    };
    sha = _Ops(
      update: (ctx, data, n) => update(ctx, data, n) == 1,
      finish: (ctx, out) => digestFinal(ctx, out, nullptr) == 1,
      free: mdFree,
      finalizer: NativeFinalizer(lib.lookup('EVP_MD_CTX_free')),
    );
    if (v3) {
      final mac = lib.lookupFunction<_FetchC, _FetchC>('EVP_MAC_fetch')(nullptr, 'HMAC'.toNativeUtf8(), nullptr);
      if (mac == nullptr) throw StateError('libcrypto has no HMAC');
      final ctxNew = lib.lookupFunction<Pointer<Void> Function(Pointer<Void>), Pointer<Void> Function(Pointer<Void>)>(
        'EVP_MAC_CTX_new',
      );
      final ctxFree = lib.lookupFunction<_FreeC, _Free>('EVP_MAC_CTX_free');
      final macInit = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Uint8>, Size, Pointer<_OsslParam>),
            int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<_OsslParam>)
          >('EVP_MAC_init');
      final macUpdate = lib.lookupFunction<_CtxDataC, _CtxData>('EVP_MAC_update', isLeaf: true);
      final macFinal = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Uint8>, Pointer<Size>, Size),
            int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Size>, int)
          >('EVP_MAC_final', isLeaf: true);
      // {"digest": "SHA256"} and the end of the list; lives as long as the isolate
      final params = calloc<_OsslParam>(2);
      params[0]
        ..key = 'digest'.toNativeUtf8()
        ..dataType =
            4 // OSSL_PARAM_UTF8_STRING
        ..data = name.cast()
        ..dataSize = 6
        ..returnSize = -1; // OSSL_PARAM_UNMODIFIED
      _newHmac = (key, length) {
        final ctx = ctxNew(mac);
        if (ctx == nullptr) return nullptr;
        if (macInit(ctx, key, length, params) == 1) return ctx;
        ctxFree(ctx);
        return nullptr;
      };
      hmac = _Ops(
        update: (ctx, data, n) => macUpdate(ctx, data, n) == 1,
        finish: (ctx, out) => macFinal(ctx, out, _buffer.length, 32) == 1 && _buffer.length.value == 32,
        free: ctxFree,
        finalizer: NativeFinalizer(lib.lookup('EVP_MAC_CTX_free')),
      );
    } else {
      final ctxNew = lib.lookupFunction<_NewC, _NewC>('HMAC_CTX_new');
      final ctxFree = lib.lookupFunction<_FreeC, _Free>('HMAC_CTX_free');
      final hmacInit = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Uint8>, Int32, Pointer<Void>, Pointer<Void>),
            int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Void>, Pointer<Void>)
          >('HMAC_Init_ex');
      final hmacUpdate = lib.lookupFunction<_CtxDataC, _CtxData>('HMAC_Update', isLeaf: true);
      final hmacFinal = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Uint8>, Pointer<Void>),
            int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Void>)
          >('HMAC_Final', isLeaf: true);
      _newHmac = (key, length) {
        final ctx = ctxNew();
        if (ctx == nullptr) return nullptr;
        if (hmacInit(ctx, key, length, md, nullptr) == 1) return ctx;
        ctxFree(ctx);
        return nullptr;
      };
      hmac = _Ops(
        update: (ctx, data, n) => hmacUpdate(ctx, data, n) == 1,
        finish: (ctx, out) => hmacFinal(ctx, out, nullptr) == 1,
        free: ctxFree,
        finalizer: NativeFinalizer(lib.lookup('HMAC_CTX_free')),
      );
    }
  }

  /// The versioned names only: an unversioned `libcrypto` may be any
  /// version, or (on macOS) abort the process when loaded.
  static _Libcrypto? load() {
    for (final name in ['libcrypto.so.3', 'libcrypto.so.1.1']) {
      final DynamicLibrary lib;
      try {
        lib = DynamicLibrary.open(name);
      } on ArgumentError {
        continue;
      }
      return _Libcrypto(lib);
    }
    return null;
  }

  late final Pointer<Void> Function() _newSha;
  late final Pointer<Void> Function(Pointer<Uint8>, int) _newHmac;

  @override
  HashBackend get kind => HashBackend.libcrypto;
  @override
  late final _Ops sha, hmac;

  @override
  Pointer<Void> newSha() => _newSha();

  @override
  Pointer<Void> newHmac(Pointer<Uint8> key, int length) => _newHmac(key, length);
}

// ---------------------------------------------------------------------------
// Windows: CNG's bcrypt.dll (SymCrypt inside, with the SHA instructions where
// the CPU has them). Not run yet: written against the documented API.

typedef _BCryptOpenC = Int32 Function(Pointer<Pointer<Void>>, Pointer<Utf16>, Pointer<Utf16>, Uint32);
typedef _BCryptOpen = int Function(Pointer<Pointer<Void>>, Pointer<Utf16>, Pointer<Utf16>, int);
typedef _BCryptCreateC =
    Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>, Pointer<Uint8>, Uint32, Pointer<Uint8>, Uint32, Uint32);
typedef _BCryptCreate =
    int Function(Pointer<Void>, Pointer<Pointer<Void>>, Pointer<Uint8>, int, Pointer<Uint8>, int, int);
typedef _BCryptDataC = Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint32, Uint32);
typedef _BCryptData = int Function(Pointer<Void>, Pointer<Uint8>, int, int);
typedef _BCryptDestroyC = Int32 Function(Pointer<Void>);
typedef _BCryptDestroy = int Function(Pointer<Void>);

/// `BCryptCreateHash`, `BCryptHashData`, `BCryptFinishHash` and
/// `BCryptDestroyHash` on two algorithm providers opened once: SHA-256, and
/// SHA-256 with `BCRYPT_ALG_HANDLE_HMAC_FLAG`. The hash objects are
/// allocated by bcrypt.dll (no buffer passed, Windows 7 and later), which
/// frees them in `BCryptDestroyHash`.
final class _BCrypt extends _System {
  _BCrypt(DynamicLibrary lib) {
    final open = lib.lookupFunction<_BCryptOpenC, _BCryptOpen>('BCryptOpenAlgorithmProvider');
    _create = lib.lookupFunction<_BCryptCreateC, _BCryptCreate>('BCryptCreateHash');
    final update = lib.lookupFunction<_BCryptDataC, _BCryptData>('BCryptHashData', isLeaf: true);
    final finish = lib.lookupFunction<_BCryptDataC, _BCryptData>('BCryptFinishHash', isLeaf: true);
    final destroy = lib.lookupFunction<_BCryptDestroyC, _BCryptDestroy>('BCryptDestroyHash');
    // BCRYPT_SHA256_ALGORITHM; the handles live as long as the isolate
    final name = 'SHA256'.toNativeUtf16();
    final handle = calloc<Pointer<Void>>();
    try {
      if (open(handle, name, nullptr, 0) != 0) throw StateError('bcrypt has no SHA-256');
      _sha = handle.value;
      if (open(handle, name, nullptr, _hmacFlag) != 0) throw StateError('bcrypt has no HMAC-SHA-256');
      _hmac = handle.value;
    } finally {
      calloc.free(handle);
      calloc.free(name);
    }
    // NTSTATUS 0 is STATUS_SUCCESS; the finalizer ignores what
    // BCryptDestroyHash returns
    final ops = _Ops(
      update: (ctx, data, n) => update(ctx, data, n, 0) == 0,
      finish: (ctx, out) => finish(ctx, out, 32, 0) == 0,
      free: (ctx) => destroy(ctx),
      finalizer: NativeFinalizer(lib.lookup('BCryptDestroyHash')),
    );
    sha = ops;
    hmac = ops;
  }

  static _BCrypt? load() {
    final DynamicLibrary lib;
    try {
      lib = DynamicLibrary.open('bcrypt.dll');
    } on ArgumentError {
      return null;
    }
    return _BCrypt(lib);
  }

  /// `BCRYPT_ALG_HANDLE_HMAC_FLAG`.
  static const _hmacFlag = 0x8;

  late final _BCryptCreate _create;
  late final Pointer<Void> _sha, _hmac;

  @override
  HashBackend get kind => HashBackend.bcrypt;
  @override
  late final _Ops sha, hmac;

  Pointer<Void> _new(Pointer<Void> algorithm, Pointer<Uint8> secret, int length) {
    // the handle is written to the buffer's room for a length
    final out = _buffer.length.cast<Pointer<Void>>();
    out.value = nullptr;
    if (_create(algorithm, out, nullptr, 0, secret, length, 0) != 0) return nullptr;
    return out.value;
  }

  @override
  Pointer<Void> newSha() => _new(_sha, nullptr, 0);

  @override
  Pointer<Void> newHmac(Pointer<Uint8> key, int length) => _new(_hmac, key, length);
}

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
