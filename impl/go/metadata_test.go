package amqhora_test

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

type stepClock struct{ ms int64 }

func (c *stepClock) Now() time.Time { return time.UnixMilli(c.ms).UTC() }

func TestNodePropertiesChangeNoNode(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	props := c.NodeProperties()
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	before := must[amqhora.Node](t)(c.Node(ctx, f))
	check(t, props.Set(ctx, f, amqhora.PropertyTitle, "A title"))
	check(t, props.Set(ctx, f, amqhora.PropertyTags, `["invoice","2026"]`))
	if after := must[amqhora.Node](t)(c.Node(ctx, f)); !reflect.DeepEqual(after, before) {
		t.Fatalf("setting a property changed the node: %+v", after)
	}
	v, ok, err := props.Get(ctx, f, amqhora.PropertyTitle)
	if err != nil || !ok || v != "A title" {
		t.Fatalf("got %q %v %v", v, ok, err)
	}
	if _, ok, _ := props.Get(ctx, f, "missing"); ok {
		t.Fatal("a missing key is set")
	}
	all := must[map[string]string](t)(props.All(ctx, f))
	if len(all) != 2 || all["tags"] != `["invoice","2026"]` {
		t.Fatalf("got %v", all)
	}
	check(t, props.Remove(ctx, f, amqhora.PropertyTitle))
	check(t, props.Remove(ctx, f, "never set"))
	if all := must[map[string]string](t)(props.All(ctx, f)); len(all) != 1 {
		t.Fatalf("got %v", all)
	}
	// the root, a read-only file and a node in the trash carry properties too
	check(t, props.Set(ctx, amqhora.RootID, "k", "root"))
	check(t, c.SetWritable(ctx, f, false))
	check(t, props.Set(ctx, f, "k", "read-only"))
	check(t, c.Trash().Delete(ctx, f))
	check(t, props.Set(ctx, f, "k", "in the trash"))
	// a copy copies them, a hard delete removes them
	check(t, c.Trash().Restore(ctx, f))
	cp := must[amqhora.ID](t)(c.CopyAs(ctx, f, amqhora.RootID, "b.txt"))
	if all := must[map[string]string](t)(props.All(ctx, cp)); all["k"] != "in the trash" {
		t.Fatalf("copy has %v", all)
	}
	check(t, c.Trash().Purge(ctx, f))
	d := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c))
	for _, p := range d.NodeProperties {
		if p.Node == f.Hex() {
			t.Fatalf("a purged node keeps %v", p)
		}
	}
}

func TestNodePropertyChecks(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	props := c.NodeProperties()
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	missing := amqhora.MustParseID("0000000000000000000000000000ffff")
	for _, tc := range []struct {
		node       amqhora.ID
		key, value string
		want       error
	}{
		{missing, "", strings.Repeat("v", 65537), amqhora.ErrNotFound},
		{f, "", strings.Repeat("v", 65537), amqhora.ErrInvalidProperty},
		{f, strings.Repeat("k", 256), "x", amqhora.ErrInvalidProperty},
		{f, strings.Repeat("k", 255), strings.Repeat("v", 65536), nil},
		{f, "k", strings.Repeat("v", 65537), amqhora.ErrInvalidProperty},
		{f, "k", "\xff", amqhora.ErrInvalidProperty},
	} {
		if err := props.Set(ctx, tc.node, tc.key, tc.value); !errors.Is(err, tc.want) && (err != nil || tc.want != nil) {
			t.Errorf("set %s %.10q: got %v, want %v", tc.node, tc.key, err, tc.want)
		}
	}
	if err := props.Remove(ctx, missing, "k"); !errors.Is(err, amqhora.ErrNotFound) {
		t.Errorf("remove: got %v", err)
	}
	if _, _, err := props.Get(ctx, missing, "k"); !errors.Is(err, amqhora.ErrNotFound) {
		t.Errorf("get: got %v", err)
	}
}

// Values that are not text, which another program may store, read as not
// set and dump as null.
func TestNodePropertiesThatAreNotText(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "p.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	check(t, c.Close())
	rawSQL(t, path, "INSERT INTO node_properties VALUES (x'"+f.Hex()+"', 'n', 42), (x'"+f.Hex()+"', 'b', x'00ff'), "+
		"(x'"+f.Hex()+"', 'z', NULL), (x'"+f.Hex()+"', 't', 'text')")
	c = must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	defer c.Close()
	if _, ok, err := c.NodeProperties().Get(ctx, f, "n"); ok || err != nil {
		t.Fatalf("a number reads as %v %v", ok, err)
	}
	if all := must[map[string]string](t)(c.NodeProperties().All(ctx, f)); !reflect.DeepEqual(all, map[string]string{"t": "text"}) {
		t.Fatalf("got %v", all)
	}
	d := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c))
	if len(d.NodeProperties) != 4 || d.NodeProperties[0].Key != "b" || d.NodeProperties[0].Value != nil ||
		d.NodeProperties[2].Value == nil || *d.NodeProperties[2].Value != "text" || d.NodeProperties[3].Value != nil {
		t.Fatalf("dump: %+v", d.NodeProperties)
	}
	// setting a key replaces the value, whatever it was
	check(t, c.NodeProperties().Set(ctx, f, "b", "now text"))
	if v, ok, _ := c.NodeProperties().Get(ctx, f, "b"); !ok || v != "now text" {
		t.Fatalf("got %q", v)
	}
}

func TestExtensionRegister(t *testing.T) {
	ctx := context.Background()
	clock := &stepClock{ms: 1000}
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, amqhora.Memory, amqhoratest.WithClock(clock)))
	defer c.Close()
	ext := c.Extensions()
	for _, tc := range []struct {
		name, purpose, owner string
		want                 error
	}{
		{"", "", strings.Repeat("o", 1025), amqhora.ErrInvalidTable},
		{"x_", "p", "", amqhora.ErrInvalidTable},
		{"cache_", "p", "", amqhora.ErrInvalidTable},
		{"X_app", "p", "", amqhora.ErrInvalidTable},
		{"x_app-data", "p", "", amqhora.ErrInvalidTable},
		{"app", "p", "", amqhora.ErrInvalidTable},
		{"x_" + strings.Repeat("a", 254), "p", "", amqhora.ErrInvalidTable},
		{"x_app", "", strings.Repeat("o", 1025), amqhora.ErrInvalidProperty},
		{"x_app", strings.Repeat("p", 65537), "", amqhora.ErrInvalidProperty},
		{"x_app", "p", strings.Repeat("o", 1025), amqhora.ErrInvalidProperty},
		{"x_" + strings.Repeat("a", 253), strings.Repeat("p", 65536), strings.Repeat("o", 1024), nil},
		{"cache_thumbs", "Thumbnails", "", nil},
		{"x_acme_log", "One row per change", "ACME Notes 2.1", nil},
	} {
		if err := ext.Register(ctx, tc.name, tc.purpose, tc.owner); !errors.Is(err, tc.want) && (err != nil || tc.want != nil) {
			t.Errorf("register %.12q: got %v, want %v", tc.name, err, tc.want)
		}
	}
	e, ok, err := ext.Get(ctx, "x_acme_log")
	if err != nil || !ok || e.Purpose != "One row per change" || e.Owner != "ACME Notes 2.1" || e.ChangedAt.UnixMilli() != 1000 {
		t.Fatalf("got %+v %v %v", e, ok, err)
	}
	// the same again changes nothing; another purpose replaces it
	clock.ms = 2000
	check(t, ext.Register(ctx, "x_acme_log", "One row per change", "ACME Notes 2.1"))
	if e, _, _ := ext.Get(ctx, "x_acme_log"); e.ChangedAt.UnixMilli() != 1000 {
		t.Fatalf("registering again changed it: %+v", e)
	}
	check(t, ext.Register(ctx, "x_acme_log", "One row per change", ""))
	if e, _, _ := ext.Get(ctx, "x_acme_log"); e.ChangedAt.UnixMilli() != 2000 || e.Owner != "" {
		t.Fatalf("got %+v", e)
	}
	all := must[[]amqhora.Extension](t)(ext.All(ctx))
	if len(all) != 3 || all[0].Name != "cache_thumbs" || all[2].Name != "x_acme_log" {
		t.Fatalf("got %+v", all)
	}
	check(t, ext.Remove(ctx, "x_acme_log"))
	check(t, ext.Remove(ctx, "x_never"))
	check(t, ext.Remove(ctx, "not valid"))
	if _, ok, _ := ext.Get(ctx, "x_acme_log"); ok {
		t.Fatal("removed entry is still there")
	}
}

func TestCheckReportsAMissingExtensionTable(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	check(t, c.Extensions().Register(ctx, "x_later", "Comes with the next migration", ""))
	check(t, c.Extensions().Register(ctx, "x_now", "Made below", ""))
	problems := must[[]amqhora.Problem](t)(c.Maintenance().Check(ctx, false))
	if len(problems) != 2 || problems[0].Kind != amqhora.ProblemMissingExtensionTable || problems[0].Detail != "table x_later" {
		t.Fatalf("got %v", problems)
	}
	problems = must[[]amqhora.Problem](t)(c.Maintenance().Repair(ctx, false))
	if len(problems) != 2 {
		t.Fatalf("repair changed the register: %v", problems)
	}
}

func TestCheckReportsUnregisteredTablesAndBadForeignKeys(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	check(t, c.Extensions().Register(ctx, "x_tasks", "One row per task", ""))
	check(t, c.Extensions().Register(ctx, "x_find", "Full-text search over the tasks", ""))
	db := must[*sql.DB](t)(c.OpenAppDB(ctx))
	defer db.Close()
	for _, stmt := range appTables {
		if _, err := db.ExecContext(ctx, stmt); err != nil {
			t.Fatal(err)
		}
	}
	for _, repair := range []bool{false, true} {
		run := c.Maintenance().Check
		if repair {
			run = c.Maintenance().Repair
		}
		var got []string
		for _, p := range must[[]amqhora.Problem](t)(run(ctx, false)) {
			got = append(got, p.String())
		}
		if strings.Join(got, "\n") != strings.Join(checkFinds, "\n") {
			t.Fatalf("repair %v: got\n%s", repair, strings.Join(got, "\n"))
		}
	}
}

// appTables has one table missing from the register and two foreign keys
// that break R12; the same in every implementation's tests.
var appTables = []string{
	"CREATE TABLE x_tasks (id INTEGER PRIMARY KEY, node BLOB REFERENCES nodes(id) ON DELETE CASCADE, title TEXT)",
	`CREATE TABLE x_notes (
  node BLOB REFERENCES nodes ON DELETE CASCADE,
  parent BLOB REFERENCES nodes(parent_id) ON DELETE CASCADE,
  version BLOB REFERENCES versions(id),
  task INTEGER REFERENCES x_tasks)`,
	"CREATE VIRTUAL TABLE x_find USING fts5(text)",
}

var checkFinds = []string{
	"foreign_key: x_notes has a foreign key to columns that are not unique",
	"unregistered_extension_table: table x_notes",
	"extension_foreign_key: table x_notes: foreign key (parent) to nodes",
	"extension_foreign_key: table x_notes: foreign key (version) to versions",
}

// searchPaths runs a query and returns the hits' paths.
func searchPaths(t *testing.T, c *amqhora.Container, query string) []string {
	t.Helper()
	hits := must[[]amqhora.SearchHit](t)(c.Search().Query(context.Background(), query, amqhora.DefaultSearchLimit))
	paths := []string{}
	for _, h := range hits {
		paths = append(paths, h.Path)
	}
	return paths
}

func TestSearch(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	docs := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "Docs"))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, docs, "notes.md"))
	v := must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("Meeting about the invoice")),
		amqhora.WithMediaType("text/markdown; charset=utf-8")))
	check(t, c.NodeProperties().Set(ctx, docs, amqhora.PropertyPurpose, "Where Café Über keeps its papers"))
	hits := must[[]amqhora.SearchHit](t)(c.Search().Query(ctx, "invoice", 10))
	if len(hits) != 1 || hits[0].Node != f || hits[0].Version != v || hits[0].Path != "Docs/notes.md" ||
		!strings.Contains(hits[0].Snippet, "[invoice]") {
		t.Fatalf("got %+v", hits)
	}
	if got := searchPaths(t, c, "cafe uber"); !reflect.DeepEqual(got, []string{"Docs"}) {
		t.Fatalf("diacritics: got %v", got)
	}
	// a rename, a new version and the trash show at once
	check(t, c.Rename(ctx, f, "minutes.md"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("nothing to pay")), amqhora.WithMediaType("text/plain")))
	if got := searchPaths(t, c, "invoice"); len(got) != 0 {
		t.Fatalf("old content found: %v", got)
	}
	if got := searchPaths(t, c, "minutes pay"); !reflect.DeepEqual(got, []string{"Docs/minutes.md"}) {
		t.Fatalf("got %v", got)
	}
	check(t, c.Trash().Delete(ctx, docs))
	if got := searchPaths(t, c, "pay"); len(got) != 0 {
		t.Fatalf("the trash is found: %v", got)
	}
	for _, q := range []struct {
		query string
		limit int
	}{
		{"", 1}, {"   ", 1}, {strings.Repeat("a", 4097), 1}, {`"unclosed`, 1}, {"a.b", 1}, {"(a", 1}, {"a:b", 1},
		{"\xff", 1}, {"a", 0}, {"a", 1001},
	} {
		if _, err := c.Search().Query(ctx, q.query, q.limit); !errors.Is(err, amqhora.ErrInvalidQuery) {
			t.Errorf("%.12q %d: got %v", q.query, q.limit, err)
		}
	}
	for _, q := range []string{strings.Repeat("a", 4096), `"a phrase"`, "a OR b", "pre*"} {
		if _, err := c.Search().Query(ctx, q, amqhora.MaxSearchLimit); err != nil {
			t.Errorf("%.12q: %v", q, err)
		}
	}
	check(t, c.Search().Drop(ctx))
	check(t, c.Search().Drop(ctx))
	if got := searchPaths(t, c, "nothing"); len(got) != 0 {
		t.Fatalf("got %v", got)
	}
}

func TestSearchIndexesOnlyPlainTextContent(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	write := func(name, mediaType string, content []byte) {
		f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, name))
		must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes(content), amqhora.WithMediaType(mediaType)))
	}
	write("json", "application/ld+json", []byte(`{"word": "needle"}`))
	write("toml", "Application/TOML", []byte(`word = "needle"`))
	write("binary", "application/octet-stream", []byte("needle"))
	write("bad utf-8", "text/plain", []byte("needle \xff"))
	limit := bytes.Repeat([]byte("x "), 8<<20)
	write("16 MiB", "text/plain", append(append([]byte{}, limit[:len(limit)-7]...), " needle"...))
	write("16 MiB + 1", "text/plain", append(append([]byte{}, limit[:len(limit)-6]...), " needle"...))
	got := searchPaths(t, c, "needle")
	if want := []string{"16 MiB", "json", "toml"}; !sameSet(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func sameSet(a, b []string) bool {
	m := map[string]int{}
	for _, x := range a {
		m[x]++
	}
	for _, x := range b {
		m[x]--
	}
	for _, n := range m {
		if n != 0 {
			return false
		}
	}
	return true
}

// A search index another program wrote, damaged in its shadow tables, is
// dropped and built again before the first search: the library never reads
// a cache_search it did not make on its own connection.
func TestDamagedSearchIndexIsRebuilt(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "s.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "report.txt"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("quarterly figures")),
		amqhora.WithMediaType("text/plain")))
	if got := searchPaths(t, c, "figures"); len(got) != 1 {
		t.Fatalf("got %v", got)
	}
	check(t, c.Close())
	for _, damage := range []string{
		"UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1",
		"INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead')",
		"UPDATE cache_search_content SET c0 = 'ghost'",
		"DROP TABLE cache_search; CREATE TABLE cache_search (name TEXT, ghost TEXT)",
		"DROP TABLE cache_search; CREATE VIRTUAL TABLE cache_search USING fts5(name, ghost)",
		"DROP TABLE cache_search; CREATE TABLE cache_search_data (ghost)",
	} {
		rawSQL(t, path, damage)
		c = must[*amqhora.Container](t)(amqhora.Open(ctx, path))
		if got := searchPaths(t, c, "figures"); !reflect.DeepEqual(got, []string{"report.txt"}) {
			t.Fatalf("%s: got %v", damage, got)
		}
		if got := searchPaths(t, c, "ghost"); len(got) != 0 {
			t.Fatalf("%s: got %v", damage, got)
		}
		check(t, c.Close())
	}
}

// Another connection's commit (PRAGMA data_version) makes the next search
// build the index again.
func TestSearchIndexWrittenByAnotherConnectionIsRebuilt(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "s.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	defer c.Close()
	must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "report.txt"))
	check(t, c.Search().Refresh(ctx))
	rawSQL(t, path, "INSERT INTO cache_search (name, node_id) VALUES ('ghost', x'0000000000000000000000000000dead')")
	if got := searchPaths(t, c, "ghost"); len(got) != 0 {
		t.Fatalf("got %v", got)
	}
	if got := searchPaths(t, c, "report"); len(got) != 1 {
		t.Fatalf("got %v", got)
	}
	// damaged data blocks, not just a ghost row: the search rebuilds instead
	// of failing with SQLITE_CORRUPT_VTAB
	rawSQL(t, path, "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1")
	if got := searchPaths(t, c, "report"); !reflect.DeepEqual(got, []string{"report.txt"}) {
		t.Fatalf("got %v", got)
	}
}

// Another connection that commits damage to the index's data blocks while
// a search waits for the write lock: the search reads PRAGMA data_version
// under that lock, so it sees the commit and rebuilds instead of failing
// with SQLITE_CORRUPT_VTAB.
func TestSearchIndexDamagedDuringTheWaitIsRebuilt(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "s.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	defer c.Close()
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "report.txt"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("quarterly figures")),
		amqhora.WithMediaType("text/plain")))
	check(t, c.Search().Refresh(ctx))
	db, err := sql.Open("sqlite", path)
	check(t, err)
	defer db.Close()
	other := must[*sql.Conn](t)(db.Conn(ctx))
	defer other.Close()
	_, err = other.ExecContext(ctx, "BEGIN IMMEDIATE")
	check(t, err)
	_, err = other.ExecContext(ctx, "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1")
	check(t, err)
	committed := make(chan error, 1)
	go func() {
		time.Sleep(300 * time.Millisecond)
		_, err := other.ExecContext(ctx, "COMMIT")
		committed <- err
	}()
	got := searchPaths(t, c, "figures")
	check(t, <-committed)
	if !reflect.DeepEqual(got, []string{"report.txt"}) {
		t.Fatalf("got %v", got)
	}
}

// Check on a file whose cache_search is damaged neither fails with CORRUPT
// nor runs FTS5's own check (which a whole-file integrity_check would): it
// checks the shadow tables as plain tables and reports nothing, and the
// next search rebuilds the index.
func TestCheckDoesNotReachADamagedSearchIndex(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "s.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "report.txt"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("quarterly figures")),
		amqhora.WithMediaType("text/plain")))
	check(t, c.Search().Refresh(ctx))
	check(t, c.Close())
	rawSQL(t, path, "UPDATE cache_search_data SET block = x'ffffffffffffffff' WHERE id > 1")
	// what FTS5's check says about it
	db, err := sql.Open("sqlite", path)
	check(t, err)
	var line string
	err = db.QueryRow("PRAGMA integrity_check").Scan(&line)
	db.Close()
	if err == nil && line == "ok" {
		t.Fatal("the damage is not visible to FTS5's check")
	}
	c = must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	defer c.Close()
	problems := must[[]amqhora.Problem](t)(c.Maintenance().Check(ctx, true))
	if len(problems) != 0 {
		t.Fatalf("got %v", problems)
	}
	if got := searchPaths(t, c, "figures"); !reflect.DeepEqual(got, []string{"report.txt"}) {
		t.Fatalf("got %v", got)
	}
}

func TestCleanCopyLeavesTheSearchIndexOut(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "secret.txt"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("password hunter2")), amqhora.WithMediaType("text/plain")))
	check(t, c.Search().Refresh(ctx))
	path := filepath.Join(t.TempDir(), "clean.amqhora")
	check(t, c.Maintenance().CleanCopy(ctx, path, false))
	db, err := sql.Open("sqlite", path)
	check(t, err)
	defer db.Close()
	var n int
	check(t, db.QueryRow("SELECT count(*) FROM sqlite_schema WHERE name LIKE 'cache%'").Scan(&n))
	if n != 0 {
		t.Fatalf("the clean copy has %d cache tables", n)
	}
	cp := must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	defer cp.Close()
	if got := searchPaths(t, cp, "hunter2"); len(got) != 1 {
		t.Fatalf("got %v", got)
	}
}

// With a virtual table in the file, quick_check runs table by table without
// it, and still finds a broken CHECK constraint.
func TestQuickCheckWithAVirtualTableStillFindsDamage(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "s.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	check(t, c.Search().Refresh(ctx))
	check(t, c.Close())
	rawSQL(t, path, "PRAGMA ignore_check_constraints = ON; UPDATE nodes SET is_writable = 5 WHERE type = 'file'")
	if _, err := amqhora.Open(ctx, path); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("got %v", err)
	}
}

// Merging the register: per name the later entry wins; a removal is not
// merged.
func TestMergeTheExtensionRegister(t *testing.T) {
	ctx := context.Background()
	dir := t.TempDir()
	clock := &stepClock{ms: 1000}
	a := must[*amqhora.Container](t)(amqhora.Create(ctx, filepath.Join(dir, "a.amqhora"), amqhoratest.WithClock(clock)))
	defer a.Close()
	check(t, a.Extensions().Register(ctx, "x_both", "base", ""))
	check(t, a.Extensions().Register(ctx, "x_gone", "removed in a", ""))
	bPath := filepath.Join(dir, "b.amqhora")
	rawSQL(t, filepath.Join(dir, "a.amqhora"), "VACUUM INTO '"+bPath+"'")
	b := must[*amqhora.Container](t)(amqhora.Open(ctx, bPath, amqhoratest.WithClock(clock)))
	defer b.Close()
	clock.ms = 2000
	check(t, a.Extensions().Register(ctx, "x_both", "from a", "A"))
	check(t, a.Extensions().Remove(ctx, "x_gone"))
	clock.ms = 3000
	check(t, b.Extensions().Register(ctx, "x_both", "from b", ""))
	check(t, b.Extensions().Register(ctx, "cache_b", "only b", "B"))
	must[[]amqhora.Conflict](t)(a.Merge(ctx, b))
	got := must[[]amqhora.Extension](t)(a.Extensions().All(ctx))
	if len(got) != 3 || got[0].Name != "cache_b" || got[1].Purpose != "from b" || got[1].Owner != "" ||
		got[2].Name != "x_gone" {
		t.Fatalf("got %+v", got)
	}
	must[[]amqhora.Conflict](t)(b.Merge(ctx, a))
	if again := must[[]amqhora.Extension](t)(b.Extensions().All(ctx)); !reflect.DeepEqual(again, got) {
		t.Fatalf("the other way: %+v", again)
	}
}
