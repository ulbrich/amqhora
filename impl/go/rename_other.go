//go:build !linux && !darwin

package amqhora

import "errors"

// renameNoReplace is not available here.
func renameNoReplace(from, to string) error { return errors.ErrUnsupported }
