part of 'inflate.dart';

// An inflater in Dart, for where there is no system zlib: deflate (RFC
// 1951), raw or in the zlib format (RFC 1950) with its Adler-32. It fails
// where zlib fails: bad block types, codes that are over-subscribed or
// incomplete, distances before the start of the output, a wrong header or
// checksum; and, unlike `ZLibDecoder`, on data that ends before the end of
// the stream or goes on after it.

/// The longest a back-reference reaches, and the history kept.
const _window = 32768;

/// The longest match.
const _maxMatch = 258;

const _lengthBase = [
  3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, //
  35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
];
const _lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
const _distanceBase = [
  1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, //
  257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
];
const _distanceExtra = [
  0,
  0,
  0,
  0,
  1,
  1,
  2,
  2,
  3,
  3,
  4,
  4,
  5,
  5,
  6,
  6,
  7,
  7,
  8,
  8,
  9,
  9,
  10,
  10,
  11,
  11,
  12,
  12,
  13,
  13,
];

/// The order of the code-length code's lengths in a dynamic block header.
const _codeLengthOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

Never _damaged(String what) => throw DamagedArchiveException('Damaged compressed data: $what');

/// A canonical Huffman code as a table indexed by the next [bits] bits of
/// input (least significant first): each entry is `symbol << 4 | length`,
/// 0 where no code starts with those bits.
final class _Code {
  _Code._(this.table, this.bits);

  /// The code with these code [lengths] (0: the symbol has none). As zlib,
  /// accepts no over-subscribed code, and an incomplete one only if it is a
  /// single code of one bit, or has no codes at all; [complete] (the
  /// code-length code) accepts no incomplete code with codes.
  factory _Code(List<int> lengths, {bool complete = false}) {
    final count = List.filled(16, 0);
    for (final l in lengths) {
      count[l]++;
    }
    var max = 15;
    while (max > 0 && count[max] == 0) {
      max--;
    }
    if (max == 0) return _Code._(Int32List(2), 1); // no codes: any use fails
    var left = 1;
    for (var l = 1; l <= 15; l++) {
      left = (left << 1) - count[l];
      if (left < 0) _damaged('over-subscribed code');
    }
    if (left > 0 && (complete || max != 1)) _damaged('incomplete code');
    // the first code of each length
    final next = List.filled(16, 0);
    for (var l = 1, code = 0; l <= 15; l++) {
      code = (code + (l > 1 ? count[l - 1] : 0)) << 1;
      next[l] = code;
    }
    final table = Int32List(1 << max);
    for (var symbol = 0; symbol < lengths.length; symbol++) {
      final l = lengths[symbol];
      if (l == 0) continue;
      final code = next[l]++;
      var reversed = 0;
      for (var i = 0; i < l; i++) {
        reversed |= ((code >> i) & 1) << (l - 1 - i);
      }
      for (var i = reversed; i < table.length; i += 1 << l) {
        table[i] = symbol << 4 | l;
      }
    }
    return _Code._(table, max);
  }

  final Int32List table;
  final int bits;

  static final fixedLiterals = _Code([for (var s = 0; s < 288; s++) s < 144 ? 8 : (s < 256 ? 9 : (s < 280 ? 7 : 8))]);
  static final fixedDistances = _Code(List.filled(32, 5));
}

final class _DartInflater {
  _DartInflater(Iterable<List<int>> input, this.raw) : _pieces = input.iterator;

  final bool raw;
  final Iterator<List<int>> _pieces;
  List<int> _in = const [];
  var _at = 0;

  /// Bits read but not used, the next one lowest, and how many.
  var _bits = 0, _count = 0;

  /// History and new output: [_window] bytes of history at most, then up to
  /// 64 KiB not yet given out, and room for one more match.
  final _out = Uint8List(_window + _outStep + _maxMatch);
  var _pos = 0, _given = 0, _total = 0;
  var _a = 1, _b = 0;

  /// Moves to the next piece of input that is not empty; `false` at the end.
  bool _more() {
    while (_pieces.moveNext()) {
      final piece = _pieces.current;
      if (piece.isNotEmpty) {
        _in = piece;
        _at = 0;
        return true;
      }
    }
    return false;
  }

  /// Reads input until [n] bits are buffered, or the input ends.
  void _fill(int n) {
    while (_count < n) {
      if (_at == _in.length && !_more()) return;
      _bits |= (_in[_at++] & 0xff) << _count;
      _count += 8;
    }
  }

  /// The next [n] bits (at most 32).
  int _take(int n) {
    if (_count < n) {
      _fill(n);
      if (_count < n) throw const DamagedArchiveException('The compressed data is cut off');
    }
    final value = _bits & ((1 << n) - 1);
    _bits >>= n;
    _count -= n;
    return value;
  }

  /// The next symbol of [code].
  int _symbol(_Code code) {
    if (_count < code.bits) _fill(code.bits);
    final entry = code.table[_bits & ((1 << code.bits) - 1)];
    final length = entry & 15;
    if (entry == 0 || length > _count) {
      // with all of its bits there, no code matches
      if (_count >= code.bits) _damaged('invalid code');
      throw const DamagedArchiveException('The compressed data is cut off');
    }
    _bits >>= length;
    _count -= length;
    return entry >> 4;
  }

  /// The output not given out yet, or `null`; keeps the last [_window]
  /// bytes as history.
  Uint8List? _flush() {
    if (_pos == _given) return null;
    final piece = _out.sublist(_given, _pos);
    if (!raw) _adler(piece);
    if (_pos > _window) {
      _out.setRange(0, _window, _out, _pos - _window);
      _pos = _window;
    }
    _given = _pos;
    return piece;
  }

  void _adler(Uint8List data) {
    var a = _a, b = _b;
    for (var i = 0; i < data.length;) {
      // 5552 bytes cannot overflow before the modulo (zlib's NMAX)
      final end = i + 5552 < data.length ? i + 5552 : data.length;
      for (; i < end; i++) {
        a += data[i];
        b += a;
      }
      a %= 65521;
      b %= 65521;
    }
    _a = a;
    _b = b;
  }

  Iterable<Uint8List> run() sync* {
    if (!raw) {
      final cmf = _take(8), flg = _take(8);
      if ((cmf << 8 | flg) % 31 != 0) _damaged('incorrect header check');
      if (cmf & 15 != 8) _damaged('unknown compression method');
      if (cmf >> 4 > 7) _damaged('invalid window size');
      if (flg & 0x20 != 0) _damaged('needs a preset dictionary');
    }
    var last = false;
    while (!last) {
      last = _take(1) == 1;
      switch (_take(2)) {
        case 0:
          yield* _stored();
        case 1:
          yield* _codes(_Code.fixedLiterals, _Code.fixedDistances);
        case 2:
          final (literals, distances) = _dynamicCodes();
          yield* _codes(literals, distances);
        default:
          _damaged('invalid block type');
      }
    }
    final rest = _flush();
    if (rest != null) yield rest;
    // to the end of the byte
    _bits >>= _count & 7;
    _count -= _count & 7;
    if (!raw) {
      final check = _take(8) << 24 | _take(8) << 16 | _take(8) << 8 | _take(8);
      if (check != (_b << 16 | _a)) _damaged('incorrect data check');
    }
    if (_count > 0 || _at < _in.length || _more()) {
      throw const DamagedArchiveException('Data follows the end of the compressed data');
    }
  }

  Iterable<Uint8List> _stored() sync* {
    _bits >>= _count & 7;
    _count -= _count & 7;
    final length = _take(16);
    if (_take(16) != length ^ 0xffff) _damaged('invalid stored block lengths');
    var left = length;
    // whole bytes still in the bit buffer first
    while (left > 0 && _count > 0) {
      if (_pos - _given >= _outStep) yield _flush()!;
      _out[_pos++] = _take(8);
      left--;
    }
    while (left > 0) {
      if (_pos - _given >= _outStep) yield _flush()!;
      if (_at == _in.length && !_more()) throw const DamagedArchiveException('The compressed data is cut off');
      var n = _in.length - _at;
      if (n > left) n = left;
      final room = _given + _outStep - _pos;
      if (n > room) n = room;
      _out.setRange(_pos, _pos + n, _in, _at);
      _at += n;
      _pos += n;
      left -= n;
    }
    _total += length;
  }

  (_Code, _Code) _dynamicCodes() {
    final literals = _take(5) + 257, distances = _take(5) + 1, codeLengths = _take(4) + 4;
    if (literals > 286 || distances > 30) _damaged('too many length or distance symbols');
    final lengthsOfLengths = List.filled(19, 0);
    for (var i = 0; i < codeLengths; i++) {
      lengthsOfLengths[_codeLengthOrder[i]] = _take(3);
    }
    final lengthCode = _Code(lengthsOfLengths, complete: true);
    final lengths = List.filled(literals + distances, 0);
    for (var i = 0; i < lengths.length;) {
      final symbol = _symbol(lengthCode);
      if (symbol < 16) {
        lengths[i++] = symbol;
        continue;
      }
      final int value, repeat;
      if (symbol == 16) {
        if (i == 0) _damaged('invalid bit length repeat');
        value = lengths[i - 1];
        repeat = 3 + _take(2);
      } else {
        value = 0;
        repeat = symbol == 17 ? 3 + _take(3) : 11 + _take(7);
      }
      if (i + repeat > lengths.length) _damaged('invalid bit length repeat');
      for (var k = 0; k < repeat; k++) {
        lengths[i++] = value;
      }
    }
    if (lengths[256] == 0) _damaged('missing end-of-block code');
    return (_Code(lengths.sublist(0, literals)), _Code(lengths.sublist(literals)));
  }

  Iterable<Uint8List> _codes(_Code literals, _Code distances) sync* {
    final out = _out;
    while (true) {
      // room for a match in the piece
      if (_pos - _given > _outStep - _maxMatch) yield _flush()!;
      final symbol = _symbol(literals);
      if (symbol < 256) {
        out[_pos++] = symbol;
        _total++;
        continue;
      }
      if (symbol == 256) return;
      final l = symbol - 257;
      if (l >= 29) _damaged('invalid literal/length code');
      final length = _lengthBase[l] + (_lengthExtra[l] > 0 ? _take(_lengthExtra[l]) : 0);
      final d = _symbol(distances);
      if (d >= 30) _damaged('invalid distance code');
      final distance = _distanceBase[d] + (_distanceExtra[d] > 0 ? _take(_distanceExtra[d]) : 0);
      if (distance > _total) _damaged('invalid distance too far back');
      var from = _pos - distance;
      final end = _pos + length;
      if (distance >= length) {
        out.setRange(_pos, end, out, from);
        _pos = end;
      } else {
        while (_pos < end) {
          out[_pos++] = out[from++];
        }
      }
      _total += length;
    }
  }
}
