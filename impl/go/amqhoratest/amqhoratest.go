// Package amqhoratest holds what tests and benchmarks need beyond the API of
// package amqhora: a fixed clock, ID source, random source and Argon2id cost,
// so that the same steps give the same bytes on every run and in every
// language, and the canonical dump of a container's state that the
// conformance tests compare. Apps do not need it.
//
//	c, err := amqhora.Create(ctx, path,
//		amqhoratest.WithClock(clock), amqhoratest.WithArgon2(8, 1))
package amqhoratest

import (
	"context"
	"io"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/internal/dump"
	"github.com/ulbrich/amqhora/impl/go/internal/hooks"
)

// WithClock sets the clock (default: amqhora.SystemClock).
func WithClock(c amqhora.Clock) amqhora.Option {
	return hooks.WithClock(c).(amqhora.Option)
}

// WithIDSource sets the source of new IDs (default: amqhora.UUIDv7Source with
// the container's clock). Creating a container takes its first ID for the
// container's.
func WithIDSource(s amqhora.IDSource) amqhora.Option {
	return hooks.WithIDSource(s).(amqhora.Option)
}

// WithRandom sets the source of random bytes: data keys, salts and nonces
// (default: crypto/rand). Which bytes an operation draws, and in which
// order, is part of the format (conformance/README.md, "Random bytes").
func WithRandom(r io.Reader) amqhora.Option {
	return hooks.WithRandom(r).(amqhora.Option)
}

// WithArgon2 sets the cost of new passwords: memory in KiB, 8 to 1,048,576
// (1 GiB), and passes, 1 to 16 (default amqhora.DefaultArgon2MemoryKiB,
// amqhora.DefaultArgon2Passes): the range every reader accepts (rule R10).
// Create and Open return an error matching amqhora.ErrInvalidArgument for
// values outside. Tests lower it to 8 KiB and 1 pass to run fast; the cost
// is stored with each password, so any reader can unlock.
func WithArgon2(memoryKiB, passes uint32) amqhora.Option {
	return hooks.WithArgon2(memoryKiB, passes).(amqhora.Option)
}

// Dump is a container's state in the canonical form of the conformance tests
// (conformance/README.md). It encodes with encoding/json to exactly that
// form.
type Dump = dump.Dump

// The rows of a Dump.
type (
	DumpNode         = dump.DumpNode
	DumpVersion      = dump.DumpVersion
	DumpBlob         = dump.DumpBlob
	DumpTombstone    = dump.DumpTombstone
	DumpProperty     = dump.DumpProperty
	DumpNodeProperty = dump.DumpNodeProperty
	DumpExtension    = dump.DumpExtension
	DumpPreview      = dump.DumpPreview
	DumpSignature    = dump.DumpSignature
	DumpKey          = dump.DumpKey
)

// DumpOf returns the container's state in canonical form, read in one
// transaction.
func DumpOf(ctx context.Context, c *amqhora.Container) (Dump, error) {
	return hooks.Dump(ctx, c)
}
