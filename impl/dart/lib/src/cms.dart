// CMS signatures (README 2.10): building a detached SignedData with an
// external signer, and verifying one against trust anchors and a time the
// caller gives. A port of the Go implementation (impl/go/cms.go), rule by
// rule: the DER is read strictly (der.dart), certificates as Go's
// crypto/x509 reads them (x509.dart).
import 'dart:async';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:pointycastle/export.dart' as pc;

import 'der.dart';
import 'errors.dart';
import 'signature.dart';
import 'x509.dart';

export 'x509.dart' show CmsCertificate, CmsHash;

/// Limits of a CMS signature (README 2.10 and R13).
const maxCmsBytes = 65536; // the DER of the SignedData, timestamp included
const maxCmsCerts = 8; // certificates in a SignedData, and in its timestamp token
const maxChainCerts = 6; // a certification path, signer and anchor included
const _minRsaBits = 2048;
const _maxRsaBits = 8192;

/// A signature algorithm of the CMS profile (README 2.10): the scheme and
/// the hash, which is also the digest algorithm.
enum CmsAlgorithm {
  ecdsaSha256('ecdsa-sha256', SigKind.ecdsa, CmsHash.sha256),
  ecdsaSha384('ecdsa-sha384', SigKind.ecdsa, CmsHash.sha384),
  ecdsaSha512('ecdsa-sha512', SigKind.ecdsa, CmsHash.sha512),
  rsaPkcs1Sha256('rsa-pkcs1-sha256', SigKind.pkcs1, CmsHash.sha256),
  rsaPkcs1Sha384('rsa-pkcs1-sha384', SigKind.pkcs1, CmsHash.sha384),
  rsaPkcs1Sha512('rsa-pkcs1-sha512', SigKind.pkcs1, CmsHash.sha512),
  rsaPssSha256('rsa-pss-sha256', SigKind.pss, CmsHash.sha256),
  rsaPssSha384('rsa-pss-sha384', SigKind.pss, CmsHash.sha384),
  rsaPssSha512('rsa-pss-sha512', SigKind.pss, CmsHash.sha512);

  const CmsAlgorithm(this.value, this._kind, this.hash);

  /// The name the specification and the conformance tests use, e.g.
  /// `ecdsa-sha256`.
  final String value;
  final SigKind _kind;
  final CmsHash hash;

  /// The algorithm named [value], or null.
  static CmsAlgorithm? fromValue(String value) {
    for (final a in values) {
      if (a.value == value) return a;
    }
    return null;
  }
}

/// An external signer: a smart card, an HSM or a remote signing service. The
/// library builds the SignedData and asks it for one signature.
abstract interface class CmsSigner {
  /// The signer's certificate first, then the intermediates to include (the
  /// root may be left out): at most 8, each once.
  List<CmsCertificate> get certificates;

  /// The signature algorithm; it must fit the key of the signer's
  /// certificate.
  CmsAlgorithm get algorithm;

  /// The signature over [signedAttributes], the DER of the signed attributes
  /// (a SET OF), as the algorithm defines it: the signer hashes them. ECDSA
  /// signatures are DER (Ecdsa-Sig-Value). It runs outside any transaction
  /// of the file (the checks of signing run before it and again after it).
  FutureOr<Uint8List> signCms(Uint8List signedAttributes);
}

/// Asks a timestamp authority for an RFC 3161 timestamp token over
/// [imprint], the hash of the signature value with [hash].
typedef CmsTimestamper = FutureOr<Uint8List> Function(Uint8List imprint, CmsHash hash);

/// The optional parts of a CMS signature.
final class CmsSignOptions {
  const CmsSignOptions({this.signingTime, this.timestamp, this.tsaAnchors = const [], this.time});

  /// If not null, becomes the signing-time attribute (whole seconds): what
  /// the signer claims, not a timestamp. The library adds none of its own.
  final DateTime? signingTime;

  /// If not null, makes a CAdES-T signature: it gets the message imprint and
  /// returns an RFC 3161 timestamp token over it, e.g. from a TSA the app
  /// asks over the network. The library checks the token as `verify` would
  /// (`INVALID_TIMESTAMP` if it is bad) and stores it as the one unsigned
  /// attribute. What it throws fails the signing.
  final CmsTimestamper? timestamp;

  /// If not empty, the anchors the TSA's certificate must have a path to,
  /// valid at [time] (needed with them).
  final List<CmsCertificate> tsaAnchors;
  final DateTime? time;
}

/// What verifying a CMS signature needs from the caller; Ed25519 ignores it.
final class AmqhoraVerifyOptions {
  const AmqhoraVerifyOptions({this.anchors = const [], this.time});

  /// The trust anchors: of each only the subject and the public key count,
  /// not its validity or extensions.
  final List<CmsCertificate> anchors;

  /// When the certificates must be valid, unless the signature has an RFC
  /// 3161 timestamp; needed with [anchors]. The library has no clock of its
  /// own for this.
  final DateTime? time;
}

/// What `verifyWith` finds. Besides [status], the fields are set for CMS
/// signatures only, as far as verifying got.
final class AmqhoraVerification {
  AmqhoraVerification(this.status);

  SignatureStatus status;

  /// The signer's certificate; [chain] the certification path from it to an
  /// anchor (signer first, anchor last), or as far as it was built.
  /// Revocation (OCSP, CRL) is the caller's to check with these.
  CmsCertificate? signer;
  List<CmsCertificate> chain = const [];

  /// The signing-time attribute: what the signer claims, not used for
  /// validation.
  DateTime? signingTime;

  /// The genTime of the RFC 3161 timestamp; [tsaChain] the path of the
  /// timestamp authority's certificate.
  DateTime? timestamp;
  List<CmsCertificate> tsaChain = const [];

  /// The time the signer's path was validated at: [timestamp] if there is
  /// one, else the time of the options.
  DateTime? validatedAt;

  @override
  String toString() => 'AmqhoraVerification(${status.value})';
}

// ---------------------------------------------------------------------------
// The in-memory signer

/// A private key in memory: ECDSA on P-256 or P-384, or RSA.
final class CmsPrivateKey {
  CmsPrivateKey._ec(this._ec) : _rsa = null;
  CmsPrivateKey._rsa(this._rsa) : _ec = null;

  /// Reads a PKCS #8 PrivateKeyInfo (DER); a [FormatException] if it is not
  /// an ECDSA key on P-256 or P-384 or an RSA key.
  factory CmsPrivateKey.fromPkcs8(Uint8List der) {
    final info = Der(der).read(Tag.sequence);
    final version = info?.readInt64();
    final alg = info?.read(Tag.sequence);
    final oid = alg?.readOid();
    final key = info?.read(Tag.octetString);
    if (version == null || oid == null || key == null) throw const FormatException('Not a PKCS #8 private key');
    if (oid == '1.2.840.10045.2.1') {
      final curve = switch (alg!.readOid()) {
        '1.2.840.10045.3.1.7' => 'P-256',
        '1.3.132.0.34' => 'P-384',
        _ => throw const FormatException('The ECDSA key is not on P-256 or P-384'),
      };
      final ecKey = Der(key.rest).read(Tag.sequence);
      final d = ecKey?.readInt64() == 1 ? ecKey?.read(Tag.octetString) : null;
      if (d == null) throw const FormatException('Not an ECDSA private key');
      final domain = ecDomain(curve);
      final scalar = Der.decodeUnsigned(d.rest);
      final q = (domain.G * scalar)!;
      return CmsPrivateKey._ec((
        EcKey(curve, q.x!.toBigInteger()!, q.y!.toBigInteger()!),
        pc.ECPrivateKey(scalar, domain),
      ));
    }
    if (oid == oidRsa) {
      final k = Der(key.rest).read(Tag.sequence);
      final v = k?.readInt64();
      final values = [for (var i = 0; i < 8; i++) k?.readBigInt()];
      if (v == null || values.any((x) => x == null)) throw const FormatException('Not an RSA private key');
      final [n, e, d, p, q, dp, dq, qinv] = values.cast<BigInt>();
      return CmsPrivateKey._rsa((RsaKey(n, e), d, p, q, dp, dq, qinv));
    }
    throw const FormatException('The private key is not ECDSA or RSA');
  }

  final (EcKey, pc.ECPrivateKey)? _ec;
  final (RsaKey, BigInt, BigInt, BigInt, BigInt, BigInt, BigInt)? _rsa;
}

/// A [CmsSigner] with the private key in memory, for tests and simple use:
/// ECDSA P-256 with SHA-256, P-384 with SHA-384, or RSA-PSS with SHA-256 (a
/// salt as long as the hash).
final class CmsKeySigner implements CmsSigner {
  /// [chain] is the key's certificate first, then the intermediates; an
  /// [ArgumentError] if the first is not the key's.
  CmsKeySigner(this._key, List<CmsCertificate> chain) : certificates = List.unmodifiable(chain) {
    if (chain.isEmpty) throw ArgumentError.value(chain, 'chain', 'A CMS signer needs its certificate');
    final ec = _key._ec, rsa = _key._rsa;
    final pub = chain.first.publicKey;
    final same = switch (pub) {
      final EcKey k when ec != null => k.curve == ec.$1.curve && k.x == ec.$1.x && k.y == ec.$1.y,
      final RsaKey k when rsa != null => k.n == rsa.$1.n && k.e == rsa.$1.e,
      _ => false,
    };
    if (!same) throw ArgumentError.value(chain, 'chain', 'The first certificate is not the key\'s');
    algorithm = ec == null
        ? CmsAlgorithm.rsaPssSha256
        : ec.$1.curve == 'P-256'
        ? CmsAlgorithm.ecdsaSha256
        : CmsAlgorithm.ecdsaSha384;
  }

  final CmsPrivateKey _key;
  @override
  final List<CmsCertificate> certificates;
  @override
  late final CmsAlgorithm algorithm;

  static final _random = Random.secure();

  @override
  Uint8List signCms(Uint8List signedAttributes) {
    final h = algorithm.hash;
    final digest = hashBytes(h, signedAttributes);
    final ec = _key._ec;
    if (ec != null) {
      final mac = h == CmsHash.sha256 ? pc.HMac(pc.SHA256Digest(), 64) : pc.HMac(pc.SHA384Digest(), 128);
      final signer =
          pc.ECDSASigner(null, mac) // RFC 6979: no random k
            ..init(true, pc.PrivateKeyParameter<pc.ECPrivateKey>(ec.$2));
      final sig = signer.generateSignature(digest) as pc.ECSignature;
      return derSeq([derInt(sig.r), derInt(sig.s)]);
    }
    final (pub, _, p, q, dp, dq, qinv) = _key._rsa!;
    final salt = Uint8List.fromList([for (var i = 0; i < h.size; i++) _random.nextInt(256)]);
    final em = _emsaPssEncode(h, digest, salt, pub.n.bitLength - 1);
    final m = Der.decodeUnsigned(em);
    // RSA with the Chinese remainder theorem
    final m1 = m.modPow(dp, p), m2 = m.modPow(dq, q);
    final s = m2 + ((qinv * (m1 - m2)) % p) * q;
    return unsignedBytes(s, length: pub.size);
  }
}

Uint8List _emsaPssEncode(CmsHash h, Uint8List digest, Uint8List salt, int emBits) {
  final emLen = (emBits + 7) ~/ 8;
  final hh = hashBytes(h, [...Uint8List(8), ...digest, ...salt]);
  final db = Uint8List(emLen - h.size - 1);
  db[db.length - salt.length - 1] = 1;
  db.setAll(db.length - salt.length, salt);
  final mask = mgf1(h, hh, db.length);
  for (var i = 0; i < db.length; i++) {
    db[i] ^= mask[i];
  }
  db[0] &= 0xff >> (8 * emLen - emBits);
  return Uint8List.fromList([...db, ...hh, 0xbc]);
}

// ---------------------------------------------------------------------------
// Building

/// Signs a payload; may wait for a signer or a timestamper.
typedef SignFunction = Future<Uint8List> Function(Uint8List payload);

/// Checks [signer] against the profile and returns what signs a payload
/// with it; an [ArgumentError] if it does not fit.
SignFunction cmsBuilder(CmsSigner signer, CmsSignOptions options) {
  final alg = signer.algorithm;
  final certs = List<CmsCertificate>.of(signer.certificates);
  if (certs.isEmpty || certs.length > maxCmsCerts) {
    throw ArgumentError('A CMS signer needs 1 to $maxCmsCerts certificates');
  }
  for (var i = 0; i < certs.length; i++) {
    for (var j = 0; j < i; j++) {
      if (sameBytes(certs[i].der, certs[j].der)) throw ArgumentError('A CMS certificate is there twice');
    }
  }
  if (!_keyFits(alg._kind, certs.first.publicKey)) {
    throw ArgumentError("${alg.value} does not fit the signer's key");
  }
  if (options.tsaAnchors.isNotEmpty && options.time == null) {
    throw ArgumentError('CmsSignOptions with TSA anchors needs a time');
  }
  final opts = CmsSignOptions(
    signingTime: options.signingTime,
    timestamp: options.timestamp,
    tsaAnchors: List.unmodifiable(options.tsaAnchors),
    time: options.time,
  );
  return (payload) => _buildCms(signer, alg, certs, payload, opts);
}

Uint8List _attribute(String oid, List<List<int>> values) => derSeq([derOid(oid), derSetOf(values)]);

Future<Uint8List> _buildCms(
  CmsSigner s,
  CmsAlgorithm alg,
  List<CmsCertificate> certs,
  Uint8List payload,
  CmsSignOptions opts,
) async {
  final leaf = certs.first;
  final attrs = [
    _attribute(_oidContentType, [derOid(_oidData)]),
    _attribute(_oidMessageDigest, [derOctets(hashBytes(alg.hash, payload))]),
    _attribute(_oidSigningCertV2, [
      derSeq([
        derSeq([
          derSeq([derOctets(hashBytes(CmsHash.sha256, leaf.der))]),
        ]),
      ]),
    ]),
  ];
  final signingTime = opts.signingTime;
  if (signingTime != null) {
    final ms = signingTime.millisecondsSinceEpoch;
    attrs.add(_attribute(_oidSigningTime, [derTime(DateTime.fromMillisecondsSinceEpoch(ms - ms % 1000, isUtc: true))]));
  }
  final signed = derSetOf(attrs);
  final raw = Uint8List.fromList(await s.signCms(signed));
  if (!_verifyRaw(leaf.publicKey, alg._kind, alg.hash, signed, raw)) {
    throw StateError("The CMS signer's signature does not verify with its certificate");
  }
  Uint8List? unsigned;
  final timestamper = opts.timestamp;
  if (timestamper != null) {
    final token = Uint8List.fromList(await timestamper(hashBytes(alg.hash, raw), alg.hash));
    _checkToken(token, raw, opts);
    unsigned = derTlv(0xa1, [
      _attribute(_oidTimeStampToken, [token]),
    ]);
  }
  final signerInfo = derSeq([
    derInt(BigInt.one),
    derSeq([leaf.rawIssuer, derInt(leaf.serialNumber)]),
    derSeq([derOid(alg.hash.oid)]),
    [0xa0, ...signed.sublist(1)],
    _sigAlgId(alg),
    derOctets(raw),
    ?unsigned,
  ]);
  final sd = derSeq([
    derInt(BigInt.one),
    derSetOf([
      derSeq([derOid(alg.hash.oid)]),
    ]),
    derSeq([derOid(_oidData)]),
    derTlv(0xa0, sortDer([for (final c in certs) c.der])),
    derSetOf([signerInfo]),
  ]);
  final der = derSeq([
    derOid(_oidSignedData),
    derTlv(0xa0, [sd]),
  ]);
  if (der.length > maxCmsBytes) {
    if (unsigned != null) {
      throw AmqhoraException(
        AmqhoraErrorCode.invalidTimestamp,
        'With the timestamp the SignedData would be longer than $maxCmsBytes bytes',
      );
    }
    throw StateError('The SignedData would be longer than $maxCmsBytes bytes');
  }
  return der;
}

/// Checks a timestamp token over the signature value [sig] as verify would:
/// it decodes, holds at most 8 certificates, is in the profile, verifies,
/// and, with TSA anchors, the TSA's path reaches one, keeps the rules and is
/// valid at the options' time.
void _checkToken(Uint8List token, Uint8List sig, CmsSignOptions opts) {
  Never bad(String why) => throw AmqhoraException(AmqhoraErrorCode.invalidTimestamp, 'The timestamp token $why');
  final sd = _decodeContentInfo(token, true);
  if (sd == null) bad('does not decode');
  if (sd.nCerts > maxCmsCerts) bad('has more than $maxCmsCerts certificates');
  final p = _checkProfile(sd, true);
  if (p == null) bad('is outside the profile');
  if (!p.verifies(sd.eContent!) || !sameBytes(sd.tst!.imprint, hashBytes(p.imprintHash!, sig))) {
    bad('does not verify');
  }
  if (opts.tsaAnchors.isNotEmpty) {
    final (path, ok) = _buildPath(opts.tsaAnchors, p.certs, p.leaf);
    if (!ok || !_pathAllowed(path, true) || _pathTimeStatus(path, opts.time!) != null) {
      bad('has no valid path to a TSA anchor');
    }
  }
}

/// The signatureAlgorithm of a SignerInfo: ECDSA without parameters (RFC
/// 5758), PKCS #1 v1.5 with NULL, PSS with its parameters spelled out (RFC
/// 4055).
Uint8List _sigAlgId(CmsAlgorithm a) {
  switch (a._kind) {
    case SigKind.ecdsa:
      return derSeq([derOid(ecdsaOids[a.hash]!)]);
    case SigKind.pkcs1:
      return derSeq([derOid(rsaOids[a.hash]!), derNull]);
    case SigKind.pss:
      final hash = derSeq([derOid(a.hash.oid), derNull]);
      final params = derSeq([
        derTlv(0xa0, [hash]),
        derTlv(0xa1, [
          derSeq([derOid(oidMgf1), hash]),
        ]),
        derTlv(0xa2, [derInt(BigInt.from(a.hash.size))]),
      ]);
      return derSeq([derOid(oidRsaPss), params]);
  }
}

// ---------------------------------------------------------------------------
// Object identifiers

const _oidData = '1.2.840.113549.1.7.1';
const _oidSignedData = '1.2.840.113549.1.7.2';
const _oidContentType = '1.2.840.113549.1.9.3';
const _oidMessageDigest = '1.2.840.113549.1.9.4';
const _oidSigningTime = '1.2.840.113549.1.9.5';
const _oidSigningCertV2 = '1.2.840.113549.1.9.16.2.47';
const _oidTimeStampToken = '1.2.840.113549.1.9.16.2.14';
const _oidTstInfo = '1.2.840.113549.1.9.16.1.4';

// ---------------------------------------------------------------------------
// Decoding: what does not decode is CORRUPT

typedef _AlgorithmId = (String, Uint8List?); // the OID, the parameters' TLV (null if absent)
typedef _Attribute = (String, List<Uint8List>); // the OID, each value's TLV

final class _SignerInfo {
  int version = 0;
  bool byIssuer = false;
  Uint8List? issuer;
  BigInt? serial;
  late _AlgorithmId digestAlg;
  Uint8List? signedRaw; // the [0] signed attributes as stored; null if absent
  List<_Attribute> signed = const [];
  late _AlgorithmId sigAlg;
  late Uint8List signature;
  List<_Attribute> unsigned = const [];
}

final class _SignedData {
  int version = 0;
  final List<_AlgorithmId> digestAlgs = [];
  late String eContentType;
  Uint8List? eContent;
  bool get hasEContent => eContent != null;
  bool hasCertField = false;
  final List<CmsCertificate> certs = [];
  bool otherChoices = false; // certificate choices other than plain certificates
  int nCerts = 0;
  bool hasCrls = false;
  final List<_SignerInfo> signers = [];
  final List<_SignedData> tokens = []; // the timestamp tokens of the first SignerInfo
  _TstInfo? tst; // a token's TSTInfo
}

final class _TstInfo {
  _TstInfo(this.version, this.imprintAlg, this.imprint, this.genTime);
  final int version;
  final _AlgorithmId imprintAlg;
  final Uint8List imprint;
  final DateTime genTime;
}

_SignedData? _decodeContentInfo(Uint8List der, bool token) {
  final input = Der(der);
  final ci = input.read(Tag.sequence);
  if (ci == null || !input.isEmpty || ci.readOid() != _oidSignedData) return null;
  final content = ci.read(Tag.context(0));
  if (content == null || !ci.isEmpty) return null;
  final sdIn = content.read(Tag.sequence);
  if (sdIn == null || !content.isEmpty) return null;
  final sd = _SignedData();
  final version = sdIn.readInt64();
  final set = sdIn.read(Tag.set);
  if (version == null || set == null) return null;
  sd.version = version;
  while (!set.isEmpty) {
    final a = _readAlgorithm(set);
    if (a == null) return null;
    sd.digestAlgs.add(a);
  }
  final encap = sdIn.read(Tag.sequence);
  final eType = encap?.readOid();
  if (encap == null || eType == null) return null;
  sd.eContentType = eType;
  if (!encap.isEmpty) {
    final explicit = encap.read(Tag.context(0));
    final octets = explicit?.read(Tag.octetString);
    if (explicit == null || octets == null || !explicit.isEmpty || !encap.isEmpty) return null;
    sd.eContent = octets.rest;
  }
  if (sdIn.peek(Tag.context(0))) {
    final certs = sdIn.read(Tag.context(0));
    if (certs == null) return null;
    sd.hasCertField = true;
    while (!certs.isEmpty) {
      final elem = certs.readAnyElement();
      if (elem == null) return null;
      sd.nCerts++;
      if (elem.$1 != Tag.sequence) {
        sd.otherChoices = true;
        continue;
      }
      final cert = CmsCertificate.tryParse(elem.$2);
      if (cert == null) return null;
      sd.certs.add(cert);
    }
  }
  if (sdIn.peek(Tag.context(1))) {
    if (!sdIn.skip(Tag.context(1))) return null;
    sd.hasCrls = true;
  }
  final infos = sdIn.read(Tag.set);
  if (infos == null || !sdIn.isEmpty) return null;
  while (!infos.isEmpty) {
    final si = _decodeSignerInfo(infos);
    if (si == null) return null;
    sd.signers.add(si);
  }
  if (token) {
    if (sd.hasEContent && sd.eContentType == _oidTstInfo) {
      final tst = _decodeTstInfo(sd.eContent!);
      if (tst == null) return null;
      sd.tst = tst;
    }
    return sd;
  }
  if (sd.signers.isNotEmpty) {
    for (final (oid, values) in sd.signers.first.unsigned) {
      if (oid != _oidTimeStampToken) continue;
      for (final v in values) {
        final t = _decodeContentInfo(v, true);
        if (t == null) return null;
        sd.tokens.add(t);
      }
    }
  }
  return sd;
}

_AlgorithmId? _readAlgorithm(Der input) {
  final seq = input.read(Tag.sequence);
  final oid = seq?.readOid();
  if (seq == null || oid == null) return null;
  if (seq.isEmpty) return (oid, null);
  final params = seq.readAnyElement();
  if (params == null || !seq.isEmpty) return null;
  return (oid, params.$2);
}

_SignerInfo? _decodeSignerInfo(Der input) {
  final si = _SignerInfo();
  final seq = input.read(Tag.sequence);
  final version = seq?.readInt64();
  if (seq == null || version == null) return null;
  si.version = version;
  if (seq.peek(Tag.sequence)) {
    final ias = seq.read(Tag.sequence);
    final name = ias?.readElement(Tag.sequence);
    final serial = ias?.readBigInt();
    if (name == null || serial == null || !ias!.isEmpty) return null;
    si
      ..byIssuer = true
      ..issuer = name
      ..serial = serial;
  } else if (seq.peek(Tag.contextPrimitive(0))) {
    if (!seq.skip(Tag.contextPrimitive(0))) return null;
  } else {
    return null;
  }
  final digestAlg = _readAlgorithm(seq);
  if (digestAlg == null) return null;
  si.digestAlg = digestAlg;
  if (seq.peek(Tag.context(0))) {
    final raw = seq.readElement(Tag.context(0));
    final attrs = raw == null ? null : _decodeAttributes(raw, Tag.context(0));
    if (attrs == null) return null;
    si
      ..signedRaw = raw
      ..signed = attrs;
  }
  final sigAlg = _readAlgorithm(seq);
  final sig = seq.read(Tag.octetString);
  if (sigAlg == null || sig == null) return null;
  si
    ..sigAlg = sigAlg
    ..signature = sig.rest;
  if (seq.peek(Tag.context(1))) {
    final raw = seq.readElement(Tag.context(1));
    final attrs = raw == null ? null : _decodeAttributes(raw, Tag.context(1));
    if (attrs == null) return null;
    si.unsigned = attrs;
  }
  return seq.isEmpty ? si : null;
}

List<_Attribute>? _decodeAttributes(Uint8List raw, int tag) {
  final set = Der(raw).read(tag);
  if (set == null) return null;
  final attrs = <_Attribute>[];
  while (!set.isEmpty) {
    final seq = set.read(Tag.sequence);
    final oid = seq?.readOid();
    final values = seq?.read(Tag.set);
    if (oid == null || values == null || !seq!.isEmpty) return null;
    final list = <Uint8List>[];
    while (!values.isEmpty) {
      final v = values.readAnyElement();
      if (v == null) return null;
      list.add(v.$2);
    }
    attrs.add((oid, list));
  }
  return attrs;
}

_TstInfo? _decodeTstInfo(Uint8List der) {
  final input = Der(der);
  final seq = input.read(Tag.sequence);
  if (seq == null || !input.isEmpty) return null;
  final version = seq.readInt64();
  final policy = seq.readOid();
  final imprint = seq.read(Tag.sequence);
  if (version == null || policy == null || imprint == null) return null;
  final alg = _readAlgorithm(imprint);
  final octets = imprint.read(Tag.octetString);
  if (alg == null || octets == null || !imprint.isEmpty) return null;
  if (!seq.skip(Tag.integer)) return null;
  final gen = seq.read(Tag.generalizedTime);
  if (gen == null) return null;
  final genTime = _parseGeneralizedTime(String.fromCharCodes(gen.rest));
  if (genTime == null) return null;
  return _TstInfo(version, alg, octets.rest, genTime);
}

/// Reads YYYYMMDDHHMMSS[.f…]Z, as RFC 3161 allows; the fraction is cut to
/// milliseconds.
DateTime? _parseGeneralizedTime(String s) {
  if (s.length < 15 || !s.endsWith('Z')) return null;
  final t = parseTime('${s.substring(0, 14)}Z', yearDigits: 4, seconds: true);
  if (t == null) return null;
  final frac = s.substring(14, s.length - 1);
  if (frac.isEmpty) return t;
  if (frac.length < 2 || frac[0] != '.' || frac.endsWith('0')) return null;
  final digits = frac.substring(1);
  if (!RegExp(r'^[0-9]+$').hasMatch(digits)) return null;
  return t.add(Duration(milliseconds: int.parse('${digits}00'.substring(0, 3))));
}

// ---------------------------------------------------------------------------
// The profile: what is outside it is UNSUPPORTED_VERSION

/// What the profile check finds in a SignedData.
final class _Profiled {
  _Profiled(this.si, this.certs, this.leaf);
  final _SignerInfo si;
  final List<CmsCertificate> certs;
  final CmsCertificate leaf;
  late final SigKind kind;
  late final CmsHash hash;
  Uint8List? digest; // the message-digest attribute
  CmsHash? essHash; // signing-certificate-v2
  Uint8List? essCertHash;
  DateTime? signingTime;
  _Profiled? token; // the timestamp token's
  _SignedData? tokenData;
  CmsHash? imprintHash; // the token's TSTInfo

  /// Whether the cryptography of the SignedData holds over [content].
  bool verifies(Uint8List content) {
    final signed = Uint8List.fromList([0x31, ...si.signedRaw!.sublist(1)]);
    return sameBytes(digest!, hashBytes(hash, content)) && _verifyRaw(leaf.publicKey, kind, hash, signed, si.signature);
  }

  /// Reads signing-certificate-v2: the first ESSCertIDv2's hash algorithm
  /// (SHA-256 if absent) and hash.
  bool readEss(Uint8List value) {
    final v = Der(value);
    final sc = v.read(Tag.sequence);
    if (sc == null || !v.isEmpty) return false;
    final id = sc.read(Tag.sequence)?.read(Tag.sequence);
    if (id == null) return false;
    essHash = CmsHash.sha256;
    if (id.peek(Tag.sequence)) {
      final a = _readAlgorithm(id);
      final h = a == null ? null : _plainHash(a);
      if (h == null) return false;
      essHash = h;
    }
    final hash = id.read(Tag.octetString);
    if (hash == null) return false;
    essCertHash = hash.rest;
    return true;
  }
}

_Profiled? _checkProfile(_SignedData sd, bool token) {
  final wantVersion = token ? 3 : 1, wantType = token ? _oidTstInfo : _oidData;
  if (sd.version != wantVersion ||
      sd.eContentType != wantType ||
      sd.hasEContent != token ||
      !sd.hasCertField ||
      sd.otherChoices ||
      sd.hasCrls ||
      sd.signers.length != 1 ||
      sd.digestAlgs.length != 1) {
    return null;
  }
  final si = sd.signers.first;
  if (si.version != 1 || !si.byIssuer || si.signedRaw == null) return null;
  final h = _plainHash(si.digestAlg);
  if (h == null || sd.digestAlgs.first.$1 != si.digestAlg.$1 || !_nullOrAbsent(sd.digestAlgs.first.$2)) return null;
  CmsCertificate? leaf;
  for (final cert in sd.certs) {
    if (sameBytes(cert.rawIssuer, si.issuer!) && cert.serialNumber == si.serial) {
      leaf = cert;
      break;
    }
  }
  if (leaf == null) return null;
  final kind = _signatureKind(si.sigAlg, h);
  if (kind == null || !_keyFits(kind, leaf.publicKey)) return null;
  final p = _Profiled(si, sd.certs, leaf)
    ..kind = kind
    ..hash = h;
  // the signed attributes: each type once, with one value
  final seen = <String>{};
  var hasType = false, hasDigest = false, hasEss = false;
  for (final (oid, values) in si.signed) {
    if (!seen.add(oid)) return null;
    final isOne = values.length == 1;
    switch (oid) {
      case _oidContentType:
        if (!isOne) return null;
        final v = Der(values.first);
        if (v.readOid() != wantType || !v.isEmpty) return null;
        hasType = true;
      case _oidMessageDigest:
        if (!isOne) return null;
        final v = Der(values.first);
        final md = v.read(Tag.octetString);
        if (md == null || !v.isEmpty) return null;
        p.digest = md.rest;
        hasDigest = true;
      case _oidSigningCertV2 when !token:
        if (!isOne || !p.readEss(values.first)) return null;
        hasEss = true;
      case _oidSigningTime when !token:
        if (!isOne) return null;
        final v = Der(values.first);
        final t = v.peek(Tag.utcTime) ? v.readUtcTime() : v.readGeneralizedTime();
        if (t == null || !v.isEmpty) return null;
        p.signingTime = t;
    }
  }
  if (!hasType || !hasDigest || (!token && !hasEss)) return null;
  if (token) {
    final tst = sd.tst;
    if (tst == null || tst.version != 1) return null;
    p.imprintHash = _plainHash(tst.imprintAlg);
    return p.imprintHash == null ? null : p;
  }
  // unsigned attributes: none, or one timestamp token
  if (si.unsigned.isNotEmpty) {
    if (si.unsigned.length != 1 || si.unsigned.first.$1 != _oidTimeStampToken || sd.tokens.length != 1) return null;
    final t = _checkProfile(sd.tokens.first, true);
    if (t == null) return null;
    p
      ..token = t
      ..tokenData = sd.tokens.first;
  }
  return p;
}

/// SHA-256, SHA-384 or SHA-512 with absent or NULL parameters.
CmsHash? _plainHash(_AlgorithmId a) {
  final h = CmsHash.fromOid(a.$1);
  return h != null && _nullOrAbsent(a.$2) ? h : null;
}

bool _nullOrAbsent(Uint8List? params) => params == null || sameBytes(params, derNull);

/// Checks a signatureAlgorithm against the digest algorithm [h].
SigKind? _signatureKind(_AlgorithmId a, CmsHash h) {
  final (oid, params) = a;
  for (final e in ecdsaOids.entries) {
    if (e.value == oid) return e.key == h && params == null ? SigKind.ecdsa : null;
  }
  for (final e in rsaOids.entries) {
    if (e.value == oid) return e.key == h && _nullOrAbsent(params) ? SigKind.pkcs1 : null;
  }
  if (oid == oidRsa) return _nullOrAbsent(params) ? SigKind.pkcs1 : null;
  if (oid != oidRsaPss || params == null) return null;
  // RSASSA-PSS-params: the hash, MGF1 with the same hash, a salt as long as
  // the hash, the trailer field 1
  final input = Der(params);
  final seq = input.read(Tag.sequence);
  if (seq == null || !input.isEmpty) return null;
  var e = seq.read(Tag.context(0));
  if (e == null) return null;
  final hashAlg = _readAlgorithm(e);
  if (hashAlg == null || _plainHash(hashAlg) != h || !e.isEmpty) return null;
  e = seq.read(Tag.context(1));
  final mgf = e?.read(Tag.sequence);
  if (mgf == null || !e!.isEmpty || mgf.readOid() != oidMgf1) return null;
  final mgfHash = _readAlgorithm(mgf);
  if (mgfHash == null || _plainHash(mgfHash) != h || !mgf.isEmpty) return null;
  e = seq.read(Tag.context(2));
  final salt = e?.readInt64();
  if (salt == null || !e!.isEmpty || salt != h.size) return null;
  if (seq.peek(Tag.context(3))) {
    e = seq.read(Tag.context(3));
    final trailer = e?.readInt64();
    if (trailer == null || !e!.isEmpty || trailer != 1) return null;
  }
  return seq.isEmpty ? SigKind.pss : null;
}

/// Whether a public key is in the profile for an algorithm: ECDSA on P-256
/// or P-384, RSA of 2,048 to 8,192 bits.
bool _keyFits(SigKind kind, Object? pub) => switch (pub) {
  final EcKey k => kind == SigKind.ecdsa && (k.curve == 'P-256' || k.curve == 'P-384'),
  final RsaKey k =>
    (kind == SigKind.pkcs1 || kind == SigKind.pss) && k.n.bitLength >= _minRsaBits && k.n.bitLength <= _maxRsaBits,
  _ => false,
};

bool _verifyRaw(Object? pub, SigKind kind, CmsHash h, Uint8List message, Uint8List sig) {
  final d = hashBytes(h, message);
  return switch (pub) {
    final EcKey k => kind == SigKind.ecdsa && verifyEcdsa(k, d, sig),
    final RsaKey k when kind == SigKind.pkcs1 => verifyPkcs1(k, h, d, sig),
    final RsaKey k when kind == SigKind.pss => verifyPss(k, h, d, sig),
    _ => false,
  };
}

// ---------------------------------------------------------------------------
// Certification paths

/// [p]'s subject is [c]'s issuer and [p]'s key verifies [c]'s signature.
bool _issuedBy(CmsCertificate c, CmsCertificate p) {
  if (!sameBytes(p.rawSubject, c.rawIssuer) || !c.signatureInProfile) return false;
  final kind = p.publicKey is RsaKey ? SigKind.pkcs1 : SigKind.ecdsa;
  return _keyFits(kind, p.publicKey) && c.signedBy(p);
}

/// Builds a path greedily, without backtracking: from the last certificate,
/// the first anchor that issued it ends the path; else the first
/// certificate of [pool] that issued it and is not on the path yet comes
/// next. At most [maxChainCerts] certificates with the anchor. The flag is
/// false if no anchor was reached; the path is then as far as it got.
(List<CmsCertificate>, bool) _buildPath(List<CmsCertificate> anchors, List<CmsCertificate> pool, CmsCertificate leaf) {
  final path = [leaf];
  while (path.length < maxChainCerts) {
    final last = path.last;
    for (final a in anchors) {
      if (_issuedBy(last, a)) return (path..add(a), true);
    }
    CmsCertificate? next;
    for (final p in pool) {
      if (!path.any((q) => sameBytes(q.der, p.der)) && _issuedBy(last, p)) {
        next = p;
        break;
      }
    }
    if (next == null) return (path, false);
    path.add(next);
  }
  return (path, false);
}

/// Checks the constraints of a path, anchor last (of which only name and key
/// count).
bool _pathAllowed(List<CmsCertificate> path, bool tsa) {
  final leaf = path.first;
  var usage =
      !leaf.hasExtension(oidKeyUsage) || leaf.keyUsage & (keyUsageDigitalSignature | keyUsageContentCommitment) != 0;
  if (tsa) usage = leaf.extKeyUsage.contains(oidExtKeyUsageTimeStamping);
  if (!usage || leaf.unknownCritical) return false;
  for (var i = 0; i < path.length - 2; i++) {
    final c = path[i + 1];
    final limited = c.maxPathLen > 0 || (c.maxPathLen == 0 && c.maxPathLenZero);
    final certSign = !c.hasExtension(oidKeyUsage) || c.keyUsage & keyUsageCertSign != 0;
    if (!c.basicConstraintsValid || !c.isCA || !certSign || c.unknownCritical || (limited && i > c.maxPathLen)) {
      return false;
    }
  }
  return true;
}

/// Null if every certificate but the anchor is valid at [t] (both ends
/// included, in milliseconds); else, for the first that is not, from the end
/// certificate up, not yet valid or expired by the side of its validity [t]
/// falls on.
SignatureStatus? _pathTimeStatus(List<CmsCertificate> path, DateTime t) {
  final ms = t.millisecondsSinceEpoch;
  for (final c in path.sublist(0, path.length - 1)) {
    if (ms < c.notBefore.millisecondsSinceEpoch) return SignatureStatus.notYetValid;
    if (ms > c.notAfter.millisecondsSinceEpoch) return SignatureStatus.expired;
  }
  return null;
}

// ---------------------------------------------------------------------------
// Verifying

/// Verifies a stored SignedData over [payload] in the order of README 2.10
/// (spec/Amqhora/Signatures.lean, `State.cmsStatus`). [now] compares the
/// payload with the container, for a signature that is correct.
AmqhoraVerification verifyCms(
  Uint8List der,
  Uint8List payload,
  AmqhoraVerifyOptions opts,
  SignatureStatus Function() now,
) {
  // 1. CORRUPT: size, decoding, number of certificates
  if (der.length > maxCmsBytes) {
    throw AmqhoraException(AmqhoraErrorCode.corrupt, 'The CMS signature is longer than $maxCmsBytes bytes');
  }
  final sd = _decodeContentInfo(der, false);
  if (sd == null) throw AmqhoraException(AmqhoraErrorCode.corrupt, 'The CMS signature does not decode');
  if (sd.nCerts > maxCmsCerts || sd.tokens.any((t) => t.nCerts > maxCmsCerts)) {
    throw AmqhoraException(AmqhoraErrorCode.corrupt, 'The CMS signature has more than $maxCmsCerts certificates');
  }
  // 2. UNSUPPORTED_VERSION: the profile
  final p = _checkProfile(sd, false);
  if (p == null) {
    throw AmqhoraException(
      AmqhoraErrorCode.unsupportedVersion,
      'The CMS signature is outside the profile this library supports',
    );
  }
  final res = AmqhoraVerification(SignatureStatus.invalid)
    ..signer = p.leaf
    ..signingTime = p.signingTime;
  // 3. invalid: the cryptography, then the payload against the container
  if (!p.verifies(payload) || !sameBytes(p.essCertHash!, hashBytes(p.essHash!, p.leaf.der))) return res;
  final t = p.token;
  if (t != null) {
    final data = p.tokenData!;
    res.timestamp = data.tst!.genTime;
    if (!t.verifies(data.eContent!) || !sameBytes(data.tst!.imprint, hashBytes(t.imprintHash!, p.si.signature))) {
      return res;
    }
  }
  final status = now();
  if (status == SignatureStatus.invalid) return res;
  // 4. untrusted: the signer's path, then the TSA's
  res.status = SignatureStatus.untrusted;
  final (path, ok) = _buildPath(opts.anchors, p.certs, p.leaf);
  res.chain = List.unmodifiable(path);
  if (!ok || !_pathAllowed(path, false)) return res;
  res.validatedAt = opts.time;
  if (t != null) {
    final (tsaPath, tsaOk) = _buildPath(opts.anchors, t.certs, t.leaf);
    res.tsaChain = List.unmodifiable(tsaPath);
    if (!tsaOk || !_pathAllowed(tsaPath, true)) return res;
    // 5. not_yet_valid or expired: the TSA's path at the caller's time, then
    // the signer's at genTime
    final st = _pathTimeStatus(tsaPath, opts.time!);
    if (st != null) {
      res.status = st;
      return res;
    }
    res.validatedAt = res.timestamp;
  }
  res.status = _pathTimeStatus(path, res.validatedAt!) ?? status;
  return res;
}
