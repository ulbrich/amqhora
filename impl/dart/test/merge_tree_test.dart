// The tree fix of a merge (step 4): the fast path, which finds every cycle
// in one walk and checks each node's depth once, decides as walking every
// node's ancestors on each pass does, as the model does (the test-only
// oracle of `fixTreeForTesting`). Like `TestFixTreeAsByWalking` in the Go
// library.
import 'dart:math';
import 'dart:typed_data';

import 'package:amqhora/amqhora.dart';
import 'package:amqhora/src/container.dart' show fixTreeForTesting;
import 'package:test/test.dart';

typedef _Node = ({NodeId id, NodeId? parent, String kind, String name, int changedAt});

void main() {
  test('the fast tree fix decides as walking every pass, on random trees', () {
    final kinds = <AmqhoraConflictKind, int>{};
    for (var seed = 0; seed < 150; seed++) {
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
      final fast = fixTreeForTesting(nodes), slow = fixTreeForTesting(nodes, walking: true);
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
}
