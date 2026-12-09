package amqhora

// Walks up chains of parent links (versions above versions) for many starting
// points at once, in near-linear time in all.
//
// Untrusted files may hold cycles; every walk here ends where a walk with a
// fuel bound would end, so results do not depend on the shortcut.

// skipSeen is what is known about a node the walk skips: the walk from it
// leaves the skipped nodes at exit (nil: at the top of the chain), or, with
// inCycle, reaches cycle cycle at its node index after dist steps and never
// leaves it.
type skipSeen struct {
	exit               *ID
	inCycle            bool
	cycle, index, dist int
}

// skipWalk finds where a walk ends that goes up while the node is one to skip,
// for at most fuel steps: the result of
//
//	for p != nil && skip(*p) && fuel > 0 {
//		p = parent(*p)
//		fuel--
//	}
//
// for every start, with each node visited once over all starts. fuel must be
// at least the number of nodes skip holds for, so only a cycle of skipped
// nodes runs out of it.
type skipWalk struct {
	parent func(ID) *ID
	skip   func(ID) bool
	fuel   int
	seen   map[ID]skipSeen
	cycles [][]ID
}

func newSkipWalk(parent func(ID) *ID, skip func(ID) bool, fuel int) *skipWalk {
	return &skipWalk{parent: parent, skip: skip, fuel: fuel, seen: map[ID]skipSeen{}}
}

// end returns where the walk from start ends.
func (w *skipWalk) end(start *ID) *ID {
	if start == nil || !w.skip(*start) || w.fuel <= 0 {
		return start
	}
	s := *start
	if _, ok := w.seen[s]; !ok {
		w.explore(s)
	}
	seen := w.seen[s]
	if !seen.inCycle {
		return seen.exit
	}
	// fuel steps from s: dist of them reach the cycle
	c := w.cycles[seen.cycle]
	at := c[(seen.index+w.fuel-min(seen.dist, w.fuel))%len(c)]
	return &at
}

func (w *skipWalk) explore(s ID) {
	var path []ID
	onPath := map[ID]int{}
	x := &s
	var known *ID // the walk reached a node an earlier walk saw
	loop := -1    // the walk came back to this index of its own path
	for x != nil && w.skip(*x) {
		id := *x
		if _, ok := w.seen[id]; ok {
			known = &id
			break
		}
		if i, ok := onPath[id]; ok {
			loop = i
			break
		}
		onPath[id] = len(path)
		path = append(path, id)
		x = w.parent(id)
	}
	n := len(path)
	switch {
	case known != nil:
		k := w.seen[*known]
		for i, id := range path {
			s := k
			if k.inCycle {
				s.dist = k.dist + (n - i)
			}
			w.seen[id] = s
		}
	case loop >= 0:
		cycle := len(w.cycles)
		w.cycles = append(w.cycles, path[loop:])
		for i, id := range path {
			if i >= loop {
				w.seen[id] = skipSeen{inCycle: true, cycle: cycle, index: i - loop}
			} else {
				w.seen[id] = skipSeen{inCycle: true, cycle: cycle, dist: loop - i}
			}
		}
	default:
		// it left the skipped nodes at x
		var exit *ID
		if x != nil {
			e := *x
			exit = &e
		}
		for _, id := range path {
			w.seen[id] = skipSeen{exit: exit}
		}
	}
}

// budgets marks up to steps nodes above a start for many starts: a walk stops
// where an earlier one passed with at least as many steps left, so each node
// is passed only when that count grows.
type budgets map[ID]int

// walk calls keep with the first steps nodes of the walk first, up(first), ...
// (fewer if it ends), as walking it would, but for those an earlier walk
// already passed with as many steps left.
func (b budgets) walk(first *ID, steps int, up func(ID) *ID, keep func(ID)) {
	for x := first; x != nil && steps > 0; x = up(*x) {
		if b[*x] >= steps {
			return
		}
		b[*x] = steps
		keep(*x)
		steps--
	}
}
