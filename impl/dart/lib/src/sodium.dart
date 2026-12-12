import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'hashing.dart';

typedef _InitC = Int32 Function();
typedef _Init = int Function();
typedef _KeypairC = Int32 Function(Pointer<Uint8> pk, Pointer<Uint8> sk, Pointer<Uint8> seed);
typedef _Keypair = int Function(Pointer<Uint8> pk, Pointer<Uint8> sk, Pointer<Uint8> seed);
typedef _SignC =
    Int32 Function(Pointer<Uint8> sig, Pointer<Uint64> sigLen, Pointer<Uint8> m, Uint64 mLen, Pointer<Uint8> sk);
typedef _Sign = int Function(Pointer<Uint8> sig, Pointer<Uint64> sigLen, Pointer<Uint8> m, int mLen, Pointer<Uint8> sk);
typedef _AeadEncryptC =
    Int32 Function(
      Pointer<Uint8> c,
      Pointer<Uint64> cLen,
      Pointer<Uint8> m,
      Uint64 mLen,
      Pointer<Uint8> ad,
      Uint64 adLen,
      Pointer<Uint8> nsec,
      Pointer<Uint8> npub,
      Pointer<Uint8> k,
    );
typedef _AeadEncrypt =
    int Function(
      Pointer<Uint8> c,
      Pointer<Uint64> cLen,
      Pointer<Uint8> m,
      int mLen,
      Pointer<Uint8> ad,
      int adLen,
      Pointer<Uint8> nsec,
      Pointer<Uint8> npub,
      Pointer<Uint8> k,
    );
typedef _AeadDecryptC =
    Int32 Function(
      Pointer<Uint8> m,
      Pointer<Uint64> mLen,
      Pointer<Uint8> nsec,
      Pointer<Uint8> c,
      Uint64 cLen,
      Pointer<Uint8> ad,
      Uint64 adLen,
      Pointer<Uint8> npub,
      Pointer<Uint8> k,
    );
typedef _AeadDecrypt =
    int Function(
      Pointer<Uint8> m,
      Pointer<Uint64> mLen,
      Pointer<Uint8> nsec,
      Pointer<Uint8> c,
      int cLen,
      Pointer<Uint8> ad,
      int adLen,
      Pointer<Uint8> npub,
      Pointer<Uint8> k,
    );
typedef _PwhashC =
    Int32 Function(
      Pointer<Uint8> out,
      Uint64 outLen,
      Pointer<Uint8> passwd,
      Uint64 passwdLen,
      Pointer<Uint8> salt,
      Uint64 opsLimit,
      Size memLimit,
      Int32 alg,
    );
typedef _Pwhash =
    int Function(
      Pointer<Uint8> out,
      int outLen,
      Pointer<Uint8> passwd,
      int passwdLen,
      Pointer<Uint8> salt,
      int opsLimit,
      int memLimit,
      int alg,
    );
typedef _VerifyC = Int32 Function(Pointer<Uint8> sig, Pointer<Uint8> m, Uint64 mLen, Pointer<Uint8> pk);
typedef _Verify = int Function(Pointer<Uint8> sig, Pointer<Uint8> m, int mLen, Pointer<Uint8> pk);

/// The cryptography of libsodium (https://doc.libsodium.org), loaded with
/// `dart:ffi`: Ed25519 for signatures, XChaCha20-Poly1305 and Argon2id for
/// field encryption. Install it with the system's package manager, e.g. `brew
/// install libsodium` or `apt install libsodium23`; apps can bundle it and
/// load it with [Sodium.open]. Containers load it only when they need it.
///
/// The first libsodium loaded also computes SHA-256 and HMAC-SHA-256; without
/// one, `package:crypto` does, in Dart.
final class Sodium {
  Sodium._(DynamicLibrary lib, this._path)
    : _encrypt = lib.lookupFunction<_AeadEncryptC, _AeadEncrypt>('crypto_aead_xchacha20poly1305_ietf_encrypt'),
      _decrypt = lib.lookupFunction<_AeadDecryptC, _AeadDecrypt>('crypto_aead_xchacha20poly1305_ietf_decrypt'),
      _pwhash = lib.lookupFunction<_PwhashC, _Pwhash>('crypto_pwhash'),
      _keypair = lib.lookupFunction<_KeypairC, _Keypair>('crypto_sign_seed_keypair'),
      _sign = lib.lookupFunction<_SignC, _Sign>('crypto_sign_detached'),
      _verify = lib.lookupFunction<_VerifyC, _Verify>('crypto_sign_verify_detached') {
    if (lib.lookupFunction<_InitC, _Init>('sodium_init')() < 0) {
      throw StateError('libsodium failed to start');
    }
    useNativeHashing(lib);
  }

  /// Where it was loaded from, to load it again on another isolate: a
  /// [DynamicLibrary] cannot be sent there.
  final String _path;

  /// Hashes with this libsodium on the current isolate, unless one was
  /// found there before. Loading does it on the isolate that loads; a
  /// container calls it on the isolate it is opened on, which may be another
  /// ([AmqhoraIsolate]).
  void _useForHashing() {
    if (!hasNativeHashing) useNativeHashing(DynamicLibrary.open(_path));
  }

  /// libsodium from where the system usually has it, loaded on first use.
  static Sodium get instance => _instance ??= Sodium.open();
  static Sodium? _instance;

  /// Loads libsodium from [path], or else from where the system usually has
  /// it. Throws [ArgumentError] if it is not found.
  factory Sodium.open([String? path]) {
    final candidates = path != null
        ? [path]
        : Platform.isMacOS
        ? ['libsodium.dylib', '/opt/homebrew/lib/libsodium.dylib', '/usr/local/lib/libsodium.dylib']
        : Platform.isWindows
        ? ['libsodium.dll']
        : ['libsodium.so', 'libsodium.so.26', 'libsodium.so.23'];
    for (final candidate in candidates) {
      try {
        return Sodium._(DynamicLibrary.open(candidate), candidate);
      } on ArgumentError {
        continue;
      }
    }
    throw ArgumentError('libsodium not found (tried ${candidates.join(', ')})');
  }

  final _AeadEncrypt _encrypt;
  final _AeadDecrypt _decrypt;
  final _Pwhash _pwhash;
  final _Keypair _keypair;
  final _Sign _sign;
  final _Verify _verify;

  /// The 32-byte Ed25519 public key of a 32-byte private key (seed).
  Uint8List publicKey(Uint8List seed) => using((arena) {
    _checkLength(seed, 32, 'seed');
    final pk = arena<Uint8>(32), sk = _secret(arena, 64);
    if (_keypair(pk, sk, _copySecret(arena, seed)) != 0) throw StateError('libsodium failed to derive a key');
    return Uint8List.fromList(pk.asTypedList(32));
  });

  Uint8List sign(Uint8List seed, Uint8List message) => using((arena) {
    _checkLength(seed, 32, 'seed');
    final pk = arena<Uint8>(32), sk = _secret(arena, 64), sig = arena<Uint8>(64);
    if (_keypair(pk, sk, _copySecret(arena, seed)) != 0 ||
        _sign(sig, nullptr, _copy(arena, message), message.length, sk) != 0) {
      throw StateError('libsodium failed to sign');
    }
    return Uint8List.fromList(sig.asTypedList(64));
  });

  /// Whether [signature] is a correct Ed25519 signature of [message] by
  /// [publicKey].
  bool verify(Uint8List publicKey, Uint8List message, Uint8List signature) => using((arena) {
    if (publicKey.length != 32 || signature.length != 64) return false;
    return _verify(_copy(arena, signature), _copy(arena, message), message.length, _copy(arena, publicKey)) == 0;
  });

  /// XChaCha20-Poly1305 (IETF): the ciphertext followed by its 16-byte tag.
  Uint8List sealXChaCha20Poly1305(Uint8List key, Uint8List nonce, Uint8List plain, Uint8List associatedData) =>
      using((arena) {
        _checkLength(key, 32, 'key');
        _checkLength(nonce, 24, 'nonce');
        final out = arena<Uint8>(plain.length + 16);
        final result = _encrypt(
          out,
          nullptr,
          _copySecret(arena, plain),
          plain.length,
          _copy(arena, associatedData),
          associatedData.length,
          nullptr,
          _copy(arena, nonce),
          _copySecret(arena, key),
        );
        if (result != 0) throw StateError('libsodium failed to encrypt');
        return Uint8List.fromList(out.asTypedList(plain.length + 16));
      });

  /// The plain bytes, or `null` if [sealed] does not open with this key,
  /// nonce and associated data.
  Uint8List? openXChaCha20Poly1305(Uint8List key, Uint8List nonce, Uint8List sealed, Uint8List associatedData) =>
      using((arena) {
        _checkLength(key, 32, 'key');
        _checkLength(nonce, 24, 'nonce');
        if (sealed.length < 16) return null;
        final out = _secret(arena, sealed.length == 16 ? 1 : sealed.length - 16);
        final result = _decrypt(
          out,
          nullptr,
          nullptr,
          _copy(arena, sealed),
          sealed.length,
          _copy(arena, associatedData),
          associatedData.length,
          _copy(arena, nonce),
          _copySecret(arena, key),
        );
        return result == 0 ? Uint8List.fromList(out.asTypedList(sealed.length - 16)) : null;
      });

  /// Argon2id, version 0x13, one lane: [length] bytes.
  Uint8List argon2id(
    Uint8List password,
    Uint8List salt, {
    required int memoryKiB,
    required int passes,
    int length = 32,
  }) => using((arena) {
    _checkLength(salt, 16, 'salt');
    final out = _secret(arena, length);
    // 2: crypto_pwhash_ALG_ARGON2ID13
    if (_pwhash(
          out,
          length,
          _copySecret(arena, password),
          password.length,
          _copy(arena, salt),
          passes,
          memoryKiB * 1024,
          2,
        ) !=
        0) {
      throw StateError('Argon2id failed (out of memory?)');
    }
    return Uint8List.fromList(out.asTypedList(length));
  });

  static Pointer<Uint8> _copy(Arena arena, Uint8List bytes) {
    final p = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    p.asTypedList(bytes.length).setAll(0, bytes);
    return p;
  }

  /// Memory for keys or plain text: zeroed before the arena frees it (the
  /// arena runs these callbacks first).
  static Pointer<Uint8> _secret(Arena arena, int length) {
    final p = arena<Uint8>(length);
    arena.onReleaseAll(() => p.asTypedList(length).fillRange(0, length, 0));
    return p;
  }

  /// [_copy] for keys or plain text: zeroed before it is freed.
  static Pointer<Uint8> _copySecret(Arena arena, Uint8List bytes) {
    final p = _secret(arena, bytes.isEmpty ? 1 : bytes.length);
    p.asTypedList(bytes.length).setAll(0, bytes);
    return p;
  }

  static void _checkLength(Uint8List bytes, int length, String name) {
    if (bytes.length != length) throw ArgumentError.value(bytes.length, name, 'Must be $length bytes');
  }
}

/// [Sodium._useForHashing], for the container.
void useSodiumForHashing(Sodium sodium) => sodium._useForHashing();
