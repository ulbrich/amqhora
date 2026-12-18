//go:build unix

package amqhora

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// setModTime reports what the file system refuses as an *os.PathError for
// the path: a file that does not exist, and one whose time this user may
// not set.
func TestSetModTimeErrors(t *testing.T) {
	missing := filepath.Join(t.TempDir(), "missing")
	var pathErr *os.PathError
	if err := setModTime(missing, time.Now()); !errors.As(err, &pathErr) || pathErr.Path != missing ||
		!errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("missing file: %v", err)
	}
	if os.Geteuid() == 0 {
		t.Skip("root may set the time of any file")
	}
	const other = "/etc/passwd" // root's on every unix
	if err := setModTime(other, time.Now()); !errors.As(err, &pathErr) || pathErr.Path != other ||
		!errors.Is(err, fs.ErrPermission) {
		t.Fatalf("another user's file: %v", err)
	}
}
