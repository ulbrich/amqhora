// X.509 certificates for CMS signatures (README 2.10): a port of the parser
// of Go's crypto/x509 (parser.go), so that a certificate this library cannot
// parse is exactly one the Go implementation cannot parse either, and of the
// signature checks a certification path needs.
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:pointycastle/ecc/ecc_fp.dart' as fp;
import 'package:pointycastle/export.dart' as pc;

import 'der.dart';

/// An X.509 certificate, parsed as strictly as the Go implementation parses
/// one (Go's `x509.ParseCertificate`).
final class CmsCertificate {
  CmsCertificate._(this.der);

  /// Parses the DER of a certificate; a [FormatException] if it is not one.
  factory CmsCertificate.parse(Uint8List der) {
    final c = _parse(Uint8List.fromList(der));
    if (c == null) throw const FormatException('Not an X.509 certificate');
    return c;
  }

  /// Parses the DER of a certificate, or returns null.
  static CmsCertificate? tryParse(Uint8List der) => _parse(Uint8List.fromList(der));

  /// The certificate as DER.
  final Uint8List der;
  late final Uint8List tbs;

  /// The issuer's and the subject's name, as DER.
  late final Uint8List rawIssuer;
  late final Uint8List rawSubject;
  late final BigInt serialNumber;

  /// When the certificate is valid, both ends included.
  late final DateTime notBefore;
  late final DateTime notAfter;

  /// The subject's common name (the last one), or null.
  String? get commonName => _commonName;
  String? _commonName;

  late final int _version;
  late final _CertSignature? _sigAlg;
  late final Uint8List _signature;
  Object? _publicKey; // _RsaKey, _EcKey, or another key that only parses
  final List<(String, bool)> _extensions = []; // OID, critical
  int _keyUsage = 0;
  final List<String> _extKeyUsage = [];
  bool _basicConstraintsValid = false;
  bool _isCA = false;
  int _maxPathLen = 0;
  bool _maxPathLenZero = false;

  /// Whether two certificates are the same bytes.
  @override
  bool operator ==(Object other) => other is CmsCertificate && sameBytes(der, other.der);

  @override
  int get hashCode => Object.hashAll(der.take(64));

  @override
  String toString() => 'CmsCertificate(${commonName ?? 'no common name'})';
}

bool sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// Internal access for cms.dart

extension CertificateInternals on CmsCertificate {
  Object? get publicKey => _publicKey;
  bool hasExtension(String oid) => _extensions.any((e) => e.$1 == oid);
  bool get unknownCritical => _extensions.any((e) => e.$2 && !_knownCritical.contains(e.$1));
  int get keyUsage => _keyUsage;
  List<String> get extKeyUsage => _extKeyUsage;
  bool get basicConstraintsValid => _basicConstraintsValid;
  bool get isCA => _isCA;
  int get maxPathLen => _maxPathLen;
  bool get maxPathLenZero => _maxPathLenZero;
  int get version => _version;

  /// Whether the certificate's signature is one of the profile: ECDSA or
  /// RSA (PKCS #1 v1.5 or PSS) with SHA-256, SHA-384 or SHA-512.
  bool get signatureInProfile => _sigAlg != null;

  /// Whether [issuer]'s key verifies this certificate's signature (Go's
  /// `CheckSignature`); [issuer]'s key must be in the profile already.
  bool signedBy(CmsCertificate issuer) {
    final alg = _sigAlg;
    if (alg == null) return false;
    final digest = hashBytes(alg.hash, tbs);
    return switch (issuer._publicKey) {
      final RsaKey k when alg.kind == SigKind.pkcs1 => verifyPkcs1(k, alg.hash, digest, _signature),
      final RsaKey k when alg.kind == SigKind.pss => verifyPss(k, alg.hash, digest, _signature),
      final EcKey k when alg.kind == SigKind.ecdsa => verifyEcdsa(k, digest, _signature),
      _ => false,
    };
  }
}

const oidKeyUsage = '2.5.29.15';
const oidExtKeyUsageTimeStamping = '1.3.6.1.5.5.7.3.8';

/// Key usage bits as Go numbers them.
const keyUsageDigitalSignature = 1 << 0;
const keyUsageContentCommitment = 1 << 1;
const keyUsageCertSign = 1 << 5;

/// The extensions a certificate may mark critical: key usage, subject
/// alternative name, basic constraints, certificate policies, extended key
/// usage.
const _knownCritical = {'2.5.29.15', '2.5.29.17', '2.5.29.19', '2.5.29.32', '2.5.29.37'};

// ---------------------------------------------------------------------------
// Hashes and signatures

/// A hash of the CMS profile: the digest algorithm of a signature and of a
/// timestamp's message imprint.
enum CmsHash {
  sha256(32, '2.16.840.1.101.3.4.2.1'),
  sha384(48, '2.16.840.1.101.3.4.2.2'),
  sha512(64, '2.16.840.1.101.3.4.2.3');

  const CmsHash(this.size, this.oid);
  final int size;
  final String oid;

  static CmsHash? fromOid(String oid) {
    for (final h in values) {
      if (h.oid == oid) return h;
    }
    return null;
  }
}

Uint8List hashBytes(CmsHash h, List<int> data) => Uint8List.fromList(switch (h) {
  CmsHash.sha256 => hash.sha256.convert(data).bytes,
  CmsHash.sha384 => hash.sha384.convert(data).bytes,
  CmsHash.sha512 => hash.sha512.convert(data).bytes,
});

enum SigKind { ecdsa, pkcs1, pss }

final class _CertSignature {
  const _CertSignature(this.kind, this.hash);
  final SigKind kind;
  final CmsHash hash;
}

const ecdsaOids = {
  CmsHash.sha256: '1.2.840.10045.4.3.2',
  CmsHash.sha384: '1.2.840.10045.4.3.3',
  CmsHash.sha512: '1.2.840.10045.4.3.4',
};
const rsaOids = {
  CmsHash.sha256: '1.2.840.113549.1.1.11',
  CmsHash.sha384: '1.2.840.113549.1.1.12',
  CmsHash.sha512: '1.2.840.113549.1.1.13',
};
const oidRsa = '1.2.840.113549.1.1.1';
const oidRsaPss = '1.2.840.113549.1.1.10';
const oidMgf1 = '1.2.840.113549.1.1.8';
const _oidEcPublicKey = '1.2.840.10045.2.1';

/// An RSA public key.
final class RsaKey {
  RsaKey(this.n, this.e);
  final BigInt n;
  final BigInt e;
  int get size => (n.bitLength + 7) ~/ 8;
}

/// An ECDSA public key on a NIST curve; [curve] is `P-224`, `P-256`, `P-384`
/// or `P-521`.
final class EcKey {
  EcKey(this.curve, this.x, this.y);
  final String curve;
  final BigInt x;
  final BigInt y;

  pc.ECPublicKey get _pc {
    final d = ecDomain(curve);
    return pc.ECPublicKey(d.curve.createPoint(x, y), d);
  }
}

pc.ECDomainParameters ecDomain(String curve) => switch (curve) {
  'P-224' => pc.ECCurve_secp224r1(),
  'P-256' => pc.ECCurve_secp256r1(),
  'P-384' => pc.ECCurve_secp384r1(),
  _ => pc.ECCurve_secp521r1(),
};

const _namedCurves = {
  '1.3.132.0.33': 'P-224',
  '1.2.840.10045.3.1.7': 'P-256',
  '1.3.132.0.34': 'P-384',
  '1.3.132.0.35': 'P-521',
};

/// The certificate signature algorithms of the profile, as Go maps them;
/// others are null (Go's `UnknownSignatureAlgorithm` or one outside the
/// profile).
_CertSignature? _certSignature(String oid, Uint8List? params) {
  for (final h in CmsHash.values) {
    if (ecdsaOids[h] == oid) return _CertSignature(SigKind.ecdsa, h);
    if (rsaOids[h] == oid) return _CertSignature(SigKind.pkcs1, h);
  }
  if (oid != oidRsaPss || params == null) return null;
  // Go reads RSASSA-PSS-params with encoding/asn1: hashAlgorithm [0],
  // maskGenAlgorithm [1] and saltLength [2] present, trailerField [3]
  // optional (default 1); what follows a field it does not know is ignored.
  final top = Der(params).read(Tag.sequence);
  if (top == null) return null;
  (String, Uint8List?)? algorithm(Der? explicit) {
    final seq = explicit?.read(Tag.sequence);
    final o = seq?.readOid();
    if (seq == null || o == null) return null;
    if (seq.isEmpty) return (o, null);
    final p = seq.readAnyElement();
    return p == null ? null : (o, p.$2);
  }

  final hashAlg = top.peek(Tag.context(0)) ? algorithm(top.read(Tag.context(0))) : null;
  final mgf = top.peek(Tag.context(1)) ? algorithm(top.read(Tag.context(1))) : null;
  final salt = top.peek(Tag.context(2)) ? top.read(Tag.context(2))?.readInt64() : null;
  if (hashAlg == null || mgf == null || salt == null) return null;
  var trailer = 1;
  if (top.peek(Tag.context(3))) {
    final t = top.read(Tag.context(3))?.readInt64();
    if (t == null) return null;
    trailer = t;
  }
  final mgfParams = mgf.$2;
  if (mgfParams == null) return null;
  final mgfHash = algorithm(Der(mgfParams));
  bool nullOrAbsent(Uint8List? p) => p == null || sameBytes(p, derNull);
  if (mgfHash == null ||
      !nullOrAbsent(hashAlg.$2) ||
      mgf.$1 != oidMgf1 ||
      mgfHash.$1 != hashAlg.$1 ||
      !nullOrAbsent(mgfHash.$2) ||
      trailer != 1) {
    return null;
  }
  final h = CmsHash.fromOid(hashAlg.$1);
  return h != null && salt == h.size ? _CertSignature(SigKind.pss, h) : null;
}

/// RSASSA-PKCS1-v1_5 verification as Go's `rsa.VerifyPKCS1v15`.
bool verifyPkcs1(RsaKey k, CmsHash h, Uint8List digest, Uint8List sig) {
  final em = _rsaPublic(k, sig);
  if (em == null) return false;
  final prefix = _digestInfoPrefix(h);
  final size = k.size;
  if (size < prefix.length + digest.length + 2 + 8 + 1) return false;
  final expected = Uint8List(size)..[1] = 1;
  for (var i = 2; i < size - prefix.length - digest.length - 1; i++) {
    expected[i] = 0xff;
  }
  expected.setAll(size - prefix.length - digest.length, prefix);
  expected.setAll(size - digest.length, digest);
  return sameBytes(em, expected);
}

/// RSASSA-PSS verification with a salt as long as the hash and MGF1 with the
/// same hash, as Go's `rsa.VerifyPSS`.
bool verifyPss(RsaKey k, CmsHash h, Uint8List digest, Uint8List sig) {
  var em = _rsaPublic(k, sig);
  if (em == null) return false;
  final emBits = k.n.bitLength - 1;
  final emLen = (emBits + 7) ~/ 8;
  while (em!.length > emLen) {
    if (em[0] != 0) return false;
    em = Uint8List.sublistView(em, 1);
  }
  final hLen = h.size, sLen = h.size;
  if (digest.length != hLen || emLen < hLen + sLen + 2 || em[emLen - 1] != 0xbc) return false;
  final db = Uint8List.fromList(em.sublist(0, emLen - hLen - 1));
  final hh = em.sublist(emLen - hLen - 1, emLen - 1);
  final bitMask = 0xff >> (8 * emLen - emBits);
  if (em[0] & ~bitMask & 0xff != 0) return false;
  final mask = mgf1(h, hh, db.length);
  for (var i = 0; i < db.length; i++) {
    db[i] ^= mask[i];
  }
  db[0] &= bitMask;
  final psLen = emLen - hLen - sLen - 2;
  for (var i = 0; i < psLen; i++) {
    if (db[i] != 0) return false;
  }
  if (db[psLen] != 1) return false;
  final salt = db.sublist(db.length - sLen);
  final m = hashBytes(h, [...Uint8List(8), ...digest, ...salt]);
  return sameBytes(m, hh);
}

Uint8List mgf1(CmsHash h, List<int> seed, int length) {
  final out = BytesBuilder();
  for (var counter = 0; out.length < length; counter++) {
    out.add(hashBytes(h, [...seed, counter >> 24, (counter >> 16) & 0xff, (counter >> 8) & 0xff, counter & 0xff]));
  }
  return Uint8List.sublistView(out.takeBytes(), 0, length);
}

/// The RSA public operation as Go's: the key's checks, a signature as long
/// as the modulus and smaller than it.
Uint8List? _rsaPublic(RsaKey k, Uint8List sig) {
  final e = k.e;
  if (!k.n.isOdd || e < BigInt.two || !e.isOdd || e > BigInt.from(0x7fffffff)) return null;
  if (sig.length != k.size) return null;
  final s = Der.decodeUnsigned(sig);
  if (s >= k.n) return null;
  return unsignedBytes(s.modPow(e, k.n), length: k.size);
}

Uint8List _digestInfoPrefix(CmsHash h) {
  // DigestInfo ::= SEQUENCE { AlgorithmIdentifier (hash, NULL), OCTET STRING }
  final full = derSeq([
    derSeq([derOid(h.oid), derNull]),
    derOctets(Uint8List(h.size)),
  ]);
  return full.sublist(0, full.length - h.size);
}

/// ECDSA verification as Go's `ecdsa.VerifyASN1`: the signature is a DER
/// SEQUENCE of two non-negative INTEGERs and nothing else.
bool verifyEcdsa(EcKey k, Uint8List digest, Uint8List sig) {
  if (digest.isEmpty) return false;
  final input = Der(sig);
  final inner = input.read(Tag.sequence);
  if (inner == null || !input.isEmpty) return false;
  final r = inner.readUnsignedBytes(), s = inner.readUnsignedBytes();
  if (r == null || s == null || !inner.isEmpty) return false;
  final n = ecDomain(k.curve).n;
  final nBytes = (n.bitLength + 7) ~/ 8;
  if (r.length > nBytes || s.length > nBytes) return false;
  try {
    final signer = pc.ECDSASigner()..init(false, pc.PublicKeyParameter<pc.ECPublicKey>(k._pc));
    return signer.verifySignature(digest, pc.ECSignature(Der.decodeUnsigned(r), Der.decodeUnsigned(s)));
  } on Object {
    return false;
  }
}

// ---------------------------------------------------------------------------
// Parsing (Go's crypto/x509 parser.go)

CmsCertificate? _parse(Uint8List der) {
  final input0 = Der(der);
  final raw = input0.readElement(Tag.sequence);
  // ParseCertificate: no trailing data
  if (raw == null || raw.length != der.length) return null;
  final cert = CmsCertificate._(raw);
  final input = Der(raw).read(Tag.sequence);
  if (input == null) return null;
  final tbsRaw = input.readElement(Tag.sequence);
  if (tbsRaw == null) return null;
  cert.tbs = tbsRaw;
  final tbs = Der(tbsRaw).read(Tag.sequence);
  if (tbs == null) return null;

  var version = 0;
  if (tbs.peek(Tag.context(0))) {
    final v = tbs.read(Tag.context(0));
    final n = v?.readInt64();
    if (v == null || n == null || !v.isEmpty) return null;
    version = n;
  }
  if (version < 0) return null;
  version++;
  if (version > 3) return null;
  cert._version = version;

  final serial = tbs.readBigInt();
  if (serial == null || serial.isNegative) return null;
  cert.serialNumber = serial;

  final sigAIRaw = tbs.readElement(Tag.sequence);
  if (sigAIRaw == null) return null;
  final sigAI = Der(sigAIRaw).read(Tag.sequence);
  if (sigAI == null) return null;
  final outer = input.read(Tag.sequence);
  if (outer == null || !sameBytes(outer.rest, sigAI.rest)) return null;
  final ai = _parseAI(sigAI);
  if (ai == null) return null;
  cert._sigAlg = _certSignature(ai.$1, ai.$2);

  final issuer = tbs.readElement(Tag.sequence);
  if (issuer == null || _parseName(issuer) == null) return null;
  cert.rawIssuer = issuer;

  final validity = tbs.read(Tag.sequence);
  if (validity == null) return null;
  final notBefore = _readTime(validity), notAfter = _readTime(validity);
  if (notBefore == null || notAfter == null) return null;
  cert.notBefore = notBefore;
  cert.notAfter = notAfter;

  final subject = tbs.readElement(Tag.sequence);
  final subjectRdns = subject == null ? null : _parseName(subject);
  if (subject == null || subjectRdns == null) return null;
  cert.rawSubject = subject;
  cert._commonName = subjectRdns;
  if (subjectRdns.isEmpty) cert._commonName = null;

  final spkiRaw = tbs.readElement(Tag.sequence);
  final spki = spkiRaw == null ? null : Der(spkiRaw).read(Tag.sequence);
  if (spki == null) return null;
  final pkAISeq = spki.read(Tag.sequence);
  final pkAI = pkAISeq == null ? null : _parseAI(pkAISeq);
  if (pkAI == null) return null;
  final spk = spki.readBitString();
  if (spk == null) return null;
  if (_knownKeyAlgorithms.contains(pkAI.$1)) {
    final key = _parsePublicKey(pkAI.$1, pkAI.$2, spk.rightAlign());
    if (key == null) return null;
    cert._publicKey = key;
  }

  if (version > 1) {
    if (!tbs.skipOptional(Tag.contextPrimitive(1)) || !tbs.skipOptional(Tag.contextPrimitive(2))) return null;
    if (version == 3 && tbs.peek(Tag.context(3))) {
      final extensions = tbs.read(Tag.context(3))?.read(Tag.sequence);
      if (extensions == null) return null;
      final seen = <String>{};
      final values = <(String, bool, Uint8List)>[];
      while (!extensions.isEmpty) {
        final e = extensions.read(Tag.sequence);
        final oid = e?.readOid();
        if (e == null || oid == null) return null;
        var critical = false;
        if (e.peek(Tag.boolean)) {
          final b = e.readBoolean();
          if (b == null) return null;
          critical = b;
        }
        final value = e.read(Tag.octetString);
        if (value == null) return null;
        if (!seen.add(oid)) return null;
        values.add((oid, critical, value.rest));
        cert._extensions.add((oid, critical));
      }
      if (!_processExtensions(cert, values)) return null;
    }
  }

  final signature = input.readBitString();
  if (signature == null) return null;
  cert._signature = signature.rightAlign();
  return cert;
}

(String, Uint8List?)? _parseAI(Der der) {
  final oid = der.readOid();
  if (oid == null) return null;
  if (der.isEmpty) return (oid, null);
  final params = der.readAnyElement();
  return params == null ? null : (oid, params.$2);
}

DateTime? _readTime(Der der) {
  if (der.peek(Tag.utcTime)) return der.readUtcTime();
  if (der.peek(Tag.generalizedTime)) return der.readGeneralizedTime();
  return null;
}

/// Parses a Name as Go's `parseName` and returns the last common name, ''
/// without one, or null if it does not parse.
String? _parseName(Uint8List raw) {
  final seq = Der(raw).read(Tag.sequence);
  if (seq == null) return null;
  var cn = '';
  while (!seq.isEmpty) {
    final set = seq.read(Tag.set);
    if (set == null) return null;
    while (!set.isEmpty) {
      final atav = set.read(Tag.sequence);
      final type = atav?.readOid();
      if (atav == null || type == null) return null;
      final (ok, value) = _readAny(atav);
      if (!ok) return null;
      if (type == '2.5.4.3' && value is String) cn = value;
    }
  }
  return cn;
}

const _stringTags = {
  Tag.t61String,
  Tag.printableString,
  Tag.utf8String,
  Tag.bmpString,
  Tag.ia5String,
  Tag.numericString,
};

/// Go's `readASN1Any`: whether the value parses, and the value.
(bool, Object?) _readAny(Der der) {
  final full = der.readAnyElement();
  if (full == null) return (false, null);
  final tag = full.$1;
  final value = Der(full.$2);
  if (_stringTags.contains(tag)) {
    final content = value.read(tag);
    if (content == null) return (false, null);
    final s = _parseString(tag, content.rest);
    return (s != null, s);
  }
  switch (tag) {
    case Tag.integer:
      return (value.readInt64() != null, null);
    case Tag.bitString:
      return (value.readBitString() != null, null);
    case Tag.octetString:
      return (value.read(Tag.octetString) != null, null);
    case Tag.oid:
      return (value.readOid() != null, null);
    case Tag.utcTime || Tag.generalizedTime:
      return (_readTime(value) != null, null);
    case Tag.boolean:
      return (value.readBoolean() != null, null);
    case Tag.nullTag:
      return (true, null);
  }
  return (value.readAny() != null, null);
}

String? _parseString(int tag, Uint8List v) {
  switch (tag) {
    case Tag.t61String:
      return String.fromCharCodes(v);
    case Tag.printableString:
      return v.every(_isPrintable) ? String.fromCharCodes(v) : null;
    case Tag.utf8String:
      try {
        return const Utf8Decoder(allowMalformed: false).convert(v);
      } on FormatException {
        return null;
      }
    case Tag.bmpString:
      if (v.length.isOdd) return null;
      var n = v.length;
      if (n >= 2 && v[n - 1] == 0 && v[n - 2] == 0) n -= 2;
      final units = <int>[];
      for (var i = 0; i < n; i += 2) {
        final p = (v[i] << 8) | v[i + 1];
        if (p == 0xfffe || p == 0xffff || (p >= 0xfdd0 && p <= 0xfdef) || (p >= 0xd800 && p <= 0xdfff)) {
          return null;
        }
        units.add(p);
      }
      return String.fromCharCodes(units);
    case Tag.ia5String:
      return v.every((b) => b < 0x80) ? String.fromCharCodes(v) : null;
    case Tag.numericString:
      return v.every((b) => (b >= 0x30 && b <= 0x39) || b == 0x20) ? String.fromCharCodes(v) : null;
  }
  return null;
}

bool _isPrintable(int b) =>
    (b >= 0x61 && b <= 0x7a) ||
    (b >= 0x41 && b <= 0x5a) ||
    (b >= 0x30 && b <= 0x39) ||
    (b >= 0x27 && b <= 0x29) ||
    (b >= 0x2b && b <= 0x2f) ||
    b == 0x20 ||
    b == 0x3a ||
    b == 0x3d ||
    b == 0x3f ||
    b == 0x2a ||
    b == 0x26;

const _oidDsa = '1.2.840.10040.4.1';
const _oidEd25519 = '1.3.101.112';
const _mldsa = {'2.16.840.1.101.3.4.3.17': 1312, '2.16.840.1.101.3.4.3.18': 1952, '2.16.840.1.101.3.4.3.19': 2592};
final _knownKeyAlgorithms = {oidRsa, _oidDsa, _oidEcPublicKey, _oidEd25519, ..._mldsa.keys};

/// A key that parses but that the profile does not use.
final class _OtherKey {
  const _OtherKey();
}

Object? _parsePublicKey(String oid, Uint8List? params, Uint8List data) {
  switch (oid) {
    case oidRsa:
      if (params == null || !sameBytes(params, derNull)) return null;
      final der = Der(data).read(Tag.sequence);
      final n = der?.readBigInt();
      final e = der?.readInt64();
      if (n == null || e == null || n.sign <= 0 || e <= 0) return null;
      return RsaKey(n, BigInt.from(e));
    case _oidEcPublicKey:
      final curveOid = params == null ? null : Der(params).readOid();
      final curve = _namedCurves[curveOid];
      if (curve == null) return null;
      return _parseUncompressedPoint(curve, data);
    case _oidEd25519:
      return params == null && data.length == 32 ? const _OtherKey() : null;
    case _oidDsa:
      final y = Der(data).readBigInt();
      if (y == null) return null;
      final p = params == null ? null : Der(params).read(Tag.sequence);
      final pp = p?.readBigInt(), q = p?.readBigInt(), g = p?.readBigInt();
      if (pp == null || q == null || g == null) return null;
      if (y.sign <= 0 || pp.sign <= 0 || q.sign <= 0 || g.sign <= 0) return null;
      return const _OtherKey();
  }
  final size = _mldsa[oid];
  if (size != null) return params == null && data.length == size ? const _OtherKey() : null;
  return null;
}

/// An uncompressed point: 0x04, then x and y reduced modulo p, on the
/// curve.
EcKey? _parseUncompressedPoint(String curve, Uint8List data) {
  final d = ecDomain(curve);
  final p = (d.curve as fp.ECCurve).q!;
  final size = (p.bitLength + 7) ~/ 8;
  if (data.length != 1 + 2 * size || data[0] != 4) return null;
  final x = Der.decodeUnsigned(data.sublist(1, 1 + size));
  final y = Der.decodeUnsigned(data.sublist(1 + size));
  if (x >= p || y >= p) return null;
  final a = d.curve.a!.toBigInteger()!, b = d.curve.b!.toBigInteger()!;
  if ((y * y - (x * x * x + a * x + b)) % p != BigInt.zero) return null;
  return EcKey(curve, x, y);
}

/// Go's `processExtensions`: false if a known extension is malformed.
bool _processExtensions(CmsCertificate out, List<(String, bool, Uint8List)> extensions) {
  for (final (oid, critical, value) in extensions) {
    final v = Der(value);
    switch (oid) {
      case '2.5.29.15':
        final bits = v.readBitString();
        if (bits == null) return false;
        var usage = 0;
        for (var i = 0; i < 9; i++) {
          if (bits.at(i) != 0) usage |= 1 << i;
        }
        out._keyUsage = usage;
      case '2.5.29.19':
        final seq = v.read(Tag.sequence);
        if (seq == null) return false;
        var isCA = false;
        if (seq.peek(Tag.boolean)) {
          final b = seq.readBoolean();
          if (b == null) return false;
          isCA = b;
        }
        var maxPathLen = -1;
        if (seq.peek(Tag.integer)) {
          final n = seq.readUintAsInt();
          if (n == null) return false;
          maxPathLen = n;
        }
        out._isCA = isCA;
        out._maxPathLen = maxPathLen;
        out._basicConstraintsValid = true;
        out._maxPathLenZero = maxPathLen == 0;
      case '2.5.29.17':
        if (!_parseSan(v)) return false;
      case '2.5.29.30':
        if (!_parseNameConstraints(value)) return false;
      case '2.5.29.31':
        final seq = v.read(Tag.sequence);
        if (seq == null) return false;
        while (!seq.isEmpty) {
          final dp = seq.read(Tag.sequence);
          if (dp == null) return false;
          if (!dp.peek(Tag.context(0))) continue;
          final name = dp.read(Tag.context(0))?.read(Tag.context(0));
          if (name == null) return false;
          while (!name.isEmpty) {
            if (!name.peek(Tag.contextPrimitive(6))) break;
            if (name.read(Tag.contextPrimitive(6)) == null) return false;
          }
        }
      case '2.5.29.35':
        if (critical) return false;
        final akid = v.read(Tag.sequence);
        if (akid == null) return false;
        if (akid.peek(Tag.contextPrimitive(0)) && akid.read(Tag.contextPrimitive(0)) == null) return false;
      case '2.5.29.36':
        final seq = v.read(Tag.sequence);
        if (seq == null) return false;
        if (seq.peek(Tag.contextPrimitive(0)) && seq.readInt64(tag: Tag.contextPrimitive(0)) == null) return false;
        if (seq.peek(Tag.contextPrimitive(1)) && seq.readInt64(tag: Tag.contextPrimitive(1)) == null) return false;
      case '2.5.29.37':
        final seq = v.read(Tag.sequence);
        if (seq == null) return false;
        while (!seq.isEmpty) {
          final eku = seq.readOid();
          if (eku == null) return false;
          out._extKeyUsage.add(eku);
        }
      case '2.5.29.14':
        if (critical || v.read(Tag.octetString) == null) return false;
      case '2.5.29.32':
        final seq = v.read(Tag.sequence);
        if (seq == null) return false;
        final seen = <String>{};
        while (!seq.isEmpty) {
          final cp = seq.read(Tag.sequence);
          final o = cp?.read(Tag.oid);
          if (o == null) return false;
          final key = o.rest.join(',');
          if (!seen.add(key) || !_validOidDer(o.rest)) return false;
        }
      case '2.5.29.33':
        final seq = v.read(Tag.sequence);
        if (seq == null) return false;
        while (!seq.isEmpty) {
          final s = seq.read(Tag.sequence);
          if (s == null || s.read(Tag.oid) == null || s.read(Tag.oid) == null) return false;
        }
      case '2.5.29.54':
        if (v.readInt64() == null) return false;
      case '1.3.6.1.5.5.7.1.1': // authority information access
        if (critical) return false;
        final seq = v.read(Tag.sequence);
        if (seq == null) return false;
        while (!seq.isEmpty) {
          final aia = seq.read(Tag.sequence);
          if (aia == null || aia.readOid() == null) return false;
          if (!aia.peek(Tag.contextPrimitive(6))) continue;
          if (aia.read(Tag.contextPrimitive(6)) == null) return false;
        }
    }
  }
  return true;
}

/// Go's `newOIDFromDER`: not empty, minimal, the last octet ends a number.
bool _validOidDer(Uint8List der) {
  if (der.isEmpty || der.last & 0x80 != 0) return false;
  var start = 0;
  for (var i = 0; i < der.length; i++) {
    if (i == start && der[i] == 0x80) return false;
    if (der[i] & 0x80 == 0) start = i + 1;
  }
  return true;
}

bool _ia5(Uint8List v) => v.every((b) => b < 0x80);

/// Go's `parseSANExtension`, with a simpler check of URIs than Go's
/// `url.Parse`.
bool _parseSan(Der der) {
  final seq = der.read(Tag.sequence);
  if (seq == null) return false;
  while (!seq.isEmpty) {
    final san = seq.readAny();
    if (san == null) return false;
    final data = san.$2.rest;
    switch (san.$1 ^ 0x80) {
      case 1 || 2: // rfc822Name, dNSName
        if (!_ia5(data)) return false;
      case 6: // uniformResourceIdentifier
        if (!_ia5(data)) return false;
        final uri = Uri.tryParse(String.fromCharCodes(data));
        if (uri == null) return false;
        if (uri.host.isNotEmpty && !_domainNameValid(uri.host, false)) return false;
      case 7: // iPAddress
        if (data.length == 16) {
          final mapped = data.sublist(0, 10).every((b) => b == 0) && data[10] == 0xff && data[11] == 0xff;
          if (mapped) return false;
        } else if (data.length != 4) {
          return false;
        }
    }
  }
  return true;
}

bool _domainNameValid(String s, bool constraint) {
  if (s.isEmpty) return true;
  if (s.endsWith('.')) return false;
  if (constraint && s.startsWith('.')) s = s.substring(1);
  var lastDot = -1;
  for (var i = 0; i <= s.length; i++) {
    if (i < s.length && (s.codeUnitAt(i) < 33 || s.codeUnitAt(i) > 126)) return false;
    if (i == s.length || s[i] == '.') {
      var labelLen = i;
      if (lastDot >= 0) labelLen -= lastDot + 1;
      if (labelLen == 0) return false;
      lastDot = i;
    }
  }
  return true;
}

/// Go's `parseNameConstraintsExtension`, with a simpler check of mailbox
/// constraints than Go's `parseRFC2821Mailbox`.
bool _parseNameConstraints(Uint8List value) {
  final outer = Der(value);
  final top = outer.read(Tag.sequence);
  if (top == null || !outer.isEmpty) return false;
  Der? permitted, excluded;
  if (top.peek(Tag.context(0))) {
    permitted = top.read(Tag.context(0));
    if (permitted == null) return false;
  }
  if (top.peek(Tag.context(1))) {
    excluded = top.read(Tag.context(1));
    if (excluded == null) return false;
  }
  if (!top.isEmpty) return false;
  if ((permitted == null && excluded == null) || ((permitted?.length ?? 0) == 0 && (excluded?.length ?? 0) == 0)) {
    return false;
  }
  bool values(Der? subtrees) {
    if (subtrees == null) return true;
    while (!subtrees.isEmpty) {
      final seq = subtrees.read(Tag.sequence);
      final v = seq?.readAny();
      if (v == null) return false;
      final data = v.$2.rest;
      final text = String.fromCharCodes(data);
      switch (v.$1) {
        case 0x82: // dNSName
          if (!_ia5(data) || !_domainNameValid(text, true)) return false;
        case 0x87: // iPAddress
          if (data.length != 8 && data.length != 32) return false;
          final half = data.length ~/ 2;
          if (!_validIpMask(data.sublist(half))) return false;
          if (half == 16) {
            final mapped = data.sublist(0, 10).every((b) => b == 0) && data[10] == 0xff && data[11] == 0xff;
            if (mapped) return false;
          }
        case 0x81: // rfc822Name
          if (!_ia5(data)) return false;
          if (text.contains('@')) {
            final at = text.lastIndexOf('@');
            if (at == 0 || !_domainNameValid(text.substring(at + 1), false)) return false;
          } else if (!_domainNameValid(text, true)) {
            return false;
          }
        case 0x86: // uniformResourceIdentifier
          if (!_ia5(data) || _looksLikeIp(text) || !_domainNameValid(text, true)) return false;
      }
    }
    return true;
  }

  return values(permitted) && values(excluded);
}

bool _looksLikeIp(String s) =>
    RegExp(r'^(\d{1,3})(\.\d{1,3}){3}$').hasMatch(s) || (s.contains(':') && !s.contains('.'));

bool _validIpMask(List<int> mask) {
  var seenZero = false;
  for (final b in mask) {
    if (seenZero) {
      if (b != 0) return false;
      continue;
    }
    switch (b) {
      case 0x00 || 0x80 || 0xc0 || 0xe0 || 0xf0 || 0xf8 || 0xfc || 0xfe:
        seenZero = true;
      case 0xff:
        break;
      default:
        return false;
    }
  }
  return true;
}
