package amqhora

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// Group commit: writes of goroutines at the same time share a commit.

// groupCommits returns how many writes succeeded through grouped so far,
// and in how many commits.
func (c *Container) groupCommits() (writes, commits uint64) {
	return c.groups.writes.Load(), c.groups.commits.Load()
}

// crowd makes a file whose write holds the lock for hold, inside its
// transaction, while others goroutines each make a folder named name(n);
// it returns what they returned.
func crowd(t *testing.T, c *Container, others int, hold time.Duration, name func(int) string) []error {
	t.Helper()
	ctx := context.Background()
	f := get[ID](t)(c.CreateFile(ctx, RootID, "slow"))
	var start sync.WaitGroup
	start.Add(others + 1)
	var wg sync.WaitGroup
	errs := make([]error, others)
	wg.Add(others)
	for n := range others {
		go func() {
			defer wg.Done()
			start.Done()
			start.Wait()
			_, errs[n] = c.CreateFolder(ctx, RootID, name(n))
		}()
	}
	_, err := c.WriteFromWith(ctx, f, strings.NewReader("x"), "text/plain", func(*WriteTx, ID) error {
		start.Done()
		start.Wait()
		// the others now wait for the lock
		time.Sleep(hold)
		return nil
	})
	ok(t, err)
	wg.Wait()
	return errs
}

func TestWritesAtTheSameTimeShareCommits(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "g.amqhora")
	c := get[*Container](t)(Create(ctx, path, WithChunkSize(4)))
	defer c.Close()
	writes, commits := c.groupCommits()
	for _, err := range crowd(t, c, 8, 100*time.Millisecond, func(n int) string { return fmt.Sprintf("f%d", n) }) {
		ok(t, err)
	}
	w, n := c.groupCommits()
	if w-writes != 10 {
		t.Fatalf("%d writes, want a file, its version and 8 folders", w-writes)
	}
	if n-commits >= 5 {
		t.Fatalf("%d commits for 10 writes", n-commits)
	}
	// all of it is there, also for another connection
	other := get[*Container](t)(Open(ctx, path))
	defer other.Close()
	for n := range 8 {
		if _, err := other.NodeAt(ctx, fmt.Sprintf("/f%d", n)); err != nil {
			t.Fatalf("f%d: %v", n, err)
		}
	}
	// one write alone commits at once
	writes, commits = c.groupCommits()
	get[ID](t)(c.CreateFolder(ctx, RootID, "alone"))
	if w, n := c.groupCommits(); w != writes+1 || n != commits+1 {
		t.Fatalf("%d writes in %d commits, want 1 in 1", w-writes, n-commits)
	}
}

func TestAFailedWriteLeavesTheOthersOfItsGroup(t *testing.T) {
	ctx := context.Background()
	c := get[*Container](t)(Create(ctx, Memory, WithChunkSize(4)))
	defer c.Close()
	// two of them want the same name: one of the two fails
	errs := crowd(t, c, 6, 50*time.Millisecond, func(n int) string {
		if n < 2 {
			return "same"
		}
		return fmt.Sprintf("f%d", n)
	})
	failed := 0
	for _, err := range errs {
		if err != nil {
			failed++
			if !errors.Is(err, ErrNameTaken) {
				t.Fatalf("got %v", err)
			}
		}
	}
	if failed != 1 {
		t.Fatalf("%d failed: %v", failed, errs)
	}
	children := get[[]Node](t)(c.Children(ctx, RootID))
	if len(children) != 6 { // slow and five folders
		t.Fatalf("%d children", len(children))
	}
}

func TestAPanicInAWriteLeavesTheOthersOfItsGroup(t *testing.T) {
	ctx := context.Background()
	c := get[*Container](t)(Create(ctx, filepath.Join(t.TempDir(), "p.amqhora"), WithChunkSize(4)))
	defer c.Close()
	f := get[ID](t)(c.CreateFile(ctx, RootID, "a"))
	var start sync.WaitGroup
	start.Add(5)
	panicked := make(chan any, 1)
	go func() {
		defer func() { panicked <- recover() }()
		_, _ = c.WriteFromWith(ctx, f, strings.NewReader("x"), "text/plain", func(*WriteTx, ID) error {
			start.Done()
			start.Wait()
			time.Sleep(50 * time.Millisecond)
			panic("in the transaction")
		})
	}()
	var wg sync.WaitGroup
	ids := make([]ID, 4)
	errs := make([]error, 4)
	wg.Add(4)
	for n := range 4 {
		go func() {
			defer wg.Done()
			start.Done()
			start.Wait()
			ids[n], errs[n] = c.CreateFolder(ctx, RootID, fmt.Sprintf("f%d", n))
		}()
	}
	if p := <-panicked; p != "in the transaction" {
		t.Fatalf("recovered %v", p)
	}
	wg.Wait()
	for n := range 4 {
		ok(t, errs[n])
		get[Node](t)(c.Node(ctx, ids[n]))
	}
	if n := get[Node](t)(c.Node(ctx, f)); n.Head != nil {
		t.Fatal("the panicking write left a version")
	}
	// and the container works on
	get[ID](t)(c.Write(ctx, f, []byte("after"), "text/plain"))
}
