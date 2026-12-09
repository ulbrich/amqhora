//go:build unix

package amqhora

import (
	"os"
	"time"

	"golang.org/x/sys/unix"
)

// setModTime sets the modification time of a file to t, from its seconds and
// nanoseconds: os.Chtimes goes through UnixNano, which overflows outside the
// years 1678 to 2262, and leaves the zero time (year 1) unset. The access
// time is left as it is.
func setModTime(path string, t time.Time) error {
	modified, err := unix.TimeToTimespec(t)
	if err != nil {
		return &os.PathError{Op: "chtimes", Path: path, Err: err}
	}
	var st unix.Stat_t
	if err := unix.Lstat(path, &st); err != nil {
		return &os.PathError{Op: "chtimes", Path: path, Err: err}
	}
	times := []unix.Timespec{st.Atim, modified}
	if err := unix.UtimesNanoAt(unix.AT_FDCWD, path, times, unix.AT_SYMLINK_NOFOLLOW); err != nil {
		return &os.PathError{Op: "chtimes", Path: path, Err: err}
	}
	return nil
}
