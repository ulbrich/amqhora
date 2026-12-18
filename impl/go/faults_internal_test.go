package amqhora

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// A failed operation changes nothing (CLAUDE.md, "Rules every implementation
// keeps"), whichever of its statements fails: each operation below runs
// once per statement, with that statement failing, and must then report an
// error, leave the container as it was and succeed when it runs again. This
// reaches the error paths a well-formed container gives no other way to.

// faultFixture is a container with content of every kind, fresh for each
// run of an operation.
type faultFixture struct {
	c                          *Container
	dir                        string
	docs, a, b, sealed, gone   ID
	v1, v2                     ID // versions of a: the first and the current one
	key                        ed25519.PrivateKey
	rawKeyID                   ID // a second key's wrapping
	versionSig, containerSig   ID
	zipPath, sqlarPath, folder string // archives to import, of a and b again and a new c
}

var faultSeed = bytes.Repeat([]byte{7}, ed25519.SeedSize)

func newFaultFixture(t *testing.T, dir string) *faultFixture {
	t.Helper()
	ctx := context.Background()
	f := &faultFixture{dir: dir, key: ed25519.NewKeyFromSeed(faultSeed)}
	c := get[*Container](t)(Create(ctx, Memory, withArgon2(8, 1), WithChunkSize(4)))
	f.c = c
	get[ID](t)(c.Encryption().AddPassword(ctx, "pw", "main"))
	f.rawKeyID = get[ID](t)(c.Encryption().AddKey(ctx, bytes.Repeat([]byte{3}, 32), "second"))
	f.docs = get[ID](t)(c.CreateFolder(ctx, RootID, "Docs"))
	f.a = get[ID](t)(c.CreateFile(ctx, f.docs, "a.txt"))
	f.v1 = get[ID](t)(c.Write(ctx, f.a, Bytes([]byte("first version")), WithMediaType("text/plain")))
	f.v2 = get[ID](t)(c.Write(ctx, f.a, Bytes([]byte("second version, longer")), WithComment("c"),
		WithAuthor("me")))
	f.b = get[ID](t)(c.CreateFile(ctx, RootID, "b.txt", WithContent(Bytes([]byte("bee")))))
	f.sealed = get[ID](t)(c.CreateFile(ctx, f.docs, "secret.txt", WithSealedName(),
		WithContent(Bytes([]byte("sealed content"))), WithSealing(SealingSealed)))
	f.gone = get[ID](t)(c.CreateFile(ctx, RootID, "gone.txt", WithContent(Bytes([]byte("gone")))))
	ok(t, c.Trash().Delete(ctx, f.gone))
	ok(t, c.Previews().Set(ctx, f.b, tinyPNG, 64))
	ok(t, c.NodeProperties().Set(ctx, f.b, "color", "blue"))
	ok(t, c.Properties().Set(ctx, "title", "faults"))
	f.versionSig = get[ID](t)(c.Signatures().SignVersion(ctx, f.a, f.v2, f.key, "me"))
	f.containerSig = get[ID](t)(c.Signatures().SignContainer(ctx, f.key, "me"))

	f.folder = filepath.Join(dir, "in")
	ok(t, os.MkdirAll(filepath.Join(f.folder, "Docs"), 0o700))
	ok(t, os.WriteFile(filepath.Join(f.folder, "Docs", "a.txt"), []byte("imported a"), 0o600))
	ok(t, os.WriteFile(filepath.Join(f.folder, "b.txt"), []byte("imported b"), 0o600))
	ok(t, os.WriteFile(filepath.Join(f.folder, "c.txt"), []byte("imported c"), 0o600))
	src := get[*Container](t)(Create(ctx, Memory, WithChunkSize(4)))
	defer src.Close()
	get[int](t)(src.Import(ctx, f.folder, ArchiveFolder, RootID))
	f.zipPath = filepath.Join(dir, "in.zip")
	get[int](t)(src.Export(ctx, f.zipPath, ArchiveZIP, RootID))
	f.sqlarPath = filepath.Join(dir, "in.sqlar")
	get[int](t)(src.Export(ctx, f.sqlarPath, ArchiveSQLar, RootID))
	return f
}

// tinyPNG is a preview image: the PNG signature and a few bytes.
var tinyPNG = append([]byte{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A}, "IHDR"...)

// errOf drops the value of a call that returns one.
func errOf[T any](_ T, err error) error { return err }

func errOf2[T, U any](_ T, _ U, err error) error { return err }

type faultOp = func(ctx context.Context, f *faultFixture, out string) error

// faultOps are the operations the test fails statement by statement, each
// a single call. Each gets a path that does not exist yet, for what it
// writes outside the container.
var faultOps = []struct {
	name string
	op   faultOp
}{
	{"CreateFolder", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.CreateFolder(ctx, f.docs, "New", WithSealedName()))
	}},
	{"CreateFile", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.CreateFile(ctx, f.docs, "new.txt"))
	}},
	{"CreateFile with content", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.CreateFile(ctx, f.docs, "new.txt", WithContent(Bytes([]byte("new content"))),
			WithSealing(SealingSealed), WithComment("x")))
	}},
	{"CreateFile streamed", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.CreateFile(ctx, f.docs, "new.txt", WithContent(Stream(strings.NewReader("streamed")))))
	}},
	{"Write with a transaction", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Write(ctx, f.a, Bytes([]byte("third")), WithTransaction(func(tx *WriteTx) error {
			return tx.SetKeepCopies(ctx, f.a, 1)
		})))
	}},
	{"Write streamed, sealed, with previews", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Write(ctx, f.b, Stream(strings.NewReader("sealed now")), WithSealing(SealingSealed)))
	}},
	{"SetHead", func(ctx context.Context, f *faultFixture, _ string) error { return f.c.SetHead(ctx, f.a, f.v1) }},
	{"Revert", func(ctx context.Context, f *faultFixture, _ string) error { return errOf(f.c.Revert(ctx, f.a, f.v1)) }},
	{"Rename", func(ctx context.Context, f *faultFixture, _ string) error {
		return f.c.Rename(ctx, f.sealed, "renamed.txt")
	}},
	{"Move", func(ctx context.Context, f *faultFixture, _ string) error { return f.c.Move(ctx, f.b, f.docs) }},
	{"MoveAs", func(ctx context.Context, f *faultFixture, _ string) error {
		return f.c.MoveAs(ctx, f.a, RootID, "moved.txt")
	}},
	{"CopyAs", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.CopyAs(ctx, f.docs, RootID, "Copy"))
	}},
	{"SetWritable", func(ctx context.Context, f *faultFixture, _ string) error { return f.c.SetWritable(ctx, f.a, false) }},
	{"SetDeletable", func(ctx context.Context, f *faultFixture, _ string) error {
		return f.c.SetDeletable(ctx, f.b, false)
	}},
	{"SetKeepCopies", func(ctx context.Context, f *faultFixture, _ string) error { return f.c.SetKeepCopies(ctx, f.a, 1) }},
	{"Trash Delete", func(ctx context.Context, f *faultFixture, _ string) error { return f.c.Trash().Delete(ctx, f.docs) }},
	{"Trash RestoreAs", func(ctx context.Context, f *faultFixture, _ string) error {
		return f.c.Trash().RestoreAs(ctx, f.gone, "back.txt")
	}},
	{"Trash DeleteVersion", func(ctx context.Context, f *faultFixture, _ string) error {
		return f.c.Trash().DeleteVersion(ctx, f.a, f.v1)
	}},
	{"Trash Purge", func(ctx context.Context, f *faultFixture, _ string) error { return f.c.Trash().Purge(ctx, f.gone) }},
	{"Trash Empty", func(ctx context.Context, f *faultFixture, _ string) error { return f.c.Trash().Empty(ctx) }},
	{"CollectGarbage", func(ctx context.Context, f *faultFixture, _ string) error {
		return f.c.Maintenance().CollectGarbage(ctx)
	}},
	{"NodeProperties Set", func(ctx context.Context, f *faultFixture, _ string) error {
		return f.c.NodeProperties().Set(ctx, f.a, "k", "v")
	}},
	{"NodeProperties Remove", func(ctx context.Context, f *faultFixture, _ string) error {
		return f.c.NodeProperties().Remove(ctx, f.b, "color")
	}},
	{"Properties Set", func(ctx context.Context, f *faultFixture, _ string) error {
		return f.c.Properties().Set(ctx, "k", "v")
	}},
	{"Properties Remove", func(ctx context.Context, f *faultFixture, _ string) error {
		return f.c.Properties().Remove(ctx, "title")
	}},
	{"Previews Set", func(ctx context.Context, f *faultFixture, _ string) error {
		return f.c.Previews().Set(ctx, f.sealed, tinyPNG, 32)
	}},
	{"Previews UseAsContainer", func(ctx context.Context, f *faultFixture, _ string) error {
		return f.c.Previews().UseAsContainer(ctx, f.b)
	}},
	{"Previews SetContainer", func(ctx context.Context, f *faultFixture, _ string) error {
		return f.c.Previews().SetContainer(ctx, tinyPNG, 16)
	}},
	{"Previews Remove", func(ctx context.Context, f *faultFixture, _ string) error { return f.c.Previews().Remove(ctx, f.b) }},
	{"Seal", func(ctx context.Context, f *faultFixture, _ string) error { return f.c.Encryption().Seal(ctx, f.b) }},
	{"AddKey", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Encryption().AddKey(ctx, bytes.Repeat([]byte{1}, 32), "raw"))
	}},
	{"RemoveKey", func(ctx context.Context, f *faultFixture, _ string) error {
		return f.c.Encryption().RemoveKey(ctx, f.rawKeyID)
	}},
	{"RekeyWithKey", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Encryption().RekeyWithKey(ctx, bytes.Repeat([]byte{2}, 32), "new"))
	}},
	{"Unlock", func(ctx context.Context, f *faultFixture, _ string) error {
		f.c.Encryption().Lock()
		return f.c.Encryption().Unlock(ctx, "pw")
	}},
	{"SignVersion", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Signatures().SignVersion(ctx, f.a, f.v1, f.key, "me"))
	}},
	{"SignContainer", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Signatures().SignContainer(ctx, f.key, "me"))
	}},
	{"Verify a version's signature", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Signatures().Verify(ctx, f.versionSig))
	}},
	{"Verify the container's signature", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Signatures().Verify(ctx, f.containerSig))
	}},
	{"Search Query", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Search().Query(ctx, "secret OR a", 10))
	}},
	{"Search Refresh", func(ctx context.Context, f *faultFixture, _ string) error { return f.c.Search().Refresh(ctx) }},
	{"Search Drop", func(ctx context.Context, f *faultFixture, _ string) error { return f.c.Search().Drop(ctx) }},
	{"Check", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Maintenance().Check(ctx, true))
	}},
	{"Repair", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Maintenance().Repair(ctx, true))
	}},
	{"Compact", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Maintenance().Compact(ctx))
	}},
	{"NodeAt", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.NodeAt(ctx, "/Docs/secret.txt"))
	}},
	{"PathOf", func(ctx context.Context, f *faultFixture, _ string) error { return errOf(f.c.PathOf(ctx, f.sealed)) }},
	{"AllChildren", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.AllChildren(ctx, RootID))
	}},
	{"Versions", func(ctx context.Context, f *faultFixture, _ string) error { return errOf(f.c.Versions(ctx, f.a)) }},
	{"ReadVersion", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.ReadVersion(ctx, f.a, f.v1))
	}},
	{"Read sealed", func(ctx context.Context, f *faultFixture, _ string) error { return errOf(f.c.Read(ctx, f.sealed)) }},
	{"Trash Contains", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Trash().Contains(ctx, f.gone))
	}},
	{"Role", func(ctx context.Context, f *faultFixture, _ string) error { return errOf2(f.c.Role(ctx, f.b)) }},
	{"Previews All", func(ctx context.Context, f *faultFixture, _ string) error { return errOf(f.c.Previews().All(ctx, f.b)) }},
	{"Previews Get", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf2(f.c.Previews().Get(ctx, f.b, 1))
	}},
	{"NodeProperties All", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.NodeProperties().All(ctx, f.b))
	}},
	{"Properties All", func(ctx context.Context, f *faultFixture, _ string) error { return errOf(f.c.Properties().All(ctx)) }},
	{"Keys", func(ctx context.Context, f *faultFixture, _ string) error { return errOf(f.c.Encryption().Keys(ctx)) }},
	{"Signatures All", func(ctx context.Context, f *faultFixture, _ string) error { return errOf(f.c.Signatures().All(ctx)) }},
	{"Signatures OfVersion", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Signatures().OfVersion(ctx, f.v2))
	}},
	{"Extensions All", func(ctx context.Context, f *faultFixture, _ string) error { return errOf(f.c.Extensions().All(ctx)) }},
	{"RawDump", func(ctx context.Context, f *faultFixture, _ string) error { return errOf(f.c.RawDump(ctx)) }},
	{"the canonical dump", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.dumpView(ctx))
	}},
	{"Export ZIP", func(ctx context.Context, f *faultFixture, out string) error {
		return errOf(f.c.Export(ctx, out, ArchiveZIP, RootID))
	}},
	{"Export SQLite Archive", func(ctx context.Context, f *faultFixture, out string) error {
		return errOf(f.c.Export(ctx, out, ArchiveSQLar, RootID))
	}},
	{"Export folder", func(ctx context.Context, f *faultFixture, out string) error {
		return errOf(f.c.Export(ctx, out, ArchiveFolder, f.docs))
	}},
	{"CleanCopy", func(ctx context.Context, f *faultFixture, out string) error {
		return f.c.Maintenance().CleanCopy(ctx, out, true)
	}},
	{"Import folder, updating, sealed content", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Import(ctx, f.folder, ArchiveFolder, RootID, ImportUpdatingExisting(),
			ImportWithSealing(SealingSealed)))
	}},
	{"Import ZIP, updating", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Import(ctx, f.zipPath, ArchiveZIP, RootID, ImportUpdatingExisting()))
	}},
	{"Import SQLite Archive, sealed", func(ctx context.Context, f *faultFixture, _ string) error {
		return errOf(f.c.Import(ctx, f.sqlarPath, ArchiveSQLar, f.docs, ImportSealed()))
	}},
}

func TestEveryFailingStatementChangesNothing(t *testing.T) {
	if testing.Short() {
		t.Skip("runs every operation once per statement")
	}
	ctx := context.Background()
	defer func() { statementFault = nil }()
	for _, o := range faultOps {
		t.Run(o.name, func(t *testing.T) {
			dir := t.TempDir()
			tolerated := 0
			for at := 1; ; at++ {
				f := newFaultFixture(t, filepath.Join(dir, fmt.Sprint(at)))
				before := get[any](t)(f.c.dumpView(ctx))
				failedAt := failAt(at)
				out := filepath.Join(f.dir, "out")
				err := o.op(ctx, f, out)
				statementFault = nil
				failed := *failedAt
				if failed == "" {
					ok(t, err)
					f.c.Close()
					if tolerated == at-1 {
						t.Fatal("no failing statement made the operation fail")
					}
					break
				}
				if err == nil {
					// a statement whose failure does not matter, such as
					// dropping a staging table after the commit
					tolerated++
					f.c.Close()
					continue
				}
				if !f.c.Encryption().IsUnlocked() { // Unlock locks first
					ok(t, f.c.Encryption().Unlock(ctx, "pw"))
				}
				if after := get[any](t)(f.c.dumpView(ctx)); !reflect.DeepEqual(after, before) {
					t.Errorf("statement %d failed (%s): %v, and the container changed", at, failed, err)
				}
				if _, statErr := os.Lstat(out); !os.IsNotExist(statErr) {
					t.Errorf("statement %d failed (%s): %v, and %s was left behind", at, failed, err, out)
				}
				if err := o.op(ctx, f, out); err != nil {
					t.Errorf("statement %d failed (%s), and the operation fails again: %v", at, failed, err)
				}
				f.c.Close()
			}
		})
	}
}

// failAt makes the statement at (counted from 1, ROLLBACK aside) fail and
// reports the query it failed, if any; the caller resets statementFault.
func failAt(at int) (failed *string) {
	n := 0
	failed = new(string)
	statementFault = func(query string) bool {
		if strings.HasPrefix(query, "ROLLBACK") {
			return false
		}
		n++
		if n == at {
			*failed = query
			return true
		}
		return false
	}
	return failed
}

// Create and Open fail at each of their statements in turn with an error:
// a failed Create leaves no file, and a failed Open leaves a container that
// opens and reads as before.
func TestCreateAndOpenFailAtEveryStatement(t *testing.T) {
	if testing.Short() {
		t.Skip("creates and opens once per statement")
	}
	ctx := context.Background()
	defer func() { statementFault = nil }()
	dir := t.TempDir()
	path := filepath.Join(dir, "c.amqhora")
	c := get[*Container](t)(Create(ctx, path, withArgon2(8, 1)))
	get[ID](t)(c.Encryption().AddPassword(ctx, "pw", ""))
	get[ID](t)(c.CreateFile(ctx, RootID, "a.txt", WithContent(Bytes([]byte("a")))))
	want := get[any](t)(c.dumpView(ctx))
	ok(t, c.Close())

	for _, step := range []struct {
		name string
		run  func(at int) (*Container, error)
	}{
		{"Create", func(at int) (*Container, error) {
			return Create(ctx, filepath.Join(dir, fmt.Sprintf("new-%d.amqhora", at)), withArgon2(8, 1))
		}},
		{"Open", func(int) (*Container, error) { return Open(ctx, path, withArgon2(8, 1)) }},
		{"Open read-only", func(int) (*Container, error) { return Open(ctx, path, ReadOnly()) }},
	} {
		t.Run(step.name, func(t *testing.T) {
			for at := 1; ; at++ {
				failed := failAt(at)
				c, err := step.run(at)
				statementFault = nil
				if err == nil {
					ok(t, c.Close())
					if *failed == "" {
						if at == 1 {
							t.Fatal("no statement ran")
						}
						break
					}
					continue // a statement whose failure does not matter
				}
				if step.name == "Create" {
					if _, statErr := os.Lstat(filepath.Join(dir, fmt.Sprintf("new-%d.amqhora", at))); !os.IsNotExist(statErr) {
						t.Errorf("statement %d failed (%s): %v, and the file was left", at, *failed, err)
					}
					continue
				}
				c = get[*Container](t)(Open(ctx, path, withArgon2(8, 1)))
				ok(t, c.Encryption().Unlock(ctx, "pw"))
				if got := get[any](t)(c.dumpView(ctx)); !reflect.DeepEqual(got, want) {
					t.Errorf("statement %d failed (%s): %v, and the container changed", at, *failed, err)
				}
				ok(t, c.Close())
			}
		})
	}
}
