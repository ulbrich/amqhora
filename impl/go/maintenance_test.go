package amqhora_test

import (
	"context"
	"database/sql"
	"errors"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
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
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("hello world")), amqhora.WithMediaType("text/plain")))
	problems, err := c.Maintenance().Check(ctx, true)
	expectProblems(t, problems, err)
}

// Valid UTF-8, a leading U+FEFF included, is fine; an encoded surrogate is
// not UTF-8 and is reported once, and Repair leaves it.
func TestTextNotUTF8IsFound(t *testing.T) {
	ctx := context.Background()
	c, path := newMaintenanceContainer(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "\uFEFFé ✓ 😀.txt"))
	check(t, c.NodeProperties().Set(ctx, f, "title", "naïve"))
	problems, err := c.Maintenance().Check(ctx, false)
	expectProblems(t, problems, err)
	rawSQL(t, path, "UPDATE node_properties SET value = CAST(x'eda080' AS TEXT)")
	problems, err = c.Maintenance().Check(ctx, false)
	expectProblems(t, problems, err, "invalid_text")
	if d, want := problems[0].Detail, "node_properties.value of "+f.Hex()+" 7469746c65 is not UTF-8"; d != want {
		t.Fatalf("detail %q, want %q", d, want)
	}
	problems, err = c.Maintenance().Repair(ctx, false)
	expectProblems(t, problems, err, "invalid_text")
}

func TestOrphansAreFoundAndRepaired(t *testing.T) {
	ctx := context.Background()
	c, path := newMaintenanceContainer(t)
	rawSQL(t, path, "INSERT INTO blobs (hash, size) VALUES (x'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855', 0)")
	rawSQL(t, path, "INSERT INTO node_properties (node_id, key, value) VALUES (x'0102030405060708090a0b0c0d0e0f10', 'k', 1)")
	problems, err := c.Maintenance().Check(ctx, true)
	expectProblems(t, problems, err, "foreign_key", "orphaned_blob")
	if d := problems[1].Detail; d != "blob e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" {
		t.Fatalf("detail %q", d)
	}
	if d := problems[0].Detail; !strings.HasPrefix(d, "node_properties row ") || !strings.HasSuffix(d, " refers to a missing nodes") {
		t.Fatalf("detail %q", d)
	}
	problems, err = c.Maintenance().Repair(ctx, true)
	expectProblems(t, problems, err)
	problems, err = c.Maintenance().Check(ctx, true)
	expectProblems(t, problems, err)
}

func TestDamagedContentIsFoundAndStays(t *testing.T) {
	ctx := context.Background()
	c, path := newMaintenanceContainer(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("hello world")), amqhora.WithMediaType("text/plain")))
	rawSQL(t, path, "UPDATE blob_chunks SET data = CAST('HELL' AS BLOB) WHERE seq = 0")
	problems, err := c.Maintenance().Check(ctx, true)
	expectProblems(t, problems, err, "damaged_content")
	if !strings.HasSuffix(problems[0].Detail, ": the content does not match its hash") {
		t.Fatalf("detail %q", problems[0].Detail)
	}
	problems, err = c.Maintenance().Check(ctx, false)
	expectProblems(t, problems, err)
	rawSQL(t, path, "DELETE FROM blob_chunks WHERE seq = 1")
	problems, err = c.Maintenance().Repair(ctx, true)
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
	problems, err := c.Maintenance().Check(ctx, true)
	expectProblems(t, problems, err, "unreachable_node")
	if problems[0].Detail != "node "+a.String() {
		t.Fatalf("detail %q", problems[0].Detail)
	}
}

func TestCompactGivesSpaceBack(t *testing.T) {
	ctx := context.Background()
	c, _ := newMaintenanceContainer(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "big.bin"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes(make([]byte, 200000)),
		amqhora.WithMediaType("application/octet-stream")))
	check(t, c.Trash().Purge(ctx, f))
	check(t, c.Maintenance().CollectGarbage(ctx))
	if n := must[int64](t)(c.Maintenance().Compact(ctx)); n <= 100000 {
		t.Fatalf("compact gave back %d bytes", n)
	}
	if n := must[int64](t)(c.Maintenance().Compact(ctx)); n != 0 {
		t.Fatalf("second compact gave back %d bytes", n)
	}
	problems, err := c.Maintenance().Check(ctx, true)
	expectProblems(t, problems, err)
}

func TestSealedContentIsCheckedWhileUnlocked(t *testing.T) {
	ctx := context.Background()
	c, path := newMaintenanceContainer(t, amqhoratest.WithArgon2(8, 1))
	must[amqhora.ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("secret!!")), amqhora.WithMediaType("text/plain"),
		amqhora.WithSealing(amqhora.SealingSealed)))
	problems, err := c.Maintenance().Check(ctx, true)
	expectProblems(t, problems, err)
	// change the last byte of the tag
	rawSQL(t, path, "UPDATE blob_chunks SET data = CAST(substr(data, 1, length(data) - 1) || "+
		"CASE WHEN substr(data, -1) = x'00' THEN x'01' ELSE x'00' END AS BLOB) WHERE seq = 0")
	problems, err = c.Maintenance().Check(ctx, true)
	expectProblems(t, problems, err, "damaged_content")
	if !strings.Contains(problems[0].Detail, "chunk 0 does not open") {
		t.Fatalf("detail %q", problems[0].Detail)
	}
	c.Encryption().Lock()
	problems, err = c.Maintenance().Check(ctx, true)
	expectProblems(t, problems, err)
}

// schemaSQL returns the stored SQL of every object, by name.
func schemaSQL(t *testing.T, path string) map[string]string {
	t.Helper()
	db := must[*sql.DB](t)(sql.Open("sqlite", path))
	defer db.Close()
	rows := must[*sql.Rows](t)(db.Query("SELECT name, coalesce(sql, '') FROM sqlite_schema"))
	defer rows.Close()
	out := map[string]string{}
	for rows.Next() {
		var name, text string
		check(t, rows.Scan(&name, &text))
		out[name] = text
	}
	check(t, rows.Err())
	return out
}

// A file without the optimisation indexes nodes_parent and
// nodes_head opens; Check reports each missing one, and Repair
// creates it.
func TestMissingOptimisationIndexesAreAcceptedAndRepaired(t *testing.T) {
	ctx := context.Background()
	for _, dropped := range [][]string{{"nodes_parent"}, {"nodes_head"}, {"nodes_parent", "nodes_head"}} {
		c, path := newMaintenanceContainer(t)
		f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
		must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("hello")), amqhora.WithMediaType("text/plain")))
		check(t, c.Close())
		fresh := schemaSQL(t, path)
		for _, name := range dropped {
			rawSQL(t, path, "DROP INDEX "+name)
		}
		c = must[*amqhora.Container](t)(amqhora.Open(ctx, path))
		want := []string{}
		for range dropped {
			want = append(want, "missing_index")
		}
		problems, err := c.Maintenance().Check(ctx, true)
		expectProblems(t, problems, err, want...)
		for i, name := range dropped {
			if problems[i].Detail != "index "+name {
				t.Fatalf("detail %q", problems[i].Detail)
			}
		}
		// the file works without them
		must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("again")), amqhora.WithMediaType("text/plain")))
		check(t, c.Trash().Purge(ctx, f))
		problems, err = c.Maintenance().Repair(ctx, true)
		expectProblems(t, problems, err)
		check(t, c.Close())
		repaired := schemaSQL(t, path)
		for _, name := range []string{"nodes_parent", "nodes_head"} {
			if strings.Join(strings.Fields(repaired[name]), " ") != strings.Join(strings.Fields(fresh[name]), " ") {
				t.Fatalf("%s: %q, want %q", name, repaired[name], fresh[name])
			}
		}
		c = must[*amqhora.Container](t)(amqhora.Open(ctx, path))
		problems, err = c.Maintenance().Check(ctx, false)
		expectProblems(t, problems, err)
		check(t, c.Close())
	}
}

// Only those two indexes may be missing, and only missing: any other
// difference of the schema is still refused.
func TestOtherSchemaDifferencesAreRefused(t *testing.T) {
	ctx := context.Background()
	for _, change := range []string{
		"DROP INDEX nodes_trash",
		"DROP INDEX nodes_parent; DROP INDEX nodes_trash",
		"DROP INDEX nodes_parent; CREATE INDEX nodes_parent ON nodes(parent_id, type)",
		"DROP INDEX nodes_head; CREATE INDEX nodes_head ON nodes(head_version_id) WHERE head_version_id IS NOT NULL",
		"DROP INDEX nodes_parent; CREATE INDEX nodes_parent2 ON nodes(parent_id)",
		"DROP INDEX nodes_head; CREATE INDEX nodes_head ON versions(node_id)",
	} {
		c, path := newMaintenanceContainer(t)
		check(t, c.Close())
		rawSQL(t, path, change)
		if c, err := amqhora.Open(ctx, path); !errors.Is(err, amqhora.ErrNotAContainer) {
			if err == nil {
				c.Close()
			}
			t.Fatalf("%s: %v, want NOT_A_CONTAINER", change, err)
		}
	}
}
