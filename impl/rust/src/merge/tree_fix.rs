//! Step 4 of a merge, the part that moves nodes: cycles and nodes too deep
//! go to the root (`fixCycles` and `fixDepth` in
//! `spec/Amqhora/Merge.lean`).
//!
//! The model finds, on every pass, the first node in ID order on a cycle (or
//! too deep) by walking the ancestors of every node. That costs time with
//! the cube of a long chain's length. This computes the same moves, in the
//! same order, from a dense copy of the tree: which nodes are on a cycle is
//! computed once, and the moves that make each node shallow enough are
//! found with a path maximum in logarithmic time (as Go's `fixDepth` does).
//! A merge refuses a copy whose root is damaged (`State.rootSound`), so the
//! root is there, at the top: a move sends a node to depth 1 and closes no
//! cycle.

use std::collections::BTreeSet;
use std::collections::HashMap;

use crate::id::Id;
use crate::validation::MAX_DEPTH;

use super::ConflictKind;

/// Where a node's parent link leads.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Up {
    /// No parent: the root.
    Top,
    /// The node at this index.
    Node(usize),
    /// An ID no node has: the chain of ancestors ends with it.
    Missing,
}

/// One node as the tree fixes see it.
#[derive(Clone, Copy, Debug)]
pub(super) struct TreeNode {
    pub(super) id: Id,
    pub(super) parent: Option<Id>,
    pub(super) changed_at: i64,
}

/// The moves to the root that break cycles, then those that make no node
/// more than 255 levels deep, in the order the model makes them. `nodes`
/// is sorted by ID and holds the root, with [`Id::ROOT`] and no parent;
/// each move sets the node's parent to it.
pub(super) fn tree_moves(nodes: &[TreeNode]) -> Vec<(ConflictKind, Id)> {
    let mut t = Tree::new(nodes);
    let mut moves = Vec::new();
    t.fix_cycles(&mut moves);
    t.fix_depth(&mut moves);
    moves
}

struct Tree<'a> {
    nodes: &'a [TreeNode],
    up: Vec<Up>,
    /// The root, where a move sends a node.
    root: usize,
}

/// The later time, then the larger ID (`Merge.later`).
fn later(x: &TreeNode, y: &TreeNode) -> bool {
    x.changed_at > y.changed_at || (x.changed_at == y.changed_at && x.id > y.id)
}

impl<'a> Tree<'a> {
    fn new(nodes: &'a [TreeNode]) -> Self {
        let index: HashMap<Id, usize> = nodes.iter().enumerate().map(|(k, n)| (n.id, k)).collect();
        let link = |p: Option<Id>| match p {
            None => Up::Top,
            Some(p) => index.get(&p).map_or(Up::Missing, |&k| Up::Node(k)),
        };
        let up: Vec<Up> = nodes.iter().map(|n| link(n.parent)).collect();
        let root = index[&Id::ROOT];
        assert_eq!(up[root], Up::Top, "a merge checks the root first");
        Tree { nodes, up, root }
    }

    fn len(&self) -> usize {
        self.nodes.len()
    }

    /// The node of `ids` changed last (`Merge.changedLast`).
    fn changed_last(&self, ids: &[usize]) -> usize {
        let mut best = ids[0];
        for &y in &ids[1..] {
            if later(&self.nodes[y], &self.nodes[best]) {
                best = y;
            }
        }
        best
    }

    /// Sends `mover` to the root, at depth 1: that closes no cycle.
    fn move_to_root(&mut self, mover: usize) {
        self.up[mover] = Up::Node(self.root);
    }

    /// Whether each node is on a cycle: one walk per chain, each node
    /// visited once.
    fn on_cycles(&self) -> Vec<bool> {
        const NEW: u8 = 0;
        const ON_WAY: u8 = 1;
        const DONE: u8 = 2;
        let mut state = vec![NEW; self.len()];
        let mut on = vec![false; self.len()];
        let mut way = Vec::new();
        for start in 0..self.len() {
            let mut x = start;
            loop {
                if state[x] != NEW {
                    if state[x] == ON_WAY {
                        // the way came back to `x`: from it on, a cycle
                        let from = way.iter().position(|&w| w == x).expect("x is on the way");
                        for &w in &way[from..] {
                            on[w] = true;
                        }
                    }
                    break;
                }
                state[x] = ON_WAY;
                way.push(x);
                match self.up[x] {
                    Up::Node(p) => x = p,
                    _ => break,
                }
            }
            for w in way.drain(..) {
                state[w] = DONE;
            }
        }
        on
    }

    fn fix_cycles(&mut self, moves: &mut Vec<(ConflictKind, Id)>) {
        let mut cyclic: BTreeSet<usize> =
            self.on_cycles().into_iter().enumerate().filter(|&(_, on)| on).map(|(k, _)| k).collect();
        for _ in 0..=self.len() {
            // the first node in ID order whose ancestors hold it
            let Some(&found) = cyclic.first() else {
                break;
            };
            let mut cycle = vec![found];
            let mut x = self.up[found];
            while let Up::Node(k) = x
                && k != found
            {
                cycle.push(k);
                x = self.up[k];
            }
            let mover = self.changed_last(&cycle);
            // a node is on one cycle at most: moving one of its nodes
            // breaks this one and no other
            for k in &cycle {
                cyclic.remove(k);
            }
            self.move_to_root(mover);
            moves.push((ConflictKind::Cycle, self.nodes[mover].id));
        }
    }

    /// Moves, of a path deeper than 255 levels, the node changed last that
    /// is not in the root to the root, until no path is deeper: the nodes
    /// in order, the first one too deep first (Go's `fixDepth`).
    ///
    /// A move sends a node to depth 1, so moves only make paths shorter: a
    /// node that is not too deep stays so, and the nodes are checked once
    /// each, in order. A move keeps the moved node's subtree, so a node's
    /// path is its path in the tree before the first move, up to the
    /// nearest node above it (or itself) that moved: see [`DepthIndex`].
    fn fix_depth(&mut self, moves: &mut Vec<(ConflictKind, Id)>) {
        let parent: Vec<Option<usize>> =
            self.up.iter().map(|u| if let Up::Node(k) = u { Some(*k) } else { None }).collect();
        let base: Vec<u32> = self.up.iter().map(|u| u32::from(*u == Up::Missing)).collect();
        let changed: Vec<(i64, Id)> = self.nodes.iter().map(|n| (n.changed_at, n.id)).collect();
        for mover in DepthIndex::moves(&parent, &base, &changed) {
            self.move_to_root(mover);
            moves.push((ConflictKind::TooDeep, self.nodes[mover].id));
        }
    }
}

/// The tree before the depth fix moves anything, for the depth fix in
/// logarithmic time per move. The node to move for a node too deep is the
/// one changed last on its path below the nearest moved node, a path
/// maximum, which binary lifting finds; the nearest moved node is the
/// deepest one whose subtree, a range of the nodes in depth-first order,
/// holds the node, which a segment tree over that order finds.
struct DepthIndex {
    depth: Vec<u32>,
    enter: Vec<u32>,
    leave: Vec<u32>,
    /// Position in the order of change, then of ID.
    rank: Vec<u32>,
    /// `up[k][i]`: the node 2^k above `i`; `best[k][i]`: the one changed
    /// last of `i` and the 2^k - 1 above it.
    up: Vec<Vec<Option<u32>>>,
    best: Vec<Vec<u32>>,
    /// Per segment of positions, the deepest moved node whose subtree
    /// holds them all.
    moved: Vec<Option<u32>>,
    size: usize,
}

impl DepthIndex {
    /// The moves of the depth fix in order, for an acyclic tree: each
    /// node's parent, its depth if it has none (1 below a missing parent),
    /// and its key (time, ID).
    fn moves(parent: &[Option<usize>], base: &[u32], changed: &[(i64, Id)]) -> Vec<usize> {
        let n = parent.len();
        let max = MAX_DEPTH as u32;
        // depth-first order, from every node without a parent
        let mut depth = base.to_vec();
        let (mut enter, mut leave) = (vec![0u32; n], vec![0u32; n]);
        let (mut first, mut next) = (vec![u32::MAX; n], vec![u32::MAX; n]);
        for i in (0..n).rev() {
            if let Some(p) = parent[i] {
                next[i] = first[p];
                first[p] = i as u32;
            }
        }
        let mut deepest = 0;
        let mut pos = 0u32;
        let mut stack: Vec<usize> = Vec::new();
        for r in (0..n).filter(|&r| parent[r].is_none()) {
            deepest = deepest.max(depth[r]);
            enter[r] = pos;
            pos += 1;
            stack.push(r);
            while let Some(&x) = stack.last() {
                let c = first[x];
                if c == u32::MAX {
                    leave[x] = pos;
                    stack.pop();
                    continue;
                }
                let c = c as usize;
                first[x] = next[c];
                depth[c] = depth[x] + 1;
                deepest = deepest.max(depth[c]);
                enter[c] = pos;
                pos += 1;
                stack.push(c);
            }
        }
        if deepest <= max {
            return Vec::new();
        }
        let mut order: Vec<usize> = (0..n).collect();
        order.sort_unstable_by(|&x, &y| changed[x].cmp(&changed[y]));
        let mut rank = vec![0u32; n];
        for (r, &i) in order.iter().enumerate() {
            rank[i] = r as u32;
        }
        let mut t = DepthIndex {
            depth,
            enter,
            leave,
            rank,
            up: vec![parent.iter().map(|p| p.map(|p| p as u32)).collect()],
            best: vec![(0..n as u32).collect()],
            moved: Vec::new(),
            size: n.next_power_of_two(),
        };
        let mut k = 1;
        while 1u64 << k <= u64::from(deepest) {
            let (pu, pb) = (&t.up[k - 1], &t.best[k - 1]);
            let mut u = vec![None; n];
            let mut b = pb.clone();
            for i in 0..n {
                if let Some(mid) = pu[i] {
                    u[i] = pu[mid as usize];
                    b[i] = t.later(pb[i], pb[mid as usize]);
                }
            }
            t.up.push(u);
            t.best.push(b);
            k += 1;
        }
        t.moved = vec![None; 2 * t.size];
        let mut moves = Vec::new();
        for x in 0..n as u32 {
            let d = t.depth[x as usize];
            // the path of x: x and the nodes above it at depth `top` or deeper
            let (mut depth, mut top) = match t.nearest_moved(x) {
                Some(c) => (d - t.depth[c as usize] + 1, t.depth[c as usize] + 1),
                None => (d, 2),
            };
            while depth > max {
                let y = t.path_best(x, d + 1 - top);
                moves.push(y as usize);
                t.mark_moved(y);
                depth = d - t.depth[y as usize] + 1;
                top = t.depth[y as usize] + 1;
            }
        }
        moves
    }

    /// Of two nodes, the one changed last.
    fn later(&self, x: u32, y: u32) -> u32 {
        if self.rank[y as usize] > self.rank[x as usize] { y } else { x }
    }

    /// The node changed last of `x` and the `count - 1` nodes above it.
    fn path_best(&self, mut x: u32, mut count: u32) -> u32 {
        let mut best = x;
        let mut k = 0;
        while count > 0 {
            if count & 1 == 1 {
                best = self.later(best, self.best[k][x as usize]);
                if let Some(u) = self.up[k][x as usize] {
                    x = u;
                }
            }
            count >>= 1;
            k += 1;
        }
        best
    }

    fn mark_moved(&mut self, y: u32) {
        let (mut l, mut r) = (self.enter[y as usize] as usize + self.size, self.leave[y as usize] as usize + self.size);
        while l < r {
            if l & 1 == 1 {
                self.deeper(l, y);
                l += 1;
            }
            if r & 1 == 1 {
                r -= 1;
                self.deeper(r, y);
            }
            l >>= 1;
            r >>= 1;
        }
    }

    fn deeper(&mut self, slot: usize, y: u32) {
        if self.moved[slot].is_none_or(|c| self.depth[y as usize] > self.depth[c as usize]) {
            self.moved[slot] = Some(y);
        }
    }

    /// The deepest moved node of `x` and those above it.
    fn nearest_moved(&self, x: u32) -> Option<u32> {
        let mut best: Option<u32> = None;
        let mut slot = self.enter[x as usize] as usize + self.size;
        while slot > 0 {
            if let Some(c) = self.moved[slot]
                && best.is_none_or(|b| self.depth[c as usize] > self.depth[b as usize])
            {
                best = Some(c);
            }
            slot >>= 1;
        }
        best
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The model's `fixCycles` and `fixDepth`, as they read, on a map of
    /// parents: the reference the fast version must match.
    fn reference(nodes: &[TreeNode]) -> Vec<(ConflictKind, Id)> {
        let mut parent: std::collections::BTreeMap<Id, Option<Id>> = nodes.iter().map(|n| (n.id, n.parent)).collect();
        let changed: HashMap<Id, i64> = nodes.iter().map(|n| (n.id, n.changed_at)).collect();
        let count = nodes.len();
        let ancestors = |parent: &std::collections::BTreeMap<Id, Option<Id>>, id: Id| {
            let mut out = Vec::new();
            let mut p = parent.get(&id).copied().flatten();
            let mut fuel = count;
            while let Some(x) = p.filter(|_| fuel > 0) {
                fuel -= 1;
                out.push(x);
                p = parent.get(&x).copied().flatten();
            }
            out
        };
        let changed_last = |ids: &[Id]| {
            let mut best = ids[0];
            for &y in &ids[1..] {
                if changed[&y] > changed[&best] || (changed[&y] == changed[&best] && y > best) {
                    best = y;
                }
            }
            best
        };
        let order: Vec<Id> = nodes.iter().map(|n| n.id).collect();
        let mut moves = Vec::new();
        for _ in 0..=count {
            let Some((found, up)) = order.iter().find_map(|&id| {
                let up = ancestors(&parent, id);
                up.contains(&id).then_some((id, up))
            }) else {
                break;
            };
            let mut cycle = vec![found];
            cycle.extend(up.iter().take_while(|&&i| i != found));
            let mover = changed_last(&cycle);
            parent.insert(mover, Some(Id::ROOT));
            moves.push((ConflictKind::Cycle, mover));
        }
        for _ in 0..=count {
            let Some(id) = order.iter().copied().find(|&id| ancestors(&parent, id).len() as i64 > MAX_DEPTH) else {
                break;
            };
            let path: Vec<Id> = std::iter::once(id)
                .chain(ancestors(&parent, id))
                .filter(|&i| ancestors(&parent, i).len() >= 2)
                .collect();
            if path.is_empty() {
                break;
            }
            let mover = changed_last(&path);
            parent.insert(mover, Some(Id::ROOT));
            moves.push((ConflictKind::TooDeep, mover));
        }
        moves
    }

    impl Tree<'_> {
        /// The depth fix this replaced: for each node too deep, a walk up
        /// its whole path, which takes quadratic time on
        /// [`chain_with_leaves`].
        fn fix_depth_by_path_walk(&mut self, moves: &mut Vec<(ConflictKind, Id)>) {
            let n = self.len();
            let max = MAX_DEPTH as usize;
            // a node and its ancestors, up to the root or a missing one;
            // path[i] is at depth `depth - i`
            let mut path: Vec<usize> = Vec::new();
            // of the nodes not in the root, those changed later than every
            // node below them, as indices into `path`
            let mut marks: Vec<usize> = Vec::new();
            for start in 0..n {
                path.clear();
                path.push(start);
                let mut x = self.up[start];
                let mut missing = false;
                // no cycle is left; the bound only guards against one
                while path.len() <= n {
                    match x {
                        Up::Node(k) => {
                            path.push(k);
                            x = self.up[k];
                        }
                        Up::Missing => {
                            missing = true;
                            break;
                        }
                        Up::Top => break,
                    }
                }
                let mut depth = path.len() - 1 + usize::from(missing);
                if depth <= max {
                    continue;
                }
                marks.clear();
                for (i, &k) in path.iter().enumerate().take(depth - 1) {
                    if marks.last().is_none_or(|&m| later(&self.nodes[k], &self.nodes[path[m]])) {
                        marks.push(i);
                    }
                }
                // the one changed last goes to the root (depth 1), then the one
                // changed last below it, until the node is no longer too deep
                while depth > max {
                    let i = marks.pop().expect("a node too deep has a node to move");
                    let mover = path[i];
                    self.move_to_root(mover);
                    moves.push((ConflictKind::TooDeep, self.nodes[mover].id));
                    depth = i + 1;
                }
            }
        }

        /// How many ancestors each node has, at most as many as there are
        /// nodes (`Tree.depth`): that many for a node whose chain runs into a
        /// cycle.
        fn depths(&self) -> Vec<usize> {
            const UNKNOWN: usize = usize::MAX;
            const ON_WAY: usize = usize::MAX - 1;
            let n = self.len();
            let mut depth = vec![UNKNOWN; n];
            let mut way = Vec::new();
            for start in 0..n {
                let mut x = start;
                // the depth of what the way ends at, plus one
                let mut below = loop {
                    match depth[x] {
                        UNKNOWN => {}
                        ON_WAY => break n, // a cycle: no end
                        d => break (d + 1).min(n),
                    }
                    depth[x] = ON_WAY;
                    way.push(x);
                    match self.up[x] {
                        Up::Node(p) => x = p,
                        Up::Top => break 0,
                        Up::Missing => break 1,
                    }
                };
                // `below` is the depth of the last node on the way
                while let Some(w) = way.pop() {
                    depth[w] = below;
                    below = (below + 1).min(n);
                }
            }
            depth
        }

        /// The depth fix before its one-walk speed-up, which counts the depths
        /// below each moved node again: the oracle for [`Tree::fix_depth`].
        fn fix_depth_slowly(&mut self, moves: &mut Vec<(ConflictKind, Id)>) {
            let n = self.len();
            let max = MAX_DEPTH as usize;
            let mut depth = self.depths();
            let mut deep: BTreeSet<usize> = (0..n).filter(|&k| depth[k] > max).collect();
            // the children of each node; a link the moves changed is skipped
            let mut children: Vec<Vec<usize>> = vec![Vec::new(); n];
            for (k, up) in self.up.iter().enumerate() {
                if let Up::Node(p) = up {
                    children[*p].push(k);
                }
            }
            for _ in 0..=n {
                let Some(&found) = deep.first() else {
                    break;
                };
                // the node and its ancestors, but those in the root
                let mut path = vec![found];
                let mut x = self.up[found];
                for _ in 0..n {
                    match x {
                        Up::Node(k) => {
                            if depth[k] >= 2 {
                                path.push(k);
                            }
                            x = self.up[k];
                        }
                        // a missing node has no ancestors: depth 0
                        _ => break,
                    }
                }
                let mover = self.changed_last(&path);
                self.move_to_root(mover);
                children[self.root].push(mover);
                moves.push((ConflictKind::TooDeep, self.nodes[mover].id));
                // only the depths below the moved node change
                depth[mover] = 1;
                let mut todo = vec![mover];
                while let Some(k) = todo.pop() {
                    if depth[k] > max {
                        deep.insert(k);
                    } else {
                        deep.remove(&k);
                    }
                    for &c in &children[k] {
                        if self.up[c] == Up::Node(k) {
                            depth[c] = (depth[k] + 1).min(n);
                            todo.push(c);
                        }
                    }
                }
            }
        }
    }

    fn id(k: u64) -> Id {
        let mut b = [0u8; 16];
        b[8..].copy_from_slice(&k.to_be_bytes());
        Id(b)
    }

    /// A small deterministic generator, so that failures repeat.
    struct Rng(u64);
    impl Rng {
        fn next(&mut self, n: u64) -> u64 {
            self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (self.0 >> 33) % n
        }
    }

    /// The root and nodes 1, 2, … with the given parents (0 is the root).
    fn nodes_of(parents: &[Option<u64>], changed: &[i64]) -> Vec<TreeNode> {
        let mut nodes: Vec<TreeNode> = parents
            .iter()
            .enumerate()
            .map(|(k, &p)| TreeNode { id: id(k as u64 + 1), parent: p.map(id), changed_at: changed[k] })
            .collect();
        nodes.insert(0, TreeNode { id: Id::ROOT, parent: None, changed_at: 0 });
        nodes
    }

    // Random trees with cycles, long chains, missing parents and a few
    // nodes with equal times: the moves equal the model's.
    #[test]
    fn same_moves_as_the_model() {
        let mut rng = Rng(7);
        for round in 0..300 {
            let n = 1 + rng.next(if round % 10 == 0 { 400 } else { 40 }) as usize;
            let mut parents = Vec::with_capacity(n);
            for k in 0..n {
                let p = match rng.next(10) {
                    0 => Some(0),                      // the root
                    1 => Some(rng.next(n as u64 + 3)), // anywhere, or missing
                    _ if k > 0 => Some(k as u64),      // a chain: the node before
                    _ => Some(0),
                };
                parents.push(p);
            }
            let changed: Vec<i64> = (0..n).map(|_| rng.next(4) as i64).collect();
            let nodes = nodes_of(&parents, &changed);
            assert_eq!(tree_moves(&nodes), reference(&nodes), "round {round}");
        }
    }

    // A chain of 600 folders whose IDs fall with depth, all changed at
    // once: every pass moves the node at depth 2.
    #[test]
    fn falling_chain() {
        let n = 600u64;
        let parents: Vec<Option<u64>> = (1..=n).map(|k| Some(if k == n { 0 } else { k + 1 })).collect();
        let nodes = nodes_of(&parents, &vec![0; n as usize]);
        let moves = tree_moves(&nodes);
        assert_eq!(moves.len(), (n - MAX_DEPTH as u64) as usize);
        assert_eq!(moves, reference(&nodes));
    }

    /// The moves of the general (slow) depth fix, for comparison.
    fn slow_moves(nodes: &[TreeNode]) -> Vec<(ConflictKind, Id)> {
        let mut t = Tree::new(nodes);
        let mut moves = Vec::new();
        t.fix_cycles(&mut moves);
        t.fix_depth_slowly(&mut moves);
        moves
    }

    // Larger random trees made of long chains, with missing parents:
    // the one-walk depth fix moves the same nodes as the general one.
    #[test]
    fn depth_fix_matches_the_general_one() {
        let mut rng = Rng(11);
        let mut deep_rounds = 0;
        for round in 0..60 {
            let n = 300 + rng.next(1500) as usize;
            let mut parents = Vec::with_capacity(n);
            for k in 0..n {
                let p = match rng.next(500) {
                    0 => Some(0),
                    1 => Some(rng.next(n as u64 + 3)),
                    2 if k > 0 => Some(rng.next(k as u64) + 1),
                    _ if k > 0 => Some(k as u64),
                    _ => Some(0),
                };
                parents.push(p);
            }
            let changed: Vec<i64> = (0..n).map(|_| rng.next(6) as i64).collect();
            let nodes = nodes_of(&parents, &changed);
            let moves = tree_moves(&nodes);
            if moves.iter().any(|m| m.0 == ConflictKind::TooDeep) {
                deep_rounds += 1;
            }
            assert_eq!(moves, slow_moves(&nodes), "round {round}");
        }
        assert!(deep_rounds >= 20, "only {deep_rounds} rounds had nodes too deep");
    }

    /// A chain of `n` folders whose IDs fall with depth, all changed at once.
    fn long_chain(n: u64) -> Vec<TreeNode> {
        let parents: Vec<Option<u64>> = (1..=n).map(|k| Some(if k == n { 0 } else { k + 1 })).collect();
        nodes_of(&parents, &vec![5; n as usize])
    }

    // A chain of 40,000 folders took 22 s when every move counted the
    // depths below it again. Slow without optimisation, so ignored by
    // default; `cargo test --release -- --ignored` runs it.
    #[test]
    #[ignore = "slow without optimisation; run with --release -- --ignored"]
    fn chain_of_40000_is_fast() {
        let nodes = long_chain(40_000);
        let start = std::time::Instant::now();
        let moves = tree_moves(&nodes);
        assert!(start.elapsed() < std::time::Duration::from_secs(10), "took {:?}", start.elapsed());
        assert_eq!(moves.len(), 40_000 - MAX_DEPTH as usize);
        // every pass moves the node at depth 2, as the general fix does:
        // node 39,999 first, then the next one down to node 255
        let expected: Vec<(ConflictKind, Id)> =
            (MAX_DEPTH as u64..40_000).rev().map(|k| (ConflictKind::TooDeep, id(k))).collect();
        assert_eq!(moves.len(), expected.len());
        let first_diff = moves.iter().zip(&expected).position(|(a, b)| a != b);
        assert_eq!(first_diff, None, "{:?}", first_diff.map(|k| (moves[k], expected[k])));
    }

    /// A chain of `depth` folders changed later the deeper they are, plus
    /// `leaves` nodes with smaller IDs, one under each of its lowest
    /// folders. Each leaf is too deep and moves the folder above it.
    fn chain_with_leaves(depth: u64, leaves: u64) -> Vec<TreeNode> {
        let chain = |k: u64| id(1_000_000 + k);
        let mut nodes = vec![TreeNode { id: Id::ROOT, parent: None, changed_at: 0 }];
        for j in 0..leaves {
            nodes.push(TreeNode { id: id(j + 1), parent: Some(chain(depth - j)), changed_at: 0 });
        }
        for k in 1..=depth {
            let parent = if k == 1 { Id::ROOT } else { chain(k - 1) };
            nodes.push(TreeNode { id: chain(k), parent: Some(parent), changed_at: k as i64 });
        }
        nodes
    }

    // Walking each leaf's path up to the root took quadratic time.
    #[test]
    fn chain_with_leaves_is_fast() {
        let (depth, leaves) = (20_000, 10_000);
        let nodes = chain_with_leaves(depth, leaves);
        let start = std::time::Instant::now();
        let moves = tree_moves(&nodes);
        let took = start.elapsed();
        // one per leaf, then every 255th of the rest of the chain
        assert_eq!(moves.len() as u64, leaves + (depth - leaves - 1) / MAX_DEPTH as u64);
        assert!(took < std::time::Duration::from_secs(1), "took {took:?}");
    }

    /// The moves with the depth fix this replaced.
    fn path_walk_moves(nodes: &[TreeNode]) -> Vec<(ConflictKind, Id)> {
        let mut t = Tree::new(nodes);
        let mut moves = Vec::new();
        t.fix_cycles(&mut moves);
        t.fix_depth_by_path_walk(&mut moves);
        moves
    }

    // Random trees with cycles, chains deeper than 255 levels and missing
    // parents: the same moves as the depth fix this replaced.
    #[test]
    fn same_moves_as_by_path_walk() {
        let mut rng = Rng(13);
        let mut deep_rounds = 0;
        for round in 0..300 {
            let n = 1 + rng.next(1500) as usize;
            let jumps = [1, 5, 30][rng.next(3) as usize];
            let mut parents = Vec::with_capacity(n);
            for k in 0..n {
                let x = rng.next(1000);
                let p = if x < jumps || k == 0 {
                    Some(rng.next(n as u64 + 1)) // anywhere: a cycle or a branch
                } else if x < jumps + 3 {
                    Some(n as u64 + 5) // missing
                } else if x < jumps + 6 {
                    Some(0)
                } else {
                    Some(k as u64)
                };
                parents.push(p);
            }
            let changed: Vec<i64> = match round % 3 {
                0 => (0..n).map(|_| rng.next(5) as i64).collect(),
                1 => (0..n as i64).collect(),
                _ => (0..n as i64).map(|k| -k).collect(),
            };
            let nodes = nodes_of(&parents, &changed);
            let moves = tree_moves(&nodes);
            if moves.iter().any(|m| m.0 == ConflictKind::TooDeep) {
                deep_rounds += 1;
            }
            assert_eq!(moves, path_walk_moves(&nodes), "round {round}");
        }
        assert!(deep_rounds >= 50, "only {deep_rounds} rounds had nodes too deep");
    }
}
