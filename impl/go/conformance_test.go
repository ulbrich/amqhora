// Runs the conformance tests generated from the Lean specification
// (conformance/*.json) against this implementation.
package amqhora_test

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	amqhora "github.com/ulbrich/amqhora/impl/go"
)

// scriptedClock is a clock the test sets before every step.
type scriptedClock struct{ ms int64 }

func (c *scriptedClock) Now() time.Time { return time.UnixMilli(c.ms).UTC() }

// scriptedIDs hands out exactly the IDs the test queues.
type scriptedIDs struct{ queue []amqhora.ID }

func (s *scriptedIDs) NextID() amqhora.ID {
	if len(s.queue) == 0 {
		panic("the test did not provide an ID")
	}
	id := s.queue[0]
	s.queue = s.queue[1:]
	return id
}

type step struct {
	Op           string          `json:"op"`
	ID           string          `json:"id"`
	Parent       string          `json:"parent"`
	Name         *string         `json:"name"`
	Value        json.RawMessage `json:"value"` // a flag, or a property's value
	Key          string          `json:"key"`
	NewVersionID string          `json:"new_version_id"`
	VersionID    string          `json:"version_id"`
	Content      string          `json:"content"`
	MediaType    string          `json:"media_type"`
	Comment      *string         `json:"comment"`
	CreatedBy    *string         `json:"created_by"`
	Now          *int64          `json:"now"`
	Expect       string          `json:"expect"`
}

type testCase struct {
	Name      string          `json:"name"`
	CreatedAt int64           `json:"created_at"`
	ChunkSize int             `json:"chunk_size"`
	Steps     []step          `json:"steps"`
	Final     json.RawMessage `json:"final"`
}

func TestConformanceTree(t *testing.T)    { runFile(t, "tree.json") }
func TestConformanceContent(t *testing.T) { runFile(t, "content.json") }

func runFile(t *testing.T, name string) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "conformance", name))
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		Format string
		Cases  []testCase
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	if doc.Format != "amqhora-conformance/1" {
		t.Fatalf("unknown format %q", doc.Format)
	}
	if len(doc.Cases) == 0 {
		t.Fatal("no cases")
	}
	for _, tc := range doc.Cases {
		t.Run(tc.Name, func(t *testing.T) { runCase(t, tc) })
	}
}

func runCase(t *testing.T, tc testCase) {
	ctx := context.Background()
	clock := &scriptedClock{ms: tc.CreatedAt}
	ids := &scriptedIDs{queue: []amqhora.ID{amqhora.MustParseID("ffffffffffffffffffffffffffffffff")}}
	c, err := amqhora.Create(ctx, amqhora.Memory, amqhora.WithClock(clock), amqhora.WithIDSource(ids),
		amqhora.WithChunkSize(tc.ChunkSize))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()

	for i, s := range tc.Steps {
		if s.Now != nil {
			clock.ms = *s.Now
		}
		// a failing step must change nothing, also nothing a later step would hide
		var before amqhora.Dump
		if s.Expect != "ok" {
			before = must[amqhora.Dump](t)(c.Dump(ctx))
		}
		if got := run(ctx, c, ids, s); got != s.Expect {
			t.Fatalf("step %d (%s %s): got %s, want %s", i+1, s.Op, s.ID, got, s.Expect)
		}
		if s.Expect != "ok" {
			if after := must[amqhora.Dump](t)(c.Dump(ctx)); !reflect.DeepEqual(after, before) {
				t.Fatalf("step %d (%s %s) failed but changed the state", i+1, s.Op, s.ID)
			}
		}
	}

	dump, err := c.Dump(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if got, want := normalize(t, dump), normalize(t, tc.Final); !reflect.DeepEqual(got, want) {
		g, _ := json.MarshalIndent(got, "", " ")
		w, _ := json.MarshalIndent(want, "", " ")
		t.Fatalf("final state differs\ngot:  %s\nwant: %s", g, w)
	}
	for _, v := range dump.Versions {
		content, err := c.ReadVersion(ctx, amqhora.MustParseID(v.Node), amqhora.MustParseID(v.ID))
		if err != nil {
			t.Fatal(err)
		}
		if sum := sha256.Sum256(content); hex.EncodeToString(sum[:]) != v.Blob {
			t.Fatalf("version %s reads back other content", v.ID)
		}
	}
}

// run runs one step and returns "ok" or the error code.
func run(ctx context.Context, c *amqhora.Container, ids *scriptedIDs, s step) string {
	defer func() { ids.queue = nil }()
	id := func(hex string) amqhora.ID { return amqhora.MustParseID(hex) }
	name := func() string { return *s.Name }
	var err error
	switch s.Op {
	case "create_folder":
		ids.queue = append(ids.queue, id(s.ID))
		_, err = c.CreateFolder(ctx, id(s.Parent), name())
	case "create_file":
		ids.queue = append(ids.queue, id(s.ID))
		_, err = c.CreateFile(ctx, id(s.Parent), name())
	case "rename":
		err = c.Rename(ctx, id(s.ID), name())
	case "move":
		err = c.Move(ctx, id(s.ID), id(s.Parent))
	case "soft_delete":
		err = c.SoftDelete(ctx, id(s.ID))
	case "restore":
		if s.Name == nil {
			err = c.Restore(ctx, id(s.ID))
		} else {
			err = c.RestoreAs(ctx, id(s.ID), name())
		}
	case "purge":
		err = c.Purge(ctx, id(s.ID))
	case "set_deletable":
		err = c.SetDeletable(ctx, id(s.ID), decode[bool](s.Value))
	case "set_writable":
		err = c.SetWritable(ctx, id(s.ID), decode[bool](s.Value))
	case "set_property":
		err = c.SetProperty(ctx, s.Key, decode[string](s.Value))
	case "remove_property":
		err = c.RemoveProperty(ctx, s.Key)
	case "write":
		ids.queue = append(ids.queue, id(s.NewVersionID))
		_, err = c.Write(ctx, id(s.ID), []byte(s.Content), s.MediaType, notes(s)...)
	case "set_head":
		err = c.SetHead(ctx, id(s.ID), id(s.VersionID))
	case "revert":
		ids.queue = append(ids.queue, id(s.NewVersionID))
		_, err = c.Revert(ctx, id(s.ID), id(s.VersionID), notes(s)...)
	default:
		panic(fmt.Sprintf("unknown operation %q", s.Op))
	}
	var e *amqhora.Error
	switch {
	case err == nil:
		return "ok"
	case errors.As(err, &e):
		return string(e.Code)
	default:
		return "unexpected error: " + err.Error()
	}
}

func decode[T any](raw json.RawMessage) T {
	var v T
	if err := json.Unmarshal(raw, &v); err != nil {
		panic(err)
	}
	return v
}

func notes(s step) []amqhora.VersionOption {
	var opts []amqhora.VersionOption
	if s.Comment != nil {
		opts = append(opts, amqhora.WithComment(*s.Comment))
	}
	if s.CreatedBy != nil {
		opts = append(opts, amqhora.WithAuthor(*s.CreatedBy))
	}
	return opts
}

// normalize turns a value into generic JSON, so key order does not matter.
func normalize(t *testing.T, v any) any {
	t.Helper()
	b, ok := v.(json.RawMessage)
	if !ok {
		var err error
		if b, err = json.Marshal(v); err != nil {
			t.Fatal(err)
		}
	}
	var out any
	if err := json.Unmarshal(b, &out); err != nil {
		t.Fatal(err)
	}
	return out
}
