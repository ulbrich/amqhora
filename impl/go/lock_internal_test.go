package amqhora

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"
)

// A caller waiting for the container's lock returns ctx.Err() when its
// context ends, while another operation holds the lock.
func TestWaitingForTheLockIsCancellable(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	unlock, err := c.lock(ctx) // a long operation
	if err != nil {
		t.Fatal(err)
	}
	cctx, cancel := context.WithCancel(ctx)
	done := make(chan error, 1)
	go func() {
		_, err := c.CreateFolder(cctx, RootID, "waits")
		done <- err
	}()
	select {
	case err := <-done:
		t.Fatalf("returned while the lock was held: %v", err)
	case <-time.After(20 * time.Millisecond):
	}
	cancel()
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("got %v, want context.Canceled", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the waiting caller was not cancelled")
	}
	unlock()
	if n, err := c.Children(ctx, RootID); err != nil || len(n) != 0 {
		t.Fatalf("children %v, %v", n, err)
	}
}

// An ended context fails before the lock, also when the lock is free.
func TestLockWithEndedContext(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	cctx, cancel := context.WithCancel(ctx)
	cancel()
	if _, err := c.lock(cctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("got %v", err)
	}
	if _, err := c.Root(cctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("got %v", err)
	}
}

// Every method that takes the lock returns ErrClosed after Close; closing
// again does nothing.
func TestClosedContainer(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory)
	if err != nil {
		t.Fatal(err)
	}
	f, err := c.CreateFile(ctx, RootID, "f", WithContent(Bytes([]byte("x"))), WithMediaType("text/plain"))
	if err != nil {
		t.Fatal(err)
	}
	r, err := c.OpenReader(ctx, f)
	if err != nil {
		t.Fatal(err)
	}
	if err := c.Close(); err != nil {
		t.Fatal(err)
	}
	if err := c.Close(); err != nil {
		t.Fatalf("second Close: %v", err)
	}
	calls := map[string]func() error{
		"Root":       func() error { _, err := c.Root(ctx); return err },
		"Node":       func() error { _, err := c.Node(ctx, f); return err },
		"Children":   func() error { _, err := c.Children(ctx, RootID); return err },
		"CreateFile": func() error { _, err := c.CreateFile(ctx, RootID, "g"); return err },
		"Rename":     func() error { return c.Rename(ctx, f, "h") },
		"Write": func() error {
			_, err := c.Write(ctx, f, Bytes([]byte("y")),
				WithMediaType("text/plain"))
			return err
		},
		"streamed Write": func() error {
			_, err := c.Write(ctx, f, Stream(errReader{}), WithMediaType("text/plain"))
			return err
		},
		"Read":        func() error { _, err := c.Read(ctx, f); return err },
		"Version":     func() error { _, err := c.Version(ctx, f); return err },
		"Properties":  func() error { _, err := c.Properties().All(ctx); return err },
		"SetProperty": func() error { return c.Properties().Set(ctx, "k", "v") },
		"AddPassword": func() error { _, err := c.Encryption().AddPassword(ctx, "pw", ""); return err },
		"Unlock":      func() error { return c.Encryption().Unlock(ctx, "pw") },
		"Keys":        func() error { _, err := c.Encryption().Keys(ctx); return err },
		"Dump":        func() error { _, err := c.dumpView(ctx); return err },
		"Search":      func() error { _, err := c.Search().Query(ctx, "x", 1); return err },
		"Reader":      func() error { _, err := r.Read(make([]byte, 1)); return err },
	}
	for name, call := range calls {
		if err := call(); !errors.Is(err, ErrClosed) {
			t.Errorf("%s: got %v, want ErrClosed", name, err)
		}
	}
}

type errReader struct{}

func (errReader) Read([]byte) (int, error) { return 0, errors.New("never read") }

// A password's key is derived without the lock: another caller runs
// meanwhile, for Unlock, AddPassword and RekeyWithPassword alike.
func TestDerivationDoesNotHoldTheLock(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory, withArgon2(8, 1))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := c.Encryption().AddPassword(ctx, "one", ""); err != nil {
		t.Fatal(err)
	}
	others := 0
	beforeDerive = func() {
		done := make(chan error, 1)
		go func() {
			_, err := c.CreateFolder(ctx, RootID, fmt.Sprintf("during %d", others))
			done <- err
		}()
		select {
		case err := <-done:
			if err != nil {
				t.Error(err)
			}
			others++
		case <-time.After(5 * time.Second):
			t.Error("another caller waited for the derivation")
		}
	}
	defer func() { beforeDerive = nil }()
	c.Encryption().Lock()
	if err := c.Encryption().Unlock(ctx, "one"); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Encryption().AddPassword(ctx, "two", ""); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Encryption().RekeyWithPassword(ctx, "three", ""); err != nil {
		t.Fatal(err)
	}
	if others != 3 {
		t.Fatalf("%d callers ran during the derivations, want 3", others)
	}
	beforeDerive = nil
	c.Encryption().Lock()
	if err := c.Encryption().Unlock(ctx, "three"); err != nil {
		t.Fatal(err)
	}
}

// A context that ends while a key is derived ends Unlock and AddPassword
// with ctx.Err(), and they change nothing.
func TestDerivationIsCancellable(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory, withArgon2(8, 1))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := c.Encryption().AddPassword(ctx, "one", ""); err != nil {
		t.Fatal(err)
	}
	// two wrappings: Unlock derives for the first, then sees ctx end
	if _, err := c.Encryption().AddPassword(ctx, "two", ""); err != nil {
		t.Fatal(err)
	}
	c.Encryption().Lock()
	cctx, cancel := context.WithCancel(ctx)
	beforeDerive = cancel
	defer func() { beforeDerive = nil }()
	if err := c.Encryption().Unlock(cctx, "two"); !errors.Is(err, context.Canceled) {
		t.Fatalf("Unlock: got %v", err)
	}
	if c.Encryption().IsUnlocked() {
		t.Fatal("unlocked after cancel")
	}
	beforeDerive = nil
	if err := c.Encryption().Unlock(ctx, "one"); err != nil {
		t.Fatal(err)
	}
	keys, _ := c.Encryption().Keys(ctx)
	cctx, cancel = context.WithCancel(ctx)
	beforeDerive = cancel
	if _, err := c.Encryption().AddPassword(cctx, "three", ""); !errors.Is(err, context.Canceled) {
		t.Fatalf("AddPassword: got %v", err)
	}
	beforeDerive = nil
	if after, _ := c.Encryption().Keys(ctx); len(after) != len(keys) {
		t.Fatalf("%d keys after a cancelled AddPassword, want %d", len(after), len(keys))
	}
}
