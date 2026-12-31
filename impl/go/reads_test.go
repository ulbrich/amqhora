package amqhora_test

import (
	"context"
	"errors"
	"reflect"
	"testing"

	amqhora "github.com/ulbrich/amqhora/impl/go"
)

// read is one entry of a case's "reads": a reading call on the final state
// and what it must return (conformance/README.md, "Reads").
type read struct {
	Read   string   `json:"read"`
	ID     string   `json:"id"`
	Path   *string  `json:"path"`
	MinPx  int      `json:"min_px"`
	Expect string   `json:"expect"`
	IDs    []string `json:"ids"`
	Value  *bool    `json:"value"`
	MaxPx  *int     `json:"max_px"`
	SQL    string   `json:"sql"` // open_value: reads the sealed value
	sealedPlace
}

// checkReads runs every read of a case on its final state; path is the
// container's file.
func checkReads(t *testing.T, ctx context.Context, c *amqhora.Container, path string, reads []read) {
	t.Helper()
	idsOf := func(n int, at func(int) amqhora.ID) []string {
		out := make([]string, n)
		for i := range out {
			out[i] = at(i).Hex()
		}
		return out
	}
	for _, r := range reads {
		var got any
		var err error
		var want any
		switch r.Read {
		case "children":
			var ns []amqhora.Node
			ns, err = c.Children(ctx, amqhora.MustParseID(r.ID))
			got, want = idsOf(len(ns), func(i int) amqhora.ID { return ns[i].ID }), r.IDs
		case "is_in_trash":
			var v bool
			v, err = c.Trash().Contains(ctx, amqhora.MustParseID(r.ID))
			got = v
			if r.Value != nil {
				want = *r.Value
			}
		case "path_of":
			var p string
			p, err = c.PathOf(ctx, amqhora.MustParseID(r.ID))
			got = p
			if r.Path != nil {
				want = *r.Path
			}
		case "node_at":
			var n amqhora.Node
			n, err = c.NodeAt(ctx, *r.Path)
			got, want = n.ID.Hex(), r.ID
		case "versions":
			var vs []amqhora.Version
			vs, err = c.Versions(ctx, amqhora.MustParseID(r.ID))
			got, want = idsOf(len(vs), func(i int) amqhora.ID { return vs[i].ID }), r.IDs
		case "get_preview":
			var p amqhora.Preview
			var ok bool
			p, ok, err = c.Previews().Get(ctx, amqhora.MustParseID(r.ID), r.MinPx)
			var size *int
			if ok {
				size = &p.MaxPx
			}
			got, want = size, r.MaxPx
		case "signatures":
			var gs []amqhora.Signature
			gs, err = c.Signatures().All(ctx)
			got, want = idsOf(len(gs), func(i int) amqhora.ID { return gs[i].ID }), r.IDs
		case "open_value":
			var plain string
			plain, err = r.sealedPlace.open(t, ctx, c, path, r.SQL)
			got, want = plain, r.Plain
		default:
			t.Fatalf("unknown read %q", r.Read)
		}
		code := "ok"
		if e := (*amqhora.Error)(nil); errors.As(err, &e) {
			code = string(e.Code)
		} else if err != nil {
			t.Fatalf("%s %s%s: %v", r.Read, r.ID, deref(r.Path), err)
		}
		if code != r.Expect {
			t.Fatalf("%s %s%s: got %s, want %s", r.Read, r.ID, deref(r.Path), code, r.Expect)
		}
		if code == "ok" && !sameRead(got, want) {
			t.Fatalf("%s %s%s: got %v, want %v", r.Read, r.ID, deref(r.Path), show(got), show(want))
		}
	}
}

// sameRead compares a read's result with the expected one; an empty list
// equals a missing one.
func sameRead(got, want any) bool {
	if g, ok := got.([]string); ok {
		w, _ := want.([]string)
		return len(g) == 0 && len(w) == 0 || reflect.DeepEqual(g, w)
	}
	if g, ok := got.(*int); ok {
		w, _ := want.(*int)
		return (g == nil) == (w == nil) && (g == nil || *g == *w)
	}
	return reflect.DeepEqual(got, want)
}

func show(v any) any {
	if p, ok := v.(*int); ok {
		if p == nil {
			return "null"
		}
		return *p
	}
	return v
}
