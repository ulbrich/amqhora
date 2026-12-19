// A read-only open does not check CHECK constraints (SPECIFICATION R10), so
// a row whose values lie outside the schema's domain reaches the reads. Each
// read that touches such a value gives CORRUPT; no read throws anything but an
// AmqhoraException or hands the value on as if it were valid. Every library
// runs the same table (Go: damaged_rows_test.go).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/testing.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

final class DamagedRow {
  const DamagedRow(this.name, this.damage, this.target, this.corrupt, this.ok);
  final String name;
  final List<String> damage;

  /// The node the damage is in: "" (the file f), "d" or "root".
  final String target;

  /// The reads that give CORRUPT, and those that succeed.
  final List<String>? corrupt, ok;
}

const nodeReads = ['node', 'children', 'export', 'merge'];
const rootReads = ['node', 'export', 'merge'];
const versionReads = ['versions', 'merge'];
const contentReads = ['read', 'stream', 'export', 'merge'];
const sigReads = ['sigs', 'verify', 'merge'];
const keyReads = ['keys', 'unlock', 'merge'];

const damagedRows = [
  // nodes
  DamagedRow("a type outside the domain", ["UPDATE nodes SET type = 'weird' WHERE name = 'f'"], "", nodeReads, null),
  DamagedRow("is_writable 2", ["UPDATE nodes SET is_writable = 2 WHERE name = 'f'"], "", nodeReads, null),
  DamagedRow("is_writable -1", ["UPDATE nodes SET is_writable = -1 WHERE name = 'f'"], "", nodeReads, null),
  DamagedRow("is_deletable 2", ["UPDATE nodes SET is_deletable = 2 WHERE name = 'f'"], "", nodeReads, null),
  DamagedRow("keep_copies -1", ["UPDATE nodes SET keep_copies = -1 WHERE name = 'f'"], "", nodeReads, null),
  DamagedRow("a name that is a number", ["UPDATE nodes SET name = 5 WHERE name = 'f'"], "", nodeReads, null),
  DamagedRow("a name that is a real", ["UPDATE nodes SET name = 1.5 WHERE name = 'f'"], "", nodeReads, null),
  DamagedRow("an empty name", ["UPDATE nodes SET name = '' WHERE name = 'f'"], "", nodeReads, null),
  DamagedRow("a name with a slash", ["UPDATE nodes SET name = 'a/b' WHERE name = 'f'"], "", nodeReads, null),
  DamagedRow("the name ..", ["UPDATE nodes SET name = '..' WHERE name = 'f'"], "", nodeReads, null),
  DamagedRow(
    "a name with a line feed",
    ["UPDATE nodes SET name = 'a' || char(10) || 'b' WHERE name = 'f'"],
    "",
    nodeReads,
    null,
  ),
  DamagedRow(
    "a name of 256 bytes",
    ["UPDATE nodes SET name = printf('%.256c', 'n') WHERE name = 'f'"],
    "",
    nodeReads,
    null,
  ),
  DamagedRow(
    "a sealed name without name_mac",
    ["UPDATE nodes SET name = x'0102' WHERE name = 'f'"],
    "",
    nodeReads,
    null,
  ),
  DamagedRow(
    "a sealed name with a name_mac of 1 byte",
    ["UPDATE nodes SET name = x'0102', name_mac = x'01' WHERE name = 'f'"],
    "",
    nodeReads,
    null,
  ),
  DamagedRow(
    "a plain name with a name_mac",
    ["UPDATE nodes SET name_mac = zeroblob(32) WHERE name = 'f'"],
    "",
    nodeReads,
    null,
  ),
  DamagedRow(
    "a node ID of 1 byte",
    ["UPDATE nodes SET id = x'01' WHERE name = 'f'"],
    "",
    ["children", "export", "merge"],
    null,
  ),
  DamagedRow(
    "a folder without a parent",
    ["UPDATE nodes SET parent_id = NULL WHERE name = 'd'"],
    "d",
    ["node", "merge"],
    null,
  ),
  DamagedRow(
    "a folder with a head",
    ["UPDATE nodes SET head_version_id = (SELECT head_version_id FROM nodes WHERE name = 'f') WHERE name = 'd'"],
    "d",
    nodeReads,
    null,
  ),
  DamagedRow(
    "a folder with keep_copies 5",
    ["UPDATE nodes SET keep_copies = 5 WHERE name = 'd'"],
    "d",
    nodeReads,
    null,
  ),
  DamagedRow("a root in the trash", ["UPDATE nodes SET deleted_at = 1 WHERE type = 'root'"], "root", rootReads, null),
  DamagedRow("a root with a name", ["UPDATE nodes SET name = 'r' WHERE type = 'root'"], "root", rootReads, null),
  DamagedRow(
    "times at the limits of 64 bits",
    [
      "UPDATE nodes SET created_at = 9223372036854775807, updated_at = -9223372036854775808, "
          "changed_at = 9223372036854775807, deleted_at = -9223372036854775808 WHERE name = 'g2'",
      "UPDATE nodes SET created_at = -9223372036854775808, updated_at = 9223372036854775807, "
          "changed_at = -9223372036854775808 WHERE name = 'f'",
      "UPDATE versions SET created_at = 9223372036854775807, deleted_at = -9223372036854775808 "
          "WHERE parent_id IS NULL",
    ],
    "",
    null,
    ["node", "children", "versions", "read", "merge"],
  ),
  // versions
  DamagedRow("a version 1.0", ["UPDATE versions SET version = '1.0' WHERE parent_id IS NULL"], "", versionReads, null),
  DamagedRow("a version x", ["UPDATE versions SET version = 'x' WHERE parent_id IS NULL"], "", versionReads, null),
  DamagedRow("a media type without a slash", ["UPDATE versions SET media_type = 'text'"], "", versionReads, null),
  DamagedRow("a comment that is a number", ["UPDATE versions SET comment = 5"], "", versionReads, null),
  DamagedRow(
    "a comment of 64 KiB + 1",
    ["UPDATE versions SET comment = printf('%.65537c', 'c')"],
    "",
    versionReads,
    null,
  ),
  DamagedRow("an author that is a number", ["UPDATE versions SET created_by = 5"], "", versionReads, null),
  DamagedRow(
    "an author of 1 KiB + 1",
    ["UPDATE versions SET created_by = printf('%.1025c', 'a')"],
    "",
    versionReads,
    null,
  ),
  // blobs and chunks
  DamagedRow(
    "a blob of size -1",
    ["UPDATE blobs SET size = -1"],
    "",
    ["versions", "read", "stream", "export", "merge"],
    null,
  ),
  DamagedRow(
    "a hash of 1 byte",
    [
      "UPDATE blob_chunks SET blob_hash = x'01' WHERE blob_hash = (SELECT blob_hash FROM versions WHERE parent_id IS NULL)",
      "UPDATE blobs SET hash = x'01' WHERE hash = (SELECT blob_hash FROM versions WHERE parent_id IS NULL)",
      "UPDATE versions SET blob_hash = x'01' WHERE parent_id IS NULL",
    ],
    "",
    versionReads,
    null,
  ),
  DamagedRow("a compression outside the domain", ["UPDATE blobs SET compression = 'gzip'"], "", contentReads, null),
  DamagedRow(
    "an encryption outside the domain",
    ["UPDATE blobs SET encryption = 'rot13'"],
    "",
    ["versions", "read", "stream", "export", "merge"],
    null,
  ),
  DamagedRow("a chunk with seq -1", ["UPDATE blob_chunks SET seq = -1"], "", contentReads, null),
  DamagedRow("a chunk of size 0", ["UPDATE blob_chunks SET size = 0"], "", contentReads, null),
  DamagedRow("a chunk of size -1", ["UPDATE blob_chunks SET size = -1"], "", contentReads, null),
  DamagedRow("a chunk of 64 MiB + 1", ["UPDATE blob_chunks SET size = 67108865"], "", contentReads, null),
  // properties
  DamagedRow("an empty node property key", ["UPDATE node_properties SET key = ''"], "", ["props", "merge"], null),
  DamagedRow(
    "a node property key of 256 bytes",
    ["UPDATE node_properties SET key = printf('%.256c', 'k')"],
    "",
    ["props", "merge"],
    null,
  ),
  DamagedRow(
    "a node property of 64 KiB + 1",
    ["UPDATE node_properties SET value = printf('%.65537c', 'v')"],
    "",
    ["props", "merge"],
    null,
  ),
  DamagedRow(
    "an empty container property key",
    ["UPDATE container_properties SET key = ''"],
    "",
    ["cprops", "merge"],
    null,
  ),
  DamagedRow(
    "a container property of 64 KiB + 1",
    ["UPDATE container_properties SET value = printf('%.65537c', 'v')"],
    "",
    ["cprops", "merge"],
    null,
  ),
  // previews
  DamagedRow("a preview of 8 px", ["UPDATE previews SET max_px = 8"], "", ["previews", "merge"], null),
  DamagedRow("a preview as GIF", ["UPDATE previews SET media_type = 'image/gif'"], "", ["previews", "merge"], null),
  DamagedRow(
    "a preview's encryption outside the domain",
    ["UPDATE previews SET encryption = 'rot13'"],
    "",
    ["previews", "merge"],
    null,
  ),
  // signatures
  DamagedRow("a signature's scope outside the domain", ["UPDATE signatures SET scope = 'file'"], "", sigReads, null),
  DamagedRow("a signature's scheme outside the domain", ["UPDATE signatures SET scheme = 'rsa'"], "", sigReads, null),
  DamagedRow("a container signature with a version", ["UPDATE signatures SET scope = 'container'"], "", sigReads, null),
  DamagedRow(
    "an ed25519 public key of 31 bytes",
    ["UPDATE signatures SET public_key = substr(public_key, 2)"],
    "",
    sigReads,
    null,
  ),
  DamagedRow(
    "an ed25519 signature of 63 bytes",
    ["UPDATE signatures SET signature = substr(signature, 2)"],
    "",
    sigReads,
    null,
  ),
  DamagedRow("a signer of 1 KiB + 1", ["UPDATE signatures SET signer = printf('%.1025c', 's')"], "", sigReads, null),
  // tombstones
  DamagedRow("a tombstone's kind outside the domain", ["UPDATE tombstones SET kind = 'file'"], "", ["merge"], null),
  DamagedRow("a version tombstone without a file", ["UPDATE tombstones SET kind = 'version'"], "", ["merge"], null),
  DamagedRow("a node tombstone with a file", ["UPDATE tombstones SET node_id = id"], "", ["merge"], null),
  DamagedRow("a tombstone ID of 1 byte", ["UPDATE tombstones SET id = x'01'"], "", ["merge"], null),
  // extension tables
  DamagedRow(
    "an extension table name outside the domain",
    ["UPDATE extension_tables SET name = 'Notes'"],
    "",
    ["ext", "merge"],
    null,
  ),
  DamagedRow("an empty extension purpose", ["UPDATE extension_tables SET purpose = ''"], "", ["ext", "merge"], null),
  DamagedRow("an empty extension owner", ["UPDATE extension_tables SET owner = ''"], "", ["ext", "merge"], null),
  // encryption keys
  DamagedRow("a kdf outside the domain", ["UPDATE encryption_keys SET kdf = 'scrypt'"], "", keyReads, null),
  DamagedRow("argon2id without kdf_params", ["UPDATE encryption_keys SET kdf = 'argon2id'"], "", keyReads, null),
  DamagedRow("raw with kdf_params", ["UPDATE encryption_keys SET kdf_params = '{}'"], "", keyReads, null),
  DamagedRow("a wrapping ID of 1 byte", ["UPDATE encryption_keys SET id = x'01'"], "", keyReads, null),
  DamagedRow("a key ID of 1 byte", ["UPDATE encryption_keys SET key_id = x'01'"], "", keyReads, null),
  DamagedRow(
    "a key label of 1 KiB + 1",
    ["UPDATE encryption_keys SET label = printf('%.1025c', 'l')"],
    "",
    keyReads,
    null,
  ),
];

/// The reads of each case; a read the case does not name may succeed or
/// fail with any of the format's codes.
const allReads = [
  'node', 'children', 'versions', 'read', 'stream', 'export', 'merge', 'check', 'dump', 'props', //
  'cprops', 'previews', 'sigs', 'verify', 'keys', 'unlock', 'ext',
];

String outcome(void Function() read) {
  try {
    read();
    return 'ok';
  } on AmqhoraException catch (e) {
    return e.code.value;
  } catch (e) {
    return 'ERR($e)';
  }
}

/// Runs [damage] with CHECK constraints, foreign keys and the triggers set
/// aside, then puts the triggers back.
void damageRows(String path, List<String> damage) {
  final db = sqlite3.open(path);
  try {
    final triggers = db.select("SELECT name, sql FROM sqlite_schema WHERE type = 'trigger'");
    db
      ..execute('PRAGMA foreign_keys = 0')
      ..execute('PRAGMA ignore_check_constraints = 1');
    for (final t in triggers) {
      db.execute('DROP TRIGGER ${t['name']}');
    }
    damage.forEach(db.execute);
    for (final t in triggers) {
      db.execute(t['sql'] as String);
    }
  } finally {
    db.close();
  }
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('amqhora-damaged-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('damaged rows opened read-only', () {
    final base = p.join(dir.path, 'base.amqhora'), empty = p.join(dir.path, 'empty.amqhora');
    createContainer(base).close();
    File(base).copySync(empty); // the same container, for merges that read every row
    final c = openContainer(base);
    final d = c.createFolder('d');
    final f = c.createFile('f', into: d);
    c.write(f, utf8.encode('one'), mediaType: 'text/plain', comment: 'c', author: 'a');
    final head = c.write(f, utf8.encode('two'));
    c.nodeProperties.set(f, 'k', 'v');
    c.properties.set('ck', 'cv');
    c.previews.set(f, Uint8List.fromList([...'\x89PNG\r\n\x1a\n'.codeUnits, ...'t'.codeUnits]), maxPx: 64);
    final sig = c.signatures.signVersion(f, head, AmqhoraSigningKey(Uint8List(32)), signer: 's');
    c.extensions.register('x_notes', purpose: 'notes', owner: 'app');
    final g = c.createFile('g');
    c.trash
      ..delete(g)
      ..purge(g);
    c.trash.delete(c.createFile('g2'));
    final key = Uint8List(32);
    c.encryption.addKey(key, label: 'app');
    c.close();

    final targets = {'': (f, d), 'd': (d, NodeId.root), 'root': (NodeId.root, NodeId.root)};
    final failures = <String>[];
    for (final (i, tc) in damagedRows.indexed) {
      final path = p.join(dir.path, 'damaged-$i.amqhora');
      File(base).copySync(path);
      damageRows(path, tc.damage);
      final (node, parent) = targets[tc.target]!;
      final r = openContainer(path, readOnly: true);
      final reads = <String, void Function()>{
        'node': () => r.node(node),
        'children': () => r.children(parent),
        'versions': () => r.versions(f),
        'read': () => r.read(f),
        'stream': () {
          final reader = r.openReader(f);
          while (reader.nextChunk() != null) {}
        },
        'export': () {
          final out = p.join(dir.path, 'export-$i.zip');
          try {
            r.exchange.exportTo(out, format: AmqhoraArchive.zip);
          } finally {
            if (File(out).existsSync()) File(out).deleteSync();
          }
        },
        // into a copy that holds only the root, so that the merge reads every row
        'merge': () {
          final from = openContainer(path, readOnly: true);
          try {
            from.encryption.unlockWithKey(key);
            final into = p.join(dir.path, 'into-$i.amqhora');
            File(empty).copySync(into);
            final w = openContainer(into);
            try {
              w.merge(from);
            } finally {
              w.close();
            }
          } finally {
            from.close();
          }
        },
        'check': () => r.maintenance.check(content: true),
        'dump': () => dumpForTesting(r),
        'props': () => r.nodeProperties.all(f),
        'cprops': () => r.properties.all,
        'previews': () => r.previews.all(f),
        'sigs': () => r.signatures.all,
        'verify': () => r.signatures.verify(sig),
        'keys': () => r.encryption.keys,
        'unlock': () => r.encryption.unlockWithKey(key),
        'ext': () => r.extensions.all,
      };
      for (final name in allReads) {
        final got = outcome(reads[name]!);
        if (tc.corrupt?.contains(name) ?? false) {
          if (got != 'CORRUPT') failures.add('${tc.name}: $name: $got, want CORRUPT');
        } else if (tc.ok?.contains(name) ?? false) {
          if (got != 'ok') failures.add('${tc.name}: $name: $got, want success');
        } else if (got.startsWith('ERR')) {
          failures.add('${tc.name}: $name: $got, want success or one of the format\'s codes');
        }
      }
      r.close();
    }
    expect(failures, isEmpty, reason: failures.join('\n'));
  });
}
