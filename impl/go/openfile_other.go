//go:build !unix

package amqhora

import "os"

// openNoFollow opens a file for reading; without O_NOFOLLOW, the caller's
// check that it is the file it listed catches a link swapped in.
func openNoFollow(path string) (*os.File, error) { return os.Open(path) }
