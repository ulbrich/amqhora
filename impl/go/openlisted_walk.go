//go:build linux || darwin

package amqhora

import (
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"syscall"

	"golang.org/x/sys/unix"
)

// openListedIn opens the file at path, listed as listed in the folder
// folder, component by component from the root of the import: each folder
// without following a link and checked to be the folder listed (device and
// inode), then the file in the same way, which must be a regular file. A link
// or another folder or file swapped in anywhere on the way since the listing
// is content that changed: errEntryChanged.
func openListedIn(folder *listedFolder, path string, listed fs.FileInfo) (io.ReadCloser, error) {
	var chain []*listedFolder
	for f := folder; f != nil; f = f.parent {
		chain = append(chain, f)
	}
	const dirFlags = unix.O_RDONLY | unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_CLOEXEC
	fd := -1
	defer func() {
		if fd >= 0 {
			unix.Close(fd)
		}
	}()
	for i := len(chain) - 1; i >= 0; i-- {
		f := chain[i]
		var next int
		var err error
		if fd < 0 {
			next, err = unix.Open(f.path, dirFlags, 0)
		} else {
			next, err = unix.Openat(fd, filepath.Base(f.path), dirFlags, 0)
		}
		if err != nil {
			return nil, openError(f.path, err)
		}
		if fd >= 0 {
			unix.Close(fd)
		}
		fd = next
		var st unix.Stat_t
		if err := unix.Fstat(fd, &st); err != nil {
			return nil, &fs.PathError{Op: "fstat", Path: f.path, Err: err}
		}
		if st.Mode&unix.S_IFMT != unix.S_IFDIR || !sameListed(&st, f.info) {
			return nil, errEntryChanged
		}
	}
	ffd, err := unix.Openat(fd, filepath.Base(path), unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, openError(path, err)
	}
	file := os.NewFile(uintptr(ffd), path)
	info, err := file.Stat()
	if err == nil && !(info.Mode().IsRegular() && os.SameFile(info, listed)) {
		err = errEntryChanged
	}
	if err != nil {
		file.Close()
		return nil, err
	}
	return file, nil
}

// openError is errEntryChanged for a link (ELOOP) or a file (ENOTDIR) where a
// folder or file was listed, and an *fs.PathError otherwise.
func openError(path string, err error) error {
	if errors.Is(err, syscall.ELOOP) || errors.Is(err, syscall.ENOTDIR) {
		return errEntryChanged
	}
	return &fs.PathError{Op: "open", Path: path, Err: err}
}

// sameListed reports whether st is the file listed as info.
func sameListed(st *unix.Stat_t, info fs.FileInfo) bool {
	listed, ok := info.Sys().(*syscall.Stat_t)
	return ok && uint64(st.Dev) == uint64(listed.Dev) && uint64(st.Ino) == uint64(listed.Ino)
}
