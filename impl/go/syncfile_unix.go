//go:build unix

package amqhora

import (
	"os"

	"golang.org/x/sys/unix"
)

// syncFile writes an exported file's data to the device with a plain fsync.
// On macOS (*os.File).Sync also empties the drive's cache (F_FULLFSYNC),
// about 4 ms a file, also with WithFullSync: an export is a copy, and a power
// failure costs at most the copy, never the container's data.
func syncFile(f *os.File) error {
	raw, err := f.SyscallConn()
	if err != nil {
		return err
	}
	var syncErr error
	if err := raw.Control(func(fd uintptr) {
		for {
			if syncErr = unix.Fsync(int(fd)); syncErr != unix.EINTR {
				return
			}
		}
	}); err != nil {
		return err
	}
	if syncErr != nil {
		return &os.PathError{Op: "fsync", Path: f.Name(), Err: syncErr}
	}
	return nil
}
