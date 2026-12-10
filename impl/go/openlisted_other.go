//go:build !linux && !darwin

package amqhora

import (
	"io"
	"io/fs"
)

// openListedIn opens the file at path that a folder import listed as listed;
// only its last component is checked (openListed).
func openListedIn(_ *listedFolder, path string, listed fs.FileInfo) (io.ReadCloser, error) {
	return openListed(path, listed)
}
