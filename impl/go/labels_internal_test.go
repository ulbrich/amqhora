package amqhora

import (
	"context"
	"database/sql"
	"fmt"
	"math/rand/v2"
	"strconv"
	"strings"
	"testing"
	"time"
)

// nextLabelReference is nextLabelOf as it was: it reads every string of the
// file's versions and tombstones (and refused a tombstone's string that is
// not UTF-8; now, as in the Rust crate, strings are compared as bytes).
func nextLabelReference(t *testing.T, ctx context.Context, c *Container, file Node) string {
	t.Helper()
	if file.Head == nil {
		return "1"
	}
	head := *file.Head
	used := map[string]bool{}
	var parentLabel string
	hasChild := false
	ok(t, c.eachRow(ctx, "SELECT id, parent_id, version FROM versions WHERE node_id = ?", []any{file.ID[:]}, func(rows *sql.Rows) error {
		var id, parent []byte
		var label string
		if err := rows.Scan(&id, &parent, &label); err != nil {
			return err
		}
		used[label] = true
		if string(id) == string(head[:]) {
			parentLabel = label
		}
		if string(parent) == string(head[:]) {
			hasChild = true
		}
		return nil
	}))
	ok(t, c.eachRow(ctx, "SELECT version FROM tombstones WHERE node_id = ?", []any{file.ID[:]}, func(rows *sql.Rows) error {
		var label string
		err := rows.Scan(&label)
		used[label] = true
		return err
	}))
	if next := incrementLabel(parentLabel); !hasChild && !used[next] {
		return next
	}
	for b := 1; ; b++ {
		prefix := parentLabel + "." + strconv.Itoa(b) + "."
		taken := false
		for u := range used {
			if strings.HasPrefix(u, prefix) {
				taken = true
				break
			}
		}
		if !taken {
			return prefix + "1"
		}
	}
}

// The version strings of new versions are the same as when every string of
// the file was read, also next to tombstones whose strings sort next to the
// candidates; the time of writes with many tombstones is logged.
func TestNextLabelWithManyTombstones(t *testing.T) {
	ctx := context.Background()
	c := get[*Container](t)(Create(ctx, Memory))
	defer c.Close()
	file := get[ID](t)(c.CreateFile(ctx, RootID, "f"))
	rng := rand.New(rand.NewPCG(1, 2))
	var versions []ID
	bury := func(labels ...string) {
		t.Helper()
		for _, l := range labels {
			id := c.ids.NextID()
			get[sql.Result](t)(c.conn.ExecContext(ctx, "INSERT INTO tombstones VALUES (?, 'version', ?, ?)", id[:], file[:], l))
		}
	}
	// strings that sort next to the candidates, and one that is not UTF-8
	bury("2", "1.1.1", "1.2", "1.3.\xff", "10", "2.1/", "1.4.1.1")
	for step := range 400 {
		n := get[Node](t)(c.Node(ctx, file))
		want := nextLabelReference(t, ctx, c, n)
		if got := get[string](t)(c.nextLabelOf(ctx, n)); got != want {
			t.Fatalf("step %d: next label %q, want %q", step, got, want)
		}
		switch r := rng.IntN(10); {
		case r < 6 || len(versions) == 0:
			v := get[ID](t)(c.Write(ctx, file, Bytes([]byte(fmt.Sprint(step))), WithMediaType("text/plain")))
			if got := get[Version](t)(c.Version(ctx, v)).Label; got != want {
				t.Fatalf("step %d: written %q, want %q", step, got, want)
			}
			versions = append(versions, v)
		case r < 9:
			// pruning (every write keeps only the tips) buries versions too
			live := get[[]Version](t)(c.Versions(ctx, file))
			ok(t, c.SetHead(ctx, file, live[rng.IntN(len(live))].ID))
		default:
			// a tombstone for a string next to the head's
			label := n.headLabel(t, ctx, c)
			bury(incrementLabel(label), label+"."+strconv.Itoa(rng.IntN(3)+1)+".1")
		}
	}

	// many tombstones of the file
	for i := range 20000 {
		bury(fmt.Sprintf("9%d.%d.1", i, i))
	}
	start := time.Now()
	for range 50 {
		get[ID](t)(c.Write(ctx, file, Bytes([]byte("x")), WithMediaType("text/plain")))
	}
	t.Logf("50 writes with 20,000 tombstones: %v", time.Since(start))
}

func (n Node) headLabel(t *testing.T, ctx context.Context, c *Container) string {
	t.Helper()
	if n.Head == nil {
		return "1"
	}
	return get[Version](t)(c.Version(ctx, *n.Head)).Label
}
