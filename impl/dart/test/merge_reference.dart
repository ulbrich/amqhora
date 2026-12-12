// Reference algorithms of merge steps 4, 6 and 8, as the model reads and as
// the library's steps read before their speed-up. They take quadratic time
// or worse and are for the tests only, which compare the library's fast
// steps with them (merge_tree_test.dart, chains_test.dart).
import 'package:amqhora/amqhora.dart';
import 'package:amqhora/src/testing.dart';
import 'package:amqhora/src/validation.dart' show maxDepth;

/// [id]'s ancestors in [t], nearest first, up to and including the first
/// that is missing; at most as many as there are nodes.
List<NodeId> _ancestors(MergeTreeForTesting t, NodeId id) {
  final out = <NodeId>[];
  var p = t.parentOf(id);
  for (var fuel = t.ids.length; fuel > 0 && p != null; fuel--) {
    out.add(p);
    if (!t.contains(p)) break;
    p = t.parentOf(p);
  }
  return out;
}

/// Later time first, then the larger ID (`Merge.later`).
bool _later(int t1, NodeId id1, int t2, NodeId id2) => t1 > t2 || (t1 == t2 && id1.compareTo(id2) > 0);

/// Ascending by time, then ID.
int _compareKeys(int t1, NodeId id1, int t2, NodeId id2) => t1 != t2 ? t1.compareTo(t2) : id1.compareTo(id2);

NodeId _changedLast(MergeTreeForTesting t, List<NodeId> ids) =>
    ids.reduce((x, y) => _later(t.changedAt(y), y, t.changedAt(x), x) ? y : x);

/// The oracle of the merge's cycle and depth fix: moves the nodes on
/// cycles, then those too deep, to the root, one per pass, walking every
/// node's ancestors on each pass, as the model does.
void fixCyclesAndDepthByWalking(MergeTreeForTesting t) {
  for (var fuel = t.ids.length + 1; fuel > 0; fuel--) {
    List<NodeId>? cycle;
    for (final id in t.ids) {
      final up = _ancestors(t, id);
      if (up.contains(id)) {
        cycle = [id, ...up.takeWhile((i) => i != id)];
        break;
      }
    }
    if (cycle == null) break;
    t.moveToRoot(_changedLast(t, cycle), AmqhoraConflictKind.cycle);
  }
  for (var fuel = t.ids.length + 1; fuel > 0; fuel--) {
    List<NodeId>? path;
    for (final id in t.ids) {
      final up = _ancestors(t, id);
      if (up.length > maxDepth) {
        path = [
          for (final i in [id, ...up])
            if (_ancestors(t, i).length >= 2) i,
        ];
        break;
      }
    }
    if (path == null || path.isEmpty) break;
    t.moveToRoot(_changedLast(t, path), AmqhoraConflictKind.tooDeep);
  }
}

/// The merge's cycle fix, then the depth fix the library's replaced: for
/// each node too deep, a walk up its whole path.
void fixDepthByPathWalk(MergeTreeForTesting t) {
  t.fixCycles();
  final count = t.ids.length;
  for (final n in t.ids) {
    // n and its ancestors, up to the first that is missing; depth of
    // path[i] is path.length - 1 - i
    final path = <NodeId>[n];
    for (var p = t.parentOf(n); p != null && path.length <= count; p = t.parentOf(p)) {
      path.add(p);
      if (!t.contains(p)) break;
    }
    var depth = path.length - 1;
    if (depth <= maxDepth) continue;
    // of the nodes not in the root (depth 2 and more), those changed later
    // than every node below them
    final later = <int>[];
    for (var i = 0; i < path.length - 2; i++) {
      final id = path[i];
      if (later.isEmpty || _later(t.changedAt(id), id, t.changedAt(path[later.last]), path[later.last])) {
        later.add(i);
      }
    }
    // the one changed last moves to the root (depth 1), then the one
    // changed last below it, until n is no longer too deep
    while (depth > maxDepth) {
      final i = later.removeLast();
      t.moveToRoot(path[i], AmqhoraConflictKind.tooDeep);
      depth = i + 1;
    }
  }
}

/// A version as the reference of merge steps 6 and 8 changes it.
final class _Version {
  _Version(TestVersion v)
    : id = v.id,
      node = v.node,
      parent = v.parent,
      version = v.version,
      createdAt = v.createdAt,
      deleted = v.deleted;

  final VersionId id;
  final NodeId node;
  VersionId? parent;
  String version;
  final int createdAt;
  final bool deleted;
}

/// What `versionStepsForTesting` does, with merge step 6 and pruning as
/// they read in the model, before the library's speed-up.
({
  Map<VersionId, (String, VersionId?)> versions,
  List<AmqhoraConflict> conflicts,
  List<List<VersionId>> pruned,
  List<(NodeId, NodeId?, String?)> tombstones,
})
versionStepsReference(
  Iterable<TestVersion> input, {
  Map<NodeId, Set<String>> buried = const {},
  List<({NodeId id, int? keep, VersionId? head})> files = const [],
  Set<VersionId> signed = const {},
}) {
  final versions = <VersionId, _Version>{
    for (final v in input.toList()..sort((x, y) => x.id.compareTo(y.id))) v.id: _Version(v),
  };
  final strings = {
    for (final MapEntry(:key, :value) in buried.entries) key: {...value},
  };
  final byFile = <NodeId, List<_Version>>{};
  final conflicts = <AmqhoraConflict>[];
  final tombstones = <(NodeId, NodeId?, String?)>[];

  List<VersionId> ancestors(VersionId? p) {
    final out = <VersionId>[];
    for (var fuel = versions.length; fuel > 0 && p != null; fuel--) {
      out.add(p);
      p = versions[p]?.parent;
    }
    return out;
  }

  List<VersionId> liveAncestors(VersionId? p) {
    final out = <VersionId>[];
    for (var fuel = versions.length; fuel > 0 && p != null; fuel--) {
      final v = versions[p];
      if (v == null) break;
      if (!v.deleted) out.add(v.id);
      p = v.parent;
    }
    return out;
  }

  // `renumber` in the model, as it reads there
  (VersionId?, String, bool) renumber(_Version v) {
    final siblings = byFile[v.node]!.where((w) => w.id != v.id).toList();
    final used = [for (final w in siblings) w.version, ...?strings[v.node]];
    String top() {
      for (var n = 1; n <= used.length + 1; n++) {
        if (!used.contains('$n')) return '$n';
      }
      return '1';
    }

    final p = v.parent == null || v.parent == v.id ? null : versions[v.parent];
    if (p == null) return (null, top(), false);
    final inc = _increment(p.version);
    final hasChild = siblings.any((w) => w.parent == p.id);
    String w;
    if (!hasChild && !used.contains(inc)) {
      w = inc;
    } else {
      var b = 1;
      while (b <= used.length && used.any((u) => u.startsWith('${p.version}.$b.'))) {
        b++;
      }
      w = '${p.version}.$b.1';
    }
    if (w.length <= 255) return (p.id, w, false);
    final chain = [for (final id in ancestors(p.id).takeWhile((id) => id != v.id)) ?versions[id]];
    for (final q in chain) {
      var x = _increment(q.version);
      for (var i = 0; i < used.length && used.contains(x); i++) {
        x = _increment(x);
      }
      if (!used.contains(x) && x.length <= 255) return (q.id, x, true);
    }
    return (null, top(), true);
  }

  // step 6: a version whose string is taken, or that no longer descends
  // from its parent's, gets a new one
  for (final v in versions.values) {
    (byFile[v.node] ??= []).add(v);
  }
  // parents before their children (device clocks may disagree), then the earliest
  final depth = {for (final v in versions.values) v.id: ancestors(v.parent).length};
  final order = versions.values.toList()
    ..sort(
      (x, y) => depth[x.id] != depth[y.id]
          ? depth[x.id]!.compareTo(depth[y.id]!)
          : _compareKeys(x.createdAt, x.id, y.createdAt, y.id),
    );
  for (final v in order) {
    final taken =
        byFile[v.node]!.any(
          (w) => w.id != v.id && w.version == v.version && _later(v.createdAt, v.id, w.createdAt, w.id),
        ) ||
        (strings[v.node]?.contains(v.version) ?? false);
    final parentString = v.parent == null ? null : versions[v.parent]?.version;
    if (!taken && _descendsFrom(parentString, v.version)) continue;
    final (parent, w, long) = renumber(v);
    v
      ..version = w
      ..parent = parent;
    conflicts.add(AmqhoraConflict(long ? AmqhoraConflictKind.tooLong : AmqhoraConflictKind.renumbered, v.id));
  }

  // step 8: pruning (`State.pruned`), then `State.removeVersions`
  final pruned = <List<VersionId>>[];
  for (final f in files) {
    final keep = f.keep;
    var gone = const <VersionId>[];
    if (keep != null) {
      final k = keep < 0 ? 0 : keep;
      final live = (byFile[f.id] ?? const <_Version>[]).where((v) => !v.deleted).toList();
      // versions of other files are never ancestors
      final below = {for (final w in live) ...liveAncestors(w.parent)};
      final kept = {
        for (final anchor in live.where((v) => !below.contains(v.id) || f.head == v.id)) ...[
          anchor.id,
          ...liveAncestors(anchor.parent).take(k),
        ],
      };
      gone = [
        for (final v in live)
          if (!kept.contains(v.id) && !signed.contains(v.id)) v.id,
      ];
    }
    pruned.add(gone);
    if (gone.isEmpty) continue;
    final own = byFile[f.id]!;
    final out = gone.toSet();
    final before = {for (final v in own) v.id: v.parent};
    VersionId? surviving(VersionId? p) {
      for (var fuel = before.length; fuel > 0 && p != null && out.contains(p); fuel--) {
        p = before[p];
      }
      return p;
    }

    for (final id in gone) {
      final v = versions.remove(id)!;
      own.remove(v);
      tombstones.add((id, v.node, v.version));
      (strings[v.node] ??= {}).add(v.version);
    }
    for (final v in own) {
      v.parent = surviving(v.parent);
    }
  }
  return (
    versions: {for (final v in versions.values) v.id: (v.version, v.parent)},
    conflicts: conflicts,
    pruned: pruned,
    tombstones: tombstones,
  );
}

/// `State.descendsFrom`.
bool _descendsFrom(String? parent, String v) {
  if (parent == null) return true;
  final ps = parent.split('.'), vs = v.split('.');
  final k = ps.length - 1;
  for (var i = 0; i < k; i++) {
    if (i >= vs.length || vs[i] != ps[i]) return false;
  }
  if (ps.length > vs.length) return false;
  final order = _compareNumbers(ps[k], vs[k]);
  return ps.length == vs.length ? order < 0 : order <= 0;
}

/// Compares two numbers written as digit strings without leading zeros.
int _compareNumbers(String a, String b) => a.length != b.length ? a.length.compareTo(b.length) : a.compareTo(b);

/// A version string with its last number one larger: `1.2` gives `1.3`,
/// digit by digit, so nothing overflows.
String _increment(String label) {
  final dot = label.lastIndexOf('.');
  final digits = label.substring(dot + 1).codeUnits.toList();
  var i = digits.length - 1;
  for (; i >= 0 && digits[i] == 0x39; i--) {
    digits[i] = 0x30;
  }
  if (i < 0) {
    digits.insert(0, 0x31);
  } else {
    digits[i]++;
  }
  return '${label.substring(0, dot + 1)}${String.fromCharCodes(digits)}';
}
