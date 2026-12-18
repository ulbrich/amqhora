part of 'hashing.dart';

typedef _NewC = Pointer<Void> Function();
typedef _FetchC = Pointer<Void> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Void>);
typedef _FreeC = Void Function(Pointer<Void>);
typedef _Free = void Function(Pointer<Void>);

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
  _Libcrypto(DynamicLibrary lib, {bool openssl11 = false}) {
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
    final v3 = !openssl11 && lib.providesSymbol('EVP_MAC_fetch');
    final name = 'SHA256'.toNativeUtf8(); // lives as long as the isolate
    final md = v3
        ? lib.lookupFunction<_FetchC, _FetchC>('EVP_MD_fetch')(nullptr, name, nullptr)
        : lib.lookupFunction<_NewC, _NewC>('EVP_sha256')();
    if (md == nullptr) throw StateError('libcrypto has no SHA-256');
    _newSha = () => _started(mdNew(), (ctx) => init(ctx, md, nullptr), mdFree);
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
      _newHmac = (key, length) => _started(ctxNew(mac), (ctx) => macInit(ctx, key, length, params), ctxFree);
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
      _newHmac = (key, length) => _started(ctxNew(), (ctx) => hmacInit(ctx, key, length, md, nullptr), ctxFree);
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
  static const names = ['libcrypto.so.3', 'libcrypto.so.1.1'];

  /// libcrypto from the first of [names] that opens, through OpenSSL 1.1's
  /// functions if [openssl11]; `null` if none opens.
  static _Libcrypto? load(List<String> names, {bool openssl11 = false}) {
    for (final name in names) {
      final DynamicLibrary lib;
      try {
        lib = DynamicLibrary.open(name);
      } on ArgumentError {
        continue;
      }
      return _Libcrypto(lib, openssl11: openssl11);
    }
    return null;
  }

  /// [ctx] once [init] returns 1 for it; [nullptr] if there is no [ctx]
  /// (out of memory) or [init] fails, which frees it.
  static Pointer<Void> _started(Pointer<Void> ctx, int Function(Pointer<Void> ctx) init, _Free free) {
    if (ctx == nullptr || init(ctx) == 1) return ctx;
    free(ctx);
    return nullptr;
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
