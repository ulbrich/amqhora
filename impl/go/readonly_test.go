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
	// the read-only error comes before the write's own checks, also for a
	// streamed write, as for one from memory
	missing := must[amqhora.ID](t)(amqhora.ParseID("00000000-0000-0000-0000-0000000000ff"))
	for name, write := range map[string]func() error{
		"missing file": func() error {
			_, err := r.Write(ctx, missing, amqhora.Stream(unreadable{t}), amqhora.WithMediaType("text/plain"))
			return err
		},
		"bad media type": func() error {
			_, err := r.Write(ctx, f, amqhora.Stream(unreadable{t}), amqhora.WithMediaType("bad"))
			return err
		},
		"missing parent": func() error {
			_, err := r.CreateFile(ctx, missing, "c", amqhora.WithContent(amqhora.Stream(unreadable{t})))
			return err
		},
		"name taken": func() error {
			_, err := r.CreateFile(ctx, amqhora.RootID, "a.txt", amqhora.WithContent(amqhora.Stream(unreadable{t})),
				amqhora.WithMediaType("bad"))
			return err
		},
		"from memory, missing file": func() error {
			_, err := r.Write(ctx, missing, amqhora.Bytes([]byte("x")), amqhora.WithMediaType("bad"))
			return err
		},
	} {
		if err := write(); !readOnlyError(err) {
			t.Fatalf("%s: %v", name, err)
		}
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

// An import into a read-only container fails with the driver's error before
// it checks its target or reads its source, in every format.
func TestReadOnlyImportFailsFirst(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	path := filepath.Join(dir, "i.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	check(t, c.Close())
	text := filepath.Join(dir, "text")
	check(t, os.WriteFile(text, []byte("not an archive\n"), 0o644))
	zipFile, sqlarFile := filepath.Join(dir, "a.zip"), filepath.Join(dir, "a.sqlar")
	writeZIP(t, zipFile, map[string][]byte{"b.txt": []byte("b")})
	newSQLar(t, sqlarFile, []any{"b.txt", 0o100644, 0, 1, []byte("b")})
	folder := writeFiles(t, filepath.Join(dir, "folder"), map[string]string{"b.txt": "b"})
	valid := map[amqhora.Archive]string{amqhora.ArchiveFolder: folder, amqhora.ArchiveZIP: zipFile,
		amqhora.ArchiveSQLar: sqlarFile}
	missing := must[amqhora.ID](t)(amqhora.ParseID("00000000-0000-0000-0000-0000000000ff"))

	r := must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhora.ReadOnly()))
	defer r.Close()
	for format, source := range valid {
		for _, from := range []string{source, filepath.Join(dir, "missing"), text} {
			for _, into := range []amqhora.ID{amqhora.RootID, missing, f} {
				if _, err := r.Import(ctx, from, format, into); !readOnlyError(err) {
					t.Fatalf("%v from %s into %s: %v", format, filepath.Base(from), into, err)
				}
			}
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

// PRAGMA quick_check, which open runs, checks CHECK constraints only on a
// connection that may write: a read-only open does not find a broken one
// (SPECIFICATION R10).
func TestReadOnlyOpenSkipsCheckConstraints(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "r.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("hello")), amqhora.WithMediaType("text/plain")))
	check(t, c.Close())
	db := must[*sql.DB](t)(sql.Open("sqlite", path))
	db.SetMaxOpenConns(1) // the pragma holds for its connection
	must[sql.Result](t)(db.ExecContext(ctx, "PRAGMA ignore_check_constraints = 1"))
	must[sql.Result](t)(db.ExecContext(ctx, "UPDATE blobs SET size = -1"))
	check(t, db.Close())
	if _, err := amqhora.Open(ctx, path); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("open: %v, want CORRUPT", err)
	}
	r := must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhora.ReadOnly()))
	check(t, r.Close())
}
