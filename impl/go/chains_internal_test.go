package amqhora

import (
	"encoding/binary"
	"maps"
	"math"
	"math/rand/v2"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

// The chain walks of merge step 6, merge pruning and pruning after a write
// or keep_copies change, against the code they replaced: the fast versions
// must give the same results on any input, damaged ones included.

func chainID(k uint64) ID {
	var b ID
	b[0] = 1
	binary.BigEndian.PutUint64(b[8:], k)
	return b
}

func idPtr(id ID) *ID { return &id }

// Random parent links with cycles and missing nodes: every walk ends where
// the loop with fuel ends.
func TestSkipWalkEndsWhereTheLoopEnds(t *testing.T) {
	rng := rand.New(rand.NewPCG(3, 0))
	for round := range 400 {
		n := 1 + rng.Uint64N(map[bool]uint64{true: 300, false: 30}[round%10 == 0])
		parents := map[ID]*ID{}
		for k := range n {
			switch r := rng.Uint64N(6); {
			case r == 0:
				parents[chainID(k)] = nil
			case r == 1:
				parents[chainID(k)] = idPtr(chainID(rng.Uint64N(n + 3)))
			case k > 0:
				parents[chainID(k)] = idPtr(chainID(k - 1))
			default:
				parents[chainID(k)] = idPtr(chainID(rng.Uint64N(n)))
			}
		}
		skipped := map[ID]bool{}
		for k := range n {
			if rng.Uint64N(4) != 0 {
				skipped[chainID(k)] = true
			}
		}
		fuel := len(skipped) + int(rng.Uint64N(5))
		parent := func(x ID) *ID { return parents[x] }
		skip := func(x ID) bool { return skipped[x] }
		walk := newSkipWalk(parent, skip, fuel)
		for k := int(n) + 2; k >= 0; k-- {
			p := idPtr(chainID(uint64(k)))
			for f := fuel; p != nil && skip(*p) && f > 0; f-- {
				p = parent(*p)
			}
			if got := walk.end(idPtr(chainID(uint64(k)))); !sameID(got, p) {
				t.Fatalf("round %d, start %d: %v, want %v", round, k, got, p)
			}
		}
		if walk.end(nil) != nil {
			t.Fatal("from nil")
		}
	}
}

// Many starts below one chain: the union of what they keep equals that of
// walking each fully.
func TestBudgetsKeepWhatFullWalksKeep(t *testing.T) {
	rng := rand.New(rand.NewPCG(5, 0))
	for range 300 {
		n := 1 + rng.Uint64N(60)
		up := map[ID]*ID{}
		for k := range n {
			switch {
			case rng.Uint64N(5) == 0:
				up[chainID(k)] = idPtr(chainID(rng.Uint64N(n)))
			case k > 0:
				up[chainID(k)] = idPtr(chainID(k - 1))
			}
		}
		step := func(x ID) *ID { return up[x] }
		b := budgets{}
		fast, slow := map[ID]bool{}, map[ID]bool{}
		for range rng.Uint64N(20) {
			start := idPtr(chainID(rng.Uint64N(n)))
			steps := int(rng.Uint64N(n + 2))
			b.walk(start, steps, step, func(x ID) { fast[x] = true })
			x := start
			for range steps {
				if x == nil {
					break
				}
				slow[*x] = true
				x = step(*x)
			}
		}
		if !reflect.DeepEqual(fast, slow) {
			t.Fatalf("kept %d, want %d", len(fast), len(slow))
		}
	}
}

// ---------------------------------------------------------------------------
// Pruning after a write

// keptReference is keptVersions as it read before the speed-up.
func keptReference(links map[ID]versionLink, keep int64, head *ID) map[ID]bool {
	liveAbove := func(p *ID) *ID {
		for fuel := len(links); p != nil && fuel > 0; fuel-- {
			l, ok := links[*p]
			if !ok {
				return nil
			}
			if !l.deleted {
				return p
			}
			p = l.parent
		}
		return nil
	}
	notTip := map[ID]bool{}
	for _, l := range links {
		if !l.deleted {
			if above := liveAbove(l.parent); above != nil {
				notTip[*above] = true
			}
		}
	}
	kept := map[ID]bool{}
	for id, l := range links {
		if l.deleted || (notTip[id] && (head == nil || *head != id)) {
			continue
		}
		kept[id] = true
		p := l.parent
		for i := int64(0); i < min(keep, int64(len(links))); i++ {
			above := liveAbove(p)
			if above == nil {
				break
			}
			kept[*above] = true
			p = links[*above].parent
		}
	}
	return kept
}

// parentsReference is how removeVersions moved parents up before.
func parentsReference(links map[ID]versionLink, removed map[ID]bool) map[ID]*ID {
	out := map[ID]*ID{}
	for id, l := range links {
		if removed[id] || l.parent == nil || !removed[*l.parent] {
			continue
		}
		p := l.parent
		for fuel := len(links); p != nil && removed[*p] && fuel > 0; fuel-- {
			p = links[*p].parent
		}
		out[id] = p
	}
	return out
}

func randomParent(rng *rand.Rand, k, n uint64) *ID {
	switch r := rng.Uint64N(12); {
	case r == 0:
		return nil
	case r == 1:
		return idPtr(chainID(rng.Uint64N(n + 2)))
	case r == 2 && k > 0:
		return idPtr(chainID(rng.Uint64N(k)))
	case k > 0:
		return idPtr(chainID(k - 1))
	}
	return nil
}

// Random version graphs (chains, branches, trash, cycles, missing parents):
// pruning keeps what it kept before, and parents move up the same way.
func TestPruningAsBefore(t *testing.T) {
	rng := rand.New(rand.NewPCG(29, 0))
	gone := 0
	for round := range 1000 {
		n := 1 + rng.Uint64N(map[bool]uint64{true: 300, false: 40}[round%10 == 0])
		links := map[ID]versionLink{}
		for k := range n {
			links[chainID(k)] = versionLink{parent: randomParent(rng, k, n), deleted: rng.Uint64N(3) == 0}
		}
		keep := int64(rng.Uint64N(5))
		if rng.Uint64N(5) == 0 {
			keep = math.MaxInt64
		}
		var head *ID
		if rng.Uint64N(4) != 0 {
			head = idPtr(chainID(rng.Uint64N(n + 1)))
		}
		kept := keptVersions(links, keep, head)
		if want := keptReference(links, keep, head); !reflect.DeepEqual(kept, want) {
			t.Fatalf("round %d: kept %d, want %d", round, len(kept), len(want))
		}
		removed := map[ID]bool{}
		for id, l := range links {
			if !l.deleted && !kept[id] {
				removed[id] = true
			}
		}
		gone += len(removed)
		if got, want := newParents(links, removed), parentsReference(links, removed); !reflect.DeepEqual(got, want) {
			t.Fatalf("round %d: parents differ", round)
		}
	}
	if gone < 1000 {
		t.Fatalf("only %d versions removed", gone)
	}
}

// trashChainWithTips is one live version, a chain of m versions in the trash
// below it and m live branch tips below that.
func trashChainWithTips(m uint64) map[ID]versionLink {
	links := map[ID]versionLink{chainID(0): {}}
	for k := uint64(1); k <= m; k++ {
		links[chainID(k)] = versionLink{parent: idPtr(chainID(k - 1)), deleted: true}
	}
	for k := range m {
		links[chainID(1_000_000+k)] = versionLink{parent: idPtr(chainID(m))}
	}
	return links
}

// K branch tips under a chain of M versions in the trash: every tip walked
// the chain again before.
func TestPruningManyTipsUnderALongTrashChainIsFast(t *testing.T) {
	if testing.Short() {
		t.Skip("slow")
	}
	const m = 8000
	links := trashChainWithTips(m)
	start := time.Now()
	kept := keptVersions(links, 1, idPtr(chainID(1_000_000)))
	took := time.Since(start)
	t.Logf("%d tips under %d versions in the trash: %v", m, m, took)
	if took > 2*time.Second {
		t.Fatalf("took %v", took)
	}
	// every tip and the version at the top
	if len(kept) != m+1 || !kept[chainID(0)] {
		t.Fatalf("kept %d", len(kept))
	}
}

// ---------------------------------------------------------------------------
// Merge steps 6 and 8

var chainLabels = []string{"1", "2", "3", "10", "1.1.1", "1.2.1", "2.1.1", "1.1.2", "1.10.1", "1.1.1.1.1", "2.2.1"}

// randomVersions returns random versions of up to three files: chains,
// branches, parents in other files, missing parents, cycles, shared strings
// and equal times.
func randomVersions(rng *rand.Rand, n uint64) map[ID]*mVersion {
	out := map[ID]*mVersion{}
	for k := range n {
		parent := randomParent(rng, k, n)
		version := strconv.FormatUint(k+1, 10)
		if rng.Uint64N(3) == 0 {
			version = chainLabels[rng.IntN(len(chainLabels))]
		}
		node := chainID(10_000)
		if rng.Uint64N(8) == 0 {
			node = chainID(10_000 + rng.Uint64N(3))
		}
		v := &mVersion{id: chainID(k), node: node, parent: parent, version: version, createdAt: int64(rng.Uint64N(4))}
		if rng.Uint64N(4) == 0 {
			v.deletedAt = new(int64)
		}
		out[v.id] = v
	}
	return out
}

// mergeWith returns a merge result holding copies of versions.
func mergeWith(versions map[ID]*mVersion, buried map[ID]map[string]bool) *mergeResult {
	m := newMergeResult(nil, nil, nil)
	for id, v := range versions {
		w := *v
		m.versions[id] = &w
	}
	m.versionOrder = slices.SortedFunc(maps.Keys(versions), cmpID)
	for node, set := range buried {
		m.buried[node] = maps.Clone(set)
	}
	return m
}

type versionString struct {
	id, parent ID
	version    string
}

func versionStrings(m *mergeResult) []versionString {
	var out []versionString
	for _, id := range slices.SortedFunc(maps.Keys(m.versions), cmpID) {
		v := m.versions[id]
		var p ID
		if v.parent != nil {
			p = *v.parent
		}
		out = append(out, versionString{id, p, v.version})
	}
	return out
}

// Step 6 with an index of the strings renumbers exactly as the walk over
// every version did.
func TestVersionStringsAsBefore(t *testing.T) {
	rng := rand.New(rand.NewPCG(17, 0))
	renumbered := 0
	for round := range 400 {
		n := 1 + rng.Uint64N(map[bool]uint64{true: 300, false: 40}[round%10 == 0])
		versions := randomVersions(rng, n)
		buried := map[ID]map[string]bool{}
		for range rng.Uint64N(4) {
			node := chainID(10_000 + rng.Uint64N(3))
			if buried[node] == nil {
				buried[node] = map[string]bool{}
			}
			buried[node][chainLabels[rng.IntN(len(chainLabels))]] = true
		}
		fast, slow := mergeWith(versions, buried), mergeWith(versions, buried)
		fast.fixVersionStrings()
		slow.fixVersionStringsReference()
		if !reflect.DeepEqual(versionStrings(fast), versionStrings(slow)) {
			t.Fatalf("round %d: strings differ", round)
		}
		if !reflect.DeepEqual(fast.conflicts, slow.conflicts) {
			t.Fatalf("round %d: conflicts differ", round)
		}
		renumbered += len(fast.conflicts)
	}
	if renumbered < 1000 {
		t.Fatalf("only %d versions renumbered", renumbered)
	}
}

// Pruning with the next live version found once removes what walking every
// chain removed, and the parents move up the same way.
func TestMergePruningAsBefore(t *testing.T) {
	rng := rand.New(rand.NewPCG(23, 0))
	removed := 0
	for round := range 400 {
		n := 1 + rng.Uint64N(map[bool]uint64{true: 300, false: 40}[round%10 == 0])
		versions := randomVersions(rng, n)
		signed := map[ID]bool{}
		for k := range n {
			if rng.Uint64N(10) == 0 {
				signed[chainID(k)] = true
			}
		}
		var files []*mNode
		for k := range uint64(3) {
			f := &mNode{id: chainID(10_000 + k), kind: string(KindFile), writable: true}
			switch r := rng.Uint64N(5); r {
			case 0:
			case 1:
				f.keep = new(int64)
				*f.keep = math.MaxInt64
			default:
				f.keep = new(int64)
				*f.keep = int64(rng.Uint64N(4))
			}
			if rng.Uint64N(4) != 0 {
				f.head = idPtr(chainID(rng.Uint64N(n + 1)))
			}
			files = append(files, f)
		}
		fast, slow := mergeWith(versions, nil), mergeWith(versions, nil)
		for _, m := range []*mergeResult{fast, slow} {
			for _, id := range m.versionOrder {
				v := m.versions[id]
				m.byFile[v.node] = append(m.byFile[v.node], v)
			}
		}
		for _, f := range files {
			gone := fast.pruned(f, signed)
			if want := slow.prunedReference(f, signed); !slices.Equal(gone, want) {
				t.Fatalf("round %d: pruned %v, want %v", round, gone, want)
			}
			removed += len(gone)
			fast.removeVersions(f.id, gone, signed)
			slow.removeVersionsReference(f.id, gone, signed)
			if !reflect.DeepEqual(versionStrings(fast), versionStrings(slow)) {
				t.Fatalf("round %d: versions differ", round)
			}
			if !reflect.DeepEqual(fast.versionTombstones, slow.versionTombstones) {
				t.Fatalf("round %d: tombstones differ", round)
			}
		}
	}
	if removed < 1000 {
		t.Fatalf("only %d versions removed", removed)
	}
}

// chainOfVersions is one file with n versions in one chain, every one with
// the string "1": step 6 renumbers all but the first.
func chainOfVersions(n uint64) map[ID]*mVersion {
	out := map[ID]*mVersion{}
	for k := range n {
		v := &mVersion{id: chainID(k), node: chainID(1 << 40), version: "1", createdAt: int64(k)}
		if k > 0 {
			v.parent = idPtr(chainID(k - 1))
		}
		out[v.id] = v
	}
	return out
}

// Step 6 and pruning on 20,000 versions of one file in one chain: every
// version looked at every other one of its file before.
func TestMergeVersionStepsOnALongChainAreFast(t *testing.T) {
	if testing.Short() {
		t.Skip("slow")
	}
	const n = 20000
	m := mergeWith(chainOfVersions(n), nil)
	start := time.Now()
	m.fixVersionStrings()
	keep := int64(3)
	file := &mNode{id: chainID(1 << 40), kind: string(KindFile), writable: true, keep: &keep,
		head: idPtr(chainID(n - 1))}
	m.removeVersions(file.id, m.pruned(file, nil), nil)
	took := time.Since(start)
	t.Logf("%d versions in one chain: step 6 and pruning in %v", n, took)
	if took > 5*time.Second {
		t.Fatalf("took %v", took)
	}
	if len(m.conflicts) != n-1 || len(m.versions) != 4 {
		t.Fatalf("%d renumbered, %d kept", len(m.conflicts), len(m.versions))
	}
	if v := m.versions[chainID(n-1)]; v.version != strconv.Itoa(n) || *v.parent != chainID(n-2) {
		t.Fatalf("head %q", v.version)
	}
	if strings.Count(m.versions[chainID(n-4)].version, ".") != 0 || m.versions[chainID(n-4)].parent != nil {
		t.Fatal("the top of what is left")
	}
}

// The steps as they read before the speed-up: the references.

// fixVersionStrings is step 6: a version whose string is taken, or that no
// longer descends from its parent's, gets a new one.
func (m *mergeResult) fixVersionStringsReference() {
	for _, id := range m.versionOrder {
		v := m.versions[id]
		m.byFile[v.node] = append(m.byFile[v.node], v)
	}
	// parents before their children (device clocks may disagree), then the earliest
	depth := map[ID]int{}
	var depthOf func(id ID, fuel int) int
	depthOf = func(id ID, fuel int) int {
		if d, ok := depth[id]; ok {
			return d
		}
		v := m.versions[id]
		d := 0
		if v.parent != nil {
			if m.versions[*v.parent] == nil || fuel == 0 {
				d = 1
			} else {
				d = depthOf(*v.parent, fuel-1) + 1
			}
		}
		d = min(d, len(m.versions))
		depth[id] = d
		return d
	}
	order := slices.Clone(m.versionOrder)
	for _, id := range order {
		depthOf(id, len(m.versions))
	}
	slices.SortStableFunc(order, func(x, y ID) int {
		if depth[x] != depth[y] {
			return depth[x] - depth[y]
		}
		return compareKeys(m.versions[x].createdAt, x, m.versions[y].createdAt, y)
	})
	for _, id := range order {
		v := m.versions[id]
		taken := m.buried[v.node][v.version]
		for _, w := range m.byFile[v.node] {
			if !taken && w.id != v.id && w.version == v.version && later(v.createdAt, v.id, w.createdAt, w.id) {
				taken = true
			}
		}
		var parentString *string
		if v.parent != nil {
			if p := m.versions[*v.parent]; p != nil {
				parentString = &p.version
			}
		}
		if !taken && descendsFrom(parentString, v.version) {
			continue
		}
		v.version = m.renumberReference(v)
		if v.parent != nil && (*v.parent == v.id || m.versions[*v.parent] == nil) {
			v.parent = nil // as in the model, whose renumber leaves v out
		}
		m.conflict(ConflictRenumbered, id)
	}
}

// renumber returns a new string for v by the branch rule: the parent's
// incremented if free and the parent has no other child, else the first free
// branch.
func (m *mergeResult) renumberReference(v *mVersion) string {
	used := map[string]bool{}
	hasChild := false
	var p *mVersion
	if v.parent != nil && *v.parent != v.id {
		p = m.versions[*v.parent]
	}
	for _, w := range m.byFile[v.node] {
		if w.id == v.id {
			continue
		}
		used[w.version] = true
		if p != nil && w.parent != nil && *w.parent == p.id {
			hasChild = true
		}
	}
	for s := range m.buried[v.node] {
		used[s] = true
	}
	if p == nil {
		for n := 1; n <= len(used)+1; n++ {
			if s := strconv.Itoa(n); !used[s] {
				return s
			}
		}
		return "1"
	}
	if inc := incrementLabel(p.version); !hasChild && !used[inc] {
		return inc
	}
	b := 1
	for b <= len(used) {
		prefix := p.version + "." + strconv.Itoa(b) + "."
		taken := false
		for u := range used {
			if strings.HasPrefix(u, prefix) {
				taken = true
				break
			}
		}
		if !taken {
			break
		}
		b++
	}
	return p.version + "." + strconv.Itoa(b) + ".1"
}

// chooseHeads is step 7: the head of the copy that changed the file later, if

func (m *mergeResult) liveAncestors(p *ID) []ID {
	var out []ID
	for fuel := len(m.versions); fuel > 0 && p != nil; fuel-- {
		v := m.versions[*p]
		if v == nil {
			break
		}
		if v.deletedAt == nil {
			out = append(out, v.id)
		}
		p = v.parent
	}
	return out
}

// pruned returns the versions of n that pruning removes (State.pruned);
// signed versions stay.
func (m *mergeResult) prunedReference(n *mNode, signed map[ID]bool) []ID {
	if n.keep == nil {
		return nil
	}
	k := int(max(*n.keep, 0))
	var live []*mVersion
	for _, v := range m.byFile[n.id] {
		if v.deletedAt == nil {
			live = append(live, v)
		}
	}
	below := map[ID]bool{}
	for _, w := range live {
		for _, i := range m.liveAncestors(w.parent) {
			below[i] = true
		}
	}
	kept := map[ID]bool{}
	for _, anchor := range live {
		if below[anchor.id] && (n.head == nil || *n.head != anchor.id) {
			continue
		}
		kept[anchor.id] = true
		up := m.liveAncestors(anchor.parent)
		for _, i := range up[:min(k, len(up))] {
			kept[i] = true
		}
	}
	var gone []ID
	for _, v := range live {
		if !kept[v.id] && !signed[v.id] {
			gone = append(gone, v.id)
		}
	}
	return gone
}

// removeVersions is State.removeVersions: tombstones, parents move up,
// signatures go.
func (m *mergeResult) removeVersionsReference(file ID, gone []ID, signed map[ID]bool) {
	if len(gone) == 0 {
		return
	}
	own := m.byFile[file]
	out := map[ID]bool{}
	for _, id := range gone {
		out[id] = true
	}
	before := map[ID]*ID{}
	for _, v := range own {
		before[v.id] = v.parent
	}
	surviving := func(p *ID) *ID {
		for fuel := len(before); fuel > 0 && p != nil && out[*p]; fuel-- {
			p = before[*p]
		}
		return p
	}
	for _, id := range gone {
		v := m.versions[id]
		delete(m.versions, id)
		node := v.node
		m.bury(mTombstone{id: id, node: &node, version: v.version})
	}
	own = slices.DeleteFunc(own, func(v *mVersion) bool { return out[v.id] })
	m.byFile[file] = own
	for _, v := range own {
		v.parent = surviving(v.parent)
	}
	anySigned := false
	for _, id := range gone {
		anySigned = anySigned || signed[id]
	}
	if anySigned {
		for id, g := range m.signatures {
			if g.version != nil && out[*g.version] {
				delete(m.signatures, id)
			}
		}
	}
}

// mergePreviews is step 9, previews: of two, the newer, then the sealed one,
