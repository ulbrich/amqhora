// Package hooks connects package amqhoratest to the unexported options and
// the dump of package amqhora, which sets these variables when it is
// initialised. The values are typed any to avoid an import cycle;
// amqhoratest converts them back.
package hooks

import (
	"context"
	"io"

	"github.com/ulbrich/amqhora/impl/go/internal/dump"
)

var (
	// WithClock takes an amqhora.Clock and returns an amqhora.Option.
	WithClock func(clock any) any
	// WithIDSource takes an amqhora.IDSource and returns an amqhora.Option.
	WithIDSource func(ids any) any
	// WithRandom returns an amqhora.Option.
	WithRandom func(r io.Reader) any
	// WithArgon2 returns an amqhora.Option.
	WithArgon2 func(memoryKiB, passes uint32) any
	// Dump takes an *amqhora.Container.
	Dump func(ctx context.Context, c any) (dump.Dump, error)
)
