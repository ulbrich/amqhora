//go:build !unix

package amqhora

import "os"

// syncFile writes a file's data to the device.
func syncFile(f *os.File) error { return f.Sync() }
