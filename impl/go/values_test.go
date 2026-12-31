package amqhora_test

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"strconv"
	"testing"
	"time"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

// sealedPlace is the place of a sealed value in a conformance step or read
// (conformance/README.md): table, column and the row's key, and the plain
// text.
type sealedPlace struct {
	Table  string `json:"table"`
	Column string `json:"column"`
	Row    []struct {
		Integer *string `json:"integer"`
		Text    *string `json:"text"`
		Blob    *string `json:"blob"`
	} `json:"row"`
	Plain string `json:"plain"`
}

func (p sealedPlace) key(t *testing.T) []any {
	row := make([]any, len(p.Row))
	for i, part := range p.Row {
		switch {
		case part.Integer != nil:
			row[i] = must[int64](t)(strconv.ParseInt(*part.Integer, 10, 64))
		case part.Text != nil:
			row[i] = *part.Text
		default:
			row[i] = unhex(t, *part.Blob)
		}
	}
	return row
}

// seal seals the plain text and stores it with query in the file at path.
func (p sealedPlace) seal(t *testing.T, ctx context.Context, c *amqhora.Container, path, query string) error {
	sealed, err := c.Encryption().SealValue(ctx, p.Table, p.Column, p.key(t), []byte(p.Plain))
	if err != nil {
		return err
	}
	db := must[*sql.DB](t)(sql.Open("sqlite", path))
	defer db.Close()
	must[sql.Result](t)(db.Exec(query, sealed))
	return nil
}

// open opens the value that query reads from the file at path.
func (p sealedPlace) open(t *testing.T, ctx context.Context, c *amqhora.Container, path, query string) (string, error) {
	db := must[*sql.DB](t)(sql.Open("sqlite", path))
	defer db.Close()
	plain, err := c.Encryption().OpenValue(ctx, p.Table, p.Column, p.key(t), readValue(t, db, query))
	return string(plain), err
}

func readValue(t *testing.T, db *sql.DB, query string) (value []byte) {
	t.Helper()
	check(t, db.QueryRow(query).Scan(&value))
	return value
}

const valueTables = `
	CREATE TABLE x_acme_notes (id BLOB PRIMARY KEY, title TEXT, body BLOB) STRICT;
	CREATE TABLE x_acme_log (day TEXT, seq INT, a ANY, "odd ""name?" BLOB,
		PRIMARY KEY (seq, day)) STRICT;
	CREATE TABLE x_acme_loose (id INTEGER PRIMARY KEY, body BLOB);
	CREATE TABLE x_acme_real (id REAL PRIMARY KEY, body BLOB) STRICT;
	CREATE TABLE x_acme_keyless (id INTEGER, body BLOB) STRICT;
	CREATE VIRTUAL TABLE x_acme_find USING fts5(t);`

var note = []any{[]byte("n1")}

// newValueContainer is a container with the password "old", the app's
// connection to it and its path.
func newValueContainer(t *testing.T) (*amqhora.Container, *sql.DB, string) {
	t.Helper()
	ctx := context.Background()
	c, path := newSealingContainer(t)
	db := must[*sql.DB](t)(c.OpenAppDB(ctx))
	t.Cleanup(func() { db.Close() })
	must[sql.Result](t)(db.Exec(valueTables))
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "old", ""))
	return c, db, path
}

// A place that a rekey could not search is refused.
func TestSealValueRefusesUnusablePlaces(t *testing.T) {
	ctx := context.Background()
	c, db, _ := newValueContainer(t)
	for _, p := range []struct {
		table, column string
		row           []any
	}{
		{"x_acme_none", "body", note},
		{"x_acme_loose", "body", []any{1}},
		{"x_acme_real", "body", []any{1}},
		{"x_acme_real", "body", []any{1.5}},
		{"x_acme_keyless", "body", []any{1}},
		{"x_acme_find", "t", []any{1}},
		{"x_acme_notes", "title", note},
		{"x_acme_notes", "id", note},
		{"x_acme_notes", "gone", note},
		{"x_acme_notes", "body", []any{1}},
		{"x_acme_notes", "body", nil},
		{"x_acme_log", "a", []any{"mon", 1}},
		{"x_acme_log", "a", []any{1, "\xff"}},
	} {
		if _, err := c.Encryption().SealValue(ctx, p.table, p.column, p.row, nil); !errors.Is(err, amqhora.ErrInvalidArgument) {
			t.Errorf("%s.%s %v: got %v, want ErrInvalidArgument", p.table, p.column, p.row, err)
		}
	}
	// a table the app has just created is usable at once
	must[sql.Result](t)(db.Exec("CREATE TABLE x_acme_late (id INTEGER PRIMARY KEY, body BLOB) STRICT"))
	must[[]byte](t)(c.Encryption().SealValue(ctx, "x_acme_late", "body", []any{1}, nil))
}

// Another program, which knows nothing of the tables, replaces the data key.
func TestRekeySealsValuesAgain(t *testing.T) {
	ctx := context.Background()
	c, db, path := newValueContainer(t)
	e := c.Encryption()
	before := must[[]byte](t)(e.SealValue(ctx, "x_acme_notes", "body", note, []byte("one")))
	must[sql.Result](t)(db.Exec("INSERT INTO x_acme_notes VALUES (?, 't', ?)", note[0], before))
	odd := []any{-5, "\ufeffa\x00b"}
	entry := must[[]byte](t)(e.SealValue(ctx, "x_acme_log", "a", odd, nil))
	must[sql.Result](t)(db.Exec("INSERT INTO x_acme_log VALUES (?, -5, ?, ?)", odd[1], entry,
		must[[]byte](t)(e.SealValue(ctx, "x_acme_log", `odd "name?`, odd, []byte("odd")))))

	other := must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhoratest.WithArgon2(8, 1)))
	defer other.Close()
	check(t, other.Encryption().Unlock(ctx, "old"))
	must[amqhora.ID](t)(other.Encryption().RekeyWithPassword(ctx, "new", ""))

	if _, err := e.OpenValue(ctx, "x_acme_notes", "body", note, before); !errors.Is(err, amqhora.ErrLocked) {
		t.Fatalf("got %v, want ErrLocked", err)
	}
	check(t, e.Unlock(ctx, "new"))
	if _, err := e.OpenValue(ctx, "x_acme_notes", "body", note, before); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("got %v, want ErrCorrupt", err)
	}
	after := readValue(t, db, "SELECT body FROM x_acme_notes")
	if got := must[[]byte](t)(e.OpenValue(ctx, "x_acme_notes", "body", note, after)); string(got) != "one" {
		t.Fatalf("got %q", got)
	}
	after = readValue(t, db, "SELECT a FROM x_acme_log")
	if got := must[[]byte](t)(e.OpenValue(ctx, "x_acme_log", "a", odd, after)); bytes.Equal(after, entry) || len(got) != 0 {
		t.Fatalf("got %q", got)
	}
	after = readValue(t, db, `SELECT "odd ""name?" FROM x_acme_log`)
	if got := must[[]byte](t)(e.OpenValue(ctx, "x_acme_log", `odd "name?`, odd, after)); string(got) != "odd" {
		t.Fatalf("got %q", got)
	}
}

func TestRekeyChangesNothingIfAValueDoesNotOpen(t *testing.T) {
	ctx := context.Background()
	c, db, _ := newValueContainer(t)
	e := c.Encryption()
	sealed := must[[]byte](t)(e.SealValue(ctx, "x_acme_notes", "body", note, []byte("one")))
	must[sql.Result](t)(db.Exec("INSERT INTO x_acme_notes VALUES (?1, 't', ?3), (?2, 't', ?3)", note[0], []byte("n2"), sealed))
	if _, err := e.RekeyWithPassword(ctx, "new", ""); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("got %v, want ErrCorrupt", err)
	}
	if !bytes.Equal(readValue(t, db, "SELECT body FROM x_acme_notes WHERE id = x'6e31'"), sealed) {
		t.Fatal("the value changed")
	}
	e.Lock()
	check(t, e.Unlock(ctx, "old"))
	must[[]byte](t)(e.OpenValue(ctx, "x_acme_notes", "body", note, sealed))
}

// Sealing inside the app's write transaction keeps a rekey out until the
// value is stored.
func TestRekeyWaitsForAValueBeingStored(t *testing.T) {
	ctx := context.Background()
	c, db, path := newValueContainer(t)
	conn := must[*sql.Conn](t)(db.Conn(ctx))
	defer conn.Close()
	must[sql.Result](t)(conn.ExecContext(ctx, "BEGIN IMMEDIATE"))
	sealed := must[[]byte](t)(c.Encryption().SealValue(ctx, "x_acme_notes", "body", note, []byte("one")))
	other := must[*amqhora.Container](t)(amqhora.Open(ctx, path, amqhoratest.WithArgon2(8, 1)))
	defer other.Close()
	check(t, other.Encryption().Unlock(ctx, "old"))
	done := make(chan error, 1)
	go func() {
		_, err := other.Encryption().RekeyWithPassword(ctx, "new", "")
		done <- err
	}()
	select {
	case err := <-done:
		t.Fatalf("the rekey did not wait: %v", err)
	case <-time.After(200 * time.Millisecond):
	}
	must[sql.Result](t)(conn.ExecContext(ctx, "INSERT INTO x_acme_notes VALUES (?, 't', ?)", note[0], sealed))
	must[sql.Result](t)(conn.ExecContext(ctx, "COMMIT"))
	check(t, <-done)
	check(t, c.Encryption().Unlock(ctx, "new"))
	after := readValue(t, db, "SELECT body FROM x_acme_notes")
	must[[]byte](t)(c.Encryption().OpenValue(ctx, "x_acme_notes", "body", note, after))
}
