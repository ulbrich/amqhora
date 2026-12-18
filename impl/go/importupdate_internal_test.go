package amqhora

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

// importUpdateFixture is a container with a password and a file a.txt whose
// current version is sealed, and a folder to import that holds a new a.txt
// and a new b.txt.
func importUpdateFixture(t *testing.T) (c *Container, file ID, dir string) {
	t.Helper()
	ctx := context.Background()
	c = get[*Container](t)(Create(ctx, Memory, withArgon2(8, 1)))
	t.Cleanup(func() { c.Close() })
	get[ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	file = get[ID](t)(c.CreateFile(ctx, RootID, "a.txt", WithContent(Bytes([]byte("old"))),
		WithSealing(SealingSealed)))
	dir = t.TempDir()
	ok(t, os.WriteFile(filepath.Join(dir, "a.txt"), []byte("new"), 0o600))
	ok(t, os.WriteFile(filepath.Join(dir, "b.txt"), []byte("b"), 0o600))
	return c, file, dir
}

// An update like the current version decides in the write transaction
// whether the version is sealed. Content read while the container was
// locked has no keyed hash: if the container is unlocked before the
// transaction, a sealed current version fails with ErrLocked, as for a data
// key that changed, and nothing changes.
func TestImportUpdateUnlockedWhileReading(t *testing.T) {
	ctx := context.Background()
	c, _, dir := importUpdateFixture(t)
	before := get[any](t)(c.dumpView(ctx)) // unlocked, as after the import
	c.Encryption().Lock()
	unlocked := false
	beforeImportRead = func() {
		if !unlocked {
			unlocked = true
			ok(t, c.Encryption().Unlock(ctx, "pw"))
		}
	}
	defer func() { beforeImportRead = nil }()
	if _, err := c.Import(ctx, dir, ArchiveFolder, RootID, ImportUpdatingExisting()); !errors.Is(err, ErrLocked) {
		t.Fatalf("got %v, want ErrLocked", err)
	}
	if !unlocked {
		t.Fatal("the hook did not run")
	}
	if after := get[any](t)(c.dumpView(ctx)); !reflect.DeepEqual(after, before) {
		t.Fatal("the failed import left changes")
	}
}

// Content read for both forms is hashed with the data key of the time it was
// read: a rekey meanwhile fails the update of sealed content with ErrLocked.
func TestImportUpdateRekeyedWhileReading(t *testing.T) {
	ctx := context.Background()
	c, _, dir := importUpdateFixture(t)
	rekeyed := false
	beforeImportRead = func() {
		if !rekeyed {
			rekeyed = true
			get[ID](t)(c.Encryption().RekeyWithPassword(ctx, "pw2", ""))
		}
	}
	defer func() { beforeImportRead = nil }()
	before := get[any](t)(c.dumpView(ctx))
	if _, err := c.Import(ctx, dir, ArchiveFolder, RootID, ImportUpdatingExisting()); !errors.Is(err, ErrLocked) {
		t.Fatalf("got %v, want ErrLocked", err)
	}
	if after := get[any](t)(c.dumpView(ctx)); reflect.DeepEqual(after, before) {
		t.Fatal("the rekey did not happen")
	}
}

// One import writes a sealed version over sealed content and a plain one for
// a new file, from content read once for both forms: each is stored with the
// hash of its form, so the content reads back and the check passes.
func TestImportUpdateBothForms(t *testing.T) {
	ctx := context.Background()
	c, file, dir := importUpdateFixture(t)
	if n, err := c.Import(ctx, dir, ArchiveFolder, RootID, ImportUpdatingExisting(),
		ImportWithComment("sync"), ImportWithAuthor("me")); err != nil || n != 2 {
		t.Fatalf("%d, %v", n, err)
	}
	current := func(file ID) Version {
		n := get[Node](t)(c.Node(ctx, file))
		return get[Version](t)(c.Version(ctx, *n.Head))
	}
	if a := current(file); !a.Sealed || a.Comment != "sync" || a.CreatedBy != "me" || a.MediaType != octetStream {
		t.Fatalf("the update is %+v", a)
	}
	if got := get[[]byte](t)(c.Read(ctx, file)); string(got) != "new" {
		t.Fatalf("read %q", got)
	}
	b := get[Node](t)(c.NodeAt(ctx, "/b.txt"))
	if v := current(b.ID); v.Sealed || v.Comment != "sync" {
		t.Fatalf("the new file's version is %+v", v)
	}
	if got := get[[]byte](t)(c.Read(ctx, b.ID)); string(got) != "b" {
		t.Fatalf("read %q", got)
	}
	if problems := get[[]Problem](t)(c.Maintenance().Check(ctx, true)); len(problems) != 0 {
		t.Fatalf("check found %v", problems)
	}
}
