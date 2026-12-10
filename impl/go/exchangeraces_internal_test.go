package amqhora

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"testing"
)

// A folder export does not replace a folder made at its target after the
// check that the target does not exist.
func TestFolderExportDoesNotReplaceAFolderMadeMeanwhile(t *testing.T) {
	dir := t.TempDir()
	from, to := filepath.Join(dir, "built"), filepath.Join(dir, "target")
	ok(t, os.Mkdir(from, 0o777))
	ok(t, os.WriteFile(filepath.Join(from, "a"), []byte("a"), 0o666))
	ok(t, os.Mkdir(to, 0o777)) // made after the check
	if err := renameNew(from, to); !errors.Is(err, fs.ErrExist) {
		t.Fatalf("got %v", err)
	}
	if entries, err := os.ReadDir(to); err != nil || len(entries) != 0 {
		t.Fatalf("the folder made meanwhile was replaced: %v %v", entries, err)
	}
	ok(t, os.Remove(to))
	ok(t, renameNew(from, to))
	if got := get[[]byte](t)(os.ReadFile(filepath.Join(to, "a"))); string(got) != "a" {
		t.Fatalf("got %q", got)
	}
}

// A folder import opens the files it listed: a symbolic link or another file
// swapped in after the listing is content that changed (ErrDamagedArchive).
func TestFolderImportRefusesAFileSwappedAfterTheListing(t *testing.T) {
	dir := t.TempDir()
	root := filepath.Join(dir, "in")
	ok(t, os.Mkdir(root, 0o777))
	secret := filepath.Join(dir, "secret")
	ok(t, os.WriteFile(secret, []byte("secret"), 0o666))
	for _, swap := range []struct {
		what string
		do   func(path string) error
	}{
		{"link", func(path string) error {
			if err := os.Remove(path); err != nil {
				return err
			}
			return os.Symlink(secret, path)
		}},
		{"other file", func(path string) error {
			other := path + ".new"
			if err := os.WriteFile(other, []byte("other"), 0o666); err != nil {
				return err
			}
			return os.Rename(other, path)
		}},
	} {
		path := filepath.Join(root, "f")
		ok(t, os.WriteFile(path, []byte("plain"), 0o666))
		items := get[[]importItem](t)(folderSource(root))
		if len(items) != 1 || items[0].open == nil {
			t.Fatalf("listed %v", items)
		}
		// the listed file opens
		r := get[ioReadCloser](t)(items[0].open())
		ok(t, r.Close())
		ok(t, swap.do(path))
		if _, err := items[0].open(); !errors.Is(err, ErrDamagedArchive) {
			t.Errorf("%s: got %v", swap.what, err)
		}
		ok(t, os.Remove(path))
	}
}

type ioReadCloser = interface {
	Read([]byte) (int, error)
	Close() error
}
