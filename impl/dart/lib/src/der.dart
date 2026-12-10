// Strict DER, read and written: a port of the parts of Go's
// golang.org/x/crypto/cryptobyte that the CMS signatures of README 2.10 use,
// so that this library accepts exactly the encodings the Go implementation
// accepts (definite, minimal lengths; low tag numbers only).
import 'dart:typed_data';

/// ASN.1 tags as the first byte of an element.
abstract final class Tag {
  static const boolean = 0x01;
  static const integer = 0x02;
  static const bitString = 0x03;
  static const octetString = 0x04;
  static const nullTag = 0x05;
  static const oid = 0x06;
  static const enumerated = 0x0a;
  static const utf8String = 0x0c;
  static const sequence = 0x30;
  static const set = 0x31;
  static const numericString = 0x12;
  static const printableString = 0x13;
  static const t61String = 0x14;
  static const ia5String = 0x16;
  static const utcTime = 0x17;
  static const generalizedTime = 0x18;
  static const bmpString = 0x1e;

  /// `[n]` context-specific and constructed.
  static int context(int n) => 0xa0 | n;

  /// `[n]` context-specific and primitive.
  static int contextPrimitive(int n) => 0x80 | n;
}

/// A BIT STRING: its bytes and how many bits of them count.
final class BitString {
  BitString(this.bytes, this.bitLength);
  final Uint8List bytes;
  final int bitLength;

  /// Bit [i], counted from the most significant bit of the first byte; 0
  /// beyond the end.
  int at(int i) {
    if (i < 0 || i >= bitLength) return 0;
    return (bytes[i ~/ 8] >> (7 - i % 8)) & 1;
  }

  /// The bits right-aligned in bytes, as Go's `BitString.RightAlign`.
  Uint8List rightAlign() {
    final shift = 8 - bitLength % 8;
    if (shift == 8 || bytes.isEmpty) return bytes;
    final out = Uint8List(bytes.length);
    out[0] = bytes[0] >> shift;
    for (var i = 1; i < bytes.length; i++) {
      out[i] = ((bytes[i - 1] << (8 - shift)) | (bytes[i] >> shift)) & 0xff;
    }
    return out;
  }
}

/// A cursor over DER bytes, as cryptobyte's `String`: every read checks the
/// encoding strictly and advances; a read that fails returns null (or false)
/// and leaves the cursor somewhere undefined, so callers give up.
final class Der {
  Der(Uint8List bytes) : _b = bytes, _pos = 0, _end = bytes.length;
  Der._(this._b, this._pos, this._end);

  final Uint8List _b;
  int _pos;
  final int _end;

  bool get isEmpty => _pos >= _end;
  int get length => _end - _pos;

  /// The bytes not read yet.
  Uint8List get rest => Uint8List.sublistView(_b, _pos, _end);

  bool peek(int tag) => _pos < _end && _b[_pos] == tag;

  /// Reads an element: (tag, header length, total length), or null.
  (int, int, int)? _header() {
    if (_end - _pos < 2) return null;
    final tag = _b[_pos], lenByte = _b[_pos + 1];
    if (tag & 0x1f == 0x1f) return null; // high tag numbers
    if (lenByte & 0x80 == 0) return (tag, 2, lenByte + 2);
    final lenLen = lenByte & 0x7f;
    if (lenLen == 0 || lenLen > 4 || _end - _pos < 2 + lenLen) return null;
    var len = 0;
    for (var i = 0; i < lenLen; i++) {
      len = (len << 8) | _b[_pos + 2 + i];
    }
    if (len < 128) return null; // should have been short form
    if (len >> ((lenLen - 1) * 8) == 0) return null; // a leading zero octet
    return (tag, 2 + lenLen, 2 + lenLen + len);
  }

  /// Reads any element: its tag and its contents (without the header).
  (int, Der)? readAny() {
    final h = _header();
    if (h == null || _end - _pos < h.$3) return null;
    final start = _pos;
    _pos += h.$3;
    return (h.$1, Der._(_b, start + h.$2, start + h.$3));
  }

  /// Reads any element: its tag and all of its bytes (with the header).
  (int, Uint8List)? readAnyElement() {
    final h = _header();
    if (h == null || _end - _pos < h.$3) return null;
    final start = _pos;
    _pos += h.$3;
    return (h.$1, Uint8List.sublistView(_b, start, start + h.$3));
  }

  /// The contents of an element with [tag].
  Der? read(int tag) {
    final r = readAny();
    return r == null || r.$1 != tag ? null : r.$2;
  }

  /// All bytes of an element with [tag].
  Uint8List? readElement(int tag) {
    final r = readAnyElement();
    return r == null || r.$1 != tag ? null : r.$2;
  }

  bool skip(int tag) => read(tag) != null;

  /// Skips an element with [tag] if it is next; false only if it is there
  /// but broken.
  bool skipOptional(int tag) => !peek(tag) || skip(tag);

  bool? readBoolean() {
    final c = read(Tag.boolean);
    if (c == null || c.length != 1) return null;
    return switch (c._b[c._pos]) {
      0 => false,
      0xff => true,
      _ => null,
    };
  }

  static bool _checkInteger(Der c) {
    if (c.length == 0) return false;
    if (c.length == 1) return true;
    final b0 = c._b[c._pos], b1 = c._b[c._pos + 1];
    return !(b0 == 0 && b1 & 0x80 == 0 || b0 == 0xff && b1 & 0x80 == 0x80);
  }

  /// An INTEGER with [tag] that fits 64 bits, signed.
  int? readInt64({int tag = Tag.integer}) {
    final c = read(tag);
    if (c == null || !_checkInteger(c) || c.length > 8) return null;
    var v = 0;
    for (var i = c._pos; i < c._end; i++) {
      v = (v << 8) | c._b[i];
    }
    final bits = c.length * 8;
    return bits == 64 ? v : v.toSigned(bits);
  }

  /// An INTEGER that is not negative and fits 64 bits (Go's `uint` on a
  /// 64-bit platform, then `<= math.MaxInt`).
  int? readUintAsInt() {
    final c = read(Tag.integer);
    if (c == null || !_checkInteger(c)) return null;
    final n = c.length;
    if (n > 9 || n == 9 && c._b[c._pos] != 0) return null;
    if (c._b[c._pos] & 0x80 != 0) return null;
    var v = BigInt.zero;
    for (var i = c._pos; i < c._end; i++) {
      v = (v << 8) | BigInt.from(c._b[i]);
    }
    return v.bitLength > 63 ? null : v.toInt();
  }

  BigInt? readBigInt() {
    final c = read(Tag.integer);
    if (c == null || !_checkInteger(c)) return null;
    return decodeSigned(Uint8List.sublistView(c._b, c._pos, c._end));
  }

  /// A non-negative INTEGER as big-endian bytes without leading zeros (zero
  /// is one zero byte).
  Uint8List? readUnsignedBytes() {
    final c = read(Tag.integer);
    if (c == null || !_checkInteger(c) || c._b[c._pos] & 0x80 != 0) return null;
    var start = c._pos;
    while (c._end - start > 1 && c._b[start] == 0) {
      start++;
    }
    return Uint8List.sublistView(c._b, start, c._end);
  }

  int? _base128() {
    var ret = 0;
    for (var i = 0; _pos < _end; i++) {
      if (i == 5) return null;
      if (ret >= 1 << (31 - 7)) return null;
      ret <<= 7;
      final b = _b[_pos++];
      if (i == 0 && b == 0x80) return null;
      ret |= b & 0x7f;
      if (b & 0x80 == 0) return ret;
    }
    return null;
  }

  /// An OBJECT IDENTIFIER in dotted form.
  String? readOid() {
    final c = read(Tag.oid);
    if (c == null || c.isEmpty) return null;
    final v = c._base128();
    if (v == null) return null;
    final parts = v < 80 ? [v ~/ 40, v % 40] : [2, v - 80];
    while (!c.isEmpty) {
      final n = c._base128();
      if (n == null) return null;
      parts.add(n);
    }
    return parts.join('.');
  }

  BitString? readBitString() {
    final c = read(Tag.bitString);
    if (c == null || c.isEmpty) return null;
    final padding = c._b[c._pos];
    final bytes = Uint8List.sublistView(c._b, c._pos + 1, c._end);
    if (padding > 7 ||
        bytes.isEmpty && padding != 0 ||
        bytes.isNotEmpty && bytes[bytes.length - 1] & ((1 << padding) - 1) != 0) {
      return null;
    }
    return BitString(bytes, bytes.length * 8 - padding);
  }

  /// A GeneralizedTime as cryptobyte reads it: `YYYYMMDDHHMMSS` and `Z` or
  /// an offset, exactly as Go would write it back.
  DateTime? readGeneralizedTime() {
    final c = read(Tag.generalizedTime);
    if (c == null) return null;
    return parseTime(String.fromCharCodes(c.rest), yearDigits: 4, seconds: true);
  }

  /// A UTCTime as cryptobyte reads it: `YYMMDDHHMM[SS]` and `Z` or an offset;
  /// years 50 to 99 are 1950 to 1999.
  DateTime? readUtcTime() {
    final c = read(Tag.utcTime);
    if (c == null) return null;
    final s = String.fromCharCodes(c.rest);
    final t = parseTime(s, yearDigits: 2, seconds: true) ?? parseTime(s, yearDigits: 2, seconds: false);
    return t;
  }

  static BigInt decodeUnsigned(List<int> bytes) {
    var v = BigInt.zero;
    for (final b in bytes) {
      v = (v << 8) | BigInt.from(b);
    }
    return v;
  }

  static BigInt decodeSigned(Uint8List bytes) {
    final v = decodeUnsigned(bytes);
    if (bytes.isNotEmpty && bytes[0] & 0x80 != 0) return v - (BigInt.one << (bytes.length * 8));
    return v;
  }
}

/// Parses a time as Go's `time.Parse` with the layouts of cryptobyte
/// (`20060102150405Z0700`, `060102150405Z0700`, `0601021504Z0700`) and
/// requires that formatting it again gives the same text. Two-digit years
/// are 1969 to 2068, then 2050 and later lose a century, as cryptobyte does.
DateTime? parseTime(String s, {required int yearDigits, required bool seconds}) {
  final digits = yearDigits + 8 + (seconds ? 2 : 0);
  if (s.length < digits + 1) return null;
  for (var i = 0; i < digits; i++) {
    final c = s.codeUnitAt(i);
    if (c < 0x30 || c > 0x39) return null;
  }
  int num(int from, int n) => int.parse(s.substring(from, from + n));
  var year = num(0, yearDigits);
  if (yearDigits == 2) year += year >= 69 ? 1900 : 2000;
  final p = yearDigits;
  final month = num(p, 2), day = num(p + 2, 2), hour = num(p + 4, 2), minute = num(p + 6, 2);
  final second = seconds ? num(p + 8, 2) : 0;
  if (month < 1 || month > 12 || day < 1 || day > _daysIn(year, month)) return null;
  if (hour > 23 || minute > 59 || second > 59) return null;
  final zone = s.substring(digits);
  var offsetMinutes = 0;
  if (zone != 'Z') {
    // ±hhmm; an offset of zero would be written back as Z
    if (zone.length != 5 || (zone[0] != '+' && zone[0] != '-')) return null;
    for (var i = 1; i < 5; i++) {
      final c = zone.codeUnitAt(i);
      if (c < 0x30 || c > 0x39) return null;
    }
    final hh = int.parse(zone.substring(1, 3)), mm = int.parse(zone.substring(3, 5));
    if (hh > 24 || mm > 59) return null;
    offsetMinutes = (hh * 60 + mm) * (zone[0] == '-' ? -1 : 1);
    if (offsetMinutes == 0) return null;
  }
  var t = DateTime.utc(year, month, day, hour, minute, second).subtract(Duration(minutes: offsetMinutes));
  if (yearDigits == 2) {
    // cryptobyte compares the year in the time's own zone
    final local = t.add(Duration(minutes: offsetMinutes));
    if (local.year >= 2050) {
      final y = local.year - 100;
      // AddDate normalises 29 February of a year that is no leap year
      final back = DateTime.utc(y, local.month, local.day, local.hour, local.minute, local.second);
      t = back.subtract(Duration(minutes: offsetMinutes));
    }
  }
  return t;
}

int _daysIn(int year, int month) {
  const days = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
  if (month == 2 && (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0))) return 29;
  return days[month - 1];
}

// ---------------------------------------------------------------------------
// Writing

const derNull = [0x05, 0x00];

Uint8List derTlv(int tag, List<List<int>> parts) {
  var n = 0;
  for (final p in parts) {
    n += p.length;
  }
  final out = BytesBuilder(copy: false)..addByte(tag);
  if (n < 0x80) {
    out.addByte(n);
  } else if (n < 0x100) {
    out.add([0x81, n]);
  } else if (n < 0x10000) {
    out.add([0x82, n >> 8, n & 0xff]);
  } else {
    out.add([0x83, n >> 16, (n >> 8) & 0xff, n & 0xff]);
  }
  for (final p in parts) {
    out.add(p);
  }
  return out.takeBytes();
}

Uint8List derSeq(List<List<int>> parts) => derTlv(Tag.sequence, parts);

/// A SET OF, its elements sorted as DER requires (X.690 11.6).
Uint8List derSetOf(List<List<int>> parts) => derTlv(Tag.set, sortDer(parts));

/// Sorts as octet strings, the shorter padded with zero octets; stable.
List<List<int>> sortDer(List<List<int>> parts) {
  final s = [for (var i = 0; i < parts.length; i++) (i, parts[i])];
  s.sort((x, y) {
    final c = _derCompare(x.$2, y.$2);
    return c != 0 ? c : x.$1 - y.$1;
  });
  return [for (final e in s) e.$2];
}

int _derCompare(List<int> a, List<int> b) {
  for (var i = 0; i < a.length || i < b.length; i++) {
    final x = i < a.length ? a[i] : 0, y = i < b.length ? b[i] : 0;
    if (x != y) return x - y;
  }
  return a.length - b.length;
}

Uint8List derOid(String dotted) {
  final parts = dotted.split('.').map(int.parse).toList();
  final out = <int>[];
  void base128(int v) {
    final bytes = <int>[v & 0x7f];
    v >>= 7;
    while (v > 0) {
      bytes.insert(0, 0x80 | (v & 0x7f));
      v >>= 7;
    }
    out.addAll(bytes);
  }

  base128(parts[0] * 40 + parts[1]);
  parts.skip(2).forEach(base128);
  return derTlv(Tag.oid, [out]);
}

/// An INTEGER, minimal two's complement.
Uint8List derInt(BigInt v) => derTlv(Tag.integer, [twosComplement(v)]);

List<int> twosComplement(BigInt v) {
  if (v.sign >= 0) {
    final bytes = unsignedBytes(v);
    return bytes[0] & 0x80 != 0 ? [0, ...bytes] : bytes;
  }
  // the fewest bytes whose two's complement holds v
  var n = 1;
  while (v < -(BigInt.one << (n * 8 - 1))) {
    n++;
  }
  final u = (BigInt.one << (n * 8)) + v;
  final bytes = unsignedBytes(u, length: n);
  return bytes;
}

/// Big-endian bytes of a non-negative integer, at least one; left-padded to
/// [length] if given.
Uint8List unsignedBytes(BigInt v, {int? length}) {
  final n = length ?? (v == BigInt.zero ? 1 : (v.bitLength + 7) ~/ 8);
  final out = Uint8List(n);
  var x = v;
  for (var i = n - 1; i >= 0; i--) {
    out[i] = (x & BigInt.from(0xff)).toInt();
    x >>= 8;
  }
  return out;
}

Uint8List derOctets(List<int> b) => derTlv(Tag.octetString, [b]);

/// A time as Go's `encoding/asn1` writes one: UTCTime for 1950 to 2049,
/// else GeneralizedTime; whole seconds, `Z`.
Uint8List derTime(DateTime t) {
  final u = t.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  final rest = '${two(u.month)}${two(u.day)}${two(u.hour)}${two(u.minute)}${two(u.second)}Z';
  if (u.year >= 1950 && u.year < 2050) {
    return derTlv(Tag.utcTime, [two(u.year % 100).codeUnits, rest.codeUnits]);
  }
  return derTlv(Tag.generalizedTime, [u.year.toString().padLeft(4, '0').codeUnits, rest.codeUnits]);
}
