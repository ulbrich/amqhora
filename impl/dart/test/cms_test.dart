// CMS signatures (README 2.10) beyond conformance/cms.json: the in-memory
// signer, failing signers and timestampers, the write lock, damage and
// limits. The test PKI is spec/fixtures/cms (scripts/cms-fixtures/main.go).
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/src/container.dart' show storeCmsForTesting;
import 'package:amqhora/src/der.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Uint8List fixture(String path) {
  final library = Isolate.resolvePackageUriSync(Uri.parse('package:amqhora/amqhora.dart'))!;
  final root = p.normalize(p.join(p.dirname(library.toFilePath()), '..', '..', '..', 'spec', 'fixtures', 'cms'));
  return File(p.join(root, path)).readAsBytesSync();
}

CmsCertificate cert(String name) => CmsCertificate.parse(fixture('certs/$name.der'));
CmsPrivateKey key(String name) => CmsPrivateKey.fromPkcs8(fixture('keys/$name.pk8'));

/// When the fixtures' signer certificates are valid.
final fixtureTime = DateTime.utc(2026);

final class _Clock implements Clock {
  int ms = 1700000000000;
  @override
  DateTime now() => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
}

final class _Ids implements IdSource {
  final List<NodeId> queue = [];
  @override
  NodeId next() => queue.removeAt(0);
}

/// The version the fixtures sign: file 1, version 0x65, "hello", as in
/// conformance/cms.json.
(AmqhoraContainer, NodeId, VersionId) cmsContainer() {
  final clock = _Clock();
  final file = NodeId.parse('00000000000000000000000000000001');
  final version = NodeId.parse('00000000000000000000000000000065');
  final ids = _Ids()
    ..queue.addAll([NodeId.parse('ffffffffffffffffffffffffffffffff'), file, version])
    ..queue.addAll([for (var i = 0; i < 1000; i++) NodeId.parse((0xc9 + i).toRadixString(16).padLeft(32, '0'))]);
  final db = sqlite3.openInMemory();
  final c = AmqhoraContainer.create(db, clock: clock, ids: ids, ownsDatabase: true);
  addTearDown(c.close);
  clock.ms += 1000;
  c.createFile('a.txt');
  clock.ms += 1000;
  c.write(file, Uint8List.fromList('hello'.codeUnits), mediaType: 'text/plain');
  return (c, file, version);
}

/// An external signer that fails or returns a wrong signature.
final class _FailingSigner implements CmsSigner {
  _FailingSigner(this.certificates, this.algorithm, {this.raw, this.error});
  @override
  final List<CmsCertificate> certificates;
  @override
  final CmsAlgorithm algorithm;
  final Uint8List? raw;
  final Object? error;
  @override
  Future<Uint8List> signCms(Uint8List signedAttributes) async {
    if (error != null) throw error!;
    return raw!;
  }
}

/// Signs with a key after running [during], as a slow card or a remote
/// service would.
final class _BlockingSigner implements CmsSigner {
  _BlockingSigner(this.inner, this.during);
  final CmsSigner inner;
  final void Function() during;
  @override
  List<CmsCertificate> get certificates => inner.certificates;
  @override
  CmsAlgorithm get algorithm => inner.algorithm;
  @override
  Future<Uint8List> signCms(Uint8List signedAttributes) async {
    await Future<void>.delayed(Duration.zero);
    during();
    return inner.signCms(signedAttributes);
  }
}

void main() {
  final root = cert('root'), inter = cert('intermediate');

  for (final (name, alg) in [('signer-p256', CmsAlgorithm.ecdsaSha256), ('signer-rsa', CmsAlgorithm.rsaPssSha256)]) {
    test('the in-memory signer: $name', () async {
      final (c, file, version) = cmsContainer();
      final leaf = cert(name);
      final s = CmsKeySigner(key(name), [leaf, inter]);
      expect(s.algorithm, alg);
      final sid = await c.signVersionCms(
        file,
        version,
        s,
        signer: 'Jane',
        options: CmsSignOptions(signingTime: fixtureTime),
      );
      final got = c.verifyWith(sid, AmqhoraVerifyOptions(anchors: [root], time: fixtureTime));
      expect(got.status, SignatureStatus.valid);
      expect(got.signer, leaf);
      expect(got.chain, [leaf, inter, root]);
      expect(got.signingTime, fixtureTime);
      expect(got.timestamp, isNull);
      expect(got.validatedAt, fixtureTime);
      // without anchors nothing is trusted
      expect(c.verify(sid), SignatureStatus.untrusted);
      final stored = c.signatures().single;
      expect(stored.scheme, 'cms');
      expect(stored.publicKey, isNull);
      // and the container: signed and valid until it changes
      final whole = await c.signContainerCms(s);
      expect(
        c.verifyWith(whole, AmqhoraVerifyOptions(anchors: [root], time: fixtureTime)).status,
        SignatureStatus.valid,
      );
    });
  }

  test('the in-memory signer needs the key of the first certificate', () {
    expect(() => CmsKeySigner(key('signer-p256'), [cert('signer-p384')]), throwsArgumentError);
    expect(() => CmsKeySigner(key('signer-p256'), []), throwsArgumentError);
    expect(() => CmsPrivateKey.fromPkcs8(Uint8List.fromList([0x30, 0x00])), throwsFormatException);
  });

  test('a failing signer, a wrong signature or a signer outside the profile changes nothing', () async {
    final (c, file, version) = cmsContainer();
    final leaf = cert('signer-p256');
    final pair = [leaf, inter];
    final refused = StateError('the card was removed');
    final nine = [leaf, inter, root, cert('tsa'), cert('tsa-root'), cert('long-1'), cert('long-2')];
    nine.addAll([cert('long-3'), cert('long-4')]);
    final eight = nine.sublist(0, 8);
    final wrong = Uint8List.fromList([0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01]);
    final one = Uint8List.fromList([1]);
    final before = c.dump();
    final cases = {
      'signer fails': _FailingSigner(pair, CmsAlgorithm.ecdsaSha256, error: refused),
      'wrong signature': _FailingSigner(pair, CmsAlgorithm.ecdsaSha256, raw: wrong),
      '8 certificates, wrong signature': _FailingSigner(eight, CmsAlgorithm.ecdsaSha256, raw: wrong),
      'no certificates': _FailingSigner([], CmsAlgorithm.ecdsaSha256, raw: one),
      'RSA algorithm for EC': _FailingSigner(pair, CmsAlgorithm.rsaPssSha256, raw: one),
      '9 certificates': _FailingSigner(nine, CmsAlgorithm.ecdsaSha256, raw: one),
      'a certificate twice': _FailingSigner([leaf, inter, inter], CmsAlgorithm.ecdsaSha256, raw: one),
      'an intermediate outside the profile': _FailingSigner(
        [leaf, cert('signer-v1')],
        CmsAlgorithm.ecdsaSha256,
        raw: one,
      ),
      'a signer outside the profile': _FailingSigner(
        [cert('signer-serial-negative'), inter],
        CmsAlgorithm.ecdsaSha256,
        raw: one,
      ),
      'an extra certificate with a P-521 key': _FailingSigner(
        [leaf, inter, cert('other-p521')],
        CmsAlgorithm.ecdsaSha256,
        raw: one,
      ),
    };
    for (final MapEntry(key: name, value: s) in cases.entries) {
      for (final sign in [() => c.signVersionCms(file, version, s), () => c.signContainerCms(s)]) {
        Object? error;
        try {
          await sign();
        } on Object catch (e) {
          error = e;
        }
        expect(error, isNotNull, reason: name);
        expect(error, isNot(isA<AmqhoraException>()), reason: '$name: the language\'s own error, not a code');
        if (name == 'signer fails') expect(error, same(refused));
      }
    }
    expect(c.dump(), before);
  });

  test('a timestamper that fails fails the signing, and nothing changes', () async {
    final (c, file, version) = cmsContainer();
    final s = CmsKeySigner(key('signer-p256'), [cert('signer-p256'), inter]);
    final down = StateError('the TSA is down');
    Uint8List? asked;
    CmsHash? askedHash;
    final before = c.dump();
    await expectLater(
      c.signVersionCms(
        file,
        version,
        s,
        options: CmsSignOptions(
          timestamp: (imprint, hash) {
            asked = imprint;
            askedHash = hash;
            throw down;
          },
        ),
      ),
      throwsA(same(down)),
    );
    expect(asked, hasLength(32));
    expect(askedHash, CmsHash.sha256);
    expect(c.dump(), before);
    // TSA anchors need a time
    expect(
      () => c.signContainerCms(
        s,
        options: CmsSignOptions(timestamp: (_, _) => Uint8List(0), tsaAnchors: [root]),
      ),
      throwsArgumentError,
    );
  });

  test('a token that is not one verify would accept is INVALID_TIMESTAMP', () async {
    final (c, file, version) = cmsContainer();
    final s = CmsKeySigner(key('signer-p256'), [cert('signer-p256'), inter]);
    final before = c.dump();
    for (final token in [Uint8List(0), fixture('signatures/p256.der')]) {
      await expectLater(
        c.signVersionCms(file, version, s, options: CmsSignOptions(timestamp: (_, _) => token)),
        throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', AmqhoraErrorCode.invalidTimestamp)),
      );
    }
    expect(c.dump(), before);
  });

  test('a SignedData another program wrote: timestamps, damage and limits', () {
    final (c, file, version) = cmsContainer();
    final anchors = AmqhoraVerifyOptions(anchors: [root, cert('tsa-root')], time: fixtureTime);
    SignatureId store(Uint8List der) => storeCmsForTesting(c, file, version, der);
    final ts = store(fixture('signatures/timestamped.der'));
    final got = c.verifyWith(ts, anchors);
    final genTime = DateTime.utc(2024, 6);
    expect(got.status, SignatureStatus.valid);
    expect(got.timestamp, genTime);
    expect(got.validatedAt, genTime);
    expect(got.tsaChain, hasLength(2));
    expect(got.tsaChain.first.commonName, 'Amqhora Test tsa');
    // anchors without a time are the caller's mistake, not a code
    expect(() => c.verifyWith(ts, AmqhoraVerifyOptions(anchors: anchors.anchors)), throwsArgumentError);

    void corrupt(Uint8List der, String reason) => expect(
      () => c.verifyWith(store(der), anchors),
      throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', AmqhoraErrorCode.corrupt)),
      reason: reason,
    );
    final p256 = fixture('signatures/p256.der');
    corrupt(Uint8List(0), 'empty');
    corrupt(Uint8List.fromList([0x30]), 'one byte');
    corrupt(Uint8List.fromList('not DER at all'.codeUnits), 'garbage');
    corrupt(Uint8List.fromList([...p256, 0]), 'trailing bytes');
    corrupt(Uint8List(65537), '65537 zeros');
    // every prefix of a valid SignedData is damaged
    for (var n = 0; n < p256.length; n += 7) {
      corrupt(Uint8List.sublistView(p256, 0, n), 'prefix of $n bytes');
    }
    // the limits: 64 KiB and 8 certificates
    expect(c.verifyWith(store(fixture('signatures/size-65536.der')), anchors).status, SignatureStatus.valid);
    corrupt(fixture('signatures/size-65537.der'), '65,537 bytes');
    expect(c.verifyWith(store(fixture('signatures/certs-8.der')), anchors).status, SignatureStatus.valid);
    corrupt(fixture('signatures/certs-9.der'), '9 certificates');
    // a path of 6 certificates is trusted, one of 7 is not
    final long = AmqhoraVerifyOptions(anchors: [root], time: fixtureTime);
    expect(c.verifyWith(store(fixture('signatures/chain-6.der')), long).status, SignatureStatus.valid);
    final seven = c.verifyWith(store(fixture('signatures/chain-7.der')), long);
    expect(seven.status, SignatureStatus.untrusted);
    expect(seven.chain, hasLength(6));
  });

  test('the signer runs without the write lock; a change in between that fails a check fails signing', () async {
    final dir = Directory.systemTemp.createTempSync('amqhora_cms_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = p.join(dir.path, 'c.amqhora');
    final c = createContainer(path);
    addTearDown(c.close);
    final file = c.createFile('a.txt');
    final version = c.write(file, Uint8List.fromList('hello'.codeUnits), mediaType: 'text/plain');
    c.setKeepCopies(file, copies: null);
    final otherDb = sqlite3.open(path);
    final other = AmqhoraContainer.open(otherDb, ownsDatabase: true);
    addTearDown(other.close);
    otherDb.execute('PRAGMA busy_timeout = 0'); // a held lock fails at once
    final s = CmsKeySigner(key('signer-p256'), [cert('signer-p256'), inter]);
    await c.signVersionCms(file, version, _BlockingSigner(s, () => other.setProperty('k', 'v')));
    // the version goes to the trash while the signer runs: the second pass fails
    final before = c.signatures().length;
    await expectLater(
      c.signVersionCms(
        file,
        version,
        _BlockingSigner(s, () {
          other.write(file, Uint8List.fromList('newer'.codeUnits), mediaType: 'text/plain');
          other.softDeleteVersion(file, version);
        }),
      ),
      throwsA(isA<AmqhoraException>().having((e) => e.code, 'code', AmqhoraErrorCode.inTrash)),
    );
    expect(c.signatures(), hasLength(before));
  });

  group('the certificate profile', () {
    // root.der taken apart: the elements of tbsCertificate (version, serial,
    // signature, issuer, validity, subject, key, extensions), the
    // signatureAlgorithm and the signatureValue
    final (tbs, alg, sig) = split(root.der);
    Uint8List withPart(int i, List<int> part) => derSeq([
      derSeq([...tbs.sublist(0, i), part, ...tbs.sublist(i + 1)]),
      alg,
      sig,
    ]);
    Uint8List withTbs(List<List<int>> parts) => derSeq([derSeq(parts), alg, sig]);
    Uint8List validity(int tag1, String t1, [int tag2 = 0x17, String t2 = '400101000000Z']) => derSeq([
      derTlv(tag1, [t1.codeUnits]),
      derTlv(tag2, [t2.codeUnits]),
    ]);
    Uint8List extensions(List<List<int>> exts) => derTlv(0xa3, [derSeq(exts)]);
    Uint8List ext(String oid, List<int> value, {bool critical = false}) => derSeq([
      derOid(oid),
      if (critical) [0x01, 0x01, 0xff],
      derOctets(value),
    ]);
    final rootExts = Der(tbs[7]).read(0xa3)!.read(Tag.sequence)!;
    final existing = <Uint8List>[];
    while (!rootExts.isEmpty) {
      existing.add(rootExts.readAnyElement()!.$2);
    }
    Uint8List withExt(List<int> e) => withPart(7, extensions([...existing, e]));

    void inProfile(Uint8List der, bool expected, String reason) {
      final c = CmsCertificate.parse(der);
      expect(c.inProfile, expected, reason: reason);
    }

    void noDecode(Uint8List der, String reason) =>
        expect(() => CmsCertificate.parse(der), throwsFormatException, reason: reason);

    test('the fixtures', () {
      expect(root.inProfile, isTrue);
      for (final name in ['serial-negative', 'serial-21-octets', 'v1']) {
        inProfile(fixture('certs/signer-$name.der'), false, name);
      }
      for (final name in ['p521', 'ed25519', 'rsa-1024']) {
        inProfile(fixture('certs/other-$name.der'), false, name);
      }
      for (final name in ['signer-serial-20-octets', 'signer-uri-san', 'name-constraints', 'signer-name-constraints']) {
        inProfile(fixture('certs/$name.der'), true, name);
      }
    });

    test('decodes, but outside the profile', () {
      inProfile(withTbs([...tbs]), true, 'unchanged');
      inProfile(withPart(0, derTlv(0xa0, [derInt(BigInt.zero)])), false, 'explicit version 0');
      inProfile(withPart(0, derTlv(0xa0, [derInt(BigInt.one << 80)])), false, 'a huge version');
      inProfile(withTbs(tbs.sublist(1, 7)), false, 'v1 without version and extensions');
      inProfile(withPart(1, derInt(BigInt.zero)), false, 'serial 0');
      inProfile(withPart(1, derInt((BigInt.one << 159) - BigInt.one)), true, 'serial of 20 octets');
      inProfile(withPart(1, derInt(BigInt.one << 159)), false, 'serial of 21 octets');
      inProfile(withExt(ext('2.5.29.15', [0x03, 0x02, 0x01, 0x06])), false, 'key usage twice');
      inProfile(withExt(ext('1.2.3.4', [0xff])), true, 'an unknown extension whose value is not DER');
      inProfile(withExt(ext('2.5.29.17', [0x30, 0x03, 0x86, 0x01, 0x25])), true, 'an odd URI');
      inProfile(withExt(ext('2.5.29.30', [0x30, 0x00], critical: true)), true, 'name constraints not read');
      inProfile(withExt(ext('2.5.29.37', [0x30, 0x00])), false, 'empty extended key usage');
      inProfile(withExt(ext('2.5.29.37', [0x30, 0x03, 0x06, 0x01, 0x80])), false, 'a bad OID in extended key usage');
      inProfile(withExt(ext('2.5.29.37', [0x30, 0x03, 0x06, 0x01, 0x01, 0x00])), false, 'after the value');
      // the root's extensions without basic constraints, then broken ones
      final noBc = [
        for (final e in existing)
          if (!sameBytes(Der(e).read(Tag.sequence)!.readElement(Tag.oid)!, derOid('2.5.29.19'))) e,
      ];
      expect(noBc, hasLength(existing.length - 1));
      Uint8List bc(List<int> value) => withPart(7, extensions([...noBc, ext('2.5.29.19', value)]));
      inProfile(
        bc(
          derSeq([
            [0x01, 0x01, 0xff],
            derInt(BigInt.from(0x7fffffff)),
          ]),
        ),
        true,
        'path length 2^31 - 1',
      );
      inProfile(
        bc(
          derSeq([
            [0x01, 0x01, 0xff],
            derInt(BigInt.from(0x80000000)),
          ]),
        ),
        false,
        'path length 2^31',
      );
      inProfile(
        bc(
          derSeq([
            [0x01, 0x01, 0xff],
            derInt(-BigInt.one),
          ]),
        ),
        false,
        'negative path length',
      );
      inProfile(
        bc(
          derSeq([
            derInt(BigInt.one),
            [0x01, 0x01, 0xff],
          ]),
        ),
        false,
        'the wrong order',
      );
      inProfile(bc([0x30, 0x00]), true, 'empty basic constraints');
      inProfile(bc([0x30, 0x00, 0x00]), false, 'after basic constraints');
      final otherAlg = derSeq([derOid('1.2.840.10045.4.3.3')]);
      inProfile(derSeq([derSeq(tbs), otherAlg, sig]), false, 'signatureAlgorithm not the signature of tbs');
      final unknownKey = derSeq([
        derSeq([derOid('1.2.3.4')]),
        derTlv(0x03, [
          [0x00, 0x01],
        ]),
      ]);
      final c = CmsCertificate.parse(withPart(6, unknownKey));
      expect(c.inProfile, isFalse);
      // a time from 1950 to 2049 in UTCTime
      final t = CmsCertificate.parse(withPart(4, validity(0x17, '491231235959Z', 0x17, '500101000000Z')));
      expect(t.notBefore, DateTime.utc(2049, 12, 31, 23, 59, 59));
      expect(t.notAfter, DateTime.utc(1950));
      final leap = CmsCertificate.parse(withPart(4, validity(0x18, '20240229000000Z', 0x18, '00000229120000Z')));
      expect(leap.notBefore, DateTime.utc(2024, 2, 29));
      expect(leap.notAfter, DateTime.utc(0, 2, 29, 12));
    });

    test('does not decode', () {
      noDecode(Uint8List.fromList([...root.der, 0]), 'a byte after the end');
      noDecode(withPart(4, validity(0x17, '230229000000Z')), 'not a leap year');
      noDecode(withPart(4, validity(0x18, '21000229000000Z')), '2100 is not a leap year');
      noDecode(withPart(4, validity(0x17, '200101240000Z')), 'hour 24');
      noDecode(withPart(4, validity(0x17, '200101006000Z')), 'minute 60');
      noDecode(withPart(4, validity(0x17, '200101000060Z')), 'second 60');
      noDecode(withPart(4, validity(0x17, '200001000000Z')), 'month 0');
      noDecode(withPart(4, validity(0x17, '2001010000Z')), 'no seconds');
      noDecode(withPart(4, validity(0x17, '200101000000+0000')), 'an offset');
      noDecode(withPart(4, validity(0x18, '20200101000000.5Z')), 'a fraction');
      noDecode(withPart(4, validity(0x18, '200101000000Z')), 'a two-digit year in GeneralizedTime');
      noDecode(withPart(4, validity(0x17, '20010100000 Z')), 'not a digit');
      noDecode(withPart(4, validity(0x04, '200101000000Z')), 'not a time');
      noDecode(withPart(0, derTlv(0xa0, [derInt(BigInt.two), derInt(BigInt.two)])), 'after the version');
      noDecode(withPart(7, extensions([])), 'no extensions');
      noDecode(
        withExt(
          derSeq([
            [0x06, 0x02, 0x80, 0x01],
            derOctets([0x05, 0x00]),
          ]),
        ),
        'an OID with 0x80',
      );
      noDecode(
        withExt(
          derSeq([
            [0x06, 0x01, 0x81],
            derOctets([0x05, 0x00]),
          ]),
        ),
        'an OID that does not end',
      );
      noDecode(withExt(derSeq([derOid('1.2.3.4'), derOctets([]), derOctets([])])), 'after the extension');
      noDecode(
        withTbs([
          ...tbs,
          derTlv(0x84, [<int>[]]),
        ]),
        'after the extensions',
      );
      noDecode(
        withTbs([
          ...tbs.sublist(0, 7),
          derTlv(0x81, [
            [0x00],
          ]),
          tbs[7],
          derTlv(0x82, [
            [0x00],
          ]),
        ]),
        'unique ID late',
      );
      noDecode(
        withPart(
          3,
          derSeq([
            derSet([
              derSeq([derOid('2.5.4.3')]),
            ]),
          ]),
        ),
        'an attribute without a value',
      );
    });

    test('a unique ID decodes but is outside the profile', () {
      inProfile(
        withTbs([
          ...tbs.sublist(0, 7),
          derTlv(0x81, [
            [0x00],
          ]),
          derTlv(0x82, [
            [0x00],
          ]),
          tbs[7],
        ]),
        false,
        'IDs',
      );
    });

    test('an anchor needs only decode; of it only subject and key count', () {
      final (c, file, version) = cmsContainer();
      final sid = storeCmsForTesting(c, file, version, fixture('signatures/p256.der'));
      SignatureStatus withAnchor(Uint8List der) =>
          c.verifyWith(sid, AmqhoraVerifyOptions(anchors: [CmsCertificate.parse(der)], time: fixtureTime)).status;
      expect(withAnchor(root.der), SignatureStatus.valid);
      // v1 and a serial of 0: outside the profile, but the key is in it
      final v1 = withTbs([derInt(BigInt.zero), ...tbs.sublist(2, 7)]);
      expect(CmsCertificate.parse(v1).inProfile, isFalse);
      expect(withAnchor(v1), SignatureStatus.valid);
      // the root's subject with a key outside the profile issues nothing
      for (final name in ['other-p521', 'other-ed25519', 'other-rsa-1024']) {
        final (otherTbs, _, _) = split(fixture('certs/$name.der'));
        final anchor = withPart(6, otherTbs[6]);
        expect(CmsCertificate.parse(anchor).inProfile, isFalse);
        expect(withAnchor(anchor), SignatureStatus.untrusted, reason: name);
      }
    });
  });
}

/// The parts of a certificate: the elements of tbsCertificate, the
/// signatureAlgorithm and the signatureValue.
(List<Uint8List>, Uint8List, Uint8List) split(Uint8List der) {
  final c = Der(der).read(Tag.sequence)!;
  final tbs = c.read(Tag.sequence)!;
  final parts = <Uint8List>[];
  while (!tbs.isEmpty) {
    parts.add(tbs.readAnyElement()!.$2);
  }
  return (parts, c.readAnyElement()!.$2, c.readAnyElement()!.$2);
}

Uint8List derSet(List<List<int>> parts) => derTlv(Tag.set, parts);

bool sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
