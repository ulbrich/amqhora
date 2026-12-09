package amqhora

import (
	"context"
	"database/sql"
	"testing"
)

// A query that runs again while its own rows are still open must not reset
// the outer reader: the inner one runs unprepared.
func TestStatementCacheNestedQuery(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	for _, name := range []string{"a", "b", "c"} {
		if _, err := c.CreateFolder(ctx, RootID, name); err != nil {
			t.Fatal(err)
		}
	}
	const query = "SELECT id FROM nodes WHERE parent_id = ? ORDER BY id"
	outer, inner := 0, 0
	err = c.view(ctx, func() error {
		return c.eachRow(ctx, query, []any{RootID[:]}, func(*sql.Rows) error {
			outer++
			ids, err := c.selectIDs(ctx, query, RootID[:])
			inner += len(ids)
			return err
		})
	})
	if err != nil {
		t.Fatal(err)
	}
	if outer != 3 || inner != 9 {
		t.Fatalf("outer %d, inner %d; want 3 and 9", outer, inner)
	}
	if c.conn.stmts[query] == nil || len(c.conn.busy) != 0 {
		t.Fatalf("cached %v, busy %v", c.conn.stmts[query] != nil, c.conn.busy)
	}
	// forget drops the statements; the next call prepares again
	c.conn.forget()
	if len(c.conn.stmts) != 0 {
		t.Fatal("forget kept statements")
	}
	if _, err := c.Children(ctx, RootID); err != nil {
		t.Fatal(err)
	}
	if len(c.conn.stmts) == 0 {
		t.Fatal("nothing cached after forget")
	}
}

func TestStatementCacheableKinds(t *testing.T) {
	for query, want := range map[string]bool{
		"SELECT 1": true, "  insert INTO x VALUES (1)": true, "WITH RECURSIVE x AS (SELECT 1) SELECT * FROM x": true,
		"COMMIT": true, "BEGIN IMMEDIATE": true, "ROLLBACK": true,
		"PRAGMA quick_check": false, "VACUUM": false, "VACUUM INTO ?": false, "ATTACH ? AS a": false,
		"DROP TRIGGER t": false, "CREATE TABLE t (x)": false, "": false,
	} {
		if got := cacheable(query); got != want {
			t.Errorf("cacheable(%q) = %v, want %v", query, got, want)
		}
	}
}
