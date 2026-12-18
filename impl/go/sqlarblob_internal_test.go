package amqhora

import (
	"context"
	"database/sql"
	"errors"
	"io"
	"path/filepath"
	"testing"
)

// sqlarConn is a connection to a new SQLite Archive holding one row, "a",
// with rowid 1 and the data "hello".
func sqlarConn(t *testing.T) (*sql.DB, *sql.Conn) {
	t.Helper()
	ctx := context.Background()
	db := get[*sql.DB](t)(sql.Open("sqlite", filepath.Join(t.TempDir(), "a.sqlar")))
	t.Cleanup(func() { db.Close() })
	get[sql.Result](t)(db.Exec("CREATE TABLE sqlar(name TEXT PRIMARY KEY, mode INT, mtime INT, sz INT, data BLOB)"))
	get[sql.Result](t)(db.Exec("INSERT INTO sqlar VALUES ('a', 33188, 0, 5, x'68656c6c6f')"))
	conn := get[*sql.Conn](t)(db.Conn(ctx))
	return db, conn
}

// The handle of the driver's connection is found only in a pointer to a
// struct with both fields: anything else makes the caller read entries whole.
func TestDriverHandleOfAnotherType(t *testing.T) {
	for _, dc := range []any{42, &struct{ x int }{}, &struct{ db uintptr }{1}} {
		if _, _, ok := driverHandle(dc); ok {
			t.Errorf("%T: found a handle", dc)
		}
	}
}

// A row the archive does not hold gives no handle.
func TestSQLarBlobOfNoRow(t *testing.T) {
	_, conn := sqlarConn(t)
	defer conn.Close()
	if b := openSQLarBlob(conn, 99); b != nil {
		b.Close()
		t.Fatal("opened a row that does not exist")
	}
}

// An entry is read in the pieces asked for, to its end; a closed handle
// reads nothing, and a row changed while it is read fails the next read as
// damage.
func TestSQLarBlobReadsAndFails(t *testing.T) {
	ctx := context.Background()
	_, conn := sqlarConn(t)
	defer conn.Close()
	b := openSQLarBlob(conn, 1)
	if b == nil {
		t.Fatal("no handle")
	}
	if n, err := b.Read(nil); n != 0 || err != nil {
		t.Fatalf("empty read: %d, %v", n, err)
	}
	if got, err := io.ReadAll(struct{ io.Reader }{b}); err != nil || string(got) != "hello" {
		t.Fatalf("read %q, %v", got, err)
	}
	if _, err := b.Read(make([]byte, 1)); err != io.EOF {
		t.Fatalf("read at the end: %v", err)
	}
	ok(t, b.Close())
	ok(t, b.Close())
	if _, err := b.Read(make([]byte, 1)); !errors.Is(err, ErrDamagedArchive) {
		t.Fatalf("read after close: %v", err)
	}

	b = openSQLarBlob(conn, 1)
	defer b.Close()
	p := make([]byte, 2)
	if n, err := b.Read(p); n != 2 || err != nil || string(p) != "he" {
		t.Fatalf("read %d %q, %v", n, p[:n], err)
	}
	get[sql.Result](t)(conn.ExecContext(ctx, "UPDATE sqlar SET data = x'00' WHERE rowid = 1"))
	if _, err := b.Read(p); !errors.Is(err, ErrDamagedArchive) {
		t.Fatalf("read of a changed row: %v", err)
	}
}

// The connection's end fails the next read with its error, and opens
// nothing.
func TestSQLarBlobOnAClosedConnection(t *testing.T) {
	_, conn := sqlarConn(t)
	b := openSQLarBlob(conn, 1)
	if b == nil {
		t.Fatal("no handle")
	}
	p := make([]byte, 2)
	if _, err := b.Read(p); err != nil {
		t.Fatal(err)
	}
	ok(t, conn.Close())
	if _, err := b.Read(p); !errors.Is(err, sql.ErrConnDone) {
		t.Fatalf("read on a closed connection: %v", err)
	}
	if openSQLarBlob(conn, 1) != nil {
		t.Fatal("opened a row on a closed connection")
	}
}
