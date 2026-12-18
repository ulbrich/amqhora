package amqhora

import (
	"context"
	"io"

	idump "github.com/ulbrich/amqhora/impl/go/internal/dump"
	"github.com/ulbrich/amqhora/impl/go/internal/hooks"
)

// The hooks for tests and benchmarks, which package amqhoratest exports.
func init() {
	hooks.WithClock = func(c any) any {
		clock, _ := c.(Clock)
		return withClock(clock)
	}
	hooks.WithIDSource = func(s any) any {
		ids, _ := s.(IDSource)
		return withIDSource(ids)
	}
	hooks.WithRandom = func(r io.Reader) any { return withRandom(r) }
	hooks.WithArgon2 = func(memoryKiB, passes uint32) any { return withArgon2(memoryKiB, passes) }
	hooks.Dump = func(ctx context.Context, c any) (idump.Dump, error) { return c.(*Container).dumpView(ctx) }
}
