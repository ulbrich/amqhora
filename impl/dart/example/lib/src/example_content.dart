/// The content of the bundled example container, `assets/example.amqhora`.
///
/// Deterministic: with [ExampleClock] and a seeded ID source the same call
/// always produces the same container. `tool/build_example_container.dart`
/// writes the asset with it, and a test checks that the asset is up to date.
///
/// Pure Dart (no Flutter), so the tool script can run it with `dart run`.
library;

import 'dart:convert';
import 'dart:io' show ZLibEncoder;
import 'dart:math';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';

/// The document type of the example container.
const exampleDocumentType = 'application/vnd.amqhora.example';

/// Who created the example container.
const exampleCreatedBy = 'Amqhora example builder';

/// A clock that starts on 1 December 2026, 09:00 UTC, and moves one minute
/// forward on every reading, so that every change has its own time.
final class ExampleClock implements Clock {
  var _now = DateTime.utc(2026, 12, 1, 9);

  @override
  DateTime now() => _now = _now.add(const Duration(minutes: 1));
}

/// The ID source that goes with [ExampleClock]: UUIDv7 with fixed random bits.
IdSource exampleIds(Clock clock) => UuidV7Source(clock: clock, random: Random(7));

/// Fills an empty container with folders, files, versions with branches, the
/// trash, read-only and protected files, app and node properties: something of
/// everything the browser can show.
void fillExampleContainer(AmqhoraContainer c) {
  Uint8List text(String s) => Uint8List.fromList(utf8.encode(s));
  const markdown = 'text/markdown; charset=utf-8';
  const plain = 'text/plain; charset=utf-8';
  const jane = 'Jane Doe <jane@example.com>';
  const sam = 'Sam Lee <sam@example.com>';

  c.properties.set('app.name', 'Amqhora Browser');
  c.properties.set('example.description', 'A small container to explore: folders, versions with branches, the trash.');
  c.properties.set('example.locale', 'en-GB');

  // A README with a short history.
  final readme = c.createFile('README.md');
  c.setKeepCopies(readme, copies: null); // keep every version, not only the branch tips
  c.write(readme, text('# Example container\n'), mediaType: markdown, comment: 'First draft', createdBy: jane);
  c.write(
    readme,
    text(
      '# Example container\n\n'
      'Everything in here was written by the Amqhora library.\n\n'
      '- **Docs** has a file with branched versions.\n'
      '- **Data** has a read-only file.\n'
      '- **Images** has a picture that changed its format.\n'
      '- The trash holds an old folder and a scratch file.\n',
    ),
    mediaType: markdown,
    comment: 'Describe the folders',
    createdBy: jane,
  );

  // Docs: a version tree with branches and a revert.
  final docs = c.createFolder('Docs');
  c.nodeProperties.set(docs, propertyTitle, 'Design documents');
  c.nodeProperties.set(
    docs,
    propertyPurpose,
    'Notes on the design of the container format, one file per topic. Edit them freely; keep old versions.',
  );
  final design = c.createFile('Design notes.md', parent: docs);
  c.setKeepCopies(design, copies: null); // keep every version, not only the branch tips
  final v1 = c.write(
    design,
    text('# Design notes\n\nOne table for files and folders.\n'),
    mediaType: markdown,
    comment: 'Start',
    createdBy: jane,
  );
  c.write(
    design,
    text('# Design notes\n\nOne table for files and folders.\nAn explicit root.\n'),
    mediaType: markdown,
    createdBy: jane,
  );
  final v3 = c.write(
    design,
    text('# Design notes\n\nOne table for files and folders.\nAn explicit root.\nVersions form a tree.\n'),
    mediaType: markdown,
    comment: 'Versions',
    createdBy: jane,
  );
  c.setHead(design, to: v1); // back to "1": the next write starts branch 1.1
  c.write(
    design,
    text('# Design notes\n\nA ZIP archive instead?\n'),
    mediaType: markdown,
    comment: 'Try another idea',
    createdBy: sam,
  );
  c.write(
    design,
    text('# Design notes\n\nA ZIP archive instead? No: edits rewrite everything.\n'),
    mediaType: markdown,
    comment: 'Idea rejected',
    createdBy: sam,
  );
  c.revert(design, to: v3, comment: 'Back to the version tree', createdBy: sam);

  final specs = c.createFolder('Specs', parent: docs);
  final year = c.createFolder('2026', parent: specs);
  final meeting = c.createFile('Meeting 2026-12-01.txt', parent: year);
  c.write(
    meeting,
    text('Present: Jane, Sam\n\n1. Limits are fixed by the format.\n2. Tombstones stay.\n'),
    mediaType: plain,
    createdBy: sam,
  );

  // Data: CSV, and JSON frozen as read-only.
  final data = c.createFolder('Data');
  final csv = c.createFile('measurements.csv', parent: data);
  c.write(
    csv,
    text('time,temperature,humidity\n09:00,18.5,61\n10:00,19.2,58\n11:00,20.4,55\n12:00,21.1,52\n'),
    mediaType: 'text/csv',
    createdBy: sam,
  );
  final config = c.createFile('config.json', parent: data);
  c.setKeepCopies(config, copies: null); // keep every version, not only the branch tips
  c.write(config, text('{\n  "units": "metric",\n  "interval": 3600\n}\n'), mediaType: 'application/json');
  c.write(
    config,
    text('{\n  "units": "metric",\n  "interval": 1800,\n  "sensors": ["t", "h"]\n}\n'),
    mediaType: 'application/json',
    comment: 'Every 30 minutes',
  );
  c.setWritable(config, writable: false);
  final sample = c.createFile('sample.bin', parent: data);
  c.write(
    sample,
    Uint8List.fromList(List.generate(300, (i) => (i * 37 + 11) % 256)),
    mediaType: 'application/octet-stream',
  );

  // Images: a picture that went from an SVG drawing to a PNG.
  final images = c.createFolder('Images');
  final logo = c.createFile('logo', parent: images);
  c.setKeepCopies(logo, copies: null); // keep every version, not only the branch tips
  c.write(
    logo,
    text(
      '<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64">'
      '<circle cx="32" cy="32" r="28" fill="#3f6fd8"/></svg>\n',
    ),
    mediaType: 'image/svg+xml',
    comment: 'Drawing',
  );
  c.write(logo, gradientPng(64, 64), mediaType: 'image/png', comment: 'Rendered as PNG', createdBy: jane);
  final photo = c.createFile('banner.png', parent: images);
  c.write(photo, gradientPng(240, 80, warm: true), mediaType: 'image/png');

  // Protected, empty and trashed nodes.
  final licence = c.createFile('LICENCE.txt');
  c.write(licence, text('CC0 1.0 Universal\n'), mediaType: plain);
  c.setDeletable(licence, deletable: false);
  c.createFile('empty.txt'); // a file without content
  final archive = c.createFolder('Archive');
  final old = c.createFile('old draft.md', parent: archive);
  c.write(old, text('# Old draft\n'), mediaType: markdown);
  c.trash.delete(archive);
  final scratch = c.createFile('scratch.txt');
  c.write(scratch, text('to do: nothing\n'), mediaType: plain);
  c.trash.delete(scratch);
}

/// A small PNG with a colour gradient, encoded by hand (8-bit RGB, no filter).
Uint8List gradientPng(int width, int height, {bool warm = false}) {
  final raw = BytesBuilder();
  for (var y = 0; y < height; y++) {
    raw.addByte(0); // filter type: none
    for (var x = 0; x < width; x++) {
      final a = (255 * x / (width - 1)).round();
      final b = (255 * y / (height - 1)).round();
      raw.add(warm ? [255, a, b ~/ 2] : [a ~/ 2, b, 255]);
    }
  }
  final header = ByteData(13)
    ..setUint32(0, width)
    ..setUint32(4, height)
    ..setUint8(8, 8) // bit depth
    ..setUint8(9, 2); // colour type: RGB
  final png = BytesBuilder()
    ..add([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    ..add(_chunk('IHDR', header.buffer.asUint8List()))
    ..add(_chunk('IDAT', ZLibEncoder(level: 9).convert(raw.takeBytes())))
    ..add(_chunk('IEND', const []));
  return png.takeBytes();
}

List<int> _chunk(String type, List<int> data) {
  final typed = [...ascii.encode(type), ...data];
  final out = ByteData(8 + data.length + 4);
  out.setUint32(0, data.length);
  for (var i = 0; i < typed.length; i++) {
    out.setUint8(4 + i, typed[i]);
  }
  out.setUint32(4 + typed.length, _crc32(typed));
  return out.buffer.asUint8List();
}

int _crc32(List<int> bytes) {
  var crc = 0xFFFFFFFF;
  for (final byte in bytes) {
    crc ^= byte;
    for (var k = 0; k < 8; k++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
    }
  }
  return crc ^ 0xFFFFFFFF;
}
