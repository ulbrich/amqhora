package amqhora_test

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

func TestCreateTurnsOnIncrementalAutoVacuum(t *testing.T) {
	path := filepath.Join(t.TempDir(), "v.amqhora")
	check(t, must[*amqhora.Container](t)(amqhora.Create(context.Background(), path)).Close())
	db, err := sql.Open("sqlite", path)
	check(t, err)
	defer db.Close()
	var mode int
	check(t, db.QueryRow("PRAGMA auto_vacuum").Scan(&mode))
	if mode != 2 {
		t.Fatalf("auto_vacuum is %d, want 2 (incremental)", mode)
	}
}

func TestFailedCreateLeavesNothing(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "bad.amqhora")
	if _, err := amqhora.Create(context.Background(), path, amqhora.WithChunkSize(0)); err == nil {
		t.Fatal("chunk size 0 was accepted")
	}
	// fails after the file exists: the context ends while connecting
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := amqhora.Create(ctx, path); err == nil {
		t.Fatal("Create with a cancelled context succeeded")
	}
	if entries, _ := os.ReadDir(dir); len(entries) != 0 {
		t.Fatalf("a failed Create left %v", entries)
	}
}

func TestFailureAfterAWriteRollsBack(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "r.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	defer c.Close()
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "f"))
	// Write stores the blob first, then the version fails. (Open would refuse
	// the foreign trigger, so it comes after.)
	rawSQL(t, path, "CREATE TRIGGER fail BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT, 'boom'); END")
	before := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c))
	if _, err := c.Write(ctx, f, amqhora.Bytes([]byte("content")), amqhora.WithMediaType("text/plain")); err == nil {
		t.Fatal("the trigger did not fire")
	}
	if after := must[amqhoratest.Dump](t)(amqhoratest.DumpOf(ctx, c)); !reflect.DeepEqual(after, before) {
		t.Fatalf("a failed Write left changes:\n%+v", after)
	}
	if _, err := c.CreateFolder(ctx, amqhora.RootID, "still works"); err != nil {
		t.Fatal(err)
	}
}

// The clock panics before the transaction starts; transaction_internal_test.go
// panics inside one.
func TestPanicUnlocks(t *testing.T) {
	ctx := context.Background()
	clock := &panicClock{}
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, amqhora.Memory, amqhoratest.WithClock(clock)))
	defer c.Close()
	clock.panics = true
	func() {
		defer func() { recover() }()
		c.CreateFolder(ctx, amqhora.RootID, "x")
	}()
	clock.panics = false
	if _, err := c.CreateFolder(ctx, amqhora.RootID, "x"); err != nil {
		t.Fatal(err) // a held mutex would hang here
	}
}

type panicClock struct{ panics bool }

func (c *panicClock) Now() time.Time {
	if c.panics {
		panic("clock")
	}
	return time.UnixMilli(1).UTC()
}

func TestWaitsForAnotherWriter(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "w.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	defer c.Close()
	other, err := sql.Open("sqlite", path)
	check(t, err)
	defer other.Close()
	conn := must[*sql.Conn](t)(other.Conn(ctx))
	defer conn.Close()
	must[sql.Result](t)(conn.ExecContext(ctx, "BEGIN IMMEDIATE"))
	go func() {
		time.Sleep(100 * time.Millisecond)
		conn.ExecContext(ctx, "COMMIT")
	}()
	if _, err := c.CreateFolder(ctx, amqhora.RootID, "after the lock"); err != nil {
		t.Fatal(err)
	}
}

func TestMonotonicIDs(t *testing.T) {
	src := amqhora.NewUUIDv7Source(fixedClock(time.UnixMilli(1)))
	last := src.NextID()
	for i := 0; i < 10000; i++ {
		id := src.NextID()
		if id.Hex() <= last.Hex() || id.Hex()[12] != '7' {
			t.Fatalf("%s follows %s", id, last)
		}
		last = id
	}
}

func TestDamagedMetaIsNotAContainer(t *testing.T) {
	for _, query := range []string{
		"UPDATE meta SET value = 'x' WHERE key = 'chunk_size'",
		"UPDATE meta SET value = '0' WHERE key = 'chunk_size'",
		"DELETE FROM meta WHERE key = 'container_id'",
		"UPDATE meta SET value = 'soon' WHERE key = 'created_at'",
		"UPDATE meta SET value = 'one' WHERE key = 'min_reader_version'",
		"DROP TABLE meta",
	} {
		path := filepath.Join(t.TempDir(), "m.amqhora")
		check(t, must[*amqhora.Container](t)(amqhora.Create(context.Background(), path)).Close())
		rawSQL(t, path, query)
		if _, err := amqhora.Open(context.Background(), path); !errors.Is(err, amqhora.ErrNotAContainer) {
			t.Errorf("%s: got %v", query, err)
		}
	}
}

func TestCloseTwice(t *testing.T) {
	c := must[*amqhora.Container](t)(amqhora.Create(context.Background(), amqhora.Memory))
	check(t, c.Close())
	check(t, c.Close())
}

func TestVersionOfAnotherFile(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	a := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a"))
	b := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "b"))
	must[amqhora.ID](t)(c.Write(ctx, a, amqhora.Bytes([]byte("A")), amqhora.WithMediaType("text/plain")))
	vb := must[amqhora.ID](t)(c.Write(ctx, b, amqhora.Bytes([]byte("B")), amqhora.WithMediaType("text/plain")))
	if err := c.SetHead(ctx, a, vb); !errors.Is(err, amqhora.ErrNotFound) {
		t.Fatalf("SetHead: got %v", err)
	}
	if _, err := c.ReadVersion(ctx, a, vb); !errors.Is(err, amqhora.ErrNotFound) {
		t.Fatalf("ReadVersion: got %v", err)
	}
	if _, err := c.Revert(ctx, a, vb); !errors.Is(err, amqhora.ErrNotFound) {
		t.Fatalf("Revert: got %v", err)
	}
}

func TestReadWithoutAndWithEmptyContent(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "f"))
	if got := must[[]byte](t)(c.Read(ctx, f)); got != nil {
		t.Fatalf("no content: got %q, want nil", got)
	}
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes(nil), amqhora.WithMediaType("text/plain")))
	if got := must[[]byte](t)(c.Read(ctx, f)); got == nil || len(got) != 0 {
		t.Fatalf("empty content: got %#v, want an empty slice", got)
	}
}

func TestOperationsThatChangeNothingCountNothing(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	dir := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "d"))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, dir, "f"))
	v := must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("x")), amqhora.WithMediaType("text/plain")))
	before := must[amqhora.Node](t)(c.Node(ctx, f))
	check(t, c.Rename(ctx, f, "f"))
	check(t, c.Move(ctx, f, dir))
	check(t, c.SetDeletable(ctx, f, true))
	check(t, c.SetWritable(ctx, f, true))
	check(t, c.SetHead(ctx, f, v))
	if after := must[amqhora.Node](t)(c.Node(ctx, f)); after.ChangeCount != before.ChangeCount {
		t.Fatalf("change count went from %d to %d", before.ChangeCount, after.ChangeCount)
	}
	if err := c.SetWritable(ctx, dir, false); !errors.Is(err, amqhora.ErrNotAFile) {
		t.Fatalf("SetWritable on a folder: got %v", err)
	}
}

func TestOtherHeadersAndUnsupportedContent(t *testing.T) {
	ctx := context.Background()
	open := func(setup string) error {
		path := filepath.Join(t.TempDir(), "x.amqhora")
		check(t, must[*amqhora.Container](t)(amqhora.Create(ctx, path)).Close())
		rawSQL(t, path, setup)
		c, err := amqhora.Open(ctx, path)
		if err == nil {
			c.Close()
		}
		return err
	}
	if err := open("PRAGMA application_id = 1"); !errors.Is(err, amqhora.ErrNotAContainer) {
		t.Errorf("wrong application ID: got %v", err)
	}
	if err := open("PRAGMA user_version = 2"); !errors.Is(err, amqhora.ErrUnsupportedVersion) {
		t.Errorf("newer schema: got %v", err)
	}

	path := filepath.Join(t.TempDir(), "c.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	defer c.Close()
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "f"))
	must[amqhora.ID](t)(c.Write(ctx, f, amqhora.Bytes([]byte("x")), amqhora.WithMediaType("text/plain")))
	rawSQL(t, path, "UPDATE blobs SET compression = 'deflate'")
	if _, err := c.Read(ctx, f); !errors.Is(err, amqhora.ErrUnsupportedVersion) {
		t.Errorf("compressed: got %v", err)
	}
}

func TestIDFormsStrict(t *testing.T) {
	for _, bad := range []string{"-0123456789abcdef0123456789abcdef", "01-23456789abcdef0123456789abcdef", "0123456789abcdef"} {
		if _, err := amqhora.ParseID(bad); err == nil {
			t.Errorf("%q parsed", bad)
		}
	}
}

func TestForeignSchemaObjectsAreRefused(t *testing.T) {
	ctx := context.Background()
	for _, change := range []string{
		"CREATE TRIGGER evil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END",
		"CREATE VIEW extra AS SELECT 1",
		"DROP TABLE encryption_keys",
		"DROP TRIGGER nodes_tombstone",
		"CREATE TRIGGER sqliteXevil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END",
		"PRAGMA writable_schema = ON; INSERT INTO sqlite_schema VALUES ('trigger', 'sqlite_evil', 'nodes', 0, " +
			"'CREATE TRIGGER sqlite_evil AFTER INSERT ON nodes BEGIN DELETE FROM container_properties; END')",
		"ALTER TABLE nodes ADD COLUMN extra TEXT",
		"CREATE INDEX x_nodes_created ON nodes(created_at)",
		"CREATE TABLE app_data (k TEXT)",
		"DROP TABLE extension_tables",
		"CREATE INDEX cache_nodes_created ON nodes(created_at)",
		"DROP TRIGGER nodes_tombstone; CREATE TRIGGER nodes_tombstone AFTER DELETE ON nodes BEGIN SELECT 1; END",
		// U+00A0 instead of a space: one unknown column name to SQLite, so blob_hash is no longer guarded
		"PRAGMA writable_schema = ON; UPDATE sqlite_schema SET sql = replace(sql, 'node_id, blob_hash', " +
			"'node_id,' || char(160) || 'blob_hash') WHERE name = 'versions_immutable'",
	} {
		path := filepath.Join(t.TempDir(), "s.amqhora")
		check(t, must[*amqhora.Container](t)(amqhora.Create(ctx, path)).Close())
		rawSQL(t, path, change)
		if _, err := amqhora.Open(ctx, path); !errors.Is(err, amqhora.ErrNotAContainer) {
			t.Errorf("%s: got %v", change, err)
		}
	}
	path := filepath.Join(t.TempDir(), "ext.amqhora")
	check(t, must[*amqhora.Container](t)(amqhora.Create(ctx, path)).Close())
	rawSQL(t, path, "CREATE TABLE x_app_data (k TEXT); CREATE INDEX x_app_data_k ON x_app_data(k); "+
		"CREATE TABLE x_app_log (id INTEGER PRIMARY KEY AUTOINCREMENT, t TEXT); INSERT INTO x_app_log (t) VALUES ('x'); ANALYZE; "+
		"CREATE TABLE cache_thumbs (k TEXT); CREATE INDEX cache_thumbs_k ON cache_thumbs(k); "+
		"CREATE VIRTUAL TABLE cache_search USING fts5(name, title, description, purpose, tags, content, node_id UNINDEXED, version_id UNINDEXED, tokenize = 'unicode61 remove_diacritics 2'); INSERT INTO cache_search (name) VALUES ('x')")
	check(t, must[*amqhora.Container](t)(amqhora.Open(ctx, path)).Close())
}

func TestDamagedFileIsCorrupt(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "d.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	for i := 0; i < 200; i++ {
		must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, fmt.Sprintf("folder %d", i)))
	}
	check(t, c.Close())
	b := must[[]byte](t)(os.ReadFile(path))
	pageSize := int(b[16])<<8 | int(b[17])
	// damage every other page after the schema's, keeping the header and page 1
	for page := 2; page*pageSize <= len(b)-pageSize; page += 2 {
		for i := (page-1)*pageSize + 100; i < page*pageSize; i++ {
			b[i] = 0xAB
		}
	}
	check(t, os.WriteFile(path, b, 0o644))
	if _, err := amqhora.Open(ctx, path); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("got %v", err)
	}
}

func TestBrokenCheckConstraintIsCorrupt(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "c.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	file := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	must[amqhora.ID](t)(c.Write(ctx, file, amqhora.Bytes([]byte{1}), amqhora.WithMediaType("text/plain")))
	check(t, c.Close())
	db := must[*sql.DB](t)(sql.Open("sqlite", path))
	var trigger string
	check(t, db.QueryRow("SELECT sql FROM sqlite_schema WHERE name = 'versions_immutable'").Scan(&trigger))
	check(t, db.Close())
	// one Exec, so that the pragma holds on the connection that updates
	rawSQL(t, path, "PRAGMA ignore_check_constraints = ON; DROP TRIGGER versions_immutable; "+
		"UPDATE versions SET version = '1.0'; "+trigger)
	if _, err := amqhora.Open(ctx, path); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("got %v", err)
	}
}
