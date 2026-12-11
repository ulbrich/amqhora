package amqhora_test

import (
	"bytes"
	"context"
	"errors"
	"path/filepath"
	"reflect"
	"testing"

	amqhora "github.com/ulbrich/amqhora/impl/go"
)

func TestBinaryContentInChunks(t *testing.T) {
	ctx := context.Background()
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, amqhora.Memory, amqhora.WithChunkSize(1000)))
	defer c.Close()
	data := make([]byte, 2500)
	for i := range data {
		data[i] = byte(i)
	}
	file := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "data.bin"))
	if got := must[[]byte](t)(c.Read(ctx, file)); len(got) != 0 {
		t.Fatalf("a new file has %d bytes", len(got))
	}
	v := must[amqhora.ID](t)(c.Write(ctx, file, data, "application/octet-stream"))
	if got := must[[]byte](t)(c.Read(ctx, file)); !bytes.Equal(got, data) {
		t.Fatal("content differs")
	}
	dump := must[amqhora.Dump](t)(c.Maintenance().Dump(ctx))
	want := []amqhora.DumpBlob{{Hash: must[amqhora.Version](t)(c.Version(ctx, v)).Hash, Size: 2500, Chunks: []int64{1000, 1000, 500}}}
	if !reflect.DeepEqual(dump.Blobs, want) {
		t.Fatalf("got %+v", dump.Blobs)
	}
}

func TestVersions(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	file := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	check(t, c.SetKeepCopies(ctx, file, amqhora.KeepAll))
	v1 := must[amqhora.ID](t)(c.Write(ctx, file, []byte("one"), "text/plain", amqhora.WithAuthor("Jane")))
	v2 := must[amqhora.ID](t)(c.Write(ctx, file, []byte("two"), "text/plain", amqhora.WithComment("")))
	check(t, c.SetHead(ctx, file, v1))
	v3 := must[amqhora.ID](t)(c.Write(ctx, file, []byte("branch"), "text/plain"))

	var strings []string
	for _, v := range must[[]amqhora.Version](t)(c.Versions(ctx, file)) {
		strings = append(strings, v.Label)
	}
	if !reflect.DeepEqual(strings, []string{"1", "2", "1.1.1"}) {
		t.Fatalf("got %v", strings)
	}
	if n := must[amqhora.Node](t)(c.Node(ctx, file)); *n.Head != v3 {
		t.Fatal("head is not the last write")
	}
	if got := must[[]byte](t)(c.ReadVersion(ctx, file, v2)); string(got) != "two" {
		t.Fatalf("got %q", got)
	}
	if v := must[amqhora.Version](t)(c.Version(ctx, v1)); v.CreatedBy != "Jane" || v.Parent != nil {
		t.Fatalf("got %+v", v)
	}
	v4 := must[amqhora.ID](t)(c.Revert(ctx, file, v2, amqhora.WithComment("Back to two")))
	if got := must[[]byte](t)(c.Read(ctx, file)); string(got) != "two" {
		t.Fatalf("got %q", got)
	}
	if v := must[amqhora.Version](t)(c.Version(ctx, v4)); *v.Parent != v3 || v.Comment != "Back to two" {
		t.Fatalf("got %+v", v)
	}
}

func TestKeepCopies(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	file := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	if n := must[amqhora.Node](t)(c.Node(ctx, file)); n.KeepCopies != 0 {
		t.Fatalf("a new file keeps %d copies", n.KeepCopies)
	}
	v1 := must[amqhora.ID](t)(c.Write(ctx, file, []byte("one"), "text/plain"))
	must[amqhora.ID](t)(c.Write(ctx, file, []byte("two"), "text/plain"))
	if _, err := c.Version(ctx, v1); !errors.Is(err, amqhora.ErrNotFound) {
		t.Fatalf("the first version was not pruned: %v", err)
	}
	check(t, c.SetKeepCopies(ctx, file, amqhora.KeepAll))
	if n := must[amqhora.Node](t)(c.Node(ctx, file)); n.KeepCopies != amqhora.KeepAll {
		t.Fatalf("got %d", n.KeepCopies)
	}
	var e *amqhora.Error
	if err := c.SetKeepCopies(ctx, file, -2); err == nil || errors.As(err, &e) {
		t.Fatalf("a negative count is a plain error, got %v", err)
	}
}

func TestVersionTrash(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	file := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	check(t, c.SetKeepCopies(ctx, file, amqhora.KeepAll))
	v1 := must[amqhora.ID](t)(c.Write(ctx, file, []byte("one"), "text/plain"))
	v2 := must[amqhora.ID](t)(c.Write(ctx, file, []byte("two"), "text/plain"))
	if err := c.Trash().DeleteVersion(ctx, file, v2); !errors.Is(err, amqhora.ErrIsHead) {
		t.Fatalf("got %v", err)
	}
	check(t, c.Trash().DeleteVersion(ctx, file, v1))
	if v := must[amqhora.Version](t)(c.Version(ctx, v1)); !v.IsDeleted() {
		t.Fatal("not in the trash")
	}
	// a version in the trash can still be read
	if got := must[[]byte](t)(c.ReadVersion(ctx, file, v1)); string(got) != "one" {
		t.Fatalf("got %q", got)
	}
	check(t, c.Trash().Empty(ctx))
	if v := must[amqhora.Version](t)(c.Version(ctx, v2)); v.Parent != nil {
		t.Fatal("the child of a hard-deleted version keeps its parent")
	}
	check(t, c.Maintenance().CollectGarbage(ctx))
	if blobs := must[amqhora.Dump](t)(c.Maintenance().Dump(ctx)).Blobs; len(blobs) != 1 {
		t.Fatalf("%d blobs left", len(blobs))
	}
}

func TestDamagedContent(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "x.amqhora")
	c := must[*amqhora.Container](t)(amqhora.Create(ctx, path))
	file := must[amqhora.ID](t)(c.CreateFile(ctx, amqhora.RootID, "a.txt"))
	must[amqhora.ID](t)(c.Write(ctx, file, []byte("hello"), "text/plain"))
	check(t, c.Close())
	rawSQL(t, path, "UPDATE blob_chunks SET data = CAST('jello' AS BLOB)")
	c = must[*amqhora.Container](t)(amqhora.Open(ctx, path))
	defer c.Close()
	if _, err := c.Read(ctx, file); !errors.Is(err, amqhora.ErrCorrupt) {
		t.Fatalf("got %v", err)
	}
}

func TestContentNeedsAFile(t *testing.T) {
	ctx := context.Background()
	c := newContainer(t)
	folder := must[amqhora.ID](t)(c.CreateFolder(ctx, amqhora.RootID, "F"))
	if _, err := c.Read(ctx, folder); !errors.Is(err, amqhora.ErrNotAFile) {
		t.Fatalf("got %v", err)
	}
}

func TestChunkSizeRange(t *testing.T) {
	for _, n := range []int{0, amqhora.MaxChunkSize + 1} {
		if _, err := amqhora.Create(context.Background(), amqhora.Memory, amqhora.WithChunkSize(n)); err == nil {
			t.Errorf("chunk size %d accepted", n)
		}
	}
}

func TestValidMediaType(t *testing.T) {
	for s, want := range map[string]bool{
		"text/plain": true, "text/plain; charset=utf-8": true, "application/vnd.example+json": true,
		"": false, "text": false, "text/": false, "text/pl ain": false, "text/plain; ä=1": false, "a/b/c": false,
	} {
		if amqhora.ValidMediaType(s) != want {
			t.Errorf("ValidMediaType(%q) != %v", s, want)
		}
	}
}
