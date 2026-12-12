//go:build !linux && !darwin

package amqhora

import (
	"errors"
	"io"
	"io/fs"
	"os"
	"syscall"
)

// openListedIn opens the file at path that a folder import listed as listed;
// only its last component is checked (openListed).
func openListedIn(_ *listedFolder, path string, listed fs.FileInfo) (io.ReadCloser, error) {
	return openListed(path, listed)
}

// openListed opens the file at path that a folder import listed as listed.
// A symbolic link swapped in since (ELOOP) or another file (another device
// and inode) is content that changed: errEntryChanged.
func openListed(path string, listed fs.FileInfo) (io.ReadCloser, error) {
	f, err := openNoFollow(path)
	if errors.Is(err, syscall.ELOOP) {
		return nil, errEntryChanged
	}
	if err != nil {
		return nil, err
	}
	info, err := f.Stat()
	if err == nil && !(info.Mode().IsRegular() && os.SameFile(info, listed)) {
		err = errEntryChanged
	}
	if err != nil {
		f.Close()
		return nil, err
	}
	return f, nil
}
