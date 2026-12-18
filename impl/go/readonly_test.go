package amqhora_test

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"modernc.org/sqlite"
	sqlite3 "modernc.org/sqlite/lib"

	amqhora "github.com/ulbrich/amqhora/impl/go"
)

// readOnlyError reports whether err is SQLite's refusal to write a
// read-only database, which is what a write on a read-only container gets.
func readOnlyError(err error) bool {
	var se *sqlite.Error
	return errors.As(err, &se) && se.Code()&0xff == sqlite3.SQLITE_READONLY
}

// A container opened with ReadOnly reads as usual, refuses every write with
// the driver's error, and never writes the file.
func TestReadOnlyOpenNeverWritesTheFile(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "r.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("hello words")), amqhora.WithMediaType("text/plain")))
	db := must[*sql.DB](t)(c.OpenAppDB(ctx))
	must[sql.Result](t)(db.ExecContext(ctx, "CREATE TABLE x_t (v TEXT)"))
	check(t, db.Close())
	check(t, c.Close())
	before := must[[]byte](t)(os.ReadFile(path))
	stat := must[os.FileInfo](t)(os.Stat(path))

	r := must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhora.ReadOnly()))
	if got := must[[]byte](t)(r.Read(ctx, f)); string(got) != "hello words" {
		t.Fatalf("read %q", got)
	}
	if _, err := r.CreateFolder(ctx, amqhora.RootID, "b"); !readOnlyError(err) {
		t.Fatalf("CreateFolder: %v", err)
	}
	if _, err := r.Write(ctx, f, amqhora.Bytes([]byte("x")), amqhora.WithMediaType("text/plain")); !readOnlyError(err) {
		t.Fatalf("Write: %v", err)
	}
	if _, err := r.Write(ctx, f, amqhora.Stream(unreadable{t}),
		amqhora.WithMediaType("text/plain")); !readOnlyError(err) {
		t.Fatalf("streamed Write: %v", err)
	}
	if _, err := r.CreateFile(ctx, amqhora.RootID, "c", amqhora.WithContent(amqhora.Stream(unreadable{t})),
		amqhora.WithMediaType("text/plain")); !readOnlyError(err) {
		t.Fatalf("streamed CreateFile: %v", err)
	}
	// the app's handle is read-only too, and cannot switch to WAL
	app := must[*sql.DB](t)(r.OpenAppDB(ctx))
	var n int
	check(t, app.QueryRowContext(ctx, "SELECT count(*) FROM x_t").Scan(&n))
	if _, err := app.ExecContext(ctx, "INSERT INTO x_t VALUES ('a')"); !readOnlyError(err) {
		t.Fatalf("insert through the app's handle: %v", err)
	}
	check(t, app.Close())
	if _, err := r.OpenAppDB(ctx, amqhora.WithWAL()); !errors.Is(err, amqhora.ErrInvalidArgument) {
		t.Fatalf("OpenAppDB with WAL: %v", err)
	}
	check(t, r.Close())
	after := must[[]byte](t)(os.ReadFile(path))
	if !bytes.Equal(before, after) || !must[os.FileInfo](t)(os.Stat(path)).ModTime().Equal(stat.ModTime()) {
		t.Fatal("the file changed")
	}
	for _, extra := range []string{"-journal", "-wal", "-shm"} {
		if _, err := os.Stat(path + extra); err == nil {
			t.Fatalf("%s left behind", extra)
		}
	}
}

// A read-only container leaves a file in WAL mode as it is when it closes;
// one opened for writing switches it back (rule R6).
func TestReadOnlyCloseLeavesWALAlone(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "w.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	db := must[*sql.DB](t)(c.OpenAppDB(ctx, amqhora.WithWAL()))
	check(t, c.Close())
	check(t, db.Close())
	// bytes 18 and 19 of the header: 2 in WAL mode, 1 in rollback mode
	mode := func() byte { return must[[]byte](t)(os.ReadFile(path))[18] }
	if mode() != 2 {
		t.Fatalf("the file is not in WAL mode: %d", mode())
	}
	r := must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhora.ReadOnly()))
	if n := must[amqhora.Node](t)(r.Node(ctx, amqhora.RootID)); n.ID != amqhora.RootID {
		t.Fatalf("root %+v", n)
	}
	check(t, r.Close())
	if mode() != 2 {
		t.Fatalf("the read-only container switched the file back: %d", mode())
	}
	w := must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	check(t, w.Close())
	if mode() != 1 {
		t.Fatalf("the container did not switch the file back: %d", mode())
	}
}

// Search refreshes its index first, also on a connection that has not
// written it yet, which a read-only container cannot.
func TestReadOnlySearch(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "s.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "notes"))
	must[[]amqhora.SearchHit](t)(c.Search().Query(ctx, "notes", 10))
	check(t, c.Close())
	r := must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhora.ReadOnly()))
	defer r.Close()
	if _, err := r.Search().Query(ctx, "notes", 10); !readOnlyError(err) {
		t.Fatalf("search: %v", err)
	}
}
