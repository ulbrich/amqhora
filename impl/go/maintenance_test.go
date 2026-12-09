package amqhora_test

import (
	"context"
	"database/sql"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	amqhora "github.com/ulbrich/amqhora/impl/go"
)

func newMaintenanceContainer(t *testing.T, opts ...amqhora.CreateOption) (*amqhora.Container, string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "m.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(context.Background(), path, append([]amqhora.CreateOption{amqhora.WithChunkSize(4)}, opts...)...))
	t.Cleanup(func() { c.Close() })
	return c, path
}

func kinds(problems []amqhora.Problem) []string {
	out := []string{}
	for _, p := range problems {
		out = append(out, string(p.Kind))
	}
	return out
}

func expectProblems(t *testing.T, problems []amqhora.Problem, err error, want ...string) {
	t.Helper()
	check(t, err)
	if problems == nil {
		t.Fatal("nil problems")
	}
	if got := kinds(problems); !reflect.DeepEqual(got, append([]string{}, want...)) {
		t.Fatalf("problems %v, want %v", problems, want)
	}
}

func TestHealthyContainerHasNoProblems(t *testing.T) {
	ctx := context.Background()
	c, _ := newMaintenanceContainer(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	must[amqhora.ID](t)(c.Write(ctx, f, []byte("hello world"), "text/plain"))
	problems, err := c.Check(ctx, true)
	expectProblems(t, problems, err)
}

func TestOrphansAreFoundAndRepaired(t *testing.T) {
	ctx := context.Background()
	c, path := newMaintenanceContainer(t)
	rawSQL(t, path, "INSERT INTO blobs (hash, size) VALUES (x'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855', 0)")
	rawSQL(t, path, "INSERT INTO node_properties (node_id, key, value) VALUES (x'0102030405060708090a0b0c0d0e0f10', 'k', 1)")
	problems, err := c.Check(ctx, true)
	expectProblems(t, problems, err, "foreign_key", "orphaned_blob")
	if d := problems[1].Detail; d != "blob e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" {
		t.Fatalf("detail %q", d)
	}
	if d := problems[0].Detail; !strings.HasPrefix(d, "node_properties row ") || !strings.HasSuffix(d, " refers to a missing nodes") {
		t.Fatalf("detail %q", d)
	}
	problems, err = c.Repair(ctx, true)
	expectProblems(t, problems, err)
	problems, err = c.Check(ctx, true)
	expectProblems(t, problems, err)
}

func TestDamagedContentIsFoundAndStays(t *testing.T) {
	ctx := context.Background()
	c, path := newMaintenanceContainer(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	must[amqhora.ID](t)(c.Write(ctx, f, []byte("hello world"), "text/plain"))
	rawSQL(t, path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0")
	problems, err := c.Check(ctx, true)
	expectProblems(t, problems, err, "damaged_content")
	if !strings.HasSuffix(problems[0].Detail, ": the content does not match its hash") {
		t.Fatalf("detail %q", problems[0].Detail)
	}
	problems, err = c.Check(ctx, false)
	expectProblems(t, problems, err)
	rawSQL(t, path, "DELETE FROM blob_chunks WHERE seq = 1")
	problems, err = c.Repair(ctx, true)
	expectProblems(t, problems, err, "damaged_content")
	if !strings.Contains(problems[0].Detail, "chunk 1 is missing") {
		t.Fatalf("detail %q", problems[0].Detail)
	}
}

func TestNodeOutsideTheTreeIsFound(t *testing.T) {
	ctx := context.Background()
	c, path := newMaintenanceContainer(t)
	a := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "a"))
	db, err := sql.Open("sqlite", path)
	check(t, err)
	defer db.Close()
	var trigger string
	check(t, db.QueryRow("SELECT sql FROM sqlite_schema WHERE name = 'nodes_parent_update'").Scan(&trigger))
	for _, q := range []string{"DROP TRIGGER nodes_parent_update", "UPDATE nodes SET parent_id = id WHERE id = ?", trigger} {
		var args []any
		if strings.Contains(q, "?") {
			args = []any{a[:]}
		}
		_, err := db.Exec(q, args...)
		check(t, err)
	}
	check(t, db.Close())
	problems, err := c.Check(ctx, true)
	expectProblems(t, problems, err, "unreachable_node")
	if problems[0].Detail != "node "+a.String() {
		t.Fatalf("detail %q", problems[0].Detail)
	}
}

func TestCompactGivesSpaceBack(t *testing.T) {
	ctx := context.Background()
	c, _ := newMaintenanceContainer(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "big.bin"))
	must[amqhora.ID](t)(c.Write(ctx, f, make([]byte, 200000), "application/octet-stream"))
	check(t, c.Purge(ctx, f))
	check(t, c.GCBlobs(ctx))
	if n := must[int64](t)(c.Compact(ctx)); n <= 100000 {
		t.Fatalf("compact gave back %d bytes", n)
	}
	if n := must[int64](t)(c.Compact(ctx)); n != 0 {
		t.Fatalf("second compact gave back %d bytes", n)
	}
	problems, err := c.Check(ctx, true)
	expectProblems(t, problems, err)
}

func TestSealedContentIsCheckedWhileUnlocked(t *testing.T) {
	ctx := context.Background()
	c, path := newMaintenanceContainer(t, amqhora.WithArgon2(8, 1))
	must[amqhora.ID](t)(c.AddPassword(ctx, "pw", ""))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	must[amqhora.ID](t)(c.Write(ctx, f, []byte("secret!!"), "text/plain", amqhora.Sealed()))
	problems, err := c.Check(ctx, true)
	expectProblems(t, problems, err)
	// change the last byte of the tag
	rawSQL(t, path, "UPDATE blob_chunks SET data = CAST(substr(data, 1, length(data) - 1) || "+
		"CASE WHEN substr(data, -1) = x'00' THEN x'01' ELSE x'00' END AS BLOB) WHERE seq = 0")
	problems, err = c.Check(ctx, true)
	expectProblems(t, problems, err, "damaged_content")
	if !strings.Contains(problems[0].Detail, "chunk 0 does not open") {
		t.Fatalf("detail %q", problems[0].Detail)
	}
	c.Lock()
	problems, err = c.Check(ctx, true)
	expectProblems(t, problems, err)
}
