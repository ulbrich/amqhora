//go:build !unix

package amqhora

import (
	"os"
	"time"
)

// setModTime sets the modification time of a file to t. Other systems hold
// file times in a narrower range than Unix ones; os.Chtimes covers the
// years 1678 to 2262 there, and a time outside is set to the nearest end.
func setModTime(path string, t time.Time) error {
	return os.Chtimes(path, time.Time{}, clampToUnixNano(t))
}
