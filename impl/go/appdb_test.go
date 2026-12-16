package amqhora_test

import (
	"context"
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"testing"

	amqhora "github.com/ulbrich/amqhora/impl/go"
)

func TestOpenAppDBSharesTheFile(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "site.amqhora")
	c, err := amqhora.Create(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	db, err := c.OpenAppDB(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var fk, busy int
	if err := db.QueryRowContext(ctx, "PRAGMA foreign_keys").Scan(&fk); err != nil {
		t.Fatal(err)
	}
	if err := db.QueryRowContext(ctx, "PRAGMA busy_timeout").Scan(&busy); err != nil {
		t.Fatal(err)
	}
	if fk != 1 || busy != 5000 {
		t.Fatalf("foreign_keys %d, busy_timeout %d", fk, busy)
	}
	if _, err := db.ExecContext(ctx, `CREATE TABLE x_acme_uploads (
  node_id BLOB PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE,
  owner   TEXT NOT NULL
) STRICT`); err != nil {
		t.Fatal(err)
	}
	file, err := c.CreateFile(ctx, amqhora.RootID, "report.pdf")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := db.ExecContext(ctx, "INSERT INTO x_acme_uploads VALUES (?, ?)", file[:], "jane"); err != nil {
		t.Fatal(err)
	}
	if err := c.Close(); err != nil {
		t.Fatal(err)
	}

	// the app's table passes the schema check; purging the file takes its row
	c, err = amqhora.Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if err := c.Trash().Delete(ctx, file); err != nil {
		t.Fatal(err)
	}
	if err := c.Trash().Purge(ctx, file); err != nil {
		t.Fatal(err)
	}
	var rows int
	if err := db.QueryRowContext(ctx, "SELECT count(*) FROM x_acme_uploads").Scan(&rows); err != nil {
		t.Fatal(err)
	}
	if rows != 0 {
		t.Fatalf("%d rows left after the purge", rows)
	}
}

func TestOpenAppDBNeedsAFile(t *testing.T) {
	ctx := context.Background()
	c, err := amqhora.Create(ctx, amqhora.Memory)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.OpenAppDB(ctx); !errors.Is(err, amqhora.ErrInvalidArgument) {
		t.Fatalf("in memory: got %v, want ErrInvalidArgument", err)
	}
	c.Close()
	if _, err := c.OpenAppDB(ctx); !errors.Is(err, amqhora.ErrClosed) {
		t.Fatalf("closed: got %v, want ErrClosed", err)
	}
}

func TestCloseLeavesWALWhenItIsTheLast(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "wal.amqhora")
	c, err := amqhora.Create(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	db, err := c.OpenAppDB(ctx)
	if err != nil {
		t.Fatal(err)
	}
	db.SetMaxOpenConns(1) // the pool keeps one connection open
	journal := func(db *sql.DB) string {
		t.Helper()
		var mode string
		if err := db.QueryRowContext(ctx, "PRAGMA journal_mode").Scan(&mode); err != nil {
			t.Fatal(err)
		}
		return mode
	}
	var mode string
	if err := db.QueryRowContext(ctx, "PRAGMA journal_mode = WAL").Scan(&mode); err != nil || mode != "wal" {
		t.Fatalf("WAL: %q, %v", mode, err)
	}
	if _, err := c.CreateFile(ctx, amqhora.RootID, "a.txt"); err != nil {
		t.Fatal(err)
	}

	// another connection still has the file: closing leaves it as it is
	if err := c.Close(); err != nil {
		t.Fatal(err)
	}
	if got := journal(db); got != "wal" {
		t.Fatalf("after closing with another connection open: %q", got)
	}
	db.Close()

	// the last one to close switches back (rule R6)
	c, err = amqhora.Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	if err := c.Close(); err != nil {
		t.Fatal(err)
	}
	probe, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer probe.Close()
	if got := journal(probe); got != "delete" {
		t.Fatalf("after the last close: %q", got)
	}
	if _, err := os.Stat(path + "-wal"); !os.IsNotExist(err) {
		t.Fatalf("a -wal file is left: %v", err)
	}
}

// An app handle opened in WAL mode holds the WAL from the start: a container
// that closes before the app's SQL ran leaves the file in WAL mode (R6
// switches back only for the last connection), and the last close switches it
// back.
func TestAppDBInWALModeKeepsItUntilItCloses(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "fresh-wal.amqhora")
	fileMode := func() string {
		t.Helper()
		probe, err := sql.Open("sqlite", path)
		if err != nil {
			t.Fatal(err)
		}
		defer probe.Close()
		var mode string
		if err := probe.QueryRowContext(ctx, "PRAGMA journal_mode").Scan(&mode); err != nil {
			t.Fatal(err)
		}
		return mode
	}
	c, err := amqhora.Create(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	db, err := c.OpenAppDB(ctx, amqhora.WithWAL())
	if err != nil {
		t.Fatal(err)
	}
	if got := fileMode(); got != "wal" {
		t.Fatalf("after opening: %q", got)
	}
	if err := c.Close(); err != nil {
		t.Fatal(err)
	}
	if got := fileMode(); got != "wal" {
		t.Fatalf("after the container closed: %q", got)
	}
	db.Close()
	c, err = amqhora.Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	if err := c.Close(); err != nil {
		t.Fatal(err)
	}
	if got := fileMode(); got != "delete" {
		t.Fatalf("after the last close: %q", got)
	}
}
