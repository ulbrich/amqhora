import 'dart:convert';
import 'dart:typed_data';

import 'encryption.dart';
import 'node_id.dart';
import 'sodium.dart';
import 'version.dart';

/// An Ed25519 key that signs versions and containers.
final class AmqhoraSigningKey {
  /// The key with the private key (seed) [seed], 32 bytes. Signing uses
  /// [sodium], by default [Sodium.instance].
  AmqhoraSigningKey(Uint8List seed, {Sodium? sodium})
    : _sodium = sodium ?? Sodium.instance,
      _seed = Uint8List.fromList(seed),
      publicKey = _checkSeed(seed, sodium ?? Sodium.instance);

  static Uint8List _checkSeed(Uint8List seed, Sodium sodium) {
    if (seed.length != 32) throw ArgumentError.value(seed.length, 'seed', 'An Ed25519 seed has 32 bytes');
    return sodium.publicKey(seed);
  }

  final Sodium _sodium;
  final Uint8List _seed;

  /// The public key, 32 bytes; stored with every signature.
  final Uint8List publicKey;

  Uint8List sign(Uint8List message) => _sodium.sign(_seed, message);
}

/// What `verify` finds.
enum SignatureStatus {
  /// The signature is correct and its payload is what the version or the
  /// container is now.
  valid('valid'),

  /// A correct signature of the container, which changed since it was signed.
  changed('changed'),

  /// The signature is wrong, or the version no longer matches it (its
  /// metadata was changed outside this library).
  invalid('invalid'),

  /// A correct CMS signature without a certification path to one of the
  /// caller's trust anchors, or with one that breaks a constraint (key usage,
  /// basic constraints, path length), for the signer or the timestamp
  /// authority.
  untrusted('untrusted'),

  /// A correct and trusted CMS signature with a certificate whose validity
  /// ended before the time it is validated at.
  expired('expired'),

  /// As [expired], for a certificate whose validity begins after that time.
  notYetValid('not_yet_valid');

  const SignatureStatus(this.value);

  /// The status as the specification and the conformance tests write it,
  /// e.g. `not_yet_valid`.
  final String value;
}

/// The ID of a signature; unique among nodes, versions and signatures.
typedef SignatureId = NodeId;

/// A signature of one version or of the whole container. Whether its key is
/// trusted is the app's decision.
final class AmqhoraSignature {
  const AmqhoraSignature({
    required this.id,
    required this.version,
    required this.scheme,
    required this.signer,
    required this.publicKey,
    required this.payload,
    required this.signature,
    required this.createdAt,
  });

  final SignatureId id;

  /// The signed version; `null` for a signature of the container.
  final VersionId? version;

  /// `ed25519` or `cms`.
  final String scheme;

  /// A display name, or `null`.
  final String? signer;

  /// The Ed25519 public key; null for CMS, whose keys are in its certificates.
  final Uint8List? publicKey;

  /// The exact signed bytes: RFC 8785 canonical JSON.
  final Uint8List payload;

  /// Ed25519: 64 bytes; CMS: a detached SignedData (DER).
  final Uint8List signature;

  /// Unix milliseconds (UTC), as stored.
  final int createdAt;

  @override
  String toString() => 'AmqhoraSignature($id of ${version ?? 'the container'})';
}

/// RFC 8785 canonical JSON of strings, integers, lists and maps with ASCII
/// keys: no white space, keys sorted.
String canonicalJson(Object value) {
  final out = StringBuffer();
  void write(Object v) {
    switch (v) {
      case String s:
        _writeString(out, s);
      case int n:
        out.write(n);
      case List<Object> items:
        out.write('[');
        for (var i = 0; i < items.length; i++) {
          if (i > 0) out.write(',');
          write(items[i]);
        }
        out.write(']');
      case Map<String, Object> fields:
        final keys = fields.keys.toList()..sort(); // ASCII: code unit order is RFC 8785's
        out.write('{');
        for (var i = 0; i < keys.length; i++) {
          if (i > 0) out.write(',');
          _writeString(out, keys[i]);
          out.write(':');
          write(fields[keys[i]]!);
        }
        out.write('}');
      default:
        throw ArgumentError.value(v, 'value', 'No canonical JSON for ${v.runtimeType}');
    }
  }

  write(value);
  return out.toString();
}

void _writeString(StringBuffer out, String s) {
  out.write('"');
  for (final r in s.runes) {
    switch (r) {
      case 0x22:
        out.write(r'\"');
      case 0x5C:
        out.write(r'\\');
      case 0x08:
        out.write(r'\b');
      case 0x09:
        out.write(r'\t');
      case 0x0A:
        out.write(r'\n');
      case 0x0C:
        out.write(r'\f');
      case 0x0D:
        out.write(r'\r');
      default:
        if (r < 0x20) {
          out.write('\\u${r.toRadixString(16).padLeft(4, '0')}');
        } else {
          out.writeCharCode(r);
        }
    }
  }
  out.write('"');
}

/// What a signature of [v] covers: of a sealed version's comment and author
/// only their MACs, made with [contentKey].
String versionPayload(AmqhoraVersion v, {Uint8List? contentKey}) {
  String mac(String text) =>
      hmacSha256(contentKey!, utf8.encode(text)).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return canonicalJson({
    'scope': 'version',
    'node_id': v.file.toString(),
    'version_id': v.id.toString(),
    'blob_hash': v.hash,
    'size': v.size,
    'media_type': v.mediaType,
    'created_at': v.createdAt,
    if (v.isSealed) ...{
      if (v.comment != null) 'comment_mac': mac(v.comment!),
      if (v.createdBy != null) 'created_by_mac': mac(v.createdBy!),
    } else ...{
      'comment': ?v.comment,
      'created_by': ?v.createdBy,
    },
  });
}
