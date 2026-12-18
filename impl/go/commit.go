package amqhora

// Group commit: the writes of several goroutines on one container share one
// commit, and so one sync of the disk.
//
// A commit costs a sync: microseconds where the drive's cache absorbs it,
// milliseconds where it does not (WithFullSync, or a disk without a cache).
// Writes on one container run one at a time behind its lock, so without
// grouping, goroutines that write at the same time wait for one sync each.
//
// A write that finishes while other writes are coming (waiting for the lock,
// or still reading their content) leaves its transaction open for them. Each
// write runs in a savepoint of it, so a write that fails rolls back only
// itself. The last write of a group commits, or any other call that takes
// the lock, or a write of the group that has waited as long as a commit
// takes; the writes of the group return only then: a write that returns is
// committed, as before. If the commit fails, every write of the group fails.
// A write that fails while others are in its group commits them first: its
// checks saw their changes, so its error holds only if they commit, and it
// returns the commit's error if they do not. The statements of a write in a
// group run to their end even if its context ends meanwhile, since SQLite
// may answer an interrupt by rolling back the whole transaction; the write
// then fails at its next statement, alone.
// A read through the package's own connection sees only committed state,
// since it commits an open group first.

import (
	"context"
	"sync/atomic"
	"time"
)

const (
	// maxGroup is the most writes one commit takes.
	maxGroup = 64
	// maxCommitWait is the longest a write waits for others to join its
	// group before it commits the group itself, whatever commits cost;
	// minCommitWait the shortest.
	maxCommitWait = 10 * time.Millisecond
	minCommitWait = 50 * time.Microsecond
)

// groups is the group commit state of a container, outside its lock.
type groups struct {
	waiting  atomic.Int64 // goroutines about to take the lock to write
	coming   atomic.Int64 // writes reading their content, which take the lock to write next
	commitNs atomic.Int64 // how long a commit takes, in nanoseconds: a moving average
	// writes and commits so far, for the tests
	writes, commits atomic.Uint64
}

// openGroup is the group of writes whose transaction is open; the container's
// group, guarded by its lock.
type openGroup struct {
	members int           // the writes in it that succeeded
	done    chan struct{} // closed once the group is committed or failed
	err     error         // why its commit failed; set before done is closed
}

// comingWrite is a write that reads its content before it writes: other
// writes leave their group open for it until it arrives (grouped) or gives
// up (arrive, deferred).
type comingWrite struct {
	g       *groups
	arrived bool
}

// come registers a write that is coming.
func (g *groups) come() *comingWrite {
	g.coming.Add(1)
	return &comingWrite{g: g}
}

// arrive ends the write's coming; it does nothing the second time, or on nil.
func (w *comingWrite) arrive() {
	if w != nil && !w.arrived {
		w.arrived = true
		w.g.coming.Add(-1)
	}
}

// patience is how long a write waits for its group's commit before it
// commits the group itself: as long as a commit takes, so that waiting costs
// at most what one more commit would.
func (g *groups) patience() time.Duration {
	return min(max(time.Duration(g.commitNs.Load()), minCommitWait), maxCommitWait)
}

// grouped runs body as one write: in a savepoint of the open group, or of a
// new one. It returns once the write is committed, with body's error or the
// commit's. coming, if not nil, is the write's registration while it read its
// content. A panic in body rolls back its savepoint, commits the others of
// the group, releases the lock and goes on.
func (c *Container) grouped(ctx context.Context, coming *comingWrite, body func() error) error {
	c.groups.waiting.Add(1)
	coming.arrive()
	unlock, err := c.acquireJoining(ctx)
	c.groups.waiting.Add(-1)
	if err != nil {
		return err
	}
	locked := true
	defer func() {
		if locked {
			unlock()
		}
	}()
	g := c.group
	if g == nil {
		if g, err = c.beginGroup(ctx); err != nil {
			return err
		}
	}
	broken, outcome := c.write(ctx, body)
	if outcome == nil {
		g.members++
	} else if !broken && g.members > 0 {
		// its checks saw the writes of the others, not yet committed: its
		// error holds only if they commit; if not, it fails with them
		if err := c.settle(); err != nil {
			return err
		}
		return outcome
	}
	others := c.groups.waiting.Load() + c.groups.coming.Load()
	// a group without a write in it has nobody to commit it later
	if !broken && g.members > 0 && g.members < maxGroup && others > 0 {
		// a write that comes commits, or whoever takes the lock after it, or
		// a write of the group that waited long enough
		unlock()
		locked = false
		if outcome != nil {
			return outcome
		}
		return c.waitFor(g)
	}
	committed := c.settle()
	if outcome != nil {
		return outcome
	}
	return committed
}

// beginGroup begins the transaction of a new group; the caller holds the
// lock and no group is open.
func (c *Container) beginGroup(ctx context.Context) (*openGroup, error) {
	if _, err := c.conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return nil, err
	}
	if err := c.dropStaleKey(ctx); err != nil {
		_, _ = c.conn.ExecContext(context.WithoutCancel(ctx), "ROLLBACK")
		return nil, err
	}
	c.group = &openGroup{done: make(chan struct{})}
	return c.group, nil
}

// write runs body in a savepoint of the open group and keeps what it did,
// or rolls it back on an error or a panic. broken reports that the group's
// transaction is gone with the savepoint (an error or an interrupt can make
// SQLite roll back the whole transaction): the group must be settled at once,
// and fails.
func (c *Container) write(ctx context.Context, body func() error) (broken bool, err error) {
	if _, err := c.conn.ExecContext(ctx, "SAVEPOINT amqhora_write"); err != nil {
		return true, err
	}
	kept := false
	defer func() {
		if kept {
			return
		}
		background := context.WithoutCancel(ctx)
		if _, rerr := c.conn.ExecContext(background, "ROLLBACK TO amqhora_write"); rerr != nil {
			broken = true
		} else if _, rerr := c.conn.ExecContext(background, "RELEASE amqhora_write"); rerr != nil {
			broken = true
		}
		if p := recover(); p != nil {
			// the others in the group must not wait for a write that is gone
			_ = c.settle()
			panic(p)
		}
	}()
	if err := body(); err != nil {
		return false, err
	}
	// a statement in a group runs to its end (dbConn.uninterrupted)
	if err := ctx.Err(); err != nil {
		return false, err
	}
	if _, err := c.conn.ExecContext(context.WithoutCancel(ctx), "RELEASE amqhora_write"); err != nil {
		return false, err // rolled back by the deferred function
	}
	kept = true
	return false, nil
}

// waitFor waits for the commit of group g; if it takes longer than a commit,
// commits it.
func (c *Container) waitFor(g *openGroup) error {
	for {
		t := time.NewTimer(c.groups.patience())
		select {
		case <-g.done:
			t.Stop()
			return g.err
		case <-t.C:
		}
		unlock, err := c.acquireJoining(context.Background())
		if err != nil {
			// closed: Close committed the group first
			<-g.done
			return g.err
		}
		if c.group == g {
			_ = c.settle()
		}
		unlock()
	}
}

// settle commits the open group, if there is one, and lets its writes
// return; the caller holds the lock.
func (c *Container) settle() error {
	g := c.group
	if g == nil {
		return nil
	}
	c.group = nil
	background := context.Background()
	started := time.Now()
	_, err := c.conn.ExecContext(background, "COMMIT")
	took := int64(time.Since(started))
	if average := c.groups.commitNs.Load(); average != 0 {
		took = average - average/8 + took/8
	}
	c.groups.commitNs.Store(took)
	if err != nil {
		// nothing to roll back if SQLite already did
		_, _ = c.conn.ExecContext(background, "ROLLBACK")
	}
	c.groups.commits.Add(1)
	c.groups.writes.Add(uint64(g.members))
	g.err = err
	close(g.done)
	return err
}

// settleAfter commits the open group if err is set: a statement that failed
// outside a write's savepoint may have taken the group's transaction with it,
// and a group that goes on without one would commit its later writes one by
// one. The caller holds the lock.
func (c *Container) settleAfter(err error) {
	if err != nil {
		_ = c.settle()
	}
}

// viewJoining runs body in a read transaction, or inside the open group: for
// the checks a write makes before it reads its content, which it makes again
// when it commits. If body fails inside the group, the group is committed
// first, so that body's error holds against committed state: if the commit
// fails, body runs again, in a read transaction.
func (c *Container) viewJoining(ctx context.Context, body func() error) error {
	unlock, err := c.acquireJoining(ctx)
	if err != nil {
		return err
	}
	defer unlock()
	if c.group == nil {
		return c.transaction(ctx, false, body)
	}
	err = body()
	if err != nil && c.settle() != nil {
		// the checks saw writes of the group that are gone: check again
		return c.transaction(ctx, false, body)
	}
	return err
}

// shielded reports that a group holds writes of others, so that a statement
// must not be interrupted (dbConn.uninterrupted); the caller holds the lock.
func (c *Container) shielded() bool {
	return c.group != nil && c.group.members > 0
}
