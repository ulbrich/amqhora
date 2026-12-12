//! The merged state, computed from the rows of both copies alone.

use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::ops::Bound;

use zeroize::Zeroizing;

use crate::chains::{Budgets, SkipWalk};
use crate::content::increment_label;
use crate::error::{Error, Result};
use crate::id::{ContentHash, Id};
use crate::rows::SqlValue;
use crate::signatures::version_payload;
use crate::validation::{MAX_NAME_BYTES, MAX_VERSION_BYTES};

use super::tree_fix::{TreeNode, tree_moves};
use super::values::{MExtension, MNode, MPreview, MSignature, MTombstone, MVersion, MergeCopy};
use super::{Conflict, ConflictKind};

/// The merged state and its conflicts, computed as `merge` in
/// `spec/Amqhora/Merge.lean` does, in the steps of SPECIFICATION section 6. Every
/// list is sorted by ID, like every list the model builds.
pub(super) struct MergeResult<'a> {
    pub(super) a: &'a MergeCopy,
    pub(super) b: &'a MergeCopy,
    /// The content MAC key, for the payloads of sealed versions.
    pub(super) content_key: Option<Zeroizing<[u8; 32]>>,

    pub(super) nodes: BTreeMap<Id, MNode>,
    pub(super) versions: BTreeMap<Id, MVersion>,
    pub(super) tombstones: Vec<MTombstone>,
    pub(super) previews: Vec<MPreview>,
    pub(super) signatures: BTreeMap<Id, MSignature>,
    pub(super) properties: BTreeMap<String, String>,
    pub(super) node_properties: BTreeMap<(Id, String), SqlValue>,
    pub(super) extensions: BTreeMap<String, MExtension>,
    pub(super) conflicts: Vec<Conflict>,

    /// Content no merged version uses.
    pub(super) dropped_blobs: HashSet<ContentHash>,
    /// The versions of each file, from step 6 on.
    pub(super) by_file: HashMap<Id, Vec<Id>>,

    // step 2: hard-deleted nodes, and versions with their strings
    pub(super) dead_nodes: BTreeSet<Id>,
    pub(super) dead_versions: BTreeMap<Id, MTombstone>,

    /// The version tombstones of the merged copy, from step 5 on, and their
    /// version strings by file.
    pub(super) version_tombstones: Vec<MTombstone>,
    pub(super) buried: HashMap<Id, HashSet<String>>,

    /// Every signature of either copy (step 5), and every row of them by version.
    pub(super) all_signatures: BTreeMap<Id, MSignature>,
    pub(super) signatures_of: HashMap<Id, Vec<MSignature>>,
}

/// The later time, then the larger ID (`Merge.later`).
fn later(t1: i64, id1: Id, t2: i64, id2: Id) -> bool {
    t1 > t2 || (t1 == t2 && id1 > id2)
}

/// Orders by time, then ID.
pub(super) fn compare_keys(t1: i64, id1: Id, t2: i64, id2: Id) -> Ordering {
    t1.cmp(&t2).then(id1.cmp(&id2))
}

/// What a merge found missing that its own steps put there: a bug of this
/// library, never damage of a copy.
fn lost(what: &str) -> Error {
    Error::Internal(format!("merge: {what} is missing"))
}

impl<'a> MergeResult<'a> {
    pub(super) fn new(a: &'a MergeCopy, b: &'a MergeCopy, content_key: Option<Zeroizing<[u8; 32]>>) -> Self {
        MergeResult {
            a,
            b,
            content_key,
            nodes: BTreeMap::new(),
            versions: BTreeMap::new(),
            tombstones: Vec::new(),
            previews: Vec::new(),
            signatures: BTreeMap::new(),
            properties: BTreeMap::new(),
            node_properties: BTreeMap::new(),
            extensions: BTreeMap::new(),
            conflicts: Vec::new(),
            dropped_blobs: HashSet::new(),
            by_file: HashMap::new(),
            dead_nodes: BTreeSet::new(),
            dead_versions: BTreeMap::new(),
            version_tombstones: Vec::new(),
            buried: HashMap::new(),
            all_signatures: BTreeMap::new(),
            signatures_of: HashMap::new(),
        }
    }

    pub(super) fn run(&mut self) -> Result<()> {
        self.merge_tombstones();
        self.merge_nodes();
        self.fix_tree()?;
        self.merge_versions()?;
        self.fix_version_strings()?;
        self.choose_heads()?;
        let conflicts = std::mem::take(&mut self.conflicts);
        self.conflicts = conflicts.into_iter().filter(|x| self.is_new(x)).collect();
        self.prune()?;
        self.merge_previews();
        self.merge_signatures()?;
        self.merge_properties();
        self.drop_unused_content();
        for &id in &self.dead_nodes {
            self.tombstones.push(MTombstone { id, node: None, version: String::new() });
        }
        self.tombstones.extend(self.version_tombstones.iter().cloned());
        self.conflicts.sort_by(|x, y| x.kind.as_str().cmp(y.kind.as_str()).then(x.id.cmp(&y.id)));
        Ok(())
    }

    /// Whether `x`, which the fix-ups of steps 4 to 7 found, is new to `a`,
    /// the copy merged into (`Merge.isNew`): a merge reports only what it
    /// changed in `a`, so merging again reports nothing. Called after step 7,
    /// before pruning.
    fn is_new(&self, x: &Conflict) -> bool {
        match x.kind {
            ConflictKind::Renamed | ConflictKind::Cycle | ConflictKind::TooDeep | ConflictKind::Orphaned => {
                let Some(old) = self.a.nodes.get(&x.id) else {
                    return true;
                };
                let Some(n) = self.nodes.get(&x.id) else {
                    return false;
                };
                if x.kind == ConflictKind::Renamed { n.name != old.name } else { n.parent != old.parent }
            }
            ConflictKind::Renumbered | ConflictKind::TooLong => {
                let Some(old) = self.a.versions.get(&x.id) else {
                    return true;
                };
                self.versions.get(&x.id).is_some_and(|v| v.version != old.version || v.parent != old.parent)
            }
            ConflictKind::Restored => self.a.versions.get(&x.id).is_none_or(|old| old.deleted_at.is_some()),
            ConflictKind::Branch => {
                let mine = self.a.nodes.get(&x.id).and_then(|r| r.head);
                let theirs = self.b.nodes.get(&x.id).and_then(|r| r.head);
                let head = self.nodes.get(&x.id).and_then(|n| n.head);
                // the merge added the second tip, or made a's head one
                mine != head || theirs.is_some_and(|t| !self.a.versions.contains_key(&t))
            }
            _ => true,
        }
    }

    fn conflict(&mut self, kind: ConflictKind, id: Id) {
        self.conflicts.push(Conflict { kind, id });
    }

    fn bury(&mut self, t: MTombstone) {
        if let Some(node) = t.node {
            self.buried.entry(node).or_default().insert(t.version.clone());
        }
        self.version_tombstones.push(t);
    }

    fn payload(&self, v: &MVersion) -> Result<Vec<u8>> {
        version_payload(self.content_key.as_deref(), &v.public())
    }

    /// Step 2: the union of the tombstones; of two strings for one version,
    /// the later.
    fn merge_tombstones(&mut self) {
        self.dead_nodes.extend(self.a.node_tombstones.iter().chain(&self.b.node_tombstones));
        let ids: BTreeSet<Id> =
            self.a.version_tombstones.keys().chain(self.b.version_tombstones.keys()).copied().collect();
        for id in ids {
            let t = match (self.a.version_tombstones.get(&id), self.b.version_tombstones.get(&id)) {
                (Some(x), Some(y)) if later_string(&x.version, &y.version) == x.version => x,
                (_, Some(y)) => y,
                (Some(x), None) => x,
                (None, None) => unreachable!("the ID is in one of them"),
            };
            self.dead_versions.insert(id, t.clone());
        }
    }

    /// Step 3: the union of the nodes; of two rows, the one changed later.
    fn merge_nodes(&mut self) {
        let ids: BTreeSet<Id> = self.a.nodes.keys().chain(self.b.nodes.keys()).copied().collect();
        for id in ids {
            if self.dead_nodes.contains(&id) {
                continue;
            }
            let mut n = match (self.a.nodes.get(&id), self.b.nodes.get(&id)) {
                (Some(x), Some(y)) => pick_node(x, y),
                (Some(x), None) | (None, Some(x)) => x.clone(),
                (None, None) => unreachable!("the ID is in one of them"),
            };
            n.head = None;
            self.nodes.insert(id, n);
        }
    }

    /// Counts a change a merge makes to a node as one.
    fn modify(&mut self, id: Id) -> Result<&mut MNode> {
        let n = self.nodes.get_mut(&id).ok_or_else(|| lost("a merged node"))?;
        // as every change counts: past the largest count it wraps
        n.change_count = n.change_count.wrapping_add(1);
        Ok(n)
    }

    /// Step 4: orphans, cycles and nodes too deep go to the root; clashing
    /// names get suffixes.
    fn fix_tree(&mut self) -> Result<()> {
        let order: Vec<Id> = self.nodes.keys().copied().collect();
        for &id in &order {
            let n = &self.nodes[&id];
            if !n.is_root() && n.parent.is_some_and(|p| !self.nodes.contains_key(&p)) {
                self.modify(id)?.parent = Some(Id::ROOT);
                self.conflict(ConflictKind::Orphaned, id);
            }
        }
        let tree: Vec<TreeNode> = order
            .iter()
            .map(|&id| TreeNode { id, parent: self.nodes[&id].parent, changed_at: self.nodes[&id].changed_at })
            .collect();
        for (kind, mover) in tree_moves(&tree) {
            self.modify(mover)?.parent = Some(Id::ROOT);
            self.conflict(kind, mover);
        }
        // the live nodes of each name in each folder, by the time they
        // changed and then ID: the first one keeps the name
        type Named = HashMap<(Option<Id>, String), BTreeSet<(i64, Id)>>;
        let mut by_change = Vec::new();
        let mut named: Named = HashMap::new();
        for &id in &order {
            let n = &self.nodes[&id];
            if n.deleted_at.is_some() {
                continue;
            }
            if !n.is_root() {
                by_change.push(id);
            }
            named.entry((n.parent, n.name.clone())).or_default().insert((n.changed_at, id));
        }
        by_change.sort_by(|&x, &y| compare_keys(self.nodes[&x].changed_at, x, self.nodes[&y].changed_at, y));
        // per name in a folder, the first suffix that may be free: a name in
        // use stays in use, as a node leaves a name only while another that
        // changed earlier keeps it
        let mut next_suffix: HashMap<(Option<Id>, String), usize> = HashMap::new();
        let limit = self.nodes.len() + 4;
        for id in by_change {
            let (parent, name, changed_at) = {
                let n = &self.nodes[&id];
                (n.parent, n.name.clone(), n.changed_at)
            };
            let me = (changed_at, id);
            let k = (parent, name.clone());
            // another node of the name changed earlier
            let clash = named[&k].first().is_some_and(|&first| first != me);
            if !clash {
                continue;
            }
            let taken = |named: &Named, k: &(Option<Id>, String)| {
                named.get(k).is_some_and(|s| s.len() > 1 || s.first().is_some_and(|&x| x != me))
            };
            let mut s = next_suffix.get(&k).copied().unwrap_or(2).min(limit);
            while s < limit && taken(&named, &(parent, suffixed(&name, s))) {
                s += 1;
            }
            next_suffix.insert(k.clone(), s + 1);
            named.get_mut(&k).ok_or_else(|| lost("the node's name"))?.remove(&me);
            let new_name = suffixed(&name, s);
            self.modify(id)?.name = new_name.clone();
            named.entry((parent, new_name)).or_default().insert(me);
            self.conflict(ConflictKind::Renamed, id);
        }
        Ok(())
    }

    /// Whether a signature row of either copy covers `v` as it is.
    fn covered(&self, v: &MVersion) -> Result<bool> {
        for g in self.signatures_of.get(&v.id).into_iter().flatten() {
            if let Some(p) = &g.payload
                && *p == self.payload(v)?
            {
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// Step 5: the union of the versions, without those of hard-deleted
    /// files; parents follow what either copy pruned.
    fn merge_versions(&mut self) -> Result<()> {
        // Every row counts here, also both of a signature in both copies:
        // which one stays depends on the merged version.
        let signature_ids: BTreeSet<Id> = self.a.signatures.keys().chain(self.b.signatures.keys()).copied().collect();
        for id in &signature_ids {
            for g in [self.a.signatures.get(id), self.b.signatures.get(id)].into_iter().flatten() {
                if let Some(v) = g.version {
                    self.signatures_of.entry(v).or_default().push(g.clone());
                }
            }
        }
        let ids: BTreeSet<Id> = self.a.versions.keys().chain(self.b.versions.keys()).copied().collect();
        let mut rows: Vec<MVersion> = Vec::new();
        for id in ids {
            let v = match (self.a.versions.get(&id), self.b.versions.get(&id)) {
                (Some(x), Some(y)) => self.pick_version(x, y)?,
                (Some(x), None) | (None, Some(x)) => x.clone(),
                (None, None) => unreachable!("the ID is in one of them"),
            };
            if !self.dead_versions.contains_key(&id) {
                rows.push(v);
            }
        }
        let merged: HashMap<Id, &MVersion> = rows.iter().map(|v| (v.id, v)).collect();
        for &id in &signature_ids {
            let g = match (self.a.signatures.get(&id), self.b.signatures.get(&id)) {
                (Some(x), Some(y)) => self.pick_signature(x, y, &merged)?,
                (Some(x), None) | (None, Some(x)) => x,
                (None, None) => unreachable!("the ID is in one of them"),
            };
            self.all_signatures.insert(id, g.clone());
        }
        // the kept versions with their creation times
        let mut live: HashMap<Id, i64> = HashMap::new();
        for v in &rows {
            if self.nodes.contains_key(&v.node) {
                live.insert(v.id, v.created_at);
            }
        }
        let fuel = self.a.versions.len() + self.b.versions.len() + 1;
        let mut memo: HashMap<Id, Option<Id>> = HashMap::new();
        for v in &rows {
            if !self.nodes.contains_key(&v.node) {
                continue;
            }
            let mut best: Option<Id> = None;
            for r in [self.a.versions.get(&v.id), self.b.versions.get(&v.id)].into_iter().flatten() {
                if let Some(p) = self.resolve_parent(&live, &mut memo, fuel, r.parent)?
                    && best.is_none_or(|b| later(live[&p], p, live[&b], b))
                {
                    best = Some(p);
                }
            }
            let mut v = v.clone();
            v.parent = best;
            self.versions.insert(v.id, v);
        }
        let dead: Vec<MTombstone> = self.dead_versions.values().cloned().collect();
        for t in dead {
            self.bury(t);
        }
        for v in &rows {
            if !self.nodes.contains_key(&v.node) {
                self.bury(MTombstone { id: v.id, node: Some(v.node), version: v.version.clone() });
            }
        }
        Ok(())
    }

    /// The nearest of `p` and its ancestors in either copy that `live` has;
    /// of two, the later one. `fuel` bounds how far up it goes.
    ///
    /// This is the recursion of the model, step for step, with a stack of
    /// its own: a damaged copy can hold a chain of any length. A frame is a
    /// version not in `live` whose parents in either copy are being
    /// resolved; a result is remembered once all of them are.
    fn resolve_parent(
        &self,
        live: &HashMap<Id, i64>,
        memo: &mut HashMap<Id, Option<Id>>,
        fuel: usize,
        p: Option<Id>,
    ) -> Result<Option<Id>> {
        struct Frame {
            id: Id,
            fuel: usize,
            parents: Vec<Option<Id>>,
            next: usize,
            best: Option<Id>,
        }
        let created_of =
            |i: Id| self.a.versions.get(&i).or_else(|| self.b.versions.get(&i)).map_or(0, |v| v.created_at);
        // a result at once, or a frame for `p` that needs its parents first
        let start = |memo: &HashMap<Id, Option<Id>>, p: Option<Id>, fuel: usize| -> Result<Option<Id>, Frame> {
            let Some(p) = p else {
                return Ok(None);
            };
            if fuel == 0 {
                return Ok(None);
            }
            if live.contains_key(&p) {
                return Ok(Some(p));
            }
            if let Some(&r) = memo.get(&p) {
                return Ok(r);
            }
            let parents = [self.a.versions.get(&p), self.b.versions.get(&p)].into_iter().flatten().map(|r| r.parent);
            Err(Frame { id: p, fuel, parents: parents.collect(), next: 0, best: None })
        };
        let take = |f: &mut Frame, q: Option<Id>| {
            if let Some(q) = q
                && f.best.is_none_or(|b| later(created_of(q), q, created_of(b), b))
            {
                f.best = Some(q);
            }
        };
        let mut stack = match start(memo, p, fuel) {
            Ok(r) => return Ok(r),
            Err(f) => vec![f],
        };
        loop {
            // the loop returns when it pops the last frame
            let top = stack.last_mut().ok_or_else(|| lost("the top frame"))?;
            if let Some(&parent) = top.parents.get(top.next) {
                top.next += 1;
                match start(memo, parent, top.fuel - 1) {
                    Ok(q) => take(top, q),
                    Err(f) => stack.push(f),
                }
                continue;
            }
            let done = stack.pop().ok_or_else(|| lost("the top frame"))?;
            memo.insert(done.id, done.best);
            match stack.last_mut() {
                Some(below) => take(below, done.best),
                None => return Ok(done.best),
            }
        }
    }

    /// Every version above `p`, starting with `p`.
    fn version_ancestors(&self, mut p: Option<Id>) -> Vec<Id> {
        let mut out = Vec::new();
        let mut fuel = self.versions.len();
        while let Some(x) = p.filter(|_| fuel > 0) {
            fuel -= 1;
            out.push(x);
            let Some(v) = self.versions.get(&x) else {
                break;
            };
            p = v.parent;
        }
        out
    }

    /// The depth of every version: 0 without a parent; a parent that is
    /// gone counts as one level. Bounded by the number of versions.
    fn version_depths(&self) -> Result<HashMap<Id, usize>> {
        let limit = self.versions.len();
        let mut depth: HashMap<Id, usize> = HashMap::new();
        for &start in self.versions.keys() {
            // the chain up to a known depth, the top, or the end of the fuel
            let mut chain = Vec::new();
            let (mut id, mut fuel) = (start, limit);
            let base = loop {
                if let Some(&d) = depth.get(&id) {
                    break Some(d);
                }
                chain.push(id);
                match self.versions[&id].parent {
                    None => break None,
                    Some(p) if !self.versions.contains_key(&p) || fuel == 0 => {
                        depth.insert(id, 1.min(limit));
                        chain.pop();
                        break Some(1.min(limit));
                    }
                    Some(p) => {
                        id = p;
                        fuel -= 1;
                    }
                }
            };
            let mut d = match base {
                Some(d) => d,
                None => {
                    let top = chain.pop().ok_or_else(|| lost("the top of a chain"))?;
                    depth.insert(top, 0);
                    0
                }
            };
            for &id in chain.iter().rev() {
                d = (d + 1).min(limit);
                depth.insert(id, d);
            }
        }
        Ok(depth)
    }

    /// Step 6: a version whose string is taken, or that no longer descends
    /// from its parent's, gets a new one.
    fn fix_version_strings(&mut self) -> Result<()> {
        for (&id, v) in &self.versions {
            self.by_file.entry(v.node).or_default().push(id);
        }
        // parents before their children (device clocks may disagree), then the earliest
        let depth = self.version_depths()?;
        let mut order: Vec<Id> = self.versions.keys().copied().collect();
        order.sort_by(|&x, &y| {
            depth[&x]
                .cmp(&depth[&y])
                .then_with(|| compare_keys(self.versions[&x].created_at, x, self.versions[&y].created_at, y))
        });
        let mut strings: HashMap<Id, FileStrings> = HashMap::new();
        // the children of each version within its file
        let mut children: HashMap<(Id, Id), usize> = HashMap::new();
        for v in self.versions.values() {
            strings.entry(v.node).or_default().hold(&v.version, (v.created_at, v.id));
            if let Some(p) = v.parent {
                *children.entry((v.node, p)).or_default() += 1;
            }
        }
        for (node, buried) in &self.buried {
            strings.entry(*node).or_default().buried.extend(buried.iter().cloned());
        }
        for id in order {
            let v = &self.versions[&id];
            let key = (v.created_at, v.id);
            let file = strings.get_mut(&v.node).ok_or_else(|| lost("the file of a merged version"))?;
            // an earlier version holds the string, or a tombstone does
            let taken = file.buried.contains(&v.version) || file.earliest(&v.version) != Some(key);
            let parent_string = v.parent.and_then(|p| self.versions.get(&p)).map(|p| p.version.as_str());
            if !taken && descends_from(parent_string, &v.version) {
                continue;
            }
            let (parent, renumbered, long) = self.renumber(v, file, &children)?;
            file.release(&v.version, key);
            file.hold(&renumbered, key);
            let node = v.node;
            if parent != v.parent {
                if let Some(old) = v.parent
                    && let Some(n) = children.get_mut(&(node, old))
                {
                    *n -= 1;
                }
                if let Some(new) = parent {
                    *children.entry((node, new)).or_default() += 1;
                }
            }
            let row = self.versions.get_mut(&id).ok_or_else(|| lost("a merged version"))?;
            row.version = renumbered;
            row.parent = parent;
            self.conflict(if long { ConflictKind::TooLong } else { ConflictKind::Renumbered }, id);
        }
        Ok(())
    }

    /// A new parent and string for `v` (`Merge.renumber`), and whether the
    /// branch rule gave a string longer than 255 bytes. Without a parent: the
    /// first free number. With one, the branch rule: the parent's string
    /// incremented if free and the parent has no other child, else the first
    /// free branch. If that is too long: the first free string after the
    /// parent's at its level, else at the level of the nearest ancestor where
    /// one fits, which becomes the parent; if none fits, the first free
    /// number without a parent. `file` holds the strings of `v`'s file,
    /// `children` how many children each version has in its file.
    fn renumber(
        &self,
        v: &MVersion,
        file: &FileStrings,
        children: &HashMap<(Id, Id), usize>,
    ) -> Result<(Option<Id>, String, bool)> {
        let except = (v.created_at, v.id);
        // The first free string; one of the first `used + 1` is free, so
        // looking on until one is gives what a search bounded by the count
        // of the strings in use gives.
        let top = || {
            (1..).map(|n: usize| n.to_string()).find(|s| !file.is_used(s, except)).ok_or_else(|| lost("a free string"))
        };
        let Some(p) = v.parent.filter(|&p| p != v.id).and_then(|p| self.versions.get(&p)) else {
            return Ok((None, top()?, false));
        };
        // `v` is a child of `p` in the same file; another one makes it a branch
        let has_child = children.get(&(v.node, p.id)).is_some_and(|&n| n >= 2);
        let inc = increment_label(&p.version);
        let w = if !has_child && !file.is_used(&inc, except) {
            inc
        } else {
            let b = (1..)
                .find(|b: &usize| !file.has_prefix(&format!("{}.{b}.", p.version), except))
                .ok_or_else(|| lost("a free branch"))?;
            format!("{}.{b}.1", p.version)
        };
        if w.len() <= MAX_VERSION_BYTES {
            return Ok((Some(p.id), w, false));
        }
        // The smallest free string after `q`'s at its level; a larger one is
        // never shorter, so only that one needs to fit.
        let room = |q: &MVersion| {
            let mut x = increment_label(&q.version);
            while file.is_used(&x, except) {
                x = increment_label(&x);
            }
            (x.len() <= MAX_VERSION_BYTES).then_some(x)
        };
        for q in self.version_ancestors(Some(p.id)) {
            // the ancestors as if `v` were not there
            let Some(q) = self.versions.get(&q).filter(|q| q.id != v.id) else {
                break;
            };
            if let Some(x) = room(q) {
                return Ok((Some(q.id), x, true));
            }
        }
        Ok((None, top()?, true))
    }

    /// Step 7: the head of the copy that changed the file later, if it is
    /// still there and not in the trash.
    fn choose_heads(&mut self) -> Result<()> {
        let order: Vec<Id> = self.nodes.keys().copied().collect();
        for id in order {
            if !self.nodes[&id].is_file() {
                continue;
            }
            let own: Vec<Id> = self.by_file.get(&id).cloned().unwrap_or_default();
            let find = |i: Id| own.contains(&i);
            let alive = |m: &Self, i: Id| find(i) && m.versions[&i].deleted_at.is_none();
            // (updated_at of the row, created_at of its head, the head)
            let mut heads: Vec<(i64, i64, Id)> = Vec::new();
            for r in [self.a.nodes.get(&id), self.b.nodes.get(&id)].into_iter().flatten() {
                if let Some(h) = r.head.filter(|&h| find(h)) {
                    heads.push((r.updated_at, self.versions[&h].created_at, h));
                }
            }
            heads.sort_by(|x, y| y.0.cmp(&x.0).then_with(|| compare_keys(y.1, y.2, x.1, x.2)));
            let latest_of = |m: &Self, alive: bool| {
                let mut best: Option<&MVersion> = None;
                for v in own.iter().map(|i| &m.versions[i]) {
                    if alive && v.deleted_at.is_some() {
                        continue;
                    }
                    if best.is_none_or(|b| !later(b.created_at, b.id, v.created_at, v.id)) {
                        best = Some(v);
                    }
                }
                best.map(|v| v.id)
            };
            let mut choice = heads.iter().map(|h| h.2).find(|&h| alive(self, h));
            if choice.is_none() {
                choice = latest_of(self, true);
            }
            if choice.is_none() {
                choice = heads.first().map(|h| h.2);
            }
            if choice.is_none() {
                choice = latest_of(self, false);
            }
            if heads.len() == 2 && heads[0].2 != heads[1].2 {
                let (x, y) = (heads[0].2, heads[1].2);
                if !self.version_ancestors(self.versions[&x].parent).contains(&y)
                    && !self.version_ancestors(self.versions[&y].parent).contains(&x)
                {
                    self.conflict(ConflictKind::Branch, id);
                }
            }
            self.nodes.get_mut(&id).ok_or_else(|| lost("a merged node"))?.head = choice;
            if let Some(c) = choice
                && !alive(self, c)
            {
                self.versions.get_mut(&c).ok_or_else(|| lost("a merged version"))?.deleted_at = None;
                self.conflict(ConflictKind::Restored, c);
            }
        }
        Ok(())
    }

    /// Step 8: pruning again, for every writable file.
    fn prune(&mut self) -> Result<()> {
        let mut signed = HashSet::new();
        for (&id, g) in &self.all_signatures {
            self.signatures.insert(id, g.clone());
            signed.extend(g.version);
        }
        let order: Vec<Id> = self.nodes.keys().copied().collect();
        for id in order {
            let n = &self.nodes[&id];
            if n.is_file() && n.writable {
                let gone = self.pruned(n, &signed);
                self.remove_versions(id, &gone, &signed)?;
            }
        }
        Ok(())
    }

    /// The versions of `n` that pruning removes (`State.pruned`); signed
    /// versions stay.
    ///
    /// The model walks the live versions above every live version; here
    /// the next live version above each one is found once, and the walks
    /// that keep versions stop where an earlier one kept more.
    fn pruned(&self, n: &MNode, signed: &HashSet<Id>) -> Vec<Id> {
        let Some(keep) = n.keep else {
            return Vec::new();
        };
        let k = usize::try_from(keep).unwrap_or(0);
        let live: Vec<&MVersion> = self
            .by_file
            .get(&n.id)
            .into_iter()
            .flatten()
            .map(|i| &self.versions[i])
            .filter(|v| v.deleted_at.is_none())
            .collect();
        // the next live version from p up (a parent may be in another file)
        let mut skip_deleted = SkipWalk::new(
            |id| self.versions.get(&id).and_then(|v| v.parent),
            |id| self.versions.get(&id).is_some_and(|v| v.deleted_at.is_some()),
            self.versions.len(),
        );
        let mut up_memo: HashMap<Id, Option<Id>> = HashMap::new();
        let mut up = |x: Id| -> Option<Id> {
            *up_memo.entry(x).or_insert_with(|| {
                let p = self.versions.get(&x).and_then(|v| v.parent);
                // a missing version, or a cycle in the trash, ends the walk
                skip_deleted.end(p).filter(|id| self.versions.get(id).is_some_and(|v| v.deleted_at.is_none()))
            })
        };
        // every live version above a live one of the file
        let mut below = HashSet::new();
        for w in &live {
            let mut x = up(w.id);
            while let Some(i) = x
                && below.insert(i)
            {
                x = up(i);
            }
        }
        let mut kept = HashSet::new();
        let mut budgets = Budgets::new();
        for anchor in &live {
            if below.contains(&anchor.id) && n.head != Some(anchor.id) {
                continue;
            }
            kept.insert(anchor.id);
            let first = up(anchor.id);
            budgets.walk(first, k, &mut up, |x| {
                kept.insert(x);
            });
        }
        live.iter().filter(|v| !kept.contains(&v.id) && !signed.contains(&v.id)).map(|v| v.id).collect()
    }

    /// `State.removeVersions`: tombstones, parents move up, signatures go.
    fn remove_versions(&mut self, file: Id, gone: &[Id], signed: &HashSet<Id>) -> Result<()> {
        if gone.is_empty() {
            return Ok(());
        }
        let own = self.by_file.get(&file).cloned().unwrap_or_default();
        let out: HashSet<Id> = gone.iter().copied().collect();
        let before: HashMap<Id, Option<Id>> = own.iter().map(|i| (*i, self.versions[i].parent)).collect();
        let mut surviving = SkipWalk::new(|x| before.get(&x).copied().flatten(), |x| out.contains(&x), before.len());
        let own: Vec<Id> = own.into_iter().filter(|i| !out.contains(i)).collect();
        let parents: Vec<Option<Id>> = own.iter().map(|i| surviving.end(self.versions[i].parent)).collect();
        for id in gone {
            let v = self.versions.remove(id).ok_or_else(|| lost("a version of the file"))?;
            self.bury(MTombstone { id: *id, node: Some(v.node), version: v.version });
        }
        for (i, p) in own.iter().zip(parents) {
            self.versions.get_mut(i).ok_or_else(|| lost("a version of the file"))?.parent = p;
        }
        self.by_file.insert(file, own);
        if gone.iter().any(|id| signed.contains(id)) {
            self.signatures.retain(|_, g| !g.version.is_some_and(|v| out.contains(&v)));
        }
        Ok(())
    }

    /// Step 9, previews: of two, the newer, then the sealed one, then the
    /// larger image; previews of sealed content are sealed.
    fn merge_previews(&mut self) {
        let keys: BTreeSet<(Id, u32)> = self.a.previews.keys().chain(self.b.previews.keys()).copied().collect();
        let sealed_nodes: HashSet<Id> = self.versions.values().filter(|v| v.sealed).map(|v| v.node).collect();
        for k in keys {
            let p = match (self.a.previews.get(&k), self.b.previews.get(&k)) {
                (Some(x), Some(y)) => pick_preview(x, y),
                (Some(x), None) | (None, Some(x)) => x,
                (None, None) => unreachable!("the key is in one of them"),
            };
            if !self.nodes.contains_key(&p.node) {
                continue;
            }
            let mut p = p.clone();
            if sealed_nodes.contains(&p.node) {
                p.sealed = true;
            }
            self.previews.push(p);
        }
    }

    /// Step 9, signatures: those of versions that are gone go too; those
    /// whose payload no longer matches are removed (unsigned).
    fn merge_signatures(&mut self) -> Result<()> {
        let order: Vec<Id> = self.all_signatures.keys().copied().collect();
        for id in order {
            let Some(g) = self.signatures.get(&id) else {
                continue;
            };
            let Some(vid) = g.version else {
                continue;
            };
            let Some(v) = self.versions.get(&vid) else {
                self.signatures.remove(&id);
                continue;
            };
            let matches = match &g.payload {
                Some(p) => *p == self.payload(v)?,
                None => false,
            };
            if !matches {
                self.signatures.remove(&id);
                // only what this merge changed in a (Merge.isNew)
                if self.a.signatures.contains_key(&id) {
                    self.conflict(ConflictKind::Unsigned, id);
                }
            }
        }
        Ok(())
    }

    /// Step 9, app properties of the container and of every node that stays:
    /// the union; of two values, the larger. The register of extension
    /// tables: the union; of two entries of a name, the later
    /// ([`MExtension`]'s order); a removal is not merged.
    fn merge_properties(&mut self) {
        self.extensions = self.a.extensions.clone();
        for (name, y) in &self.b.extensions {
            if self.extensions.get(name).is_none_or(|x| x < y) {
                self.extensions.insert(name.clone(), y.clone());
            }
        }
        self.properties = self.a.properties.clone();
        for (k, y) in &self.b.properties {
            // byte order is code point order
            if self.properties.get(k).is_none_or(|x| x < y) {
                self.properties.insert(k.clone(), y.clone());
            }
        }
        for (k, x) in &self.a.node_properties {
            if self.nodes.contains_key(&k.0) {
                self.node_properties.insert(k.clone(), x.clone());
            }
        }
        for (k, y) in &self.b.node_properties {
            if !self.nodes.contains_key(&k.0) {
                continue;
            }
            if self.node_properties.get(k).is_none_or(|x| x.sqlite_cmp(y).is_lt()) {
                self.node_properties.insert(k.clone(), y.clone());
            }
        }
    }

    /// Step 9, content: only content a merged version uses stays, so plain
    /// content that one copy sealed goes, and merging again brings back
    /// nothing.
    fn drop_unused_content(&mut self) {
        let used: HashSet<ContentHash> = self.versions.values().map(|v| v.hash).collect();
        for hash in self.a.blobs.keys().chain(self.b.blobs.keys()) {
            if !used.contains(hash) {
                self.dropped_blobs.insert(*hash);
            }
        }
    }

    fn pick_version(&self, x: &MVersion, y: &MVersion) -> Result<MVersion> {
        let mut content = x;
        if x.hash != y.hash {
            let (sealed_row, plain_row) = if x.sealed { (x, y) } else { (y, x) };
            content = sealed_row;
            if self.covered(plain_row)? && !self.covered(sealed_row)? {
                content = plain_row;
            }
        }
        let mut v = content.clone();
        v.deleted_at = if x.deleted_at.cmp(&y.deleted_at).is_lt() { y.deleted_at } else { x.deleted_at };
        v.version = later_string(&x.version, &y.version).to_owned();
        Ok(v)
    }

    /// Chooses between the rows of a signature in both copies, by data, not
    /// by side: the one whose payload matches the merged version, if exactly
    /// one does; otherwise the larger by payload, signature, public key,
    /// signer (none first) and creation time. Of two equal rows, `x`.
    fn pick_signature<'s>(
        &self,
        x: &'s MSignature,
        y: &'s MSignature,
        merged: &HashMap<Id, &MVersion>,
    ) -> Result<&'s MSignature> {
        let matches = |g: &MSignature| -> Result<bool> {
            let (Some(vid), Some(p)) = (g.version, &g.payload) else {
                return Ok(false);
            };
            match merged.get(&vid) {
                Some(v) => Ok(*p == self.payload(v)?),
                None => Ok(false),
            }
        };
        let (mx, my) = (matches(x)?, matches(y)?);
        if mx != my {
            return Ok(if mx { x } else { y });
        }
        let o = x
            .raw_payload
            .cmp(&y.raw_payload)
            .then_with(|| x.signature.cmp(&y.signature))
            .then_with(|| x.public_key.bytes().unwrap_or_default().cmp(y.public_key.bytes().unwrap_or_default()))
            .then_with(|| (x.signer != SqlValue::Null).cmp(&(y.signer != SqlValue::Null)))
            .then_with(|| x.signer.bytes().unwrap_or_default().cmp(y.signer.bytes().unwrap_or_default()))
            .then_with(|| x.created_at.cmp(&y.created_at));
        Ok(if o.is_lt() { y } else { x })
    }
}

/// `Merge.nodeOrder`, then the role.
fn node_order(x: &MNode, y: &MNode) -> Ordering {
    x.changed_at
        .cmp(&y.changed_at)
        .then_with(|| x.change_count.cmp(&y.change_count))
        .then_with(|| x.name.cmp(&y.name))
        .then_with(|| x.deleted_at.cmp(&y.deleted_at))
        .then_with(|| x.parent.cmp(&y.parent))
        .then_with(|| x.deletable.cmp(&y.deletable))
        .then_with(|| x.writable.cmp(&y.writable))
        .then_with(|| x.keep.cmp(&y.keep))
        .then_with(|| x.sealed.cmp(&y.sealed))
        .then_with(|| x.role.sqlite_cmp(&y.role)) // outside the model
}

fn pick_node(x: &MNode, y: &MNode) -> MNode {
    let mut w = if node_order(x, y).is_lt() { y.clone() } else { x.clone() };
    w.change_count = x.change_count.max(y.change_count);
    w.updated_at = x.updated_at.max(y.updated_at);
    w.created_at = x.created_at.min(y.created_at);
    w.sealed = x.sealed || y.sealed; // a sealed name stays sealed, as sealed content does
    w
}

/// Of two strings for one version, the longer, then the larger.
fn later_string<'s>(x: &'s str, y: &'s str) -> &'s str {
    if x.len() != y.len() {
        return if x.len() > y.len() { x } else { y };
    }
    if x < y { y } else { x }
}

fn pick_preview<'p>(x: &'p MPreview, y: &'p MPreview) -> &'p MPreview {
    let o = x.created_at.cmp(&y.created_at).then(x.sealed.cmp(&y.sealed)).then_with(|| x.image.cmp(&y.image));
    if o.is_lt() { y } else { x }
}

/// Compares two numbers written as digit strings without leading zeros, of
/// any length.
fn compare_numbers(a: &str, b: &str) -> Ordering {
    a.len().cmp(&b.len()).then_with(|| a.cmp(b))
}

/// The version strings of one file during step 6: the merged versions
/// holding each, and those of the file's tombstones.
#[derive(Default)]
struct FileStrings {
    /// Each string with the (time, ID) of its holders, earliest first.
    held: BTreeMap<String, BTreeSet<(i64, Id)>>,
    buried: BTreeSet<String>,
}

impl FileStrings {
    fn hold(&mut self, s: &str, key: (i64, Id)) {
        self.held.entry(s.to_owned()).or_default().insert(key);
    }

    fn release(&mut self, s: &str, key: (i64, Id)) {
        if let Some(h) = self.held.get_mut(s) {
            h.remove(&key);
            if h.is_empty() {
                self.held.remove(s);
            }
        }
    }

    /// The earliest holder of `s`.
    fn earliest(&self, s: &str) -> Option<(i64, Id)> {
        self.held.get(s).and_then(|h| h.first().copied())
    }

    /// Whether a tombstone or a version but `except` holds `s`.
    fn is_used(&self, s: &str, except: (i64, Id)) -> bool {
        self.buried.contains(s) || self.held.get(s).is_some_and(|h| h.iter().take(2).any(|&k| k != except))
    }

    /// Whether a string a tombstone or a version but `except` holds starts
    /// with `prefix`.
    fn has_prefix(&self, prefix: &str, except: (i64, Id)) -> bool {
        let from = (Bound::Included(prefix), Bound::Unbounded);
        self.buried.range::<str, _>(from).next().is_some_and(|u| u.starts_with(prefix))
            || self
                .held
                .range::<str, _>(from)
                .take_while(|(u, _)| u.starts_with(prefix))
                .any(|(_, h)| h.iter().take(2).any(|&k| k != except))
    }
}

/// `State.descendsFrom`: whether version string `v` can be a child of
/// `parent`.
pub(super) fn descends_from(parent: Option<&str>, v: &str) -> bool {
    let Some(parent) = parent else {
        return true;
    };
    let (ps, vs): (Vec<&str>, Vec<&str>) = (parent.split('.').collect(), v.split('.').collect());
    let k = ps.len() - 1;
    for i in 0..k {
        if i >= vs.len() || vs[i] != ps[i] {
            return false;
        }
    }
    if ps.len() > vs.len() {
        return false;
    }
    let order = compare_numbers(ps[k], vs[k]);
    if ps.len() == vs.len() { order.is_lt() } else { order.is_le() }
}

/// `Merge.suffixed`: `notes.md` with suffix 2 is `notes (2).md`. Too long a
/// name loses characters at the end of the part before the extension, or,
/// if that is not enough, of the whole name.
pub(super) fn suffixed(name: &str, k: usize) -> String {
    let cs: Vec<char> = name.chars().collect();
    let (base, ext) = match cs.iter().rposition(|&c| c == '.') {
        Some(i) if i > 0 => (&cs[..i], &cs[i..]),
        _ => (&cs[..], &cs[..0]),
    };
    let tag: Vec<char> = format!(" ({k})").chars().collect();
    let size = |parts: &[&[char]]| parts.iter().flat_map(|p| p.iter()).map(|c| c.len_utf8()).sum::<usize>();
    let fit = |b: &[char], tail: &[char]| -> String {
        (0..=b.len())
            .rev()
            .find(|&j| size(&[&b[..j], tail]) <= MAX_NAME_BYTES)
            .map_or(String::new(), |j| b[..j].iter().collect())
    };
    if size(&[&tag, ext]) <= MAX_NAME_BYTES {
        let tail: Vec<char> = tag.iter().chain(ext).copied().collect();
        return fit(base, &tail) + &tail.iter().collect::<String>();
    }
    fit(&cs, &tag) + &tag.iter().collect::<String>()
}

#[cfg(test)]
mod tests {
    use super::*;

    // The versions steps before their speed-up, as references: the fast
    // ones must give the same results on any input, damaged ones included.
    impl MergeResult<'_> {
        fn fix_version_strings_reference(&mut self) {
            for (&id, v) in &self.versions {
                self.by_file.entry(v.node).or_default().push(id);
            }
            // parents before their children (device clocks may disagree), then the earliest
            let depth = self.version_depths().unwrap();
            let mut order: Vec<Id> = self.versions.keys().copied().collect();
            order.sort_by(|&x, &y| {
                depth[&x]
                    .cmp(&depth[&y])
                    .then_with(|| compare_keys(self.versions[&x].created_at, x, self.versions[&y].created_at, y))
            });
            for id in order {
                let v = &self.versions[&id];
                let mut taken = self.buried.get(&v.node).is_some_and(|s| s.contains(&v.version));
                for w in &self.by_file[&v.node] {
                    let w = &self.versions[w];
                    if !taken && w.id != v.id && w.version == v.version && later(v.created_at, v.id, w.created_at, w.id)
                    {
                        taken = true;
                    }
                }
                let parent_string = v.parent.and_then(|p| self.versions.get(&p)).map(|p| p.version.as_str());
                if !taken && descends_from(parent_string, &v.version) {
                    continue;
                }
                let (parent, renumbered, long) = self.renumber_reference(v);
                let row = self.versions.get_mut(&id).expect("a merged version");
                row.version = renumbered;
                row.parent = parent;
                self.conflict(if long { ConflictKind::TooLong } else { ConflictKind::Renumbered }, id);
            }
        }

        /// `Merge.renumber` as it reads: a new parent and string for `v`,
        /// and whether the branch rule gave a string that is too long.
        fn renumber_reference(&self, v: &MVersion) -> (Option<Id>, String, bool) {
            let mut used: Vec<&str> = Vec::new();
            let p = v.parent.filter(|&p| p != v.id).and_then(|p| self.versions.get(&p));
            let mut has_child = false;
            for w in &self.by_file[&v.node] {
                let w = &self.versions[w];
                if w.id == v.id {
                    continue;
                }
                used.push(&w.version);
                if p.is_some_and(|p| w.parent == Some(p.id)) {
                    has_child = true;
                }
            }
            if let Some(buried) = self.buried.get(&v.node) {
                used.extend(buried.iter().map(String::as_str));
            }
            let top =
                (1..=used.len() + 1).map(|n| n.to_string()).find(|s| !used.contains(&s.as_str())).unwrap_or("1".into());
            let Some(p) = p else {
                return (None, top, false);
            };
            let inc = increment_label(&p.version);
            let w = if !has_child && !used.contains(&inc.as_str()) {
                inc
            } else {
                let mut b = 1;
                while b <= used.len() {
                    let prefix = format!("{}.{b}.", p.version);
                    if !used.iter().any(|u| u.starts_with(&prefix)) {
                        break;
                    }
                    b += 1;
                }
                format!("{}.{b}.1", p.version)
            };
            if w.len() <= MAX_VERSION_BYTES {
                return (Some(p.id), w, false);
            }
            // `p` and its ancestors, as if `v` were not there
            let mut chain = Vec::new();
            let mut q = Some(p.id);
            while let Some(x) = q.filter(|_| chain.len() < self.versions.len()) {
                let Some(x) = self.versions.get(&x).filter(|x| x.id != v.id) else {
                    break;
                };
                chain.push(x);
                q = x.parent;
            }
            for q in chain {
                let mut x = q.version.clone();
                for _ in 0..=used.len() {
                    x = increment_label(&x);
                    if !used.contains(&x.as_str()) {
                        break;
                    }
                }
                if !used.contains(&x.as_str()) && x.len() <= MAX_VERSION_BYTES {
                    return (Some(q.id), x, true);
                }
            }
            (None, top, true)
        }

        fn live_ancestors(&self, mut p: Option<Id>) -> Vec<Id> {
            let mut out = Vec::new();
            let mut fuel = self.versions.len();
            while let Some(x) = p.filter(|_| fuel > 0) {
                fuel -= 1;
                let Some(v) = self.versions.get(&x) else {
                    break;
                };
                if v.deleted_at.is_none() {
                    out.push(v.id);
                }
                p = v.parent;
            }
            out
        }

        /// The versions of `n` that pruning removes (`State.pruned`); signed
        /// versions stay.
        fn pruned_reference(&self, n: &MNode, signed: &HashSet<Id>) -> Vec<Id> {
            let Some(keep) = n.keep else {
                return Vec::new();
            };
            let k = usize::try_from(keep).unwrap_or(0);
            let live: Vec<&MVersion> = self
                .by_file
                .get(&n.id)
                .into_iter()
                .flatten()
                .map(|i| &self.versions[i])
                .filter(|v| v.deleted_at.is_none())
                .collect();
            let mut below = HashSet::new();
            for w in &live {
                below.extend(self.live_ancestors(w.parent));
            }
            let mut kept = HashSet::new();
            for anchor in &live {
                if below.contains(&anchor.id) && n.head != Some(anchor.id) {
                    continue;
                }
                kept.insert(anchor.id);
                kept.extend(self.live_ancestors(anchor.parent).into_iter().take(k));
            }
            live.iter().filter(|v| !kept.contains(&v.id) && !signed.contains(&v.id)).map(|v| v.id).collect()
        }

        /// `State.removeVersions`: tombstones, parents move up, signatures go.
        fn remove_versions_reference(&mut self, file: Id, gone: &[Id], signed: &HashSet<Id>) {
            if gone.is_empty() {
                return;
            }
            let own = self.by_file.get(&file).cloned().unwrap_or_default();
            let out: HashSet<Id> = gone.iter().copied().collect();
            let before: HashMap<Id, Option<Id>> = own.iter().map(|i| (*i, self.versions[i].parent)).collect();
            let surviving = |mut p: Option<Id>| {
                let mut fuel = before.len();
                while let Some(x) = p.filter(|x| fuel > 0 && out.contains(x)) {
                    fuel -= 1;
                    p = before.get(&x).copied().flatten();
                }
                p
            };
            for id in gone {
                let v = self.versions.remove(id).expect("a version of the file");
                self.bury(MTombstone { id: *id, node: Some(v.node), version: v.version });
            }
            let own: Vec<Id> = own.into_iter().filter(|i| !out.contains(i)).collect();
            for i in &own {
                let v = self.versions.get_mut(i).expect("a version of the file");
                v.parent = surviving(v.parent);
            }
            self.by_file.insert(file, own);
            if gone.iter().any(|id| signed.contains(id)) {
                self.signatures.retain(|_, g| !g.version.is_some_and(|v| out.contains(&v)));
            }
        }
    }

    fn id(k: u64) -> Id {
        let mut b = [0u8; 16];
        b[0] = 1;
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

    /// Version strings for random versions, with some near the limit of 255
    /// bytes, so that the fallback for strings too long runs.
    fn labels() -> Vec<String> {
        let mut out: Vec<String> =
            ["1", "2", "3", "10", "1.1.1", "1.2.1", "2.1.1", "1.1.2", "1.10.1", "1.1.1.1.1", "2.2.1"]
                .map(String::from)
                .to_vec();
        out.push("9".repeat(255));
        out.push(format!("1.1.{}", "9".repeat(251)));
        out.push(format!("1.1.{}", "1".repeat(249)));
        out.push(format!("1.1.{}", "1".repeat(251)));
        out.push(format!("1.{}.1", "1".repeat(250)));
        out
    }

    fn file(k: u64, keep: Option<i64>, head: Option<Id>) -> MNode {
        MNode {
            id: id(10_000 + k),
            parent: Some(Id::ROOT),
            kind: "file".into(),
            name: format!("f{k}"),
            sealed: false,
            head,
            writable: true,
            deletable: true,
            keep,
            change_count: 0,
            created_at: 0,
            updated_at: 0,
            changed_at: 0,
            deleted_at: None,
            stored_name: SqlValue::Null,
            stored_mac: None,
            role: SqlValue::Null,
        }
    }

    /// Random versions of up to three files: chains, branches, parents in
    /// other files, missing parents, cycles, shared strings and equal times.
    fn random_versions(rng: &mut Rng, n: u64) -> BTreeMap<Id, MVersion> {
        let mut out = BTreeMap::new();
        for k in 0..n {
            let parent = match rng.next(12) {
                0 => None,
                1 => Some(id(rng.next(n + 2))),
                2 if k > 0 => Some(id(rng.next(k))),
                _ if k > 0 => Some(id(k - 1)),
                _ => None,
            };
            let version = if rng.next(3) == 0 {
                {
                    let labels = labels();
                    labels[rng.next(labels.len() as u64) as usize].clone()
                }
            } else {
                (k + 1).to_string()
            };
            let v = MVersion {
                id: id(k),
                node: id(10_000 + if rng.next(8) == 0 { rng.next(3) } else { 0 }),
                parent,
                version,
                hash: ContentHash([0; 32]),
                size: 0,
                media_type: "text/plain".into(),
                comment: String::new(),
                created_by: String::new(),
                raw_comment: SqlValue::Null,
                raw_created_by: SqlValue::Null,
                created_at: rng.next(4) as i64,
                deleted_at: (rng.next(4) == 0).then_some(1),
                sealed: false,
            };
            out.insert(v.id, v);
        }
        out
    }

    fn strings(m: &MergeResult) -> Vec<(Id, String, Option<Id>)> {
        m.versions.values().map(|v| (v.id, v.version.clone(), v.parent)).collect()
    }

    // Step 6 with an index of the strings renumbers exactly as the walk
    // over every version did.
    #[test]
    fn version_strings_as_before() {
        let (a, b) = (MergeCopy::default(), MergeCopy::default());
        let mut rng = Rng(17);
        let (mut renumbered, mut too_long) = (0, 0);
        for round in 0..400 {
            let n = 1 + rng.next(if round % 10 == 0 { 300 } else { 40 });
            let versions = random_versions(&mut rng, n);
            let mut buried: HashMap<Id, HashSet<String>> = HashMap::new();
            for _ in 0..rng.next(4) {
                let s = {
                    let labels = labels();
                    labels[rng.next(labels.len() as u64) as usize].clone()
                };
                buried.entry(id(10_000 + rng.next(3))).or_default().insert(s);
            }
            let mut fast = MergeResult::new(&a, &b, None);
            fast.versions = versions.clone();
            fast.buried = buried.clone();
            let mut slow = MergeResult::new(&a, &b, None);
            slow.versions = versions;
            slow.buried = buried;
            fast.fix_version_strings().unwrap();
            slow.fix_version_strings_reference();
            assert_eq!(strings(&fast), strings(&slow), "round {round}");
            assert_eq!(fast.conflicts, slow.conflicts, "round {round}");
            renumbered += fast.conflicts.len();
            too_long += fast.conflicts.iter().filter(|c| c.kind == ConflictKind::TooLong).count();
        }
        assert!(renumbered > 1000, "only {renumbered} versions renumbered");
        assert!(too_long > 20, "only {too_long} versions too long");
    }

    // Pruning with the next live version found once removes what walking
    // every chain removed, and the parents move up the same way.
    #[test]
    fn pruning_as_before() {
        let (a, b) = (MergeCopy::default(), MergeCopy::default());
        let mut rng = Rng(23);
        let mut removed = 0;
        for round in 0..400 {
            let n = 1 + rng.next(if round % 10 == 0 { 300 } else { 40 });
            let versions = random_versions(&mut rng, n);
            let signed: HashSet<Id> = (0..n).filter(|_| rng.next(10) == 0).map(id).collect();
            let files: Vec<MNode> = (0..3)
                .map(|k| {
                    let keep = match rng.next(5) {
                        0 => None,
                        1 => Some(i64::MAX),
                        2 => Some(-1),
                        _ => Some(rng.next(4) as i64),
                    };
                    let head = (rng.next(4) != 0).then(|| id(rng.next(n + 1)));
                    file(k, keep, head)
                })
                .collect();
            let mut fast = MergeResult::new(&a, &b, None);
            fast.versions = versions.clone();
            let mut slow = MergeResult::new(&a, &b, None);
            slow.versions = versions;
            for m in [&mut fast, &mut slow] {
                for v in m.versions.values() {
                    m.by_file.entry(v.node).or_default().push(v.id);
                }
            }
            for f in &files {
                let gone = fast.pruned(f, &signed);
                assert_eq!(gone, slow.pruned_reference(f, &signed), "round {round}");
                removed += gone.len();
                fast.remove_versions(f.id, &gone, &signed).unwrap();
                slow.remove_versions_reference(f.id, &gone, &signed);
                assert_eq!(strings(&fast), strings(&slow), "round {round}");
                assert_eq!(fast.version_tombstones, slow.version_tombstones, "round {round}");
            }
        }
        assert!(removed > 1000, "only {removed} versions removed");
    }
}
