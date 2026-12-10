package amqhora

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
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

// A folder import opens each file component by component from the folder it
// listed: a folder on the way swapped for a symbolic link or for another
// folder after the listing is content that changed (ErrDamagedArchive), even
// when the file at the end is the one listed.
func TestFolderImportRefusesAFolderSwappedAfterTheListing(t *testing.T) {
	if runtime.GOOS != "linux" && runtime.GOOS != "darwin" {
		t.Skip("checks every component on Linux and macOS only")
	}
	for _, swap := range []string{"link to the moved folder", "link elsewhere", "other folder"} {
		dir := t.TempDir()
		root := filepath.Join(dir, "in")
		middle := filepath.Join(root, "a", "b")
		ok(t, os.MkdirAll(middle, 0o777))
		ok(t, os.WriteFile(filepath.Join(middle, "f"), []byte("plain"), 0o666))
		outside := filepath.Join(dir, "outside", "b")
		ok(t, os.MkdirAll(outside, 0o777))
		ok(t, os.WriteFile(filepath.Join(outside, "f"), []byte("secret"), 0o666))
		items := get[[]importItem](t)(folderSource(root))
		var file *importItem
		for i := range items {
			if items[i].path == "a/b/f" {
				file = &items[i]
			}
		}
		if file == nil {
			t.Fatalf("listed %v", items)
		}
		r := get[ioReadCloser](t)(file.open())
		ok(t, r.Close())
		a := filepath.Join(root, "a")
		moved := filepath.Join(dir, "moved")
		ok(t, os.Rename(a, moved))
		switch swap {
		case "link to the moved folder": // the same file at the end
			ok(t, os.Symlink(moved, a))
		case "link elsewhere":
			ok(t, os.Symlink(filepath.Join(dir, "outside"), a))
		case "other folder":
			ok(t, os.Rename(filepath.Join(dir, "outside"), a))
		}
		if r, err := file.open(); !errors.Is(err, ErrDamagedArchive) {
			if err == nil {
				r.Close()
			}
			t.Errorf("%s: got %v", swap, err)
		}
	}
}
