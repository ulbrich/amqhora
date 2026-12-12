// The inflaters: zlib's own through FFI and the pure-Dart one used where
// there is no system zlib. Both must give the same content and fail on the
// same damage: a stream cut off, data after its end, bad codes and
// distances, a wrong Adler-32.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:amqhora/src/errors.dart' show DamagedArchiveException;
import 'package:amqhora/src/inflate.dart' hide openInflateContextsForTesting, useInflateBackendForTesting;
import 'package:amqhora/src/testing.dart' show openInflateContextsForTesting, useInflateBackendForTesting;
import 'package:test/test.dart';

/// Writes deflate bit streams by hand (RFC 1951): fields LSB first, Huffman
/// codes MSB first.
final class _Bits {
  final _out = BytesBuilder();
  var _acc = 0, _n = 0;

  void put(int value, int count) {
    for (var i = 0; i < count; i++) {
      _acc |= ((value >> i) & 1) << _n;
      if (++_n == 8) {
        _out.addByte(_acc);
        _acc = _n = 0;
      }
    }
  }

  /// A Huffman code of [length] bits, most significant first.
  void code(int code, int length) {
    for (var i = length - 1; i >= 0; i--) {
      put((code >> i) & 1, 1);
    }
  }

  /// A literal or length symbol of the fixed code.
  void fixedSymbol(int s) {
    if (s < 144) {
      code(0x30 + s, 8);
    } else if (s < 256) {
      code(0x190 + s - 144, 9);
    } else if (s < 280) {
      code(s - 256, 7);
    } else {
      code(0xc0 + s - 280, 8);
    }
  }

  void align() {
    if (_n > 0) put(0, 8 - _n);
  }

  void bytes(List<int> b) {
    align();
    _out.add(b);
  }

  Uint8List done() {
    align();
    return _out.takeBytes();
  }
}

/// A stored block of [data] (at most 65,535 bytes).
void _stored(_Bits w, List<int> data, {required bool last}) {
  w
    ..put(last ? 1 : 0, 1)
    ..put(0, 2)
    ..align()
    ..put(data.length, 16)
    ..put(data.length ^ 0xffff, 16)
    ..bytes(data);
}

Uint8List _random(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

List<int> _all(Iterable<Uint8List> pieces) => [for (final p in pieces) ...p];

void main() {
  tearDown(() => useInflateBackendForTesting(null));

  test('the system zlib is used where there is one, the Dart inflater otherwise', () {
    expect(availableInflateBackends.last, InflateBackend.dart);
    expect(inflateBackend, availableInflateBackends.first);
    if (!Platform.isWindows) expect(availableInflateBackends.first, InflateBackend.zlib);
  });

  for (final backend in InflateBackend.values) {
    group(backend.name, () {
      setUp(() => useInflateBackendForTesting(backend));

      Iterable<Uint8List> run(List<int> data, {bool raw = true, int step = 4096}) =>
          inflateExactly([data], raw: raw, step: step);

      void fails(List<int> data, {bool raw = true, String? reason}) =>
          expect(() => run(data, raw: raw).toList(), throwsA(isA<DamagedArchiveException>()), reason: reason);

      test('stored, fixed and dynamic blocks, raw and zlib', () {
        final text = Uint8List.fromList(List.generate(300000, (i) => 'abcdefghij'.codeUnitAt((i * i) % 10)));
        final cases = {
          'stored': ZLibEncoder(raw: true, level: 0).convert(_random(200000, 1)),
          'fixed': ZLibEncoder(raw: true, strategy: ZLibOption.strategyFixed).convert(text),
          'dynamic': ZLibEncoder(raw: true, level: 9).convert(text),
          'huffman only': ZLibEncoder(raw: true, strategy: ZLibOption.strategyHuffmanOnly).convert(text),
          'rle': ZLibEncoder(raw: true, strategy: ZLibOption.strategyRle).convert(text),
          'empty': ZLibEncoder(raw: true).convert(const []),
        };
        for (final MapEntry(key: name, value: data) in cases.entries) {
          final expected = ZLibDecoder(raw: true).convert(data);
          expect(_all(run(data)), expected, reason: name);
          for (final step in [1, 7, 4096]) {
            expect(_all(inflateExactly([data], raw: true, step: step)), expected, reason: '$name, step $step');
          }
          final pieces = [for (var i = 0; i < data.length; i += 777) data.sublist(i, min(i + 777, data.length))];
          expect(_all(inflateExactly([<int>[], ...pieces, <int>[]], raw: true, step: 4096)), expected, reason: name);
          final z = ZLibEncoder().convert(expected);
          expect(_all(run(z, raw: false)), expected, reason: '$name, zlib');
        }
      });

      test('pieces of output are at most 64 KiB', () {
        final data = ZLibEncoder(raw: true).convert(Uint8List(1 << 20));
        final pieces = run(data).toList();
        expect(pieces.every((p) => p.length <= 65536), isTrue);
        expect(pieces.fold<int>(0, (n, p) => n + p.length), 1 << 20);
      });

      test('back-references across 32 KiB, up to the farthest distance', () {
        final first = _random(32768, 2);
        final w = _Bits();
        _stored(w, first, last: false);
        // a fixed block: length 258 (symbol 285) at distance 32,768 (code
        // 29, 13 extra bits of 8,191), twice, then a literal and the end
        w
          ..put(1, 1)
          ..put(1, 2);
        for (var i = 0; i < 2; i++) {
          w
            ..fixedSymbol(285)
            ..code(29, 5)
            ..put(8191, 13);
        }
        w
          ..fixedSymbol(0x41)
          ..fixedSymbol(256);
        final data = w.done();
        final expected = [...first, ...first.sublist(0, 516), 0x41];
        expect(_all(run(data)), expected);
        expect(ZLibDecoder(raw: true).convert(data), expected);
        // a stream whose output crosses the window many times
        final long = Uint8List.fromList([for (var i = 0; i < 20; i++) ..._random(30000, 3)]);
        final deflated = ZLibEncoder(raw: true, level: 9).convert(long);
        expect(deflated.length, lessThan(100000));
        expect(_all(run(deflated)), long);
      });

      test('overlapping copies: a run from one byte', () {
        final w = _Bits()
          ..put(1, 1)
          ..put(1, 2)
          ..fixedSymbol(0x7a)
          ..fixedSymbol(284) // lengths 227-257: 5 extra bits
          ..put(30, 5) // 257
          ..code(0, 5); // distance 1
        w.fixedSymbol(256);
        expect(_all(run(w.done())), List.filled(258, 0x7a));
      });

      test('damage is found', () {
        Uint8List fixed(void Function(_Bits w) body) {
          final w = _Bits()
            ..put(1, 1)
            ..put(1, 2);
          body(w);
          return w.done();
        }

        // a distance before the start of the output
        fails(
          fixed(
            (w) => w
              ..fixedSymbol(0x61)
              ..fixedSymbol(257)
              ..code(1, 5) // distance 2
              ..fixedSymbol(256),
          ),
          reason: 'too far back',
        );
        // distance codes 30 and 31, length symbols 286 and 287
        fails(
          fixed(
            (w) => w
              ..fixedSymbol(0x61)
              ..fixedSymbol(257)
              ..code(30, 5)
              ..fixedSymbol(256),
          ),
          reason: 'distance code 30',
        );
        fails(
          fixed(
            (w) => w
              ..fixedSymbol(0x61)
              ..code(0xc6, 8) // 286
              ..code(0, 5)
              ..fixedSymbol(256),
          ),
          reason: 'length symbol 286',
        );
        // block type 3
        fails([0x07, 0x00], reason: 'block type 3');
        // a stored block whose lengths do not match
        fails([0x01, 0x01, 0x00, 0x00, 0x00, 0x41], reason: 'stored lengths');
        // a dynamic block with too many length codes (HLIT 30 + 257 = 287)
        fails([0x05 | (30 << 3), 0xe0, 0xff, 0xff], reason: 'HLIT');
        // a dynamic block whose code-length code is over-subscribed: all
        // 19 lengths 1
        final over = _Bits()
          ..put(1, 1)
          ..put(2, 2)
          ..put(0, 5)
          ..put(0, 5)
          ..put(15, 4);
        for (var i = 0; i < 19; i++) {
          over.put(1, 3);
        }
        fails(over.done(), reason: 'over-subscribed');
        // zlib: header, method, dictionary, Adler-32
        final z = ZLibEncoder().convert(_random(1000, 4));
        expect(_all(run(z, raw: false)), _random(1000, 4));
        fails([z[0], z[1] ^ 1, ...z.sublist(2)], raw: false, reason: 'header check');
        fails([0x79, 0x9c ^ 0x00, ...z.sublist(2)], raw: false, reason: 'method 9');
        fails([0x78, 0xbb, ...z.sublist(2)], raw: false, reason: 'preset dictionary');
        fails([...z.sublist(0, z.length - 1), z.last ^ 1], raw: false, reason: 'Adler-32');
        fails(z.sublist(0, z.length - 1), raw: false, reason: 'Adler-32 cut off');
        fails([...z, 0], raw: false, reason: 'data after the Adler-32');
        // nothing at all
        fails([], reason: 'empty raw');
        fails([], raw: false, reason: 'empty zlib');
      });

      test('the stream ends where the data ends', () {
        final data = ZLibEncoder(raw: true).convert(_random(5000, 5));
        for (var cut = 0; cut < data.length; cut++) {
          fails(data.sublist(0, cut), reason: 'cut at $cut');
        }
        fails([...data, 0], reason: 'a byte after the end');
        expect(
          () => inflateExactly(
            [
              data,
              <int>[],
              [0],
            ],
            raw: true,
            step: 4096,
          ).toList(),
          throwsA(isA<DamagedArchiveException>()),
          reason: 'a byte after the end, in the next piece',
        );
      });
    });
  }

  test('both inflaters agree on damaged data', () {
    if (!availableInflateBackends.contains(InflateBackend.zlib)) {
      markTestSkipped('No system zlib');
      return;
    }
    final r = Random(6);
    final sources = [
      ZLibEncoder(raw: true, level: 9).convert(List.generate(3000, (i) => 'hello world '.codeUnitAt(i % 12))),
      ZLibEncoder(raw: true, strategy: ZLibOption.strategyFixed).convert(_random(500, 7)),
      ZLibEncoder(raw: true, level: 0).convert(_random(300, 8)),
      ZLibEncoder(raw: true, level: 6).convert([..._random(2000, 9), ..._random(2000, 9)]),
    ];
    Object outcome(InflateBackend b, List<int> data, bool raw) {
      useInflateBackendForTesting(b);
      try {
        return _all(inflateExactly([data], raw: raw, step: 64));
      } on DamagedArchiveException {
        return 'damaged';
      }
    }

    for (var round = 0; round < 3000; round++) {
      final source = sources[round % sources.length];
      final raw = round % 5 != 0;
      final data = Uint8List.fromList(raw ? source : ZLibEncoder().convert(ZLibDecoder(raw: true).convert(source)));
      for (var k = r.nextInt(3) + 1; k > 0; k--) {
        final at = r.nextInt(data.length);
        data[at] = r.nextBool() ? data[at] ^ (1 << r.nextInt(8)) : r.nextInt(256);
      }
      expect(outcome(InflateBackend.dart, data, raw), outcome(InflateBackend.zlib, data, raw), reason: 'round $round');
    }
  });

  test('a reader stopped partway frees its zlib state', () async {
    if (!availableInflateBackends.contains(InflateBackend.zlib)) {
      markTestSkipped('No system zlib');
      return;
    }
    useInflateBackendForTesting(InflateBackend.zlib);
    final before = openInflateContextsForTesting;
    final data = ZLibEncoder(raw: true).convert(_random(1 << 20, 10));
    void abandon() {
      for (var i = 0; i < 20; i++) {
        final it = inflateExactly([data], raw: true, step: 4096).iterator;
        expect(it.moveNext(), isTrue);
      }
    }

    abandon();
    expect(openInflateContextsForTesting, before + 20);
    // a reader read to the end, or failing, frees at once
    _all(inflateExactly([data], raw: true, step: 4096));
    expect(
      () => inflateExactly([data.sublist(0, 1000)], raw: true, step: 4096).toList(),
      throwsA(isA<DamagedArchiveException>()),
    );
    expect(openInflateContextsForTesting, before + 20);
    // the abandoned ones are freed once collected
    for (var i = 0; i < 200 && openInflateContextsForTesting > before; i++) {
      final garbage = [for (var j = 0; j < 64; j++) Uint8List(1 << 16)];
      expect(garbage, hasLength(64));
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(openInflateContextsForTesting, before);
  });
}
