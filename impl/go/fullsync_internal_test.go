package amqhora

import (
	"context"
	"database/sql"
	"path/filepath"
	"testing"
)

// WithFullSync sets fullfsync and checkpoint_fullfsync on the package's
// connection and on every connection of OpenAppDB; without it, both are off.
func TestFullSync(t *testing.T) {
	ctx := context.Background()
	pragmas := func(t *testing.T, name string, q interface {
		QueryRowContext(context.Context, string, ...any) *sql.Row
	}, want int) {
		t.Helper()
		for _, p := range []string{"fullfsync", "checkpoint_fullfsync"} {
			var v int
			if err := q.QueryRowContext(ctx, "PRAGMA "+p).Scan(&v); err != nil {
				t.Fatal(err)
			}
			if v != want {
				t.Fatalf("%s: PRAGMA %s is %d, want %d", name, p, v, want)
			}
		}
	}
	for _, on := range []bool{false, true} {
		want := 0
		if on {
			want = 1
		}
		path := filepath.Join(t.TempDir(), "f.amqhora")
		c, err := Create(ctx, path, WithFullSync(on))
		if err != nil {
			t.Fatal(err)
		}
		pragmas(t, "Create", c.conn, want)
		check := func(c *Container) {
			db, err := c.OpenAppDB(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			pragmas(t, "OpenAppDB", db, want)
		}
		check(c)
		if err := c.Close(); err != nil {
			t.Fatal(err)
		}
		c, err = Open(ctx, path, WithFullSync(on))
		if err != nil {
			t.Fatal(err)
		}
		pragmas(t, "Open", c.conn, want)
		check(c)
		if err := c.Close(); err != nil {
			t.Fatal(err)
		}
	}
}
