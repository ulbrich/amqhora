package amqhoratest_test

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	amqhora "github.com/ulbrich/amqhora/impl/go"
	"github.com/ulbrich/amqhora/impl/go/amqhoratest"
)

type fixedClock struct{ ms int64 }

func (c *fixedClock) Now() time.Time { c.ms++; return time.UnixMilli(c.ms).UTC() }

type countingIDs struct{ n uint64 }

func (s *countingIDs) NextID() amqhora.ID {
	s.n++
	var id amqhora.ID
	binary.BigEndian.PutUint64(id[8:], s.n)
	return id
}

// countingRandom gives 0, 1, 2, … as bytes.
type countingRandom struct{ n byte }

func (r *countingRandom) Read(p []byte) (int, error) {
	for i := range p {
		p[i] = r.n
		r.n++
	}
	return len(p), nil
}

// steps runs the same steps with fresh fixed sources; its container's dump
// as JSON.
func steps(t *testing.T) []byte {
	t.Helper()
	ctx := context.Background()
	c, err := amqhora.Create(ctx, amqhora.Memory, amqhoratest.WithClock(&fixedClock{ms: 1_700_000_000_000}),
		amqhoratest.WithIDSource(&countingIDs{}), amqhoratest.WithRandom(&countingRandom{}),
		amqhoratest.WithArgon2(8, 1))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := c.CreateFile(ctx, amqhora.RootID, "a.txt", amqhora.WithContent(amqhora.Bytes([]byte("hello")))); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Encryption().AddPassword(ctx, "secret", "recovery"); err != nil {
		t.Fatal(err)
	}
	if _, err := c.CreateFolder(ctx, amqhora.RootID, "sealed", amqhora.WithSealedName()); err != nil {
		t.Fatal(err)
	}
	d, err := amqhoratest.DumpOf(ctx, c)
	if err != nil {
		t.Fatal(err)
	}
	if len(d.Nodes) != 3 || len(d.Keys) != 1 || d.Keys[0].KDF != "argon2id" || !d.Unlocked {
		t.Fatalf("unexpected dump: %+v", d)
	}
	out, err := json.Marshal(d)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

// With the clock, IDs and random bytes fixed, the same steps give the same
// state, salts and sealed names included.
func TestFixedSourcesGiveTheSameState(t *testing.T) {
	first, second := steps(t), steps(t)
	if string(first) != string(second) {
		t.Fatalf("two runs differ:\n%s\n%s", first, second)
	}
	if !strings.Contains(string(first), `"id":"00000000000000000000000000000002"`) {
		t.Fatalf("the IDs do not come from the ID source: %s", first)
	}
}

// The cost is checked as every reader checks it (rule R10).
func TestArgon2CostOutsideTheRangeIsRefused(t *testing.T) {
	ctx := context.Background()
	for _, cost := range [][2]uint32{{7, 1}, {8, 0}, {8, 17}, {1<<20 + 1, 1}} {
		c, err := amqhora.Create(ctx, amqhora.Memory, amqhoratest.WithArgon2(cost[0], cost[1]))
		if err == nil {
			c.Close()
		}
		if !errors.Is(err, amqhora.ErrInvalidArgument) {
			t.Errorf("WithArgon2(%d, %d): %v", cost[0], cost[1], err)
		}
	}
	for _, cost := range [][2]uint32{{8, 1}, {1 << 20, 16}} {
		c, err := amqhora.Create(ctx, amqhora.Memory, amqhoratest.WithArgon2(cost[0], cost[1]))
		if err != nil {
			t.Fatalf("WithArgon2(%d, %d): %v", cost[0], cost[1], err)
		}
		c.Close()
	}
}

// A new container's dump lists every table, empty ones as [], never null.
func TestDumpOfANewContainer(t *testing.T) {
	ctx := context.Background()
	c, err := amqhora.Create(ctx, amqhora.Memory)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	d, err := amqhoratest.DumpOf(ctx, c)
	if err != nil {
		t.Fatal(err)
	}
	raw, _ := json.Marshal(d)
	var got map[string]any
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"nodes", "versions", "blobs", "tombstones", "properties", "node_properties",
		"extension_tables", "previews", "signatures", "keys"} {
		if _, ok := got[key].([]any); !ok {
			t.Errorf("%s is %v, not a list", key, got[key])
		}
	}
	if nodes := got["nodes"].([]any); len(nodes) != 1 {
		t.Errorf("a new container has %d nodes, not just the root", len(nodes))
	}
}
