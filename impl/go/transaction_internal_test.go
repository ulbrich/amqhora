package amqhora

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"strings"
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
	before, _ := c.dumpView(ctx)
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
	if after, _ := c.dumpView(ctx); !reflect.DeepEqual(after, before) {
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
	before, _ := c.dumpView(ctx)
	content := make([]byte, 200_000)
	cancelled := 0
	for _, d := range []time.Duration{time.Millisecond, 5 * time.Millisecond, 20 * time.Millisecond} {
		cctx, cancel := context.WithTimeout(ctx, d)
		_, err := c.Write(cctx, f, Bytes(content), WithMediaType("application/octet-stream"))
		cancel()
		if err == nil {
			break // the machine was faster than the timeout
		}
		if !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("got %v", err)
		}
		cancelled++
		if after, _ := c.dumpView(ctx); !reflect.DeepEqual(after, before) {
			t.Fatal("a cancelled Write left changes")
		}
	}
	if cancelled == 0 {
		t.Skip("every write finished before its timeout")
	}
	if _, err := c.Write(ctx, f, Bytes([]byte("after")), WithMediaType("text/plain")); err != nil {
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
	if _, err := c.Write(ctx, f, Bytes([]byte("x")), WithMediaType("text/plain")); err != nil {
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

// Import reads an entry once, into staging, before its transaction: an
// entry larger than a chunk that is shorter than declared fails with
// ErrDamagedArchive at the last check of its Write, and nothing is stored.
func TestImportedContentShorterThanDeclaredFails(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory, WithChunkSize(4))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	f, err := c.CreateFile(ctx, RootID, "f")
	if err != nil {
		t.Fatal(err)
	}
	before, _ := c.dumpView(ctx)
	opened := 0
	items := []importItem{{path: "f", size: 10, open: func() (io.ReadCloser, error) {
		opened++
		return io.NopCloser(strings.NewReader("012345678")), nil
	}}}
	content, err := c.stageImport(ctx, items, stagingKey{}, true)
	if err != nil {
		t.Fatal(err)
	}
	defer content.drop(ctx)
	err = c.change(ctx, func(int64) error { return c.writeItem(ctx, f, content.entries[0], "text/plain", versionNote{}) })
	if !errors.Is(err, ErrDamagedArchive) {
		t.Fatalf("got %v", err)
	}
	if opened != 1 {
		t.Fatalf("the entry was read %d times", opened)
	}
	if after, _ := c.dumpView(ctx); !reflect.DeepEqual(after, before) {
		t.Fatal("the failed import left changes")
	}
}

// An export that would need ZIP64 fails before anything is written.
func TestExportTooLargeForZIP(t *testing.T) {
	path := filepath.Join(t.TempDir(), "a.zip")
	many := make([]exportItem, 0xffff)
	for i := range many {
		many[i] = exportItem{path: fmt.Sprint(i)}
	}
	unread := func(func([]byte) error) error { t.Fatal("content read"); return nil }
	for what, items := range map[string][]exportItem{
		"65535 entries": many,
		"4 GiB entry":   {{path: "a", size: 0xffffffff, chunks: unread}},
	} {
		if err := exportZIP(path, items); !errors.Is(err, ErrTooLargeForZIP) {
			t.Errorf("%s: got %v", what, err)
		}
		if _, err := os.Lstat(path); !errors.Is(err, fs.ErrNotExist) {
			t.Errorf("%s: the file was written", what)
		}
	}
	if err := exportZIP(path, many[:0xfffe]); err != nil {
		t.Fatalf("65534 entries: %v", err)
	}
}

// A failed CreateFile with bytes leaves no file behind: neither when the
// write checks fail after the node is inserted, nor on a failure injected
// after the node and the blob are stored.
func TestFailedCreateFileWithBytesLeavesNothing(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	before, _ := c.dumpView(ctx)
	if _, err := c.CreateFile(ctx, RootID, "a.txt", WithContent(Bytes([]byte("x"))),
		WithMediaType("bad")); !errors.Is(err, ErrInvalidMediaType) {
		t.Fatalf("got %v, want ErrInvalidMediaType", err)
	}
	if after, _ := c.dumpView(ctx); !reflect.DeepEqual(after, before) {
		t.Fatalf("the failed write checks left changes: %+v", after)
	}
	trigger := "CREATE TEMP TRIGGER fail BEFORE INSERT ON main.versions BEGIN SELECT RAISE(ABORT, 'boom'); END"
	if _, err := c.conn.ExecContext(ctx, trigger); err != nil {
		t.Fatal(err)
	}
	if _, err := c.CreateFile(ctx, RootID, "a.txt", WithContent(Bytes([]byte("x"))),
		WithMediaType("text/plain")); err == nil {
		t.Fatal("CreateFile with bytes succeeded")
	}
	if after, _ := c.dumpView(ctx); !reflect.DeepEqual(after, before) {
		t.Fatalf("the injected failure left changes: %+v", after)
	}
	if _, err := c.conn.ExecContext(ctx, "DROP TRIGGER temp.fail"); err != nil {
		t.Fatal(err)
	}
	f, err := c.CreateFile(ctx, RootID, "a.txt", WithContent(Bytes([]byte("x"))), WithMediaType("text/plain"),
		WithComment("first"))
	if err != nil {
		t.Fatal(err)
	}
	n, err := c.Node(ctx, f)
	if err != nil {
		t.Fatal(err)
	}
	v, err := c.Version(ctx, *n.Head)
	if err != nil {
		t.Fatal(err)
	}
	if v.Label != "1" || v.Comment != "first" {
		t.Fatalf("head %q with comment %q, want 1 and first", v.Label, v.Comment)
	}
}
