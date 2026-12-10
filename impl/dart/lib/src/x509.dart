// X.509 certificates for CMS signatures (README 2.10, "The certificate
// profile"): read by the library's own rules, not by those of an X.509
// library, in two steps. A certificate that does not decode makes a
// signature CORRUPT; one that decodes but is outside the profile makes it
// UNSUPPORTED_VERSION. Only what the profile names is read: the values of
// other extensions (subject alternative names, policies, name constraints,
// key identifiers, access information) are not. Also the signature checks a
// certification path needs.
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:pointycastle/ecc/ecc_fp.dart' as fp;
import 'package:pointycastle/export.dart' as pc;

import 'der.dart';

/// An X.509 certificate that decodes by the rules of the certificate profile
/// (README 2.10); [inProfile] tells whether it is also in the profile.
final class CmsCertificate {
  CmsCertificate._(this.der);

  /// Decodes the DER of a certificate; a [FormatException] if it does not
  /// decode. A certificate outside the profile decodes: see [inProfile].
  factory CmsCertificate.parse(Uint8List der) {
    final c = _parse(Uint8List.fromList(der));
    if (c == null) throw const FormatException('Not an X.509 certificate');
    return c;
  }

  /// Decodes the DER of a certificate, or returns null.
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

  /// Whether the certificate is in the profile of README 2.10. Every
  /// certificate of a SignedData must be; of a trust anchor only the subject
  /// and the key count, and an anchor whose key is outside the profile issues
  /// nothing.
  bool get inProfile => _inProfile;
  bool _inProfile = false;

  /// The subject's common name (the last one), or null; for display only,
  /// read as well as it goes.
  String? get commonName => _commonName;
  String? _commonName;

  _CertSignature? _sigAlg;
  late final Uint8List _signature;
  Object? _publicKey; // RsaKey or EcKey in the profile, else null
  final List<(String, bool)> _extensions = []; // the OID's DER as a key, critical
  int _keyUsage = 0;
  final List<String> _extKeyUsage = [];
  bool _basicConstraints = false;
  bool _isCA = false;
  int? _pathLen;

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
  /// The key if it is in the profile (RsaKey or EcKey), else null.
  Object? get publicKey => _publicKey;
  bool get hasKeyUsage => _extensions.any((e) => e.$1 == _oidKeyUsage);
  bool get unknownCritical => _extensions.any((e) => e.$2 && !_knownCritical.contains(e.$1));
  int get keyUsage => _keyUsage;
  bool get timeStamping => _extKeyUsage.contains(_oidTimeStamping);
  bool get basicConstraintsValid => _basicConstraints;
  bool get isCA => _isCA;

  /// The pathLenConstraint, or null without one.
  int? get pathLen => _pathLen;

  /// Whether the certificate's signature is one of the profile: ECDSA or
  /// RSA (PKCS #1 v1.5 or PSS) with SHA-256, SHA-384 or SHA-512.
  bool get signatureInProfile => _sigAlg != null;

  /// Whether [issuer]'s key verifies this certificate's signature; false if
  /// [issuer]'s key is outside the profile.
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

/// Key usage bits, bit i of the BIT STRING as 1 << i.
const keyUsageDigitalSignature = 1 << 0;
const keyUsageContentCommitment = 1 << 1;
const keyUsageCertSign = 1 << 5;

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

/// RSASSA-PSS-params as the profile allows them (RFC 4055): the hash
/// (SHA-256, SHA-384 or SHA-512, parameters NULL or absent), MGF1 with the
/// same hash, a salt as long as the hash, the trailer field 1 or absent,
/// nothing else. The hash, or null.
CmsHash? pssHash(Uint8List params) {
  final input = Der(params);
  final seq = input.read(Tag.sequence);
  if (seq == null || !input.isEmpty) return null;
  CmsHash? plain(Der d) {
    final a = d.read(Tag.sequence);
    final oid = a?.readOid();
    if (a == null || oid == null) return null;
    if (!a.isEmpty && (!sameBytes(a.rest, derNull))) return null;
    return CmsHash.fromOid(oid);
  }

  var e = seq.read(Tag.context(0));
  final h = e == null ? null : plain(e);
  if (h == null || !e!.isEmpty) return null;
  e = seq.read(Tag.context(1));
  final mgf = e?.read(Tag.sequence);
  if (mgf == null || !e!.isEmpty || mgf.readOid() != oidMgf1) return null;
  if (plain(mgf) != h || !mgf.isEmpty) return null;
  e = seq.read(Tag.context(2));
  final salt = e?.readInt64();
  if (salt == null || !e!.isEmpty || salt != h.size) return null;
  if (seq.peek(Tag.context(3))) {
    e = seq.read(Tag.context(3));
    final trailer = e?.readInt64();
    if (trailer == null || !e!.isEmpty || trailer != 1) return null;
  }
  return seq.isEmpty ? h : null;
}

/// An RSA public key.
final class RsaKey {
  RsaKey(this.n, this.e);
  final BigInt n;
  final BigInt e;
  int get size => (n.bitLength + 7) ~/ 8;
}

/// An ECDSA public key; [curve] is `P-256` or `P-384`.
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

pc.ECDomainParameters ecDomain(String curve) => curve == 'P-256' ? pc.ECCurve_secp256r1() : pc.ECCurve_secp384r1();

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
// Object identifiers, compared as their DER: the contents as a string key

String _k(String dotted) => String.fromCharCodes(derOid(dotted).sublist(2));
final _oidKeyUsage = _k('2.5.29.15');
final _oidBasicConstraints = _k('2.5.29.19');
final _oidExtKeyUsage = _k('2.5.29.37');
final _oidTimeStamping = _k('1.3.6.1.5.5.7.3.8');
final _oidCommonName = _k('2.5.4.3');
final _oidEcPublicKey = _k('1.2.840.10045.2.1');
final _oidRsaKey = _k(oidRsa);
final _oidRsaPssKey = _k(oidRsaPss);
final _curves = {_k('1.2.840.10045.3.1.7'): 'P-256', _k('1.3.132.0.34'): 'P-384'};

/// The certificate signature algorithms of the profile but RSASSA-PSS.
final _certSignatures = {
  for (final h in CmsHash.values) ...{
    _k(ecdsaOids[h]!): _CertSignature(SigKind.ecdsa, h),
    _k(rsaOids[h]!): _CertSignature(SigKind.pkcs1, h),
  },
};

/// The extensions a certificate may mark critical: key usage, subject
/// alternative name, basic constraints, certificate policies, extended key
/// usage.
final _knownCritical = {
  for (final o in ['2.5.29.15', '2.5.29.17', '2.5.29.19', '2.5.29.32', '2.5.29.37']) _k(o),
};

/// An OBJECT IDENTIFIER: at least one octet, the last below 0x80, no
/// subidentifier starting with 0x80. Its contents as a key, or null.
String? _readOid(Der d) {
  final c = d.read(Tag.oid);
  if (c == null) return null;
  final b = c.rest;
  if (b.isEmpty || b.last >= 0x80) return null;
  for (var i = 0; i < b.length; i++) {
    if (b[i] == 0x80 && (i == 0 || b[i - 1] < 0x80)) return null;
  }
  return String.fromCharCodes(b);
}

/// An AlgorithmIdentifier: the OID and at most one element of parameters
/// (its TLV, null if absent).
(String, Uint8List?)? _readAlgorithm(Der d) {
  final seq = d.read(Tag.sequence);
  final oid = seq == null ? null : _readOid(seq);
  if (oid == null) return null;
  if (seq!.isEmpty) return (oid, null);
  final params = seq.readAnyElement();
  if (params == null || !seq.isEmpty) return null;
  return (oid, params.$2);
}

// ---------------------------------------------------------------------------
// Decoding, then the profile

CmsCertificate? _parse(Uint8List der) {
  // Certificate: tbsCertificate, signatureAlgorithm, signatureValue
  final input = Der(der);
  final c = input.read(Tag.sequence);
  if (c == null || !input.isEmpty) return null;
  final cert = CmsCertificate._(der);
  final tbsRaw = c.readElement(Tag.sequence);
  final outerAlg = c.readElement(Tag.sequence);
  if (tbsRaw == null || outerAlg == null || _readAlgorithm(Der(outerAlg)) == null) return null;
  final signature = c.readBitString();
  if (signature == null || !c.isEmpty) return null;
  cert
    ..tbs = tbsRaw
    .._signature = signature.bytes;

  final t = Der(tbsRaw).read(Tag.sequence)!;
  BigInt? version;
  if (t.peek(Tag.context(0))) {
    final v = t.read(Tag.context(0));
    version = v?.readBigInt();
    if (version == null || !v!.isEmpty) return null;
  }
  final serialRaw = t.readElement(Tag.integer);
  final serial = serialRaw == null ? null : Der(serialRaw).readBigInt();
  if (serial == null) return null;
  final serialOctets = Der(serialRaw!).read(Tag.integer)!.length;
  cert.serialNumber = serial;
  final sigRaw = t.readElement(Tag.sequence);
  final sigAlg = sigRaw == null ? null : _readAlgorithm(Der(sigRaw));
  if (sigAlg == null) return null;

  final issuer = t.readElement(Tag.sequence);
  if (issuer == null || _readName(issuer) == null) return null;
  cert.rawIssuer = issuer;
  final validity = t.read(Tag.sequence);
  final notBefore = validity == null ? null : _readTime(validity);
  final notAfter = notBefore == null ? null : _readTime(validity!);
  if (notAfter == null || !validity!.isEmpty) return null;
  cert
    ..notBefore = DateTime.fromMillisecondsSinceEpoch(notBefore!, isUtc: true)
    ..notAfter = DateTime.fromMillisecondsSinceEpoch(notAfter, isUtc: true);
  final subject = t.readElement(Tag.sequence);
  final cn = subject == null ? null : _readName(subject);
  if (cn == null) return null;
  cert
    ..rawSubject = subject!
    .._commonName = cn.isEmpty ? null : cn;

  final spki = t.read(Tag.sequence);
  final keyAlg = spki == null ? null : _readAlgorithm(spki);
  final keyBits = keyAlg == null ? null : spki!.readBitString();
  if (keyBits == null || !spki!.isEmpty) return null;

  var uniqueIds = false;
  for (final tag in [Tag.contextPrimitive(1), Tag.contextPrimitive(2)]) {
    if (!t.peek(tag)) continue;
    if (!t.skip(tag)) return null;
    uniqueIds = true;
  }
  final extensions = <(String, bool, Uint8List)>[];
  if (t.peek(Tag.context(3))) {
    final x = t.read(Tag.context(3));
    final list = x?.read(Tag.sequence);
    if (list == null || !x!.isEmpty || list.isEmpty) return null;
    while (!list.isEmpty) {
      final e = list.read(Tag.sequence);
      final oid = e == null ? null : _readOid(e);
      if (oid == null) return null;
      var critical = false;
      if (e!.peek(Tag.boolean)) {
        final b = e.readBoolean();
        if (b == null) return null;
        critical = b;
      }
      final value = e.read(Tag.octetString);
      if (value == null || !e.isEmpty) return null;
      extensions.add((oid, critical, value.rest));
    }
  }
  if (!t.isEmpty) return null;

  // It decodes; now the profile.
  cert
    .._sigAlg = _certSignature(sigAlg)
    .._publicKey = keyBits.bitLength % 8 == 0 ? _readKey(keyAlg!, keyBits.bytes) : null;
  final extensionsOk = _readExtensions(cert, extensions);
  cert._inProfile =
      version == BigInt.two &&
      serial.sign > 0 &&
      serialOctets <= 20 &&
      cert._sigAlg != null &&
      sameBytes(sigRaw!, outerAlg) &&
      signature.bitLength % 8 == 0 &&
      cert._publicKey != null &&
      !uniqueIds &&
      extensionsOk;
  return cert;
}

/// A Name: a SEQUENCE OF SET OF SEQUENCE of an OID and one element, whose
/// values are not interpreted. The last common name for display ('' without
/// one), or null if the Name does not decode.
String? _readName(Uint8List raw) {
  final seq = Der(raw).read(Tag.sequence);
  if (seq == null) return null;
  var cn = '';
  while (!seq.isEmpty) {
    final set = seq.read(Tag.set);
    if (set == null) return null;
    while (!set.isEmpty) {
      final atv = set.read(Tag.sequence);
      final type = atv == null ? null : _readOid(atv);
      final value = type == null ? null : atv!.readAny();
      if (value == null || !atv!.isEmpty) return null;
      if (type == _oidCommonName) cn = _display(value.$1, value.$2.rest) ?? cn;
    }
  }
  return cn;
}

/// A directory string as text, best effort; never decides anything.
String? _display(int tag, Uint8List v) => switch (tag) {
  Tag.utf8String => utf8.decode(v, allowMalformed: true),
  Tag.printableString || Tag.ia5String || Tag.t61String || Tag.numericString => latin1.decode(v),
  Tag.bmpString => String.fromCharCodes([for (var i = 0; i + 1 < v.length; i += 2) (v[i] << 8) | v[i + 1]]),
  _ => null,
};

/// A UTCTime `YYMMDDHHMMSSZ` (`YY` below 50 is 20YY, else 19YY) or a
/// GeneralizedTime `YYYYMMDDHHMMSSZ`, a real date and time of day, in
/// milliseconds since 1970; null otherwise.
int? _readTime(Der d) {
  final e = d.readAny();
  if (e == null) return null;
  final s = e.$2.rest;
  final yearDigits = switch (e.$1) {
    Tag.utcTime => 2,
    Tag.generalizedTime => 4,
    _ => 0,
  };
  if (yearDigits == 0 || s.length != yearDigits + 11 || s.last != 0x5a) return null;
  for (var i = 0; i < s.length - 1; i++) {
    if (s[i] < 0x30 || s[i] > 0x39) return null;
  }
  int num(int from, int n) {
    var v = 0;
    for (var i = from; i < from + n; i++) {
      v = v * 10 + s[i] - 0x30;
    }
    return v;
  }

  var year = num(0, yearDigits);
  if (yearDigits == 2) year += year < 50 ? 2000 : 1900;
  final i = yearDigits;
  final month = num(i, 2), day = num(i + 2, 2), hour = num(i + 4, 2), minute = num(i + 6, 2), second = num(i + 8, 2);
  if (month < 1 || month > 12 || day < 1 || day > _daysInMonth(year, month)) return null;
  if (hour > 23 || minute > 59 || second > 59) return null;
  return ((_daysFromCivil(year, month, day) * 24 + hour) * 60 + minute) * 60000 + second * 1000;
}

int _daysInMonth(int y, int m) {
  if (m == 2) return y % 4 == 0 && (y % 100 != 0 || y % 400 == 0) ? 29 : 28;
  return const [31, 0, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][m - 1];
}

/// Days since 1970-01-01 in the proleptic Gregorian calendar (H. Hinnant's
/// days_from_civil).
int _daysFromCivil(int y, int m, int d) {
  y -= m <= 2 ? 1 : 0;
  final era = (y >= 0 ? y : y - 399) ~/ 400;
  final yoe = y - era * 400;
  final doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) ~/ 5 + d - 1;
  final doe = yoe * 365 + yoe ~/ 4 - yoe ~/ 100 + doy;
  return era * 146097 + doe - 719468;
}

/// The certificate signature algorithm if it is in the profile.
_CertSignature? _certSignature((String, Uint8List?) a) {
  final (oid, params) = a;
  final s = _certSignatures[oid];
  if (s != null) {
    final ok = s.kind == SigKind.ecdsa ? params == null : params == null || sameBytes(params, derNull);
    return ok ? s : null;
  }
  if (oid != _oidRsaPssKey || params == null) return null;
  final h = pssHash(params);
  return h == null ? null : _CertSignature(SigKind.pss, h);
}

/// The key if it is in the profile: ECDSA on P-256 or P-384 with an
/// uncompressed point on the curve, or RSA with NULL parameters, an odd
/// modulus of 2,048 to 8,192 bits and an odd exponent from 3 to 2^31 - 1.
Object? _readKey((String, Uint8List?) alg, Uint8List data) {
  final (oid, params) = alg;
  if (oid == _oidEcPublicKey) {
    if (params == null) return null;
    final p = Der(params);
    final curve = _curves[_readOid(p)];
    return curve == null || !p.isEmpty ? null : _uncompressedPoint(curve, data);
  }
  if (oid != _oidRsaKey || params == null || !sameBytes(params, derNull)) return null;
  final input = Der(data);
  final seq = input.read(Tag.sequence);
  final n = seq?.readBigInt(), e = seq?.readBigInt();
  if (n == null || e == null || !seq!.isEmpty || !input.isEmpty) return null;
  if (n.isNegative || !n.isOdd || n.bitLength < 2048 || n.bitLength > 8192) return null;
  if (!e.isOdd || e < BigInt.from(3) || e > BigInt.from(0x7fffffff)) return null;
  return RsaKey(n, e);
}

/// 0x04, then x and y below p, on the curve.
EcKey? _uncompressedPoint(String curve, Uint8List data) {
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

/// Records the extensions and reads the values of key usage, basic
/// constraints and extended key usage; false if one is outside the profile
/// or an extension is there twice. Other values are not read.
bool _readExtensions(CmsCertificate cert, List<(String, bool, Uint8List)> extensions) {
  bool keyUsage(Der v) {
    final bits = v.readBitString();
    if (bits == null || !v.isEmpty) return false;
    var usage = 0;
    for (var i = 0; i < 9; i++) {
      if (bits.at(i) != 0) usage |= 1 << i;
    }
    cert._keyUsage = usage;
    return true;
  }

  bool basicConstraints(Der v) {
    final seq = v.read(Tag.sequence);
    if (seq == null || !v.isEmpty) return false;
    var isCA = false;
    if (seq.peek(Tag.boolean)) {
      final b = seq.readBoolean();
      if (b == null) return false;
      isCA = b;
    }
    int? pathLen;
    if (seq.peek(Tag.integer)) {
      final n = seq.readBigInt();
      if (n == null || n.isNegative || n > BigInt.from(0x7fffffff)) return false;
      pathLen = n.toInt();
    }
    if (!seq.isEmpty) return false;
    cert
      .._basicConstraints = true
      .._isCA = isCA
      .._pathLen = pathLen;
    return true;
  }

  bool extKeyUsage(Der v) {
    final seq = v.read(Tag.sequence);
    if (seq == null || seq.isEmpty || !v.isEmpty) return false;
    while (!seq.isEmpty) {
      final usage = _readOid(seq);
      if (usage == null) return false;
      cert._extKeyUsage.add(usage);
    }
    return true;
  }

  var ok = true;
  final seen = <String>{};
  for (final (oid, critical, value) in extensions) {
    if (!seen.add(oid)) ok = false;
    cert._extensions.add((oid, critical));
    final v = Der(value);
    if (oid == _oidKeyUsage && !keyUsage(v) ||
        oid == _oidBasicConstraints && !basicConstraints(v) ||
        oid == _oidExtKeyUsage && !extKeyUsage(v)) {
      ok = false;
    }
  }
  return ok;
}
