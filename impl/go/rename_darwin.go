//go:build darwin

package amqhora

import "golang.org/x/sys/unix"

// renameNoReplace renames from to to unless to exists (EEXIST); ENOTSUP or
// EINVAL if the file system cannot.
func renameNoReplace(from, to string) error {
	return unix.RenamexNp(from, to, unix.RENAME_EXCL)
}
