package hooks_test

import (
	"testing"

	// sets the hooks when it is initialised
	_ "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/internal/hooks"
)

// Package amqhora sets every hook, so that none of package amqhoratest's
// functions calls nil.
func TestPackageAmqhoraSetsEveryHook(t *testing.T) {
	for name, set := range map[string]bool{
		"WithClock":    hooks.WithClock != nil,
		"WithIDSource": hooks.WithIDSource != nil,
		"WithRandom":   hooks.WithRandom != nil,
		"WithArgon2":   hooks.WithArgon2 != nil,
		"Dump":         hooks.Dump != nil,
	} {
		if !set {
			t.Errorf("hooks.%s is not set", name)
		}
	}
}
