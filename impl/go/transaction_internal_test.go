package amqhora

import (
	"context"
	"errors"
	"reflect"
	"testing"
	"time"
)

// Failures inside a transaction, after a change: everything rolls back and
// the container stays usable.

func TestPanicInsideATransactionRollsBack(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	before, _ := c.Dump(ctx)
	func() {
		defer func() {
			if recover() == nil {
				t.Fatal("no panic")
			}
		}()
		c.change(ctx, func(now int64) error {
			if _, err := c.conn.ExecContext(ctx, "INSERT INTO nodes (id, parent_id, type, name, created_at, updated_at, changed_at) "+
				"VALUES (x'00000000000000000000000000000001', ?, 'folder', 'x', 0, 0, 0)", RootID[:]); err != nil {
				t.Fatal(err)
			}
			panic("inside")
		})
	}()
	if after, _ := c.Dump(ctx); !reflect.DeepEqual(after, before) {
		t.Fatalf("the panic left changes: %+v", after)
	}
	if _, err := c.CreateFolder(ctx, RootID, "x"); err != nil {
		t.Fatal(err)
	}
}

func TestCancelDuringAWriteRollsBack(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory, WithChunkSize(1))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	f, err := c.CreateFile(ctx, RootID, "f")
	if err != nil {
		t.Fatal(err)
	}
	before, _ := c.Dump(ctx)
	content := make([]byte, 200_000)
	cancelled := 0
	for _, d := range []time.Duration{time.Millisecond, 5 * time.Millisecond, 20 * time.Millisecond} {
		cctx, cancel := context.WithTimeout(ctx, d)
		_, err := c.Write(cctx, f, content, "application/octet-stream")
		cancel()
		if err == nil {
			break // the machine was faster than the timeout
		}
		if !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("got %v", err)
		}
		cancelled++
		if after, _ := c.Dump(ctx); !reflect.DeepEqual(after, before) {
			t.Fatal("a cancelled Write left changes")
		}
	}
	if cancelled == 0 {
		t.Skip("every write finished before its timeout")
	}
	if _, err := c.Write(ctx, f, []byte("after"), "text/plain"); err != nil {
		t.Fatal(err)
	}
}

func TestDamagedSizeDoesNotExhaustMemory(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	f, _ := c.CreateFile(ctx, RootID, "f")
	if _, err := c.Write(ctx, f, []byte("x"), "text/plain"); err != nil {
		t.Fatal(err)
	}
	if _, err := c.conn.ExecContext(ctx, "UPDATE blobs SET size = 1 << 50"); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Read(ctx, f); !errors.Is(err, ErrCorrupt) {
		t.Fatalf("got %v", err)
	}
}

func TestCompareVersions(t *testing.T) {
	for _, tc := range []struct {
		a, b string
		sign int
	}{{"1.0", "1.0", 0}, {"1.0", "1", 0}, {"1.2", "1.10", -1}, {"99999999999999999999", "1.0", 1}, {"01.0", "1.0", 0}} {
		if got := compareVersions(tc.a, tc.b); (got > 0) != (tc.sign > 0) || (got < 0) != (tc.sign < 0) {
			t.Errorf("compareVersions(%q, %q) = %d", tc.a, tc.b, got)
		}
	}
}
