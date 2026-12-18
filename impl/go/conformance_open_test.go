// The runner of conformance/open.json: opening damaged and foreign files
// (rules R8 to R10 and R12).
package amqhora_test

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"testing"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

// damage is one thing another program does to the closed file: exactly one
// field is set.
type damage struct {
	SQL      *string `json:"sql"`
	File     *string `json:"file"` // the file's new content, hex
	Truncate *int64  `json:"truncate"`
}

type openCase struct {
	Name      string          `json:"name"`
	CreatedAt int64           `json:"created_at"`
	ChunkSize int             `json:"chunk_size"`
	Setup     []step          `json:"setup"`
	Damage    []damage        `json:"damage"`
	Expect    string          `json:"expect"`
	Check     []string        `json:"check"`
	After     []step          `json:"after"`
	Final     json.RawMessage `json:"final"`
	Dump      string          `json:"dump"`
}

func TestConformanceOpen(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "conformance", "open.json"))
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		Format string
		Cases  []openCase
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	if doc.Format != "amqhora-conformance/1" {
		t.Fatalf("unknown format %q", doc.Format)
	}
	if len(doc.Cases) == 0 {
		t.Fatal("no cases")
	}
	for _, tc := range doc.Cases {
		t.Run(tc.Name, func(t *testing.T) { runOpenCase(t, tc) })
	}
}

func runOpenCase(t *testing.T, tc openCase) {
	ctx := context.Background()
	clock := &scriptedClock{ms: tc.CreatedAt}
	ids := &scriptedIDs{queue: []amqhora.ID{amqhora.MustParseID("ffffffffffffffffffffffffffffffff")}}
	random := &scriptedRandom{}
	path := filepath.Join(t.TempDir(), "case.amqhora")
	c, err := amqhora.Create(ctx, path, amqhoratest.WithClock(clock), amqhoratest.WithIDSource(ids),
		amqhora.WithChunkSize(tc.ChunkSize), amqhoratest.WithRandom(random), amqhoratest.WithArgon2(8, 1))
	if err != nil {
		t.Fatal(err)
	}
	for i, s := range tc.Setup {
		if s.Now != nil {
			clock.ms = *s.Now
		}
		random.startStep(i + 1)
		if got := run(ctx, c, ids, random, s, nil); got != s.Expect {
			c.Close()
			t.Fatalf("setup step %d (%s %s): got %s, want %s", i+1, s.Op, s.ID, got, s.Expect)
		}
	}
	check(t, c.Close())
	damageFile(t, path, tc.Damage)

	c, err = amqhora.Open(ctx, path, amqhoratest.WithClock(clock), amqhoratest.WithIDSource(ids),
		amqhoratest.WithRandom(random), amqhoratest.WithArgon2(8, 1))
	t.Logf("open: %v", err)
	if got := errorCode(err); got != tc.Expect {
		t.Fatalf("open: got %s, want %s", got, tc.Expect)
	}
	if err != nil {
		return
	}
	defer c.Close()

	problems, err := c.Maintenance().Check(ctx, true)
	check(t, err)
	kinds := []string{}
	for _, p := range problems {
		kinds = append(kinds, string(p.Kind))
	}
	slices.Sort(kinds)
	if !slices.Equal(kinds, tc.Check) {
		t.Fatalf("check reports %v, want %v", problems, tc.Check)
	}
	for i, s := range tc.After {
		if s.Now != nil {
			clock.ms = *s.Now
		}
		random.startStep(len(tc.Setup) + i + 1)
		var before amqhoratest.Dump
		if s.Expect != "ok" {
			before = must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c))
		}
		if got := run(ctx, c, ids, random, s, nil); got != s.Expect {
			t.Fatalf("step %d after opening (%s %s): got %s, want %s", i+1, s.Op, s.ID, got, s.Expect)
		}
		if s.Expect != "ok" {
			if after := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c)); !reflect.DeepEqual(after, before) {
				t.Fatalf("step %d after opening (%s %s) failed but changed the state", i+1, s.Op, s.ID)
			}
		}
	}
	dump, err := amqhoratest.DumpOf(ctx, c)
	if tc.Dump != "" {
		// text that is not UTF-8 where the dump reads it strictly makes it fail
		if got := errorCode(err); got != tc.Dump {
			t.Fatalf("dump: got %s, want %s", got, tc.Dump)
		}
		return
	}
	check(t, err)
	if got, want := normalize(t, dump), normalize(t, tc.Final); !reflect.DeepEqual(got, want) {
		g, _ := json.MarshalIndent(got, "", " ")
		w, _ := json.MarshalIndent(want, "", " ")
		t.Fatalf("final state differs\ngot:  %s\nwant: %s", g, w)
	}
}

// damageFile does to the closed file what the case's damage says: its SQL
// statements in order on one plain connection, as another program would,
// then the file's new content or its new length.
func damageFile(t *testing.T, path string, items []damage) {
	var db *sql.DB
	var conn *sql.Conn
	ctx := context.Background()
	done := func() {
		if conn != nil {
			check(t, conn.Close())
			check(t, db.Close())
			conn, db = nil, nil
		}
	}
	defer done()
	for _, d := range items {
		if d.SQL == nil {
			done()
		}
		switch {
		case d.SQL != nil:
			if conn == nil {
				db = must[*sql.DB](t)(sql.Open("sqlite", path))
				conn = must[*sql.Conn](t)(db.Conn(ctx)) // one connection: pragmas hold for what follows
			}
			if _, err := conn.ExecContext(ctx, *d.SQL); err != nil {
				t.Fatalf("damage %q: %v", *d.SQL, err)
			}
		case d.File != nil:
			check(t, os.WriteFile(path, unhexOrPanic(*d.File), 0o600))
		case d.Truncate != nil:
			check(t, os.Truncate(path, *d.Truncate))
		default:
			t.Fatal("a damage item with nothing to do")
		}
	}
}

// errorCode is "ok" for no error, else the error's code.
func errorCode(err error) string {
	var e *amqhora.Error
	switch {
	case err == nil:
		return "ok"
	case errors.As(err, &e):
		return string(e.Code)
	default:
		return "unexpected error: " + err.Error()
	}
}
