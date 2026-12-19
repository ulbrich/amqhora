package amqhora_test

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

func newContainer(t *testing.T) *amqhora.Container {
	t.Helper()
	c, err := amqhora.Create(context.Background(), filepath.Join(t.TempDir(), "test.amqhora"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	return c
}

func must[T any](t *testing.T) func(T, error) T {
	return func(v T, err error) T {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
		return v
	}
}

func check(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

// rawSQL changes a container behind the library's back.
func rawSQL(t *testing.T, path, query string) {
	t.Helper()
	db, err := sql.Open("sqlite", path)
	check(t, err)
	defer db.Close()
	_, err = db.Exec(query)
	check(t, err)
}

func TestReopenKeepsTheTree(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "notes.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	docs := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "Docs"))
	must[amqhora.ID](t)(c.CreateFile(ctx, docs, "readme.md"))
	check(t, c.Close())

	c = must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	defer c.Close()
	root := must[[]amqhora.Node](t)(c.Children(ctx, amqhora.RootID))
	if len(root) != 1 || root[0].Name != "Docs" {
		t.Fatalf("root children: %v", root)
	}
	inDocs := must[[]amqhora.Node](t)(c.Children(ctx, docs))
	if len(inDocs) != 1 || inDocs[0].Name != "readme.md" {
		t.Fatalf("Docs children: %v", inDocs)
	}
	if info := c.Info(); info.FormatVersion != amqhora.FormatVersion {
		t.Fatalf("info: %+v", info)
	}
}

func TestFileHeader(t *testing.T) {
	path := filepath.Join(t.TempDir(), "x.amqhora")
	check(t, must[*amqhora.Container](t)(amqhora.Create(context.Background(), path)).Close())
	data := must[[]byte](t)(os.ReadFile(path))
	if got := string(data[68:72]); got != "AMQ1" {
		t.Fatalf("application ID bytes: %q", got)
	}
	for _, suffix := range []string{"-journal", "-wal"} {
		if _, err := os.Stat(path + suffix); err == nil {
			t.Errorf("%s left behind", suffix)
		}
	}
}

func TestCreateOverExistingFileFails(t *testing.T) {
	path := filepath.Join(t.TempDir(), "x.amqhora")
	check(t, os.WriteFile(path, []byte("hello"), 0o644))
	if _, err := amqhora.Create(context.Background(), path); !errors.Is(err, fs.ErrExist) {
		t.Fatalf("got %v", err)
	}
}

func TestOpenMissingFileFails(t *testing.T) {
	path := filepath.Join(t.TempDir(), "missing.amqhora")
	if _, err := amqhora.Open(context.Background(), path); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("got %v", err)
	}
	if _, err := os.Stat(path); err == nil {
		t.Fatal("Open created the file")
	}
}

func TestOrdinaryDatabaseIsNotAContainer(t *testing.T) {
	path := filepath.Join(t.TempDir(), "other.db")
	rawSQL(t, path, "CREATE TABLE t (x)")
	if _, err := amqhora.Open(context.Background(), path); !errors.Is(err, amqhora.ErrNotAContainer) {
		t.Fatalf("got %v", err)
	}
	textFile := filepath.Join(t.TempDir(), "text.amqhora")
	check(t, os.WriteFile(textFile, bytes.Repeat([]byte("not a database "), 100), 0o644))
	if _, err := amqhora.Open(context.Background(), textFile); !errors.Is(err, amqhora.ErrNotAContainer) {
		t.Fatalf("got %v", err)
	}
}

func TestDirectoryIsNotAContainer(t *testing.T) {
	path := filepath.Join(t.TempDir(), "folder.amqhora")
	check(t, os.Mkdir(path, 0o755))
	if _, err := amqhora.Open(context.Background(), path); !errors.Is(err, amqhora.ErrNotAContainer) {
		t.Fatalf("got %v", err)
	}
}

func TestNewerReaderNeeded(t *testing.T) {
	path := filepath.Join(t.TempDir(), "future.amqhora")
	check(t, must[*amqhora.Container](t)(amqhora.Create(context.Background(), path)).Close())
	rawSQL(t, path, "UPDATE meta SET value = '2.0' WHERE key = 'min_reader_version'")
	_, err := amqhora.Open(context.Background(), path)
	var e *amqhora.Error
	if !errors.As(err, &e) || e.Code != amqhora.CodeUnsupportedVersion {
		t.Fatalf("got %v", err)
	}
}

func TestUUIDv7(t *testing.T) {
	clock := fixedClock(time.UnixMilli(0x0123456789AB))
	h := amqhora.NewUUIDv7Source(clock).NextID().Hex()
	if h[:12] != "0123456789ab" || h[12] != '7' || !strings.ContainsRune("89ab", rune(h[16])) {
		t.Fatalf("not a UUIDv7 with the time: %s", h)
	}
}

func TestIDForms(t *testing.T) {
	id := amqhora.MustParseID("0123456789abcdef0123456789abcdef")
	if id.String() != "01234567-89ab-cdef-0123-456789abcdef" {
		t.Fatal(id.String())
	}
	if amqhora.MustParseID(id.String()) != id || !amqhora.RootID.IsRoot() {
		t.Fatal("round trip")
	}
	for _, bad := range []string{"", "xyz", "0123456789abcdef0123456789abcdeg", "0123"} {
		if _, err := amqhora.ParseID(bad); err == nil {
			t.Errorf("ParseID(%q) succeeded", bad)
		}
	}
}

func TestPaths(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	docs := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "Docs"))
	readme := must[amqhora.ID](t)(c.CreateFile(ctx, docs, "readme.md"))

	for _, path := range []string{"Docs/readme.md", "/Docs/readme.md/"} {
		if n := must[amqhora.Node](t)(c.NodeAt(ctx, path)); n.ID != readme {
			t.Errorf("NodeAt(%q) = %v", path, n)
		}
	}
	if n := must[amqhora.Node](t)(c.NodeAt(ctx, "")); !n.IsRoot() {
		t.Error("the empty path is not the root")
	}
	if _, err := c.NodeAt(ctx, "Docs/missing.md"); !errors.Is(err, amqhora.ErrNotFound) {
		t.Errorf("got %v", err)
	}
	if p := must[string](t)(c.PathOf(ctx, readme)); p != "Docs/readme.md" {
		t.Error(p)
	}
	if p := must[string](t)(c.PathOf(ctx, amqhora.RootID)); p != "" {
		t.Error(p)
	}

	check(t, c.Trash().Delete(ctx, docs))
	if _, err := c.NodeAt(ctx, "Docs/readme.md"); !errors.Is(err, amqhora.ErrNotFound) {
		t.Errorf("found a node in the trash: %v", err)
	}
	if !must[bool](t)(c.Trash().Contains(ctx, readme)) {
		t.Error("readme.md is not in the trash with its folder")
	}
	if n := must[[]amqhora.Node](t)(c.AllChildren(ctx, amqhora.RootID)); len(n) != 1 || !n[0].IsDeleted() {
		t.Errorf("AllChildren: %v", n)
	}
}

func TestNodeFields(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	n := must[amqhora.Node](t)(c.Node(ctx, must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "Docs"))))
	if n.CreatedAt.Location() != time.UTC || !n.IsFolder() || n.IsFile() || n.IsDeleted() || *n.Parent != amqhora.RootID {
		t.Fatalf("%+v", n)
	}
	if _, err := c.Node(ctx, amqhora.MustParseID("ffffffffffffffffffffffffffffffff")); !errors.Is(err, amqhora.ErrNotFound) {
		t.Fatalf("got %v", err)
	}
}

func TestErrors(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "Docs"))
	_, err := c.CreateFolder(ctx, amqhora.RootID, "Docs")
	var e *amqhora.Error
	if !errors.Is(err, amqhora.ErrNameTaken) || errors.Is(err, amqhora.ErrNotFound) || !errors.As(err, &e) {
		t.Fatalf("got %v", err)
	}
	// nodes by ID, never by name: a name may be sealed
	if e.Code != "NAME_TAKEN" || strings.Contains(err.Error(), "Docs") || !strings.Contains(err.Error(), amqhora.RootID.String()) {
		t.Fatalf("got %q", err.Error())
	}
}

func TestCanceledContextChangesNothing(t *testing.T) {
	c := newContainer(t)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := c.CreateFolder(ctx, amqhora.RootID, "Docs"); err == nil {
		t.Fatal("no error")
	}
	if n := must[[]amqhora.Node](t)(c.Children(context.Background(), amqhora.RootID)); len(n) != 0 {
		t.Fatalf("%v", n)
	}
	must[amqhora.ID](t)(c.CreateFolder(context.Background(), amqhora.RootID, "Docs")) // still usable
}

func TestConcurrentUse(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	var wg sync.WaitGroup
	for i := range 20 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			name := string(rune('a' + i))
			if _, err := c.CreateFolder(ctx, amqhora.RootID, name); err != nil {
				t.Error(err)
			}
		}()
	}
	wg.Wait()
	if n := must[[]amqhora.Node](t)(c.Children(ctx, amqhora.RootID)); len(n) != 20 {
		t.Fatalf("%d children", len(n))
	}
}

func TestInfo(t *testing.T) {
	ctx := context.Background()
	created := time.Date(2026, 12, 8, 10, 30, 0, 0, time.UTC)
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, amqhora.Memory, amqhoratest.WithClock(fixedClock(created)),
		amqhora.WithCreatedBy("ExampleApp 2.3.0"), amqhora.WithDocumentType("application/vnd.example.project")))
	defer c.Close()
	info := c.Info()
	want := amqhora.Info{
		ContainerID: info.ContainerID, FormatVersion: amqhora.FormatVersion, MinReaderVersion: amqhora.FormatVersion,
		CreatedAt: created, CreatedBy: "ExampleApp 2.3.0", DocumentType: "application/vnd.example.project",
		ChunkSize: amqhora.DefaultChunkSize,
	}
	if info != want {
		t.Fatalf("got %+v", info)
	}
	if info.ContainerID.Hex()[:12] != fmt.Sprintf("%012x", created.UnixMilli()) {
		t.Fatalf("container ID %s is not a UUIDv7 of the creation time", info.ContainerID)
	}

	plain := must[*amqhora.Container](t)(amqhora.Create(ctx, amqhora.Memory))
	defer plain.Close()
	if info := plain.Info(); info.DocumentType != "" || info.CreatedBy != "amqhora-go "+amqhora.PackageVersion {
		t.Fatalf("got %+v", info)
	}
	// the empty string is no media type, as in every library; leave the option out for none
	path := filepath.Join(t.TempDir(), "empty-type.amqhora")
	if _, err := amqhora.Create(ctx, path, amqhora.WithDocumentType("")); !errors.Is(err, amqhora.ErrInvalidArgument) {
		t.Fatalf("an empty document type: %v", err)
	}
	if _, err := os.Stat(path); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("a refused create left a file: %v", err)
	}
}

func TestProperties(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	check(t, c.Properties().Set(ctx, "title", "Quarterly report"))
	check(t, c.Properties().Set(ctx, "author", "Jane"))
	check(t, c.Properties().Set(ctx, "title", "Annual report"))
	if got := must[map[string]string](t)(c.Properties().All(ctx)); !reflect.DeepEqual(got, map[string]string{"author": "Jane", "title": "Annual report"}) {
		t.Fatalf("got %v", got)
	}
	if v, ok, err := c.Properties().Get(ctx, "title"); err != nil || !ok || v != "Annual report" {
		t.Fatalf("got %q %v %v", v, ok, err)
	}
	if _, ok, err := c.Properties().Get(ctx, "missing"); err != nil || ok {
		t.Fatalf("got %v %v", ok, err)
	}
	check(t, c.Properties().Remove(ctx, "author"))
	check(t, c.Properties().Remove(ctx, "missing"))
	if got := must[map[string]string](t)(c.Properties().All(ctx)); len(got) != 1 {
		t.Fatalf("got %v", got)
	}

	for _, kv := range [][2]string{{"", "x"}, {strings.Repeat("ä", 128), "x"}, {"k", strings.Repeat("x", 65537)}, {"k", "\xff"}, {"\xff", "x"}} {
		if err := c.Properties().Set(ctx, kv[0], kv[1]); !errors.Is(err, amqhora.ErrInvalidProperty) {
			t.Errorf("Properties().Set(%q, %d bytes): got %v", kv[0], len(kv[1]), err)
		}
	}
	check(t, c.Properties().Set(ctx, strings.Repeat("ä", 127), strings.Repeat("x", 65536)))
}

func TestValidName(t *testing.T) {
	for name, want := range map[string]bool{
		"Ünïcödé ✓":              true,
		strings.Repeat("ä", 127): true,
		strings.Repeat("ä", 128): false,
		"a/b":                    false,
		"tab\there":              false,
		"del\x7f":                false,
		"\xff":                   false, // not UTF-8
		"..":                     false,
		".":                      false,
		"...":                    true,
		"":                       false,
	} {
		if got := amqhora.ValidName(name); got != want {
			t.Errorf("ValidName(%q) = %v", name, got)
		}
	}
}

type fixedClock time.Time

func (c fixedClock) Now() time.Time { return time.Time(c) }

func TestMoveAsIsOneChange(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	a := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "A"))
	f := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "f.txt"))
	check(t, c.MoveAs(ctx, f, a, "g.txt"))
	n := must[amqhora.Node](t)(c.Node(ctx, f))
	if *n.Parent != a || n.Name != "g.txt" || n.ChangeCount != 1 {
		t.Fatalf("%+v", n)
	}
	// the same folder and name: nothing changes
	check(t, c.MoveAs(ctx, f, a, "g.txt"))
	if n := must[amqhora.Node](t)(c.Node(ctx, f)); n.ChangeCount != 1 {
		t.Fatalf("%+v", n)
	}
	if err := c.MoveAs(ctx, a, a, "B"); !errors.Is(err, amqhora.ErrCycle) {
		t.Fatalf("got %v", err)
	}
	if err := c.MoveAs(ctx, f, amqhora.RootID, "a/b"); !errors.Is(err, amqhora.ErrInvalidName) {
		t.Fatalf("got %v", err)
	}
}
