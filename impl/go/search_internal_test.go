package amqhora

import (
	"context"
	"strings"
	"testing"
)

// The search index works on the library's own connection, which has the
// settings of rule R10: defensive (shadow tables cannot be written with
// SQL) and trusted_schema off.
func TestSearchUnderTheR10Settings(t *testing.T) {
	ctx := context.Background()
	c, err := Create(ctx, Memory)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	f, err := c.CreateFile(ctx, RootID, "a.txt")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.Write(ctx, f, Bytes([]byte("hello world")), WithMediaType("text/plain")); err != nil {
		t.Fatal(err)
	}
	var trusted int
	if err := c.conn.QueryRowContext(ctx, "PRAGMA trusted_schema").Scan(&trusted); err != nil || trusted != 0 {
		t.Fatalf("trusted_schema %d, %v", trusted, err)
	}
	hits, err := c.Search().Query(ctx, "world", DefaultSearchLimit)
	if err != nil || len(hits) != 1 || hits[0].Node != f {
		t.Fatalf("got %v, %v", hits, err)
	}
	_, err = c.conn.ExecContext(ctx, "UPDATE cache_search_data SET block = x'00'")
	if err == nil || !strings.Contains(err.Error(), "may not be modified") {
		t.Fatalf("a shadow table could be written: %v", err)
	}
}
