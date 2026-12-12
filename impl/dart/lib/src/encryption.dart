import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'hashing.dart';
export 'hashing.dart' show hmacSha256, sha256Of;
import 'node_id.dart';
import 'sodium.dart';

/// Where a container gets random bytes from: data keys, salts and nonces.
/// Replaceable so tests can expect exact results.
abstract interface class RandomSource {
  Uint8List bytes(int length);
}

/// Random bytes from `Random.secure()`.
final class SecureRandomSource implements RandomSource {
  SecureRandomSource();
  final Random _random = Random.secure();

  @override
  Uint8List bytes(int length) => Uint8List.fromList([for (var i = 0; i < length; i++) _random.nextInt(256)]);
}

/// The size of the data key and of raw app keys: 256 bits.
const dataKeySize = 32;

/// The longest password, in UTF-8 bytes.
const maxPasswordBytes = 1024;

/// The cost of new passwords: unlocking takes about 40 ms.
const defaultArgon2MemoryKiB = 64 * 1024;
const defaultArgon2Passes = 3;

/// One way of unlocking the data key, without any secret.
final class AmqhoraKeyInfo {
  const AmqhoraKeyInfo({
    required this.id,
    required this.keyId,
    required this.kdf,
    required this.label,
    required this.createdAt,
  });

  final NodeId id;

  /// The data key it unlocks.
  final NodeId keyId;

  /// `argon2id` (a password) or `raw` (a key from the app).
  final String kdf;
  final String? label;

  /// Unix milliseconds (UTC), as stored.
  final int createdAt;
}

const sealedVersion = 0x01;
const keyIdSize = 16;
const nonceSize = 24;
const tagSize = 16;
const sealedOverhead = 1 + keyIdSize + nonceSize + tagSize; // 57 bytes
const saltSize = 16;
const maxArgon2MemoryKiB = 1 << 20; // 1 GiB, what a reader accepts from a file
const maxArgon2Passes = 16;

/// HKDF-SHA-256 (RFC 5869) without salt, at most 32 bytes.
Uint8List hkdfSha256(List<int> ikm, String info, int length) {
  final prk = hmacSha256(Uint8List(32), ikm);
  return Uint8List.sublistView(hmacSha256(prk, [...utf8.encode(info), 1]), 0, length);
}

/// The unlocked data key with the keys HKDF derives from it.
final class DataKey {
  DataKey(this.id, this.key)
    : seal = hkdfSha256(key, 'amqhora/1 seal', 32),
      name = hkdfSha256(key, 'amqhora/1 name', 32),
      content = hkdfSha256(key, 'amqhora/1 content', 32);

  final Uint8List id;
  final Uint8List key;
  final Uint8List seal;
  final Uint8List name;
  final Uint8List content;

  /// Whether [wipe] ran: the key is gone.
  bool get isWiped => _wiped;
  var _wiped = false;

  void wipe() {
    _wiped = true;
    for (final b in [key, seal, name, content]) {
      b.fillRange(0, b.length, 0);
    }
  }
}

/// The associated data that binds a sealed value to its place: `table.column`,
/// a zero byte, then the row's key.
Uint8List sealContext(String column, List<List<int>> row) =>
    Uint8List.fromList([...utf8.encode(column), 0, for (final part in row) ...part]);

Uint8List be64(int n) => Uint8List(8)..buffer.asByteData().setInt64(0, n);
Uint8List be32(int n) => Uint8List(4)..buffer.asByteData().setUint32(0, n);

/// A sealed value: version byte, key ID, nonce, then the ciphertext with its
/// tag. The header and [context] are the associated data.
Uint8List sealWith(Sodium sodium, Uint8List nonce, Uint8List key, Uint8List keyId, Uint8List context, Uint8List plain) {
  final header = Uint8List.fromList([sealedVersion, ...keyId]);
  final sealed = sodium.sealXChaCha20Poly1305(key, nonce, plain, Uint8List.fromList([...header, ...context]));
  return Uint8List.fromList([...header, ...nonce, ...sealed]);
}

/// The plain bytes of a sealed value, or `null` if it is damaged, sealed with
/// another key or for another place.
Uint8List? openWith(Sodium sodium, Uint8List key, Uint8List keyId, Uint8List context, Uint8List sealed) {
  if (sealed.length < sealedOverhead || sealed[0] != sealedVersion) return null;
  for (var i = 0; i < keyIdSize; i++) {
    if (sealed[1 + i] != keyId[i]) return null;
  }
  final header = Uint8List.sublistView(sealed, 0, 1 + keyIdSize);
  final nonce = Uint8List.sublistView(sealed, 1 + keyIdSize, 1 + keyIdSize + nonceSize);
  return sodium.openXChaCha20Poly1305(
    key,
    nonce,
    Uint8List.sublistView(sealed, 1 + keyIdSize + nonceSize),
    Uint8List.fromList([...header, ...context]),
  );
}
