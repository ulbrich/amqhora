// The tree fix of a merge (step 4): the fast path, which finds every cycle
// in one walk and the nodes to move for depth with a path maximum, decides as
// walking every node's ancestors on each pass does, as the model does (the
// reference in merge_reference.dart), and as the depth fix it replaced
// does. Like `TestFixTreeAsByWalking` and `TestFixTreeAsBefore` in the Go
// library.
import 'dart:math';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/src/testing.dart' show fixTreeForTesting;

import 'merge_reference.dart';
import 'package:test/test.dart';

typedef _Node = ({NodeId id, NodeId? parent, String kind, String name, int changedAt});

/// Random trees with cycles, orphans, chains deeper than the limit and
/// clashing names; now and then without a root.
List<_Node> _randomTree(int seed) {
  final r = Random(seed);
  NodeId randomId(int first) {
    final b = Uint8List(16)..[0] = first;
    for (var i = 8; i < 16; i++) {
      b[i] = r.nextInt(256);
    }
    return NodeId.fromBytes(b);
  }

  // changed at random, as the chain goes, or against it
  final size = 1 + r.nextInt(1200), order = r.nextInt(3);
  // now and then without a root, which a merge refuses (CORRUPT): moves
  // then go to a missing parent
  final withRoot = seed % 7 != 0;
  final ids = <NodeId>[NodeId.root];
  final seen = <NodeId>{NodeId.root};
  final changed = <NodeId, int>{};
  final names = <NodeId, String>{};
  for (var k = 0; k < size; k++) {
    final id = randomId(1);
    if (!seen.add(id)) continue;
    ids.add(id);
    changed[id] = [r.nextInt(5), ids.length, -ids.length][order];
    names[id] = ['a', 'b', 'a (2)'][r.nextInt(3)];
  }
  // chains, with jumps back to a random node (cycles or branches),
  // parents that are not there (orphans) and moves to the root
  final jumps = [1, 5, 30][r.nextInt(3)];
  final nodes = <_Node>[if (withRoot) (id: NodeId.root, parent: null, kind: 'root', name: '', changedAt: 0)];
  var prev = NodeId.root;
  for (final id in ids.skip(1)) {
    var p = prev;
    final x = r.nextInt(1000);
    if (x < jumps) {
      p = ids[r.nextInt(ids.length)];
    } else if (x < jumps + 3) {
      p = randomId(2);
    } else if (x < jumps + 6) {
      p = NodeId.root;
    }
    nodes.add((id: id, parent: p, kind: 'folder', name: names[id]!, changedAt: changed[id]!));
    prev = id;
  }
  return nodes;
}

/// A chain of [depth] folders changed later the deeper they are, plus
/// [leaves] files with smaller IDs, one under each of its lowest folders.
/// Each file is too deep and moves the folder above it.
List<_Node> _chainWithLeaves(int depth, int leaves) {
  NodeId id(int tag, int k) {
    final b = Uint8List(16)..[0] = tag;
    ByteData.sublistView(b).setUint32(12, k);
    return NodeId.fromBytes(b);
  }

  return [
    (id: NodeId.root, parent: null, kind: 'root', name: '', changedAt: 0),
    for (var k = 1; k <= depth; k++)
      (id: id(0x7f, k), parent: k == 1 ? NodeId.root : id(0x7f, k - 1), kind: 'folder', name: '$k', changedAt: k),
    for (var j = 0; j < leaves; j++)
      (id: id(0x10, j), parent: id(0x7f, depth - j), kind: 'file', name: 'f', changedAt: 0),
  ];
}

void main() {
  test('the fast tree fix decides as walking every pass, on random trees', () {
    final kinds = <AmqhoraConflictKind, int>{};
    for (var seed = 0; seed < 150; seed++) {
      final nodes = _randomTree(seed);
      final fast = fixTreeForTesting(nodes),
          slow = fixTreeForTesting(nodes, cyclesAndDepth: fixCyclesAndDepthByWalking);
      expect(fast.conflicts, slow.conflicts, reason: 'seed $seed');
      expect(fast.nodes, slow.nodes, reason: 'seed $seed');
      for (final c in fast.conflicts) {
        kinds[c.kind] = (kinds[c.kind] ?? 0) + 1;
      }
    }
    for (final k in [
      AmqhoraConflictKind.orphaned,
      AmqhoraConflictKind.cycle,
      AmqhoraConflictKind.tooDeep,
      AmqhoraConflictKind.renamed,
    ]) {
      expect(kinds[k], isPositive, reason: '$k');
    }
  });

  test('the tree fix decides as with the depth fix it replaced, on random trees', () {
    final kinds = <AmqhoraConflictKind, int>{};
    for (var seed = 1000; seed < 1300; seed++) {
      final nodes = _randomTree(seed);
      final fast = fixTreeForTesting(nodes), before = fixTreeForTesting(nodes, cyclesAndDepth: fixDepthByPathWalk);
      expect(fast.conflicts, before.conflicts, reason: 'seed $seed');
      expect(fast.nodes, before.nodes, reason: 'seed $seed');
      for (final c in fast.conflicts) {
        kinds[c.kind] = (kinds[c.kind] ?? 0) + 1;
      }
    }
    expect(kinds[AmqhoraConflictKind.tooDeep], isPositive);
    expect(kinds[AmqhoraConflictKind.cycle], isPositive);
    expect(kinds[AmqhoraConflictKind.renamed], isPositive);
  });

  // Walking each file's path up to the root took quadratic time.
  test('the depth fix of a deep chain with leaves is fast', () {
    const depth = 20000, leaves = 10000;
    final nodes = _chainWithLeaves(depth, leaves);
    final watch = Stopwatch()..start();
    final fixed = fixTreeForTesting(nodes);
    final took = watch.elapsed;
    // one per file, then every 255th of the rest of the chain
    expect(fixed.conflicts.length, leaves + (depth - leaves - 1) ~/ 255);
    expect(took, lessThan(const Duration(seconds: 3)));
  });
}
