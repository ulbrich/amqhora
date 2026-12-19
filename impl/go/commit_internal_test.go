package amqhora

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"modernc.org/sqlite"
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
	_, err := c.Write(ctx, f, Stream(strings.NewReader("x")), WithMediaType("text/plain"),
		WithTransaction(func(tx *WriteTx) error {
			start.Done()
			start.Wait()
			// the others now wait for the lock
			time.Sleep(hold)
			return nil
		}))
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
		_, _ = c.Write(ctx, f, Stream(strings.NewReader("x")), WithMediaType("text/plain"),
			WithTransaction(func(tx *WriteTx) error {
				start.Done()
				start.Wait()
				time.Sleep(50 * time.Millisecond)
				panic("in the transaction")
			}))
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
	get[ID](t)(c.Write(ctx, f, Bytes([]byte("after")), WithMediaType("text/plain")))
}

// cancelInStatement, if set, is called by the SQL function
// x_test_cancel, which then waits long enough for the driver to interrupt
// the statement it runs in, if it does that.
var cancelInStatement atomic.Pointer[context.CancelFunc]

var registerCancelFunction = sync.OnceFunc(func() {
	sqlite.MustRegisterScalarFunction("x_test_cancel", 1, func(_ *sqlite.FunctionContext, args []driver.Value) (driver.Value, error) {
		if cancel := cancelInStatement.Load(); cancel != nil {
			(*cancel)()
			time.Sleep(100 * time.Millisecond)
		}
		return args[0], nil
	})
})

// queued runs the functions one after the other in goroutines, each once
// the one before waits for the lock that the caller holds; it returns at
// once, and wait waits for all of them.
func queued(fns ...func()) (wait func()) {
	var wg sync.WaitGroup
	for _, fn := range fns {
		wg.Add(1)
		go func() {
			defer wg.Done()
			fn()
		}()
		time.Sleep(30 * time.Millisecond)
	}
	return wg.Wait
}

func TestACancelledWriteFailsAloneInItsGroup(t *testing.T) {
	registerCancelFunction()
	ctx := context.Background()
	c := get[*Container](t)(Create(ctx, filepath.Join(t.TempDir(), "c.amqhora"), WithChunkSize(4)))
	defer c.Close()
	db := get[*sql.DB](t)(c.OpenAppDB(ctx))
	defer db.Close()
	get[sql.Result](t)(db.ExecContext(ctx, "CREATE TABLE x_t (v TEXT)"))
	get[sql.Result](t)(db.ExecContext(ctx, "INSERT INTO x_t VALUES ('a')"))
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	g := get[ID](t)(c.CreateFile(ctx, RootID, "g"))
	cctx, cancel := context.WithCancel(ctx)
	defer cancel()
	cancelInStatement.Store(&cancel)
	defer cancelInStatement.Store(nil)
	var folderErr, cancelledErr error
	var wait func()
	_, err := c.Write(ctx, f, Stream(strings.NewReader("x")), WithMediaType("text/plain"),
		WithTransaction(func(tx *WriteTx) error {
			wait = queued(func() {
				_, folderErr = c.CreateFolder(ctx, RootID, "d")
			}, func() {
				_, cancelledErr = c.Write(cctx, g, Stream(strings.NewReader("y")), WithMediaType("text/plain"),
					WithTransaction(func(tx *WriteTx) error {
						_, err := tx.Exec(cctx, "UPDATE x_t SET v = x_test_cancel(v)")
						return err
					}))
			})
			return nil
		}))
	wait()
	if err != nil || folderErr != nil {
		t.Fatalf("the others of the group failed: %v, %v", err, folderErr)
	}
	if !errors.Is(cancelledErr, context.Canceled) {
		t.Fatalf("the cancelled write returned %v", cancelledErr)
	}
	if n := get[Node](t)(c.Node(ctx, f)); n.Head == nil {
		t.Fatal("the first write is gone")
	}
	if n := get[Node](t)(c.Node(ctx, g)); n.Head != nil {
		t.Fatal("the cancelled write left a version")
	}
	get[Node](t)(c.NodeAt(ctx, "/d"))
}

// A write whose checks fail on the uncommitted changes of its group reports
// that only if they commit.
func TestAFailedCheckHoldsOnlyIfTheGroupCommits(t *testing.T) {
	for _, streamed := range []bool{false, true} {
		t.Run(fmt.Sprintf("streamed=%v", streamed), func(t *testing.T) {
			ctx := context.Background()
			c := get[*Container](t)(Create(ctx, filepath.Join(t.TempDir(), "n.amqhora"), WithChunkSize(4)))
			defer c.Close()
			db := get[*sql.DB](t)(c.OpenAppDB(ctx))
			defer db.Close()
			// a row that breaks a deferred foreign key makes the commit fail
			get[sql.Result](t)(db.ExecContext(ctx, "CREATE TABLE x_p (id INTEGER PRIMARY KEY)"))
			get[sql.Result](t)(db.ExecContext(ctx, "CREATE TABLE x_c (p INTEGER REFERENCES x_p(id) DEFERRABLE INITIALLY DEFERRED)"))
			var second ID
			var secondErr error
			var wait func()
			_, err := c.CreateFile(ctx, RootID, "foo", WithContent(Stream(strings.NewReader("x"))),
				WithMediaType("text/plain"),
				WithTransaction(func(tx *WriteTx) error {
					if _, err := tx.Exec(ctx, "INSERT INTO x_c VALUES (1)"); err != nil {
						return err
					}
					wait = queued(func() {
						if streamed {
							second, secondErr = c.CreateFile(ctx, RootID, "foo",
								WithContent(Stream(strings.NewReader("y"))), WithMediaType("text/plain"))
						} else {
							second, secondErr = c.CreateFolder(ctx, RootID, "foo")
						}
					})
					return nil
				}))
			wait()
			if err == nil {
				t.Fatal("the group committed")
			}
			if errors.Is(secondErr, ErrNameTaken) {
				t.Fatal("NAME_TAKEN for a name that was never committed")
			}
			foo, fooErr := c.NodeAt(ctx, "/foo")
			if streamed {
				// checked again once the group failed, so it went on
				ok(t, secondErr)
				if ok(t, fooErr); foo.ID != second {
					t.Fatalf("/foo is %v, not %v", foo.ID, second)
				}
			} else if secondErr == nil || !errors.Is(fooErr, ErrNotFound) {
				t.Fatalf("got %v, and /foo: %v", secondErr, fooErr)
			}
		})
	}
}

// After SQLite rolled back the whole transaction (here on an interrupt), a
// statement of the callback would commit on its own: it is refused.
func TestNoStatementAfterTheTransactionIsGone(t *testing.T) {
	registerCancelFunction()
	ctx := context.Background()
	c := get[*Container](t)(Create(ctx, filepath.Join(t.TempDir(), "r.amqhora"), WithChunkSize(4)))
	defer c.Close()
	db := get[*sql.DB](t)(c.OpenAppDB(ctx))
	defer db.Close()
	get[sql.Result](t)(db.ExecContext(ctx, "CREATE TABLE x_t (v TEXT)"))
	get[sql.Result](t)(db.ExecContext(ctx, "INSERT INTO x_t VALUES ('a')"))
	f := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	cctx, cancel := context.WithCancel(ctx)
	defer cancel()
	cancelInStatement.Store(&cancel)
	defer cancelInStatement.Store(nil)
	var interrupted, after error
	_, err := c.Write(ctx, f, Stream(strings.NewReader("x")), WithMediaType("text/plain"),
		WithTransaction(func(tx *WriteTx) error {
			_, interrupted = tx.Exec(cctx, "UPDATE x_t SET v = x_test_cancel(v)")
			_, after = tx.Exec(ctx, "INSERT INTO x_t VALUES ('z')")
			return nil
		}))
	if interrupted == nil {
		t.Skip("the statement was not interrupted")
	}
	if !errors.Is(after, ErrInvalidArgument) || err != interrupted {
		t.Fatalf("the statement after: %v; the write: %v", after, err)
	}
	var n int
	ok(t, db.QueryRowContext(ctx, "SELECT count(*) FROM x_t WHERE v = 'z'").Scan(&n))
	if n != 0 {
		t.Fatal("the statement after the rollback committed alone")
	}
	if node := get[Node](t)(c.Node(ctx, f)); node.Head != nil {
		t.Fatal("the write left a version")
	}
	get[ID](t)(c.Write(ctx, f, Bytes([]byte("after")), WithMediaType("text/plain")))
}
