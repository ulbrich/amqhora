// Walks up chains of parent links (versions above versions) for many
// starting points at once, in near-linear time in all.
//
// Untrusted files may hold cycles; every walk here ends where a walk with a
// fuel bound would end, so results do not depend on the shortcut.
import 'node_id.dart';

/// What is known about a node the walk skips: the walk from it leaves the
/// skipped nodes at [exit] (null: at the top of the chain), or, with
/// [cycle] set, reaches that cycle at its node [index] after [dist] steps and
/// never leaves it.
typedef _Seen = ({NodeId? exit, int? cycle, int index, int dist});

/// Where a walk ends that goes up while the node is one to skip, for at most
/// `fuel` steps: the result of
///
/// ```dart
/// while (p != null && skip(p) && fuel > 0) {
///   p = parent(p);
///   fuel--;
/// }
/// ```
///
/// for every start, with each node visited once over all starts. `fuel` must
/// be at least the number of nodes `skip` holds for, so only a cycle of
/// skipped nodes runs out of it.
final class SkipWalk {
  SkipWalk(this._parent, this._skip, this._fuel);

  final NodeId? Function(NodeId) _parent;
  final bool Function(NodeId) _skip;
  final int _fuel;
  final _seen = <NodeId, _Seen>{};
  final _cycles = <List<NodeId>>[];

  /// Where the walk from [start] ends.
  NodeId? end(NodeId? start) {
    if (start == null || !_skip(start) || _fuel <= 0) return start;
    if (!_seen.containsKey(start)) _explore(start);
    final seen = _seen[start]!;
    final cycle = seen.cycle;
    if (cycle == null) return seen.exit;
    // fuel steps from start: dist of them reach the cycle
    final c = _cycles[cycle];
    return c[(seen.index + _fuel - (seen.dist < _fuel ? seen.dist : _fuel)) % c.length];
  }

  void _explore(NodeId s) {
    final path = <NodeId>[];
    final onPath = <NodeId, int>{};
    NodeId? x = s;
    NodeId? known; // the walk reached a node an earlier walk saw
    var loop = -1; // the walk came back to this index of its own path
    while (x != null && _skip(x)) {
      if (_seen.containsKey(x)) {
        known = x;
        break;
      }
      final i = onPath[x];
      if (i != null) {
        loop = i;
        break;
      }
      onPath[x] = path.length;
      path.add(x);
      x = _parent(x);
    }
    final n = path.length;
    if (known != null) {
      final k = _seen[known]!;
      for (var i = 0; i < n; i++) {
        _seen[path[i]] = k.cycle == null ? k : (exit: null, cycle: k.cycle, index: k.index, dist: k.dist + (n - i));
      }
    } else if (loop >= 0) {
      final cycle = _cycles.length;
      _cycles.add(path.sublist(loop));
      for (var i = 0; i < n; i++) {
        _seen[path[i]] = i >= loop
            ? (exit: null, cycle: cycle, index: i - loop, dist: 0)
            : (exit: null, cycle: cycle, index: 0, dist: loop - i);
      }
    } else {
      // it left the skipped nodes at x
      for (final id in path) {
        _seen[id] = (exit: x, cycle: null, index: 0, dist: 0);
      }
    }
  }
}

/// Marks up to `steps` nodes above a start for many starts: a walk stops
/// where an earlier one passed with at least as many steps left, so each node
/// is passed only when that count grows.
final class Budgets {
  final _best = <NodeId, int>{};

  /// Calls [keep] with the first [steps] nodes of the walk [first],
  /// `up(first)`, ... (fewer if it ends), as walking it would, but for those
  /// an earlier walk already passed with as many steps left.
  void walk(NodeId? first, int steps, NodeId? Function(NodeId) up, void Function(NodeId) keep) {
    for (var x = first; x != null && steps > 0; x = up(x)) {
      if ((_best[x] ?? 0) >= steps) return;
      _best[x] = steps;
      keep(x);
      steps--;
    }
  }
}

/// The parent and trash state of a version, as pruning sees it.
typedef VersionLink = ({NodeId? parent, bool deleted});

/// The versions pruning keeps, but the signed ones: the current version and
/// the branch tips, each with up to [keep] versions above it that are not in
/// the trash. The next such version above each one is found once, and the
/// walks stop where an earlier one kept more.
Set<NodeId> keptVersions(Map<NodeId, VersionLink> links, int keep, NodeId? head) {
  // the next version from p up that is not in the trash, each version
  // walked once
  final skipDeleted = SkipWalk((id) => links[id]?.parent, (id) => links[id]?.deleted ?? false, links.length);
  NodeId? liveAbove(NodeId? p) {
    // a missing version, or a cycle in the trash, ends the walk
    final end = skipDeleted.end(p);
    return end != null && links[end]?.deleted == false ? end : null;
  }

  final up = <NodeId, NodeId?>{
    for (final MapEntry(key: id, value: link) in links.entries)
      if (!link.deleted) id: liveAbove(link.parent),
  };
  // a version is a tip unless it is the next live version above another
  // live one
  final notTips = up.values.nonNulls.toSet();
  final kept = <NodeId>{};
  final budgets = Budgets();
  // no walk is longer than the versions there are, whatever keep says
  final steps = keep < 0 ? 0 : (keep < links.length ? keep : links.length);
  for (final MapEntry(key: id, value: link) in links.entries) {
    if (link.deleted || (notTips.contains(id) && head != id)) continue;
    kept.add(id);
    budgets.walk(up[id], steps, (x) => up[x], kept.add);
  }
  return kept;
}

/// The new parent of each version that stays and whose parent goes: the
/// nearest version above that stays.
Map<NodeId, NodeId?> newParents(Map<NodeId, VersionLink> links, Set<NodeId> removed) {
  final surviving = SkipWalk((id) => links[id]?.parent, removed.contains, links.length);
  return {
    for (final MapEntry(key: id, value: link) in links.entries)
      if (!removed.contains(id) && link.parent != null && removed.contains(link.parent)) id: surviving.end(link.parent),
  };
}

/// The version strings of one file during merge step 6: the versions holding
/// each, and those of the file's tombstones.
final class FileStrings {
  FileStrings(this._stringOf, this._compare);

  /// The current string of a version.
  final String Function(NodeId) _stringOf;

  /// Orders versions by (created_at, ID).
  final int Function(NodeId, NodeId) _compare;

  /// Each string's holders, earliest first; a holder whose string has
  /// changed since stays in the list until it is skipped.
  final _held = <String, List<NodeId>>{};

  /// Where each list of holders starts: those before hold other strings.
  final _first = <String, int>{};

  /// How many versions hold each string.
  final _holders = <String, int>{};

  final buried = <String>{};

  /// For each prefix p and number b, how many held strings (one per holder)
  /// and tombstone strings start with `p.b.`.
  final _branches = <(String, String), int>{};
  var _sorted = false;

  /// Calls [f] with every prefix p and number b that [s] starts with as
  /// `p.b.` (the number without dots, followed by one).
  static void _eachBranch(String s, void Function((String, String)) f) {
    for (var i = 0; i < s.length; i++) {
      if (s.codeUnitAt(i) != 0x2e) continue;
      final j = s.indexOf('.', i + 1);
      if (j >= 0) f((s.substring(0, i), s.substring(i + 1, j)));
    }
  }

  void hold(String s, NodeId id) {
    final h = _held[s] ??= [];
    // whoever the list still names holds another string now
    if ((_holders[s] ?? 0) == 0) {
      h.clear();
      _first.remove(s);
    }
    if (_sorted) {
      var lo = _first[s] ?? 0, hi = h.length;
      while (lo < hi) {
        final mid = (lo + hi) >> 1;
        if (_compare(h[mid], id) < 0) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      h.insert(lo, id);
    } else {
      h.add(id);
    }
    _holders[s] = (_holders[s] ?? 0) + 1;
    _eachBranch(s, (k) => _branches[k] = (_branches[k] ?? 0) + 1);
  }

  /// Sorts every list of holders, earliest first, and keeps them so from
  /// then on.
  void sortHolders() {
    for (final h in _held.values) {
      h.sort(_compare);
    }
    _sorted = true;
  }

  void release(String s) {
    final n = _holders[s]! - 1;
    if (n == 0) {
      _holders.remove(s);
      _held.remove(s);
      _first.remove(s);
    } else {
      _holders[s] = n;
    }
    _eachBranch(s, (k) {
      final m = _branches[k]! - 1;
      if (m == 0) {
        _branches.remove(k);
      } else {
        _branches[k] = m;
      }
    });
  }

  void bury(String s) {
    if (buried.add(s)) _eachBranch(s, (k) => _branches[k] = (_branches[k] ?? 0) + 1);
  }

  /// The earliest version that holds [s].
  NodeId? earliest(String s) {
    final h = _held[s];
    if (h == null) return null;
    var first = _first[s] ?? 0;
    while (first < h.length && _stringOf(h[first]) != s) {
      first++;
    }
    _first[s] = first;
    return first < h.length ? h[first] : null;
  }

  /// Whether a tombstone or a version but one holding [own] holds [s].
  bool isUsed(String s, String own) => buried.contains(s) || (_holders[s] ?? 0) - (own == s ? 1 : 0) > 0;

  /// Whether a string a tombstone or a version but one holding [own] holds
  /// starts with `prefix.number.`.
  bool hasBranch(String prefix, String number, String own) =>
      (_branches[(prefix, number)] ?? 0) - (own.startsWith('$prefix.$number.') ? 1 : 0) > 0;
}
