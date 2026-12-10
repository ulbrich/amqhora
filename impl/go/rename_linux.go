//go:build linux

package amqhora

import "golang.org/x/sys/unix"

// renameNoReplace renames from to to unless to exists (EEXIST); ENOSYS or
// EINVAL if the kernel or the file system cannot.
func renameNoReplace(from, to string) error {
	return unix.Renameat2(unix.AT_FDCWD, from, unix.AT_FDCWD, to, unix.RENAME_NOREPLACE)
}
