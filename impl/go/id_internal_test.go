package amqhora

import (
	"encoding/json"
	"errors"
	"testing"
)

// An ID is JSON text in its usual form, and only a valid UUID reads back.
func TestIDAsJSON(t *testing.T) {
	id := MustParseID("0190f5e2-7b1c-7d3e-8f00-0123456789ab")
	b := get[[]byte](t)(json.Marshal(map[string]ID{"id": id}))
	if string(b) != `{"id":"0190f5e2-7b1c-7d3e-8f00-0123456789ab"}` {
		t.Fatalf("marshalled %s", b)
	}
	var back map[string]ID
	ok(t, json.Unmarshal(b, &back))
	if back["id"] != id {
		t.Fatalf("read back %v", back["id"])
	}
	var bad ID
	if err := json.Unmarshal([]byte(`"0190f5e2_7b1c_7d3e_8f00_0123456789ab"`), &bad); !errors.Is(err, ErrInvalidArgument) {
		t.Fatalf("dashes in the wrong places: %v", err)
	}
	if bad != RootID {
		t.Fatalf("a refused ID was stored: %v", bad)
	}
}

// MustParseID panics on what ParseID refuses.
func TestMustParseIDPanics(t *testing.T) {
	defer func() {
		if r := recover(); r == nil {
			t.Fatal("no panic")
		}
	}()
	MustParseID("not an ID")
}

// A node prints its kind, name and ID.
func TestNodeString(t *testing.T) {
	n := Node{ID: MustParseID("0190f5e2-7b1c-7d3e-8f00-0123456789ab"), Kind: KindFile, Name: "a.txt"}
	if got := n.String(); got != `Node(file "a.txt" 0190f5e2-7b1c-7d3e-8f00-0123456789ab)` {
		t.Fatalf("got %s", got)
	}
}
