part of 'hashing.dart';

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
