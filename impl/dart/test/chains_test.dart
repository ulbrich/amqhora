// The chain walks of merge step 6, merge pruning and pruning after a write or
// keep_copies change, against the code they replaced: the fast versions must
// give the same results on any input, damaged ones included. Like
// `chains_internal_test.go` in the Go library.
import 'dart:math';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/src/chains.dart';
import 'package:amqhora/src/container.dart' show TestVersion, versionStepsForTesting;
import 'package:test/test.dart';

NodeId id(int k) {
  final b = Uint8List(16)..[0] = 1;
  ByteData.sublistView(b).setUint64(8, k);
  return NodeId.fromBytes(b);
}

/// A random parent: none, any (perhaps missing), an earlier one, or the one
/// before.
NodeId? randomParent(Random r, int k, int n) => switch (r.nextInt(12)) {
  0 => null,
  1 => id(r.nextInt(n + 2)),
  2 when k > 0 => id(r.nextInt(k)),
  _ when k > 0 => id(k - 1),
  _ => null,
};

/// keptVersions as it read before the speed-up.
Set<NodeId> keptReference(Map<NodeId, VersionLink> links, int keep, NodeId? head) {
  NodeId? liveAbove(NodeId? p) {
    for (var fuel = links.length; p != null && fuel > 0; fuel--) {
      final link = links[p];
      if (link == null) return null;
      if (!link.deleted) return p;
      p = link.parent;
    }
    return null;
  }

  final notTips = {
    for (final link in links.values)
      if (!link.deleted) ?liveAbove(link.parent),
  };
  final kept = <NodeId>{};
  for (final MapEntry(key: id, value: link) in links.entries) {
    if (link.deleted || (notTips.contains(id) && head != id)) continue;
    kept.add(id);
    var p = link.parent;
    for (var i = 0; i < keep && i < links.length; i++) {
      final above = liveAbove(p);
      if (above == null) break;
      kept.add(above);
      p = links[above]!.parent;
    }
  }
  return kept;
}

/// How removing versions moved parents up before.
Map<NodeId, NodeId?> parentsReference(Map<NodeId, VersionLink> links, Set<NodeId> gone) => {
  for (final MapEntry(key: id, value: link) in links.entries)
    if (!gone.contains(id) && link.parent != null && gone.contains(link.parent))
      id: () {
        var p = link.parent;
        for (var fuel = links.length; p != null && gone.contains(p) && fuel > 0; fuel--) {
          p = links[p]!.parent;
        }
        return p;
      }(),
};

const labels = ['1', '2', '3', '10', '1.1.1', '1.2.1', '2.1.1', '1.1.2', '1.10.1', '1.1.1.1.1', '2.2.1'];

/// Random versions of up to three files: chains, branches, parents in other
/// files, missing parents, cycles, shared strings and equal times.
List<TestVersion> randomVersions(Random r, int n) => [
  for (var k = 0; k < n; k++)
    (
      id: id(k),
      parent: randomParent(r, k, n),
      version: r.nextInt(3) == 0 ? labels[r.nextInt(labels.length)] : '${k + 1}',
      node: id(10000 + (r.nextInt(8) == 0 ? r.nextInt(3) : 0)),
      createdAt: r.nextInt(4),
      deleted: r.nextInt(4) == 0,
    ),
];

/// One file with [n] versions in one chain, every one with the string "1":
/// step 6 renumbers all but the first.
List<TestVersion> chainOfVersions(int n) => [
  for (var k = 0; k < n; k++)
    (id: id(k), node: id(1 << 40), parent: k > 0 ? id(k - 1) : null, version: '1', createdAt: k, deleted: false),
];

void main() {
  test('every skip walk ends where the loop with fuel ends', () {
    final r = Random(3);
    for (var round = 0; round < 400; round++) {
      final n = 1 + r.nextInt(round % 10 == 0 ? 300 : 30);
      final parents = <NodeId, NodeId?>{
        for (var k = 0; k < n; k++)
          id(k): switch (r.nextInt(6)) {
            0 => null,
            1 => id(r.nextInt(n + 3)),
            _ when k > 0 => id(k - 1),
            _ => id(r.nextInt(n)),
          },
      };
      final skipped = {
        for (var k = 0; k < n; k++)
          if (r.nextInt(4) != 0) id(k),
      };
      final fuel = skipped.length + r.nextInt(5);
      final walk = SkipWalk((x) => parents[x], skipped.contains, fuel);
      for (var k = n + 2; k >= 0; k--) {
        NodeId? p = id(k);
        for (var f = fuel; p != null && skipped.contains(p) && f > 0; f--) {
          p = parents[p];
        }
        expect(walk.end(id(k)), p, reason: 'round $round, start $k');
      }
      expect(walk.end(null), isNull);
    }
  });

  test('budgets keep what full walks keep', () {
    final r = Random(5);
    for (var round = 0; round < 300; round++) {
      final n = 1 + r.nextInt(60);
      final up = <NodeId, NodeId?>{
        for (var k = 0; k < n; k++) id(k): r.nextInt(5) == 0 ? id(r.nextInt(n)) : (k > 0 ? id(k - 1) : null),
      };
      final b = Budgets();
      final fast = <NodeId>{}, slow = <NodeId>{};
      for (var i = r.nextInt(20); i > 0; i--) {
        final start = id(r.nextInt(n));
        final steps = r.nextInt(n + 2);
        b.walk(start, steps, (x) => up[x], fast.add);
        NodeId? x = start;
        for (var s = 0; s < steps && x != null; s++) {
          slow.add(x);
          x = up[x];
        }
      }
      expect(fast, slow, reason: 'round $round');
    }
  });

  test('pruning keeps what it kept before, and parents move up the same way', () {
    final r = Random(29);
    var gone = 0;
    for (var round = 0; round < 1000; round++) {
      final n = 1 + r.nextInt(round % 10 == 0 ? 300 : 40);
      final links = <NodeId, VersionLink>{
        for (var k = 0; k < n; k++) id(k): (parent: randomParent(r, k, n), deleted: r.nextInt(3) == 0),
      };
      final keep = switch (r.nextInt(5)) {
        0 => 1 << 62,
        1 => -1,
        _ => r.nextInt(5),
      };
      final head = r.nextInt(4) != 0 ? id(r.nextInt(n + 1)) : null;
      final kept = keptVersions(links, keep, head);
      expect(kept, keptReference(links, keep, head), reason: 'round $round');
      final removed = {
        for (final MapEntry(key: id, value: link) in links.entries)
          if (!link.deleted && !kept.contains(id)) id,
      };
      gone += removed.length;
      expect(newParents(links, removed), parentsReference(links, removed), reason: 'round $round');
    }
    expect(gone, greaterThan(1000));
  });

  test('pruning many tips under a long chain in the trash is fast', () {
    const m = 8000;
    final links = <NodeId, VersionLink>{
      id(0): (parent: null, deleted: false),
      for (var k = 1; k <= m; k++) id(k): (parent: id(k - 1), deleted: true),
      for (var k = 0; k < m; k++) id(1000000 + k): (parent: id(m), deleted: false),
    };
    final watch = Stopwatch()..start();
    final kept = keptVersions(links, 1, id(1000000));
    printOnFailure('$m tips under $m versions in the trash: ${watch.elapsed}');
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    // every tip and the version at the top
    expect(kept.length, m + 1);
    expect(kept, contains(id(0)));
  }, tags: ['slow']);

  test('step 6 with an index of the strings renumbers as the walk over every version did', () {
    final r = Random(17);
    var renumbered = 0;
    for (var round = 0; round < 400; round++) {
      final n = 1 + r.nextInt(round % 10 == 0 ? 300 : 40);
      final versions = randomVersions(r, n);
      final buried = <NodeId, Set<String>>{};
      for (var i = r.nextInt(4); i > 0; i--) {
        (buried[id(10000 + r.nextInt(3))] ??= {}).add(labels[r.nextInt(labels.length)]);
      }
      final fast = versionStepsForTesting(versions, buried: buried);
      final slow = versionStepsForTesting(versions, buried: buried, reference: true);
      expect(fast.versions, slow.versions, reason: 'round $round');
      expect('${fast.conflicts}', '${slow.conflicts}', reason: 'round $round');
      renumbered += fast.conflicts.length;
    }
    expect(renumbered, greaterThan(1000));
  });

  test('step 6 near 255 bytes falls back as the model does, also with the index of the strings', () {
    // strings of 249 to 255 bytes, whose branches and increments are too long
    final long = '1${'.1.1' * 62}';
    final near = [
      long,
      '${long.substring(0, long.length - 1)}9',
      '$long.1.1',
      '$long.1.9',
      '$long.1.99',
      '$long.1.999',
      '$long.2.1',
      '$long.9.1',
      '${long.substring(0, long.length - 4)}.2.1',
      '${long.substring(0, long.length - 4)}.1.2',
      ...labels,
    ];
    final r = Random(31);
    var tooLong = 0;
    for (var round = 0; round < 400; round++) {
      final n = 1 + r.nextInt(round % 10 == 0 ? 200 : 30);
      final versions = [
        for (final v in randomVersions(r, n))
          (
            id: v.id,
            parent: v.parent,
            version: r.nextInt(3) != 0 ? near[r.nextInt(near.length)] : v.version,
            node: v.node,
            createdAt: v.createdAt,
            deleted: v.deleted,
          ),
      ];
      final buried = <NodeId, Set<String>>{};
      for (var i = r.nextInt(4); i > 0; i--) {
        (buried[id(10000 + r.nextInt(3))] ??= {}).add(near[r.nextInt(near.length)]);
      }
      final fast = versionStepsForTesting(versions, buried: buried);
      final slow = versionStepsForTesting(versions, buried: buried, reference: true);
      expect(fast.versions, slow.versions, reason: 'round $round');
      expect('${fast.conflicts}', '${slow.conflicts}', reason: 'round $round');
      for (final MapEntry(key: _, value: (s, _)) in fast.versions.entries) {
        expect(s.length, lessThanOrEqualTo(255));
      }
      tooLong += fast.conflicts.where((c) => c.kind == AmqhoraConflictKind.tooLong).length;
    }
    expect(tooLong, greaterThan(200));
  });

  test('merge pruning removes what walking every chain removed', () {
    final r = Random(23);
    var removed = 0;
    for (var round = 0; round < 400; round++) {
      final n = 1 + r.nextInt(round % 10 == 0 ? 300 : 40);
      final versions = randomVersions(r, n);
      final signed = {
        for (var k = 0; k < n; k++)
          if (r.nextInt(10) == 0) id(k),
      };
      final files = [
        for (var k = 0; k < 3; k++)
          (
            id: id(10000 + k),
            keep: switch (r.nextInt(5)) {
              0 => null,
              1 => 1 << 62,
              _ => r.nextInt(4),
            },
            head: r.nextInt(4) != 0 ? id(r.nextInt(n + 1)) : null,
          ),
      ];
      final fast = versionStepsForTesting(versions, files: files, signed: signed);
      final slow = versionStepsForTesting(versions, files: files, signed: signed, reference: true);
      // step 6 ran the same way (see above); pruning as before
      expect(fast.pruned, slow.pruned, reason: 'round $round');
      expect(fast.versions, slow.versions, reason: 'round $round');
      expect(fast.tombstones, slow.tombstones, reason: 'round $round');
      removed += fast.pruned.fold(0, (n, g) => n + g.length);
    }
    expect(removed, greaterThan(1000));
  });

  test('step 6 and pruning on 20,000 versions in one chain are fast', () {
    const n = 20000;
    final watch = Stopwatch()..start();
    final out = versionStepsForTesting(chainOfVersions(n), files: [(id: id(1 << 40), keep: 3, head: id(n - 1))]);
    printOnFailure('$n versions in one chain: ${watch.elapsed}');
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    expect(out.conflicts.length, n - 1);
    expect(out.versions.length, 4);
    expect(out.versions[id(n - 1)], ('$n', id(n - 2)));
    expect(out.versions[id(n - 4)], ('${n - 3}', null));
  }, tags: ['slow']);
}
