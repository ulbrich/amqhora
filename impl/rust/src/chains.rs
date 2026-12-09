//! Walks up chains of parent links (versions above versions) for many
//! starting points at once, in near-linear time in all.
//!
//! Untrusted files may hold cycles; every walk here ends where a walk with
//! a fuel bound would end, so results do not depend on the shortcut.

use std::collections::HashMap;

use crate::id::Id;

/// What is known about a node the walk skips.
#[derive(Clone, Copy)]
enum Seen {
    /// The walk from here leaves the skipped nodes at this node (`None`:
    /// at the top of the chain).
    Exit(Option<Id>),
    /// The walk from here reaches cycle `cycle` at its node `index` after
    /// `dist` steps and never leaves it.
    Cycle { cycle: usize, index: usize, dist: usize },
}

/// Where a walk ends that goes up while the node is one to skip, for at
/// most `fuel` steps: the result of
///
/// ```text
/// while let Some(x) = p.filter(|&x| skip(x) && fuel > 0) {
///     p = parent(x);
///     fuel -= 1;
/// }
/// ```
///
/// for every start, with each node visited once over all starts. `fuel`
/// must be at least the number of nodes `skip` holds for, so only a cycle
/// of skipped nodes runs out of it.
pub(crate) struct SkipWalk<P, S> {
    parent: P,
    skip: S,
    fuel: usize,
    seen: HashMap<Id, Seen>,
    cycles: Vec<Vec<Id>>,
}

/// How one walk ended.
enum Outcome {
    /// It left the skipped nodes.
    Left(Option<Id>),
    /// At a node an earlier walk saw.
    Known(Id),
    /// Back at the node at this index of its own path.
    Loop(usize),
}

impl<P: Fn(Id) -> Option<Id>, S: Fn(Id) -> bool> SkipWalk<P, S> {
    pub(crate) fn new(parent: P, skip: S, fuel: usize) -> Self {
        SkipWalk { parent, skip, fuel, seen: HashMap::new(), cycles: Vec::new() }
    }

    /// Where the walk from `start` ends.
    pub(crate) fn end(&mut self, start: Option<Id>) -> Option<Id> {
        let s = match start {
            Some(s) if (self.skip)(s) && self.fuel > 0 => s,
            other => return other,
        };
        if !self.seen.contains_key(&s) {
            self.explore(s);
        }
        match self.seen[&s] {
            Seen::Exit(end) => end,
            Seen::Cycle { cycle, index, dist } => {
                // `fuel` steps from `s`: `dist` of them reach the cycle
                let c = &self.cycles[cycle];
                Some(c[(index + self.fuel - dist.min(self.fuel)) % c.len()])
            }
        }
    }

    fn explore(&mut self, s: Id) {
        let mut path: Vec<Id> = Vec::new();
        let mut on_path: HashMap<Id, usize> = HashMap::new();
        let mut x = Some(s);
        let outcome = loop {
            match x {
                Some(id) if (self.skip)(id) => {
                    if self.seen.contains_key(&id) {
                        break Outcome::Known(id);
                    }
                    if let Some(&i) = on_path.get(&id) {
                        break Outcome::Loop(i);
                    }
                    on_path.insert(id, path.len());
                    path.push(id);
                    x = (self.parent)(id);
                }
                other => break Outcome::Left(other),
            }
        };
        let n = path.len();
        match outcome {
            Outcome::Left(end) => {
                for id in path {
                    self.seen.insert(id, Seen::Exit(end));
                }
            }
            Outcome::Known(at) => {
                let known = self.seen[&at];
                for (i, id) in path.into_iter().enumerate() {
                    let s = match known {
                        Seen::Exit(end) => Seen::Exit(end),
                        Seen::Cycle { cycle, index, dist } => Seen::Cycle { cycle, index, dist: dist + (n - i) },
                    };
                    self.seen.insert(id, s);
                }
            }
            Outcome::Loop(j) => {
                let cycle = self.cycles.len();
                self.cycles.push(path[j..].to_vec());
                for (i, id) in path.into_iter().enumerate() {
                    let s = if i >= j {
                        Seen::Cycle { cycle, index: i - j, dist: 0 }
                    } else {
                        Seen::Cycle { cycle, index: 0, dist: j - i }
                    };
                    self.seen.insert(id, s);
                }
            }
        }
    }
}

/// Marks up to `steps` nodes above a start, following `up`, in `kept`, for
/// many starts: a walk stops where an earlier one passed with at least as
/// many steps left, so each node is passed only when that count grows.
pub(crate) struct Budgets {
    best: HashMap<Id, usize>,
}

impl Budgets {
    pub(crate) fn new() -> Self {
        Budgets { best: HashMap::new() }
    }

    /// Inserts into `kept` the first `steps` nodes of the walk `first`,
    /// `up(first)`, ... (fewer if it ends), as walking it would.
    pub(crate) fn walk(
        &mut self,
        first: Option<Id>,
        mut steps: usize,
        mut up: impl FnMut(Id) -> Option<Id>,
        mut keep: impl FnMut(Id),
    ) {
        let mut x = first;
        while let Some(id) = x
            && steps > 0
        {
            let best = self.best.entry(id).or_insert(0);
            if *best >= steps {
                return;
            }
            *best = steps;
            keep(id);
            steps -= 1;
            x = up(id);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn id(k: u64) -> Id {
        let mut b = [0u8; 16];
        b[8..].copy_from_slice(&k.to_be_bytes());
        Id(b)
    }

    struct Rng(u64);
    impl Rng {
        fn next(&mut self, n: u64) -> u64 {
            self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (self.0 >> 33) % n
        }
    }

    // Random parent links with cycles and missing nodes: every walk ends
    // where the loop with fuel ends.
    #[test]
    fn same_ends_as_the_loop() {
        let mut rng = Rng(3);
        for round in 0..400 {
            let n = 1 + rng.next(if round % 10 == 0 { 300 } else { 30 });
            let parents: HashMap<Id, Option<Id>> = (0..n)
                .map(|k| {
                    let p = match rng.next(6) {
                        0 => None,
                        1 => Some(id(rng.next(n + 3))),
                        _ if k > 0 => Some(id(k - 1)),
                        _ => Some(id(rng.next(n))),
                    };
                    (id(k), p)
                })
                .collect();
            let skipped: std::collections::HashSet<Id> = (0..n).filter(|_| rng.next(4) != 0).map(id).collect();
            let fuel = skipped.len() + rng.next(5) as usize;
            let parent = |x: Id| parents.get(&x).copied().flatten();
            let skip = |x: Id| skipped.contains(&x);
            let mut walk = SkipWalk::new(parent, skip, fuel);
            let mut starts: Vec<u64> = (0..n + 3).collect();
            starts.reverse();
            for k in starts {
                let mut p = Some(id(k));
                let mut f = fuel;
                while let Some(x) = p.filter(|&x| skip(x) && f > 0) {
                    p = parent(x);
                    f -= 1;
                }
                assert_eq!(walk.end(Some(id(k))), p, "round {round}, start {k}");
            }
            assert_eq!(walk.end(None), None);
        }
    }

    // Many starts below one chain: the union of what they keep equals
    // that of walking each fully.
    #[test]
    fn budgets_keep_what_full_walks_keep() {
        let mut rng = Rng(5);
        for _ in 0..300 {
            let n = 1 + rng.next(60);
            let up: HashMap<Id, Option<Id>> = (0..n)
                .map(|k| (id(k), if rng.next(5) == 0 { Some(id(rng.next(n))) } else { k.checked_sub(1).map(id) }))
                .collect();
            let step = |x: Id| up[&x];
            let mut b = Budgets::new();
            let mut fast = std::collections::BTreeSet::new();
            let mut slow = std::collections::BTreeSet::new();
            for _ in 0..rng.next(20) {
                let start = Some(id(rng.next(n)));
                let steps = rng.next(n + 2) as usize;
                b.walk(start, steps, step, |x| {
                    fast.insert(x);
                });
                let mut x = start;
                for _ in 0..steps {
                    let Some(i) = x else { break };
                    slow.insert(i);
                    x = step(i);
                }
            }
            assert_eq!(fast, slow);
        }
    }
}
