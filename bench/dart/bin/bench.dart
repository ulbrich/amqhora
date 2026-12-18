/// Runs one workload of the Amqhora benchmark on the Dart implementation and
/// prints the result as one line of JSON. The protocol and the workloads are
/// described in ../README.md; the Go and Rust programs do exactly the same.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:crypto/crypto.dart';

// ---------------------------------------------------------------------------
// Deterministic sources, identical in every language

const seed = 0x416d71686f7261; // "Amqhora"

/// The fixed time of the clock, in Unix milliseconds.
const t0 = 1700000000000;
const mediaType = 'application/octet-stream';
const password = 'correct horse battery staple';

/// SplitMix64 on Dart's 64-bit integers, which wrap like Go's and Rust's.
final class SplitMix {
  SplitMix(this.state);
  int state;

  int next() {
    state += 0x9E3779B97F4A7C15;
    var z = state;
    z = (z ^ (z >>> 30)) * 0xBF58476D1CE4E5B9;
    z = (z ^ (z >>> 27)) * 0x94D049BB133111EB;
    return z ^ (z >>> 31);
  }
}

/// [size] bytes of the stream `seed ^ tag << 48 ^ i`: SplitMix64 outputs,
/// little-endian.
Uint8List content(int tag, int i, int size) {
  final r = SplitMix(seed ^ (tag << 48) ^ i);
  final b = Uint8List(size);
  for (var off = 0; off < size; off += 8) {
    final v = r.next();
    for (var j = 0; j < 8 && off + j < size; j++) {
      b[off + j] = (v >>> (8 * j)) & 0xff;
    }
  }
  return b;
}

/// The container's source of random bytes: one SplitMix64 stream.
final class Rng implements RandomSource {
  final SplitMix _r = SplitMix(seed ^ (0xFFFF << 48));
  final List<int> _pending = [];

  @override
  Uint8List bytes(int length) {
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      if (_pending.isEmpty) {
        final v = _r.next();
        for (var j = 0; j < 8; j++) {
          _pending.add((v >>> (8 * j)) & 0xff);
        }
      }
      out[i] = _pending.removeAt(0);
    }
    return out;
  }
}

/// The IDs stream‖n, 8 bytes each, big-endian, n from 1.
final class Ids implements IdSource {
  Ids(this.stream);
  final int stream;
  int n = 0;

  @override
  NodeId next() {
    n++;
    final b = Uint8List(16);
    for (var i = 0; i < 8; i++) {
      b[i] = (stream >>> (8 * (7 - i))) & 0xff;
      b[8 + i] = (n >>> (8 * (7 - i))) & 0xff;
    }
    return NodeId.fromBytes(b);
  }
}

final class FixedClock implements Clock {
  FixedClock(this.ms);
  final int ms;

  @override
  DateTime now() => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
}

/// What a container is created and opened with.
final class Sources {
  Sources(int stream, int ms) : clock = FixedClock(ms), ids = Ids(stream);
  final FixedClock clock;
  final Ids ids;
  final Rng random = Rng();

  AmqhoraContainer create(String path) => createContainerForTesting(path, clock: clock, ids: ids, random: random);
  AmqhoraContainer open(String path) => openContainerForTesting(path, clock: clock, ids: ids, random: random);
}

String folderName(int i) => 'folder-${i.toString().padLeft(3, '0')}';
String fileName(int i) => 'file-${i.toString().padLeft(4, '0')}.bin';

// ---------------------------------------------------------------------------
// The result

late String dir;
late double scale;
String? dumpFile;
final phases = <Map<String, Object>>[];
final sizes = <String, int>{};
final checks = <String>[];
final dumps = <String, Object?>{};

/// [n] times the scale factor, rounded, at least [min].
int scaled(int n, int min) {
  final v = (n * scale + 0.5).floor();
  return v < min ? min : v;
}

String path(String name) => '$dir/$name';

/// Runs [f] and records it as a phase.
T timed<T>(String name, int ops, int bytes, T Function() f) {
  final watch = Stopwatch()..start();
  final v = f();
  _record(name, ops, bytes, watch);
  return v;
}

Future<T> timedAsync<T>(String name, int ops, int bytes, Future<T> Function() f) async {
  final watch = Stopwatch()..start();
  final v = await f();
  _record(name, ops, bytes, watch);
  return v;
}

void _record(String name, int ops, int bytes, Stopwatch watch) {
  watch.stop();
  phases.add({'name': name, 'seconds': watch.elapsedMicroseconds / 1e6, 'ops': ops, if (bytes > 0) 'bytes': bytes});
}

void size(String name, String file) => sizes[name] = File(file).lengthSync();

void takeDump(String name, AmqhoraContainer c) {
  if (dumpFile != null) dumps[name] = dumpForTesting(c);
}

String hashAll(List<Uint8List> parts) {
  final sink = _DigestSink();
  final h = sha256.startChunkedConversion(sink);
  parts.forEach(h.add);
  h.close();
  return sink.value.toString();
}

final class _DigestSink implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

// ---------------------------------------------------------------------------
// Workloads

/// Makes [n] files of 4 KiB with one version each: in the root, or in folders
/// of 100 if [folders] is set. Returns the files and versions.
(List<NodeId>, List<VersionId>) fillFiles(AmqhoraContainer c, int n, {bool folders = false}) {
  final files = <NodeId>[], versions = <VersionId>[];
  var parent = NodeId.root;
  for (var i = 0; i < n; i++) {
    if (folders && i % 100 == 0) parent = c.createFolder(folderName(i ~/ 100));
    final f = c.createFile(fileName(i), into: parent);
    files.add(f);
    versions.add(c.write(f, content(1, i, 4096), mediaType: mediaType));
  }
  return (files, versions);
}

void tree() {
  final p = path('tree.amqhora');
  final c = Sources(1, t0).create(p);
  final folders = scaled(100, 1);
  timed('create', folders * 100, 0, () {
    for (var f = 0; f < folders; f++) {
      final id = c.createFolder(folderName(f));
      for (var j = 0; j < 99; j++) {
        c.createFile(fileName(j), into: id);
      }
    }
  });
  takeDump('tree', c);
  c.close();
  size('container', p);
}

void smallWrites() {
  final p = path('small.amqhora');
  final c = Sources(1, t0).create(p);
  final n = scaled(1000, 1);
  final files = [for (var i = 0; i < n; i++) c.createFile(fileName(i))];
  final data = [for (var i = 0; i < n; i++) content(1, i, 4096)];
  timed('write', n, n * 4096, () {
    for (var i = 0; i < n; i++) {
      c.write(files[i], data[i], mediaType: mediaType);
    }
  });
  takeDump('small', c);
  c.close();
  size('container', p);
}

void history() {
  final p = path('history.amqhora');
  final c = Sources(1, t0).create(p);
  final f = c.createFile('history.bin');
  c.setKeepCopies(f, 10);
  final n = scaled(500, 12);
  final data = [for (var i = 0; i < n; i++) content(3, i, 16384)];
  timed('write', n, n * 16384, () {
    for (final d in data) {
      c.write(f, d, mediaType: mediaType);
    }
  });
  checks.add('versions=${c.versions(f).length}');
  takeDump('history', c);
  c.close();
  size('container', p);
}

/// [block] [times] times, in parts of 64 KiB.
Stream<List<int>> repeated(Uint8List block, int times) async* {
  const part = 64 << 10;
  for (var t = 0; t < times; t++) {
    for (var off = 0; off < block.length; off += part) {
      final end = off + part < block.length ? off + part : block.length;
      yield Uint8List.sublistView(block, off, end);
    }
  }
}

Future<void> large() async {
  final p = path('large.amqhora');
  final c = Sources(1, t0).create(p);
  final mib = scaled(256, 1);
  final block = content(4, 0, 1 << 20);
  final total = mib << 20;
  final f = c.createFile('large.bin');
  await timedAsync('write', 1, total, () => c.writeFrom(f, repeated(block, mib), mediaType: mediaType));
  final read = await timedAsync('read', 1, total, () async {
    var read = 0;
    await for (final part in c.openRead(f)) {
      read += part.length;
    }
    return read;
  });
  checks.add('read_bytes=$read');
  takeDump('large', c);
  c.close();
  size('container', p);
}

void reads() {
  final p = path('reads.amqhora');
  final c = Sources(1, t0).create(p);
  final n = scaled(1000, 1);
  final (files, _) = fillFiles(c, n);
  final got = timed('read', 3 * n, 3 * n * 4096, () {
    final got = <Uint8List>[];
    for (var pass = 0; pass < 3; pass++) {
      for (final f in files) {
        got.add(c.read(f) ?? Uint8List(0));
      }
    }
    return got;
  });
  checks.add('read=${hashAll(got)}');
  takeDump('reads', c);
  c.close();
}

Uint8List rawKey() => content(5, 0, 32);

void encryption() {
  final p = path('encryption.amqhora');
  final c = Sources(1, t0).create(p);
  c.encryption.addKey(rawKey(), label: 'bench');
  final n = scaled(1000, 1);
  final data = [for (var i = 0; i < n; i++) content(1, i, 4096)];
  final files = timed('write', n, n * 4096, () {
    final files = <NodeId>[];
    for (var i = 0; i < n; i++) {
      final f = c.createFile(fileName(i), sealedName: true);
      c.write(f, data[i], mediaType: mediaType, sealing: Sealing.sealed);
      files.add(f);
    }
    return files;
  });
  final got = timed('read', n, n * 4096, () => [for (final f in files) c.read(f) ?? Uint8List(0)]);
  checks.add('read=${hashAll(got)}');
  takeDump('encryption', c);
  c.close();
  size('container', p);
}

void unlock() {
  final p = path('unlock.amqhora');
  final s = Sources(1, t0);
  var c = s.create(p);
  c.encryption.addPassword(password, label: 'bench');
  c.close();
  c = s.open(p);
  timed('unlock', 1, 0, () => c.encryption.unlock(password));
  checks.add('unlocked=${c.encryption.isUnlocked}');
  takeDump('unlock', c);
  c.close();
}

void seal() {
  final p = path('seal.amqhora');
  final c = Sources(1, t0).create(p);
  final n = scaled(1000, 1);
  fillFiles(c, n);
  c.encryption.addKey(rawKey(), label: 'bench');
  timed('seal', 1, n * 4096, () => c.encryption.seal(NodeId.root));
  takeDump('seal', c);
  c.close();
  size('container', p);
}

void signatures() {
  final p = path('signatures.amqhora');
  final c = Sources(1, t0).create(p);
  final n = scaled(1000, 1);
  final (files, versions) = fillFiles(c, n);
  final key = AmqhoraSigningKey(Uint8List.fromList([for (var i = 0; i < 32; i++) i]));
  final sigs = timed(
    'sign',
    n,
    0,
    () => [for (var i = 0; i < n; i++) c.signatures.signVersion(files[i], versions[i], key, signer: 'Bench Signer')],
  );
  final valid = timed('verify', n, 0, () => sigs.where((g) => c.signatures.verify(g) == SignatureStatus.valid).length);
  checks.add('valid=$valid');
  takeDump('signatures', c);
  c.close();
  size('container', p);
}

void exchange() {
  final c = Sources(1, t0).create(path('source.amqhora'));
  final n = scaled(1000, 1);
  fillFiles(c, n, folders: true);
  final formats = [
    ('zip', AmqhoraArchive.zip, 'export.zip'),
    ('sqlar', AmqhoraArchive.sqlar, 'export.sqlar'),
    ('folder', AmqhoraArchive.folder, 'export'),
  ];
  for (final (k, (name, format, file)) in formats.indexed) {
    final out = path(file);
    final exported = timed(
      'export-$name',
      n,
      n * 4096,
      () => c.exchange.exportTo(out, format: format, from: NodeId.root),
    );
    if (format != AmqhoraArchive.folder) size(name, out);
    final d = Sources(10 + k, t0).create(path('import-$name.amqhora'));
    final imported = timed(
      'import-$name',
      n,
      n * 4096,
      () => d.exchange.importFrom(out, format: format, into: NodeId.root),
    );
    checks.add('$name=$exported/$imported');
    takeDump('import-$name', d);
    d.close();
  }
  c.close();
}

void merge() {
  final base = path('base.amqhora');
  final c = Sources(1, t0).create(base);
  final n = scaled(2000, 4);
  final changed = scaled(500, 1);
  final renamed = scaled(100, 1);
  final (files, _) = fillFiles(c, n, folders: true);
  c.close();
  final pathA = path('a.amqhora'), pathB = path('b.amqhora');
  File(base).copySync(pathA);
  File(base).copySync(pathB);
  AmqhoraContainer edit(String p, int stream, int ms, int from, String suffix) {
    final c = Sources(stream, ms).open(p);
    for (var i = from; i < from + changed; i++) {
      c.write(files[i], content(2, i, 4096), mediaType: mediaType);
    }
    final start = 2 * changed + (from ~/ changed) * renamed;
    for (var i = start; i < start + renamed; i++) {
      c.rename(files[i], 'file-${i.toString().padLeft(4, '0')}-$suffix.bin');
    }
    return c;
  }

  final a = edit(pathA, 2, t0 + 1000, 0, 'a');
  final b = edit(pathB, 3, t0 + 2000, changed, 'b');
  final conflicts = timed('merge', 1, 0, () => a.merge(b));
  checks.add('conflicts=${conflicts.length}');
  takeDump('merged', a);
  a.close();
  b.close();
  size('container', pathA);
}

void open() {
  final p = path('open.amqhora');
  final s = Sources(1, t0);
  var c = s.create(p);
  final folders = scaled(100, 1);
  final versions = scaled(1000, 1);
  var written = 0;
  for (var f = 0; f < folders; f++) {
    final id = c.createFolder(folderName(f));
    for (var j = 0; j < 99; j++) {
      final file = c.createFile(fileName(j), into: id);
      if (written < versions) {
        c.write(file, content(1, written, 4096), mediaType: mediaType);
        written++;
      }
    }
  }
  c.close();
  const times = 20;
  timed('open', times, 0, () {
    for (var i = 0; i < times; i++) {
      s.open(p).close();
    }
  });
  c = s.open(p);
  takeDump('open', c);
  c.close();
  size('container', p);
}

void check() {
  final c = Sources(1, t0).create(path('check.amqhora'));
  final n = scaled(1000, 1);
  fillFiles(c, n);
  final problems = timed('check', 1, n * 4096, () => c.maintenance.check(content: true));
  checks.add('problems=${problems.length}');
  takeDump('check', c);
  c.close();
}

final workloads = <String, Future<void> Function()>{
  'tree': () async => tree(),
  'small-writes': () async => smallWrites(),
  'history': () async => history(),
  'large': large,
  'reads': () async => reads(),
  'encryption': () async => encryption(),
  'unlock': () async => unlock(),
  'seal': () async => seal(),
  'signatures': () async => signatures(),
  'exchange': () async => exchange(),
  'merge': () async => merge(),
  'open': () async => open(),
  'check': () async => check(),
};

Never usage() {
  stderr.writeln('usage: bench [-scale f] [-dump file] <workload> <empty folder>');
  exit(2);
}

Future<void> main(List<String> arguments) async {
  scale = 1;
  final rest = <String>[];
  for (var i = 0; i < arguments.length; i++) {
    switch (arguments[i]) {
      case '-scale':
        if (++i >= arguments.length) usage();
        scale = double.tryParse(arguments[i]) ?? usage();
      case '-dump':
        if (++i >= arguments.length) usage();
        dumpFile = arguments[i];
      default:
        rest.add(arguments[i]);
    }
  }
  if (rest.length != 2) usage();
  final run = workloads[rest[0]];
  if (run == null) {
    stderr.writeln('bench: unknown workload "${rest[0]}"');
    exit(2);
  }
  dir = rest[1];
  await run();
  if (dumpFile != null) File(dumpFile!).writeAsStringSync(jsonEncode(dumps));
  print(
    jsonEncode({
      'lang': 'dart',
      'workload': rest[0],
      'scale': scale,
      'phases': phases,
      'sizes': sizes,
      'check': checks,
    }),
  );
}
