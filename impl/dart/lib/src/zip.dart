/// A small ZIP reader and writer for export and import: stored and deflated
/// entries, UTF-8 names, no ZIP64 and no encryption.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'inflate.dart';
import 'text.dart';

/// One entry of a ZIP file: a directory (its name ends with `/`) or a file.
final class ZipEntry {
  /// An entry to write: a file with [content], or a directory without.
  ZipEntry(this.name, this.modified, [this.content])
    : isDirectory = content == null,
      size = content?.length ?? 0,
      _pieces = null,
      _method = _stored,
      _crc = 0,
      _compressed = 0,
      _offset = 0,
      _flags = 0,
      _rawName = null;

  /// A file to write whose [size] bytes [pieces] gives, piece by piece, each
  /// time it is called; [ZipWriter] may call it twice. A [FormatException]
  /// if the pieces do not add up to [size].
  ZipEntry.pieces(this.name, this.modified, this.size, Iterable<Uint8List> Function() pieces)
    : isDirectory = false,
      content = null,
      _pieces = pieces,
      _method = _stored,
      _crc = 0,
      _compressed = 0,
      _offset = 0,
      _flags = 0,
      _rawName = null;

  ZipEntry._read(
    this.name,
    this.modified, {
    required this.isDirectory,
    required this.size,
    required int method,
    required int crc,
    required int compressed,
    required int offset,
    required int flags,
    required Uint8List rawName,
  }) : content = null,
       _pieces = null,
       _method = method,
       _crc = crc,
       _compressed = compressed,
       _offset = offset,
       _flags = flags,
       _rawName = rawName;

  /// The path inside the archive, with `/` between the parts.
  final String name;

  /// The time of the last change, in Unix milliseconds (UTC); 0 for an entry
  /// [ZipReader] reads (imports do not keep times).
  final int modified;

  /// The content of a file to write; `null` for a directory and for every
  /// entry [ZipReader] reads (use [ZipReader.read]).
  final Uint8List? content;

  final bool isDirectory;

  /// The size of a file's content; as the archive declares it for an entry
  /// [ZipReader] reads.
  final int size;

  final Iterable<Uint8List> Function()? _pieces;

  final int _method, _crc, _compressed, _offset;

  /// What the directory says of an entry [ZipReader] reads: its flags and
  /// name bytes, which its local header must repeat.
  final int _flags;
  final Uint8List? _rawName;
}

const _localHeader = 0x04034b50, _centralHeader = 0x02014b50, _end = 0x06054b50, _descriptor = 0x08074b50;
// the flags a local header must repeat: encrypted, data descriptor, UTF-8
const _sameFlags = 1 | 8 | _utf8Flag;
const _utf8Flag = 1 << 11, _stored = 0, _deflated = 8;
// the ZIP64 markers: sizes, offsets and the entry count stay below them
const _maxSize = 0xffffffff, _maxEntries = 0xffff;

/// The longest name a ZIP entry can have, in bytes (a 16-bit length).
const _maxName = 0xffff;

/// How much compressed data is read and inflated at a time: deflate expands
/// at most about 1,000 times, so one step gives at most about 4 MiB.
const _step = 4 * 1024;

/// Writes ZIP files entry by entry.
final class ZipWriter {
  /// Creates the file at [path]; fails with a [FileSystemException] if it
  /// exists.
  ZipWriter(String path) : _file = _createExclusive(path);

  static RandomAccessFile _createExclusive(String path) {
    final file = File(path);
    file.createSync(exclusive: true);
    return file.openSync(mode: FileMode.writeOnly);
  }

  final RandomAccessFile _file;
  final _central = BytesBuilder(copy: false);
  var _count = 0;
  var _closed = false;

  /// Adds a file, deflated when that makes it smaller, or a directory. The
  /// content is read, deflated and written piece by piece: the local header
  /// is written first and filled in at the end. If deflating does not make
  /// the content smaller, it is written again, stored.
  void add(ZipEntry entry) {
    final name = utf8.encode(entry.isDirectory ? '${entry.name}/' : entry.name);
    final size = entry.size;
    final content = entry.content;
    final pieces = entry._pieces ?? () => [?content];
    if (name.length > _maxName) {
      throw const FileSystemException('A name is too long for a ZIP file (more than 65,535 bytes)');
    }
    if (size >= _maxSize || ++_count >= _maxEntries) {
      throw const FileSystemException('The export is too large for a ZIP file without ZIP64');
    }
    final (time, date) = _dosTime(entry.modified);
    final offset = _file.positionSync();
    if (offset >= _maxSize) throw const FileSystemException('The export is too large for a ZIP file without ZIP64');
    final extra = _timestampExtra(entry.modified);
    Uint8List header(int signature, {required bool central, required int method, required int crc, required int data}) {
      final b = _Out()
        ..u32(signature)
        ..u16(central ? 0x031e : 20); // made by: Unix, ZIP 3.0
      if (central) b.u16(20); // needed to extract
      b
        ..u16(_utf8Flag)
        ..u16(method)
        ..u16(time)
        ..u16(date)
        ..u32(crc)
        ..u32(data)
        ..u32(size)
        ..u16(name.length)
        ..u16(extra.length);
      if (central) {
        b
          ..u16(0) // comment
          ..u16(0) // disk
          ..u16(0) // internal attributes
          ..u32((entry.isDirectory ? 0x41ed : 0x81a4) << 16) // Unix mode drwxr-xr-x or -rw-r--r--
          ..u32(offset);
      }
      return (b
            ..bytes(name)
            ..bytes(extra))
          .take();
    }

    // a placeholder of the same length, filled in below
    final local = header(_localHeader, central: false, method: _stored, crc: 0, data: 0);
    _file.writeFromSync(local);
    final start = offset + local.length;
    var method = _stored, crc = 0xffffffff, written = 0;
    if (size > 0) {
      // deflated, until it is clearly no smaller than the content
      final sink = _CountingSink(_file, limit: size);
      final deflater = ZLibEncoder(raw: true).startChunkedConversion(sink);
      var read = 0;
      try {
        for (final piece in pieces()) {
          read += piece.length;
          if (read > size) break;
          crc = _crcUpdate(crc, piece);
          deflater.add(piece);
          if (sink.full) break;
        }
      } finally {
        deflater.close();
      }
      if (!sink.full) {
        if (read != size) throw FormatException('The content of ${entry.name} is not $size bytes long');
        method = _deflated;
        written = sink.count;
      } else {
        // stored after all: the content again, over what was deflated
        _file
          ..setPositionSync(start)
          ..truncateSync(start);
        crc = 0xffffffff;
        read = 0;
        for (final piece in pieces()) {
          read += piece.length;
          if (read > size) break;
          crc = _crcUpdate(crc, piece);
          _file.writeFromSync(piece);
        }
        if (read != size) throw FormatException('The content of ${entry.name} is not $size bytes long');
        written = size;
      }
    }
    crc ^= 0xffffffff;
    final end = start + written;
    _file
      ..setPositionSync(offset)
      ..writeFromSync(header(_localHeader, central: false, method: method, crc: crc, data: written))
      ..setPositionSync(end);
    _central.add(header(_centralHeader, central: true, method: method, crc: crc, data: written));
  }

  /// Writes the central directory and closes the file.
  void close() {
    if (_closed) return;
    try {
      final start = _file.positionSync();
      final central = _central.takeBytes();
      if (start >= _maxSize || central.length >= _maxSize) {
        throw const FileSystemException('The export is too large for a ZIP file without ZIP64');
      }
      _file
        ..writeFromSync(central)
        ..writeFromSync(
          (_Out()
                ..u32(_end)
                ..u16(0)
                ..u16(0)
                ..u16(_count)
                ..u16(_count)
                ..u32(central.length)
                ..u32(start)
                ..u16(0))
              .take(),
        );
    } finally {
      abort();
    }
  }

  /// Closes the file without finishing it, after a failure; the caller
  /// deletes it.
  void abort() {
    if (_closed) return;
    _closed = true;
    _file.closeSync();
  }
}

/// Reads a ZIP file: the directory at once, the content of each entry on
/// demand and piece by piece, so a large entry never has to fit in memory.
/// Throws a [FormatException] for a damaged file or one this reader does not
/// support.
final class ZipReader {
  ZipReader(String path) : _file = File(path).openSync() {
    try {
      entries = _readDirectory();
    } catch (_) {
      _file.closeSync();
      rethrow;
    }
  }

  final RandomAccessFile _file;

  /// Where the central directory starts: every entry's data ends before it.
  var _directory = 0;

  /// The entries, in the order of the directory.
  late final List<ZipEntry> entries;

  void close() => _file.closeSync();

  List<ZipEntry> _readDirectory() {
    try {
      final length = _file.lengthSync();
      // the end record is in the last 22 bytes plus a comment of up to 64 KiB
      final tailLength = length < 22 + 0xffff ? length : 22 + 0xffff;
      _file.setPositionSync(length - tailLength);
      final tail = _file.readSync(tailLength);
      var end = -1;
      for (var i = tail.length - 22; i >= 0; i--) {
        if (_In(tail, i).u32() == _end) {
          end = i;
          break;
        }
      }
      if (end < 0) throw const FormatException('Not a ZIP file');
      final e = _In(tail, end + 10);
      final count = e.u16();
      final size = e.u32();
      final start = _directory = e.u32();
      final commentLength = e.u16();
      // one layout only, so that every reader sees the same entries: the end
      // record's comment reaches the end of the file, the directory ends where
      // the end record starts, and (below) the first entry starts the file
      if (end + 22 + commentLength != tail.length) throw const FormatException('Damaged ZIP end record');
      if (start + size != length - tailLength + end) throw const FormatException('The ZIP directory is out of range');
      _file.setPositionSync(start);
      final central = _In(_file.readSync(size), 0);
      final entries = <ZipEntry>[];
      var first = start; // the smallest local header offset
      for (var i = 0; i < count; i++) {
        if (central.u32() != _centralHeader) throw const FormatException('Damaged ZIP directory');
        central.skip(4);
        final flags = central.u16();
        final method = central.u16();
        central.skip(4); // time, date: imports do not keep times
        final crc = central.u32();
        final compressed = central.u32(), uncompressed = central.u32();
        final nameLength = central.u16(), extraLength = central.u16(), commentLength = central.u16();
        central.skip(8);
        final offset = central.u32();
        if (offset < first) first = offset;
        final nameBytes = central.bytes(nameLength);
        final extra = central.bytes(extraLength);
        central.skip(commentLength);
        if (central.remaining < 0) throw const FormatException('Damaged ZIP directory');
        if (flags & 1 != 0) throw const FormatException('Encrypted ZIP entries are not supported');
        if (compressed == _maxSize || uncompressed == _maxSize || offset == _maxSize || _hasZip64(extra)) {
          throw const FormatException('ZIP64 is not supported');
        }
        // without the flag: UTF-8 if it is valid (many tools omit the flag),
        // else Latin-1
        final name = flags & _utf8Flag != 0 ? decodeUtf8(nameBytes) : _utf8OrLatin1(nameBytes);
        if (name.endsWith('/')) {
          // a folder holds no data, and no reader may see a method it lacks
          if ((method != _stored && method != _deflated) || compressed != 0 || uncompressed != 0) {
            throw const FormatException('A ZIP folder entry has data');
          }
          entries.add(
            ZipEntry._read(
              name.substring(0, name.length - 1),
              0,
              isDirectory: true,
              size: 0,
              method: method,
              crc: crc,
              compressed: 0,
              offset: offset,
              flags: flags,
              rawName: nameBytes,
            ),
          );
          continue;
        }
        // what the entry declares is checked before anything is read; its
        // sizes by [check]
        if (method != _stored && method != _deflated) {
          throw FormatException('ZIP compression method $method is not supported');
        }
        entries.add(
          ZipEntry._read(
            name,
            0,
            isDirectory: false,
            size: uncompressed,
            method: method,
            crc: crc,
            compressed: compressed,
            offset: offset,
            flags: flags,
            rawName: nameBytes,
          ),
        );
      }
      // the directory holds exactly the entries the end record counts: a
      // reader that goes by the directory would see other entries
      if (central.remaining != 0) throw const FormatException('The ZIP directory holds more than its entries');
      // nothing in front of the first entry: no prepended data whose offsets
      // other readers would shift
      if (first != 0 && count > 0) throw const FormatException('The ZIP file has data before its first entry');
      return entries;
    } on RangeError {
      throw const FormatException('Damaged ZIP file');
    }
  }

  /// Checks what the directory declares of each entry, before an import
  /// writes anything and after it checked its target: a stored entry as long
  /// as its content, data inside the file and before the directory, a CRC-32
  /// of 0 only for empty content (no other CRC-32 is 0 so rarely), a local
  /// header (and data descriptor) that repeats the directory, and no entry,
  /// its local header, data and data descriptor, reaching into the next one
  /// (also two entries that share a local header). A [FormatException]
  /// otherwise.
  void check() {
    for (final e in entries) {
      if (e.isDirectory) continue;
      if (e._method == _stored && e._compressed != e.size) {
        throw FormatException('The ZIP entry "${e.name}" is damaged');
      }
      if (e._offset + 30 + e._compressed > _directory) {
        throw FormatException('The ZIP entry "${e.name}" is out of range');
      }
      if (e._crc == 0 && e.size > 0) throw FormatException('The ZIP entry "${e.name}" has no CRC-32');
    }
    final order = [...entries]..sort((a, b) => a._offset.compareTo(b._offset));
    for (final (k, e) in order.indexed) {
      final next = k + 1 < order.length ? order[k + 1]._offset : _directory;
      if (_localEnd(e, next) > next) throw FormatException('The ZIP entry "${e.name}" overlaps another');
    }
  }

  /// Where [entry] ends: its local header, data and data descriptor. A
  /// [FormatException] if its local header does not repeat what the
  /// directory says (name, method, the flags in [_sameFlags], and, without a
  /// data descriptor, CRC-32 and sizes), or its data descriptor does not.
  /// Reads at most up to [limit].
  int _localEnd(ZipEntry entry, int limit) {
    Never differs() => throw FormatException('The local header of the ZIP entry "${entry.name}" differs');
    try {
      _file.setPositionSync(entry._offset);
      final h = _In(_file.readSync(30), 0);
      if (h.u32() != _localHeader) throw const FormatException('Damaged ZIP entry');
      h.skip(2);
      final flags = h.u16(), method = h.u16();
      h.skip(4);
      final crc = h.u32(), compressed = h.u32(), uncompressed = h.u32();
      final nameLength = h.u16(), extraLength = h.u16();
      final name = entry._rawName!;
      if (flags & _sameFlags != entry._flags & _sameFlags || method != entry._method) differs();
      if (nameLength != name.length) differs();
      final local = _file.readSync(nameLength);
      for (var i = 0; i < nameLength; i++) {
        if (local[i] != name[i]) differs();
      }
      final end = entry._offset + 30 + nameLength + extraLength + entry._compressed;
      final declared = entry.isDirectory ? 0 : entry.size;
      if (flags & 8 == 0) {
        if (crc != entry._crc || compressed != entry._compressed || uncompressed != declared) differs();
        return end;
      }
      // the descriptor, with or without its signature, repeats the directory
      if (end >= limit) differs();
      _file.setPositionSync(end);
      final d = _file.readSync(16 < limit - end ? 16 : limit - end);
      bool repeats(int at) =>
          d.length >= at + 12 &&
          _In(d, at).u32() == entry._crc &&
          _In(d, at + 4).u32() == entry._compressed &&
          _In(d, at + 8).u32() == declared;
      if (d.length >= 16 && _In(d, 0).u32() == _descriptor && repeats(4)) return end + 16;
      if (repeats(0)) return end + 12;
      differs();
    } on RangeError {
      throw const FormatException('Damaged ZIP entry');
    }
  }

  /// Where the extra field of [entry]'s local header starts, and where its
  /// data starts and ends; a [FormatException] if the local header is not
  /// there.
  (int, int, int) _dataRange(ZipEntry entry) {
    try {
      _file.setPositionSync(entry._offset);
      final header = _In(_file.readSync(30), 0);
      if (header.u32() != _localHeader) throw const FormatException('Damaged ZIP entry');
      header.skip(22);
      final nameLength = header.u16(), extraLength = header.u16();
      final extra = entry._offset + 30 + nameLength;
      return (extra, extra + extraLength, extra + extraLength + entry._compressed);
    } on RangeError {
      throw const FormatException('Damaged ZIP entry');
    }
  }

  /// The content of a file [entry], in pieces of at most a few MiB. Throws a
  /// [FormatException] as soon as it would be longer than the entry declares,
  /// and at the end if it is shorter or its CRC does not match.
  Iterable<Uint8List> read(ZipEntry entry) sync* {
    if (entry.isDirectory) return;
    try {
      final (extra, start, _) = _dataRange(entry);
      _file.setPositionSync(extra);
      if (_hasZip64(_file.readSync(start - extra))) throw const FormatException('ZIP64 is not supported');
      // the shortest deflate stream, of empty content, takes 2 bytes
      if (entry._method == _deflated && entry._compressed < 2) {
        throw FormatException('The ZIP entry "${entry.name}" is damaged');
      }
      if (start + entry._compressed > _directory) {
        throw FormatException('The ZIP entry "${entry.name}" is out of range');
      }
      Iterable<Uint8List> stored() sync* {
        for (var at = start, left = entry._compressed; left > 0;) {
          _file.setPositionSync(at);
          final piece = _file.readSync(left < _step ? left : _step);
          if (piece.isEmpty) throw FormatException('The ZIP entry "${entry.name}" is cut off');
          at += piece.length;
          left -= piece.length;
          yield piece;
        }
      }

      final pieces = entry._method == _deflated ? inflate(stored(), raw: true, size: entry.size) : stored();
      var crc = 0xffffffff, total = 0;
      for (final piece in pieces) {
        crc = _crcUpdate(crc, piece);
        total += piece.length;
        if (total > entry.size) throw FormatException('The ZIP entry "${entry.name}" is longer than it declares');
        yield piece;
      }
      if (total != entry.size || crc ^ 0xffffffff != entry._crc) {
        throw FormatException('The ZIP entry "${entry.name}" is damaged');
      }
    } on RangeError {
      throw FormatException('The ZIP entry "${entry.name}" is damaged');
    }
  }
}

/// Inflates zlib data ([raw]: raw deflate, as in ZIP) that should give
/// exactly [size] bytes, piece by piece. Throws a [FormatException] as soon as
/// the output exceeds [size] (a "zip bomb" stops there), and at the end if
/// the output is shorter or the data is damaged.
///
/// With the system's zlib, data that is cut off before the end of the
/// compressed stream, or goes on after it, is damaged too; [ZLibDecoder],
/// the fallback, does not notice either.
Iterable<Uint8List> inflate(Iterable<List<int>> input, {required bool raw, required int size}) sync* {
  final exact = inflateExactly(input, raw: raw, step: _step);
  if (exact != null) {
    var total = 0;
    for (final piece in exact) {
      total += piece.length;
      if (total > size) throw const FormatException('Compressed data is longer than declared');
      yield piece;
    }
    if (total != size) throw const FormatException('Compressed data is shorter than declared');
    return;
  }
  final out = _BoundedSink(size);
  final sink = ZLibDecoder(raw: raw).startChunkedConversion(out);
  for (final piece in input) {
    for (var i = 0; i < piece.length; i += _step) {
      sink.add(
        piece is Uint8List
            ? Uint8List.sublistView(piece, i, i + _step < piece.length ? i + _step : piece.length)
            : piece.sublist(i, i + _step < piece.length ? i + _step : piece.length),
      );
      yield* out.take();
    }
  }
  sink.close();
  yield* out.take();
  if (out.total != size) throw const FormatException('Compressed data is shorter than declared');
}

/// Collects the output of a decoder and fails once it exceeds a limit.
final class _BoundedSink implements Sink<List<int>> {
  _BoundedSink(this.limit);

  final int limit;
  var total = 0;
  var _pieces = <Uint8List>[];

  @override
  void add(List<int> data) {
    total += data.length;
    if (total > limit) throw const FormatException('Compressed data is longer than declared');
    _pieces.add(data is Uint8List ? data : Uint8List.fromList(data));
  }

  List<Uint8List> take() {
    final taken = _pieces;
    _pieces = [];
    return taken;
  }

  @override
  void close() {}
}

/// The CRC-32 of ZIP (and gzip, PNG).
int crc32(List<int> data) => _crcUpdate(0xffffffff, data) ^ 0xffffffff;

int _crcUpdate(int crc, List<int> data) {
  for (final b in data) {
    crc = _crcTable[(crc ^ b) & 0xff] ^ (crc >>> 8);
  }
  return crc;
}

final _crcTable = Uint32List.fromList([
  for (var n = 0; n < 256; n++)
    () {
      var c = n;
      for (var k = 0; k < 8; k++) {
        c = c & 1 != 0 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
      }
      return c;
    }(),
]);

/// [a] divided by [b] > 0, rounded down (also for negative [a]).
int floorDiv(int a, int b) => a ~/ b - (a % b != 0 && a < 0 ? 1 : 0);

/// The days since 1970-01-01 as a date of the proleptic Gregorian calendar,
/// for any 64-bit count (DateTime covers only ±10^8 days).
(int, int, int) _civilFromDays(int days) {
  final z = days + 719468;
  final era = floorDiv(z, 146097);
  final doe = z - era * 146097;
  final yoe = (doe - doe ~/ 1460 + doe ~/ 36524 - doe ~/ 146096) ~/ 365;
  final doy = doe - (365 * yoe + yoe ~/ 4 - yoe ~/ 100);
  final mp = (5 * doy + 2) ~/ 153;
  final day = doy - (153 * mp + 2) ~/ 5 + 1;
  final month = mp < 10 ? mp + 3 : mp - 9;
  return (yoe + era * 400 + (month <= 2 ? 1 : 0), month, day);
}

/// MS-DOS time and date of Unix milliseconds in UTC. MS-DOS holds the years
/// 1980 to 2107 only, so earlier times are its first moment and later ones
/// its last.
(int, int) _dosTime(int ms) {
  final secs = floorDiv(ms, 1000);
  final (year, month, day) = _civilFromDays(floorDiv(secs, 86400));
  if (year < 1980) return (0, (1 << 5) | 1);
  if (year > 2107) return ((23 << 11) | (59 << 5) | 29, (127 << 9) | (12 << 5) | 31);
  final s = secs % 86400;
  return (((s ~/ 3600) << 11) | ((s ~/ 60 % 60) << 5) | (s % 60 ~/ 2), ((year - 1980) << 9) | (month << 5) | day);
}

/// The "extended timestamp" extra field (0x5455) with the Unix time. The
/// field holds 32 bits: a time outside them keeps its low 32 bits, as other
/// ZIP writers do.
Uint8List _timestampExtra(int ms) =>
    (_Out()
          ..u16(0x5455)
          ..u16(5)
          ..u8(1)
          ..u32(floorDiv(ms, 1000) & 0xffffffff))
        .take();

/// Writes deflated data to a file and counts it; once [limit] bytes would
/// be reached, deflating cannot make the content smaller, and it stops
/// writing ([full]).
final class _CountingSink implements Sink<List<int>> {
  _CountingSink(this._file, {required this.limit});

  final RandomAccessFile _file;
  final int limit;
  var count = 0;
  var full = false;

  @override
  void add(List<int> data) {
    if (full) return;
    if (count + data.length >= limit) {
      full = true;
      return;
    }
    _file.writeFromSync(data);
    count += data.length;
  }

  @override
  void close() {}
}

final class _Out {
  final _b = BytesBuilder();
  void u8(int v) => _b.addByte(v & 0xff);
  void u16(int v) => _b.add([v & 0xff, (v >> 8) & 0xff]);
  void u32(int v) => _b.add([v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff]);
  void bytes(List<int> v) => _b.add(v);
  Uint8List take() => _b.takeBytes();
}

final class _In {
  _In(this._data, this._at);
  final Uint8List _data;
  int _at;
  int get remaining => _data.length - _at;
  int u8() => _data[_at++];
  int u16() => u8() | (u8() << 8);
  int u32() => u16() | (u16() << 16);
  void skip(int n) => _at += n;
  Uint8List bytes(int n) => Uint8List.sublistView(_data, _at, _at += n);
}

/// Whether an extra field holds a ZIP64 record (tag 0x0001).
bool _hasZip64(Uint8List extra) {
  final r = _In(extra, 0);
  while (r.remaining >= 4) {
    final id = r.u16(), size = r.u16();
    if (id == 0x0001) return true;
    r.skip(size);
  }
  return false;
}

String _utf8OrLatin1(List<int> bytes) {
  try {
    return decodeUtf8(bytes);
  } on FormatException {
    return latin1.decode(bytes);
  }
}
