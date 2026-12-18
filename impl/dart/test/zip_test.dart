import 'dart:io';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/src/zip.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A ZIP file of [count] empty stored entries named by number, and [between]
/// the directory and the end record.
Uint8List manyEntries(int count, List<int> between) {
  final out = BytesBuilder(copy: false);
  final directory = BytesBuilder(copy: false);
  void u16(BytesBuilder b, int x) => b.add([x & 0xff, x >> 8 & 0xff]);
  void u32(BytesBuilder b, int x) => b.add([x & 0xff, x >> 8 & 0xff, x >> 16 & 0xff, x >> 24 & 0xff]);
  for (var i = 0; i < count; i++) {
    final name = '$i'.codeUnits;
    final offset = out.length;
    u32(out, 0x04034b50);
    out.add([20, 0, 0, 0, 0, 0, 0, 0, 0x21, 0, ...List.filled(12, 0)]);
    u16(out, name.length);
    u16(out, 0);
    out.add(name);
    u32(directory, 0x02014b50);
    directory.add([20, 3, 20, 0, 0, 0, 0, 0, 0, 0, 0x21, 0, ...List.filled(12, 0)]);
    u16(directory, name.length);
    directory.add(List.filled(8, 0));
    u32(directory, 0x81a4 << 16);
    u32(directory, offset);
    directory.add(name);
  }
  final start = out.length;
  final size = directory.length;
  out.add(directory.takeBytes());
  out.add(between);
  u32(out, 0x06054b50);
  u32(out, 0);
  u16(out, count);
  u16(out, count);
  u32(out, size);
  u32(out, start);
  u16(out, 0);
  return out.takeBytes();
}

void main() {
  // An end record that counts 65,535 entries holds that many when no ZIP64
  // records come before it; with them, the file is refused.
  test('a ZIP file of 65,535 entries', () {
    final dir = Directory.systemTemp.createTempSync('amqhora-zip');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = p.join(dir.path, 'a.zip');
    File(path).writeAsBytesSync(manyEntries(0xffff, const []));
    final r = ZipReader(path);
    expect(r.entries, hasLength(0xffff));
    r.close();
    final zip64 = BytesBuilder()
      ..add([0x50, 0x4b, 0x06, 0x06, ...List.filled(52, 0)])
      ..add([0x50, 0x4b, 0x06, 0x07, ...List.filled(16, 0)]);
    File(path).writeAsBytesSync(manyEntries(0xffff, zip64.takeBytes()));
    expect(() => ZipReader(path), throwsA(isA<DamagedArchiveException>()));
  });
}
