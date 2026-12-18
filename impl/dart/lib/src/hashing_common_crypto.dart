part of 'hashing.dart';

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
